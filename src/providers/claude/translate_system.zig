//! Maps the CLI's system messages: session start and status, compaction,
//! notices, tasks, hooks, and session info changes. It runs on the reader
//! task.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const clone = agent.providerkit.clone;
const kit = agent.providerkit;
const eql = kit.eql;
const firstOf = kit.firstOf;

const decode = @import("decode.zig");
const control = @import("control.zig");
const history = @import("history.zig");
const permissions = @import("permissions.zig");
const translate = @import("translate.zig");
const Translator = translate.Translator;
const Meta = translate.Meta;
const log = std.log.scoped(.agent);

/// From this Claude Code version a resumed session's result totals continue
/// from the cost its transcript saved (t3code's
/// CLAUDE_RESUME_RESTORES_MODEL_LEDGER_VERSION).
const resume_restores_cost_version = "2.1.280";

/// The system message subtypes the translator maps; others become
/// native events.
const SystemSubtype = enum {
    init,
    status,
    compact_boundary,
    api_retry,
    model_refusal_fallback,
    model_refusal_no_fallback,
    informational,
    elicitation_complete,
    plugin_install,
    session_state_changed,
    notification,
    permission_denied,
    task_started,
    task_progress,
    task_updated,
    task_notification,
    commands_changed,
    hook_started,
    hook_progress,
    hook_response,
    local_command_output,
    background_tasks_changed,
    session_title_changed,
    session_writes_lost,
};

