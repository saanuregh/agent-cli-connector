//! The Pi provider: drives the Pi coding agent through its RPC mode
//! ("pi --mode rpc").
//!
//! Pi has no permission system, host tools, or MCP flags of its own. The
//! provider loads a small bridge extension (bridge.ts, embedded) that adds
//! them through Pi's extension API: host tools are registered as Pi tools,
//! tool calls are gated through the uniform permission request flow, and
//! MCP servers are registered with pi.registerMcpServer. The bridge talks
//! to the host over the RPC extension UI channel.
//!
//! Mapping of `Config`:
//!
//!   - model ("provider/model" or a pattern), effort (thinking level),
//!     system_prompt, append_system_prompt, resume_id, fork, new_session_id,
//!     ephemeral, title, and disallowed_tools map to CLI flags.
//!   - permission_mode is enforced by the bridge: an empty mode keeps Pi's
//!     default of running every tool, which the info reports as bypass;
//!     default asks before tools that are not read-only, except
//!     allowed_tools, MCP approved_tools, host tools without
//!     needs_approval, and allow_session grants; accept_edits also runs
//!     edit and write without asking; read_only and plan refuse every tool
//!     that is not read-only, whatever allowed_tools and grants say;
//!     dont_ask runs read-only tools, allowed_tools, and MCP approved_tools,
//!     and refuses anything else; bypass runs everything. Without the
//!     bridge, or when it did not load, only an empty mode and bypass are
//!     accepted. When a session switch leaves the bridge unloaded under a
//!     gating mode, a notice with code "bridge_unloaded" is sent and send
//!     refuses turns until the bridge is back or the mode is bypass.
//!   - An allow_session answer approves the same bash command, the same
//!     path for edit and write, and the same tool otherwise. Grants end
//!     with new_session and switch_session.
//!   - additional_directories is ignored, because Pi does not sandbox file
//!     access; a "config_ignored" notice says so, and strict refuses it.
//!   - On resume, model is not passed on the command line. It is applied
//!     after start with set_model, and only when get_available_models lists
//!     it; otherwise the session keeps its recorded model.
//!   - service_tier (and `Input.service_tier`, from that turn on) is
//!     applied by the bridge to each provider request: as "service_tier"
//!     when the model lists the tier in its serviceTiers (`Model.
//!     service_tiers`), and "fast" as Anthropic's "speed" field on
//!     anthropic-messages models; other tiers send nothing. Without the
//!     bridge it is ignored with a "config_ignored" notice.
//!   - mcp_servers are registered by the bridge. Names may contain only
//!     letters, digits, "_", and "-", and names that differ only in "-" and
//!     "_" collide. always_load maps to Pi's "direct" exposure;
//!     enabled_tools hides the server's other tools through Pi's
//!     toolExposure; approved_tools run without asking; oauth is ignored
//!     with a "config_ignored" notice.
//!
//! Behavior worth knowing:
//!
//!   - Images are refused with `unsupported` when the current model does
//!     not list "image" input.
//!   - Rewind forks at the turn's prompt into a new session file in the
//!     same process, so the session ID changes (`session_id_changed` with
//!     reason `rewind`); the old file keeps the dropped turns. Live user
//!     message items carry their Pi entry ID as the item ID, which rewind,
//!     `Config.fork.at_turn`, and `Session.fork`'s `at_turn` accept.
//!   - Unsupported on Pi: `Input.continuation`, archive, and sign-in.
//!   - Pi 0.99.0 or newer is required: the bridge registers MCP servers
//!     with `pi.registerMcpServer`.
//!   - Interrupt clears Pi's queued steering and follow-up messages before
//!     it aborts; input queued by this library still runs afterwards.
//!   - A steer that Pi queues into the running run gets its own turn ID,
//!     which ends with the running turn's result. Its own `turn_started`
//!     (with `joined_turn_id`) comes when Pi echoes its text; a steer an
//!     interrupt clears from Pi's queue ends with code "prompt_dropped".
//!   - A deny answer's `PermissionResponse.message` reaches the model as
//!     the blocked tool call's result.
//!   - Plans from todo tools are `plan` items, one per run, updated in
//!     place; a compaction's item starts `in_progress` with the
//!     compaction. readHistory has no plan items, and its compaction
//!     items carry Pi's entry IDs, which live items do not know.
//!   - The bridge stores each input's `Input.turn_id` in an
//!     "agent-cli-turn" session entry after its user message, so history
//!     items have `input_turn_id` too. Messages sent without the bridge,
//!     and prompts Pi rewrites (skills, templates), have none.
//!   - Session switches (the new_session, switch_session, clone, and fork
//!     commands through `call`) and compact hold the session like a turn:
//!     they fail while a turn runs or input is queued, and input sent while
//!     they run waits for them.
//!   - send runs "/compact [instructions]" and "/autocompact
//!     [on|off|toggle]" through RPC, since Pi runs its built-in commands
//!     only in its terminal UI.
//!   - Input.output_schema needs the bridge. The bridge gives that turn a
//!     structured_output tool whose parameters are the schema (wrapped in a
//!     "value" property unless it is an object schema); a turn that ends
//!     without calling it fails with code "no_structured_output".
//!     Config.output_schema applies the same way to every turn without one.
//!   - pi-subagents agents and workflow runs are tasks (native kinds
//!     "pi-subagent", "pi-workflow"); nested and workflow agents name
//!     their parent in `parent_task_id`, and report their own usage.
//!     Agents stay running past the turn until pi-subagents reports them
//!     finished. stopTask stops a top-level agent through pi-subagents'
//!     RPC; `Capabilities.stop_task` says whether pi-subagents answered it
//!     when the session started.
//!   - `Provider.call` and listModels run a short-lived
//!     "pi --mode rpc --offline --no-session" without the bridge in the
//!     given cwd, or in an empty temporary directory.
//!   - Pi-specific events arrive as `native` events: "pi/queue_updated",
//!     "pi/ui_update", "pi/extension_error", "pi/entry_appended" (also
//!     for the bridge's own "agent-cli-turn" and "agent-cli-rewind"
//!     entries), and Pi's own type for unmapped messages.
const std = @import("std");
const agent = @import("agent");
const options = @import("options.zig");
const provider = @import("provider.zig");

