//! Archived sessions, kept as the Agent SDK keeps them: a mark file
//! <project>/<session>/archived.json, {"archived":bool,"at":ISO,"by":"sdk"},
//! beside the transcript. A prompt written after the mark's time
//! unarchives the session, as the SDK's listing reads it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;

const history = @import("history.zig");
const history_fork = @import("history_fork.zig");
const title = @import("history_fork_title.zig");
const records = @import("history_fork_records.zig");
const Provider = @import("provider.zig").Provider;

const mark_name = "archived.json";
/// The SDK ignores a larger mark file.
const max_mark_bytes = 4096;
/// How much of the start and the end of a transcript the SDK reads for a
/// prompt newer than the mark.
const window = 65536;

/// `agent.providerkit.ProviderVTable.set_session_archived`. Marks every
/// transcript of the session (one per project folder it appears in). An
/// unknown session fails with `invalid_params`, as the SDK refuses it.
pub fn setSessionArchived(ptr: *anyopaque, session_id: []const u8, opts: types.StoredSessionOptions, archived: bool, diag: ?*Diagnostics) errors.Error!void {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    if (!kit.isUuid(session_id)) return errors.fail(diag, .invalid_params, "claude: invalid session ID \"{s}\"", .{session_id});
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = provider.env.io;
    const paths = try transcripts(provider, a, session_id, opts.cwd, diag);
    if (paths.len == 0) return errors.fail(diag, .invalid_params, "claude: session {s} not found", .{session_id});
    const mark = try std.fmt.allocPrint(a, "{{\"archived\":{},\"at\":\"{s}\",\"by\":\"sdk\"}}", .{ archived, try history_fork.isoTime(a, provider.env.nowMs()) });
    for (paths) |path| {
        const dir = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", session_id });
        writeMark(io, dir, mark) catch |e| return errors.fail(diag, .internal, "claude: write {s}/{s}: {t}", .{ dir, mark_name, e });
    }
}

/// Replaces the mark in `dir`, created with only the owner's access as the
/// SDK creates it.
fn writeMark(io: Io, dir_path: []const u8, bytes: []const u8) !void {
    const dir_permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
    var dir = try Io.Dir.cwd().createDirPathOpen(io, dir_path, .{ .permissions = dir_permissions });
    defer dir.close(io);
    const permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;
    var file = try dir.createFileAtomic(io, mark_name, .{ .permissions = permissions, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

/// Every transcript of `session_id`: in `cwd`'s project folders, or in all
/// of them when `cwd` is empty.
fn transcripts(provider: *Provider, a: Allocator, session_id: []const u8, cwd: []const u8, diag: ?*Diagnostics) errors.Error![]const []const u8 {
    const io = provider.env.io;
    const config_dir = try provider.configDir(a, .{}, diag);
    const name = try std.fmt.allocPrint(a, "{s}" ++ history.transcript_suffix, .{session_id});
    var dirs: std.ArrayList([]const u8) = .empty;
    if (cwd.len > 0) {
        try dirs.appendSlice(a, try history.projectDirs(provider, a, config_dir, cwd));
    } else {
        const root = try std.fs.path.join(a, &.{ config_dir, "projects" });
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| if (e.kind == .directory) try dirs.append(a, try std.fs.path.join(a, &.{ root, e.name }));
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (dirs.items) |dir| {
        const path = try std.fs.path.join(a, &.{ dir, name });
        Io.Dir.cwd().access(io, path, .{}) catch continue;
        if (!kit.contains(out.items, path)) try out.append(a, path);
    }
    return out.items;
}

/// Whether the session of transcript `path` is archived: its mark says so
/// and no prompt in the transcript's first or last 64 KiB is newer than
/// the mark.
pub fn isArchived(io: Io, a: Allocator, path: []const u8, session_id: []const u8) bool {
    const mark_path = std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", session_id, mark_name }) catch return false;
    const at_ms = archivedAt(io, a, mark_path) orelse return false;
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return true;
    defer file.close(io);
    const size = (file.stat(io) catch return true).size;
    const head = readAt(io, a, file, 0, @min(size, window)) catch return true;
    if (newerPrompt(a, head, at_ms)) return false;
    if (size <= window) return true;
    const tail = readAt(io, a, file, size - window, window) catch return true;
    return !newerPrompt(a, tail, at_ms);
}

fn readAt(io: Io, a: Allocator, file: Io.File, offset: u64, len: u64) ![]const u8 {
    const buf = try a.alloc(u8, @intCast(len));
    const n = try file.readPositionalAll(io, buf, offset);
    return buf[0..n];
}

/// The time of an archiving mark, or null when the mark is missing, too
/// large, malformed, or says "not archived".
fn archivedAt(io: Io, a: Allocator, path: []const u8) ?i64 {
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_mark_bytes)) catch return null;
    const value = std.json.parseFromSliceLeaky(Value, a, data, .{}) catch return null;
    if (value != .object) return null;
    const archived = value.object.get("archived") orelse return null;
    const at = value.object.get("at") orelse return null;
    if (archived != .bool or at != .string) return null;
    const at_ms = records.isoTimeMs(at.string) orelse return null;
    return if (archived.bool) at_ms else null;
}

/// Whether `text` holds a prompt timestamped after `at_ms` (the SDK's W1).
fn newerPrompt(a: Allocator, text: []const u8, at_ms: i64) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"user\"") == null and std.mem.indexOf(u8, line, "\"queued_command\"") == null) continue;
        if (std.mem.indexOf(u8, line, "\"tool_result\"") != null) continue;
        const value = std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false }) catch continue;
        const time = promptTime(a, value) catch continue orelse continue;
        if (time > at_ms) return true;
    }
    return false;
}

