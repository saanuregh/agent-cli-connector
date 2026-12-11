//! Tests of the fake provider, which also exercise the runtime and the
//! `Session` and `Provider` interfaces end to end.
const std = @import("std");
const agent = @import("../../root.zig");
const types = agent.types;
const kit = agent.providerkit;
const Env = agent.Env;
const Diagnostics = agent.Diagnostics;
const create = @import("../fake.zig").create;

test "fake provider: run, stream, permission" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "hello world" }, arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("hello world", res.text);
    try std.testing.expectEqual(@as(usize, 1), res.items.len);

    // A permission prompt arrives as one of the turn's events and is
    // answered by ID.
    var turn = try s.send(.{ .text = "needs permission" }, null);
    var diag: Diagnostics = .{};
    while (turn.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload == .permission_request) {
            const id = ev.event.payload.permission_request.id;
            try s.respond(id, .{ .permission = .{ .decision = .allow } }, null);
            try std.testing.expectError(error.RequestDone, s.respond(id, .{ .permission = .{ .decision = .allow } }, &diag));
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "not pending") != null);
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    const res2 = try turn.wait(arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("needs permission", res2.text);

    // An identifier longer than any the library hands out is rejected.
    const long_id: [200]u8 = @splat('x');
    try std.testing.expectError(error.InvalidParams, s.wait(&long_id, arena.allocator(), .none, null));
}

test "fake provider: a request handler answers instead of an event" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const Deny = struct {
        fn permission(_: ?*anyopaque, _: *const types.PermissionRequest) types.PermissionResponse {
            return .{ .decision = .deny };
        }
    };
    const s = try provider.start(.{ .request_handler = .{ .permission = Deny.permission } }, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "needs permission" }, arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("permission denied", res.text);
    while (s.nextEvent(.{ .duration = .{ .raw = .zero, .clock = .awake } })) |ev| {
        defer ev.destroy();
        try std.testing.expect(ev.event.payload != .permission_request);
    } else |_| {}
}

test "fake provider: native callbacks answer dialog-style and other native requests" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };

    const provider = try create(env, .{});
    defer provider.deinit();
    const Handler = struct {
        fn native(_: ?*anyopaque, req: *const types.NativeRequest) types.NativeResponse {
            if (std.mem.eql(u8, req.method, types.request_method.request_user_dialog)) return .{ .result = .of("{\"behavior\":\"cancelled\"}") };
            std.debug.assert(std.mem.eql(u8, req.method, "fake/ping"));
            return .{ .result = .of("\"pong\"") };
        }
    };
    const s = try provider.start(.{ .request_handler = .{ .native = Handler.native } }, null);
    defer s.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("native result {\"behavior\":\"cancelled\"}", (try s.run(.{ .text = "dialog" }, arena.allocator(), .none, null)).text);
    try std.testing.expectEqualStrings("native result \"pong\"", (try s.run(.{ .text = "native" }, arena.allocator(), .none, null)).text);
}

fn testTimeout(ms: i64) std.Io.Timeout {
    return kit.timeoutMs(ms);
}

/// Reads events of `turn` until one of kind `tag`.
fn awaitEvent(turn: *agent.Turn, tag: std.meta.Tag(types.Event.Payload)) !void {
    while (true) {
        const ev = try turn.nextEvent(testTimeout(5000));
        defer ev.destroy();
        if (ev.event.payload == tag) return;
    }
}

test "fake provider: capabilities derive from the vtable" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const caps = provider.capabilities();
    try std.testing.expect(caps.check and caps.list_models and caps.list_sessions and caps.provider_call);
    try std.testing.expect(caps.archive_session and caps.login and caps.set_goal and caps.rate_limits);
    try std.testing.expect(caps.set_model and caps.rewind and caps.rewind_files and caps.compact);
    try std.testing.expect(!caps.fork and !caps.set_effort and !caps.read_history);

    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const st = try s.state(arena.allocator());
    try std.testing.expect(st.capabilities.check and st.capabilities.set_model and st.capabilities.set_goal and !st.capabilities.fork);
    try std.testing.expectEqualStrings("fake", s.harness());
}

