//! Tests of `tool_relay.zig` and `tool_http.zig`: the relay process
//! against a listener, the listener's token check, and its HTTP answers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const Env = @import("runtime.zig").Env;
const tool_relay = @import("tool_relay.zig");
const Handler = tool_relay.Handler;
const Listener = tool_relay.Listener;
const address_env = tool_relay.address_env;
const token_env = tool_relay.token_env;
const main = tool_relay.main;
const setDefaultCommand = tool_relay.setDefaultCommand;
const defaultCommand = tool_relay.defaultCommand;

const testing = std.testing;

fn skipOnWindows() !void {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
}

fn testEnv(threaded: *Io.Threaded) Env {
    return .{ .io = threaded.io(), .gpa = testing.allocator, .environ = .empty };
}

/// Echoes each line with its connection number. A line naming `notify` gets
/// no answer; `wait` is answered only after a `go` line arrived.
const Recorder = struct {
    io: Io,
    go: Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn handler(r: *Recorder) Handler {
        return .{ .context = r, .handle = handle };
    }

    fn handle(context: *anyopaque, a: Allocator, connection: u64, line: []const u8) ?[]const u8 {
        const r: *Recorder = @ptrCast(@alignCast(context));
        _ = r.calls.fetchAdd(1, .monotonic);
        if (std.mem.indexOf(u8, line, "\"go\"") != null) r.go.set(r.io);
        if (std.mem.indexOf(u8, line, "\"wait\"") != null) r.go.waitTimeout(r.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch {};
        if (std.mem.indexOf(u8, line, "\"notify\"") != null) return null;
        return std.fmt.allocPrint(a, "{{\"connection\":{d},\"echo\":{s}}}", .{ connection, line }) catch null;
    }
};

/// The test relay executable, started with pipes.
const Relay = struct {
    io: Io,
    child: std.process.Child,
    out_buf: [4096]u8 = undefined,
    out: Io.File.Reader = undefined,

    /// Starts the relay with `address` and `token`; null leaves a variable unset.
    fn start(r: *Relay, io: Io, address: ?[]const u8, tok: ?[]const u8) !void {
        var environ: std.process.Environ.Map = .init(testing.allocator);
        defer environ.deinit();
        if (address) |v| try environ.put(address_env, v);
        if (tok) |v| try environ.put(token_env, v);
        r.* = .{ .io = io, .child = try std.process.spawn(io, .{
            .argv = &.{@import("build_options").tool_relay_path},
            .environ_map = &environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) };
        r.out = r.child.stdout.?.readerStreaming(io, &r.out_buf);
    }

    fn startFor(r: *Relay, io: Io, l: *const Listener, tok: []const u8) !void {
        var buf: [32]u8 = undefined;
        try r.start(io, try std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{l.port()}), tok);
    }

    fn send(r: *Relay, line: []const u8) !void {
        var w = r.child.stdin.?.writerStreaming(r.io, &.{});
        try w.interface.writeAll(line);
        try w.interface.writeAll("\n");
    }

    fn expectLine(r: *Relay, expected: []const u8) !void {
        const line = try r.out.interface.takeDelimiterInclusive('\n');
        try testing.expectEqualStrings(expected, line[0 .. line.len - 1]);
    }

    fn closeStdin(r: *Relay) void {
        r.child.stdin.?.close(r.io);
        r.child.stdin = null;
    }

    /// Waits for the exit; returns the exit code and standard error.
    fn finish(r: *Relay) !struct { u8, []u8 } {
        var buf: [4096]u8 = undefined;
        var err = r.child.stderr.?.readerStreaming(r.io, &buf);
        const stderr = try err.interface.allocRemaining(testing.allocator, .limited(64 * 1024));
        errdefer testing.allocator.free(stderr);
        const term = try r.child.wait(r.io);
        try testing.expect(term == .exited);
        return .{ term.exited, stderr };
    }

    fn deinit(r: *Relay) void {
        if (r.child.id != null) r.child.kill(r.io);
    }
};

/// Reads from a raw connection until it ends; fails if data arrives.
fn expectClosed(io: Io, stream: net.Stream) !void {
    var buf: [256]u8 = undefined;
    var in = stream.reader(io, &buf);
    if (in.interface.peekGreedy(1)) |_| return error.TestUnexpectedData else |_| {}
}

test "tool relay: a line reaches the handler and its answer comes back; stdin end exits 0" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.start(testEnv(&threaded), recorder.handler());
    defer l.destroy();

    var relay: Relay = undefined;
    try relay.startFor(io, l, l.token());
    defer relay.deinit();
    try relay.send("{\"id\":1,\"method\":\"ping\"}");
    try relay.expectLine("{\"connection\":1,\"echo\":{\"id\":1,\"method\":\"ping\"}}");
    try relay.send("{\"method\":\"notify\"}");
    try relay.send("{\"id\":2,\"method\":\"ping\"}");
    try relay.expectLine("{\"connection\":1,\"echo\":{\"id\":2,\"method\":\"ping\"}}");
    relay.closeStdin();
    const code, const stderr = try relay.finish();
    defer testing.allocator.free(stderr);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("", stderr);
    try testing.expectEqual(@as(u32, 3), recorder.calls.load(.monotonic));
}

