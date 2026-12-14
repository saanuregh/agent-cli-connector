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

pub const Tool = struct {
    item: types.Item,
    /// The agent sent a name; otherwise the title names the tool.
    named: bool = false,
    output: std.ArrayList(u8) = .empty,
    changes: std.ArrayList(types.FileChange) = .empty,
    terminals: std.ArrayList([]const u8) = .empty,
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
        .clear => tool.kind = .other,
        .set => |k| tool.kind = k.uniform(),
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
            t.output.clearRetainingCapacity();
            t.changes.clearRetainingCapacity();
        },
        .set => |list| {
            t.output.clearRetainingCapacity();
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

fn terminalOwner(st: *TranslateState, terminal_id: []const u8) ?*Tool {
    for (st.tools.items) |*t| for (t.terminals.items) |id| {
        if (std.mem.eql(u8, id, terminal_id)) return t;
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
        .terminal => |id| try t.terminals.append(sa, try sa.dupe(u8, id)),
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
    tool.output = t.output.items;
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
    const t = terminalOwner(st, p.terminal_id) orelse return;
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
        .clear => t.output.clearRetainingCapacity(),
        .set => |v| {
            t.output.clearRetainingCapacity();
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

pub fn terminalOutput(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), terminal_id: []const u8, bytes: []const u8) Allocator.Error!void {
    const t = terminalOwner(st, terminal_id) orelse return;
    try t.output.appendSlice(st.alloc(), bytes);
    try out.append(a, .{ .tool_output_delta = .{ .item_id = t.item.id, .delta = bytes } });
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
