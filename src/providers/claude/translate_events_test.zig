//! Behavior tests of the events a scripted CLI's turns produce: plan and
//! compaction items, usage and timing, notices, native progress data, tasks,
//! failure codes, cost after resume, and steering a skill.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const root = @import("root.zig");
const history = @import("history.zig");

/// Answers control requests by subtype and, for the n-th user message,
/// prints turn<n>.jsonl from its working directory with @UUID@ replaced by
/// the message's uuid. A missing file plays nothing, so the turn keeps
/// running.
const script =
    \\#!/bin/sh
    \\answer() { printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$1"'","response":'"$2"'}}'; }
    \\n=0
    \\while read -r l; do
    \\  id=$(printf '%s' "$l" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
    \\  case "$l" in
    \\    *'"subtype":"initialize"'*)
    \\      if [ -f startup.jsonl ]; then cat startup.jsonl; exit 1; fi
    \\      answer "$id" '{"models":[],"claude_code_version":"9.9.9","commands":[{"name":"review","builtin":false},{"name":"clear","builtin":true}]}' ;;
    \\    *'"subtype":"get_context_usage"'*) answer "$id" '{"maxTokens":200000}' ;;
    \\    *'"type":"control_request"'*) answer "$id" '{}' ;;
    \\    *'"type":"user"'*)
    \\      n=$((n+1))
    \\      uuid=$(printf '%s' "$l" | sed 's/.*"uuid":"\([^"]*\)".*/\1/')
    \\      [ -f "turn$n.jsonl" ] && sed "s/@UUID@/$uuid/g" "turn$n.jsonl" ;;
    \\  esac
    \\done
;

const session_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e";
const short_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };

/// A scratch directory holding the script; the CLI runs in it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,
    cwd: []const u8,

    fn init(a: std.mem.Allocator) !Fixture {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "claude.sh", .data = script, .flags = .{ .permissions = .executable_file } });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, "claude.sh", a), .cwd = try tmp.dir.realPathFileAlloc(io, ".", a) };
    }

    fn write(fixture: *Fixture, name: []const u8, data: []const u8) !void {
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }

    fn deinit(fixture: *Fixture) void {
        fixture.tmp.cleanup();
    }
};

/// The events of the session up to and including the next turn_completed.
fn collect(s: *agent.Session, a: std.mem.Allocator) ![]const types.Event {
    var out: std.ArrayList(types.Event) = .empty;
    var waits: usize = 0;
    while (waits < 50) {
        const owned = s.nextEvent(short_wait) catch {
            waits += 1;
            continue;
        };
        defer owned.destroy();
        try out.append(a, try agent.providerkit.clone(types.Event, a, owned.event));
        if (owned.event.payload == .turn_completed) break;
    }
    return out.items;
}

