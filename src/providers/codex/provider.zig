//! The Codex provider: starts sessions on dedicated or shared app-servers,
//! checks the installation, lists models, and reads rate limits. Persisted
//! threads are in `history.zig`, sign-in and the provider event stream in
//! `login.zig`.
const std = @import("std");
const agent = @import("agent");
const session = @import("session.zig");
const history = @import("history.zig");
const login = @import("login.zig");
const control = @import("control.zig");
const decode = @import("decode.zig");
const options = @import("options.zig");
const Client = @import("client.zig").Client;
const CodexSession = session.CodexSession;
const Options = options.Options;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Diagnostics = agent.Diagnostics;
const Value = std.json.Value;
const Error = errors.Error;
const name = @import("root.zig").name;

pub const Provider = struct {
    env: agent.Env,
    /// Holds the options copy.
    arena: std.heap.ArenaAllocator,
    opts: Options,
    vtable: agent.providerkit.ProviderVTable,
    mutex: Io.Mutex = .init,
    shared: ?*Client = null,
    /// Events that belong to no session (`Provider.nextEvent`).
    events: providerkit.ProviderEvents,
    logins: login.Logins = .{},
};

pub fn capabilities(opts: Options) types.Capabilities {
    const modes = types.permission_mode;
    return .{
        .streaming = true,
        .reasoning_stream = true,
        .images = true,
        .steer = true,
        .continue_turn = true,
        .queue = true,
        .set_model = true,
        .set_effort = true,
        .permission_modes = &.{ modes.default, modes.accept_edits, modes.plan, modes.bypass, modes.read_only, modes.dont_ask, modes.auto },
        .permission_prompt = true,
        .user_questions = true,
        .elicitation = true,
        .host_tools = !opts.disable_experimental_api,
        .mcp_servers = true,
        .resume_session = true,
        .fork = true,
        .fork_at_turn = true,
        .rewind = true,
        .compact = true,
        .set_title = true,
        .stop_task = true,
        .rate_limits = true,
        .system_prompt = true,
        .turn_output_schema = true,
        .plans = true,
        .tasks = true,
        .subagents = true,
        .cost_reporting = false,
        .rate_limit_events = true,
        .hook_events = true,
        .goals = true,
        .tool_output_stream = true,
        .plan_stream = true,
        // A rewind of a legacy thread continues on a fork of it.
        .rewind_changes_session_id = true,
        .requests_from_subagents = true,
        .background_turns = true,
        .native_requests = true,
        .check = true,
        .list_models = true,
        .list_sessions = true,
        .read_history = true,
        .delete_session = true,
        .list_subagents = true,
        .provider_call = true,
    };
}

/// Creates the provider. `options` is copied.
pub fn create(env: agent.Env, provider_options: Options) !agent.Provider {
    const provider = try env.gpa.create(Provider);
    errdefer env.gpa.destroy(provider);
    provider.* = .{ .env = env, .arena = .init(env.gpa), .opts = undefined, .vtable = undefined, .events = .init(env, name) };
    errdefer provider.arena.deinit();
    provider.opts = try agent.providerkit.clone(Options, provider.arena.allocator(), provider_options);
    provider.vtable = .{
        .name = name,
        .capabilities = capabilities(provider.opts),
        .session = &CodexSession.vtable,
        .start = start,
        .deinit = deinit,
        .check = check,
        .list_models = listModels,
        .list_sessions = history.listSessions,
        .read_history = history.readHistory,
        .delete_session = history.deleteSession,
        .set_session_archived = history.setSessionArchived,
        .list_subagents = history.listSubagents,
        .call = call,
        .rate_limits = rateLimits,
        .next_event = nextEvent,
        .login = login.login,
        .cancel_login = login.cancelLogin,
        .logout = login.logout,
    };
    return .{ .ptr = provider, .vtable = &provider.vtable };
}

pub fn of(ptr: *anyopaque) *Provider {
    return @ptrCast(@alignCast(ptr));
}

