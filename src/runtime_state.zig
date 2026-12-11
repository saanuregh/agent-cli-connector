//! The parts of a session's runtime state a reconnecting client reads
//! (`Session.state`): the running turn's items folded from events, and the
//! unfinished tasks. Also the event clean-ups delivery applies (native
//! event names, `Config.include_raw`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const clone = @import("clone.zig").clone;
const runtime = @import("runtime.zig");

const Event = types.Event;
const Item = types.Item;
const log = std.log.scoped(.agent);

/// A turn's items so far, unfinished ones included, folded from its item
/// events and deltas. Text and tool output deltas are appended to their
/// item, so a snapshot shows what was streamed until now.
pub const LiveItems = struct {
    entries: std.ArrayList(*Entry) = .empty,

    const Entry = struct {
        arena: std.heap.ArenaAllocator,
        item: Item,
        /// The item's text: the latest item event's, plus deltas after it.
        text: std.ArrayList(u8) = .empty,
        /// The tool output, likewise.
        output: std.ArrayList(u8) = .empty,

        fn create(gpa: Allocator, item: Item) Allocator.Error!*Entry {
            const e = try gpa.create(Entry);
            e.* = .{ .arena = .init(gpa), .item = undefined };
            errdefer e.destroy(gpa);
            try e.set(gpa, item);
            return e;
        }

        /// Replaces the item with a copy of `item`.
        fn set(e: *Entry, gpa: Allocator, item: Item) Allocator.Error!void {
            var next: std.heap.ArenaAllocator = .init(gpa);
            errdefer next.deinit();
            const copy = try clone(Item, next.allocator(), item);
            e.text.clearRetainingCapacity();
            try e.text.appendSlice(gpa, item.text);
            e.output.clearRetainingCapacity();
            if (item.tool) |tool| try e.output.appendSlice(gpa, tool.output);
            e.arena.deinit();
            e.arena = next;
            e.item = copy;
        }

        fn destroy(e: *Entry, gpa: Allocator) void {
            e.arena.deinit();
            e.text.deinit(gpa);
            e.output.deinit(gpa);
            gpa.destroy(e);
        }
    };

    pub fn deinit(l: *LiveItems, gpa: Allocator) void {
        for (l.entries.items) |e| e.destroy(gpa);
        l.entries.deinit(gpa);
        l.* = .{};
    }

    /// Folds `ev` into the items. A failed allocation loses the change,
    /// never the event.
    pub fn apply(l: *LiveItems, gpa: Allocator, ev: *const Event) void {
        l.applyOrFail(gpa, ev) catch log.err("out of memory: live items of turn {s} left behind", .{ev.turn_id});
    }

    fn applyOrFail(l: *LiveItems, gpa: Allocator, ev: *const Event) Allocator.Error!void {
        switch (ev.payload) {
            .item_started => |change| try l.put(gpa, change.item),
            .item_updated => |change| try l.put(gpa, change.item),
            .item_completed => |change| try l.put(gpa, change.item),
            .text_delta => |d| try (try l.streaming(gpa, d.item_id, .assistant_message)).text.appendSlice(gpa, d.delta),
            .reasoning_delta => |d| try (try l.streaming(gpa, d.item_id, .reasoning)).text.appendSlice(gpa, d.delta),
            .plan_delta => |d| try (try l.streaming(gpa, d.item_id, .plan)).text.appendSlice(gpa, d.delta),
            .tool_output_delta => |d| try (try l.streaming(gpa, d.item_id, .tool_call)).output.appendSlice(gpa, d.delta),
            .items_removed => |rm| {
                var i: usize = 0;
                while (i < l.entries.items.len) {
                    if (runtime.contains(rm.ids, l.entries.items[i].item.id)) l.entries.orderedRemove(i).destroy(gpa) else i += 1;
                }
            },
            else => {},
        }
    }

    /// Replaces the item with `item`'s ID, or adds it.
    fn put(l: *LiveItems, gpa: Allocator, item: Item) Allocator.Error!void {
        if (l.find(item.id)) |e| return e.set(gpa, item);
        try l.add(gpa, item);
    }

    fn add(l: *LiveItems, gpa: Allocator, item: Item) Allocator.Error!void {
        const e = try Entry.create(gpa, item);
        l.entries.append(gpa, e) catch |err| {
            e.destroy(gpa);
            return err;
        };
    }

    fn find(l: *LiveItems, id: []const u8) ?*Entry {
        if (id.len == 0) return null;
        for (l.entries.items) |e| if (std.mem.eql(u8, e.item.id, id)) return e;
        return null;
    }

    /// The item a delta streams into: the one with `id`, else (without an
    /// ID) the latest unfinished one of `kind`, else a new unfinished item.
    fn streaming(l: *LiveItems, gpa: Allocator, id: []const u8, kind: types.ItemKind) Allocator.Error!*Entry {
        if (l.find(id)) |e| return e;
        if (id.len == 0) {
            var i = l.entries.items.len;
            while (i > 0) {
                i -= 1;
                const e = l.entries.items[i];
                if (e.item.kind == kind and e.item.status == .in_progress) return e;
            }
        }
        try l.add(gpa, .{ .id = id, .kind = kind, .status = .in_progress, .tool = if (kind == .tool_call) .{} else null });
        return l.entries.items[l.entries.items.len - 1];
    }

    /// Copies the items into `a`, in the order they started.
    pub fn snapshot(l: *const LiveItems, a: Allocator) Allocator.Error![]const Item {
        const out = try a.alloc(Item, l.entries.items.len);
        for (l.entries.items, out) |e, *item| {
            item.* = try clone(Item, a, e.item);
            item.text = try a.dupe(u8, e.text.items);
            if (item.tool) |*tool| tool.output = try a.dupe(u8, e.output.items);
        }
        return out;
    }
};