test "fake provider: resume_id with fork is invalid_params; fork rejects resume_id in opts" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.InvalidParams, provider.start(.{ .config = .{ .resume_id = "a", .fork = .{ .id = "b" } } }, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "resume_id") != null);
    try std.testing.expectError(error.InvalidParams, provider.start(.{ .config = .{ .fork = .{ .id = "" } } }, null));

    const s = try provider.start(.{}, null);
    defer s.deinit();
    try std.testing.expectError(error.InvalidParams, s.fork(.{ .config = .{ .resume_id = "x" } }, "", null));
    try std.testing.expectError(error.InvalidParams, s.fork(.{ .config = .{ .fork = .{ .id = "x" } } }, "", null));
    // A valid fork reaches the provider, which has none.
    try std.testing.expectError(error.Unsupported, s.fork(.{}, "", null));
}

test "fake provider: interrupt with empty id stops the running turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var turn = try s.send(.{ .text = "one two three four five six seven eight nine ten", .turn_id = "mine" }, null);
    try std.testing.expectEqualStrings("mine", turn.id.slice());
    try std.testing.expectError(error.InvalidParams, s.send(.{ .text = "again", .turn_id = "mine" }, null));
    try awaitEvent(&turn, .text_delta);
    try s.interrupt("", null);
    const res = try turn.wait(arena.allocator(), testTimeout(5000), null);
    try std.testing.expectEqual(types.TurnStatus.interrupted, res.status);
    // The interrupted turn ends with an error item after its own items.
    const last = res.items[res.items.len - 1];
    try std.testing.expectEqual(types.ItemKind.@"error", last.kind);
    try std.testing.expectEqual(types.ItemStatus.cancelled, last.status);

    // wait never interrupts; run does when its timeout passes.
    var slow = try s.send(.{ .text = "a b c d e f g h" }, null);
    try std.testing.expectError(error.Timeout, slow.wait(arena.allocator(), testTimeout(30), null));
    try std.testing.expectEqual(types.TurnStatus.completed, (try slow.wait(arena.allocator(), testTimeout(5000), null)).status);
    try std.testing.expectError(error.Timeout, s.run(.{ .text = "a b c d e f g h", .turn_id = "ran" }, arena.allocator(), testTimeout(30), null));
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try s.wait("ran", arena.allocator(), testTimeout(5000), null)).status);
}

test "fake provider: failed turn emits an error item" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = try s.run(.{ .text = "please fail" }, arena.allocator(), .none, null);
    try std.testing.expectEqual(types.TurnStatus.failed, res.status);
    try std.testing.expectEqualStrings("fake_failure", res.@"error".?.code);
    try std.testing.expectEqual(@as(usize, 2), res.items.len);
    try std.testing.expectEqual(types.ItemKind.@"error", res.items[1].kind);
    try std.testing.expectEqualStrings("the prompt asked to fail", res.items[1].text);
}

test "fake provider: respond with a native answer to a dialog-style native request" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var turn = try s.send(.{ .text = "dialog" }, null);
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .native_request) continue;
        const req = ev.event.payload.native_request;
        try std.testing.expectEqualStrings("request_user_dialog", req.method);
        try std.testing.expect(std.mem.indexOf(u8, req.params.?.bytes, "fake_dialog") != null);
        try std.testing.expectError(error.InvalidAnswer, s.respond(req.id, .{ .permission = .{ .decision = .allow } }, null));
        try s.respond(req.id, .{ .native = .{ .result = .of("{\"behavior\":\"completed\",\"result\":{\"ok\":true}}") } }, null);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    const res = try turn.wait(arena.allocator(), .none, null);
    try std.testing.expectEqualStrings("native result {\"behavior\":\"completed\",\"result\":{\"ok\":true}}", res.text);
}

test "fake provider: steered input is consumed or dropped" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Consumed at the next word: its own turn_started joins the running turn.
    var run = try s.send(.{ .text = "one two three four five six seven eight" }, null);
    try awaitEvent(&run, .text_delta);
    var steered = try s.send(.{ .text = "also this", .delivery = .steer }, null);
    var joined = false;
    while (steered.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload == .turn_started) {
            try std.testing.expectEqualStrings(run.id.slice(), ev.event.payload.turn_started.joined_turn_id);
            joined = true;
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    try std.testing.expect(joined);
    try std.testing.expectEqual(types.TurnStatus.completed, (try steered.wait(a, .none, null)).status);
    _ = try run.wait(a, .none, null);

    // Marked "drop" and interrupted first: dropped.
    var run2 = try s.send(.{ .text = "one two three four five six seven eight" }, null);
    try awaitEvent(&run2, .text_delta);
    const dropped = try s.send(.{ .text = "drop me", .delivery = .steer }, null);
    try s.interrupt(run2.id.slice(), null);
    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Cancelled, dropped.wait(a, testTimeout(5000), &diag));
    try std.testing.expectEqualStrings("prompt_dropped", diag.info.?.code);
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try run2.wait(a, testTimeout(5000), null)).status);
}

