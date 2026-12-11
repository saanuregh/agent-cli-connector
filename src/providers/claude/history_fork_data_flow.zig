//! The data-flow provenance a fork carries over: the SDK 0.3.341 merge of
//! `data-flow-records` and `data-flow-incomplete` transcript records (its
//! jx, Yje, hV, and AV), ported with its validation so a fork writes the
//! same snapshot the SDK writes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const chain_mod = @import("history_fork_chain.zig");
const stringOf = chain_mod.stringOf;
const jsNumber = chain_mod.jsNumber;
const jsStrictEqual = chain_mod.jsStrictEqual;

/// The record format version the SDK writes and reads.
pub const format_version = 1;
/// Incomplete codes: a main-conversation message written without data
/// flow tracking, records that did not validate, and a compaction no
/// snapshot covers.
pub const code_untracked_message = 11;
pub const code_invalid_records = 12;
pub const code_uncovered_compaction = 13;

/// The tool name of a call the SDK refused; a real record replaces it.
const refused_call = "refused.call";
/// The longest string the SDK accepts as an identifier, in UTF-16 units.
const max_identifier_units = 256;

/// The records and incomplete codes of one session.
pub const Entry = struct {
    records: std.ArrayList(Value) = .empty,
    incomplete: ?std.ArrayList(i64) = null,

    /// Adds `code` unless the entry has it (the SDK's Vs).
    pub fn mark(entry: *Entry, a: Allocator, code: i64) Allocator.Error!void {
        if (entry.incomplete) |list| if (std.mem.indexOfScalar(i64, list.items, code) != null) return;
        if (entry.incomplete == null) entry.incomplete = .empty;
        try entry.incomplete.?.append(a, code);
    }
};

/// Data flow by session ID, in first-seen order.
pub const DataFlow = struct {
    entries: std.StringArrayHashMapUnmanaged(*Entry) = .empty,
    /// Sessions with a main-conversation compaction no snapshot followed.
    uncovered: std.StringHashMapUnmanaged(void) = .empty,

    /// The entry of `session_id`, created empty (the SDK's Gx).
    pub fn entry(flow: *DataFlow, a: Allocator, session_id: []const u8) Allocator.Error!*Entry {
        const gop = try flow.entries.getOrPut(a, session_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = try a.create(Entry);
            gop.value_ptr.*.* = .{};
        }
        return gop.value_ptr.*;
    }

    pub fn markAll(flow: *DataFlow, a: Allocator, code: i64) Allocator.Error!void {
        for (flow.entries.values()) |e| try e.mark(a, code);
    }

    /// Applies a data-flow record of session `session_id`.
    pub fn observe(flow: *DataFlow, a: Allocator, record: *const ObjectMap, session_id: []const u8) Allocator.Error!void {
        const target = try flow.entry(a, session_id);
        try apply(a, record, target, flow.entries.values());
        if (eql(stringOf(record.get("type")), "data-flow-records") and jsStrictEqual(record.get("snapshot"), .{ .bool = true }))
            _ = flow.uncovered.remove(session_id);
    }

    /// Every session's records merged into one snapshot, or null when the
    /// parent `parent_id` has none (the SDK's AV and hV).
    pub fn merged(flow: *const DataFlow, a: Allocator, parent_id: []const u8) Allocator.Error!?Entry {
        if (!flow.entries.contains(parent_id)) return null;
        var all: std.json.Array = .init(a);
        for (flow.entries.values()) |e| try all.appendSlice(e.records.items);
        var record: ObjectMap = .empty;
        try record.put(a, "type", .{ .string = "data-flow-records" });
        try record.put(a, "v", .{ .integer = format_version });
        try record.put(a, "records", .{ .array = all });
        var out: Entry = .{};
        try apply(a, &record, &out, &.{});
        for (flow.entries.values()) |e| if (e.incomplete) |codes| for (codes.items) |code| try out.mark(a, code);
        for (flow.entries.keys()) |id| if (flow.uncovered.contains(id)) {
            try out.mark(a, code_uncovered_compaction);
            break;
        };
        return out;
    }
};

