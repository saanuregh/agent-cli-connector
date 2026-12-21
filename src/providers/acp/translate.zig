//! Turns model updates into uniform event payloads. Pure: it reads and
//! changes only its `TranslateState`, so the live session and history
//! replay (through `LiveItems`) build the same items.
//!
//! Session-level changes come out as a `session_updated` whose info holds
//! only the fields the translator owns: `model`, `effort`,
//! `permission_mode` (from the config options), `title`, and `commands`.
//! The session merges those into its info.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const RawJson = agent.json.RawJson;
const model = @import("model.zig");
const config = @import("config.zig");
const Payload = types.Event.Payload;
const tool_calls = @import("translate_tools.zig");
const Tool = tool_calls.Tool;

const Message = struct {
    item_id: []const u8,
    role: model.Role,
    message_id: []const u8,
    text: std.ArrayList(u8) = .empty,
};

const PlanItem = struct { id: []const u8, text: []const u8 };

const Compaction = struct { id: []const u8, summary: std.ArrayList(u8) = .empty };

pub const TranslateState = struct {
    gen: model.Generation,
    /// Holds everything below; `compact` drops what finished items left.
    arena: std.heap.ArenaAllocator,
    /// The open message item; a new message entity closes it.
    message: ?Message = null,
    /// Numbers message items whose update has no message ID.
    message_count: u32 = 0,
    tools: std.ArrayList(Tool) = .empty,
    /// Plan items updated in this turn.
    plans: std.ArrayList(PlanItem) = .empty,
    compactions: std.ArrayList(Compaction) = .empty,
    options: []const model.ConfigOption = &.{},
    title: []const u8 = "",
    commands: []const types.SlashCommand = &.{},
    usage: types.Usage = .{},
    /// The text of the turn's last agent message, for `TurnResult.text`.
    last_text: []const u8 = "",
    /// The v2 user message the running prompt became, and the host's
    /// turn ID for it (`Item.input_turn_id`).
    prompt_message_id: []const u8 = "",
    prompt_turn_id: []const u8 = "",

    pub fn init(gpa: Allocator, gen: model.Generation) TranslateState {
        return .{ .gen = gen, .arena = .init(gpa) };
    }

    pub fn deinit(st: *TranslateState) void {
        st.arena.deinit();
    }

    pub fn alloc(st: *TranslateState) Allocator {
        return st.arena.allocator();
    }

    /// Takes `options` (copied) without emitting anything, for session setup.
    pub fn setOptions(st: *TranslateState, options: []const model.ConfigOption) Allocator.Error!void {
        st.options = try kit.clone([]const model.ConfigOption, st.alloc(), options);
    }

    pub fn setCommands(st: *TranslateState, commands: []const types.SlashCommand) Allocator.Error!void {
        st.commands = try kit.clone([]const types.SlashCommand, st.alloc(), commands);
    }

    pub fn setTitle(st: *TranslateState, title: []const u8) Allocator.Error!void {
        st.title = try st.alloc().dupe(u8, title);
    }

    pub fn setPrompt(st: *TranslateState, message_id: []const u8, turn_id: []const u8) Allocator.Error!void {
        st.prompt_message_id = try st.alloc().dupe(u8, message_id);
        st.prompt_turn_id = try st.alloc().dupe(u8, turn_id);
    }

    /// The info fields the translator owns, for the session's first info.
    pub fn info(st: *const TranslateState) types.SessionInfo {
        return .{
            .model = current(st.options, .model),
            .effort = current(st.options, .thought_level),
            .permission_mode = current(st.options, .mode),
            .title = st.title,
            .commands = st.commands,
        };
    }

    /// Copies what is still open into a fresh arena and frees the rest.
    /// Payloads returned earlier point into the old arena and become
    /// invalid.
    pub fn compact(st: *TranslateState) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(st.arena.child_allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var tools: std.ArrayList(Tool) = .empty;
        for (st.tools.items) |t| {
            var copy: Tool = .{ .item = try kit.clone(types.Item, a, t.item), .named = t.named, .acp_kind = t.acp_kind, .output_bounded = t.output_bounded };
            try copy.output.appendSlice(a, t.output.items);
            try copy.changes.appendSlice(a, try kit.clone([]const types.FileChange, a, t.changes.items));
            for (t.terminals.items) |shown| try copy.terminals.append(a, .{ .id = try a.dupe(u8, shown.id), .stream = shown.stream });
            try tools.append(a, copy);
        }
        var compactions: std.ArrayList(Compaction) = .empty;
        for (st.compactions.items) |c| {
            var copy: Compaction = .{ .id = try a.dupe(u8, c.id) };
            try copy.summary.appendSlice(a, c.summary.items);
            try compactions.append(a, copy);
        }
        const message: ?Message = if (st.message) |m| blk: {
            var copy: Message = .{ .item_id = try a.dupe(u8, m.item_id), .role = m.role, .message_id = try a.dupe(u8, m.message_id) };
            try copy.text.appendSlice(a, m.text.items);
            break :blk copy;
        } else null;
        var plans: std.ArrayList(PlanItem) = .empty;
        for (st.plans.items) |p| try plans.append(a, .{ .id = try a.dupe(u8, p.id), .text = try a.dupe(u8, p.text) });
        const options = try kit.clone([]const model.ConfigOption, a, st.options);
        const title = try a.dupe(u8, st.title);
        const commands = try kit.clone([]const types.SlashCommand, a, st.commands);
        st.arena.deinit();
        st.* = .{
            .gen = st.gen,
            .arena = next,
            .message = message,
            .message_count = st.message_count,
            .tools = tools,
            .plans = plans,
            .compactions = compactions,
            .options = options,
            .title = title,
            .commands = commands,
            .usage = st.usage,
        };
    }
};

