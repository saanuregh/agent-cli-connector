//! The conversation copy of the offline fork: transcript records read with
//! JavaScript semantics, the SDK's conversation chain, and its repair of
//! parallel tool calls.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;

pub const ForkError = error{ OutOfMemory, NoMessages, MessageNotFound };

pub fn newUuid(a: Allocator, env: agent.Env) Allocator.Error![]const u8 {
    const id = env.uuid();
    return a.dupe(u8, id.slice());
}

pub fn copyObject(a: Allocator, object: std.json.ObjectMap) Allocator.Error!*const std.json.ObjectMap {
    const ptr = try a.create(std.json.ObjectMap);
    ptr.* = object;
    return ptr;
}

/// The fields the SDK resets on every forked message: isSidechain becomes
/// false and these go.
pub const fork_reset_fields = [_][]const u8{
    "teamName",           "agentName",               "sessionKind",               "entrypointInherited", "nestedSession",
    "slug",               "sourceToolAssistantUUID", "summarizedTurnPromptUuids", "droppedPromptUuids",  "sentAsUuid",
    "turnAttributionKey", "askedToGoOn",
};

/// A transcript record of the main conversation kinds. Reads follow
/// JavaScript: null from `get` is an absent field.
pub const Record = struct {
    object: *const std.json.ObjectMap,
    uuid: []const u8,
    /// Reads as the SDK's copy with the fork reset fields applied.
    reset: bool = false,

    pub fn get(record: *const Record, key: []const u8) ?Value {
        if (record.reset) {
            if (eql(key, "isSidechain")) return .{ .bool = false };
            if (kit.contains(&fork_reset_fields, key)) return null;
        }
        return record.object.get(key);
    }

    pub fn str(record: *const Record, key: []const u8) []const u8 {
        const value = record.get(key) orelse return "";
        return if (value == .string) value.string else "";
    }

    pub fn isType(record: *const Record, record_type: []const u8) bool {
        return eql(record.str("type"), record_type);
    }

    pub fn isMessage(record: *const Record) bool {
        return record.isType("user") or record.isType("assistant");
    }

    /// The queued command a record carries: a queued_command attachment, or
    /// the command folded into a voice call row (the SDK's PG).
    pub fn command(record: *const Record) ?std.json.ObjectMap {
        if (record.isType("system") and eql(record.str("subtype"), "voice_call_talk")) {
            const fold = record.get("fold") orelse return null;
            const value = member(fold, "command") orelse return null;
            return if (value == .object) value.object else null;
        }
        if (!record.isType("attachment")) return null;
        const attachment = record.get("attachment") orelse return null;
        if (attachment != .object or !eql(stringOf(attachment.object.get("type")), "queued_command")) return null;
        return attachment.object;
    }

    /// The source_uuid of the queued command a record carries, or "".
    pub fn sourceUuid(record: *const Record) []const u8 {
        const queued = record.command() orelse return "";
        return stringOf(queued.get("source_uuid"));
    }

    /// The API message ID of an assistant record.
    pub fn messageId(record: *const Record) []const u8 {
        if (!record.isType("assistant")) return "";
        return stringOf(member(record.get("message"), "id"));
    }

    /// The `field` strings of the message content blocks of `block_type`.
    pub fn blockIds(record: *const Record, a: Allocator, block_type: []const u8, field: []const u8) Allocator.Error![]const []const u8 {
        const content = member(record.get("message"), "content") orelse return &.{};
        if (content != .array) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (content.array.items) |block| {
            if (block != .object or !eql(stringOf(block.object.get("type")), block_type)) continue;
            const id = block.object.get(field) orelse continue;
            if (id == .string) try out.append(a, id.string);
        }
        return out.items;
    }

    /// A user record answering tool calls.
    pub fn isToolResult(record: *const Record, parent: ?Value) bool {
        if (!record.isType("user") or !truthy(parent)) return false;
        const content = member(record.get("message"), "content") orelse return false;
        if (content != .array) return false;
        for (content.array.items) |block| if (block == .object and eql(stringOf(block.object.get("type")), "tool_result")) return true;
        return false;
    }
};

