//! The client terminals of protocol version 1: `terminal/create`,
//! `output`, `wait_for_exit`, `kill`, and `release`.
//!
//! A command runs as `command_prefix ++ [command] ++ args`, never through a
//! shell, in its own process group, with the agent's launch environment
//! plus the request's `env`, in a directory inside the session's roots.
//! Both output pipes feed one buffer that keeps the last `outputByteLimit`
//! bytes (at most `max_output_bytes`), cut on a UTF-8 boundary. Output also
//! streams onto the tool call that shows the terminal. A terminal lives
//! until it is released or the session closes, which kills every process
//! group left.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const kit = agent.providerkit;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Value = std.json.Value;
const log = std.log.scoped(.agent);

const client_fs = @import("client_fs.zig");
const Outcome = client_fs.Outcome;
const launch = @import("launch.zig");
const translate_tools = @import("translate_tools.zig");
const AcpSession = @import("session.zig").AcpSession;

/// The most output a terminal keeps, whatever `outputByteLimit` asks.
pub const max_output_bytes = 4 << 20;
/// How long kill and release wait after SIGTERM before SIGKILL.
const term_grace_ms = 2000;
/// How long the output may keep arriving after the command exited, from
/// descendants that hold the pipe open.
const drain_grace_ms = 2000;

pub const Method = enum {
    @"terminal/create",
    @"terminal/output",
    @"terminal/wait_for_exit",
    @"terminal/kill",
    @"terminal/release",
};

/// The session's terminals.
pub const Terminals = struct {
    mutex: Io.Mutex = .init,
    list: std.ArrayList(*Terminal) = .empty,
    created: u32 = 0,
    /// The session closed: no terminal starts anymore.
    closed: bool = false,
};

