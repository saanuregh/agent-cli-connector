//! Opening and ending turns, turns the agent starts on version 1, and the
//! timers of the running turn, one `watch` task per turn:
//! - quiet: a v1 turn the agent started ends completed once no transcript
//!   update came for `Options.agent_turn_quiet_ms`;
//! - idle: any other turn is interrupted once the agent sent nothing for
//!   `Options.turn_idle_timeout_ms`, and fails with `turn_idle_timeout`
//!   when it has not ended within `providerkit.interrupt_ack_timeout_ms`.
//! Both pause while the agent waits for the host. A session/cancel sent
//! during a turn is resent once, on the first activity after it. The
//! session owns the turn, its clocks, and the lock; a watch whose turn
//! ended does nothing.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const Id = agent.Id;
const log = std.log.scoped(.agent);

const model = @import("model.zig");
const turn_end = @import("turn_end.zig");
const translate = @import("translate.zig");
const session = @import("session.zig");
const AcpSession = session.AcpSession;
const name = @import("root.zig").name;

/// How often a paused watch looks again, at most.
const pause_poll_ms: i64 = 100;

/// The longest a watch sleeps, so one whose turn ended exits soon even
/// with a long period.
const max_sleep_ms: i64 = 1000;

/// The periods a turn's watch runs; zero is off.
pub const Periods = struct {
    quiet_ms: i64 = 0,
    idle_ms: i64 = 0,

    pub fn any(p: Periods) bool {
        return p.quiet_ms > 0 or p.idle_ms > 0;
    }
};

/// A turn's clocks, in milliseconds of the awake clock.
pub const Clocks = struct {
    /// Tells a watch its turn apart from later ones.
    generation: u64 = 0,
    /// The last transcript update.
    update_ms: i64 = 0,
    /// The last message from the agent.
    message_ms: i64 = 0,

    pub fn start(generation: u64, now: i64) Clocks {
        return .{ .generation = generation, .update_ms = now, .message_ms = now };
    }
};

pub const Action = union(enum) {
    sleep_ms: i64,
    /// The quiet period passed: the turn ends.
    quiet,
    /// The idle period passed: the turn is interrupted.
    idle,
    stop,
};

/// What a watch does now. While `paused`, the clocks restart.
pub fn decide(c: *Clocks, periods: Periods, now: i64, paused: bool) Action {
    if (!periods.any()) return .stop;
    if (paused) {
        c.update_ms = now;
        c.message_ms = now;
        var poll = pause_poll_ms;
        if (periods.quiet_ms > 0) poll = @min(poll, periods.quiet_ms);
        if (periods.idle_ms > 0) poll = @min(poll, periods.idle_ms);
        return .{ .sleep_ms = poll };
    }
    var next: i64 = max_sleep_ms;
    if (periods.quiet_ms > 0) {
        const left = c.update_ms + periods.quiet_ms - now;
        if (left <= 0) return .quiet;
        next = @min(next, left);
    }
    if (periods.idle_ms > 0) {
        const left = c.message_ms + periods.idle_ms - now;
        if (left <= 0) return .idle;
        next = @min(next, left);
    }
    return .{ .sleep_ms = next };
}

pub fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// Updates that may open a v1 turn the agent started: a message or
/// thought chunk, a new tool call, or a plan.
pub fn opensTurn(u: model.Update) bool {
    return switch (u) {
        .message_chunk => |c| c.role != .user,
        .tool_call => |p| p.create,
        .plan => true,
        else => false,
    };
}

/// Updates that are the work of a turn rather than of the session, other
/// than an idle state: they restart the quiet period and resend a dropped
/// session/cancel.
pub fn isActivity(u: model.Update) bool {
    return switch (u) {
        .commands, .config_options, .mode, .session_info, .usage, .replay_complete => false,
        .state => |s| s.state != .idle,
        else => true,
    };
}

// ---------------------------------------------------------------- session hooks

