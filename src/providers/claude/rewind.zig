//! Rewind: dropping a turn and every later turn, in place with
//! rewind_conversation, or by restarting the CLI on a truncated resume.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const JsonView = agent.json.JsonView;
const Session = agent.Session;

const decode = @import("decode.zig");
const history = @import("history.zig");
const control = @import("control.zig");
const launch_mod = @import("launch.zig");
const crons = @import("crons.zig");
const session_mod = @import("session.zig");
const Provider = @import("provider.zig").Provider;
const ClaudeSession = session_mod.ClaudeSession;
const RawJson = agent.json.RawJson;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;
const eql = kit.eql;
const name = @import("root.zig").name;

/// Refusals of rewind_conversation after which a restart on a truncated
/// resume can still drop the turn: the target is only in the transcript
/// (such as before a compaction), or the in-place rewind could not be
/// recorded.
const fallback_reasons = [_][]const u8{ "target_not_found", "stale_target", "persist_failed" };

/// Describes a finished rewind.
const Result = struct {
    /// The CLI rewound in place; false means the process was restarted on
    /// a truncated resume.
    native: bool = false,
    /// The prompt UUID of the first dropped turn.
    target_message_id: []const u8 = "",
    /// That prompt's text, for an "edit and resend" UI.
    prefill_text: []const u8 = "",
    preceding_assistant_id: []const u8 = "",
    removed_item_ids: []const []const u8 = &.{},
    /// The session ID after the rewind.
    session_id: []const u8 = "",
};

/// `agent.providerkit.SessionVTable.rewind`. Files are restored first, with
/// rewind_files (the session runs with `enable_file_checkpointing`, or
/// `Capabilities.rewind_files` is false). When the conversation rewind then
/// fails, the files stay restored and the error's data lists them as
/// `files_changed`. The session continues under its ID unless a restart at
/// the first turn started a new one; it never forks.
pub fn rewind(s: *Session, turn_id: []const u8, opts: types.RewindOptions, a: Allocator, diag: ?*Diagnostics) errors.Error!types.RewindResult {
    const claude = ClaudeSession.of(s);
    var files: []const []const u8 = &.{};
    if (opts.what != .conversation) files = try rewindFiles(claude, a, turn_id, diag);
    if (opts.what == .files) return .{ .files_changed = files };
    var turn_diag: Diagnostics = .{};
    const result = rewindTurn(claude, a, turn_id, &turn_diag) catch |e| {
        var info = Diagnostics.of(&turn_diag, e);
        if (files.len > 0) {
            const changed = try RawJson.encode(a, .{ .files_changed = files });
            info.data = .of(try agent.json.mergeObject(a, if (info.data) |data| data.bytes else "{}", changed));
        }
        return errors.failWith(diag, info);
    };
    return .{ .session_id = result.session_id, .removed_item_ids = result.removed_item_ids, .files_changed = files };
}

/// Undoes the file changes made since the prompt of `turn_id` and returns
/// the files the CLI restored. A refusal (`canRewind` false) fails with
/// `protocol`, code "rewind_files_refused", and the CLI's reason. Only a dry
/// run lists `filesChanged`, so the list comes from one before the rewind;
/// it still names files the rewind then skips for link safety, which the
/// CLI only counts (`skippedLinks`).
pub fn rewindFiles(claude: *ClaudeSession, a: Allocator, turn_id: []const u8, diag: ?*Diagnostics) errors.Error![]const []const u8 {
    const io = claude.io();
    claude.swap_lock.lockSharedUncancelable(io);
    defer claude.swap_lock.unlockShared(io);
    try claude.rt().ensureOpen(diag);
    if (claude.rt().busy()) return errors.fail(diag, .invalid_params, "claude: cannot rewind files while a turn runs", .{});
    const target = try resolveTarget(claude, a, turn_id, diag);
    const preview = try requestRewindFiles(claude, a, target.uuid, true, diag);
    _ = try requestRewindFiles(claude, a, target.uuid, false, diag);
    return preview.get("filesChanged").strings(a);
}

fn requestRewindFiles(claude: *ClaudeSession, a: Allocator, uuid: []const u8, dry_run: bool, diag: ?*Diagnostics) errors.Error!JsonView {
    const raw = try control.control(claude, a, "rewind_files", try RawJson.encode(a, .{ .user_message_id = uuid, .dry_run = dry_run }), .{}, diag);
    const response = JsonView.parseBytes(a, raw);
    if (!response.flag("canRewind")) return errors.failWith(diag, .{
        .kind = .protocol,
        .code = "rewind_files_refused",
        .message = try std.fmt.allocPrint(a, "claude: rewind files refused: {s}", .{kit.firstOf(&.{ response.str("error"), "no reason given" })}),
    });
    return response;
}