test "tool relay: closing the listener ends a connected relay with 1" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.start(testEnv(&threaded), recorder.handler());
    defer l.destroy();

    var relay: Relay = undefined;
    try relay.startFor(io, l, l.token());
    defer relay.deinit();
    try relay.send("{\"id\":1,\"method\":\"ping\"}");
    try relay.expectLine("{\"connection\":1,\"echo\":{\"id\":1,\"method\":\"ping\"}}");
    // A call still waiting is canceled by the close.
    try relay.send("{\"id\":2,\"method\":\"wait\"}");
    l.close();
    const code, const stderr = try relay.finish();
    defer testing.allocator.free(stderr);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expect(std.mem.indexOf(u8, stderr, "closed") != null);
    try testing.expect(std.mem.indexOf(u8, stderr, l.token()) == null);
}

test "tool relay: a wrong token, a late first line, and bad settings are refused" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.startWithTimeout(testEnv(&threaded), recorder.handler(), 100);
    defer l.destroy();

    // A relay with another token is disconnected and exits 1.
    var wrong: Relay = undefined;
    const zeros: [tool_relay.token_len]u8 = @splat('0');
    try wrong.startFor(io, l, &zeros);
    defer wrong.deinit();
    try wrong.send("{\"id\":1,\"method\":\"ping\"}");
    const code, const stderr = try wrong.finish();
    defer testing.allocator.free(stderr);
    try testing.expectEqual(@as(u8, 1), code);

    const address: net.IpAddress = .{ .ip4 = .loopback(l.port()) };
    // Another first line: neither the token nor an HTTP request.
    const other = try address.connect(io, .{ .mode = .stream });
    defer other.close(io);
    var w = other.writer(io, &.{});
    try w.interface.writeAll("HELLO / HTTP/1.1\r\n");
    try expectClosed(io, other);
    // The right token, after the first-line timeout.
    const late = try address.connect(io, .{ .mode = .stream });
    defer late.close(io);
    try io.sleep(.fromMilliseconds(300), .awake);
    var lw = late.writer(io, &.{});
    lw.interface.writeAll(l.token()) catch {};
    lw.interface.writeAll("\n{\"id\":1,\"method\":\"ping\"}\n") catch {};
    try expectClosed(io, late);
    try testing.expectEqual(@as(u32, 0), recorder.calls.load(.monotonic));

    // Settings the relay cannot use.
    var buf: [32]u8 = undefined;
    const good_address = try std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{l.port()});
    const cases = [_]struct { ?[]const u8, ?[]const u8, u8 }{
        .{ null, null, 2 },
        .{ "nope", l.token(), 1 },
        .{ "10.0.0.1:80", l.token(), 1 },
        .{ good_address, null, 1 },
        .{ good_address, "ABC", 1 },
    };
    for (cases) |case| {
        var relay: Relay = undefined;
        try relay.start(io, case[0], case[1]);
        defer relay.deinit();
        const c, const e = try relay.finish();
        defer testing.allocator.free(e);
        try testing.expectEqual(case[2], c);
        try testing.expect(std.mem.indexOf(u8, e, l.token()) == null);
    }
}

test "tool relay: connections and their requests run concurrently" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.start(testEnv(&threaded), recorder.handler());
    defer l.destroy();

    var first: Relay = undefined;
    try first.startFor(io, l, l.token());
    defer first.deinit();
    try first.send("{\"id\":1,\"method\":\"ping\"}");
    try first.expectLine("{\"connection\":1,\"echo\":{\"id\":1,\"method\":\"ping\"}}");
    // Waits for `go` from the second connection.
    try first.send("{\"id\":2,\"method\":\"wait\"}");
    // Answered on the first connection while `wait` runs.
    try first.send("{\"id\":3,\"method\":\"ping\"}");
    try first.expectLine("{\"connection\":1,\"echo\":{\"id\":3,\"method\":\"ping\"}}");

    var second: Relay = undefined;
    try second.startFor(io, l, l.token());
    defer second.deinit();
    try second.send("{\"id\":1,\"method\":\"go\"}");
    try second.expectLine("{\"connection\":2,\"echo\":{\"id\":1,\"method\":\"go\"}}");
    try first.expectLine("{\"connection\":1,\"echo\":{\"id\":2,\"method\":\"wait\"}}");

    for ([_]*Relay{ &first, &second }) |relay| {
        relay.closeStdin();
        const code, const stderr = try relay.finish();
        defer testing.allocator.free(stderr);
        try testing.expectEqual(@as(u8, 0), code);
    }
}