fn current(options: []const model.ConfigOption, category: model.Category) []const u8 {
    const option = config.find(options, category) orelse return "";
    return option.current;
}

/// The payloads one update produces, allocated in `a` or pointing into the
/// state. `raw` is the update as received: the data of a native event and
/// the raw of items.
pub fn apply(a: Allocator, st: *TranslateState, u: model.Update, raw: ?RawJson) Allocator.Error![]const Payload {
    var out: std.ArrayList(Payload) = .empty;
    switch (u) {
        .message_chunk => |c| {
            const m = try openMessage(a, st, &out, c.role, c.message_id, raw);
            const text = textOf(c.content);
            if (text.len == 0) return out.items;
            try m.text.appendSlice(st.alloc(), text);
            switch (c.role) {
                .agent => try out.append(a, .{ .text_delta = .{ .item_id = m.item_id, .delta = text } }),
                .thought => try out.append(a, .{ .reasoning_delta = .{ .item_id = m.item_id, .delta = text } }),
                .user => try out.append(a, .{ .item_updated = .{ .item = messageItem(st, m.*, .in_progress, raw) } }),
            }
        },
        .message => |c| {
            const m = try openMessage(a, st, &out, c.role, c.message_id, raw);
            switch (c.content) {
                .keep => return out.items,
                .clear => m.text.clearRetainingCapacity(),
                .set => |blocks| {
                    m.text.clearRetainingCapacity();
                    for (blocks) |b| try m.text.appendSlice(st.alloc(), textOf(b));
                },
            }
            try out.append(a, .{ .item_updated = .{ .item = messageItem(st, m.*, .in_progress, raw) } });
        },
        .tool_call => |p| try tool_calls.toolCall(a, st, &out, p, raw),
        .tool_call_content => |c| try tool_calls.toolContent(a, st, &out, c.tool_call_id, c.content, raw),
        .terminal => |p| try tool_calls.terminal(a, st, &out, p, raw),
        .terminal_output => |o| try tool_calls.terminalChunk(a, st, &out, o.terminal_id, o.bytes),
        .plan => |p| try plan(a, st, &out, p),
        .plan_removed => |id| {
            const item_id = try planItemId(a, id);
            for (st.plans.items, 0..) |p, i| if (std.mem.eql(u8, p.id, item_id)) {
                _ = st.plans.orderedRemove(i);
                break;
            };
            try out.append(a, .{ .items_removed = .{ .ids = try a.dupe([]const u8, &.{item_id}) } });
        },
        .commands => |list| {
            try st.setCommands(list);
            try out.append(a, .{ .session_updated = .{ .info = st.info() } });
        },
        .config_options => |list| return replaceOptions(a, st, list),
        .mode => |value| {
            const options = try st.alloc().dupe(model.ConfigOption, st.options);
            for (options) |*o| if (std.mem.eql(u8, o.category, @tagName(model.Category.mode))) {
                o.current = try st.alloc().dupe(u8, value);
                break;
            };
            st.options = options;
            try optionsChanged(a, st, &out);
        },
        .session_info => |s| switch (s.title) {
            .keep => {},
            .clear, .set => {
                try st.setTitle(if (s.title == .set) s.title.set else "");
                try out.append(a, .{ .session_updated = .{ .info = st.info() } });
            },
        },
        .usage => |p| {
            switch (p.used) {
                .keep => {},
                .clear => st.usage.context_tokens = 0,
                .set => |v| st.usage.context_tokens = v,
            }
            switch (p.size) {
                .keep => {},
                .clear => st.usage.context_window = 0,
                .set => |v| st.usage.context_window = v,
            }
            switch (p.cost) {
                .keep => {},
                .clear => st.usage.cost_usd = 0,
                .set => |c| if (std.ascii.eqlIgnoreCase(c.currency, "USD")) {
                    st.usage.cost_usd = c.amount;
                },
            }
            try out.append(a, .{ .usage_updated = .{ .usage = st.usage } });
        },
        .notice => |n| try out.append(a, .{ .notice = .{
            .level = n.level,
            .message = if (n.description.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ n.title, n.description }) else n.title,
            .data = raw,
        } }),
        .compaction => |p| try compaction(a, st, &out, p, raw),
        .compaction_summary => |c| {
            const entry = try compactionFor(a, st, &out, c.compaction_id, raw);
            try entry.summary.appendSlice(st.alloc(), textOf(c.content));
            try out.append(a, .{ .item_updated = .{ .item = compactionItem(entry.*, .in_progress, raw) } });
        },
        // Turn boundaries are the session's (`turn_end.zig`).
        .state, .replay_complete => {},
        .other => |name| try out.append(a, .{ .native = .{ .name = name, .data = raw } }),
    }
    return out.items;
}

