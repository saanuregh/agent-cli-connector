//! When a turn ends, as one pure step function over the signals the
//! session sees. v1: the `session/prompt` result ends it. v2: the result
//! only acknowledges the prompt, and the turn ends at the first idle
//! `state_update` after an active state, once the result has arrived. A v1
//! turn the agent started has no prompt: it ends after a quiet period.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const model = @import("model.zig");

pub const Signal = union(enum) {
    /// The `session/prompt` request is on the wire.
    prompt_written,
    /// Its result: the v1 stop reason, or null for the v2 acknowledgement.
    prompt_result: ?model.Stop,
    prompt_error: model.RpcError,
    /// A v2 `state_update` other than idle.
    state: model.State,
    /// A v2 idle `state_update` and its stop reason, when sent.
    state_idle: ?model.Stop,
    /// The quiet period passed with no transcript update.
    quiet,
};

pub const TurnState = struct {
    written: bool = false,
    result_arrived: bool = false,
    /// `running` or `requires_action` seen since the prompt was written and
    /// not yet followed by an idle.
    active: bool = false,
    /// An idle that ended the work before the prompt result arrived.
    held: ?HeldIdle = null,
    /// The agent started the turn: no prompt was sent for it.
    from_agent: bool = false,
    done: bool = false,

    const HeldIdle = struct { stop: ?model.Stop };
};

/// The start of a turn the agent started: no prompt, so the next idle
/// after its activity (v2) or the quiet period (v1) ends it.
pub const agent_turn: TurnState = .{ .written = true, .result_arrived = true, .from_agent = true };

/// How the turn ended. Allocation-free: strings point into the signals.
pub const TurnOutcome = struct {
    status: types.TurnStatus,
    /// The native stop reason; empty when the agent sent none.
    stop_reason: []const u8 = "",
    /// Set for a failed turn. An interrupted turn leaves it to the runtime.
    @"error": ?types.ErrorInfo = null,
};

/// Feeds one signal; returns the outcome once, when the turn ends.
pub fn step(gen: model.Generation, st: *TurnState, sig: Signal) ?TurnOutcome {
    if (st.done) return null;
    const outcome: ?TurnOutcome = switch (sig) {
        .prompt_written => blk: {
            st.written = true;
            break :blk null;
        },
        // A JSON-RPC error means the prompt was never taken in, on both,
        // or, as "request cancelled", that it was cancelled.
        .prompt_error => |e| if (e.code == model.RpcError.request_cancelled_code)
            .{ .status = .interrupted, .stop_reason = "cancelled" }
        else
            .{ .status = .failed, .@"error" = e.info(.turn_failed) },
        .prompt_result => |stop| switch (gen) {
            .v1 => ofStop(stop),
            .v2 => blk: {
                st.result_arrived = true;
                const held = st.held orelse break :blk null;
                break :blk ofStop(held.stop);
            },
        },
        .state => |state| blk: {
            if (gen == .v2 and st.written and (state == .running or state == .requires_action)) st.active = true;
            break :blk null;
        },
        .state_idle => |stop| blk: {
            // An idle with no active state since the last one is a repeated
            // snapshot, which must not count as a new completion.
            if (gen == .v1 or !st.active) break :blk null;
            st.active = false;
            if (!st.result_arrived) {
                st.held = .{ .stop = stop };
                break :blk null;
            }
            break :blk ofStop(stop);
        },
        // Only a v1 turn the agent started waits for quiet; every other
        // turn ends by its prompt or its idle state.
        .quiet => if (gen == .v1 and st.from_agent) .{ .status = .completed } else null,
    };
    if (outcome != null) st.done = true;
    return outcome;
}

fn ofStop(stop: ?model.Stop) TurnOutcome {
    const s = stop orelse return .{ .status = .completed };
    return switch (s.reason) {
        .cancelled => .{ .status = .interrupted, .stop_reason = s.name },
        .@"error" => .{
            .status = .failed,
            .stop_reason = s.name,
            .@"error" = if (s.@"error") |e| e.info(.turn_failed) else .{ .kind = .turn_failed, .message = "the agent ended the turn with an error" },
        },
        .end_turn, .max_tokens, .max_turn_requests, .refusal, .other => .{ .status = .completed, .stop_reason = s.name },
    };
}

