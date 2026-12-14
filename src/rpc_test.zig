//! Tests of the JSON-RPC server with the fake provider.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("root.zig");
const errors = agent.providerkit.errors;
const json = agent.json;
const rpc = @import("rpc.zig");
const Server = rpc.Server;

test "rpc: initialize, start, send, wait, events, tool call" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const s = try Server.create(env);
    defer s.destroy();

    const next = struct {
        fn next(srv: *Server, a: Allocator, method_or_id: []const u8) !json.JsonView {
            while (true) {
                const m = (try srv.recv(.none)).?;
                const msg = json.JsonView.parseBytes(a, try a.dupe(u8, m));
                srv.env.gpa.free(m);
                if (std.mem.eql(u8, msg.str("method"), method_or_id)) return msg;
                if (msg.get("id").v) |idv| if (idv == .integer and std.fmt.parseInt(i64, method_or_id, 10) catch -1 == idv.integer and msg.str("method").len == 0) return msg;
            }
        }
    }.next;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    s.receive(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"providers":{"fake":null}}}
    );
    const init_res = try next(s, a, "1");
    try std.testing.expectEqualStrings("fake", init_res.get("result").get("providers").index(0).str("name"));

    s.receive(
        \\{"jsonrpc":"2.0","id":2,"method":"session/start","params":{"provider":"fake","config":{"tools":[{"name":"lookup"}]}}}
    );
    const handle = (try next(s, a, "2")).get("result").str("session");
    try std.testing.expectEqualStrings("s1", handle);

    s.receive(
        \\{"jsonrpc":"2.0","id":3,"method":"session/send","params":{"session":"s1","input":{"text":"tool:lookup"}}}
    );
    // The send result and the tool call arrive in either order.
    var turn_id: []const u8 = "";
    var answered = false;
    while (turn_id.len == 0 or !answered) {
        const m = (try s.recv(.none)).?;
        const msg = json.JsonView.parseBytes(a, try a.dupe(u8, m));
        gpa.free(m);
        if (std.mem.eql(u8, msg.str("method"), "tool/call")) {
            try std.testing.expectEqualStrings("lookup", msg.get("params").get("call").str("name"));
            s.receive(try std.fmt.allocPrint(a,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"content":[{{"text":"ticket 42"}}]}}}}
            , .{msg.int("id")}));
            answered = true;
        } else if (msg.int("id") == 3) turn_id = msg.get("result").str("turn_id");
    }

    const wait = try std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","id":4,"method":"session/wait","params":{{"session":"s1","turn_id":"{s}"}}}}
    , .{turn_id});
    s.receive(wait);
    const res = try next(s, a, "4");
    try std.testing.expectEqualStrings("ticket 42", res.get("result").str("text"));

    s.receive(
        \\{"jsonrpc":"2.0","id":5,"method":"session/close","params":{"session":"s1"}}
    );
    _ = try next(s, a, "session/closed");
}

test "rpc: interrupting cancels a host tool call the client has not answered" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const s = try Server.create(env);
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    s.receive(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"providers":{"fake":null}}}
    );
    s.receive(
        \\{"jsonrpc":"2.0","id":2,"method":"session/start","params":{"provider":"fake"}}
    );
    // The handle exists once session/start has answered.
    while (true) {
        const m = (try s.recv(.none)).?;
        defer gpa.free(m);
        if (std.mem.indexOf(u8, m, "\"id\":2,") != null) break;
    }
    s.receive(
        \\{"jsonrpc":"2.0","id":3,"method":"session/send","params":{"session":"s1","input":{"text":"tool:slow"}}}
    );
    var seen_cancel = false;
    var completed = false;
    while (!(seen_cancel and completed)) {
        const m = (try s.recv(.none)).?;
        const msg = json.JsonView.parseBytes(a, try a.dupe(u8, m));
        gpa.free(m);
        const method = msg.str("method");
        // The client never answers the tool call; it interrupts instead.
        if (std.mem.eql(u8, method, "tool/call")) s.receive(
            \\{"jsonrpc":"2.0","id":4,"method":"session/interrupt","params":{"session":"s1"}}
        );
        if (std.mem.eql(u8, method, "tool/cancel")) seen_cancel = true;
        if (std.mem.eql(u8, method, "session/event") and std.mem.eql(u8, msg.get("params").get("event").str("type"), "turn_completed")) completed = true;
    }
}

