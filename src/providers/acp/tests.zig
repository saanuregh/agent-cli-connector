//! Session behavior against the fake agent, on protocol version 1 and 2:
//! streaming, tool calls, plans, usage, config updates, extensions, turn
//! failures, resume, setters, `call`, and start-up options.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const root = @import("root.zig");
const test_agent = @import("test_agent.zig");
const Fixture = test_agent.Fixture;
const timeout = test_agent.timeout;
const find = test_agent.find;

const skipOnWindows = test_agent.skipOnWindows;

const startSession = test_agent.startSession;

/// Runs `text` as a turn and returns the session events up to its end.
fn runTurn(f: *Fixture, session: *agent.Session, in: types.Input) ![]const types.Event {
    _ = try session.send(in, null);
    return f.turnEvents(session);
}

fn result(events: []const types.Event) types.TurnResult {
    return find(events, .turn_completed, "").?.payload.turn_completed.result;
}

fn completedItem(events: []const types.Event, id: []const u8) !types.Item {
    const ev = find(events, .item_completed, id) orelse {
        std.debug.print("no item_completed for {s}\n", .{id});
        return error.TestExpectedItem;
    };
    return ev.payload.item_completed.item;
}

test "a message streams into one item and its text is the turn's text" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "say hello" });
        const id = if (gen == .v1) "agent:1" else "agent:m1";
        try testing.expectEqual(types.ItemKind.assistant_message, find(events, .item_started, id).?.payload.item_started.item.kind);
        var deltas: std.ArrayList(u8) = .empty;
        defer deltas.deinit(testing.allocator);
        for (events) |ev| if (ev.kind() == .text_delta) {
            try testing.expectEqualStrings(id, ev.payload.text_delta.item_id);
            try deltas.appendSlice(testing.allocator, ev.payload.text_delta.delta);
        };
        try testing.expectEqualStrings("hi there", deltas.items);
        try testing.expectEqualStrings("hi there", (try completedItem(events, id)).text);
        const res = result(events);
        try testing.expectEqual(types.TurnStatus.completed, res.status);
        try testing.expectEqualStrings("end_turn", res.stop_reason);
        try testing.expectEqualStrings("hi there", res.text);
        try testing.expect(find(events, .turn_started, "") != null);
    }
}

test "a thought becomes a reasoning item that ends when the message starts" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "think" });
        const thought_id = if (gen == .v1) "thought:1" else "thought:t1";
        const message_id = if (gen == .v1) "agent:2" else "agent:m1";
        const thought = try completedItem(events, thought_id);
        try testing.expectEqual(types.ItemKind.reasoning, thought.kind);
        try testing.expectEqualStrings("hmm", thought.text);
        try testing.expect(find(events, .reasoning_delta, "") != null);
        // The thought ends before the message starts.
        var thought_done = false;
        for (events) |ev| switch (ev.payload) {
            .item_completed => |c| if (std.mem.eql(u8, c.item.id, thought_id)) {
                thought_done = true;
            },
            .item_started => |c| if (std.mem.eql(u8, c.item.id, message_id)) try testing.expect(thought_done),
            else => {},
        };
        try testing.expectEqualStrings("done", (try completedItem(events, message_id)).text);
    }
}

test "a tool call with a diff becomes a completed edit item with changes" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "tool" });
        const started = find(events, .item_started, "c1").?.payload.item_started.item;
        try testing.expectEqual(types.ItemStatus.in_progress, started.status);
        try testing.expectEqualStrings("{\"path\":\"/w/a.txt\"}", started.tool.?.input.?.bytes);
        const item = try completedItem(events, "c1");
        try testing.expectEqual(types.ItemKind.tool_call, item.kind);
        try testing.expectEqual(types.ItemStatus.completed, item.status);
        const tool = item.tool.?;
        try testing.expectEqual(types.ToolKind.edit, tool.kind);
        try testing.expectEqualStrings("Edit a.txt", tool.name);
        try testing.expectEqualStrings("Edit a.txt", tool.display_name);
        try testing.expectEqualStrings("/w/a.txt", tool.path);
        try testing.expectEqualStrings("{\"ok\":true}", tool.output_data.?.bytes);
        try testing.expectEqual(@as(usize, 1), tool.changes.len);
        try testing.expectEqualStrings("/w/a.txt", tool.changes[0].path);
        const want_diff = if (gen == .v1) try agent.providerkit.simpleDiff(f.arena.allocator(), "/w/a.txt", "a\n", "b\n") else "--- a/w/a.txt";
        try testing.expectEqualStrings(want_diff, tool.changes[0].diff);
    }
}

