//! Tool calls for `translate.zig`: the tool call upserts, their content
//! (text, diffs, and the display terminals they show), and closing them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const RawJson = agent.json.RawJson;
const model = @import("model.zig");
const translate = @import("translate.zig");
const TranslateState = translate.TranslateState;
const textOf = translate.textOf;
const Payload = types.Event.Payload;

/// The most terminal output kept: by a client terminal, whatever
/// `outputByteLimit` asks, and by a tool call from the terminals it shows.
pub const max_output_bytes = 4 << 20;

pub const Tool = struct {
    item: types.Item,
    /// The agent sent a name; otherwise the title names the tool.
    named: bool = false,
    /// The ACP kind, which `item.tool.kind` keeps only in part; null when
    /// none was sent.
    acp_kind: ?model.ToolKind = null,
    output: std.ArrayList(u8) = .empty,
    /// Terminal output went into `output`, which then shows only its last
    /// `max_output_bytes`.
    output_bounded: bool = false,
    changes: std.ArrayList(types.FileChange) = .empty,
    terminals: std.ArrayList(ShownTerminal) = .empty,
};

/// A display terminal a tool call shows, and the start of a character its
/// last output chunk cut.
pub const ShownTerminal = struct {
    id: []const u8,
    stream: Utf8Stream = .{},
};

/// A tool call upsert: started when new (or re-created by a v1
/// `tool_call`), updated, and completed once its status is final.
pub fn toolCall(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), p: model.ToolCallPatch, raw: ?RawJson) Allocator.Error!void {
    const sa = st.alloc();
    const index = toolIndex(st, p.tool_call_id);
    const is_new = index == null or p.create;
    const t = if (index) |i| &st.tools.items[i] else try newTool(st, p.tool_call_id);
    if (p.create and index != null) {
        const id = t.item.id;
        t.* = .{ .item = .{ .id = id, .kind = .tool_call, .status = .in_progress, .tool = .{} } };
    }
    const tool = &t.item.tool.?;
    switch (p.title) {
        .keep => {},
        .clear => tool.display_name = "",
        .set => |v| tool.display_name = try sa.dupe(u8, v),
    }
    switch (p.name) {
        .keep => {},
        .clear => t.named = false,
        .set => |v| {
            t.named = true;
            tool.name = try sa.dupe(u8, v);
        },
    }
    if (!t.named) tool.name = tool.display_name;
    switch (p.kind) {
        .keep => {},
        .clear => {
            tool.kind = .other;
            t.acp_kind = null;
        },
        .set => |k| {
            tool.kind = k.uniform();
            t.acp_kind = k;
        },
    }
    switch (p.status) {
        .keep => {},
        .clear => t.item.status = .in_progress,
        .set => |s| t.item.status = itemStatus(s),
    }
    tool.is_error = t.item.status == .failed;
    switch (p.content) {
        .keep => {},
        .clear => {
            clearOutput(t);
            t.changes.clearRetainingCapacity();
        },
        .set => |list| {
            clearOutput(t);
            t.changes.clearRetainingCapacity();
            for (list) |c| try addContent(st, t, c, null, a);
        },
    }
    switch (p.locations) {
        .keep => {},
        .clear => tool.path = "",
        .set => |list| tool.path = if (list.len > 0) try sa.dupe(u8, list[0].path) else "",
    }
    switch (p.raw_input) {
        .keep => {},
        .clear => tool.input = null,
        .set => |v| tool.input = .of(try sa.dupe(u8, v.bytes)),
    }
    switch (p.raw_output) {
        .keep => {},
        .clear => tool.output_data = null,
        .set => |v| tool.output_data = .of(try sa.dupe(u8, v.bytes)),
    }
    const done = t.item.status != .in_progress;
    if (is_new) try out.append(a, .{ .item_started = .{ .item = toolItem(t, raw) } });
    if (done) {
        try out.append(a, .{ .item_completed = .{ .item = toolItem(t, raw) } });
        _ = st.tools.orderedRemove(toolIndex(st, p.tool_call_id).?);
    } else if (!is_new) try out.append(a, .{ .item_updated = .{ .item = toolItem(t, raw) } });
}

fn itemStatus(s: model.ToolStatus) types.ItemStatus {
    return switch (s) {
        .pending, .in_progress, .paused, .other => .in_progress,
        .completed => .completed,
        .failed => .failed,
        .cancelled => .cancelled,
    };
}

fn toolIndex(st: *const TranslateState, id: []const u8) ?usize {
    for (st.tools.items, 0..) |t, i| if (std.mem.eql(u8, t.item.id, id)) return i;
    return null;
}

fn newTool(st: *TranslateState, id: []const u8) Allocator.Error!*Tool {
    try st.tools.append(st.alloc(), .{ .item = .{ .id = try st.alloc().dupe(u8, id), .kind = .tool_call, .status = .in_progress, .tool = .{} } });
    return &st.tools.items[st.tools.items.len - 1];
}

