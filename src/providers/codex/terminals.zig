//! Background terminals: commands (commandExecution with a processId) that
//! keep running after their turn. They are listed with
//! thread/backgroundTerminals/list when a turn that started one ends, and
//! every `poll_interval_ms` while any runs; each is a `Task` of kind shell
//! until it is gone. `stop` serves `stopTask` for them, and the terminals
//! of an interrupted turn are terminated. The state is guarded by the
//! session lock.
const std = @import("std");
const agent = @import("agent");
const session_module = @import("session.zig");
const CodexSession = session_module.CodexSession;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = agent.types;
const providerkit = agent.providerkit;
const errors = providerkit.errors;
const JsonView = agent.json.JsonView;
const Id = agent.Id;
const IdMap = providerkit.IdMap;
const Diagnostics = agent.Diagnostics;
const Error = errors.Error;
const StoredTask = providerkit.Owned(types.Task);
const eql = providerkit.eql;
const log = std.log.scoped(.agent);

/// Bound the turns whose background terminals are remembered, and the
/// terminals remembered per turn.
const max_process_turns = 32;
const max_turn_processes = 32;
const poll_interval_ms = 5_000;
const list_timeout_ms = 10_000;
/// Bounds each terminate call of an interrupted turn's terminals.
const terminate_timeout_ms = 2_000;
/// Bounds the terminate call of `stop`, and how long `stop` waits until
/// the terminal is no longer listed.
const stop_timeout_ms = 10_000;
const confirm_timeout_ms = 15_000;
const confirm_step_ms = 200;

pub const State = struct {
    /// Turn → the terminals its commands started that did not finish,
    /// oldest turn first.
    turn_processes: IdMap(std.ArrayList(Id)) = .empty,
    /// Terminals of commands still running in a turn that did not end.
    /// They are part of the turn, not tasks.
    foreground: IdMap(void) = .empty,
    /// Terminals reported as running tasks, by process ID.
    listed: IdMap(*StoredTask) = .empty,
    /// Listed terminals `stop` terminated; they end as stopped.
    stopping: IdMap(void) = .empty,
    refreshing: bool = false,
    /// A refresh was asked for while one ran.
    dirty: bool = false,
    polling: bool = false,
    /// The app-server has no thread/backgroundTerminals/list.
    unsupported: bool = false,

    pub fn deinit(state: *State, gpa: Allocator) void {
        for (state.turn_processes.values()) |*list| list.deinit(gpa);
        state.turn_processes.deinit(gpa);
        state.foreground.deinit(gpa);
        for (state.listed.values()) |task| task.destroy(gpa);
        state.listed.deinit(gpa);
        state.stopping.deinit(gpa);
    }
};

fn outOfMemory(what: []const u8) void {
    log.err("codex: {s} failed: out of memory", .{what});
}

/// Records a main-thread command's terminal for its turn while the command
/// runs, and forgets it once it completed. Call with the session lock held.
pub fn noteProcessLocked(codex: *CodexSession, turn: []const u8, thread_item: JsonView, completed: bool) void {
    const process = thread_item.str("processId");
    if (turn.len == 0 or process.len == 0 or !eql(thread_item.str("type"), "commandExecution")) return;
    const gpa = codex.env.gpa;
    const state = &codex.terminals;
    const turns = &state.turn_processes;
    if (completed) {
        // A failed command can still run: Codex reports the live command of
        // an interrupted turn as failed.
        if (!eql(thread_item.str("status"), "completed")) return;
        _ = state.foreground.orderedRemove(.of(process));
        const list = turns.getPtr(.of(turn)) orelse return;
        for (list.items, 0..) |*id, i| if (id.eql(process)) {
            _ = list.orderedRemove(i);
            break;
        };
        return;
    }
    const gop = turns.getOrPut(gpa, .of(turn)) catch return outOfMemory("remembering a background terminal");
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (gop.value_ptr.items.len < max_turn_processes and !providerkit.containsId(gop.value_ptr.items, process)) {
        gop.value_ptr.append(gpa, .of(process)) catch outOfMemory("remembering a background terminal");
        state.foreground.put(gpa, .of(process), {}) catch outOfMemory("remembering a background terminal");
    }
    if (turns.count() > max_process_turns) {
        var list = turns.values()[0];
        for (list.items) |*id| _ = state.foreground.orderedRemove(id.*);
        list.deinit(gpa);
        turns.orderedRemoveAt(0);
    }
}

