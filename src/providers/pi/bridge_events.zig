//! The bridge channel of a Pi session: extension UI requests (bridge calls
//! for host tools and the permission gate, dialogs, display updates), the
//! statuses the bridge reports, the bridge's control command, and answers
//! to the requests these raise.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const kit = agent.providerkit;
const json = agent.json;
const JsonView = json.JsonView;
const RawJson = json.RawJson;
const Session = agent.Session;
const Id = agent.Id;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const eql = kit.eql;
const log = std.log.scoped(.agent);

const decode = @import("decode.zig");
const subagents = @import("subagents.zig");
const pi_session = @import("session.zig");
const PiSession = pi_session.PiSession;

/// The bridge command the host runs for rewinds, service tiers, and
/// subagent stops. The bridge registers it after its tool gate, so its
/// presence also shows the gate is in place.
pub const control_command = "agent-cli-control";

/// A control command waiting for the bridge's answer.
pub const ControlSlot = struct {
    nonce: Id,
    done: bool = false,
    ok: bool = false,
    cancelled: bool = false,
    /// Owned by the session's allocator.
    err: []const u8 = "",
};

/// The bridge's answer to a control command.
pub const ControlAnswer = struct { ok: bool, cancelled: bool, err: []const u8 };

/// Runs the bridge's control command with the fields of `fields` and
/// returns the bridge's answer, with the error text in `a`. Pi runs
/// extension commands at once, even during a run, and answers "handled"
/// after the command finished; the bridge's answer arrives before that
/// response. Gives up after `timeout_ms` when positive. Needs the loaded
/// bridge: without it Pi would send the command to the model as a prompt.
pub fn runControl(pi: *PiSession, a: Allocator, fields: anytype, timeout_ms: i64, diag: ?*Diagnostics) Error!ControlAnswer {
    if (pi.token.len == 0 or !pi.bridge_loaded.load(.acquire))
        return errors.fail(diag, .unsupported, "pi: the bridge extension is not loaded", .{});
    const nonce = pi.env().uuid();
    var payload: json.ObjectBuilder = .init(a);
    try payload.str("token", pi.token);
    try payload.str("nonce", nonce.slice());
    try payload.putAll((try json.toValue(a, fields)).object);
    var slot: ControlSlot = .{ .nonce = nonce };
    {
        pi.lock();
        defer pi.unlock();
        try pi.controls.append(pi.gpa, &slot);
    }
    defer {
        pi.lock();
        for (pi.controls.items, 0..) |x, i| if (x == &slot) {
            _ = pi.controls.swapRemove(i);
            break;
        };
        pi.unlock();
        pi.gpa.free(slot.err);
    }
    const message = try std.fmt.allocPrint(a, "/{s} {s}", .{ control_command, try json.encodeValue(a, payload.value()) });
    // "steer" lets Pi take the command while a run streams.
    const data = try pi.commandTimeout(a, "prompt", .{ .message = message, .streamingBehavior = "steer" }, timeout_ms, diag);
    pi.lock();
    const answer = slot;
    pi.unlock();
    if (!answer.done) return errors.fail(diag, .protocol, "pi: the bridge did not answer the control command (disposition \"{s}\")", .{data.str("disposition")});
    return .{ .ok = answer.ok, .cancelled = answer.cancelled, .err = try a.dupe(u8, answer.err) };
}

/// The extension UI methods Pi sends; `other` stands for the rest.
const UiMethod = enum { input, setStatus, notify, select, confirm, editor, other };

/// Handles extension UI requests: bridge calls, dialogs, and
/// fire-and-forget display updates. Runs on the reader task.
pub fn extensionUi(pi: *PiSession, a: Allocator, request: JsonView, line: []const u8) !void {
    const raw: RawJson = .of(line);
    const method = std.meta.stringToEnum(UiMethod, request.str("method")) orelse .other;
    if (pi.token.len > 0) switch (method) {
        .input => if (eql(request.str("title"), pi.token)) {
            const call = JsonView.parseBytes(a, request.str("placeholder"));
            if (eql(call.str("kind"), "user")) return userEntryCall(pi, a, request.str("id"), call);
            return startBridgeCall(pi, request, line);
        },
        .setStatus => if (try bridgeStatus(pi, a, request, raw)) return,
        else => {},
    };
    switch (method) {
        .notify => {
            const level = std.meta.stringToEnum(enum { warning, @"error" }, request.str("notifyType"));
            pi.rt().emit(.{ .raw = raw, .payload = .{ .notice = .{
                .level = if (level) |l| switch (l) {
                    .warning => .warning,
                    .@"error" => .@"error",
                } else .info,
                .code = types.notice_code.extension,
                .message = request.str("message"),
            } } });
        },
        .select, .confirm, .input, .editor => try askUser(pi, a, request, method, raw),
        .setStatus, .other => {
            const data = try RawJson.encode(a, .{ .method = request.str("method"), .fields = raw });
            pi.rt().emit(.{ .raw = raw, .payload = .{ .native = .{ .name = "pi/ui_update", .data = data } } });
        },
    }
}

