//! A live Pi RPC session ("pi --mode rpc"): process and command plumbing
//! and session bookkeeping. Startup is in launch.zig, input delivery
//! (queue, steer, interrupt) in input.zig, and the bridge channel in
//! bridge_events.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const kit = agent.providerkit;
const json = agent.json;
const JsonView = json.JsonView;
const RawJson = json.RawJson;
const Session = agent.Session;
const Id = agent.Id;
const Process = agent.providerkit.process.Process;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const eql = kit.eql;
const log = std.log.scoped(.agent);

const decode = @import("decode.zig");
const control = @import("control.zig");
const bridge_events = @import("bridge_events.zig");
const input = @import("input.zig");
const subagents = @import("subagents.zig");
const Translator = @import("translate.zig").Translator;
const options = @import("options.zig");
const Provider = @import("provider.zig").Provider;

const name = @import("root.zig").name;

/// Bounds the turns whose IDs rewind and fork_at_turn map to session
/// entries.
const max_remembered_turns = 1000;

pub const PiSession = struct {
    session: Session,
    provider: *Provider,
    gpa: Allocator,
    io: Io,
    /// Holds `cfg`, `opts`, and other startup values for the session's
    /// lifetime.
    cfg_arena: std.heap.ArenaAllocator,
    cfg: types.Config = .{},
    opts: options.SessionOptions = .{},
    /// The bridge's per-session token; empty without the bridge.
    token: []const u8 = "",
    /// Pi's names of `McpServer.approved_tools`.
    approved_mcp: []const []const u8 = &.{},
    proc: ?*Process = null,
    translator: Translator,
    /// Holds what the reader task handles for one output line; only that
    /// task uses it.
    line_arena: std.heap.ArenaAllocator,

    next_id: std.atomic.Value(u64) = .init(0),
    /// Set between Pi's compaction_start and compaction_end.
    compacting: std.atomic.Value(bool) = .init(false),
    /// The session's commands list the bridge's control command. The
    /// bridge registers it after its tool gate, so it also shows the gate
    /// is in place.
    bridge_loaded: std.atomic.Value(bool) = .init(false),
    /// The bridge reported that pi-subagents answers its RPC channels.
    subagents_rpc: std.atomic.Value(bool) = .init(false),
    closing: std.atomic.Value(bool) = .init(false),
    /// Set when the session closes; wakes timers.
    stopped: Io.Event = .unset,

    wait_mutex: Io.Mutex = .init,
    waiters: std.ArrayList(*Waiter) = .empty,
    exited: bool = false,

    /// Runs one steer at a time; the runtime tracks a single steer.
    steer_mutex: Io.Mutex = .init,

    /// Guards the fields below.
    mutex: Io.Mutex = .init,
    mode: []const u8 = "",
    model_provider: Id = .{},
    /// Whether the current model takes images; null when unknown.
    model_images: ?bool = null,
    /// allow_session grants by grant key.
    allowed: kit.StringSet = .{},
    /// Tool calls the gate refused, by tool call ID.
    denied: kit.StringSet = .{},
    /// Each turn's first user message timestamp, which locates the turn's
    /// session entry, and the entry once the bridge reported it.
    turn_entries: std.ArrayList(TurnEntry) = .empty,
    /// Prompts whose user message Pi has not echoed.
    echoes: std.ArrayList(PendingEcho) = .empty,
    /// Control commands waiting for the bridge's answer.
    controls: std.ArrayList(*bridge_events.ControlSlot) = .empty,
    /// The service tier the bridge applies; empty when none.
    service_tier: Id = .{},
    /// Each subagent task's session file.
    subagent_files: kit.OwnedMap([]const u8) = .{},
    /// Subagent and workflow tasks reported on the extension event bus.
    tasks: std.ArrayList(*subagents.TaskEntry) = .empty,
    /// Turns that asked for structured output.
    outputs: std.ArrayList(OutputRequest) = .empty,

    pub const vtable: agent.providerkit.SessionVTable = .{
        .send = input.send,
        .interrupt = input.interrupt,
        .respond = bridge_events.respond,
        .close = close,
        .destroy = destroy,
        .set_model = control.setModel,
        .set_effort = control.setEffort,
        .set_permission_mode = control.setPermissionMode,
        .set_title = control.setTitle,
        .compact = control.compact,
        .rewind = control.rewind,
        .stop_task = subagents.stopTask,
        .fork = control.fork,
        .call = control.call,
    };

    /// Without the bridge no subagent can be stopped.
    pub const vtable_without_bridge: agent.providerkit.SessionVTable = blk: {
        var v = vtable;
        v.stop_task = null;
        break :blk v;
    };

    pub fn of(session: *Session) *PiSession {
        return @fieldParentPtr("session", session);
    }

    pub fn rt(pi: *PiSession) *agent.providerkit.runtime.Runtime {
        return &pi.session.rt;
    }

    pub fn env(pi: *PiSession) agent.Env {
        return pi.session.rt.env;
    }

    pub fn bridgeDisabled(pi: *PiSession) bool {
        return pi.provider.options.disable_bridge or pi.opts.disable_bridge;
    }

    pub fn lock(pi: *PiSession) void {
        pi.mutex.lockUncancelable(pi.io);
    }

    pub fn unlock(pi: *PiSession) void {
        pi.mutex.unlock(pi.io);
    }

    pub fn permissionMode(pi: *PiSession) []const u8 {
        pi.lock();
        defer pi.unlock();
        return pi.mode;
    }

    /// The turn an interrupt was asked for (empty when none) and whether it
    /// is still pending on the turn's start.
    pub fn interrupting(pi: *PiSession) struct { Id, bool } {
        return pi.rt().interrupting();
    }

    /// Sets one field of the session info to a copy of `value`, announcing
    /// the change with `session_updated` when `announce` is set.
    pub fn setInfoField(
        pi: *PiSession,
        announce: bool,
        comptime field: std.meta.FieldEnum(types.SessionInfo),
        value: @FieldType(types.SessionInfo, @tagName(field)),
    ) Allocator.Error!void {
        const Change = struct {
            fn apply(new_value: @TypeOf(value), info: *types.SessionInfo, a: Allocator) Allocator.Error!void {
                @field(info, @tagName(field)) = try agent.providerkit.clone(@TypeOf(value), a, new_value);
            }
        };
        try pi.rt().updateInfo(value, announce, Change.apply);
    }

    /// Announces the session info with `session_updated`.
    pub fn announceInfo(pi: *PiSession) Allocator.Error!void {
        const Change = struct {
            fn apply(_: void, _: *types.SessionInfo, _: Allocator) Allocator.Error!void {}
        };
        try pi.rt().updateInfo({}, true, Change.apply);
    }

    // ------------------------------------------------------------ workers

    /// Runs `function(pi, args...)` as a task of the session. Close waits
    /// for every worker. Returns false when the session is closing or no
    /// task could start.
    pub fn spawn(pi: *PiSession, comptime function: anytype, args: anytype) bool {
        // A worker that starts while close stops Pi is still waited for.
        if (pi.closing.load(.acquire)) return false;
        pi.rt().spawn(function, .{pi} ++ args) catch return false;
        return true;
    }

    // ------------------------------------------------------------ commands

    pub fn newRequestId(pi: *PiSession) Id {
        var buf: [32]u8 = undefined;
        return .of(std.fmt.bufPrint(&buf, "req_{d}", .{pi.next_id.fetchAdd(1, .monotonic) + 1}) catch unreachable);
    }

    /// Sends RPC command `command_type` and returns its data. Waits until Pi
    /// answers or exits: once written, Pi runs the command whatever happens.
    pub fn command(pi: *PiSession, a: Allocator, command_type: []const u8, payload: anytype, diag: ?*Diagnostics) Error!JsonView {
        return pi.callOrdered(a, pi.newRequestId(), command_type, payload, null, 0, diag);
    }

    /// `command` that gives up after `timeout_ms`.
    pub fn commandTimeout(pi: *PiSession, a: Allocator, command_type: []const u8, payload: anytype, timeout_ms: i64, diag: ?*Diagnostics) Error!JsonView {
        return pi.callOrdered(a, pi.newRequestId(), command_type, payload, null, timeout_ms, diag);
    }

    /// Sends command `command_type` with request ID `id` and waits for its
    /// response (up to `timeout_ms` when positive). `reply`, when set, runs
    /// on the reader task before any later line is handled; it must not
    /// block.
    pub fn callOrdered(pi: *PiSession, a: Allocator, id: Id, command_type: []const u8, payload: anytype, reply: ?Reply, timeout_ms: i64, diag: ?*Diagnostics) Error!JsonView {
        try pi.rt().ensureOpen(diag);
        const proc = pi.proc orelse return errors.fail(diag, .closed, "pi: no process", .{});
        const line = try encodeCommand(a, id.slice(), command_type, payload, diag);
        var waiter: Waiter = .{ .id = id, .reply = reply };
        pi.wait_mutex.lockUncancelable(pi.io);
        if (pi.exited) {
            pi.wait_mutex.unlock(pi.io);
            return pi.exitError(a, diag);
        }
        try pi.waiters.append(pi.gpa, &waiter);
        pi.wait_mutex.unlock(pi.io);
        defer {
            pi.wait_mutex.lockUncancelable(pi.io);
            for (pi.waiters.items, 0..) |x, i| if (x == &waiter) {
                _ = pi.waiters.swapRemove(i);
                break;
            };
            pi.wait_mutex.unlock(pi.io);
            if (waiter.line) |l| pi.gpa.free(l);
        }
        try proc.writeLine(line, diag);
        if (timeout_ms > 0) {
            if (!kit.waitEvent(pi.io, &waiter.done, timeout_ms))
                return errors.fail(diag, .timeout, "pi: {s}: no answer within {d} ms", .{ command_type, timeout_ms });
        } else waiter.done.waitUncancelable(pi.io);
        // Set under the lock before the event.
        const got = waiter.line orelse return pi.exitError(a, diag);
        const response = JsonView.parseBytes(a, try a.dupe(u8, got));
        if (!response.flag("success")) return errors.failWith(diag, .{
            .kind = .protocol,
            .message = try std.fmt.allocPrint(a, "pi: {s}: {s}", .{ command_type, response.str("error") }),
            .code = command_type,
        });
        return response.get("data");
    }

    fn exitError(pi: *PiSession, a: Allocator, diag: ?*Diagnostics) Error {
        if (pi.proc) |proc| if (proc.hasExited()) return errors.failWith(diag, try proc.exitInfo(a));
        return pi.rt().closedError(diag);
    }

    pub fn writeLine(pi: *PiSession, line: []const u8, diag: ?*Diagnostics) Error!void {
        const proc = pi.proc orelse return errors.fail(diag, .closed, "pi: no process", .{});
        return proc.writeLine(line, diag);
    }

    /// Answers extension UI request `id` with the fields of `fields`.
    pub fn uiRespond(pi: *PiSession, id: []const u8, fields: anytype, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(pi.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var message: json.ObjectBuilder = .init(a);
        try message.str("type", "extension_ui_response");
        try message.str("id", id);
        try message.putAll(try paramFields(a, fields, diag));
        return pi.writeLine(try json.encodeValue(a, message.value()), diag);
    }

    /// Answers a bridge request with the JSON of `value`.
    pub fn bridgeReply(pi: *PiSession, ui_id: []const u8, value: anytype, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(pi.gpa);
        defer arena.deinit();
        const text = if (@TypeOf(value) == RawJson) value.bytes else (RawJson.encode(arena.allocator(), value) catch return error.OutOfMemory).bytes;
        return pi.uiRespond(ui_id, .{ .value = text }, diag);
    }

    // ------------------------------------------------------------ process

    pub fn onLine(context: *anyopaque, line: []const u8) void {
        const pi: *PiSession = @ptrCast(@alignCast(context));
        defer _ = pi.line_arena.reset(.retain_capacity);
        pi.handleLine(pi.line_arena.allocator(), line) catch |e| log.warn("pi: handling output failed: {t}", .{e});
    }

    fn handleLine(pi: *PiSession, a: Allocator, line: []const u8) !void {
        const message = JsonView.parseBytes(a, line);
        if (message.object() == null) {
            log.warn("pi: ignoring malformed output", .{});
            return;
        }
        const message_type = message.str("type");
        if (eql(message_type, "response")) {
            const id = message.str("id");
            const success = message.flag("success");
            pi.wait_mutex.lockUncancelable(pi.io);
            const found = for (pi.waiters.items) |waiter| {
                if (waiter.id.eql(id)) break waiter;
            } else null;
            if (found) |waiter| {
                if (waiter.reply) |reply| reply.function(reply.context, success, message);
                if (waiter.line == null) waiter.line = try pi.gpa.dupe(u8, line);
                waiter.done.set(pi.io);
            }
            pi.wait_mutex.unlock(pi.io);
            if (found == null and !success) {
                pi.rt().emit(.{ .raw = .of(line), .payload = .{ .notice = .{ .level = .@"error", .code = message.str("command"), .message = message.str("error") } } });
            }
        } else if (eql(message_type, "extension_ui_request")) {
            try bridge_events.extensionUi(pi, a, message, line);
        } else {
            try pi.translator.handle(a, message_type, message, line);
        }
    }

    /// Ends the session when Pi exits. An exit while nothing was in flight
    /// (no turn, queued input, command, compaction, or subagent) is an idle
    /// exit, such as an extension shutting Pi down, and ends the session as
    /// stopped rather than failed.
    pub fn onExit(context: *anyopaque, err: ?types.ErrorInfo) void {
        const pi: *PiSession = @ptrCast(@alignCast(context));
        pi.wait_mutex.lockUncancelable(pi.io);
        pi.exited = true;
        const commands_waiting = pi.waiters.items.len > 0;
        for (pi.waiters.items) |waiter| waiter.done.set(pi.io);
        pi.wait_mutex.unlock(pi.io);
        pi.lock();
        const tasks_running = pi.tasks.items.len > 0;
        pi.unlock();
        const idle = pi.rt().idle() and !commands_waiting and !tasks_running and !pi.compacting.load(.acquire);
        pi.rt().finish(if (pi.closing.load(.acquire) or idle) null else err);
    }

    pub fn onTap(context: *anyopaque, sent: bool, line: []const u8) void {
        const pi: *PiSession = @ptrCast(@alignCast(context));
        pi.rt().tap(if (sent) .send else .receive, line);
    }

    // ------------------------------------------------------------ bookkeeping

    /// Forgets the session entries of earlier turns.
    pub fn forgetTurns(pi: *PiSession) void {
        pi.lock();
        defer pi.unlock();
        pi.turn_entries.clearRetainingCapacity();
    }

    /// Records the first user message of turn `turn`; returns whether it is
    /// the turn's first.
    pub fn recordTurnStamp(pi: *PiSession, turn: []const u8, stamp: i64) Allocator.Error!bool {
        pi.lock();
        defer pi.unlock();
        for (pi.turn_entries.items) |entry| if (entry.turn.eql(turn)) return false;
        if (pi.turn_entries.items.len >= max_remembered_turns) _ = pi.turn_entries.orderedRemove(0);
        try pi.turn_entries.append(pi.gpa, .{ .turn = .of(turn), .stamp = stamp });
        return true;
    }

    pub fn recordTurnEntry(pi: *PiSession, turn: []const u8, entry_id: []const u8) void {
        pi.lock();
        defer pi.unlock();
        for (pi.turn_entries.items) |*entry| if (entry.turn.eql(turn)) {
            entry.entry = .of(entry_id);
        };
    }

    pub fn takeDenied(pi: *PiSession, call_id: []const u8) bool {
        pi.lock();
        defer pi.unlock();
        return pi.denied.take(pi.gpa, call_id) != null;
    }

    /// Forgets turn `id`'s output request; returns whether it had one and
    /// whether its schema was wrapped.
    pub fn takeOutput(pi: *PiSession, id: []const u8) struct { bool, bool } {
        pi.lock();
        defer pi.unlock();
        for (pi.outputs.items, 0..) |request, i| if (request.id.eql(id)) {
            _ = pi.outputs.swapRemove(i);
            return .{ true, request.wrapped };
        };
        return .{ false, false };
    }

    /// Remembers turn `turn_id` and its `client_id` (`Input.turn_id`, empty
    /// when the library chose the ID) for the user message Pi echoes for
    /// prompt `message`, which carries no structured output line: the
    /// bridge strips it before Pi records the message.
    pub fn expectEcho(pi: *PiSession, turn_id: []const u8, client_id: []const u8, message: []const u8) Allocator.Error!void {
        var text = message;
        if (pi.token.len > 0) {
            var buf: [256]u8 = undefined;
            const marker = std.fmt.bufPrint(&buf, "\n{s}:output:", .{pi.token}) catch "";
            if (marker.len > 0) if (std.mem.lastIndexOf(u8, text, marker)) |i| {
                text = text[0..i];
            };
        }
        pi.lock();
        defer pi.unlock();
        // Prompts Pi rewrites, such as skills, are never matched; keep the
        // list short.
        if (pi.echoes.items.len >= 16) pi.echoes.orderedRemove(0).deinit(pi.gpa);
        const owned_text = try pi.gpa.dupe(u8, text);
        const owned_id = pi.gpa.dupe(u8, client_id) catch |e| {
            pi.gpa.free(owned_text);
            return e;
        };
        const pending: PendingEcho = .{ .text = owned_text, .client_id = owned_id, .turn_id = .of(turn_id) };
        pi.echoes.append(pi.gpa, pending) catch |e| {
            pending.deinit(pi.gpa);
            return e;
        };
    }

    pub fn dropEcho(pi: *PiSession, turn_id: []const u8) void {
        pi.lock();
        defer pi.unlock();
        var i: usize = 0;
        while (i < pi.echoes.items.len) {
            if (pi.echoes.items[i].turn_id.eql(turn_id)) pi.echoes.orderedRemove(i).deinit(pi.gpa) else i += 1;
        }
    }

    pub fn clearEchoes(pi: *PiSession) void {
        pi.lock();
        defer pi.unlock();
        for (pi.echoes.items) |pending| pending.deinit(pi.gpa);
        pi.echoes.clearRetainingCapacity();
    }

    /// The turn and client ID of the pending prompt whose text is `text`,
    /// the client ID copied into `a`, and forgets it. Both are empty when
    /// no prompt matches.
    pub fn takeEcho(pi: *PiSession, a: Allocator, text: []const u8) Allocator.Error!struct { turn_id: Id, client_id: []const u8 } {
        pi.lock();
        defer pi.unlock();
        // Pi appends hints, such as image resizing notes, on lines after the
        // prompt.
        for (pi.echoes.items, 0..) |pending, i| {
            if (eql(text, pending.text) or (std.mem.startsWith(u8, text, pending.text) and text.len > pending.text.len and text[pending.text.len] == '\n')) {
                const out = try a.dupe(u8, pending.client_id);
                const turn_id = pending.turn_id;
                pi.echoes.orderedRemove(i).deinit(pi.gpa);
                return .{ .turn_id = turn_id, .client_id = out };
            }
        }
        return .{ .turn_id = .{}, .client_id = "" };
    }

    pub fn addSubagentFiles(pi: *PiSession, files: []const decode.SubagentFile) Allocator.Error!void {
        if (files.len == 0) return;
        pi.lock();
        defer pi.unlock();
        for (files) |file| try pi.subagent_files.putCopy(pi.gpa, file.task_id, file.path);
    }

    /// Refuses a mode that gates tool calls unless the bridge, whose gate
    /// enforces it, is loaded.
    pub fn checkGate(pi: *PiSession, mode: []const u8, diag: ?*Diagnostics) Error!void {
        if (gatesNothing(mode) or pi.bridge_loaded.load(.acquire)) return;
        return errors.fail(diag, .unsupported, "pi: the bridge extension did not load, so permission mode {s} cannot be enforced", .{mode});
    }
};

// ---------------------------------------------------------------- types

pub const Reply = struct {
    context: *anyopaque,
    /// Runs on the reader task with the response message.
    function: *const fn (context: *anyopaque, success: bool, response: JsonView) void,
};

const Waiter = struct {
    id: Id,
    done: Io.Event = .unset,
    /// The response line, owned by the session's allocator.
    line: ?[]u8 = null,
    reply: ?Reply = null,
};

const TurnEntry = struct { turn: Id, stamp: i64, entry: Id = .{} };

const OutputRequest = struct { id: Id, wrapped: bool };

const PendingEcho = struct {
    text: []u8,
    client_id: []u8,
    turn_id: Id,
    fn deinit(pending: PendingEcho, gpa: Allocator) void {
        gpa.free(pending.text);
        gpa.free(pending.client_id);
    }
};

// ---------------------------------------------------------------- helpers

pub fn gatesNothing(mode: []const u8) bool {
    return mode.len == 0 or eql(mode, types.permission_mode.bypass);
}

/// The fields of command parameters `params`, a struct or a RawJson holding
/// an object. A RawJson's "id" and "type" are dropped: the command sets them.
fn paramFields(a: Allocator, params: anytype, diag: ?*Diagnostics) Error!std.json.ObjectMap {
    const T = @TypeOf(params);
    if (T == RawJson or T == ?RawJson) {
        const optional: ?RawJson = params;
        const raw = optional orelse return .empty;
        if (raw.bytes.len == 0 or eql(raw.bytes, "null")) return .empty;
        const parsed = json.parseValue(a, raw.bytes) orelse
            return errors.fail(diag, .invalid_params, "pi: command params are not valid JSON", .{});
        if (parsed != .object) return errors.fail(diag, .invalid_params, "pi: command params must be a JSON object", .{});
        var fields = parsed.object;
        _ = fields.orderedRemove("id");
        _ = fields.orderedRemove("type");
        return fields;
    }
    // An empty literal `.{}` encodes as an array and means no fields.
    const value = try json.toValue(a, params);
    return if (value == .object) value.object else .empty;
}

fn encodeCommand(a: Allocator, id: []const u8, command_type: []const u8, payload: anytype, diag: ?*Diagnostics) Error![]const u8 {
    var message: json.ObjectBuilder = .init(a);
    try message.str("id", id);
    try message.str("type", command_type);
    try message.putAll(try paramFields(a, payload, diag));
    return json.encodeValue(a, message.value());
}

// ---------------------------------------------------------------- vtable

/// Stops Pi, waits for its exit and for every worker.
fn close(session: *Session) void {
    const pi = PiSession.of(session);
    if (pi.closing.swap(true, .acq_rel)) return;
    pi.stopped.set(pi.io);
    // Pi's exit fails the commands workers wait for, so they can end.
    if (pi.proc) |proc| proc.stop(pi.provider.shutdownGraceMs());
    pi.rt().finish(null);
    pi.rt().closeTasks();
}

fn destroy(session: *Session) void {
    const pi = PiSession.of(session);
    const gpa = pi.gpa;
    if (pi.proc) |proc| proc.destroy();
    pi.translator.deinit();
    pi.waiters.deinit(gpa);
    pi.allowed.deinit(gpa);
    pi.denied.deinit(gpa);
    pi.turn_entries.deinit(gpa);
    for (pi.echoes.items) |pending| pending.deinit(gpa);
    pi.echoes.deinit(gpa);
    pi.controls.deinit(gpa);
    pi.subagent_files.deinit(gpa);
    for (pi.tasks.items) |task_entry| task_entry.destroy(gpa);
    pi.tasks.deinit(gpa);
    pi.outputs.deinit(gpa);
    pi.cfg_arena.deinit();
    pi.line_arena.deinit();
    gpa.destroy(pi);
}

test "commands encode as one object with the id and type first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const no_images: ?[]const input.Image = null;
    try std.testing.expectEqualStrings("{\"id\":\"r1\",\"type\":\"get_state\"}", try encodeCommand(a, "r1", "get_state", .{}, null));
    try std.testing.expectEqualStrings(
        "{\"id\":\"r1\",\"type\":\"prompt\",\"message\":\"hi\"}",
        try encodeCommand(a, "r1", "prompt", .{ .message = "hi", .images = no_images }, null),
    );
    const params: ?RawJson = .of("{\"id\":\"x\",\"type\":\"y\",\"entryId\":\"e\"}");
    try std.testing.expectEqualStrings("{\"id\":\"r1\",\"type\":\"fork\",\"entryId\":\"e\"}", try encodeCommand(a, "r1", "fork", params, null));
    const none: ?RawJson = null;
    try std.testing.expectEqualStrings("{\"id\":\"r1\",\"type\":\"fork\"}", try encodeCommand(a, "r1", "fork", none, null));
    try std.testing.expectError(error.InvalidParams, encodeCommand(a, "r1", "fork", RawJson.of("[1]"), null));
}
