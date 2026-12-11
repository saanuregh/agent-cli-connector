//! Behavior tests of launching and controlling the CLI against a scripted
//! CLI: what reaches the command line and the initialize request per CLI
//! version, the `*_applied` checks, host hooks, read_only, and the answers
//! to permission prompts and questions.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;

const test_cli = @import("test_cli.zig");
const Harness = test_cli.Harness;
const contains = test_cli.contains;
const waitFor = test_cli.waitFor;
const noticeCodes = test_cli.noticeCodes;
const short_wait = test_cli.short_wait;

fn hasCode(codes: []const []const u8, code: []const u8) bool {
    for (codes) |c| if (std.mem.eql(u8, c, code)) return true;
    return false;
}

fn mcpServers(a: std.mem.Allocator, json: []const u8) !std.json.ArrayHashMap(types.McpServer) {
    return std.json.parseFromSliceLeaky(std.json.ArrayHashMap(types.McpServer), a, json, .{});
}

test "initialize carries mcpServers on 2.1.326 and settings on 2.1.327" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const servers_json = "{\"docs\":{\"url\":\"https://docs.example/mcp\",\"headers\":{\"Authorization\":\"Bearer t\"}}}";
    {
        var h: Harness = undefined;
        try h.init(&.{ .{ "FAKE_VERSION", "2.1.326" }, .{ "FAKE_INIT", "{\"models\":[],\"mcp_servers_applied\":true}" } });
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{
            .mcp_servers = try mcpServers(a, servers_json),
            .disallowed_tools = &.{"WebFetch"},
            .provider_options = .of("{\"settings\":{\"model\":\"x\"}}"),
        });
        defer s.deinit();
        try std.testing.expect(try h.hasArg("--await-initialize"));
        try std.testing.expect(!try h.hasArg("--mcp-config"));
        try std.testing.expect(!try h.hasArgPrefix("--initialize-fields"));
        // Below 2.1.327 the other fields stay on the command line.
        try std.testing.expect(try h.hasArg("--disallowedTools=WebFetch"));
        try std.testing.expect(try h.hasArg("--settings"));
        const init = try h.initialize();
        try std.testing.expectEqualStrings("Bearer t", init.get("mcpServers").get("docs").get("headers").str("Authorization"));
        try std.testing.expect(init.get("settings").isNull());
        // Servers in initialize are not registered again.
        try std.testing.expect(!contains(try h.file("out.txt"), "mcp_set_servers"));
    }
    {
        var h: Harness = undefined;
        try h.init(&.{ .{ "FAKE_VERSION", "2.1.327" }, .{ "FAKE_INIT", "{\"models\":[],\"mcp_servers_applied\":true,\"settings_applied\":true,\"disallowed_tools_applied\":true,\"managed_settings_applied\":true}" } });
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{
            .mcp_servers = try mcpServers(a, servers_json),
            .disallowed_tools = &.{"WebFetch"},
            .provider_options = .of("{\"settings\":{\"model\":\"x\"},\"managed_settings\":{\"permissions\":{\"deny\":[\"Bash\"]}}}"),
        });
        defer s.deinit();
        try std.testing.expect(try h.hasArg("--await-initialize"));
        // Only the fields that are set are listed.
        try std.testing.expect(try h.hasArg("--initialize-fields=settings,disallowedTools"));
        try std.testing.expect(try h.hasArg("--managed-settings-in-initialize"));
        try std.testing.expect(!try h.hasArg("--settings"));
        try std.testing.expect(!try h.hasArg("--managed-settings"));
        try std.testing.expect(!try h.hasArgPrefix("--disallowedTools"));
        const init = try h.initialize();
        try std.testing.expectEqualStrings("x", init.get("settings").str("model"));
        try std.testing.expectEqualStrings("WebFetch", init.get("disallowedTools").items()[0].string);
        try std.testing.expectEqualStrings("Bash", init.get("managedSettings").get("permissions").get("deny").items()[0].string);
        try std.testing.expect(init.get("additionalDirectories").isNull());
        try std.testing.expect(init.get("mcpServers").object() != null);
    }
    {
        // An older CLI keeps the command line.
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_VERSION", "2.1.325" }});
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{
            .mcp_servers = try mcpServers(a, "{\"open\":{\"url\":\"https://open.example/mcp\"}}"),
            .disallowed_tools = &.{"WebFetch"},
        });
        defer s.deinit();
        try std.testing.expect(!try h.hasArg("--await-initialize"));
        try std.testing.expect(try h.hasArg("--mcp-config"));
        try std.testing.expect(try h.hasArg("--disallowedTools=WebFetch"));
        try std.testing.expect((try h.initialize()).get("mcpServers").isNull());
    }
}

