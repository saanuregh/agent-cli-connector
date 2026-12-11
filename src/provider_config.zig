//! Config, capability, and fork helpers the built-in providers share,
//! exported as `agent.providerkit.*`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const session = @import("session.zig");
const errors = @import("errors.zig");
const kit = @import("providerkit.zig");
const SessionVTable = session.SessionVTable;
const ProviderVTable = @import("provider.zig").ProviderVTable;
const Diagnostics = errors.Diagnostics;
const firstOf = kit.firstOf;
const sortedKeys = kit.sortedKeys;

/// Fails with `invalid_params` unless `cfg` names at most one stored
/// session: `resume_id` or `fork`, with `fork.id` set.
pub fn checkResume(cfg: types.Config, diag: ?*errors.Diagnostics) errors.Error!void {
    const f = cfg.fork orelse return;
    if (cfg.resume_id.len > 0) return errors.fail(diag, .invalid_params, "config.resume_id and config.fork cannot both be set", .{});
    _ = f;
}

/// Fails unless `cfg.fork` names the session to copy. An empty `fork.id`
/// means "the session the provider picks", which only Claude's `continue`
/// option supports; every other provider calls this.
pub fn requireForkId(cfg: types.Config, diag: ?*errors.Diagnostics) errors.Error!void {
    if (cfg.fork) |f| if (f.id.len == 0) return errors.fail(diag, .invalid_params, "config.fork.id is empty", .{});
}

/// Fails unless a continuation (`Input.continuation`) is valid: no text or
/// parts, queue delivery (`invalid_params`), and a harness with
/// `continue_turn` (`unsupported`).
pub fn checkContinuation(in: types.Input, capabilities: types.Capabilities, harness: []const u8, diag: ?*errors.Diagnostics) errors.Error!void {
    if (!in.continuation) return;
    if (in.text.len > 0 or in.parts.len > 0) return errors.fail(diag, .invalid_params, "a continuation has no text or parts", .{});
    if (in.delivery != .queue) return errors.fail(diag, .invalid_params, "a continuation needs queue delivery", .{});
    if (!capabilities.continue_turn) return errors.unsupported(diag, harness, "continue_turn");
}

/// Whether the session's title or first or last prompt contains `query`,
/// ignoring case (`ListSessionsOptions.query`). An empty query matches
/// every session.
pub fn matchesQuery(summary: types.SessionSummary, query: []const u8) bool {
    if (query.len == 0) return true;
    for ([_][]const u8{ summary.title, summary.first_prompt, summary.last_prompt }) |text| {
        if (std.ascii.findIgnoreCase(text, query) != null) return true;
    }
    return false;
}

test matchesQuery {
    const summary: types.SessionSummary = .{ .id = "parser-1", .title = "Fix Bug", .first_prompt = "look at the PARSER", .last_prompt = "ship it", .cwd = "/src/lexer" };
    try std.testing.expect(matchesQuery(summary, ""));
    try std.testing.expect(matchesQuery(summary, "fix bug"));
    try std.testing.expect(matchesQuery(summary, "parser"));
    try std.testing.expect(matchesQuery(summary, "SHIP"));
    try std.testing.expect(!matchesQuery(summary, "lexer"));
    try std.testing.expect(!matchesQuery(summary, "parser-1"));
    try std.testing.expect(!matchesQuery(.{}, "x"));
}

test inheritConfig {
    const parent_tools = [_]types.ToolDef{.{ .name = "lookup" }};
    const own_tools = [_]types.ToolDef{.{ .name = "own" }};
    const base: types.Config = .{ .tools = &parent_tools };
    try std.testing.expectEqualStrings("lookup", inheritConfig(.{}, base, .{}, true).tools[0].name);
    try std.testing.expectEqual(@as(usize, 0), inheritConfig(.{}, base, .{}, false).tools.len);
    try std.testing.expectEqualStrings("own", inheritConfig(.{ .tools = &own_tools }, base, .{}, true).tools[0].name);
}

test checkContinuation {
    const caps: types.Capabilities = .{ .continue_turn = true };
    try checkContinuation(.{ .text = "hi" }, .{}, "h", null);
    try checkContinuation(.{ .continuation = true }, caps, "h", null);
    try std.testing.expectError(error.InvalidParams, checkContinuation(.{ .continuation = true, .text = "hi" }, caps, "h", null));
    try std.testing.expectError(error.InvalidParams, checkContinuation(.{ .continuation = true, .delivery = .steer }, caps, "h", null));
    try std.testing.expectError(error.Unsupported, checkContinuation(.{ .continuation = true }, .{}, "h", null));
}

/// The stored session `cfg` continues or copies; empty for a new session.
pub fn storedSessionId(cfg: types.Config) []const u8 {
    return if (cfg.fork) |f| f.id else cfg.resume_id;
}

/// The native turn a fork is cut after; empty keeps the whole history.
pub fn forkAtTurn(cfg: types.Config) []const u8 {
    return if (cfg.fork) |f| f.at_turn else "";
}

