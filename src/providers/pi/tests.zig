//! Pi provider tests that drive a session against a scripted stand-in for
//! "pi --mode rpc" with the bridge extension loaded.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const create = @import("provider.zig").create;
const history = @import("history.zig");

const testing = std.testing;
const gpa = testing.allocator;

/// A stand-in for "pi --mode rpc" that loaded the bridge: it reads the
/// bridge token from AGENT_CLI_BRIDGE, lists the bridge's control command,
/// and answers every command with an empty success. `arms` are `case`
/// arms tried first; one prints events, and sets `data` to the response's
/// data, or to `none` to send no response. `status KEY TEXT` reports a
/// bridge status, with TEXT escaped as a JSON string's content.
fn fakePi(comptime arms: []const u8) []const u8 {
    return
    \\tok=${AGENT_CLI_BRIDGE#*\"token\":\"}; tok=${tok%%\"*}
    \\n=0; prompts=0
    \\status() { n=$((n+1)); printf '{"type":"extension_ui_request","id":"s%s","method":"setStatus","statusKey":"%s:%s","statusText":"%s"}\n' "$n" "$tok" "$1" "$2"; }
    \\respond() { printf '{"type":"response","id":"%s","success":true,"data":%s}\n' "$id" "$1"; }
    \\while IFS= read -r line; do
    \\  id=${line#*\"id\":\"}; id=${id%%\"*}
    \\  data='{}'
    \\  case $line in
    \\  *'"type":"extension_ui_response"'*) data=none;;
    \\
    ++ arms ++
        \\
        \\  *'"type":"get_state"'*) data='{"sessionId":"s1","sessionFile":""}';;
        \\  *'"type":"get_commands"'*) data='{"commands":[{"name":"agent-cli-control","source":"extension"}]}';;
        \\  esac
        \\  [ "$data" = none ] || respond "$data"
        \\done
    ;
}

/// Answers the bridge's control command with success, as the bridge does.
const control_arm =
    \\  *'agent-cli-control'*)
    \\    rest=${line#*nonce}; rest=${rest#?????}; nonce=${rest%%\\*}
    \\    status control "{\\\"nonce\\\":\\\"$nonce\\\",\\\"ok\\\":true}"
    \\    data='{"disposition":"handled"}';;
;

/// Starts a run for each prompt: Pi answers "started", then the run starts.
const run_arm =
    \\  *'"type":"prompt"'*)
    \\    respond '{"disposition":"started"}'; data=none
    \\    echo '{"type":"agent_start"}';;
;

