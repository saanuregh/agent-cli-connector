//! App-server requests for one thread and its subagent threads: host tool
//! calls, approvals, questions, and elicitations become request events, and
//! their answers go back to Codex. State is guarded by the session lock.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const CodexSession = @import("session.zig").CodexSession;
const Allocator = std.mem.Allocator;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const Session = agent.Session;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Diagnostics = agent.Diagnostics;
const Value = std.json.Value;
const Error = errors.Error;
const eql = providerkit.eql;
const log = std.log.scoped(.agent);

fn lock(codex: *CodexSession) void {
    codex.mutex.lockUncancelable(codex.env.io);
}

fn unlock(codex: *CodexSession) void {
    codex.mutex.unlock(codex.env.io);
}

/// The app-server requests with a uniform meaning. Others become
/// `native_request` events.
const RequestMethod = enum {
    @"item/tool/call",
    @"item/commandExecution/requestApproval",
    @"item/fileChange/requestApproval",
    @"item/permissions/requestApproval",
    @"item/tool/requestUserInput",
    @"mcpServer/elicitation/request",
    applyPatchApproval,
    execCommandApproval,
};

/// The parts of a server request every request event carries.
const Request = struct {
    /// The JSON-RPC ID as written, for the reply.
    id: []const u8,
    /// The request ID events and answers use.
    key: []const u8,
    /// The subagent thread that asked, or "".
    subagent: []const u8,
    /// The provider data kept with the pending request.
    native: []const u8,
    raw: RawJson,
};

/// The provider data stored with a pending request: the native request ID,
/// method, and params.
pub fn nativeRequest(a: Allocator, id: []const u8, method: []const u8, params: Value) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"id\":{s},\"method\":{s},\"params\":{s}}}", .{ id, try agent.json.quoteString(a, method), try agent.json.encodeValue(a, params) });
}

/// Answers or defers an app-server request for this thread or one of its
/// subagent threads.
pub fn serverRequest(codex: *CodexSession, a: Allocator, id: []const u8, method: []const u8, params: JsonView, line: []const u8) void {
    serverRequestInner(codex, a, id, method, params, line) catch |e| {
        log.warn("codex: handling request {s} failed: {t}", .{ method, e });
        var diag: Diagnostics = .{};
        codex.client.replyError(a, id, -32603, @errorName(e), &diag) catch |reply_error|
            log.err("codex: refusing request {s} failed: {s}", .{ method, Diagnostics.of(&diag, reply_error).message });
    };
}

fn serverRequestInner(codex: *CodexSession, a: Allocator, id: []const u8, method: []const u8, params: JsonView, line: []const u8) !void {
    const thread = decode.threadOf(params);
    const request: Request = .{
        .id = id,
        .key = decode.requestKey(a, JsonView.parseBytes(a, id)),
        .subagent = if (thread.len > 0 and !codex.threadId().eql(thread)) thread else "",
        .native = try nativeRequest(a, id, method, params.v orelse .null),
        .raw = RawJson.of(line),
    };
    const known = std.meta.stringToEnum(RequestMethod, method) orelse return codex.rt().request(.{ .native_request = .{
        .id = request.key,
        .method = method,
        .params = try params.raw(a),
        .subagent_id = request.subagent,
    } }, request.raw, request.native);
    switch (known) {
        .@"item/tool/call" => try toolCall(codex, a, request, params),
        .@"item/commandExecution/requestApproval" => try commandApproval(codex, a, request, params),
        .@"item/fileChange/requestApproval" => try fileChangeApproval(codex, a, request, params),
        .@"item/permissions/requestApproval" => codex.rt().request(.{ .permission_request = .{
            .id = request.key,
            .kind = .grant,
            .tool_name = "permissions",
            .tool_call_id = params.str("itemId"),
            .input = try params.get("permissions").raw(a),
            .cwd = params.str("cwd"),
            .reason = params.str("reason"),
            .title = "Grant additional permissions",
            .decisions = &.{ .allow, .allow_session, .deny },
            .subagent_id = request.subagent,
        } }, request.raw, request.native),
        .@"item/tool/requestUserInput" => try userInputRequest(codex, a, request, params),
        .@"mcpServer/elicitation/request" => codex.rt().request(.{ .elicitation_request = .{
            .id = request.key,
            .server = params.str("serverName"),
            .message = providerkit.firstOf(&.{ params.str("message"), params.str("description") }),
            .mode = if (eql(params.str("mode"), "url")) .url else .form,
            .schema = try params.get("requestedSchema").raw(a),
            .url = params.str("url"),
            .elicitation_id = params.str("elicitationId"),
            .mcp_meta = try params.get("_meta").raw(a),
            .subagent_id = request.subagent,
        } }, request.raw, request.native),
        .applyPatchApproval, .execCommandApproval => try legacyApproval(codex, a, request, known == .applyPatchApproval, method, params),
    }
}

