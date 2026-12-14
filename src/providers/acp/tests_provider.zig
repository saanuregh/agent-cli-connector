//! Provider calls against the fake agent, on protocol version 1 and 2:
//! check, models, stored sessions, history, `call`, and sign-in.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const root = @import("root.zig");
const test_agent = @import("test_agent.zig");
const Fixture = test_agent.Fixture;
const timeout = test_agent.timeout;

const skipOnWindows = test_agent.skipOnWindows;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "check reports the agent's version, and a missing executable in error" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();
        const status = try provider.check(a, null);
        try testing.expect(status.installed);
        try testing.expectEqual(null, status.@"error");
        try testing.expectEqualStrings(if (gen == .v1) "1.0" else "2.0", status.version);
        try testing.expectEqualStrings(f.path, status.executable);
        try testing.expectEqual(null, status.auth);

        try f.touch("auth");
        const signed = try provider.check(a, null);
        try testing.expect(signed.auth.?.authenticated);
        for ([_]struct { []const u8, bool }{ .{ "not_required", true }, .{ "unauthenticated", false }, .{ "unknown", false } }) |case| {
            try f.write("auth_state", case[0]);
            try testing.expectEqual(case[1], (try provider.check(a, null)).auth.?.authenticated);
        }
    }
    var f: Fixture = try .init();
    defer f.deinit();
    const provider = try root.create(f.env, .{ .command = &.{"acp-agent-that-does-not-exist"} });
    defer provider.deinit();
    const status = try provider.check(f.arena.allocator(), null);
    try testing.expect(!status.installed);
    try testing.expectEqualStrings(types.error_code.executable_not_found, status.@"error".?.code);
}

test "a request the agent sends before initialize is answered by the short-lived agent's refusal" {
    try skipOnWindows();
    // Smoke test of the start order: storing the pointer before the reader
    // starts is what makes this safe, but the child takes far longer to
    // write than the old code took to store it, so it rarely failed before.
    var f: Fixture = try .init();
    defer f.deinit();
    try f.touch("early_request");
    const provider = try root.create(f.env, f.options(.v1));
    defer provider.deinit();
    try testing.expect((try provider.check(f.arena.allocator(), null)).installed);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"early\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        try f.waitForLine("wire.log", "\"id\":\"early\""),
    );
}

test "listModels reads session/options, or a throwaway session it deletes" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();

        // With session/delete, the session is made in the given directory
        // and deleted.
        const models = try provider.listModels(a, .{ .cwd = f.dir }, null);
        try testing.expectEqual(@as(usize, 2), models.len);
        try testing.expectEqualStrings("fast", models[0].id);
        try testing.expectEqualStrings("Fast", models[0].display_name);
        try testing.expect(models[0].is_default);
        try testing.expect(!models[1].is_default);
        const new = try f.linesWith("wire.log", "\"method\":\"session/new\"");
        try testing.expectEqual(@as(usize, 1), new.len);
        try testing.expect(contains(new[0], try std.fmt.allocPrint(a, "\"cwd\":\"{s}\"", .{f.dir})));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/delete\"")).len);

        // Without it, a temporary directory, and the session is closed.
        try f.touch("no_delete");
        try testing.expectEqual(@as(usize, 2), (try provider.listModels(a, .{ .cwd = f.dir }, null)).len);
        const second = (try f.linesWith("wire.log", "\"method\":\"session/new\""))[1];
        try testing.expect(!contains(second, try std.fmt.allocPrint(a, "\"cwd\":\"{s}\"", .{f.dir})));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/delete\"")).len);
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/close\"")).len);

        // session/options makes no session.
        try f.touch("options");
        try testing.expectEqual(@as(usize, 2), (try provider.listModels(a, .{}, null)).len);
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/options\"")).len);
        try testing.expectEqual(@as(usize, 2), (try f.linesWith("wire.log", "\"method\":\"session/new\"")).len);
    }
}

test "listSessions pages, filters, and stops at a repeated cursor" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();

        const all = try provider.listSessions(a, .{}, null);
        try testing.expectEqual(@as(usize, 3), all.len);
        try testing.expectEqualStrings("h1", all[0].id);
        try testing.expectEqualStrings("acp", all[0].harness);
        try testing.expectEqualStrings("Fix the parser", all[0].title);
        try testing.expectEqualStrings(f.dir, all[0].cwd);
        try testing.expect(all[0].updated_at_ms > 0);
        try testing.expectEqualStrings("h3", all[2].id);

        // The first page covers offset and limit, so no second request.
        const before = (try f.linesWith("wire.log", "\"method\":\"session/list\"")).len;
        const page = try provider.listSessions(a, .{ .offset = 1, .limit = 1 }, null);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqualStrings("h2", page[0].id);
        try testing.expectEqual(before + 1, (try f.linesWith("wire.log", "\"method\":\"session/list\"")).len);

        const parser = try provider.listSessions(a, .{ .query = "PARSER" }, null);
        try testing.expectEqual(@as(usize, 2), parser.len);
        try testing.expectEqualStrings("h3", parser[1].id);

        try f.touch("loop_cursor");
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Protocol, provider.listSessions(a, .{}, &diag));
        try testing.expect(contains(diag.info.?.message, "repeated the page cursor p2"));
    }
}

/// `item` without what differs between a live turn and a replay: the turn
/// ID, the times, and the raw update.
fn normalized(item: types.Item) types.Item {
    var out = item;
    out.turn_id = "";
    out.started_at_ms = 0;
    out.completed_at_ms = 0;
    out.raw = null;
    return out;
}

fn itemOf(items: []const types.Item, kind: types.ItemKind) !types.Item {
    for (items) |item| if (item.kind == kind) return normalized(item);
    return error.TestExpectedItem;
}