/// The latest update of each task that has not finished, oldest first.
pub const LiveTasks = struct {
    tasks: std.ArrayList(*Owned) = .empty,

    const Owned = struct { arena: std.heap.ArenaAllocator, task: types.Task };

    pub fn deinit(l: *LiveTasks, gpa: Allocator) void {
        for (l.tasks.items) |t| destroyOwned(gpa, t);
        l.tasks.deinit(gpa);
    }

    pub fn count(l: *const LiveTasks) usize {
        return l.tasks.items.len;
    }

    /// Records `task` as the latest update of its task, or forgets the task
    /// once it finished.
    pub fn track(l: *LiveTasks, gpa: Allocator, task: types.Task) void {
        if (task.id.len == 0) return;
        const known: ?usize = for (l.tasks.items, 0..) |t, i| {
            if (std.mem.eql(u8, t.task.id, task.id)) break i;
        } else null;
        if (task.status != .running) {
            if (known) |i| destroyOwned(gpa, l.tasks.orderedRemove(i));
            return;
        }
        const t = gpa.create(Owned) catch return log.err("out of memory: task {s} not tracked", .{task.id});
        t.* = .{ .arena = .init(gpa), .task = undefined };
        t.task = clone(types.Task, t.arena.allocator(), task) catch {
            destroyOwned(gpa, t);
            return log.err("out of memory: task {s} not tracked", .{task.id});
        };
        if (known) |i| {
            destroyOwned(gpa, l.tasks.items[i]);
            l.tasks.items[i] = t;
        } else l.tasks.append(gpa, t) catch {
            destroyOwned(gpa, t);
            log.err("out of memory: task {s} not tracked", .{task.id});
        };
    }

    /// Copies the tasks into `a`.
    pub fn snapshot(l: *const LiveTasks, a: Allocator) Allocator.Error![]types.Task {
        const out = try a.alloc(types.Task, l.tasks.items.len);
        for (l.tasks.items, out) |t, *task| task.* = try clone(types.Task, a, t.task);
        return out;
    }

    fn destroyOwned(gpa: Allocator, t: *Owned) void {
        t.arena.deinit();
        gpa.destroy(t);
    }
};

/// Clears the native messages `ev` carries, nested ones included (items,
/// turn results, session info), for sessions without `Config.include_raw`.
/// The items of a turn result are left alone: they were cleared as their
/// own events were delivered.
pub fn stripRaw(ev: *Event) void {
    ev.raw = null;
    switch (ev.payload) {
        .item_started => |*change| change.item.raw = null,
        .item_updated => |*change| change.item.raw = null,
        .item_completed => |*change| change.item.raw = null,
        .turn_completed => |*done| done.result.raw = null,
        .session_started => |*started| started.info.raw = null,
        .session_updated => |*updated| updated.info.raw = null,
        else => {},
    }
}