/// Every decision, for requests that do not list the ones they accept.
const all_decisions: []const types.PermissionDecision = &.{ .allow, .allow_session, .deny, .cancel };

/// Runs a host tool call as a session task, because the host's handler may
/// block.
fn toolCall(codex: *CodexSession, a: Allocator, request: Request, params: JsonView) !void {
    const tool = params.str("tool");
    const known = for (codex.cfg.tools) |defined| {
        if (eql(defined.name, tool)) break true;
    } else false;
    if (!known) {
        const text = try std.fmt.allocPrint(a, "unknown tool {s}", .{tool});
        return codex.client.reply(a, request.id, try toolResult(a, try types.ToolResult.err(a, text), false), null);
    }
    const job = try ToolJob.create(codex.env.gpa, request.id, params.str("callId"), tool, try params.get("arguments").raw(a));
    job.structured = eql(params.str("supportedResultFormat"), "structuredContent");
    codex.rt().spawn(ToolJob.run, .{ job, codex }) catch |e| {
        job.destroy();
        return e;
    };
}

fn commandApproval(codex: *CodexSession, a: Allocator, request: Request, params: JsonView) !void {
    const command = params.str("command");
    codex.rt().request(.{ .permission_request = .{
        .id = request.key,
        .kind = .command,
        .tool_name = "commandExecution",
        .tool_call_id = params.str("itemId"),
        .input = try params.raw(a),
        .command = command,
        .cwd = params.str("cwd"),
        .reason = params.str("reason"),
        .title = try std.fmt.allocPrint(a, "Run {s}", .{command}),
        .decisions = try commandDecisions(a, params.get("availableDecisions"), isHumanCommand(params)),
        .subagent_id = request.subagent,
    } }, request.raw, request.native);
}

fn fileChangeApproval(codex: *CodexSession, a: Allocator, request: Request, params: JsonView) !void {
    const item_id = params.str("itemId");
    var changes: []const types.FileChange = &.{};
    lock(codex);
    if (codex.translator.items.get(.of(item_id))) |stored| if (stored.value.tool) |call| {
        changes = agent.providerkit.clone([]const types.FileChange, a, call.changes) catch &.{};
    };
    if (request.subagent.len > 0) if (codex.translator.child_running.get(.of(request.subagent))) |list| for (list.items) |stored| {
        if (eql(stored.value.id, item_id)) if (stored.value.tool) |call| {
            changes = agent.providerkit.clone([]const types.FileChange, a, call.changes) catch &.{};
        };
    };
    unlock(codex);
    codex.rt().request(.{ .permission_request = .{
        .id = request.key,
        .kind = .file_change,
        .tool_name = "fileChange",
        .tool_call_id = item_id,
        .input = try params.raw(a),
        .reason = params.str("reason"),
        .title = "Apply file changes",
        .changes = changes,
        .paths = if (params.has("grantRoot")) try a.dupe([]const u8, &.{params.str("grantRoot")}) else &.{},
        .decisions = all_decisions,
        .subagent_id = request.subagent,
    } }, request.raw, request.native);
}

fn userInputRequest(codex: *CodexSession, a: Allocator, request: Request, params: JsonView) !void {
    var questions: std.ArrayList(types.Question) = .empty;
    for (params.get("questions").items()) |question_value| {
        const question = JsonView.of(question_value);
        var choices: std.ArrayList(types.QuestionOption) = .empty;
        for (question.get("options").items()) |option_value| {
            const option = JsonView.of(option_value);
            try choices.append(a, .{ .label = option.str("label"), .description = option.str("description") });
        }
        try questions.append(a, .{
            .id = question.str("id"),
            .header = question.str("header"),
            .text = question.str("question"),
            .options = choices.items,
            .allow_other = question.flag("isOther"),
            .secret = question.flag("isSecret"),
        });
    }
    codex.rt().request(.{ .user_input_request = .{ .id = request.key, .questions = questions.items, .tool_call_id = params.str("itemId"), .subagent_id = request.subagent } }, request.raw, request.native);
}

