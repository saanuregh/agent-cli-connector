//! Reads ACP wire JSON of either generation into the neutral model:
//! session updates, content blocks, tool content and diffs, plans, and
//! permission params. Session results, config options, and sign-in
//! methods are in `decode_setup.zig`. Everything returned is allocated in
//! the caller's arena or points into the parsed params.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const errors = agent.providerkit.errors;
const Diagnostics = errors.Diagnostics;
const kit = agent.providerkit;
const types = agent.types;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const model = @import("model.zig");
const setup = @import("decode_setup.zig");
const Patch = model.Patch;

pub const Error = errors.Error;

pub const sessionSetup = setup.sessionSetup;
pub const configOptions = setup.configOptions;
pub const authMethods = setup.authMethods;
pub const commands = setup.commands;

const UpdateName = enum {
    user_message_chunk,
    agent_message_chunk,
    agent_thought_chunk,
    user_message,
    agent_message,
    agent_thought,
    tool_call,
    tool_call_update,
    tool_call_content_chunk,
    terminal_update,
    terminal_output_chunk,
    plan,
    plan_update,
    plan_removed,
    available_commands_update,
    config_option_update,
    current_mode_update,
    session_info_update,
    usage_update,
    notice,
    compaction_update,
    compaction_summary_chunk,
    state_update,
    replay_complete,
};

/// The `update` of session/update params. Update names never collide
/// between the generations, so every name is read under both; `gen`
/// decides only what `null` means in a patch. Unknown, `_`-prefixed, and
/// subagent updates become `other`.
pub fn update(a: Allocator, gen: model.Generation, params: JsonView, diag: ?*Diagnostics) Error!model.Update {
    const u = params.get("update");
    const name = u.str("sessionUpdate");
    if (name.len == 0) return errors.fail(diag, .protocol, "acp: session/update without sessionUpdate", .{});
    const known = std.meta.stringToEnum(UpdateName, name) orelse return .{ .other = name };
    return switch (known) {
        .user_message_chunk => chunk(u, .user),
        .agent_message_chunk => chunk(u, .agent),
        .agent_thought_chunk => chunk(u, .thought),
        .user_message => try message(a, gen, u, .user),
        .agent_message => try message(a, gen, u, .agent),
        .agent_thought => try message(a, gen, u, .thought),
        .tool_call => .{ .tool_call = try toolCall(a, gen, u, true, name, diag) },
        .tool_call_update => .{ .tool_call = try toolCall(a, gen, u, false, name, diag) },
        .tool_call_content_chunk => .{ .tool_call_content = .{
            .tool_call_id = try requiredId(u, "toolCallId", name, diag),
            .content = try toolContent(a, u.get("content")),
        } },
        .terminal_update => .{ .terminal = try terminal(a, gen, u, diag) },
        .terminal_output_chunk => .{ .terminal_output = .{
            .terminal_id = try requiredId(u, "terminalId", name, diag),
            .bytes = try base64(a, u.str("data"), name, diag),
        } },
        .plan => .{ .plan = .{ .steps = try planSteps(a, u.get("entries")), .raw = try u.raw(a) } },
        .plan_update => try planUpdate(a, u, diag),
        .plan_removed => .{ .plan_removed = try requiredId(u, "planId", name, diag) },
        .available_commands_update => .{ .commands = try commands(a, u.get("availableCommands")) },
        .config_option_update => .{ .config_options = try configOptions(a, gen, u.get("configOptions")) },
        .current_mode_update => .{ .mode = u.str("currentModeId") },
        .session_info_update => .{ .session_info = .{
            .title = stringPatch(gen, u, "title"),
            .updated_at_ms = switch (field(gen, u, "updatedAt")) {
                .keep => .keep,
                .clear => .clear,
                .value => |v| .{ .set = kit.parseTimeMs(v.string()) },
            },
        } },
        .usage_update => .{ .usage = .{
            .used = intPatch(gen, u, "used"),
            .size = intPatch(gen, u, "size"),
            .cost = switch (field(gen, u, "cost")) {
                .keep => .keep,
                .clear => .clear,
                .value => |v| .{ .set = .{ .amount = v.float("amount"), .currency = v.str("currency") } },
            },
        } },
        .notice => .{ .notice = .{
            .level = std.meta.stringToEnum(types.NoticeLevel, u.str("severity")) orelse .info,
            .title = u.str("title"),
            .description = u.str("description"),
        } },
        .compaction_update => .{
            .compaction = .{
                .compaction_id = try requiredId(u, "compactionId", name, diag),
                .status = switch (field(gen, u, "status")) {
                    .keep => .keep,
                    // v2: a null status resets it to in_progress.
                    .clear => .{ .set = .in_progress },
                    .value => |v| .{ .set = std.meta.stringToEnum(model.CompactionStatus, v.string()) orelse .other },
                },
                .summary = switch (field(gen, u, "summary")) {
                    .keep => .keep,
                    .clear => .clear,
                    .value => |v| .{ .set = try contents(a, v) },
                },
                .@"error" = stringPatch(gen, u, "error"),
            },
        },
        .compaction_summary_chunk => .{ .compaction_summary = .{
            .compaction_id = try requiredId(u, "compactionId", name, diag),
            .content = content(u.get("content")),
        } },
        .state_update => .{ .state = .{
            .state = std.meta.stringToEnum(model.State, u.str("state")) orelse .other,
            .stop = try stop(a, u),
            .usage = turnUsage(u.get("usage")),
        } },
        .replay_complete => .replay_complete,
    };
}