/// The open tool `id`, started when unknown.
fn toolFor(st: *TranslateState, id: []const u8, out: *std.ArrayList(Payload), a: Allocator, raw: ?RawJson) Allocator.Error!*Tool {
    if (toolIndex(st, id)) |i| return &st.tools.items[i];
    const t = try newTool(st, id);
    try out.append(a, .{ .item_started = .{ .item = toolItem(t, raw) } });
    return t;
}

fn clearOutput(t: *Tool) void {
    t.output.clearRetainingCapacity();
    t.output_bounded = false;
}

fn terminalOwner(st: *TranslateState, terminal_id: []const u8) ?struct { *Tool, *ShownTerminal } {
    for (st.tools.items) |*t| for (t.terminals.items) |*shown| {
        if (std.mem.eql(u8, shown.id, terminal_id)) return .{ t, shown };
    };
    return null;
}

/// Adds tool content: text to the output (streamed as a delta when `out`
/// is set), diffs to the changes, terminals to the owned terminals.
fn addContent(st: *TranslateState, t: *Tool, c: model.ToolContent, out: ?*std.ArrayList(Payload), a: Allocator) Allocator.Error!void {
    const sa = st.alloc();
    switch (c) {
        .content => |block| {
            const text = textOf(block);
            if (text.len == 0) return;
            try t.output.appendSlice(sa, text);
            if (out) |o| try o.append(a, .{ .tool_output_delta = .{ .item_id = t.item.id, .delta = text } });
        },
        .diff => |d| for (d.changes) |change| try t.changes.append(sa, try fileChange(sa, change, d.patch)),
        .terminal => |id| try t.terminals.append(sa, .{ .id = try sa.dupe(u8, id) }),
        .session, .other => {},
    }
}

/// v1 has the old and new text, rendered as a diff; v2 has the
/// operation and, for the whole diff, a patch.
pub fn fileChange(a: Allocator, change: model.DiffChange, patch: []const u8) Allocator.Error!types.FileChange {
    var out: types.FileChange = .{ .path = try a.dupe(u8, change.path) };
    switch (change.operation) {
        .add => out.kind = .add,
        .delete => out.kind = .delete,
        .move => {
            out.path = try a.dupe(u8, change.old_path);
            out.move_path = try a.dupe(u8, change.path);
        },
        .modify, .copy, .other => {},
    }
    out.diff = if (change.new_text) |new|
        try kit.simpleDiff(a, change.path, change.old_text orelse "", new)
    else
        try a.dupe(u8, patch);
    return out;
}

fn toolItem(t: *const Tool, raw: ?RawJson) types.Item {
    var item = t.item;
    var tool = item.tool.?;
    tool.output = if (t.output_bounded) tail(t.output.items, max_output_bytes) else t.output.items;
    tool.changes = t.changes.items;
    item.tool = tool;
    item.raw = raw;
    return item;
}

/// A v2 content chunk: appended to the tool's content.
pub fn toolContent(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), tool_call_id: []const u8, content: model.ToolContent, raw: ?RawJson) Allocator.Error!void {
    const t = try toolFor(st, tool_call_id, out, a, raw);
    try addContent(st, t, content, out, a);
    try out.append(a, .{ .item_updated = .{ .item = toolItem(t, raw) } });
}

/// A v2 display terminal: its command, directory, output snapshot, and
/// exit go on the tool call that shows it. A terminal no tool call shows
/// yet is not reported.
pub fn terminal(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), p: model.TerminalPatch, raw: ?RawJson) Allocator.Error!void {
    const t, _ = terminalOwner(st, p.terminal_id) orelse return;
    const tool = &t.item.tool.?;
    switch (p.command) {
        .keep => {},
        .clear => tool.command = "",
        .set => |v| tool.command = try st.alloc().dupe(u8, v),
    }
    switch (p.cwd) {
        .keep => {},
        .clear => tool.cwd = "",
        .set => |v| tool.cwd = try st.alloc().dupe(u8, v),
    }
    switch (p.output) {
        .keep => {},
        .clear => clearOutput(t),
        .set => |v| {
            clearOutput(t);
            try t.output.appendSlice(st.alloc(), v);
        },
    }
    switch (p.exit) {
        .keep => {},
        .clear => tool.exit_code = null,
        .set => |e| tool.exit_code = if (e.exit_code) |code| std.math.cast(i32, code) else null,
    }
    try out.append(a, .{ .item_updated = .{ .item = toolItem(t, raw) } });
}

/// A v2 output chunk of a display terminal, which may cut a character.
pub fn terminalChunk(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), terminal_id: []const u8, bytes: []const u8) Allocator.Error!void {
    _, const shown = terminalOwner(st, terminal_id) orelse return;
    const text = try shown.stream.push(a, bytes);
    if (text.len > 0) try terminalOutput(a, st, out, terminal_id, text);
}

/// Output `text`, valid UTF-8, of a terminal: streamed as a delta and kept
/// on the tool call that shows the terminal, up to `max_output_bytes`.
pub fn terminalOutput(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), terminal_id: []const u8, text: []const u8) Allocator.Error!void {
    const t, _ = terminalOwner(st, terminal_id) orelse return;
    try t.output.appendSlice(st.alloc(), text);
    t.output_bounded = true;
    keepTail(&t.output, max_output_bytes);
    try out.append(a, .{ .tool_output_delta = .{ .item_id = t.item.id, .delta = text } });
}

