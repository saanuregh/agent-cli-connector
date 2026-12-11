//! Turns app-server notifications and requests for one thread, and its
//! subagent threads, into events, and answers requests. The translator's
//! state is guarded by the session lock.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const requests = @import("requests.zig");
const session_module = @import("session.zig");
const CodexSession = session_module.CodexSession;
const Allocator = std.mem.Allocator;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Id = agent.Id;
const Value = std.json.Value;
const Error = errors.Error;
const IdMap = providerkit.IdMap;
const containsId = providerkit.containsId;
const StoredItem = providerkit.Owned(types.Item);
const StoredTask = providerkit.Owned(types.Task);
const eql = providerkit.eql;
const log = std.log.scoped(.agent);

/// Bounds the remembered main-thread turns.
const max_turn_order = 256;
/// Bounds the child threads remembered; beyond it the oldest ended ones are
/// forgotten.
const max_children = 256;
/// Bounds the recent stopped turns whose late subagent turns are stopped.
const max_stopped_turns = 32;
/// Bound the turns whose background terminals are remembered, and the
/// terminals remembered per turn.
const max_process_turns = 32;
const max_turn_processes = 32;
/// Bounds the remembered auto-review denials of items not completed yet.
const max_denials = 64;

const RetryState = struct { attempt: u32 = 0, max: u32 = 0 };

/// Steered input with a host-chosen turn ID, until Codex records it or the
/// turn it joined ends.
const Steer = struct {
    /// The native turn the input joined.
    joined: Id,
    /// The runtime registered the input's turn as joining `joined`.
    registered: bool = false,
    /// Codex recorded the input as a user message.
    consumed: bool = false,
};

pub const Translator = struct {
    /// Set while a turn/start that asked for an output schema is in flight
    /// and its turn has not started yet.
    start_schema: bool = false,
    schema_turns: IdMap(void) = .empty,
    /// Set from before turn/start is sent until its turn is accepted.
    start_pending: bool = false,
    final_text: IdMap([]u8) = .empty,
    /// Started main-thread items, in start order.
    items: IdMap(*StoredItem) = .empty,
    /// Child thread → the item that spawned it (empty when only the turn
    /// chain links them).
    children: IdMap(Id) = .empty,
    tasks: IdMap(*StoredTask) = .empty,
    /// Child thread → its running turn.
    child_turns: IdMap(Id) = .empty,
    /// Started items of each child thread, in start order.
    child_running: IdMap(std.ArrayList(*StoredItem)) = .empty,
    /// Child threads in the order they became known.
    child_order: std.ArrayList(Id) = .empty,
    /// Recent turns that ended interrupted or failed.
    stopped: std.ArrayList(Id) = .empty,
    /// The thread total at the latest usage update, valid when
    /// `have_total`; `turn_usage` sums the current turn's share.
    usage_total: decode.TokenUsage = .{},
    have_total: bool = false,
    turn_usage: decode.TokenUsage = .{},
    context_tokens: i64 = 0,
    retries: IdMap(RetryState) = .empty,
    /// The merged native rate-limit snapshot (JSON) per limit ID.
    rate_limits: IdMap([]u8) = .empty,
    /// Recent main-thread turns in start order, and the items reported for
    /// each, so a rewind can report them removed.
    turn_order: std.ArrayList(Id) = .empty,
    turn_item_ids: IdMap(std.ArrayList(Id)) = .empty,
    /// Pending async question requests → their turn.
    async_turns: IdMap(Id) = .empty,
    /// Turn → the background terminals (commandExecution processId) it
    /// started that did not finish, oldest turn first.
    turn_processes: IdMap(std.ArrayList(Id)) = .empty,
    /// Steered input by its turn ID.
    steers: IdMap(Steer) = .empty,
    /// Turns this session started whose user message Codex has not
    /// recorded yet.
    prompt_pending: IdMap(void) = .empty,
    /// Item → the rationale of the auto-review that denied it (owned).
    denials: IdMap([]u8) = .empty,

    pub fn deinit(translator: *Translator, gpa: Allocator) void {
        translator.schema_turns.deinit(gpa);
        for (translator.final_text.values()) |text| gpa.free(text);
        translator.final_text.deinit(gpa);
        for (translator.items.values()) |item| item.destroy(gpa);
        translator.items.deinit(gpa);
        translator.children.deinit(gpa);
        for (translator.tasks.values()) |task| task.destroy(gpa);
        translator.tasks.deinit(gpa);
        translator.child_turns.deinit(gpa);
        for (translator.child_running.values()) |*list| freeItems(gpa, list);
        translator.child_running.deinit(gpa);
        translator.child_order.deinit(gpa);
        translator.stopped.deinit(gpa);
        translator.retries.deinit(gpa);
        for (translator.rate_limits.values()) |bytes| gpa.free(bytes);
        translator.rate_limits.deinit(gpa);
        translator.turn_order.deinit(gpa);
        for (translator.turn_item_ids.values()) |*list| list.deinit(gpa);
        translator.turn_item_ids.deinit(gpa);
        translator.async_turns.deinit(gpa);
        for (translator.turn_processes.values()) |*list| list.deinit(gpa);
        translator.turn_processes.deinit(gpa);
        translator.steers.deinit(gpa);
        translator.prompt_pending.deinit(gpa);
        for (translator.denials.values()) |text| gpa.free(text);
        translator.denials.deinit(gpa);
    }
};

fn freeItems(gpa: Allocator, list: *std.ArrayList(*StoredItem)) void {
    for (list.items) |item| item.destroy(gpa);
    list.deinit(gpa);
}

fn lock(codex: *CodexSession) void {
    codex.mutex.lockUncancelable(codex.env.io);
}

fn unlock(codex: *CodexSession) void {
    codex.mutex.unlock(codex.env.io);
}

fn emit(codex: *CodexSession, turn: []const u8, raw: ?RawJson, payload: types.Event.Payload) void {
    codex.rt().emit(.{ .turn_id = turn, .raw = raw, .payload = payload });
}

/// Logs translator state lost for lack of memory. The reader cannot pass
/// the error to anyone, and the stream goes on without that state.
fn outOfMemory(what: []const u8) void {
    log.err("codex: {s} failed: out of memory", .{what});
}

/// Appends `id` to `list`, dropping the oldest entry beyond `max`.
fn appendBounded(gpa: Allocator, list: *std.ArrayList(Id), id: []const u8, max: usize) Allocator.Error!void {
    try list.append(gpa, .of(id));
    if (list.items.len > max) _ = list.orderedRemove(0);
}

// ---------------------------------------------------------------- starts

/// Records, before turn/start is sent, whether the turn asks for an output
/// schema: Codex can start and finish the turn before the reply arrives.
pub fn beginStart(codex: *CodexSession, has_schema: bool) void {
    lock(codex);
    defer unlock(codex);
    codex.translator.start_schema = has_schema;
    codex.translator.start_pending = true;
}

/// Ends the turn/start of `turn` (empty when it failed). A schema not
/// already given to the turn when it started is given to it now.
pub fn endStart(codex: *CodexSession, turn: []const u8) void {
    const translator = &codex.translator;
    lock(codex);
    defer unlock(codex);
    if (translator.start_schema and turn.len > 0) translator.schema_turns.put(codex.env.gpa, .of(turn), {}) catch
        outOfMemory("recording a turn's output schema");
    translator.start_schema = false;
    // A started turn stays pending until the runtime knows its ID.
    if (turn.len == 0) translator.start_pending = false;
}

pub const ChildTurn = struct { thread: []const u8, turn: []const u8 };

pub fn childTurnsLocked(codex: *CodexSession, a: Allocator) []const ChildTurn {
    var out: std.ArrayList(ChildTurn) = .empty;
    collectChildTurns(codex, a, &out) catch outOfMemory("listing the subagent turns to interrupt");
    return out.items;
}

fn collectChildTurns(codex: *CodexSession, a: Allocator, out: *std.ArrayList(ChildTurn)) Allocator.Error!void {
    for (codex.translator.child_turns.keys(), codex.translator.child_turns.values()) |*thread, *turn| {
        try out.append(a, .{ .thread = try a.dupe(u8, thread.slice()), .turn = try a.dupe(u8, turn.slice()) });
    }
}