/// Runs a bridge call (a host tool or a permission check) as a worker,
/// since it waits for the host.
fn startBridgeCall(pi: *PiSession, request: JsonView, line: []const u8) !void {
    const id = request.str("id");
    const job = try BridgeJob.create(pi.gpa, .{ .id = id, .payload = request.str("placeholder"), .line = line });
    if (!pi.spawn(bridgeCall, .{job})) {
        job.destroy(pi.gpa);
        try pi.uiRespond(id, .{ .cancelled = true }, null);
    }
}

/// Answers the bridge's report of a user message's session entry with the
/// turn ID its input carried, which the bridge stores in the session. Runs
/// on the reader task, which owns the waiting user items. The answer is
/// never empty, since the bridge would wait for it.
fn userEntryCall(pi: *PiSession, a: Allocator, ui_id: []const u8, report: JsonView) void {
    const entry = report.str("entryId");
    const turn_id = pi.translator.userEntry(a, report) catch |e| blk: {
        log.err("pi: matching user entry {s} failed: {t}", .{ entry, e });
        break :blk "";
    };
    var diag: Diagnostics = .{};
    pi.bridgeReply(ui_id, .{ .turnId = turn_id }, &diag) catch |e|
        log.err("pi: answering user entry {s} failed: {s}", .{ entry, Diagnostics.of(&diag, e).message });
}

/// Handles a status the bridge set to report to the host: a subagent or
/// workflow event, pi-subagents' RPC, the active tools, or a control
/// answer.
/// Returns false for other statuses.
fn bridgeStatus(pi: *PiSession, a: Allocator, request: JsonView, raw: RawJson) !bool {
    const key = request.str("statusKey");
    const text = request.str("statusText");
    if (!std.mem.startsWith(u8, key, pi.token) or key.len <= pi.token.len or key[pi.token.len] != ':') return false;
    const BridgeStatus = enum { event, subagents, tools, control };
    switch (std.meta.stringToEnum(BridgeStatus, key[pi.token.len + 1 ..]) orelse return false) {
        .event => try subagents.busEvent(pi, a, text, raw),
        .subagents => pi.subagents_rpc.store(true, .release),
        .tools => try pi.setInfoField(true, .tools, try JsonView.parseBytes(a, text).strings(a)),
        .control => try controlAnswer(pi, a, text),
    }
    return true;
}

fn controlAnswer(pi: *PiSession, a: Allocator, text: []const u8) !void {
    const answer = JsonView.parseBytes(a, text);
    pi.lock();
    defer pi.unlock();
    for (pi.controls.items) |slot| if (slot.nonce.eql(answer.str("nonce")) and !slot.done) {
        slot.done = true;
        slot.ok = answer.flag("ok");
        slot.cancelled = answer.flag("cancelled");
        slot.err = try pi.gpa.dupe(u8, answer.str("error"));
    };
}

/// Asks the host a dialog question as a user input request.
fn askUser(pi: *PiSession, a: Allocator, request: JsonView, method: UiMethod, raw: RawJson) !void {
    const id = request.str("id");
    const title = request.str("title");
    var question: types.Question = .{ .id = "answer", .text = title, .header = title };
    switch (method) {
        .select => {
            const choices = request.get("options").items();
            const out = try a.alloc(types.QuestionOption, choices.len);
            for (choices, out) |choice, *option| option.* = .{ .label = JsonView.of(choice).string() };
            question.options = out;
        },
        .confirm => {
            question.text = std.mem.trim(u8, try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ title, request.str("message") }), " \t\r\n");
            question.options = &.{ .{ .label = "Yes" }, .{ .label = "No" } };
        },
        .input => question.placeholder = request.str("placeholder"),
        .editor => {
            question.multiline = true;
            question.default = request.str("prefill");
        },
        else => unreachable,
    }
    const answer_native = try RawJson.encode(a, NativeAnswer{ .k = "ui", .ui = id, .method = request.str("method") });
    pi.rt().request(.{ .user_input_request = .{ .id = id, .title = title, .questions = try a.dupe(types.Question, &.{question}) } }, raw, answer_native.bytes);
    const timeout = request.int("timeout");
    if (timeout > 0) {
        // Pi answers the dialog itself when its timeout expires. Without
        // a worker the request stays until it is answered.
        _ = pi.spawn(withdrawLater, .{ Id.of(id), timeout });
    }
}