/// Handles the end of main-thread turn `turn`: its terminals that still
/// run are listed, on a session task, as background terminals.
pub fn turnEnded(codex: *CodexSession, turn: []const u8) void {
    codex.mutex.lockUncancelable(codex.env.io);
    const state = &codex.terminals;
    const started = state.turn_processes.get(.of(turn));
    if (started) |list| for (list.items) |*id| {
        _ = state.foreground.orderedRemove(id.*);
    };
    const wanted = !state.unsupported and (started != null or state.listed.count() > 0);
    codex.mutex.unlock(codex.env.io);
    if (wanted) codex.rt().spawn(refresh, .{codex}) catch
        log.debug("codex: cannot start a task to list background terminals", .{});
}

/// Takes the terminals of turn `turn` that did not finish, allocated from
/// `a`.
fn takeTurnProcesses(codex: *CodexSession, a: Allocator, turn: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    const state = &codex.terminals;
    var list = (state.turn_processes.fetchOrderedRemove(.of(turn)) orelse return &.{}).value;
    defer list.deinit(codex.env.gpa);
    for (list.items) |*id| {
        _ = state.foreground.orderedRemove(id.*);
        out.append(a, a.dupe(u8, id.slice()) catch continue) catch outOfMemory("listing background terminals");
    }
    return out.items;
}

/// Terminates the terminals of interrupted turn `turn` on a session task,
/// so the interrupt returns once Codex acknowledged it.
pub fn endLater(codex: *CodexSession, turn: Id) void {
    codex.rt().spawn(end, .{ codex, turn }) catch end(codex, turn);
}

/// Terminates, best effort, the terminals that turn `turn` started and
/// that did not finish. A terminal that already exited is not an error.
pub fn end(codex: *CodexSession, turn: Id) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const thread = a.dupe(u8, codex.threadId().slice()) catch return;
    for (takeTurnProcesses(codex, a, turn.slice())) |process| {
        const params = agent.json.toValue(a, .{ .threadId = thread, .processId = process }) catch return;
        _ = codex.client.call(a, "thread/backgroundTerminals/terminate", params, .{ .owner = codex, .timeout_ms = terminate_timeout_ms }, null) catch |e|
            log.debug("codex: terminating background terminal {s} failed: {t}", .{ process, e });
    }
}

/// Whether `id` is a background terminal reported as a running task.
pub fn isListed(codex: *CodexSession, id: []const u8) bool {
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    return codex.terminals.listed.contains(.of(id));
}

/// Terminates background terminal `id` and returns once Codex no longer
/// lists it, after which its task ended as stopped.
pub fn stop(codex: *CodexSession, id: []const u8, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = codex.env.io;
    codex.mutex.lockUncancelable(io);
    codex.terminals.stopping.put(codex.env.gpa, .of(id), {}) catch {};
    codex.mutex.unlock(io);
    var params = try codex.threadIdParams(a);
    try params.str("processId", id);
    _ = codex.threadCall(a, "thread/backgroundTerminals/terminate", params.value(), stop_timeout_ms, diag) catch |e| {
        codex.mutex.lockUncancelable(io);
        _ = codex.terminals.stopping.orderedRemove(.of(id));
        codex.mutex.unlock(io);
        return e;
    };
    var waited: i64 = 0;
    while (true) : (waited += confirm_step_ms) {
        refresh(codex);
        if (!isListed(codex, id)) return;
        try codex.rt().ensureOpen(diag);
        if (waited >= confirm_timeout_ms) return errors.fail(diag, .timeout, "codex: background terminal {s} still runs {d} ms after it was terminated", .{ id, confirm_timeout_ms });
        io.sleep(.fromMilliseconds(confirm_step_ms), .awake) catch return errors.fail(diag, .cancelled, "codex: stopping background terminal {s} was cancelled", .{id});
    }
}

/// Lists the thread's background terminals and reports new ones as
/// running tasks and those gone as ended. One listing runs at a time; a
/// call while one runs makes it list again. While any is listed, a poll
/// task lists them again every `poll_interval_ms`.
fn refresh(codex: *CodexSession) void {
    const io = codex.env.io;
    const state = &codex.terminals;
    codex.mutex.lockUncancelable(io);
    if (state.refreshing) {
        state.dirty = true;
        return codex.mutex.unlock(io);
    }
    state.refreshing = true;
    codex.mutex.unlock(io);
    while (true) {
        listOnce(codex);
        codex.mutex.lockUncancelable(io);
        if (state.dirty and !state.unsupported) {
            state.dirty = false;
            codex.mutex.unlock(io);
            continue;
        }
        state.refreshing = false;
        state.dirty = false;
        const poll_now = !state.polling and !state.unsupported and state.listed.count() > 0;
        if (poll_now) state.polling = true;
        codex.mutex.unlock(io);
        if (poll_now) codex.rt().spawn(poll, .{codex}) catch {
            codex.mutex.lockUncancelable(io);
            state.polling = false;
            codex.mutex.unlock(io);
            log.debug("codex: cannot start a task to poll background terminals", .{});
        };
        return;
    }
}

