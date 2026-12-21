//! Requests from the agent and interrupts, against the fake agent on
//! protocol version 1 and 2: permissions and their option mapping,
//! elicitations, extension requests, `$/cancel_request`, and interrupts
//! that end the turn or time out; and the forms that mark a permission's
//! `host_tool`.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const test_agent = @import("test_agent.zig");
const Fixture = test_agent.Fixture;
const timeout = test_agent.timeout;
const find = test_agent.find;
const model = @import("model.zig");
const decode = @import("decode.zig");
const host_tool = @import("host_tool.zig");

const skipOnWindows = test_agent.skipOnWindows;

const startSession = test_agent.startSession;

/// The events read so far, kept in the fixture's arena.
const Events = struct {
    list: std.ArrayList(types.Event) = .empty,

    /// Reads events until one of a kind in `tags`, and returns it.
    fn untilAny(e: *Events, f: *Fixture, session: *agent.Session, tags: []const std.meta.Tag(types.Event.Payload)) !types.Event {
        const a = f.arena.allocator();
        while (true) {
            const owned = try session.nextEvent(timeout);
            defer owned.destroy();
            const ev = try agent.providerkit.clone(types.Event, a, owned.event);
            try e.list.append(a, ev);
            if (std.mem.indexOfScalar(std.meta.Tag(types.Event.Payload), tags, ev.kind()) != null) return ev;
        }
    }

    fn until(e: *Events, f: *Fixture, session: *agent.Session, tag: std.meta.Tag(types.Event.Payload)) !types.Event {
        return e.untilAny(f, session, &.{tag});
    }
};

/// Sends `text` and returns the first request event of its turn.
fn ask(f: *Fixture, session: *agent.Session, text: []const u8, events: *Events) !types.Event {
    _ = try session.send(.{ .text = text }, null);
    return events.untilAny(f, session, &.{ .permission_request, .elicitation_request, .native_request });
}

fn requestId(ev: types.Event) []const u8 {
    return switch (ev.payload) {
        .permission_request => |r| r.id,
        .elicitation_request => |r| r.id,
        .native_request => |r| r.id,
        else => unreachable,
    };
}

/// The wire line answering agent request `id`, once the agent logged it.
fn answerLine(f: *Fixture, id: []const u8) ![]const u8 {
    return f.waitForLine("wire.log", try std.fmt.allocPrint(f.arena.allocator(), "\"id\":\"{s}\",", .{id}));
}

fn cancels(f: *Fixture) !usize {
    return (try f.linesWith("wire.log", "\"method\":\"session/cancel\"")).len;
}

const contains = test_agent.expectContains;

fn resolved(events: []const types.Event, id: []const u8) ?types.RequestOutcome {
    for (events) |ev| if (ev.kind() == .request_resolved and std.mem.eql(u8, ev.payload.request_resolved.request_id, id))
        return ev.payload.request_resolved.outcome;
    return null;
}

const Ask = struct {
    word: []const u8 = "ask",
    response: types.PermissionResponse,
    /// The result the agent receives.
    sent: []const u8,
    status: types.TurnStatus = .completed,
    cancel_sent: bool = false,
};

const selected_o1 = "\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"o1\"}}";
const selected_o2 = "\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"o2\"}}";
const cancelled_outcome = "\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}";

