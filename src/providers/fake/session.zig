//! A fake session: each turn streams its prompt back, scripted by words
//! in the prompt (see fake.zig). The smallest complete session
//! implementation.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("../../root.zig");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Session = agent.Session;
const StartOptions = agent.StartOptions;
const Env = agent.Env;
const Diagnostics = agent.Diagnostics;
const fake = @import("../fake.zig");
const name = fake.name;
const Options = fake.Options;

pub const FakeSession = struct {
    session: Session,
    options: Options,
    mutex: std.Io.Mutex = .init,
    answer: ?types.PermissionDecision = null,
    /// The answer to a dialog or native request, as reply text (gpa).
    reply: ?[]u8 = null,
    /// A compaction waits for `finish_compaction`.
    compacting: bool = false,
    /// Completed turns, oldest first, for rewinding.
    turns: std.ArrayList(agent.Id) = .empty,
    /// Steered input not yet taken into the running turn.
    steers: std.ArrayList(Steer) = .empty,
    answered: std.Io.Condition = .init,
    stop: std.atomic.Value(bool) = .init(false),
    /// Set by `close`: queued input no longer starts.
    closing: std.atomic.Value(bool) = .init(false),

    const Steer = struct { id: agent.Id, drop: bool };

    pub const vtable: kit.SessionVTable = .{
        .send = send,
        .interrupt = interrupt,
        .respond = respond,
        .close = close,
        .destroy = destroy,
        .set_model = setModel,
        .compact = compact,
        .rewind = rewind,
        .rate_limits = rateLimits,
        .call = call,
        .set_goal = setGoal,
    };

    fn of(s: *Session) *FakeSession {
        return @fieldParentPtr("session", s);
    }

    /// Frees the reply. Call with `mutex` held.
    fn clearReply(fs: *FakeSession) void {
        if (fs.reply) |r| fs.session.rt.env.gpa.free(r);
        fs.reply = null;
    }
};

/// Starts a session as native session `id`, resumed when `resumed`.
/// `capabilities` are the provider's.
pub fn create(env: Env, options: Options, capabilities: types.Capabilities, opts: StartOptions, id: []const u8, resumed: bool) errors.Error!*Session {
    const fs = try env.gpa.create(FakeSession);
    fs.* = .{ .session = kit.initSession(env, name, &FakeSession.vtable, capabilities, opts), .options = options };
    const s = &fs.session;
    s.rt.setStarter(.{ .context = fs, .start = startQueued });
    s.rt.markStarted(.{
        .id = id,
        .harness = name,
        .cwd = opts.config.cwd,
        .model = if (opts.config.model.len > 0) opts.config.model else "echo",
        .version = "1.0.0",
    }, resumed);
    return s;
}

fn send(s: *Session, in: types.Input, turn_id: []const u8, diag: ?*Diagnostics) errors.Error!void {
    if (in.delivery == .interrupt) try interrupt(s, "", diag);
    if (try s.rt.startInput(turn_id, in, diag)) return;
    if (in.delivery == .steer) {
        const running, const starting = s.rt.runningTurn();
        if (!running.isEmpty() and !starting) return steer(FakeSession.of(s), turn_id, in, running.slice(), diag);
    }
    try s.rt.enqueue(turn_id, in, .{}, diag);
}

/// Joins steered input to the running turn, which takes it in later.
fn steer(fs: *FakeSession, turn_id: []const u8, in: types.Input, running: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const io = fs.session.rt.env.io;
    var arena: std.heap.ArenaAllocator = .init(fs.session.rt.env.gpa);
    defer arena.deinit();
    const text = try in.plainText(arena.allocator());
    try fs.session.rt.joinTurn(turn_id, running, diag);
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    try fs.steers.append(fs.session.rt.env.gpa, .{ .id = .of(turn_id), .drop = std.mem.indexOf(u8, text, "drop") != null });
}

/// Takes in the steered input waiting for the running turn: all of it with
/// `all`, else the input not marked "drop". With `dropped`, the input is
/// dropped instead.
fn settleSteers(fs: *FakeSession, all: bool, dropped: bool) void {
    const rt = &fs.session.rt;
    const io = rt.env.io;
    var settled: [16]agent.Id = undefined;
    var n: usize = 0;
    {
        fs.mutex.lockUncancelable(io);
        defer fs.mutex.unlock(io);
        var i: usize = 0;
        while (i < fs.steers.items.len and n < settled.len) {
            const st = fs.steers.items[i];
            if (all or !st.drop) {
                settled[n] = st.id;
                n += 1;
                _ = fs.steers.orderedRemove(i);
            } else i += 1;
        }
    }
    for (settled[0..n]) |*id| if (dropped) rt.steerDropped(id.slice()) else rt.steerConsumed(id.slice());
}

