const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const json = @import("json.zig");
const Diagnostics = @import("errors.zig").Diagnostics;
const process_rpc = @import("process_rpc.zig");
const Connection = process_rpc.Connection;
const Dialect = process_rpc.Dialect;
const Answer = process_rpc.Answer;
const waitEvent = @import("providerkit.zig").waitEvent;
const RawJson = json.RawJson;
const JsonView = json.JsonView;

const skip = builtin.os.tag == .windows;
const io = std.testing.io;

/// Codex's texts, to show `Config` reproduces them.
const codex_config: process_rpc.Config = .{ .dialect = .lite, .no_answer = "no reply within", .ended = "the app-server was closed" };

/// Answers `echo` with its id, `fail` with an error, and acknowledges `hold`
/// with a `holding` notification; `release` answers the held call late and
/// then notifies `released`; `exit` ends the peer with status `$1`.
const peer_script =
    \\while IFS= read -r l; do
    \\  id=$(printf '%s' "$l" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
    \\  case "$l" in
    \\    *'"method":"echo"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"n":%s}}\n' "$id" "$id";;
    \\    *'"method":"fail"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-5,"message":"no","data":[1]}}\n' "$id";;
    \\    *'"method":"hold"'*) held=$id; printf '{"jsonrpc":"2.0","method":"holding"}\n';;
    \\    *'"method":"release"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"late":true}}\n{"jsonrpc":"2.0","method":"released"}\n' "$held";;
    \\    *'"method":"exit"'*) exit "$1";;
    \\  esac
    \\done
;

const Peer = struct {
    holding: Io.Event = .unset,
    released: Io.Event = .unset,
    exited: Io.Event = .unset,
    /// Sent lines naming the method `refused`.
    refused_sent: std.atomic.Value(u32) = .init(0),
    /// `on_answer` runs, and the last answer's kind.
    answers: std.atomic.Value(u32) = .init(0),
    last: std.meta.Tag(Answer) = .closed,
    /// `on_answer` sleeps first, so a caller woken before it finished
    /// would see no answer counted.
    slow: bool = false,
    conn: *Connection = undefined,

    fn start(peer: *Peer, provider: []const u8, config: process_rpc.Config, exit_status: []const u8) !*Connection {
        return peer.startScript(provider, config, peer_script, exit_status);
    }

    fn startScript(peer: *Peer, provider: []const u8, config: process_rpc.Config, script: []const u8, arg: []const u8) !*Connection {
        peer.conn = try Connection.create(.{ .io = io, .gpa = std.testing.allocator, .environ = std.testing.environ }, config, .{
            .context = peer,
            .request = request,
            .notification = notification,
            .exit = exit,
            .tap = tap,
        });
        errdefer peer.conn.destroy();
        try peer.conn.run(.{ .provider = provider, .argv = &.{ "/bin/sh", "-c", script, "peer", arg } }, null);
        return peer.conn;
    }

    fn onAnswer(peer: *Peer) process_rpc.Reply {
        return .{ .context = peer, .run = runAnswer };
    }

    fn runAnswer(context: *anyopaque, _: Allocator, answer: Answer) void {
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (peer.slow) io.sleep(.fromMilliseconds(100), .awake) catch {};
        peer.last = answer;
        _ = peer.answers.fetchAdd(1, .acq_rel);
    }

    /// Answers `ping` through the stored connection.
    fn request(context: *anyopaque, _: Allocator, id: RawJson, method: []const u8, _: JsonView, _: []const u8) void {
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "ping")) peer.conn.reply(id, .of("{\"pong\":true}"), null) catch |e| std.debug.print("reply failed: {t}\n", .{e});
    }

    fn notification(context: *anyopaque, _: Allocator, method: []const u8, _: JsonView, _: []const u8) void {
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "holding")) peer.holding.set(io);
        if (std.mem.eql(u8, method, "released")) peer.released.set(io);
    }

    fn exit(context: *anyopaque, _: ?types.ErrorInfo) void {
        const peer: *Peer = @ptrCast(@alignCast(context));
        peer.exited.set(io);
    }

    fn tap(context: *anyopaque, sent: bool, line: []const u8) void {
        const peer: *Peer = @ptrCast(@alignCast(context));
        if (sent and std.mem.indexOf(u8, line, "\"refused\"") != null) _ = peer.refused_sent.fetchAdd(1, .acq_rel);
    }

    fn close(peer: *Peer) void {
        peer.conn.stop(1000);
        peer.conn.destroy();
    }
};

const HeldCall = struct {
    conn: *Connection,
    opts: process_rpc.CallOptions,
    result: anyerror!void = {},
    diag: Diagnostics = .{},

    fn run(held: *HeldCall) void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = held.conn.call("hold", null, held.opts, arena.allocator(), &held.diag) catch |e| {
            held.result = e;
        };
    }
};

