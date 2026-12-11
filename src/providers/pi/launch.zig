//! Starting a Pi session: the configuration checks, the pi command line,
//! the bridge's configuration, and the startup handshake.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const kit = agent.providerkit;
const RawJson = agent.json.RawJson;
const Session = agent.Session;
const Process = agent.providerkit.process.Process;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const eql = kit.eql;

const decode = @import("decode.zig");
const bridge = @import("bridge.zig");
const control = @import("control.zig");
const options = @import("options.zig");
const pi_session = @import("session.zig");
const PiSession = pi_session.PiSession;
const Provider = @import("provider.zig").Provider;

const name = @import("root.zig").name;

/// Launches a session. Returns once Pi answered its first command, so
/// startup failures surface here.
pub fn start(provider: *Provider, opts: agent.StartOptions, diag: ?*Diagnostics) Error!*Session {
    try kit.requireForkId(opts.config, diag);
    try provider.requireVersion(diag);
    const gpa = provider.env.gpa;
    const pi = try gpa.create(PiSession);
    pi.* = .{
        .session = undefined,
        .provider = provider,
        .gpa = gpa,
        .io = provider.env.io,
        .cfg_arena = .init(gpa),
        .translator = undefined,
        .line_arena = .init(gpa),
    };
    const ca = pi.cfg_arena.allocator();
    pi.cfg = kit.clone(types.Config, ca, opts.config) catch |e| {
        pi.cfg_arena.deinit();
        gpa.destroy(pi);
        return e;
    };
    pi.opts = kit.options(options.SessionOptions, ca, name, pi.cfg.provider_options, diag) catch |e| {
        pi.cfg_arena.deinit();
        gpa.destroy(pi);
        return e;
    };
    var caps = @import("provider.zig").capabilities(!pi.bridgeDisabled());
    if (pi.opts.no_tools) {
        caps.host_tools = false;
        caps.mcp_servers = false;
        caps.turn_output_schema = false;
    }
    var start_opts = opts;
    start_opts.config = pi.cfg;
    const vtable = if (pi.bridgeDisabled()) &PiSession.vtable_without_bridge else &PiSession.vtable;
    pi.session = kit.initSession(provider.env, name, vtable, caps, start_opts);
    pi.translator = .init(pi);
    errdefer pi.session.deinit();
    pi.session.rt.setStarter(.{ .context = pi, .start = @import("input.zig").startQueued });
    try startSession(pi, diag);
    return &pi.session;
}

