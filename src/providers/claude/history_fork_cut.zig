//! The cut of the offline fork at a message (the SDK's upToMessageId):
//! the slice up to the message, a dangling compact boundary trimmed, and
//! the compacted segments the cut leaves behind dropped.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;

const chain_mod = @import("history_fork_chain.zig");
const Record = chain_mod.Record;
const ForkError = chain_mod.ForkError;
const conversationChain = chain_mod.conversationChain;
const Found = chain_mod.Found;
const newUuid = chain_mod.newUuid;
const copyObject = chain_mod.copyObject;
const member = chain_mod.member;
const stringOf = chain_mod.stringOf;
const nonEmptyString = chain_mod.nonEmptyString;
const jsStrictEqual = chain_mod.jsStrictEqual;
const jsNumber = chain_mod.jsNumber;

/// The records up to message `up_to` (a UUID, or the source UUID of a
/// queued command), found on the conversation chain first, with a trailing
/// compact boundary the cut leaves dangling and compacted segments the cut
/// leaves behind dropped. Kept plugin state rows hanging off the cut point
/// follow it.
pub fn sliceUpTo(a: Allocator, env: agent.Env, records: []const *const Record, up_to: []const u8) ForkError![]const *const Record {
    const chain = try conversationChain(a, records, null);
    var first_index: std.StringHashMapUnmanaged(usize) = .empty;
    for (records, 0..) |record, i| {
        const gop = try first_index.getOrPut(a, record.uuid);
        if (!gop.found_existing) gop.value_ptr.* = i;
    }
    var chain_end: isize = -1;
    for (chain) |record| if (first_index.get(record.uuid)) |i| {
        chain_end = @max(chain_end, @as(isize, @intCast(i)));
    };
    var candidates: std.ArrayList(*const Record) = .empty;
    try candidates.appendSlice(a, chain);
    try candidates.appendSlice(a, records[@intCast(chain_end + 1)..]);
    const end: usize = if (findMessage(candidates.items, up_to)) |k|
        first_index.get(candidates.items[k].uuid) orelse return error.MessageNotFound
    else
        findMessage(records, up_to) orelse return error.MessageNotFound;
    const trimmed = try trimTrailingBoundary(a, records[0 .. end + 1]);
    var out: std.ArrayList(*const Record) = .empty;
    try out.appendSlice(a, try dropCompactedSegments(a, env, try detachBoundaries(a, records[end].uuid, trimmed)));
    // The SDK's kept-state carry: non-message rows after the cut that hang
    // off its last record; kept plugin state rows among them are relinked
    // to the end of the fork.
    var reached: std.StringHashMapUnmanaged(void) = .empty;
    const reached_absent = out.items.len == 0;
    if (out.items.len > 0) try reached.put(a, out.items[out.items.len - 1].uuid, {});
    for (records[end + 1 ..]) |record| {
        if (record.isType("user") or record.isType("assistant")) continue;
        const parent = record.get("parentUuid");
        const hangs = if (parent) |p| (p == .string and reached.contains(p.string)) else reached_absent;
        if (!hangs) continue;
        try reached.put(a, record.uuid, {});
        if (!record.isType("system") or !jsStrictEqual(record.get("content"), .{ .string = "" })) continue;
        if (!eql(stringOf(member(record.get("pluginRow"), "name")), "state:kept")) continue;
        var object = try record.object.clone(a);
        try object.put(a, "parentUuid", if (out.items.len > 0) .{ .string = out.items[out.items.len - 1].uuid } else .null);
        const kept = try a.create(Record);
        kept.* = .{ .object = try copyObject(a, object), .uuid = record.uuid };
        try out.append(a, kept);
    }
    return out.items;
}

/// A compact boundary the SDK treats as real: not the zero-length marker
/// whose anchor is itself (its IV and DV).
fn isCompactBoundary(record: *const Record) bool {
    return record.isType("system") and eql(record.str("subtype"), "compact_boundary") and !isZeroBoundary(record);
}

fn isZeroBoundary(record: *const Record) bool {
    const metadata = record.get("compactMetadata") orelse return false;
    if (metadata != .object) return false;
    const duration = metadata.object.get("durationMs") orelse return false;
    if ((jsNumber(duration) orelse return false) != 0) return false;
    const anchor = preservedAnchor(record) orelse return false;
    return jsStrictEqual(anchor, .{ .string = record.uuid });
}

/// The anchorUuid of a boundary's preserved messages or segment (the SDK's
/// yS), or null.
fn preservedAnchor(record: *const Record) ?Value {
    const metadata = record.get("compactMetadata") orelse return null;
    if (metadata != .object) return null;
    const messages = metadata.object.get("preservedMessages");
    const preserved = if (messages != null and messages.? != .null) messages else metadata.object.get("preservedSegment");
    const p = preserved orelse return null;
    if (p != .object) return null;
    return p.object.get("anchorUuid");
}