const Fixture = struct {
    threaded: std.Io.Threaded,
    provider: agent.Provider,
    session: *agent.Session,
    arena: std.heap.ArenaAllocator,

    fn start(f: *Fixture, comptime script: []const u8, cfg: types.Config) !void {
        f.threaded = .init(gpa, .{});
        errdefer f.threaded.deinit();
        const env: agent.Env = .{ .io = f.threaded.io(), .gpa = gpa, .environ = .empty };
        f.provider = try create(env, .{ .path = "/nonexistent/pi", .bridge_path = "/nonexistent/bridge.ts" });
        errdefer f.provider.deinit();
        var config = cfg;
        // The prefix runs the fake; the Pi path and its arguments become the
        // script's ignored positional parameters.
        config.command_prefix = &.{ "/bin/sh", "-c", script, "fake-pi" };
        f.session = try f.provider.start(.{ .config = config }, null);
        f.arena = .init(gpa);
    }

    fn deinit(f: *Fixture) void {
        f.session.deinit();
        f.provider.deinit();
        f.arena.deinit();
        f.threaded.deinit();
    }

    /// The next event with payload `tag`, skipping others; null when the
    /// session ended first. Destroy it.
    fn next(f: *Fixture, comptime tag: std.meta.Tag(types.Event.Payload)) !?*agent.OwnedEvent {
        while (true) {
            const ev = f.session.nextEvent(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |e| switch (e) {
                error.EndOfStream => return null,
                else => return e,
            };
            if (ev.event.payload == tag) return ev;
            ev.destroy();
        }
    }

    /// The next task update, copied into the fixture's arena.
    fn nextTask(f: *Fixture) !types.Task {
        const ev = (try f.next(.task_updated)).?;
        defer ev.destroy();
        return agent.providerkit.clone(types.Task, f.arena.allocator(), ev.event.payload.task_updated.task);
    }

    /// The next item event of kind `kind`, copied into the fixture's arena.
    fn nextItem(f: *Fixture, comptime tag: std.meta.Tag(types.Event.Payload), kind: types.ItemKind) !types.Item {
        while (true) {
            const ev = (try f.next(tag)).?;
            defer ev.destroy();
            const item = @field(ev.event.payload, @tagName(tag)).item;
            if (item.kind == kind) return agent.providerkit.clone(types.Item, f.arena.allocator(), item);
        }
    }

    /// Whether a line the library sent contains every one of `parts`.
    fn sent(f: *Fixture, parts: []const []const u8) !bool {
        while (try f.next(.wire)) |ev| {
            defer ev.destroy();
            const wire = ev.event.payload.wire;
            if (wire.direction != .send) continue;
            for (parts) |part| {
                if (std.mem.indexOf(u8, wire.line, part) == null) break;
            } else return true;
        }
        return false;
    }

    fn call(f: *Fixture, method: []const u8) !void {
        _ = try f.session.call(method, null, f.arena.allocator(), null);
    }
};

test "nested subagents name their parent and report their own usage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"emit"'*)
        \\    status event '{\"event\":\"created\",\"payload\":{\"id\":\"p1\",\"type\":\"general-purpose\",\"depth\":1,\"isBackground\":true}}'
        \\    status event '{\"event\":\"started\",\"payload\":{\"id\":\"n1\",\"type\":\"Explore\",\"depth\":2,\"parentAgentId\":\"p1\"}}'
        \\    status event '{\"event\":\"completed\",\"payload\":{\"id\":\"n1\",\"status\":\"completed\",\"depth\":2,\"parentAgentId\":\"p1\",\"result\":\"found\",\"usage\":{\"totalTokens\":30},\"ownUsage\":{\"totalTokens\":10}}}';;
        \\  *'"type":"get_state"'*) data="{\"sessionId\":\"s1\",\"sessionFile\":\"\",\"sessionName\":\"$PI_CODING_AGENT_SESSION_DIR\"}";;
    ), .{ .provider_options = .of("{\"session_dir\":\"/tmp/pi-sessions\"}") });
    defer f.deinit();
    // pi-subagents stores agent sessions where this variable points.
    try testing.expectEqualStrings("/tmp/pi-sessions", (try f.session.info(f.arena.allocator())).title);
    try f.call("emit");
    const parent = try f.nextTask();
    try testing.expectEqualStrings("p1", parent.id);
    try testing.expectEqualStrings("", parent.parent_task_id);
    try testing.expectEqual(@as(u32, 1), parent.subagent.?.depth);
    const started = try f.nextTask();
    try testing.expectEqualStrings("n1", started.id);
    try testing.expectEqualStrings("p1", started.parent_task_id);
    try testing.expectEqual(@as(u32, 2), started.subagent.?.depth);
    const done = try f.nextTask();
    try testing.expectEqual(types.TaskStatus.completed, done.status);
    try testing.expectEqualStrings("found", done.output);
    try testing.expectEqual(@as(i64, 10), done.usage.?.total_tokens);
}