// ---------------------------------------------------------------- notifications

/// The app-server notifications mapped to events. Others become `native`
/// events.
const Notification = enum {
    @"serverRequest/resolved",
    @"turn/started",
    @"turn/completed",
    @"item/started",
    @"item/completed",
    @"item/agentMessage/delta",
    @"item/plan/delta",
    @"item/reasoning/summaryTextDelta",
    @"item/reasoning/summaryPartAdded",
    @"item/reasoning/textDelta",
    @"item/commandExecution/outputDelta",
    @"item/fileChange/outputDelta",
    @"item/mcpToolCall/progress",
    @"item/commandExecution/terminalInteraction",
    @"turn/plan/updated",
    @"turn/diff/updated",
    @"thread/tokenUsage/updated",
    @"thread/status/changed",
    @"error",
    @"thread/name/updated",
    @"thread/settings/updated",
    @"model/rerouted",
    warning,
    configWarning,
    deprecationNotice,
    guardianWarning,
    @"mcpServer/startupStatus/updated",
    @"hook/started",
    @"hook/completed",
    @"thread/goal/updated",
    @"thread/goal/cleared",
    @"account/rateLimits/updated",
    @"thread/closed",
    @"item/autoApprovalReview/completed",
};

pub fn notify(codex: *CodexSession, a: Allocator, method: []const u8, params: JsonView, line: []const u8) void {
    notifyInner(codex, a, method, params, line) catch |e| log.debug("codex: handling {s} failed: {t}", .{ method, e });
}

fn childParent(codex: *CodexSession, thread: []const u8) ?Id {
    if (thread.len == 0) return null;
    lock(codex);
    defer unlock(codex);
    if (codex.thread.eql(thread)) return null;
    return codex.translator.children.get(.of(thread));
}

fn notifyInner(codex: *CodexSession, a: Allocator, method: []const u8, params: JsonView, line: []const u8) !void {
    const raw = RawJson.of(line);
    const turn = params.str("turnId");
    const notification = std.meta.stringToEnum(Notification, method);
    if (notification) |known| if (known == .@"serverRequest/resolved") {
        codex.rt().withdrawRequest(decode.requestKey(a, params.get("requestId")));
        return;
    };
    if (childParent(codex, params.str("threadId"))) |parent| {
        return childNotify(codex, a, method, notification, params, try a.dupe(u8, parent.slice()), raw);
    }
    const known = notification orelse {
        emit(codex, turn, raw, .{ .native = .{ .name = method, .data = try params.raw(a) } });
        return;
    };
    const item_id = params.str("itemId");
    switch (known) {
        .@"serverRequest/resolved" => unreachable, // handled above
        .@"turn/started" => turnStarted(codex, params.get("turn").str("id"), raw),
        .@"turn/completed" => try turnCompleted(codex, a, params, raw),
        .@"item/started", .@"item/completed" => try onItem(codex, a, known == .@"item/completed", params, raw),
        .@"item/agentMessage/delta" => emit(codex, turn, raw, .{ .text_delta = .{ .item_id = item_id, .delta = params.str("delta") } }),
        .@"item/plan/delta" => emit(codex, turn, raw, .{ .plan_delta = .{ .item_id = item_id, .delta = params.str("delta") } }),
        .@"item/reasoning/summaryTextDelta" => emit(codex, turn, raw, .{ .reasoning_delta = .{ .item_id = item_id, .delta = params.str("delta"), .summary = true } }),
        .@"item/reasoning/summaryPartAdded" => emit(codex, turn, raw, .{ .reasoning_delta = .{ .item_id = item_id, .delta = "\n\n", .summary = true } }),
        .@"item/reasoning/textDelta" => emit(codex, turn, raw, .{ .reasoning_delta = .{ .item_id = item_id, .delta = params.str("delta") } }),
        .@"item/commandExecution/outputDelta", .@"item/fileChange/outputDelta" => emit(codex, turn, raw, .{ .tool_output_delta = .{ .item_id = item_id, .delta = params.str("delta") } }),
        .@"item/mcpToolCall/progress" => emit(codex, turn, raw, .{ .tool_output_delta = .{ .item_id = item_id, .delta = try std.fmt.allocPrint(a, "{s}\n", .{params.str("message")}) } }),
        .@"item/commandExecution/terminalInteraction" => {
            const data = try RawJson.encode(a, .{ .item_id = item_id, .process_id = params.str("processId"), .stdin = params.str("stdin") });
            emit(codex, turn, raw, .{ .native = .{ .name = "codex/terminal_interaction", .data = data } });
        },
        .@"turn/plan/updated" => try planUpdated(codex, a, turn, params, raw),
        .@"turn/diff/updated" => {
            emit(codex, turn, raw, .{ .native = .{ .name = "codex/diff_updated", .data = try RawJson.encode(a, .{ .diff = params.str("diff") }) } });
        },
        .@"thread/tokenUsage/updated" => tokenUsage(codex, turn, params, raw),
        .@"thread/status/changed" => statusChanged(codex, turn, params.get("status"), raw),
        .@"error" => {
            const err = params.get("error");
            if (params.flag("willRetry")) {
                emit(codex, turn, raw, retry(codex, a, turn, err));
            } else {
                emit(codex, turn, raw, .{ .notice = .{ .level = .@"error", .code = decode.errorCode(a, err.get("codexErrorInfo")), .message = decode.errorMessage(a, err) } });
            }
        },
        .@"thread/name/updated" => codex.updateInfo(.{ .title = params.str("threadName") }),
        .@"thread/settings/updated" => settingsUpdated(codex, params.get("threadSettings")),
        .@"model/rerouted" => try modelRerouted(codex, a, turn, params, raw),
        .warning, .configWarning, .deprecationNotice, .guardianWarning => emit(codex, turn, raw, .{ .notice = .{
            .level = .warning,
            .code = method,
            .message = providerkit.firstOf(&.{ params.str("message"), params.str("summary"), params.str("details") }),
        } }),
        .@"mcpServer/startupStatus/updated" => codex.updateInfo(.{ .mcp_server = .{ .name = params.str("name"), .status = params.str("status"), .@"error" = params.str("error") } }),
        .@"hook/started", .@"hook/completed" => try hookRun(codex, a, turn, params.get("run"), known == .@"hook/completed", raw),
        .@"thread/goal/updated" => emit(codex, turn, raw, .{ .goal_updated = .{ .goal = decode.goal(params.get("goal")) } }),
        .@"thread/goal/cleared" => emit(codex, turn, raw, .{ .goal_updated = .{} }),
        .@"account/rateLimits/updated" => try rateLimitsUpdated(codex, a, turn, params.get("rateLimits"), raw),
        .@"item/autoApprovalReview/completed" => {
            // The payload is unstable, so it stays a native event.
            emit(codex, turn, raw, .{ .native = .{ .name = method, .data = try params.raw(a) } });
            autoReviewDenied(codex, params);
        },
        .@"thread/closed" => {
            emit(codex, turn, raw, .{ .notice = .{ .level = .warning, .code = types.notice_code.thread_closed, .message = "the app server closed the thread" } });
            const id = codex.threadId();
            codex.client.unregister(id.slice());
            codex.rt().finish(.{ .kind = .closed, .message = try std.fmt.allocPrint(a, "codex: thread {s} was closed by the app server", .{id.slice()}) });
        },
    }
}

fn planUpdated(codex: *CodexSession, a: Allocator, turn: []const u8, params: JsonView, raw: RawJson) !void {
    var steps: std.ArrayList(types.PlanStep) = .empty;
    for (params.get("plan").items()) |step_value| {
        const step = JsonView.of(step_value);
        const status = step.str("status");
        try steps.append(a, .{ .text = step.str("step"), .status = if (eql(status, "inProgress")) .in_progress else if (eql(status, "completed")) .completed else .pending });
    }
    emit(codex, turn, raw, .{ .plan_updated = .{ .steps = steps.items, .explanation = params.str("explanation") } });
}

