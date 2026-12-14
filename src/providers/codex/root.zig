//! The Codex provider: drives the OpenAI Codex CLI through its app-server
//! JSON-RPC protocol ("codex app-server").
//!
//! By default each session runs its own app-server process; with
//! `Options.shared_server` every session shares one process until the
//! provider is freed. `Session.call` sends any app-server method (Codex
//! `Client.Call`) and returns its result.
//!
//! Mapping of `Config`:
//!
//!   - model, cwd, system_prompt (baseInstructions), append_system_prompt
//!     (developerInstructions), resume_id, fork (thread/fork, with
//!     `Fork.at_turn` as lastTurnId), ephemeral, title, mcp_servers, and additional_directories (runtime
//!     workspace roots) map to thread parameters.
//!   - effort is sent with each turn and stays in effect. Without one, the
//!     catalog default of the model (or of the default model on a new
//!     thread) is sent, also on resume and fork.
//!   - service_tier is Codex's thread service tier; `Input.service_tier`
//!     changes it from that turn on, and `TurnOptions.service_tier` sets
//!     one turn's only.
//!   - permission_mode maps to an approval policy and sandbox: default and
//!     accept_edits → on-request + workspace-write, read_only → on-request +
//!     read-only, dont_ask → never + workspace-write, bypass → never +
//!     danger-full-access, auto → on-request with the auto reviewer, plan →
//!     plan collaboration mode + on-request + read-only. Any other mode is
//!     sent as the native approval policy, such as "untrusted".
//!   - tools are served as dynamic tools; from Codex 0.177 their
//!     output_schema is declared, and a result's structured_content is the
//!     answer when the call accepts structured content.
//!   - allowed_tools has no Codex equivalent and is ignored (a
//!     "config_ignored" notice; `strict` refuses it). disallowed_tools is
//!     refused, because a restriction is never ignored. new_session_id is
//!     not supported (Codex assigns thread IDs).
//!   - McpServer.enabled_tools maps to enabled_tools and approved_tools to
//!     tools.<name>.approval_mode = "approve"; always_load and oauth are
//!     ignored with a "config_ignored" notice.
//!   - env, unset_env, and command_prefix apply to a dedicated app-server
//!     only. On a shared server env, command_prefix, and wire_tap are
//!     ignored, and unset_env is refused; `Options.command_prefix` wraps
//!     the shared server.
//!   - output_schema applies to every turn without `Input.output_schema`;
//!     both are normalized to OpenAI strict form unless
//!     `SessionOptions.disable_strict_output_schema` is set.
//!
//! Behavior worth knowing:
//!
//!   - Steer uses turn/steer; the steered input's turn ends with the turn it
//!     joined. When the turn has just ended the input runs as a new turn;
//!     when Codex refuses the steer otherwise, `send` fails with
//!     `steer_rejected`. Steered input with an `Input.turn_id` gets its own
//!     `turn_started` once Codex records it, and fails "prompt_dropped" when
//!     the turn ends without it.
//!   - Interrupt stops the running turn and its subagents' turns, then
//!     terminates the background terminals the turn started; queued input
//!     still runs. A turn interrupted before Codex recorded its prompt ends
//!     with code "prompt_dropped". When Codex answers that another turn
//!     runs, an interrupt that named no turn stops that turn; one that
//!     named a turn fails.
//!   - A permission answer cannot change a call's arguments, so an allowing
//!     answer with `updated_input` is refused.
//!   - A file part is sent as text holding its absolute path.
//!   - A thread's server requests without a uniform meaning become
//!     `native_request` events, answered with a JSON-RPC result or error.
//!     Requests for no thread, such as account/chatgptAuthTokens/refresh,
//!     are answered with JSON-RPC error -32601, except currentTime/read.
//!   - Closing a session on a shared server sends its turn an interrupt it
//!     does not wait for and unsubscribes its thread; its pending requests
//!     are withdrawn without an answer to Codex.
//!   - Rewind first interrupts running subagent turns (failing with
//!     `timeout` when they do not end in time), then reverts a thread with
//!     paginated history in place with thread/revert. A legacy thread is
//!     forked before the turn (thread/fork with beforeTurnId) and the
//!     session continues on the fork under its new ID (`RewindResult.
//!     forked`). Files are never restored.
//!   - `Input.continuation` starts a turn with empty input.
//!   - Commands that keep running after their turn (background terminals)
//!     are tasks of native kind "background_terminal"; `stopTask`
//!     terminates one.
//!   - `setGoal` needs Codex 0.128 or later.
//!   - The "flex" service tier is listed for every model from Codex 0.156.
//!   - Turns ask for "detailed" reasoning summaries unless
//!     `reasoning_summary` is set.
//!   - The session's commands list the enabled skills and the custom
//!     prompts in CODEX_HOME/prompts (kind prompt, named "prompts:<name>").
//!   - Error codes: Codex's codexErrorInfo name, except "unauthorized",
//!     which is "auth_required"; a resume refused because the thread runs
//!     elsewhere is "thread_in_use". Spend limits are not retryable.
//!   - Resuming an archived thread unarchives it first.
//!
//! Provider-level operations: `Provider.call` sends an app-server method
//! without a thread, on the shared server or a short-lived one.
//! `archiveSession` uses thread/archive and thread/unarchive. `login` uses
//! account/login/start with method "chatgpt" (a browser link),
//! "chatgptDeviceCode" (a link and a user code), or "apiKey"; there is no
//! code to paste back, so `paste_code` and `finishLogin` are unsupported.
//! Notifications that name no thread reach the provider event stream:
//! account updates and finished sign-ins as `auth_updated`, rate limits as
//! `rate_limit_updated`, the rest as `native` events (login.zig).
const std = @import("std");
const agent = @import("agent");
const options = @import("options.zig");
const provider = @import("provider.zig");

pub const name = "codex";
pub const Options = options.Options;
pub const SessionOptions = options.SessionOptions;
pub const TurnOptions = options.TurnOptions;
pub const capabilities = provider.capabilities;
pub const strictOutputSchema = @import("output_schema.zig").strictOutputSchema;

/// Creates the provider. `options` is copied.
pub fn create(env: agent.Env, opts: Options) !agent.Provider {
    return provider.create(env, opts);
}

test "create copies options and reports capabilities" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const codex = try create(env, .{ .client_name = try arena.allocator().dupe(u8, "host"), .disable_experimental_api = true });
    arena.deinit();
    defer codex.deinit();
    try std.testing.expectEqualStrings("codex", codex.name());
    try std.testing.expect(!codex.capabilities().host_tools);
    try std.testing.expect(codex.capabilities().rewind);
}

test {
    _ = @import("output_schema.zig");
    _ = @import("decode.zig");
    _ = @import("session.zig");
    _ = @import("wire.zig");
    _ = @import("prompts.zig");
    _ = @import("interrupt.zig");
    _ = @import("translate.zig");
    _ = @import("requests.zig");
    _ = @import("history.zig");
    _ = @import("live_test.zig");
    _ = @import("app_server_test.zig");
    _ = @import("client_test.zig");
}