/// Merges one data-flow record into `target`; `all` are every session's
/// entries, `target` among them (the SDK's jx). Response records listed
/// by a later one are dropped there too.
fn apply(a: Allocator, record: *const ObjectMap, target: *Entry, all: []const *Entry) Allocator.Error!void {
    const record_type = stringOf(record.get("type"));
    if (eql(record_type, "data-flow-incomplete")) {
        for (try incompleteCodes(a, record.get("codes"))) |code| try target.mark(a, code);
        return;
    }
    if (!eql(record_type, "data-flow-records")) return;
    if ((jsNumber(record.get("v")) orelse return target.mark(a, code_invalid_records)) != format_version) return target.mark(a, code_invalid_records);
    const list = record.get("records") orelse return target.mark(a, code_invalid_records);
    if (list != .array) return target.mark(a, code_invalid_records);
    var valid: std.ArrayList(Value) = .empty;
    for (list.array.items) |item| if (try normalize(a, item)) |n| try valid.append(a, n);
    if (valid.items.len < list.array.items.len) try target.mark(a, code_invalid_records);

    // The trailing response records are merged again with the new ones.
    var start: usize = target.records.items.len;
    while (start > 0 and isResponse(target.records.items[start - 1])) start -= 1;
    const trailing = try a.dupe(Value, target.records.items[start..]);
    target.records.shrinkRetainingCapacity(start);
    const snapshot = jsStrictEqual(record.get("snapshot"), .{ .bool = true });
    var responses: std.StringArrayHashMapUnmanaged(Value) = .empty;
    if (!snapshot) for (trailing) |r| try responses.put(a, responseId(r), r);
    var calls: std.ArrayList(Value) = .empty;
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (valid.items) |r| {
        if (!isResponse(r)) {
            try calls.append(a, r);
            continue;
        }
        for (r.object.get("listed").?.array.items) |id| {
            _ = responses.orderedRemove(id.string);
            try listed.put(a, id.string, {});
        }
        var stored = try r.object.clone(a);
        _ = stored.orderedRemove("listed");
        try responses.put(a, responseId(r), .{ .object = stored });
    }
    if (listed.count() > 0) for (all) |e| {
        var last: ?Value = null;
        var i = e.records.items.len;
        while (i > 0) {
            i -= 1;
            const r = e.records.items[i];
            if (!isResponse(r) or listed.contains(responseId(r))) {
                last = r;
                break;
            }
        }
        if (last == null or !isResponse(last.?)) continue;
        var kept: std.ArrayList(Value) = .empty;
        for (e.records.items) |r| if (!isResponse(r) or !listed.contains(responseId(r))) try kept.append(a, r);
        e.records = kept;
    };
    if (snapshot) {
        var records: std.ArrayList(Value) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (calls.items) |r| {
            if (try key(a, r)) |k| {
                if (seen.contains(k)) continue;
                try seen.put(a, k, {});
            }
            try records.append(a, r);
        }
        try records.appendSlice(a, responses.values());
        target.records = records;
        return;
    }
    if (calls.items.len == 0) return target.records.appendSlice(a, responses.values());
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    for (target.records.items, 0..) |r, i| if (try key(a, r)) |k| try index.put(a, k, i);
    for (calls.items) |r| {
        const k = try key(a, r);
        const at = if (k) |found| index.get(found) else null;
        const existing = at orelse {
            try target.records.append(a, r);
            if (k) |found| try index.put(a, found, target.records.items.len - 1);
            continue;
        };
        const previous = target.records.items[existing];
        if (replaces(r, previous)) {
            target.records.items[existing] = r;
            continue;
        }
        const no_message = jsStrictEqual(r.object.get("no_message"), .{ .bool = true });
        const web = r.object.get("web");
        if ((no_message and !jsStrictEqual(previous.object.get("no_message"), .{ .bool = true })) or web != null) {
            var updated = try previous.object.clone(a);
            if (no_message) try updated.put(a, "no_message", .{ .bool = true });
            if (web) |w| try updated.put(a, "web", w);
            target.records.items[existing] = .{ .object = updated };
        }
    }
    try target.records.appendSlice(a, responses.values());
}

fn isResponse(record: Value) bool {
    return record.object.get("response_id") != null;
}

fn responseId(record: Value) []const u8 {
    return record.object.get("response_id").?.string;
}