test "a plan updates a plan item in place, which the turn's end completes" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "plan" });
        const plan = find(events, .plan_updated, "").?.payload.plan_updated;
        try testing.expectEqual(@as(usize, 2), plan.steps.len);
        try testing.expectEqualStrings("write", plan.steps[1].text);
        const id = if (gen == .v1) "plan" else "plan:p1";
        try testing.expectEqualStrings(id, plan.item_id);
        const item = try completedItem(events, id);
        try testing.expectEqual(types.ItemKind.plan, item.kind);
        try testing.expectEqualStrings("- [x] read\n- [-] write", item.text);
    }
}

test "usage reports the context, a USD cost, and the turn's tokens" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "usage" });
        const usage = find(events, .usage_updated, "").?.payload.usage_updated.usage;
        try testing.expectEqual(@as(i64, 1200), usage.context_tokens);
        try testing.expectEqual(@as(i64, 200000), usage.context_window);
        try testing.expectEqual(@as(f64, 0.5), usage.cost_usd);
        try testing.expectEqualDeep(types.Usage{ .input_tokens = 10, .output_tokens = 20, .reasoning_tokens = 5, .cache_read_tokens = 3, .cache_write_tokens = 2, .total_tokens = 40 }, result(events).usage);
    }
}

test "mode and config option updates change the session info and keep the v1 mode option" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const before = try session.info(a);
        try testing.expectEqualStrings("fast", before.model);
        try testing.expectEqualStrings("low", before.effort);
        try testing.expectEqualStrings("ask", before.permission_mode);
        const state = try session.state(a);
        try testing.expectEqual(@as(usize, 2), state.capabilities.permission_modes.len);
        try testing.expectEqualStrings("code", state.capabilities.permission_modes[1]);

        const events = try runTurn(&f, session, .{ .text = "mode" });
        try testing.expect(find(events, .session_updated, "") != null);
        const native = for (events) |ev| {
            if (ev.kind() == .native and std.mem.eql(u8, ev.payload.native.name, "acp/config_option_update")) break ev.payload.native;
        } else return error.TestExpectedNative;
        try testing.expect(std.mem.indexOf(u8, native.data.?.bytes, "\"category\":\"mode\"") != null);
        const after = try session.info(a);
        try testing.expectEqualStrings("smart", after.model);
        try testing.expectEqualStrings("code", after.permission_mode);
        // The v1 mode option survived the config option update.
        try session.setPermissionMode("ask", null);
        try testing.expectEqualStrings("ask", (try session.info(a)).permission_mode);
    }
}

test "unknown updates, notifications, and requests become native events, and elicitation/complete a notice" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "ext" });
        var names: std.ArrayList([]const u8) = .empty;
        for (events) |ev| if (ev.kind() == .native) try names.append(f.arena.allocator(), ev.payload.native.name);
        for ([_][]const u8{ "acp/_vendor_thing", "acp/_vendor/ping" }) |want| {
            for (names.items) |n| {
                if (std.mem.eql(u8, n, want)) break;
            } else {
                std.debug.print("missing native event {s}\n", .{want});
                return error.TestExpectedNative;
            }
        }
        try testing.expectEqual(types.TurnStatus.completed, result(events).status);
        const request = find(events, .native_request, "").?.payload.native_request;
        try testing.expectEqualStrings("q1", request.id);
        try testing.expectEqualStrings("_vendor/ask", request.method);
        var completions: usize = 0;
        for (events) |ev| if (ev.kind() == .notice and std.mem.eql(u8, ev.payload.notice.code, types.notice_code.elicitation_complete)) {
            completions += 1;
        };
        try testing.expectEqual(@as(usize, 2), completions);
    }
}

test "a failed turn fails, and -32000 fails with auth_required" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        const failed = result(try runTurn(&f, session, .{ .text = "fail" }));
        try testing.expectEqual(types.TurnStatus.failed, failed.status);
        try testing.expectEqual(@as(i64, -32603), failed.@"error".?.rpc_code);
        try testing.expectEqualStrings("model crashed", failed.@"error".?.message);
        const auth = result(try runTurn(&f, session, .{ .text = "auth" }));
        try testing.expectEqual(types.TurnStatus.failed, auth.status);
        try testing.expectEqualStrings(types.error_code.auth_required, auth.@"error".?.code);
        // The session stays usable.
        try testing.expectEqual(types.TurnStatus.completed, result(try runTurn(&f, session, .{ .text = "say" })).status);
    }
}