/// Replaces the option list, keeping the v1 mode option when the new list
/// has no mode: a config option update lists only `config_option` options.
pub fn replaceOptions(a: Allocator, st: *TranslateState, list: []const model.ConfigOption) Allocator.Error![]const Payload {
    var options: std.ArrayList(model.ConfigOption) = .empty;
    try options.appendSlice(st.alloc(), try kit.clone([]const model.ConfigOption, st.alloc(), list));
    if (config.find(list, .mode) == null) for (st.options) |o| {
        if (o.via == .mode) try options.append(st.alloc(), o);
    };
    st.options = options.items;
    var out: std.ArrayList(Payload) = .empty;
    try optionsChanged(a, st, &out);
    return out.items;
}

fn optionsChanged(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload)) Allocator.Error!void {
    try out.append(a, .{ .session_updated = .{ .info = st.info() } });
    const data = RawJson.encode(a, st.options) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    try out.append(a, .{ .native = .{ .name = "config_option_update", .data = data } });
}

/// Ends the turn: completes the open message and plan items, and closes
/// open tool items unless the turn completed (`failed` on a failed turn,
/// else `cancelled`). Read `last_text` before `compact`.
pub fn endTurn(a: Allocator, st: *TranslateState, status: types.TurnStatus) Allocator.Error![]const Payload {
    var out: std.ArrayList(Payload) = .empty;
    try closeMessage(a, st, &out, null);
    for (st.plans.items) |p| try out.append(a, .{ .item_completed = .{ .item = .{ .id = p.id, .kind = .plan, .status = .completed, .text = p.text } } });
    st.plans.clearRetainingCapacity();
    switch (status) {
        .completed => {},
        .failed, .interrupted => try out.appendSlice(a, try tool_calls.closeAll(a, st, if (status == .failed) .failed else .cancelled)),
    }
    st.prompt_message_id = "";
    st.prompt_turn_id = "";
    return out.items;
}

/// Before a turn starts: completes an open message without a message ID,
/// which the turn's own chunks without an ID would otherwise join. A
/// message with an ID stays open, as its later chunks continue it.
pub fn closeLooseMessage(a: Allocator, st: *TranslateState) Allocator.Error![]const Payload {
    var out: std.ArrayList(Payload) = .empty;
    if (st.message) |m| if (m.message_id.len == 0) try closeMessage(a, st, &out, null);
    return out.items;
}

/// Clears the text the last turn left.
pub fn beginTurn(st: *TranslateState) void {
    st.last_text = "";
}

// ---------------------------------------------------------------- messages

fn roleName(role: model.Role) []const u8 {
    return switch (role) {
        .user => "user",
        .agent => "agent",
        .thought => "thought",
    };
}

fn itemKind(role: model.Role) types.ItemKind {
    return switch (role) {
        .user => .user_message,
        .agent => .assistant_message,
        .thought => .reasoning,
    };
}