/// `declared` with the method flags taken from the vtables, so they cannot
/// disagree with what the methods do. Without `provider`, the
/// provider-level flags stay as declared.
pub fn deriveCapabilities(declared: types.Capabilities, sessions: *const SessionVTable, provider: ?*const ProviderVTable) types.Capabilities {
    var c = declared;
    c.set_model = sessions.set_model != null;
    c.set_effort = sessions.set_effort != null;
    c.set_title = sessions.set_title != null;
    c.compact = sessions.compact != null;
    c.rewind = sessions.rewind != null;
    c.stop_task = sessions.stop_task != null;
    c.fork = sessions.fork != null;
    c.set_permission_mode = sessions.set_permission_mode != null;
    c.set_goal = sessions.set_goal != null;
    c.rate_limits = sessions.rate_limits != null;
    c.call = sessions.call != null;
    if (provider) |p| {
        c.check = p.check != null;
        c.list_models = p.list_models != null;
        c.list_sessions = p.list_sessions != null;
        c.read_history = p.read_history != null;
        c.delete_session = p.delete_session != null;
        c.list_subagents = p.list_subagents != null;
        c.archive_session = p.set_session_archived != null;
        c.login = p.login != null;
        c.provider_call = p.call != null;
        // One flag for both methods: set when either reaches the harness.
        c.rate_limits = c.rate_limits or p.rate_limits != null;
    }
    return c;
}

/// Whether a fork started with `opts` keeps `parent`'s tool handler, which
/// `Session.fork` passes on when `opts` names none.
pub fn keepsToolHandler(opts: session.StartOptions, parent: *const session.Session) bool {
    const own = opts.tool_handler orelse return parent.tool_handler == null;
    const theirs = parent.tool_handler orelse return false;
    return own.context == theirs.context and own.call == theirs.call;
}

/// `cfg` with unset fields taken from the live session and then from the
/// session's original config, for forks. Tool definitions come only with
/// the handler that runs them: they are inherited when the fork keeps the
/// parent's tool handler (`keepsToolHandler`).
pub fn inheritConfig(cfg: types.Config, base: types.Config, live: types.SessionInfo, keeps_tool_handler: bool) types.Config {
    var out = cfg;
    out.cwd = firstOf(&.{ cfg.cwd, base.cwd, live.cwd });
    out.model = firstOf(&.{ cfg.model, live.model, base.model });
    out.effort = firstOf(&.{ cfg.effort, live.effort, base.effort });
    out.permission_mode = firstOf(&.{ cfg.permission_mode, live.permission_mode, base.permission_mode });
    out.system_prompt = firstOf(&.{ cfg.system_prompt, base.system_prompt });
    out.append_system_prompt = firstOf(&.{ cfg.append_system_prompt, base.append_system_prompt });
    if (cfg.output_schema == null) out.output_schema = base.output_schema;
    out.ephemeral = cfg.ephemeral or base.ephemeral;
    if (cfg.mcp_servers == null) out.mcp_servers = base.mcp_servers;
    if (cfg.tools.len == 0 and keeps_tool_handler) out.tools = base.tools;
    if (cfg.allowed_tools.len == 0) out.allowed_tools = base.allowed_tools;
    if (cfg.disallowed_tools.len == 0) out.disallowed_tools = base.disallowed_tools;
    if (cfg.additional_directories.len == 0) out.additional_directories = base.additional_directories;
    if (cfg.env == null) out.env = base.env;
    if (cfg.unset_env.len == 0) out.unset_env = base.unset_env;
    if (cfg.command_prefix.len == 0) out.command_prefix = base.command_prefix;
    if (cfg.event_buffer_limit == 0) out.event_buffer_limit = base.event_buffer_limit;
    out.wire_tap = cfg.wire_tap or base.wire_tap;
    out.include_raw = cfg.include_raw or base.include_raw;
    if (cfg.provider_options == null) out.provider_options = base.provider_options;
    return out;
}

/// For config fields the harness ignores: fails when `cfg.strict` is set,
/// otherwise returns the `config_ignored` notice to emit after
/// `session_started` (null when nothing is ignored).
pub fn ignoredConfig(a: Allocator, provider: []const u8, cfg: types.Config, ignored: []const []const u8, diag: ?*Diagnostics) errors.Error!?types.Event.Payload {
    if (ignored.len == 0) return null;
    const list = try std.mem.join(a, ", ", ignored);
    if (cfg.strict) return errors.fail(diag, .unsupported, "{s}: {s} not supported (config.strict is set)", .{ provider, list });
    return .{ .notice = .{
        .level = .warning,
        .code = "config_ignored",
        .message = try std.fmt.allocPrint(a, "{s} ignores {s}", .{ provider, list }),
    } };
}

/// "mcp_servers[<name>].<field>" for each MCP server, in name order, that
/// sets `field` (true, or not null), for `ignoredConfig`.
pub fn mcpServersSetting(a: Allocator, cfg: types.Config, comptime field: []const u8) Allocator.Error![]const []const u8 {
    const servers = cfg.mcp_servers orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (try sortedKeys(a, servers.map.keys())) |key| {
        const value = @field(servers.map.get(key).?, field);
        const set = switch (@typeInfo(@TypeOf(value))) {
            .bool => value,
            .optional => value != null,
            else => @compileError("mcpServersSetting: " ++ field ++ " is neither a bool nor optional"),
        };
        if (set) try out.append(a, try std.fmt.allocPrint(a, "mcp_servers[{s}]." ++ field, .{key}));
    }
    return out.items;
}

/// Fails unless `mode` is empty or one of `supported`.
pub fn checkPermissionMode(provider: []const u8, mode: []const u8, supported: []const []const u8, diag: ?*Diagnostics) errors.Error!void {
    if (mode.len == 0) return;
    for (supported) |s| if (std.mem.eql(u8, s, mode)) return;
    return errors.fail(diag, .unsupported, "{s}: permission mode {s} is not supported", .{ provider, mode });
}