test "the bridge reports the session's tools, and a session without the bridge reports none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"emit"'*) status tools '[\"read\",\"lookup\"]';;
        \\  *'"type":"new_session"'*) nobridge=1;;
        \\  *'"type":"get_commands"'*) if [ -n "$nobridge" ]; then data='{"commands":[]}'; else data='{"commands":[{"name":"agent-cli-control","source":"extension"}]}'; fi;;
    ), .{});
    defer f.deinit();
    const a = f.arena.allocator();
    try testing.expect((try f.session.info(a)).tools == null);
    try f.call("emit");
    const updated = (try f.next(.session_updated)).?;
    defer updated.destroy();
    const tools = updated.event.payload.session_updated.info.tools.?;
    try testing.expectEqual(@as(usize, 2), tools.len);
    try testing.expectEqualStrings("lookup", tools[1]);
    try f.call("new_session");
    try testing.expect((try f.session.info(a)).tools == null);
}

test "workflow runs are workflow tasks, and their agents name them as parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"emit"'*)
        \\    status event '{\"event\":\"workflow_started\",\"payload\":{\"id\":\"wf_1\",\"name\":\"review\",\"status\":\"running\",\"phaseLabel\":\"scan\",\"toolCallId\":\"call-9\"}}'
        \\    status event '{\"event\":\"started\",\"payload\":{\"id\":\"a1\",\"depth\":1,\"workflowId\":\"wf_1\"}}'
        \\    status event '{\"event\":\"workflow_settled\",\"payload\":{\"id\":\"wf_1\",\"name\":\"review\",\"status\":\"killed\",\"phaseLabel\":\"scan\",\"totalToolCalls\":4}}';;
    ), .{});
    defer f.deinit();
    try f.call("emit");
    const run = try f.nextTask();
    try testing.expectEqual(types.TaskKind.workflow, run.kind);
    try testing.expectEqualStrings(types.task_native_kind.pi_workflow, run.native_kind);
    try testing.expectEqual(types.TaskStatus.running, run.status);
    try testing.expectEqualStrings("review", run.description);
    try testing.expectEqualStrings("scan", run.summary);
    try testing.expectEqualStrings("call-9", run.tool_call_id);
    const member = try f.nextTask();
    try testing.expectEqualStrings("wf_1", member.parent_task_id);
    const settled = try f.nextTask();
    try testing.expectEqualStrings("wf_1", settled.id);
    try testing.expectEqual(types.TaskStatus.stopped, settled.status);
    try testing.expectEqual(@as(u32, 4), settled.tool_uses);
    // The workflow cannot be stopped, and its agent belongs to it.
    try testing.expectError(error.NotFound, f.session.stopTask("wf_1", null));
    try testing.expectError(error.InvalidParams, f.session.stopTask("a1", null));
}

test "a background agent outlives its turn, and stopTask stops it through pi-subagents" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'agent-cli-control'*'stop_subagent'*)
        \\    rest=${line#*nonce}; rest=${rest#?????}; nonce=${rest%%\\*}
        \\    status event '{\"event\":\"failed\",\"payload\":{\"id\":\"bg1\",\"status\":\"stopped\"}}'
        \\    status control "{\\\"nonce\\\":\\\"$nonce\\\",\\\"ok\\\":true}"
        \\    data='{"disposition":"handled"}';;
        \\  *'"type":"prompt"'*)
        \\    respond '{"disposition":"started"}'; data=none
        \\    echo '{"type":"agent_start"}'
        \\    status event '{\"event\":\"created\",\"payload\":{\"id\":\"bg1\",\"depth\":1,\"isBackground\":true}}'
        \\    echo '{"type":"agent_settled","aborted":false}';;
        \\  *'"type":"get_commands"'*)
        \\    status subagents '{\"version\":2,\"features\":[]}'
        \\    data='{"commands":[{"name":"agent-cli-control","source":"extension"}]}';;
    ), .{});
    defer f.deinit();
    try testing.expect(f.session.capabilities.stop_task);
    _ = try f.session.run(.{ .text = "go" }, f.arena.allocator(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }, null);
    const state = try f.session.state(f.arena.allocator());
    try testing.expectEqual(@as(usize, 1), state.tasks.len);
    try testing.expectEqual(types.TaskStatus.running, state.tasks[0].status);
    try testing.expect(state.background_work);
    try f.session.stopTask("bg1", null);
    while (true) {
        const task = try f.nextTask();
        if (task.status == .running) continue;
        try testing.expectEqual(types.TaskStatus.stopped, task.status);
        break;
    }
    try testing.expectEqual(@as(usize, 0), (try f.session.state(f.arena.allocator())).tasks.len);
}

