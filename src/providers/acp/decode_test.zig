//! Table tests of `decode.zig`: every session update in both generations,
//! the patch null rule, and permission params.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const model = @import("model.zig");
const decode = @import("decode.zig");

const UpdateCase = struct {
    gen: model.Generation,
    /// The `update` member of a session/update.
    json: []const u8,
    want: model.Update,
};

fn wrap(comptime update: []const u8) []const u8 {
    return "{\"sessionId\":\"s1\",\"update\":" ++ update ++ "}";
}

const update_cases = [_]UpdateCase{
    // Messages.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}
    , .want = .{ .message_chunk = .{ .role = .agent, .content = .{ .text = "hi" } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"agent_thought_chunk","messageId":"m1","content":{"type":"text","text":"hmm"}}
    , .want = .{ .message_chunk = .{ .role = .thought, .message_id = "m1", .content = .{ .text = "hmm" } } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"user_message_chunk","content":{"type":"image","data":"aGk=","mimeType":"image/png"}}
    , .want = .{ .message_chunk = .{ .role = .user, .content = .{ .image = .{ .data = "aGk=", .mime_type = "image/png" } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"user_message_chunk","messageId":"u1","content":{"type":"resource_link","uri":"file:///w/a.txt","name":"a.txt"}}
    , .want = .{ .message_chunk = .{ .role = .user, .message_id = "u1", .content = .{ .resource_link = .{ .uri = "file:///w/a.txt", .name = "a.txt" } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"agent_message","messageId":"m2","content":[{"type":"text","text":"all"},{"type":"_widget"}]}
    , .want = .{ .message = .{ .role = .agent, .message_id = "m2", .content = .{ .set = &.{ .{ .text = "all" }, .{ .other = "_widget" } } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"agent_thought","messageId":"m3","content":null}
    , .want = .{ .message = .{ .role = .thought, .message_id = "m3", .content = .clear } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"user_message","messageId":"u2"}
    , .want = .{ .message = .{ .role = .user, .message_id = "u2", .content = .keep } } },

    // Tool calls: v1 create, and the null rule per generation.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"tool_call","toolCallId":"t1","title":"List","kind":"execute","status":"pending","content":[{"type":"content","content":{"type":"text","text":"out"}}],"locations":[{"path":"/w/a","line":3},{"path":"/w/b"}],"rawInput":{"cmd":"ls"}}
    , .want = .{ .tool_call = .{
        .tool_call_id = "t1",
        .create = true,
        .title = .{ .set = "List" },
        .kind = .{ .set = .execute },
        .status = .{ .set = .pending },
        .content = .{ .set = &.{.{ .content = .{ .text = "out" } }} },
        .locations = .{ .set = &.{ .{ .path = "/w/a", .line = 3 }, .{ .path = "/w/b" } } },
        .raw_input = .{ .set = .of("{\"cmd\":\"ls\"}") },
    } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","name":null,"title":null,"kind":null,"status":"completed","content":null,"rawOutput":null}
    , .want = .{ .tool_call = .{ .tool_call_id = "t1", .status = .{ .set = .completed } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t1","name":null,"title":"Run","kind":"_custom","status":"cancelled","content":null,"locations":[],"rawOutput":null,"rawInput":{"q":1}}
    , .want = .{ .tool_call = .{
        .tool_call_id = "t1",
        .name = .clear,
        .title = .{ .set = "Run" },
        .kind = .{ .set = .unknown },
        .status = .{ .set = .cancelled },
        .content = .clear,
        .locations = .{ .set = &.{} },
        .raw_input = .{ .set = .of("{\"q\":1}") },
        .raw_output = .clear,
    } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t2","status":null,"name":"grep"}
    , .want = .{ .tool_call = .{ .tool_call_id = "t2", .name = .{ .set = "grep" }, .status = .clear } } },
    // Diffs: v1 old and new text, v2 operations and patch.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t3","content":[{"type":"diff","path":"/w/new.txt","oldText":null,"newText":"a\n"},{"type":"diff","path":"/w/old.txt","oldText":"x\n","newText":"y\n"}]}
    , .want = .{ .tool_call = .{ .tool_call_id = "t3", .content = .{ .set = &.{
        .{ .diff = .{ .changes = &.{.{ .operation = .add, .path = "/w/new.txt", .new_text = "a\n" }} } },
        .{ .diff = .{ .changes = &.{.{ .operation = .modify, .path = "/w/old.txt", .old_text = "x\n", .new_text = "y\n" }} } },
    } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"tool_call_update","toolCallId":"t4","content":[{"type":"diff","changes":[{"operation":"modify","path":"/w/a"},{"operation":"move","oldPath":"/w/b","path":"/w/c"},{"operation":"_link","path":"/w/d"}],"patch":{"format":"git_patch","text":"diff --git"}},{"type":"terminal","terminalId":"term1"},{"type":"session","sessionId":"child"},{"type":"_card"}]}
    , .want = .{ .tool_call = .{ .tool_call_id = "t4", .content = .{ .set = &.{
        .{ .diff = .{ .changes = &.{
            .{ .operation = .modify, .path = "/w/a" },
            .{ .operation = .move, .old_path = "/w/b", .path = "/w/c" },
            .{ .operation = .other, .path = "/w/d" },
        }, .patch = "diff --git" } },
        .{ .terminal = "term1" },
        .{ .session = "child" },
        .{ .other = "_card" },
    } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"tool_call_content_chunk","toolCallId":"t4","content":{"type":"content","content":{"type":"text","text":"more"}}}
    , .want = .{ .tool_call_content = .{ .tool_call_id = "t4", .content = .{ .content = .{ .text = "more" } } } } },

    // Display terminals (v2).
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"terminal_update","terminalId":"term1","command":"cargo test","cwd":null,"output":{"data":"b2sK"},"exitStatus":{"exitCode":0,"signal":null}}
    , .want = .{ .terminal = .{ .terminal_id = "term1", .command = .{ .set = "cargo test" }, .cwd = .clear, .output = .{ .set = "ok\n" }, .exit = .{ .set = .{ .exit_code = 0 } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"terminal_update","terminalId":"term1","exitStatus":{"signal":"SIGTERM"}}
    , .want = .{ .terminal = .{ .terminal_id = "term1", .exit = .{ .set = .{ .signal = "SIGTERM" } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"terminal_output_chunk","terminalId":"term1","data":"aGVsbG8="}
    , .want = .{ .terminal_output = .{ .terminal_id = "term1", .bytes = "hello" } } },

    // Plans.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"plan","entries":[{"content":"a","priority":"high","status":"completed"},{"content":"b","priority":"low","status":"in_progress"},{"content":"c","priority":"low","status":"pending"}]}
    , .want = .{ .plan = .{
        .steps = &.{ .{ .text = "a", .status = .completed }, .{ .text = "b", .status = .in_progress }, .{ .text = "c" } },
        .raw = .of("{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"a\",\"priority\":\"high\",\"status\":\"completed\"},{\"content\":\"b\",\"priority\":\"low\",\"status\":\"in_progress\"},{\"content\":\"c\",\"priority\":\"low\",\"status\":\"pending\"}]}"),
    } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"plan_update","plan":{"type":"items","planId":"p1","entries":[{"content":"a","priority":"high","status":"cancelled"},{"content":"b","priority":"high","status":"_blocked"}]}}
    , .want = .{ .plan = .{
        .plan_id = "p1",
        .steps = &.{ .{ .text = "a", .status = .cancelled }, .{ .text = "b" } },
        .raw = .of("{\"sessionUpdate\":\"plan_update\",\"plan\":{\"type\":\"items\",\"planId\":\"p1\",\"entries\":[{\"content\":\"a\",\"priority\":\"high\",\"status\":\"cancelled\"},{\"content\":\"b\",\"priority\":\"high\",\"status\":\"_blocked\"}]}}"),
    } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"plan_update","plan":{"type":"markdown","planId":"p2","content":"# Plan"}}
    , .want = .{ .plan = .{ .plan_id = "p2", .markdown = "# Plan", .raw = .of("{\"sessionUpdate\":\"plan_update\",\"plan\":{\"type\":\"markdown\",\"planId\":\"p2\",\"content\":\"# Plan\"}}") } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"plan_update","plan":{"type":"_board","planId":"p3"}}
    , .want = .{ .other = "plan_update" } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"plan_removed","planId":"p1"}
    , .want = .{ .plan_removed = "p1" } },

    // Commands, options, and modes.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"web","description":"Search","input":{"hint":"query"}},{"name":"plan","description":"Plan it"}]}
    , .want = .{ .commands = &.{ .{ .name = "web", .description = "Search", .argument_hint = "query" }, .{ .name = "plan", .description = "Plan it" } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"available_commands_update","availableCommands":[{"type":"command","name":"web","description":"Search","input":{"type":"text","hint":"query"}}]}
    , .want = .{ .commands = &.{.{ .name = "web", .description = "Search", .argument_hint = "query" }} } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"fast","options":[{"value":"fast","name":"Fast"},{"value":"smart","name":"Smart","description":"Slow"}]}]}
    , .want = .{ .config_options = &.{.{ .id = "model", .name = "Model", .category = "model", .current = "fast", .choices = &.{ .{ .value = "fast", .name = "Fast" }, .{ .value = "smart", .name = "Smart", .description = "Slow" } } }} } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"config_option_update","configOptions":[{"configId":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"low","options":[{"groupId":"g1","name":"Cheap","options":[{"value":"low","name":"Low"}]},{"groupId":"g2","name":"Deep","options":[{"value":"high","name":"High"}]}]},{"configId":"web","name":"Web","type":"boolean","currentValue":true}]}
    , .want = .{ .config_options = &.{
        .{ .id = "effort", .name = "Effort", .category = "thought_level", .current = "low", .choices = &.{ .{ .value = "low", .name = "Low", .group = "Cheap" }, .{ .value = "high", .name = "High", .group = "Deep" } } },
        .{ .id = "web", .name = "Web", .kind = .boolean, .current = "true" },
    } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"current_mode_update","currentModeId":"plan"}
    , .want = .{ .mode = "plan" } },

    // Session info and usage: the null rule again.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"session_info_update","title":null,"updatedAt":"2026-12-14T10:00:00Z"}
    , .want = .{ .session_info = .{ .updated_at_ms = .{ .set = 1797242400000 } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"session_info_update","title":null}
    , .want = .{ .session_info = .{ .title = .clear } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"session_info_update","title":"Fix the build"}
    , .want = .{ .session_info = .{ .title = .{ .set = "Fix the build" } } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"usage_update","used":1200,"size":200000,"cost":{"amount":0.5,"currency":"USD"}}
    , .want = .{ .usage = .{ .used = .{ .set = 1200 }, .size = .{ .set = 200000 }, .cost = .{ .set = .{ .amount = 0.5, .currency = "USD" } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"usage_update","used":null,"cost":null}
    , .want = .{ .usage = .{ .used = .clear, .cost = .clear } } },

    // Notices and compaction.
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"notice","severity":"warning","title":"Slow","description":"Rate limited"}
    , .want = .{ .notice = .{ .level = .warning, .title = "Slow", .description = "Rate limited" } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"notice","severity":"_loud","title":"Hey"}
    , .want = .{ .notice = .{ .level = .info, .title = "Hey" } } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"compaction_update","compactionId":"c1","status":"completed","summary":[{"type":"text","text":"short"}],"error":null}
    , .want = .{ .compaction = .{ .compaction_id = "c1", .status = .{ .set = .completed }, .summary = .{ .set = &.{.{ .text = "short" }} } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"compaction_update","compactionId":"c1","status":null,"error":"too big"}
    , .want = .{ .compaction = .{ .compaction_id = "c1", .status = .{ .set = .in_progress }, .@"error" = .{ .set = "too big" } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"compaction_summary_chunk","compactionId":"c1","content":{"type":"text","text":"more"}}
    , .want = .{ .compaction_summary = .{ .compaction_id = "c1", .content = .{ .text = "more" } } } },

    // State (v2).
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"running"}
    , .want = .{ .state = .{ .state = .running } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}
    , .want = .{ .state = .{ .state = .idle, .stop = .{ .reason = .end_turn, .name = "end_turn" } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"idle","stopReason":"error","error":{"code":-32000,"message":"sign in","data":{"x":1}}}
    , .want = .{ .state = .{ .state = .idle, .stop = .{ .reason = .@"error", .name = "error", .@"error" = .{ .code = -32000, .message = "sign in", .data = .of("{\"x\":1}") } } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"idle"}
    , .want = .{ .state = .{ .state = .idle } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"idle","usage":{"inputTokens":10,"outputTokens":20,"thoughtTokens":5,"cachedReadTokens":3,"cachedWriteTokens":2,"totalTokens":40}}
    , .want = .{ .state = .{ .state = .idle, .usage = .{ .input_tokens = 10, .output_tokens = 20, .reasoning_tokens = 5, .cache_read_tokens = 3, .cache_write_tokens = 2, .total_tokens = 40 } } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"state_update","state":"_napping"}
    , .want = .{ .state = .{ .state = .other } } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"replay_complete"}
    , .want = .replay_complete },

    // Everything else keeps its name.
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"_vendor_progress","pct":3}
    , .want = .{ .other = "_vendor_progress" } },
    .{ .gen = .v1, .json =
    \\{"sessionUpdate":"subagent_update","sessionId":"child"}
    , .want = .{ .other = "subagent_update" } },
    .{ .gen = .v2, .json =
    \\{"sessionUpdate":"future_thing"}
    , .want = .{ .other = "future_thing" } },
};

test "decode every session update" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (update_cases) |c| {
        errdefer std.debug.print("case {s}: {s}\n", .{ @tagName(c.gen), c.json });
        const got = try decode.update(a, c.gen, JsonView.parseBytes(a, comptime wrap(c.json)), null);
        try std.testing.expectEqualDeep(c.want, got);
    }
}

test "malformed updates fail with protocol" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"sessionId\":\"s1\",\"update\":{}}", "sessionUpdate" },
        .{ "{\"sessionId\":\"s1\"}", "sessionUpdate" },
        .{ wrap("{\"sessionUpdate\":\"tool_call_update\",\"status\":\"completed\"}"), "toolCallId" },
        .{ wrap("{\"sessionUpdate\":\"terminal_output_chunk\",\"terminalId\":\"t\",\"data\":\"%%%\"}"), "base64" },
        .{ wrap("{\"sessionUpdate\":\"plan_removed\"}"), "planId" },
    };
    for (cases) |c| {
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Protocol, decode.update(a, .v2, JsonView.parseBytes(a, c[0]), &diag));
        try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, c[1]) != null);
    }
}