/// `name` with the harness's prefix ("<harness>/"), allocated from `a`
/// when it lacks it; null when it already has it.
pub fn prefixedName(a: Allocator, harness: []const u8, name: []const u8) Allocator.Error!?[]u8 {
    if (harness.len == 0) return null;
    if (name.len > harness.len and std.mem.startsWith(u8, name, harness) and name[harness.len] == '/') return null;
    return try std.fmt.allocPrint(a, "{s}/{s}", .{ harness, name });
}

// ---------------------------------------------------------------- tests

const Runtime = runtime.Runtime;

fn testEnv(threaded: *Io.Threaded) runtime.Env {
    return .{ .io = threaded.io(), .gpa = std.testing.allocator, .environ = .empty };
}

test "seq increases at delivery and state.seq matches" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // Emitted before start, numbered when delivered after session_started.
    r.emitPayload(.{ .notice = .{ .message = "early" } }, null);
    r.markStarted(.{ .id = "s1" }, false);
    try r.newTurn("t1", null);
    r.emitPayload(.{ .text_delta = .{ .item_id = "m1", .delta = "hi" } }, null);
    r.finishTurn("t1", .{ .text = "hi" });
    const st = try r.sessionState(arena.allocator());
    try std.testing.expectEqual(@as(u64, 4), st.seq);

    const want = [_]std.meta.Tag(Event.Payload){ .session_started, .notice, .text_delta, .turn_completed };
    for (want, 1..) |tag, seq| {
        const ev = try r.nextEvent(.none);
        defer ev.destroy();
        try std.testing.expectEqual(tag, ev.event.kind());
        try std.testing.expectEqual(@as(u64, seq), ev.event.seq);
    }
    r.finish(null);
}

test "state.items holds the running turn's partial text" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    r.markStarted(.{ .id = "s1" }, false);
    _ = r.runStarted("t1");

    r.emitPayload(.{ .item_completed = .{ .item = .{ .id = "u1", .kind = .user_message, .text = "hello there" } } }, null);
    r.emitPayload(.{ .text_delta = .{ .item_id = "m1", .delta = "hel" } }, null);
    r.emitPayload(.{ .text_delta = .{ .item_id = "m1", .delta = "lo" } }, null);
    r.emitPayload(.{ .item_started = .{ .item = .{ .id = "c1", .kind = .tool_call, .status = .in_progress, .tool = .{ .name = "Bash" } } } }, null);
    r.emitPayload(.{ .tool_output_delta = .{ .item_id = "c1", .delta = "line 1\n" } }, null);
    var st = try r.sessionState(a);
    try std.testing.expectEqual(@as(usize, 3), st.items.len);
    try std.testing.expectEqualStrings("hello there", st.items[0].text);
    try std.testing.expectEqual(types.ItemKind.assistant_message, st.items[1].kind);
    try std.testing.expectEqual(types.ItemStatus.in_progress, st.items[1].status);
    try std.testing.expectEqualStrings("hello", st.items[1].text);
    try std.testing.expectEqualStrings("line 1\n", st.items[2].tool.?.output);

    // A completed item replaces what was streamed; removed items go.
    r.emitPayload(.{ .item_completed = .{ .item = .{ .id = "m1", .kind = .assistant_message, .text = "hello!" } } }, null);
    r.emitPayload(.{ .items_removed = .{ .ids = &.{"u1"} } }, null);
    st = try r.sessionState(a);
    try std.testing.expectEqual(@as(usize, 2), st.items.len);
    try std.testing.expectEqualStrings("hello!", st.items[0].text);
    try std.testing.expectEqual(types.ItemStatus.completed, st.items[0].status);

    // Only the running turn's items are listed.
    r.finishTurn("t1", .{});
    st = try r.sessionState(a);
    try std.testing.expectEqual(@as(usize, 0), st.items.len);
    r.finish(null);
}

test "include_raw false clears nested native messages" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const raw: @import("json.zig").RawJson = .of("{}");
    r.markStarted(.{ .id = "s1", .raw = raw }, false);
    try r.newTurn("t1", null);
    r.emit(.{ .raw = raw, .payload = .{ .item_completed = .{ .item = .{ .id = "i1", .raw = raw } } } });
    r.finishTurn("t1", .{ .raw = raw });
    const res = try r.waitTurn("t1", arena.allocator(), .none, null);
    try std.testing.expect(res.raw == null);
    try std.testing.expect(res.items[0].raw == null);
    try std.testing.expect((try r.sessionInfo(arena.allocator())).raw == null);
    while (r.nextEvent(.{ .duration = .{ .raw = .zero, .clock = .awake } })) |ev| {
        defer ev.destroy();
        try std.testing.expect(ev.event.raw == null);
        switch (ev.event.payload) {
            .session_started => |s| try std.testing.expect(s.info.raw == null),
            .item_completed => |c| try std.testing.expect(c.item.raw == null),
            .turn_completed => |c| try std.testing.expect(c.result.raw == null),
            else => {},
        }
    } else |_| {}
    r.finish(null);
}

