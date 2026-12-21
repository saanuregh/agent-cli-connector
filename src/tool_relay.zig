//! Host tools for agents that start their MCP servers themselves: the agent
//! runs a relay (the host's own executable, started with `address_env` and
//! `token_env` set), which connects to the session's `Listener` on loopback,
//! sends the token line, and then pumps newline-delimited JSON-RPC between
//! its standard input and output and the connection. Agents that take HTTP
//! MCP servers can instead send MCP Streamable HTTP requests to the same
//! listener (`tool_http.zig`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const Env = @import("runtime.zig").Env;
const TaskScope = @import("runtime.zig").TaskScope;
const getEnv = @import("providerkit.zig").getEnv;
/// The HTTP transport of the listener.
pub const tool_http = @import("tool_http.zig");
const log = std.log.scoped(.agent);

/// The listener's address, `127.0.0.1:<port>`.
pub const address_env = "AGENT_CLI_TOOLS";
/// The connection token, 64 lowercase hex characters.
pub const token_env = "AGENT_CLI_TOOLS_TOKEN";

const token_bytes = 32;
pub const token_len = token_bytes * 2;
/// How long a new connection may take to send its token line, or the head
/// of its first HTTP request.
const first_line_timeout_ms = 5_000;
/// The longest JSON-RPC line a connection may send, or HTTP request body;
/// a longer one closes it.
pub const max_line_bytes = 16 << 20;

// The relay ----------------------------------------------------------------

/// Runs the relay with the address and token from `env.environ` and returns
/// the process exit code: 0 once standard input ends (the agent went away),
/// 1 after a missing or invalid variable, a socket error, or the connection
/// closing, with one line on standard error (never the token).
pub fn run(env: Env) u8 {
    const io = env.io;
    const address_text = getEnv(env, address_env) orelse return fail(io, "{s} is not set", .{address_env});
    const address = net.IpAddress.parseLiteral(address_text) catch
        return fail(io, "{s} is not an address with a port: \"{s}\"", .{ address_env, address_text });
    if (!isLoopback(address)) return fail(io, "{s} is not a loopback address: \"{s}\"", .{ address_env, address_text });
    const token = getEnv(env, token_env) orelse return fail(io, "{s} is not set", .{token_env});
    if (!isToken(token)) return fail(io, "{s} is not {d} lowercase hex characters", .{ token_env, token_len });

    const stream = address.connect(io, .{ .mode = .stream }) catch |e|
        return fail(io, "connect to {f}: {t}", .{ address, e });
    defer stream.close(io);
    var token_line: [token_len + 1]u8 = undefined;
    @memcpy(token_line[0..token_len], token);
    token_line[token_len] = '\n';
    var out = stream.writer(io, &.{});
    out.interface.writeAll(&token_line) catch return fail(io, "send the token: {t}", .{out.err orelse error.WriteFailed});

    const Ended = union(enum) { ended: Pump };
    var results: [2]Ended = undefined;
    var select: Io.Select(Ended) = .init(io, &results);
    defer select.cancelDiscard();
    select.concurrent(.ended, pumpStdin, .{ io, stream }) catch return fail(io, "cannot start the relay tasks", .{});
    select.concurrent(.ended, pumpSocket, .{ io, stream }) catch return fail(io, "cannot start the relay tasks", .{});
    const ended = (select.await() catch return 1).ended;
    return switch (ended) {
        .stdin_ended => 0,
        .stdin_failed => fail(io, "read standard input: failed", .{}),
        .stdout_failed => fail(io, "write standard output: failed", .{}),
        .socket_closed => fail(io, "the connection closed", .{}),
        .socket_failed => |e| fail(io, "connection: {t}", .{e}),
    };
}

/// How a pump ended.
const Pump = union(enum) {
    stdin_ended,
    stdin_failed,
    stdout_failed,
    socket_closed,
    socket_failed: anyerror,
};

fn pumpStdin(io: Io, stream: net.Stream) Pump {
    var in_buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buf);
    var out = stream.writer(io, &.{});
    while (true) {
        const data = in.interface.peekGreedy(1) catch |e| return switch (e) {
            error.EndOfStream => .stdin_ended,
            error.ReadFailed => .stdin_failed,
        };
        out.interface.writeAll(data) catch return .{ .socket_failed = out.err orelse error.WriteFailed };
        in.interface.toss(data.len);
    }
}

fn pumpSocket(io: Io, stream: net.Stream) Pump {
    var in_buf: [64 * 1024]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    var out = Io.File.stdout().writerStreaming(io, &.{});
    while (true) {
        const data = in.interface.peekGreedy(1) catch |e| return switch (e) {
            error.EndOfStream => .socket_closed,
            error.ReadFailed => .{ .socket_failed = in.err orelse error.ReadFailed },
        };
        out.interface.writeAll(data) catch return .stdout_failed;
        in.interface.toss(data.len);
    }
}

