//! Session operations beyond sending input: settings, title, goal,
//! compaction, rewind, fork, task stops, rate limits, and native calls.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const session_module = @import("session.zig");
const translate = @import("translate.zig");
const wire = @import("wire.zig");
const prompts = @import("prompts.zig");
const terminals = @import("terminals.zig");
const CodexSession = session_module.CodexSession;
const Allocator = std.mem.Allocator;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const Session = agent.Session;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Id = agent.Id;
const Diagnostics = agent.Diagnostics;
const Error = errors.Error;
const log = std.log.scoped(.agent);

/// Bounds how long a rewind waits for the subagent turns it interrupted.
const child_stop_timeout_ms = 10_000;
const child_stop_step_ms = 100;

/// Changes thread settings with thread/settings/update.
fn updateSettings(codex: *CodexSession, a: Allocator, settings: ObjectBuilder, diag: ?*Diagnostics) Error!void {
    var params = try codex.threadIdParams(a);
    try params.putAll(settings.map);
    _ = try codex.threadCall(a, "thread/settings/update", params.value(), 0, diag);
}

pub fn setModel(session: *Session, model: []const u8, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var settings: ObjectBuilder = .init(a);
    try settings.str("model", model);
    try updateSettings(codex, a, settings, diag);
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    codex.model = .of(model);
    codex.updateInfo(.{ .model = model });
}

pub fn setEffort(session: *Session, effort: types.Effort, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var settings: ObjectBuilder = .init(a);
    try settings.put("effort", if (effort.len > 0) .{ .string = effort } else .null);
    try updateSettings(codex, a, settings, diag);
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    codex.effort = .of(effort);
    codex.updateInfo(.{ .effort = effort });
}

/// Changes the approval policy and sandbox for later turns. Plan switches
/// the plan collaboration mode and the read-only sandbox on; any other mode
/// switches plan mode off and applies its own sandbox.
pub fn setPermissionMode(session: *Session, mode: types.PermissionMode, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const permission = wire.permissionSettings(mode);
    var settings: ObjectBuilder = .init(a);
    try settings.strIf("approvalPolicy", permission.approval);
    const policy = codex.resolveSandbox(a, permission.sandbox);
    if (policy) |value| try settings.put("sandboxPolicy", value);
    if (permission.reviewer.len > 0) try settings.str("approvalsReviewer", permission.reviewer) else if (mode.len > 0) try settings.str("approvalsReviewer", "user");
    const plan = std.mem.eql(u8, mode, types.permission_mode.plan);
    codex.mutex.lockUncancelable(codex.env.io);
    const model = try a.dupe(u8, codex.model.slice());
    const effort = try a.dupe(u8, codex.effort.slice());
    const was_plan = codex.plan;
    codex.mutex.unlock(codex.env.io);
    // The collaboration mode is sent only when plan mode toggles. Its null
    // developer_instructions selects the mode's built-in instructions and
    // keeps the thread's developerInstructions (append_system_prompt);
    // setting it would replace Codex's plan-mode instructions (verified
    // against codex-cli 0.163.0).
    if (plan != was_plan) try settings.put("collaborationMode", try wire.collaborationMode(a, if (plan) "plan" else "default", model, effort));
    try updateSettings(codex, a, settings, diag);
    const sandbox = if (policy) |value| try agent.json.encodeValue(a, value) else null;
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    if (sandbox) |bytes| codex.setSandboxLocked(bytes);
    codex.plan = plan;
    codex.updateInfo(.{ .permission_mode = mode });
}

pub fn setTitle(session: *Session, title: []const u8, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var params = try codex.threadIdParams(a);
    try params.str("name", title);
    _ = try codex.threadCall(a, "thread/name/set", params.value(), 0, diag);
    codex.updateInfo(.{ .title = title });
}

