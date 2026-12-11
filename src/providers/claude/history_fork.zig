//! Offline fork: copies a persisted session's transcript into a new
//! session next to it, as the Agent SDK's forkSession (version
//! `options.protocol_version`) does. history_fork_chain.zig and
//! history_fork_cut.zig pick the conversation, history_fork_records.zig
//! carries the session's side records, and history_fork_title.zig names
//! the fork.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const JsonView = agent.json.JsonView;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const history = @import("history.zig");
const Provider = @import("provider.zig").Provider;
const chain_mod = @import("history_fork_chain.zig");
const cut_mod = @import("history_fork_cut.zig");
const records_mod = @import("history_fork_records.zig");
const title_mod = @import("history_fork_title.zig");
const Record = chain_mod.Record;
const ForkError = chain_mod.ForkError;
const member = chain_mod.member;
const stringOf = chain_mod.stringOf;
const nonEmptyString = chain_mod.nonEmptyString;
const truthy = chain_mod.truthy;
const newUuid = chain_mod.newUuid;
const fork_reset_fields = chain_mod.fork_reset_fields;
const findTranscript = history.findTranscript;
const transcript_suffix = history.transcript_suffix;
const max_transcript_bytes = history.max_transcript_bytes;

/// What `forkTranscript` copies.
pub const ForkOptions = struct {
    /// Keeps the conversation only up to and including this message UUID.
    up_to_message_id: []const u8 = "",
    /// The fork's title; empty means "<parent title> (fork)".
    title: []const u8 = "",
    /// The fork's session ID; empty means a new random one.
    session_id: []const u8 = "",
};

/// Copies a persisted session into a new one next to it and returns the new
/// session ID, so the fork exists on disk before any turn runs. The main
/// conversation is copied with a new UUID per message, parentUuid links
/// that skip progress entries, `forkedFrom` naming the original message,
/// and the session's side records (owner, isolation and atis latches, data
/// flow, routes, relocation, content replacements, history suppression);
/// the title is the parent's with " (fork)" appended. The running cost
/// (cost-state) is not copied, as the SDK does not copy it.
pub fn forkTranscript(provider: *Provider, a: Allocator, cfg: types.Config, parent_id: []const u8, options: ForkOptions, diag: ?*Diagnostics) errors.Error![]const u8 {
    const io = provider.env.io;
    if (options.session_id.len > 0 and !kit.isUuid(options.session_id)) return errors.fail(diag, .invalid_params, "claude: session_id must be a UUID", .{});
    const path = try findTranscript(provider, a, cfg, parent_id, cfg.cwd, diag);
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_transcript_bytes)) catch |e|
        return errors.fail(diag, .internal, "claude: read transcript {s}: {t}", .{ path, e });
    if (data.len == 0) return errors.fail(diag, .session_not_found, "claude: session {s} not found", .{parent_id});
    const project_dir = std.fs.path.dirname(path) orelse ".";
    const sidecar = try title_mod.sidecarTitle(io, a, project_dir, parent_id);
    const now = try isoTime(a, provider.env.nowMs());
    const fork = forkEntries(a, provider.env, data, parent_id, options, sidecar, now) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoMessages => return errors.fail(diag, .invalid_params, "claude: session {s} has no messages to fork", .{parent_id}),
        error.MessageNotFound => return errors.fail(diag, .not_found, "claude: message {s} not found in session {s}", .{ options.up_to_message_id, parent_id }),
    };
    const name = try std.fmt.allocPrint(a, "{s}" ++ transcript_suffix, .{fork.session_id});
    writeNewFile(io, project_dir, name, fork.bytes) catch |e|
        return errors.fail(diag, .internal, "claude: write fork {s}: {t}", .{ name, e });
    return fork.session_id;
}

/// Writes a file that must not exist yet, all at once: readers never see a
/// partial transcript. Only the owner can read it, as the CLI's own
/// transcripts.
fn writeNewFile(io: Io, dir_path: []const u8, name: []const u8, bytes: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;
    var file = try dir.createFileAtomic(io, name, .{ .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.link(io);
}

/// `ms` as an ISO 8601 UTC time with milliseconds, as JavaScript's
/// toISOString writes it.
pub fn isoTime(a: Allocator, ms: i64) Allocator.Error![]const u8 {
    const seconds: u64 = @intCast(@max(@divFloor(ms, 1000), 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,                      month_day.month.numeric(),        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),      day_seconds.getMinutesIntoHour(), day_seconds.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(ms, 1000))),
    });
}