fn requiredId(u: JsonView, key: []const u8, update_name: []const u8, diag: ?*Diagnostics) Error![]const u8 {
    const id = u.str(key);
    if (id.len == 0) return errors.fail(diag, .protocol, "acp: {s} without {s}", .{ update_name, key });
    return id;
}

fn base64(a: Allocator, s: []const u8, what: []const u8, diag: ?*Diagnostics) Error![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(s) catch |e|
        return errors.fail(diag, .protocol, "acp: {s} data is not valid base64: {t}", .{ what, e });
    const out = try a.alloc(u8, size);
    decoder.decode(out, s) catch |e|
        return errors.fail(diag, .protocol, "acp: {s} data is not valid base64: {t}", .{ what, e });
    return out;
}

// ---------------------------------------------------------------- patches

/// A patch field as sent. v1 reads `null` as "unchanged" (its tool call
/// `name` rule, applied to every patch field); v2 reads it as "reset".
const Field = union(enum) { keep, clear, value: JsonView };

fn field(gen: model.Generation, obj: JsonView, key: []const u8) Field {
    const f = obj.get(key);
    const v = f.v orelse return .keep;
    if (v == .null) return switch (gen) {
        .v1 => .keep,
        .v2 => .clear,
    };
    return .{ .value = f };
}

fn stringPatch(gen: model.Generation, obj: JsonView, key: []const u8) Patch([]const u8) {
    return switch (field(gen, obj, key)) {
        .keep => .keep,
        .clear => .clear,
        .value => |v| .{ .set = v.string() },
    };
}

fn intPatch(gen: model.Generation, obj: JsonView, key: []const u8) Patch(i64) {
    return switch (field(gen, obj, key)) {
        .keep => .keep,
        .clear => .clear,
        .value => |v| .{ .set = v.integer() },
    };
}

/// Unknown values read as the enum's `other`.
fn enumPatch(comptime E: type, gen: model.Generation, obj: JsonView, key: []const u8) Patch(E) {
    return switch (field(gen, obj, key)) {
        .keep => .keep,
        .clear => .clear,
        .value => |v| .{ .set = std.meta.stringToEnum(E, v.string()) orelse .other },
    };
}

