//! Interrupting Codex turns: turn/interrupt for the running turn and its
//! subagents' turns, a retry when Codex runs another turn than the library
//! knows, the background terminals an interrupted turn started, and the
//! interrupt a closing session sends on a shared app-server.
const std = @import("std");
const agent = @import("agent");
const session_module = @import("session.zig");
const translate = @import("translate.zig");
const CodexSession = session_module.CodexSession;
const CallOptions = @import("client.zig").CallOptions;
const Allocator = std.mem.Allocator;
const providerkit = agent.providerkit;
const errors = providerkit.errors;
const Id = agent.Id;
const Diagnostics = agent.Diagnostics;
const Error = errors.Error;
const log = std.log.scoped(.agent);

/// Bounds each thread/backgroundTerminals/terminate call.
const terminate_timeout_ms = 2_000;
/// Bounds the turn/interrupt of a turn whose turn/start was in flight.
const started_interrupt_timeout_ms = 10_000;

/// Interrupts the running turn when it is `want` (any when empty) and the
/// running turns of its subagents. A turn whose turn/start is in flight is
/// interrupted once Codex reports its ID; a turn that already ended is not
/// an error. When Codex answers that another turn runs, that turn is
/// interrupted instead, once. The background terminals the interrupted
/// turn started are then terminated.
pub fn interruptTurn(codex: *CodexSession, want: []const u8, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    codex.mutex.lockUncancelable(codex.env.io);
    const active, const starting = codex.rt().requestInterrupt(want);
    const children = translate.childTurnsLocked(codex, a);
    codex.mutex.unlock(codex.env.io);
    if (active.isEmpty() or starting) return;
    var params = try codex.threadIdParams(a);
    try params.str("turnId", active.slice());
    // A refused interrupt is cleared as its reply is read, so a
    // turn/completed that follows it is not taken as interrupted.
    const Clear = struct {
        runtime: *providerkit.runtime.Runtime,
        id: Id,
        fn run(context: *anyopaque, failed: bool) void {
            const clear: *@This() = @ptrCast(@alignCast(context));
            if (failed) clear.runtime.clearInterrupt(clear.id.slice());
        }
    };
    var clear: Clear = .{ .runtime = codex.rt(), .id = active };
    var result: Error!void = {};
    var stopped: Id = active;
    var call_diag: Diagnostics = .{};
    const ack: CallOptions = .{ .owner = codex, .timeout_ms = providerkit.interrupt_ack_timeout_ms, .hook = .{ .context = &clear, .run = Clear.run } };
    if (codex.client.call(a, "turn/interrupt", params.value(), ack, &call_diag)) |_| {} else |e| {
        // Past the timeout Codex may still act on the interrupt.
        if (e != error.Timeout) codex.rt().clearInterrupt(active.slice());
        var info = Diagnostics.of(&call_diag, e);
        var failure = e;
        stopped = .{};
        if (mismatchedTurn(info)) |found| {
            var retry_diag: Diagnostics = .{};
            if (sendInterrupt(codex, a, found, providerkit.interrupt_ack_timeout_ms, &retry_diag)) |_| {
                _ = codex.rt().markInterrupt(found);
                stopped = .of(found);
            } else |retry_error| {
                info = Diagnostics.of(&retry_diag, retry_error);
                failure = retry_error;
            }
        }
        if (stopped.isEmpty() and !session_module.isInvalidRequest(info, "no active turn to interrupt")) result = session_module.forward(diag, info, failure);
    }
    if (!stopped.isEmpty()) endTerminalsLater(codex, stopped);
    for (children) |child| {
        const child_params = try agent.json.toValue(a, .{ .threadId = child.thread, .turnId = child.turn });
        _ = codex.client.call(a, "turn/interrupt", child_params, .{ .owner = codex, .timeout_ms = providerkit.interrupt_ack_timeout_ms }, null) catch |e|
            log.debug("codex: interrupting subagent turn of {s} failed: {t}", .{ child.thread, e });
    }
    return result;
}

/// Interrupts a turn that an interrupt was asked for while its turn/start
/// was in flight. Runs as a session task, or on a caller that is not the
/// reader task.
pub fn interruptStarted(codex: *CodexSession, id: Id) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{};
    sendInterrupt(codex, arena.allocator(), id.slice(), started_interrupt_timeout_ms, &diag) catch |e| {
        const info = Diagnostics.of(&diag, e);
        if (session_module.isInvalidRequest(info, "no active turn to interrupt")) return;
        codex.rt().clearInterrupt(id.slice());
        codex.rt().emitPayload(.{ .notice = .{ .level = .@"error", .code = agent.types.notice_code.interrupt_failed, .message = info.message } }, null);
        return;
    };
    endTerminals(codex, id);
}

fn sendInterrupt(codex: *CodexSession, a: Allocator, turn: []const u8, timeout_ms: i64, diag: ?*Diagnostics) Error!void {
    var params = try codex.threadIdParams(a);
    try params.str("turnId", turn);
    _ = try codex.client.call(a, "turn/interrupt", params.value(), .{ .owner = codex, .timeout_ms = timeout_ms }, diag);
}

/// The turn Codex runs according to a turn/interrupt refused with
/// "expected active turn id `X` but found `Y`", or null.
fn mismatchedTurn(info: agent.types.ErrorInfo) ?[]const u8 {
    if (info.kind != .protocol or info.rpc_code != -32600) return null;
    return session_module.mismatchedTurn(info.message);
}

/// Terminates the background terminals of interrupted turn `turn` on a
/// session task, so the interrupt returns once Codex acknowledged it.
fn endTerminalsLater(codex: *CodexSession, turn: Id) void {
    codex.rt().spawn(endTerminals, .{ codex, turn }) catch endTerminals(codex, turn);
}

/// Terminates, best effort, the background terminals that turn `turn`
/// started and that did not finish. A terminal that already exited is
/// not an error.
fn endTerminals(codex: *CodexSession, turn: Id) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const thread = a.dupe(u8, codex.threadId().slice()) catch return;
    for (translate.takeTurnProcesses(codex, a, turn.slice())) |process| {
        const params = agent.json.toValue(a, .{ .threadId = thread, .processId = process }) catch return;
        _ = codex.client.call(a, "thread/backgroundTerminals/terminate", params, .{ .owner = codex, .timeout_ms = terminate_timeout_ms }, null) catch |e|
            log.debug("codex: terminating background terminal {s} failed: {t}", .{ process, e });
    }
}

/// Asks Codex, without waiting for the answer, to stop the session's turn
/// before a closing session leaves a shared app-server, which keeps
/// running turns of unsubscribed threads.
pub fn interruptOnClose(codex: *CodexSession, a: Allocator) void {
    var turn, const starting = codex.rt().runningTurn();
    if (starting) return;
    if (turn.isEmpty()) turn = codex.rt().currentTurn();
    if (turn.isEmpty()) return;
    var params = codex.threadIdParams(a) catch return;
    params.str("turnId", a.dupe(u8, turn.slice()) catch return) catch return;
    codex.client.send(a, "turn/interrupt", params.value(), null) catch |e|
        log.debug("codex: interrupting the turn of a closing session failed: {t}", .{e});
}
