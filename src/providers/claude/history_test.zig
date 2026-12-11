//! Behavior tests of persisted sessions read through the provider: history
//! items, session summaries, rewind turn mapping, and subagent status.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const root = @import("root.zig");
const history = @import("history.zig");

const session_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e";
const cwd = "/work/project";

/// A session where the model was switched between two prompts: Claude Code
/// writes a caveat, a `/model` row marked noCommandRan, and the command's
/// output. The second answer was cut off and kept with `aborted`.
const model_switch_transcript =
    \\{"type":"user","uuid":"u1","parentUuid":null,"cwd":"/work/project","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"first"}}
    \\{"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-01-01T00:00:01.000Z","message":{"id":"m1","model":"m","content":[{"type":"text","text":"first reply"}],"usage":{"input_tokens":5,"output_tokens":2}}}
    \\{"type":"user","uuid":"c0","parentUuid":"a1","isMeta":true,"timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":"<local-command-caveat>Caveat</local-command-caveat>"}}
    \\{"type":"user","uuid":"c1","parentUuid":"c0","noCommandRan":true,"timestamp":"2026-01-01T00:00:03.000Z","message":{"role":"user","content":"<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>sonnet</command-args>"}}
    \\{"type":"user","uuid":"c2","parentUuid":"c1","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"user","content":"<local-command-stdout>Set model to sonnet</local-command-stdout>"}}
    \\{"type":"user","uuid":"u2","parentUuid":"c2","timestamp":"2026-01-01T00:00:05.000Z","message":{"role":"user","content":"second"}}
    \\{"type":"assistant","uuid":"a2","parentUuid":"u2","timestamp":"2026-01-01T00:00:06.000Z","aborted":true,"message":{"id":"m2","model":"m","content":[{"type":"text","text":"partial"}]}}
    \\{"type":"assistant","uuid":"a3","parentUuid":"a2","timestamp":"2026-01-01T00:00:07.000Z","message":{"id":"m3","model":"m","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}
    \\{"type":"user","uuid":"r1","parentUuid":"a3","timestamp":"2026-01-01T00:00:09.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]}}
    \\
;

/// A config directory in `tmp` holding `transcript` as the session's, and a
/// provider that reads it.
const Store = struct {
    provider: agent.Provider,
    project: []const u8,

    fn init(tmp: *std.testing.TmpDir, a: std.mem.Allocator, transcript: []const u8) !Store {
        const io = std.testing.io;
        const config = try tmp.dir.realPathFileAlloc(io, ".", a);
        const project = try std.fs.path.join(a, &.{ "projects", try history.projectDirName(a, cwd) });
        try tmp.dir.createDirPath(io, project);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, session_id ++ ".jsonl" }), .data = transcript });
        var options_env: types.StringMap = .{};
        try options_env.map.put(a, "CLAUDE_CONFIG_DIR", config);
        const env: agent.Env = .{ .io = io, .gpa = std.testing.allocator, .environ = std.testing.environ };
        return .{ .provider = try root.create(env, .{ .env = options_env }), .project = project };
    }
};

test "a /model row is not a prompt in history, summaries, or rewind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try Store.init(&tmp, a, model_switch_transcript);
    defer store.provider.deinit();

    const items = try store.provider.readHistory(a, session_id, .{ .cwd = cwd }, null);
    var users: std.ArrayList([]const u8) = .empty;
    for (items) |item| if (item.kind == .user_message) {
        try users.append(a, item.text);
        // The CLI stores a prompt under the uuid it was sent with: its turn ID.
        try std.testing.expectEqualStrings(item.turn_id, item.input_turn_id);
    };
    try std.testing.expectEqual(@as(usize, 2), users.items.len);
    try std.testing.expectEqualStrings("first", users.items[0]);
    try std.testing.expectEqualStrings("second", users.items[1]);
    for (items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.turn_id, "c1") and !std.mem.eql(u8, item.turn_id, "c2"));
        try std.testing.expect(item.started_at_ms > 0);
    }
    const reply = items[1];
    try std.testing.expectEqualStrings("first reply", reply.text);
    try std.testing.expectEqual(@as(i64, 5), reply.usage.?.input_tokens);
    try std.testing.expectEqual(reply.started_at_ms, reply.completed_at_ms);
    // The cut-off reply reads as cancelled; the tool call completes at its
    // result's time.
    try std.testing.expectEqualStrings("partial", items[3].text);
    try std.testing.expectEqual(types.ItemStatus.cancelled, items[3].status);
    const call = items[4];
    try std.testing.expectEqual(types.ItemKind.tool_call, call.kind);
    try std.testing.expectEqual(call.started_at_ms + 2000, call.completed_at_ms);

    const sessions = try store.provider.listSessions(a, .{ .cwd = cwd }, null);
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("first", sessions[0].first_prompt);
    try std.testing.expectEqualStrings("second", sessions[0].last_prompt);

    // Rewinding the first turn keeps everything up to the second prompt.
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), store.project, session_id ++ ".jsonl" });
    const graph = try history.Graph.read(std.testing.io, a, path);
    try std.testing.expectEqualStrings("c2", try graph.forkPoint(a, "u1", null));
    try std.testing.expectEqualStrings("u2", graph.entries[try graph.promptIndex(a, "a2", null)].uuid);
}