/// Writes one line to standard error and returns exit code 1.
fn fail(io: Io, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("agent-cli-connector tool relay: " ++ fmt ++ "\n", args) catch {};
    w.interface.flush() catch {};
    return 1;
}

fn isLoopback(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| a.isLoopBack(),
    };
}

fn isToken(text: []const u8) bool {
    if (text.len != token_len) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

// The process default ------------------------------------------------------

var default_command: []const []const u8 = &.{};
var executable_path: [std.fs.max_path_bytes]u8 = undefined;
var executable_argv: [1][]const u8 = undefined;

/// Sets the relay command used by sessions that do not name their own.
/// `argv` must outlive every session. Not synchronized: call it once, before
/// any session starts, as `main` does.
pub fn setDefaultCommand(argv: []const []const u8) void {
    default_command = argv;
}

/// The relay command set by `setDefaultCommand` or `main`; empty when none.
pub fn defaultCommand() []const []const u8 {
    return default_command;
}

/// The relay entry, called first in a host's `main`. When `address_env` is
/// set (not empty), runs the relay and returns its exit code, which the
/// caller exits with. Otherwise returns null, after making the running
/// executable the default relay command when `make_default` is true. Not
/// synchronized: call it before any session starts.
pub fn main(env: Env, make_default: bool) ?u8 {
    const address = getEnv(env, address_env) orelse "";
    if (address.len > 0) return run(env);
    if (make_default) {
        if (std.process.executablePath(env.io, &executable_path)) |n| {
            executable_argv = .{executable_path[0..n]};
            setDefaultCommand(&executable_argv);
        } else |e| log.warn("tool relay: cannot find the running executable: {t}", .{e});
    }
    return null;
}

// The listener ---------------------------------------------------------------

/// Answers one JSON-RPC message, a line from a relay or an HTTP request
/// body. `a` is freed after the answer is written; `connection` numbers the
/// connection (1, 2, ...), relay and HTTP alike. Returns the answer, one line
/// without a newline, or null when there is nothing to write. A relay line
/// runs on its own task, concurrently with other lines; HTTP requests run
/// one at a time on their connection's task. It is canceled when its
/// connection or the listener closes, and must not close the listener.
pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (context: *anyopaque, a: Allocator, connection: u64, line: []const u8) ?[]const u8,
};

/// Accepts relay and HTTP connections on `127.0.0.1:<port>` for one
/// session. A connection whose first line is neither exactly the token nor
/// the start of an HTTP request, or whose token line or first request head
/// comes later than a few seconds, is closed.
pub const Listener = struct {
    env: Env,
    handler: Handler,
    server: net.Server,
    token_hex: [token_len]u8,
    first_line_timeout_ms: i64,
    /// The accept task, the connection tasks, and through those the request
    /// tasks.
    tasks: TaskScope = .{},
    connections: std.atomic.Value(u64) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),

    pub fn start(env: Env, handler: Handler) !*Listener {
        return startWithTimeout(env, handler, first_line_timeout_ms);
    }

    /// `start` with another limit for the first line or request head, for
    /// tests.
    pub fn startWithTimeout(env: Env, handler: Handler, timeout_ms: i64) !*Listener {
        const io = env.io;
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try address.listen(io, .{});
        errdefer server.deinit(io);
        const l = try env.gpa.create(Listener);
        errdefer env.gpa.destroy(l);
        var random: [token_bytes]u8 = undefined;
        io.random(&random);
        l.* = .{
            .env = env,
            .handler = handler,
            .server = server,
            .token_hex = std.fmt.bytesToHex(random, .lower),
            .first_line_timeout_ms = timeout_ms,
        };
        try l.tasks.concurrent(io, acceptLoop, .{l});
        return l;
    }

    pub fn port(l: *const Listener) u16 {
        return l.server.socket.address.getPort();
    }

    /// 64 lowercase hex characters.
    pub fn token(l: *const Listener) []const u8 {
        return &l.token_hex;
    }

    /// Stops accepting, closes every connection (its relay sees the end of
    /// the stream and exits), and waits for every task. Idempotent.
    pub fn close(l: *Listener) void {
        const io = l.env.io;
        l.tasks.close(io);
        if (!l.closed.swap(true, .acq_rel)) l.server.deinit(io);
    }

    pub fn destroy(l: *Listener) void {
        l.close();
        l.env.gpa.destroy(l);
    }

    fn acceptLoop(l: *Listener) void {
        const io = l.env.io;
        while (true) {
            const stream = l.server.accept(io) catch |e| switch (e) {
                error.Canceled, error.SocketNotListening => return,
                error.ConnectionAborted, error.WouldBlock => continue,
                else => {
                    log.warn("tool relay listener: accept: {t}", .{e});
                    io.sleep(.fromMilliseconds(100), .awake) catch return;
                    continue;
                },
            };
            const c = l.env.gpa.create(Connection) catch {
                stream.close(io);
                continue;
            };
            c.* = .{ .listener = l, .stream = stream };
            l.tasks.concurrent(io, Connection.serve, .{c}) catch {
                stream.close(io);
                l.env.gpa.destroy(c);
            };
        }
    }

    fn isTokenLine(l: *const Listener, line: []const u8) bool {
        if (line.len != token_len + 1) return false;
        var expected: [token_len + 1]u8 = undefined;
        @memcpy(expected[0..token_len], &l.token_hex);
        expected[token_len] = '\n';
        return std.crypto.timing_safe.eql([token_len + 1]u8, line[0 .. token_len + 1].*, expected);
    }
};