/// Sets the thread goal with thread/goal/set, or clears it with
/// thread/goal/clear when `goal` is null. Empty fields are not sent, so
/// Codex keeps its own values. Needs Codex 0.128 or later.
pub fn setGoal(session: *Session, goal: ?types.GoalUpdate, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    if (!codex.client.atLeast("0.128.0")) return errors.fail(diag, .unsupported, "codex: setting a goal needs Codex 0.128 or later", .{});
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var params = try codex.threadIdParams(a);
    if (goal) |update| {
        try params.strIf("objective", update.objective);
        try params.strIf("status", update.status);
        if (update.token_budget > 0) try params.put("tokenBudget", .{ .integer = update.token_budget });
    }
    // Codex reads a goal change without an origin as not authorized by
    // the user.
    try params.str("origin", "user");
    _ = try codex.threadCall(a, if (goal != null) "thread/goal/set" else "thread/goal/clear", params.value(), 0, diag);
}

/// Compacts the thread's context and waits until the compaction ends.
/// Codex takes no summary instructions, so `instructions` is ignored.
pub fn compact(session: *Session, instructions: []const u8, diag: ?*Diagnostics) Error!void {
    _ = instructions;
    const codex = CodexSession.of(session);
    const io = codex.env.io;
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    codex.mutex.lockUncancelable(io);
    translate.endCompactionLocked(codex);
    codex.compacting = true;
    codex.compact_generation += 1;
    const generation = codex.compact_generation;
    codex.mutex.unlock(io);
    const params = try codex.threadIdParams(a);
    _ = codex.threadCall(a, "thread/compact/start", params.value(), 0, diag) catch |e| {
        codex.mutex.lockUncancelable(io);
        if (codex.compact_generation == generation) translate.endCompactionLocked(codex);
        codex.mutex.unlock(io);
        return e;
    };
    while (true) {
        codex.mutex.lockUncancelable(io);
        // A timeout only checks the session again.
        if (codex.compacting and codex.compact_generation == generation)
            codex.compact_condition.waitTimeout(io, &codex.mutex, providerkit.timeoutMs(200)) catch {};
        const done = !(codex.compacting and codex.compact_generation == generation);
        codex.mutex.unlock(io);
        if (done) return;
        if (codex.closed.load(.acquire) or codex.rt().isFinished()) return codex.rt().closedError(diag);
    }
}

/// Terminates a background terminal (its process ID), or interrupts a
/// subagent's running turn (its thread ID). A subagent that is not running
/// is not an error; an unknown task is.
pub fn stopTask(session: *Session, task_id: []const u8, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    if (terminals.isListed(codex, task_id)) return terminals.stop(codex, task_id, diag);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    codex.mutex.lockUncancelable(codex.env.io);
    const known = codex.translator.children.contains(.of(task_id));
    const turn = codex.translator.child_turns.get(.of(task_id)) orelse Id{};
    codex.mutex.unlock(codex.env.io);
    if (!known and turn.isEmpty()) return errors.fail(diag, .not_found, "codex: unknown task {s}", .{task_id});
    if (turn.isEmpty()) return; // not running
    const params = try agent.json.toValue(a, .{ .threadId = task_id, .turnId = turn.slice() });
    _ = try codex.threadCall(a, "turn/interrupt", params, 0, diag);
}