fn statusChanged(codex: *CodexSession, turn: []const u8, status: JsonView, raw: RawJson) void {
    const status_type = status.str("type");
    if (eql(status_type, "idle")) {
        emit(codex, turn, raw, .{ .status_changed = .{ .status = .idle } });
    } else if (eql(status_type, "active")) {
        var session_status: types.SessionStatus = .running;
        for (status.get("activeFlags").items()) |flag| {
            if (flag == .string and std.mem.startsWith(u8, flag.string, "waitingOn")) session_status = .waiting;
        }
        emit(codex, turn, raw, .{ .status_changed = .{ .status = session_status } });
    } else if (eql(status_type, "systemError")) {
        emit(codex, turn, raw, .{ .notice = .{ .level = .@"error", .code = types.notice_code.system_error, .message = "thread entered a system error state" } });
    }
}

fn settingsUpdated(codex: *CodexSession, settings: JsonView) void {
    lock(codex);
    defer unlock(codex);
    const model: ?[]const u8 = if (settings.has("model")) settings.str("model") else null;
    if (model) |name| codex.model = .of(name);
    codex.updateInfo(.{ .model = model, .effort = if (settings.has("effort")) settings.str("effort") else null });
}

fn modelRerouted(codex: *CodexSession, a: Allocator, turn: []const u8, params: JsonView, raw: RawJson) !void {
    const reason = params.get("reason");
    const why = if (reason.v != null and reason.v.? == .string) reason.string() else if (reason.v) |value| try agent.json.encodeValue(a, value) else "";
    emit(codex, turn, raw, .{ .notice = .{
        .level = .warning,
        .code = "model_rerouted",
        .message = try std.fmt.allocPrint(a, "model rerouted from {s} to {s} ({s})", .{ params.str("fromModel"), params.str("toModel"), why }),
    } });
    codex.updateInfo(.{ .model = params.str("toModel") });
}

fn hookRun(codex: *CodexSession, a: Allocator, turn: []const u8, run: JsonView, done: bool, raw: RawJson) !void {
    emit(codex, turn, raw, .{ .hook_run = .{
        .id = run.str("id"),
        .event = run.str("eventName"),
        .name = run.str("sourcePath"),
        .done = done,
        .status = run.str("status"),
        .outcome = decode.hookOutcome(run.str("status")),
        .entries = try decode.hookEntries(a, run),
    } });
}

fn rateLimitsUpdated(codex: *CodexSession, a: Allocator, turn: []const u8, update: JsonView, raw: RawJson) !void {
    const snapshot = try mergeRateLimits(codex, a, update);
    const id = decode.limitId(snapshot);
    const limits = try decode.rateLimits(a, snapshot, id);
    if (eql(id, decode.main_limit_id)) {
        emit(codex, turn, raw, .{ .rate_limit_updated = .{ .limits = limits } });
    } else {
        // An allowance other than the main one, such as a model-specific
        // allowance.
        const Other = struct { limit_id: []const u8, limit_name: []const u8 = "", limits: []const types.RateLimit };
        const data = try agent.json.stringify(a, Other{ .limit_id = id, .limit_name = snapshot.str("limitName"), .limits = limits });
        emit(codex, turn, raw, .{ .native = .{ .name = "codex/other_rate_limit_updated", .data = .of(data) } });
    }
}

/// A retry event, reading "N/M" attempt progress from the message and
/// counting on from the turn's previous retry otherwise.
fn retry(codex: *CodexSession, a: Allocator, turn: []const u8, err: JsonView) types.Event.Payload {
    const message = err.str("message");
    lock(codex);
    defer unlock(codex);
    const previous = codex.translator.retries.get(.of(turn)) orelse RetryState{};
    var attempt = previous.attempt + 1;
    var max = previous.max;
    if (retryProgress(message)) |progress| {
        attempt = progress[0];
        max = progress[1];
    }
    // Lost, the next retry only counts from an earlier attempt.
    codex.translator.retries.put(codex.env.gpa, .of(turn), .{ .attempt = attempt, .max = max }) catch {};
    return .{ .retry = .{
        .attempt = attempt,
        .max_attempts = max,
        .message = decode.errorMessage(a, err),
        .code = decode.errorCode(a, err.get("codexErrorInfo")),
        .http_status = decode.httpStatus(err.get("codexErrorInfo")),
    } };
}

/// The first positive "N/M" in `message` (`\b(\d+)\s*/\s*(\d+)\b`).
fn retryProgress(message: []const u8) ?[2]u32 {
    var i: usize = 0;
    while (i < message.len) : (i += 1) {
        if (!std.ascii.isDigit(message[i]) or (i > 0 and isWordCharacter(message[i - 1]))) continue;
        var j = i;
        while (j < message.len and std.ascii.isDigit(message[j])) j += 1;
        const first = message[i..j];
        var k = j;
        while (k < message.len and std.ascii.isWhitespace(message[k])) k += 1;
        if (k >= message.len or message[k] != '/') continue;
        k += 1;
        while (k < message.len and std.ascii.isWhitespace(message[k])) k += 1;
        const start = k;
        while (k < message.len and std.ascii.isDigit(message[k])) k += 1;
        if (k == start or (k < message.len and isWordCharacter(message[k]))) continue;
        const attempt = std.fmt.parseInt(u32, first, 10) catch continue;
        const max = std.fmt.parseInt(u32, message[start..k], 10) catch continue;
        if (attempt > 0 and max > 0) return .{ attempt, max };
        return null;
    }
    return null;
}

fn isWordCharacter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A failed turn's error. Usage and rate limits are retryable and carry
/// the time the exhausted windows reset. Spend limits are not: a person
/// has to raise them, and they report no reset time.
fn turnError(codex: *CodexSession, a: Allocator, err: JsonView) types.ErrorInfo {
    var out: types.ErrorInfo = .{ .kind = .turn_failed, .code = types.error_code.failed, .message = "turn failed" };
    if (err.isNull()) return out;
    out.message = decode.errorMessage(a, err);
    out.http_status = decode.httpStatus(err.get("codexErrorInfo"));
    const code = decode.errorCode(a, err.get("codexErrorInfo"));
    if (code.len > 0) out.code = code;
    if (eql(out.code, "usageLimitExceeded") or eql(out.code, "rateLimitExceeded")) {
        out.retryable = true;
        lock(codex);
        defer unlock(codex);
        const snapshot = rateLimitSnapshotLocked(codex, a, decode.main_limit_id);
        const limits = decode.rateLimits(a, snapshot, decode.main_limit_id) catch &.{};
        out.resets_at_ms = decode.resetsAtMs(limits);
    } else if (eql(out.code, "serverOverloaded")) {
        out.retryable = true;
    }
    return out;
}

fn turnStarted(codex: *CodexSession, id: []const u8, raw: RawJson) void {
    const gpa = codex.env.gpa;
    const translator = &codex.translator;
    lock(codex);
    translator.turn_usage = .{};
    // A turn starting while a turn/start is in flight is that start's turn
    // (see Runtime.runStarted), so it takes the start's schema.
    if (translator.start_schema and id.len > 0) {
        translator.schema_turns.put(gpa, .of(id), {}) catch outOfMemory("recording a turn's output schema");
        translator.start_schema = false;
    }
    // Neither a start in flight nor one Codex accepted: Codex started the
    // turn itself, such as for a compaction.
    const own = id.len > 0 and !translator.start_pending and !codex.rt().knowsTurn(id);
    const origin: []const u8 = if (!own) "" else if (codex.compacting) "compaction" else "codex";
    if (!own and id.len > 0) translator.prompt_pending.put(gpa, .of(id), {}) catch outOfMemory("tracking a turn's prompt");
    // This turn is the start's, and runStarted below gives the runtime its
    // ID. Clearing the start here, not only when the caller's task handles
    // the turn/start reply, keeps a turn Codex starts right after it from
    // being taken for the start's.
    if (translator.start_pending and id.len > 0) translator.start_pending = false;
    if (id.len > 0 and !containsId(translator.turn_order.items, id)) {
        if (translator.turn_order.append(gpa, .of(id))) {
            if (translator.turn_order.items.len > max_turn_order) {
                const old = translator.turn_order.orderedRemove(0);
                if (translator.turn_item_ids.fetchOrderedRemove(old)) |kv| {
                    var list = kv.value;
                    list.deinit(gpa);
                }
            }
        } else |_| outOfMemory("remembering a turn for rewind");
    }
    unlock(codex);
    // While a start is in flight, the start registers its turn.
    _, const starting = codex.rt().runStarted(id);
    if (!starting and id.len > 0) codex.rt().trackTurn(id);
    emit(codex, id, raw, .{ .turn_started = .{ .native_turn_id = id, .origin = origin } });
}