test "permission decisions pick the agent's options without widening them" {
    try skipOnWindows();
    const cases = [_]Ask{
        .{ .response = .{ .decision = .allow }, .sent = selected_o1 },
        .{ .response = .{ .decision = .allow_session }, .sent = selected_o2 },
        .{ .response = .{ .decision = .allow_always }, .sent = selected_o2 },
        .{ .response = .{ .decision = .deny }, .sent = "\"optionId\":\"o3\"" },
        .{ .response = .{ .decision = .cancel }, .sent = cancelled_outcome, .status = .interrupted, .cancel_sent = true },
        .{ .response = .{ .native = .of("{\"optionId\":\"o4\"}") }, .sent = "\"optionId\":\"o4\"" },
        // Without a one-time allow, "always" is never picked for allow.
        .{ .word = "askallow", .response = .{ .decision = .allow_session }, .sent = selected_o2 },
    };
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        for (cases, 0..) |c, i| {
            errdefer std.debug.print("case {d}\n", .{i});
            var events: Events = .{};
            const req = try ask(&f, session, c.word, &events);
            const permission = req.payload.permission_request;
            if (i == 0) {
                try testing.expectEqual(types.PermissionKind.command, permission.kind);
                try testing.expectEqualStrings("ls -la", permission.command);
                try testing.expectEqualStrings("/w", permission.cwd);
                try testing.expectEqualStrings("c1", permission.tool_call_id);
                try testing.expectEqualStrings("Run ls", permission.title);
                try testing.expectEqualSlices(types.PermissionDecision, &.{ .allow, .allow_session, .allow_always, .deny, .cancel }, permission.decisions);
                try contains(permission.input.?.bytes, "\"options\":[");
            }
            const before = try cancels(&f);
            try session.respond(permission.id, .{ .permission = c.response }, null);
            try contains(try answerLine(&f, permission.id), c.sent);
            const done = try events.until(&f, session, .turn_completed);
            try testing.expectEqual(c.status, done.payload.turn_completed.result.status);
            try testing.expectEqual(c.cancel_sent, try cancels(&f) > before);
            try testing.expectEqual(types.RequestOutcome.answered, resolved(events.list.items, permission.id).?);
        }
    }
}

test "deny without a reject option cancels the v1 turn, and only the request on v2" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const req = try ask(&f, session, "askallow", &events);
        const id = requestId(req);
        try session.respond(id, .{ .permission = .{ .decision = .deny } }, null);
        try contains(try answerLine(&f, id), cancelled_outcome);
        switch (gen) {
            .v1 => {
                const done = try events.until(&f, session, .turn_completed);
                try testing.expectEqual(types.TurnStatus.interrupted, done.payload.turn_completed.result.status);
                try testing.expectEqual(@as(usize, 1), try cancels(&f));
            },
            .v2 => {
                // The turn goes on until it is interrupted.
                for (try f.queuedEvents(session)) |ev| try testing.expect(ev.kind() != .turn_completed);
                try testing.expectEqual(@as(usize, 0), try cancels(&f));
                try session.interrupt("", null);
                const done = try events.until(&f, session, .turn_completed);
                try testing.expectEqual(types.TurnStatus.interrupted, done.payload.turn_completed.result.status);
            },
        }
    }
}

test "a permission for an edit is a file change with the diff" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const permission = (try ask(&f, session, "askedit", &events)).payload.permission_request;
        try testing.expectEqual(types.PermissionKind.file_change, permission.kind);
        try testing.expectEqualStrings("c2", permission.tool_call_id);
        try testing.expectEqualStrings("Edit a.txt", permission.title);
        try testing.expectEqual(@as(usize, 1), permission.changes.len);
        try testing.expectEqualStrings("/w/a.txt", permission.changes[0].path);
        const want_diff = if (gen == .v1) try agent.providerkit.simpleDiff(f.arena.allocator(), "/w/a.txt", "a\n", "b\n") else "--- a/w/a.txt";
        try testing.expectEqualStrings(want_diff, permission.changes[0].diff);
        try testing.expectEqual(@as(usize, 1), permission.paths.len);
        try testing.expectEqualStrings("/w/a.txt", permission.paths[0]);
        try session.respond(permission.id, .{ .permission = .{ .decision = .allow } }, null);
        _ = try events.until(&f, session, .turn_completed);
    }
}

const AllowAlways = struct {
    fn permission(_: ?*anyopaque, _: *const types.PermissionRequest) types.PermissionResponse {
        return .{ .decision = .allow_always };
    }
};