test "rpc: the client chooses session handles and turn IDs" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const s = try Server.create(env);
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const reply = struct {
        fn reply(srv: *Server, al: Allocator, id: i64) !json.JsonView {
            while (true) {
                const m = (try srv.recv(.none)).?;
                const msg = json.JsonView.parseBytes(al, try al.dupe(u8, m));
                srv.env.gpa.free(m);
                if (msg.str("method").len == 0 and msg.int("id") == id) return msg;
            }
        }
    }.reply;

    s.receive(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"providers":{"fake":null}}}
    );
    _ = try reply(s, a, 1);
    s.receive(
        \\{"jsonrpc":"2.0","id":2,"method":"session/start","params":{"provider":"fake","session":"mine"}}
    );
    try std.testing.expectEqualStrings("mine", (try reply(s, a, 2)).get("result").str("session"));
    s.receive(
        \\{"jsonrpc":"2.0","id":3,"method":"session/start","params":{"provider":"fake","session":"mine"}}
    );
    try std.testing.expectEqualStrings("invalid_params", (try reply(s, a, 3)).get("error").get("data").str("kind"));

    s.receive(
        \\{"jsonrpc":"2.0","id":4,"method":"session/send","params":{"session":"mine","turn_id":"t-1","input":{"text":"hi"}}}
    );
    try std.testing.expectEqualStrings("t-1", (try reply(s, a, 4)).get("result").str("turn_id"));
    s.receive(
        \\{"jsonrpc":"2.0","id":5,"method":"session/send","params":{"session":"mine","turn_id":"t-1","input":{"text":"again"}}}
    );
    try std.testing.expectEqualStrings("invalid_params", (try reply(s, a, 5)).get("error").get("data").str("kind"));
}

test "rpc: a closing session's handle stays taken until it is freed" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const s = try Server.create(env);
    defer s.destroy();
    s.receive(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"providers":{"fake":null}}}
    );
    const handle_taken = struct {
        fn taken(srv: *Server, handle: []const u8) bool {
            srv.mutex.lockUncancelable(srv.env.io);
            defer srv.mutex.unlock(srv.env.io);
            return srv.handleTakenLocked(handle);
        }
    }.taken;
    var diag: errors.Diagnostics = .{};
    const prov = try s.provider("fake", &diag);
    const e = try s.register(.{}, .{ .provider = prov }, "h", &diag);
    // As `session/close` does: out of the table, but not yet freed.
    s.mutex.lockUncancelable(env.io);
    _ = s.sessions.remove(e.handle);
    e.removed = true;
    try s.reserved.put(gpa, e.handle, {});
    s.mutex.unlock(env.io);
    try std.testing.expect(handle_taken(s, "h"));
    e.destroy();
    try std.testing.expect(!handle_taken(s, "h"));
}

/// A server with the fake provider and one session under `handle`, for
/// tests.
const TestServer = struct {
    threaded: Io.Threaded,
    server: *Server,
    arena: std.heap.ArenaAllocator,

    const wait_limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

    /// Creates the server and sends `initialize` (request 1) with the
    /// `providers` object.
    fn init(t: *TestServer, providers: []const u8) !void {
        const gpa = std.testing.allocator;
        t.threaded = .init(gpa, .{});
        t.arena = .init(gpa);
        t.server = try Server.create(.{ .io = t.threaded.io(), .gpa = gpa, .environ = .empty });
        t.send("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"providers\":{s}}}}}", .{providers});
    }

    fn start(t: *TestServer, handle: []const u8) !void {
        try t.init("{\"fake\":null}");
        _ = try t.reply(1);
        t.send("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/start\",\"params\":{{\"provider\":\"fake\",\"session\":\"{s}\"}}}}", .{handle});
        _ = try t.reply(2);
    }

    fn deinit(t: *TestServer) void {
        t.server.destroy();
        t.arena.deinit();
        t.threaded.deinit();
    }

    fn send(t: *TestServer, comptime fmt: []const u8, args: anytype) void {
        t.server.receive(std.fmt.allocPrint(t.arena.allocator(), fmt, args) catch @panic("out of memory"));
    }

    /// The next message, failing the test when none arrives in time.
    fn next(t: *TestServer) !json.JsonView {
        const m = (try t.server.recv(wait_limit)) orelse return error.TestTimedOut;
        defer t.server.env.gpa.free(m);
        const a = t.arena.allocator();
        return json.JsonView.parseBytes(a, try a.dupe(u8, m));
    }

    /// Reads until the answer to request `id`.
    fn reply(t: *TestServer, id: i64) !json.JsonView {
        while (true) {
            const msg = try t.next();
            if (msg.str("method").len == 0 and msg.int("id") == id) return msg;
        }
    }

    /// Reads until a session event of type `event_type`.
    fn event(t: *TestServer, event_type: []const u8) !json.JsonView {
        while (true) {
            const msg = try t.next();
            if (!std.mem.eql(u8, msg.str("method"), "session/event")) continue;
            const ev = msg.get("params").get("event");
            if (std.mem.eql(u8, ev.str("type"), event_type)) return ev;
        }
    }
};