test "tool relay main: null outside a relay; sets the default only when asked" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    defer setDefaultCommand(&.{});
    setDefaultCommand(&.{});
    try testing.expectEqual(@as(?u8, null), main(testEnv(&threaded), false));
    try testing.expectEqual(@as(usize, 0), defaultCommand().len);
    try testing.expectEqual(@as(?u8, null), main(testEnv(&threaded), true));
    try testing.expectEqual(@as(usize, 1), defaultCommand().len);
    try testing.expect(std.fs.path.isAbsolute(defaultCommand()[0]));
}

// HTTP ---------------------------------------------------------------------------

/// A raw HTTP client on one connection.
const Client = struct {
    io: Io,
    stream: net.Stream,
    in_buf: [64 * 1024]u8 = undefined,
    in: net.Stream.Reader = undefined,

    const Response = struct { status: u16, head: []const u8, body: []const u8 };

    fn open(c: *Client, io: Io, l: *const Listener) !void {
        const address: net.IpAddress = .{ .ip4 = .loopback(l.port()) };
        c.* = .{ .io = io, .stream = try address.connect(io, .{ .mode = .stream }) };
        c.in = c.stream.reader(io, &c.in_buf);
    }

    fn close(c: *Client) void {
        c.stream.close(c.io);
    }

    fn send(c: *Client, text: []const u8) !void {
        var w = c.stream.writer(c.io, &.{});
        try w.interface.writeAll(text);
    }

    /// Reads one response; its head (without the status line) and body
    /// are allocated in `a`.
    fn response(c: *Client, a: Allocator) !Response {
        const r = &c.in.interface;
        const status_line = try r.takeDelimiterInclusive('\n');
        try testing.expect(std.mem.startsWith(u8, status_line, "HTTP/1.1 "));
        const status = try std.fmt.parseInt(u16, status_line[9..12], 10);
        var head: std.ArrayList(u8) = .empty;
        var length: usize = 0;
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            try head.appendSlice(a, line);
            const prefix = "content-length: ";
            if (std.ascii.startsWithIgnoreCase(line, prefix))
                length = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, line[prefix.len..], "\r\n"), 10);
        }
        return .{ .status = status, .head = head.items, .body = try r.readAlloc(a, length) };
    }

    /// Sends a POST to /mcp with `extra` header lines and `body`, and reads
    /// the response.
    fn post(c: *Client, a: Allocator, l: *const Listener, extra: []const u8, body: []const u8) !Response {
        try c.send(try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ l.token(), extra, body.len, body }));
        return c.response(a);
    }

    /// Fails unless the server closes the connection without sending more.
    fn expectEnd(c: *Client) !void {
        if (c.in.interface.peekGreedy(1)) |_| return error.TestUnexpectedData else |_| {}
    }
};

test "tool relay http: refusals close the connection without reaching the handler" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.start(testEnv(&threaded), recorder.handler());
    defer l.destroy();

    const bearer = try std.fmt.allocPrint(a, "Authorization: Bearer {s}\r\n", .{l.token()});
    const zeros: [tool_relay.token_len]u8 = @splat('0');
    const cases = [_]struct { []const u8, u16, []const u8 }{
        .{ try std.fmt.allocPrint(a, "POST /other HTTP/1.1\r\n{s}Content-Length: 2\r\n\r\n{{}}", .{bearer}), 404, "" },
        .{ "POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}", 401, "www-authenticate: Bearer" },
        .{ "POST /mcp HTTP/1.1\r\nAuthorization: Bearer " ++ zeros ++ "\r\nContent-Length: 2\r\n\r\n{}", 401, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nAuthorization: Basic {s}\r\nContent-Length: 2\r\n\r\n{{}}", .{l.token()}), 401, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}{s}Content-Length: 2\r\n\r\n{{}}", .{ bearer, bearer }), 401, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}Origin: http://evil.example\r\nContent-Length: 2\r\n\r\n{{}}", .{bearer}), 403, "" },
        .{ try std.fmt.allocPrint(a, "GET /mcp HTTP/1.1\r\n{s}Accept: text/event-stream\r\n\r\n", .{bearer}), 405, "allow: POST" },
        .{ try std.fmt.allocPrint(a, "DELETE /mcp HTTP/1.1\r\n{s}\r\n", .{bearer}), 405, "allow: POST" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}MCP-Protocol-Version: 1999-01-01\r\nContent-Length: 2\r\n\r\n{{}}", .{bearer}), 400, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}Content-Length: {d}\r\n\r\n", .{ bearer, tool_relay.max_line_bytes + 1 }), 413, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}Expect: 100-continue\r\nContent-Length: {d}\r\n\r\n", .{ bearer, tool_relay.max_line_bytes + 1 }), 413, "" },
        .{ try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\n{s}Expect: something\r\nContent-Length: 2\r\n\r\n{{}}", .{bearer}), 417, "" },
    };
    for (cases) |case| {
        errdefer std.debug.print("request: {s}\n", .{case[0]});
        var c: Client = undefined;
        try c.open(io, l);
        defer c.close();
        try c.send(case[0]);
        const res = try c.response(a);
        try testing.expectEqual(case[1], res.status);
        try testing.expect(std.mem.indexOf(u8, res.head, "connection: close") != null);
        try testing.expect(std.mem.indexOf(u8, res.head, case[2]) != null);
        try c.expectEnd();
    }
    try testing.expectEqual(@as(u32, 0), recorder.calls.load(.monotonic));
}