/// Flags that make a user record no prompt of the person.
const not_prompt_flags = [_][]const u8{ "isCompactSummary", "isSidechain", "isVirtual", "isVisibleInTranscriptOnly", "isMeta", "textNotTyped", "handedOff", "queueSkipAttachments" };

/// The time of a prompt the person sent, or null (the SDK's nje): a user
/// message or queued command from a person, with text the SDK titles a
/// session with, a command message, or an image or document.
fn promptTime(a: Allocator, value: Value) Allocator.Error!?i64 {
    if (value != .object) return null;
    const record = value.object;
    const timestamp = record.get("timestamp") orelse return null;
    if (timestamp != .string) return null;
    var content: Value = .null;
    var origin: ?Value = null;
    if (eql(stringOf(record.get("type")), "user")) {
        for (not_prompt_flags) |flag| if (!falseOrAbsent(record.get(flag))) return null;
        const message = record.get("message") orelse return null;
        if (message != .object) return null;
        content = message.object.get("content") orelse .null;
        origin = record.get("origin");
        if (record.get("promptSource")) |source| if (source != .string) return null;
        if (record.get("turnOrigin")) |turn| if (!(turn == .string and kit.contains(&[_][]const u8{ "human", "sdk", "unknown" }, turn.string))) return null;
    } else if (eql(stringOf(record.get("type")), "attachment")) {
        if (!falseOrAbsent(record.get("isSidechain"))) return null;
        const attachment = record.get("attachment") orelse return null;
        if (attachment != .object or !eql(stringOf(attachment.object.get("type")), "queued_command")) return null;
        if (!falseOrAbsent(attachment.object.get("isMeta"))) return null;
        if (attachment.object.get("commandMode")) |mode| if (!(mode == .string and (eql(mode.string, "prompt") or eql(mode.string, "bash")))) return null;
        content = attachment.object.get("prompt") orelse .null;
        origin = attachment.object.get("origin");
    } else return null;
    if (origin) |o| {
        if (o != .object) return null;
        const kind = o.object.get("kind") orelse return null;
        if (kind != .string) return null;
        if (!eql(kind.string, "human")) return null;
    }
    var blocks: []const Value = &.{};
    var single: [1]Value = undefined;
    if (content == .string) {
        var block: std.json.ObjectMap = .empty;
        try block.put(a, "type", .{ .string = "text" });
        try block.put(a, "text", content);
        single[0] = .{ .object = block };
        blocks = &single;
    } else if (content == .array) {
        const valid = for (content.array.items) |b| {
            if (b != .object or (b.object.get("type") orelse Value.null) != .string) break false;
        } else true;
        if (valid) blocks = content.array.items;
    }
    var texts: std.ArrayList([]const u8) = .empty;
    var media = false;
    for (blocks) |b| {
        const block_type = stringOf(b.object.get("type"));
        if (eql(block_type, "tool_result")) return null;
        if (eql(block_type, "image") or eql(block_type, "document")) media = true;
        const text = b.object.get("text");
        try texts.append(a, if (text != null and text.? == .string) trimStart(text.?.string) else "");
    }
    const prompt = if (origin != null) blk: {
        var any_text = false;
        for (texts.items) |t| {
            if (t.len > 0) any_text = true;
            if (std.mem.startsWith(u8, t, "<command-name>")) break :blk false;
        }
        break :blk any_text;
    } else blk: {
        if (try title.hasTitleText(a, content)) break :blk true;
        for (texts.items) |t| if (std.mem.startsWith(u8, t, "<command-message>")) break :blk true;
        break :blk false;
    };
    if (!prompt and !media) return null;
    return records.isoTimeMs(timestamp.string);
}