const turn_one =
    \\{"type":"system","subtype":"init","cwd":"/w","tools":[],"model":"m1","permissionMode":"default","claude_code_version":"2.1.341","mcp_servers":[]}
    \\{"type":"command_lifecycle","command_uuid":"@UUID@","state":"started"}
    \\{"type":"system","subtype":"status","status":"compacting"}
    \\{"type":"system","subtype":"status","status":"compacting"}
    \\{"type":"system","subtype":"compact_boundary","uuid":"cb1","compact_metadata":{"trigger":"auto","pre_tokens":100,"post_tokens":40}}
    \\{"type":"system","subtype":"status","status":null}
    \\{"type":"stream_event","parent_tool_use_id":null,"event":{"type":"message_start","message":{"id":"m1","usage":{"input_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_5m_input_tokens":50,"ephemeral_1h_input_tokens":0},"output_tokens":1,"iterations":[{"type":"message","input_tokens":3,"cache_read_input_tokens":0,"cache_creation_input_tokens":4,"output_tokens":1},{"type":"advisor_message","input_tokens":99}]}}}}
    \\{"type":"assistant","uuid":"w-a1","parent_tool_use_id":null,"message":{"id":"m1","model":"m1","content":[{"type":"tool_use","id":"td","name":"TodoWrite","input":{"todos":[{"content":"step one","status":"in_progress"}]}}],"stop_reason":null,"usage":{"input_tokens":10,"output_tokens":5}}}
    \\{"type":"user","uuid":"w-u1","parent_tool_use_id":null,"message":{"content":[{"type":"tool_result","tool_use_id":"td","content":"ok"}]}}
    \\{"type":"assistant","uuid":"w-a2","parent_tool_use_id":null,"message":{"id":"m2","model":"m1","content":[{"type":"text","text":"Done"}],"stop_reason":"end_turn","usage":{"input_tokens":20,"output_tokens":7}}}
    \\{"type":"tool_progress","tool_use_id":"tb","tool_name":"Bash","parent_tool_use_id":null,"elapsed_time_seconds":1.5,"description":"Listing files"}
    \\{"type":"tool_progress","tool_use_id":"hook-123","tool_name":"PreToolUse","parent_tool_use_id":null,"elapsed_time_seconds":2}
    \\{"type":"system","subtype":"session_title_changed","title":"Renamed"}
    \\{"type":"system","subtype":"session_writes_lost","error_code":"ENOSPC","lost":["transcript"],"transcript_session_ids":["s1"],"uuid":"wl"}
    \\{"type":"system","subtype":"task_started","task_id":"sh1","task_type":"local_bash","description":"sleep","tool_use_id":"tx","is_backgrounded":true}
    \\{"type":"system","subtype":"task_notification","task_id":"sh1","status":"completed","duration_ms":4321,"summary":"done"}
    \\{"type":"system","subtype":"task_started","task_id":"wf1","task_type":"local_workflow","description":"probe"}
    \\{"type":"system","subtype":"task_progress","task_id":"wf1","workflow_progress":[{"type":"workflow_agent","index":0,"attempt":1,"agentId":"w1","label":"x","state":"start"},{"type":"workflow_agent","index":1,"attempt":1,"label":"queued one","state":"queued"}]}
    \\{"type":"result","subtype":"success","is_error":false,"result":"Done","num_turns":2,"duration_ms":1000,"duration_api_ms":900,"ttft_ms":120,"total_cost_usd":0.25,"usage":{"input_tokens":30,"output_tokens":12},"modelUsage":{},"user_message_uuids":["@UUID@"]}
    \\
;

const turn_two =
    \\{"type":"command_lifecycle","command_uuid":"@UUID@","state":"started"}
    \\{"type":"result","subtype":"success","is_error":true,"result":"Done, one action unchecked","num_turns":1,"duration_ms":5,"total_cost_usd":0.3,"usage":{},"permission_denials":[{"tool_name":"Bash","tool_use_id":"tz","tool_input":{"command":"rm x"},"auto_mode_unchecked":"no_verdict"}],"user_message_uuids":["@UUID@"]}
    \\
;

/// The data of the first native event named `name`.
fn nativeData(events: []const types.Event, a: std.mem.Allocator, name: []const u8) ?JsonView {
    for (events) |ev| if (ev.payload == .native and std.mem.eql(u8, ev.payload.native.name, name)) {
        return JsonView.parseBytes(a, ev.payload.native.data.?.bytes);
    };
    return null;
}