test "tool relay http: posts reach the handler on a keep-alive connection, beside a relay connection" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recorder: Recorder = .{ .io = io };
    // Authenticated connections may idle past the first-request limit.
    const l = try Listener.startWithTimeout(testEnv(&threaded), recorder.handler(), 100);
    defer l.destroy();

    // A relay's token line still works on the same listener: connection 1.
    const address: net.IpAddress = .{ .ip4 = .loopback(l.port()) };
    const raw = try address.connect(io, .{ .mode = .stream });
    defer raw.close(io);
    var raw_out = raw.writer(io, &.{});
    try raw_out.interface.writeAll(try std.fmt.allocPrint(a, "{s}\n{{\"id\":1,\"method\":\"ping\"}}\n", .{l.token()}));
    var raw_buf: [1024]u8 = undefined;
    var raw_in = raw.reader(io, &raw_buf);
    try testing.expectEqualStrings("{\"connection\":1,\"echo\":{\"id\":1,\"method\":\"ping\"}}\n", try raw_in.interface.takeDelimiterInclusive('\n'));

    var c: Client = undefined;
    try c.open(io, l);
    defer c.close();
    const call = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{}}}";
    var res = try c.post(a, l, "MCP-Protocol-Version: 2025-06-18\r\nAccept: application/json, text/event-stream\r\n", call);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expect(std.mem.indexOf(u8, res.head, "content-type: application/json") != null);
    try testing.expect(std.mem.indexOf(u8, res.head, "connection: close") == null);
    try testing.expect(std.ascii.findIgnoreCase(res.head, "mcp-session-id") == null);
    try testing.expectEqualStrings("{\"connection\":2,\"echo\":" ++ call ++ "}", res.body);

    // A notification is accepted without a body.
    res = try c.post(a, l, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notify\"}");
    try testing.expectEqual(@as(u16, 202), res.status);
    try testing.expectEqualStrings("", res.body);

    // A body that is not JSON: 400 with the handler's answer.
    res = try c.post(a, l, "", "not json");
    try testing.expectEqual(@as(u16, 400), res.status);
    try testing.expectEqualStrings("{\"connection\":2,\"echo\":not json}", res.body);

    // Idle past the limit, then `Expect: 100-continue`.
    try io.sleep(.fromMilliseconds(300), .awake);
    const ping = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}";
    try c.send(try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nAuthorization: Bearer {s}\r\nExpect: 100-continue\r\nContent-Length: {d}\r\n\r\n", .{ l.token(), ping.len }));
    try testing.expectEqual(@as(u16, 100), (try c.response(a)).status);
    try c.send(ping);
    res = try c.response(a);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("{\"connection\":2,\"echo\":" ++ ping ++ "}", res.body);

    // A chunked body, and `Connection: close`.
    try c.send(try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nAuthorization: Bearer {s}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ l.token(), ping.len, ping }));
    res = try c.response(a);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expect(std.mem.indexOf(u8, res.head, "connection: close") != null);
    try c.expectEnd();
    try testing.expectEqual(@as(u32, 6), recorder.calls.load(.monotonic));
}

test "tool relay http: a request head that trickles in past the limit closes the connection" {
    try skipOnWindows();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var recorder: Recorder = .{ .io = io };
    const l = try Listener.startWithTimeout(testEnv(&threaded), recorder.handler(), 100);
    defer l.destroy();

    var c: Client = undefined;
    try c.open(io, l);
    defer c.close();
    try c.send("POST /mcp HTTP/1.1\r\n");
    try io.sleep(.fromMilliseconds(50), .awake);
    try c.send("Authorization: Bearer ");
    try io.sleep(.fromMilliseconds(250), .awake);
    var tail: [256]u8 = undefined;
    c.send(try std.fmt.bufPrint(&tail, "{s}\r\nContent-Length: 2\r\n\r\n{{}}", .{l.token()})) catch {};
    try c.expectEnd();
    try testing.expectEqual(@as(u32, 0), recorder.calls.load(.monotonic));
}
