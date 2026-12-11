//! Permission prompts, AskUserQuestion, MCP elicitations, dialogs, and host
//! hook callbacks: CLI control requests that become host requests, and
//! their answers. Also maps permission mode names between the uniform and
//! Claude forms and sets the mode.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Value = std.json.Value;
const Session = agent.Session;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;
const eql = kit.eql;

const decode = @import("decode.zig");
const control = @import("control.zig");
const ClaudeSession = @import("session.zig").ClaudeSession;
const name = @import("root.zig").name;
const log = std.log.scoped(.agent);

/// The CLI capability that lets an AskUserQuestion answer say why a
/// question has no answer.
const unanswered_capability = "ask_user_question_unanswered_v1";

/// Turns a can_use_tool request into a permission request, or a user input
/// request for AskUserQuestion. `request_bytes` (the request body) is kept to
/// answer it.
pub fn handlePermission(claude: *ClaudeSession, a: Allocator, id: []const u8, request: JsonView, request_bytes: []const u8, line: []const u8) !void {
    const input = if (request.get("input").isNull()) JsonView.parseBytes(a, "{}") else request.get("input");
    const tool = request.str("tool_name");
    if (eql(tool, "AskUserQuestion")) return askUserQuestion(claude, a, id, request, input, request_bytes, line);

    var kind: types.PermissionKind = .tool;
    var command: []const u8 = "";
    var plan: []const u8 = "";
    var changes: []const types.FileChange = &.{};
    switch (decode.toolKind(tool, claude.toolServerName())) {
        .shell => {
            kind = .command;
            command = input.str("command");
        },
        .edit => {
            kind = .file_change;
            changes = try decode.editChanges(a, tool, input, .empty);
        },
        .plan => if (eql(tool, "ExitPlanMode")) {
            kind = .plan_approval;
            plan = input.str("plan");
        },
        else => {},
    }
    const paths: []const []const u8 = if (request.str("blocked_path").len > 0) try a.dupe([]const u8, &.{request.str("blocked_path")}) else &.{};
    // An unchecked call is allowed once at most: offersRules is false.
    const decisions: []const types.PermissionDecision = if (offersRules(request))
        &.{ .allow, .allow_session, .allow_always, .deny, .cancel }
    else
        &.{ .allow, .deny, .cancel };
    claude.rt().request(.{ .permission_request = .{
        .id = id,
        .kind = kind,
        .tool_name = tool,
        .tool_call_id = request.str("tool_use_id"),
        .input = try input.raw(a),
        .title = kit.firstOf(&.{ request.str("title"), request.str("display_name") }),
        .description = request.str("description"),
        .reason = request.str("decision_reason"),
        .command = command,
        .changes = changes,
        .paths = paths,
        .plan = plan,
        .decisions = decisions,
        .subagent_id = request.str("agent_id"),
        .unchecked = request.flag("auto_mode_unchecked"),
        .reason_kind = request.str("decision_reason_type"),
        .matched_rule = try ruleText(a, request.get("matched_ask_rule")),
        .needs_user = request.flag("requires_user_interaction"),
    } }, RawJson.of(line), request_bytes);
}

/// A matched permission rule as rule text, such as "Bash(ls:*)".
fn ruleText(a: Allocator, rule: JsonView) Allocator.Error![]const u8 {
    const content = rule.str("rule_content");
    if (content.len == 0) return rule.str("tool_name");
    return std.fmt.allocPrint(a, "{s}({s})", .{ rule.str("tool_name"), content });
}

/// Whether the request can be allowed with a rule: only the CLI's own
/// suggestions are scoped to this call, suppress_always_allow_rule forbids
/// rules, and the CLI drops rules sent for a call auto mode did not check.
fn offersRules(request: JsonView) bool {
    return request.get("permission_suggestions").len() > 0 and !request.flag("suppress_always_allow_rule") and !request.flag("auto_mode_unchecked");
}