const parent_transcript =
    \\{"type":"user","uuid":"u1","parentUuid":null,"cwd":"/work/project","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"go"}}
    \\{"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-01-01T00:00:01.000Z","message":{"id":"m1","content":[{"type":"text","text":"started them"}]}}
    \\
;

/// A subagent transcript whose last request ended on a tool call.
fn childTranscript(comptime last_tool: []const u8) []const u8 {
    return
    \\{"type":"user","uuid":"s1","parentUuid":null,"isSidechain":true,"message":{"role":"user","content":"do it"}}
    \\{"type":"assistant","uuid":"s2","parentUuid":"s1","isSidechain":true,"message":{"id":"m","model":"m","stop_reason":"tool_use","content":[{"type":"tool_use","id":"h1","name":"
    ++ last_tool ++
        \\","input":{"message":"all done"}}]}}
        \\
    ;
}

test "subagents that handed back or finished are completed; workflow members keep their agent IDs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try Store.init(&tmp, a, parent_transcript);
    defer store.provider.deinit();
    const subagents = try std.fs.path.join(a, &.{ store.project, session_id, "subagents" });
    const members = try std.fs.path.join(a, &.{ subagents, "workflows", "wf_1" });
    try tmp.dir.createDirPath(io, members);
    const files = [_]struct { []const u8, []const u8, []const u8 }{
        // Ended on its handback, with no notification in the parent.
        .{ subagents, "agent-handback", childTranscript("SubagentHandback") },
        // Ended on another tool call, but its sidecar says it finished.
        .{ subagents, "agent-finished", childTranscript("Bash") },
        .{ subagents, "agent-running", childTranscript("Bash") },
        .{ members, "agent-w1", childTranscript("Bash") },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ file[0], try std.fmt.allocPrint(a, "{s}.jsonl", .{file[1]}) }), .data = file[2] });
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ subagents, "agent-finished.meta.json" }), .data = "{\"agentType\":\"general\",\"finished\":true}" });

    const tasks = try store.provider.listSubagents(a, session_id, .{ .cwd = cwd }, null);
    try std.testing.expectEqual(@as(usize, 4), tasks.len);
    for (tasks) |task| {
        const expected: types.TaskStatus = if (std.mem.eql(u8, task.id, "handback") or std.mem.eql(u8, task.id, "finished")) .completed else .running;
        try std.testing.expectEqual(expected, task.status);
        if (std.mem.eql(u8, task.id, "handback")) try std.testing.expectEqualStrings("all done", task.output);
    }
    // The live stream names this member "w1" too (translate_events_test).
    const member = for (tasks) |task| {
        if (std.mem.eql(u8, task.parent_task_id, "wf_1")) break task;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("w1", member.id);
}

/// A turn that failed with an API error, and one the user interrupted
/// during a tool call, which Claude Code marks twice.
const failed_transcript =
    \\{"type":"user","uuid":"u1","parentUuid":null,"cwd":"/work/project","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"first"}}
    \\{"type":"assistant","uuid":"a1","parentUuid":"u1","isApiErrorMessage":true,"timestamp":"2026-01-01T00:00:01.000Z","message":{"id":"m1","model":"<synthetic>","content":[{"type":"text","text":"API Error: 529 overloaded"}]}}
    \\{"type":"user","uuid":"u2","parentUuid":"a1","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":"second"}}
    \\{"type":"assistant","uuid":"a2","parentUuid":"u2","timestamp":"2026-01-01T00:00:03.000Z","message":{"id":"m2","model":"m","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"sleep 9"}}]}}
    \\{"type":"user","uuid":"r1","parentUuid":"a2","timestamp":"2026-01-01T00:00:04.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"The user doesn't want to proceed with this tool use.","is_error":true}]}}
    \\{"type":"user","uuid":"i1","parentUuid":"r1","timestamp":"2026-01-01T00:00:05.000Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}
    \\{"type":"user","uuid":"i2","parentUuid":"i1","timestamp":"2026-01-01T00:00:06.000Z","message":{"role":"user","content":"[Request interrupted by user]"}}
    \\
;

test "history ends failed and interrupted turns with the live session's error item" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try Store.init(&tmp, a, failed_transcript);
    defer store.provider.deinit();

    const items = try store.provider.readHistory(a, session_id, .{ .cwd = cwd }, null);
    var errors: std.ArrayList(types.Item) = .empty;
    for (items) |item| if (item.kind == .@"error") try errors.append(a, item);
    try std.testing.expectEqual(@as(usize, 2), errors.items.len);
    try std.testing.expectEqualStrings("error-u1", errors.items[0].id);
    try std.testing.expectEqualStrings("u1", errors.items[0].turn_id);
    try std.testing.expectEqual(types.ItemStatus.failed, errors.items[0].status);
    try std.testing.expectEqualStrings("API Error: 529 overloaded", errors.items[0].text);
    try std.testing.expectEqualStrings("error-u2", errors.items[1].id);
    try std.testing.expectEqualStrings("u2", errors.items[1].turn_id);
    try std.testing.expectEqual(types.ItemStatus.cancelled, errors.items[1].status);
    try std.testing.expectEqualStrings("turn interrupted", errors.items[1].text);
    try std.testing.expectEqual(types.ItemKind.@"error", items[items.len - 1].kind);
}