/// After an interrupt ended a v1 turn the agent started, its late output
/// opens no turn until it was quiet for the quiet period or the host
/// sends, and the first of it resends session/cancel once.
pub const Muted = struct {
    /// The last transcript update since the interrupt.
    update_ms: i64,
    resent: bool = false,
};

/// Ends the v1 turn the agent started that the interrupt of `active`
/// stopped, and mutes the agent's late output. Call with the lock held.
pub fn interruptAgentTurnLocked(acp: *AcpSession, active: Id) void {
    const t = acp.turn orelse return;
    if (!t.quietEnds(acp.agent.generation) or !t.id.eql(active.slice())) return;
    endTurnScratch(acp, .{ .status = .interrupted });
    // The turn may have resent its cancel already; it is resent only once.
    acp.muted = .{ .update_ms = nowMs(acp.io), .resent = t.cancel == .resent };
}

/// A v1 transcript update while no turn runs and no start, host send, or
/// queued input is waiting: opens a turn the agent started (`turn_started`
/// with origin "acp"), which ends after the quiet period. Call with the
/// lock held.
pub fn openAgentTurnLocked(acp: *AcpSession) void {
    if (acp.agent.generation != .v1 or acp.turn != null or acp.sends > 0) return;
    if (acp.provider.options.disable_agent_turns) return;
    if (acp.muted) |m| {
        if (nowMs(acp.io) - m.update_ms < acp.provider.options.agentTurnQuietMs()) return;
        acp.muted = null;
    }
    // Queued input whose start task has not run yet goes first.
    if (!acp.rt().idle()) return;
    closeLooseMessageLocked(acp);
    const id, const starting = acp.rt().runStarted("");
    if (starting or id.isEmpty()) return;
    startAgentTurnLocked(acp, id);
    acp.rt().emit(.{ .turn_id = id.slice(), .payload = .{ .status_changed = .{ .status = .running } } });
}

/// Records an applied update on the current turn, or on muted late output;
/// returns whether to resend session/cancel, which the caller does without
/// the lock. Call with the lock held.
pub fn activityLocked(acp: *AcpSession, update: model.Update) bool {
    if (!isActivity(update)) return false;
    const now = nowMs(acp.io);
    if (acp.turn) |*turn| {
        turn.clocks.update_ms = now;
        if (turn.cancel != .sent) return false;
        turn.cancel = .resent;
        return true;
    }
    const muted = if (acp.muted) |*m| m else return false;
    muted.update_ms = now;
    if (muted.resent) return false;
    muted.resent = true;
    return true;
}

/// Records a message from the agent for the idle timer.
pub fn heard(acp: *AcpSession) void {
    acp.lock();
    defer acp.unlock();
    if (acp.turn) |*t| t.clocks.message_ms = nowMs(acp.io);
}

/// A host send ends a v1 turn the agent started, completed, and no other
/// opens until `endSend`, by when the send's own turn holds the slot or
/// its input is queued.
pub fn beginSend(acp: *AcpSession) void {
    acp.lock();
    defer acp.unlock();
    acp.sends += 1;
    acp.muted = null;
    if (acp.turn) |t| if (t.quietEnds(acp.agent.generation)) endTurnScratch(acp, .{ .status = .completed });
    if (acp.turn == null) closeLooseMessageLocked(acp);
}

pub fn endSend(acp: *AcpSession) void {
    acp.lock();
    defer acp.unlock();
    acp.sends -= 1;
}

/// Completes an open message without an ID before a turn starts (see
/// `translate.closeLooseMessage`). Call it before the turn takes the
/// running slot too, so its `item_completed` belongs to no turn.
pub fn closeLooseMessageLocked(acp: *AcpSession) void {
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const payloads = translate.closeLooseMessage(arena.allocator(), &acp.translator) catch
        return acp.lost("the end of a message outside any turn");
    acp.emitLocked(payloads, null);
}

