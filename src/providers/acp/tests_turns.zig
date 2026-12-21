//! Turns the agent starts on version 1, the session/cancel resend, and the
//! idle timeout, against the fake agent.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const test_agent = @import("test_agent.zig");
const acp_options = @import("options.zig");
const Fixture = test_agent.Fixture;
const timeout = test_agent.timeout;
const find = test_agent.find;
const count = test_agent.count;
const skipOnWindows = test_agent.skipOnWindows;

const Tag = std.meta.Tag(types.Event.Payload);

fn start(f: *Fixture, opts: acp_options.Options) !struct { agent.Provider, *agent.Session } {
    const provider = try @import("root.zig").create(f.env, opts);
    errdefer provider.deinit();
    return .{ provider, try provider.start(.{}, null) };
}

/// Reads events until one of kind `tag` (whose text delta is `delta` when
/// set), and returns those read.
fn until(f: *Fixture, session: *agent.Session, tag: Tag, delta: []const u8) ![]const types.Event {
    const a = f.arena.allocator();
    var out: std.ArrayList(types.Event) = .empty;
    while (true) {
        const owned = try session.nextEvent(timeout);
        defer owned.destroy();
        const ev = try agent.providerkit.clone(types.Event, a, owned.event);
        try out.append(a, ev);
        if (ev.kind() != tag) continue;
        if (delta.len == 0 or std.mem.eql(u8, ev.payload.text_delta.delta, delta)) return out.items;
    }
}

fn runTurn(f: *Fixture, session: *agent.Session, text: []const u8) !types.TurnResult {
    _ = try session.send(.{ .text = text }, null);
    return result(try f.turnEvents(session));
}

fn result(events: []const types.Event) types.TurnResult {
    return find(events, .turn_completed, "").?.payload.turn_completed.result;
}

/// `events` hold one turn, the host's "say" turn, and nothing the agent
/// started.
fn expectHostSayTurn(events: []const types.Event) !void {
    try testing.expectEqual(@as(usize, 1), count(events, .turn_started));
    try testing.expectEqualStrings("", find(events, .turn_started, "").?.payload.turn_started.origin);
    try testing.expectEqualStrings("hi there", result(events).text);
}

/// The message the agent wrote outside any turn, `text`, completes before
/// the host's turn starts and belongs to no turn.
fn expectLooseMessageOutside(events: []const types.Event, text: []const u8) !void {
    for (events) |ev| switch (ev.payload) {
        .turn_started => return error.TestUnexpectedResult,
        .item_completed => |c| if (std.mem.eql(u8, c.item.text, text)) {
            try testing.expectEqualStrings("", ev.turn_id);
            for (result(events).items) |item| try testing.expect(!std.mem.eql(u8, item.text, text));
            return;
        },
        else => {},
    };
    return error.TestUnexpectedResult;
}

fn cancels(f: *Fixture) !usize {
    return (try f.linesWith("wire.log", "\"method\":\"session/cancel\"")).len;
}

test "a v1 agent that goes on after its prompt result opens a turn that ends when quiet" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    opts.agent_turn_quiet_ms = 50;
    const provider, const session = try start(&f, opts);
    defer provider.deinit();
    defer session.deinit();
    try testing.expect(session.capabilities.background_turns);
    try testing.expectEqual(types.TurnStatus.completed, (try runTurn(&f, session, "after")).status);
    const events = try f.turnEvents(session);
    const started = find(events, .turn_started, "").?;
    try testing.expectEqualStrings("acp", started.payload.turn_started.origin);
    const res = result(events);
    try testing.expectEqualStrings(started.turn_id, res.turn_id);
    try testing.expectEqual(types.TurnStatus.completed, res.status);
    try testing.expectEqualStrings("late news", res.text);
}

test "session-level updates and a stray tool_call_update open no turn" {
    try skipOnWindows();
    for ([_][]const u8{ "aftermode", "afterstray" }) |word| {
        errdefer std.debug.print("word {s}\n", .{word});
        var f: Fixture = try .init();
        defer f.deinit();
        var opts = f.options(.v1);
        opts.agent_turn_quiet_ms = 50;
        const provider, const session = try start(&f, opts);
        defer provider.deinit();
        defer session.deinit();
        _ = try runTurn(&f, session, word);
        // The updates come before the next turn's on the wire, so a turn
        // they opened would start before it.
        _ = try session.send(.{ .text = "say" }, null);
        try expectHostSayTurn(try f.turnEvents(session));
    }
}

test "a host send ends a turn the agent started at once, and an interrupt ends it interrupted" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    // Longer than the test timeout: only the send or interrupt ends it.
    opts.agent_turn_quiet_ms = 60_000;
    const provider, const session = try start(&f, opts);
    defer provider.deinit();
    defer session.deinit();

    _ = try runTurn(&f, session, "after");
    _ = try until(&f, session, .text_delta, " news");
    _ = try session.send(.{ .text = "say" }, null);
    const ended = result(try f.turnEvents(session));
    try testing.expectEqual(types.TurnStatus.completed, ended.status);
    try testing.expectEqualStrings("late news", ended.text);
    const host = try f.turnEvents(session);
    try testing.expectEqualStrings("", find(host, .turn_started, "").?.payload.turn_started.origin);
    try testing.expectEqualStrings("hi there", result(host).text);

    _ = try runTurn(&f, session, "after");
    _ = try until(&f, session, .text_delta, " news");
    const before = try cancels(&f);
    try session.interrupt("", null);
    const interrupted = result(try f.turnEvents(session));
    try testing.expectEqual(types.TurnStatus.interrupted, interrupted.status);
    _ = try f.waitForLineCount("wire.log", "\"method\":\"session/cancel\"", before + 1);
}