test "a turn reports plan and compaction items, usage, timing, notices, and tasks" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = try .init(a);
    defer fixture.deinit();
    try fixture.write("turn1.jsonl", turn_one);
    try fixture.write("turn2.jsonl", turn_two);
    const env: agent.Env = .{ .io = std.testing.io, .gpa = gpa, .environ = std.testing.environ };

    const provider = try root.create(env, .{ .path = fixture.path });
    defer provider.deinit();
    const s = try provider.start(.{ .config = .{ .cwd = fixture.cwd, .new_session_id = session_id } }, null);
    defer s.deinit();

    const res = try s.run(.{ .text = "hi" }, a, .none, null);
    try std.testing.expectEqual(types.TurnStatus.completed, res.status);
    try std.testing.expectEqual(@as(i64, 120), res.first_token_ms);
    try std.testing.expectEqual(@as(i64, 900), res.api_duration_ms);
    try std.testing.expect(res.usage.cache_expires_at_ms > 0);
    const events = try collect(s, a);

    var compaction_started: []const u8 = "";
    var compaction_done: ?types.Item = null;
    var plan_item: ?types.Item = null;
    var plan_update_item: []const u8 = "";
    var answer: ?types.Item = null;
    var context_tokens: i64 = 0;
    var cache_expires: i64 = 0;
    var title: []const u8 = "";
    var writes_lost: ?@FieldType(types.Event.Payload, "notice") = null;
    var shell: ?types.Task = null;
    var member_ids: std.ArrayList([]const u8) = .empty;
    for (events) |ev| switch (ev.payload) {
        .item_started => |p| if (p.item.kind == .compaction) {
            try std.testing.expectEqual(types.ItemStatus.in_progress, p.item.status);
            compaction_started = p.item.id;
        },
        .item_completed => |p| switch (p.item.kind) {
            .compaction => compaction_done = p.item,
            .plan => plan_item = p.item,
            .assistant_message => answer = p.item,
            else => {},
        },
        .plan_updated => |p| plan_update_item = p.item_id,
        .usage_updated => |p| if (p.usage.context_tokens > 0 and context_tokens == 0) {
            context_tokens = p.usage.context_tokens;
            cache_expires = p.usage.cache_expires_at_ms;
        },
        .session_updated => |p| title = p.info.title,
        .notice => |p| if (std.mem.eql(u8, p.code, types.notice_code.session_writes_lost)) {
            writes_lost = p;
        },
        .task_updated => |p| {
            if (std.mem.eql(u8, p.task.id, "sh1")) shell = p.task;
            if (std.mem.eql(u8, p.task.parent_task_id, "wf1")) try member_ids.append(a, p.task.id);
        },
        else => {},
    };

    // The compaction item starts in progress and completes under its ID.
    try std.testing.expect(compaction_started.len > 0);
    try std.testing.expectEqualStrings(compaction_started, compaction_done.?.id);
    try std.testing.expectEqual(types.ItemStatus.completed, compaction_done.?.status);
    // A plan item sits beside each plan update, with history's ID.
    try std.testing.expectEqualStrings("td", plan_update_item);
    try std.testing.expectEqualStrings("td/plan", plan_item.?.id);
    try std.testing.expectEqualStrings("- [-] step one", plan_item.?.text);
    // Assistant items carry their message's usage and their times.
    try std.testing.expectEqual(@as(i64, 7), answer.?.usage.?.output_tokens);
    try std.testing.expect(answer.?.started_at_ms > 0);
    try std.testing.expect(answer.?.completed_at_ms >= answer.?.started_at_ms);
    // Context use comes from the last message iteration; the cache expiry
    // from the request's cache lifetime.
    try std.testing.expectEqual(@as(i64, 8), context_tokens);
    try std.testing.expect(cache_expires > 0);
    try std.testing.expectEqualStrings("Renamed", title);
    try std.testing.expectEqual(types.NoticeLevel.warning, writes_lost.?.level);
    try std.testing.expectEqualStrings("ENOSPC", JsonView.parseBytes(a, writes_lost.?.data.?.bytes).str("error_code"));
    try std.testing.expectEqual(@as(i64, 4321), shell.?.duration_ms);
    try std.testing.expectEqual(types.TaskStatus.completed, shell.?.status);
    // Workflow members carry their agent IDs, as history does; a member
    // without one is not reported yet.
    try std.testing.expectEqual(@as(usize, 1), member_ids.items.len);
    try std.testing.expectEqualStrings("w1", member_ids.items[0]);
    // Progress data stays native; hook heartbeats are not tool progress.
    try std.testing.expectEqualStrings("Listing files", nativeData(events, a, "claude/tool_progress").?.str("description"));
    try std.testing.expectEqualStrings("PreToolUse", nativeData(events, a, "claude/hook_progress").?.str("hook_event"));

    const unchecked = try s.run(.{ .text = "again" }, a, .none, null);
    try std.testing.expectEqual(types.TurnStatus.failed, unchecked.status);
    const err = unchecked.@"error".?;
    try std.testing.expectEqualStrings(types.error_code.auto_mode_unchecked, err.code);
    try std.testing.expect(std.mem.indexOf(u8, err.message, "Bash") != null);
    try std.testing.expectEqualStrings("no_verdict", JsonView.parseBytes(a, err.data.?.bytes).items()[0].object.get("auto_mode_unchecked").?.string);
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), unchecked.usage.cost_usd, 1e-9);
}