const Terminal = struct {
    acp: *AcpSession,
    id: []u8,
    /// The session's list holds one reference, and each request using the
    /// terminal one more.
    refs: std.atomic.Value(u32) = .init(1),
    child: std.process.Child,
    pid: std.process.Child.Id,
    pipe: Io.File,

    mutex: Io.Mutex = .init,
    output: std.ArrayList(u8) = .empty,
    limit: usize,
    truncated: bool = false,
    /// The start of a character not yet streamed, cut by a read.
    carry: [4]u8 = undefined,
    carry_len: usize = 0,

    /// Written once by the waiter, under `mutex`.
    term: ?std.process.Child.Term = null,
    reaped: bool = false,
    /// Set once the command exited and its output was read.
    exited: Io.Event = .unset,
    read_done: Io.Event = .unset,
    reader: Io.Future(void) = undefined,
    waiter: Io.Future(void) = undefined,

    fn io(t: *Terminal) Io {
        return t.acp.io;
    }

    fn unref(t: *Terminal) void {
        if (t.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = t.acp.gpa;
        t.pipe.close(t.io());
        t.output.deinit(gpa);
        gpa.free(t.id);
        gpa.destroy(t);
    }

    fn readOutput(t: *Terminal) void {
        defer t.read_done.set(t.io());
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            const n = t.pipe.readStreaming(t.io(), &.{&buf}) catch |e| switch (e) {
                error.EndOfStream, error.Canceled => return,
                else => return log.warn("acp: reading terminal {s} failed: {t}", .{ t.id, e }),
            };
            t.take(buf[0..n]);
        }
    }

    /// Keeps `bytes` in the bounded buffer and streams them.
    fn take(t: *Terminal, bytes: []const u8) void {
        const gpa = t.acp.gpa;
        {
            t.mutex.lockUncancelable(t.io());
            defer t.mutex.unlock(t.io());
            t.output.appendSlice(gpa, bytes) catch {
                log.err("acp: out of memory: output of terminal {s} lost", .{t.id});
                t.truncated = true;
            };
            if (t.output.items.len > t.limit) {
                var cut = t.output.items.len - t.limit;
                while (cut < t.output.items.len and t.output.items[cut] & 0xC0 == 0x80) cut += 1;
                t.output.replaceRangeAssumeCapacity(0, cut, &.{});
                t.truncated = true;
            }
        }
        t.stream(bytes);
    }

    /// Sends `bytes` as tool output, holding back a character a read cut.
    fn stream(t: *Terminal, bytes: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(t.acp.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const joined = std.mem.concat(a, u8, &.{ t.carry[0..t.carry_len], bytes }) catch
            return log.err("acp: out of memory: streamed output of terminal {s} lost", .{t.id});
        const whole = completePrefix(joined);
        t.carry_len = joined.len - whole;
        @memcpy(t.carry[0..t.carry_len], joined[whole..]);
        if (whole == 0) return;
        const text = validText(a, joined[0..whole]) catch return log.err("acp: out of memory: streamed output of terminal {s} lost", .{t.id});
        const acp = t.acp;
        acp.lock();
        defer acp.unlock();
        var out: std.ArrayList(agent.types.Event.Payload) = .empty;
        translate_tools.terminalOutput(a, &acp.translator, &out, t.id, text) catch
            return log.err("acp: out of memory: streamed output of terminal {s} lost", .{t.id});
        acp.emitLocked(out.items, null);
    }

    fn waitExit(t: *Terminal) void {
        const io_ = t.io();
        const term = t.child.wait(io_) catch |e| blk: {
            log.warn("acp: waiting for terminal {s} failed: {t}", .{ t.id, e });
            break :blk null;
        };
        t.mutex.lockUncancelable(io_);
        t.term = term;
        t.reaped = true;
        t.mutex.unlock(io_);
        _ = kit.waitEvent(io_, &t.read_done, drain_grace_ms);
        t.reader.cancel(io_);
        t.exited.set(io_);
    }

    /// Signals the process group while the command runs: SIGTERM, then
    /// SIGKILL after `grace_ms` (at once when zero). Returns once it
    /// exited. A group whose leader exited is not signalled, since its ID
    /// may name another process by then.
    fn stop(t: *Terminal, grace_ms: i64) void {
        if (grace_ms > 0 and !t.exited.isSet()) {
            signal(t, .terminate);
            if (kit.waitEvent(t.io(), &t.exited, grace_ms)) return;
        }
        if (!t.exited.isSet()) signal(t, .kill);
        t.exited.waitUncancelable(t.io());
    }

    fn signal(t: *Terminal, how: enum { terminate, kill }) void {
        if (comptime builtin.os.tag == .windows) return;
        const sig: std.posix.SIG = switch (how) {
            .terminate => .TERM,
            .kill => .KILL,
        };
        t.mutex.lockUncancelable(t.io());
        defer t.mutex.unlock(t.io());
        if (t.reaped) return;
        std.posix.kill(-t.pid, sig) catch |e| switch (e) {
            error.ProcessNotFound => {},
            else => log.warn("acp: signalling terminal {s} failed: {t}", .{ t.id, e }),
        };
    }
};

/// Answers one terminal request. `error.Canceled` means the session
/// closed while `wait_for_exit` waited.
pub fn serve(acp: *AcpSession, a: Allocator, method: Method, params: JsonView) (Allocator.Error || Io.Cancelable)!Outcome {
    if (comptime builtin.os.tag == .windows) return failure(a, client_fs.internal_error, "terminals are not supported on Windows", .{});
    if (method == .@"terminal/create") return create(acp, a, params);
    const id = params.str("terminalId");
    const t = find(acp, id) orelse return failure(a, client_fs.invalid_params, "unknown terminal \"{s}\"", .{id});
    defer t.unref();
    switch (method) {
        .@"terminal/create" => unreachable,
        .@"terminal/output" => {
            var out: ObjectBuilder = .init(a);
            {
                t.mutex.lockUncancelable(acp.io);
                defer t.mutex.unlock(acp.io);
                try out.str("output", try validText(a, t.output.items[0..completePrefix(t.output.items)]));
                try out.put("truncated", .{ .bool = t.truncated });
            }
            if (t.exited.isSet()) try out.put("exitStatus", try exitStatus(a, t.term));
            return .{ .result = try out.toRaw() };
        },
        .@"terminal/wait_for_exit" => {
            try t.exited.wait(acp.io);
            return .{ .result = try agent.json.RawJson.fromJsonValue(a, try exitStatus(a, t.term)) };
        },
        .@"terminal/kill" => {
            t.stop(term_grace_ms);
            return .{ .result = .of("{}") };
        },
        .@"terminal/release" => {
            if (take(acp, t)) finish(t, term_grace_ms);
            return .{ .result = .of("{}") };
        },
    }
}

/// Kills every terminal of the closing session and refuses new ones.
pub fn closeAll(acp: *AcpSession) void {
    const terms = &acp.terminals;
    terms.mutex.lockUncancelable(acp.io);
    terms.closed = true;
    const list = terms.list;
    terms.list = .empty;
    terms.mutex.unlock(acp.io);
    var owned = list;
    defer owned.deinit(acp.gpa);
    for (owned.items) |t| finish(t, 0);
}

/// Stops a terminal taken off the list and drops the list's reference.
fn finish(t: *Terminal, grace_ms: i64) void {
    t.stop(grace_ms);
    t.waiter.await(t.io());
    t.unref();
}

/// The terminal `id` with a reference for the caller.
fn find(acp: *AcpSession, id: []const u8) ?*Terminal {
    const terms = &acp.terminals;
    terms.mutex.lockUncancelable(acp.io);
    defer terms.mutex.unlock(acp.io);
    for (terms.list.items) |t| if (std.mem.eql(u8, t.id, id)) {
        _ = t.refs.fetchAdd(1, .monotonic);
        return t;
    };
    return null;
}

/// Takes `t` off the list; false when another release or the close took it.
fn take(acp: *AcpSession, t: *Terminal) bool {
    const terms = &acp.terminals;
    terms.mutex.lockUncancelable(acp.io);
    defer terms.mutex.unlock(acp.io);
    for (terms.list.items, 0..) |item, i| if (item == t) {
        _ = terms.list.swapRemove(i);
        return true;
    };
    return false;
}

fn create(acp: *AcpSession, a: Allocator, params: JsonView) (Allocator.Error || Io.Cancelable)!Outcome {
    const command = params.str("command");
    if (command.len == 0) return failure(a, client_fs.invalid_params, "command must be a non-empty string", .{});
    for ([_][]const u8{ "args", "env" }) |key| {
        const v = params.get(key).v orelse continue;
        if (v != .array and v != .null) return failure(a, client_fs.invalid_params, "{s} must be an array", .{key});
    }
    var args: std.ArrayList([]const u8) = .empty;
    for (params.get("args").items()) |v| {
        if (v != .string) return failure(a, client_fs.invalid_params, "args must be strings", .{});
        try args.append(a, v.string);
    }
    const limit_value = params.get("outputByteLimit").v orelse Value.null;
    const limit: usize = switch (limit_value) {
        .null => max_output_bytes,
        .integer => |n| if (n >= 0) @min(std.math.cast(usize, n) orelse max_output_bytes, max_output_bytes) else return failure(a, client_fs.invalid_params, "outputByteLimit must not be negative", .{}),
        else => return failure(a, client_fs.invalid_params, "outputByteLimit must be a whole number", .{}),
    };

    const env = acp.rt().env;
    const proc = try launch.processOptions(acp.provider, a, acp.cfg);
    var env_map = std.process.Environ.createMap(env.environ, a) catch |e|
        return failure(a, client_fs.internal_error, "reading the environment failed: {t}", .{e});
    for (proc.unset_env) |name| _ = env_map.swapRemove(name);
    if (proc.env) |extra| for (extra.map.keys(), extra.map.values()) |k, v| try env_map.put(k, v);
    for (params.get("env").items()) |v| {
        const pair: JsonView = .of(v);
        const name = pair.str("name");
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null or pair.get("value").v == null or pair.get("value").v.? != .string)
            return failure(a, client_fs.invalid_params, "env must hold {{name, value}} strings", .{});
        try env_map.put(name, pair.str("value"));
    }

    const cwd_path = if (params.get("cwd").v) |v| switch (v) {
        .null => acp.cfg.cwd,
        .string => |s| s,
        else => return failure(a, client_fs.invalid_params, "cwd must be a string", .{}),
    } else acp.cfg.cwd;
    const dir = switch (try client_fs.openDir(acp.io, a, acp.roots, cwd_path)) {
        .dir => |d| d,
        .failure => |f| return .{ .failure = f },
    };
    defer dir.close(acp.io);

    const argv = try std.mem.concat(a, []const u8, &.{ proc.command_prefix, &.{command}, args.items });
    argv[0] = kit.process.resolveExecutable(env, a, argv[0], env_map.get("PATH") orelse "") orelse
        return failure(a, client_fs.internal_error, "executable \"{s}\" not found", .{argv[0]});
    return spawn(acp, a, argv, dir, &env_map, limit);
}