/// Removes `turn_id` and every later turn from the conversation. Running
/// subagent turns are interrupted first, and the rewind fails with
/// `timeout` when they do not end within `child_stop_timeout_ms`. A thread
/// with paginated history is reverted in place with thread/revert; a
/// legacy thread cannot be, so it is forked before `turn_id` and the
/// session continues on the fork under its new ID.
pub fn rewind(session: *Session, turn_id: []const u8, _: types.RewindOptions, out: Allocator, diag: ?*Diagnostics) Error!types.RewindResult {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (!codex.rt().idle()) return errors.fail(diag, .invalid_params, "codex: cannot rewind while a turn runs", .{});
    var read = try codex.threadIdParams(a);
    try read.put("includeTurns", .{ .bool = false });
    // When the thread cannot be read, the revert decides.
    var legacy = false;
    if (codex.threadCall(a, "thread/read", read.value(), 0, null)) |response| {
        const mode = providerkit.firstOf(&.{ response.get("thread").str("historyMode"), "legacy" });
        legacy = !std.mem.eql(u8, mode, "paginated");
    } else |_| {}
    try stopChildren(codex, a, diag);
    if (legacy) return forkBefore(codex, a, out, turn_id, diag);
    var params = try codex.threadIdParams(a);
    try params.str("beforeTurnId", turn_id);
    var revert_diag: Diagnostics = .{};
    _ = codex.threadCall(a, "thread/revert", params.value(), 0, &revert_diag) catch |e| {
        var info = Diagnostics.of(&revert_diag, e);
        info.message = try std.fmt.allocPrint(a, "codex: rewind: {s}", .{info.message});
        return errors.failWith(diag, info);
    };
    return .{ .removed_item_ids = try translate.rewound(codex, out, turn_id) };
}

/// Interrupts the running subagent turns and waits until they ended, so
/// none changes the workspace after the rewind.
fn stopChildren(codex: *CodexSession, a: Allocator, diag: ?*Diagnostics) Error!void {
    const io = codex.env.io;
    codex.mutex.lockUncancelable(io);
    const children = translate.childTurnsLocked(codex, a);
    codex.mutex.unlock(io);
    if (children.len == 0) return;
    for (children) |child| {
        const params = try agent.json.toValue(a, .{ .threadId = child.thread, .turnId = child.turn });
        // Sent without waiting for each reply: the loop below bounds the
        // whole stop by child_stop_timeout_ms.
        codex.client.send(a, "turn/interrupt", params, null) catch |e|
            log.debug("codex: interrupting subagent turn of {s} failed: {t}", .{ child.thread, e });
    }
    var waited: i64 = 0;
    while (true) : (waited += child_stop_step_ms) {
        codex.mutex.lockUncancelable(io);
        const running = for (children) |child| {
            if (codex.translator.child_turns.contains(.of(child.thread))) break true;
        } else false;
        codex.mutex.unlock(io);
        if (!running) return;
        try codex.rt().ensureOpen(diag);
        if (waited >= child_stop_timeout_ms) return errors.fail(diag, .timeout, "codex: rewind: subagents still run {d} ms after their interrupt", .{child_stop_timeout_ms});
        io.sleep(.fromMilliseconds(child_stop_step_ms), .awake) catch return errors.fail(diag, .cancelled, "codex: rewind was cancelled", .{});
    }
}

/// Forks the thread before `turn_id` with thread/fork and moves the
/// session to the fork, with the session's current model and permission
/// mode.
fn forkBefore(codex: *CodexSession, a: Allocator, out: Allocator, turn_id: []const u8, diag: ?*Diagnostics) Error!types.RewindResult {
    try codex.rt().ensureOpen(diag);
    const old = try a.dupe(u8, codex.threadId().slice());
    const info = try codex.rt().sessionInfo(a);
    var cfg = codex.cfg;
    cfg.resume_id = "";
    cfg.fork = .{ .id = old };
    cfg.model = providerkit.firstOf(&.{ info.model, cfg.model });
    cfg.permission_mode = providerkit.firstOf(&.{ info.permission_mode, cfg.permission_mode });
    var params = try codex.threadParams(a, cfg, codex.opts);
    try params.str("threadId", old);
    try params.str("beforeTurnId", turn_id);
    var fork_diag: Diagnostics = .{};
    const result = codex.client.call(a, "thread/fork", params.value(), .{ .owner = codex }, &fork_diag) catch |e| {
        var failure = Diagnostics.of(&fork_diag, e);
        failure.message = try std.fmt.allocPrint(a, "codex: rewind: {s}", .{failure.message});
        return errors.failWith(diag, failure);
    };
    const id = JsonView.parseBytes(a, result.bytes).get("thread").str("id");
    if (id.len == 0) return errors.fail(diag, .protocol, "codex: rewind: thread/fork returned no thread ID", .{});
    const removed = try translate.rewound(codex, out, turn_id);
    rebind(codex, a, id, result);
    return .{ .session_id = try out.dupe(u8, id), .forked = true, .removed_item_ids = removed };
}