// ---------------------------------------------------------------- tests

const Case = struct {
    name: []const u8,
    gen: model.Generation,
    signals: []const Signal,
    start: TurnState = .{},
    /// The index of the signal that ends the turn, or null.
    ends_at: ?usize,
    status: types.TurnStatus = .completed,
    stop_reason: []const u8 = "",
    error_code: []const u8 = "",
    rpc_code: i64 = 0,
};

const end_turn: model.Stop = .{ .reason = .end_turn, .name = "end_turn" };
const cancelled: model.Stop = .{ .reason = .cancelled, .name = "cancelled" };
const refusal: model.Stop = .{ .reason = .refusal, .name = "refusal" };
const unknown_stop: model.Stop = .{ .reason = .other, .name = "_paused_for_lunch" };
const auth_stop: model.Stop = .{ .reason = .@"error", .name = "error", .@"error" = .{ .code = -32000, .message = "sign in" } };
const failed_stop: model.Stop = .{ .reason = .@"error", .name = "error", .@"error" = .{ .code = -32603, .message = "model crashed" } };

const cases = [_]Case{
    .{ .name = "v1 result ends the turn", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_result = end_turn } }, .ends_at = 1, .stop_reason = "end_turn" },
    .{ .name = "v1 cancelled is interrupted", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_result = cancelled } }, .ends_at = 1, .status = .interrupted, .stop_reason = "cancelled" },
    .{ .name = "v1 refusal completes with its reason", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_result = refusal } }, .ends_at = 1, .stop_reason = "refusal" },
    .{ .name = "v1 unknown reason completes with it", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_result = unknown_stop } }, .ends_at = 1, .stop_reason = "_paused_for_lunch" },
    .{ .name = "v1 result without a reason completes", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_result = null } }, .ends_at = 1 },
    .{ .name = "v1 ignores state updates", .gen = .v1, .signals = &.{ .prompt_written, .{ .state = .running }, .{ .state_idle = end_turn }, .{ .prompt_result = end_turn } }, .ends_at = 3, .stop_reason = "end_turn" },
    .{ .name = "v1 prompt error fails", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_error = .{ .code = -32603, .message = "boom" } } }, .ends_at = 1, .status = .failed, .rpc_code = -32603 },
    .{ .name = "v1 prompt -32000 fails with auth_required", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_error = .{ .code = -32000, .message = "sign in" } } }, .ends_at = 1, .status = .failed, .error_code = types.error_code.auth_required, .rpc_code = -32000 },
    .{ .name = "v2 result then idle", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = end_turn } }, .ends_at = 3, .stop_reason = "end_turn" },
    .{ .name = "v2 idle before the result is held", .gen = .v2, .signals = &.{ .prompt_written, .{ .state = .running }, .{ .state_idle = end_turn }, .{ .prompt_result = null } }, .ends_at = 3, .stop_reason = "end_turn" },
    .{ .name = "v2 repeated idle is ignored", .gen = .v2, .signals = &.{ .prompt_written, .{ .state = .running }, .{ .state_idle = refusal }, .{ .state_idle = end_turn }, .{ .prompt_result = null } }, .ends_at = 4, .stop_reason = "refusal" },
    .{ .name = "v2 idle without active work is ignored", .gen = .v2, .signals = &.{ .prompt_written, .{ .state_idle = end_turn }, .{ .prompt_result = null }, .{ .state = .requires_action }, .{ .state_idle = end_turn } }, .ends_at = 4, .stop_reason = "end_turn" },
    .{ .name = "v2 activity before the prompt is written does not count", .gen = .v2, .signals = &.{ .{ .state = .running }, .prompt_written, .{ .prompt_result = null }, .{ .state_idle = end_turn } }, .ends_at = null },
    .{ .name = "v2 unknown state is not active", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .unknown }, .{ .state_idle = end_turn } }, .ends_at = null },
    .{ .name = "v2 cancelled idle is interrupted", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = cancelled } }, .ends_at = 3, .status = .interrupted, .stop_reason = "cancelled" },
    .{ .name = "v2 idle without a reason completes", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = null } }, .ends_at = 3 },
    .{ .name = "v2 error stop fails", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = failed_stop } }, .ends_at = 3, .status = .failed, .stop_reason = "error", .rpc_code = -32603 },
    .{ .name = "v2 error stop -32000 is auth_required", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = auth_stop } }, .ends_at = 3, .status = .failed, .stop_reason = "error", .error_code = types.error_code.auth_required, .rpc_code = -32000 },
    .{ .name = "v2 error stop without an error object fails", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = .{ .reason = .@"error", .name = "error" } } }, .ends_at = 3, .status = .failed, .stop_reason = "error" },
    .{ .name = "v1 prompt error -32800 is interrupted", .gen = .v1, .signals = &.{ .prompt_written, .{ .prompt_error = .{ .code = -32800, .message = "Request cancelled" } } }, .ends_at = 1, .status = .interrupted, .stop_reason = "cancelled" },
    .{ .name = "v2 prompt error -32800 is interrupted", .gen = .v2, .signals = &.{ .prompt_written, .{ .state = .running }, .{ .prompt_error = .{ .code = -32800, .message = "Request cancelled" } } }, .ends_at = 2, .status = .interrupted, .stop_reason = "cancelled" },
    .{ .name = "v2 prompt error fails at once", .gen = .v2, .signals = &.{ .prompt_written, .{ .state = .running }, .{ .prompt_error = .{ .code = -32602, .message = "bad block" } } }, .ends_at = 2, .status = .failed, .rpc_code = -32602 },
    .{ .name = "nothing after the end counts", .gen = .v2, .signals = &.{ .prompt_written, .{ .prompt_result = null }, .{ .state = .running }, .{ .state_idle = end_turn }, .{ .state = .running }, .{ .state_idle = refusal } }, .ends_at = 3, .stop_reason = "end_turn" },
    .{ .name = "v1 quiet ends a turn the agent started", .gen = .v1, .start = agent_turn, .signals = &.{.quiet}, .ends_at = 0 },
    .{ .name = "v1 quiet ends it once", .gen = .v1, .start = agent_turn, .signals = &.{ .quiet, .quiet }, .ends_at = 0 },
    .{ .name = "v1 quiet does not end a host turn", .gen = .v1, .signals = &.{ .prompt_written, .quiet, .{ .prompt_result = end_turn } }, .ends_at = 2, .stop_reason = "end_turn" },
    .{ .name = "v2 quiet does not end a turn the agent started", .gen = .v2, .start = agent_turn, .signals = &.{ .quiet, .{ .state = .running }, .{ .state_idle = end_turn } }, .ends_at = 2, .stop_reason = "end_turn" },
};

test "turn end table" {
    for (cases) |c| {
        var st: TurnState = c.start;
        var ended_at: ?usize = null;
        var outcome: ?TurnOutcome = null;
        for (c.signals, 0..) |sig, i| if (step(c.gen, &st, sig)) |o| {
            if (ended_at != null) {
                std.debug.print("{s}: ended twice\n", .{c.name});
                return error.TestUnexpectedResult;
            }
            ended_at = i;
            outcome = o;
        };
        errdefer std.debug.print("case: {s}\n", .{c.name});
        try std.testing.expectEqual(c.ends_at, ended_at);
        const o = outcome orelse continue;
        try std.testing.expectEqual(c.status, o.status);
        try std.testing.expectEqualStrings(c.stop_reason, o.stop_reason);
        if (c.status == .failed) {
            const e = o.@"error".?;
            try std.testing.expectEqual(types.ErrorKind.turn_failed, e.kind);
            try std.testing.expectEqualStrings(c.error_code, e.code);
            try std.testing.expectEqual(c.rpc_code, e.rpc_code);
        } else try std.testing.expect(o.@"error" == null);
    }
}