fn spawn(acp: *AcpSession, a: Allocator, argv: []const []const u8, dir: Io.Dir, env_map: *const std.process.Environ.Map, limit: usize) (Allocator.Error || Io.Cancelable)!Outcome {
    const io = acp.io;
    const gpa = acp.gpa;
    const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |e|
        return failure(a, client_fs.internal_error, "creating a pipe failed: {t}", .{e});
    const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    // The child holds its own copies; the pipe ends at its exit only when
    // this end is closed.
    defer write_end.close(io);

    const terms = &acp.terminals;
    terms.mutex.lockUncancelable(io);
    defer terms.mutex.unlock(io);
    if (terms.closed) {
        read_end.close(io);
        return failure(a, client_fs.internal_error, "the session is closing", .{});
    }
    const t = gpa.create(Terminal) catch |e| {
        read_end.close(io);
        return e;
    };
    const id = std.fmt.allocPrint(gpa, "term_{d}", .{terms.created + 1}) catch |e| {
        read_end.close(io);
        gpa.destroy(t);
        return e;
    };
    const child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .environ_map = env_map,
        .stdin = .ignore,
        .stdout = .{ .file = write_end },
        .stderr = .{ .file = write_end },
        .pgid = 0,
    }) catch |e| {
        read_end.close(io);
        gpa.free(id);
        gpa.destroy(t);
        return switch (e) {
            error.Canceled => error.Canceled,
            error.OutOfMemory => error.OutOfMemory,
            else => failure(a, client_fs.internal_error, "starting \"{s}\" failed: {t}", .{ argv[0], e }),
        };
    };
    t.* = .{ .acp = acp, .id = id, .child = child, .pid = child.id.?, .pipe = read_end, .limit = limit };
    // A started command is tracked even when the list cannot grow, so a
    // failure below still kills it.
    terms.list.append(gpa, t) catch |e| {
        t.signal(.kill);
        _ = t.child.wait(io) catch {};
        t.unref();
        return e;
    };
    terms.created += 1;
    t.reader = io.concurrent(Terminal.readOutput, .{t}) catch {
        t.read_done.set(io);
        return startFailed(a, t);
    };
    t.waiter = io.concurrent(Terminal.waitExit, .{t}) catch {
        t.reader.cancel(io);
        return startFailed(a, t);
    };
    var out: ObjectBuilder = .init(a);
    try out.str("terminalId", t.id);
    return .{ .result = try out.toRaw() };
}