/// Accepts the input and runs the turn as its own task, as a harness
/// process would.
fn startQueued(ctx: *anyopaque, id: []const u8, in: types.Input, diag: ?*Diagnostics) errors.Error!void {
    const fs: *FakeSession = @ptrCast(@alignCast(ctx));
    const rt = &fs.session.rt;
    if (fs.closing.load(.acquire)) return errors.fail(diag, .closed, "session closing", .{});
    const job = try rt.env.gpa.create(Job);
    job.* = .{ .fs = fs, .id = .of(id), .arena = .init(rt.env.gpa) };
    job.prompt = in.plainText(job.arena.allocator()) catch |e| {
        job.destroy();
        return e;
    };
    fs.stop.store(false, .release);
    rt.spawn(runTurn, .{job}) catch {
        job.destroy();
        return errors.fail(diag, .internal, "cannot start turn", .{});
    };
}

const Job = struct {
    fs: *FakeSession,
    id: agent.Id,
    arena: std.heap.ArenaAllocator,
    prompt: []const u8 = "",

    fn destroy(job: *Job) void {
        job.arena.deinit();
        job.fs.session.rt.env.gpa.destroy(job);
    }
};

fn runTurn(job: *Job) void {
    defer job.destroy();
    const fs = job.fs;
    const rt = &fs.session.rt;
    const a = job.arena.allocator();
    const turn = job.id.slice();
    rt.emit(.{ .turn_id = turn, .payload = .{ .turn_started = .{} } });
    rt.emit(.{ .turn_id = turn, .payload = .{ .status_changed = .{ .status = .running } } });

    var reply: []const u8 = job.prompt;
    const has_task = std.mem.indexOf(u8, job.prompt, "task") != null;
    if (has_task) rt.emit(.{ .turn_id = turn, .payload = .{ .task_updated = .{ .task = .{ .id = "task-1", .kind = .shell, .description = "fake task" } } } });
    const request_id = rt.env.uuid();
    if (std.mem.indexOf(u8, job.prompt, "dialog") != null) {
        reply = ask(fs, a, .{ .native_request = .{ .id = request_id.slice(), .method = types.request_method.request_user_dialog, .params = .of("{\"dialog_kind\":\"fake_dialog\"}") } });
    }
    if (std.mem.indexOf(u8, job.prompt, "native") != null) {
        reply = ask(fs, a, .{ .native_request = .{ .id = request_id.slice(), .method = "fake/ping", .params = .of("{}") } });
    }
    if (std.mem.indexOf(u8, job.prompt, "permission") != null) {
        const decision = askPermission(fs);
        if (decision != .allow and decision != .allow_session and decision != .allow_always) reply = "permission denied";
    }
    if (std.mem.indexOf(u8, job.prompt, "tool:")) |at| {
        const tool = std.mem.sliceTo(job.prompt[at + 5 ..], ' ');
        const res = fs.session.callTool(a, .{ .id = "call-1", .name = tool, .session_id = "fake" });
        reply = res.joinedText(a) catch "";
        // Interrupting cancels the call before it stops the turn: an error
        // result may be that cancel, with the stop right behind it.
        if (res.is_error) awaitStop(fs, 1000);
    }

    if (std.mem.indexOf(u8, job.prompt, "notice") != null) {
        rt.emit(.{ .turn_id = turn, .payload = .{ .notice = .{ .code = "fake_notice", .message = "fake notice", .data = .of("{\"fake\":true}") } } });
    }
    if (std.mem.indexOf(u8, job.prompt, "hook") != null) {
        rt.emit(.{ .turn_id = turn, .payload = .{ .hook_run = .{ .id = "hook-1", .event = "Stop", .done = true, .outcome = .succeeded, .entries = &.{.{ .kind = .context, .text = "fake hook context" }} } } });
    }
    if (std.mem.indexOf(u8, job.prompt, "image") != null) {
        const tool_item_id = std.fmt.allocPrint(a, "image-{s}", .{turn}) catch "image";
        rt.emit(.{ .turn_id = turn, .payload = .{ .item_completed = .{ .item = .{ .id = tool_item_id, .kind = .tool_call, .turn_id = turn, .tool = .{ .name = "view_image", .images = &.{.{ .media_type = "image/png", .file_id = "file-1" }} } } } } });
    }

    const item_id = std.fmt.allocPrint(a, "msg-{s}", .{turn}) catch "msg";
    var status: types.TurnStatus = .completed;
    var it = std.mem.splitScalar(u8, reply, ' ');
    var first = true;
    while (it.next()) |word| {
        if (fs.stop.load(.acquire)) {
            status = .interrupted;
            break;
        }
        settleSteers(fs, false, false);
        const delta = if (first) word else std.fmt.allocPrint(a, " {s}", .{word}) catch word;
        first = false;
        rt.emit(.{ .turn_id = turn, .payload = .{ .text_delta = .{ .item_id = item_id, .delta = delta } } });
        if (fs.options.delay_ms > 0) rt.env.io.sleep(.fromMilliseconds(fs.options.delay_ms), .awake) catch {};
    }
    const usage: types.Usage = .{ .input_tokens = @intCast(job.prompt.len), .output_tokens = @intCast(reply.len) };
    rt.emit(.{ .turn_id = turn, .payload = .{ .item_completed = .{ .item = .{ .id = item_id, .kind = .assistant_message, .text = reply, .turn_id = turn, .usage = usage } } } });
    if (has_task) rt.emit(.{ .turn_id = turn, .payload = .{ .task_updated = .{ .task = .{ .id = "task-1", .kind = .shell, .status = .completed, .description = "fake task" } } } });
    {
        const io = rt.env.io;
        fs.mutex.lockUncancelable(io);
        defer fs.mutex.unlock(io);
        fs.turns.append(rt.env.gpa, job.id) catch {};
    }
    rt.emit(.{ .turn_id = turn, .payload = .{ .status_changed = .{ .status = .idle } } });
    settleSteers(fs, true, status == .interrupted);
    const failed = status == .completed and std.mem.indexOf(u8, job.prompt, "fail") != null;
    rt.finishTurn(turn, .{
        .status = if (failed) .failed else status,
        .text = reply,
        .usage = usage,
        .first_token_ms = 1,
        .@"error" = if (failed) .{ .kind = .turn_failed, .code = "fake_failure", .message = "the prompt asked to fail" } else null,
    });
}