/// A forked transcript: its session ID and its lines.
const Fork = struct { session_id: []const u8, bytes: []const u8 };

/// What the SDK reads from a transcript to fork it.
const Parsed = struct {
    /// Every conversation record, sidechains included, in file order.
    records: []const Record,
    side: records_mod.SideRecords,
};

/// The record types forkSession copies.
const transcript_record_types = [_][]const u8{ "user", "assistant", "attachment", "system", "progress" };

fn parseTranscript(a: Allocator, data: []const u8, parent_id: []const u8) Allocator.Error!Parsed {
    var records: std.ArrayList(Record) = .empty;
    var parsed: Parsed = .{ .records = &.{}, .side = .{} };
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        var start: usize = 0;
        while (start < raw_line.len and raw_line[start] <= 32) start += 1;
        if (start == raw_line.len) continue;
        var line = raw_line[start..];
        // The SDK strips a byte order mark only from restricted owner
        // records.
        if (std.mem.startsWith(u8, line, "\u{feff}") and std.mem.indexOf(u8, line, "\"restricted\"") != null and isOwnerLine(line)) line = line[3..];
        const value = std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false, .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (value != .object) continue;
        const object = try a.create(ObjectMap);
        object.* = value.object;
        const record_type = stringOf(object.get("type"));
        const uuid = object.get("uuid");
        if (kit.contains(&transcript_record_types, record_type) and uuid != null and uuid.? == .string) {
            try records.append(a, .{ .object = object, .uuid = uuid.?.string });
            try parsed.side.observeMessage(a, object);
        } else try parsed.side.observe(a, object, parent_id);
    }
    parsed.records = records.items;
    return parsed;
}

/// Whether a line matches the SDK's `"type"\s*:\s*"session-owner"`.
fn isOwnerLine(line: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, "\"type\"")) |at| {
        from = at + 1;
        var i = at + 6;
        while (i < line.len and isRegexSpace(line[i])) i += 1;
        if (i >= line.len or line[i] != ':') continue;
        i += 1;
        while (i < line.len and isRegexSpace(line[i])) i += 1;
        if (std.mem.startsWith(u8, line[i..], "\"session-owner\"")) return true;
    }
    return false;
}