/// Moves the session to thread `id`, which continues its thread, such
/// as a fork a rewind made, and reports the new session ID with
/// `session_id_changed` (reason rewind). The old thread is
/// unsubscribed, best effort. `raw` is the answer that named `id`.
fn rebind(codex: *CodexSession, a: Allocator, id: []const u8, raw: RawJson) void {
    codex.mutex.lockUncancelable(codex.env.io);
    const old = codex.thread;
    codex.thread = .of(id);
    codex.mutex.unlock(codex.env.io);
    codex.client.unregister(old.slice());
    codex.client.register(codex, id);
    if (agent.json.toValue(a, .{ .threadId = old.slice() })) |params| {
        _ = codex.client.call(a, "thread/unsubscribe", params, .{ .owner = codex, .timeout_ms = codex.client.shutdownGraceMs() }, null) catch |e|
            log.debug("codex: unsubscribing rewound thread {s} failed: {t}", .{ old.slice(), e });
    } else |_| {}
    codex.client.forget(old.slice());
    var info = codex.rt().sessionInfo(a) catch return log.err("codex: recording the session ID after a rewind failed: out of memory", .{});
    info.id = id;
    info.raw = raw;
    codex.rt().setInfoFor(info, true, .rewind);
}

/// Copies the thread into a new session on the same app-server. Empty
/// fields of `opts.config` are taken from this session, because Codex does
/// not carry a thread's MCP servers, prompts, or model into a fork.
pub fn fork(session: *Session, opts: agent.StartOptions, at_turn: []const u8, diag: ?*Diagnostics) Error!*Session {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var start = opts;
    start.config = providerkit.inheritConfig(opts.config, codex.cfg, try codex.rt().sessionInfo(a), providerkit.keepsToolHandler(opts, session));
    start.config.fork = .{ .id = try a.dupe(u8, codex.threadId().slice()), .at_turn = at_turn };
    if (start.tool_handler == null) start.tool_handler = codex.session.tool_handler;
    const child = try CodexSession.create(codex.env, start, false, codex.experimental, codex.session.capabilities, diag);
    codex.client.retain();
    child.open(codex.client, diag) catch |e| {
        child.discard();
        codex.client.release();
        return e;
    };
    return &child.session;
}

/// Reads the account's usage windows with account/rateLimits/read: the main
/// Codex allowance first, then model-specific ones, each with `limit_id`
/// set. Later updates are merged into this snapshot.
pub fn rateLimits(session: *Session, a: Allocator, diag: ?*Diagnostics) Error![]const types.RateLimit {
    const codex = CodexSession.of(session);
    const response = try codex.threadCall(a, "account/rateLimits/read", null, 0, diag);
    const snapshots = try limitSnapshots(a, response);
    var out: std.ArrayList(types.RateLimit) = .empty;
    codex.mutex.lockUncancelable(codex.env.io);
    defer codex.mutex.unlock(codex.env.io);
    for (snapshots.ids) |id| {
        try translate.storeRateLimitLocked(codex, id, try agent.json.encodeValue(a, snapshots.by_id.map.get(id).?));
        const snapshot = translate.rateLimitSnapshotLocked(codex, a, id);
        try out.appendSlice(a, try decode.rateLimits(a, snapshot, providerkit.firstOf(&.{ snapshot.str("limitId"), id })));
    }
    return out.items;
}

/// The native snapshots of an account/rateLimits/read answer by limit ID,
/// and their IDs with the main Codex allowance first, then the others in
/// order.
pub const LimitSnapshots = struct { ids: []const []const u8, by_id: ObjectBuilder };