test "rpc: session/call runs while a compaction blocks the session" {
    var t: TestServer = undefined;
    try t.start("c");
    defer t.deinit();
    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"session/compact","params":{{"session":"c"}}}}
    , .{});
    _ = try t.event("compaction");
    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"session/call","params":{{"session":"c","method":"echo","params":{{"x":1}}}}}}
    , .{});
    // The call is answered while the compaction still waits.
    while (true) {
        const msg = try t.next();
        if (msg.str("method").len > 0) continue;
        try std.testing.expectEqual(@as(i64, 4), msg.int("id"));
        try std.testing.expectEqual(@as(i64, 1), msg.get("result").int("x"));
        break;
    }
    t.send(
        \\{{"jsonrpc":"2.0","id":5,"method":"session/call","params":{{"session":"c","method":"finish_compaction"}}}}
    , .{});
    var compacted = false;
    var finished = false;
    while (!(compacted and finished)) {
        const msg = try t.next();
        if (msg.str("method").len > 0) continue;
        try std.testing.expect(!msg.has("error"));
        if (msg.int("id") == 3) compacted = true;
        if (msg.int("id") == 5) finished = true;
    }
}

test "rpc: session/respond takes the tagged union" {
    var t: TestServer = undefined;
    try t.start("d");
    defer t.deinit();

    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"session/send","params":{{"session":"d","turn_id":"t-1","input":{{"text":"dialog"}}}}}}
    , .{});
    const dialog = try t.event("native_request");
    try std.testing.expectEqualStrings("request_user_dialog", dialog.str("method"));
    try std.testing.expectEqualStrings("fake_dialog", dialog.get("params").str("dialog_kind"));
    // An answer of another kind is refused and leaves the request pending.
    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"session/respond","params":{{"session":"d","request_id":"{s}","response":{{"type":"permission"}}}}}}
    , .{dialog.str("id")});
    try std.testing.expectEqualStrings("invalid_answer", (try t.reply(4)).get("error").get("data").str("kind"));
    t.send(
        \\{{"jsonrpc":"2.0","id":5,"method":"session/respond","params":{{"session":"d","request_id":"{s}","response":{{"type":"native","result":{{"behavior":"completed","result":{{"ok":true}}}}}}}}}}
    , .{dialog.str("id")});
    const resolved = try t.event("request_resolved");
    try std.testing.expectEqualStrings("native", resolved.str("kind"));
    try std.testing.expectEqualStrings("answered", resolved.str("outcome"));
    t.send(
        \\{{"jsonrpc":"2.0","id":6,"method":"session/wait","params":{{"session":"d","turn_id":"t-1"}}}}
    , .{});
    try std.testing.expectEqualStrings("native result {\"behavior\":\"completed\",\"result\":{\"ok\":true}}", (try t.reply(6)).get("result").str("text"));

    t.send(
        \\{{"jsonrpc":"2.0","id":7,"method":"session/send","params":{{"session":"d","turn_id":"t-2","input":{{"text":"native"}}}}}}
    , .{});
    const native = try t.event("native_request");
    try std.testing.expectEqualStrings("fake/ping", native.str("method"));
    t.send(
        \\{{"jsonrpc":"2.0","id":8,"method":"session/respond","params":{{"session":"d","request_id":"{s}","response":{{"type":"native","error":{{"code":-32001,"message":"no"}}}}}}}}
    , .{native.str("id")});
    t.send(
        \\{{"jsonrpc":"2.0","id":9,"method":"session/wait","params":{{"session":"d","turn_id":"t-2"}}}}
    , .{});
    try std.testing.expectEqualStrings("native error -32001 no", (try t.reply(9)).get("result").str("text"));
}