test "output after an interrupt opens no agent turn and resends session/cancel once" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    // Longer than the test timeout: only the host send lifts the mute.
    opts.agent_turn_quiet_ms = 60_000;
    const provider, const session = try start(&f, opts);
    defer provider.deinit();
    defer session.deinit();

    _ = try runTurn(&f, session, "afterdeaf");
    _ = try until(&f, session, .text_delta, "late");
    const before = try cancels(&f);
    try session.interrupt("", null);
    try testing.expectEqual(types.TurnStatus.interrupted, result(try f.turnEvents(session)).status);
    // The agent answers the cancel with "still": no turn opens for it, and
    // the cancel is sent once more.
    _ = try f.waitForLineCount("wire.log", "\"method\":\"session/cancel\"", before + 2);
    _ = try session.send(.{ .text = "say" }, null);
    const events = try f.turnEvents(session);
    try expectHostSayTurn(events);
    try expectLooseMessageOutside(events, "still");
    try testing.expectEqual(types.TurnStatus.completed, result(events).status);
    try testing.expectEqual(before + 2, try cancels(&f));
}

test "disable_agent_turns keeps updates after the prompt result out of any turn" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    opts.disable_agent_turns = true;
    opts.agent_turn_quiet_ms = 50;
    const provider, const session = try start(&f, opts);
    defer provider.deinit();
    defer session.deinit();
    try testing.expect(!session.capabilities.background_turns);
    _ = try runTurn(&f, session, "after");
    // The late chunks still arrive, outside any turn. Waiting for them
    // first: in v1, a chunk read after the next prompt starts belongs to it.
    const late = try until(&f, session, .text_delta, " news");
    try testing.expectEqual(@as(usize, 0), count(late, .turn_started));
    try testing.expectEqualStrings("late", find(late, .text_delta, "").?.payload.text_delta.delta);
    _ = try session.send(.{ .text = "say" }, null);
    const events = try f.turnEvents(session);
    try expectHostSayTurn(events);
    try expectLooseMessageOutside(events, "late news");
    try testing.expectEqual(types.TurnStatus.completed, result(events).status);
}

test "an agent that drops the first session/cancel ends after the resend" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try start(&f, f.options(gen));
        defer provider.deinit();
        defer session.deinit();
        _ = try session.send(.{ .text = "deaf" }, null);
        _ = try until(&f, session, .turn_started, "");
        try session.interrupt("", null);
        const res = result(try f.turnEvents(session));
        try testing.expectEqual(types.TurnStatus.interrupted, res.status);
        try testing.expectEqualStrings("cancelled", res.stop_reason);
        try testing.expectEqual(@as(usize, 2), try cancels(&f));
    }
}

test "turn_idle_timeout_ms interrupts a silent agent, and pauses while a permission is open" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var opts = f.options(gen);
        opts.turn_idle_timeout_ms = 50;
        const provider, const session = try start(&f, opts);
        defer provider.deinit();
        defer session.deinit();

        const silent = try runTurn(&f, session, "silent");
        try testing.expectEqual(types.TurnStatus.interrupted, silent.status);
        try testing.expectEqualStrings("cancelled", silent.stop_reason);
        try testing.expectEqual(@as(usize, 1), try cancels(&f));

        _ = try session.send(.{ .text = "ask" }, null);
        const asked = try until(&f, session, .permission_request, "");
        // Several idle periods pass with the permission open.
        try std.testing.io.sleep(.fromMilliseconds(300), .awake);
        try testing.expectEqual(@as(usize, 1), try cancels(&f));
        const id = find(asked, .permission_request, "").?.payload.permission_request.id;
        try session.respond(id, .{ .permission = .{ .decision = .allow } }, null);
        try testing.expectEqual(types.TurnStatus.completed, result(try f.turnEvents(session)).status);
    }
}

test "turn_idle_timeout_ms fails the turn with turn_idle_timeout when the agent ignores the cancel" {
    try skipOnWindows();
    // One generation: the wait for the cancel takes interrupt_ack_timeout_ms.
    var f: Fixture = try .init();
    defer f.deinit();
    var opts = f.options(.v1);
    opts.turn_idle_timeout_ms = 50;
    const provider, const session = try start(&f, opts);
    defer provider.deinit();
    defer session.deinit();
    const res = try runTurn(&f, session, "mute");
    try testing.expectEqual(types.TurnStatus.failed, res.status);
    const err = res.@"error".?;
    try testing.expectEqual(types.ErrorKind.timeout, err.kind);
    try testing.expectEqualStrings(types.error_code.turn_idle_timeout, err.code);
    try testing.expectEqual(@as(usize, 1), try cancels(&f));
    // The agent keeps running.
    try testing.expect(!session.isClosed());
    try testing.expectEqualStrings("{\"echo\":true}", (try session.call("_vendor/echo", null, f.arena.allocator(), null)).?.bytes);
}
