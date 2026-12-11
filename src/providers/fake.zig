//! An in-process scripted provider for tests and demos, and the smallest
//! complete provider implementation. Each turn streams its prompt back. A
//! prompt containing "permission" first asks for permission to run a tool;
//! one containing "tool:<name>" calls that host tool and replies with its
//! result. One containing "dialog" or "native" sends a `native_request`
//! ("request_user_dialog" like Claude's dialogs, or "fake/ping") and replies
//! with the answer; one containing "task" runs a background task for the
//! turn; one containing "fail" ends the turn failed. One containing
//! "notice" sends a notice with data, "hook" a hook run, and "image" a tool
//! call with an image file ID. Steered input is taken in at the next
//! streamed word, except input containing "drop", which waits for the
//! turn's end and is dropped when the turn is interrupted.
//! Compaction waits until the session call "finish_compaction"; the call
//! "echo" returns its params. Rewinding continues under a new session ID.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("../root.zig");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Session = agent.Session;
const StartOptions = agent.StartOptions;
const Env = agent.Env;
const Diagnostics = agent.Diagnostics;

pub const name = "fake";

pub const Options = struct {
    /// Delay between streamed words, in milliseconds.
    delay_ms: i64 = 0,
};

const capabilities: types.Capabilities = .{
    .streaming = true,
    .steer = true,
    .queue = true,
    .permission_prompt = true,
    .host_tools = true,
    .permission_modes = &.{ types.permission_mode.default, types.permission_mode.bypass },
    .tasks = true,
    .rewind_changes_session_id = true,
    .native_requests = true,
};

const provider_vtable: kit.ProviderVTable = .{
    .name = name,
    .capabilities = capabilities,
    .session = &FakeSession.vtable,
    .start = start,
    .deinit = deinit,
    .check = check,
};

const Provider = struct {
    env: Env,
    options: Options,
};

pub fn create(env: Env, options: Options) !agent.Provider {
    const p = try env.gpa.create(Provider);
    p.* = .{ .env = env, .options = options };
    return .{ .ptr = p, .vtable = &provider_vtable };
}

fn deinit(ptr: *anyopaque) void {
    const p: *Provider = @ptrCast(@alignCast(ptr));
    p.env.gpa.destroy(p);
}

fn check(_: *anyopaque, _: Allocator, _: ?*Diagnostics) errors.Error!types.ProviderStatus {
    return .{ .installed = true, .version = "1.0.0", .auth = .{ .authenticated = true, .method = "none" } };
}