/// Unknown kinds read as `unknown`, not `other`, so the `host_tool` mark,
/// which accepts `other`, fails closed on them.
fn toolKindPatch(gen: model.Generation, obj: JsonView) Patch(model.ToolKind) {
    return switch (field(gen, obj, "kind")) {
        .keep => .keep,
        .clear => .clear,
        .value => |v| .{ .set = std.meta.stringToEnum(model.ToolKind, v.string()) orelse .unknown },
    };
}

fn rawPatch(a: Allocator, gen: model.Generation, obj: JsonView, key: []const u8) Allocator.Error!Patch(RawJson) {
    return switch (field(gen, obj, key)) {
        .keep => .keep,
        .clear => .clear,
        .value => |v| .{ .set = try RawJson.fromJsonValue(a, v.v.?) },
    };
}

// ---------------------------------------------------------------- content

pub fn content(block: JsonView) model.Content {
    const Kind = enum { text, image, audio, resource_link, resource };
    const type_name = block.str("type");
    const kind = std.meta.stringToEnum(Kind, type_name) orelse return .{ .other = type_name };
    return switch (kind) {
        .text => .{ .text = block.str("text") },
        .image => .{ .image = media(block) },
        .audio => .{ .audio = media(block) },
        .resource_link => .{ .resource_link = .{
            .uri = block.str("uri"),
            .name = block.str("name"),
            .title = block.str("title"),
            .mime_type = block.str("mimeType"),
        } },
        .resource => blk: {
            const r = block.get("resource");
            break :blk .{ .resource = .{ .uri = r.str("uri"), .mime_type = r.str("mimeType"), .text = r.str("text"), .blob = r.str("blob") } };
        },
    };
}

fn media(block: JsonView) model.Media {
    return .{ .data = block.str("data"), .mime_type = block.str("mimeType"), .uri = block.str("uri") };
}

pub fn contents(a: Allocator, list: JsonView) Allocator.Error![]const model.Content {
    const all = list.items();
    const out = try a.alloc(model.Content, all.len);
    for (all, out) |v, *c| c.* = content(JsonView.of(v));
    return out;
}

fn chunk(u: JsonView, role: model.Role) model.Update {
    return .{ .message_chunk = .{ .role = role, .message_id = u.str("messageId"), .content = content(u.get("content")) } };
}

fn message(a: Allocator, gen: model.Generation, u: JsonView, role: model.Role) Allocator.Error!model.Update {
    return .{ .message = .{
        .role = role,
        .message_id = u.str("messageId"),
        .content = switch (field(gen, u, "content")) {
            .keep => .keep,
            .clear => .clear,
            .value => |v| .{ .set = try contents(a, v) },
        },
    } };
}

// ---------------------------------------------------------------- tool calls

fn toolCall(a: Allocator, gen: model.Generation, u: JsonView, create: bool, what: []const u8, diag: ?*Diagnostics) Error!model.ToolCallPatch {
    return .{
        .tool_call_id = try requiredId(u, "toolCallId", what, diag),
        .create = create,
        .name = stringPatch(gen, u, "name"),
        .title = stringPatch(gen, u, "title"),
        .kind = toolKindPatch(gen, u),
        .status = enumPatch(model.ToolStatus, gen, u, "status"),
        .content = switch (field(gen, u, "content")) {
            .keep => .keep,
            .clear => .clear,
            .value => |v| .{ .set = try toolContents(a, v) },
        },
        .locations = switch (field(gen, u, "locations")) {
            .keep => .keep,
            .clear => .clear,
            .value => |v| .{ .set = try locations(a, v) },
        },
        .raw_input = try rawPatch(a, gen, u, "rawInput"),
        .raw_output = try rawPatch(a, gen, u, "rawOutput"),
    };
}

fn toolContents(a: Allocator, list: JsonView) Allocator.Error![]const model.ToolContent {
    const all = list.items();
    const out = try a.alloc(model.ToolContent, all.len);
    for (all, out) |v, *c| c.* = try toolContent(a, JsonView.of(v));
    return out;
}