/// Makes `turn` the current turn and starts its timers. Call before
/// emitting `turn_started`.
pub fn openTurnLocked(acp: *AcpSession, turn: session.Turn) *session.Turn {
    // Queued input already holds the slot when it starts.
    closeLooseMessageLocked(acp);
    translate.beginTurn(&acp.translator);
    acp.turn = turn;
    startLocked(acp, &acp.turn.?);
    return &acp.turn.?;
}

/// Opens a turn the agent started, which has no prompt, and reports it
/// (`turn_started` with origin "acp").
pub fn startAgentTurnLocked(acp: *AcpSession, id: Id) void {
    _ = openTurnLocked(acp, .{ .id = id, .state = turn_end.agent_turn });
    acp.rt().emit(.{ .turn_id = id.slice(), .payload = .{ .turn_started = .{ .origin = name } } });
}

/// `endTurnLocked` with its own scratch memory.
pub fn endTurnScratch(acp: *AcpSession, outcome: turn_end.TurnOutcome) void {
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    endTurnLocked(acp, arena.allocator(), outcome);
}

/// Ends the current turn with `outcome`: closes its items, reports the
/// session idle, and finishes the turn.
pub fn endTurnLocked(acp: *AcpSession, a: Allocator, outcome: turn_end.TurnOutcome) void {
    const turn = acp.turn orelse return;
    acp.turn = null;
    const payloads = translate.endTurn(a, &acp.translator, outcome.status) catch blk: {
        acp.lost("the end of the turn's items");
        break :blk &.{};
    };
    acp.emitLocked(payloads, null);
    acp.rt().emit(.{ .turn_id = turn.id.slice(), .payload = .{ .status_changed = .{ .status = .idle } } });
    acp.rt().finishTurn(turn.id.slice(), .{
        .status = outcome.status,
        .stop_reason = outcome.stop_reason,
        .@"error" = outcome.@"error",
        .text = acp.translator.last_text,
        .usage = turn.usage,
    });
    acp.translator.compact() catch log.err("acp: out of memory: the translator keeps finished items", .{});
}

/// Gives `turn`, just made current, fresh clocks and starts its watch.
/// Call with the lock held.
pub fn startLocked(acp: *AcpSession, turn: *session.Turn) void {
    acp.turn_generation += 1;
    turn.clocks = .start(acp.turn_generation, nowMs(acp.io));
    const opts = acp.provider.options;
    const quiet = turn.quietEnds(acp.agent.generation);
    const periods: Periods = .{
        .quiet_ms = if (quiet) opts.agentTurnQuietMs() else 0,
        .idle_ms = if (quiet) 0 else opts.turn_idle_timeout_ms,
    };
    if (!periods.any()) return;
    acp.rt().spawn(watch, .{ acp, acp.turn_generation, periods }) catch |e| switch (e) {
        error.Closed => {},
        error.ConcurrencyUnavailable => log.err("acp: no task for the turn's timers: it ends only by the agent, a send, or an interrupt", .{}),
    };
}

// ---------------------------------------------------------------- the watch

fn watch(acp: *AcpSession, generation: u64, periods: Periods) Io.Cancelable!void {
    while (true) {
        const action, const turn_id = step(acp, generation, periods);
        switch (action) {
            .sleep_ms => |ms| try acp.io.sleep(.fromMilliseconds(ms), .awake),
            .idle => return idleTimeout(acp, generation, turn_id, periods.idle_ms),
            .quiet, .stop => return,
        }
    }
}

/// One look at turn `generation`: ends it when quiet, and returns what to
/// do next and the turn's ID.
fn step(acp: *AcpSession, generation: u64, periods: Periods) struct { Action, Id } {
    const paused = waitsForHost(acp);
    acp.lock();
    defer acp.unlock();
    const turn = if (acp.turn) |*t| t else return .{ .stop, .{} };
    if (turn.clocks.generation != generation) return .{ .stop, .{} };
    const id = turn.id;
    const action = decide(&turn.clocks, periods, nowMs(acp.io), paused);
    if (action == .quiet) if (turn_end.step(acp.agent.generation, &turn.state, .quiet)) |outcome| endTurnScratch(acp, outcome);
    return .{ action, id };
}