/// The prompt UUID a rewind starts at, with the transcript it was found in
/// and the history item IDs it drops from there.
const Target = struct {
    uuid: []const u8,
    graph: ?history.Graph = null,
    historic: []const []const u8 = &.{},
};

/// Finds the turn `turn_id` names: a live turn by its ID or one of its
/// items, else a message of the transcript, read before the CLI changes it.
fn resolveTarget(claude: *ClaudeSession, a: Allocator, turn_id: []const u8, diag: ?*Diagnostics) errors.Error!Target {
    const io = claude.io();
    var target: Target = .{ .uuid = try claude.turn_items.turnOf(io, a, turn_id) };
    if (target.uuid.len == 0) target.uuid = try claude.turn_items.turnOf(io, a, try claude.translator().messageOf(a, turn_id));
    if (!claude.cfg.ephemeral) {
        const session_id = try claude.sessionId(a);
        if (history.loadTranscript(claude.provider, a, claude.cfg, session_id, diag)) |loaded| {
            target.graph = loaded;
        } else |e| if (target.uuid.len == 0) return e;
        if (target.graph != null and target.uuid.len == 0) {
            const i = try target.graph.?.promptIndex(a, try claude.translator().messageOf(a, turn_id), diag);
            target.uuid = target.graph.?.entries[i].uuid;
            target.historic = try target.graph.?.itemIdsFrom(a, i);
        }
    }
    if (target.uuid.len == 0) target.uuid = turn_id;
    return target;
}

/// Drops `turn_id` (a turn ID, an item ID of this session, or a message
/// UUID from the transcript) and every later turn. It asks the CLI to
/// rewind in place, which keeps the process, its background tasks, and the
/// session ID. When the CLI cannot, it
/// restarts the CLI with --resume, --resume-session-at set to the entry
/// before that turn's prompt, and --resume-drops-turn set to the prompt;
/// rewinding the first turn that way starts a new, empty session. An
/// items_removed event lists the dropped items. File changes are not undone.
pub fn rewindTurn(claude: *ClaudeSession, a: Allocator, turn_id: []const u8, diag: ?*Diagnostics) errors.Error!Result {
    const io = claude.io();
    claude.swap_lock.lockUncancelable(io);
    defer claude.swap_lock.unlock(io);
    const rt = claude.rt();
    try rt.ensureOpen(diag);
    if (rt.busy()) return errors.fail(diag, .invalid_params, "claude: cannot rewind while a turn runs", .{});

    const resolved = try resolveTarget(claude, a, turn_id, diag);
    const target = resolved.uuid;
    const graph = resolved.graph;
    const historic = resolved.historic;

    // The refusal's reason decides whether a restart can still rewind.
    var native_diag: Diagnostics = .{};
    var result = nativeRewind(claude, a, target, &native_diag) catch |e| switch (e) {
        error.Unsupported => try restart(claude, a, graph, target, diag),
        error.Protocol => blk: {
            const info = Diagnostics.of(&native_diag, e);
            if (!kit.contains(&fallback_reasons, info.code)) return forward(diag, &native_diag, e);
            break :blk try restart(claude, a, graph, target, diag);
        },
        else => return forward(diag, &native_diag, e),
    };

    var turns, var ids = try claude.turn_items.drop(io, claude.gpa(), a, target);
    if (turns.len == 0) {
        // A turn from before this process: every live turn came later.
        const first = try claude.turn_items.first(io, a);
        if (first.len > 0) turns, ids = try claude.turn_items.drop(io, claude.gpa(), a, first);
    }
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(a, ids);
    for (historic) |id| if (!kit.contains(all.items, id)) try all.append(a, id);
    claude.translator().forget(turns, all.items);
    if (all.items.len > 0) claude.emit(.{ .payload = .{ .items_removed = .{ .ids = all.items } } });
    result.removed_item_ids = all.items;
    result.session_id = try claude.sessionId(a);
    return result;
}

/// Copies the details of `err` from `details` into `diag` and returns it.
fn forward(diag: ?*Diagnostics, details: *const Diagnostics, err: errors.Error) errors.Error {
    if (diag) |d| d.record(Diagnostics.of(details, err));
    return err;
}