/// Turns the AskUserQuestion tool's permission prompt into a user input
/// request. The answers go back as the tool's updated input.
fn askUserQuestion(claude: *ClaudeSession, a: Allocator, id: []const u8, request: JsonView, input: JsonView, request_bytes: []const u8, line: []const u8) !void {
    const question_values = input.get("questions").items();
    const questions = try a.alloc(types.Question, question_values.len);
    for (question_values, questions) |value, *question| {
        const native = JsonView.of(value);
        const option_values = native.get("options").items();
        const question_options = try a.alloc(types.QuestionOption, option_values.len);
        for (option_values, question_options) |option_value, *option| {
            const native_option = JsonView.of(option_value);
            option.* = .{ .label = native_option.str("label"), .description = native_option.str("description"), .preview = native_option.str("preview") };
        }
        question.* = .{
            .id = native.str("question"),
            .header = native.str("header"),
            .text = native.str("question"),
            .options = question_options,
            .multi_select = native.flag("multiSelect"),
            .allow_other = true,
        };
    }
    claude.rt().request(.{ .user_input_request = .{
        .id = id,
        .questions = questions,
        .tool_call_id = request.str("tool_use_id"),
        .subagent_id = request.str("agent_id"),
    } }, RawJson.of(line), request_bytes);
}

/// Turns an MCP elicitation into an elicitation request. The schema keeps
/// the raw JSON, so the server's property order survives.
pub fn handleElicitation(claude: *ClaudeSession, a: Allocator, id: []const u8, request: JsonView, line: []const u8) !void {
    claude.rt().request(.{ .elicitation_request = .{
        .id = id,
        .server = request.str("mcp_server_name"),
        .message = request.str("message"),
        .mode = if (std.mem.eql(u8, request.str("mode"), "url")) .url else .form,
        .schema = try request.get("requested_schema").raw(a),
        .url = request.str("url"),
        .elicitation_id = request.str("elicitation_id"),
        .title = kit.firstOf(&.{ request.str("title"), request.str("display_name") }),
        .description = request.str("description"),
    } }, RawJson.of(line), "");
}

/// Turns a request_user_dialog of a kind the host declared into a
/// `native_request` with method "request_user_dialog" and the CLI request
/// as params. A kind the host did not declare must stay unanswered: the CLI
/// discards an error answer, and "cancelled" would settle the dialog as
/// dismissed for a client that may be its renderer.
pub fn handleDialog(claude: *ClaudeSession, a: Allocator, id: []const u8, request: JsonView, request_bytes: []const u8, line: []const u8) !void {
    const kind = request.str("dialog_kind");
    if (!kit.contains(claude.opts.supported_dialog_kinds, kind)) {
        log.info("claude: dialog {s} of undeclared kind \"{s}\" left unanswered", .{ id, kind });
        return;
    }
    _ = a;
    claude.rt().request(.{ .native_request = .{
        .id = id,
        .method = types.request_method.request_user_dialog,
        .params = RawJson.of(request_bytes),
    } }, RawJson.of(line), request_bytes);
}

/// Turns a hook_callback for a host hook into a `native_request` with
/// method "hook_callback" and params {callback_id, input, tool_use_id}.
pub fn handleHostHook(claude: *ClaudeSession, a: Allocator, id: []const u8, request: JsonView, request_bytes: []const u8, line: []const u8) !void {
    var params: ObjectBuilder = .init(a);
    try params.str("callback_id", request.str("callback_id"));
    try params.put("input", request.get("input").v orelse ObjectBuilder.init(a).value());
    try params.strIf("tool_use_id", request.str("tool_use_id"));
    claude.rt().request(.{ .native_request = .{
        .id = id,
        .method = types.request_method.hook_callback,
        .params = try params.toRaw(),
        .subagent_id = request.get("input").str("agent_id"),
    } }, RawJson.of(line), request_bytes);
}