fn turnCompleted(codex: *CodexSession, a: Allocator, params: JsonView, raw: RawJson) !void {
    const gpa = codex.env.gpa;
    const translator = &codex.translator;
    // A compaction that failed ends with its turn rather than its item.
    lock(codex);
    if (codex.compacting) endCompactionLocked(codex);
    unlock(codex);
    const turn = params.get("turn");
    const id = turn.str("id");
    var status = turn.str("status");
    const stopping, const pending = codex.rt().interrupting();
    if (id.len > 0 and stopping.eql(id) and !pending and eql(status, "completed")) {
        // Codex can finish a turn normally while the interrupt is in
        // flight; the caller asked for it to stop.
        status = "interrupted";
    }
    var result: types.TurnResult = .{ .turn_id = id, .status = .completed, .raw = raw, .stop_reason = turn.str("status"), .duration_ms = turn.int("durationMs") };
    lock(codex);
    const prompt_pending = translator.prompt_pending.orderedRemove(.of(id));
    unlock(codex);
    if (eql(status, "interrupted")) {
        result.status = .interrupted;
        result.@"error" = .{ .kind = .interrupted, .code = types.error_code.interrupted, .message = "turn interrupted" };
        // Codex can accept turn/start and be interrupted before it records
        // the user message: the prompt never reached the model.
        if (prompt_pending and eql(turn.str("status"), "interrupted") and !hasUserMessage(turn)) {
            result.@"error".?.code = types.error_code.prompt_dropped;
            result.@"error".?.message = "turn interrupted before Codex recorded the prompt";
        }
    } else if (eql(status, "failed")) {
        result.status = .failed;
        result.@"error" = turnError(codex, a, turn.get("error"));
    }
    if (result.status != .completed) endRunningItems(codex, a, id, result.status);
    // An interrupt dismisses the questions the agent asked.
    if (result.status == .interrupted) withdrawAsync(codex, a, "", true);

    lock(codex);
    if (result.status != .completed) appendBounded(gpa, &translator.stopped, id, max_stopped_turns) catch
        outOfMemory("remembering a stopped turn");
    _ = translator.retries.orderedRemove(.of(id));
    if (translator.final_text.fetchOrderedRemove(.of(id))) |kv| {
        result.text = a.dupe(u8, kv.value) catch "";
        gpa.free(kv.value);
    }
    if (translator.schema_turns.orderedRemove(.of(id)) and result.text.len > 0) {
        if (std.json.parseFromSliceLeaky(Value, a, result.text, .{})) |_| {
            result.structured_output = .of(result.text);
        } else |_| {}
    }
    result.usage = turnUsageLocked(codex);
    translator.turn_usage = .{};
    unlock(codex);
    // Steered input Codex never recorded did not run; the rest ends with
    // the turn it joined.
    dropSteers(codex, a, id);
    // A turn unknown while a turn/start is in flight may be that start's:
    // the runtime holds its result until the start is accepted.
    codex.rt().finishTurn(id, result);
}

fn hasUserMessage(turn: JsonView) bool {
    for (turn.get("items").items()) |item| if (eql(JsonView.of(item).str("type"), "userMessage")) return true;
    return false;
}

// ---------------------------------------------------------------- steers

/// Starts tracking steered input `turn_id` sent into native turn `joined`.
/// Returns false when it cannot be tracked.
pub fn steerSent(codex: *CodexSession, turn_id: []const u8, joined: []const u8) bool {
    lock(codex);
    defer unlock(codex);
    codex.translator.steers.put(codex.env.gpa, .of(turn_id), .{ .joined = .of(joined) }) catch {
        outOfMemory("tracking steered input");
        return false;
    };
    return true;
}

/// Records that the runtime registered steered input `turn_id` as joining
/// native turn `joined`, and reports it consumed when Codex already
/// recorded it.
pub fn steerJoined(codex: *CodexSession, turn_id: []const u8, joined: []const u8) void {
    lock(codex);
    const steer = codex.translator.steers.getPtr(.of(turn_id)) orelse return unlock(codex);
    steer.joined = .of(joined);
    steer.registered = true;
    const consumed = steer.consumed;
    if (consumed) _ = codex.translator.steers.orderedRemove(.of(turn_id));
    unlock(codex);
    if (consumed) codex.rt().steerConsumed(turn_id);
}

/// Stops tracking steered input `turn_id`.
pub fn steerEnded(codex: *CodexSession, turn_id: []const u8) void {
    lock(codex);
    defer unlock(codex);
    _ = codex.translator.steers.orderedRemove(.of(turn_id));
}

/// Handles a user message Codex recorded with client ID `client_id`: the
/// steered input with that turn ID was consumed.
fn userMessageRecorded(codex: *CodexSession, client_id: []const u8) void {
    if (client_id.len == 0) return;
    lock(codex);
    const steer = codex.translator.steers.getPtr(.of(client_id)) orelse return unlock(codex);
    steer.consumed = true;
    const registered = steer.registered;
    if (registered) _ = codex.translator.steers.orderedRemove(.of(client_id));
    unlock(codex);
    if (registered) codex.rt().steerConsumed(client_id);
}

/// Ends the steered input that joined native turn `turn` and that Codex
/// never recorded, and forgets the rest of it.
fn dropSteers(codex: *CodexSession, a: Allocator, turn: []const u8) void {
    var dropped: std.ArrayList([]const u8) = .empty;
    lock(codex);
    const steers = &codex.translator.steers;
    var i: usize = 0;
    while (i < steers.count()) {
        const steer = steers.values()[i];
        if (!steer.joined.eql(turn)) {
            i += 1;
            continue;
        }
        if (steer.registered and !steer.consumed) {
            dropped.append(a, a.dupe(u8, steers.keys()[i].slice()) catch "") catch outOfMemory("dropping steered input");
        }
        steers.orderedRemoveAt(i);
    }
    unlock(codex);
    for (dropped.items) |id| if (id.len > 0) codex.rt().steerDropped(id);
}

// ---------------------------------------------------------------- terminals

/// Records a main-thread command's background terminal for its turn while
/// the command runs, and forgets it once it completed.
fn noteProcessLocked(codex: *CodexSession, turn: []const u8, thread_item: JsonView, completed: bool) void {
    const process = thread_item.str("processId");
    if (turn.len == 0 or process.len == 0 or !eql(thread_item.str("type"), "commandExecution")) return;
    const gpa = codex.env.gpa;
    const turns = &codex.translator.turn_processes;
    if (completed) {
        // A failed command can still run: Codex reports the live command of
        // an interrupted turn as failed.
        if (!eql(thread_item.str("status"), "completed")) return;
        const list = turns.getPtr(.of(turn)) orelse return;
        for (list.items, 0..) |*id, i| if (id.eql(process)) {
            _ = list.orderedRemove(i);
            break;
        };
        return;
    }
    const gop = turns.getOrPut(gpa, .of(turn)) catch return outOfMemory("remembering a background terminal");
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (gop.value_ptr.items.len < max_turn_processes and !containsId(gop.value_ptr.items, process))
        gop.value_ptr.append(gpa, .of(process)) catch outOfMemory("remembering a background terminal");
    if (turns.count() > max_process_turns) {
        var list = turns.values()[0];
        list.deinit(gpa);
        turns.orderedRemoveAt(0);
    }
}