test "steering a skill fails with needs_own_turn" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = try .init(a);
    defer fixture.deinit();
    try fixture.write("turn1.jsonl",
        \\{"type":"command_lifecycle","command_uuid":"@UUID@","state":"started"}
        \\
    );
    const env: agent.Env = .{ .io = std.testing.io, .gpa = gpa, .environ = std.testing.environ };
    const provider = try root.create(env, .{ .path = fixture.path });
    defer provider.deinit();
    const s = try provider.start(.{ .config = .{ .cwd = fixture.cwd, .new_session_id = session_id } }, null);
    defer s.deinit();

    _ = try s.send(.{ .text = "long task" }, null);
    var diag: agent.Diagnostics = .{};
    const skill_part = [_]types.Part{.{ .type = .skill, .name = "review" }};
    try std.testing.expectError(error.SteerRejected, s.send(.{ .parts = &skill_part, .delivery = .steer }, &diag));
    try std.testing.expectEqualStrings(types.error_code.needs_own_turn, diag.info.?.code);
    try std.testing.expectError(error.SteerRejected, s.send(.{ .text = "/review src", .delivery = .steer }, null));
    // Built-in commands and plain text still steer; a queued skill waits
    // for its own turn.
    _ = try s.send(.{ .text = "also check tests", .delivery = .steer }, null);
    _ = try s.send(.{ .parts = &skill_part, .delivery = .queue }, null);
}

test "the first turn after a resume reports only its own cost" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = try .init(a);
    defer fixture.deinit();
    const project = try std.fs.path.join(a, &.{ "config", "projects", try history.projectDirName(a, fixture.cwd) });
    try fixture.tmp.dir.createDirPath(io, project);
    // The CLI saves its running totals as cost-state records; a resumed
    // CLI from 2.1.280 on continues from the last one.
    try fixture.write(try std.fs.path.join(a, &.{ project, session_id ++ ".jsonl" }),
        \\{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e","message":{"role":"user","content":"first"}}
        \\{"type":"cost-state","sessionId":"0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e","totalCostUSD":1.5}
        \\{"type":"assistant","uuid":"a1","parentUuid":"u1","sessionId":"0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e","message":{"id":"m1","content":[{"type":"text","text":"one"}]}}
        \\{"type":"cost-state","sessionId":"0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e","totalCostUSD":2.0}
        \\
    );
    const config_dir = try std.fs.path.join(a, &.{ fixture.cwd, "config" });
    var config_env: types.StringMap = .{};
    try config_env.map.put(a, "CLAUDE_CONFIG_DIR", config_dir);
    const env: agent.Env = .{ .io = io, .gpa = gpa, .environ = std.testing.environ };
    const provider = try root.create(env, .{ .path = fixture.path });
    defer provider.deinit();

    const turn = "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"" ++ session_id ++ "\",\"cwd\":\"/w\",\"tools\":[],\"model\":\"m1\",\"claude_code_version\":\"VERSION\",\"mcp_servers\":[]}\n" ++
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"ok\",\"num_turns\":1,\"duration_ms\":5,\"total_cost_usd\":2.5,\"usage\":{},\"user_message_uuids\":[\"@UUID@\"]}\n";
    for ([_]struct { []const u8, f64 }{ .{ "2.1.341", 0.5 }, .{ "2.1.200", 2.5 } }) |case| {
        try fixture.write("turn1.jsonl", try std.mem.replaceOwned(u8, a, turn, "VERSION", case[0]));
        const s = try provider.start(.{ .config = .{ .cwd = fixture.cwd, .resume_id = session_id, .env = config_env } }, null);
        defer s.deinit();
        const res = try s.run(.{ .text = "next" }, a, .none, null);
        try std.testing.expectApproxEqAbs(case[1], res.usage.cost_usd, 1e-9);
    }
}