/// The UUIDs a boundary preserves (the SDK's Z_): the preserved message
/// UUIDs, then the preserved segment's head and tail.
fn preservedIds(a: Allocator, record: *const Record) Allocator.Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    const metadata = record.get("compactMetadata") orelse return out.items;
    if (metadata != .object) return out.items;
    if (metadata.object.get("preservedMessages")) |messages| if (messages == .object) {
        if (messages.object.get("uuids")) |uuids| if (uuids == .array) try out.appendSlice(a, uuids.array.items);
    };
    if (metadata.object.get("preservedSegment")) |segment| if (segment == .object) {
        try out.append(a, segment.object.get("headUuid") orelse .null);
        try out.append(a, segment.object.get("tailUuid") orelse .null);
    };
    return out.items;
}

fn containsString(values: []const Value, id: []const u8) bool {
    for (values) |v| if (v == .string and eql(v.string, id)) return true;
    return false;
}

/// The SDK's pGe: a compact boundary after the last message of the cut,
/// with what it alone keeps, is left out, back to the message it hangs off.
fn trimTrailingBoundary(a: Allocator, slice: []const *const Record) Allocator.Error![]const *const Record {
    var last_message: isize = -1;
    for (slice, 0..) |record, i| if (record.isMessage()) {
        last_message = @intCast(i);
    };
    const boundary_index = for (slice, 0..) |record, i| {
        if (@as(isize, @intCast(i)) > last_message and isCompactBoundary(record)) break i;
    } else return slice;
    const boundary = slice[boundary_index];
    const before = slice[0..boundary_index];
    var ids: std.ArrayList(Value) = .empty;
    const self_anchored = if (preservedAnchor(boundary)) |anchor| jsStrictEqual(anchor, .{ .string = boundary.uuid }) else false;
    if (!self_anchored) {
        try ids.appendSlice(a, try preservedIds(a, boundary));
        try ids.append(a, boundary.get("logicalParentUuid") orelse .null);
    }
    var found: isize = -1;
    var i = before.len;
    while (i > 0) {
        i -= 1;
        if (containsString(ids.items, before[i].uuid)) {
            found = @intCast(i);
            break;
        }
    }
    var previous: ?*const Record = null;
    i = before.len;
    while (i > 0) {
        i -= 1;
        if (before[i].isType("system") and eql(before[i].str("subtype"), "compact_boundary")) {
            previous = before[i];
            break;
        }
    }
    var anchor_index: isize = -1;
    if (found >= 0) if (previous) |p| if (!isZeroBoundary(p) and containsString(try preservedIds(a, p), before[@intCast(found)].uuid)) {
        const anchor = preservedAnchor(p);
        i = before.len;
        while (i > 0) {
            i -= 1;
            if (if (anchor) |value| jsStrictEqual(.{ .string = before[i].uuid }, value) else false) {
                anchor_index = @intCast(i);
                break;
            }
        }
    };
    const upto = @max(found, anchor_index);
    const kept = if (upto < 0) before else before[0..@intCast(upto + 1)];
    for (kept) |record| if (!record.isType("progress")) return kept;
    return slice;
}

/// The SDK's fGe: boundaries anchored at the cut message lose their
/// preserved blocks, which would pull the dropped part back in.
fn detachBoundaries(a: Allocator, cut: []const u8, slice: []const *const Record) Allocator.Error![]const *const Record {
    var out: ?[]*const Record = null;
    for (slice, 0..) |record, i| {
        if (!isCompactBoundary(record)) continue;
        const anchor = preservedAnchor(record) orelse continue;
        if (!jsStrictEqual(anchor, .{ .string = cut })) continue;
        const metadata = record.get("compactMetadata").?;
        if (metadata != .object) continue;
        var trimmed = try metadata.object.clone(a);
        for ([_][]const u8{ "preservedMessages", "preservedSegment", "postTokens" }) |key| _ = trimmed.orderedRemove(key);
        var object = try record.object.clone(a);
        try object.put(a, "compactMetadata", .{ .object = trimmed });
        const copy = try a.create(Record);
        copy.* = .{ .object = try copyObject(a, object), .uuid = record.uuid };
        if (out == null) out = try a.dupe(*const Record, slice);
        out.?[i] = copy;
    }
    return out orelse slice;
}

fn findMessage(records: []const *const Record, id: []const u8) ?usize {
    for (records, 0..) |record, i| if (eql(record.uuid, id)) return i;
    for (records, 0..) |record, i| if (eql(record.sourceUuid(), id)) return i;
    return null;
}