pub fn limitSnapshots(a: Allocator, response: JsonView) Allocator.Error!LimitSnapshots {
    var snapshots: ObjectBuilder = .init(a);
    if (response.get("rateLimitsByLimitId").object()) |by_limit| try snapshots.putAll(by_limit);
    if (snapshots.map.count() == 0) if (response.get("rateLimits").v) |main| if (main == .object) {
        try snapshots.put(decode.limitId(JsonView.of(main)), main);
    };
    const ids = try a.dupe([]const u8, snapshots.map.keys());
    std.mem.sort([]const u8, ids, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            const x_main = std.mem.eql(u8, x, decode.main_limit_id);
            const y_main = std.mem.eql(u8, y, decode.main_limit_id);
            if (x_main or y_main) return x_main and !y_main;
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return .{ .ids = ids, .by_id = snapshots };
}

/// Sends any app-server method with `params` and returns the result.
pub fn call(session: *Session, method: []const u8, params: ?RawJson, a: Allocator, diag: ?*Diagnostics) Error!?RawJson {
    const codex = CodexSession.of(session);
    return try codex.client.callRaw(a, method, if (params) |raw| raw.bytes else null, .{ .owner = codex }, diag);
}

/// Fills the session info's commands with the skills available in the
/// working directory and the custom prompts in CODEX_HOME/prompts. Runs as
/// a session task; the session works without the list.
pub fn loadSkills(codex: *CodexSession) void {
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var commands: std.ArrayList(types.SlashCommand) = .empty;
    var listed = true;
    if (skillCommands(codex, a)) |skills| {
        commands.appendSlice(a, skills) catch return log.err("codex: listing skills failed: out of memory", .{});
    } else |e| {
        if (e == error.OutOfMemory) return log.err("codex: listing skills failed: out of memory", .{});
        log.debug("codex: listing skills failed: {t}", .{e});
        listed = false;
    }
    const home = prompts.codexHome(codex.env, a, codex.client.opts.env, if (codex.owned) codex.cfg.env else null);
    const custom = prompts.list(codex.env, a, home);
    commands.appendSlice(a, custom) catch return log.err("codex: listing custom prompts failed: out of memory", .{});
    if (listed or custom.len > 0) codex.updateInfo(.{ .commands = commands.items });
}

fn skillCommands(codex: *CodexSession, a: Allocator) Error![]const types.SlashCommand {
    const info = try codex.rt().sessionInfo(a);
    const params = try agent.json.toValue(a, .{ .cwds = if (info.cwd.len > 0) &[_][]const u8{info.cwd} else null });
    const response = try codex.client.callJson(a, "skills/list", params, .{ .owner = codex, .timeout_ms = 30_000 }, null);
    var commands: std.ArrayList(types.SlashCommand) = .empty;
    for (response.get("data").items()) |entry| for (JsonView.of(entry).get("skills").items()) |skill_value| {
        const skill = JsonView.of(skill_value);
        if (!skill.flag("enabled")) continue;
        const short = providerkit.firstOf(&.{ skill.get("interface").str("shortDescription"), skill.str("shortDescription") });
        try commands.append(a, .{
            .name = skill.str("name"),
            .description = providerkit.firstOf(&.{ short, skill.str("description") }),
            .kind = .skill,
            .path = skill.str("path"),
            .scope = skill.str("scope"),
        });
    };
    return commands.items;
}

/// The catalog's default reasoning effort of `model` from model/list, or of
/// the catalog's default model when `model` is empty and `any_model` is
/// set; "" when unknown. Without an effort Codex uses the one in
/// config.toml, which the model may reject.
pub fn defaultEffort(codex: *CodexSession, a: Allocator, model: []const u8, any_model: bool) []const u8 {
    if (model.len == 0 and !any_model) return "";
    return readDefaultEffort(codex, a, model) catch |e| {
        log.debug("codex: reading the default reasoning effort failed: {t}", .{e});
        return "";
    };
}

fn readDefaultEffort(codex: *CodexSession, a: Allocator, model: []const u8) Error![]const u8 {
    var params: ObjectBuilder = .init(a);
    try params.put("includeHidden", .{ .bool = true });
    // Bounds the pages read; the catalog fits in one.
    for (0..10) |_| {
        const response = try codex.client.callJson(a, "model/list", params.value(), .{ .owner = codex, .timeout_ms = 10_000 }, null);
        for (response.get("data").items()) |value| {
            const native = JsonView.of(value);
            const id = providerkit.firstOf(&.{ native.str("model"), native.str("id") });
            const wanted = if (model.len > 0) std.mem.eql(u8, id, model) else native.flag("isDefault");
            if (wanted) return native.str("defaultReasoningEffort");
        }
        const cursor = response.str("nextCursor");
        if (cursor.len == 0) break;
        try params.str("cursor", cursor);
    }
    return "";
}

/// sandbox_workspace_write from config/read as a native workspace-write
/// policy (JSON), or null when it is not set or cannot be read.
pub fn configuredWorkspaceWrite(codex: *CodexSession, a: Allocator) ?[]const u8 {
    return readWorkspaceWrite(codex, a) catch |e| {
        log.debug("codex: reading sandbox_workspace_write failed: {t}", .{e});
        return null;
    };
}

fn readWorkspaceWrite(codex: *CodexSession, a: Allocator) Error!?[]const u8 {
    const info = try codex.rt().sessionInfo(a);
    const params = try agent.json.toValue(a, .{ .includeLayers = false, .cwd = if (info.cwd.len > 0) info.cwd else null });
    const response = try codex.client.callJson(a, "config/read", params, .{ .owner = codex, .timeout_ms = 10_000 }, null);
    const workspace_write = response.get("config").get("sandbox_workspace_write");
    if (workspace_write.object() == null) return null;
    var policy: ObjectBuilder = .init(a);
    try policy.str("type", "workspaceWrite");
    try policy.put("writableRoots", try agent.json.stringArray(a, try workspace_write.get("writable_roots").strings(a)));
    try policy.put("networkAccess", .{ .bool = workspace_write.flag("network_access") });
    try policy.put("excludeSlashTmp", .{ .bool = workspace_write.flag("exclude_slash_tmp") });
    try policy.put("excludeTmpdirEnvVar", .{ .bool = workspace_write.flag("exclude_tmpdir_env_var") });
    return try agent.json.encodeValue(a, policy.value());
}

/// model_context_window from config/read, or 0 when it is not set or
/// cannot be read. Codex reports no other context window before the first
/// usage update (see the Codex version in REFERENCES.md).
pub fn configuredContextWindow(codex: *CodexSession, a: Allocator, cwd: []const u8) i64 {
    const params = agent.json.toValue(a, .{ .includeLayers = false, .cwd = if (cwd.len > 0) cwd else null }) catch return 0;
    const response = codex.client.callJson(a, "config/read", params, .{ .owner = codex, .timeout_ms = 10_000 }, null) catch |e| {
        log.debug("codex: reading model_context_window failed: {t}", .{e});
        return 0;
    };
    return @max(response.get("config").int("model_context_window"), 0);
}

/// Restores an archived thread. A thread that is not archived is not an
/// error.
pub fn unarchive(codex: *CodexSession, a: Allocator, thread: []const u8, diag: ?*Diagnostics) Error!void {
    var call_diag: Diagnostics = .{};
    _ = codex.client.call(a, "thread/unarchive", try agent.json.toValue(a, .{ .threadId = thread }), .{ .owner = codex }, &call_diag) catch |e| {
        const info = Diagnostics.of(&call_diag, e);
        if (session_module.isNotArchived(info)) return;
        return session_module.forward(diag, info, e);
    };
}
