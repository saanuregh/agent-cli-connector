//! The client file system of protocol version 1: `fs/read_text_file` and
//! `fs/write_text_file`, confined to the session's root set (its `cwd` and
//! `Config.additional_directories`, resolved when the session starts).
//!
//! A request path must be absolute. It is resolved with realpath when it is
//! used (a path that does not exist yet: its deepest existing ancestor plus
//! a tail without `.` or `..`), compared with the roots by component, and
//! refused outside every root. The file is then opened through a directory
//! handle whose own real path is checked again, without following a symlink
//! in the last component, so a path swapped after the check cannot lead
//! outside the roots.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const log = std.log.scoped(.agent);

/// The largest file `fs/read_text_file` reads.
pub const max_read_bytes = 16 << 20;

pub const invalid_params = -32602;
pub const not_found = -32002;
pub const internal_error = -32603;

pub const Method = enum { @"fs/read_text_file", @"fs/write_text_file" };

/// A JSON-RPC error answer. `denied` marks a refusal the host sees as a
/// `permission_denied` notice, such as a path outside the root set.
pub const Failure = struct {
    code: i64,
    message: []const u8,
    denied: bool = false,
};

pub const Outcome = union(enum) {
    result: RawJson,
    failure: Failure,
};

/// The real paths of `cwd` and `extra` (relative ones taken from `cwd`).
/// A directory that cannot be resolved is left out, which narrows access.
pub fn resolveRoots(io: Io, a: Allocator, cwd: []const u8, extra: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (0..extra.len + 1) |i| {
        const dir = if (i == 0) cwd else try std.fs.path.resolve(a, &.{ cwd, extra[i - 1] });
        const real = Io.Dir.cwd().realPathFileAlloc(io, dir, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("acp: {s} is left out of the client fs and terminal directories: {t}", .{ dir, e });
                continue;
            },
        };
        try out.append(a, real);
    }
    return out.items;
}