/// Takes the background terminals of turn `turn` that did not finish,
/// allocated from `a`.
pub fn takeTurnProcesses(codex: *CodexSession, a: Allocator, turn: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    lock(codex);
    defer unlock(codex);
    var list = (codex.translator.turn_processes.fetchOrderedRemove(.of(turn)) orelse return &.{}).value;
    defer list.deinit(codex.env.gpa);
    for (list.items) |*id| out.append(a, a.dupe(u8, id.slice()) catch continue) catch outOfMemory("listing background terminals");
    return out.items;
}

// ---------------------------------------------------------------- auto review

/// Remembers the rationale of an auto-review that denied an item, which
/// marks the item declined when it completes.
fn autoReviewDenied(codex: *CodexSession, params: JsonView) void {
    const review = params.get("review");
    const target = params.str("targetItemId");
    if (target.len == 0 or !eql(review.str("status"), "denied")) return;
    const gpa = codex.env.gpa;
    const rationale = gpa.dupe(u8, review.str("rationale")) catch return outOfMemory("remembering an auto-review denial");
    lock(codex);
    defer unlock(codex);
    const denials = &codex.translator.denials;
    if (denials.fetchOrderedRemove(.of(target))) |old| gpa.free(old.value);
    denials.put(gpa, .of(target), rationale) catch {
        gpa.free(rationale);
        return outOfMemory("remembering an auto-review denial");
    };
    if (denials.count() > max_denials) {
        gpa.free(denials.values()[0]);
        denials.orderedRemoveAt(0);
    }
}

/// Marks a completed item that an auto-review denied as declined, with the
/// rationale as its output when it has none.
fn applyDenialLocked(codex: *CodexSession, a: Allocator, item: *types.Item) void {
    const kv = codex.translator.denials.fetchOrderedRemove(.of(item.id)) orelse return;
    defer codex.env.gpa.free(kv.value);
    item.status = .declined;
    if (item.tool) |*call| if (call.output.len == 0) {
        call.output = a.dupe(u8, kv.value) catch "";
    };
}

pub fn endCompactionLocked(codex: *CodexSession) void {
    codex.compacting = false;
    codex.compact_condition.broadcast(codex.env.io);
}

/// Completes the tool items of a stopped turn that Codex left running, so
/// they do not stay in progress forever.
fn endRunningItems(codex: *CodexSession, a: Allocator, turn: []const u8, status: types.TurnStatus) void {
    const item_status: types.ItemStatus = if (status == .failed) .failed else .cancelled;
    var ended: std.ArrayList(types.Item) = .empty;
    lock(codex);
    var i: usize = 0;
    while (i < codex.translator.items.count()) {
        const stored = codex.translator.items.values()[i];
        if (!eql(stored.value.turn_id, turn)) {
            i += 1;
            continue;
        }
        codex.translator.items.orderedRemoveAt(i);
        defer stored.destroy(codex.env.gpa);
        var item = agent.providerkit.clone(types.Item, a, stored.value) catch {
            outOfMemory("ending a stopped turn's item");
            continue;
        };
        if (item.tool) |*call| call.is_error = status == .failed;
        item.status = item_status;
        ended.append(a, item) catch outOfMemory("ending a stopped turn's item");
    }
    unlock(codex);
    for (ended.items) |item| emit(codex, turn, null, .{ .item_completed = .{ .item = item } });
}

/// Adds the growth of the thread total to the running turn. A total that
/// went down, as after a revert or compaction, counts the latest request's
/// usage instead; updates for other turns only move the baseline.
fn tokenUsage(codex: *CodexSession, turn: []const u8, params: JsonView, raw: RawJson) void {
    const token_usage = params.get("tokenUsage");
    if (token_usage.object() == null) return;
    const total = decode.TokenUsage.parse(token_usage.get("total"));
    const last = decode.TokenUsage.parse(token_usage.get("last"));
    const translator = &codex.translator;
    lock(codex);
    const limit = token_usage.int("modelContextWindow");
    codex.rt().setContextWindow(limit);
    translator.context_tokens = last.input + last.output;
    const running, _ = codex.rt().runningTurn();
    const counted = turn.len == 0 or running.eql(turn);
    if (counted) {
        var delta = last;
        if (translator.have_total and !total.below(translator.usage_total)) delta = total.minus(translator.usage_total);
        translator.turn_usage = translator.turn_usage.plus(delta);
    }
    translator.usage_total = total;
    translator.have_total = true;
    const usage = turnUsageLocked(codex);
    unlock(codex);
    if (counted) emit(codex, turn, raw, .{ .usage_updated = .{ .usage = usage } });
}

fn turnUsageLocked(codex: *CodexSession) types.Usage {
    var usage = codex.translator.turn_usage.usage();
    usage.context_tokens = codex.translator.context_tokens;
    return usage;
}

/// Handles item/started and item/completed of the main thread.
fn onItem(codex: *CodexSession, a: Allocator, completed: bool, params: JsonView, raw: RawJson) !void {
    const gpa = codex.env.gpa;
    const translator = &codex.translator;
    const converted = try decode.threadItem(a, params.get("item"));
    var item = converted.item;
    const extra = converted.extra;
    const turn = params.str("turnId");
    item.turn_id = turn;
    if (!completed) item.status = .in_progress;
    decode.applyTimes(&item, params.int("startedAtMs"), params.int("completedAtMs"));
    var trigger: []const u8 = "auto";
    var restore: ?[]u8 = null;
    lock(codex);
    noteItemLocked(codex, turn, item.id);
    noteProcessLocked(codex, turn, params.get("item"), completed);
    if (item.kind == .user_message) _ = translator.prompt_pending.orderedRemove(.of(turn));
    if (completed) {
        applyDenialLocked(codex, a, &item);
        if (item.kind == .assistant_message) {
            const have = if (translator.final_text.get(.of(turn))) |text| text.len > 0 else false;
            if (eql(extra.phase, "final_answer") or extra.phase.len == 0 or !have) {
                if (gpa.dupe(u8, item.text)) |copy| {
                    if (translator.final_text.fetchOrderedRemove(.of(turn))) |old| gpa.free(old.value);
                    translator.final_text.put(gpa, .of(turn), copy) catch {
                        gpa.free(copy);
                        outOfMemory("recording a turn's final text");
                    };
                } else |_| outOfMemory("recording a turn's final text");
            }
        }
        if (translator.items.fetchOrderedRemove(.of(item.id))) |kv| kv.value.destroy(gpa);
    } else if (StoredItem.create(gpa, item)) |stored| {
        if (translator.items.getPtr(.of(item.id))) |slot| {
            slot.*.destroy(gpa);
            slot.* = stored;
        } else translator.items.put(gpa, .of(item.id), stored) catch {
            stored.destroy(gpa);
            outOfMemory("tracking a running item");
        };
    } else |_| outOfMemory("tracking a running item");
    if (item.kind == .compaction) {
        if (codex.compacting) trigger = "manual";
        if (completed) {
            endCompactionLocked(codex);
            // Codex keeps the additional context in the compacted history
            // from 0.171 on.
            const restores = !codex.opts.disable_context_restore and !codex.client.atLeast("0.171.0");
            if (restores) if (codex.context) |context| {
                restore = gpa.dupe(u8, context) catch blk: {
                    outOfMemory("restoring additional context after compaction");
                    break :blk null;
                };
            };
        }
    }
    unlock(codex);
    if (item.kind == .user_message) userMessageRecorded(codex, item.input_turn_id);
    for (extra.children) |child| addChild(codex, child, item.id);
    if (completed) subagentItem(codex, a, params.get("item"), "", raw);
    if (item.kind == .compaction) emit(codex, turn, raw, .{ .compaction = .{ .done = completed, .trigger = trigger } });
    // The reader task must stay free to read the reply.
    if (restore) |entries| codex.rt().spawn(restoreContext, .{ codex, entries }) catch {
        gpa.free(entries);
        log.err("codex: cannot start a task to restore additional context after compaction", .{});
    };
    if (completed) {
        emit(codex, turn, raw, .{ .item_completed = .{ .item = item } });
        if (extra.moderation) |moderation| emit(codex, turn, raw, .{ .notice = .{
            .level = .warning,
            .code = types.notice_code.moderated,
            .message = "Codex moderated the model's answer",
            .data = moderation,
        } });
        if (extra.is_async and extra.questions.len > 0) try asyncQuestions(codex, a, item, extra.questions, raw);
    } else {
        emit(codex, turn, raw, .{ .item_started = .{ .item = item } });
    }
}