fn isRegexSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// Forks the transcript `data` of session `parent_id`; `now` is the ISO time
/// stamped on the last message and the added records.
fn forkEntries(a: Allocator, env: agent.Env, data: []const u8, parent_id: []const u8, options: ForkOptions, sidecar_title: ?[]const u8, now: []const u8) ForkError!Fork {
    const parsed = try parseTranscript(a, data, parent_id);
    var main: std.ArrayList(*const Record) = .empty;
    for (parsed.records) |*record| if (!truthy(record.get("isSidechain"))) try main.append(a, record);
    if (main.items.len == 0) return error.NoMessages;
    var kept: []const *const Record = main.items;
    if (options.up_to_message_id.len > 0) kept = try cut_mod.sliceUpTo(a, env, kept, options.up_to_message_id);

    var new_ids: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (kept) |record| try new_ids.put(a, record.uuid, try newUuid(a, env));
    var messages: std.ArrayList(*const Record) = .empty;
    for (kept) |record| if (!record.isType("progress")) try messages.append(a, record);
    if (messages.items.len == 0) return error.NoMessages;
    var message_ids: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (messages.items) |record| try message_ids.put(a, record.uuid, new_ids.get(record.uuid).?);
    var by_uuid: std.StringHashMapUnmanaged(*const Record) = .empty;
    for (kept) |record| try by_uuid.put(a, record.uuid, record);

    const session_id = if (options.session_id.len > 0) options.session_id else try newUuid(a, env);
    var entries: std.ArrayList(Value) = .empty;
    try parsed.side.writeBefore(a, &entries, session_id, now);
    for (messages.items, 0..) |record, n| {
        // The parent is the nearest ancestor that is not a progress entry.
        var parent: ?[]const u8 = null;
        var next = nonEmptyString(record.get("parentUuid"));
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        while (next) |id| {
            const ancestor = by_uuid.get(id) orelse break;
            if (!ancestor.isType("progress")) {
                parent = new_ids.get(id);
                break;
            }
            if (seen.contains(ancestor.uuid)) {
                parent = new_ids.get(ancestor.uuid);
                break;
            }
            try seen.put(a, ancestor.uuid, {});
            next = nonEmptyString(ancestor.get("parentUuid"));
        }
        var entry = try record.object.clone(a);
        if (record.isType("system") and eql(record.str("subtype"), "model_refusal_fallback")) try entry.put(a, "neutralizedByFork", .{ .bool = true });
        if (try remappedAttachment(a, record, &new_ids)) |attachment| try entry.put(a, "attachment", attachment);
        if (try remappedCompactMetadata(a, record, &message_ids)) |metadata| try entry.put(a, "compactMetadata", metadata);
        const source_uuid = record.sourceUuid();
        if (if (source_uuid.len > 0) new_ids.get(source_uuid) else null) |source| {
            if (record.isType("attachment")) {
                var attachment = try record.get("attachment").?.object.clone(a);
                try attachment.put(a, "source_uuid", .{ .string = source });
                try entry.put(a, "attachment", .{ .object = attachment });
            } else {
                // A voice call row folds its queued command.
                var command = try record.command().?.clone(a);
                try command.put(a, "source_uuid", .{ .string = source });
                var fold = try record.get("fold").?.object.clone(a);
                try fold.put(a, "command", .{ .object = command });
                try entry.put(a, "fold", .{ .object = fold });
            }
        }
        try entry.put(a, "uuid", .{ .string = new_ids.get(record.uuid).? });
        try entry.put(a, "parentUuid", if (parent) |p| .{ .string = p } else .null);
        if (record.get("logicalParentUuid")) |logical| {
            const mapped: ?[]const u8 = if (logical == .string) new_ids.get(logical.string) else null;
            try entry.put(a, "logicalParentUuid", if (logical == .null) .null else if (mapped) |m| .{ .string = m } else .null);
        }
        try entry.put(a, "sessionId", .{ .string = session_id });
        if (n == messages.items.len - 1) {
            try entry.put(a, "timestamp", .{ .string = now });
        }
        try entry.put(a, "isSidechain", .{ .bool = false });
        for (fork_reset_fields) |field| _ = entry.orderedRemove(field);
        if (requestSessionId(record)) |id| try entry.put(a, "requestSessionId", .{ .string = id }) else _ = entry.orderedRemove("requestSessionId");
        var forked_from: ObjectMap = .empty;
        try forked_from.put(a, "sessionId", .{ .string = parent_id });
        try forked_from.put(a, "messageUuid", .{ .string = record.uuid });
        try entry.put(a, "forkedFrom", .{ .object = forked_from });
        try entries.append(a, .{ .object = entry });
    }
    try parsed.side.writeAfter(a, &entries, session_id, parent_id, parsed.records, now, try newUuid(a, env));
    if (parsed.side.relocated_cwd.len > 0) {
        var entry: ObjectMap = .empty;
        try entry.put(a, "type", .{ .string = "relocated" });
        try entry.put(a, "sessionId", .{ .string = session_id });
        try entry.put(a, "relocatedCwd", .{ .string = parsed.side.relocated_cwd });
        try entries.append(a, .{ .object = entry });
    }
    var title = jsTrimTitle(options.title);
    if (title.len == 0) {
        const parent_title = try title_mod.transcriptTitle(a, data, sidecar_title);
        title = try std.fmt.allocPrint(a, "{s} (fork)", .{if (parent_title.len > 0) parent_title else "Forked session"});
    }
    var entry: ObjectMap = .empty;
    try entry.put(a, "type", .{ .string = "custom-title" });
    try entry.put(a, "sessionId", .{ .string = session_id });
    try entry.put(a, "customTitle", .{ .string = title });
    try entry.put(a, "uuid", .{ .string = try newUuid(a, env) });
    try entry.put(a, "timestamp", .{ .string = now });
    try entries.append(a, .{ .object = entry });
    var out: std.ArrayList(u8) = .empty;
    for (entries.items) |value| try writeLine(a, &out, value);
    return .{ .session_id = session_id, .bytes = out.items };
}

const jsTrimTitle = title_mod.jsTrim;

/// The session that answered an assistant message (the SDK's RV): its
/// recorded requester, else the session it was forked from, else its own.
fn requestSessionId(record: *const Record) ?[]const u8 {
    if (!record.isType("assistant")) return null;
    if (record.get("requestSessionId")) |v| if (v == .string) return v.string;
    if (member(record.get("forkedFrom"), "sessionId")) |v| if (v == .string) return v.string;
    if (record.get("sessionId")) |v| if (v == .string) return v.string;
    return null;
}

