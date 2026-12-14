//! Starting an ACP session: the agent process, the initialize handshake,
//! session/new, session/resume, or session/load, the config the session
//! applies afterwards, and capability narrowing. A session this start
//! created is deleted (or closed) when a later step fails.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const log = std.log.scoped(.agent);

const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const config = @import("config.zig");
const negotiate = @import("negotiate.zig");
const translate = @import("translate.zig");
const options = @import("options.zig");
const client_fs = @import("client_fs.zig");
const Connection = kit.process_rpc.Connection;
const AcpSession = @import("session.zig").AcpSession;
const provider_module = @import("provider.zig");
const Provider = provider_module.Provider;

const name = @import("root.zig").name;

/// JSON-RPC "unsupported protocol version" (ACP version 2).
const unsupported_version_code = -32022;
/// JSON-RPC "resource not found", which ACP uses for unknown sessions.
const not_found_code = -32002;

/// `info` of a request naming a stored session, with the agent's "not
/// found" as `session_not_found`.
pub fn sessionNotFound(info: types.ErrorInfo) types.ErrorInfo {
    var out = info;
    if (info.rpc_code == not_found_code) out.kind = .session_not_found;
    return out;
}

/// The request that removes a session the agent no longer needs:
/// session/delete, else session/close, else none.
pub fn endSessionMethod(caps: model.AgentCaps) ?[]const u8 {
    return if (caps.delete_session) "session/delete" else if (caps.close_session) "session/close" else null;
}

/// Starts a session. Returns once the agent's session is open and
/// configured, so start-up failures surface here.
pub fn start(provider: *Provider, opts: agent.StartOptions, diag: ?*Diagnostics) Error!*agent.Session {
    try provider.options.validate(name, diag);
    if (opts.config.fork != null) return errors.unsupported(diag, name, "fork");
    if (opts.config.disallowed_tools.len > 0) return errors.unsupported(diag, name, "disallowed_tools (ACP cannot restrict an agent's tools)");
    const gpa = provider.env.gpa;
    const acp = try gpa.create(AcpSession);
    acp.* = .{
        .session = undefined,
        .provider = provider,
        .gpa = gpa,
        .io = provider.env.io,
        .cfg_arena = .init(gpa),
        .translator = .init(gpa, .v1),
    };
    const ca = acp.cfg_arena.allocator();
    acp.cfg = kit.clone(types.Config, ca, opts.config) catch |e| {
        acp.cfg_arena.deinit();
        gpa.destroy(acp);
        return e;
    };
    acp.cfg.cwd = kit.absDir(provider.env, ca, acp.cfg.cwd);
    if (provider.options.client_fs or provider.options.client_terminal) {
        acp.roots = client_fs.resolveRoots(acp.io, ca, acp.cfg.cwd, acp.cfg.additional_directories) catch |e| {
            acp.cfg_arena.deinit();
            gpa.destroy(acp);
            return e;
        };
    }
    acp.opts = kit.options(options.SessionOptions, ca, name, acp.cfg.provider_options, diag) catch |e| {
        acp.cfg_arena.deinit();
        gpa.destroy(acp);
        return e;
    };
    var start_opts = opts;
    start_opts.config = acp.cfg;
    acp.session = kit.initSession(provider.env, name, &AcpSession.vtable, provider_module.capabilities, start_opts);
    errdefer acp.session.deinit();
    // The provider-level flags follow the provider's methods, as
    // `Provider.capabilities` reports them.
    acp.session.capabilities = kit.deriveCapabilities(acp.session.capabilities, &AcpSession.vtable, &provider_module.vtable);
    acp.rt().setStarter(.{ .context = acp, .start = @import("session.zig").startQueued });
    try open(acp, diag);
    return &acp.session;
}