/// applyPatchApproval and execCommandApproval, the older approval requests.
fn legacyApproval(codex: *CodexSession, a: Allocator, request: Request, patch: bool, method: []const u8, params: JsonView) !void {
    const command = try std.mem.join(a, " ", try params.get("command").strings(a));
    codex.rt().request(.{ .permission_request = .{
        .id = request.key,
        .kind = if (patch) .file_change else .command,
        .tool_name = method,
        .tool_call_id = params.str("callId"),
        .input = try params.raw(a),
        .command = command,
        .cwd = params.str("cwd"),
        .reason = params.str("reason"),
        .paths = if (params.has("grantRoot")) try a.dupe([]const u8, &.{params.str("grantRoot")}) else &.{},
        .decisions = all_decisions,
        .subagent_id = request.subagent,
    } }, request.raw, request.native);
}

/// A host tool call, run as a session task because the host's handler may
/// block.
const ToolJob = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    call_id: []const u8,
    tool: []const u8,
    arguments: ?RawJson,
    /// The call accepts a structuredContent reply.
    structured: bool = false,

    fn create(gpa: Allocator, id: []const u8, call_id: []const u8, tool: []const u8, arguments: ?RawJson) !*ToolJob {
        const job = try gpa.create(ToolJob);
        job.arena = .init(gpa);
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.id = try a.dupe(u8, id);
        job.call_id = try a.dupe(u8, call_id);
        job.tool = try a.dupe(u8, tool);
        job.arguments = if (arguments) |raw| RawJson.of(try a.dupe(u8, raw.bytes)) else null;
        return job;
    }

    fn destroy(job: *ToolJob) void {
        const gpa = job.arena.child_allocator;
        job.arena.deinit();
        gpa.destroy(job);
    }

    fn run(job: *ToolJob, codex: *CodexSession) void {
        defer job.destroy();
        const a = job.arena.allocator();
        const session_id = a.dupe(u8, codex.threadId().slice()) catch "";
        const result = codex.session.callTool(a, .{ .id = job.call_id, .name = job.tool, .arguments = job.arguments, .session_id = session_id });
        var diag: Diagnostics = .{};
        const value = toolResult(a, result, job.structured) catch {
            codex.client.replyError(a, job.id, -32603, "out of memory", &diag) catch |e|
                log.err("codex: answering tool call {s} failed: {s}", .{ job.call_id, Diagnostics.of(&diag, e).message });
            return;
        };
        codex.client.reply(a, job.id, value, &diag) catch |e|
            log.err("codex: answering tool call {s} failed: {s}", .{ job.call_id, Diagnostics.of(&diag, e).message });
    }
};

/// The reply to a host tool call: the structured content when the call
/// accepts it and a successful result has some, else content items.
fn toolResult(a: Allocator, result: types.ToolResult, structured: bool) !Value {
    if (structured and !result.is_error) if (agent.json.valueOf(a, result.structured_content)) |content| {
        return agent.json.toValue(a, .{ .structuredContent = content, .success = true });
    };
    var items: std.json.Array = .init(a);
    for (result.content) |content| try items.append(switch (content.type) {
        .image => try agent.json.toValue(a, .{
            .type = "inputImage",
            .imageUrl = try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ content.media_type, content.data }),
        }),
        .text => try agent.json.toValue(a, .{ .type = "inputText", .text = content.text }),
    });
    if (items.items.len == 0) try items.append(try agent.json.toValue(a, .{ .type = "inputText", .text = "" }));
    return agent.json.toValue(a, .{ .contentItems = Value{ .array = items }, .success = !result.is_error });
}

/// The name of a string or single-key object decision.
fn decisionName(value: Value) []const u8 {
    return switch (value) {
        .string => |s| s,
        .object => |object| if (object.count() > 0) object.keys()[0] else "",
        else => "",
    };
}

/// The command decisions Codex offers.
const CommandDecision = enum { accept, acceptForSession, acceptWithExecpolicyAmendment, decline, cancel };

/// The decisions a human-command checkpoint accepts.
const human_decisions: []const types.PermissionDecision = &.{ .allow, .deny, .cancel };

/// A managed checkpoint that needs a fresh human decision: only accept,
/// decline, and cancel are valid answers.
fn isHumanCommand(params: JsonView) bool {
    return eql(params.str("kind"), "humanCommand");
}