/// Whether `path` (a real path) is a root or lies inside one, compared by
/// component.
pub fn within(roots: []const []const u8, path: []const u8) bool {
    for (roots) |root| {
        if (!std.mem.startsWith(u8, path, root)) continue;
        if (path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/') return true;
    }
    return false;
}

/// Answers one fs request.
pub fn serve(io: Io, a: Allocator, roots: []const []const u8, method: Method, params: JsonView) Allocator.Error!Outcome {
    const path = stringParam(params, "path") orelse return invalid(a, "path must be a string", .{});
    switch (method) {
        .@"fs/read_text_file" => {
            const line = count(params, "line", 1) catch return invalid(a, "line must be a whole number from 1", .{});
            const limit = count(params, "limit", 0) catch return invalid(a, "limit must be a whole number", .{});
            const located = switch (try locate(io, a, roots, path)) {
                .found => |l| l,
                .failure => |f| return .{ .failure = f },
            };
            if (located.tail.len > 0) return notFound(a, path);
            const text = readText(io, a, roots, located.existing) catch |e| return failed(a, path, e);
            var out: ObjectBuilder = .init(a);
            try out.str("content", lines(text, line orelse 1, limit));
            return .{ .result = try out.toRaw() };
        },
        .@"fs/write_text_file" => {
            const content = stringParam(params, "content") orelse return invalid(a, "content must be a string", .{});
            const located = switch (try locate(io, a, roots, path)) {
                .found => |l| l,
                .failure => |f| return .{ .failure = f },
            };
            writeText(io, roots, located, content) catch |e| return failed(a, path, e);
            return .{ .result = .of("{}") };
        },
    }
}

/// Opens directory `path` for a terminal: it must exist inside the roots.
/// The handle's own real path is checked after opening.
pub fn openDir(io: Io, a: Allocator, roots: []const []const u8, path: []const u8) Allocator.Error!union(enum) { dir: Io.Dir, failure: Failure } {
    const located = switch (try locate(io, a, roots, path)) {
        .found => |l| l,
        .failure => |f| return .{ .failure = f },
    };
    if (located.tail.len > 0) return .{ .failure = (try notFound(a, path)).failure };
    const dir = openChecked(io, roots, located.existing) catch |e| return .{ .failure = (try failed(a, path, e)).failure };
    return .{ .dir = dir };
}

fn stringParam(params: JsonView, key: []const u8) ?[]const u8 {
    const v = params.get(key).v orelse return null;
    return if (v == .string) v.string else null;
}

/// The optional whole-number field `key`, at least `min`.
fn count(params: JsonView, key: []const u8, min: i64) error{Invalid}!?usize {
    const v = params.get(key).v orelse return null;
    return switch (v) {
        .null => null,
        .integer => |n| if (n >= min) std.math.cast(usize, n) orelse error.Invalid else error.Invalid,
        else => error.Invalid,
    };
}

/// `limit` lines of `text` from line `first` (1-based), each with its line
/// end; all lines from there when `limit` is null.
fn lines(text: []const u8, first: usize, limit: ?usize) []const u8 {
    var start: usize = 0;
    for (1..first) |_| {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return "";
        start = end + 1;
    }
    const wanted = limit orelse return text[start..];
    var end = start;
    for (0..wanted) |_| {
        if (end >= text.len) break;
        end = if (std.mem.indexOfScalarPos(u8, text, end, '\n')) |nl| nl + 1 else text.len;
    }
    return text[start..end];
}

const Located = struct {
    /// The real path of the request path, or of its deepest existing
    /// ancestor.
    existing: []const u8,
    /// The components below `existing` that do not exist yet.
    tail: []const []const u8,
};

/// Resolves `path` and checks it against the roots.
fn locate(io: Io, a: Allocator, roots: []const []const u8, path: []const u8) Allocator.Error!union(enum) { found: Located, failure: Failure } {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return .{ .failure = try refused(a, path, "is not an absolute path") };
    var tail: std.ArrayList([]const u8) = .empty;
    var current = path;
    const existing = while (true) {
        if (Io.Dir.cwd().realPathFileAlloc(io, current, a)) |real| break real else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => {},
            else => return .{ .failure = (try failed(a, path, e)).failure },
        }
        const parent = std.fs.path.dirname(current) orelse return .{ .failure = try refused(a, path, "has no existing directory") };
        try tail.insert(a, 0, std.fs.path.basename(current));
        current = parent;
    };
    for (tail.items) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            return .{ .failure = try refused(a, path, "has . or .. below its existing directories") };
    }
    if (!within(roots, existing)) return .{ .failure = try refused(a, path, "is outside the session's directories") };
    return .{ .found = .{ .existing = existing, .tail = tail.items } };
}

/// Opens directory `path` and checks that its real path is inside a root.
fn openChecked(io: Io, roots: []const []const u8, path: []const u8) !Io.Dir {
    const dir = try Io.Dir.openDirAbsolute(io, path, .{});
    errdefer dir.close(io);
    try checkDir(io, roots, dir);
    return dir;
}

fn checkDir(io: Io, roots: []const []const u8, dir: Io.Dir) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    if (!within(roots, buf[0..n])) return error.Refused;
}

/// Opens the directory holding `file` (a real path), checked.
fn openParent(io: Io, roots: []const []const u8, file: []const u8) !Io.Dir {
    return openChecked(io, roots, std.fs.path.dirname(file) orelse return error.IsDir);
}

