//! Behavior tests of session and provider features against the scripted
//! app-server of app_server_test.zig: background terminals as tasks,
//! continuations, rewind of legacy threads, goals, sign-in and the provider
//! event stream, provider rate limits, and archived and searched session
//! lists.
const std = @import("std");
const agent = @import("agent");
const root = @import("root.zig");
const app_server_test = @import("app_server_test.zig");
const types = agent.types;
const Fixture = app_server_test.Fixture;
const waitFor = app_server_test.waitFor;
const timeout = app_server_test.timeout;

fn skipOnWindows() !void {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
}

/// Reads provider events until one of kind `tag`, which the caller destroys.
fn waitForProviderEvent(provider: agent.Provider, tag: std.meta.Tag(types.Event.Payload)) !*agent.providerkit.runtime.OwnedEvent {
    while (true) {
        const owned = try provider.nextEvent(timeout);
        if (owned.event.kind() == tag) return owned;
        owned.destroy();
    }
}

test "a background terminal that outlives its turn is a task until stopTask terminates it" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    _ = try session.run(.{ .text = "bgterm" }, a, timeout, null);
    {
        const owned = try waitFor(session, .task_updated);
        defer owned.destroy();
        const task = owned.event.payload.task_updated.task;
        try std.testing.expectEqualStrings("pty-5", task.id);
        try std.testing.expectEqual(types.TaskKind.shell, task.kind);
        try std.testing.expectEqualStrings(types.task_native_kind.background_terminal, task.native_kind);
        try std.testing.expectEqual(types.TaskStatus.running, task.status);
        try std.testing.expectEqualStrings("c5", task.tool_call_id);
        try std.testing.expectEqualStrings("npm run dev", task.description);
    }
    try std.testing.expect((try session.state(a)).background_work);
    try session.stopTask("pty-5", null);
    {
        const owned = try waitFor(session, .task_updated);
        defer owned.destroy();
        const task = owned.event.payload.task_updated.task;
        try std.testing.expectEqualStrings("pty-5", task.id);
        try std.testing.expectEqual(types.TaskStatus.stopped, task.status);
    }
    try std.testing.expect(!(try session.state(a)).background_work);
    const terminate = try fixture.linesWith("wire.log", "\"thread/backgroundTerminals/terminate\"");
    try std.testing.expectEqual(@as(usize, 1), terminate.len);
    try std.testing.expect(std.mem.indexOf(u8, terminate[0], "\"threadId\":\"th1\",\"processId\":\"pty-5\"") != null);
}

test "background terminals are listed to the last page" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    _ = try session.run(.{ .text = "bgpages" }, a, timeout, null);
    while (true) {
        const owned = try waitFor(session, .task_updated);
        defer owned.destroy();
        const task = owned.event.payload.task_updated.task;
        try std.testing.expectEqual(types.TaskStatus.running, task.status);
        if (std.mem.eql(u8, task.id, "pty-p24")) break;
    }
    try std.testing.expectEqual(@as(usize, 25), (try session.state(a)).tasks.len);
}

