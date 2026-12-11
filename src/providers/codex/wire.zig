//! Codex wire parameters built from the uniform settings: config checks,
//! permission modes as approval policies and sandboxes, collaboration
//! modes, user input, and MCP server config.
const std = @import("std");
const agent = @import("agent");
const Allocator = std.mem.Allocator;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Diagnostics = agent.Diagnostics;
const Value = std.json.Value;
const Error = errors.Error;
const eql = providerkit.eql;
const name = @import("root.zig").name;

/// Refuses the config restrictions Codex cannot honor, because a
/// restriction is never ignored, and returns the notice for ignored
/// fields. `owned` is false on an app-server the session does not own,
/// whose environment it cannot change.
pub fn checkConfig(a: Allocator, cfg: types.Config, owned: bool, experimental: bool, diag: ?*Diagnostics) Error!?types.Event.Payload {
    try providerkit.requireForkId(cfg, diag);
    if (cfg.new_session_id.len > 0) return errors.unsupported(diag, name, "choosing the session ID");
    if (cfg.disallowed_tools.len > 0) return errors.unsupported(diag, name, "disallowed_tools");
    if (!owned and cfg.unset_env.len > 0) return errors.unsupported(diag, name, "unset_env on a shared app-server");
    var ignored: std.ArrayList([]const u8) = .empty;
    if (cfg.tools.len > 0 and !experimental) try ignored.append(a, "tools (dynamic tools need the experimental API)");
    if (cfg.allowed_tools.len > 0) try ignored.append(a, "allowed_tools");
    if (cfg.mcp_servers) |servers| {
        for (try providerkit.sortedKeys(a, servers.map.keys())) |key| if (servers.map.get(key).?.always_load) try ignored.append(a, try std.fmt.allocPrint(a, "mcp_servers[{s}].always_load", .{key}));
    }
    if (!owned and cfg.env != null and cfg.env.?.map.count() > 0) try ignored.append(a, "env on a shared app-server");
    if (!owned and cfg.wire_tap) try ignored.append(a, "wire_tap on a shared app-server");
    if (!owned and cfg.command_prefix.len > 0) try ignored.append(a, "command_prefix on a shared app-server");
    return providerkit.ignoredConfig(a, name, cfg, ignored.items, diag);
}

pub const PermissionSettings = struct { approval: []const u8 = "", sandbox: []const u8 = "", reviewer: []const u8 = "" };

/// The approval policy, sandbox mode, and reviewer of a permission mode.
pub fn permissionSettings(mode: []const u8) PermissionSettings {
    const modes = types.permission_mode;
    if (mode.len == 0) return .{};
    if (eql(mode, modes.default) or eql(mode, modes.accept_edits)) return .{ .approval = "on-request", .sandbox = "workspace-write" };
    // Plan mode promises no changes, so it runs read-only.
    if (eql(mode, modes.read_only) or eql(mode, modes.plan)) return .{ .approval = "on-request", .sandbox = "read-only" };
    if (eql(mode, modes.dont_ask)) return .{ .approval = "never", .sandbox = "workspace-write" };
    if (eql(mode, modes.bypass)) return .{ .approval = "never", .sandbox = "danger-full-access" };
    if (eql(mode, modes.auto)) return .{ .approval = "on-request", .sandbox = "workspace-write", .reviewer = "auto_review" };
    // Native approval policies pass through.
    return .{ .approval = mode };
}

pub fn sandboxPolicy(a: Allocator, mode: []const u8) ?Value {
    const text: []const u8 = if (eql(mode, "read-only"))
        \\{"type":"readOnly","networkAccess":false}
    else if (eql(mode, "danger-full-access"))
        \\{"type":"dangerFullAccess"}
    else if (eql(mode, "workspace-write"))
        \\{"type":"workspaceWrite","writableRoots":[],"networkAccess":false,"excludeTmpdirEnvVar":false,"excludeSlashTmp":false}
    else
        return null;
    return agent.json.parseValue(a, text);
}

/// The permission mode an approval policy and sandbox amount to: a shared
/// mode where one matches, else the native approval policy.
pub fn modeOf(approval: JsonView, sandbox: JsonView) []const u8 {
    const policy = approval.string();
    if (approval.v == null or approval.v.? != .string) return "";
    const sandbox_type = sandbox.str("type");
    const modes = types.permission_mode;
    if (eql(policy, "on-request") and eql(sandbox_type, "readOnly")) return modes.read_only;
    if (eql(policy, "on-request") and eql(sandbox_type, "workspaceWrite")) return modes.default;
    if (eql(policy, "never") and eql(sandbox_type, "workspaceWrite")) return modes.dont_ask;
    if (eql(policy, "never") and eql(sandbox_type, "dangerFullAccess")) return modes.bypass;
    return policy;
}

pub fn collaborationMode(a: Allocator, mode: []const u8, model: []const u8, effort: []const u8) Allocator.Error!Value {
    var settings: ObjectBuilder = .init(a);
    try settings.str("model", model);
    try settings.put("reasoning_effort", if (effort.len > 0) .{ .string = effort } else .null);
    try settings.put("developer_instructions", .null);
    var collaboration: ObjectBuilder = .init(a);
    try collaboration.str("mode", mode);
    try collaboration.put("settings", settings.value());
    return collaboration.value();
}