fn restart(claude: *ClaudeSession, a: Allocator, graph: ?history.Graph, target: []const u8, diag: ?*Diagnostics) errors.Error!Result {
    const loaded = graph orelse return errors.unsupported(diag, name, "rewinding an ephemeral session on a CLI without rewind_conversation");
    return restartRewind(claude, a, loaded, target, diag);
}

/// Sends rewind_conversation for the turn whose prompt is `target`. A
/// refusal fails with `protocol` and the reason as code; a CLI that does
/// not know the request, or answers in an unknown shape, gives
/// `unsupported`.
fn nativeRewind(claude: *ClaudeSession, a: Allocator, target: []const u8, diag: ?*Diagnostics) errors.Error!Result {
    const raw = control.control(claude, a, "rewind_conversation", try RawJson.encode(a, .{ .target_message_uuid = target }), .{}, diag) catch |e| switch (e) {
        error.Protocol => return errors.unsupported(diag, name, "rewind_conversation"),
        else => return e,
    };
    const response = JsonView.parseBytes(a, raw);
    if (response.get("rewound").isNull()) return errors.unsupported(diag, name, "rewind_conversation");
    if (!response.flag("rewound")) {
        return errors.failWith(diag, .{
            .kind = .protocol,
            .code = response.str("reason"),
            .message = try std.fmt.allocPrint(a, "claude: rewind refused: {s}", .{kit.firstOf(&.{ response.str("error"), response.str("reason") })}),
        });
    }
    return .{
        .native = true,
        .target_message_id = kit.firstOf(&.{ response.str("targetMessageUuid"), target }),
        .prefill_text = response.str("prefillText"),
        .preceding_assistant_id = response.str("precedingAssistantUuid"),
    };
}

/// Drops the turn whose prompt is `target` by restarting the CLI on a
/// truncated resume of the transcript.
fn restartRewind(claude: *ClaudeSession, a: Allocator, graph: history.Graph, target: []const u8, diag: ?*Diagnostics) errors.Error!Result {
    const prompt = try graph.promptIndex(a, target, diag);
    var result: Result = .{ .target_message_id = graph.entries[prompt].uuid, .prefill_text = try decode.promptText(a, graph.entries[prompt].message) };
    var resume_at: []const u8 = "";
    if (graph.parent(prompt)) |parent| resume_at = graph.entries[parent].uuid;
    var current = graph.parent(prompt);
    var steps: usize = 0;
    while (current) |i| : (steps += 1) {
        if (steps > graph.entries.len) break;
        const entry = graph.entries[i];
        if (eql(entry.type, "assistant") and !entry.is_sidechain) {
            result.preceding_assistant_id = entry.uuid;
            break;
        }
        current = graph.parent(i);
    }

    var session_id = try claude.sessionId(a);
    retireProcess(claude);
    var cfg = claude.cfg;
    var session_options = claude.opts;
    cfg.fork = null;
    session_options.@"continue" = false;
    if (resume_at.len == 0) {
        const id = claude.env().uuid();
        session_id = try a.dupe(u8, id.slice());
        cfg.resume_id = "";
        session_options.resume_session_at = "";
        session_options.resume_drops_turn = "";
    } else {
        cfg.resume_id = session_id;
        session_options.resume_session_at = resume_at;
        session_options.resume_drops_turn = result.target_message_id;
    }
    claude.rt().setSessionId(session_id);
    // The failure's code decides whether to retry without the guard.
    var launch_diag: Diagnostics = .{};
    const first = launch_mod.launch(claude, a, cfg, session_options, session_id, true, &launch_diag);
    const init = if (first) |ok| ok else |e| blk: {
        if (!eql(Diagnostics.of(&launch_diag, e).code, launch_mod.drops_turn_rejected_code)) return restartFailed(claude, a, "after rewind", e, &launch_diag, diag);
        // --resume-drops-turn only accepts dropping exactly that turn; later
        // turns make it refuse. Rewinding drops them too, so resume at the
        // same point without the guard.
        retireProcess(claude);
        session_options.resume_drops_turn = "";
        break :blk launch_mod.launch(claude, a, cfg, session_options, session_id, true, &launch_diag) catch |retry_error|
            return restartFailed(claude, a, "after rewind", retry_error, &launch_diag, diag);
    };
    try adoptRestart(claude, a, init, session_id);
    return result;
}