/// Maps a system message.
pub fn handle(translator: *Translator, a: Allocator, message: JsonView, line: []const u8) !void {
    const meta: Meta = .{ .raw = RawJson.of(line) };
    const subtype = std.meta.stringToEnum(SystemSubtype, message.str("subtype")) orelse return translator.raw(a, message, line);
    switch (subtype) {
        .init => try systemInit(translator, a, message, meta),
        .status => try systemStatus(translator, a, message, meta),
        .compact_boundary => {
            const compact = message.get("compact_metadata");
            translator.compacting = false;
            if (compact.int("post_tokens") > 0) translator.context_tokens = compact.int("post_tokens");
            translator.emit(meta, .{ .compaction = .{ .done = true, .trigger = compact.str("trigger"), .tokens_before = compact.int("pre_tokens"), .tokens_after = compact.int("post_tokens") } });
            // The item announced when compaction started keeps its ID; the
            // boundary's UUID finds it for rewind.
            const id = if (translator.compaction_item.len > 0) try a.dupe(u8, translator.compaction_item) else message.str("uuid");
            try translate.setString(translator.gpa, &translator.compaction_item, "");
            translator.remember(message.str("uuid"), id);
            translator.emit(meta, .{ .item_completed = .{ .item = .{ .id = id, .kind = .compaction, .status = .completed, .text = compact.str("trigger"), .raw = RawJson.of(line) } } });
        },
        .api_retry => {
            var notice_text: []const u8 = message.str("error");
            var http: u32 = 0;
            if (!message.get("error_status").isNull()) {
                http = message.uint32("error_status");
                notice_text = try std.fmt.allocPrint(a, "{s} (HTTP {d})", .{ message.str("error"), http });
            }
            translator.emit(meta, .{ .retry = .{
                .attempt = message.uint32("attempt"),
                .max_attempts = message.uint32("max_retries"),
                .delay_ms = message.int("retry_delay_ms"),
                .code = message.str("error"),
                .http_status = http,
                .message = notice_text,
            } });
        },
        .model_refusal_fallback => {
            try translator.retract(a, message.get("retracted_message_uuids").items(), meta);
            translator.emit(meta, .{ .notice = .{ .level = .warning, .code = "model_refusal_fallback", .message = message.str("content") } });
            const scope = message.str("scope");
            const fallback = message.str("fallback_model");
            if ((scope.len == 0 or eql(scope, "session")) and fallback.len > 0) translator.claude.setInfoField("model", fallback);
        },
        .model_refusal_no_fallback => translator.emit(meta, .{ .notice = .{ .level = .@"error", .code = "model_refusal", .message = message.str("content") } }),
        .informational => {
            const level = message.str("level");
            const notice_level: types.NoticeLevel = if (eql(level, "warning") or eql(level, "suggestion")) .warning else .info;
            translator.emit(meta, .{ .notice = .{ .level = notice_level, .code = message.str("tag"), .message = message.str("content") } });
        },
        .elicitation_complete => try elicitationComplete(translator, a, message.str("mcp_server_name"), message.str("elicitation_id"), meta),
        .plugin_install => {
            if (eql(message.str("status"), "failed")) {
                const notice_text = try std.fmt.allocPrint(a, "{s}: {s}", .{ message.str("name"), message.str("error") });
                translator.emit(meta, .{ .notice = .{ .level = .@"error", .code = "plugin_install_failed", .message = if (message.str("name").len == 0) message.str("error") else notice_text } });
            }
            try translator.raw(a, message, line);
        },
        .session_state_changed => {
            const state = message.str("state");
            const session_status: ?types.SessionStatus = if (eql(state, "idle")) .idle else if (eql(state, "running")) .running else if (eql(state, "requires_action")) .waiting else null;
            if (session_status) |new_status| translator.emit(meta, .{ .status_changed = .{ .status = new_status } });
        },
        .notification => {
            const priority = message.str("priority");
            const notice_level: types.NoticeLevel = if (eql(priority, "high") or eql(priority, "immediate")) .warning else .info;
            translator.emit(meta, .{ .notice = .{ .level = notice_level, .code = message.str("key"), .message = message.str("text") } });
        },
        .permission_denied => {
            const id = message.str("tool_use_id");
            if (try translator.toolEntry(a, id)) |entry| {
                var declined = entry;
                declined.item.status = .declined;
                try translator.setTool(id, declined);
            }
            const fallback = try std.fmt.allocPrint(a, "{s} was denied", .{message.str("tool_name")});
            translator.emit(meta, .{ .notice = .{ .level = .warning, .code = "permission_denied", .message = firstOf(&.{ message.str("message"), message.str("decision_reason"), fallback }) } });
        },
        .task_started => try translator.handleTask(a, .started, message, meta),
        .task_progress => try translator.handleTask(a, .progress, message, meta),
        .task_updated => try translator.handleTask(a, .updated, message, meta),
        .task_notification => try translator.handleTask(a, .notification, message, meta),
        .commands_changed => translator.claude.setInfoField("commands", try control.slashCommands(a, message.get("commands"))),
        .hook_started, .hook_progress, .hook_response => {
            const output = firstOf(&.{ message.str("output"), message.str("stdout"), message.str("stderr") });
            translator.emit(meta, .{ .hook_run = .{
                .id = message.str("hook_id"),
                .event = message.str("hook_event"),
                .name = message.str("hook_name"),
                .done = subtype == .hook_response,
                .status = message.str("outcome"),
                .outcome = decode.hookOutcome(message.str("outcome"), message.get("exit_code")),
                .entries = if (output.len > 0) try a.dupe(types.HookEntry, &.{.{ .text = output }}) else &.{},
            } });
        },
        .local_command_output => translator.emit(meta, .{ .item_completed = .{ .item = .{ .id = message.str("uuid"), .kind = .assistant_message, .status = .completed, .text = message.str("content") } } }),
        .background_tasks_changed => translator.emit(meta, .{ .native = .{ .name = "claude/background_tasks_changed", .data = (try message.get("tasks").raw(a)) orelse RawJson.of("[]") } }),
        // A rename in the CLI, such as /rename.
        .session_title_changed => translator.claude.setInfoField("title", message.str("title")),
        .session_writes_lost => try writesLost(translator, a, message, meta),
    }
}