test "rpc: provider/call, session/rewind, and session/state" {
    var t: TestServer = undefined;
    try t.start("r");
    defer t.deinit();

    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"provider/call","params":{{"provider":"fake","method":"account/read"}}}}
    , .{});
    try std.testing.expectEqualStrings("unsupported", (try t.reply(3)).get("error").get("data").str("kind"));

    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"session/state","params":{{"session":"r"}}}}
    , .{});
    const before = (try t.reply(4)).get("result");
    const first_id = before.get("info").str("id");
    try std.testing.expect(first_id.len > 0);

    t.send(
        \\{{"jsonrpc":"2.0","id":5,"method":"session/send","params":{{"session":"r","turn_id":"t-1","input":{{"text":"hello"}}}}}}
    , .{});
    // session/wait runs at once, unlike session/send: sent before the send
    // was answered, it can find no turn t-1 yet.
    _ = try t.reply(5);
    t.send(
        \\{{"jsonrpc":"2.0","id":6,"method":"session/wait","params":{{"session":"r","turn_id":"t-1"}}}}
    , .{});
    try std.testing.expectEqualStrings("completed", (try t.reply(6)).get("result").str("status"));
    t.send(
        \\{{"jsonrpc":"2.0","id":7,"method":"session/rewind","params":{{"session":"r","turn_id":"t-1"}}}}
    , .{});
    const changed = try t.event("session_id_changed");
    try std.testing.expectEqualStrings(first_id, changed.str("previous_id"));
    try std.testing.expectEqualStrings("rewind", changed.str("reason"));
    const rewound = (try t.reply(7)).get("result");
    try std.testing.expectEqualStrings(changed.str("id"), rewound.str("session_id"));
    try std.testing.expectEqualStrings("msg-t-1", rewound.get("removed_item_ids").index(0).string());

    t.send(
        \\{{"jsonrpc":"2.0","id":8,"method":"session/state","params":{{"session":"r"}}}}
    , .{});
    const after = (try t.reply(8)).get("result");
    try std.testing.expectEqualStrings(changed.str("id"), after.get("info").str("id"));

    // Files alone keep the conversation and the session ID.
    t.send(
        \\{{"jsonrpc":"2.0","id":20,"method":"session/send","params":{{"session":"r","turn_id":"t-2","input":{{"text":"again"}}}}}}
    , .{});
    _ = try t.reply(20);
    t.send(
        \\{{"jsonrpc":"2.0","id":21,"method":"session/wait","params":{{"session":"r","turn_id":"t-2"}}}}
    , .{});
    try std.testing.expectEqualStrings("completed", (try t.reply(21)).get("result").str("status"));
    t.send(
        \\{{"jsonrpc":"2.0","id":22,"method":"session/rewind","params":{{"session":"r","turn_id":"t-2","what":"files"}}}}
    , .{});
    const files = (try t.reply(22)).get("result");
    try std.testing.expectEqualStrings(changed.str("id"), files.str("session_id"));
    try std.testing.expectEqualStrings("fake.txt", files.get("files_changed").index(0).string());
    try std.testing.expectEqual(@as(usize, 0), files.get("removed_item_ids").items().len);

    // Setters take named params.
    t.send(
        \\{{"jsonrpc":"2.0","id":9,"method":"session/setModel","params":{{"session":"r","model":"echo-2"}}}}
    , .{});
    try std.testing.expect(!(try t.reply(9)).has("error"));
    t.send(
        \\{{"jsonrpc":"2.0","id":10,"method":"session/setGoal","params":{{"session":"r","goal":{{"objective":"ship"}}}}}}
    , .{});
    try std.testing.expectEqualStrings("ship", (try t.event("goal_updated")).get("goal").str("objective"));
    t.send(
        \\{{"jsonrpc":"2.0","id":11,"method":"session/state","params":{{"session":"r"}}}}
    , .{});
    try std.testing.expectEqualStrings("echo-2", (try t.reply(11)).get("result").get("info").str("model"));
}

test "rpc: initialize accepts fake:slow and reports harness" {
    var t: TestServer = undefined;
    try t.init(
        \\{"fake":null,"fake:slow":{"delay_ms":1}}
    );
    defer t.deinit();
    const providers = (try t.reply(1)).get("result").get("providers");
    try std.testing.expectEqualStrings("fake", providers.index(0).str("name"));
    try std.testing.expectEqualStrings("fake:slow", providers.index(1).str("name"));
    try std.testing.expectEqualStrings("fake", providers.index(1).str("harness"));
    try std.testing.expect(providers.index(1).get("capabilities").flag("login"));
    t.send(
        \\{{"jsonrpc":"2.0","id":2,"method":"session/start","params":{{"provider":"fake:slow","session":"s"}}}}
    , .{});
    try std.testing.expectEqualStrings("s", (try t.reply(2)).get("result").str("session"));
    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"provider/check","params":{{"provider":"fake:fast"}}}}
    , .{});
    try std.testing.expectEqualStrings("not_found", (try t.reply(3)).get("error").get("data").str("kind"));

    var bad: TestServer = undefined;
    try bad.init(
        \\{"fake:":null}
    );
    defer bad.deinit();
    try std.testing.expectEqualStrings("invalid_params", (try bad.reply(1)).get("error").get("data").str("kind"));
}