fn commandDecisions(a: Allocator, available: JsonView, human: bool) ![]const types.PermissionDecision {
    if (available.len() == 0) return if (human) human_decisions else all_decisions;
    var out: std.ArrayList(types.PermissionDecision) = .empty;
    for (available.items()) |value| {
        const decision = std.meta.stringToEnum(CommandDecision, decisionName(value)) orelse continue;
        if (human and decision != .accept and decision != .decline and decision != .cancel) continue;
        try out.append(a, switch (decision) {
            .accept => .allow,
            .acceptForSession => .allow_session,
            .acceptWithExecpolicyAmendment => .allow_always,
            .decline => .deny,
            .cancel => .cancel,
        });
    }
    return out.items;
}

/// Whether the server offered decision `want`; a request that lists none
/// offers all.
fn offered(available: JsonView, want: []const u8) bool {
    if (available.len() == 0) return true;
    for (available.items()) |value| if (eql(decisionName(value), want)) return true;
    return false;
}

/// The native decision for a uniform answer, falling back to the closest
/// decision the server offered.
fn commandDecision(a: Allocator, response: types.PermissionResponse, available: JsonView, amendment: JsonView) !Value {
    switch (response.decision) {
        .allow_always => if (offered(available, "acceptWithExecpolicyAmendment") and !amendment.isNull()) {
            return agent.json.toValue(a, .{ .acceptWithExecpolicyAmendment = .{ .execpolicy_amendment = amendment.v.? } });
        } else return .{ .string = if (offered(available, "acceptForSession")) "acceptForSession" else "accept" },
        .allow_session => return .{ .string = if (offered(available, "acceptForSession")) "acceptForSession" else "accept" },
        .deny => return .{ .string = if (offered(available, "decline")) "decline" else "cancel" },
        .cancel => return .{ .string = "cancel" },
        .allow => return .{ .string = "accept" },
    }
}

/// Grants everything requested, dropping null members the response type
/// does not accept.
fn grantedPermissions(a: Allocator, requested: JsonView) !Value {
    var out: ObjectBuilder = .init(a);
    if (requested.object()) |object| {
        for (object.keys(), object.values()) |key, value| if (value != .null) try out.put(key, value);
    }
    return out.value();
}

/// Answers a pending request natively.
pub fn respond(session: *Session, pending: *const agent.providerkit.Pending, response: types.Response, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const native = JsonView.parseBytes(a, pending.native);
    const method = native.str("method");
    const params = native.get("params");
    const id = if (native.get("id").v) |value| try agent.json.encodeValue(a, value) else "null";

    if (eql(method, "async") and response == .user_input) return answerAsync(codex, a, pending, params, response.user_input, diag);

    const result: Value = switch (response) {
        .permission => |answer| try permissionResult(a, method, params, answer, diag),
        .user_input => |answer| blk: {
            var answers: ObjectBuilder = .init(a);
            if (!answer.cancelled) if (answer.answers) |map| for (map.map.keys(), map.map.values()) |question_id, values| {
                try answers.put(question_id, try agent.json.toValue(a, .{ .answers = values }));
            };
            break :blk try agent.json.toValue(a, .{ .answers = answers.value() });
        },
        .elicitation => |answer| blk: {
            var out: ObjectBuilder = .init(a);
            try out.str("action", @tagName(answer.action));
            try out.put("content", agent.json.valueOf(a, answer.content) orelse .null);
            try out.put("_meta", agent.json.valueOf(a, answer.mcp_meta) orelse .null);
            break :blk out.value();
        },
        .native => |answer| {
            if (answer.@"error") |failure| return codex.client.replyError(a, id, failure.code, failure.message, diag);
            const value: Value = if (answer.result) |raw|
                agent.json.valueOf(a, raw) orelse return errors.fail(diag, .invalid_answer, "codex: the native result is not JSON", .{})
            else
                .null;
            return codex.client.reply(a, id, value, diag);
        },
    };
    return codex.client.reply(a, id, result, diag);
}