const FakeSession = struct {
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

    const vtable: kit.SessionVTable = .{
        .send = send,
        .interrupt = interrupt,
        .respond = respond,
        .close = close,
        .destroy = destroy,
        .set_model = setModel,
        .compact = compact,
        .rewind = rewind,
        .call = call,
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

fn start(ptr: *anyopaque, opts: StartOptions, diag: ?*Diagnostics) errors.Error!*Session {
    try kit.requireForkId(opts.config, diag);
    const p: *Provider = @ptrCast(@alignCast(ptr));
    const fs = try p.env.gpa.create(FakeSession);
    const caps = kit.deriveCapabilities(capabilities, &FakeSession.vtable, &provider_vtable);
    fs.* = .{ .session = kit.initSession(p.env, name, &FakeSession.vtable, caps, opts), .options = p.options };
    const s = &fs.session;
    s.rt.setStarter(.{ .context = fs, .start = startQueued });
    const id = if (opts.config.resume_id.len > 0) opts.config.resume_id else p.env.uuid().slice();
    s.rt.markStarted(.{
        .id = id,
        .harness = name,
        .cwd = opts.config.cwd,
        .model = if (opts.config.model.len > 0) opts.config.model else "echo",
        .version = "1.0.0",
    }, opts.config.resume_id.len > 0);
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
/// ID.
fn rewind(s: *Session, turn_id: []const u8, a: Allocator, diag: ?*Diagnostics) errors.Error!types.RewindResult {
    const fs = FakeSession.of(s);
    const io = s.rt.env.io;
    if (!s.rt.idle()) return errors.fail(diag, .invalid_params, "fake: cannot rewind while a turn runs", .{});
    var removed: std.ArrayList([]const u8) = .empty;
    {
        fs.mutex.lockUncancelable(io);
        defer fs.mutex.unlock(io);
        const at = kit.indexOfId(fs.turns.items, turn_id) orelse
            return errors.fail(diag, .not_found, "fake: turn {s} not found", .{turn_id});
        for (fs.turns.items[at..]) |*t| try removed.append(a, try std.fmt.allocPrint(a, "msg-{s}", .{t.slice()}));
        fs.turns.shrinkRetainingCapacity(at);
    }
    s.rt.emitPayload(.{ .items_removed = .{ .ids = removed.items } }, null);
    const generated = s.rt.env.uuid();
    const new_id = try a.dupe(u8, generated.slice());
    var info = try s.rt.sessionInfo(a);
    info.id = new_id;
    s.rt.setInfoFor(info, true, .rewind);
    return .{ .session_id = new_id, .removed_item_ids = removed.items };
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

test "fake provider: run, stream, permission" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "hello world" }, arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("hello world", res.text);
    try std.testing.expectEqual(@as(usize, 1), res.items.len);

    // A permission prompt arrives as one of the turn's events and is
    // answered by ID.
    var turn = try s.send(.{ .text = "needs permission" }, null);
    var diag: Diagnostics = .{};
    while (turn.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload == .permission_request) {
            const id = ev.event.payload.permission_request.id;
            try s.respond(id, .{ .permission = .{ .decision = .allow } }, null);
            try std.testing.expectError(error.RequestDone, s.respond(id, .{ .permission = .{ .decision = .allow } }, &diag));
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "not pending") != null);
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    const res2 = try turn.wait(arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("needs permission", res2.text);

    // An identifier longer than any the library hands out is rejected.
    const long_id: [200]u8 = @splat('x');
    try std.testing.expectError(error.InvalidParams, s.wait(&long_id, arena.allocator(), .none, null));
}

test "fake provider: a request handler answers instead of an event" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const Deny = struct {
        fn permission(_: ?*anyopaque, _: *const types.PermissionRequest) types.PermissionResponse {
            return .{ .decision = .deny };
        }
    };
    const s = try provider.start(.{ .request_handler = .{ .permission = Deny.permission } }, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "needs permission" }, arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("permission denied", res.text);
    while (s.nextEvent(.{ .duration = .{ .raw = .zero, .clock = .awake } })) |ev| {
        defer ev.destroy();
        try std.testing.expect(ev.event.payload != .permission_request);
    } else |_| {}
}

test "fake provider: native callbacks answer dialog-style and other native requests" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const Handler = struct {
        fn native(_: ?*anyopaque, req: *const types.NativeRequest) types.NativeResponse {
            if (std.mem.eql(u8, req.method, types.request_method.request_user_dialog)) return .{ .result = .of("{\"behavior\":\"cancelled\"}") };
            std.debug.assert(std.mem.eql(u8, req.method, "fake/ping"));
            return .{ .result = .of("\"pong\"") };
        }
    };
    const s = try provider.start(.{ .request_handler = .{ .native = Handler.native } }, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("native result {\"behavior\":\"cancelled\"}", (try s.run(.{ .text = "dialog" }, arena.allocator(), .none, null)).text);
    try std.testing.expectEqualStrings("native result \"pong\"", (try s.run(.{ .text = "native" }, arena.allocator(), .none, null)).text);
}

fn testTimeout(ms: i64) std.Io.Timeout {
    return kit.timeoutMs(ms);
}

/// Reads events of `turn` until one of kind `tag`.
fn awaitEvent(turn: *agent.Turn, tag: std.meta.Tag(types.Event.Payload)) !void {
    while (true) {
        const ev = try turn.nextEvent(testTimeout(5000));
        defer ev.destroy();
        if (ev.event.payload == tag) return;
    }
}

test "fake provider: capabilities derive from the vtable" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const caps = provider.capabilities();
    try std.testing.expect(caps.check);
    try std.testing.expect(caps.set_model and caps.rewind and caps.compact);
    try std.testing.expect(!caps.fork and !caps.set_effort and !caps.list_models);

    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const st = try s.state(arena.allocator());
    try std.testing.expect(st.capabilities.check and st.capabilities.set_model and !st.capabilities.fork);
    try std.testing.expectEqualStrings("fake", s.harness());
}