test "interrupt gives up after 5 s when Pi does not answer the abort" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(run_arm ++
        \\
        \\  *'"type":"abort"'*) data=none;;
        \\  *'"type":"clear_queue"'*) data='{"steering":[],"followUp":[]}';;
    ), .{});
    defer f.deinit();
    _ = try f.session.send(.{ .text = "go" }, null);
    (try f.next(.turn_started)).?.destroy();
    const io = f.threaded.io();
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expectError(error.Timeout, f.session.interrupt("", null));
    const waited = std.Io.Clock.awake.now(io).toMilliseconds() - began;
    try testing.expect(waited >= agent.providerkit.interrupt_ack_timeout_ms - 100);
}

test "interrupt gives up after 5 s in all when Pi does not answer the queue clear" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(run_arm ++
        \\
        \\  *'"type":"abort"'*) data=none;;
        \\  *'"type":"clear_queue"'*) data=none;;
    ), .{});
    defer f.deinit();
    _ = try f.session.send(.{ .text = "go" }, null);
    (try f.next(.turn_started)).?.destroy();
    const io = f.threaded.io();
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    try testing.expectError(error.Timeout, f.session.interrupt("", null));
    const waited = std.Io.Clock.awake.now(io).toMilliseconds() - began;
    try testing.expect(waited >= agent.providerkit.interrupt_ack_timeout_ms - 100);
    try testing.expect(waited < agent.providerkit.interrupt_ack_timeout_ms + 1000);
}

test "MCP server sign-in settings get a config_ignored notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var servers: std.json.ArrayHashMap(types.McpServer) = .{};
    defer servers.deinit(gpa);
    try servers.map.put(gpa, "docs", .{ .url = "https://docs.invalid/mcp", .oauth = .{ .client_id = "app" } });
    var f: Fixture = undefined;
    try f.start(fakePi(control_arm), .{ .mcp_servers = servers });
    defer f.deinit();
    const ev = (try f.next(.notice)).?;
    defer ev.destroy();
    try testing.expectEqualStrings("config_ignored", ev.event.payload.notice.code);
    try testing.expect(std.mem.indexOf(u8, ev.event.payload.notice.message, "mcp_servers[docs].oauth") != null);
}

test "the service tier reaches the bridge before the turn that sets it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(control_arm ++ "\n" ++ run_arm), .{ .wire_tap = true });
    defer f.deinit();
    _ = try f.session.send(.{ .text = "go", .service_tier = "priority" }, null);
    try testing.expect(try f.sent(&.{ "/agent-cli-control ", "\\\"action\\\":\\\"service_tier\\\"", "\\\"tier\\\":\\\"priority\\\"" }));
    try testing.expect(try f.sent(&.{ "\"type\":\"prompt\"", "\"message\":\"go\"" }));
}

test "a denied tool call gives Pi the user's reason" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"ask"'*)
        \\    printf '{"type":"extension_ui_request","id":"ui1","method":"input","title":"%s","placeholder":"%s"}\n' "$tok" '{\"kind\":\"permission\",\"toolName\":\"bash\",\"toolCallId\":\"c1\",\"input\":{\"command\":\"rm -rf build\"}}';;
    ), .{ .permission_mode = types.permission_mode.default, .wire_tap = true });
    defer f.deinit();
    try f.call("ask");
    const ev = (try f.next(.permission_request)).?;
    defer ev.destroy();
    try testing.expectEqualStrings("rm -rf build", ev.event.payload.permission_request.command);
    try f.session.respond("ui1", .{ .permission = .{ .decision = .deny, .message = "use make clean" } }, null);
    try testing.expect(try f.sent(&.{ "\"type\":\"extension_ui_response\"", "\"id\":\"ui1\"", "\\\"allow\\\":false", "\\\"reason\\\":\\\"use make clean\\\"" }));
}

