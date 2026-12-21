//! A harness process that exchanges newline-delimited messages over stdin
//! and stdout. Stdout lines go to a handler on a reader task; stderr is
//! kept as a short tail for error reports.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = @import("runtime.zig").Env;
const types = @import("types.zig");
const errors = @import("errors.zig");
const json = @import("json.zig");
const redact = @import("redact.zig").redact;
const process_tree = @import("process_tree.zig");
const Diagnostics = errors.Diagnostics;
const log = std.log.scoped(.agent);

const stderr_tail_lines = 40;
/// How long readers may keep running after the process exited, for output
/// still in the pipes. A descendant that left the process group could hold
/// the pipes open forever.
const drain_grace_ms = 2000;
/// The longest output line read. A longer line is dropped with a warning,
/// so one runaway message cannot exhaust memory.
pub const max_line_bytes = 256 << 20;

pub const Handler = struct {
    context: *anyopaque,
    /// Called for each non-blank stdout line, trailing CR removed. The line
    /// is valid only during the call.
    on_line: *const fn (context: *anyopaque, line: []const u8) void,
    /// Called once after the process exited and its output was read.
    /// `err` is null for a clean exit (status 0).
    on_exit: *const fn (context: *anyopaque, err: ?types.ErrorInfo) void,
};

pub const Options = struct {
    /// Names the harness in errors.
    provider: []const u8,
    argv: []const []const u8,
    /// Runs before `argv` on the command line, such as a wrapper.
    command_prefix: []const []const u8 = &.{},
    cwd: []const u8 = "",
    /// Added to the inherited environment.
    env: ?types.StringMap = null,
    /// Removed from the inherited environment.
    unset_env: []const []const u8 = &.{},
    /// Receives every protocol line in both directions.
    tap: ?Tap = null,
};

pub const Tap = struct {
    context: *anyopaque,
    line: *const fn (context: *anyopaque, sent: bool, line: []const u8) void,
};