test "resume sends cwd and MCP servers, and a v1 load replay stays out of the stream" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider, const session = try startSession(&f, gen, .{ .config = .{ .resume_id = "old1", .cwd = f.dir } });
        defer provider.deinit();
        defer session.deinit();
        const method = if (gen == .v1) "\"method\":\"session/load\"" else "\"method\":\"session/resume\"";
        const line = (try f.linesWith("wire.log", method))[0];
        try testing.expect(std.mem.indexOf(u8, line, "\"sessionId\":\"old1\"") != null);
        try testing.expect(std.mem.indexOf(u8, line, "\"mcpServers\":[]") != null);
        try testing.expect(std.mem.indexOf(u8, line, try std.fmt.allocPrint(a, "\"cwd\":\"{s}\"", .{f.dir})) != null);
        try testing.expectEqualStrings("old1", try session.id(a));

        const started = try session.nextEvent(timeout);
        defer started.destroy();
        try testing.expect(started.event.payload.session_started.resumed);
        const events = try runTurn(&f, session, .{ .text = "say" });
        for (events) |ev| switch (ev.payload) {
            .item_started => |c| try testing.expect(std.mem.indexOf(u8, c.item.text, "old") == null),
            .item_completed => |c| try testing.expect(std.mem.indexOf(u8, c.item.text, "old") == null),
            .text_delta => |d| try testing.expect(std.mem.indexOf(u8, d.delta, "old") == null),
            else => {},
        };
        try testing.expectEqualStrings("hi there", result(events).text);
    }
}

test "an unknown permission mode fails start and deletes the session start created" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .permission_mode = "bypass" } }, &diag));
        try testing.expect(std.mem.indexOf(u8, diag.info.?.message, "bypass") != null);
        const deletes = try f.linesWith("wire.log", "\"method\":\"session/delete\"");
        try testing.expectEqual(@as(usize, 1), deletes.len);
        try testing.expect(std.mem.indexOf(u8, deletes[0], "\"sessionId\":\"s1\"") != null);

        // Without session/delete the session is closed instead.
        try f.touch("no_delete");
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .permission_mode = "bypass" } }, null));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/delete\"")).len);
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/close\"")).len);

        // A resumed session is never deleted or closed.
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .permission_mode = "bypass", .resume_id = "old1" } }, null));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/close\"")).len);
    }
}

test "setters set the config options by category, and start applies them" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider, const session = try startSession(&f, gen, .{ .config = .{ .model = "smart", .permission_mode = "code" } });
        defer provider.deinit();
        defer session.deinit();
        var info = try session.info(a);
        try testing.expectEqualStrings("smart", info.model);
        try testing.expectEqualStrings("code", info.permission_mode);

        try session.setModel("fast", null);
        try session.setEffort("high", null);
        try session.setPermissionMode("ask", null);
        info = try session.info(a);
        try testing.expectEqualStrings("fast", info.model);
        try testing.expectEqualStrings("high", info.effort);
        try testing.expectEqualStrings("ask", info.permission_mode);
        try testing.expect((try f.linesWith("wire.log", "\"configId\":\"model\",")).len == 2);
        try testing.expect((try f.linesWith("wire.log", "\"configId\":\"effort\",")).len == 1);
        const mode_method = if (gen == .v1) "\"method\":\"session/set_mode\"" else "\"configId\":\"mode\",";
        try testing.expectEqual(@as(usize, 2), (try f.linesWith("wire.log", mode_method)).len);

        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, session.setModel("huge", &diag));
        try testing.expect(std.mem.indexOf(u8, diag.info.?.message, "huge") != null);
    }
}

test "agent activity while a host turn starts neither adopts nor ends that turn" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    try f.touch("busy_on_set");
    const provider, const session = try startSession(&f, .v2, .{});
    defer provider.deinit();
    defer session.deinit();
    const events = try runTurn(&f, session, .{ .text = "say", .model = "smart" });
    try testing.expectEqual(@as(usize, 1), test_agent.count(events, .turn_started));
    const res = result(events);
    try testing.expectEqual(types.TurnStatus.completed, res.status);
    try testing.expectEqualStrings("hi there", res.text);
}