fn stringOf(value: ?Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

fn falseOrAbsent(value: ?Value) bool {
    const v = value orelse return true;
    return v == .bool and !v.bool;
}

/// `text` without leading JavaScript white space.
fn trimStart(text: []const u8) []const u8 {
    const trimmed = title.jsTrim(text);
    if (trimmed.len == 0) return trimmed;
    const start = @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr);
    return text[start..];
}

test "archive writes the SDK's mark, and listing reads it with the newer-prompt rule" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try tmp.dir.realPathFileAlloc(io, ".", a);
    const project = try std.fs.path.join(a, &.{ "projects", try history.projectDirName(a, "/work/archive") });
    try tmp.dir.createDirPath(io, project);
    const old_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d51";
    const new_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d52";
    const prompt_line = "{\"type\":\"user\",\"uuid\":\"u1\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"/work/archive\",\"message\":{\"content\":\"fix the parser\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, old_id ++ ".jsonl" }), .data = prompt_line });
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, new_id ++ ".jsonl" }), .data = prompt_line });

    var env: types.StringMap = .{};
    try env.map.put(a, "CLAUDE_CONFIG_DIR", config);
    const provider = try @import("root.zig").create(.{ .io = io, .gpa = gpa, .environ = std.testing.environ }, .{ .env = env });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().archive_session);

    try provider.archiveSession(old_id, .{}, null);
    const mark_path = try std.fs.path.join(a, &.{ project, old_id, mark_name });
    const mark = parseJson(a, try tmp.dir.readFileAlloc(io, mark_path, a, .limited(4096)));
    try std.testing.expect(mark.object.get("archived").?.bool);
    try std.testing.expectEqualStrings("sdk", mark.object.get("by").?.string);
    try std.testing.expect(records.isoTimeMs(mark.object.get("at").?.string) != null);
    if (@import("builtin").os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, mark_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }

    const active = try provider.listSessions(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqualStrings(new_id, active[0].id);
    try std.testing.expect(!active[0].archived);
    const archived = try provider.listSessions(a, .{ .archived = true }, null);
    try std.testing.expectEqual(@as(usize, 1), archived.len);
    try std.testing.expectEqualStrings(old_id, archived[0].id);
    try std.testing.expect(archived[0].archived);
    try std.testing.expectEqual(@as(usize, 1), (try provider.listSessions(a, .{ .archived = true, .query = "PARSER" }, null)).len);
    try std.testing.expectEqual(@as(usize, 0), (try provider.listSessions(a, .{ .archived = true, .query = "lexer" }, null)).len);

    // A prompt sent after the mark brings the session back.
    const later = "{\"type\":\"user\",\"uuid\":\"u2\",\"timestamp\":\"2099-01-01T00:00:00.000Z\",\"message\":{\"content\":\"one more thing\"}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, old_id ++ ".jsonl" }), .data = prompt_line ++ later });
    try std.testing.expectEqual(@as(usize, 2), (try provider.listSessions(a, .{}, null)).len);

    try provider.unarchiveSession(new_id, .{ .cwd = "/work/archive" }, null);
    try std.testing.expectEqual(@as(usize, 0), (try provider.listSessions(a, .{ .archived = true }, null)).len);
    try std.testing.expectError(error.InvalidParams, provider.archiveSession("0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d59", .{}, null));
    try std.testing.expectError(error.InvalidParams, provider.archiveSession("not-a-uuid", .{}, null));

    // Deleting removes the session folder with its mark.
    try provider.deleteSession(old_id, .{}, null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fs.path.join(a, &.{ project, old_id }), .{}));
}

fn parseJson(a: Allocator, data: []const u8) Value {
    return std.json.parseFromSliceLeaky(Value, a, data, .{}) catch .null;
}
