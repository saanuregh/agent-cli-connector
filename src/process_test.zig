//! Behaviour tests for `process.zig`: real harness processes driven through
//! `Process`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Env = @import("runtime.zig").Env;
const types = @import("types.zig");
const Diagnostics = @import("errors.zig").Diagnostics;
const Process = @import("process.zig").Process;

test "process round trip" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };

    const Ctx = struct {
        lines: std.ArrayList([]u8) = .empty,
        exit: ?types.ErrorKind = null,
        fn line(c: *anyopaque, l: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            self.lines.append(std.testing.allocator, std.testing.allocator.dupe(u8, l) catch return) catch {};
        }
        fn exited(c: *anyopaque, err: ?types.ErrorInfo) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            self.exit = if (err) |e| e.kind else null;
        }
    };
    var ctx: Ctx = .{};
    defer {
        for (ctx.lines.items) |l| gpa.free(l);
        ctx.lines.deinit(gpa);
    }
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/c", "set /p l=& call echo got %l%& (echo err)1>&2& exit 3" }
    else
        &.{ "sh", "-c", "read l; echo \"got $l\"; echo err >&2; exit 3" };
    const p = try Process.start(env, .{ .provider = "sh", .argv = argv }, .{ .context = &ctx, .on_line = Ctx.line, .on_exit = Ctx.exited }, null);
    try p.writeLine("hi", null);
    p.stop(5000);
    defer p.destroy();
    try std.testing.expectEqualStrings("got hi", ctx.lines.items[0]);
    try std.testing.expectEqual(types.ErrorKind.exit, ctx.exit.?);
    const tail = try p.stderrTail(gpa);
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("err", tail);
}

test "exit is reported while a descendant holds the output open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs a POSIX shell
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    const Ctx = struct {
        lines: usize = 0,
        exited: std.atomic.Value(bool) = .init(false),
        fn line(c: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            self.lines += 1;
        }
        fn exit(c: *anyopaque, _: ?types.ErrorInfo) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            self.exited.store(true, .release);
        }
    };
    var ctx: Ctx = .{};
    const started = Io.Clock.awake.now(env.io);
    // The background sleep keeps stdout open after the shell exits. The exit
    // is awaited before `stop`, which would end the sleep.
    const p = try Process.start(env, .{ .provider = "sh", .argv = &.{ "sh", "-c", "echo hi; sleep 3 & exit 0" } }, .{ .context = &ctx, .on_line = Ctx.line, .on_exit = Ctx.exit }, null);
    try waitFor(env.io, &ctx.exited);
    const ms = started.untilNow(env.io, .awake).toMilliseconds();
    p.stop(5000);
    p.destroy();
    try std.testing.expectEqual(@as(usize, 1), ctx.lines);
    try std.testing.expect(ms < 2900); // the grace period, not the descendant's lifetime
}

test "stderr written after stdout ended is part of the exit error, redacted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs a POSIX shell
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    const Ctx = struct {
        stderr: []u8 = &.{},
        exited: std.atomic.Value(bool) = .init(false),
        fn line(_: *anyopaque, _: []const u8) void {}
        fn exit(c: *anyopaque, err: ?types.ErrorInfo) void {
            const self: *@This() = @ptrCast(@alignCast(c));
            if (err) |e| self.stderr = std.testing.allocator.dupe(u8, e.stderr) catch &.{};
            self.exited.store(true, .release);
        }
    };
    var ctx: Ctx = .{};
    defer gpa.free(ctx.stderr);
    // The background shell holds only stderr, and writes after the exit. The
    // exit is awaited before `stop`, which would end the background shell.
    const p = try Process.start(env, .{ .provider = "sh", .argv = &.{ "sh", "-c", "echo Bearer secret123 >&2; (sleep 0.2; echo late >&2) >&- & exit 3" } }, .{ .context = &ctx, .on_line = Ctx.line, .on_exit = Ctx.exit }, null);
    try waitFor(env.io, &ctx.exited);
    p.stop(5000);
    p.destroy();
    try std.testing.expectEqualStrings("Bearer <redacted>\nlate", ctx.stderr);
}

test "stop ends a harness that ignores its closed input" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    const Ctx = struct {
        fn line(_: *anyopaque, _: []const u8) void {}
        fn exited(_: *anyopaque, _: ?types.ErrorInfo) void {}
    };
    var dummy: u8 = 0;
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/c", "ping -n 60 127.0.0.1 >nul" }
    else
        &.{ "sh", "-c", "trap '' TERM; sleep 60" };
    const started = Io.Clock.awake.now(env.io);
    const p = try Process.start(env, .{ .provider = "sleeper", .argv = argv }, .{ .context = &dummy, .on_line = Ctx.line, .on_exit = Ctx.exited }, null);
    p.stop(100);
    p.destroy();
    // Grace, then terminate (ignored), then kill: well under the sleep.
    try std.testing.expect(started.untilNow(env.io, .awake).toMilliseconds() < 10_000);
}