/// An attachment whose message references name forked messages: deferred
/// tool announcements (dropped messages left out), an answer's row, and
/// withdrawn prompts (the SDK's _Ge, gGe, and hGe).
fn remappedAttachment(a: Allocator, record: *const Record, new_ids: *const std.StringHashMapUnmanaged([]const u8)) Allocator.Error!?Value {
    if (!record.isType("attachment")) return null;
    const attachment = record.get("attachment") orelse return null;
    if (attachment != .object) return null;
    const attachment_type = stringOf(attachment.object.get("type"));
    if (eql(attachment_type, "deferred_tools_record")) {
        const announcements = attachment.object.get("nameOnlyAnnouncements") orelse return null;
        if (announcements != .array) return null;
        var mapped: std.json.Array = .init(a);
        for (announcements.array.items) |announcement| {
            if (announcement != .string) continue;
            if (new_ids.get(announcement.string)) |id| try mapped.append(.{ .string = id });
        }
        var copy = try attachment.object.clone(a);
        try copy.put(a, "nameOnlyAnnouncements", .{ .array = mapped });
        return .{ .object = copy };
    }
    if (eql(attachment_type, "attachment_answer")) {
        const row = attachment.object.get("rowUuid") orelse return null;
        if (row != .string) return null;
        const id = new_ids.get(row.string) orelse return null;
        var copy = try attachment.object.clone(a);
        try copy.put(a, "rowUuid", .{ .string = id });
        return .{ .object = copy };
    }
    if (eql(attachment_type, "blocked_prompts_withdrawn")) {
        const prompts = attachment.object.get("prompts") orelse return null;
        const rest = attachment.object.get("rest") orelse return null;
        if (prompts != .array or rest != .array) return null;
        var copy = try attachment.object.clone(a);
        try copy.put(a, "prompts", try remapList(a, prompts.array.items, new_ids));
        try copy.put(a, "rest", try remapList(a, rest.array.items, new_ids));
        return .{ .object = copy };
    }
    return null;
}

fn remapList(a: Allocator, items: []const Value, ids: *const std.StringHashMapUnmanaged([]const u8)) Allocator.Error!Value {
    var list: std.json.Array = .init(a);
    for (items) |item| try list.append(remapUuid(item, ids));
    return .{ .array = list };
}

/// A compact boundary's metadata with its preserved message and segment
/// UUIDs naming the forked messages; null when it names none.
fn remappedCompactMetadata(a: Allocator, record: *const Record, message_ids: *const std.StringHashMapUnmanaged([]const u8)) Allocator.Error!?Value {
    if (!record.isType("system")) return null;
    const metadata = record.get("compactMetadata") orelse return null;
    if (metadata != .object) return null;
    const preserved_messages = metadata.object.get("preservedMessages");
    const preserved_segment = metadata.object.get("preservedSegment");
    if (preserved_messages == null and preserved_segment == null and metadata.object.get("runningTurnSends") == null) return null;
    var out: ObjectMap = .empty;
    for (metadata.object.keys(), metadata.object.values()) |key, value| {
        if (eql(key, "preservedMessages") or eql(key, "preservedSegment") or eql(key, "runningTurnSends")) continue;
        try out.put(a, key, value);
    }
    if (preserved_messages) |value| try out.put(a, "preservedMessages", try remapFields(a, value, &.{ "anchorUuid", "uuids", "allUuids" }, message_ids));
    if (preserved_segment) |value| try out.put(a, "preservedSegment", try remapFields(a, value, &.{ "headUuid", "anchorUuid", "tailUuid" }, message_ids));
    return .{ .object = out };
}

/// `value` with each of `fields` (a UUID or a list of them) mapped to the
/// forked UUIDs; UUIDs not forked stay.
fn remapFields(a: Allocator, value: Value, fields: []const []const u8, ids: *const std.StringHashMapUnmanaged([]const u8)) Allocator.Error!Value {
    if (value != .object) return value;
    var copy = try value.object.clone(a);
    for (fields) |field| {
        const ptr = copy.getPtr(field) orelse continue;
        if (ptr.* == .array) {
            ptr.* = try remapList(a, ptr.array.items, ids);
        } else ptr.* = remapUuid(ptr.*, ids);
    }
    return .{ .object = copy };
}

