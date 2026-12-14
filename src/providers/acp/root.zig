//! The ACP provider: drives any agent that speaks the Agent Client
//! Protocol (agentclientprotocol.com), such as `gemini --acp`,
//! `copilot --acp`, `cursor-agent acp`, or `goose acp`, over JSON-RPC 2.0
//! on the agent's standard input and output. Each session runs its own
//! agent process, started from `Options.command` without a shell.
//!
//! Protocol versions. `Options.max_protocol_version` is the highest
//! version requested: 2 by default, meaning "version 2 where the agent has
//! it, else version 1", or 1 to keep an agent on version 1 (version 2 is
//! an ACP Preview). One initialize carries the version 1 fields, plus the
//! version 2 fields when 2 is requested, and the result's shape (an `info`
//! object) decides which version the connection speaks, since some agents
//! report 2 with a version 1 result. The agent is never restarted to
//! renegotiate. The client file system and terminals exist only in version
//! 1: turning either on requests version 1, and asking for version 2
//! explicitly with them fails with `invalid_params`.
//!
//! Where the versions differ:
//!
//!   | Point             | Version 1                         | Version 2                                    |
//!   | ----------------- | --------------------------------- | -------------------------------------------- |
//!   | initialize        | agentCapabilities, agentInfo      | capabilities, info (negotiate.zig)           |
//!   | sign-in           | authenticate, logout              | auth/login, auth/logout (encode.zig)         |
//!   | resume, history   | session/resume, else session/load | session/resume, replayFrom for history       |
//!   | modes             | session/set_mode                  | the config option of category "mode"         |
//!   | MCP servers       | stdio untagged, SSE allowed       | tagged, absolute stdio command, no SSE       |
//!   | turn end          | the session/prompt result         | first idle state after activity (turn_end)   |
//!   | null in a patch   | keeps the field                   | clears the field (decode.zig)                |
//!   | permission params | toolCall                          | title, description, subject                  |
//!   | client fs, terms  | fs/*, terminal/* (opt-in)         | none; display-only terminal updates          |
//!
//! Mapping of `Config`:
//!
//!   - cwd (made absolute), additional_directories and system_prompt or
//!     append_system_prompt (when the agent advertises them), and
//!     mcp_servers map to session/new. MCP servers on a transport the
//!     agent does not take are left out with an "mcp_servers_not_applied"
//!     notice, or refused with `strict`; a version 2 stdio command is
//!     looked up on PATH.
//!   - model, effort, and permission_mode set the agent's config option of
//!     category "model", "thought_level", or "mode" after the session
//!     opens (version 1 also takes modes and the legacy session/set_model).
//!     Permission modes are the agent's own mode IDs, such as
//!     "acceptEdits"; the session's `Capabilities.permission_modes` lists
//!     them. The uniform names are not mapped, and an unknown mode fails
//!     start with `unsupported`.
//!   - resume_id resumes the session. cwd and mcpServers are always sent,
//!     and a version 1 session/load replay stays out of the live stream.
//!   - title uses session/set_title when the agent offers it, else it is
//!     ignored with a "config_ignored" notice.
//!   - fork and disallowed_tools are refused with `unsupported`; tools,
//!     allowed_tools, output_schema, new_session_id, service_tier, and
//!     ephemeral are ignored with a "config_ignored" notice.
//!   - `SessionOptions.extra_session_params` and
//!     `TurnOptions.extra_prompt_params` are merged into the requests.
//!
//! Behavior worth knowing:
//!
//!   - Capabilities: `Provider.capabilities()` is what an agent that
//!     advertises everything allows; each session narrows it to what its
//!     agent advertised. `Provider.call("initialize")` returns the agent's
//!     handshake without a session.
//!   - Permission answers pick one of the agent's own options and never
//!     widen its scope: allow needs an allow_once option; allow_session and
//!     allow_always pick allow_always, else allow_once; deny picks
//!     reject_once, else reject_always. Without a reject option, deny
//!     answers cancelled, which in version 1 also cancels the turn. cancel
//!     cancels the turn. `PermissionResponse.native` `{"optionId": ...}`
//!     picks that option.
//!   - elicitation/create becomes `elicitation_request`; any other agent
//!     request becomes `native_request`, and `$/cancel_request` withdraws
//!     it.
//!   - Interrupt sends session/cancel once the prompt is written, answers
//!     pending permissions and elicitations cancelled, and waits for the
//!     turn to end; after `providerkit.interrupt_ack_timeout_ms` it fails
//!     with `timeout`. The agent is never killed; `close` stops it. A turn
//!     that does not complete closes its open tool calls.
//!   - Stop reasons other than end_turn and cancelled (max_tokens,
//!     max_turn_requests, refusal) complete the turn with
//!     `TurnResult.stop_reason` set. JSON-RPC -32000 becomes code
//!     "auth_required"; a session/prompt answered -32800 (request
//!     cancelled) ends the turn interrupted. `TurnResult.usage` stays empty: ACP reports the
//!     context size, not each turn's tokens.
//!   - There is no steer: steered input waits in the queue for the running
//!     turn to end.
//!   - Provider operations (check, listModels, listSessions, readHistory,
//!     deleteSession, call, login, logout) each start a short-lived agent
//!     process. listModels uses session/options when offered; otherwise it
//!     makes a session, in the given cwd only when the agent can delete
//!     it, then deletes or closes it. An agent without session/delete
//!     keeps that empty session, as it keeps one when start fails after
//!     session/new.
//!   - Sign-in: login sends authenticate (version 1) or auth/login
//!     (version 2) for a method the agent runs itself and reports
//!     `auth_updated`; the URL is empty, as the agent runs its own flow.
//!     The library never signs in on its own. Terminal, API-key, and
//!     paste-code methods are left to the host (`Options.env`).
//!   - `Options.client_fs` answers fs/read_text_file and fs/write_text_file
//!     inside the session cwd and additional_directories (symlinks
//!     resolved, failing closed; refusals answer -32602 with a
//!     "permission_denied" notice). `Options.client_terminal` runs
//!     terminal/* commands as `command_prefix` + command + args without a
//!     shell, in their own process group; closing the session kills them.
//!     The prefix is found on the launch PATH, and with a prefix a request
//!     env naming `LD_*` or `DYLD_*` is refused like a path outside.
//!     The library asks no permission of its own: the agent already asked.
//!     Off, these requests arrive as `native_request`.
//!   - Agent-specific events (unknown updates, extension notifications)
//!     arrive as `native` events named "acp/<name>"; the agent's complete
//!     config option list arrives as "acp/config_option_update".
const std = @import("std");
const agent = @import("agent");
const options = @import("options.zig");
const provider = @import("provider.zig");