test "a start whose reader tasks cannot all start kills the harness and leaks nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs a POSIX shell
    const gpa = std.testing.allocator;
    const Ctx = struct {
        fn line(_: *anyopaque, _: []const u8) void {}
        fn exited(_: *anyopaque, _: ?types.ErrorInfo) void {}
    };
    var dummy: u8 = 0;
    // Each limit stops a later task; the harness would run for a minute.
    for (0..3) |limit| {
        var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ, .concurrent_limit = .limited(limit) });
        defer threaded.deinit();
        const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
        const started = Io.Clock.awake.now(env.io);
        var diag: Diagnostics = .{};
        try std.testing.expectError(error.Internal, Process.start(env, .{ .provider = "sh", .argv = &.{ "sh", "-c", "echo out; echo err >&2; sleep 60" } }, .{ .context = &dummy, .on_line = Ctx.line, .on_exit = Ctx.exited }, &diag));
        try std.testing.expectEqualStrings("sh: cannot start reader tasks", diag.info.?.message);
        try std.testing.expect(started.untilNow(env.io, .awake).toMilliseconds() < 10_000);
    }
}

test "stop ends the background processes a harness left behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs a POSIX shell
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(env.io, ".", a);
    const Ctx = struct {
        fn line(_: *anyopaque, _: []const u8) void {}
        fn exited(_: *anyopaque, _: ?types.ErrorInfo) void {}
    };
    var dummy: u8 = 0;
    // The harness exits when its input closes; the second background child
    // ignores SIGTERM, so only SIGKILL ends it.
    for ([_][]const u8{ "sleep 300", "trap '' TERM; sleep 300" }) |background| {
        const script = try std.fmt.allocPrint(a, "({s}) & echo $! > '{s}/pid'; cat >/dev/null", .{ background, dir });
        const p = try Process.start(env, .{ .provider = "sh", .argv = &.{ "/bin/sh", "-c", script } }, .{ .context = &dummy, .on_line = Ctx.line, .on_exit = Ctx.exited }, null);
        p.stop(5000);
        p.destroy();
        try std.testing.expect(processEnds(env.io, try readPid(env.io, tmp.dir, a)));
    }
}

test "a harness that exits on its own takes its background processes with it, before stop" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs a POSIX shell
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(env.io, ".", a);
    const Ctx = struct {
        exited: std.atomic.Value(bool) = .init(false),
        fn line(_: *anyopaque, _: []const u8) void {}
        fn exit(c: *anyopaque, _: ?types.ErrorInfo) void {
            const ctx: *@This() = @ptrCast(@alignCast(c));
            ctx.exited.store(true, .release);
        }
    };
    for ([_][]const u8{ "sleep 300", "trap '' TERM; sleep 300" }) |background| {
        var ctx: Ctx = .{};
        const script = try std.fmt.allocPrint(a, "({s}) >/dev/null 2>&1 & echo $! > '{s}/pid'; exit 0", .{ background, dir });
        const p = try Process.start(env, .{ .provider = "sh", .argv = &.{ "/bin/sh", "-c", script } }, .{ .context = &ctx, .on_line = Ctx.line, .on_exit = Ctx.exit }, null);
        defer p.destroy();
        defer p.stop(5000);
        try waitFor(env.io, &ctx.exited);
        try std.testing.expect(processEnds(env.io, try readPid(env.io, tmp.dir, a)));
    }
}

/// Waits up to five seconds for `flag` to be set.
fn waitFor(io: Io, flag: *std.atomic.Value(bool)) !void {
    for (0..200) |_| {
        if (flag.load(.acquire)) return;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
    return error.TestTimedOut;
}

/// The process ID a test script wrote to the file `pid` in `dir`.
fn readPid(io: Io, dir: std.Io.Dir, a: std.mem.Allocator) !std.posix.pid_t {
    const text = try dir.readFileAlloc(io, "pid", a, .limited(64));
    return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
}

/// Waits up to three seconds for process `pid` to end; whether it did.
fn processEnds(io: Io, pid: std.posix.pid_t) bool {
    for (0..120) |_| {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |e| if (e == error.ProcessNotFound) return true;
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return false;
}