/// Injects the last additional context again after compaction dropped it:
/// application entries as developer messages, untrusted entries as user
/// messages in <external_key> tags. Frees `entries`.
fn restoreContext(codex: *CodexSession, entries: []u8) void {
    defer codex.env.gpa.free(entries);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    injectContext(codex, arena.allocator(), entries) catch |e|
        log.warn("codex: restoring additional context after compaction failed: {t}", .{e});
}

fn injectContext(codex: *CodexSession, a: Allocator, entries: []const u8) Error!void {
    const context = agent.json.parseValue(a, entries) orelse return;
    if (context != .object) return;
    var items: std.json.Array = .init(a);
    for (try providerkit.sortedKeys(a, context.object.keys())) |key| {
        const entry = JsonView.of(context.object.get(key).?);
        if (entry.object() == null) continue;
        const untrusted = eql(entry.str("kind"), "untrusted");
        const text = if (untrusted)
            try std.fmt.allocPrint(a, "<external_{s}>{s}</external_{s}>", .{ key, entry.str("value"), key })
        else
            try std.fmt.allocPrint(a, "<{s}>{s}</{s}>", .{ key, entry.str("value"), key });
        try items.append(try agent.json.toValue(a, .{
            .type = "message",
            .role = if (untrusted) "user" else "developer",
            .content = .{.{ .type = "input_text", .text = text }},
        }));
    }
    if (items.items.len == 0) return;
    var params = try codex.threadIdParams(a);
    try params.put("items", .{ .array = items });
    _ = try codex.threadCall(a, "thread/inject_items", params.value(), 10_000, null);
}

/// Raises the questions of an asynchronous agent message. The answer is
/// sent as the next user message.
fn asyncQuestions(codex: *CodexSession, a: Allocator, item: types.Item, native_questions: []const decode.AsyncQuestion, raw: RawJson) !void {
    var questions: std.ArrayList(types.Question) = .empty;
    var titles: std.ArrayList([]const u8) = .empty;
    for (native_questions, 0..) |question, i| {
        var choices: std.ArrayList(types.QuestionOption) = .empty;
        for (question.options) |label| try choices.append(a, .{ .label = label });
        try questions.append(a, .{ .id = try std.fmt.allocPrint(a, "{d}", .{i}), .header = "Question", .text = question.title, .options = choices.items, .allow_other = true });
        try titles.append(a, question.title);
    }
    const request_id = try std.fmt.allocPrint(a, "async:{s}", .{item.id});
    lock(codex);
    const tracked = codex.translator.async_turns.put(codex.env.gpa, .of(request_id), .of(item.turn_id));
    unlock(codex);
    try tracked;
    const native = try requests.nativeRequest(a, "null", "async", try agent.json.toValue(a, .{ .questions = titles.items }));
    codex.rt().request(.{ .user_input_request = .{ .id = request_id, .questions = questions.items, .non_blocking = true } }, raw, native);
}

/// Withdraws the pending async questions of `turn`, or all with `all`.
fn withdrawAsync(codex: *CodexSession, a: Allocator, turn: []const u8, all: bool) void {
    var ids: std.ArrayList([]const u8) = .empty;
    lock(codex);
    var i: usize = 0;
    while (i < codex.translator.async_turns.count()) {
        const question_turn = codex.translator.async_turns.values()[i];
        if (all or question_turn.eql(turn)) {
            const id = a.dupe(u8, codex.translator.async_turns.keys()[i].slice()) catch "";
            ids.append(a, id) catch outOfMemory("withdrawing an async question");
            codex.translator.async_turns.orderedRemoveAt(i);
        } else i += 1;
    }
    unlock(codex);
    for (ids.items) |id| codex.rt().withdrawRequest(id);
}

/// Records that item `id` was reported for `turn`, a remembered turn.
fn noteItemLocked(codex: *CodexSession, turn: []const u8, id: []const u8) void {
    const translator = &codex.translator;
    if (turn.len == 0 or id.len == 0 or !containsId(translator.turn_order.items, turn)) return;
    const gop = translator.turn_item_ids.getOrPut(codex.env.gpa, .of(turn)) catch return outOfMemory("remembering an item for rewind");
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (!containsId(gop.value_ptr.items, id)) gop.value_ptr.append(codex.env.gpa, .of(id)) catch outOfMemory("remembering an item for rewind");
}

/// Forgets `turn` and later turns after a rewind, withdraws their pending
/// async questions, and reports their items removed. An unknown turn came
/// before every turn this session saw, so all of them go. Returns the
/// removed item IDs, allocated from `out`.
pub fn rewound(codex: *CodexSession, out: Allocator, turn: []const u8) Allocator.Error![]const []const u8 {
    const gpa = codex.env.gpa;
    const translator = &codex.translator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var removed: std.ArrayList([]const u8) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    lock(codex);
    var index: usize = 0;
    for (translator.turn_order.items, 0..) |*remembered, i| if (remembered.eql(turn)) {
        index = i;
        break;
    };
    const known = containsId(translator.turn_order.items, turn);
    for (translator.turn_order.items[index..]) |*remembered| {
        removed.append(a, a.dupe(u8, remembered.slice()) catch "") catch outOfMemory("reporting rewound turns");
        if (translator.turn_item_ids.fetchOrderedRemove(remembered.*)) |kv| {
            var list = kv.value;
            for (list.items) |*item_id| ids.append(out, out.dupe(u8, item_id.slice()) catch "") catch outOfMemory("reporting rewound items");
            list.deinit(gpa);
        }
    }
    translator.turn_order.shrinkRetainingCapacity(index);
    var withdraw: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < translator.async_turns.count()) {
        const question_turn = translator.async_turns.values()[i];
        const hit = !known or for (removed.items) |removed_turn| {
            if (question_turn.eql(removed_turn)) break true;
        } else false;
        if (hit) {
            withdraw.append(a, a.dupe(u8, translator.async_turns.keys()[i].slice()) catch "") catch outOfMemory("withdrawing an async question");
            translator.async_turns.orderedRemoveAt(i);
        } else i += 1;
    }
    unlock(codex);
    for (withdraw.items) |id| codex.rt().withdrawRequest(id);
    const owned = try ids.toOwnedSlice(out);
    if (owned.len > 0) emit(codex, "", null, .{ .items_removed = .{ .ids = owned } });
    return owned;
}

// ---------------------------------------------------------------- subagents

/// Maps a subagent thread's notifications into the parent's stream: its
/// items nest under the spawning item and carry the child thread as
/// subagent ID, and its turns update the subagent's task.
fn childNotify(codex: *CodexSession, a: Allocator, method: []const u8, notification: ?Notification, params: JsonView, parent: []const u8, raw: RawJson) !void {
    const main_turn = try a.dupe(u8, codex.rt().currentTurn().slice());
    const child = params.str("threadId");
    const turn = params.get("turn");
    const item_id = params.str("itemId");
    const known = notification orelse return childNative(codex, a, main_turn, method, params, raw);
    switch (known) {
        .@"item/started", .@"item/completed" => try childItem(codex, a, params, known == .@"item/started", parent, main_turn, raw),
        .@"item/agentMessage/delta" => emit(codex, main_turn, raw, .{ .text_delta = .{ .item_id = item_id, .parent_id = parent, .subagent_id = child, .delta = params.str("delta") } }),
        .@"item/reasoning/summaryTextDelta", .@"item/reasoning/textDelta" => emit(codex, main_turn, raw, .{ .reasoning_delta = .{
            .item_id = item_id,
            .parent_id = parent,
            .subagent_id = child,
            .delta = params.str("delta"),
            .summary = known == .@"item/reasoning/summaryTextDelta",
        } }),
        .@"item/commandExecution/outputDelta", .@"item/fileChange/outputDelta" => emit(codex, main_turn, raw, .{ .tool_output_delta = .{ .item_id = item_id, .delta = params.str("delta") } }),
        .@"turn/started" => {
            updateTask(codex, a, child, main_turn, raw, .{ .turn_started = turn.str("id") });
            stopLateChildTurn(codex, child, turn.str("id"), turn.str("rootTurnId"));
        },
        .@"thread/settings/updated" => updateTask(codex, a, child, main_turn, raw, .{ .settings = params.get("threadSettings") }),
        .@"model/rerouted" => updateTask(codex, a, child, main_turn, raw, .{ .model = params.str("toModel") }),
        .@"turn/completed" => {
            const status = turn.str("status");
            if (eql(status, "failed")) endChildItems(codex, a, child, turn.str("id"), .failed, main_turn, raw);
            if (eql(status, "interrupted")) endChildItems(codex, a, child, turn.str("id"), .cancelled, main_turn, raw);
            updateTask(codex, a, child, main_turn, raw, .{ .turn_completed = turn });
        },
        .@"thread/tokenUsage/updated" => updateTask(codex, a, child, main_turn, raw, .{ .usage = decode.TokenUsage.parse(params.get("tokenUsage").get("total")) }),
        else => try childNative(codex, a, main_turn, method, params, raw),
    }
}

