//! Session crons and wakeups (CronCreate, ScheduleWakeup, /loop) as tasks.
//! The CLI lists them only in the input of Stop and SubagentStop hooks
//! (`session_crons`), so the session registers observation hooks for both
//! and turns each list into `task_updated` events: a cron that re-fires is
//! native kind "cron", a one-shot wakeup "wakeup". A cron tool call makes
//! the list unknown until the next Stop hook, which a turn that is
//! interrupted or fails never runs; meanwhile a placeholder task keeps
//! `SessionState.background_work` set. The CLI cannot stop a cron through
//! the control protocol, so `stopTask` refuses them; they end with the
//! process.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const kit = agent.providerkit;
const eql = kit.eql;

const session_mod = @import("session.zig");
const ClaudeSession = session_mod.ClaudeSession;

/// Hook events whose input lists the crons, in callback ID order.
pub const hook_events = [_][]const u8{ "Stop", "SubagentStop" };
/// Callback IDs of the cron hooks: the prefix and the event's index.
pub const callback_prefix = "cron_";
/// The task that stands for crons a tool call may have changed.
pub const pending_id = "session_crons";
/// The model tools that change the crons.
const cron_tools = [_][]const u8{ "CronCreate", "CronDelete", "ScheduleWakeup" };

const log = std.log.scoped(.agent);

pub const Tracker = struct {
    mutex: Io.Mutex = .init,
    /// The crons the last hook listed, by ID.
    known: kit.OwnedMap(*kit.Owned(types.Task)) = .{},
    /// A cron tool ran since the last hook; the placeholder task runs.
    pending: bool = false,

    pub fn deinit(tracker: *Tracker, gpa: Allocator) void {
        tracker.known.deinit(gpa);
    }

    /// Whether `task_id` is a cron, a wakeup, or the placeholder.
    pub fn isCron(tracker: *Tracker, io: Io, task_id: []const u8) bool {
        tracker.mutex.lockUncancelable(io);
        defer tracker.mutex.unlock(io);
        return (tracker.pending and eql(task_id, pending_id)) or tracker.known.contains(task_id);
    }
};

/// Whether `id` is the callback ID of a cron hook.
pub fn isCallback(id: []const u8) bool {
    if (!std.mem.startsWith(u8, id, callback_prefix)) return false;
    const n = std.fmt.parseInt(usize, id[callback_prefix.len..], 10) catch return false;
    return n < hook_events.len;
}

/// Reads the crons a Stop or SubagentStop hook's input lists and reports
/// what changed. A CLI that lists none (older than the field) reports no
/// crons but still settles the placeholder.
pub fn observeHook(claude: *ClaudeSession, a: Allocator, input: JsonView) Allocator.Error!void {
    const gpa = claude.gpa();
    const tracker = &claude.crons;
    var updates: std.ArrayList(types.Task) = .empty;
    {
        tracker.mutex.lockUncancelable(claude.io());
        defer tracker.mutex.unlock(claude.io());
        if (tracker.pending) {
            tracker.pending = false;
            try updates.append(a, placeholder(.completed));
        }
        const list = input.get("session_crons");
        if (list.v != null and list.v.? == .array) {
            var listed: std.StringHashMapUnmanaged(void) = .empty;
            for (list.items()) |value| {
                const cron = JsonView.of(value);
                const id = cron.str("id");
                if (id.len == 0 or listed.contains(id)) continue;
                try listed.put(a, id, {});
                const task: types.Task = .{
                    .id = id,
                    .kind = .other,
                    .native_kind = if (cron.flag("recurring")) types.task_native_kind.cron else types.task_native_kind.wakeup,
                    .description = cron.str("prompt"),
                    .summary = cron.str("schedule"),
                };
                if (tracker.known.get(id)) |old| if (sameCron(old.value, task)) continue;
                try tracker.known.putCopy(gpa, id, task);
                try updates.append(a, task);
            }
            var gone: std.ArrayList([]const u8) = .empty;
            for (tracker.known.keys()) |id| if (!listed.contains(id)) try gone.append(a, try a.dupe(u8, id));
            for (gone.items) |id| {
                const old = tracker.known.take(gpa, id).?;
                defer old.destroy(gpa);
                var ended = try agent.providerkit.clone(types.Task, a, old.value);
                ended.status = .completed;
                try updates.append(a, ended);
            }
        }
    }
    for (updates.items) |task| claude.emit(.{ .payload = .{ .task_updated = .{ .task = task } } });
}

fn sameCron(old: types.Task, new: types.Task) bool {
    return eql(old.native_kind, new.native_kind) and eql(old.description, new.description) and eql(old.summary, new.summary);
}

fn placeholder(status: types.TaskStatus) types.Task {
    return .{
        .id = pending_id,
        .kind = .other,
        .native_kind = types.task_native_kind.cron,
        .status = status,
        .description = "Scheduled work may have changed; the list is known after the next Stop hook",
    };
}

/// Notes a tool call item: a cron tool marks the crons unknown and starts
/// the placeholder task.
pub fn observeItem(claude: *ClaudeSession, item: types.Item) void {
    const tool = item.tool orelse return;
    if (item.kind != .tool_call or !kit.contains(&cron_tools, tool.name)) return;
    const tracker = &claude.crons;
    {
        tracker.mutex.lockUncancelable(claude.io());
        defer tracker.mutex.unlock(claude.io());
        if (tracker.pending) return;
        tracker.pending = true;
    }
    claude.emit(.{ .payload = .{ .task_updated = .{ .task = placeholder(.running) } } });
}

/// Ends every cron and the placeholder: they die with the CLI process.
pub fn endAll(claude: *ClaudeSession) void {
    const gpa = claude.gpa();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var updates: std.ArrayList(types.Task) = .empty;
    {
        const tracker = &claude.crons;
        tracker.mutex.lockUncancelable(claude.io());
        defer tracker.mutex.unlock(claude.io());
        if (tracker.pending) updates.append(a, placeholder(.stopped)) catch {};
        tracker.pending = false;
        for (tracker.known.map.values()) |owned| {
            var ended = agent.providerkit.clone(types.Task, a, owned.value) catch continue;
            ended.status = .stopped;
            updates.append(a, ended) catch log.err("claude: out of memory: cron {s} left running", .{owned.value.id});
        }
        tracker.known.clear(gpa);
    }
    for (updates.items) |task| claude.emit(.{ .payload = .{ .task_updated = .{ .task = task } } });
}