test "the bridge's user-entry ask gets the input's turn ID" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"prompt"'*)
        \\    respond '{"disposition":"started"}'; data=none
        \\    echo '{"type":"agent_start"}'
        \\    echo '{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"hi"}],"timestamp":7}}'
        \\    echo '{"type":"extension_ui_request","id":"q1","method":"input","title":"'"$tok"'","placeholder":"{\"kind\":\"user\",\"entryId\":\"e1\",\"timestamp\":7}"}';;
    ), .{ .wire_tap = true });
    defer f.deinit();
    _ = try f.session.send(.{ .text = "hi", .turn_id = "host-1" }, null);
    const user = try f.nextItem(.item_completed, .user_message);
    try testing.expectEqualStrings("e1", user.id);
    try testing.expectEqualStrings("host-1", user.input_turn_id);
    try testing.expect(try f.sent(&.{ "\"id\":\"q1\"", "turnId", "host-1" }));
}

test "steers get their own turn start when Pi takes them, and end prompt_dropped when an interrupt clears them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"prompt"'*)
        \\    prompts=$((prompts+1))
        \\    if [ $prompts = 1 ]; then respond '{"disposition":"started"}'; echo '{"type":"agent_start"}'
        \\    else respond '{"disposition":"queued"}'; fi
        \\    data=none;;
        \\  *'"type":"take_steer"'*)
        \\    echo '{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"first steer"}],"timestamp":7}}';;
        \\  *'"type":"clear_queue"'*) data='{"steering":["second steer"],"followUp":[]}';;
        \\  *'"type":"abort"'*)
        \\    respond '{}'; data=none
        \\    echo '{"type":"agent_settled","aborted":true}';;
    ), .{});
    defer f.deinit();
    const running = try f.session.send(.{ .text = "go" }, null);
    (try f.next(.turn_started)).?.destroy();
    const first = try f.session.send(.{ .text = "first steer", .delivery = .steer }, null);
    try f.call("take_steer");
    while (true) {
        const ev = (try f.next(.turn_started)).?;
        defer ev.destroy();
        if (!std.mem.eql(u8, ev.event.turn_id, first.id.slice())) continue;
        try testing.expectEqualStrings(running.id.slice(), ev.event.payload.turn_started.joined_turn_id);
        break;
    }
    const second = try f.session.send(.{ .text = "second steer", .delivery = .steer }, null);
    try f.session.interrupt("", null);
    var diag: agent.Diagnostics = .{};
    try testing.expectError(error.Cancelled, f.session.wait(second.id.slice(), f.arena.allocator(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }, &diag));
    try testing.expectEqualStrings(types.error_code.prompt_dropped, diag.info.?.code);
}