/// Codex UserInput values for input parts.
pub fn userInput(env: agent.Env, a: Allocator, parts: []const types.Part, diag: ?*Diagnostics) Error!Value {
    var out: std.json.Array = .init(a);
    for (parts) |part| {
        const input: Value = switch (part.type) {
            .text => try agent.json.toValue(a, .{ .type = "text", .text = part.text, .text_elements = .{} }),
            .image => if (part.url.len > 0)
                try agent.json.toValue(a, .{ .type = "image", .url = part.url })
            else if (part.path.len > 0 and part.data.len == 0)
                try agent.json.toValue(a, .{ .type = "localImage", .path = providerkit.absDir(env, a, part.path) })
            else
                try agent.json.toValue(a, .{
                    .type = "image",
                    .url = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ providerkit.firstOf(&.{ part.media_type, "image/png" }), part.data }),
                }),
            // UserInput has no file type, and the model never sees a
            // mention item, so the path goes in as text, the form
            // Codex's own file search inserts.
            .file => if (part.path.len == 0)
                return errors.unsupported(diag, name, "file part without path")
            else
                try agent.json.toValue(a, .{ .type = "text", .text = providerkit.absDir(env, a, part.path), .text_elements = .{} }),
            .skill, .mention => try agent.json.toValue(a, .{ .type = @tagName(part.type), .name = part.name, .path = part.path }),
        };
        try out.append(input);
    }
    return .{ .array = out };
}

pub fn mcpServerConfig(a: Allocator, server: types.McpServer) Allocator.Error!Value {
    var config: ObjectBuilder = .init(a);
    switch (server.resolvedTransport()) {
        .http, .sse => {
            try config.str("url", server.url);
            if (server.headers) |headers| if (headers.map.count() > 0) try config.put("http_headers", try providerkit.stringMapValue(a, headers));
        },
        .stdio => {
            try config.str("command", server.command);
            if (server.args.len > 0) try config.put("args", try agent.json.stringArray(a, server.args));
            if (server.env) |env| if (env.map.count() > 0) try config.put("env", try providerkit.stringMapValue(a, env));
            try config.strIf("cwd", server.cwd);
        },
    }
    if (server.disabled) try config.put("enabled", .{ .bool = false });
    if (server.tool_timeout_ms > 0) try config.put("tool_timeout_sec", .{ .float = @as(f64, @floatFromInt(server.tool_timeout_ms)) / 1000 });
    if (server.startup_timeout_ms > 0) try config.put("startup_timeout_sec", .{ .float = @as(f64, @floatFromInt(server.startup_timeout_ms)) / 1000 });
    if (server.enabled_tools.len > 0) try config.put("enabled_tools", try agent.json.stringArray(a, server.enabled_tools));
    if (server.approved_tools.len > 0) {
        var tools: ObjectBuilder = .init(a);
        for (server.approved_tools) |tool| try tools.put(tool, try agent.json.toValue(a, .{ .approval_mode = "approve" }));
        try config.put("tools", tools.value());
    }
    return config.value();
}

/// `servers` with `status` added, or replacing the entry of the same name.
pub fn withServerStatus(a: Allocator, servers: []const types.McpServerStatus, status: types.McpServerStatus) Allocator.Error![]const types.McpServerStatus {
    for (servers, 0..) |server, i| if (eql(server.name, status.name)) {
        const list = try a.dupe(types.McpServerStatus, servers);
        list[i] = status;
        return list;
    };
    var list: std.ArrayList(types.McpServerStatus) = .empty;
    try list.appendSlice(a, servers);
    try list.append(a, status);
    return list.items;
}

test "permission settings" {
    try std.testing.expectEqualStrings("never", permissionSettings(types.permission_mode.bypass).approval);
    try std.testing.expectEqualStrings("read-only", permissionSettings(types.permission_mode.plan).sandbox);
    try std.testing.expectEqualStrings("untrusted", permissionSettings("untrusted").approval);
}

test "user input and MCP server config wire shape" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = std.testing.allocator, .environ = .empty };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try userInput(env, a, &.{
        .{ .type = .text, .text = "hi" },
        .{ .type = .image, .url = "https://x/y.png" },
        .{ .type = .image, .path = "/tmp/y.png" },
        .{ .type = .image, .data = "QQ==" },
        .{ .type = .file, .path = "/tmp/f.txt" },
        .{ .type = .skill, .name = "s", .path = "/p" },
        .{ .type = .mention, .name = "m", .path = "/q" },
    }, null);
    try std.testing.expectEqualStrings(
        \\[{"type":"text","text":"hi","text_elements":[]},{"type":"image","url":"https://x/y.png"},{"type":"localImage","path":"/tmp/y.png"},{"type":"image","url":"data:image/png;base64,QQ=="},{"type":"text","text":"/tmp/f.txt","text_elements":[]},{"type":"skill","name":"s","path":"/p"},{"type":"mention","name":"m","path":"/q"}]
    , try agent.json.encodeValue(a, input));
    try std.testing.expectError(error.Unsupported, userInput(env, a, &.{.{ .type = .file }}, null));
    const config = try mcpServerConfig(a, .{ .command = "run", .approved_tools = &.{ "read", "write" } });
    try std.testing.expectEqualStrings(
        \\{"command":"run","tools":{"read":{"approval_mode":"approve"},"write":{"approval_mode":"approve"}}}
    , try agent.json.encodeValue(a, config));
}