test "rewinding a legacy thread stops its subagents, then forks before the turn under a new session ID" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().rewind_changes_session_id);
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const turn = try session.send(.{ .text = "spawn" }, null);
    _ = try turn.wait(a, timeout, null);
    try std.testing.expectEqual(@as(usize, 1), (try session.state(a)).tasks.len);

    const result = try session.rewind(turn.id.slice(), .{}, a, null);
    try std.testing.expect(result.forked);
    try std.testing.expectEqualStrings("th2", result.session_id);
    // The subagent's interrupted turn ended before the rewind returned.
    try std.testing.expectEqual(@as(usize, 0), (try session.state(a)).tasks.len);
    try std.testing.expectEqualStrings("th2", (try session.state(a)).info.id);
    const owned = try waitFor(session, .session_id_changed);
    defer owned.destroy();
    const changed = owned.event.payload.session_id_changed;
    try std.testing.expectEqualStrings("th1", changed.previous_id);
    try std.testing.expectEqualStrings("th2", changed.id);
    try std.testing.expectEqual(types.SessionIdChangedReason.rewind, changed.reason);

    const interrupts = try fixture.linesWith("wire.log", "\"turn/interrupt\"");
    try std.testing.expectEqual(@as(usize, 1), interrupts.len);
    try std.testing.expect(std.mem.indexOf(u8, interrupts[0], "\"threadId\":\"ch1\",\"turnId\":\"ct1\"") != null);
    const forks = try fixture.linesWith("wire.log", "\"thread/fork\"");
    try std.testing.expectEqual(@as(usize, 1), forks.len);
    try std.testing.expect(std.mem.indexOf(u8, forks[0], "\"threadId\":\"th1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, forks[0], "\"beforeTurnId\":\"tu1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, forks[0], "lastTurnId") == null);
    try std.testing.expectEqual(@as(usize, 0), (try fixture.linesWith("wire.log", "\"thread/revert\"")).len);
}

test "setGoal sets and clears the thread goal from Codex 0.128" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().set_goal);
    {
        const session = try provider.start(.{}, null);
        defer session.deinit();
        try session.setGoal(.{ .objective = "ship v1", .status = "active", .token_budget = 1000 }, null);
        try session.setGoal(null, null);
    }
    const sets = try fixture.linesWith("wire.log", "\"thread/goal/set\"");
    try std.testing.expectEqual(@as(usize, 1), sets.len);
    try std.testing.expect(std.mem.indexOf(u8, sets[0], "\"params\":{\"threadId\":\"th1\",\"objective\":\"ship v1\",\"status\":\"active\",\"tokenBudget\":1000,\"origin\":\"user\"}") != null);
    const clears = try fixture.linesWith("wire.log", "\"thread/goal/clear\"");
    try std.testing.expectEqual(@as(usize, 1), clears.len);
    try std.testing.expect(std.mem.indexOf(u8, clears[0], "\"params\":{\"threadId\":\"th1\",\"origin\":\"user\"}") != null);

    try fixture.setVersion("0.127.0");
    const old = try provider.start(.{}, null);
    defer old.deinit();
    try std.testing.expectError(error.Unsupported, old.setGoal(.{ .objective = "x" }, null));
}

test "a ChatGPT sign-in keeps its app-server until it completes on the provider stream; a device-code sign-in can be cancelled" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().login);

    const browser = try provider.login(a, .{}, null);
    try std.testing.expectEqualStrings("lg1", browser.login_id);
    try std.testing.expectEqualStrings("https://auth.invalid/login", browser.url);
    try std.testing.expect(!browser.needs_code);
    {
        const owned = try waitForProviderEvent(provider, .auth_updated);
        defer owned.destroy();
        const update = owned.event.payload.auth_updated;
        try std.testing.expectEqualStrings("lg1", update.login_id);
        try std.testing.expect(update.ok);
        try std.testing.expectEqualStrings("", owned.event.session_id);
    }

    const device = try provider.login(a, .{ .method = "chatgptDeviceCode" }, null);
    try std.testing.expectEqualStrings("lg2", device.login_id);
    try std.testing.expectEqualStrings("https://auth.invalid/device", device.url);
    try std.testing.expectEqualStrings("ABCD", device.user_code);
    try provider.cancelLogin("lg2", null);
    {
        const owned = try waitForProviderEvent(provider, .auth_updated);
        defer owned.destroy();
        const update = owned.event.payload.auth_updated;
        try std.testing.expectEqualStrings("lg2", update.login_id);
        try std.testing.expect(!update.ok);
        try std.testing.expectEqualStrings("cancelled", update.@"error");
    }
    try std.testing.expectError(error.Unsupported, provider.finishLogin("lg2", "1234", null));
    const starts = try fixture.linesWith("wire.log", "\"account/login/start\"");
    try std.testing.expect(std.mem.indexOf(u8, starts[0], "\"params\":{\"type\":\"chatgpt\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, starts[1], "\"params\":{\"type\":\"chatgptDeviceCode\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try fixture.linesWith("wire.log", "\"account/login/cancel\""))[0], "\"loginId\":\"lg2\"") != null);
}

test "a sign-in that completes while a shared app-server stops does not touch freed sign-in state" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path, .shared_server = true });
    const device = try provider.login(a, .{ .method = "chatgptDeviceCode" }, null);
    try std.testing.expectEqualStrings("lg2", device.login_id);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "login_on_exit", .data = "" });
    provider.deinit();
}