/// Diffs are read by shape: a `changes` list is v2, a `path` is v1.
fn toolContent(a: Allocator, item: JsonView) Allocator.Error!model.ToolContent {
    const Kind = enum { content, diff, terminal, session };
    const type_name = item.str("type");
    const kind = std.meta.stringToEnum(Kind, type_name) orelse return .{ .other = type_name };
    return switch (kind) {
        .content => .{ .content = content(item.get("content")) },
        .terminal => .{ .terminal = item.str("terminalId") },
        .session => .{ .session = item.str("sessionId") },
        .diff => .{ .diff = try diff(a, item) },
    };
}

fn diff(a: Allocator, item: JsonView) Allocator.Error!model.Diff {
    const changes = item.get("changes");
    if (changes.v == null or changes.v.? != .array) {
        const old = item.get("oldText");
        return .{ .changes = try a.dupe(model.DiffChange, &.{.{
            .operation = if (old.isNull()) .add else .modify,
            .path = item.str("path"),
            .old_text = if (old.isNull()) null else old.string(),
            .new_text = item.str("newText"),
        }}) };
    }
    const all = changes.items();
    const out = try a.alloc(model.DiffChange, all.len);
    for (all, out) |v, *c| {
        const change = JsonView.of(v);
        c.* = .{
            .operation = std.meta.stringToEnum(model.DiffOperation, change.str("operation")) orelse .other,
            .path = change.str("path"),
            .old_path = change.str("oldPath"),
        };
    }
    return .{ .changes = out, .patch = item.get("patch").str("text") };
}

fn locations(a: Allocator, list: JsonView) Allocator.Error![]const model.Location {
    const all = list.items();
    const out = try a.alloc(model.Location, all.len);
    for (all, out) |v, *l| {
        const loc = JsonView.of(v);
        l.* = .{ .path = loc.str("path"), .line = if (loc.has("line")) loc.int("line") else null };
    }
    return out;
}

fn terminal(a: Allocator, gen: model.Generation, u: JsonView, diag: ?*Diagnostics) Error!model.TerminalPatch {
    return .{
        .terminal_id = try requiredId(u, "terminalId", "terminal_update", diag),
        .command = stringPatch(gen, u, "command"),
        .cwd = stringPatch(gen, u, "cwd"),
        .output = switch (field(gen, u, "output")) {
            .keep => .keep,
            .clear => .clear,
            .value => |v| .{ .set = try base64(a, v.str("data"), "terminal_update output", diag) },
        },
        .exit = switch (field(gen, u, "exitStatus")) {
            .keep => .keep,
            .clear => .clear,
            .value => |v| .{ .set = .{ .exit_code = if (v.has("exitCode")) v.int("exitCode") else null, .signal = v.str("signal") } },
        },
    };
}

// ---------------------------------------------------------------- plans

fn planUpdate(a: Allocator, u: JsonView, diag: ?*Diagnostics) Error!model.Update {
    const plan = u.get("plan");
    const Kind = enum { items, markdown };
    const kind = std.meta.stringToEnum(Kind, plan.str("type")) orelse return .{ .other = "plan_update" };
    const id = try requiredId(plan, "planId", "plan_update", diag);
    return .{ .plan = switch (kind) {
        .items => .{ .plan_id = id, .steps = try planSteps(a, plan.get("entries")), .raw = try u.raw(a) },
        .markdown => .{ .plan_id = id, .markdown = plan.str("content"), .raw = try u.raw(a) },
    } };
}

/// Unknown statuses read as `pending`; the plan's raw keeps them.
fn planSteps(a: Allocator, entries: JsonView) Allocator.Error![]const types.PlanStep {
    const all = entries.items();
    const out = try a.alloc(types.PlanStep, all.len);
    for (all, out) |v, *step| {
        const entry = JsonView.of(v);
        const status = entry.str("status");
        step.* = .{
            .text = entry.str("content"),
            .status = if (kit.eql(status, "in_progress"))
                .in_progress
            else if (kit.eql(status, "completed"))
                .completed
            else if (kit.eql(status, "cancelled"))
                .cancelled
            else
                .pending,
        };
    }
    return out;
}