test "readHistory replays a session into the items a live turn makes" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();

        const session = try provider.start(.{}, null);
        const said = try session.run(.{ .text = "say" }, a, timeout, null);
        const tool = try session.run(.{ .text = "tool" }, a, timeout, null);
        session.deinit();

        var diag: agent.Diagnostics = .{};
        const items = provider.readHistory(a, "h1", .{}, &diag) catch |e| {
            std.debug.print("{s}\n", .{diag.info.?.message});
            return e;
        };
        try testing.expectEqual(@as(usize, 3), items.len);
        try testing.expectEqual(types.ItemKind.user_message, items[0].kind);
        try testing.expectEqualStrings("old question", items[0].text);
        for (items) |item| try testing.expectEqual(types.ItemStatus.completed, item.status);

        var live_message = try itemOf(said.items, .assistant_message);
        var replayed_message = try itemOf(items, .assistant_message);
        // Version 1 numbers messages without IDs, and the replay has one
        // more before it.
        if (gen == .v1) {
            live_message.id = "";
            replayed_message.id = "";
        }
        try testing.expectEqualDeep(live_message, replayed_message);
        try testing.expectEqualDeep(try itemOf(tool.items, .tool_call), try itemOf(items, .tool_call));

        // The session's directory came from session/list.
        const method = if (gen == .v1) "\"method\":\"session/load\"" else "\"method\":\"session/resume\"";
        const load = (try f.linesWith("wire.log", method))[0];
        try testing.expect(contains(load, try std.fmt.allocPrint(a, "\"cwd\":\"{s}\"", .{f.dir})));
        if (gen == .v2) try testing.expect(contains(load, "\"replayFrom\":{\"type\":\"start\"}"));

        const last = try provider.readHistory(a, "h1", .{ .cwd = f.dir, .limit = 1 }, null);
        try testing.expectEqual(@as(usize, 1), last.len);
        try testing.expectEqual(types.ItemKind.tool_call, last[0].kind);
        const before = try provider.readHistory(a, "h1", .{ .cwd = f.dir, .limit = 1, .offset = 1 }, null);
        try testing.expectEqual(types.ItemKind.assistant_message, before[0].kind);
    }
}

test "deleteSession sends session/delete, and is unsupported without it" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();
        try provider.deleteSession("h1", .{}, null);
        const deletes = try f.linesWith("wire.log", "\"method\":\"session/delete\"");
        try testing.expectEqual(@as(usize, 1), deletes.len);
        try testing.expect(contains(deletes[0], "\"sessionId\":\"h1\""));

        try f.touch("no_delete");
        try testing.expectError(error.Unsupported, provider.deleteSession("h1", .{}, null));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"session/delete\"")).len);
    }
}

test "call sends the request, and initialize returns the handshake already made" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();
        const caps = provider.capabilities();
        for ([_]bool{ caps.check, caps.list_models, caps.list_sessions, caps.read_history, caps.delete_session, caps.login, caps.provider_call }) |flag|
            try testing.expect(flag);

        const handshake = (try provider.call(a, "initialize", null, .{}, null)).?;
        try testing.expect(contains(handshake.bytes, "\"name\":\"fake\""));
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"method\":\"initialize\"")).len);

        const echo = (try provider.call(a, "_vendor/echo", .of("{}"), .{}, null)).?;
        try testing.expectEqualStrings("{\"echo\":true}", echo.bytes);
    }
}

test "login reports auth_updated, refuses terminal methods, and logout signs out" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        try f.touch("auth");
        const provider = try root.create(f.env, f.options(gen));
        defer provider.deinit();

        const started = try provider.login(a, .{}, null);
        try testing.expectEqualStrings("", started.url);
        const ev = try provider.nextEvent(timeout);
        defer ev.destroy();
        const updated = ev.event.payload.auth_updated;
        try testing.expectEqualStrings(started.login_id, updated.login_id);
        try testing.expect(updated.ok);
        try testing.expectEqualStrings("oauth", updated.auth.?.method);
        const method = if (gen == .v1) "\"method\":\"authenticate\"" else "\"method\":\"auth/login\"";
        const sent = try f.waitForLine("wire.log", method);
        try testing.expect(contains(sent, "\"methodId\":\"oauth\""));

        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, provider.login(a, .{ .method = "term" }, &diag));
        try testing.expect(contains(diag.info.?.message, "terminal"));

        try provider.logout(null);
        const out = try provider.nextEvent(timeout);
        defer out.destroy();
        try testing.expect(!out.event.payload.auth_updated.auth.?.authenticated);
        _ = try f.waitForLine("wire.log", if (gen == .v1) "\"method\":\"logout\"" else "\"method\":\"auth/logout\"");

        // A sign-in the agent has not answered yet can be cancelled: one
        // auth_updated reports it, and the stopped agent adds none.
        try f.touch("login_hold");
        const held = try provider.login(a, .{}, null);
        _ = try f.waitForLineCount("wire.log", method, 2);
        try provider.cancelLogin(held.login_id, null);
        const cancelled = try provider.nextEvent(timeout);
        defer cancelled.destroy();
        try testing.expectEqualStrings(held.login_id, cancelled.event.payload.auth_updated.login_id);
        try testing.expectEqualStrings("cancelled", cancelled.event.payload.auth_updated.@"error");
        try testing.expectError(error.NotFound, provider.cancelLogin(held.login_id, null));
        const quiet: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } };
        try testing.expectError(error.Timeout, provider.nextEvent(quiet));

        // Running out of memory for the returned ID starts no sign-in.
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, provider.login(failing.allocator(), .{}, null));
        const short: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } };
        try testing.expectError(error.Timeout, provider.nextEvent(short));
    }
}