pub const Process = struct {
    env: Env,
    provider: []const u8,
    child: std.process.Child,
    pid: std.process.Child.Id,
    tree: process_tree.Tree,
    tap: ?Tap,
    handler: Handler,

    write_mutex: Io.Mutex = .init,
    stdin: ?Io.File,
    stdin_buf: [64 * 1024]u8 = undefined,
    stdin_writer: Io.File.Writer = undefined,

    stdout: Io.File,
    stderr: Io.File,

    tail_mutex: Io.Mutex = .init,
    tail: [stderr_tail_lines]std.ArrayList(u8) = @splat(.empty),
    tail_next: usize = 0,
    /// The harness's home directory, masked as `~` in its stderr.
    home: []const u8 = "",

    exited: Io.Event = .unset,
    stdout_done: Io.Event = .unset,
    stderr_done: Io.Event = .unset,
    term: ?std.process.Child.Term = null,
    waiter: Io.Future(void) = undefined,
    stdout_reader: Io.Future(void) = undefined,
    stderr_reader: Io.Future(void) = undefined,
    stopped: std.atomic.Value(bool) = .init(false),

    /// Starts the harness. `handler` starts receiving lines at once.
    pub fn start(env: Env, opts: Options, handler: Handler, diag: ?*Diagnostics) errors.Error!*Process {
        const p = try spawn(env, opts, handler, diag);
        p.run(diag) catch |e| {
            p.destroy();
            return e;
        };
        return p;
    }

    /// Starts the harness without reading its output: `handler` receives
    /// nothing until `run`. Call `run` next, or `destroy` after a failed one.
    pub fn spawn(env: Env, opts: Options, handler: Handler, diag: ?*Diagnostics) errors.Error!*Process {
        const gpa = env.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var env_map = try environment(env, a, opts, diag);
        const argv = try std.mem.concat(a, []const u8, &.{ opts.command_prefix, opts.argv });
        const exe = resolveExecutable(env, a, argv[0], env_map.get("PATH") orelse "") orelse
            return errors.failWith(diag, .{
                .kind = .not_found,
                .code = "executable_not_found",
                .message = try std.fmt.allocPrint(a, "{s}: executable \"{s}\" not found", .{ opts.provider, argv[0] }),
            });
        argv[0] = exe;

        const home = try gpa.dupe(u8, homeDir(&env_map));
        errdefer gpa.free(home);
        const p = try gpa.create(Process);
        var tree: process_tree.Tree = .create(opts.provider);
        p.child = std.process.spawn(env.io, .{
            .argv = argv,
            .cwd = if (opts.cwd.len > 0) .{ .path = opts.cwd } else .inherit,
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag == .windows) null else 0,
            .start_suspended = process_tree.start_suspended,
        }) catch |e| {
            tree.close();
            gpa.destroy(p);
            return errors.fail(diag, .exit, "{s}: start \"{s}\": {t}", .{ opts.provider, exe, e });
        };
        tree.attach(env.io, &p.child, opts.provider) catch |e| {
            gpa.destroy(p);
            return errors.fail(diag, .exit, "{s}: start \"{s}\": {t}", .{ opts.provider, exe, e });
        };

        p.* = .{
            .env = env,
            .provider = opts.provider,
            .child = p.child,
            .pid = p.child.id.?,
            .tree = tree,
            .home = home,
            .tap = opts.tap,
            .handler = handler,
            .stdin = p.child.stdin.?,
            .stdout = p.child.stdout.?,
            .stderr = p.child.stderr.?,
        };
        // The pipes are ours: Child.wait would close them under the readers.
        p.child.stdin = null;
        p.child.stdout = null;
        p.child.stderr = null;
        p.stdin_writer = p.stdin.?.writerStreaming(env.io, &p.stdin_buf);
        return p;
    }

    /// Starts reading the output of a spawned harness and waiting for its
    /// exit. On failure the harness is killed and reaped, no reader runs any
    /// more, writes fail as closed, and `stop` returns at once; only
    /// `destroy` remains to call.
    pub fn run(p: *Process, diag: ?*Diagnostics) errors.Error!void {
        const io = p.env.io;
        // Cancelable tasks rather than plain threads: a read blocked on a pipe
        // that a descendant holds open can be stopped, so the readers are
        // known to be done before the exit handler runs.
        p.stdout_reader = io.concurrent(readStdout, .{p}) catch return p.runFailed(.none, diag);
        p.stderr_reader = io.concurrent(readStderr, .{p}) catch return p.runFailed(.stdout, diag);
        p.waiter = io.concurrent(waitExit, .{p}) catch return p.runFailed(.readers, diag);
    }

    /// Stops the readers that started, then kills and reaps the harness.
    fn runFailed(p: *Process, started: enum { none, stdout, readers }, diag: ?*Diagnostics) errors.Error {
        const io = p.env.io;
        switch (started) {
            .none => {},
            .stdout => p.stdout_reader.cancel(io),
            .readers => {
                p.stdout_reader.cancel(io);
                p.stderr_reader.cancel(io);
            },
        }
        p.kill(.kill);
        p.term = p.child.wait(io) catch null;
        p.closeStdin();
        // The waiter never started, so `stop` has nothing to wait for.
        p.stopped.store(true, .release);
        return errors.fail(diag, .internal, "{s}: cannot start reader tasks", .{p.provider});
    }

    /// Writes one message followed by a newline. Concurrent writes do not
    /// interleave.
    pub fn writeLine(p: *Process, line: []const u8, diag: ?*Diagnostics) errors.Error!void {
        p.write_mutex.lockUncancelable(p.env.io);
        defer p.write_mutex.unlock(p.env.io);
        if (p.stdin == null) return errors.fail(diag, .closed, "{s}: input closed", .{p.provider});
        if (p.tap) |t| t.line(t.context, true, line);
        const w = &p.stdin_writer.interface;
        w.writeAll(line) catch return p.writeFailed(diag);
        w.writeByte('\n') catch return p.writeFailed(diag);
        w.flush() catch return p.writeFailed(diag);
    }

    fn writeFailed(p: *Process, diag: ?*Diagnostics) errors.Error {
        if (p.exited.isSet()) {
            var arena: std.heap.ArenaAllocator = .init(p.env.gpa);
            defer arena.deinit();
            return errors.failWith(diag, p.exitInfo(arena.allocator()) catch .{ .kind = .exit });
        }
        return errors.fail(diag, .exit, "{s}: write to harness failed", .{p.provider});
    }

    /// Closes the harness input, which asks most harnesses to exit.
    pub fn closeStdin(p: *Process) void {
        p.write_mutex.lockUncancelable(p.env.io);
        defer p.write_mutex.unlock(p.env.io);
        if (p.stdin) |f| f.close(p.env.io);
        p.stdin = null;
    }

    /// Shuts the process down: closes stdin, waits up to `grace_ms` for it
    /// to exit, then terminates the process tree, and finally kills it. Once
    /// the harness exited, the processes it left behind are ended too
    /// (`process_tree.Tree.endRest`). Returns after the exit handler ran; do
    /// not call it from the handler.
    pub fn stop(p: *Process, grace_ms: i64) void {
        if (p.stopped.swap(true, .acq_rel)) return;
        p.closeStdin();
        if (!p.waitExited(grace_ms)) {
            p.kill(.terminate);
            if (!p.waitExited(2000)) p.kill(.kill);
        }
        p.waiter.await(p.env.io);
    }

    /// Frees the process. Call after `stop`, or after a failed `run`.
    pub fn destroy(p: *Process) void {
        p.stdout.close(p.env.io);
        p.stderr.close(p.env.io);
        for (&p.tail) |*l| l.deinit(p.env.gpa);
        p.tree.close();
        p.env.gpa.free(p.home);
        p.env.gpa.destroy(p);
    }

    /// Signals the harness and its descendants (`process_tree.Tree.signal`).
    fn kill(p: *Process, how: process_tree.Signal) void {
        p.tree.signal(p.env.io, p.env.gpa, p.pid, how);
    }

    fn waitExited(p: *Process, ms: i64) bool {
        const deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(p.env.io);
        while (!p.exited.isSet()) {
            p.exited.waitTimeout(p.env.io, deadline) catch {
                if ((deadline.toDurationFromNow(p.env.io) orelse return false).raw.nanoseconds <= 0) return p.exited.isSet();
            };
        }
        return true;
    }

    pub fn hasExited(p: *Process) bool {
        return p.exited.isSet();
    }

    /// The last lines the harness wrote to stderr, joined with newlines,
    /// with secrets redacted.
    pub fn stderrTail(p: *Process, a: Allocator) Allocator.Error![]u8 {
        p.tail_mutex.lockUncancelable(p.env.io);
        defer p.tail_mutex.unlock(p.env.io);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        for (0..stderr_tail_lines) |k| {
            const line = p.tail[(p.tail_next + k) % stderr_tail_lines].items;
            if (line.len == 0) continue;
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, line);
        }
        return redact(a, out.items, p.home);
    }

    /// Describes how the process ended. Call after it exited.
    pub fn exitInfo(p: *Process, a: Allocator) Allocator.Error!types.ErrorInfo {
        const how: []u8 = if (p.term) |t| switch (t) {
            .exited => |code| try std.fmt.allocPrint(a, "exit status {d}", .{code}),
            .signal => |s| try std.fmt.allocPrint(a, "signal {t}", .{s}),
            else => try a.dupe(u8, "unknown status"),
        } else try a.dupe(u8, "unknown status");
        return .{
            .kind = .exit,
            .message = try std.fmt.allocPrint(a, "{s} process exited: {s}", .{ p.provider, how }),
            .stderr = try p.stderrTail(a),
        };
    }

    fn readStdout(p: *Process) void {
        defer p.stdout_done.set(p.env.io);
        readLines(p, p.stdout, struct {
            fn line(proc: *Process, l: []const u8) void {
                if (proc.tap) |t| t.line(t.context, false, l);
                proc.handler.on_line(proc.handler.context, l);
            }
        }.line);
    }

    fn readStderr(p: *Process) void {
        defer p.stderr_done.set(p.env.io);
        readLines(p, p.stderr, struct {
            fn line(proc: *Process, l: []const u8) void {
                if (std.log.logEnabled(.debug, .agent)) {
                    if (redact(proc.env.gpa, l, proc.home)) |safe| {
                        defer proc.env.gpa.free(safe);
                        log.debug("{s} stderr: {s}", .{ proc.provider, safe });
                    } else |_| {}
                }
                proc.tail_mutex.lockUncancelable(proc.env.io);
                defer proc.tail_mutex.unlock(proc.env.io);
                const slot = &proc.tail[proc.tail_next];
                slot.clearRetainingCapacity();
                slot.appendSlice(proc.env.gpa, l[0..@min(l.len, 4096)]) catch {};
                proc.tail_next = (proc.tail_next + 1) % stderr_tail_lines;
            }
        }.line);
    }

    fn readLines(p: *Process, file: Io.File, comptime handle: fn (*Process, []const u8) void) void {
        var buf: [64 * 1024]u8 = undefined;
        var fr = file.readerStreaming(p.env.io, &buf);
        splitLines(&fr.interface, p.env.gpa, max_line_bytes, p.provider, p, handle);
    }

    fn waitExit(p: *Process) void {
        const io = p.env.io;
        p.term = p.child.wait(io) catch null;
        p.exited.set(io);
        // Give the readers a moment to deliver what is still in the pipes.
        const deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(drain_grace_ms), .clock = .awake } }).toDeadline(io);
        for ([_]*Io.Event{ &p.stdout_done, &p.stderr_done }) |done| {
            while (!done.isSet()) done.waitTimeout(io, deadline) catch {
                if ((deadline.toDurationFromNow(io) orelse break).raw.nanoseconds <= 0) break;
            };
        }
        // The processes the harness left behind end now, not at a `stop`
        // that may come much later, when its pid may belong to another
        // process group; after the drain, so they could finish their output.
        p.tree.endRest(io, p.pid);
        // Stops readers still blocked after the grace period and waits for
        // them, so no line reaches the handler after it is told of the exit.
        p.stdout_reader.cancel(io);
        p.stderr_reader.cancel(io);
        var arena: std.heap.ArenaAllocator = .init(p.env.gpa);
        defer arena.deinit();
        const clean = if (p.term) |t| t == .exited and t.exited == 0 else false;
        const info: ?types.ErrorInfo = if (clean) null else p.exitInfo(arena.allocator()) catch .{ .kind = .exit };
        p.handler.on_exit(p.handler.context, info);
    }
};