test "plans and compactions are items, the compaction's from its start; empty text blocks are not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"prompt"'*)
        \\    respond '{"disposition":"started"}'; data=none
        \\    echo '{"type":"agent_start"}'
        \\    echo '{"type":"message_start","message":{"role":"assistant"}}'
        \\    echo '{"type":"message_update","assistantMessageEvent":{"type":"text_start","contentIndex":0}}'
        \\    echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":""},{"type":"toolCall","id":"t1","name":"todo","arguments":{}}],"stopReason":"toolUse"}}'
        \\    echo '{"type":"tool_execution_end","toolCallId":"t1","toolName":"todo","result":{"content":[],"details":{"todos":[{"id":1,"text":"read","done":true},{"id":2,"text":"write","done":false}]}}}'
        \\    echo '{"type":"tool_execution_end","toolCallId":"t2","toolName":"todo","result":{"content":[],"details":{"todos":[{"id":1,"text":"read","done":true},{"id":2,"text":"write","done":true}]}}}'
        \\    echo '{"type":"compaction_start","reason":"threshold"}'
        \\    echo '{"type":"compaction_end","reason":"threshold","result":{"summary":"so far","tokensBefore":9,"estimatedTokensAfter":3}}'
        \\    echo '{"type":"message_start","message":{"role":"assistant"}}'
        \\    echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stopReason":"stop"}}'
        \\    echo '{"type":"agent_settled","aborted":false}';;
    ), .{});
    defer f.deinit();
    _ = try f.session.send(.{ .text = "go" }, null);
    // The item events of the turn, in order, as "<event> <kind> <status> <id> <text>".
    var seen: std.ArrayList([]const u8) = .empty;
    while (true) {
        const ev = f.session.nextEvent(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |e| return e;
        defer ev.destroy();
        const item = switch (ev.event.payload) {
            .item_started => |p| p.item,
            .item_updated => |p| p.item,
            .item_completed => |p| p.item,
            .turn_completed => break,
            else => continue,
        };
        if (item.kind == .tool_call) continue;
        try seen.append(f.arena.allocator(), try std.fmt.allocPrint(f.arena.allocator(), "{t} {t} {t} {s} {s}", .{ ev.event.payload, item.kind, item.status, item.id, item.text }));
    }
    const compaction_id = blk: {
        for (seen.items) |line| if (std.mem.startsWith(u8, line, "item_started compaction")) {
            var words = std.mem.splitScalar(u8, line, ' ');
            for (0..3) |_| _ = words.next();
            break :blk words.next().?;
        };
        return error.TestUnexpectedResult;
    };
    const a = f.arena.allocator();
    const want = [_][]const u8{
        "item_started plan in_progress t1/plan - [x] read\n- [ ] write",
        "item_updated plan in_progress t1/plan - [x] read\n- [x] write",
        try std.fmt.allocPrint(a, "item_started compaction in_progress {s} ", .{compaction_id}),
        try std.fmt.allocPrint(a, "item_completed compaction completed {s} so far", .{compaction_id}),
        "item_started assistant_message in_progress ",
        "item_completed assistant_message completed ",
        "item_completed plan completed t1/plan - [x] read\n- [x] write",
    };
    try testing.expectEqual(want.len, seen.items.len);
    for (want, seen.items) |expected, got| {
        if (!std.mem.startsWith(u8, got, expected)) {
            std.debug.print("want prefix: {s}\ngot: {s}\n", .{ expected, got });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.endsWith(u8, seen.items[5], " done"));
}

test "Pi exiting while the session is idle ends it as stopped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.start(fakePi(
        \\  *'"type":"quit"'*) respond '{}'; exit 3;;
    ), .{});
    defer f.deinit();
    try f.call("quit");
    while (try f.next(.wire)) |ev| ev.destroy();
    try testing.expect(f.session.isClosed());
    try testing.expectEqual(null, f.session.endError(f.arena.allocator()));
}

