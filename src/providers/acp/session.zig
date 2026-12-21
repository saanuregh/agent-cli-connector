//! A live ACP session: turns through the runtime's queue, the agent's
//! messages, turn ends, setters, `call`, and close. Start-up is in
//! launch.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Session = agent.Session;
const Id = agent.Id;
const log = std.log.scoped(.agent);

const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const config = @import("config.zig");
const turn_end = @import("turn_end.zig");
const turn_timers = @import("turn_timers.zig");
const translate = @import("translate.zig");
const options = @import("options.zig");
const process_rpc = kit.process_rpc;
const requests = @import("requests.zig");
const client_terminals = @import("client_terminals.zig");
const Connection = process_rpc.Connection;
const Provider = @import("provider.zig").Provider;

const name = @import("root.zig").name;

/// The host or agent turn in progress.
pub const Turn = struct {
    id: Id,
    /// `Input.turn_id` of a host turn; empty when the library chose it.
    client_id: Id = .{},
    state: turn_end.TurnState = .{},
    /// The turn's tokens, from the v1 prompt result or the v2 idle state.
    usage: types.Usage = .{},
    clocks: turn_timers.Clocks = .{},
    /// A session/cancel sent during the turn is resent once, on the first
    /// activity after it, in case the agent dropped it.
    cancel: enum { none, sent, resent } = .none,

    /// A v1 turn the agent started, without a prompt.
    pub fn quietEnds(t: Turn, gen: model.Generation) bool {
        return gen == .v1 and t.state.from_agent;
    }
};

