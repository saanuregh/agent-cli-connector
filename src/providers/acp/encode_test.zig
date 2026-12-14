//! Table tests of `encode.zig`: session setup per generation (MCP
//! servers, directories, system prompts, resume and replay), prompt
//! blocks, the permission table, and sign-in.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const model = @import("model.zig");
const encode = @import("encode.zig");

const v1_agent: model.Agent = .{
    .generation = .v1,
    .caps = .{ .load_session = true, .mcp_stdio = true, .mcp_http = true, .system_prompt_append = true, .prompt_image = true, .logout = true },
    .auth_methods = &.{ .{ .id = "tty", .kind = .terminal }, .{ .id = "oauth" } },
};
const v1_resume_agent: model.Agent = .{ .generation = .v1, .caps = .{ .resume_session = true, .load_session = true, .mcp_stdio = true } };
const v1_bare_agent: model.Agent = .{ .generation = .v1, .caps = .{ .mcp_stdio = true } };
const v2_agent: model.Agent = .{
    .generation = .v2,
    .caps = .{ .resume_session = true, .mcp_stdio = true, .additional_directories = true, .system_prompt_append = true, .system_prompt_override = true },
    .auth_methods = &.{.{ .id = "oauth" }},
};
const v2_bare_agent: model.Agent = .{ .generation = .v2 };

fn servers(a: std.mem.Allocator, stdio_command: []const u8) !std.json.ArrayHashMap(types.McpServer) {
    var env: types.StringMap = .{};
    try env.map.put(a, "K", "V");
    var headers: types.StringMap = .{};
    try headers.map.put(a, "Authorization", "Bearer x");
    var out: std.json.ArrayHashMap(types.McpServer) = .{};
    try out.map.put(a, "old", .{ .transport = .sse, .url = "https://sse" });
    try out.map.put(a, "fs", .{ .command = stdio_command, .args = &.{"-v"}, .env = env, .approved_tools = &.{"read"} });
    try out.map.put(a, "docs", .{ .url = "https://docs", .headers = headers, .oauth = .{ .client_id = "id" } });
    try out.map.put(a, "off", .{ .command = "/bin/off", .disabled = true });
    return out;
}