/// Whether call record `new` replaces `old` (the SDK's PM): a real record
/// replaces a refused call, and a fresh one a carried one.
fn replaces(new: Value, old: Value) bool {
    if (eql(stringOf(new.object.get("tool_name")), refused_call)) return false;
    if (eql(stringOf(old.object.get("tool_name")), refused_call)) return true;
    return jsStrictEqual(old.object.get("carried"), .{ .bool = true }) and !jsStrictEqual(new.object.get("carried"), .{ .bool = true });
}

/// The identity of a call record (the SDK's kg), or null.
fn key(a: Allocator, record: Value) Allocator.Error!?[]const u8 {
    const r = record.object;
    var parts: std.ArrayList([]const u8) = .empty;
    const tool_name = stringOf(r.get("tool_name"));
    if (r.get("tool_use_id")) |id| {
        if (r.get("inner_call_index")) |index| {
            try parts.append(a, try std.fmt.allocPrint(a, "call\n{s}\n{d}\n{s}", .{ id.string, index.integer, tool_name }));
        } else try parts.append(a, try std.fmt.allocPrint(a, "call\n{s}\n", .{id.string}));
    } else if (r.get("event_id")) |id| {
        const index = if (r.get("inner_call_index")) |i| try std.fmt.allocPrint(a, "{d}", .{i.integer}) else "";
        try parts.append(a, try std.fmt.allocPrint(a, "event\n{s}\n{s}\n{s}", .{ id.string, tool_name, index }));
    } else return null;
    const source = r.get("source");
    const touched = r.get("touched");
    try parts.append(a, if (source) |s| stringOf(s.object.get("type")) else "");
    try parts.append(a, if (source) |s| stringOf(s.object.get("id")) else "");
    for ([_][]const u8{ "kind", "id", "action", "to" }) |field| try parts.append(a, if (touched) |t| stringOf(t.object.get(field)) else "");
    if (touched) |t| {
        if (t.object.get("version")) |v| try parts.append(a, v.string);
        if (t.object.get("previous_version")) |v| try parts.append(a, try std.fmt.allocPrint(a, "previous {s}", .{v.string}));
        if (t.object.get("created") != null) try parts.append(a, "created");
    }
    return try std.mem.join(a, "\n", parts.items);
}

/// The codes of a data-flow-incomplete record: each integer from 1 to 255,
/// anything else as 1, without repeats; [1] when none (the SDK's AM).
fn incompleteCodes(a: Allocator, value: ?Value) Allocator.Error![]const i64 {
    var out: std.ArrayList(i64) = .empty;
    if (value) |v| if (v == .array) for (v.array.items) |item| {
        const n = jsNumber(item);
        const code: i64 = if (n != null and n.? == @trunc(n.?) and n.? >= 1 and n.? <= 255) @intFromFloat(n.?) else 1;
        if (std.mem.indexOfScalar(i64, out.items, code) == null) try out.append(a, code);
    };
    if (out.items.len == 0) try out.append(a, 1);
    return out.items;
}

/// A string the SDK accepts as an identifier (its Wn): 1 to 256 UTF-16
/// units without control characters.
pub fn isIdentifier(value: ?Value) bool {
    const v = value orelse return false;
    if (v != .string or v.string.len == 0) return false;
    for (v.string) |c| if (c < 0x20 or c == 0x7f) return false;
    return utf16Units(v.string) <= max_identifier_units;
}