fn open(acp: *AcpSession, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ca = acp.cfg_arena.allocator();
    const provider = acp.provider;
    const cfg = &acp.cfg;

    const proc = try processOptions(provider, a, cfg.*);
    // Stored before it runs, so the handlers can answer the first line;
    // closing the session stops and frees it.
    const conn = try Connection.create(acp.rt().env, name, .{}, .{
        .context = acp,
        .request = AcpSession.onRequest,
        .notification = AcpSession.onNotification,
        .exit = AcpSession.onExit,
        .tap = if (cfg.wire_tap) AcpSession.onTap else null,
    });
    acp.conn = conn;
    try conn.run(proc, diag);

    acp.agent = try initialize(provider, conn, a, ca, diag);
    acp.translator.gen = acp.agent.generation;
    if (acp.agent.warning.len > 0) acp.rt().emitPayload(.{ .notice = .{ .level = .warning, .message = try std.fmt.allocPrint(a, "acp: {s}", .{acp.agent.warning}) } }, null);

    var session_cfg = cfg.*;
    if (acp.agent.generation == .v2) session_cfg.mcp_servers = try resolveCommands(acp, a, cfg.mcp_servers, proc.env.?);
    const resume_id = cfg.resume_id;
    const request: encode.SessionRequest = if (resume_id.len > 0) .{ .kind = .@"resume", .session_id = resume_id } else .{};
    const setup = try encode.sessionParams(a, acp.agent, session_cfg, request, acp.opts.extra_session_params, diag);
    acp.replaying.store(setup.replays, .release);
    var setup_diag: Diagnostics = .{};
    const raw = acp.rpc(setup.method, setup.params, 0, a, &setup_diag) catch |e| {
        acp.replaying.store(false, .release);
        const info = Diagnostics.of(&setup_diag, e);
        return errors.failWith(diag, if (request.kind == .@"resume") sessionNotFound(info) else info);
    };
    acp.replaying.store(false, .release);
    const result = try decode.sessionSetup(a, acp.agent.generation, JsonView.parseBytes(a, raw.bytes));
    const id = if (request.kind == .new) result.session_id else resume_id;
    if (id.len == 0) return errors.fail(diag, .protocol, "acp: {s} returned no sessionId", .{setup.method});
    acp.session_id = try ca.dupe(u8, id);
    acp.rt().setSessionId(id);

    configure(acp, a, setup, result, diag) catch |e| {
        if (request.kind == .new) discard(acp, a);
        return e;
    };
    acp.lock();
    const owned = acp.translator.info();
    acp.unlock();
    const info: types.SessionInfo = .{
        .id = id,
        .harness = name,
        .cwd = cfg.cwd,
        .model = owned.model,
        .effort = owned.effort,
        .permission_mode = owned.permission_mode,
        .title = owned.title,
        .version = acp.agent.version,
        .commands = owned.commands,
        .raw = raw,
    };
    acp.started = true;
    acp.rt().markStarted(info, request.kind == .@"resume");
}

/// The options that run the provider's agent for `cfg`: its directory,
/// its command prefix (else the provider's), and both environments.
pub fn processOptions(provider: *const Provider, a: Allocator, cfg: types.Config) Allocator.Error!kit.process.Options {
    var env_map: types.StringMap = .{};
    for ([_]?types.StringMap{ provider.options.env, cfg.env }) |layer| if (layer) |m| {
        for (m.map.keys(), m.map.values()) |key, value| try env_map.map.put(a, key, value);
    };
    return .{
        .provider = name,
        .argv = provider.options.command,
        .command_prefix = if (cfg.command_prefix.len > 0) cfg.command_prefix else provider.options.command_prefix,
        .cwd = cfg.cwd,
        .env = env_map,
        .unset_env = try std.mem.concat(a, []const u8, &.{ provider.options.unset_env, cfg.unset_env }),
    };
}

/// Sends request `method` on `conn` and returns its result. An error
/// answer fails with `protocol`, named after the method; `-32000` gets the
/// code `auth_required`.
pub fn rpc(conn: *Connection, method: []const u8, params: ?agent.json.RawJson, timeout_ms: i64, a: Allocator, diag: ?*Diagnostics) Error!agent.json.RawJson {
    var call_diag: Diagnostics = .{};
    return conn.call(method, params, .{ .timeout_ms = timeout_ms }, a, &call_diag) catch |e| {
        var info = Diagnostics.of(&call_diag, e);
        if (info.kind == .protocol) {
            const err: model.RpcError = .{ .code = info.rpc_code, .message = info.message, .data = info.data };
            info = err.info(.protocol);
            info.message = try std.fmt.allocPrint(a, "acp: {s}: {s}", .{ method, err.message });
        }
        return errors.failWith(diag, info);
    };
}

/// Sends initialize on `conn` and reads the result into the agent,
/// allocated in `ca`.
pub fn initialize(provider: *const Provider, conn: *Connection, a: Allocator, ca: Allocator, diag: ?*Diagnostics) Error!model.Agent {
    const opts = provider.options;
    const requested = opts.protocolVersion();
    const params = try negotiate.initializeParams(a, opts, diag);
    var call_diag: Diagnostics = .{};
    const raw = rpc(conn, "initialize", params, provider.startupTimeoutMs(), a, &call_diag) catch |e| {
        var info = Diagnostics.of(&call_diag, e);
        if (conn.hasExited()) {
            const exit = conn.exitInfo(a) catch info;
            info = .{ .kind = .exit, .message = try std.fmt.allocPrint(a, "acp: initialize: {s}", .{exit.message}), .stderr = exit.stderr };
        } else if (info.rpc_code == unsupported_version_code) {
            const supported = JsonView.parseBytes(a, if (info.data) |d| d.bytes else "null").get("supported");
            info.kind = .unsupported;
            info.message = try std.fmt.allocPrint(a, "{s} (the agent supports {s}); set max_protocol_version to a version it supports", .{
                info.message, if (supported.isNull()) "other versions" else (try supported.raw(a)).?.bytes,
            });
        } else if (info.kind == .protocol and requested >= 2) {
            info.message = try std.fmt.allocPrint(a, "{s}; an agent that rejects the version 2 handshake may work with max_protocol_version 1", .{info.message});
        }
        return errors.failWith(diag, info);
    };
    return negotiate.readResult(ca, requested, JsonView.parseBytes(a, raw.bytes), diag);
}