/// Reads `r` to its end and calls `handle` with each non-blank line, trailing
/// CR removed. A line longer than `limit` bytes is dropped with a warning.
fn splitLines(
    r: *Io.Reader,
    gpa: Allocator,
    limit: usize,
    provider: []const u8,
    context: anytype,
    comptime handle: fn (@TypeOf(context), []const u8) void,
) void {
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        const end = blk: {
            // One byte over the limit tells a line of exactly `limit` bytes
            // from a longer one.
            _ = r.streamDelimiterLimit(&line.writer, '\n', .limited(limit + 1)) catch |e| switch (e) {
                error.StreamTooLong => {
                    const rest = r.discardDelimiterInclusive('\n');
                    log.warn("{s}: dropped an output line of {d}{s} bytes, over the {d}-byte limit", .{
                        provider,
                        line.written().len + (rest catch 0),
                        if (rest) |_| "" else |_| " or more",
                        limit,
                    });
                    // Keep the reader's memory small again.
                    line.deinit();
                    line = .init(gpa);
                    _ = rest catch return;
                    continue;
                },
                error.ReadFailed, error.WriteFailed => break :blk true,
            };
            // Without a delimiter in the buffer, the stream ended.
            if (r.seek == r.end) break :blk true;
            r.toss(1);
            break :blk false;
        };
        const l = std.mem.trimEnd(u8, line.written(), "\r");
        if (std.mem.trim(u8, l, " \t").len > 0) handle(context, l);
        if (end) return;
    }
}