/// Ends the event stream and stops the shared app-server, if any, ending
/// its sessions, and the app-server of sign-ins in progress.
fn deinit(ptr: *anyopaque) void {
    const provider = of(ptr);
    provider.events.close();
    // Stopped first: its reader runs the sign-in listener, which uses the
    // sign-in state login.deinit frees.
    if (provider.shared) |client| client.close();
    login.deinit(provider);
    if (provider.shared) |client| client.release();
    provider.events.deinit();
    provider.arena.deinit();
    provider.env.gpa.destroy(provider);
}

fn start(ptr: *anyopaque, opts: agent.StartOptions, diag: ?*Diagnostics) Error!*agent.Session {
    const provider = of(ptr);
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const owned = !provider.opts.shared_server;
    const experimental = !provider.opts.disable_experimental_api;
    _ = try providerkit.options(options.SessionOptions, a, name, opts.config.provider_options, diag);
    // Refused before an app-server starts.
    _ = try @import("wire.zig").checkConfig(a, opts.config, owned, experimental, diag);
    const codex = try CodexSession.create(provider.env, opts, owned, experimental, provider.vtable.capabilities, diag);
    const started = if (owned) Client.start(provider.env, provider.opts, .{
        .cwd = opts.config.cwd,
        .env = opts.config.env,
        .unset_env = opts.config.unset_env,
        .command_prefix = opts.config.command_prefix,
        .tap = if (opts.config.wire_tap) codex.rt() else null,
    }, diag) else sharedClient(provider, diag);
    const client = started catch |e| {
        codex.discard();
        return e;
    };
    codex.open(client, diag) catch |e| {
        // The client's wire tap points into the session: release it first.
        client.release();
        codex.discard();
        return e;
    };
    return &codex.session;
}

/// The shared app-server with a reference for the caller, started when
/// missing or exited. Its thread-less notifications reach the provider
/// stream.
pub fn sharedClient(provider: *Provider, diag: ?*Diagnostics) Error!*Client {
    provider.mutex.lockUncancelable(provider.env.io);
    defer provider.mutex.unlock(provider.env.io);
    if (provider.shared) |client| if (client.hasEnded()) {
        client.release();
        provider.shared = null;
    };
    if (provider.shared == null) provider.shared = try Client.start(provider.env, provider.opts, .{ .listener = login.listener(provider) }, diag);
    provider.shared.?.retain();
    return provider.shared.?;
}

/// The shared app-server, or a short-lived one. Release it when done.
pub fn acquire(provider: *Provider, diag: ?*Diagnostics) Error!*Client {
    if (provider.opts.shared_server) return sharedClient(provider, diag);
    return Client.start(provider.env, provider.opts, .{}, diag);
}

/// Sends an app-server method that needs no thread, such as account/read,
/// on the shared app-server or a short-lived one, and returns the result.
/// `opts.cwd` is unused: Codex methods carry their cwd in the params.
fn call(ptr: *anyopaque, a: Allocator, method: []const u8, params: ?agent.json.RawJson, _: types.CallOptions, diag: ?*Diagnostics) Error!?agent.json.RawJson {
    const client = try acquire(of(ptr), diag);
    defer client.release();
    return try client.callRaw(a, method, if (params) |raw| raw.bytes else null, .{}, diag);
}

fn nextEvent(ptr: *anyopaque, timeout: Io.Timeout) agent.providerkit.runtime.NextEventError!*agent.providerkit.runtime.OwnedEvent {
    return of(ptr).events.next(timeout);
}

/// Reads the account's usage windows with account/rateLimits/read on the
/// shared app-server or a short-lived one: the main Codex allowance first,
/// then model-specific ones, each with `limit_id` set. `opts.cwd` is
/// unused.
fn rateLimits(ptr: *anyopaque, a: Allocator, _: types.CallOptions, diag: ?*Diagnostics) Error![]const types.RateLimit {
    const client = try acquire(of(ptr), diag);
    defer client.release();
    const snapshots = try control.limitSnapshots(a, try client.callJson(a, "account/rateLimits/read", null, .{}, diag));
    var out: std.ArrayList(types.RateLimit) = .empty;
    for (snapshots.ids) |id| {
        const snapshot = JsonView.of(snapshots.by_id.map.get(id).?);
        try out.appendSlice(a, try decode.rateLimits(a, snapshot, providerkit.firstOf(&.{ snapshot.str("limitId"), id })));
    }
    return out.items;
}

