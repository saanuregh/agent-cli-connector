//! The Claude Code provider: starting sessions and the provider-level
//! operations (check, models, persisted sessions).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;
const eql = kit.eql;

const options = @import("options.zig");
const session_mod = @import("session.zig");
const history = @import("history.zig");
const subagents = @import("subagents.zig");
const control = @import("control.zig");
const login = @import("login.zig");
const archive = @import("archive.zig");
const ClaudeSession = session_mod.ClaudeSession;
const name = @import("root.zig").name;

/// The policy file next to which the CLI refuses --strict-mcp-config, as
/// https://code.claude.com/docs/en/managed-mcp lists.
const managed_mcp_config = switch (builtin.os.tag) {
    .macos => "/Library/Application Support/ClaudeCode/managed-mcp.json",
    .windows => "C:\\Program Files\\ClaudeCode\\managed-mcp.json",
    else => "/etc/claude-code/managed-mcp.json",
};

pub const Provider = struct {
    env: agent.Env,
    /// Owns `options`.
    arena: std.heap.ArenaAllocator,
    options: options.Options,
    version_probe: @import("initialize.zig").VersionProbe = .{},
    /// The provider event stream: `auth_updated` after a sign-in or
    /// sign-out.
    events: kit.ProviderEvents,
    logins: login.Logins = .{},

    pub fn path(provider: *const Provider) []const u8 {
        return if (provider.options.path.len > 0) provider.options.path else "claude";
    }

    pub fn startupTimeoutMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.startup_timeout_ms, kit.default_startup_timeout_ms);
    }

    pub fn shutdownGraceMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.shutdown_grace_ms, kit.default_shutdown_grace_ms);
    }

    /// The Claude config directory a session uses.
    pub fn configDir(provider: *const Provider, a: Allocator, cfg: types.Config, diag: ?*Diagnostics) errors.Error![]const u8 {
        const key = "CLAUDE_CONFIG_DIR";
        if (cfg.env) |e| if (e.map.get(key)) |d| if (d.len > 0) return d;
        if (provider.options.env) |e| if (e.map.get(key)) |d| if (d.len > 0) return d;
        if (kit.getEnv(provider.env, key)) |d| if (d.len > 0) return d;
        return std.fs.path.join(a, &.{ try kit.homeDir(provider.env, diag), ".claude" });
    }
};

pub fn create(env: agent.Env, provider_options: options.Options) !agent.Provider {
    const provider = try env.gpa.create(Provider);
    provider.* = .{ .env = env, .arena = .init(env.gpa), .options = undefined, .events = .init(env, name) };
    provider.options = agent.providerkit.clone(options.Options, provider.arena.allocator(), provider_options) catch |e| {
        provider.arena.deinit();
        env.gpa.destroy(provider);
        return e;
    };
    return .{ .ptr = provider, .vtable = &.{
        .name = name,
        .capabilities = session_mod.provider_capabilities,
        .session = &ClaudeSession.vtable,
        .start = start,
        .deinit = deinit,
        .check = check,
        .list_models = listModels,
        .list_sessions = history.listSessions,
        .read_history = history.readHistory,
        .delete_session = history.deleteSession,
        .set_session_archived = archive.setSessionArchived,
        .list_subagents = subagents.listSubagents,
        .call = call,
        .rate_limits = rateLimits,
        .next_event = nextEvent,
        .login = login.login,
        .finish_login = login.finishLogin,
        .cancel_login = login.cancelLogin,
        .logout = login.logout,
    } };
}

fn deinit(ptr: *anyopaque) void {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    provider.events.close();
    login.deinit(provider);
    provider.events.deinit();
    provider.arena.deinit();
    provider.env.gpa.destroy(provider);
}

fn nextEvent(ptr: *anyopaque, timeout: Io.Timeout) agent.providerkit.runtime.NextEventError!*agent.providerkit.runtime.OwnedEvent {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    return provider.events.next(timeout);
}

fn start(ptr: *anyopaque, start_options: agent.StartOptions, diag: ?*Diagnostics) errors.Error!*agent.Session {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    return session_mod.start(provider, start_options, false, diag);
}

/// A short-lived session that loads only the given setting sources and no
/// MCP servers, hooks, or tools, and saves no transcript. It runs in `cwd`,
/// or in a temporary directory when `cwd` is empty.
const Isolated = struct {
    session: *agent.Session,
    dir: []const u8,
    /// The directory is the temporary one, deleted on close.
    temporary: bool,

    fn open(provider: *Provider, a: Allocator, setting_sources: []const []const u8, cwd: []const u8, diag: ?*Diagnostics) errors.Error!Isolated {
        const io = provider.env.io;
        const temporary = cwd.len == 0;
        const dir = if (temporary) try kit.tempDir(provider.env, a, "agent-claude", diag) else cwd;
        // Best-effort cleanup of the temporary directory.
        errdefer if (temporary) Io.Dir.cwd().deleteTree(io, dir) catch {};
        const strict = if (Io.Dir.cwd().access(io, managed_mcp_config, .{})) |_| false else |_| true;
        const provider_options = try RawJson.encode(a, .{
            .setting_sources = setting_sources,
            .settings = .{ .disableAllHooks = true },
            .builtin_tools = &[_][]const u8{},
            .strict_mcp_config = strict,
        });
        var env: types.StringMap = .{};
        try env.map.put(a, "ENABLE_CLAUDEAI_MCP_SERVERS", "false");
        try env.map.put(a, "CLAUDE_CODE_AUTO_CONNECT_IDE", "0");
        const session = try session_mod.start(provider, .{ .config = .{
            .cwd = dir,
            .ephemeral = true,
            .env = env,
            .provider_options = provider_options,
        } }, true, diag);
        return .{ .session = session, .dir = dir, .temporary = temporary };
    }

    /// The setting sources of a call in `cwd`: the user's, and the
    /// project's when there is a project.
    fn sources(cwd: []const u8) []const []const u8 {
        return if (cwd.len > 0) &.{ "user", "project", "local" } else &.{"user"};
    }

    fn close(isolated: Isolated, provider: *Provider) void {
        isolated.session.deinit();
        // Best-effort cleanup of the temporary directory.
        if (isolated.temporary) Io.Dir.cwd().deleteTree(provider.env.io, isolated.dir) catch {};
    }
};