test "native event names get the harness prefix once" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "claude", .{});
    defer r.deinit();
    r.markStarted(.{ .id = "s1" }, false);
    r.emitPayload(.{ .native = .{ .name = "system/unknown_thing" } }, null);
    r.emitPayload(.{ .native = .{ .name = "claude/prompt_suggestion" } }, null);
    r.finish(null);
    const want = [_][]const u8{ "claude/system/unknown_thing", "claude/prompt_suggestion" };
    var seen: usize = 0;
    while (r.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .native) continue;
        try std.testing.expectEqualStrings(want[seen], ev.event.payload.native.name);
        seen += 1;
    } else |_| {}
    try std.testing.expectEqual(want.len, seen);
}

test "steerConsumed emits joined turn_started" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    r.markStarted(.{ .id = "s1" }, false);
    try r.newTurn("run", null);
    try r.joinTurn("steer-1", "run", null);
    r.steerConsumed("steer-1");
    r.steerConsumed("steer-1");
    r.finishTurn("run", .{ .text = "done" });
    try std.testing.expectEqualStrings("done", (try r.waitTurn("steer-1", arena.allocator(), .none, null)).text);
    r.finish(null);

    var started: usize = 0;
    while (r.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .turn_started) continue;
        started += 1;
        try std.testing.expectEqualStrings("steer-1", ev.event.turn_id);
        try std.testing.expectEqualStrings("run", ev.event.payload.turn_started.joined_turn_id);
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 1), started);
}

test "steerDropped ends cancelled with prompt_dropped" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    r.markStarted(.{ .id = "s1" }, false);
    try r.newTurn("run", null);
    try r.joinTurn("steer-1", "run", null);
    r.steerDropped("steer-1");
    var diag: @import("errors.zig").Diagnostics = .{};
    try std.testing.expectError(error.Cancelled, r.waitTurn("steer-1", arena.allocator(), .none, &diag));
    try std.testing.expectEqualStrings("prompt_dropped", diag.info.?.code);
    // The turn it joined runs on.
    try std.testing.expect(r.hasTurn("run"));
    r.finish(null);

    var dropped = false;
    while (r.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .turn_completed or !std.mem.eql(u8, ev.event.turn_id, "steer-1")) continue;
        const err = ev.event.payload.turn_completed.result.@"error".?;
        try std.testing.expectEqual(types.ErrorKind.cancelled, err.kind);
        try std.testing.expectEqualStrings("prompt_dropped", err.code);
        dropped = true;
    } else |_| {}
    try std.testing.expect(dropped);
}

test "failed turn emits an error item" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    r.markStarted(.{ .id = "s1" }, false);
    try r.newTurn("t1", null);
    r.finishTurn("t1", .{ .status = .failed, .@"error" = .{ .kind = .turn_failed, .message = "model overloaded" } });
    try r.newTurn("t2", null);
    r.finishTurn("t2", .{ .status = .interrupted });
    try r.newTurn("t3", null);
    r.finishTurn("t3", .{});

    const failed = try r.waitTurn("t1", a, .none, null);
    try std.testing.expectEqual(@as(usize, 1), failed.items.len);
    try std.testing.expectEqual(types.ItemKind.@"error", failed.items[0].kind);
    try std.testing.expectEqual(types.ItemStatus.failed, failed.items[0].status);
    try std.testing.expectEqualStrings("model overloaded", failed.items[0].text);
    const interrupted = try r.waitTurn("t2", a, .none, null);
    try std.testing.expectEqual(types.ItemStatus.cancelled, interrupted.items[0].status);
    try std.testing.expectEqual(@as(usize, 0), (try r.waitTurn("t3", a, .none, null)).items.len);
    r.finish(null);

    // The item is delivered before the turn ends.
    var last: ?std.meta.Tag(Event.Payload) = null;
    var errors_seen: usize = 0;
    while (r.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload == .item_completed) {
            try std.testing.expectEqual(types.ItemKind.@"error", ev.event.payload.item_completed.item.kind);
            errors_seen += 1;
        }
        if (ev.event.payload == .turn_completed and ev.event.payload.turn_completed.result.status != .completed) try std.testing.expectEqual(std.meta.Tag(Event.Payload).item_completed, last.?);
        last = ev.event.kind();
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 2), errors_seen);
}