fn askPermission(fs: *FakeSession) types.PermissionDecision {
    const rt = &fs.session.rt;
    const io = rt.env.io;
    fs.mutex.lockUncancelable(io);
    fs.answer = null;
    fs.mutex.unlock(io);
    const req_id = rt.env.uuid();
    rt.request(.{ .permission_request = .{
        .id = req_id.slice(),
        .kind = .tool,
        .tool_name = "Bash",
        .title = "Run a command",
        .command = "echo hello",
        .decisions = &.{ .allow, .allow_session, .deny },
    } }, null, "");
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    while (fs.answer == null and !fs.stop.load(.acquire)) fs.answered.waitUncancelable(io, &fs.mutex);
    return fs.answer orelse .cancel;
}

/// Sends a native request and waits for its answer, as reply text
/// allocated from `a`.
fn ask(fs: *FakeSession, a: Allocator, payload: types.Event.Payload) []const u8 {
    const rt = &fs.session.rt;
    const io = rt.env.io;
    fs.mutex.lockUncancelable(io);
    fs.clearReply();
    fs.mutex.unlock(io);
    rt.request(payload, null, "");
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    while (fs.reply == null and !fs.stop.load(.acquire)) fs.answered.waitUncancelable(io, &fs.mutex);
    const text = fs.reply orelse return "request withdrawn";
    defer fs.clearReply();
    return a.dupe(u8, text) catch "";
}

/// Waits up to `ms` for an interrupt.
fn awaitStop(fs: *FakeSession, ms: i64) void {
    const io = fs.session.rt.env.io;
    const deadline = agent.providerkit.timeoutMs(ms).toDeadline(io);
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    while (!fs.stop.load(.acquire)) fs.answered.waitTimeout(io, &fs.mutex, deadline) catch return;
}

fn respond(s: *Session, _: *const kit.Pending, resp: types.Response, _: ?*Diagnostics) errors.Error!void {
    const fs = FakeSession.of(s);
    const io = s.rt.env.io;
    const gpa = s.rt.env.gpa;
    // Built before taking the lock: allocation may fail.
    const reply: ?[]u8 = switch (resp) {
        .permission, .user_input, .elicitation => null,
        .native => |n| if (n.@"error") |e|
            try std.fmt.allocPrint(gpa, "native error {d} {s}", .{ e.code, e.message })
        else
            try std.fmt.allocPrint(gpa, "native result {s}", .{if (n.result) |r| r.bytes else "null"}),
    };
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    switch (resp) {
        .permission => |p| fs.answer = p.decision,
        else => {
            fs.clearReply();
            fs.reply = reply;
        },
    }
    fs.answered.broadcast(io);
}

/// Stands in for a harness whose compaction takes a while: it waits until
/// the session call "finish_compaction" or the session closes.
fn compact(s: *Session, _: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const fs = FakeSession.of(s);
    const io = s.rt.env.io;
    s.rt.emitPayload(.{ .status_changed = .{ .status = .compacting } }, null);
    s.rt.emitPayload(.{ .compaction = .{ .trigger = "manual" } }, null);
    fs.mutex.lockUncancelable(io);
    fs.compacting = true;
    while (fs.compacting and !fs.closing.load(.acquire)) fs.answered.waitUncancelable(io, &fs.mutex);
    const finished = !fs.compacting;
    fs.compacting = false;
    fs.mutex.unlock(io);
    if (!finished) return errors.fail(diag, .closed, "session closed during compaction", .{});
    s.rt.emitPayload(.{ .compaction = .{ .trigger = "manual", .done = true } }, null);
    s.rt.emitPayload(.{ .status_changed = .{ .status = .idle } }, null);
}