test "fake provider: resume_id with fork is invalid_params; fork rejects resume_id in opts" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.InvalidParams, provider.start(.{ .config = .{ .resume_id = "a", .fork = .{ .id = "b" } } }, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "resume_id") != null);
    try std.testing.expectError(error.InvalidParams, provider.start(.{ .config = .{ .fork = .{ .id = "" } } }, null));

    const s = try provider.start(.{}, null);
    defer s.deinit();
    try std.testing.expectError(error.InvalidParams, s.fork(.{ .config = .{ .resume_id = "x" } }, "", null));
    try std.testing.expectError(error.InvalidParams, s.fork(.{ .config = .{ .fork = .{ .id = "x" } } }, "", null));
    // A valid fork reaches the provider, which has none.
    try std.testing.expectError(error.Unsupported, s.fork(.{}, "", null));
}

test "fake provider: interrupt with empty id stops the running turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var turn = try s.send(.{ .text = "one two three four five six seven eight nine ten", .turn_id = "mine" }, null);
    try std.testing.expectEqualStrings("mine", turn.id.slice());
    try std.testing.expectError(error.InvalidParams, s.send(.{ .text = "again", .turn_id = "mine" }, null));
    try awaitEvent(&turn, .text_delta);
    try s.interrupt("", null);
    const res = try turn.wait(arena.allocator(), testTimeout(5000), null);
    try std.testing.expectEqual(types.TurnStatus.interrupted, res.status);
    // The interrupted turn ends with an error item after its own items.
    const last = res.items[res.items.len - 1];
    try std.testing.expectEqual(types.ItemKind.@"error", last.kind);
    try std.testing.expectEqual(types.ItemStatus.cancelled, last.status);

    // wait never interrupts; run does when its timeout passes.
    var slow = try s.send(.{ .text = "a b c d e f g h" }, null);
    try std.testing.expectError(error.Timeout, slow.wait(arena.allocator(), testTimeout(30), null));
    try std.testing.expectEqual(types.TurnStatus.completed, (try slow.wait(arena.allocator(), testTimeout(5000), null)).status);
    try std.testing.expectError(error.Timeout, s.run(.{ .text = "a b c d e f g h", .turn_id = "ran" }, arena.allocator(), testTimeout(30), null));
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try s.wait("ran", arena.allocator(), testTimeout(5000), null)).status);
}

test "fake provider: failed turn emits an error item" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "please fail" }, arena.allocator(), .none, null);
    try std.testing.expectEqual(types.TurnStatus.failed, res.status);
    try std.testing.expectEqualStrings("fake_failure", res.@"error".?.code);
    try std.testing.expectEqual(@as(usize, 2), res.items.len);
    try std.testing.expectEqual(types.ItemKind.@"error", res.items[1].kind);
    try std.testing.expectEqualStrings("the prompt asked to fail", res.items[1].text);
}

test "fake provider: respond with a native answer to a dialog-style native request" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var turn = try s.send(.{ .text = "dialog" }, null);
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .native_request) continue;
        const req = ev.event.payload.native_request;
        try std.testing.expectEqualStrings("request_user_dialog", req.method);
        try std.testing.expect(std.mem.indexOf(u8, req.params.?.bytes, "fake_dialog") != null);
        try std.testing.expectError(error.InvalidAnswer, s.respond(req.id, .{ .permission = .{ .decision = .allow } }, null));
        try s.respond(req.id, .{ .native = .{ .result = .of("{\"behavior\":\"completed\",\"result\":{\"ok\":true}}") } }, null);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    const res = try turn.wait(arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("native result {\"behavior\":\"completed\",\"result\":{\"ok\":true}}", res.text);
}