test "provider rate limits and the shared app-server's account notifications on the provider stream" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path, .shared_server = true });
    defer provider.deinit();
    const limits = try provider.rateLimits(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 1), limits.len);
    try std.testing.expectEqualStrings("primary", limits[0].name);
    try std.testing.expectEqual(@as(f64, 40), limits[0].used_percent);
    try std.testing.expectEqual(@as(i64, 300 * 60_000), limits[0].window_ms);
    {
        const owned = try waitForProviderEvent(provider, .rate_limit_updated);
        defer owned.destroy();
        try std.testing.expectEqual(@as(f64, 41), owned.event.payload.rate_limit_updated.limits[0].used_percent);
    }
    {
        const owned = try waitForProviderEvent(provider, .native);
        defer owned.destroy();
        try std.testing.expectEqualStrings("codex/mcpServer/oauthLogin/completed", owned.event.payload.native.name);
        try std.testing.expectEqualStrings("{\"name\":\"docs\",\"success\":true}", owned.event.payload.native.data.?.bytes);
    }
    try provider.logout(null);
    {
        const owned = try waitForProviderEvent(provider, .auth_updated);
        defer owned.destroy();
        const update = owned.event.payload.auth_updated;
        try std.testing.expect(update.ok);
        try std.testing.expect(!update.auth.?.authenticated);
    }
    try std.testing.expectEqual(@as(usize, 1), (try fixture.linesWith("wire.log", "\"account/logout\"")).len);
}

test "archive and unarchive a stored thread; list archived ones and search titles and prompts" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().archive_session);
    try provider.archiveSession("l1", .{}, null);
    try provider.unarchiveSession("l1", .{}, null);
    try std.testing.expectEqualStrings("{\"id\":2,\"method\":\"thread/archive\",\"params\":{\"threadId\":\"l1\"}}", (try fixture.linesWith("wire.log", "\"thread/archive\""))[0]);
    try std.testing.expect(std.mem.indexOf(u8, (try fixture.linesWith("wire.log", "\"thread/unarchive\""))[0], "\"params\":{\"threadId\":\"l1\"}") != null);

    const archived = try provider.listSessions(a, .{ .archived = true }, null);
    try std.testing.expectEqual(@as(usize, 3), archived.len);
    for (archived) |summary| try std.testing.expect(summary.archived);
    const lists = try fixture.linesWith("wire.log", "\"thread/list\"");
    try std.testing.expect(std.mem.indexOf(u8, lists[0], "\"archived\":true") != null);

    const found = try provider.listSessions(a, .{ .query = "parser", .offset = 1, .limit = 1 }, null);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("l3", found[0].id);
    try std.testing.expect(!found[0].archived);
    try std.testing.expectEqual(@as(usize, 2), (try provider.listSessions(a, .{ .query = "PARSER" }, null)).len);
}

test "a thread without turns has no subagents" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try provider.listSubagents(a, "empty1", .{}, null)).len);
}

test "a continuation starts a turn without input, and one interrupted early is not a dropped prompt" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().continue_turn);
    const session = try provider.start(.{}, null);
    defer session.deinit();
    try std.testing.expectError(error.InvalidParams, session.send(.{ .continuation = true, .text = "go on" }, null));
    try std.testing.expectError(error.InvalidParams, session.send(.{ .continuation = true, .delivery = .steer }, null));

    const turn = try session.send(.{ .continuation = true }, null);
    (try waitFor(session, .turn_started)).destroy();
    try turn.interrupt(null);
    const result = try turn.wait(a, timeout, null);
    try std.testing.expectEqual(types.TurnStatus.interrupted, result.status);
    try std.testing.expectEqualStrings(types.error_code.interrupted, result.@"error".?.code);
    const starts = try fixture.linesWith("wire.log", "\"turn/start\"");
    try std.testing.expectEqual(@as(usize, 1), starts.len);
    try std.testing.expect(std.mem.indexOf(u8, starts[0], "\"input\":[]") != null);
}

test "a subagent turn that starts after the interrupt is interrupted once" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    _ = try session.send(.{ .text = "late" }, null);
    (try waitFor(session, .turn_started)).destroy();
    try std.testing.expectError(error.Timeout, session.interrupt("", null));
    _ = try fixture.waitForLine("wire.log", "\"threadId\":\"ch1\"");
    // Room for a second, duplicate interrupt to show up.
    std.testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const interrupts = try fixture.linesWith("wire.log", "\"turn/interrupt\"");
    try std.testing.expectEqual(@as(usize, 2), interrupts.len);
}

test "a refused interrupt followed at once by the turn's completion leaves the turn completed" {
    try skipOnWindows();
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const turn = try session.send(.{ .text = "refuse" }, null);
    (try waitFor(session, .turn_started)).destroy();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Protocol, turn.interrupt(&diag));
    try std.testing.expectEqualStrings("refused", diag.info.?.message);
    const result = try turn.wait(a, timeout, null);
    try std.testing.expectEqual(types.TurnStatus.completed, result.status);
    try std.testing.expect(result.@"error" == null);
}