/// The SDK's cut repair: compact boundaries (and the segments under them)
/// that the cut conversation no longer reaches are left out, until the
/// conversation chain of the slice is what it was with the cut.
fn dropCompactedSegments(a: Allocator, env: agent.Env, slice: []const *const Record) Allocator.Error![]const *const Record {
    if (slice.len == 0) return slice;
    const last = slice[slice.len - 1];
    const reset = try a.alloc(*const Record, slice.len);
    for (slice, reset) |record, *copy| {
        const r = try a.create(Record);
        r.* = record.*;
        r.reset = true;
        copy.* = r;
    }
    var sentinel_object: std.json.ObjectMap = .empty;
    const sentinel_uuid = try newUuid(a, env);
    try sentinel_object.put(a, "type", .{ .string = "system" });
    try sentinel_object.put(a, "uuid", .{ .string = sentinel_uuid });
    try sentinel_object.put(a, "parentUuid", .{ .string = last.uuid });
    if (last.get("sessionId")) |v| try sentinel_object.put(a, "sessionId", v);
    if (last.get("timestamp")) |v| try sentinel_object.put(a, "timestamp", v);
    const sentinel = try a.create(Record);
    sentinel.* = .{ .object = try copyObject(a, sentinel_object), .uuid = sentinel_uuid };
    const with_sentinel = try a.alloc(*const Record, slice.len + 1);
    @memcpy(with_sentinel[0..slice.len], reset);
    with_sentinel[slice.len] = sentinel;
    const cut_chain = try conversationChain(a, with_sentinel, null);

    var state: CutState = .{ .slice = slice, .left_out = .empty };
    for (slice, 0..) |record, i| {
        const gop = try state.index.getOrPut(a, record.uuid);
        if (!gop.found_existing) gop.value_ptr.* = i;
        try state.by_uuid.put(a, record.uuid, record);
    }
    state.start = if (cut_chain.len > 0) state.index.get(cut_chain[0].uuid) orelse return slice else return slice;
    var cut_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (cut_chain) |record| try cut_ids.put(a, record.uuid, {});
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(a, last.uuid);
    for (cut_chain) |record| try roots.append(a, record.uuid);
    for (roots.items) |root| {
        var current = state.by_uuid.get(root);
        while (current) |record| {
            if (state.live.contains(record.uuid)) break;
            try state.live.put(a, record.uuid, {});
            current = if (nonEmptyString(record.get("parentUuid"))) |p| state.by_uuid.get(p) else null;
        }
    }
    for (slice) |record| {
        if (!record.isType("system") or !eql(record.str("subtype"), "compact_boundary") or !state.droppable(record)) continue;
        if (preservesLive(record, &state.live)) continue;
        try state.leaveOut(a, record);
    }
    while (true) {
        var remaining: std.ArrayList(*const Record) = .empty;
        for (reset) |record| if (!state.left_out.contains(record.uuid)) try remaining.append(a, record);
        var found: Found = .{};
        const chain = try conversationChain(a, remaining.items, &found);
        const unchanged = chain.len == cut_ids.count() and for (chain) |record| {
            if (!cut_ids.contains(record.uuid)) break false;
        } else true;
        if (unchanged) break;
        const terminal = found.terminal orelse break;
        if (!state.droppable(terminal)) break;
        try state.leaveOut(a, terminal);
    }
    if (state.left_out.count() == 0) return slice;
    var out: std.ArrayList(*const Record) = .empty;
    for (slice) |record| if (!state.left_out.contains(record.uuid)) try out.append(a, record);
    return out.items;
}

/// Whether a compact boundary preserves a message the cut conversation
/// still reaches.
fn preservesLive(record: *const Record, live: *const std.StringHashMapUnmanaged(void)) bool {
    const metadata = record.get("compactMetadata") orelse return false;
    if (metadata != .object) return false;
    if (metadata.object.get("preservedMessages")) |messages| if (messages == .object) {
        if (messages.object.get("uuids")) |uuids| if (uuids == .array) for (uuids.array.items) |id| {
            if (id == .string and live.contains(id.string)) return true;
        };
    };
    if (metadata.object.get("preservedSegment")) |segment| if (segment == .object) {
        for ([_][]const u8{ "headUuid", "tailUuid" }) |field| {
            const id = segment.object.get(field) orelse continue;
            if (id == .string and live.contains(id.string)) return true;
        }
    };
    return false;
}

/// The bookkeeping of `dropCompactedSegments`.
const CutState = struct {
    slice: []const *const Record,
    by_uuid: std.StringHashMapUnmanaged(*const Record) = .empty,
    /// First position of each UUID in the slice.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Messages the cut conversation reaches.
    live: std.StringHashMapUnmanaged(void) = .empty,
    /// Where the cut conversation starts in the slice.
    start: usize = 0,
    left_out: std.StringHashMapUnmanaged(void),

    /// Not reached by the cut conversation and not before its start.
    fn droppable(state: *const CutState, record: *const Record) bool {
        return !state.live.contains(record.uuid) and (state.index.get(record.uuid) orelse state.start) >= state.start;
    }

    /// Leaves out `record`, its droppable ancestors, and every later
    /// record hanging off one left out.
    fn leaveOut(state: *CutState, a: Allocator, record: *const Record) Allocator.Error!void {
        var current = state.by_uuid.get(record.uuid);
        while (current) |r| {
            if (!state.droppable(r) or state.left_out.contains(r.uuid)) break;
            try state.left_out.put(a, r.uuid, {});
            current = if (nonEmptyString(r.get("parentUuid"))) |p| state.by_uuid.get(p) else null;
        }
        for (state.slice) |r| {
            if (nonEmptyString(r.get("parentUuid"))) |p| if (state.left_out.contains(p)) try state.left_out.put(a, r.uuid, {});
        }
    }
};
