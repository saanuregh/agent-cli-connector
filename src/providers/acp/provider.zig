//! The ACP provider: options, static capabilities, and the operations
//! that need no session, each on a short-lived agent process (`Scratch`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const log = std.log.scoped(.agent);
const options = @import("options.zig");
const AcpSession = @import("session.zig").AcpSession;
const launch = @import("launch.zig");
const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const config = @import("config.zig");
const history = @import("history.zig");
const login = @import("login.zig");
const Connection = @import("connection.zig").Connection;

const name = @import("root.zig").name;

pub const Provider = struct {
    env: agent.Env,
    arena: std.heap.ArenaAllocator,
    options: options.Options,
    /// Sign-in results (`auth_updated`).
    events: kit.ProviderEvents,
    logins: login.Logins = .{},

    pub fn of(ptr: *anyopaque) *Provider {
        return @ptrCast(@alignCast(ptr));
    }

    pub fn startupTimeoutMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.startup_timeout_ms, kit.default_startup_timeout_ms);
    }

    pub fn shutdownGraceMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.shutdown_grace_ms, kit.default_shutdown_grace_ms);
    }
};

/// The upper bound: what the library can do with an agent that advertises
/// everything. Each session narrows it to what its agent advertised.
/// The method flags come from the vtables.
pub const capabilities: types.Capabilities = .{
    .streaming = true,
    .reasoning_stream = true,
    .images = true,
    .queue = true,
    .permission_prompt = true,
    .elicitation = true,
    .mcp_servers = true,
    .resume_session = true,
    .system_prompt = true,
    .plans = true,
    .tool_output_stream = true,
    .background_turns = true,
    .native_requests = true,
};

pub const vtable: kit.ProviderVTable = .{
    .name = name,
    .capabilities = capabilities,
    .session = &AcpSession.vtable,
    .start = start,
    .deinit = deinit,
    .check = check,
    .list_models = listModels,
    .list_sessions = history.listSessions,
    .read_history = history.readHistory,
    .delete_session = history.deleteSession,
    .call = call,
    .next_event = nextEvent,
    .login = login.login,
    .cancel_login = login.cancelLogin,
    .logout = login.logout,
};

/// Creates the provider. Options are checked when first used, because
/// `registry.create` reports `create` errors without details.
pub fn create(env: agent.Env, opts: options.Options) !agent.Provider {
    const provider = try env.gpa.create(Provider);
    provider.* = .{ .env = env, .arena = .init(env.gpa), .options = .{}, .events = .init(env, name) };
    provider.options = kit.clone(options.Options, provider.arena.allocator(), opts) catch |e| {
        provider.arena.deinit();
        env.gpa.destroy(provider);
        return e;
    };
    return .{ .ptr = provider, .vtable = &vtable };
}

fn deinit(ptr: *anyopaque) void {
    const provider = Provider.of(ptr);
    login.deinit(provider);
    provider.events.close();
    provider.events.deinit();
    provider.arena.deinit();
    provider.env.gpa.destroy(provider);
}

fn start(ptr: *anyopaque, opts: agent.StartOptions, diag: ?*Diagnostics) Error!*agent.Session {
    return launch.start(Provider.of(ptr), opts, diag);
}

fn nextEvent(ptr: *anyopaque, timeout: Io.Timeout) agent.NextEventError!*agent.OwnedEvent {
    return Provider.of(ptr).events.next(timeout);
}