/// Reports the installed version from "codex --version" and the sign-in
/// state from account/read.
fn check(ptr: *anyopaque, a: Allocator, _: ?*Diagnostics) Error!types.ProviderStatus {
    const provider = of(ptr);
    var status = providerkit.versionStatus(provider.env, a, providerkit.firstOf(&.{ provider.opts.path, "codex" }), provider.opts.env);
    if (!status.installed or status.@"error" != null) return status;
    var diag: Diagnostics = .{};
    const client = acquire(provider, &diag) catch |e| return providerkit.failedStatus(a, status, &diag, e);
    defer client.release();
    const response = client.callJson(a, "account/read", .{ .object = .empty }, .{}, &diag) catch |e|
        return providerkit.failedStatus(a, status, &diag, e);
    // A provider that needs no OpenAI sign-in, such as a local model, is
    // usable without an account.
    var auth: types.AuthStatus = .{ .authenticated = !response.flag("requiresOpenaiAuth"), .raw = try response.raw(a) };
    const account = response.get("account");
    if (account.object() != null) {
        auth.authenticated = true;
        auth.method = account.str("type");
        auth.email = account.str("email");
        auth.plan = account.str("planType");
    }
    status.auth = auth;
    return status;
}

/// Calls a cursor-paginated method until its last page and returns every
/// page's data.
fn listPages(client: *Client, a: Allocator, method: []const u8, params: *ObjectBuilder, diag: ?*Diagnostics) Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        const response = try client.callJson(a, method, params.value(), .{}, diag);
        try out.appendSlice(a, response.get("data").items());
        const cursor = response.str("nextCursor");
        if (cursor.len == 0) return out.items;
        // A cursor Codex already returned would page forever.
        if ((try seen.getOrPut(a, cursor)).found_existing) return errors.fail(diag, .protocol, "codex: {s} repeated the page cursor {s}", .{ method, cursor });
        try params.str("cursor", cursor);
    }
}

fn listModels(ptr: *anyopaque, a: Allocator, _: types.ListModelsOptions, diag: ?*Diagnostics) Error![]const types.Model {
    const provider = of(ptr);
    const client = try acquire(provider, diag);
    defer client.release();
    var params: ObjectBuilder = .init(a);
    try params.put("includeHidden", .{ .bool = false });
    const flex = client.atLeast("0.156.0");
    var out: std.ArrayList(types.Model) = .empty;
    for (try listPages(client, a, "model/list", &params, diag)) |value| {
        const native = JsonView.of(value);
        if (native.object() == null) continue;
        var model: types.Model = .{
            .id = providerkit.firstOf(&.{ native.str("model"), native.str("id") }),
            .display_name = native.str("displayName"),
            .description = native.str("description"),
            .is_default = native.flag("isDefault"),
            .default_effort = native.str("defaultReasoningEffort"),
            .default_service_tier = native.str("defaultServiceTier"),
            .raw = try native.raw(a),
        };
        var efforts: std.ArrayList([]const u8) = .empty;
        for (native.get("supportedReasoningEfforts").items()) |effort| try efforts.append(a, JsonView.of(effort).str("reasoningEffort"));
        model.efforts = efforts.items;
        var tiers: std.ArrayList([]const u8) = .empty;
        for (native.get("serviceTiers").items()) |tier| try tiers.append(a, JsonView.of(tier).str("id"));
        if (tiers.items.len == 0) try tiers.appendSlice(a, try native.get("additionalSpeedTiers").strings(a));
        // Every model takes flex from 0.156 on, though none lists it.
        if (flex and !providerkit.contains(tiers.items, "flex")) try tiers.append(a, "flex");
        model.service_tiers = tiers.items;
        try out.append(a, model);
    }
    return out.items;
}