test "request lines in both dialects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{\"cwd\":\"/w\"}}", try process_rpc.requestLine(a, .jsonrpc2, 3, "session/new", .of("{\"cwd\":\"/w\"}")));
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x\"}", try process_rpc.requestLine(a, .jsonrpc2, 4, "x", null));
    try std.testing.expectEqualStrings("{\"id\":3,\"method\":\"thread/start\",\"params\":{\"cwd\":\"/w\"}}", try process_rpc.requestLine(a, .lite, 3, "thread/start", .of("{\"cwd\":\"/w\"}")));
    try std.testing.expectEqualStrings("{\"id\":4,\"method\":\"x\"}", try process_rpc.requestLine(a, .lite, 4, "x", null));
}

test "notification, result, and error lines in both dialects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"s\":1}}", try process_rpc.notificationLine(a, .jsonrpc2, "session/cancel", .of("{\"s\":1}")));
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}", try process_rpc.notificationLine(a, .jsonrpc2, "initialized", null));
    try std.testing.expectEqualStrings("{\"method\":\"x\",\"params\":{\"s\":1}}", try process_rpc.notificationLine(a, .lite, "x", .of("{\"s\":1}")));
    try std.testing.expectEqualStrings("{\"method\":\"initialized\"}", try process_rpc.notificationLine(a, .lite, "initialized", null));

    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"q1\",\"result\":{}}", try process_rpc.resultLine(a, .jsonrpc2, .of("\"q1\""), .of("{}")));
    try std.testing.expectEqualStrings("{\"id\":\"q1\",\"result\":{\"currentTimeAt\":1}}", try process_rpc.resultLine(a, .lite, .of("\"q1\""), .of("{\"currentTimeAt\":1}")));

    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"no \\\"x\\\"\"}}", try process_rpc.errorLine(a, .jsonrpc2, .of("7"), -32601, "no \"x\""));
    try std.testing.expectEqualStrings("{\"error\":{\"code\":-32601,\"message\":\"unsupported request: custom/unknown\"},\"id\":\"q2\"}", try process_rpc.errorLine(a, .lite, .of("\"q2\""), -32601, "unsupported request: custom/unknown"));
}

test "a call that runs out of memory before it is sent leaves no call behind, in both dialects" {
    if (comptime skip) return error.SkipZigTest;
    for ([_]Dialect{ .jsonrpc2, .lite }) |dialect| {
        var peer: Peer = .{};
        const c = try peer.start("test", .{ .dialect = dialect }, "0");
        defer peer.close();
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, c.call("x", null, .{}, failing.allocator(), null));
        try std.testing.expectEqual(@as(usize, 0), c.calls.count());
    }
}

test "on_answer runs for an answered call before the caller wakes" {
    if (comptime skip) return error.SkipZigTest;
    var peer: Peer = .{ .slow = true };
    const c = try peer.start("test", .{}, "0");
    defer peer.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("{\"n\":1}", (try c.call("echo", null, .{ .on_answer = peer.onAnswer() }, a, null)).bytes);
    try std.testing.expectEqual(1, peer.answers.load(.acquire));
    try std.testing.expectEqual(.result, peer.last);

    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Protocol, c.call("fail", null, .{ .on_answer = peer.onAnswer() }, a, &diag));
    try std.testing.expectEqual(2, peer.answers.load(.acquire));
    try std.testing.expectEqual(.rpc_error, peer.last);
    try std.testing.expectEqualStrings("no", diag.info.?.message);
    try std.testing.expectEqual(-5, diag.info.?.rpc_code);
    try std.testing.expectEqualStrings("[1]", diag.info.?.data.?.bytes);
}

test "a call that timed out fails with the configured text and skips on_answer when its answer comes late" {
    if (comptime skip) return error.SkipZigTest;
    var peer: Peer = .{};
    const c = try peer.start("codex", codex_config, "0");
    defer peer.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Timeout, c.call("hold", null, .{ .timeout_ms = 50, .on_answer = peer.onAnswer() }, arena.allocator(), &diag));
    try std.testing.expectEqual(types.ErrorKind.timeout, diag.info.?.kind);
    try std.testing.expectEqualStrings("codex: hold: no reply within 50 ms", diag.info.?.message);
    try c.notify("release", null, null);
    peer.released.waitUncancelable(io);
    try std.testing.expectEqual(0, peer.answers.load(.acquire));
}

test "cancelOwner fails the owner's call in flight without on_answer and refuses its new calls until restoreOwner" {
    if (comptime skip) return error.SkipZigTest;
    var peer: Peer = .{};
    const c = try peer.start("test", .{}, "0");
    defer peer.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var owner: u8 = 0;
    var other: u8 = 0;

    var held: HeldCall = .{ .conn = c, .opts = .{ .owner = &owner, .on_answer = peer.onAnswer() } };
    const thread = try std.Thread.spawn(.{}, HeldCall.run, .{&held});
    peer.holding.waitUncancelable(io);
    c.cancelOwner(&owner);
    thread.join();
    try std.testing.expectError(error.Closed, held.result);
    try std.testing.expectEqualStrings("test: the agent process ended", held.diag.info.?.message);

    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Closed, c.call("refused", null, .{ .owner = &owner }, a, &diag));
    try std.testing.expectEqualStrings("test: the agent process ended", diag.info.?.message);
    try std.testing.expectEqual(0, peer.refused_sent.load(.acquire));
    // Calls of other owners still run.
    try std.testing.expectEqualStrings("{\"n\":3}", (try c.call("echo", null, .{ .owner = &other }, a, null)).bytes);

    try c.notify("release", null, null);
    peer.released.waitUncancelable(io);
    try std.testing.expectEqual(0, peer.answers.load(.acquire));

    c.restoreOwner(&owner);
    try std.testing.expectEqualStrings("{\"n\":4}", (try c.call("echo", null, .{ .owner = &owner }, a, null)).bytes);
}