test "missing settings_applied fails start" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{ .{ "FAKE_VERSION", "2.1.327" }, .{ "FAKE_INIT", "{\"models\":[],\"disallowed_tools_applied\":true}" } });
    defer h.deinit();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Protocol, h.startWith(.{ .config = .{
        .disallowed_tools = &.{"WebFetch"},
        .provider_options = .of("{\"settings\":{\"model\":\"x\"}}"),
    } }, &diag));
    try std.testing.expectEqualStrings(types.error_code.initialize_fields_not_delivered, diag.info.?.code);
    try std.testing.expect(contains(diag.info.?.message, "settings"));
}

test "mcp_servers_applied false warns" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    {
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_INIT", "{\"models\":[],\"mcp_servers_applied\":false}" }});
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{ .mcp_servers = try mcpServers(a, "{\"open\":{\"url\":\"https://open.example/mcp\"}}") });
        defer s.deinit();
        try std.testing.expect(hasCode(try noticeCodes(s, a), types.notice_code.mcp_servers_not_applied));
    }
    {
        // A CLI that does not answer the field never read the servers.
        var h: Harness = undefined;
        try h.init(&.{});
        defer h.deinit();
        const a = h.arena.allocator();
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Protocol, h.startWith(.{ .config = .{
            .mcp_servers = try mcpServers(a, "{\"open\":{\"url\":\"https://open.example/mcp\"}}"),
        } }, &diag));
        try std.testing.expectEqualStrings(types.error_code.initialize_fields_not_delivered, diag.info.?.code);
    }
}

fn echoTool(_: ?*anyopaque, arena: std.mem.Allocator, call: types.ToolCallRequest) types.ToolResult {
    return types.ToolResult.text(arena, call.name) catch types.ToolResult.out_of_memory;
}

test "session.call mcp_set_servers keeps the host server" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.startWith(.{
        .config = .{ .tools = &.{.{ .name = "ask_first", .needs_approval = true }} },
        .tool_handler = .{ .call = echoTool },
    }, null);
    defer s.deinit();
    _ = try s.call("mcp_set_servers", .of("{\"servers\":{\"x\":{\"type\":\"http\",\"url\":\"https://x.example\"}}}"), a, null);
    const out = try h.file("out.txt");
    try std.testing.expect(contains(out, "\"subtype\":\"mcp_set_servers\""));
    try std.testing.expect(contains(out, "\"x\":{\"type\":\"http\",\"url\":\"https://x.example\"}"));
    try std.testing.expect(contains(out, "\"host\":{\"tools\":[{\"name\":\"ask_first\",\"permission_policy\":\"always_ask\"}],\"type\":\"sdk\",\"name\":\"host\"}"));
}

test "set_permission_mode records the reply mode" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{ .{ "FAKE_INIT", "{\"models\":[],\"current_permission_mode\":\"default\"}" }, .{ "FAKE_MODE_REPLY", "{\"mode\":\"manual\"}" } });
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.start(.{ .permission_mode = types.permission_mode.auto });
    defer s.deinit();
    // The CLI started in another mode than the one asked for.
    try std.testing.expectEqualStrings(types.permission_mode.default, (try s.info(a)).permission_mode);
    try std.testing.expect(hasCode(try noticeCodes(s, a), types.notice_code.permission_mode_fallback));
    try s.setPermissionMode(types.permission_mode.accept_edits, null);
    try std.testing.expectEqualStrings(types.permission_mode.default, (try s.info(a)).permission_mode);
    _ = try s.call("set_permission_mode", .of("{\"mode\":\"plan\"}"), a, null);
    try std.testing.expectEqualStrings(types.permission_mode.default, (try s.info(a)).permission_mode);
}