fn withdrawLater(pi: *PiSession, id: Id, ms: i64) void {
    if (!kit.waitEvent(pi.io, &pi.stopped, ms)) pi.rt().withdrawRequest(id.slice());
}

/// Answers a bridge call. Runs as a worker; a failure is logged, since
/// the bridge then waits for an answer that never comes.
fn bridgeCall(pi: *PiSession, job: *BridgeJob) void {
    defer job.destroy(pi.gpa);
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{};
    const call = job.value;
    answerBridgeCall(pi, arena.allocator(), call.id, call.payload, call.line, &diag) catch |e|
        log.err("pi: answering bridge call {s} failed: {s}", .{ call.id, Diagnostics.of(&diag, e).message });
}

fn answerBridgeCall(pi: *PiSession, a: Allocator, ui_id: []const u8, payload: []const u8, line: []const u8, diag: ?*Diagnostics) Error!void {
    const request = JsonView.parseBytes(a, payload);
    const BridgeCall = enum { tool, permission };
    const kind = if (request.object() != null) std.meta.stringToEnum(BridgeCall, request.str("kind")) else null;
    switch (kind orelse return pi.uiRespond(ui_id, .{ .cancelled = true }, diag)) {
        .tool => {
            const tool_name = request.str("name");
            const result: types.ToolResult = for (pi.cfg.tools) |tool| {
                if (eql(tool.name, tool_name)) {
                    const session_id = pi.session.id(a) catch "";
                    break pi.session.callTool(a, .{ .id = request.str("id"), .name = tool_name, .arguments = request.get("arguments").raw(a) catch null, .session_id = session_id });
                }
            } else types.ToolResult.err(a, std.fmt.allocPrint(a, "unknown tool {s}", .{tool_name}) catch "unknown tool") catch .out_of_memory;
            return pi.bridgeReply(ui_id, try bridgeToolResult(a, result), diag);
        },
        .permission => return gate(pi, a, ui_id, request, .of(line), diag),
    }
}

/// Decides a tool call for the bridge, asking the host when the mode
/// requires it.
fn gate(pi: *PiSession, a: Allocator, ui_id: []const u8, request: JsonView, raw: RawJson, diag: ?*Diagnostics) Error!void {
    const tool = request.str("toolName");
    const call_id = request.str("toolCallId");
    const input = request.get("input");
    const command_text = input.str("command");
    const path = input.str("path");
    const grant = try decode.grantKey(a, tool, command_text, path);
    pi.lock();
    const mode = pi.mode;
    const configured = kit.contains(pi.cfg.allowed_tools, tool) or kit.contains(pi.approved_mcp, tool);
    const granted = pi.allowed.contains(grant);
    pi.unlock();
    // A read-only hint counts only from built-in extensions, such as MCP
    // servers and tool search; any other extension could claim it.
    var read_only = decode.isReadTool(tool) or (request.flag("readOnly") and std.mem.startsWith(u8, request.str("source"), "builtin:"));
    var host_approved = false;
    for (pi.cfg.tools) |host_tool| if (eql(host_tool.name, tool)) {
        host_approved = !host_tool.needs_approval;
        read_only = host_tool.read_only;
    };
    const pm = types.permission_mode;
    // The mode decides first, so no grant or allowed tool lifts the
    // refusals of read_only, plan, and dont_ask.
    if (pi_session.gatesNothing(mode) or read_only) return pi.bridgeReply(ui_id, .{ .allow = true }, diag);
    if (eql(mode, pm.read_only) or eql(mode, pm.plan))
        return gateDeny(pi, ui_id, call_id, try std.fmt.allocPrint(a, "{s} is not allowed in read-only mode", .{tool}), diag);
    if (eql(mode, pm.dont_ask)) {
        // Only the session's configuration pre-approves tools here.
        if (configured) return pi.bridgeReply(ui_id, .{ .allow = true }, diag);
        return gateDeny(pi, ui_id, call_id, try std.fmt.allocPrint(a, "{s} is not pre-approved", .{tool}), diag);
    }
    if (configured or granted or host_approved) return pi.bridgeReply(ui_id, .{ .allow = true }, diag);
    if (eql(mode, pm.accept_edits) and decode.isEditTool(tool)) return pi.bridgeReply(ui_id, .{ .allow = true }, diag);

    var kind: types.PermissionKind = .tool;
    var command_line: []const u8 = "";
    var changes: []const types.FileChange = &.{};
    if (eql(tool, "bash")) {
        kind = .command;
        command_line = command_text;
    } else if (decode.isEditTool(tool)) {
        kind = .file_change;
        changes = try a.dupe(types.FileChange, &.{.{ .path = path, .kind = .update }});
    }
    const title = try std.fmt.allocPrint(a, "Run {s}", .{if (command_line.len > 0) command_line else tool});
    const answer_native = try RawJson.encode(a, NativeAnswer{ .k = "gate", .ui = ui_id, .grant = grant, .call = call_id });
    pi.rt().request(.{ .permission_request = .{
        .id = ui_id,
        .kind = kind,
        .tool_name = tool,
        .tool_call_id = call_id,
        .input = try input.raw(a),
        .title = title,
        .command = command_line,
        .changes = changes,
        .decisions = &.{ .allow, .allow_session, .deny, .cancel },
    } }, raw, answer_native.bytes);
}