test "session setup params per generation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        name: []const u8,
        ag: model.Agent,
        config: types.Config,
        request: encode.SessionRequest = .{},
        extra: ?agent.json.RawJson = null,
        method: []const u8 = "",
        params: []const u8 = "",
        replays: bool = false,
        dropped: []const []const u8 = &.{},
        ignored: []const []const u8 = &.{},
        err: ?encode.Error = null,
        message: []const u8 = "",
    };
    const cases = [_]Case{
        .{
            .name = "v1 new: untagged stdio, http, no sse, append prompt",
            .ag = v1_agent,
            .config = .{ .cwd = "/w", .mcp_servers = try servers(a, "fs-server"), .system_prompt = "sys", .append_system_prompt = "more", .additional_directories = &.{"/x"} },
            .method = "session/new",
            .params =
            \\{"cwd":"/w","mcpServers":[{"type":"http","name":"docs","url":"https://docs","headers":[{"name":"Authorization","value":"Bearer x"}]},{"name":"fs","command":"fs-server","args":["-v"],"env":[{"name":"K","value":"V"}]}],"systemPrompt":{"mode":"append","content":[{"type":"text","text":"more"}]}}
            ,
            .dropped = &.{"old"},
            .ignored = &.{ "additional_directories", "system_prompt", "mcp_servers[docs].oauth", "mcp_servers[fs].approved_tools" },
        },
        .{
            .name = "v2 new: tagged stdio, http not advertised, directories, override prompt",
            .ag = v2_agent,
            .config = .{ .cwd = "/w", .mcp_servers = try servers(a, "/usr/bin/fs-server"), .system_prompt = "sys", .append_system_prompt = "more", .additional_directories = &.{"/x"} },
            .extra = .of("{\"_meta\":{\"trace\":1}}"),
            .method = "session/new",
            .params =
            \\{"cwd":"/w","additionalDirectories":["/x"],"mcpServers":[{"type":"stdio","name":"fs","command":"/usr/bin/fs-server","args":["-v"],"env":[{"name":"K","value":"V"}]}],"systemPrompt":{"mode":"override","content":[{"type":"text","text":"sys"},{"type":"text","text":"more"}]},"_meta":{"trace":1}}
            ,
            .dropped = &.{ "docs", "old" },
            .ignored = &.{"mcp_servers[fs].approved_tools"},
        },
        .{ .name = "v2 needs an absolute stdio command", .ag = v2_agent, .config = .{ .cwd = "/w", .mcp_servers = try servers(a, "fs-server") }, .err = error.InvalidParams, .message = "absolute" },
        .{ .name = "cwd must be absolute", .ag = v1_agent, .config = .{ .cwd = "w" }, .err = error.InvalidParams, .message = "absolute" },
        .{ .name = "extra must be an object", .ag = v1_agent, .config = .{ .cwd = "/w" }, .extra = .of("[1]"), .err = error.InvalidParams, .message = "extra_session_params" },
        .{ .name = "enabled_tools is a restriction ACP cannot carry", .ag = v1_agent, .config = .{ .cwd = "/w", .mcp_servers = blk: {
            var m: std.json.ArrayHashMap(types.McpServer) = .{};
            try m.map.put(a, "x", .{ .command = "x", .enabled_tools = &.{"t"} });
            break :blk m;
        } }, .err = error.Unsupported, .message = "enabled_tools" },
        .{ .name = "v2 without mcp or prompt support", .ag = v2_bare_agent, .config = .{ .cwd = "/w", .append_system_prompt = "more" }, .method = "session/new", .params = "{\"cwd\":\"/w\",\"mcpServers\":[]}", .ignored = &.{"append_system_prompt"} },
        // Resume and replay.
        .{ .name = "v1 resume when advertised", .ag = v1_resume_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume", .session_id = "old" }, .method = "session/resume", .params = "{\"sessionId\":\"old\",\"cwd\":\"/w\",\"mcpServers\":[]}" },
        .{ .name = "v1 resume falls back to load", .ag = v1_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume", .session_id = "old" }, .method = "session/load", .params = "{\"sessionId\":\"old\",\"cwd\":\"/w\",\"mcpServers\":[]}", .replays = true },
        .{ .name = "v1 resume without either", .ag = v1_bare_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume", .session_id = "old" }, .err = error.Unsupported, .message = "resume" },
        .{ .name = "v1 replay loads", .ag = v1_resume_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .replay, .session_id = "old" }, .method = "session/load", .params = "{\"sessionId\":\"old\",\"cwd\":\"/w\",\"mcpServers\":[]}", .replays = true },
        .{ .name = "v1 replay without load", .ag = v1_bare_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .replay, .session_id = "old" }, .err = error.Unsupported, .message = "session/load" },
        .{ .name = "v2 resume", .ag = v2_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume", .session_id = "old" }, .method = "session/resume", .params = "{\"sessionId\":\"old\",\"cwd\":\"/w\",\"mcpServers\":[]}" },
        .{ .name = "v2 replay from the start", .ag = v2_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .replay, .session_id = "old" }, .method = "session/resume", .params = "{\"sessionId\":\"old\",\"cwd\":\"/w\",\"mcpServers\":[],\"replayFrom\":{\"type\":\"start\"}}", .replays = true },
        .{ .name = "v2 bare agent has no resume", .ag = v2_bare_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume", .session_id = "old" }, .err = error.Unsupported, .message = "resume" },
        .{ .name = "resume needs a session ID", .ag = v2_agent, .config = .{ .cwd = "/w" }, .request = .{ .kind = .@"resume" }, .err = error.InvalidParams, .message = "session ID" },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var diag: agent.Diagnostics = .{};
        const got = encode.sessionParams(a, c.ag, c.config, c.request, c.extra, &diag);
        if (c.err) |e| {
            try std.testing.expectError(e, got);
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, c.message) != null);
            continue;
        }
        const p = try got;
        try std.testing.expectEqualStrings(c.method, p.method);
        try std.testing.expectEqualStrings(c.params, p.params.bytes);
        try std.testing.expectEqual(c.replays, p.replays);
        try std.testing.expectEqualDeep(c.dropped, p.dropped_servers);
        try std.testing.expectEqualDeep(c.ignored, p.ignored);
    }
}