fn readText(io: Io, a: Allocator, roots: []const []const u8, path: []const u8) ![]const u8 {
    const dir = try openParent(io, roots, path);
    defer dir.close(io);
    const file = try dir.openFile(io, std.fs.path.basename(path), .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(a, .limited(max_read_bytes + 1)) catch |e| return switch (e) {
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => reader.err.?,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (bytes.len > max_read_bytes) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.NotText;
    return bytes;
}

/// Writes `content` over an existing file (keeping its mode), or creates
/// the file and its missing directories, one checked directory at a time.
fn writeText(io: Io, roots: []const []const u8, located: Located, content: []const u8) !void {
    if (located.tail.len == 0) {
        const dir = try openParent(io, roots, located.existing);
        defer dir.close(io);
        const file = try dir.openFile(io, std.fs.path.basename(located.existing), .{ .mode = .write_only, .follow_symlinks = false, .allow_directory = false });
        defer file.close(io);
        try file.setLength(io, 0);
        return file.writeStreamingAll(io, content);
    }
    var dir = try openChecked(io, roots, located.existing);
    defer dir.close(io);
    const dirs = located.tail[0 .. located.tail.len - 1];
    for (dirs) |name| {
        dir.createDir(io, name, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        const next = try dir.openDir(io, name, .{ .follow_symlinks = false });
        dir.close(io);
        dir = next;
        try checkDir(io, roots, dir);
    }
    // Exclusive: a file or symlink that appeared since the check fails the
    // write instead of being followed.
    const file = try dir.createFile(io, located.tail[located.tail.len - 1], .{ .exclusive = true });
    defer file.close(io);
    return file.writeStreamingAll(io, content);
}

fn invalid(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failure = .{ .code = invalid_params, .message = try std.fmt.allocPrint(a, "acp: client fs: " ++ fmt, args) } };
}

fn refused(a: Allocator, path: []const u8, why: []const u8) Allocator.Error!Failure {
    return .{ .code = invalid_params, .message = try std.fmt.allocPrint(a, "acp: client fs: {s} {s}", .{ path, why }), .denied = true };
}

fn notFound(a: Allocator, path: []const u8) Allocator.Error!Outcome {
    return .{ .failure = .{ .code = not_found, .message = try std.fmt.allocPrint(a, "acp: client fs: {s} does not exist", .{path}) } };
}

/// The answer to a failed file operation.
fn failed(a: Allocator, path: []const u8, e: anyerror) Allocator.Error!Outcome {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => notFound(a, path),
        // A symlink in the last component, or a directory that left the
        // roots, after the path was checked.
        error.Refused, error.SymLinkLoop => .{ .failure = try refused(a, path, "leads outside the session's directories") },
        error.TooLarge => .{ .failure = .{ .code = internal_error, .message = try std.fmt.allocPrint(a, "acp: client fs: {s} is larger than {d} bytes", .{ path, max_read_bytes }) } },
        error.NotText => invalid(a, "{s} is not UTF-8 text", .{path}),
        else => .{ .failure = .{ .code = internal_error, .message = try std.fmt.allocPrint(a, "acp: client fs: {s}: {t}", .{ path, e }) } },
    };
}

// ---------------------------------------------------------------- tests

const Tree = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    roots: []const []const u8,

    fn init() !Tree {
        const io = std.testing.io;
        var t: Tree = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .base = "", .roots = &.{} };
        errdefer t.deinit();
        const a = t.arena.allocator();
        const d = t.tmp.dir;
        for ([_][]const u8{ "root/sub", "outside", "extra" }) |p| try d.createDirPath(io, p);
        try d.writeFile(io, .{ .sub_path = "root/a.txt", .data = "one\ntwo\nthree\n" });
        try d.writeFile(io, .{ .sub_path = "root/bad.bin", .data = "ok\xff\xfe" });
        try d.writeFile(io, .{ .sub_path = "root/run.sh", .data = "old", .flags = .{ .permissions = .fromMode(0o750) } });
        try d.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "secret" });
        try d.writeFile(io, .{ .sub_path = "extra/e.txt", .data = "extra" });
        try d.symLink(io, "../outside", "root/link", .{ .is_directory = true });
        try d.symLink(io, "../outside/secret.txt", "root/flink", .{});
        t.base = try d.realPathFileAlloc(io, ".", a);
        t.roots = try resolveRoots(io, a, try t.path("root"), &.{try t.path("extra")});
        return t;
    }

    fn deinit(t: *Tree) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn path(t: *Tree, sub: []const u8) ![]const u8 {
        return std.fs.path.join(t.arena.allocator(), &.{ t.base, sub });
    }
};