fn systemInit(translator: *Translator, a: Allocator, message: JsonView, meta: Meta) !void {
    for (message.get("user_message_uuids").items()) |id| if (id == .string) try translator.turnStarted(id.string, "", meta);
    try applyInit(translator, a, message);
    if (!translator.cost_seeded) {
        translator.cost_seeded = true;
        seedCost(translator, a, message.str("claude_code_version"));
    }
    // The CLI repeats plugin errors in every init message.
    const key = if (try message.get("plugin_errors").raw(a)) |errors_raw| errors_raw.bytes else "null";
    if (eql(key, translator.plugin_errors)) return;
    try translate.setString(translator.gpa, &translator.plugin_errors, key);
    for (message.get("plugin_errors").items()) |value| {
        const plugin_error = JsonView.of(value);
        const notice_text = try std.fmt.allocPrint(a, "{s}: {s}", .{ plugin_error.str("plugin"), firstOf(&.{ plugin_error.str("message"), plugin_error.str("type") }) });
        translator.emit(meta, .{ .notice = .{ .level = .warning, .code = "plugin_error", .message = notice_text } });
    }
}

fn systemStatus(translator: *Translator, a: Allocator, message: JsonView, meta: Meta) !void {
    const mode = message.str("permissionMode");
    if (mode.len > 0) {
        const info = try translator.claude.rt().sessionInfo(a);
        const uniform = permissions.sessionMode(info.permission_mode, mode);
        if (!eql(uniform, info.permission_mode)) translator.claude.setInfoField("permission_mode", uniform);
    }
    if (eql(message.get("status").string(), "compacting")) {
        // The CLI repeats the status while compaction runs.
        if (!translator.compacting) {
            translator.compacting = true;
            translator.emit(meta, .{ .compaction = .{} });
            // The boundary that ends compaction comes with its own UUID, so
            // the item gets one now.
            const id = translator.claude.env().uuid();
            try translate.setString(translator.gpa, &translator.compaction_item, id.slice());
            translator.emit(meta, .{ .item_started = .{ .item = .{ .id = id.slice(), .kind = .compaction, .status = .in_progress } } });
        }
        translator.emit(meta, .{ .status_changed = .{ .status = .compacting } });
    } else if (eql(message.str("compact_result"), "failed")) {
        translator.compacting = false;
        const compact_error = firstOf(&.{ message.str("compact_error"), "compaction failed" });
        translator.emit(meta, .{ .compaction = .{ .done = true, .@"error" = compact_error } });
        if (translator.compaction_item.len > 0) {
            const id = try a.dupe(u8, translator.compaction_item);
            try translate.setString(translator.gpa, &translator.compaction_item, "");
            translator.emit(meta, .{ .item_completed = .{ .item = .{ .id = id, .kind = .compaction, .status = .failed, .text = compact_error } } });
        }
    } else {
        translator.compacting = false;
    }
}

/// Settles the url-mode elicitation an MCP server reported complete: a
/// pending request is accepted on the user's behalf, since the user
/// finished it in the browser. Without one it is reported as a notice.
fn elicitationComplete(translator: *Translator, a: Allocator, server: []const u8, id: []const u8, meta: Meta) !void {
    const pending = try translator.claude.rt().pendingRequests(a);
    for (pending) |event| switch (event.payload) {
        .elicitation_request => |request| if (id.len > 0 and eql(request.elicitation_id, id) and (server.len == 0 or eql(request.server, server))) {
            // Answering writes to the CLI and never waits for its reply,
            // so it is safe on the reader task. A failed answer leaves
            // the completion to be reported as a notice.
            translator.claude.session.respond(request.id, .{ .elicitation = .{ .action = .accept } }, null) catch continue;
            return;
        },
        else => {},
    };
    const notice_text = if (server.len > 0) try std.fmt.allocPrint(a, "{s}: elicitation {s} completed", .{ server, id }) else try std.fmt.allocPrint(a, "elicitation {s} completed", .{id});
    translator.emit(meta, .{ .notice = .{ .level = .info, .code = "elicitation_complete", .message = notice_text } });
}

