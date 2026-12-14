//! Behavior tests of the app-server connection itself, against a small
//! scripted app-server: the bytes it writes, call errors and their texts,
//! calls cancelled by owner, the requests it answers on its own (also one
//! sent before initialize), sessions ended by an exit error, and the bounds
//! on notifications
//! held for unregistered threads. The script logs every line it reads to
//! wire.log.
const std = @import("std");
const agent = @import("agent");
const Client = @import("client.zig").Client;
const CodexSession = @import("session.zig").CodexSession;
const provider = @import("provider.zig");
const types = agent.types;

/// When the file "early" exists, first sends the server request
/// currentTime/read (q1) before reading anything. Answers initialize
/// (unless the file "mute" exists) and every other
/// request with {}, except: "test/hold" is never answered, "test/exit"
/// exits with status 0 and "test/crash" with status 3 without answering,
/// "test/fail" fails with a codexErrorInfo, "test/ask" first sends the
/// server requests currentTime/read (q1) and custom/unknown (q2), and
/// "test/orphans" first sends 300 notifications for thread o1 and one for
/// each of the threads p1 to p40.
const script =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\say() { printf '%s\n' "$1"; }
    \\[ -e "$dir/early" ] && say '{"id":"q1","method":"currentTime/read"}'
    \\while IFS= read -r l; do
    \\  printf '%s\n' "$l" >> "$dir/wire.log"
    \\  id=$(printf '%s' "$l" | sed -n 's/^{"id":\([0-9]*\),.*/\1/p')
    \\  method=$(printf '%s' "$l" | sed -n 's/^{"id":[0-9]*,"method":"\([^"]*\)".*/\1/p')
    \\  [ -z "$id" ] && continue
    \\  r='{}'
    \\  case "$method" in
    \\    initialize) [ -e "$dir/mute" ] && continue; r='{"userAgent":"codex_cli_rs/0.163.0 (Linux)"}';;
    \\    test/hold) continue;;
    \\    test/exit) exit 0;;
    \\    test/crash) exit 3;;
    \\    test/fail) say '{"id":'"$id"',"error":{"code":-32603,"message":"limit hit","data":{"codexErrorInfo":{"usageLimitExceeded":{"resetsAt":1}}}}}'; continue;;
    \\    test/ask)
    \\      say '{"id":"q1","method":"currentTime/read"}'
    \\      say '{"id":"q2","method":"custom/unknown","params":{}}';;
    \\    test/orphans)
    \\      i=0; while [ $i -lt 300 ]; do say '{"method":"item/started","params":{"threadId":"o1","n":'$i'}}'; i=$((i+1)); done
    \\      i=1; while [ $i -le 40 ]; do say '{"method":"item/started","params":{"threadId":"p'$i'"}}'; i=$((i+1)); done;;
    \\  esac
    \\  say '{"id":'"$id"',"result":'"$r"'}'
    \\done
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: agent.Env,
    path: []const u8,

    fn init() !Fixture {
        const io = std.testing.io;
        var fixture: Fixture = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(std.testing.allocator),
            .env = .{ .io = io, .gpa = std.testing.allocator, .environ = std.testing.environ },
            .path = "",
        };
        errdefer fixture.deinit();
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "codex.sh", .data = script, .flags = .{ .permissions = .executable_file } });
        fixture.path = try fixture.tmp.dir.realPathFileAlloc(io, "codex.sh", fixture.arena.allocator());
        return fixture;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    fn start(fixture: *Fixture) !*Client {
        return Client.start(fixture.env, .{ .path = fixture.path }, .{}, null);
    }

    /// The lines of wire.log.
    fn wire(fixture: *Fixture) ![]const []const u8 {
        const a = fixture.arena.allocator();
        const bytes = try fixture.tmp.dir.readFileAlloc(std.testing.io, "wire.log", a, .limited(1 << 20));
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| if (line.len > 0) try out.append(a, line);
        return out.items;
    }

    /// Waits up to 10 s until wire.log has a line starting with `prefix`.
    fn waitForLine(fixture: *Fixture, prefix: []const u8) ![]const u8 {
        for (0..200) |_| {
            for (fixture.wire() catch &.{}) |line| if (std.mem.startsWith(u8, line, prefix)) return line;
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return error.TestExpectedLine;
    }

    /// A session that is never opened, to register on a client or own calls.
    fn session(fixture: *Fixture) !*CodexSession {
        return CodexSession.create(fixture.env, .{}, true, true, provider.capabilities(.{}), null);
    }
};