fn startSession(pi: *PiSession, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ca = pi.cfg_arena.allocator();
    const cfg = &pi.cfg;
    const runtime = pi.rt();

    var ignored: std.ArrayList([]const u8) = .empty;
    if (cfg.additional_directories.len > 0) try ignored.append(a, "additional_directories");
    if (cfg.output_schema) |schema| {
        _ = try decode.outputSchema(a, schema, diag);
        // The schema needs the bridge's structured_output tool.
        if (pi.bridgeDisabled() or pi.opts.no_tools) {
            try ignored.append(a, "output_schema");
            cfg.output_schema = null;
        }
    }
    if (cfg.service_tier.len > 0) {
        if (cfg.service_tier.len > agent.Id.capacity) return errors.fail(diag, .invalid_params, "pi: service tier is longer than {d} bytes", .{agent.Id.capacity});
        // The bridge puts the tier into each provider request.
        if (pi.bridgeDisabled()) {
            try ignored.append(a, "service_tier");
            cfg.service_tier = "";
        }
    }
    pi.service_tier = .of(cfg.service_tier);
    try ignored.appendSlice(a, try kit.mcpServersSetting(a, cfg.*, "oauth"));
    if (try kit.ignoredConfig(a, name, cfg.*, ignored.items, diag)) |notice| runtime.emitPayload(notice, null);

    for (cfg.tools) |tool| if (eql(tool.name, decode.output_tool))
        return errors.fail(diag, .invalid_params, "pi: tool name \"{s}\" is reserved for structured output", .{decode.output_tool});
    var approved: std.ArrayList([]const u8) = .empty;
    if (cfg.mcp_servers) |servers| {
        var namespaces: std.StringHashMapUnmanaged([]const u8) = .empty;
        var it = servers.map.iterator();
        while (it.next()) |entry| {
            const server = entry.key_ptr.*;
            if (entry.value_ptr.resolvedTransport() == .sse)
                return errors.fail(diag, .unsupported, "pi: SSE MCP server {s} is not supported (Pi supports stdio and streamable HTTP)", .{server});
            for (server) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-'))
                return errors.fail(diag, .invalid_params, "pi: invalid MCP server name \"{s}\" (use letters, digits, \"_\", and \"-\")", .{server});
            if (server.len == 0) return errors.fail(diag, .invalid_params, "pi: empty MCP server name", .{});
            const namespace = try a.dupe(u8, server);
            std.mem.replaceScalar(u8, namespace, '-', '_');
            if (namespaces.get(namespace)) |other| return errors.fail(diag, .invalid_params, "pi: MCP server names \"{s}\" and \"{s}\" collide (Pi treats \"-\" and \"_\" alike)", .{ other, server });
            try namespaces.put(a, namespace, server);
            for (entry.value_ptr.approved_tools) |tool| try approved.append(ca, try decode.mcpToolName(ca, server, tool));
        }
    }
    pi.approved_mcp = approved.items;
    const has_mcp = cfg.mcp_servers != null and cfg.mcp_servers.?.map.count() > 0;
    if ((cfg.tools.len > 0 or has_mcp) and pi.bridgeDisabled())
        return errors.fail(diag, .unsupported, "pi: tools and MCP servers need the bridge extension", .{});
    // Pi has no permission system: without the bridge every tool runs.
    if (pi.bridgeDisabled()) {
        if (!pi_session.gatesNothing(cfg.permission_mode)) return errors.fail(diag, .unsupported, "pi: permission mode {s} is not supported without the bridge extension", .{cfg.permission_mode});
    } else try kit.checkPermissionMode(name, cfg.permission_mode, pi.session.capabilities.permission_modes, diag);
    pi.mode = cfg.permission_mode;

    var env_map: types.StringMap = .{};
    for ([_]?types.StringMap{ pi.provider.options.env, cfg.env }) |layer| if (layer) |m| {
        for (m.map.keys(), m.map.values()) |key, value| try env_map.map.put(ca, key, value);
    };
    const args = try buildArgs(pi, ca, &env_map, diag);
    const argv = try std.mem.concat(a, []const u8, &.{ &.{pi.provider.path()}, args });
    pi.proc = try Process.start(pi.env(), .{
        .provider = name,
        .argv = argv,
        .command_prefix = cfg.command_prefix,
        .cwd = cfg.cwd,
        .env = env_map,
        .unset_env = cfg.unset_env,
        .tap = if (cfg.wire_tap) .{ .context = pi, .line = PiSession.onTap } else null,
    }, .{ .context = pi, .on_line = PiSession.onLine, .on_exit = PiSession.onExit }, diag);

    const timeout = pi.provider.startupTimeoutMs();
    var state_diag: Diagnostics = .{};
    const state = control.getState(pi, a, timeout, &state_diag) catch |e| {
        const info = Diagnostics.of(&state_diag, e);
        if (pi.proc.?.hasExited()) {
            // Let the exit handler record why the process ended.
            const exit = pi.proc.?.exitInfo(a) catch info;
            return errors.failWith(diag, .{ .kind = exit.kind, .message = try std.fmt.allocPrint(a, "pi: start: {s}", .{exit.message}), .stderr = exit.stderr });
        }
        return errors.failWith(diag, .{ .kind = info.kind, .message = try std.fmt.allocPrint(a, "pi: start: {s}", .{info.message}), .code = info.code });
    };
    try control.applyState(pi, a, state, false, .reset);
    // A resumed session file runs in the directory its header records.
    try control.followSessionCwd(pi, a, state.str("sessionFile"));
    try control.applyStartupSettings(pi, diag);
    if (kit.storedSessionId(cfg.*).len > 0 and cfg.model.len > 0) try control.applyResumeModel(pi, a);
    control.loadCommands(pi, a);
    try pi.checkGate(cfg.permission_mode, diag);
    if (kit.forkAtTurn(cfg.*).len > 0) try control.truncateAfter(pi, a, kit.forkAtTurn(cfg.*), diag);
    // The bridge reports pi-subagents while Pi starts the session, before
    // Pi reads its first command. Set before start returns, so no reader
    // races the write; a later report still makes stopTask work.
    pi.session.capabilities.stop_task = pi.bridge_loaded.load(.acquire) and pi.subagents_rpc.load(.acquire);
    runtime.markStarted(try runtime.sessionInfo(a), kit.storedSessionId(cfg.*).len > 0);
}