test "decode permission requests of both generations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options = &[_]model.PermissionOption{
        .{ .id = "yes", .name = "Allow", .kind = .allow_once },
        .{ .id = "always", .name = "Always", .kind = .allow_always },
        .{ .id = "no", .name = "Reject", .kind = .reject_once },
        .{ .id = "x", .name = "Custom", .kind = .other },
    };
    const options_json =
        \\[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"always","name":"Always","kind":"allow_always"},{"optionId":"no","name":"Reject","kind":"reject_once"},{"optionId":"x","name":"Custom","kind":"_maybe"}]
    ;
    const cases = [_]struct { model.Generation, []const u8, model.PermissionAsk }{
        .{ .v1, "{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t1\",\"title\":\"Edit a\",\"kind\":\"edit\",\"name\":null},\"options\":" ++ options_json ++ "}", .{
            .title = "Edit a",
            .subject = .{ .tool_call = .{ .tool_call_id = "t1", .title = .{ .set = "Edit a" }, .kind = .{ .set = .edit } } },
            .options = options,
        } },
        .{ .v2, "{\"sessionId\":\"s1\",\"title\":\"Run ls?\",\"description\":\"lists\",\"subject\":{\"type\":\"command\",\"command\":\"ls\",\"cwd\":\"/w\",\"toolCallId\":\"t2\"},\"options\":" ++ options_json ++ "}", .{
            .title = "Run ls?",
            .description = "lists",
            .subject = .{ .command = .{ .command = "ls", .cwd = "/w", .tool_call_id = "t2" } },
            .options = options,
        } },
        .{ .v2, "{\"sessionId\":\"s1\",\"title\":\"Edit?\",\"subject\":{\"type\":\"tool_call\",\"toolCall\":{\"toolCallId\":\"t3\",\"name\":null}},\"options\":[]}", .{
            .title = "Edit?",
            .subject = .{ .tool_call = .{ .tool_call_id = "t3", .name = .clear } },
        } },
        .{ .v2, "{\"sessionId\":\"s1\",\"title\":\"Go?\",\"options\":[]}", .{ .title = "Go?" } },
        .{ .v2, "{\"sessionId\":\"s1\",\"title\":\"Pay?\",\"subject\":{\"type\":\"_payment\"},\"options\":[]}", .{ .title = "Pay?", .subject = .{ .other = "_payment" } } },
    };
    for (cases) |c| {
        var want = c[2];
        want.raw = .of(c[1]);
        try std.testing.expectEqualDeep(want, try decode.permission(a, c[0], JsonView.parseBytes(a, c[1]), null));
    }
    try std.testing.expectError(error.Protocol, decode.permission(a, .v1, JsonView.parseBytes(a, "{\"toolCall\":{},\"options\":[]}"), null));
}