/// The inherited environment with the options' changes applied.
fn environment(env: Env, a: Allocator, opts: Options, diag: ?*Diagnostics) errors.Error!std.process.Environ.Map {
    var map = std.process.Environ.createMap(env.environ, a) catch |e| return errors.fail(diag, .internal, "read environment: {t}", .{e});
    for (opts.unset_env) |name| _ = map.swapRemove(name);
    if (opts.env) |extra| {
        var it = extra.map.iterator();
        while (it.next()) |e| try map.put(e.key_ptr.*, e.value_ptr.*);
    }
    return map;
}

/// Finds `name` on `path_list` unless it already contains a separator.
pub fn resolveExecutable(env: Env, a: Allocator, name: []const u8, path_list: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return name;
    // Windows finds "claude" as "claude.cmd" or "claude.exe".
    const extensions: []const []const u8 = if (builtin.os.tag == .windows) &.{ ".exe", ".cmd", ".bat", ".com", "" } else &.{""};
    var it = std.mem.tokenizeScalar(u8, path_list, std.fs.path.delimiter);
    while (it.next()) |dir| for (extensions) |ext| {
        const full = std.mem.concat(a, u8, &.{ dir, std.fs.path.sep_str, name, ext }) catch return null;
        Io.Dir.cwd().access(env.io, full, .{ .execute = builtin.os.tag != .windows }) catch continue;
        return full;
    };
    return null;
}