/// Keeps the restarted process and records what its initialize response
/// says in the session info.
fn adoptRestart(claude: *ClaudeSession, a: Allocator, init: launch_mod.Init, session_id: []const u8) Allocator.Error!void {
    adopt(claude, claude.current().?);
    var info = try claude.rt().sessionInfo(a);
    const init_response = JsonView.parseBytes(a, init.raw);
    info.version = kit.firstOf(&.{ init_response.str("claude_code_version"), info.version });
    info.commands = try control.slashCommands(a, init_response.get("commands"));
    info.raw = .of(init.raw);
    info.id = session_id;
    claude.rt().setInfoFor(info, true, .rewind);
}

/// The message Claude Code itself sends to continue a cut-off turn. An
/// empty one would leave the request ending on the cut reply, which models
/// without prefill reject.
pub const continuation_prompt = "Continue from where you left off.";

/// Where a continuation resumes: after the entry `resume_at` ("" for the
/// end of the conversation).
pub const ResumePoint = struct {
    resume_at: []const u8 = "",
    /// The conversation ends on the placeholder reply of a failed request,
    /// which the CLI would retry by itself when told to resume the turn.
    ends_on_failed_request: bool = false,
};

const interrupted_texts = [_][]const u8{ "[Request interrupted by user]", "[Request interrupted by user for tool use]" };
const refused_tool_prefix = "The user doesn't want to proceed with this tool use.";

/// The resume point of a continuation, by t3code's rules: the interrupt
/// rows at the end of the conversation (and, after a tool use was
/// interrupted, the refused tool results) are dropped, then the queued
/// command rows before them, which the CLI cannot resume at.
pub fn resumePoint(a: Allocator, graph: history.Graph) Allocator.Error!ResumePoint {
    const leaf = graph.leaf() orelse return .{};
    var messages: std.ArrayList(history.Entry) = .empty;
    for (try graph.chain(a, leaf)) |i| {
        const entry = graph.entries[i];
        if (entry.is_sidechain) continue;
        const queued = eql(entry.type, "attachment") and eql(entry.record.get("attachment").str("type"), "queued_command");
        if (queued or ((eql(entry.type, "user") or eql(entry.type, "assistant")) and !entry.is_meta)) try messages.append(a, entry);
    }
    if (messages.items.len == 0) return .{};
    const last = messages.items[messages.items.len - 1];
    var point: ResumePoint = .{ .ends_on_failed_request = eql(last.type, "assistant") and eql(last.message.str("model"), "<synthetic>") };
    var end = messages.items.len;
    var tool_interrupted = false;
    while (end > 0) {
        const entry = messages.items[end - 1];
        if (!eql(entry.type, "user")) break;
        const content = entry.message.get("content");
        const blocks: []const std.json.Value = if (content.v) |v| switch (v) {
            .string => &.{v},
            .array => |list| list.items,
            else => &.{},
        } else &.{};
        if (blocks.len == 0) break;
        const all_interrupts = for (blocks) |b| {
            const text = if (b == .string) b.string else if (eql(JsonView.of(b).str("type"), "text")) JsonView.of(b).str("text") else break false;
            if (!kit.contains(&interrupted_texts, text)) break false;
        } else true;
        if (all_interrupts) {
            for (blocks) |b| {
                const text = if (b == .string) b.string else JsonView.of(b).str("text");
                if (eql(text, interrupted_texts[1])) tool_interrupted = true;
            }
            end -= 1;
            continue;
        }
        const all_refused = tool_interrupted and for (blocks) |b| {
            const block = JsonView.of(b);
            const output = block.get("content");
            if (!eql(block.str("type"), "tool_result") or !block.flag("is_error") or output.v == null or output.v.? != .string or
                !std.mem.startsWith(u8, output.v.?.string, refused_tool_prefix)) break false;
        } else true;
        if (!all_refused) break;
        end -= 1;
    }
    if (end == messages.items.len) return point;
    while (end > 0 and isQueuedRow(messages.items[end - 1])) end -= 1;
    if (end > 0) point.resume_at = messages.items[end - 1].uuid;
    return point;
}

fn isQueuedRow(entry: history.Entry) bool {
    return eql(entry.type, "attachment") or entry.record.flag("isQueuedCommand");
}

