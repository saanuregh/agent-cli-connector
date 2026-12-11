//! Subagent and workflow tasks: the pi-subagents events the bridge forwards
//! from the extension event bus, stopping a pi-subagents agent, and the
//! runs that "subagent" tool results report.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const kit = agent.providerkit;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const Session = agent.Session;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const eql = kit.eql;

const decode = @import("decode.zig");
const bridge_events = @import("bridge_events.zig");
const PiSession = @import("session.zig").PiSession;
const Translator = @import("translate.zig").Translator;

/// A task with the memory it points to.
pub const TaskEntry = kit.Owned(types.Task);

/// How long stopping a pi-subagents agent may take: pi-subagents waits up
/// to 5 s for the agent and the agents below it to settle, and the bridge
/// up to 10 s for its reply.
const stop_timeout_ms = 15_000;

/// The pi-subagents events the bridge forwards.
const BusEvent = enum { created, started, steered, compacted, completed, failed, workflow_started, workflow_settled };

/// Maps a subagents:* event the bridge forwarded to a task update. Agents
/// stay running past the turn, as background runs do, until pi-subagents
/// reports them finished. Runs on the reader task.
pub fn busEvent(pi: *PiSession, a: Allocator, text: []const u8, raw: RawJson) !void {
    const forwarded = JsonView.parseBytes(a, text);
    const payload = forwarded.get("payload");
    const id = payload.str("id");
    if (id.len == 0) return;
    const event = std.meta.stringToEnum(BusEvent, forwarded.str("event"));
    const workflow = event == .workflow_started or event == .workflow_settled;
    var snapshot: types.Task = undefined;
    {
        pi.lock();
        defer pi.unlock();
        const entry = for (pi.tasks.items) |task_entry| {
            if (eql(task_entry.value.id, id)) break task_entry;
        } else blk: {
            const task: types.Task = if (workflow)
                .{ .id = id, .kind = .workflow, .native_kind = types.task_native_kind.pi_workflow, .workflow = .{} }
            else
                .{ .id = id, .kind = .subagent, .native_kind = types.task_native_kind.pi_subagent, .subagent = .{ .depth = 1 } };
            const task_entry = try TaskEntry.create(pi.gpa, task);
            pi.tasks.append(pi.gpa, task_entry) catch |e| {
                task_entry.destroy(pi.gpa);
                return e;
            };
            break :blk task_entry;
        };
        const task_arena = entry.arena.allocator();
        const task = &entry.value;
        if (workflow) try applyWorkflow(task_arena, task, payload) else try applyAgent(task_arena, task, event, payload);
        snapshot = try kit.clone(types.Task, a, task.*);
        if (task.status != .running) {
            for (pi.tasks.items, 0..) |task_entry, i| if (task_entry == entry) {
                _ = pi.tasks.swapRemove(i);
                break;
            };
            entry.destroy(pi.gpa);
        }
    }
    pi.rt().emit(.{ .raw = raw, .payload = .{ .task_updated = .{ .task = snapshot } } });
}

/// Applies an agent lifecycle event. Nested agents name the agent that
/// started them, and workflow agents their workflow. `usage` includes the
/// agents below, so the agent's own usage is taken when known, which keeps
/// totals over the tree from counting a nested agent twice.
fn applyAgent(a: Allocator, task: *types.Task, event: ?BusEvent, payload: JsonView) !void {
    const sub = &task.subagent.?;
    if (payload.str("description").len > 0) task.description = try a.dupe(u8, payload.str("description"));
    if (payload.str("type").len > 0) sub.type = try a.dupe(u8, payload.str("type"));
    if (payload.has("isBackground")) sub.background = payload.flag("isBackground");
    if (payload.has("depth")) sub.depth = payload.uint32("depth");
    const parent = kit.firstOf(&.{ payload.str("parentAgentId"), payload.str("workflowId") });
    if (parent.len > 0) task.parent_task_id = try a.dupe(u8, parent);
    // Builds older than nested events report only `usage`.
    if (payload.has("ownUsage")) {
        task.usage = decode.usage(payload.get("ownUsage"));
    } else if (payload.has("usage")) task.usage = decode.usage(payload.get("usage"));
    const kind = event orelse return;
    switch (kind) {
        .created, .started => task.status = .running,
        .steered => task.summary = try std.fmt.allocPrint(a, "steered: {s}", .{payload.str("message")}),
        .compacted => task.summary = "context compacted",
        .completed, .failed => {
            const status = payload.str("status");
            task.status = if (eql(status, "stopped") or eql(status, "aborted")) .stopped else if (kind == .failed) .failed else .completed;
            task.output = try a.dupe(u8, payload.str("result"));
            task.@"error" = try a.dupe(u8, payload.str("error"));
            task.tool_uses = payload.uint32("toolUses");
            task.duration_ms = payload.int("durationMs");
        },
        .workflow_started, .workflow_settled => unreachable,
    }
}