/// The pi command line.
fn buildArgs(pi: *PiSession, a: Allocator, env_map: *types.StringMap, diag: ?*Diagnostics) Error![]const []const u8 {
    const cfg = pi.cfg;
    const session_options = pi.opts;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "--mode", "rpc" });
    // A resumed session keeps its model unless the requested one is
    // available; applyResumeModel sets it after start.
    if (cfg.model.len > 0 and kit.storedSessionId(cfg).len == 0) try args.appendSlice(a, &.{ "--model", cfg.model });
    if (session_options.provider.len > 0) try args.appendSlice(a, &.{ "--provider", session_options.provider });
    if (cfg.effort.len > 0) try args.appendSlice(a, &.{ "--thinking", decode.thinkingLevel(cfg.effort) });
    if (cfg.system_prompt.len > 0) try args.appendSlice(a, &.{ "--system-prompt", cfg.system_prompt });
    if (cfg.append_system_prompt.len > 0) try args.appendSlice(a, &.{ "--append-system-prompt", cfg.append_system_prompt });
    if (cfg.ephemeral) try args.append(a, "--no-session");
    // Pi asks on stdin before opening a session ID recorded under another
    // directory, which breaks RPC mode; a session file path opens directly.
    var resume_path = kit.storedSessionId(cfg);
    if (resume_path.len > 0) {
        const store = pi.provider.store(session_options.session_dir, env_map.*);
        if (store.findSession(a, resume_path, cfg.cwd, null)) |path| resume_path = path else |_| {}
        try args.appendSlice(a, &.{ if (cfg.fork != null) "--fork" else "--session", resume_path });
    }
    if (cfg.new_session_id.len > 0) try args.appendSlice(a, &.{ "--session-id", cfg.new_session_id });
    if (cfg.title.len > 0) try args.appendSlice(a, &.{ "--name", cfg.title });
    if (session_options.models.len > 0) try args.appendSlice(a, &.{ "--models", try std.mem.join(a, ",", session_options.models) });
    if (!pi.bridgeDisabled()) {
        const path = if (pi.provider.options.bridge_path.len > 0) pi.provider.options.bridge_path else try a.dupe(u8, try bridge.localPath(pi.env(), diag));
        pi.token = try std.fmt.allocPrint(a, "agent-cli-bridge-{s}", .{pi.env().uuid().slice()});
        try env_map.map.put(a, "AGENT_CLI_BRIDGE", try bridgeConfig(a, pi.token, pi.cfg));
        try args.appendSlice(a, &.{ "--extension", path });
    }
    for (session_options.extensions) |extension| try args.appendSlice(a, &.{ "--extension", extension });
    if (session_options.no_extensions) try args.append(a, "--no-extensions");
    for (session_options.skills) |skill| try args.appendSlice(a, &.{ "--skill", skill });
    if (session_options.no_skills) try args.append(a, "--no-skills");
    for (session_options.prompt_templates) |template| try args.appendSlice(a, &.{ "--prompt-template", template });
    if (session_options.no_prompt_templates) try args.append(a, "--no-prompt-templates");
    if (session_options.no_context_files) try args.append(a, "--no-context-files");
    if (session_options.tools.len > 0) try args.appendSlice(a, &.{ "--tools", try std.mem.join(a, ",", try toolAllowlist(pi, a)) });
    if (session_options.no_tools) {
        if (cfg.tools.len > 0 or (cfg.mcp_servers != null and cfg.mcp_servers.?.map.count() > 0))
            return errors.fail(diag, .invalid_params, "pi: no_tools removes Config.tools and MCP server tools; list the tools in SessionOptions.tools instead", .{});
        try args.append(a, "--no-tools");
    }
    if (session_options.no_builtin_tools) try args.append(a, "--no-builtin-tools");
    if (cfg.disallowed_tools.len > 0) try args.appendSlice(a, &.{ "--exclude-tools", try std.mem.join(a, ",", cfg.disallowed_tools) });
    if (session_options.no_mcp) try args.append(a, "--no-mcp");
    const dir = kit.firstOf(&.{ session_options.session_dir, pi.provider.options.session_dir });
    if (dir.len > 0) {
        try args.appendSlice(a, &.{ "--session-dir", dir });
        // Extensions such as pi-subagents store their sessions under this
        // variable, not --session-dir.
        try env_map.map.put(a, "PI_CODING_AGENT_SESSION_DIR", dir);
    }
    if (session_options.trust_project) |trust| try args.append(a, if (trust) "--approve" else "--no-approve");
    if (session_options.offline) try args.append(a, "--offline");
    try args.appendSlice(a, pi.provider.options.extra_args);
    try args.appendSlice(a, session_options.extra_args);
    return args.toOwnedSlice(a);
}