/// Lists the terminals again every `poll_interval_ms` until none is
/// listed. Ends when the session closes, which cancels the sleep.
fn poll(codex: *CodexSession) Io.Cancelable!void {
    const state = &codex.terminals;
    while (true) {
        try codex.env.io.sleep(.fromMilliseconds(poll_interval_ms), .awake);
        refresh(codex);
        codex.mutex.lockUncancelable(codex.env.io);
        const more = state.listed.count() > 0 and !state.unsupported;
        if (!more) state.polling = false;
        codex.mutex.unlock(codex.env.io);
        if (!more) return;
    }
}

const Row = struct { process: []const u8, item: []const u8, command: []const u8 };

fn listOnce(codex: *CodexSession) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .{};
    const rows = listRows(codex, a, &diag) catch |e| {
        const info = Diagnostics.of(&diag, e);
        if (info.kind == .protocol and info.rpc_code == -32601) {
            codex.mutex.lockUncancelable(codex.env.io);
            codex.terminals.unsupported = true;
            codex.mutex.unlock(codex.env.io);
        }
        log.debug("codex: listing background terminals failed: {s}", .{info.message});
        return;
    };
    apply(codex, a, rows) catch outOfMemory("updating background terminal tasks");
}

/// Every background terminal of the thread, following the list's pages to
/// the end. A cursor Codex gives twice fails the listing, since a partial
/// one would report the unlisted terminals as ended.
fn listRows(codex: *CodexSession, a: Allocator, diag: *Diagnostics) Error![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    var params = try codex.threadIdParams(a);
    var cursors: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        const response = try codex.threadCall(a, "thread/backgroundTerminals/list", params.value(), list_timeout_ms, diag);
        for (response.get("data").items()) |value| {
            const row = JsonView.of(value);
            const process = row.str("processId");
            if (process.len == 0) continue;
            try rows.append(a, .{ .process = process, .item = row.str("itemId"), .command = row.str("command") });
        }
        const cursor = response.str("nextCursor");
        if (cursor.len == 0) break;
        if ((try cursors.getOrPut(a, cursor)).found_existing) {
            log.warn("codex: thread/backgroundTerminals/list gave cursor {s} twice; background terminals are not updated", .{cursor});
            return errors.fail(diag, .protocol, "codex: thread/backgroundTerminals/list gave cursor {s} twice", .{cursor});
        }
        try params.str("cursor", cursor);
    }
    return rows.items;
}

/// Reports the terminals in `rows` that are not foreground commands and
/// were not listed as started tasks, and the listed ones missing from
/// `rows` as ended.
fn apply(codex: *CodexSession, a: Allocator, rows: []const Row) Allocator.Error!void {
    const gpa = codex.env.gpa;
    const state = &codex.terminals;
    var changes: std.ArrayList(types.Task) = .empty;
    codex.mutex.lockUncancelable(codex.env.io);
    {
        defer codex.mutex.unlock(codex.env.io);
        var present: IdMap(void) = .empty;
        for (rows) |row| {
            if (state.foreground.contains(.of(row.process))) continue;
            try present.put(a, .of(row.process), {});
            if (state.listed.contains(.of(row.process))) continue;
            const task: types.Task = .{
                .id = row.process,
                .kind = .shell,
                .native_kind = types.task_native_kind.background_terminal,
                .description = row.command,
                .tool_call_id = row.item,
            };
            const stored = try StoredTask.create(gpa, task);
            state.listed.put(gpa, .of(row.process), stored) catch |e| {
                stored.destroy(gpa);
                return e;
            };
            try changes.append(a, task);
        }
        var i: usize = 0;
        while (i < state.listed.count()) {
            const id = state.listed.keys()[i];
            if (present.contains(id)) {
                i += 1;
                continue;
            }
            const stored = state.listed.values()[i];
            const stopped = state.stopping.orderedRemove(id);
            state.listed.orderedRemoveAt(i);
            defer stored.destroy(gpa);
            var task = try providerkit.clone(types.Task, a, stored.value);
            task.status = if (stopped) .stopped else .completed;
            try changes.append(a, task);
        }
    }
    for (changes.items) |task| codex.rt().emit(.{ .payload = .{ .task_updated = .{ .task = task } } });
}