test "a call pending at a clean exit fails with the configured text and skips on_answer" {
    if (comptime skip) return error.SkipZigTest;
    var peer: Peer = .{};
    const c = try peer.start("codex", codex_config, "0");
    defer peer.close();

    var held: HeldCall = .{ .conn = c, .opts = .{ .on_answer = peer.onAnswer() } };
    const thread = try std.Thread.spawn(.{}, HeldCall.run, .{&held});
    peer.holding.waitUncancelable(io);
    try c.notify("exit", null, null);
    thread.join();
    try std.testing.expectError(error.Closed, held.result);
    try std.testing.expectEqual(types.ErrorKind.closed, held.diag.info.?.kind);
    try std.testing.expectEqualStrings("codex: the app-server was closed", held.diag.info.?.message);
    peer.exited.waitUncancelable(io);
    try std.testing.expectEqual(0, peer.answers.load(.acquire));
    // A clean exit stores no error: later calls fail with the configured text.
    var after_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer after_arena.deinit();
    var after: Diagnostics = .{};
    try std.testing.expectError(error.Closed, c.call("echo", null, .{}, after_arena.allocator(), &after));
    try std.testing.expectEqualStrings("codex: the app-server was closed", after.info.?.message);
}

test "a request's on_answer gets closed on exit, and later calls fail with the exit error" {
    if (comptime skip) return error.SkipZigTest;
    var peer: Peer = .{};
    const c = try peer.start("test", .{}, "3");
    defer peer.close();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    try c.request("hold", null, peer.onAnswer(), null);
    peer.holding.waitUncancelable(io);
    try c.notify("exit", null, null);
    peer.exited.waitUncancelable(io);
    try std.testing.expectEqual(1, peer.answers.load(.acquire));
    try std.testing.expectEqual(.closed, peer.last);

    var diag: Diagnostics = .{};
    try std.testing.expectError(error.Exit, c.call("echo", null, .{}, arena.allocator(), &diag));
    try std.testing.expectEqual(types.ErrorKind.exit, diag.info.?.kind);
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "exit status 3") != null);
}

test "a handler can answer through the stored connection from the first line the process writes" {
    if (comptime skip) return error.SkipZigTest;
    // Smoke test of the start order: storing the pointer before the reader
    // starts is what makes this safe, but the child takes far longer to
    // write than the old code took to store it, so it rarely failed before.
    // Sends ping before reading anything, then reports the answer it read.
    const script =
        \\printf '{"jsonrpc":"2.0","id":"q1","method":"ping"}\n'
        \\IFS= read -r l
        \\case "$l" in
        \\  '{"jsonrpc":"2.0","id":"q1","result":{"pong":true}}') printf '{"jsonrpc":"2.0","method":"released"}\n';;
        \\esac
        \\read -r l
    ;
    var peer: Peer = .{};
    _ = try peer.startScript("test", .{}, script, "");
    defer peer.close();
    try std.testing.expect(waitEvent(io, &peer.released, 5000));
}

test "a connection whose run failed is freed by destroy, whether the process started or not" {
    if (comptime skip) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var peer: Peer = .{};
    const handler: process_rpc.Handler = .{ .context = &peer, .request = Peer.request, .notification = Peer.notification, .exit = Peer.exit };
    {
        const c = try Connection.create(.{ .io = io, .gpa = gpa, .environ = std.testing.environ }, .{}, handler);
        defer c.destroy();
        try std.testing.expectError(error.NotFound, c.run(.{ .provider = "test", .argv = &.{"agent-that-does-not-exist"} }, null));
        c.stop(0);
    }
    // Both readers start and the waiter cannot (process.zig tests each
    // limit). The process stays until destroy, and a write after the
    // failure gets the closed error instead of reaching freed memory.
    {
        var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ, .concurrent_limit = .limited(2) });
        defer threaded.deinit();
        const c = try Connection.create(.{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ }, .{}, handler);
        defer c.destroy();
        try std.testing.expectError(error.Internal, c.run(.{ .provider = "test", .argv = &.{ "/bin/sh", "-c", "echo '{}'; echo err >&2; sleep 60" } }, null));
        try std.testing.expectError(error.Closed, c.notify("late", null, null));
        c.stop(0);
    }
}