test "a request handler answers permissions" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{ .request_handler = .{ .permission = AllowAlways.permission } });
        defer provider.deinit();
        defer session.deinit();
        _ = try session.send(.{ .text = "ask" }, null);
        const events = try f.turnEvents(session);
        try testing.expectEqual(types.TurnStatus.completed, find(events, .turn_completed, "").?.payload.turn_completed.result.status);
        try testing.expect(find(events, .permission_request, "") == null);
        try contains(try answerLine(&f, "r1"), selected_o2);
    }
}

test "an interrupt answers the pending permission cancelled and cancels the open tool" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const id = requestId(try ask(&f, session, "ask", &events));
        try session.interrupt("", null);
        const done = try events.until(&f, session, .turn_completed);
        try testing.expectEqual(types.TurnStatus.interrupted, done.payload.turn_completed.result.status);
        try testing.expectEqual(types.RequestOutcome.withdrawn, resolved(events.list.items, id).?);
        const tool = find(events.list.items, .item_completed, "c1").?.payload.item_completed.item;
        try testing.expectEqual(types.ItemStatus.cancelled, tool.status);
        try contains(try answerLine(&f, id), cancelled_outcome);
        try testing.expectEqual(@as(usize, 1), (try f.linesWith("wire.log", "\"id\":\"r1\",")).len);
        try testing.expectError(error.RequestDone, session.respond(id, .{ .permission = .{ .decision = .allow } }, null));
        // Nothing runs: interrupting again is not an error.
        try session.interrupt("", null);
        // The session goes on.
        _ = try session.send(.{ .text = "say" }, null);
        const next = try f.turnEvents(session);
        try testing.expectEqual(types.TurnStatus.completed, find(next, .turn_completed, "").?.payload.turn_completed.result.status);
    }
}

test "closing the session answers the pending permission cancelled before session/cancel" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const id = requestId(try ask(&f, session, "ask", &events));
        session.close();
        const wire = try f.log("wire.log");
        const answer = std.mem.indexOf(u8, wire, try std.fmt.allocPrint(f.arena.allocator(), "\"id\":\"{s}\",{s}", .{ id, cancelled_outcome })) orelse return error.TestExpectedAnswer;
        const cancel = std.mem.indexOf(u8, wire, "\"method\":\"session/cancel\"") orelse return error.TestExpectedCancel;
        try testing.expect(answer < cancel);
    }
}

test "an agent that ignores the cancel times the interrupt out and stays usable" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const id = requestId(try ask(&f, session, "stuck", &events));
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Timeout, session.interrupt("", &diag));
        try contains(diag.info.?.message, "session/cancel");
        try contains(try answerLine(&f, id), cancelled_outcome);
        try testing.expectEqual(@as(usize, 1), try cancels(&f));
        try testing.expect(!session.isClosed());
        try testing.expectEqualStrings("{\"echo\":true}", (try session.call("_vendor/echo", null, a, null)).?.bytes);
    }
}

test "the cancel decision interrupts the turn through the interrupt path" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const id = requestId(try ask(&f, session, "ask", &events));
        try session.respond(id, .{ .permission = .{ .decision = .cancel } }, null);
        const done = try events.until(&f, session, .turn_completed);
        const res = done.payload.turn_completed.result;
        try testing.expectEqual(types.TurnStatus.interrupted, res.status);
        try testing.expectEqualStrings("cancelled", res.stop_reason);
        try testing.expectEqual(types.ItemStatus.cancelled, find(events.list.items, .item_completed, "c1").?.payload.item_completed.item.status);
    }
}