const Connection = struct {
    listener: *Listener,
    stream: net.Stream,
    number: u64 = 0,
    /// One task per request line.
    requests: TaskScope = .{},
    /// Also the longest HTTP request head (`std.http.Server.init`).
    read_buf: [64 * 1024]u8 = undefined,
    write_mutex: Io.Mutex = .init,
    write_buf: [4096]u8 = undefined,

    fn serve(c: *Connection) void {
        const l = c.listener;
        const io = l.env.io;
        defer {
            // Ends the relay at once; answers still being made fail to write.
            c.stream.shutdown(io, .both) catch {};
            c.requests.close(io);
            c.stream.close(io);
            l.env.gpa.destroy(c);
        }
        var in = c.stream.reader(io, &c.read_buf);
        const r = &in.interface;

        var deadline = io.concurrent(closeAfter, .{ io, c.stream, l.first_line_timeout_ms }) catch return;
        defer _ = deadline.cancel(io);
        const line = r.peekDelimiterInclusive('\n') catch return;
        if (l.isTokenLine(line)) {
            if (deadline.cancel(io)) return;
            r.toss(line.len);
            c.number = l.connections.fetchAdd(1, .monotonic) + 1;
            c.serveRelay(r);
        } else if (tool_http.isRequestLine(line)) {
            // The line stays in the buffer: it starts the first request,
            // and the deadline runs until its whole head arrived.
            var out = c.stream.writer(io, &c.write_buf);
            tool_http.serve(l, &c.number, r, &out.interface, &deadline);
        }
    }

    /// Shuts the connection down after `ms`, unless canceled first. Returns
    /// whether it did.
    fn closeAfter(io: Io, stream: net.Stream, ms: i64) bool {
        io.sleep(.fromMilliseconds(ms), .awake) catch return false;
        stream.shutdown(io, .both) catch {};
        return true;
    }

    /// Hands each line to the handler on its own task until the stream ends
    /// or a line is too long.
    fn serveRelay(c: *Connection, r: *Io.Reader) void {
        const gpa = c.listener.env.gpa;
        var line: Io.Writer.Allocating = .init(gpa);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            // One byte over the limit tells a line of exactly the limit from
            // a longer one.
            _ = r.streamDelimiterLimit(&line.writer, '\n', .limited(max_line_bytes + 1)) catch |e| switch (e) {
                error.StreamTooLong => {
                    log.warn("tool relay connection {d}: a line over {d} bytes, closing", .{ c.number, max_line_bytes });
                    return;
                },
                error.ReadFailed, error.WriteFailed => return,
            };
            // Without a delimiter in the buffer, the stream ended.
            const end = r.seek == r.end;
            if (!end) r.toss(1);
            const l = std.mem.trimEnd(u8, line.written(), "\r");
            if (std.mem.trim(u8, l, " \t").len > 0) c.startRequest(l);
            if (end) return;
        }
    }

    fn startRequest(c: *Connection, line: []const u8) void {
        const io = c.listener.env.io;
        const gpa = c.listener.env.gpa;
        const copy = gpa.dupe(u8, line) catch return;
        c.requests.concurrent(io, answer, .{ c, copy }) catch |e| switch (e) {
            // Without a free thread the line is answered on this one.
            error.ConcurrencyUnavailable => answer(c, copy),
            error.Closed => gpa.free(copy),
        };
    }

    /// Runs the handler for `line` (owned, freed here) and writes its answer.
    fn answer(c: *Connection, line: []u8) void {
        const l = c.listener;
        const io = l.env.io;
        defer l.env.gpa.free(line);
        var arena: std.heap.ArenaAllocator = .init(l.env.gpa);
        defer arena.deinit();
        const reply = l.handler.handle(l.handler.context, arena.allocator(), c.number, line) orelse return;
        c.write_mutex.lockUncancelable(io);
        defer c.write_mutex.unlock(io);
        var out = c.stream.writer(io, &c.write_buf);
        const w = &out.interface;
        w.writeAll(reply) catch return;
        w.writeByte('\n') catch return;
        w.flush() catch return;
    }
};