/// The last `limit` bytes of `bytes` at most, starting on a UTF-8 boundary.
pub fn tail(bytes: []const u8, limit: usize) []const u8 {
    if (bytes.len <= limit) return bytes;
    var cut = bytes.len - limit;
    while (cut < bytes.len and bytes[cut] & 0xC0 == 0x80) cut += 1;
    return bytes[cut..];
}

/// Bounds `buf`, read through `tail(buf, limit)`: once it holds twice
/// `limit`, it keeps only that tail, so each byte is moved O(1) times.
pub fn keepTail(buf: *std.ArrayList(u8), limit: usize) void {
    if (buf.items.len <= 2 * limit) return;
    const kept = tail(buf.items, limit).len;
    buf.replaceRangeAssumeCapacity(0, buf.items.len - kept, &.{});
}

/// Streams output read in pieces as valid UTF-8: holds back a character a
/// piece cut until the next piece.
pub const Utf8Stream = struct {
    carry: [4]u8 = undefined,
    carry_len: usize = 0,

    /// The complete characters of the held bytes and `bytes`, each invalid
    /// sequence replaced by U+FFFD, allocated in `a`; empty when none is
    /// complete yet.
    pub fn push(s: *Utf8Stream, a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
        const joined = try std.mem.concat(a, u8, &.{ s.carry[0..s.carry_len], bytes });
        const whole = kit.utf8CompleteLen(joined);
        s.carry_len = joined.len - whole;
        @memcpy(s.carry[0..s.carry_len], joined[whole..]);
        return validText(a, joined[0..whole]);
    }
};

/// `bytes` with each invalid UTF-8 sequence replaced by U+FFFD, so the
/// output is a valid JSON string.
pub fn validText(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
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

/// Closes every open tool item with `status`.
pub fn closeAll(a: Allocator, st: *TranslateState, status: types.ItemStatus) Allocator.Error![]const Payload {
    var out: std.ArrayList(Payload) = .empty;
    for (st.tools.items) |*t| {
        t.item.status = status;
        t.item.tool.?.is_error = status == .failed;
        try out.append(a, .{ .item_completed = .{ .item = toolItem(t, null) } });
    }
    st.tools.clearRetainingCapacity();
    return out.items;
}

// ---------------------------------------------------------------- tests

test "validText replaces bad bytes and tail starts on a character" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\u{FFFD}b", try validText(arena.allocator(), "a\xffb"));
    try std.testing.expectEqualStrings("\u{e9}", try validText(arena.allocator(), "\xc3\xa9"));
    try std.testing.expectEqualStrings("a", tail("\u{e9}a", 2));
    try std.testing.expectEqualStrings("\u{e9}a", tail("x\u{e9}a", 3));
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena.allocator(), "abcd");
    keepTail(&buf, 2);
    try std.testing.expectEqualStrings("abcd", buf.items);
    try buf.appendSlice(arena.allocator(), "\u{e9}");
    keepTail(&buf, 2);
    try std.testing.expectEqualStrings("\u{e9}", buf.items);
}

/// A v2 state with tool call `c1` showing terminal `term_1`.
fn withTerminal(a: Allocator) Allocator.Error!TranslateState {
    var st: TranslateState = .init(std.testing.allocator, .v2);
    _ = try translate.apply(a, &st, .{ .tool_call = .{ .tool_call_id = "c1", .title = .{ .set = "Run" }, .status = .{ .set = .in_progress }, .content = .{ .set = &.{.{ .terminal = "term_1" }} } } }, null);
    return st;
}

test "terminal output chunks hold back a character a chunk cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try withTerminal(a);
    defer st.deinit();
    var deltas: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "a\xc3", "\xa9b", "\xff" }, [_][]const u8{ "a", "\u{e9}b", "\u{FFFD}" }) |chunk, want| {
        const out = try translate.apply(a, &st, .{ .terminal_output = .{ .terminal_id = "term_1", .bytes = chunk } }, null);
        try std.testing.expectEqual(@as(usize, 1), out.len);
        try std.testing.expectEqualStrings(want, out[0].tool_output_delta.delta);
        try deltas.appendSlice(a, out[0].tool_output_delta.delta);
    }
    try std.testing.expectEqualStrings(deltas.items, toolItem(&st.tools.items[0], null).tool.?.output);
}

test "terminal output a tool call collects keeps the latest max_output_bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try withTerminal(a);
    defer st.deinit();
    const chunk = try a.alloc(u8, max_output_bytes);
    @memset(chunk, 'x');
    for (0..3) |_| _ = try translate.apply(a, &st, .{ .terminal_output = .{ .terminal_id = "term_1", .bytes = chunk } }, null);
    _ = try translate.apply(a, &st, .{ .terminal_output = .{ .terminal_id = "term_1", .bytes = "\u{e9}end" } }, null);
    const output = toolItem(&st.tools.items[0], null).tool.?.output;
    try std.testing.expect(output.len <= max_output_bytes);
    try std.testing.expect(std.mem.endsWith(u8, output, "\u{e9}end"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(output));
}