test "elicitations are answered with content, declined, or cancelled" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();

        var events: Events = .{};
        const form = (try ask(&f, session, "elicit", &events)).payload.elicitation_request;
        try testing.expectEqual(.form, form.mode);
        try testing.expectEqualStrings("Your name?", form.message);
        try testing.expectEqualStrings("Profile", form.title);
        try contains(form.schema.?.bytes, "\"properties\":{\"name\"");
        try session.respond(form.id, .{ .elicitation = .{ .action = .accept, .content = .of("{\"name\":\"Ann\"}") } }, null);
        try contains(try answerLine(&f, form.id), "\"result\":{\"action\":\"accept\",\"content\":{\"name\":\"Ann\"}}");
        _ = try events.until(&f, session, .turn_completed);

        events = .{};
        const url = (try ask(&f, session, "elicurl", &events)).payload.elicitation_request;
        try testing.expectEqual(.url, url.mode);
        try testing.expectEqualStrings("https://example.com/auth", url.url);
        try testing.expectEqualStrings("e1", url.elicitation_id);
        try session.respond(url.id, .{ .elicitation = .{ .action = .decline } }, null);
        try contains(try answerLine(&f, url.id), "\"result\":{\"action\":\"decline\"}");
        _ = try events.until(&f, session, .turn_completed);

        // An interrupt cancels an open elicitation.
        events = .{};
        const open = (try ask(&f, session, "elicit", &events)).payload.elicitation_request;
        try session.interrupt("", null);
        _ = try events.until(&f, session, .turn_completed);
        try contains(try answerLine(&f, open.id), "\"result\":{\"action\":\"cancel\"}");
    }
}

test "older elicitation names are elicitations answered in the nested shape" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();

        var events: Events = .{};
        const old = (try ask(&f, session, "elicitold", &events)).payload.elicitation_request;
        try testing.expectEqualStrings("Your name?", old.message);
        try session.respond(old.id, .{ .elicitation = .{ .action = .accept, .content = .of("{\"name\":\"Ann\"}") } }, null);
        try contains(try answerLine(&f, old.id), "\"result\":{\"action\":{\"action\":\"accept\",\"content\":{\"name\":\"Ann\"}}}");
        _ = try events.until(&f, session, .turn_completed);

        events = .{};
        const next = (try ask(&f, session, "elicitnext", &events)).payload.elicitation_request;
        try testing.expectEqual(.form, next.mode);
        try session.interrupt("", null);
        _ = try events.until(&f, session, .turn_completed);
        try contains(try answerLine(&f, next.id), "\"result\":{\"action\":{\"action\":\"cancel\"}}");
    }
}

test "an extension request is a native request answered with a result or an error" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        var events: Events = .{};
        const first = (try ask(&f, session, "xping", &events)).payload.native_request;
        try testing.expectEqualStrings("_x/ping", first.method);
        try testing.expectEqualStrings("{\"n\":1}", first.params.?.bytes);
        try session.respond(first.id, .{ .native = .{ .result = .of("{\"pong\":true}") } }, null);
        try contains(try answerLine(&f, first.id), "\"result\":{\"pong\":true}");
        _ = try events.until(&f, session, .turn_completed);

        events = .{};
        const second = (try ask(&f, session, "xping", &events)).payload.native_request;
        try session.respond(second.id, .{ .native = .{ .@"error" = .{ .code = -32001, .message = "nope" } } }, null);
        try contains(try answerLine(&f, second.id), "\"error\":{\"code\":-32001,\"message\":\"nope\"}");
        _ = try events.until(&f, session, .turn_completed);
    }
}

test "$/cancel_request withdraws the pending permission" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const provider, const session = try startSession(&f, gen, .{});
        defer provider.deinit();
        defer session.deinit();
        _ = try session.send(.{ .text = "withdraw" }, null);
        const events = try f.turnEvents(session);
        try testing.expectEqual(types.TurnStatus.completed, find(events, .turn_completed, "").?.payload.turn_completed.result.status);
        const id = find(events, .permission_request, "").?.payload.permission_request.id;
        try testing.expectEqual(types.RequestOutcome.withdrawn, resolved(events, id).?);
        try contains(try answerLine(&f, id), cancelled_outcome);
        try testing.expectError(error.RequestDone, session.respond(id, .{ .permission = .{ .decision = .allow } }, null));
    }
}