/// The open message for `role` and `message_id`: a chunk without an ID
/// joins the open message of its role; anything else closes the open
/// message and starts a new one.
fn openMessage(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), role: model.Role, message_id: []const u8, raw: ?RawJson) Allocator.Error!*Message {
    if (st.message) |*m| {
        const same = m.role == role and (message_id.len == 0 or std.mem.eql(u8, m.message_id, message_id));
        if (same) return m;
    }
    try closeMessage(a, st, out, raw);
    const sa = st.alloc();
    const item_id = if (message_id.len > 0)
        try std.fmt.allocPrint(sa, "{s}:{s}", .{ roleName(role), message_id })
    else blk: {
        st.message_count += 1;
        break :blk try std.fmt.allocPrint(sa, "{s}:{d}", .{ roleName(role), st.message_count });
    };
    st.message = .{ .item_id = item_id, .role = role, .message_id = try sa.dupe(u8, message_id) };
    try out.append(a, .{ .item_started = .{ .item = messageItem(st, st.message.?, .in_progress, raw) } });
    return &st.message.?;
}

fn closeMessage(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), raw: ?RawJson) Allocator.Error!void {
    const m = st.message orelse return;
    st.message = null;
    if (m.role == .agent) st.last_text = m.text.items;
    try out.append(a, .{ .item_completed = .{ .item = messageItem(st, m, .completed, raw) } });
}

fn messageItem(st: *const TranslateState, m: Message, status: types.ItemStatus, raw: ?RawJson) types.Item {
    const input_turn = m.role == .user and m.message_id.len > 0 and std.mem.eql(u8, m.message_id, st.prompt_message_id);
    return .{
        .id = m.item_id,
        .kind = itemKind(m.role),
        .status = status,
        .text = m.text.items,
        .input_turn_id = if (input_turn) st.prompt_turn_id else "",
        .raw = raw,
    };
}

/// The text of a content block; other blocks have none.
pub fn textOf(c: model.Content) []const u8 {
    return switch (c) {
        .text => |t| t,
        .resource => |r| r.text,
        else => "",
    };
}

// ---------------------------------------------------------------- plans and compaction

fn planItemId(a: Allocator, plan_id: []const u8) Allocator.Error![]const u8 {
    if (plan_id.len == 0) return "plan";
    return std.fmt.allocPrint(a, "plan:{s}", .{plan_id});
}

fn plan(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), p: model.Plan) Allocator.Error!void {
    const sa = st.alloc();
    const id = try planItemId(sa, p.plan_id);
    try out.append(a, .{ .plan_updated = .{ .steps = p.steps, .item_id = id } });
    const text = if (p.markdown.len > 0) try sa.dupe(u8, p.markdown) else try kit.planText(sa, p.steps);
    const known = for (st.plans.items) |*existing| {
        if (std.mem.eql(u8, existing.id, id)) {
            existing.text = text;
            break true;
        }
    } else false;
    if (!known) try st.plans.append(sa, .{ .id = id, .text = text });
    const item: types.Item = .{ .id = id, .kind = .plan, .status = .in_progress, .text = text, .raw = p.raw };
    try out.append(a, if (known) .{ .item_updated = .{ .item = item } } else .{ .item_started = .{ .item = item } });
}

fn compactionItemId(a: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "compaction:{s}", .{id});
}

fn compactionItem(c: Compaction, status: types.ItemStatus, raw: ?RawJson) types.Item {
    return .{ .id = c.id, .kind = .compaction, .status = status, .text = c.summary.items, .raw = raw };
}

fn compactionFor(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), compaction_id: []const u8, raw: ?RawJson) Allocator.Error!*Compaction {
    const id = try compactionItemId(st.alloc(), compaction_id);
    for (st.compactions.items) |*c| if (std.mem.eql(u8, c.id, id)) return c;
    try st.compactions.append(st.alloc(), .{ .id = id });
    const c = &st.compactions.items[st.compactions.items.len - 1];
    try out.append(a, .{ .compaction = .{} });
    try out.append(a, .{ .item_started = .{ .item = compactionItem(c.*, .in_progress, raw) } });
    return c;
}