test "usage events and the session info share one context window" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    r.setContextWindow(1000);
    r.markStarted(.{ .id = "s1" }, false);
    r.emitPayload(.{ .usage_updated = .{ .usage = .{ .context_tokens = 5 } } }, null);
    try std.testing.expectEqual(@as(i64, 1000), r.usage.context_window);
    r.emitPayload(.{ .usage_updated = .{ .usage = .{ .context_window = 2000 } } }, null);
    r.emitPayload(.{ .usage_updated = .{ .usage = .{ .context_tokens = 6 } } }, null);
    try std.testing.expectEqual(@as(i64, 2000), r.usage.context_window);
    try std.testing.expectEqual(@as(i64, 2000), r.contextWindow());
    r.setContextWindow(3000);
    r.emitPayload(.{ .usage_updated = .{ .usage = .{} } }, null);
    try std.testing.expectEqual(@as(i64, 3000), r.usage.context_window);
    r.finish(null);

    const want = [_]i64{ 1000, 2000, 2000, 3000 };
    var seen: usize = 0;
    while (r.nextEvent(.none)) |ev| {
        defer ev.destroy();
        if (ev.event.payload != .usage_updated) continue;
        try std.testing.expectEqual(want[seen], ev.event.payload.usage_updated.usage.context_window);
        seen += 1;
    } else |_| {}
    try std.testing.expectEqual(want.len, seen);
}

test "state lists unfinished tasks, the running and queued turns, and background work" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var r: Runtime = .init(testEnv(&threaded), "test", .{});
    defer r.deinit();
    r.markStarted(.{ .id = "s1" }, false);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    r.emitPayload(.{ .task_updated = .{ .task = .{ .id = "task-1", .kind = .subagent, .description = "look around" } } }, null);
    r.emitPayload(.{ .usage_updated = .{ .usage = .{ .context_tokens = 7 } } }, null);
    var st = try r.sessionState(a);
    try std.testing.expectEqual(@as(usize, 1), st.tasks.len);
    try std.testing.expectEqualStrings("look around", st.tasks[0].description);
    try std.testing.expect(st.background_work);
    try std.testing.expectEqualStrings("s1", st.info.id);
    try std.testing.expectEqual(@as(i64, 7), st.usage.context_tokens);

    r.emitPayload(.{ .task_updated = .{ .task = .{ .id = "task-1", .status = .completed } } }, null);
    st = try r.sessionState(a);
    try std.testing.expectEqual(@as(usize, 0), st.tasks.len);
    try std.testing.expect(!st.background_work);

    // A turn the harness started on its own is background work.
    _ = r.runStarted("bg");
    r.emit(.{ .turn_id = "bg", .payload = .{ .turn_started = .{ .origin = "task_notification" } } });
    r.emit(.{ .turn_id = "bg", .payload = .{ .status_changed = .{ .status = .running } } });
    st = try r.sessionState(a);
    try std.testing.expectEqualStrings("bg", st.running_turn_id);
    try std.testing.expectEqual(types.SessionStatus.running, st.status);
    try std.testing.expect(st.background_work);
    r.finishTurn("bg", .{});

    // Host input: one running, one queued; neither is background work.
    var log_buf: std.ArrayList(u8) = .empty;
    defer log_buf.deinit(std.testing.allocator);
    try r.submit("t1", .{ .text = "a" }, null, runtime.TestDelivery{ .log = &log_buf });
    _ = r.accepted("t1", "");
    try r.submit("t2", .{ .text = "b" }, null, runtime.TestDelivery{ .log = &log_buf });
    st = try r.sessionState(a);
    try std.testing.expectEqualStrings("t1", st.running_turn_id);
    try std.testing.expectEqual(@as(usize, 1), st.queued_turn_ids.len);
    try std.testing.expectEqualStrings("t2", st.queued_turn_ids[0]);
    try std.testing.expect(!st.background_work);
    r.finish(null);
}