/// Drops the turn and every later one, and continues under a new session
/// ID. Restoring files reports "fake.txt" as restored; files alone keep
/// the conversation and the session ID.
fn rewind(s: *Session, turn_id: []const u8, opts: types.RewindOptions, a: Allocator, diag: ?*Diagnostics) errors.Error!types.RewindResult {
    const fs = FakeSession.of(s);
    const io = s.rt.env.io;
    if (!s.rt.idle()) return errors.fail(diag, .invalid_params, "fake: cannot rewind while a turn runs", .{});
    const files: []const []const u8 = if (opts.what == .conversation) &.{} else &.{"fake.txt"};
    var removed: std.ArrayList([]const u8) = .empty;
    {
        fs.mutex.lockUncancelable(io);
        defer fs.mutex.unlock(io);
        const at = kit.indexOfId(fs.turns.items, turn_id) orelse
            return errors.fail(diag, .not_found, "fake: turn {s} not found", .{turn_id});
        if (opts.what == .files) return .{ .files_changed = files };
        for (fs.turns.items[at..]) |*t| try removed.append(a, try std.fmt.allocPrint(a, "msg-{s}", .{t.slice()}));
        fs.turns.shrinkRetainingCapacity(at);
    }
    s.rt.emitPayload(.{ .items_removed = .{ .ids = removed.items } }, null);
    const generated = s.rt.env.uuid();
    const new_id = try a.dupe(u8, generated.slice());
    var info = try s.rt.sessionInfo(a);
    info.id = new_id;
    s.rt.setInfoFor(info, true, .rewind);
    return .{ .session_id = new_id, .removed_item_ids = removed.items, .files_changed = files };
}

fn call(s: *Session, method: []const u8, params: ?agent.json.RawJson, a: Allocator, diag: ?*Diagnostics) errors.Error!?agent.json.RawJson {
    const fs = FakeSession.of(s);
    if (std.mem.eql(u8, method, "echo")) return if (params) |p| .of(try a.dupe(u8, p.bytes)) else null;
    if (std.mem.eql(u8, method, "finish_compaction")) {
        const io = s.rt.env.io;
        fs.mutex.lockUncancelable(io);
        defer fs.mutex.unlock(io);
        fs.compacting = false;
        fs.answered.broadcast(io);
        return null;
    }
    return errors.unsupported(diag, name, method);
}

/// Stops the running turn when it is `turn_id` (any when empty).
fn interrupt(s: *Session, turn_id: []const u8, _: ?*Diagnostics) errors.Error!void {
    if (turn_id.len > 0) {
        const running, _ = s.rt.runningTurn();
        if (!running.eql(turn_id)) return;
    }
    const fs = FakeSession.of(s);
    const io = s.rt.env.io;
    fs.mutex.lockUncancelable(io);
    defer fs.mutex.unlock(io);
    fs.stop.store(true, .release);
    fs.answered.broadcast(io);
}

fn setModel(s: *Session, model: []const u8, _: ?*Diagnostics) errors.Error!void {
    var arena: std.heap.ArenaAllocator = .init(s.rt.env.gpa);
    defer arena.deinit();
    var info = try s.rt.sessionInfo(arena.allocator());
    info.model = model;
    s.rt.setInfo(info, true);
}

fn setGoal(s: *Session, goal: ?types.GoalUpdate, _: ?*Diagnostics) errors.Error!void {
    const g = goal orelse return s.rt.emitPayload(.{ .goal_updated = .{} }, null);
    s.rt.emitPayload(.{ .goal_updated = .{ .goal = .{ .objective = g.objective, .status = g.status, .token_budget = g.token_budget } } }, null);
}

fn rateLimits(_: *Session, a: Allocator, _: ?*Diagnostics) errors.Error![]const types.RateLimit {
    return fake.rateLimitsIn(a);
}

fn close(s: *Session) void {
    FakeSession.of(s).closing.store(true, .release);
    // `interrupt` also wakes a compaction, which then sees `closing`.
    interrupt(s, "", null) catch unreachable; // never fails
    // A running turn notices the stop and ends before the session does.
    s.rt.closeTasks();
}

fn destroy(s: *Session) void {
    const fs = FakeSession.of(s);
    fs.clearReply();
    fs.turns.deinit(s.rt.env.gpa);
    fs.steers.deinit(s.rt.env.gpa);
    s.rt.env.gpa.destroy(fs);
}
