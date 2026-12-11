//! The Claude Code provider. It drives the `claude` CLI through its
//! stream-json control protocol, the protocol the official TypeScript Agent
//! SDK speaks.
//!
//! Mapping of `Config`:
//!   - model, effort, permission_mode, system_prompt, append_system_prompt,
//!     resume_id, fork, new_session_id (a UUID), ephemeral, title,
//!     mcp_servers, allowed_tools, disallowed_tools, and
//!     additional_directories map to CLI flags or initialize fields. From
//!     Claude Code 2.1.326 (read with `claude --version` once per provider;
//!     skipped with a command_prefix, which keeps argv delivery)
//!     mcp_servers go in the initialize request; from 2.1.327 also
//!     disallowed_tools, additional_directories, and inline settings and
//!     managed settings. `start` fails with code
//!     "initialize_fields_not_delivered" when the CLI does not confirm one
//!     of them; unconfirmed MCP servers only send a notice with code
//!     "mcp_servers_not_applied". Uniform permission modes map to the
//!     native ones (accept_edits is "acceptEdits", bypass is
//!     "bypassPermissions", dont_ask is "dontAsk"); read_only runs as
//!     "dontAsk" with Read, Glob, and Grep allowed at launch, and the host
//!     tool server refuses tools without `ToolDef.read_only` while in it.
//!   - output_schema becomes --json-schema for every turn; a per-turn
//!     `Input.output_schema` is refused.
//!   - fork becomes --fork-session, and `Fork.at_turn` --resume-session-at,
//!     resolved from the session transcript. `Session.fork` instead copies
//!     the transcript into a new session first (writing the side records
//!     SDK 0.3.341's forkSession writes), cut at its `at_turn`, and resumes
//!     that copy, so the fork persists before its first turn; an ephemeral
//!     fork keeps the flags.
//!   - service_tier and `Input.service_tier` are ignored.
//!   - command_prefix goes before the CLI executable.
//!   - tools are served by an in-process MCP server (named "host" unless
//!     `SessionOptions.tool_server_name` says otherwise); the model sees
//!     them as "mcp__host__<name>". A tool with needs_approval gets the
//!     "always_ask" policy; other tools are allowed tools.
//!   - mcp_servers[*].enabled_tools is refused (use disallowed_tools).
//!   - unset_env is removed together with the variables that mark a parent
//!     Claude Code session and NODE_OPTIONS, DEBUG, and
//!     CLAUDE_CODE_AGENT_PROGRESS_SUMMARIES.
//!
//! Behavior worth knowing:
//!   - Input sent during a turn goes to the CLI's own queue with a
//!     priority: queue is "later", steer "next", and interrupt "now"
//!     (`TurnOptions.priority` overrides it). A message the CLI folds into
//!     the running turn joins it: its own `turn_started` (with
//!     `joined_turn_id`) comes when the CLI echoes or starts it, or at the
//!     latest with the turn's result, and it ends with that turn's result.
//!     A message the CLI cancels before it ran ends with code
//!     "prompt_dropped".
//!   - `Input.continuation` restarts the CLI at the point where the last
//!     turn stopped and sends "Continue from where you left off." The
//!     session ID stays; it fails while a turn runs and on an ephemeral
//!     session.
//!   - Rewind drops the turn in place with the CLI's rewind; files are
//!     restored with rewind_files when the session runs with
//!     `SessionOptions.enable_file_checkpointing` (`Capabilities.
//!     rewind_files`). It never forks.
//!   - Dialogs arrive as `native_request` with method "request_user_dialog"
//!     (kinds in `SessionOptions.supported_dialog_kinds`); an error answer
//!     is sent as cancelled. `SessionOptions.hooks` callbacks arrive as
//!     `native_request` with method "hook_callback".
//!   - Crons and wakeups (CronCreate, ScheduleWakeup, /loop) are tasks of
//!     native kind "cron" and "wakeup", read from Stop and SubagentStop
//!     hooks; `stopTask` refuses them, and they end with the process.
//!   - `Session.call` sends any control request subtype; "rewind" with
//!     {"turn_id"} returns the rewind result, and "mcp_set_servers" keeps
//!     the host tool server.
//!   - Unknown system messages become `native` events named
//!     "claude/<subtype>".
//!
//! Provider-level operations run short-lived CLI processes: `Provider.call`
//! (a control request, or "initialize"), `Provider.rateLimits`, `check`, and
//! `listModels`. `archiveSession` writes the SDK's archived.json mark file
//! beside the transcript. `login` runs `claude auth login` and reads only
//! the sign-in link, which must point at claude.ai, claude.com, or
//! anthropic.com; the result is an `auth_updated` event on the provider
//! stream (see login.zig for the limits).
const std = @import("std");
const agent = @import("agent");
const options = @import("options.zig");
const provider = @import("provider.zig");

pub const name = "claude";
pub const Options = options.Options;
pub const SessionOptions = options.SessionOptions;
pub const TurnOptions = options.TurnOptions;
pub const Thinking = options.Thinking;
pub const Plugin = options.Plugin;
pub const HookMatcher = options.HookMatcher;
pub const protocol_version = options.protocol_version;

/// Creates the provider. `options` is copied.
pub fn create(env: agent.Env, opts: Options) !agent.Provider {
    return provider.create(env, opts);
}

test {
    _ = @import("decode.zig");
    _ = @import("session.zig");
    _ = @import("translate.zig");
    _ = @import("host_tools.zig");
    _ = @import("permissions.zig");
    _ = @import("history.zig");
    _ = @import("history_fork.zig");
    _ = @import("history_fork_chain.zig");
    _ = @import("history_fork_cut.zig");
    _ = @import("history_fork_data_flow.zig");
    _ = @import("history_fork_records.zig");
    _ = @import("history_fork_title.zig");
    _ = @import("archive.zig");
    _ = @import("crons.zig");
    _ = @import("login.zig");
    _ = @import("subagents.zig");
    _ = @import("translate_test.zig");
    _ = @import("translate_events_test.zig");
    _ = @import("history_test.zig");
    _ = @import("launch_test.zig");
    _ = @import("features_test.zig");
    _ = @import("live_test.zig");
}