fn utf16Units(s: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

/// An API response ID (the SDK's pV).
fn isResponseId(value: Value) bool {
    if (value != .string) return false;
    var rest = value.string;
    if (!std.mem.startsWith(u8, rest, "msg_")) return false;
    rest = rest[4..];
    if (std.mem.startsWith(u8, rest, "staging_")) {
        if (alnum(rest[8..], 1, 64)) return true;
    } else if (std.mem.startsWith(u8, rest, "local_")) {
        if (alnum(rest[6..], 1, 64)) return true;
    }
    return alnum(rest, 1, 64);
}

fn alnum(s: []const u8, min: usize, max: usize) bool {
    if (s.len < min or s.len > max) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// Characters of `[\w.-]`.
fn wordish(s: []const u8, min: usize, max: usize) bool {
    if (s.len < min or s.len > max) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    return true;
}

/// A plugin ID the SDK keeps (its Bx).
fn isPluginId(value: Value) bool {
    if (value != .string) return false;
    const s = value.string;
    if (eql(s, "third_party") or eql(s, "local") or eql(s, "unknown")) return true;
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    return wordish(s[0..at], 1, 128) and wordish(s[at + 1 ..], 1, 64);
}

/// A lowercase UUID that is not all zeros (the SDK's dV).
fn isDirectoryId(value: Value) bool {
    if (value != .string or !kit.isUuid(value.string)) return false;
    var nonzero = false;
    for (value.string) |c| {
        if (std.ascii.isUpper(c)) return false;
        if (c != '0' and c != '-') nonzero = true;
    }
    return nonzero;
}

fn memoryVersion(value: Value) bool {
    if (value != .string or !std.mem.startsWith(u8, value.string, "memver_")) return false;
    const rest = value.string[7..];
    if (rest.len < 1 or rest.len > 120) return false;
    for (rest) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn oneOf(value: ?Value, options: []const []const u8) ?[]const u8 {
    const v = value orelse return null;
    if (v != .string) return null;
    for (options) |o| if (eql(v.string, o)) return o;
    return null;
}

fn isNumberIn(value: Value, options: []const f64) bool {
    const n = jsNumber(value) orelse return false;
    return std.mem.indexOfScalar(f64, options, n) != null;
}

/// A record in the SDK's normal form, or null when it does not validate
/// (the SDK's Yje).
fn normalize(a: Allocator, value: Value) Allocator.Error!?Value {
    if (value != .object) return null;
    const e = value.object;
    var n: ObjectMap = .empty;
    if (e.get("response_id")) |id| {
        if (!isResponseId(id)) return null;
        try n.put(a, "response_id", id);
        var listed: std.json.Array = .init(a);
        if (e.get("listed")) |l| if (l == .array) for (l.array.items) |item| if (isResponseId(item)) try listed.append(item);
        try n.put(a, "listed", .{ .array = listed });
        if (isIdentifier(e.get("mark_sent_by"))) try n.put(a, "mark_sent_by", e.get("mark_sent_by").?);
        return .{ .object = n };
    }
    if (e.get("tool_name")) |name| if (name == .string) try n.put(a, "tool_name", name);
    if (isIdentifier(e.get("tool_use_id"))) try n.put(a, "tool_use_id", e.get("tool_use_id").?);
    if (isIdentifier(e.get("event_id"))) try n.put(a, "event_id", e.get("event_id").?);
    if (!n.contains("tool_use_id") and !n.contains("event_id")) return null;
    if (n.contains("tool_use_id") and !n.contains("tool_name")) try n.put(a, "tool_name", .{ .string = "" });
    if (e.get("inner_call_index")) |index| {
        const number = jsNumber(index) orelse return null;
        if (number != @trunc(number) or number < 0 or number >= 2147483648.0) return null;
        try n.put(a, "inner_call_index", .{ .integer = @intFromFloat(number) });
    }
    for ([_][]const u8{ "no_message", "implicit", "carried" }) |flag| {
        if (jsStrictEqual(e.get(flag), .{ .bool = true })) try n.put(a, flag, .{ .bool = true });
    }
    if (e.get("server")) |server| try n.put(a, "server", try normalizeServer(a, server));
    if (isIdentifier(e.get("mcp_tool_name"))) try n.put(a, "mcp_tool_name", e.get("mcp_tool_name").?);
    if (try normalizeWeb(a, e.get("web"))) |web| try n.put(a, "web", web);
    if (e.get("plugin_id")) |plugin| try n.put(a, "plugin_id", if (isPluginId(plugin)) plugin else .{ .string = "unknown" });
    if (e.get("source")) |source| {
        if (source != .object or !isIdentifier(source.object.get("type"))) return null;
        const id = source.object.get("id") orelse return null;
        if (!(isIdentifier(id) or id == .null)) return null;
        var s: ObjectMap = .empty;
        try s.put(a, "type", source.object.get("type").?);
        try s.put(a, "id", id);
        try n.put(a, "source", .{ .object = s });
        if (eql(source.object.get("type").?.string, "claude_code_session")) {
            if (oneOf(e.get("file"), &.{ "transcript", "other" })) |file| try n.put(a, "file", .{ .string = file });
        }
    }
    if (e.get("touched")) |touched| try n.put(a, "touched", (try normalizeTouched(a, touched)) orelse return null);
    return .{ .object = n };
}

/// The SDK's xM: one to eight web markers, each [0..4] or [0|1, 0, 1|2].
fn normalizeWeb(a: Allocator, value: ?Value) Allocator.Error!?Value {
    const v = value orelse return null;
    if (v != .array or v.array.items.len == 0 or v.array.items.len > 8) return null;
    var out: std.json.Array = .init(a);
    for (v.array.items) |marker| {
        if (marker != .array) return null;
        const m = marker.array.items;
        var copy: std.json.Array = .init(a);
        if (m.len == 1 and isNumberIn(m[0], &.{ 0, 1, 2, 3, 4 })) {
            try copy.append(.{ .integer = @intFromFloat(jsNumber(m[0]).?) });
        } else if (m.len == 3 and isNumberIn(m[0], &.{ 0, 1 }) and isNumberIn(m[1], &.{0}) and isNumberIn(m[2], &.{ 1, 2 })) {
            for (m) |x| try copy.append(.{ .integer = @intFromFloat(jsNumber(x).?) });
        } else return null;
        try out.append(.{ .array = copy });
    }
    return .{ .array = out };
}

/// The SDK's jje: a server the record names, "unknown" when it does not
/// validate.
fn normalizeServer(a: Allocator, value: Value) Allocator.Error!Value {
    var out: ObjectMap = .empty;
    const known = try serverKind(a, value);
    if (known) |k| out = k else try out.put(a, "type", .{ .string = "unknown" });
    if (!eql(stringOf(out.get("type")), "client_configured") or value != .object) return .{ .object = out };
    if (value.object.get("directory_id")) |d| if (isDirectoryId(d)) try out.put(a, "directory_id", d);
    if (value.object.get("plugin_id")) |plugin| if (isPluginId(plugin)) {
        try out.put(a, "plugin_id", plugin);
        return .{ .object = out };
    };
    if (out.get("plugin_id_hash") == null and value.object.get("plugin_id") == null) return .{ .object = out };
    try out.put(a, "plugin_id", .{ .string = "unknown" });
    return .{ .object = out };
}

/// The SDK's hS.
fn serverKind(a: Allocator, value: Value) Allocator.Error!?ObjectMap {
    if (value != .object) return null;
    const v = value.object;
    const server_type = stringOf(v.get("type"));
    var out: ObjectMap = .empty;
    if (eql(server_type, "anthropic")) {
        if (!isIdentifier(v.get("id"))) return null;
        try out.put(a, "type", .{ .string = "anthropic" });
        try out.put(a, "id", v.get("id").?);
        return out;
    }
    if (eql(server_type, "claude_ai_connector")) {
        if (!isIdentifier(v.get("id"))) return null;
        const directory = v.get("directory_id") orelse return null;
        if (!(directory == .null or isIdentifier(directory))) return null;
        try out.put(a, "type", .{ .string = "claude_ai_connector" });
        try out.put(a, "id", .{ .string = (try connectorUuid(a, v.get("id").?.string)) orelse v.get("id").?.string });
        try out.put(a, "directory_id", directory);
        return out;
    }
    if (eql(server_type, "client_configured")) {
        const transport = oneOf(v.get("transport"), &.{ "stdio", "http", "in_process" }) orelse return null;
        const hash = v.get("plugin_id_hash");
        if (hash != null and !isIdentifier(hash)) return null;
        try out.put(a, "type", .{ .string = "client_configured" });
        try out.put(a, "transport", .{ .string = transport });
        if (hash) |h| try out.put(a, "plugin_id_hash", h);
        return out;
    }
    return null;
}

/// The UUID a connector ID "<prefix>_01<base58>" encodes (the SDK's uV).
fn connectorUuid(a: Allocator, id: []const u8) Allocator.Error!?[]const u8 {
    const underscore = std.mem.lastIndexOfScalar(u8, id, '_') orelse return null;
    const suffix = id[underscore + 1 ..];
    if (!std.mem.startsWith(u8, suffix, "01")) return null;
    const digits = suffix[2..];
    if (digits.len != 22) return null;
    const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
    var n: u256 = 0;
    for (digits) |c| {
        const d = std.mem.indexOfScalar(u8, alphabet, c) orelse return null;
        n = n * 58 + d;
    }
    if (n >> 128 != 0) return null;
    const hex = try std.fmt.allocPrint(a, "{x:0>32}", .{@as(u128, @intCast(n))});
    return try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

/// The SDK's touched validation: what the call read, wrote, or copied.
fn normalizeTouched(a: Allocator, value: Value) Allocator.Error!?Value {
    if (value != .object) return null;
    const s = value.object;
    const kind = oneOf(s.get("kind"), &.{ "artifact", "memory", "session" }) orelse return null;
    const action = oneOf(s.get("action"), &.{ "read", "write", "copy" }) orelse return null;
    const id = s.get("id") orelse return null;
    if (!(isIdentifier(id) or id == .null)) return null;
    const to = s.get("to");
    if (to != null and !isIdentifier(to)) return null;
    const version = s.get("version");
    const previous = s.get("previous_version");
    const created = s.get("created");
    const memory_write = eql(kind, "memory") and eql(action, "write") and id != .null;
    if (version) |v| if (!(eql(kind, "memory") and !eql(action, "copy") and id != .null and memoryVersion(v))) return null;
    if (previous) |p| if (!(memory_write and memoryVersion(p))) return null;
    if (created) |c| if (!(memory_write and jsStrictEqual(c, .{ .bool = true }))) return null;
    if (previous != null and created != null) return null;
    if ((previous != null or created != null) and (version == null or jsStrictEqual(previous, version))) return null;
    var out: ObjectMap = .empty;
    try out.put(a, "kind", .{ .string = kind });
    try out.put(a, "id", id);
    try out.put(a, "action", .{ .string = action });
    if (to) |t| try out.put(a, "to", t);
    if (version) |v| try out.put(a, "version", v);
    if (previous) |p| try out.put(a, "previous_version", p);
    if (created != null) try out.put(a, "created", .{ .bool = true });
    return .{ .object = out };
}

test "data flow merges records as the SDK does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var flow: DataFlow = .{};
    const lines = [_][]const u8{
        \\{"type":"data-flow-records","v":1,"sessionId":"P","records":[{"tool_name":"refused.call","tool_use_id":"t1"},{"response_id":"msg_a1","listed":[]},{"tool_use_id":"t2","inner_call_index":1.0,"web":[[1],[0,0,2]],"bogus":1},{"event_id":"e1","source":null}]}
        ,
        \\{"type":"data-flow-records","v":1,"sessionId":"P","records":[{"tool_name":"Bash","tool_use_id":"t1"},{"response_id":"msg_b2","listed":["msg_a1"]}]}
        ,
        \\{"type":"data-flow-incomplete","sessionId":"P","codes":[3,3,"x",900]}
    };
    for (lines) |line| {
        const value = try std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false });
        try flow.observe(a, &value.object, "P");
    }
    try std.testing.expect(try flow.merged(a, "Q") == null);
    const merged = (try flow.merged(a, "P")).?;
    var list: std.json.Array = .init(a);
    try list.appendSlice(merged.records.items);
    const records = try agent.json.encodeValue(a, .{ .array = list });
    try std.testing.expectEqualStrings(
        \\[{"tool_name":"Bash","tool_use_id":"t1"},{"tool_name":"","tool_use_id":"t2","inner_call_index":1,"web":[[1],[0,0,2]]},{"response_id":"msg_b2"}]
    , records);
    try std.testing.expectEqualSlices(i64, &.{ 12, 3, 1 }, merged.incomplete.?.items);
}

test "connector IDs decode to UUIDs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("00000000-0000-0000-0000-000000000039", (try connectorUuid(a, "mcpsrv_01111111111111111111111z")).?);
    try std.testing.expect(try connectorUuid(a, "mcpsrv_02abc") == null);
    try std.testing.expect(try connectorUuid(a, "mcpsrv_01zzzzzzzzzzzzzzzzzzzzzz") == null);
}