test "rpc: provider/event delivers fake auth_updated after finishLogin" {
    var t: TestServer = undefined;
    try t.start("p");
    defer t.deinit();
    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"provider/login","params":{{"provider":"fake","options":{{"method":"chatgpt"}}}}}}
    , .{});
    const started = (try t.reply(3)).get("result");
    try std.testing.expectEqualStrings("https://fake.invalid/login", started.str("url"));
    try std.testing.expect(started.flag("needs_code"));
    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"provider/finishLogin","params":{{"provider":"fake","login_id":"{s}","code":"ok"}}}}
    , .{started.str("login_id")});
    while (true) {
        const msg = try t.next();
        if (!std.mem.eql(u8, msg.str("method"), "provider/event")) continue;
        const params = msg.get("params");
        try std.testing.expectEqualStrings("fake", params.str("provider"));
        const ev = params.get("event");
        try std.testing.expectEqualStrings("auth_updated", ev.str("type"));
        try std.testing.expectEqualStrings(started.str("login_id"), ev.str("login_id"));
        try std.testing.expect(ev.flag("ok"));
        try std.testing.expect(ev.get("auth").flag("authenticated"));
        break;
    }
}

test "rpc: session/info is gone (method not found)" {
    var t: TestServer = undefined;
    try t.start("g");
    defer t.deinit();
    const removed = [_][]const u8{ "session/info", "session/pendingRequests", "session/interruptTurn", "request/respond" };
    for (removed, 3..) |method, id| {
        t.send(
            \\{{"jsonrpc":"2.0","id":{d},"method":"{s}","params":{{"session":"g"}}}}
        , .{ id, method });
        try std.testing.expectEqual(@as(i64, rpc.code.method_not_found), (try t.reply(@intCast(id))).get("error").int("code"));
    }
}

test "rpc: provider/call with cwd on fake" {
    var t: TestServer = undefined;
    try t.start("c");
    defer t.deinit();
    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"provider/call","params":{{"provider":"fake","method":"cwd","cwd":"/work/x"}}}}
    , .{});
    try std.testing.expectEqualStrings("/work/x", (try t.reply(3)).get("result").string());
    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"provider/call","params":{{"provider":"fake","method":"echo","params":{{"x":1}}}}}}
    , .{});
    try std.testing.expectEqual(@as(i64, 1), (try t.reply(4)).get("result").int("x"));
    t.send(
        \\{{"jsonrpc":"2.0","id":5,"method":"provider/listModels","params":{{"provider":"fake","options":{{"cwd":"/work/x"}}}}}}
    , .{});
    try std.testing.expectEqualStrings("/work/x", (try t.reply(5)).get("result").index(0).get("raw").str("cwd"));
}

test "rpc: archiveSession on fake filters listSessions" {
    var t: TestServer = undefined;
    try t.start("a");
    defer t.deinit();
    t.send(
        \\{{"jsonrpc":"2.0","id":3,"method":"session/state","params":{{"session":"a"}}}}
    , .{});
    const id = (try t.reply(3)).get("result").get("info").str("id");
    t.send(
        \\{{"jsonrpc":"2.0","id":4,"method":"provider/archiveSession","params":{{"provider":"fake","session_id":"{s}"}}}}
    , .{id});
    try std.testing.expect(!(try t.reply(4)).has("error"));
    t.send(
        \\{{"jsonrpc":"2.0","id":5,"method":"provider/listSessions","params":{{"provider":"fake"}}}}
    , .{});
    try std.testing.expectEqual(@as(usize, 0), (try t.reply(5)).get("result").items().len);
    t.send(
        \\{{"jsonrpc":"2.0","id":6,"method":"provider/listSessions","params":{{"provider":"fake","options":{{"archived":true}}}}}}
    , .{});
    const archived = (try t.reply(6)).get("result");
    try std.testing.expectEqualStrings(id, archived.index(0).str("id"));
    try std.testing.expect(archived.index(0).flag("archived"));
    t.send(
        \\{{"jsonrpc":"2.0","id":7,"method":"provider/unarchiveSession","params":{{"provider":"fake","session_id":"{s}"}}}}
    , .{id});
    _ = try t.reply(7);
    t.send(
        \\{{"jsonrpc":"2.0","id":8,"method":"provider/listSessions","params":{{"provider":"fake"}}}}
    , .{});
    try std.testing.expectEqual(@as(usize, 1), (try t.reply(8)).get("result").items().len);
}