const skip_windows = @import("builtin").os.tag == .windows;

test "initialize is followed by the initialized notification, byte for byte" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const client = try fixture.start();
    defer client.release();
    _ = try fixture.waitForLine("{\"method\":");
    const lines = try fixture.wire();
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], "{\"id\":1,\"method\":\"initialize\",\"params\":{"));
    try std.testing.expectEqualStrings("{\"method\":\"initialized\"}", lines[1]);
}

test "a call without a reply in time fails with timeout naming the method and the wait" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    {
        const client = try fixture.start();
        defer client.release();
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Timeout, client.call(a, "test/hold", null, .{ .timeout_ms = 200 }, &diag));
        try std.testing.expectEqual(types.ErrorKind.timeout, diag.info.?.kind);
        try std.testing.expectEqualStrings("codex: test/hold: no reply within 200 ms", diag.info.?.message);
    }
    // An unanswered initialize times out too, but start stops the
    // app-server first and so reports how it exited.
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mute", .data = "" });
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Exit, Client.start(fixture.env, .{ .path = fixture.path, .startup_timeout_ms = 200 }, .{}, &diag));
    try std.testing.expectEqual(types.ErrorKind.exit, diag.info.?.kind);
    try std.testing.expectEqualStrings("codex: initialize: codex process exited: exit status 0", diag.info.?.message);
}

test "a call pending when the app-server exits cleanly fails as closed" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const client = try fixture.start();
    defer client.release();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Closed, client.call(fixture.arena.allocator(), "test/exit", null, .{}, &diag));
    try std.testing.expectEqual(types.ErrorKind.closed, diag.info.?.kind);
    try std.testing.expectEqualStrings("codex: the app-server was closed", diag.info.?.message);
}

const HeldCall = struct {
    client: *Client,
    owner: *const anyopaque,
    result: agent.providerkit.errors.Error!void = {},
    diag: agent.Diagnostics = .{},

    fn run(held: *HeldCall) void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = held.client.call(arena.allocator(), "test/hold", null, .{ .owner = held.owner }, &held.diag) catch |e| {
            held.result = e;
        };
    }
};

test "cancelling an owner fails its call in flight and refuses its new calls until the session unregisters" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const client = try fixture.start();
    defer client.release();
    const codex = try fixture.session();
    defer codex.discard();

    var held: HeldCall = .{ .client = client, .owner = codex };
    const thread = try std.Thread.spawn(.{}, HeldCall.run, .{&held});
    _ = try fixture.waitForLine("{\"id\":2,\"method\":\"test/hold\"");
    client.cancelOwner(codex);
    thread.join();
    try std.testing.expectError(error.Closed, held.result);
    try std.testing.expectEqualStrings("codex: the app-server was closed", held.diag.info.?.message);

    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Closed, client.call(a, "test/echo", null, .{ .owner = codex }, &diag));
    try std.testing.expectEqualStrings("codex: the app-server was closed", diag.info.?.message);
    // The refused call was never sent; calls of other owners still run.
    try std.testing.expectEqualStrings("{}", (try client.call(a, "test/other", null, .{}, null)).bytes);
    for (try fixture.wire()) |line| try std.testing.expect(std.mem.indexOf(u8, line, "test/echo") == null);

    client.unregisterSession(codex);
    try std.testing.expectEqualStrings("{}", (try client.call(a, "test/echo", null, .{ .owner = codex }, null)).bytes);
}

test "requests for no thread: currentTime/read is answered and others are refused with -32601" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const client = try fixture.start();
    defer client.release();
    const before = fixture.env.nowMs();
    _ = try client.call(a, "test/ask", null, .{}, null);
    const refused = try fixture.waitForLine("{\"error\":");
    try std.testing.expectEqualStrings("{\"error\":{\"code\":-32601,\"message\":\"unsupported request: custom/unknown\"},\"id\":\"q2\"}", refused);
    const time = try fixture.waitForLine("{\"id\":\"q1\"");
    const prefix = "{\"id\":\"q1\",\"result\":{\"currentTimeAt\":";
    try std.testing.expect(std.mem.startsWith(u8, time, prefix) and std.mem.endsWith(u8, time, "}}"));
    const now = try std.fmt.parseInt(i64, time[prefix.len .. time.len - 2], 10);
    try std.testing.expect(now >= before and now <= fixture.env.nowMs());
    // The refusal was sent after the answer to q1, in request order.
    const lines = try fixture.wire();
    try std.testing.expect(std.mem.startsWith(u8, lines[lines.len - 2], "{\"id\":\"q1\""));
    try std.testing.expectEqualStrings(refused, lines[lines.len - 1]);
}