/// The child's home directory, which `redact` hides in its stderr.
fn homeDir(env_map: *const std.process.Environ.Map) []const u8 {
    return env_map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
}

/// Runs a short command to completion and returns its trimmed stdout, for
/// version and status checks. Fails when it exits with a non-zero status.
pub fn output(env: Env, a: Allocator, argv: []const []const u8, extra_env: ?types.StringMap, diag: ?*Diagnostics) errors.Error![]const u8 {
    var env_map = try environment(env, a, .{ .provider = "", .argv = argv, .env = extra_env }, diag);
    const exe = resolveExecutable(env, a, argv[0], env_map.get("PATH") orelse "") orelse
        return errors.fail(diag, .not_found, "executable \"{s}\" not found", .{argv[0]});
    const full = try a.dupe([]const u8, argv);
    full[0] = exe;
    const res = std.process.run(a, env.io, .{
        .argv = full,
        .environ_map = &env_map,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    }) catch |e| return errors.fail(diag, .exit, "{s}: {t}", .{ argv[0], e });
    if (!(res.term == .exited and res.term.exited == 0)) {
        return errors.failWith(diag, .{ .kind = .exit, .message = try std.fmt.allocPrint(a, "{s} failed", .{argv[0]}), .stderr = try redact(a, std.mem.trim(u8, res.stderr, " \n\r\t"), homeDir(&env_map)) });
    }
    return std.mem.trim(u8, res.stdout, " \n\r\t");
}

test "a line over the limit is dropped and the next line is delivered" {
    const Lines = struct {
        arena: Allocator,
        got: std.ArrayList([]const u8) = .empty,
        fn line(self: *@This(), l: []const u8) void {
            self.got.append(self.arena, self.arena.dupe(u8, l) catch return) catch {};
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var lines: Lines = .{ .arena = arena.allocator() };
    // The dropped lines are logged as warnings, which the test runner
    // would print.
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const too_long: [40]u8 = @splat('x');
    const at_limit: [16]u8 = @splat('y');
    var r: Io.Reader = .fixed("short\n" ++ too_long ++ "\n" ++ at_limit ++ "\nnext\r\n" ++ too_long);
    splitLines(&r, std.testing.allocator, 16, "test", &lines, Lines.line);
    try std.testing.expectEqual(@as(usize, 3), lines.got.items.len);
    try std.testing.expectEqualStrings("short", lines.got.items[0]);
    // A line of exactly the limit is kept.
    try std.testing.expectEqualStrings(&at_limit, lines.got.items[1]);
    try std.testing.expectEqualStrings("next", lines.got.items[2]);
}