pub const AcpSession = struct {
    session: Session,
    provider: *Provider,
    gpa: Allocator,
    io: Io,
    /// Holds `cfg`, `opts`, `agent`, and `session_id` for the session's
    /// lifetime.
    cfg_arena: std.heap.ArenaAllocator,
    cfg: types.Config = .{},
    opts: options.SessionOptions = .{},
    conn: ?*Connection = null,
    agent: model.Agent = .{},
    session_id: []const u8 = "",
    /// `start` finished: closing then also closes the agent's session.
    started: bool = false,
    closing: std.atomic.Value(bool) = .init(false),
    /// A v1 session/load replays the history before its result; the
    /// replayed messages stay out of the event stream.
    replaying: std.atomic.Value(bool) = .init(false),

    /// Guards the translator and the turn, which the reader task and
    /// callers both change.
    mutex: Io.Mutex = .init,
    translator: translate.TranslateState,
    /// The real paths client fs and terminals stay inside, resolved at
    /// start when either is on.
    roots: []const []const u8 = &.{},
    terminals: client_terminals.Terminals = .{},
    turn: ?Turn = null,
    /// Counts the turns opened, telling their timers apart.
    turn_generation: u64 = 0,
    /// Host sends in flight; no agent turn opens meanwhile.
    sends: u32 = 0,
    muted: ?turn_timers.Muted = null,
    /// Client fs and terminal requests and host tool calls being served;
    /// the turn's timers pause meanwhile.
    host_work: std.atomic.Value(u32) = .init(0),
    /// Serves the host tools to the agent's relay; set at start when the
    /// session serves tools (launch.zig).
    tools_listener: ?*agent.tool_relay.Listener = null,

    pub const vtable: kit.SessionVTable = .{
        .send = send,
        .interrupt = interrupt,
        .respond = requests.respond,
        .close = close,
        .destroy = destroy,
        .set_model = setModel,
        .set_effort = setEffort,
        .set_permission_mode = setPermissionMode,
        .call = call,
    };

    pub fn of(session: *Session) *AcpSession {
        return @fieldParentPtr("session", session);
    }

    pub fn rt(acp: *AcpSession) *kit.runtime.Runtime {
        return &acp.session.rt;
    }

    pub fn lock(acp: *AcpSession) void {
        acp.mutex.lockUncancelable(acp.io);
    }

    pub fn unlock(acp: *AcpSession) void {
        acp.mutex.unlock(acp.io);
    }

    /// Sends request `method` and returns its result. An error answer
    /// fails with `protocol`, named after the method; `-32000` gets the
    /// code `auth_required`.
    pub fn rpc(acp: *AcpSession, method: []const u8, params: ?RawJson, timeout_ms: i64, a: Allocator, diag: ?*Diagnostics) Error!RawJson {
        const conn = acp.conn orelse return errors.fail(diag, .closed, "acp: no agent process", .{});
        return @import("launch.zig").rpc(conn, method, params, timeout_ms, a, diag);
    }

    /// `{"sessionId": ...}` and the fields of `extra`.
    pub fn sessionParams(acp: *AcpSession, a: Allocator, extra: anytype) Error!RawJson {
        var params: ObjectBuilder = .init(a);
        try params.str("sessionId", acp.session_id);
        const fields = try agent.json.toValue(a, extra);
        if (fields == .object) try params.putAll(fields.object);
        return params.toRaw();
    }

    /// Records an interrupt of the running turn when it is `want` (any
    /// when empty) and tells the agent: session/cancel, unless the prompt
    /// is still being written (`startTurn` sends it then), and the pending
    /// permissions and elicitations answered cancelled. A v1 turn the agent
    /// started ends interrupted at once, as no prompt answer would end it,
    /// and its late output is muted (`turn_timers.Muted`). Returns the
    /// turn, empty when none runs.
    pub fn beginInterrupt(acp: *AcpSession, want: []const u8) Id {
        const active, const starting = acp.rt().requestInterrupt(want);
        if (active.isEmpty()) return active;
        if (!starting) acp.sendCancel();
        requests.cancelPending(acp);
        acp.lock();
        defer acp.unlock();
        turn_timers.interruptAgentTurnLocked(acp, active);
        return active;
    }

    /// Tells the agent to stop the running turn, and marks the cancel for
    /// one resend. Call without the lock.
    pub fn sendCancel(acp: *AcpSession) void {
        {
            acp.lock();
            defer acp.unlock();
            if (acp.turn) |*t| t.cancel = .sent;
        }
        acp.notifyCancel();
    }

    fn notifyCancel(acp: *AcpSession) void {
        var arena: std.heap.ArenaAllocator = .init(acp.gpa);
        defer arena.deinit();
        var diag: Diagnostics = .{};
        const conn = acp.conn orelse return;
        const params = acp.sessionParams(arena.allocator(), .{}) catch return log.err("acp: out of memory: session/cancel not sent", .{});
        conn.notify("session/cancel", params, &diag) catch |e|
            log.warn("acp: sending session/cancel failed: {s}", .{Diagnostics.of(&diag, e).message});
    }

    // ------------------------------------------------------------ events

    /// Emits translator payloads; a `session_updated` merges its fields
    /// into the session info (see translate.zig). Call with the lock held.
    pub fn emitLocked(acp: *AcpSession, payloads: []const types.Event.Payload, raw: ?RawJson) void {
        for (payloads) |p| switch (p) {
            .session_updated => |u| acp.rt().updateInfo(u.info, true, mergeInfo) catch
                log.err("acp: out of memory: session info not updated", .{}),
            else => acp.rt().emit(.{ .payload = p, .raw = raw }),
        };
    }

    fn mergeInfo(from: types.SessionInfo, info: *types.SessionInfo, a: Allocator) Allocator.Error!void {
        info.model = try a.dupe(u8, from.model);
        info.effort = try a.dupe(u8, from.effort);
        info.permission_mode = try a.dupe(u8, from.permission_mode);
        info.title = try a.dupe(u8, from.title);
        info.commands = try kit.clone([]const types.SlashCommand, a, from.commands);
    }

    /// Replaces the config options with `list` and announces them.
    pub fn takeOptions(acp: *AcpSession, a: Allocator, list: []const model.ConfigOption) Allocator.Error!void {
        acp.lock();
        defer acp.unlock();
        acp.emitLocked(try translate.replaceOptions(a, &acp.translator, list), null);
    }

    /// A copy of the config options.
    pub fn currentOptions(acp: *AcpSession, a: Allocator) Allocator.Error![]const model.ConfigOption {
        acp.lock();
        defer acp.unlock();
        return kit.clone([]const model.ConfigOption, a, acp.translator.options);
    }

    // ------------------------------------------------------------ setters

    /// Sets the option of `category` to `value` and records the options the
    /// agent reports back, or the new value when it reports none.
    pub fn setOption(acp: *AcpSession, category: model.Category, value: []const u8, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(acp.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const current = try acp.currentOptions(a);
        const req = try config.setterRequest(a, acp.agent.generation, acp.session_id, current, category, value, diag);
        const result = JsonView.parseBytes(a, (try acp.rpc(req.method, req.params, 0, a, diag)).bytes);
        if (try acp.reportedOptions(a, result)) |list| return acp.takeOptions(a, list);
        const option = config.find(current, category).?;
        try acp.takeOptions(a, try config.withCurrent(a, current, option.id, value));
    }

    /// The options a result carries, or null.
    fn reportedOptions(acp: *AcpSession, a: Allocator, result: JsonView) Allocator.Error!?[]const model.ConfigOption {
        const list = result.get("configOptions");
        const value = list.v orelse return null;
        if (value != .array) return null;
        return try decode.configOptions(a, acp.agent.generation, list);
    }

    // ------------------------------------------------------------ turns

    /// Starts input as turn `id`, which holds the running slot: writes
    /// session/prompt and returns; the answer and updates end the turn.
    fn startTurn(acp: *AcpSession, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(acp.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const turn_options = try kit.options(options.TurnOptions, a, name, in.provider_options, diag);
        if (in.model.len > 0) try acp.setOption(.model, in.model, diag);
        if (in.effort.len > 0) try acp.setOption(.thought_level, in.effort, diag);
        const params = try encode.promptParams(a, acp.agent, acp.session_id, try acp.resolvedInput(a, in, diag), turn_options.extra_prompt_params, diag);
        const conn = acp.conn orelse return errors.fail(diag, .closed, "acp: no agent process", .{});
        {
            acp.lock();
            defer acp.unlock();
            const turn = turn_timers.openTurnLocked(acp, .{ .id = .of(id), .client_id = .of(in.turn_id) });
            // Marked before the write: the agent's answer may be read
            // before the write returns.
            _ = turn_end.step(acp.agent.generation, &turn.state, .prompt_written);
            acp.rt().emit(.{ .turn_id = id, .payload = .{ .turn_started = .{} } });
            acp.rt().emit(.{ .turn_id = id, .payload = .{ .status_changed = .{ .status = .running } } });
        }
        conn.request("session/prompt", params, .{ .context = acp, .run = onPromptAnswer }, diag) catch |e| {
            acp.lock();
            defer acp.unlock();
            acp.turn = null;
            acp.rt().emit(.{ .turn_id = id, .payload = .{ .status_changed = .{ .status = .idle } } });
            return e;
        };
        // An interrupt asked for while the prompt was being written.
        if (acp.rt().accepted(id, "")) acp.sendCancel();
    }

    /// `in` with image bytes read and file paths made absolute.
    fn resolvedInput(acp: *AcpSession, a: Allocator, in: types.Input, diag: ?*Diagnostics) Error!types.Input {
        const parts = try a.dupe(types.Part, try in.allParts(a));
        for (parts) |*part| switch (part.type) {
            .image => if (part.data.len == 0) {
                const read = try kit.readPart(acp.rt().env, a, part.*, diag);
                part.data = read.data;
                part.media_type = read.media_type;
            },
            .file => if (part.path.len > 0 and !std.fs.path.isAbsolute(part.path)) {
                part.path = try std.fs.path.join(a, &.{ acp.cfg.cwd, part.path });
            },
            .text, .skill, .mention => {},
        };
        var out = in;
        out.text = "";
        out.parts = parts;
        return out;
    }

    fn onPromptAnswer(context: *anyopaque, a: Allocator, answer: process_rpc.Answer) void {
        const acp: *AcpSession = @ptrCast(@alignCast(context));
        acp.lock();
        defer acp.unlock();
        const turn = if (acp.turn) |*t| t else return;
        turn.clocks.message_ms = turn_timers.nowMs(acp.io);
        const gen = acp.agent.generation;
        const signal: turn_end.Signal = switch (answer) {
            // The exit ends the session and its turn.
            .closed => return,
            .rpc_error => |e| .{ .prompt_error = .{ .code = e.code, .message = e.message, .data = e.data } },
            .result => |result| blk: {
                // Without the result the turn could never end, so it fails.
                const prompt = decode.promptResult(a, gen, result) catch {
                    acp.lost("the prompt result");
                    return turn_timers.endTurnLocked(acp, a, .{ .status = .failed, .@"error" = .{ .kind = .internal, .message = "acp: out of memory reading the prompt result" } });
                };
                // The ID only links the user message to the turn; the turn goes on without it.
                if (prompt.message_id.len > 0) acp.translator.setPrompt(prompt.message_id, turn.client_id.slice()) catch
                    acp.lost("the prompt's message ID");
                if (prompt.usage) |u| turn.usage = u;
                break :blk .{ .prompt_result = prompt.stop };
            },
        };
        if (turn_end.step(gen, &turn.state, signal)) |outcome| turn_timers.endTurnLocked(acp, a, outcome);
    }

    pub fn lost(acp: *AcpSession, what: []const u8) void {
        log.err("acp: out of memory: {s} lost", .{what});
        acp.rt().emit(.{ .payload = .{ .notice = .{ .level = .@"error", .message = "acp: out of memory: an agent message was lost" } } });
    }

    /// A v2 state update: starts a turn the agent began on its own, and
    /// feeds the turn end. While a host turn starts, before its prompt is
    /// written, the agent's states are ignored: that turn ends by its own
    /// prompt.
    fn stateLocked(acp: *AcpSession, a: Allocator, state: model.State, stop: ?model.Stop, usage: ?types.Usage) void {
        const gen = acp.agent.generation;
        if (gen == .v1) return;
        const active = state == .running or state == .requires_action;
        if (acp.turn == null) {
            if (!active) return;
            turn_timers.closeLooseMessageLocked(acp);
            const id, const starting = acp.rt().runStarted("");
            if (starting) return;
            // No prompt: the next idle after this activity ends the turn.
            turn_timers.startAgentTurnLocked(acp, id);
        }
        const turn = &acp.turn.?;
        if (active) acp.rt().emit(.{ .turn_id = turn.id.slice(), .payload = .{ .status_changed = .{ .status = if (state == .requires_action) .waiting else .running } } });
        // Only an idle that ends the work reports the turn's tokens; a
        // repeated one may carry an earlier turn's.
        if (state == .idle and turn.state.active) if (usage) |u| {
            turn.usage = u;
        };
        const signal: turn_end.Signal = if (state == .idle) .{ .state_idle = stop } else .{ .state = state };
        if (turn_end.step(gen, &turn.state, signal)) |outcome| turn_timers.endTurnLocked(acp, a, outcome);
    }

    // ------------------------------------------------------------ incoming

    pub fn onNotification(context: *anyopaque, a: Allocator, method: []const u8, params: JsonView, line: []const u8) void {
        const acp: *AcpSession = @ptrCast(@alignCast(context));
        turn_timers.heard(acp);
        if (std.mem.eql(u8, method, "$/cancel_request")) return requests.cancelRequested(acp, a, params);
        if (std.mem.eql(u8, method, "elicitation/complete") or std.mem.eql(u8, method, "session/elicitation/complete"))
            return acp.elicitationComplete(a, params, line);
        if (!std.mem.eql(u8, method, "session/update")) return acp.native(a, method, params);
        const sid = params.str("sessionId");
        if (acp.session_id.len > 0 and sid.len > 0 and !std.mem.eql(u8, sid, acp.session_id)) return acp.native(a, method, params);
        var diag: Diagnostics = .{};
        const update = decode.update(a, acp.agent.generation, params, &diag) catch |e| {
            const info = Diagnostics.of(&diag, e);
            log.warn("acp: ignoring a session/update: {s}", .{info.message});
            acp.rt().emit(.{ .raw = .of(line), .payload = .{ .notice = .{ .level = .warning, .message = info.message } } });
            return;
        };
        if (acp.replaying.load(.acquire) and !sessionLevel(update)) return;
        const raw = params.get("update").raw(a) catch return acp.lost("an update");
        if (acp.updateLocked(a, update, raw)) acp.notifyCancel();
    }

    /// Applies an update; returns whether to resend session/cancel.
    fn updateLocked(acp: *AcpSession, a: Allocator, update: model.Update, raw: ?RawJson) bool {
        acp.lock();
        defer acp.unlock();
        switch (update) {
            .state => |s| acp.stateLocked(a, s.state, s.stop, s.usage),
            else => {
                if (turn_timers.opensTurn(update)) turn_timers.openAgentTurnLocked(acp);
                const payloads = translate.apply(a, &acp.translator, update, raw) catch {
                    acp.lost("an update");
                    return false;
                };
                acp.emitLocked(payloads, raw);
            },
        }
        return turn_timers.activityLocked(acp, update);
    }

    /// A URL elicitation the agent says is complete: a notice, as Claude
    /// reports one.
    fn elicitationComplete(acp: *AcpSession, a: Allocator, params: JsonView, line: []const u8) void {
        const text = std.fmt.allocPrint(a, "elicitation {s} completed", .{params.str("elicitationId")}) catch return acp.lost("an elicitation/complete");
        acp.rt().emit(.{ .raw = .of(line), .payload = .{ .notice = .{ .level = .info, .code = types.notice_code.elicitation_complete, .message = text } } });
    }

    fn native(acp: *AcpSession, a: Allocator, method: []const u8, params: JsonView) void {
        const data = params.raw(a) catch return acp.lost("a notification");
        acp.rt().emit(.{ .payload = .{ .native = .{ .name = method, .data = data } } });
    }

    pub fn onRequest(context: *anyopaque, a: Allocator, id: RawJson, method: []const u8, params: JsonView, line: []const u8) void {
        const acp: *AcpSession = @ptrCast(@alignCast(context));
        turn_timers.heard(acp);
        requests.handle(acp, a, id, method, params, line);
    }

    pub fn onExit(context: *anyopaque, err: ?types.ErrorInfo) void {
        const acp: *AcpSession = @ptrCast(@alignCast(context));
        acp.rt().finish(if (acp.closing.load(.acquire)) null else err);
    }

    pub fn onTap(context: *anyopaque, sent: bool, line: []const u8) void {
        const acp: *AcpSession = @ptrCast(@alignCast(context));
        acp.rt().tap(if (sent) .send else .receive, line);
    }
};

/// Updates that change the session rather than a turn's transcript.
fn sessionLevel(u: model.Update) bool {
    return switch (u) {
        .commands, .config_options, .mode, .session_info, .usage => true,
        else => false,
    };
}

// ---------------------------------------------------------------- vtable

fn send(session: *Session, in: types.Input, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    const acp = AcpSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if ((try in.allParts(a)).len == 0) return errors.fail(diag, .invalid_params, "acp: input has no content", .{});
    _ = try kit.options(options.TurnOptions, a, name, in.provider_options, diag);
    turn_timers.beginSend(acp);
    defer turn_timers.endSend(acp);
    return acp.rt().submit(turn_id, in, diag, Delivery{ .acp = acp });
}

/// How `Runtime.submit` delivers input. ACP has no steering, so steered
/// input waits in the queue.
const Delivery = struct {
    acp: *AcpSession,

    pub fn start(d: Delivery, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
        return d.acp.startTurn(id, in, diag);
    }

    pub fn steer(d: Delivery, id: []const u8, in: types.Input, _: []const u8, diag: ?*Diagnostics) Error!void {
        return d.acp.rt().enqueue(id, in, .{}, diag);
    }

    pub fn canSteer(_: Delivery, _: []const u8, _: types.Input) bool {
        return false;
    }

    pub fn interrupt(d: Delivery, running: []const u8, diag: ?*Diagnostics) Error!void {
        return interruptTurn(d.acp, running, diag);
    }
};

/// Starts queued input as turn `id`.
pub fn startQueued(context: *anyopaque, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
    const acp: *AcpSession = @ptrCast(@alignCast(context));
    var start_diag: Diagnostics = .{};
    acp.startTurn(id, in, &start_diag) catch |e| {
        const info = Diagnostics.of(&start_diag, e);
        acp.rt().emitPayload(.{ .notice = .{ .level = .@"error", .code = types.notice_code.queued_turn_failed, .message = info.message } }, null);
        return errors.failWith(diag, info);
    };
}

/// Interrupts the running turn when it is `want` (any when empty); no
/// running turn is not an error. Waits up to
/// `providerkit.interrupt_ack_timeout_ms` for the turn to end, then fails
/// with `timeout`; the agent keeps running and the interrupt stays
/// recorded, so a late end still counts as interrupted.
fn interruptTurn(acp: *AcpSession, want: []const u8, diag: ?*Diagnostics) Error!void {
    const active = acp.beginInterrupt(want);
    if (active.isEmpty()) return;
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    var wait_diag: Diagnostics = .{};
    const wait: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(kit.interrupt_ack_timeout_ms), .clock = .awake } };
    _ = acp.rt().waitTurn(active.slice(), arena.allocator(), wait, &wait_diag) catch |e| {
        if (e == error.Timeout) return errors.fail(diag, .timeout, "acp: turn {s} did not end within {d} ms of session/cancel", .{ active.slice(), kit.interrupt_ack_timeout_ms });
        return errors.failWith(diag, Diagnostics.of(&wait_diag, e));
    };
}