test "fake provider: steered input is consumed or dropped" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Consumed at the next word: its own turn_started joins the running turn.
    var run = try s.send(.{ .text = "one two three four five six seven eight" }, null);
    try awaitEvent(&run, .text_delta);
    var steered = try s.send(.{ .text = "also this", .delivery = .steer }, null);
    var joined = false;
    while (steered.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload == .turn_started) {
            try std.testing.expectEqualStrings(run.id.slice(), ev.event.payload.turn_started.joined_turn_id);
            joined = true;
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    try std.testing.expect(joined);
    try std.testing.expectEqual(types.TurnStatus.completed, (try steered.wait(a, .none, null)).status);
    _ = try run.wait(a, .none, null);

    // Marked "drop" and interrupted first: dropped.
    var run2 = try s.send(.{ .text = "one two three four five six seven eight" }, null);
    try awaitEvent(&run2, .text_delta);
    const dropped = try s.send(.{ .text = "drop me", .delivery = .steer }, null);
    try s.interrupt(run2.id.slice(), null);
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Cancelled, dropped.wait(a, testTimeout(5000), &diag));
    try std.testing.expectEqualStrings("prompt_dropped", diag.info.?.code);
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try run2.wait(a, testTimeout(5000), null)).status);
}

test "fake provider: state mid-turn holds the partial reply and the last seq" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const prompt = "one two three four five six seven eight";

    var turn = try s.send(.{ .text = prompt }, null);
    var last_seq: u64 = 0;
    while (true) {
        const ev = try turn.nextEvent(testTimeout(5000));
        defer ev.destroy();
        try std.testing.expect(ev.event.seq > last_seq);
        last_seq = ev.event.seq;
        if (ev.event.payload == .text_delta) break;
    }
    const st = try s.state(arena.allocator());
    try std.testing.expect(st.seq >= last_seq);
    try std.testing.expectEqual(@as(usize, 1), st.items.len);
    try std.testing.expectEqual(types.ItemStatus.in_progress, st.items[0].status);
    try std.testing.expect(std.mem.startsWith(u8, prompt, st.items[0].text));
    try std.testing.expect(st.items[0].text.len > 0);
    // Events read afterwards come after the snapshot.
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.seq <= st.seq) continue;
        try std.testing.expect(ev.event.seq > last_seq);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
}

test "fake provider: turn timing, item usage, notice data, hook entries, and image file IDs" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var turn = try s.send(.{ .text = "notice hook image" }, null);
    var notice_data: []const u8 = "";
    var hook_entries: []const types.HookEntry = &.{};
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        switch (ev.event.payload) {
            .notice => |n| notice_data = try a.dupe(u8, n.data.?.bytes),
            .hook_run => |h| hook_entries = try kit.clone([]const types.HookEntry, a, h.entries),
            else => {},
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    try std.testing.expectEqualStrings("{\"fake\":true}", notice_data);
    try std.testing.expectEqual(@as(usize, 1), hook_entries.len);
    try std.testing.expectEqual(types.HookEntryKind.context, hook_entries[0].kind);
    try std.testing.expectEqualStrings("fake hook context", hook_entries[0].text);

    const res = try turn.wait(a, .none, null);
    try std.testing.expectEqual(@as(i64, 1), res.first_token_ms);
    var image_file_id: []const u8 = "";
    var reply_usage: ?types.Usage = null;
    for (res.items) |item| {
        if (item.tool) |tool| if (tool.images.len > 0) {
            image_file_id = tool.images[0].file_id;
        };
        if (item.kind == .assistant_message) reply_usage = item.usage;
    }
    try std.testing.expectEqualStrings("file-1", image_file_id);
    try std.testing.expectEqual(res.usage.output_tokens, reply_usage.?.output_tokens);
}

test "fake provider: dialog requests use the request_user_dialog method constant" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var turn = try s.send(.{ .text = "dialog" }, null);
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .native_request) continue;
        const req = ev.event.payload.native_request;
        try std.testing.expectEqualStrings(types.request_method.request_user_dialog, req.method);
        try s.respond(req.id, .{ .native = .{} }, null);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
}