fn remapUuid(value: Value, ids: *const std.StringHashMapUnmanaged([]const u8)) Value {
    if (value != .string) return value;
    return .{ .string = ids.get(value.string) orelse value.string };
}

/// Appends `value` and a line break as JavaScript's JSON.stringify writes
/// it, except that numbers keep the bytes they were read with
/// (`parse_numbers = false`) rather than JavaScript's shortest form.
fn writeLine(a: Allocator, out: *std.ArrayList(u8), value: Value) Allocator.Error!void {
    try out.appendSlice(a, try agent.json.encodeValue(a, value));
    try out.append(a, '\n');
}

/// A small transcript: a prompt, a progress record, a tool call answered
/// in a parallel record, a sidechain message, a team member's answer, and a
/// custom title.
const fork_fixture =
    \\{"type":"user","uuid":"u1","parentUuid":null,"sessionId":"P","timestamp":"2026-01-01T00:00:00.000Z","isSidechain":false,"message":{"role":"user","content":"hello there"}}
    \\{"type":"progress","uuid":"p1","parentUuid":"u1","sessionId":"P","timestamp":"2026-01-01T00:00:01.000Z"}
    \\{"type":"assistant","uuid":"a1","parentUuid":"p1","sessionId":"P","timestamp":"2026-01-01T00:00:02.000Z","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}
    \\{"type":"user","uuid":"r1","parentUuid":"a1","sessionId":"P","timestamp":"2026-01-01T00:00:03.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok\u001b"}]},"sourceToolAssistantUUID":"a1"}
    \\{"type":"assistant","uuid":"s1","parentUuid":"r1","sessionId":"P","isSidechain":true,"message":{"id":"m9","content":[]}}
    \\{"type":"user","uuid":"u2","parentUuid":"r1","sessionId":"P","timestamp":"2026-01-01T00:00:04.000Z","message":{"content":"second"}}
    \\{"type":"assistant","uuid":"a2","parentUuid":"u2","logicalParentUuid":"a1","sessionId":"P","timestamp":"2026-01-01T00:00:05.000Z","teamName":"x","cost":1.50,"message":{"id":"m2","content":[{"type":"text","text":"done ✓"}]}}
    \\{"type":"custom-title","sessionId":"P","customTitle":"Parent title"}
    \\{"type":"content-replacement","sessionId":"P","replacements":[{"k":1}]}
    \\
;

test "fork copies the main conversation with new IDs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: agent.Env = .{ .io = std.testing.io, .gpa = std.testing.allocator, .environ = std.testing.environ };
    const now = "2026-02-02T00:00:00.000Z";
    const fork = try forkEntries(a, env, fork_fixture, "P", .{}, null, now);
    var lines: std.ArrayList(JsonView) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, fork.bytes, "\n"), '\n');
    while (it.next()) |line| try lines.append(a, JsonView.parseBytes(a, line));
    // The unrecorded request route, u1, a1, r1, u2, a2, the content
    // replacements, and the title.
    try std.testing.expectEqual(@as(usize, 8), lines.items.len);
    try std.testing.expectEqualStrings("unrecorded", lines.items[0].str("provider"));
    const first = lines.items[1];
    const answer = lines.items[2];
    const last = lines.items[5];
    try std.testing.expect(kit.isUuid(fork.session_id));
    try std.testing.expectEqualStrings(fork.session_id, first.str("sessionId"));
    try std.testing.expect(first.get("parentUuid").v.? == .null);
    try std.testing.expectEqualStrings("u1", first.get("forkedFrom").str("messageUuid"));
    try std.testing.expectEqualStrings("P", first.get("forkedFrom").str("sessionId"));
    // The progress record is skipped in the parent chain.
    try std.testing.expectEqualStrings(first.str("uuid"), answer.str("parentUuid"));
    try std.testing.expectEqualStrings(answer.str("uuid"), last.get("logicalParentUuid").string());
    try std.testing.expect(!last.has("teamName"));
    try std.testing.expectEqualStrings(now, last.str("timestamp"));
    try std.testing.expectEqualStrings("2026-01-01T00:00:00.000Z", first.str("timestamp"));
    try std.testing.expectEqualStrings("content-replacement", lines.items[6].str("type"));
    try std.testing.expectEqualStrings("Parent title (fork)", lines.items[7].str("customTitle"));
    // An assistant message records the session that answered it.
    try std.testing.expectEqualStrings("P", answer.str("requestSessionId"));
    try std.testing.expect(!first.has("requestSessionId"));
    // Copied values keep their bytes.
    try std.testing.expect(std.mem.indexOf(u8, fork.bytes, "\"cost\":1.50,") != null);
    try std.testing.expect(std.mem.indexOf(u8, fork.bytes, "ok\\u001b") != null);
    try std.testing.expect(std.mem.indexOf(u8, fork.bytes, "done ✓") != null);

    const cut = try forkEntries(a, env, fork_fixture, "P", .{ .up_to_message_id = "u2", .title = " Mine " }, null, now);
    try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, cut.bytes, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, cut.bytes, "\"customTitle\":\"Mine\"") != null);
    try std.testing.expectError(error.MessageNotFound, forkEntries(a, env, fork_fixture, "P", .{ .up_to_message_id = "missing" }, null, now));
}