test "host_tool is marked only for an exact form of a host tool, an allowed kind, and valid input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools: []const types.ToolDef = &.{
        .{ .name = "echo", .input_schema = .of(
            \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"],"additionalProperties":false}
        ) },
        .{ .name = "lookup" },
        .{ .name = "strict", .input_schema = .of(
            \\{"type":"object","properties":{"q":{"type":"string","pattern":"^x"}}}
        ) },
    };
    const hi = "\"rawInput\":{\"text\":\"hi\"}";
    const Case = struct {
        /// The tool call's members besides `toolCallId`.
        call: []const u8,
        want: []const u8 = "",
        known: host_tool.Known = .{},
    };
    const cases = [_]Case{
        // The forms, each for server "host".
        .{ .call = "\"title\":\"echo\",\"kind\":\"other\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"host: echo\",\"kind\":\"other\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"host-echo\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"host__echo\",\"kind\":\"read\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"mcp__host__echo\",\"kind\":\"search\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"echo (host MCP Server)\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"@host/echo\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"Echo it\",\"name\":\"mcp__host__echo\"," ++ hi, .want = "echo" },
        .{ .call = "\"title\":\"Echo it\",\"name\":\"echo\"," ++ hi, .want = "echo" },
        .{ .call = "\"_meta\":{\"claudeCode\":{\"toolName\":\"mcp__host__echo\"}}," ++ hi, .want = "echo" },
        .{ .call = "\"_meta\":{\"claudeCode\":{\"toolName\":\"echo\"}}," ++ hi, .want = "echo" },
        .{ .call = "\"_meta\":{\"serverId\":\"host\",\"toolName\":\"echo\"}," ++ hi, .want = "echo" },
        .{ .call = "\"_meta\":{\"goose\":{\"toolCall\":{\"extensionName\":\"host\",\"toolName\":\"echo\"}}}," ++ hi, .want = "echo" },
        .{ .call = "\"_meta\":{\"kiro\":{\"serverName\":\"host\"}},\"rawInput\":{\"tool_id\":\"host::lookup\"}", .want = "lookup" },
        // Codex's MCP call is kind execute, its arguments nested.
        .{ .call = "\"title\":\"host: echo\",\"kind\":\"execute\",\"_meta\":{\"is_mcp_tool_call\":true},\"rawInput\":{\"server\":\"host\",\"tool\":\"echo\",\"arguments\":{\"text\":\"hi\"}}", .want = "echo" },
        // The input and kind of the known call complete the request's.
        .{ .call = "\"title\":\"echo\"", .want = "echo", .known = .{ .kind = .other, .input = .of("{\"text\":\"hi\"}") } },
        .{ .call = "\"_meta\":{\"serverId\":\"host\",\"toolName\":\"echo\"}", .want = "echo", .known = .{ .input = .of("{\"text\":\"hi\"}") } },
        .{ .call = hi, .want = "echo", .known = .{ .title = "host: echo" } },
        // A title the request sends replaces the known one.
        .{ .call = "\"title\":\"x\"," ++ hi, .known = .{ .title = "host: echo" } },
        // Kinds of the agent's own actions never.
        .{ .call = "\"title\":\"echo\",\"kind\":\"execute\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"edit\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"delete\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"move\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"think\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"fetch\"," ++ hi },
        .{ .call = "\"title\":\"echo\",\"kind\":\"switch_mode\"," ++ hi },
        // A kind newer than this library.
        .{ .call = "\"title\":\"echo\",\"kind\":\"browse\"," ++ hi },
        .{ .call = "\"title\":\"echo\"," ++ hi, .known = .{ .kind = .think } },
        .{ .call = "\"title\":\"host: echo\",\"kind\":\"edit\",\"_meta\":{\"is_mcp_tool_call\":true},\"rawInput\":{\"server\":\"host\",\"tool\":\"echo\",\"arguments\":{\"text\":\"hi\"}}" },
        .{ .call = "\"title\":\"host: echo\",\"kind\":\"execute\",\"_meta\":{\"is_mcp_tool_call\":\"true\"},\"rawInput\":{\"server\":\"host\",\"tool\":\"echo\",\"arguments\":{\"text\":\"hi\"}}" },
        // Only whole forms.
        .{ .call = "\"title\":\"Run echo now\"," ++ hi },
        .{ .call = "\"title\":\"echoes\"," ++ hi },
        .{ .call = "\"title\":\"host: echo \"," ++ hi },
        .{ .call = "\"title\":\"xhost__echo\"," ++ hi },
        .{ .call = "\"name\":\"mcp__host__echo__x\"," ++ hi },
        // Input that is not an object valid against the schema.
        .{ .call = "\"title\":\"echo\",\"rawInput\":{\"text\":1}" },
        .{ .call = "\"title\":\"echo\",\"rawInput\":{\"text\":\"hi\",\"more\":1}" },
        .{ .call = "\"title\":\"echo\",\"rawInput\":[\"hi\"]" },
        .{ .call = "\"title\":\"echo\"" },
        .{ .call = "\"title\":\"strict\",\"rawInput\":{\"q\":\"x\"}" },
        .{ .call = "\"title\":\"host: echo\",\"kind\":\"execute\",\"_meta\":{\"is_mcp_tool_call\":true},\"rawInput\":{\"server\":\"host\",\"tool\":\"echo\",\"arguments\":{\"text\":2}}" },
        // Tools of another server.
        .{ .call = "\"title\":\"other: echo\"," ++ hi },
        .{ .call = "\"name\":\"mcp__other__echo\"," ++ hi },
        .{ .call = "\"_meta\":{\"serverId\":\"other\",\"toolName\":\"echo\"}," ++ hi },
        .{ .call = "\"_meta\":{\"goose\":{\"toolCall\":{\"extensionName\":\"other\",\"toolName\":\"echo\"}}}," ++ hi },
        .{ .call = "\"_meta\":{\"kiro\":{\"serverName\":\"host\"}},\"rawInput\":{\"tool_id\":\"other::lookup\"}" },
        .{ .call = "\"kind\":\"execute\",\"_meta\":{\"is_mcp_tool_call\":true},\"rawInput\":{\"server\":\"other\",\"tool\":\"echo\",\"arguments\":{\"text\":\"hi\"}}" },
        // Forms naming two different tools.
        .{ .call = "\"title\":\"echo\",\"name\":\"mcp__host__lookup\"," ++ hi },
    };
    for (cases, 0..) |c, i| for (test_agent.generations) |gen| {
        errdefer std.debug.print("case {d}, generation {t}: {s}\n", .{ i, gen, c.call });
        const params = switch (gen) {
            .v1 => try std.fmt.allocPrint(a, "{{\"sessionId\":\"s1\",\"toolCall\":{{\"toolCallId\":\"t1\",{s}}},\"options\":[]}}", .{c.call}),
            .v2 => try std.fmt.allocPrint(a, "{{\"sessionId\":\"s1\",\"title\":\"Allow?\",\"subject\":{{\"type\":\"tool_call\",\"toolCall\":{{\"toolCallId\":\"t1\",{s}}}}},\"options\":[]}}", .{c.call}),
        };
        const g: model.Generation = switch (gen) {
            .v1 => .v1,
            .v2 => .v2,
        };
        const view = agent.json.JsonView.parseBytes(a, params);
        const request = try decode.permission(a, g, view, null);
        const marked = host_tool.find(a, tools, request.subject.tool_call, host_tool.requestMeta(g, view), c.known);
        try testing.expectEqualStrings(c.want, marked);
    };
}