/// The session info an init message reports. Its encoding detects a
/// repeated init.
const InitInfo = struct {
    model: []const u8,
    mode: []const u8,
    cwd: []const u8,
    tools: ?[]const []const u8,
    servers: []const types.McpServerStatus,
    version: []const u8,
    effort: ?[]const u8,
    capabilities: ?[]const []const u8,

    fn apply(message_init: InitInfo, info: *types.SessionInfo, a: Allocator) Allocator.Error!void {
        const init = try clone(InitInfo, a, message_init);
        if (init.model.len > 0) info.model = init.model;
        if (init.mode.len > 0) info.permission_mode = permissions.sessionMode(info.permission_mode, init.mode);
        if (init.cwd.len > 0) info.cwd = init.cwd;
        if (init.version.len > 0) info.version = init.version;
        if (init.effort) |effort| info.effort = effort;
        if (init.capabilities) |capabilities| info.native_capabilities = capabilities;
        if (init.tools) |tools| info.tools = tools;
        info.mcp_servers = init.servers;
    }
};

fn applyInit(translator: *Translator, a: Allocator, message: JsonView) !void {
    const list = message.get("mcp_servers").items();
    const servers = try a.alloc(types.McpServerStatus, list.len);
    for (list, servers) |value, *server| server.* = .{ .name = JsonView.of(value).str("name"), .status = JsonView.of(value).str("status") };
    const init: InitInfo = .{
        .model = message.str("model"),
        .mode = message.str("permissionMode"),
        .cwd = message.str("cwd"),
        .tools = if (!message.has("tools")) null else try message.get("tools").strings(a),
        .servers = servers,
        .version = message.str("claude_code_version"),
        .effort = if (message.get("effort").isNull()) null else message.str("effort"),
        .capabilities = if (message.get("capabilities").isNull()) null else try message.get("capabilities").strings(a),
    };
    const key = try RawJson.encode(a, init);
    if (eql(key.bytes, translator.last_init)) return;
    try translate.setString(translator.gpa, &translator.last_init, key.bytes);
    translator.claude.rt().updateInfo(init, true, InitInfo.apply) catch
        log.err("claude: out of memory: session info update lost", .{});
}

/// Starts the cost baseline of a resumed session at the total its
/// transcript saved, which a CLI from `resume_restores_cost_version` on
/// continues from, so the first turn reports only its own cost. Without a
/// saved total the baseline stays at zero, as the CLI's does.
fn seedCost(translator: *Translator, a: Allocator, version: []const u8) void {
    if (version.len == 0 or kit.compareVersions(version, resume_restores_cost_version) < 0) return;
    const claude = translator.claude;
    const resumed = kit.storedSessionId(claude.cfg);
    if (resumed.len == 0) return;
    const total = history.savedCostUsd(claude.provider, a, claude.cfg, resumed) orelse return;
    const lock = translator.lockLookups();
    defer lock.unlock();
    translator.last_cost = total;
}

/// Warns that the CLI could not save part of the session, so a resume or
/// history may miss turns.
fn writesLost(translator: *Translator, a: Allocator, message: JsonView, meta: Meta) !void {
    const lost = try message.get("lost").strings(a);
    const what = if (kit.contains(lost, "transcript")) "the session transcript is incomplete" else "changes to ~/.claude.json were not saved";
    translator.emit(meta, .{ .notice = .{
        .level = .warning,
        .code = types.notice_code.session_writes_lost,
        .message = try std.fmt.allocPrint(a, "claude: {s} ({s})", .{ what, message.str("error_code") }),
        .data = try RawJson.encode(a, .{
            .error_code = message.str("error_code"),
            .lost = lost,
            .transcript_session_ids = try message.get("transcript_session_ids").strings(a),
        }),
    } });
}