// ---------------------------------------------------------------- turns

fn stop(a: Allocator, u: JsonView) Allocator.Error!?model.Stop {
    const name = u.str("stopReason");
    if (name.len == 0) return null;
    const reason = std.meta.stringToEnum(model.StopReason, name) orelse .other;
    return .{
        .reason = reason,
        .name = name,
        .@"error" = if (reason == .@"error" and u.has("error")) try rpcError(a, u.get("error")) else null,
    };
}

/// session/request_permission params: v1 names the tool call; v2 has its
/// own title and an optional subject.
pub fn permission(a: Allocator, gen: model.Generation, params: JsonView, diag: ?*Diagnostics) Error!model.PermissionAsk {
    var ask: model.PermissionAsk = .{ .options = try permissionOptions(a, params.get("options")), .raw = try params.raw(a) };
    switch (gen) {
        .v1 => {
            const tool = params.get("toolCall");
            ask.title = tool.str("title");
            if (!tool.isNull()) ask.subject = .{ .tool_call = try toolCall(a, gen, tool, false, "session/request_permission toolCall", diag) };
        },
        .v2 => {
            ask.title = params.str("title");
            ask.description = params.str("description");
            const subject = params.get("subject");
            if (!subject.isNull()) {
                const Kind = enum { tool_call, command };
                const type_name = subject.str("type");
                const kind = std.meta.stringToEnum(Kind, type_name) orelse {
                    ask.subject = .{ .other = type_name };
                    return ask;
                };
                ask.subject = switch (kind) {
                    .tool_call => .{ .tool_call = try toolCall(a, gen, subject.get("toolCall"), false, "session/request_permission toolCall", diag) },
                    .command => .{ .command = .{
                        .command = subject.str("command"),
                        .cwd = subject.str("cwd"),
                        .tool_call_id = subject.str("toolCallId"),
                        .terminal_id = subject.str("terminalId"),
                    } },
                };
            }
        },
    }
    return ask;
}

fn permissionOptions(a: Allocator, list: JsonView) Allocator.Error![]const model.PermissionOption {
    const all = list.items();
    const out = try a.alloc(model.PermissionOption, all.len);
    for (all, out) |v, *o| {
        const item = JsonView.of(v);
        o.* = .{
            .id = item.str("optionId"),
            .name = item.str("name"),
            .kind = std.meta.stringToEnum(model.PermissionOptionKind, item.str("kind")) orelse .other,
        };
    }
    return out;
}

pub const PromptResult = struct {
    /// v1: why the turn ended.
    stop: ?model.Stop = null,
    /// v2: the ID of the user message the prompt became.
    message_id: []const u8 = "",
    /// v1: the turn's tokens, when sent.
    usage: ?types.Usage = null,
};

/// A session/prompt result.
pub fn promptResult(a: Allocator, gen: model.Generation, result: JsonView) Allocator.Error!PromptResult {
    return switch (gen) {
        .v1 => .{ .stop = try stop(a, result), .usage = turnUsage(result.get("usage")) },
        .v2 => .{ .message_id = result.str("messageId") },
    };
}

/// A turn's token counts (v1 prompt result, v2 idle `state_update`), or
/// null when absent.
fn turnUsage(u: JsonView) ?types.Usage {
    if (u.isNull()) return null;
    return .{
        .input_tokens = u.int("inputTokens"),
        .output_tokens = u.int("outputTokens"),
        .cache_read_tokens = u.int("cachedReadTokens"),
        .cache_write_tokens = u.int("cachedWriteTokens"),
        .reasoning_tokens = u.int("thoughtTokens"),
        .total_tokens = u.int("totalTokens"),
    };
}

/// A JSON-RPC error object.
pub fn rpcError(a: Allocator, err: JsonView) Allocator.Error!model.RpcError {
    return .{ .code = err.int("code"), .message = err.str("message"), .data = try err.get("data").raw(a) };
}

test {
    _ = @import("decode_test.zig");
    _ = setup;
}