pub const name = "pi";
pub const Options = options.Options;
pub const SessionOptions = options.SessionOptions;
pub const TurnOptions = options.TurnOptions;
pub const create = provider.create;

/// The bridge extension's TypeScript source, for hosts that place it
/// themselves (see `Options.bridge_path`).
pub const bridge_source = @import("bridge.zig").source;

test {
    _ = @import("decode.zig");
    _ = @import("tool_output.zig");
    _ = @import("history.zig");
    _ = @import("translate.zig");
    _ = @import("session.zig");
    _ = @import("input.zig");
    _ = @import("launch.zig");
    _ = @import("bridge_events.zig");
    _ = @import("subagents.zig");
    _ = @import("control.zig");
    _ = @import("tests.zig");
    _ = @import("live_test.zig");
    _ = provider;
}

test "capabilities follow the bridge setting" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const with = try create(env, .{});
    defer with.deinit();
    try std.testing.expect(with.capabilities().host_tools);
    const without = try create(env, .{ .disable_bridge = true, .extra_args = &.{"--offline"} });
    defer without.deinit();
    try std.testing.expect(!without.capabilities().host_tools);
    try std.testing.expectEqual(@as(usize, 0), without.capabilities().permission_modes.len);
}

/// A stand-in for "pi --mode rpc": answers every command, and after a fork
/// reports a new session ID.
const fake_pi_script =
    \\sid=s1
    \\while IFS= read -r line; do
    \\  id=${line#*\"id\":\"}; id=${id%%\"*}
    \\  case $line in
    \\  *'"type":"get_state"'*) data="{\"sessionId\":\"$sid\",\"sessionFile\":\"\"}";;
    \\  *'"type":"fork"'*) sid=s2; data='{"cancelled":false}';;
    \\  *'"type":"get_commands"'*) data='{"commands":[]}';;
    \\  *) data='{}';;
    \\  esac
    \\  printf '{"type":"response","id":"%s","success":true,"data":%s}\n' "$id" "$data"
    \\done
;

test "command_prefix launches Pi, and rewind forks with session_id_changed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const p = try create(env, .{ .disable_bridge = true, .path = "/nonexistent/pi" });
    defer p.deinit();
    var diag: agent.Diagnostics = .{};
    // The prefix runs the fake; the Pi path and its arguments become the
    // script's ignored positional parameters.
    const session = try p.start(.{ .config = .{ .command_prefix = &.{ "/bin/sh", "-c", fake_pi_script, "fake-pi" } } }, &diag);
    defer session.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = try session.rewind("entry-1", .{}, arena.allocator(), &diag);
    try std.testing.expect(result.forked);
    try std.testing.expectEqualStrings("s2", result.session_id);
    while (true) {
        const ev = try session.nextEvent(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        defer ev.destroy();
        if (ev.event.payload != .session_id_changed) continue;
        const change = ev.event.payload.session_id_changed;
        try std.testing.expectEqualStrings("s1", change.previous_id);
        try std.testing.expectEqualStrings("s2", change.id);
        try std.testing.expectEqual(.rewind, change.reason);
        break;
    }
}
