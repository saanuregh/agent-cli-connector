//! The library as a JSON-RPC 2.0 peer: the protocol behind the C ABI, the
//! `agentd` executable, and every language binding. This file holds the
//! protocol types; `Server` (rpc_server.zig) serves them, and
//! rpc_methods.zig lists the methods.
//!
//! The client sends requests (`provider/*`, `session/*`) and answers the
//! library's requests (`tool/call`). The library sends `session/event`,
//! `session/closed`, `provider/event`, and `tool/cancel` notifications.
//! Requests run as concurrent tasks; requests for one session that change
//! it run in the order they arrived, while `session/wait`,
//! `session/state`, `session/interrupt`, `session/setGoal`,
//! `session/call`, `session/respond`, and `session/close` run at once.
//! `provider/*` requests (including `login`, `finishLogin`, and
//! `cancelLogin`) are never ordered.
//!
//! `initialize` creates the providers. Each is offered under a key: a
//! harness (`claude`) or a named instance of one (`claude:work`), so one
//! harness can run with several option sets. Every `provider/*` method
//! and `session/start` take that key as `provider`.
const std = @import("std");
const agent = @import("root.zig");
const types = agent.types;
const RawJson = agent.json.RawJson;

pub const Server = @import("rpc_server.zig").Server;

pub const protocol_version = 2;
pub const library_version = "0.6.0";

pub const InitializeParams = struct {
    protocol_version: u32 = protocol_version,
    /// Providers to offer, by key (`<harness>` or `<harness>:<name>`),
    /// with their options. Empty offers every real harness with default
    /// options.
    providers: ?std.json.ArrayHashMap(?RawJson) = null,
};

pub const InitializeResult = struct {
    protocol_version: u32,
    library_version: []const u8,
    providers: []const ProviderInfo,
};

pub const ProviderInfo = struct {
    /// The provider's key, as given to `initialize`.
    name: []const u8,
    /// The harness: "claude", "codex", "pi", or "fake".
    harness: []const u8,
    capabilities: types.Capabilities,
};

pub const ProviderParams = struct { provider: []const u8 };
pub const ListModelsParams = struct { provider: []const u8, options: types.ListModelsOptions = .{} };
pub const ListSessionsParams = struct { provider: []const u8, options: types.ListSessionsOptions = .{} };
pub const ReadHistoryParams = struct { provider: []const u8, session_id: []const u8, options: types.ReadHistoryOptions = .{} };
/// For the methods that act on one stored session. An empty `cwd`
/// searches everywhere.
pub const StoredSessionParams = struct { provider: []const u8, session_id: []const u8, cwd: []const u8 = "" };
pub const ProviderCallParams = struct { provider: []const u8, method: []const u8, params: ?RawJson = null, cwd: []const u8 = "" };
pub const ProviderRateLimitsParams = struct { provider: []const u8, cwd: []const u8 = "" };
pub const LoginParams = struct { provider: []const u8, options: types.LoginOptions = .{} };
pub const FinishLoginParams = struct { provider: []const u8, login_id: []const u8, code: []const u8 };
pub const CancelLoginParams = struct { provider: []const u8, login_id: []const u8 };

pub const StartParams = struct {
    provider: []const u8,
    config: types.Config = .{},
    /// The handle the new session gets, chosen by the client so it can
    /// route the session's events before this request is answered. Empty
    /// lets the library choose one.
    session: []const u8 = "",
};
pub const ForkParams = struct {
    /// The session to copy.
    session: []const u8,
    config: types.Config = .{},
    /// Cut the copy after this turn (a library or native turn ID); empty
    /// copies the whole conversation.
    at_turn: []const u8 = "",
    /// As `StartParams.session`, for the new session.
    new_session: []const u8 = "",
};

pub const StartResult = struct {
    /// The library's handle for the session, used by every `session/*`
    /// method. It stays the same when the native ID changes.
    session: []const u8,
    info: types.SessionInfo,
    capabilities: types.Capabilities,
};

pub const SessionParams = struct { session: []const u8 };
pub const SendParams = struct {
    session: []const u8,
    input: types.Input,
    /// The turn ID, chosen by the client so it can route the turn's events
    /// before this request is answered. Empty lets the library choose one.
    turn_id: []const u8 = "",
};
pub const SendResult = struct { turn_id: []const u8 };
pub const WaitParams = struct {
    session: []const u8,
    turn_id: []const u8,
    /// Absent waits until the turn ends; zero does not wait, and fails
    /// with `timeout` at once unless the turn already ended.
    timeout_ms: ?i64 = null,
};
pub const InterruptParams = struct {
    session: []const u8,
    /// Empty stops the running turn.
    turn_id: []const u8 = "",
};
pub const RewindParams = struct {
    session: []const u8,
    turn_id: []const u8,
    /// What to restore: the conversation (default), files, or both.
    what: types.RewindScope = .conversation,
};
pub const SetModelParams = struct { session: []const u8, model: []const u8 };
pub const SetEffortParams = struct { session: []const u8, effort: types.Effort };
pub const SetPermissionModeParams = struct { session: []const u8, mode: types.PermissionMode };
pub const SetTitleParams = struct { session: []const u8, title: []const u8 };
pub const SetGoalParams = struct {
    session: []const u8,
    /// Null clears the goal.
    goal: ?types.GoalUpdate = null,
};
pub const CompactParams = struct { session: []const u8, instructions: []const u8 = "" };
pub const StopTaskParams = struct { session: []const u8, task_id: []const u8 };
pub const CallParams = struct { session: []const u8, method: []const u8, params: ?RawJson = null };
pub const RespondParams = struct {
    session: []const u8,
    request_id: []const u8,
    /// Tagged with `"type"`: "permission", "user_input", "elicitation",
    /// or "native", matching the request's kind.
    response: types.Response,
};

/// `session/event` notification.
pub const EventNotification = struct { session: []const u8, event: types.Event };
/// `session/closed` notification.
pub const ClosedNotification = struct { session: []const u8, @"error": ?types.ErrorInfo = null };
/// `provider/event` notification: an event of no session, such as
/// `auth_updated`, from provider `provider` (its key).
pub const ProviderEventNotification = struct { provider: []const u8, event: types.Event };
/// `tool/call` request from the library; the result is a `ToolResult`.
pub const ToolCallParams = struct { session: []const u8, call: types.ToolCallRequest };
/// `tool/cancel` notification: the turn running tool call `call_id` was
/// interrupted or the session closed. The library no longer waits for its
/// result.
pub const ToolCancelParams = struct { session: []const u8, call_id: []const u8 };

/// JSON-RPC error codes. Library failures use `library_error` with an
/// `ErrorInfo` as data.
pub const code = struct {
    pub const parse_error = -32700;
    pub const invalid_request = -32600;
    pub const method_not_found = -32601;
    pub const invalid_params = -32602;
    pub const library_error = -32000;
};

test {
    _ = @import("rpc_test.zig");
}