test "a request the app-server sends before initialize is answered, and start completes" {
    // Smoke test of the start order: storing the pointer before the reader
    // starts is what makes this safe, but the child takes far longer to
    // write than the old code took to store it, so it rarely failed before.
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "early", .data = "" });
    const before = fixture.env.nowMs();
    const client = try fixture.start();
    defer client.release();
    try std.testing.expectEqualStrings("0.163.0", client.version());
    const time = try fixture.waitForLine("{\"id\":\"q1\"");
    const prefix = "{\"id\":\"q1\",\"result\":{\"currentTimeAt\":";
    try std.testing.expect(std.mem.startsWith(u8, time, prefix) and std.mem.endsWith(u8, time, "}}"));
    const now = try std.fmt.parseInt(i64, time[prefix.len .. time.len - 2], 10);
    try std.testing.expect(now >= before and now <= fixture.env.nowMs());
}

test "a call error carries the JSON-RPC code, message, data, and the codexErrorInfo as its code" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const client = try fixture.start();
    defer client.release();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Protocol, client.call(fixture.arena.allocator(), "test/fail", null, .{}, &diag));
    const info = diag.info.?;
    try std.testing.expectEqual(types.ErrorKind.protocol, info.kind);
    try std.testing.expectEqualStrings("limit hit", info.message);
    try std.testing.expectEqual(@as(i64, -32603), info.rpc_code);
    try std.testing.expectEqualStrings("usageLimitExceeded", info.code);
    try std.testing.expectEqualStrings("{\"codexErrorInfo\":{\"usageLimitExceeded\":{\"resetsAt\":1}}}", info.data.?.bytes);
}

test "an exit error ends registered sessions and threads registered later with the exit error" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const client = try fixture.start();
    defer client.release();
    const registered = try fixture.session();
    defer registered.discard();
    client.register(registered, "th1");
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Exit, client.call(fixture.arena.allocator(), "test/crash", null, .{}, &diag));
    const message = try fixture.arena.allocator().dupe(u8, diag.info.?.message);
    // The call is woken before the client's exit handler finishes.
    for (0..100) |_| {
        if (client.hasEnded()) break;
        std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try std.testing.expect(client.hasEnded());
    const core = client.rpc.endError().?;
    try std.testing.expectEqual(types.ErrorKind.exit, core.kind);
    try std.testing.expectEqualStrings(message, core.message);
    try std.testing.expect(registered.rt().isFinished());
    const ended = registered.rt().endError(a).?;
    try std.testing.expectEqual(core.kind, ended.kind);
    try std.testing.expectEqualStrings(core.message, ended.message);
    try std.testing.expectEqualStrings(core.stderr, ended.stderr);

    const codex = try fixture.session();
    defer codex.discard();
    try std.testing.expect(!codex.rt().isFinished());
    client.register(codex, "th9");
    try std.testing.expect(codex.rt().isFinished());
    var end_diag: agent.Diagnostics = .{};
    // Calls on an ended session fail as closed, with the exit's message.
    try std.testing.expectError(error.Closed, codex.rt().ensureOpen(&end_diag));
    try std.testing.expectEqualStrings(message, end_diag.info.?.message);
}

test "notifications for unregistered threads are held up to 256 per thread and for 32 threads" {
    if (comptime skip_windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const client = try fixture.start();
    defer client.release();
    // The answer follows the notifications, which the reader handles in order.
    _ = try client.call(fixture.arena.allocator(), "test/orphans", null, .{}, null);
    try std.testing.expectEqual(@as(usize, 32), client.orphans.count());
    const held = client.orphans.get(.of("o1")).?.items;
    try std.testing.expectEqual(@as(usize, 256), held.len);
    try std.testing.expectEqualStrings("{\"method\":\"item/started\",\"params\":{\"threadId\":\"o1\",\"n\":0}}", held[0]);
    try std.testing.expectEqualStrings("{\"method\":\"item/started\",\"params\":{\"threadId\":\"o1\",\"n\":255}}", held[255]);
    try std.testing.expect(client.orphans.contains(.of("p31")));
    try std.testing.expect(!client.orphans.contains(.of("p32")));
}