fn childNative(codex: *CodexSession, a: Allocator, main_turn: []const u8, method: []const u8, params: JsonView, raw: RawJson) !void {
    emit(codex, main_turn, raw, .{ .native = .{ .name = try std.fmt.allocPrint(a, "subagent/{s}", .{method}), .data = try params.raw(a) } });
}

fn childItem(codex: *CodexSession, a: Allocator, params: JsonView, started: bool, parent: []const u8, main_turn: []const u8, raw: RawJson) !void {
    const child = params.str("threadId");
    const converted = try decode.threadItem(a, params.get("item"));
    var item = converted.item;
    item.parent_id = parent;
    item.subagent_id = child;
    item.turn_id = params.str("turnId");
    if (started) item.status = .in_progress;
    decode.applyTimes(&item, params.int("startedAtMs"), params.int("completedAtMs"));
    trackChildItem(codex, child, item, started, main_turn);
    for (converted.extra.children) |grandchild| addChild(codex, grandchild, item.id);
    if (!started) {
        childItemDone(codex, a, child, item, converted.extra, raw);
        subagentItem(codex, a, params.get("item"), child, raw);
        emit(codex, main_turn, raw, .{ .item_completed = .{ .item = item } });
    } else {
        emit(codex, main_turn, raw, .{ .item_started = .{ .item = item } });
    }
}

/// Interrupts a subagent turn that started after its parent turn was
/// interrupted or failed, or while an interrupt of it is in flight.
fn stopLateChildTurn(codex: *CodexSession, child: []const u8, turn: []const u8, root: []const u8) void {
    var stopping, const pending = codex.rt().interrupting();
    if (pending) stopping = .{};
    lock(codex);
    const stop = (root.len > 0 and containsId(codex.translator.stopped.items, root)) or
        (!stopping.isEmpty() and (root.len == 0 or stopping.eql(root)));
    unlock(codex);
    if (stop) codex.rt().spawn(interruptChild, .{ codex, Id.of(child), Id.of(turn) }) catch
        log.err("codex: cannot start a task to interrupt the late subagent turn of {s}", .{child});
}

fn interruptChild(codex: *CodexSession, child: Id, turn: Id) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    sendChildInterrupt(codex, arena.allocator(), child.slice(), turn.slice()) catch |e|
        log.debug("codex: interrupting late subagent turn of {s} failed: {t}", .{ child.slice(), e });
}

fn sendChildInterrupt(codex: *CodexSession, a: Allocator, child: []const u8, turn: []const u8) Error!void {
    const params = try agent.json.toValue(a, .{ .threadId = child, .turnId = turn });
    _ = try codex.client.call(a, "turn/interrupt", params, .{ .owner = codex, .timeout_ms = 10_000 }, null);
}

/// Records a child thread's item as running when started and forgets it
/// when completed. `main_turn` is the turn the item is reported under.
fn trackChildItem(codex: *CodexSession, thread: []const u8, item: types.Item, started: bool, main_turn: []const u8) void {
    const gpa = codex.env.gpa;
    lock(codex);
    defer unlock(codex);
    noteItemLocked(codex, main_turn, item.id);
    const gop = codex.translator.child_running.getOrPut(gpa, .of(thread)) catch return outOfMemory("tracking a subagent item");
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    const list = gop.value_ptr;
    const index = for (list.items, 0..) |running, i| {
        if (eql(running.value.id, item.id)) break i;
    } else null;
    if (started) {
        const stored = StoredItem.create(gpa, item) catch return outOfMemory("tracking a subagent item");
        if (index) |i| {
            list.items[i].destroy(gpa);
            list.items[i] = stored;
        } else list.append(gpa, stored) catch {
            stored.destroy(gpa);
            outOfMemory("tracking a subagent item");
        };
    } else if (index) |i| {
        list.orderedRemove(i).destroy(gpa);
    }
    if (list.items.len == 0) {
        list.deinit(gpa);
        _ = codex.translator.child_running.orderedRemove(.of(thread));
    }
}

/// Completes the items of a child thread's stopped turn that Codex left
/// running.
fn endChildItems(codex: *CodexSession, a: Allocator, thread: []const u8, turn: []const u8, status: types.ItemStatus, main_turn: []const u8, raw: RawJson) void {
    const gpa = codex.env.gpa;
    var ended: std.ArrayList(types.Item) = .empty;
    lock(codex);
    if (codex.translator.child_running.getPtr(.of(thread))) |list| {
        var i: usize = 0;
        while (i < list.items.len) {
            const stored = list.items[i];
            const item_turn = stored.value.turn_id;
            if (turn.len > 0 and item_turn.len > 0 and !eql(item_turn, turn)) {
                i += 1;
                continue;
            }
            _ = list.orderedRemove(i);
            defer stored.destroy(gpa);
            var item = agent.providerkit.clone(types.Item, a, stored.value) catch {
                outOfMemory("ending a stopped subagent item");
                continue;
            };
            if (item.tool) |*call| call.is_error = status == .failed;
            item.status = status;
            ended.append(a, item) catch outOfMemory("ending a stopped subagent item");
        }
        if (list.items.len == 0) {
            list.deinit(gpa);
            _ = codex.translator.child_running.orderedRemove(.of(thread));
        }
    }
    unlock(codex);
    for (ended.items) |item| emit(codex, main_turn, raw, .{ .item_completed = .{ .item = item } });
}

/// Routes a subagent thread's messages to this session. `spawn` is the
/// item that started it, or empty when only the turn chain links them.
pub fn addChild(codex: *CodexSession, thread: []const u8, spawn: []const u8) void {
    lock(codex);
    const old = codex.translator.children.get(.of(thread));
    if (old == null) trackChildLocked(codex, thread);
    if (old == null or (old.?.isEmpty() and spawn.len > 0)) codex.translator.children.put(codex.env.gpa, .of(thread), .of(spawn)) catch
        outOfMemory("linking a subagent thread");
    unlock(codex);
    codex.client.registerChild(thread, codex);
    pruneChildren(codex, thread);
}

fn trackChildLocked(codex: *CodexSession, thread: []const u8) void {
    if (codex.translator.children.contains(.of(thread)) or codex.translator.tasks.contains(.of(thread))) return;
    codex.translator.child_order.append(codex.env.gpa, .of(thread)) catch outOfMemory("remembering a subagent thread");
}