test "client fs reads and writes inside the roots and refuses everything else" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t: Tree = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const Case = struct {
        method: Method,
        /// Under the tree, or as is when it does not start with "/" or
        /// "@" ("@" marks a path under the tree taken as is).
        path: []const u8,
        extra: []const u8 = "",
        /// The result, or the error code.
        result: []const u8 = "",
        code: i64 = 0,
        denied: bool = false,
    };
    const cases = [_]Case{
        .{ .method = .@"fs/read_text_file", .path = "/root/a.txt", .result = "{\"content\":\"one\\ntwo\\nthree\\n\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/root/a.txt", .extra = ",\"line\":2,\"limit\":1", .result = "{\"content\":\"two\\n\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/root/a.txt", .extra = ",\"line\":2", .result = "{\"content\":\"two\\nthree\\n\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/root/a.txt", .extra = ",\"line\":9", .result = "{\"content\":\"\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/root/a.txt", .extra = ",\"line\":0", .code = invalid_params },
        .{ .method = .@"fs/read_text_file", .path = "/root/sub/../a.txt", .result = "{\"content\":\"one\\ntwo\\nthree\\n\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/extra/e.txt", .result = "{\"content\":\"extra\"}" },
        .{ .method = .@"fs/read_text_file", .path = "/outside/secret.txt", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/read_text_file", .path = "/root/link/secret.txt", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/read_text_file", .path = "/root/flink", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/read_text_file", .path = "/root/sub/../../outside/secret.txt", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/read_text_file", .path = "a.txt", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/read_text_file", .path = "/root/missing.txt", .code = not_found },
        .{ .method = .@"fs/read_text_file", .path = "/root/bad.bin", .code = invalid_params },
        .{ .method = .@"fs/write_text_file", .path = "/root/new/dir/f.txt", .extra = ",\"content\":\"made\"", .result = "{}" },
        .{ .method = .@"fs/write_text_file", .path = "/root/run.sh", .extra = ",\"content\":\"new\"", .result = "{}" },
        .{ .method = .@"fs/write_text_file", .path = "/root/gone/../escape.txt", .extra = ",\"content\":\"x\"", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/write_text_file", .path = "/outside/x.txt", .extra = ",\"content\":\"x\"", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/write_text_file", .path = "/root/link/x.txt", .extra = ",\"content\":\"x\"", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/write_text_file", .path = "/root/flink", .extra = ",\"content\":\"x\"", .code = invalid_params, .denied = true },
        .{ .method = .@"fs/write_text_file", .path = "/root/a.txt", .code = invalid_params },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}: {s}\n", .{ i, c.path });
        const full = if (c.path[0] == '/') try t.path(c.path[1..]) else c.path;
        const params = try std.fmt.allocPrint(a, "{{\"sessionId\":\"s1\",\"path\":{s}{s}}}", .{ try agent.json.quoteString(a, full), c.extra });
        switch (try serve(io, a, t.roots, c.method, JsonView.parseBytes(a, params))) {
            .result => |r| {
                if (c.code != 0) return error.TestExpectedFailure;
                try std.testing.expectEqualStrings(c.result, r.bytes);
            },
            .failure => |f| {
                errdefer std.debug.print("{s}\n", .{f.message});
                try std.testing.expectEqual(c.code, f.code);
                try std.testing.expectEqual(c.denied, f.denied);
            },
        }
    }
    try std.testing.expectEqualStrings("made", try t.tmp.dir.readFileAlloc(io, "root/new/dir/f.txt", a, .limited(64)));
    try std.testing.expectEqualStrings("new", try t.tmp.dir.readFileAlloc(io, "root/run.sh", a, .limited(64)));
    const mode = (try t.tmp.dir.statFile(io, "root/run.sh", .{})).permissions.toMode();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o750), mode & 0o777);
    try std.testing.expectEqualStrings("secret", try t.tmp.dir.readFileAlloc(io, "outside/secret.txt", a, .limited(64)));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.statFile(io, "escape.txt", .{}));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.statFile(io, "outside/x.txt", .{}));
}

test "lines picks a 1-based range with line ends" {
    try std.testing.expectEqualStrings("b\nc", lines("a\nb\nc", 2, null));
    try std.testing.expectEqualStrings("", lines("a\nb\n", 3, null));
    try std.testing.expectEqualStrings("a\n", lines("a\nb\n", 1, 1));
    try std.testing.expectEqualStrings("", lines("a\nb\n", 1, 0));
}

test "roots compare by component" {
    const roots: []const []const u8 = &.{ "/w/root", "/" };
    try std.testing.expect(within(roots[0..1], "/w/root"));
    try std.testing.expect(within(roots[0..1], "/w/root/a"));
    try std.testing.expect(!within(roots[0..1], "/w/rootless"));
    try std.testing.expect(!within(roots[0..1], "/w"));
    try std.testing.expect(within(roots[1..], "/anything"));
}