pub fn member(value: ?Value, key: []const u8) ?Value {
    const v = value orelse return null;
    return if (v == .object) v.object.get(key) else null;
}

pub fn stringOf(value: ?Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

/// A non-empty string value, the only kind of link the SDK follows.
pub fn nonEmptyString(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

/// JavaScript truthiness of a JSON value; null is an absent field.
pub fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => |s| (std.fmt.parseFloat(f64, s) catch 1) != 0,
        .string => |s| s.len > 0,
        .array, .object => true,
    };
}

/// JavaScript `===` for JSON values; null is an absent field. Objects and
/// arrays are never equal, as distinct parsed values.
pub fn jsStrictEqual(x: ?Value, y: ?Value) bool {
    const left = x orelse return y == null;
    const right = y orelse return false;
    return switch (left) {
        .null => right == .null,
        .bool => |b| right == .bool and right.bool == b,
        .string => |s| right == .string and eql(right.string, s),
        .number_string => |s| right == .number_string and eql(right.number_string, s),
        .integer => |n| right == .integer and right.integer == n,
        .float => |f| right == .float and right.float == f,
        .array, .object => false,
    };
}

/// The JavaScript number of a JSON value, or null for anything else.
pub fn jsNumber(value: ?Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// A plain JSON object (the SDK's z): not an array or null.
pub fn isObject(value: ?Value) bool {
    const v = value orelse return false;
    return v == .object;
}

/// Where a conversation chain search ended: the leaf it started from when
/// that leaf reached a message.
pub const Found = struct { terminal: ?*const Record = null };

/// One record in the chain search with its possibly relinked parent.
const ChainNode = struct { record: *const Record, parent: ?Value };

/// The SDK's conversation chain (its pd): compact boundaries relink their
/// preserved messages, then the chain runs from the root to the latest
/// main-conversation leaf, with the sibling records of parallel tool calls
/// added after their assistant message.
pub fn conversationChain(a: Allocator, input: []const *const Record, found: ?*Found) Allocator.Error![]const *const Record {
    var nodes: std.StringArrayHashMapUnmanaged(ChainNode) = .empty;
    for (input) |record| try nodes.put(a, record.uuid, .{ .record = record, .parent = record.get("parentUuid") });
    for (0..nodes.count()) |k| {
        const boundary = nodes.values()[k].record;
        if (!boundary.isType("system") or !eql(boundary.str("subtype"), "compact_boundary")) continue;
        const metadata = boundary.get("compactMetadata");
        const messages = member(metadata, "preservedMessages");
        const segment = member(metadata, "preservedSegment");
        if (truthy(messages)) {
            const uuids_value = member(messages, "uuids") orelse continue;
            if (uuids_value != .array) continue;
            const uuids = uuids_value.array.items;
            if (uuids.len == 0) continue;
            const all_present = for (uuids) |id| {
                if (id != .string or !nodes.contains(id.string)) break false;
            } else true;
            if (!all_present) continue;
            const anchor = member(messages, "anchorUuid");
            var previous: ?Value = anchor;
            for (uuids) |id| {
                nodes.getPtr(id.string).?.parent = previous;
                previous = id;
            }
            const head = uuids[0].string;
            const tail = uuids[uuids.len - 1];
            for (nodes.keys(), nodes.values()) |key, *node| {
                if (jsStrictEqual(node.parent, anchor) and !eql(key, head)) node.parent = tail;
            }
        } else if (truthy(segment)) {
            const head = member(segment, "headUuid");
            const anchor = member(segment, "anchorUuid");
            if (head) |h| if (h == .string) if (nodes.getPtr(h.string)) |node| {
                node.parent = anchor;
            };
            for (nodes.keys(), nodes.values()) |key, *node| {
                const is_head = if (head) |h| h == .string and eql(h.string, key) else false;
                if (jsStrictEqual(node.parent, anchor) and !is_head) node.parent = member(segment, "tailUuid");
            }
        }
    }
    var last_index: std.StringHashMapUnmanaged(usize) = .empty;
    for (input, 0..) |record, i| try last_index.put(a, record.uuid, i);
    const position = struct {
        fn of(map: *const std.StringHashMapUnmanaged(usize), record: *const Record) isize {
            return if (map.get(record.uuid)) |i| @intCast(i) else -1;
        }
    }.of;
    var has_children: std.StringHashMapUnmanaged(void) = .empty;
    var has_main_children: std.StringHashMapUnmanaged(void) = .empty;
    for (nodes.values()) |node| if (nonEmptyString(node.parent)) |p| {
        try has_children.put(a, p, {});
        if (isMainRecord(node.record)) try has_main_children.put(a, p, {});
    };
    var leaves: std.ArrayList(*const Record) = .empty;
    for (nodes.values()) |node| if (isMainRecord(node.record) and !has_main_children.contains(node.record.uuid)) try leaves.append(a, node.record);
    const Order = struct {
        index: *const std.StringHashMapUnmanaged(usize),
        fn later(context: @This(), x: *const Record, y: *const Record) bool {
            return position(context.index, x) > position(context.index, y);
        }
    };
    std.mem.sort(*const Record, leaves.items, Order{ .index = &last_index }, Order.later);

    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var message: ?*const Record = null;
    var terminal: ?*const Record = null;
    search: for (leaves.items) |leaf| {
        var path: std.ArrayList([]const u8) = .empty;
        var on_path: std.StringHashMapUnmanaged(void) = .empty;
        var current: ?*const Record = leaf;
        while (current) |record| {
            if (visited.contains(record.uuid) or on_path.contains(record.uuid)) break;
            if (record.isMessage()) {
                message = record;
                terminal = leaf;
                break :search;
            }
            try on_path.put(a, record.uuid, {});
            try path.append(a, record.uuid);
            current = parentOf(&nodes, record);
        }
        for (path.items) |id| try visited.put(a, id, {});
    }
    var chosen = message;
    if (chosen == null) {
        var reached: std.ArrayList(*const Record) = .empty;
        for (nodes.values()) |node| {
            if (has_children.contains(node.record.uuid)) continue;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var current: ?*const Record = node.record;
            while (current) |record| {
                if (seen.contains(record.uuid)) break;
                try seen.put(a, record.uuid, {});
                if (record.isMessage()) {
                    try reached.append(a, record);
                    break;
                }
                current = parentOf(&nodes, record);
            }
        }
        if (reached.items.len == 0) return &.{};
        var latest_main: ?*const Record = null;
        var latest: *const Record = reached.items[0];
        for (reached.items) |record| {
            if (position(&last_index, record) > position(&last_index, latest)) latest = record;
            if (truthy(record.get("isSidechain")) or truthy(record.get("teamName")) or truthy(record.get("isMeta"))) continue;
            if (latest_main == null or position(&last_index, record) > position(&last_index, latest_main.?)) latest_main = record;
        }
        chosen = latest_main orelse latest;
    }
    var chain: std.ArrayList(*const Record) = .empty;
    var on_chain: std.StringHashMapUnmanaged(void) = .empty;
    var current: ?*const Record = nodes.get(chosen.?.uuid).?.record;
    while (current) |record| {
        if (on_chain.contains(record.uuid)) break;
        try on_chain.put(a, record.uuid, {});
        try chain.append(a, record);
        current = parentOf(&nodes, record);
    }
    std.mem.reverse(*const Record, chain.items);
    if (found) |f| f.terminal = if (message != null) terminal else null;
    return addToolSiblings(a, &nodes, chain.items, &on_chain);
}

fn parentOf(nodes: *const std.StringArrayHashMapUnmanaged(ChainNode), record: *const Record) ?*const Record {
    const parent = nonEmptyString(nodes.get(record.uuid).?.parent) orelse return null;
    return if (nodes.get(parent)) |node| node.record else null;
}

/// A record that can end the main conversation.
fn isMainRecord(record: *const Record) bool {
    if (truthy(record.get("isSidechain")) or truthy(record.get("teamName")) or record.isType("progress")) return false;
    return !(record.isType("attachment") and eql(stringOf(member(record.get("attachment"), "type")), "fork_briefing"));
}

/// The SDK's repair of parallel tool calls (its Nwe): the other records of
/// each assistant message on the chain, and the tool results answering
/// them, are inserted after the message's last record on the chain.
fn addToolSiblings(
    a: Allocator,
    nodes: *const std.StringArrayHashMapUnmanaged(ChainNode),
    chain: []const *const Record,
    on_chain: *std.StringHashMapUnmanaged(void),
) Allocator.Error![]const *const Record {
    var assistants: std.ArrayList(*const Record) = .empty;
    for (chain) |record| if (record.isType("assistant")) try assistants.append(a, record);
    if (assistants.items.len == 0) return chain;
    var last_of_message: std.StringHashMapUnmanaged(*const Record) = .empty;
    for (assistants.items) |record| {
        const id = record.messageId();
        if (id.len > 0) try last_of_message.put(a, id, record);
    }
    var parts: std.StringArrayHashMapUnmanaged(std.ArrayList(*const Record)) = .empty;
    var children: std.StringHashMapUnmanaged(std.ArrayList(*const Record)) = .empty;
    var added_child: std.StringHashMapUnmanaged(void) = .empty;
    // The record that called each tool, or null when several messages did.
    var callers: std.StringHashMapUnmanaged(?*const Record) = .empty;
    var results: std.ArrayList(*const Record) = .empty;
    for (nodes.values()) |node| {
        const record = node.record;
        const id = record.messageId();
        if (id.len > 0) {
            const gop = try parts.getOrPut(a, id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, record);
            for (try record.blockIds(a, "tool_use", "id")) |tool| {
                const gop_caller = try callers.getOrPut(a, tool);
                if (!gop_caller.found_existing) {
                    gop_caller.value_ptr.* = record;
                } else if (gop_caller.value_ptr.*) |caller| {
                    gop_caller.value_ptr.* = if (eql(caller.messageId(), id)) record else null;
                }
            }
        } else if (record.isToolResult(node.parent)) try results.append(a, record);
    }
    const addChild = struct {
        fn add(arena: Allocator, map: *std.StringHashMapUnmanaged(std.ArrayList(*const Record)), dedup: *std.StringHashMapUnmanaged(void), parent: []const u8, child: *const Record) Allocator.Error!void {
            const key = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ parent, child.uuid });
            if (dedup.contains(key)) return;
            try dedup.put(arena, key, {});
            const gop = try map.getOrPut(arena, parent);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, child);
        }
    }.add;
    const sameThread = struct {
        fn check(x: *const Record, y: *const Record) bool {
            const x_side = x.get("isSidechain") orelse Value{ .bool = false };
            const y_side = y.get("isSidechain") orelse Value{ .bool = false };
            const x_flag: Value = if (x_side == .null) .{ .bool = false } else x_side;
            const y_flag: Value = if (y_side == .null) .{ .bool = false } else y_side;
            return jsStrictEqual(x_flag, y_flag) and jsStrictEqual(x.get("agentId"), y.get("agentId"));
        }
    }.check;
    for (results.items) |record| {
        const parent = nodes.get(record.uuid).?.parent;
        if (nonEmptyString(parent)) |p| try addChild(a, &children, &added_child, p, record);
        if (record.get("sourceToolAssistantUUID")) |source| if (source == .string and !jsStrictEqual(source, parent)) {
            if (nodes.get(source.string)) |caller_node| if (sameThread(record, caller_node.record)) {
                try addChild(a, &children, &added_child, caller_node.record.uuid, record);
            };
        };
        for (try record.blockIds(a, "tool_result", "tool_use_id")) |tool| {
            const caller = (callers.get(tool) orelse continue) orelse continue;
            if (sameThread(record, caller)) try addChild(a, &children, &added_child, caller.uuid, record);
        }
    }
    var answered_on_chain: std.StringHashMapUnmanaged(void) = .empty;
    for (chain) |record| for (try record.blockIds(a, "tool_result", "tool_use_id")) |tool| try answered_on_chain.put(a, tool, {});
    var key_position: std.StringHashMapUnmanaged(usize) = .empty;
    for (nodes.keys(), 0..) |key, i| try key_position.put(a, key, i);

    var done_messages: std.StringHashMapUnmanaged(void) = .empty;
    var inserts: std.StringHashMapUnmanaged([]const *const Record) = .empty;
    var inserted: usize = 0;
    for (assistants.items) |assistant| {
        const id = assistant.messageId();
        if (id.len == 0 or done_messages.contains(id)) continue;
        try done_messages.put(a, id, {});
        const group: []const *const Record = if (parts.get(id)) |list| list.items else &.{assistant};
        var group_ids: std.StringHashMapUnmanaged(void) = .empty;
        for (group) |record| try group_ids.put(a, record.uuid, {});
        var off_chain: std.ArrayList(*const Record) = .empty;
        for (group) |record| if (!on_chain.contains(record.uuid)) try off_chain.append(a, record);
        var direct: std.ArrayList(*const Record) = .empty;
        var indirect: std.ArrayList(*const Record) = .empty;
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        for (group) |record| {
            const list = children.get(record.uuid) orelse continue;
            for (list.items) |child| {
                if (on_chain.contains(child.uuid) or taken.contains(child.uuid)) continue;
                try taken.put(a, child.uuid, {});
                const child_parent = nonEmptyString(nodes.get(child.uuid).?.parent);
                if (child_parent != null and group_ids.contains(child_parent.?)) try direct.append(a, child) else try indirect.append(a, child);
            }
        }
        if (indirect.items.len > 0) {
            var answered: std.StringHashMapUnmanaged(void) = .empty;
            var it = answered_on_chain.keyIterator();
            while (it.next()) |tool| try answered.put(a, tool.*, {});
            for (direct.items) |child| for (try child.blockIds(a, "tool_result", "tool_use_id")) |tool| try answered.put(a, tool, {});
            const ByPosition = struct {
                positions: *const std.StringHashMapUnmanaged(usize),
                fn less(context: @This(), x: *const Record, y: *const Record) bool {
                    const max = std.math.maxInt(usize);
                    return (context.positions.get(x.uuid) orelse max) < (context.positions.get(y.uuid) orelse max);
                }
            };
            std.mem.sort(*const Record, indirect.items, ByPosition{ .positions = &key_position }, ByPosition.less);
            for (indirect.items) |child| {
                const tools = try child.blockIds(a, "tool_result", "tool_use_id");
                const answers_group = for (tools) |tool| {
                    if (answered.contains(tool)) continue;
                    const caller = (callers.get(tool) orelse continue) orelse continue;
                    if (group_ids.contains(caller.uuid)) break true;
                } else false;
                if (!answers_group) continue;
                for (tools) |tool| try answered.put(a, tool, {});
                try direct.append(a, child);
            }
        }
        if (off_chain.items.len == 0 and direct.items.len == 0) continue;
        const ByTime = struct {
            fn less(_: void, x: *const Record, y: *const Record) bool {
                return std.mem.order(u8, x.str("timestamp"), y.str("timestamp")) == .lt;
            }
        };
        std.mem.sort(*const Record, off_chain.items, {}, ByTime.less);
        std.mem.sort(*const Record, direct.items, {}, ByTime.less);
        var added: std.ArrayList(*const Record) = .empty;
        try added.appendSlice(a, off_chain.items);
        try added.appendSlice(a, direct.items);
        for (added.items) |record| try on_chain.put(a, record.uuid, {});
        inserted += added.items.len;
        try inserts.put(a, last_of_message.get(id).?.uuid, added.items);
    }
    if (inserted == 0) return chain;
    var out: std.ArrayList(*const Record) = .empty;
    for (chain) |record| {
        try out.append(a, record);
        if (inserts.get(record.uuid)) |added| try out.appendSlice(a, added);
    }
    return out.items;
}