test "fork titles fall back to the first prompt" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const transcript = "{\"type\":\"user\",\"uuid\":\"u1\",\"message\":{\"content\":\"<command-name>/x</command-name>\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"u2\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"fix\\nthe bug \"}]}}\n";
    try std.testing.expectEqualStrings("fix the bug", try title_mod.transcriptTitle(a, transcript, null));
    try std.testing.expectEqualStrings("Side", try title_mod.transcriptTitle(a, transcript, "Side"));
    try std.testing.expectEqualStrings("/x", try title_mod.transcriptTitle(a, transcript[0 .. std.mem.indexOfScalar(u8, transcript, '\n').? + 1], null));
}

test "fork times are written as JavaScript writes them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", try isoTime(arena.allocator(), 0));
    try std.testing.expectEqualStrings("2026-10-23T09:05:07.042Z", try isoTime(arena.allocator(), 1792746307042));
}

test "fork writes the transcript next to the parent's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const cwd = "/work/project";
    const parent_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e";
    const project = try std.fs.path.join(a, &.{ "projects", try history.projectDirName(a, cwd) });
    try tmp.dir.createDirPath(io, project);
    const fixture = try std.mem.replaceOwned(u8, a, fork_fixture, "\"P\"", "\"" ++ parent_id ++ "\"");
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ project, parent_id ++ ".jsonl" }), .data = fixture });

    const env: agent.Env = .{ .io = io, .gpa = gpa, .environ = std.testing.environ };
    const created = try @import("provider.zig").create(env, .{});
    defer created.deinit();
    const provider: *Provider = @ptrCast(@alignCast(created.ptr));
    var config_env: types.StringMap = .{};
    try config_env.map.put(a, "CLAUDE_CONFIG_DIR", root);
    const cfg: types.Config = .{ .cwd = cwd, .env = config_env };
    const fork_id = try forkTranscript(provider, a, cfg, parent_id, .{}, null);
    const path = try findTranscript(provider, a, cfg, fork_id, cwd, null);
    try std.testing.expectEqualStrings(project, std.fs.path.dirname(path).?[root.len + 1 ..]);
    const written = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, written, "\n"));
    try std.testing.expectError(error.SessionNotFound, forkTranscript(provider, a, cfg, "1b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e", .{}, null));
}

// Forks for the differential check against the SDK: with
// ACC_FORK_DIFF_DIR set to a Claude config directory holding cases.txt,
// whose lines are "<session>\t<cwd>\t<up to message or empty>", forks
// each case and writes the fork IDs, one per line, to
// <dir>/fork-ids.txt.
test "fork differential entry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const env: agent.Env = .{ .io = io, .gpa = gpa, .environ = std.testing.environ };
    const dir = kit.getEnv(env, "ACC_FORK_DIFF_DIR") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const created = try @import("provider.zig").create(env, .{});
    defer created.deinit();
    const provider: *Provider = @ptrCast(@alignCast(created.ptr));
    var config_env: types.StringMap = .{};
    try config_env.map.put(a, "CLAUDE_CONFIG_DIR", dir);
    const cases = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "cases.txt" }), a, .limited(1 << 20));
    var ids: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, cases, "\n"), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const session = fields.next() orelse continue;
        const cfg: types.Config = .{ .cwd = fields.next() orelse "", .env = config_env };
        const fork_id = try forkTranscript(provider, a, cfg, session, .{ .up_to_message_id = fields.next() orelse "" }, null);
        try ids.appendSlice(a, fork_id);
        try ids.append(a, '\n');
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "fork-ids.txt" }), .data = ids.items });
}