test "prompt blocks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        name: []const u8,
        ag: model.Agent = v1_agent,
        in: types.Input,
        extra: ?agent.json.RawJson = null,
        params: []const u8 = "",
        err: ?encode.Error = null,
        message: []const u8 = "",
    };
    const cases = [_]Case{
        .{
            .name = "every part kind",
            .in = .{ .text = "hi", .parts = &.{
                .{ .type = .file, .path = "/w/a b.txt" },
                .{ .type = .file, .path = "/w/main.zig", .media_type = "text/x-zig" },
                .{ .type = .file, .path = "/w/blob.bin" },
                .{ .type = .skill, .name = "review" },
                .{ .type = .mention, .name = "alice" },
                .{ .type = .image, .data = "aGk=", .path = "/w/p.png" },
            } },
            .extra = .of("{\"_meta\":{\"k\":true}}"),
            .params =
            \\{"sessionId":"s1","prompt":[{"type":"text","text":"hi"},{"type":"resource_link","uri":"file:///w/a%20b.txt","name":"a b.txt","mimeType":"text/plain"},{"type":"resource_link","uri":"file:///w/main.zig","name":"main.zig","mimeType":"text/x-zig"},{"type":"resource_link","uri":"file:///w/blob.bin","name":"blob.bin"},{"type":"text","text":"/review"},{"type":"text","text":"/alice"},{"type":"image","data":"aGk=","mimeType":"image/png"}],"_meta":{"k":true}}
            ,
        },
        .{ .name = "images need the agent's support", .ag = v2_agent, .in = .{ .parts = &.{.{ .type = .image, .data = "aGk=", .media_type = "image/png" }} }, .err = error.Unsupported, .message = "image" },
        .{ .name = "images need their bytes", .in = .{ .parts = &.{.{ .type = .image, .path = "/w/p.png" }} }, .err = error.InvalidParams, .message = "data" },
        .{ .name = "file paths must be absolute", .in = .{ .parts = &.{.{ .type = .file, .path = "a.txt" }} }, .err = error.InvalidParams, .message = "absolute" },
        .{ .name = "file parts need a path", .in = .{ .parts = &.{.{ .type = .file, .data = "aGk=" }} }, .err = error.Unsupported, .message = "path" },
        .{ .name = "an empty prompt", .in = .{ .parts = &.{.{ .type = .skill }} }, .err = error.InvalidParams, .message = "empty" },
        .{ .name = "extra must be an object", .in = .{ .text = "hi" }, .extra = .of("3"), .err = error.InvalidParams, .message = "extra_prompt_params" },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var diag: agent.Diagnostics = .{};
        const got = encode.promptParams(a, c.ag, "s1", c.in, c.extra, &diag);
        if (c.err) |e| {
            try std.testing.expectError(e, got);
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, c.message) != null);
            continue;
        }
        try std.testing.expectEqualStrings(c.params, (try got).bytes);
    }
}

const full = [_]model.PermissionOption{
    .{ .id = "a1", .kind = .allow_once },
    .{ .id = "a2", .kind = .allow_always },
    .{ .id = "r1", .kind = .reject_once },
    .{ .id = "r2", .kind = .reject_always },
};
const once_only = [_]model.PermissionOption{ .{ .id = "x", .kind = .other }, .{ .id = "a1", .kind = .allow_once }, .{ .id = "r2", .kind = .reject_always } };
const no_reject = [_]model.PermissionOption{.{ .id = "a1", .kind = .allow_once }};
const always_only = [_]model.PermissionOption{.{ .id = "a2", .kind = .allow_always }};

const selected = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"";
const cancelled = "{\"outcome\":{\"outcome\":\"cancelled\"}}";