pub const name = "acp";
pub const Options = options.Options;
pub const SessionOptions = options.SessionOptions;
pub const TurnOptions = options.TurnOptions;
pub const create = provider.create;

test {
    _ = options;
    _ = provider;
    _ = @import("model.zig");
    _ = @import("negotiate.zig");
    _ = @import("decode.zig");
    _ = @import("encode.zig");
    _ = @import("config.zig");
    _ = @import("turn_end.zig");
    _ = @import("connection.zig");
    _ = @import("translate.zig");
    _ = @import("tests.zig");
    _ = @import("tests_requests.zig");
    _ = @import("tests_provider.zig");
    _ = @import("client_fs.zig");
    _ = @import("tests_client.zig");
    _ = @import("live_test.zig");
}

test "registry creates named acp instances, and acp is not a default provider" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    var diag: agent.Diagnostics = .{};
    const p = try agent.registry.create(env, "acp:gemini", .of("{\"command\":[\"gemini\",\"--acp\"]}"), &diag);
    defer p.deinit();
    try std.testing.expectEqualStrings("acp", p.name());
    for (agent.registry.default_names) |n| try std.testing.expect(!std.mem.eql(u8, n, name));
}

test "start without a command fails with invalid_params" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const p = try create(env, .{});
    defer p.deinit();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.InvalidParams, p.start(.{}, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "options.command is required") != null);
}