fn interrupt(session: *Session, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    return interruptTurn(AcpSession.of(session), turn_id, diag);
}

fn setModel(session: *Session, value: []const u8, diag: ?*Diagnostics) Error!void {
    return AcpSession.of(session).setOption(.model, value, diag);
}

fn setEffort(session: *Session, value: types.Effort, diag: ?*Diagnostics) Error!void {
    return AcpSession.of(session).setOption(.thought_level, value, diag);
}

fn setPermissionMode(session: *Session, value: types.PermissionMode, diag: ?*Diagnostics) Error!void {
    return AcpSession.of(session).setOption(.mode, value, diag);
}

/// Sends any request; a result that lists config options replaces the
/// session's.
fn call(session: *Session, method: []const u8, params: ?RawJson, a: Allocator, diag: ?*Diagnostics) Error!?RawJson {
    const acp = AcpSession.of(session);
    const result = try acp.rpc(method, params, 0, a, diag);
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (try acp.reportedOptions(scratch, JsonView.parseBytes(scratch, result.bytes))) |list| try acp.takeOptions(scratch, list);
    return result;
}

/// Closes the host tools listener (the relays exit; running host tool
/// calls are waited for), kills the client terminals, cancels a running
/// turn (answering its pending requests cancelled first) and closes the
/// agent's session, both without waiting, then stops the process.
fn close(session: *Session) void {
    const acp = AcpSession.of(session);
    if (acp.closing.swap(true, .acq_rel)) return;
    if (acp.tools_listener) |listener| listener.close();
    client_terminals.closeAll(acp);
    if (acp.conn) |conn| {
        acp.lock();
        const running = acp.turn != null;
        acp.unlock();
        // As for an interrupt, v1 wants pending requests answered first.
        if (running) {
            requests.cancelPending(acp);
            acp.sendCancel();
        }
        if (acp.started and acp.agent.caps.close_session) {
            var arena: std.heap.ArenaAllocator = .init(acp.gpa);
            defer arena.deinit();
            var diag: Diagnostics = .{};
            if (acp.sessionParams(arena.allocator(), .{})) |params| {
                conn.request("session/close", params, null, &diag) catch |e|
                    log.warn("acp: sending session/close failed: {s}", .{Diagnostics.of(&diag, e).message});
            } else |_| log.err("acp: out of memory: session/close not sent", .{});
        }
        conn.stop(acp.provider.shutdownGraceMs());
    }
    acp.rt().finish(null);
    acp.rt().closeTasks();
}

fn destroy(session: *Session) void {
    const acp = AcpSession.of(session);
    if (acp.conn) |conn| conn.destroy();
    if (acp.tools_listener) |listener| listener.destroy();
    acp.translator.deinit();
    acp.cfg_arena.deinit();
    acp.gpa.destroy(acp);
}