test "permission table never widens the agent's scope" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        options: []const model.PermissionOption,
        resp: types.PermissionResponse,
        gen: model.Generation = .v1,
        result: []const u8 = "",
        cancel_turn: bool = false,
        err: ?encode.Error = null,
    };
    const cases = [_]Case{
        .{ .options = &full, .resp = .{ .decision = .allow }, .result = selected ++ "a1\"}}" },
        .{ .options = &full, .resp = .{ .decision = .allow_session }, .result = selected ++ "a2\"}}" },
        .{ .options = &full, .resp = .{ .decision = .allow_always }, .gen = .v2, .result = selected ++ "a2\"}}" },
        .{ .options = &once_only, .resp = .{ .decision = .allow_always }, .result = selected ++ "a1\"}}" },
        .{ .options = &once_only, .resp = .{ .decision = .allow_session }, .gen = .v2, .result = selected ++ "a1\"}}" },
        .{ .options = &always_only, .resp = .{ .decision = .allow }, .err = error.InvalidAnswer },
        .{ .options = &always_only, .resp = .{ .decision = .allow_session }, .result = selected ++ "a2\"}}" },
        .{ .options = &full, .resp = .{ .decision = .deny }, .result = selected ++ "r1\"}}" },
        .{ .options = &once_only, .resp = .{ .decision = .deny }, .gen = .v2, .result = selected ++ "r2\"}}" },
        .{ .options = &no_reject, .resp = .{ .decision = .deny }, .gen = .v1, .result = cancelled, .cancel_turn = true },
        .{ .options = &no_reject, .resp = .{ .decision = .deny }, .gen = .v2, .result = cancelled, .cancel_turn = false },
        .{ .options = &full, .resp = .{ .decision = .cancel }, .gen = .v1, .result = cancelled, .cancel_turn = true },
        .{ .options = &full, .resp = .{ .decision = .cancel }, .gen = .v2, .result = cancelled, .cancel_turn = true },
        .{ .options = &full, .resp = .{ .decision = .allow, .native = .of("{\"optionId\":\"r2\"}") }, .result = selected ++ "r2\"}}" },
        .{ .options = &full, .resp = .{ .native = .of("{\"optionId\":\"zz\"}") }, .err = error.InvalidAnswer },
        .{ .options = &full, .resp = .{ .native = .of("{\"outcome\":{\"outcome\":\"_later\"}}") }, .result = "{\"outcome\":{\"outcome\":\"_later\"}}" },
        .{ .options = &full, .resp = .{ .native = .of("[]") }, .err = error.InvalidAnswer },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const got = encode.permissionOutcome(a, .{ .options = c.options }, c.resp, c.gen, null);
        if (c.err) |e| {
            try std.testing.expectError(e, got);
            continue;
        }
        const o = try got;
        try std.testing.expectEqualStrings(c.result, o.result.bytes);
        try std.testing.expectEqual(c.cancel_turn, o.cancel_turn);
    }
}

test "offered decisions follow the options" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const D = types.PermissionDecision;
    try std.testing.expectEqualSlices(D, &.{ .allow, .allow_session, .allow_always, .deny, .cancel }, try encode.permissionDecisions(a, &full));
    try std.testing.expectEqualSlices(D, &.{ .allow, .allow_session, .allow_always, .deny, .cancel }, try encode.permissionDecisions(a, &once_only));
    try std.testing.expectEqualSlices(D, &.{ .allow_session, .allow_always, .deny, .cancel }, try encode.permissionDecisions(a, &always_only));
    try std.testing.expectEqualSlices(D, &.{ .deny, .cancel }, try encode.permissionDecisions(a, &.{}));
}

test "sign-in and sign-out requests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const login = try encode.loginRequest(a, v1_agent, "", null);
    try std.testing.expectEqualStrings("authenticate", login.method);
    try std.testing.expectEqualStrings("{\"methodId\":\"oauth\"}", login.params.bytes);
    const login2 = try encode.loginRequest(a, v2_agent, "oauth", null);
    try std.testing.expectEqualStrings("auth/login", login2.method);
    try std.testing.expectEqualStrings("{\"methodId\":\"oauth\"}", login2.params.bytes);
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Unsupported, encode.loginRequest(a, v1_agent, "tty", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "terminal") != null);
    try std.testing.expectError(error.InvalidParams, encode.loginRequest(a, v1_agent, "nope", &diag));
    try std.testing.expectError(error.Unsupported, encode.loginRequest(a, v1_bare_agent, "", &diag));

    const logout = try encode.logoutRequest(v1_agent, null);
    try std.testing.expectEqualStrings("logout", logout.method);
    try std.testing.expectEqualStrings("{}", logout.params.bytes);
    try std.testing.expectEqualStrings("auth/logout", (try encode.logoutRequest(v2_agent, null)).method);
    try std.testing.expectError(error.Unsupported, encode.logoutRequest(v1_bare_agent, null));
    try std.testing.expectError(error.Unsupported, encode.logoutRequest(v2_bare_agent, null));
}