test "fake provider: state mid-turn holds the partial reply and the last seq" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{ .delay_ms = 20 });
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const prompt = "one two three four five six seven eight";

    var turn = try s.send(.{ .text = prompt }, null);
    var last_seq: u64 = 0;
    while (true) {
        const ev = try turn.nextEvent(testTimeout(5000));
        defer ev.destroy();
        try std.testing.expect(ev.event.seq > last_seq);
        last_seq = ev.event.seq;
        if (ev.event.payload == .text_delta) break;
    }
    const st = try s.state(arena.allocator());
    try std.testing.expect(st.seq >= last_seq);
    try std.testing.expectEqual(@as(usize, 1), st.items.len);
    try std.testing.expectEqual(types.ItemStatus.in_progress, st.items[0].status);
    try std.testing.expect(std.mem.startsWith(u8, prompt, st.items[0].text));
    try std.testing.expect(st.items[0].text.len > 0);
    // Events read afterwards come after the snapshot.
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.seq <= st.seq) continue;
        try std.testing.expect(ev.event.seq > last_seq);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
}

test "fake provider: turn timing, item usage, notice data, hook entries, and image file IDs" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var turn = try s.send(.{ .text = "notice hook image" }, null);
    var notice_data: []const u8 = "";
    var hook_entries: []const types.HookEntry = &.{};
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        switch (ev.event.payload) {
            .notice => |n| notice_data = try a.dupe(u8, n.data.?.bytes),
            .hook_run => |h| hook_entries = try kit.clone([]const types.HookEntry, a, h.entries),
            else => {},
        }
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
    try std.testing.expectEqualStrings("{\"fake\":true}", notice_data);
    try std.testing.expectEqual(@as(usize, 1), hook_entries.len);
    try std.testing.expectEqual(types.HookEntryKind.context, hook_entries[0].kind);
    try std.testing.expectEqualStrings("fake hook context", hook_entries[0].text);

    const res = try turn.wait(a, .none, null);
    try std.testing.expectEqual(@as(i64, 1), res.first_token_ms);
    var image_file_id: []const u8 = "";
    var reply_usage: ?types.Usage = null;
    for (res.items) |item| {
        if (item.tool) |tool| if (tool.images.len > 0) {
            image_file_id = tool.images[0].file_id;
        };
        if (item.kind == .assistant_message) reply_usage = item.usage;
    }
    try std.testing.expectEqualStrings("file-1", image_file_id);
    try std.testing.expectEqual(res.usage.output_tokens, reply_usage.?.output_tokens);
}

test "fake provider: dialog requests use the request_user_dialog method constant" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var turn = try s.send(.{ .text = "dialog" }, null);
    while (turn.nextEvent(testTimeout(5000))) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .native_request) continue;
        const req = ev.event.payload.native_request;
        try std.testing.expectEqualStrings(types.request_method.request_user_dialog, req.method);
        try s.respond(req.id, .{ .native = .{} }, null);
    } else |e| try std.testing.expectEqual(error.EndOfStream, e);
}

test "fake provider: setGoal sends goal_updated, and null clears it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();

    try s.setGoal(.{ .objective = "ship v1", .token_budget = 1000 }, null);
    try s.setGoal(null, null);
    var goals: [2]?types.Goal = undefined;
    var n: usize = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (n < goals.len) {
        const ev = try s.nextEvent(testTimeout(5000));
        defer ev.destroy();
        if (ev.event.payload != .goal_updated) continue;
        goals[n] = try kit.clone(?types.Goal, arena.allocator(), ev.event.payload.goal_updated.goal);
        n += 1;
    }
    try std.testing.expectEqualStrings("ship v1", goals[0].?.objective);
    try std.testing.expectEqual(@as(i64, 1000), goals[0].?.token_budget);
    try std.testing.expectEqual(null, goals[1]);
}