test "provider call and listModels run a short-lived Pi with --offline --no-session in the cwd" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(env.io, .{ .sub_path = "pi", .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\if [ "$1" = --version ]; then echo 1.9.1; exit 0; fi
        \\args="$*"
        \\while IFS= read -r line; do
        \\  id=${line#*\"id\":\"}; id=${id%%\"*}
        \\  case $line in
        \\  *'"type":"get_state"'*) data='{"sessionId":"s1","sessionFile":""}';;
        \\  *'"type":"get_commands"'*) data="{\"commands\":[],\"cwd\":\"$PWD\",\"args\":\"$args\"}";;
        \\  *'"type":"get_available_models"'*) data='{"models":[{"provider":"openai","id":"gpt","serviceTiers":[{"id":"flex","name":"Flex"},"priority"]}]}';;
        \\  *) data='{}';;
        \\  esac
        \\  printf '{"type":"response","id":"%s","success":true,"data":%s}\n' "$id" "$data"
        \\done
        \\
    });
    const dir = try tmp.dir.realPathFileAlloc(env.io, ".", a);
    const p = try create(env, .{ .path = try std.fs.path.join(a, &.{ dir, "pi" }) });
    defer p.deinit();
    try testing.expect(p.capabilities().provider_call);
    const data = JsonView.parseBytes(a, (try p.call(a, "get_commands", null, .{ .cwd = dir }, null)).?.bytes);
    try testing.expectEqualStrings(dir, data.str("cwd"));
    const args = data.str("args");
    try testing.expect(std.mem.indexOf(u8, args, "--mode rpc") != null);
    try testing.expect(std.mem.indexOf(u8, args, "--offline") != null);
    try testing.expect(std.mem.indexOf(u8, args, "--no-session") != null);
    try testing.expect(std.mem.indexOf(u8, args, "--extension") == null);
    const models = try p.listModels(a, .{ .cwd = dir }, null);
    try testing.expectEqual(@as(usize, 1), models.len);
    try testing.expectEqualStrings("openai/gpt", models[0].id);
    try testing.expectEqual(@as(usize, 2), models[0].service_tiers.len);
    try testing.expectEqualStrings("flex", models[0].service_tiers[0]);
    try testing.expectEqualStrings("priority", models[0].service_tiers[1]);
}

test "history ends failed and aborted turns with the live session's error item, and keeps host turn IDs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_][]const u8{
        \\{"type":"message","id":"u1","parentId":null,"message":{"role":"user","content":"hi"}}
        ,
        \\{"type":"custom","id":"c1","parentId":"u1","customType":"agent-cli-turn","data":{"entryId":"u1","turnId":"host-1"}}
        ,
        \\{"type":"message","id":"a1","parentId":"c1","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"overloaded","model":"m"}}
        ,
        \\{"type":"message","id":"u2","parentId":"a1","message":{"role":"user","content":"again"}}
        ,
        \\{"type":"message","id":"a2","parentId":"u2","message":{"role":"assistant","content":[{"type":"text","text":"par"}],"stopReason":"aborted"}}
        ,
        \\{"type":"message","id":"u3","parentId":"a2","message":{"role":"user","content":"ok"}}
        ,
        \\{"type":"message","id":"a3","parentId":"u3","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stopReason":"stop"}}
        ,
    };
    var chain: std.ArrayList(history.Entry) = .empty;
    for (lines) |line| {
        const json = JsonView.parseBytes(a, line);
        try chain.append(a, .{ .json = json, .id = json.str("id"), .parent = null });
    }
    const items = try history.historyItems(a, chain.items);
    try testing.expectEqual(@as(usize, 7), items.len);
    // The bridge's agent-cli-turn entry gives u1 its host turn ID; u2 has none.
    try testing.expectEqualStrings("host-1", items[0].input_turn_id);
    try testing.expectEqualStrings("", items[2].input_turn_id);
    try testing.expectEqual(types.ItemKind.@"error", items[1].kind);
    try testing.expectEqualStrings("error-u1", items[1].id);
    try testing.expectEqualStrings("u1", items[1].turn_id);
    try testing.expectEqual(types.ItemStatus.failed, items[1].status);
    try testing.expectEqualStrings("overloaded (stop reason error, model m)", items[1].text);
    try testing.expectEqualStrings("error-u2", items[4].id);
    try testing.expectEqualStrings("u2", items[4].turn_id);
    try testing.expectEqual(types.ItemStatus.cancelled, items[4].status);
    try testing.expectEqualStrings("turn interrupted", items[4].text);
    try testing.expectEqual(types.ItemKind.assistant_message, items[6].kind);
}