/// Restarts the CLI so the next message continues the conversation where
/// it stopped (`Input.continuation`): resumed at `resumePoint`, with the
/// CLI told to resume an interrupted turn unless the conversation ends on
/// a failed request. The session ID stays.
pub fn restartForContinuation(claude: *ClaudeSession, diag: ?*Diagnostics) errors.Error!void {
    const io = claude.io();
    claude.swap_lock.lockUncancelable(io);
    defer claude.swap_lock.unlock(io);
    const rt = claude.rt();
    try rt.ensureOpen(diag);
    if (rt.busy()) return errors.fail(diag, .invalid_params, "claude: cannot continue while a turn runs", .{});
    if (claude.cfg.ephemeral) return errors.unsupported(diag, name, "continuing an ephemeral session");
    var arena: std.heap.ArenaAllocator = .init(claude.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const session_id = try claude.sessionId(a);
    const graph = history.loadTranscript(claude.provider, a, claude.cfg, session_id, null) catch
        return errors.fail(diag, .invalid_params, "claude: session {s} has no conversation to continue", .{session_id});
    const point = try resumePoint(a, graph);

    retireProcess(claude);
    var cfg = claude.cfg;
    var session_options = claude.opts;
    cfg.fork = null;
    cfg.resume_id = session_id;
    session_options.@"continue" = false;
    session_options.resume_session_at = point.resume_at;
    session_options.resume_drops_turn = "";
    if (!point.ends_on_failed_request) {
        var env: types.StringMap = .{};
        if (cfg.env) |existing| for (existing.map.keys(), existing.map.values()) |k, v| try env.map.put(a, k, v);
        try env.map.put(a, "CLAUDE_CODE_RESUME_INTERRUPTED_TURN", "1");
        try env.map.put(a, "CLAUDE_CODE_RESUME_REASON", "user_resume");
        cfg.env = env;
    }
    var launch_diag: Diagnostics = .{};
    const init = launch_mod.launch(claude, a, cfg, session_options, session_id, true, &launch_diag) catch |e|
        return restartFailed(claude, a, "to continue", e, &launch_diag, diag);
    try adoptRestart(claude, a, init, session_id);
}

/// Ends the session after a failed restart, `why` such as "after rewind",
/// and returns the failure, whose details are in `details`.
fn restartFailed(claude: *ClaudeSession, a: Allocator, why: []const u8, err: errors.Error, details: *const Diagnostics, diag: ?*Diagnostics) errors.Error {
    var info = Diagnostics.of(details, err);
    info.message = std.fmt.allocPrint(a, "claude: restart {s}: {s}", .{ why, info.message }) catch info.message;
    const copy = agent.providerkit.clone(types.ErrorInfo, a, info) catch info;
    claude.rt().finish(copy);
    claude.session.close();
    return errors.failWith(diag, copy);
}

/// Makes a provisional process an ordinary one, so its exit ends the
/// session. It ends the session itself when the process already exited.
fn adopt(claude: *ClaudeSession, launch: *session_mod.Launch) void {
    if (launch.state.cmpxchgStrong(.provisional, .adopted, .acq_rel, .acquire) == null) return;
    if (launch.state.load(.acquire) == .orphaned and !claude.closing.load(.acquire)) {
        launch.translator.failRunningTasks();
        claude.rt().finish(launch.exit_info);
    }
}

/// Retires the latest launch: stops its CLI process, withdraws the pending
/// requests, whose answers it now refuses, and ends its tasks and open
/// items. The next launch's translator keeps its item lookups.
fn retireProcess(claude: *ClaudeSession) void {
    const old = claude.current() orelse return;
    old.retired.store(true, .release);
    old.process.stop(claude.provider.shutdownGraceMs());
    const rt = claude.rt();
    rt.withdrawAll();
    // A turn the CLI started on its own after the idle check dies with the
    // process; nothing else would ever finish it.
    while (true) {
        const turn = rt.currentTurn();
        if (turn.isEmpty()) break;
        rt.abandonTurn(turn.slice(), .{ .kind = .closed, .message = "claude: the CLI process was restarted by rewind" });
    }
    const previous = old.translator;
    previous.stop();
    // The old process's background work dies with it; nothing else would
    // end its tasks and open calls.
    previous.endRunningTasks(.stopped, "the claude process restarted");
    crons.endAll(claude);
    var arena: std.heap.ArenaAllocator = .init(claude.gpa());
    defer arena.deinit();
    previous.endOpenItems(arena.allocator(), .cancelled, false, "") catch
        log.err("claude: out of memory: open items of the restarted process not completed", .{});
}

/// The --resume-session-at value that keeps a persisted session up to and
/// including `turn_id`.
pub fn forkPoint(provider: *Provider, a: Allocator, cfg: types.Config, session_id: []const u8, turn_id: []const u8, diag: ?*Diagnostics) errors.Error![]const u8 {
    const graph = try history.loadTranscript(provider, a, cfg, session_id, diag);
    return graph.forkPoint(a, turn_id, diag);
}

const log = std.log.scoped(.agent);