test "pending_elicitation_requests redelivered" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{.{ "FAKE_INIT_EXTRA", ",\"pending_elicitation_requests\":[{\"type\":\"control_request\",\"request_id\":\"e1\",\"request\":{\"subtype\":\"elicitation\",\"mcp_server_name\":\"srv\",\"message\":\"Which?\"}}]" }});
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.start(.{});
    defer s.deinit();
    const request = try waitFor(s, a, .elicitation_request);
    try std.testing.expectEqualStrings("e1", request.id);
    try std.testing.expectEqualStrings("srv", request.server);
    try std.testing.expectEqualStrings("Which?", request.message);
}

test "host hook callback becomes native_request" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const hooks = "{\"track_subagent_effort\":true,\"hooks\":[{\"event\":\"PreToolUse\",\"matcher\":\"Bash\",\"timeout_ms\":1500,\"block_on_failure\":true},{\"event\":\"Stop\"}]}";
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ "FAKE_INIT", "{\"models\":[],\"hook_on_failure_supported\":true}" },
            .{ "FAKE_trigger", "{\"type\":\"control_request\",\"request_id\":\"h@ID@\",\"request\":{\"subtype\":\"hook_callback\",\"callback_id\":\"host_0\",\"input\":{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\"},\"tool_use_id\":\"tu1\"}}" },
        });
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{ .provider_options = .of(hooks) });
        defer s.deinit();
        try std.testing.expect(s.capabilities.native_requests);
        const registered = (try h.initialize()).get("hooks");
        const pre = registered.get("PreToolUse").items();
        try std.testing.expectEqual(@as(usize, 2), pre.len);
        // The built-in hook comes first.
        try std.testing.expectEqualStrings("hook_1", JsonView.of(pre[0]).get("hookCallbackIds").items()[0].string);
        const host = JsonView.of(pre[1]);
        try std.testing.expectEqualStrings("host_0", host.get("hookCallbackIds").items()[0].string);
        try std.testing.expectEqualStrings("Bash", host.str("matcher"));
        try std.testing.expectEqual(@as(i64, 2), host.int("timeout"));
        try std.testing.expectEqualStrings("block", host.str("onFailure"));
        try std.testing.expectEqualStrings("host_1", registered.get("Stop").items()[0].object.get("hookCallbackIds").?.array.items[0].string);

        _ = try s.call("trigger", null, a, null);
        const first = try waitFor(s, a, .native_request);
        try std.testing.expectEqualStrings(types.request_method.hook_callback, first.method);
        const params = JsonView.parseBytes(a, first.params.?.bytes);
        try std.testing.expectEqualStrings("host_0", params.str("callback_id"));
        try std.testing.expectEqualStrings("Bash", params.get("input").str("tool_name"));
        try std.testing.expectEqualStrings("tu1", params.str("tool_use_id"));
        try s.respond(first.id, .{ .native = .{ .result = .of("{\"continue\":false}") } }, null);

        _ = try s.call("trigger", null, a, null);
        const second = try waitFor(s, a, .native_request);
        try s.respond(second.id, .{ .native = .{ .@"error" = .{ .message = "hook failed" } } }, null);
        _ = try s.call("sync", null, a, null);
        const out = try h.file("out.txt");
        try std.testing.expect(contains(out, try std.fmt.allocPrint(a, "{{\"request_id\":\"{s}\",\"subtype\":\"success\",\"response\":{{\"continue\":false}}}}", .{first.id})));
        try std.testing.expect(contains(out, try std.fmt.allocPrint(a, "{{\"request_id\":\"{s}\",\"subtype\":\"error\",\"error\":\"hook failed\"}}", .{second.id})));
    }
    {
        // A CLI that ignores onFailure would let a failed blocking hook pass.
        var h: Harness = undefined;
        try h.init(&.{});
        defer h.deinit();
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Unsupported, h.startWith(.{ .config = .{ .provider_options = .of(hooks) } }, &diag));
    }
}