/// Answers a pending request natively (`agent.providerkit.SessionVTable.respond`).
pub fn respond(s: *Session, pending: *const agent.providerkit.Pending, response: types.Response, diag: ?*Diagnostics) errors.Error!void {
    const claude = ClaudeSession.of(s);
    var arena: std.heap.ArenaAllocator = .init(claude.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const request = JsonView.parseBytes(a, if (pending.native.len > 0) pending.native else "{}");
    const payload: []const u8 = switch (response) {
        .permission => |answer| try permissionResult(a, request, answer),
        .user_input => |answer| blk: {
            const info = try claude.rt().sessionInfo(a);
            break :blk try questionAnswer(a, request, answer, kit.contains(info.native_capabilities, unanswered_capability));
        },
        .elicitation => |answer| blk: {
            var out: ObjectBuilder = .init(a);
            try out.str("action", @tagName(answer.action));
            if (answer.content) |content| try out.put("content", agent.json.valueOf(a, content) orelse .null);
            break :blk try agent.json.encodeValue(a, out.value());
        },
        // A host hook's answer is its output; an error is a hook failure,
        // which the CLI handles as the hook's onFailure says.
        .native => |answer| if (eql(request.str("subtype"), "hook_callback")) blk: {
            if (answer.@"error") |e| return control.respond(claude, a, pending.id.slice(), null, kit.firstOf(&.{ e.message, "hook failed" }), diag);
            break :blk if (answer.result) |result| result.bytes else "{}";
        } else
        // A dialog. The CLI discards an error answer and the dialog would
        // hang, so an error or an empty answer cancels it.
        if (answer.@"error" == null and answer.result != null) answer.result.?.bytes else "{\"behavior\":\"cancelled\"}",
    };
    return control.respond(claude, a, pending.id.slice(), payload, null, diag);
}

/// The native answer to a permission request. allow_session and
/// allow_always without rules to offer allow the one call, because a rule
/// made up here would allow every call of the tool. An automatic answer is
/// classified "config": no person answered.
fn permissionResult(a: Allocator, request: JsonView, answer: types.PermissionResponse) Allocator.Error![]const u8 {
    if (answer.native) |native| return native.bytes;
    var out: ObjectBuilder = .init(a);
    const tool_use_id = request.str("tool_use_id");
    switch (answer.decision) {
        .allow, .allow_session, .allow_always => {
            try out.str("behavior", "allow");
            const input: Value = if (answer.updated_input) |updated|
                agent.json.valueOf(a, updated) orelse .null
            else if (request.get("input").isNull())
                ObjectBuilder.init(a).value()
            else
                request.get("input").v.?;
            try out.put("updatedInput", input);
            try out.strIf("toolUseID", tool_use_id);
            var classification: []const u8 = "user_temporary";
            if (offersRules(request) and answer.decision != .allow) {
                classification = "user_permanent";
                const suggestions = request.get("permission_suggestions").v.?;
                if (answer.decision == .allow_session) {
                    var list: std.json.Array = .init(a);
                    for (suggestions.array.items) |suggestion| {
                        var copy: ObjectBuilder = .init(a);
                        if (suggestion == .object) try copy.putAll(suggestion.object);
                        try copy.str("destination", "session");
                        try list.append(copy.value());
                    }
                    try out.put("updatedPermissions", .{ .array = list });
                } else try out.put("updatedPermissions", suggestions);
            }
            try out.str("decisionClassification", if (answer.automatic) "config" else classification);
        },
        .deny, .cancel => {
            try out.str("behavior", "deny");
            try out.str("message", if (answer.message.len > 0) answer.message else "The user denied this action.");
            if (answer.decision == .cancel) try out.put("interrupt", .{ .bool = true });
            try out.strIf("toolUseID", tool_use_id);
            try out.str("decisionClassification", if (answer.automatic) "config" else "user_reject");
        },
    }
    return agent.json.encodeValue(a, out.value());
}

/// The answer to AskUserQuestion: the tool input with the answers added,
/// or a denial when the user declined. Why a question has no answer goes
/// in its annotation only with `with_unanswered` (the CLI's capability):
/// an older CLI refuses the whole answer. The undocumented afkTimeoutMs is
/// dropped, because the CLI denies an answer that sets it.
fn questionAnswer(a: Allocator, request: JsonView, answer: types.UserInputResponse, with_unanswered: bool) Allocator.Error![]const u8 {
    var out: ObjectBuilder = .init(a);
    if (answer.cancelled) {
        try out.str("behavior", "deny");
        try out.str("message", "The user declined to answer the questions.");
    } else {
        var input: ObjectBuilder = .init(a);
        if (request.get("input").object()) |fields| try input.putAll(fields);
        _ = input.map.orderedRemove("afkTimeoutMs");
        var answers: ObjectBuilder = .init(a);
        if (answer.answers) |map| for (map.map.keys(), map.map.values()) |question, choices| {
            try answers.str(question, try std.mem.join(a, ", ", choices));
        };
        try input.put("answers", answers.value());
        if (answer.unanswered) |unanswered| if (with_unanswered and unanswered.map.count() > 0) {
            var annotations: ObjectBuilder = .init(a);
            if (input.map.get("annotations")) |existing| if (existing == .object) try annotations.putAll(existing.object);
            for (unanswered.map.keys(), unanswered.map.values()) |question, reason| {
                var note: ObjectBuilder = .init(a);
                if (annotations.map.get(question)) |existing| if (existing == .object) try note.putAll(existing.object);
                try note.str("unanswered", @tagName(reason));
                try annotations.put(question, note.value());
            }
            try input.put("annotations", annotations.value());
        };
        try out.str("behavior", "allow");
        try out.put("updatedInput", input.value());
    }
    try out.strIf("toolUseID", request.str("tool_use_id"));
    return agent.json.encodeValue(a, out.value());
}

// ---------------------------------------------------------------- permission modes

/// Uniform permission modes and their Claude names.
const mode_names = [_][2][]const u8{
    .{ types.permission_mode.default, "default" },
    .{ types.permission_mode.accept_edits, "acceptEdits" },
    .{ types.permission_mode.plan, "plan" },
    .{ types.permission_mode.bypass, "bypassPermissions" },
    .{ types.permission_mode.dont_ask, "dontAsk" },
    .{ types.permission_mode.auto, "auto" },
};

/// The Claude permission mode for a uniform one; other strings pass
/// through. `read_only` runs as "dontAsk", which refuses every call not
/// allowed in advance; the session remembers it as read_only.
pub fn nativeMode(mode: []const u8) []const u8 {
    if (eql(mode, types.permission_mode.read_only) or eql(mode, "readOnly")) return "dontAsk";
    for (mode_names) |names| if (eql(mode, names[0])) return names[1];
    return mode;
}

/// The uniform mode in effect when the session is in uniform mode
/// `current` (or asked for it) and the CLI reports native mode `native`,
/// whose alias "manual" is "default". `current` stays when the CLI reports
/// none or its native form, so read_only stays read_only under "dontAsk".
pub fn sessionMode(current: []const u8, native_in: []const u8) []const u8 {
    const native = if (eql(native_in, "manual")) "default" else native_in;
    if (native.len == 0 or eql(nativeMode(current), native)) return current;
    return uniformMode(native);
}

/// The uniform permission mode for a Claude one; unknown modes pass
/// through.
pub fn uniformMode(native: []const u8) []const u8 {
    for (mode_names) |names| if (eql(native, names[1])) return names[0];
    return native;
}

pub fn isBypass(mode: []const u8) bool {
    return eql(mode, types.permission_mode.bypass) or eql(mode, "bypassPermissions");
}

/// Sets the permission mode and records the mode the CLI reports it set
/// (`agent.providerkit.SessionVTable.set_permission_mode`).
pub fn setPermissionMode(s: *Session, mode: types.PermissionMode, diag: ?*Diagnostics) errors.Error!void {
    const claude = ClaudeSession.of(s);
    if (isBypass(mode) and !claude.bypassAllowed(claude.cfg, claude.opts)) {
        return errors.fail(diag, .invalid_params, "{s}: the bypass mode needs SessionOptions.allow_bypass_permissions when the session starts in another mode", .{name});
    }
    var arena: std.heap.ArenaAllocator = .init(claude.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try control.control(claude, a, "set_permission_mode", try RawJson.encode(a, .{ .mode = nativeMode(mode) }), .{}, diag);
    claude.setInfoField("permission_mode", sessionMode(mode, JsonView.parseBytes(a, raw).str("mode")));
}

test "permission without suggestions allows only the call" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = JsonView.parseBytes(a, "{\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"},\"tool_use_id\":\"tb\"}");
    const out = try permissionResult(a, request, .{ .decision = .allow_always });
    try std.testing.expectEqualStrings("{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"ls\"},\"toolUseID\":\"tb\",\"decisionClassification\":\"user_temporary\"}", out);
}

test "permission modes map both ways" {
    try std.testing.expectEqualStrings("acceptEdits", nativeMode("accept_edits"));
    try std.testing.expectEqualStrings("bypass", uniformMode("bypassPermissions"));
    try std.testing.expectEqualStrings("dontAsk", nativeMode("read_only"));
    try std.testing.expectEqualStrings("read_only", sessionMode("read_only", "dontAsk"));
    try std.testing.expectEqualStrings("default", sessionMode("plan", "manual"));
    try std.testing.expectEqualStrings("accept_edits", sessionMode("", "acceptEdits"));
}