fn compaction(a: Allocator, st: *TranslateState, out: *std.ArrayList(Payload), p: model.CompactionPatch, raw: ?RawJson) Allocator.Error!void {
    const c = try compactionFor(a, st, out, p.compaction_id, raw);
    switch (p.summary) {
        .keep => {},
        .clear => c.summary.clearRetainingCapacity(),
        .set => |blocks| {
            c.summary.clearRetainingCapacity();
            for (blocks) |b| try c.summary.appendSlice(st.alloc(), textOf(b));
        },
    }
    const status: types.ItemStatus = switch (p.status) {
        .set => |s| switch (s) {
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
            .in_progress, .other => .in_progress,
        },
        .keep, .clear => .in_progress,
    };
    if (status == .in_progress) return out.append(a, .{ .item_updated = .{ .item = compactionItem(c.*, status, raw) } });
    try out.append(a, .{ .compaction = .{
        .done = true,
        .summary = c.summary.items,
        .@"error" = if (p.@"error" == .set) p.@"error".set else "",
    } });
    try out.append(a, .{ .item_completed = .{ .item = compactionItem(c.*, status, raw) } });
    for (st.compactions.items, 0..) |entry, i| if (std.mem.eql(u8, entry.id, c.id)) {
        _ = st.compactions.orderedRemove(i);
        break;
    };
}

// ---------------------------------------------------------------- tests

test "a turn that does not complete closes its open tools" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { types.TurnStatus, ?types.ItemStatus }{ .{ .failed, .failed }, .{ .interrupted, .cancelled }, .{ .completed, null } }) |c| {
        var st: TranslateState = .init(std.testing.allocator, .v2);
        defer st.deinit();
        _ = try apply(a, &st, .{ .tool_call = .{ .tool_call_id = "t1", .title = .{ .set = "Run" }, .status = .{ .set = .in_progress } } }, null);
        _ = try apply(a, &st, .{ .message_chunk = .{ .role = .agent, .message_id = "m1", .content = .{ .text = "ok" } } }, null);
        const out = try endTurn(a, &st, c[0]);
        try std.testing.expectEqualStrings("agent:m1", out[0].item_completed.item.id);
        try std.testing.expectEqualStrings("ok", st.last_text);
        if (c[1]) |want| {
            try std.testing.expectEqual(@as(usize, 2), out.len);
            const tool = out[1].item_completed.item;
            try std.testing.expectEqualStrings("t1", tool.id);
            try std.testing.expectEqual(want, tool.status);
            try std.testing.expectEqual(want == .failed, tool.tool.?.is_error);
            try std.testing.expectEqual(@as(usize, 0), st.tools.items.len);
        } else {
            try std.testing.expectEqual(@as(usize, 1), out.len);
            try st.compact();
            try std.testing.expectEqualStrings("Run", st.tools.items[0].item.tool.?.name);
        }
    }
}

test "a turn start closes only an open message without an ID" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st: TranslateState = .init(std.testing.allocator, .v2);
    defer st.deinit();
    _ = try apply(a, &st, .{ .message_chunk = .{ .role = .agent, .content = .{ .text = "late" } } }, null);
    const closed = try closeLooseMessage(a, &st);
    try std.testing.expectEqualStrings("late", closed[0].item_completed.item.text);
    // A chunk with an ID continues its message across the turn start.
    _ = try apply(a, &st, .{ .message_chunk = .{ .role = .agent, .message_id = "m1", .content = .{ .text = "Hel" } } }, null);
    try std.testing.expectEqual(@as(usize, 0), (try closeLooseMessage(a, &st)).len);
    const more = try apply(a, &st, .{ .message_chunk = .{ .role = .agent, .message_id = "m1", .content = .{ .text = "lo" } } }, null);
    for (more) |p| try std.testing.expect(p != .item_started);
    const out = try endTurn(a, &st, .completed);
    try std.testing.expectEqualStrings("Hello", out[0].item_completed.item.text);
}

test "a config option update keeps the v1 mode option" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st: TranslateState = .init(std.testing.allocator, .v1);
    defer st.deinit();
    try st.setOptions(&.{
        .{ .id = "model", .category = "model", .current = "fast" },
        .{ .id = "mode", .category = "mode", .current = "ask", .via = .mode },
    });
    const out = try apply(a, &st, .{ .config_options = &.{.{ .id = "model", .category = "model", .current = "smart" }} }, null);
    try std.testing.expectEqualStrings("smart", out[0].session_updated.info.model);
    try std.testing.expectEqualStrings("ask", out[0].session_updated.info.permission_mode);
    try std.testing.expectEqualStrings("config_option_update", out[1].native.name);
    _ = try apply(a, &st, .{ .mode = "code" }, null);
    try std.testing.expectEqualStrings("code", st.info().permission_mode);
    // A list with its own mode option replaces the v1 one.
    _ = try apply(a, &st, .{ .config_options = &.{.{ .id = "m2", .category = "mode", .current = "plan" }} }, null);
    try std.testing.expectEqual(@as(usize, 1), st.options.len);
    try std.testing.expectEqualStrings("plan", st.info().permission_mode);
}