test "read_only maps to dontAsk and refuses write host tools" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const call = "{\"type\":\"control_request\",\"request_id\":\"m@ID@\",\"request\":{\"subtype\":\"mcp_message\",\"server_name\":\"host\",\"message\":{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"NAME\",\"arguments\":{}}}}}";
    var strings: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer strings.deinit();
    var h: Harness = undefined;
    try h.init(&.{
        .{ "FAKE_INIT", "{\"models\":[],\"current_permission_mode\":\"dontAsk\"}" },
        .{ "FAKE_trigger", try std.mem.replaceOwned(u8, strings.allocator(), call, "NAME", "write") },
        .{ "FAKE_trigger2", try std.mem.replaceOwned(u8, strings.allocator(), call, "NAME", "look") },
        .{ "FAKE_trigger3", "{\"type\":\"control_request\",\"request_id\":\"l@ID@\",\"request\":{\"subtype\":\"mcp_message\",\"server_name\":\"host\",\"message\":{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/list\"}}}" },
    });
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.startWith(.{
        .config = .{
            .permission_mode = types.permission_mode.read_only,
            .tools = &.{
                .{ .name = "look", .read_only = true, .output_schema = .of("{\"type\":\"object\"}") },
                .{ .name = "write" },
            },
        },
        .tool_handler = .{ .call = echoTool },
    }, null);
    defer s.deinit();
    try std.testing.expect(try h.hasArg("--permission-mode=dontAsk"));
    try std.testing.expect(try h.hasArg("--allowedTools=Read,Glob,Grep,mcp__host__look"));
    try std.testing.expectEqualStrings(types.permission_mode.read_only, (try s.info(a)).permission_mode);
    try std.testing.expect(!hasCode(try noticeCodes(s, a), types.notice_code.permission_mode_fallback));

    _ = try s.call("trigger", null, a, null);
    _ = try s.call("trigger2", null, a, null);
    _ = try s.call("trigger3", null, a, null);
    var waits: usize = 0;
    var out: []const u8 = "";
    while (waits < 50) : (waits += 1) {
        out = try h.file("out.txt");
        if (contains(out, "\"id\":7") and contains(out, "\"id\":8") and std.mem.count(u8, out, "mcp_response") >= 3) break;
        _ = s.nextEvent(short_wait) catch {};
    }
    var lines = std.mem.splitScalar(u8, out, '\n');
    var refused = false;
    var ran = false;
    var listed = false;
    while (lines.next()) |line| {
        if (contains(line, "\"isError\":true") and contains(line, "read_only")) refused = true;
        if (contains(line, "{\"type\":\"text\",\"text\":\"look\"}")) ran = true;
        if (contains(line, "\"outputSchema\":{\"type\":\"object\"}")) listed = true;
    }
    try std.testing.expect(refused);
    try std.testing.expect(ran);
    try std.testing.expect(listed);
}

test "decisionClassification config when automatic" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{.{ "FAKE_trigger", "{\"type\":\"control_request\",\"request_id\":\"p@ID@\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"},\"tool_use_id\":\"tb\",\"auto_mode_unchecked\":true,\"permission_suggestions\":[{\"type\":\"addRules\"}],\"decision_reason_type\":\"classifier\",\"matched_ask_rule\":{\"source\":\"userSettings\",\"tool_name\":\"Bash\",\"rule_content\":\"ls:*\"},\"requires_user_interaction\":true}}" }});
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.start(.{ .provider_options = .of("{\"ask_when_auto_mode_cannot_check\":true}") });
    defer s.deinit();
    try std.testing.expect((try h.initialize()).flag("askWhenAutoModeCannotCheck"));

    _ = try s.call("trigger", null, a, null);
    const request = try waitFor(s, a, .permission_request);
    try std.testing.expect(request.unchecked);
    try std.testing.expectEqualSlices(types.PermissionDecision, &.{ .allow, .deny, .cancel }, request.decisions);
    try std.testing.expectEqualStrings("classifier", request.reason_kind);
    try std.testing.expectEqualStrings("Bash(ls:*)", request.matched_rule);
    try std.testing.expect(request.needs_user);
    try s.respond(request.id, .{ .permission = .{ .decision = .allow, .automatic = true } }, null);
    _ = try s.call("sync", null, a, null);
    const out = try h.file("out.txt");
    try std.testing.expect(contains(out, "\"decisionClassification\":\"config\""));
    // An unchecked call is allowed once: no rules go back.
    try std.testing.expect(!contains(out, "updatedPermissions"));
}