/// SessionOptions.tools plus the bridge's tools, which Pi would otherwise
/// drop. Pi refuses lists that mix plain names with "+name"/"-name"
/// changes, so added names follow the list's form.
fn toolAllowlist(pi: *PiSession, a: Allocator) ![]const []const u8 {
    var tools: std.ArrayList([]const u8) = .empty;
    try tools.appendSlice(a, pi.opts.tools);
    var changes = false;
    for (pi.opts.tools) |tool| if (std.mem.startsWith(u8, tool, "+") or std.mem.startsWith(u8, tool, "-")) {
        changes = true;
    };
    var extra: std.ArrayList([]const u8) = .empty;
    for (pi.cfg.tools) |tool| try extra.append(a, tool.name);
    if (!pi.bridgeDisabled()) try extra.append(a, decode.output_tool);
    for (extra.items) |tool_name| {
        const entry = if (changes) try std.fmt.allocPrint(a, "+{s}", .{tool_name}) else tool_name;
        if (!kit.contains(tools.items, entry)) try tools.append(a, entry);
    }
    return tools.toOwnedSlice(a);
}

/// The bridge's configuration, as the bridge extension reads it; fields
/// left null are not written.
const BridgeConfig = struct {
    token: []const u8,
    gate: bool = true,
    tools: []const BridgeTool,
    mcpServers: std.json.ArrayHashMap(BridgeServer),
    serviceTier: ?[]const u8 = null,
};

const BridgeTool = struct {
    name: []const u8,
    description: []const u8,
    parameters: RawJson,
    readOnly: bool,
    outputSchema: ?RawJson = null,
};

/// An MCP server as Pi registers it: a URL for http, else a command; fields
/// left null are not written.
const BridgeServer = struct {
    url: ?[]const u8 = null,
    headers: ?types.StringMap = null,
    command: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    env: ?types.StringMap = null,
    cwd: ?[]const u8 = null,
    enabled: ?bool = null,
    exposure: ?[]const u8 = null,
    toolExposure: ?types.StringMap = null,
    timeout: ?i64 = null,
};

