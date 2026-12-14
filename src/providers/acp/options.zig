//! ACP-specific settings: provider `Options`, per-session `SessionOptions`
//! (in `Config.provider_options`), and per-turn `TurnOptions` (in
//! `Input.provider_options`). All parse from JSON with snake_case names.
const std = @import("std");
const agent = @import("agent");
const RawJson = agent.json.RawJson;
const StringMap = agent.types.StringMap;
const errors = agent.providerkit.errors;
const Diagnostics = agent.Diagnostics;

/// The protocol version requested when `max_protocol_version` is zero: 2,
/// which a version 1 agent answers with 1. Version 2 is an ACP Preview;
/// `max_protocol_version: 1` keeps an agent on version 1.
pub const default_protocol_version: u16 = 2;
/// The newest protocol version this library speaks.
pub const latest_protocol_version: u16 = 2;

/// Configures the provider and every agent process it starts.
pub const Options = struct {
    /// The agent's command line: the executable, then its arguments, such
    /// as ["gemini", "--acp"]. Required. Run without a shell.
    command: []const []const u8 = &.{},
    /// Added to the environment of every agent process.
    env: ?StringMap = null,
    /// Inherited variables removed from it.
    unset_env: []const []const u8 = &.{},
    /// Words placed before `command` for every process the provider
    /// starts, such as a sandbox wrapper. `Config.command_prefix` replaces
    /// it for one session.
    command_prefix: []const []const u8 = &.{},
    /// Bounds the initialize handshake; zero means 60 s.
    startup_timeout_ms: i64 = 0,
    /// How long closing waits for a clean exit; zero means 5 s.
    shutdown_grace_ms: i64 = 0,
    /// Identify the host to the agent (clientInfo, or info in version 2).
    client_name: []const u8 = "",
    client_title: []const u8 = "",
    client_version: []const u8 = "",
    /// The highest ACP protocol version to request: 1, or 2 for "version 2
    /// where the agent has it, else version 1". Zero means
    /// `default_protocol_version`, or 1 when `client_fs` or
    /// `client_terminal` is on.
    max_protocol_version: u16 = 0,
    /// Answers the agent's fs/read_text_file and fs/write_text_file inside
    /// the session's directories. Protocol version 1 only.
    client_fs: bool = false,
    /// Runs the agent's terminal/* commands. Protocol version 1 only.
    client_terminal: bool = false,
    /// Merged into the client capabilities sent with initialize, such as
    /// {"_meta": {...}}.
    extra_client_capabilities: ?RawJson = null,

    /// The protocol version to request. The client file system and
    /// terminals exist only in version 1, so they cap it there.
    pub fn protocolVersion(o: Options) u16 {
        if (o.client_fs or o.client_terminal) return 1;
        return if (o.max_protocol_version == 0) default_protocol_version else o.max_protocol_version;
    }

    /// Fails with `invalid_params` when the options cannot start an agent.
    /// `registry.create` hides `create` errors, so every operation checks
    /// this first.
    pub fn validate(o: Options, provider: []const u8, diag: ?*Diagnostics) errors.Error!void {
        if (o.command.len == 0 or o.command[0].len == 0)
            return errors.fail(diag, .invalid_params, "{s}: options.command is required, such as [\"gemini\", \"--acp\"]", .{provider});
        if (o.max_protocol_version > latest_protocol_version)
            return errors.fail(diag, .invalid_params, "{s}: max_protocol_version {d} is not supported; use 1 or 2", .{ provider, o.max_protocol_version });
        if (o.max_protocol_version > 1 and (o.client_fs or o.client_terminal))
            return errors.fail(diag, .invalid_params, "{s}: client_fs and client_terminal exist only in protocol version 1; set max_protocol_version to 1", .{provider});
    }
};

/// Per-session settings, passed as `Config.provider_options`.
pub const SessionOptions = struct {
    /// Merged into the session/new, session/load, and session/resume
    /// params, such as {"_meta": {...}}.
    extra_session_params: ?RawJson = null,
};

/// Per-turn settings, passed as `Input.provider_options`.
pub const TurnOptions = struct {
    /// Merged into this turn's session/prompt params.
    extra_prompt_params: ?RawJson = null,
};

test "validate requires a command and a known version" {
    try std.testing.expectError(error.InvalidParams, (Options{}).validate("acp", null));
    try std.testing.expectError(error.InvalidParams, (Options{ .command = &.{""} }).validate("acp", null));
    try (Options{ .command = &.{"agent"} }).validate("acp", null);
    try (Options{ .command = &.{"agent"}, .max_protocol_version = 2 }).validate("acp", null);
    try std.testing.expectError(error.InvalidParams, (Options{ .command = &.{"agent"}, .max_protocol_version = 3 }).validate("acp", null));
}

test "version 2 is the default, and client fs and terminal cap it at 1" {
    try std.testing.expectEqual(@as(u16, 2), (Options{ .command = &.{"agent"} }).protocolVersion());
    try std.testing.expectEqual(@as(u16, 1), (Options{ .command = &.{"agent"}, .max_protocol_version = 1 }).protocolVersion());
    try std.testing.expectEqual(@as(u16, 1), (Options{ .command = &.{"agent"}, .client_fs = true }).protocolVersion());
    try std.testing.expectEqual(@as(u16, 1), (Options{ .command = &.{"agent"}, .client_terminal = true }).protocolVersion());
}

test "client fs and terminal need protocol version 1" {
    try (Options{ .command = &.{"agent"}, .client_fs = true }).validate("acp", null);
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.InvalidParams, (Options{ .command = &.{"agent"}, .client_terminal = true, .max_protocol_version = 2 }).validate("acp", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "protocol version 1") != null);
}