test "a resume whose session is gone fails session_not_found" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = try .init(a);
    defer fixture.deinit();
    try fixture.write("startup.jsonl",
        \\{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","num_turns":0,"duration_ms":0,"usage":{},"errors":["resume target missing"],"startup_failure_reason":"resume_target_not_found"}
        \\
    );
    const env: agent.Env = .{ .io = std.testing.io, .gpa = gpa, .environ = std.testing.environ };
    const provider = try root.create(env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expectError(error.SessionNotFound, provider.start(.{ .config = .{ .cwd = fixture.cwd, .resume_id = session_id } }, null));
}

test "a steer the CLI folds in joins the running turn and its failure has one error item" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture: Fixture = try .init(a);
    defer fixture.deinit();
    const lead = "11111111-1111-4111-8111-111111111111";
    try fixture.write("turn1.jsonl",
        \\{"type":"command_lifecycle","command_uuid":"@UUID@","state":"started"}
        \\
    );
    try fixture.write("turn2.jsonl",
        \\{"type":"command_lifecycle","command_uuid":"@UUID@","state":"started"}
        \\{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","num_turns":1,"duration_ms":5,"usage":{},"errors":["boom"],"user_message_uuids":["
    ++ lead ++
        \\","@UUID@"]}
        \\
    );
    const env: agent.Env = .{ .io = std.testing.io, .gpa = gpa, .environ = std.testing.environ };
    const provider = try root.create(env, .{ .path = fixture.path });
    defer provider.deinit();
    const s = try provider.start(.{ .config = .{ .cwd = fixture.cwd, .new_session_id = session_id } }, null);
    defer s.deinit();

    const first = try s.send(.{ .text = "long task", .turn_id = lead }, null);
    const steer = try s.send(.{ .text = "also check tests", .delivery = .steer }, null);
    const result = try first.wait(a, .none, null);
    try std.testing.expectEqual(types.TurnStatus.failed, result.status);
    const joined = try steer.wait(a, .none, null);
    try std.testing.expectEqual(types.TurnStatus.failed, joined.status);

    var steer_started: ?types.Event = null;
    var error_items: usize = 0;
    var completed: usize = 0;
    var waits: usize = 0;
    while (completed < 2 and waits < 50) {
        const owned = s.nextEvent(short_wait) catch {
            waits += 1;
            continue;
        };
        defer owned.destroy();
        switch (owned.event.payload) {
            .turn_started => if (std.mem.eql(u8, owned.event.turn_id, steer.id.slice())) {
                steer_started = try agent.providerkit.clone(types.Event, a, owned.event);
            },
            .item_completed => |done| if (done.item.kind == .@"error") {
                error_items += 1;
                try std.testing.expectEqualStrings("error-" ++ lead, done.item.id);
            },
            .turn_completed => completed += 1,
            else => {},
        }
    }
    try std.testing.expectEqualStrings(lead, steer_started.?.payload.turn_started.joined_turn_id);
    try std.testing.expectEqual(@as(usize, 1), error_items);
}