fn permissionResult(a: Allocator, method: []const u8, params: JsonView, answer: types.PermissionResponse, diag: ?*Diagnostics) Error!Value {
    if (answer.updated_input != null and answer.native == null and (answer.decision == .allow or answer.decision == .allow_session or answer.decision == .allow_always))
        return errors.unsupported(diag, @import("root.zig").name, "permission response updated_input");
    const native = agent.json.valueOf(a, answer.native);
    var out: ObjectBuilder = .init(a);
    // Requests this library does not know are answered like the older
    // approval requests.
    switch (std.meta.stringToEnum(RequestMethod, method) orelse .execCommandApproval) {
        .@"item/commandExecution/requestApproval" => {
            try out.put("decision", native orelse try commandDecision(a, answer, params.get("availableDecisions"), params.get("proposedExecpolicyAmendment")));
        },
        .@"item/fileChange/requestApproval" => try out.put("decision", native orelse .{ .string = switch (answer.decision) {
            .allow => "accept",
            .allow_session, .allow_always => "acceptForSession",
            .deny => "decline",
            .cancel => "cancel",
        } }),
        .@"item/permissions/requestApproval" => {
            if (native) |value| return value;
            const granted = answer.decision != .deny and answer.decision != .cancel;
            try out.put("permissions", if (granted) try grantedPermissions(a, params.get("permissions")) else .{ .object = .empty });
            try out.str("scope", if (answer.decision == .allow_session or answer.decision == .allow_always) "session" else "turn");
        },
        else => {
            const decision: Value = native orelse switch (answer.decision) {
                .allow => .{ .string = "approved" },
                .allow_session, .allow_always => .{ .string = "approved_for_session" },
                .cancel => .{ .string = "abort" },
                .deny => try agent.json.toValue(a, .{ .denied = .{ .rejection = providerkit.firstOf(&.{ answer.message, "The user denied this action." }) } }),
            };
            try out.put("decision", decision);
        },
    }
    return out.value();
}

/// Sends the answer to an asynchronous question: steered into the running
/// turn when there is one, otherwise, or when Codex refuses the steer, as
/// the next turn.
fn answerAsync(codex: *CodexSession, a: Allocator, pending: *const agent.providerkit.Pending, params: JsonView, response: types.UserInputResponse, diag: ?*Diagnostics) Error!void {
    lock(codex);
    _ = codex.translator.async_turns.orderedRemove(pending.id);
    unlock(codex);
    if (response.cancelled) return;
    const titles = params.get("questions").items();
    var lines: std.ArrayList([]const u8) = .empty;
    for (titles, 0..) |title, i| {
        const key = try std.fmt.allocPrint(a, "{d}", .{i});
        const values = if (response.answers) |map| map.map.get(key) orelse &.{} else &.{};
        const answer = try std.mem.join(a, ", ", values);
        if (answer.len == 0) continue;
        try lines.append(a, if (titles.len == 1) answer else try std.fmt.allocPrint(a, "{s}\n{s}", .{ JsonView.of(title).string(), answer }));
    }
    if (lines.items.len == 0) return;
    const text = try std.mem.join(a, "\n\n", lines.items);
    const turn_id = codex.env.uuid();
    const active, const starting = codex.rt().runningTurn();
    if (!active.isEmpty() and !starting) {
        codex.submit(.{ .text = text, .delivery = .steer }, turn_id.slice(), diag) catch |e| {
            if (e != error.SteerRejected) return e;
            return codex.submit(.{ .text = text }, codex.env.uuid().slice(), diag);
        };
        return;
    }
    return codex.submit(.{ .text = text }, turn_id.slice(), diag);
}

test "answer wire shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try toolResult(a, .{ .content = &.{ .{ .text = "t" }, .{ .type = .image, .media_type = "image/png", .data = "QQ==" } }, .is_error = true }, false);
    try std.testing.expectEqualStrings(
        \\{"contentItems":[{"type":"inputText","text":"t"},{"type":"inputImage","imageUrl":"data:image/png;base64,QQ=="}],"success":false}
    , try agent.json.encodeValue(a, result));
    const empty = try toolResult(a, .{}, false);
    try std.testing.expectEqualStrings(
        \\{"contentItems":[{"type":"inputText","text":""}],"success":true}
    , try agent.json.encodeValue(a, empty));
    const denied = try permissionResult(a, "execCommandApproval", JsonView.empty, .{ .decision = .deny }, null);
    try std.testing.expectEqualStrings(
        \\{"decision":{"denied":{"rejection":"The user denied this action."}}}
    , try agent.json.encodeValue(a, denied));
    const params = JsonView.parseBytes(a,
        \\{"proposedExecpolicyAmendment":["git","status"]}
    );
    const amended = try permissionResult(a, "item/commandExecution/requestApproval", params, .{ .decision = .allow_always }, null);
    try std.testing.expectEqualStrings(
        \\{"decision":{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["git","status"]}}}
    , try agent.json.encodeValue(a, amended));
    try std.testing.expectEqualStrings(
        \\{"id":7,"method":"a\"b","params":{"x":1}}
    , try nativeRequest(a, "7", "a\"b", agent.json.parseValue(a, "{\"x\":1}").?));
}