/// Answers the question of `trigger` with "Pick?" skipped and returns what
/// the CLI received.
fn answerSkipped(h: *Harness, s: *agent.Session) ![]const u8 {
    const a = h.arena.allocator();
    _ = try s.call("trigger", null, a, null);
    const request = try waitFor(s, a, .user_input_request);
    var unanswered: std.json.ArrayHashMap(types.UnansweredReason) = .{};
    try unanswered.map.put(a, "Pick?", .skipped);
    try s.respond(request.id, .{ .user_input = .{ .unanswered = unanswered } }, null);
    _ = try s.call("sync", null, a, null);
    return h.file("out.txt");
}

test "unanswered sent only with capability" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const question = "{\"type\":\"control_request\",\"request_id\":\"q@ID@\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"AskUserQuestion\",\"tool_use_id\":\"tq\",\"input\":{\"questions\":[{\"question\":\"Pick?\",\"header\":\"H\",\"options\":[{\"label\":\"A\"}],\"multiSelect\":false}],\"afkTimeoutMs\":5000}}}";
    {
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_trigger", question }});
        defer h.deinit();
        const s = try h.start(.{});
        defer s.deinit();
        const out = try answerSkipped(&h, s);
        try std.testing.expect(contains(out, "\"behavior\":\"allow\""));
        try std.testing.expect(!contains(out, "annotations"));
        try std.testing.expect(!contains(out, "afkTimeoutMs"));
    }
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ "FAKE_trigger", question },
            .{ "FAKE_triggerinit", "{\"type\":\"system\",\"subtype\":\"init\",\"model\":\"m1\",\"capabilities\":[\"ask_user_question_unanswered_v1\"]}" },
        });
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{});
        defer s.deinit();
        _ = try s.call("triggerinit", null, a, null);
        var waits: usize = 0;
        while ((try s.info(a)).native_capabilities.len == 0 and waits < 50) : (waits += 1) _ = s.nextEvent(short_wait) catch {};
        try std.testing.expectEqualStrings("ask_user_question_unanswered_v1", (try s.info(a)).native_capabilities[0]);
        const out = try answerSkipped(&h, s);
        try std.testing.expect(contains(out, "\"annotations\":{\"Pick?\":{\"unanswered\":\"skipped\"}}"));
        try std.testing.expect(!contains(out, "afkTimeoutMs"));
    }
}

test "oauth never reaches argv" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const servers_json = "{\"docs\":{\"url\":\"https://docs.example/mcp\",\"oauth\":{\"client_id\":\"cid\",\"client_secret\":\"s3cret\"}}}";
    {
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_VERSION", "2.1.300" }});
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{ .mcp_servers = try mcpServers(a, servers_json) });
        defer s.deinit();
        try std.testing.expect(!contains(try h.file("argv.txt"), "s3cret"));
        try std.testing.expect(!try h.hasArg("--mcp-config"));
        try std.testing.expect(contains(try h.file("out.txt"), "\"oauth\":{\"clientId\":\"cid\",\"clientSecret\":\"s3cret\"}"));
    }
    {
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_INIT", "{\"models\":[],\"mcp_servers_applied\":true}" }});
        defer h.deinit();
        const a = h.arena.allocator();
        const s = try h.start(.{ .mcp_servers = try mcpServers(a, servers_json) });
        defer s.deinit();
        try std.testing.expect(!contains(try h.file("argv.txt"), "s3cret"));
        try std.testing.expectEqualStrings("s3cret", (try h.initialize()).get("mcpServers").get("docs").get("oauth").str("clientSecret"));
    }
}