/// Narrows the capabilities to the agent and applies the config the
/// session request does not carry: model, effort, permission mode, title,
/// and the notices for what the agent cannot take.
fn configure(acp: *AcpSession, a: Allocator, setup: encode.SessionParams, result: model.SessionSetup, diag: ?*Diagnostics) Error!void {
    const cfg = acp.cfg;
    {
        acp.lock();
        defer acp.unlock();
        try acp.translator.setOptions(result.config_options);
        try acp.translator.setCommands(result.commands);
    }
    const ca = acp.cfg_arena.allocator();
    var caps = try negotiate.capabilities(ca, acp.session.capabilities, acp.agent, acp.provider.options, result.config_options);
    caps.permission_modes = try kit.clone([]const []const u8, ca, caps.permission_modes);
    // Fixed before start returns, so no reader races the write.
    acp.session.capabilities = caps;
    try kit.checkPermissionMode(name, cfg.permission_mode, caps.permission_modes, diag);

    var ignored: std.ArrayList([]const u8) = .empty;
    try ignored.appendSlice(a, setup.ignored);
    inline for (.{ "tools", "allowed_tools", "output_schema", "new_session_id", "service_tier", "ephemeral" }) |field| {
        const v = @field(cfg, field);
        const set = switch (@typeInfo(@TypeOf(v))) {
            .bool => v,
            .optional => v != null,
            .pointer => v.len > 0,
            else => @compileError("config field " ++ field),
        };
        if (set) try ignored.append(a, field);
    }
    for ([_]struct { []const u8, []const u8, model.Category }{ .{ "model", cfg.model, .model }, .{ "effort", cfg.effort, .thought_level } }) |setting| {
        if (setting[1].len == 0) continue;
        if (config.find(result.config_options, setting[2]) == null) try ignored.append(a, setting[0]);
    }
    if (cfg.title.len > 0 and !caps.set_title) try ignored.append(a, "title");
    if (setup.dropped_servers.len > 0) {
        const list = try std.mem.join(a, ", ", setup.dropped_servers);
        if (cfg.strict) return errors.fail(diag, .unsupported, "acp: the agent cannot run MCP servers {s} (config.strict is set)", .{list});
        acp.rt().emitPayload(.{ .notice = .{
            .level = .warning,
            .code = types.notice_code.mcp_servers_not_applied,
            .message = try std.fmt.allocPrint(a, "acp: the agent does not take the transport of MCP servers {s}", .{list}),
        } }, null);
    }
    if (try kit.ignoredConfig(a, name, cfg, ignored.items, diag)) |notice| acp.rt().emitPayload(notice, null);

    for ([_]struct { []const u8, model.Category }{ .{ cfg.model, .model }, .{ cfg.effort, .thought_level }, .{ cfg.permission_mode, .mode } }) |setting| {
        const value, const category = setting;
        if (value.len == 0) continue;
        const option = config.find(try acp.currentOptions(a), category) orelse continue;
        if (!std.mem.eql(u8, option.current, value)) try acp.setOption(category, value, diag);
    }
    if (cfg.title.len > 0 and caps.set_title) {
        _ = try acp.rpc("session/set_title", try acp.sessionParams(a, .{ .title = cfg.title }), 0, a, diag);
        acp.lock();
        defer acp.unlock();
        try acp.translator.setTitle(cfg.title);
    }
}

/// Deletes the session start created, or closes it when the agent cannot
/// delete sessions, so a failed start leaves nothing behind. Failures are
/// logged: the start's own error is the one to report.
fn discard(acp: *AcpSession, a: Allocator) void {
    const method = endSessionMethod(acp.agent.caps) orelse return;
    const params = acp.sessionParams(a, .{}) catch return log.err("acp: out of memory: {s} not sent for a failed start", .{method});
    var diag: Diagnostics = .{};
    _ = acp.rpc(method, params, acp.provider.shutdownGraceMs(), a, &diag) catch |e|
        log.warn("acp: {s} after a failed start failed: {s}", .{ method, Diagnostics.of(&diag, e).message });
}

/// `servers` with each relative stdio command found on the agent's PATH:
/// version 2 needs absolute commands. A command not found stays as it is,
/// and encoding reports it.
fn resolveCommands(acp: *AcpSession, a: Allocator, servers: ?std.json.ArrayHashMap(types.McpServer), env_map: types.StringMap) Allocator.Error!?std.json.ArrayHashMap(types.McpServer) {
    const configured = servers orelse return null;
    const path_list = env_map.map.get("PATH") orelse kit.getEnv(acp.rt().env, "PATH") orelse "";
    var out: std.json.ArrayHashMap(types.McpServer) = .{};
    for (configured.map.keys(), configured.map.values()) |key, server| {
        var copy = server;
        if (server.resolvedTransport() == .stdio and server.command.len > 0 and !std.fs.path.isAbsolute(server.command)) {
            if (kit.process.resolveExecutable(acp.rt().env, a, server.command, path_list)) |found| copy.command = found;
        }
        try out.map.put(a, key, copy);
    }
    return out;
}