/// A short-lived agent process for an operation that needs no session:
/// started, initialized, used, and stopped. It runs in `cwd`, or in an
/// empty temporary directory when `cwd` is empty. The agent's requests are
/// refused; its session/update notifications go to `updates` while set.
pub const Scratch = struct {
    provider: *Provider,
    /// Holds `agent`, `cwd`, and `temp_dir`.
    arena: std.heap.ArenaAllocator,
    conn: ?*Connection = null,
    agent: model.Agent = .{},
    /// Absolute: the given directory or the temporary one.
    cwd: []const u8 = "",
    temp_dir: []const u8 = "",
    /// Guards `conn` while starting and `updates`.
    mutex: Io.Mutex = .init,
    updates: ?Updates = null,

    pub const Updates = struct {
        context: *anyopaque,
        /// Runs on the reader task with the notification's params.
        run: *const fn (context: *anyopaque, a: Allocator, params: JsonView) void,
    };

    pub fn start(provider: *Provider, cwd: []const u8, diag: ?*Diagnostics) Error!*Scratch {
        try provider.options.validate(name, diag);
        const gpa = provider.env.gpa;
        const s = try gpa.create(Scratch);
        s.* = .{ .provider = provider, .arena = .init(gpa) };
        errdefer s.free();
        const a = s.arena.allocator();
        if (cwd.len > 0) {
            s.cwd = kit.absDir(provider.env, a, cwd);
        } else {
            s.temp_dir = try kit.tempDir(provider.env, a, "agent-acp", diag);
            s.cwd = s.temp_dir;
        }
        const conn = try Connection.start(provider.env, try launch.processOptions(provider, a, .{ .cwd = s.cwd }), .{
            .context = s,
            .request = onRequest,
            .notification = onNotification,
            .exit = onExit,
        }, diag);
        s.mutex.lockUncancelable(provider.env.io);
        s.conn = conn;
        s.mutex.unlock(provider.env.io);
        s.agent = try launch.initialize(provider, conn, a, a, diag);
        return s;
    }

    /// Sends request `method` and waits for its result, allocated in `a`.
    pub fn rpc(s: *Scratch, a: Allocator, method: []const u8, params: ?RawJson, diag: ?*Diagnostics) Error!RawJson {
        return launch.rpc(s.conn.?, method, params, 0, a, diag);
    }

    /// Sends request `method` and parses its result in `a`.
    pub fn rpcJson(s: *Scratch, a: Allocator, method: []const u8, params: ?RawJson, diag: ?*Diagnostics) Error!JsonView {
        return JsonView.parseBytes(a, (try s.rpc(a, method, params, diag)).bytes);
    }

    pub fn setUpdates(s: *Scratch, updates: ?Updates) void {
        s.mutex.lockUncancelable(s.provider.env.io);
        defer s.mutex.unlock(s.provider.env.io);
        s.updates = updates;
    }

    /// Stops the agent before the calls it may still be answering are
    /// freed; safe from another thread while a call waits.
    pub fn stop(s: *Scratch) void {
        if (s.conn) |conn| conn.stop(s.provider.shutdownGraceMs());
    }

    pub fn deinit(s: *Scratch) void {
        s.free();
    }

    fn free(s: *Scratch) void {
        const env = s.provider.env;
        if (s.conn) |conn| {
            conn.stop(s.provider.shutdownGraceMs());
            conn.destroy();
        }
        // Best effort: a left-over directory under TMPDIR is harmless.
        if (s.temp_dir.len > 0) Io.Dir.cwd().deleteTree(env.io, s.temp_dir) catch |e|
            log.debug("acp: removing {s} failed: {t}", .{ s.temp_dir, e });
        s.arena.deinit();
        env.gpa.destroy(s);
    }

    fn onRequest(context: *anyopaque, _: Allocator, id: RawJson, method: []const u8, _: JsonView, _: []const u8) void {
        const s: *Scratch = @ptrCast(@alignCast(context));
        s.mutex.lockUncancelable(s.provider.env.io);
        const conn = s.conn;
        s.mutex.unlock(s.provider.env.io);
        var diag: Diagnostics = .{};
        const c = conn orelse return;
        c.replyError(id, -32601, "Method not found", &diag) catch |e|
            log.warn("acp: refusing {s} failed: {s}", .{ method, Diagnostics.of(&diag, e).message });
    }

    fn onNotification(context: *anyopaque, a: Allocator, method: []const u8, params: JsonView, _: []const u8) void {
        const s: *Scratch = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, method, "session/update")) return;
        s.mutex.lockUncancelable(s.provider.env.io);
        defer s.mutex.unlock(s.provider.env.io);
        if (s.updates) |u| u.run(u.context, a, params);
    }

    fn onExit(_: *anyopaque, _: ?types.ErrorInfo) void {}
};