fn bridgeServer(a: Allocator, server: types.McpServer) Allocator.Error!BridgeServer {
    var out: BridgeServer = .{ .enabled = if (server.disabled) false else null };
    if (server.resolvedTransport() == .http) {
        out.url = server.url;
        if (server.headers) |headers| if (headers.map.count() > 0) {
            out.headers = headers;
        };
    } else {
        out.command = server.command;
        if (server.args.len > 0) out.args = server.args;
        if (server.env) |env_map| if (env_map.map.count() > 0) {
            out.env = env_map;
        };
        if (server.cwd.len > 0) out.cwd = server.cwd;
    }
    const exposure: []const u8 = if (server.always_load) "direct" else "codemode"; // codemode is Pi's default
    if (server.enabled_tools.len > 0) {
        out.exposure = "hidden";
        var tool_exposure: types.StringMap = .{};
        for (server.enabled_tools) |tool| try tool_exposure.map.put(a, tool, exposure);
        out.toolExposure = tool_exposure;
    } else if (server.always_load) out.exposure = exposure;
    if (server.tool_timeout_ms > 0) out.timeout = @divFloor(server.tool_timeout_ms + 999, 1000);
    return out;
}

/// The bridge's configuration: token, host tools, MCP servers, and the
/// service tier.
fn bridgeConfig(a: Allocator, token: []const u8, cfg: types.Config) ![]const u8 {
    const tools = try a.alloc(BridgeTool, cfg.tools.len);
    for (cfg.tools, tools) |tool, *out| out.* = .{
        .name = tool.name,
        .description = tool.description,
        .parameters = tool.input_schema orelse .of("{\"type\":\"object\"}"),
        .readOnly = tool.read_only,
        .outputSchema = tool.output_schema,
    };
    var servers: std.json.ArrayHashMap(BridgeServer) = .{};
    if (cfg.mcp_servers) |configured| {
        for (configured.map.keys(), configured.map.values()) |server_name, server|
            try servers.map.put(a, server_name, try bridgeServer(a, server));
    }
    const config: BridgeConfig = .{
        .token = token,
        .tools = tools,
        .mcpServers = servers,
        .serviceTier = if (cfg.service_tier.len > 0) cfg.service_tier else null,
    };
    return (RawJson.encode(a, config) catch return error.OutOfMemory).bytes;
}

test "bridge config lists host tools with output schemas, MCP servers, and the service tier" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var servers: std.json.ArrayHashMap(types.McpServer) = .{};
    try servers.map.put(a, "web", .{ .url = "http://x", .disabled = true, .tool_timeout_ms = 1500 });
    try servers.map.put(a, "files", .{ .command = "npx", .args = &.{"files"}, .always_load = true, .enabled_tools = &.{"read"} });
    const tools = [_]types.ToolDef{
        .{ .name = "lookup", .read_only = true },
        .{ .name = "weather", .output_schema = .of("{\"type\":\"object\",\"properties\":{\"temp\":{\"type\":\"number\"}}}") },
    };
    const config = try bridgeConfig(a, "tok", .{ .tools = &tools, .mcp_servers = servers, .service_tier = "flex" });
    try std.testing.expectEqualStrings(
        "{\"token\":\"tok\",\"gate\":true,\"tools\":[{\"name\":\"lookup\",\"description\":\"\",\"parameters\":{\"type\":\"object\"},\"readOnly\":true}," ++
            "{\"name\":\"weather\",\"description\":\"\",\"parameters\":{\"type\":\"object\"},\"readOnly\":false,\"outputSchema\":{\"type\":\"object\",\"properties\":{\"temp\":{\"type\":\"number\"}}}}]," ++
            "\"mcpServers\":{\"web\":{\"url\":\"http://x\",\"enabled\":false,\"timeout\":2}," ++
            "\"files\":{\"command\":\"npx\",\"args\":[\"files\"],\"exposure\":\"hidden\",\"toolExposure\":{\"read\":\"direct\"}}},\"serviceTier\":\"flex\"}",
        config,
    );
}