/// Applies a workflow run summary. Its agents arrive as agent events whose
/// tasks name the workflow as their parent.
fn applyWorkflow(a: Allocator, task: *types.Task, payload: JsonView) !void {
    task.description = try a.dupe(u8, kit.firstOf(&.{ payload.str("description"), payload.str("name") }));
    task.summary = try a.dupe(u8, payload.str("phaseLabel"));
    task.tool_call_id = try a.dupe(u8, payload.str("toolCallId"));
    task.tool_uses = payload.uint32("totalToolCalls");
    task.duration_ms = payload.int("durationMs");
    if (payload.int("totalTokens") > 0) task.usage = .{ .total_tokens = payload.int("totalTokens") };
    const Status = enum { running, completed, failed, killed };
    task.status = switch (std.meta.stringToEnum(Status, payload.str("status")) orelse .running) {
        .running => .running,
        .completed => .completed,
        .failed => .failed,
        .killed => .stopped,
    };
    task.@"error" = try a.dupe(u8, payload.str("error"));
    // The script's return value: text as it is, anything else as JSON.
    const result = payload.get("result");
    if (result.v) |v| task.output = switch (v) {
        .string => |s| try a.dupe(u8, s),
        .null => "",
        else => (try result.raw(a)).?.bytes,
    };
}

/// Stops a pi-subagents agent through its "subagents:rpc:stop" channel
/// (the session vtable's `stop_task`). Returns once the agent and the
/// agents below it settled, or pi-subagents' settle bound passed; the
/// task then ends with status stopped.
pub fn stopTask(session: *Session, task_id: []const u8, diag: ?*Diagnostics) Error!void {
    const pi = PiSession.of(session);
    const Found = struct { kind: types.TaskKind, owned: bool };
    const found: ?Found = blk: {
        pi.lock();
        defer pi.unlock();
        for (pi.tasks.items) |entry| if (eql(entry.value.id, task_id))
            break :blk .{ .kind = entry.value.kind, .owned = entry.value.parent_task_id.len > 0 };
        break :blk null;
    };
    const task = found orelse return errors.fail(diag, .not_found, "pi: no running pi-subagents agent {s}", .{task_id});
    if (task.kind == .workflow) return errors.unsupported(diag, "pi", "stopping a pi-subagents workflow");
    // pi-subagents refuses these too: the owner waits on them.
    if (task.owned) return errors.fail(diag, .invalid_params, "pi: agent {s} belongs to another agent or workflow; stop that one instead", .{task_id});
    if (!pi.subagents_rpc.load(.acquire)) return errors.unsupported(diag, "pi", "stopping agents without pi-subagents' RPC channels");
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const answer = try bridge_events.runControl(pi, arena.allocator(), .{ .action = "stop_subagent", .agentId = task_id }, stop_timeout_ms, diag);
    if (!answer.ok) return errors.fail(diag, .invalid_params, "pi: stop {s}: {s}", .{ task_id, answer.err });
}

// ---------------------------------------------------------------- subagent tool results

/// A running subagent task of a tool call, which is its `tool_call_id`.
pub const Subtask = kit.Owned(types.Task);

/// Reports the runs of a subagent tool as subagent tasks and remembers
/// their session files.
pub fn toolTasks(translator: *Translator, a: Allocator, call_id: []const u8, result: JsonView, args: JsonView, done: bool, raw: RawJson) !void {
    const found = try decode.subagentTasks(a, call_id, result, args, done);
    try translator.pi.addSubagentFiles(found.files);
    for (found.tasks) |task| {
        const existing = for (translator.subtasks.items, 0..) |subtask, i| {
            if (eql(subtask.value.tool_call_id, call_id) and eql(subtask.value.id, task.id)) break i;
        } else null;
        if (existing) |i| translator.subtasks.orderedRemove(i).destroy(translator.gpa);
        if (task.status == .running) {
            const subtask = try Subtask.create(translator.gpa, task);
            errdefer subtask.destroy(translator.gpa);
            try translator.subtasks.append(translator.gpa, subtask);
        }
        translator.pi.rt().emit(.{ .raw = raw, .payload = .{ .task_updated = .{ .task = task } } });
    }
}

/// Ends the subagent tasks of tool call `call_id` still running with
/// `status`.
pub fn closeToolTasks(translator: *Translator, call_id: []const u8, status: types.TaskStatus, err_text: []const u8, raw: RawJson) void {
    var i: usize = 0;
    while (i < translator.subtasks.items.len) {
        const subtask = translator.subtasks.items[i];
        if (!eql(subtask.value.tool_call_id, call_id)) {
            i += 1;
            continue;
        }
        _ = translator.subtasks.orderedRemove(i);
        var task = subtask.value;
        task.status = status;
        task.@"error" = err_text;
        translator.pi.rt().emit(.{ .raw = raw, .payload = .{ .task_updated = .{ .task = task } } });
        subtask.destroy(translator.gpa);
    }
}