/// The agent waits for the host: a request is pending, or a client fs or
/// terminal request or a host tool call is being served.
fn waitsForHost(acp: *AcpSession) bool {
    if (acp.host_work.load(.acquire) > 0) return true;
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const pending = acp.rt().pendingRequests(arena.allocator()) catch return true;
    return pending.len > 0;
}

/// Interrupts the turn the agent went silent in, and fails it when it does
/// not end in time. The agent keeps running.
fn idleTimeout(acp: *AcpSession, generation: u64, turn_id: Id, idle_ms: i64) void {
    const active = acp.beginInterrupt(turn_id.slice());
    if (active.isEmpty()) return;
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const wait: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(kit.interrupt_ack_timeout_ms), .clock = .awake } };
    _ = acp.rt().waitTurn(active.slice(), a, wait, null) catch |e| {
        // Closing cancels the wait and ends the turn itself.
        if (e != error.Timeout or acp.closing.load(.acquire)) return;
        const message = std.fmt.allocPrint(a, "acp: the agent sent nothing for {d} ms and turn {s} did not end within {d} ms of session/cancel", .{ idle_ms, active.slice(), kit.interrupt_ack_timeout_ms }) catch
            "acp: the agent went silent and ignored session/cancel";
        acp.lock();
        defer acp.unlock();
        const turn = acp.turn orelse return;
        if (turn.clocks.generation != generation) return;
        endTurnLocked(acp, a, .{ .status = .failed, .@"error" = .{ .kind = .timeout, .code = types.error_code.turn_idle_timeout, .message = message } });
    };
}

test "decide ends a quiet turn, interrupts an idle one, and pauses" {
    const t = std.testing;
    var c: Clocks = .start(1, 1000);
    try t.expectEqual(Action{ .sleep_ms = 50 }, decide(&c, .{ .quiet_ms = 50 }, 1000, false));
    try t.expectEqual(Action.quiet, decide(&c, .{ .quiet_ms = 50 }, 1050, false));
    try t.expectEqual(Action{ .sleep_ms = 30 }, decide(&c, .{ .idle_ms = 50 }, 1020, false));
    try t.expectEqual(Action.idle, decide(&c, .{ .idle_ms = 50 }, 1060, false));
    // A pause restarts both clocks.
    try t.expectEqual(Action{ .sleep_ms = 50 }, decide(&c, .{ .idle_ms = 50 }, 5000, true));
    try t.expectEqual(Action{ .sleep_ms = 40 }, decide(&c, .{ .idle_ms = 50 }, 5010, false));
    try t.expectEqual(Action{ .sleep_ms = pause_poll_ms }, decide(&c, .{ .quiet_ms = 3000 }, 6000, true));
    try t.expectEqual(Action.stop, decide(&c, .{}, 6000, false));
    // The nearer deadline wins.
    c = .start(2, 0);
    c.message_ms = 40;
    try t.expectEqual(Action{ .sleep_ms = 50 }, decide(&c, .{ .quiet_ms = 50, .idle_ms = 50 }, 0, false));
    try t.expectEqual(Action.quiet, decide(&c, .{ .quiet_ms = 50, .idle_ms = 50 }, 60, false));
    // A long period still wakes the watch every second.
    c = .start(3, 0);
    try t.expectEqual(Action{ .sleep_ms = max_sleep_ms }, decide(&c, .{ .idle_ms = 900_000 }, 0, false));
    try t.expectEqual(Action{ .sleep_ms = max_sleep_ms }, decide(&c, .{ .quiet_ms = 900_000 }, 0, false));
}