test "fake provider: rateLimits on the provider and the session" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const own = try provider.rateLimits(a, .{ .cwd = "/tmp" }, null);
    try std.testing.expectEqualStrings("five_hour", own[0].name);
    const s = try provider.start(.{}, null);
    defer s.deinit();
    const live = try s.rateLimits(a, null);
    try std.testing.expectEqual(own[0].used_percent, live[0].used_percent);
}

test "fake provider: listSessions filters by query and archived" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const alpha = try provider.start(.{ .config = .{ .title = "Alpha refactor" } }, null);
    defer alpha.deinit();
    const beta = try provider.start(.{ .config = .{ .title = "Beta docs", .cwd = "/work/beta" } }, null);
    defer beta.deinit();
    const scratch = try provider.start(.{ .config = .{ .title = "alpha scratch", .ephemeral = true } }, null);
    defer scratch.deinit();

    const all = try provider.listSessions(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("Beta docs", all[0].title);
    const found = try provider.listSessions(a, .{ .query = "ALPHA" }, null);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(try alpha.id(a), found[0].id);
    try std.testing.expectEqual(@as(usize, 1), (try provider.listSessions(a, .{ .cwd = "/work/beta" }, null)).len);

    const beta_id = try beta.id(a);
    try provider.archiveSession(beta_id, .{}, null);
    const active = try provider.listSessions(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqualStrings("Alpha refactor", active[0].title);
    const archived = try provider.listSessions(a, .{ .archived = true }, null);
    try std.testing.expectEqual(@as(usize, 1), archived.len);
    try std.testing.expect(archived[0].archived);
    try provider.unarchiveSession(beta_id, .{}, null);
    try std.testing.expectEqual(@as(usize, 2), (try provider.listSessions(a, .{}, null)).len);
    try std.testing.expectError(error.SessionNotFound, provider.archiveSession("nope", .{}, null));
}

test "fake provider: login ends with auth_updated on the provider stream" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    try provider.logout(null);
    const out = try provider.nextEvent(testTimeout(5000));
    defer out.destroy();
    try std.testing.expect(!out.event.payload.auth_updated.auth.?.authenticated);
    try std.testing.expect(!(try provider.check(a, null)).auth.?.authenticated);

    const started = try provider.login(a, .{ .method = "chatgpt" }, null);
    try std.testing.expectEqualStrings("https://fake.invalid/login", started.url);
    try std.testing.expect(started.needs_code);
    try provider.finishLogin(started.login_id, "ok", null);
    const done = try provider.nextEvent(testTimeout(5000));
    defer done.destroy();
    const auth = done.event.payload.auth_updated;
    try std.testing.expectEqualStrings(started.login_id, auth.login_id);
    try std.testing.expect(auth.ok and auth.auth.?.authenticated);
    try std.testing.expectEqualStrings("", done.event.session_id);
    try std.testing.expectError(error.NotFound, provider.finishLogin(started.login_id, "ok", null));

    const other = try provider.login(a, .{}, null);
    try provider.cancelLogin(other.login_id, null);
    const cancelled = try provider.nextEvent(testTimeout(5000));
    defer cancelled.destroy();
    try std.testing.expect(!cancelled.event.payload.auth_updated.ok);
    try std.testing.expectEqualStrings("cancelled", cancelled.event.payload.auth_updated.@"error");
}

test "fake provider: provider call and listModels without a session" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("{\"x\":1}", (try provider.call(a, "echo", .of("{\"x\":1}"), .{}, null)).?.bytes);
    try std.testing.expectEqualStrings("\"/w\"", (try provider.call(a, "cwd", null, .{ .cwd = "/w" }, null)).?.bytes);
    try std.testing.expectError(error.Unsupported, provider.call(a, "account/read", null, .{}, null));
    const models = try provider.listModels(a, .{ .cwd = "/w" }, null);
    try std.testing.expectEqualStrings("echo", models[0].id);
    try std.testing.expectEqualStrings("{\"cwd\":\"/w\"}", models[0].raw.?.bytes);
}

test "fake provider: a turn ID stays in use for the session's lifetime" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const provider = try create(env, .{});
    defer provider.deinit();
    const s = try provider.start(.{}, null);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try s.run(.{ .text = "first", .turn_id = "first" }, arena.allocator(), .none, null);
    // Far more turns than the session keeps results of.
    for (0..100) |_| _ = try s.run(.{ .text = "next" }, arena.allocator(), .none, null);
    try std.testing.expectError(error.InvalidParams, s.send(.{ .text = "again", .turn_id = "first" }, null));
}