/// `Provider.call`: sends control request `method` to a short-lived
/// process (`Isolated`) in `opts.cwd`; method "initialize" returns the
/// initialize response, with the commands, models, and account.
fn call(ptr: *anyopaque, a: Allocator, method: []const u8, params: ?RawJson, opts: types.CallOptions, diag: ?*Diagnostics) errors.Error!?RawJson {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const isolated = try Isolated.open(provider, a, Isolated.sources(opts.cwd), opts.cwd, diag);
    defer isolated.close(provider);
    const claude = ClaudeSession.of(isolated.session);
    if (eql(method, "initialize")) return RawJson.of(try claude.initRaw(a));
    const raw = try control.control(claude, a, method, params, .{}, diag);
    return if (raw.len == 0) null else RawJson.of(raw);
}

/// `Provider.rateLimits`: the plan usage windows as a short-lived process
/// of this provider sees them, never a live session's, whose environment
/// could name another account.
fn rateLimits(ptr: *anyopaque, a: Allocator, opts: types.CallOptions, diag: ?*Diagnostics) errors.Error![]const types.RateLimit {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const isolated = try Isolated.open(provider, a, Isolated.sources(opts.cwd), opts.cwd, diag);
    defer isolated.close(provider);
    return control.rateLimits(isolated.session, a, diag);
}

/// Reports the CLI version from "claude --version" and the sign-in state
/// from the account in a short-lived initialize handshake that loads no MCP
/// servers, hooks, or tools.
pub fn check(ptr: *anyopaque, a: Allocator, _: ?*Diagnostics) errors.Error!types.ProviderStatus {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    var status = kit.versionStatus(provider.env, a, provider.path(), provider.options.env);
    if (!status.installed or status.@"error" != null) return status;
    // A failed handshake is reported in the status, with its details.
    var open_diag: Diagnostics = .{};
    const isolated = Isolated.open(provider, a, &.{}, "", &open_diag) catch |e| return kit.failedStatus(a, status, &open_diag, e);
    defer isolated.close(provider);
    const init = JsonView.parseBytes(a, try ClaudeSession.of(isolated.session).initRaw(a));
    if (status.version.len == 0) status.version = init.str("claude_code_version");
    status.auth = try authStatus(a, init.get("account"));
    return status;
}

/// The sign-in state from the initialize response's account.
fn authStatus(a: Allocator, account: JsonView) Allocator.Error!types.AuthStatus {
    const provider = account.str("apiProvider");
    const key_source = account.str("apiKeySource");
    const token_source = account.str("tokenSource");
    var method: []const u8 = "";
    if (provider.len > 0 and !eql(provider, "firstParty")) {
        method = provider;
    } else if (key_source.len > 0 and !eql(key_source, "none")) {
        method = "apiKey";
    } else if ((token_source.len > 0 and !eql(token_source, "none")) or account.str("email").len > 0 or account.str("subscriptionType").len > 0) {
        method = "oauth";
    }
    return .{
        .authenticated = method.len > 0,
        .method = method,
        .email = account.str("email"),
        .plan = account.str("subscriptionType"),
        .raw = try account.raw(a),
    };
}

/// Bounds the context window read of `listModels`, like the one at start.
const context_usage_timeout_ms = 3000;

/// The models from the initialize handshake of a short-lived process. It
/// loads no MCP servers, hooks, or tools, but reads user settings, and the
/// project's in `opts.cwd`, so model overrides and gateway variables there
/// apply. The default model's context window comes from the process's
/// context usage; other models keep a window the CLI lists for them.
fn listModels(ptr: *anyopaque, a: Allocator, opts: types.ListModelsOptions, diag: ?*Diagnostics) errors.Error![]const types.Model {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const isolated = try Isolated.open(provider, a, Isolated.sources(opts.cwd), opts.cwd, diag);
    defer isolated.close(provider);
    const claude = ClaudeSession.of(isolated.session);
    const init = JsonView.parseBytes(a, try claude.initRaw(a));
    // Without an answer the default model's window stays unknown, so the
    // failure's details are not needed.
    var default_window: i64 = 0;
    if (control.control(claude, a, "get_context_usage", RawJson.of("{\"detail\":\"summary\"}"), .{ .timeout_ms = context_usage_timeout_ms }, null)) |usage| {
        default_window = JsonView.parseBytes(a, usage).int("maxTokens");
    } else |_| {}
    const list = init.get("models").items();
    const out = try a.alloc(types.Model, list.len);
    for (list, out) |value, *o| {
        const model = JsonView.of(value);
        const id = model.str("value");
        const resolved = model.str("resolvedModel");
        const is_default = eql(id, "default");
        o.* = .{
            .id = id,
            .display_name = model.str("displayName"),
            .description = model.str("description"),
            .is_default = is_default,
            .resolved_id = if (eql(resolved, id)) "" else resolved,
            .efforts = try model.get("supportedEffortLevels").strings(a),
            .context_window = if (model.int("contextWindow") > 0) model.int("contextWindow") else if (is_default) default_window else 0,
            .raw = try model.raw(a),
        };
    }
    return out;
}