/// Starts the agent and reads its handshake: `installed` once initialize
/// succeeded, its version, and the sign-in state from auth/status when the
/// agent offers it. A missing executable is reported in `error`.
fn check(ptr: *anyopaque, a: Allocator, _: ?*Diagnostics) Error!types.ProviderStatus {
    const provider = Provider.of(ptr);
    const command = provider.options.command;
    var status: types.ProviderStatus = .{ .executable = if (command.len > 0) command[0] else "" };
    var diag: Diagnostics = .{};
    const s = Scratch.start(provider, "", &diag) catch |e| return kit.failedStatus(a, status, &diag, e);
    defer s.deinit();
    status.installed = true;
    status.version = try a.dupe(u8, s.agent.version);
    if (s.agent.caps.auth_status) {
        const result = s.rpcJson(a, "auth/status", .of("{}"), &diag) catch |e| return kit.failedStatus(a, status, &diag, e);
        // "not_required" (such as a local model) needs no sign-in either;
        // "unknown" and custom states count as not signed in.
        const state = result.str("state");
        status.auth = .{ .authenticated = std.mem.eql(u8, state, "authenticated") or std.mem.eql(u8, state, "not_required"), .raw = try result.raw(a) };
    }
    return status;
}

/// The choices of the agent's model option. Read with session/options
/// when offered; otherwise from a session made for it and then deleted
/// (or closed). That session is made in `opts.cwd` only when the agent can
/// delete it, else in a temporary directory, so no project collects
/// sessions it cannot remove.
fn listModels(ptr: *anyopaque, a: Allocator, opts: types.ListModelsOptions, diag: ?*Diagnostics) Error![]const types.Model {
    const provider = Provider.of(ptr);
    const s = try Scratch.start(provider, "", diag);
    defer s.deinit();
    const caps = s.agent.caps;
    const gen = s.agent.generation;
    const cwd = if (opts.cwd.len > 0) kit.absDir(provider.env, a, opts.cwd) else "";
    const found: []const model.ConfigOption = if (caps.session_options) blk: {
        var params: ObjectBuilder = .init(a);
        try params.str("cwd", kit.firstOf(&.{ cwd, s.temp_dir }));
        const result = try s.rpcJson(a, "session/options", try params.toRaw(), diag);
        break :blk (try decode.sessionSetup(a, gen, result)).config_options;
    } else blk: {
        const dir = if (caps.delete_session and cwd.len > 0) cwd else s.temp_dir;
        const setup = try encode.sessionParams(a, s.agent, .{ .cwd = dir }, .{}, null, diag);
        const result = try decode.sessionSetup(a, gen, try s.rpcJson(a, setup.method, setup.params, diag));
        if (result.session_id.len == 0) return errors.fail(diag, .protocol, "acp: {s} returned no sessionId", .{setup.method});
        const method = if (caps.delete_session) "session/delete" else if (caps.close_session) "session/close" else "";
        if (method.len > 0) {
            var params: ObjectBuilder = .init(a);
            try params.str("sessionId", result.session_id);
            _ = try s.rpc(a, method, try params.toRaw(), diag);
        }
        break :blk result.config_options;
    };
    const option = config.find(found, .model) orelse return &.{};
    // The choices are already in `a`: the result was parsed there.
    const out = try a.alloc(types.Model, option.choices.len);
    for (option.choices, out) |choice, *m| m.* = .{
        .id = choice.value,
        .display_name = choice.name,
        .description = choice.description,
        .is_default = std.mem.eql(u8, choice.value, option.current),
    };
    return out;
}

/// Sends request `method` to a short-lived agent in `opts.cwd` and returns
/// its result. "initialize" returns the agent's answer to the handshake
/// the call already made.
fn call(ptr: *anyopaque, a: Allocator, method: []const u8, params: ?RawJson, opts: types.CallOptions, diag: ?*Diagnostics) Error!?RawJson {
    const s = try Scratch.start(Provider.of(ptr), opts.cwd, diag);
    defer s.deinit();
    if (std.mem.eql(u8, method, "initialize")) return try kit.clone(?RawJson, a, s.agent.raw);
    return try s.rpc(a, method, params, diag);
}