/// Forgets the oldest child threads that are not running while more than
/// `max_children` are known, and stops routing them: their later messages
/// are held like those of any unknown thread until a turn chain or an item
/// names them again. `keep` is never forgotten.
fn pruneChildren(codex: *CodexSession, keep: []const u8) void {
    const gpa = codex.env.gpa;
    const translator = &codex.translator;
    var forgotten: std.ArrayList(Id) = .empty;
    defer forgotten.deinit(gpa);
    lock(codex);
    var i: usize = 0;
    while (translator.child_order.items.len > max_children and i < translator.child_order.items.len) {
        const thread = translator.child_order.items[i];
        const task = translator.tasks.get(thread);
        const running = (task != null and task.?.value.status == .running);
        if (thread.eql(keep) or translator.child_turns.contains(thread) or translator.child_running.contains(thread) or running) {
            i += 1;
            continue;
        }
        // Without room to remember it, the thread is kept, so it is never
        // routed here while this session no longer knows it.
        forgotten.append(gpa, thread) catch {
            outOfMemory("forgetting a subagent thread");
            break;
        };
        _ = translator.child_order.orderedRemove(i);
        _ = translator.children.orderedRemove(thread);
        if (translator.tasks.fetchOrderedRemove(thread)) |kv| kv.value.destroy(gpa);
        _ = translator.child_turns.orderedRemove(thread);
    }
    unlock(codex);
    for (forgotten.items) |*thread| codex.client.unregisterChild(thread.slice(), codex);
}

/// A change to a subagent's task.
const TaskUpdate = union(enum) {
    /// The subagent's turn with this ID started.
    turn_started: []const u8,
    /// The thread settings Codex reported.
    settings: JsonView,
    /// Codex rerouted the subagent to this model.
    model: []const u8,
    /// The subagent's turn ended.
    turn_completed: JsonView,
    usage: decode.TokenUsage,
    /// The subagent's final answer.
    output: []const u8,
    /// The subagent called the tool with this name.
    tool_used: []const u8,
    /// What a subagent item says about the task.
    change: decode.TaskChange,
};

/// Applies `update` to `task`, under the session lock.
fn applyTaskUpdate(codex: *CodexSession, task: *types.Task, update: TaskUpdate) void {
    switch (update) {
        .turn_started => |turn| {
            task.status = .running;
            codex.translator.child_turns.put(codex.env.gpa, .of(task.id), .of(turn)) catch outOfMemory("tracking a subagent turn");
        },
        .settings => |settings| {
            if (settings.has("model")) task.subagent.?.model = settings.str("model");
            if (settings.has("effort")) task.subagent.?.effort = settings.str("effort");
        },
        .model => |model| task.subagent.?.model = model,
        .turn_completed => |turn| {
            _ = codex.translator.child_turns.orderedRemove(.of(task.id));
            const status = turn.str("status");
            if (eql(status, "failed")) {
                task.status = .failed;
                if (!turn.get("error").isNull()) task.@"error" = turn.get("error").str("message");
            } else if (eql(status, "interrupted")) {
                task.status = .stopped;
            } else task.status = .completed;
            if (turn.has("durationMs")) task.duration_ms = turn.int("durationMs");
        },
        .usage => |total| task.usage = total.usage(),
        .output => |text| task.output = text,
        .tool_used => |tool| {
            task.tool_uses += 1;
            task.last_tool = tool;
        },
        .change => |change| change.apply(task),
    }
}

/// Changes a subagent's task under the session lock and emits its new
/// state.
fn updateTask(codex: *CodexSession, a: Allocator, thread: []const u8, main_turn: []const u8, raw: ?RawJson, update: TaskUpdate) void {
    const gpa = codex.env.gpa;
    lock(codex);
    const existing = codex.translator.tasks.get(.of(thread));
    var task: types.Task = if (existing) |stored| (agent.providerkit.clone(types.Task, a, stored.value) catch {
        unlock(codex);
        return outOfMemory("updating a subagent task");
    }) else blk: {
        trackChildLocked(codex, thread);
        var new_task = decode.newSubagentTask(a.dupe(u8, thread) catch thread);
        if (codex.translator.children.get(.of(thread))) |spawn| new_task.tool_call_id = a.dupe(u8, spawn.slice()) catch "";
        break :blk new_task;
    };
    if (task.subagent == null) task.subagent = .{};
    applyTaskUpdate(codex, &task, update);
    if (StoredTask.create(gpa, task)) |stored| {
        if (codex.translator.tasks.getPtr(.of(thread))) |slot| {
            slot.*.destroy(gpa);
            slot.* = stored;
        } else codex.translator.tasks.put(gpa, .of(thread), stored) catch {
            stored.destroy(gpa);
            outOfMemory("storing a subagent task");
        };
    } else |_| outOfMemory("storing a subagent task");
    unlock(codex);
    emit(codex, main_turn, raw, .{ .task_updated = .{ .task = task } });
    if (task.status != .running) pruneChildren(codex, "");
}

/// Records what a finished child item says about its task.
fn childItemDone(codex: *CodexSession, a: Allocator, thread: []const u8, item: types.Item, extra: decode.Extra, raw: RawJson) void {
    const main_turn = a.dupe(u8, codex.rt().currentTurn().slice()) catch "";
    if (item.kind == .assistant_message and (eql(extra.phase, "final_answer") or extra.phase.len == 0)) {
        updateTask(codex, a, thread, main_turn, raw, .{ .output = item.text });
    } else if (item.kind == .tool_call) {
        updateTask(codex, a, thread, main_turn, raw, .{ .tool_used = if (item.tool) |tool| tool.name else "" });
    }
}

/// Updates tasks from a subAgentActivity or collabAgentToolCall item.
/// `sender` is the thread that produced it: "" for the main thread, or a
/// subagent that started nested subagents.
fn subagentItem(codex: *CodexSession, a: Allocator, thread_item: JsonView, sender: []const u8, raw: RawJson) void {
    const main = a.dupe(u8, codex.threadId().slice()) catch return outOfMemory("updating subagent tasks");
    var depth: u32 = 0;
    if (sender.len > 0) {
        lock(codex);
        depth = 1;
        if (codex.translator.tasks.get(.of(sender))) |stored| if (stored.value.subagent) |subagent| if (subagent.depth > 0) {
            depth = subagent.depth;
        };
        unlock(codex);
    }
    const main_turn = a.dupe(u8, codex.rt().currentTurn().slice()) catch "";
    const changes = decode.subagentChanges(a, thread_item, sender, depth, .{ .exclude = .{ main, sender } }) catch
        return outOfMemory("updating subagent tasks");
    for (changes) |change| updateTask(codex, a, change.thread, main_turn, raw, .{ .change = change });
}

// ---------------------------------------------------------------- rate limits

/// Folds a partial rate-limit update into the snapshot of its limit:
/// fields the update carries replace earlier values, absent ones keep them.
fn mergeRateLimits(codex: *CodexSession, a: Allocator, update: JsonView) !JsonView {
    const id = decode.limitId(update);
    lock(codex);
    defer unlock(codex);
    const old = rateLimitSnapshotLocked(codex, a, id);
    var merged: ObjectBuilder = .init(a);
    if (old.object()) |object| try merged.putAll(object);
    if (update.object()) |object| {
        for (object.keys(), object.values()) |key, value| try merged.put(key, try decode.mergeObject(a, old.get(key).v, value));
    }
    try storeRateLimitLocked(codex, id, try agent.json.encodeValue(a, merged.value()));
    return JsonView.of(merged.value());
}

pub fn storeRateLimitLocked(codex: *CodexSession, id: []const u8, bytes: []const u8) !void {
    const gpa = codex.env.gpa;
    const copy = try gpa.dupe(u8, bytes);
    if (codex.translator.rate_limits.getPtr(.of(id))) |slot| {
        gpa.free(slot.*);
        slot.* = copy;
    } else codex.translator.rate_limits.put(gpa, .of(id), copy) catch |e| {
        gpa.free(copy);
        return e;
    };
}

pub fn rateLimitSnapshotLocked(codex: *CodexSession, a: Allocator, id: []const u8) JsonView {
    const bytes = codex.translator.rate_limits.get(.of(id)) orelse return JsonView.empty;
    return JsonView.parseBytes(a, bytes);
}

test "retry progress" {
    try std.testing.expectEqual([2]u32{ 2, 5 }, retryProgress("Reconnecting... 2/5").?);
    try std.testing.expectEqual([2]u32{ 3, 10 }, retryProgress("attempt 3 / 10 failed").?);
    try std.testing.expect(retryProgress("v1/2x") == null);
    try std.testing.expect(retryProgress("none") == null);
}