test "decode prompt results and JSON-RPC errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v1 = try decode.promptResult(a, .v1, JsonView.parseBytes(a, "{\"stopReason\":\"max_tokens\"}"));
    try std.testing.expectEqualDeep(model.Stop{ .reason = .max_tokens, .name = "max_tokens" }, v1.stop.?);
    try std.testing.expect(v1.usage == null);
    const counted = try decode.promptResult(a, .v1, JsonView.parseBytes(a, "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":7,\"outputTokens\":2,\"thoughtTokens\":1,\"totalTokens\":9}}"));
    try std.testing.expectEqualDeep(agent.types.Usage{ .input_tokens = 7, .output_tokens = 2, .reasoning_tokens = 1, .total_tokens = 9 }, counted.usage.?);
    const v2 = try decode.promptResult(a, .v2, JsonView.parseBytes(a, "{\"messageId\":\"u9\"}"));
    try std.testing.expect(v2.stop == null);
    try std.testing.expectEqualStrings("u9", v2.message_id);
    const e = try decode.rpcError(a, JsonView.parseBytes(a, "{\"code\":-32000,\"message\":\"auth\",\"data\":[1]}"));
    try std.testing.expectEqualDeep(model.RpcError{ .code = -32000, .message = "auth", .data = .of("[1]") }, e);
}