/// Kills a terminal whose tasks could not start and takes it off the list.
/// Call with the list locked.
fn startFailed(a: Allocator, t: *Terminal) Allocator.Error!Outcome {
    const io = t.io();
    t.signal(.kill);
    _ = t.child.wait(io) catch {};
    _ = t.acp.terminals.list.pop();
    t.unref();
    return failure(a, client_fs.internal_error, "cannot start the tasks of a terminal", .{});
}

fn failure(a: Allocator, code: i64, comptime fmt: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failure = .{ .code = code, .message = try std.fmt.allocPrint(a, "acp: client terminal: " ++ fmt, args) } };
}

fn exitStatus(a: Allocator, term: ?std.process.Child.Term) Allocator.Error!Value {
    var out: ObjectBuilder = .init(a);
    var code: Value = .null;
    var sig: Value = .null;
    if (term) |t| switch (t) {
        .exited => |c| code = .{ .integer = c },
        .signal, .stopped => |s| sig = .{ .string = if (std.enums.tagName(std.posix.SIG, s)) |n| try std.fmt.allocPrint(a, "SIG{s}", .{n}) else try std.fmt.allocPrint(a, "{d}", .{@backingInt(s)}) },
        .unknown => {},
    };
    try out.put("exitCode", code);
    try out.put("signal", sig);
    return out.value();
}

/// The length of the longest prefix of `bytes` that does not end inside a
/// UTF-8 sequence.
fn completePrefix(bytes: []const u8) usize {
    var start = bytes.len;
    // A sequence is at most 4 bytes: look back at most 3 for its lead.
    while (start > 0 and bytes.len - start < 4) {
        start -= 1;
        const b = bytes[start];
        if (b & 0xC0 == 0x80) continue;
        const want = std.unicode.utf8ByteSequenceLength(b) catch return bytes.len;
        return if (bytes.len - start < want) start else bytes.len;
    }
    return bytes.len;
}

/// `bytes` with each invalid UTF-8 sequence replaced by U+FFFD, so the
/// output is a valid JSON string.
fn validText(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (n > 0 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + n])) {
            try out.appendSlice(a, bytes[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

test "completePrefix holds back a cut character and validText replaces bad bytes" {
    try std.testing.expectEqual(@as(usize, 1), completePrefix("a\xc3"));
    try std.testing.expectEqual(@as(usize, 3), completePrefix("a\xc3\xa9"));
    try std.testing.expectEqual(@as(usize, 1), completePrefix("a\xe2\x82"));
    try std.testing.expectEqual(@as(usize, 2), completePrefix("a\xff"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\u{FFFD}b", try validText(arena.allocator(), "a\xffb"));
    try std.testing.expectEqualStrings("\u{e9}", try validText(arena.allocator(), "\xc3\xa9"));
}