test "call sends any request and keeps the options a result reports" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        try testing.expect((try session.state(a)).capabilities.call);
        try testing.expectEqualStrings("{\"echo\":true}", (try session.call("_vendor/echo", .of("{\"x\":1}"), a, null)).?.bytes);
        _ = try f.waitForLine("wire.log", "\"method\":\"_vendor/echo\",\"params\":{\"x\":1}");
        _ = try session.call("session/set_config_option", .of("{\"sessionId\":\"s1\",\"configId\":\"model\",\"value\":\"smart\"}"), a, null);
        try testing.expectEqualStrings("smart", (try session.info(a)).model);
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Protocol, session.call("_vendor/nope", null, a, &diag));
        try testing.expectEqual(@as(i64, -32601), diag.info.?.rpc_code);
    }
}

test "an agent that reports version 2 in the version 1 shape runs version 1 with a warning" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    const provider = try root.create(f.env, f.optionsFor("odd", 2));
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const events = try runTurn(&f, session, .{ .text = "say" });
    const notice = find(events, .notice, "").?.payload.notice;
    try testing.expectEqual(types.NoticeLevel.warning, notice.level);
    try testing.expect(std.mem.indexOf(u8, notice.message, "version 2") != null);
    try testing.expectEqualStrings("hi there", result(events).text);
    // Version 1: chunks without message IDs, and no state updates.
    try testing.expect(find(events, .item_completed, "agent:1") != null);
}

test "by default version 2 is asked for, and a version 1 agent runs version 1" {
    try skipOnWindows();
    // Which version ran shows in the item ID: v2 messages carry the agent's ID.
    for ([_]struct { []const u8, []const u8 }{ .{ "v1", "agent:1" }, .{ "v2", "agent:m1" } }) |case| {
        errdefer std.debug.print("agent {s}\n", .{case[0]});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider = try root.create(f.env, f.optionsFor(case[0], 0));
        defer provider.deinit();
        const session = try provider.start(.{}, null);
        defer session.deinit();
        const events = try runTurn(&f, session, .{ .text = "say" });
        try testing.expectEqualStrings("hi there", result(events).text);
        try testing.expect(find(events, .item_completed, case[1]) != null);
        _ = try f.waitForLine("wire.log", "\"protocolVersion\":2");
    }
}

test "extra session and prompt params are merged, and v2 MCP commands are found on PATH" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var servers: std.json.ArrayHashMap(types.McpServer) = .{};
        try servers.map.put(f.arena.allocator(), "files", .{ .command = "sh", .args = &.{"-c"} });
        const provider, const session = try startSession(&f, gen, .{ .config = .{
            .mcp_servers = servers,
            .provider_options = .of("{\"extra_session_params\":{\"_meta\":{\"k\":1}}}"),
        } });
        defer provider.deinit();
        defer session.deinit();
        _ = try runTurn(&f, session, .{ .text = "say", .provider_options = .of("{\"extra_prompt_params\":{\"_meta\":{\"t\":2}}}") });
        const new = (try f.linesWith("wire.log", "\"method\":\"session/new\""))[0];
        try testing.expect(std.mem.indexOf(u8, new, "\"_meta\":{\"k\":1}") != null);
        const prompt = (try f.linesWith("wire.log", "\"method\":\"session/prompt\""))[0];
        try testing.expect(std.mem.indexOf(u8, prompt, "\"_meta\":{\"t\":2}") != null);
        switch (gen) {
            .v1 => try testing.expect(std.mem.indexOf(u8, new, "\"command\":\"sh\"") != null),
            .v2 => {
                try testing.expect(std.mem.indexOf(u8, new, "\"command\":\"/") != null);
                try testing.expect(std.mem.indexOf(u8, new, "/sh\"") != null);
            },
        }
    }
}

test "command_prefix wraps the agent" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    opts.command_prefix = &.{ f.wrapper_path, "--sandbox" };
    const provider = try root.create(f.env, opts);
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const wrapped = (try f.linesWith("argv.log", "wrapped"))[0];
    try testing.expect(std.mem.startsWith(u8, wrapped, "wrapped --sandbox "));
    try testing.expect(std.mem.endsWith(u8, wrapped, "agent.sh v1"));
}