/// Refuses a tool call. The bridge blocks it with `reason`, which Pi
/// gives the model as the call's result.
fn gateDeny(pi: *PiSession, ui_id: []const u8, call_id: []const u8, reason: []const u8, diag: ?*Diagnostics) Error!void {
    {
        pi.lock();
        defer pi.unlock();
        try pi.denied.put(pi.gpa, call_id, {});
    }
    return pi.bridgeReply(ui_id, .{ .allow = false, .reason = reason }, diag);
}

/// Answers a pending request (the session vtable's `respond`).
pub fn respond(session: *Session, pending: *const agent.providerkit.Pending, response: types.Response, diag: ?*Diagnostics) Error!void {
    const pi = PiSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const answer = RawJson.of(pending.native).parse(NativeAnswer, a) catch return errors.fail(diag, .internal, "pi: bad request data", .{});
    switch (response) {
        .permission => |permission| {
            if (permission.native) |raw| return pi.bridgeReply(answer.ui, raw, diag);
            switch (permission.decision) {
                .deny, .cancel => {
                    // The reason reaches the model as the blocked call's
                    // result, so it needs no steer.
                    try gateDeny(pi, answer.ui, answer.call, if (permission.message.len > 0) permission.message else "The user denied this action.", diag);
                    if (permission.decision == .cancel and !pi.spawn(interruptWorker, .{}))
                        log.err("pi: cannot interrupt the turn after a cancelled request: the session is closing or no task could start", .{});
                    return;
                },
                .allow_session, .allow_always => {
                    pi.lock();
                    defer pi.unlock();
                    try pi.allowed.put(pi.gpa, answer.grant, {});
                },
                .allow => {},
            }
            return pi.bridgeReply(answer.ui, .{ .allow = true, .input = permission.updated_input }, diag);
        },
        .user_input => |user_input| {
            const answers: []const []const u8 = if (user_input.answers) |m| m.map.get("answer") orelse &.{} else &.{};
            if (user_input.cancelled or answers.len == 0) return pi.uiRespond(answer.ui, .{ .cancelled = true }, diag);
            if (eql(answer.method, "confirm")) return pi.uiRespond(answer.ui, .{ .confirmed = std.ascii.eqlIgnoreCase(answers[0], "yes") }, diag);
            return pi.uiRespond(answer.ui, .{ .value = try std.mem.join(a, "\n", answers) }, diag);
        },
        .elicitation => return errors.fail(diag, .invalid_answer, "pi: no elicitation requests", .{}),
        .native => return errors.fail(diag, .invalid_answer, "pi: no native requests", .{}),
    }
}

/// Interrupts the running turn after the user cancelled one of its
/// requests. Runs as a worker.
fn interruptWorker(pi: *PiSession) void {
    var diag: Diagnostics = .{};
    @import("input.zig").interruptTurn(pi, "", &diag) catch |e| log.err("pi: interrupting after a cancelled request failed: {s}", .{Diagnostics.of(&diag, e).message});
}

/// A host tool's result as the bridge reads it.
pub fn bridgeToolResult(a: Allocator, result: types.ToolResult) Allocator.Error!RawJson {
    const Content = struct { type: []const u8, text: ?[]const u8 = null, data: ?[]const u8 = null, mimeType: ?[]const u8 = null };
    const content = try a.alloc(Content, result.content.len);
    for (result.content, content) |part, *out| out.* = switch (part.type) {
        .text => .{ .type = "text", .text = part.text },
        .image => .{ .type = "image", .data = part.data, .mimeType = part.media_type },
    };
    return RawJson.encode(a, .{ .content = content, .isError = result.is_error, .structured = result.structured_content }) catch error.OutOfMemory;
}

/// A bridge call waiting for its worker: the request's ID, its payload, and
/// the line it came in.
const BridgeJob = kit.Owned(struct { id: []const u8, payload: []const u8, line: []const u8 });

/// What a request's answer needs, stored with the pending request.
const NativeAnswer = struct {
    k: []const u8,
    ui: []const u8,
    method: []const u8 = "",
    grant: []const u8 = "",
    call: []const u8 = "",
};
