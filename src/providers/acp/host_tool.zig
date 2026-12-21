//! `PermissionRequest.host_tool`: the host tool a permission request is
//! for, recognized from the forms ACP agents were seen to name an MCP
//! tool call with. A false mark could let a host approve an agent's own
//! action as its tool, so every rule is exact and anything unsure is no
//! mark.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const model = @import("model.zig");
const server = @import("launch.zig").host_server_name;

/// What earlier updates said of the tool call.
pub const Known = struct {
    kind: ?model.ToolKind = null,
    name: []const u8 = "",
    title: []const u8 = "",
    input: ?RawJson = null,
};

/// The `_meta` of the tool call a permission request names, or empty.
pub fn requestMeta(gen: model.Generation, params: JsonView) JsonView {
    return switch (gen) {
        .v1 => params.get("toolCall").get("_meta"),
        .v2 => blk: {
            const subject = params.get("subject");
            if (!std.mem.eql(u8, text(subject.get("type")), "tool_call")) break :blk .empty;
            break :blk subject.get("toolCall").get("_meta");
        },
    };
}

/// How a form names the tool: with the call's input as the tool's
/// arguments, or Codex's MCP call, whose arguments are `rawInput.arguments`.
const Form = enum { plain, codex };

/// The name of the tool in `tools` that the permission's tool call is
/// for, or "" when none or more than one is named, the kind does not
/// allow it, or the input is not an object valid against the tool's
/// `input_schema`. `meta` is the request tool call's `_meta`.
pub fn find(a: Allocator, tools: []const types.ToolDef, patch: model.ToolCallPatch, meta: JsonView, known: Known) []const u8 {
    const kind: ?model.ToolKind = switch (patch.kind) {
        .set => |k| k,
        .clear => null,
        .keep => known.kind,
    };
    const title = orKnown(patch.title, known.title);
    const name = orKnown(patch.name, known.name);
    const raw_input: ?RawJson = switch (patch.raw_input) {
        .set => |v| v,
        .clear => null,
        .keep => known.input,
    };
    const input: JsonView = .of(agent.json.valueOf(a, raw_input));
    var found: ?*const types.ToolDef = null;
    var plain = false;
    var codex = false;
    for (tools) |*tool| {
        if (tool.name.len == 0) continue;
        const by_name = namesTool(tool.name, title, name, meta, input);
        const by_codex = codexNames(tool.name, meta, input);
        if (!by_name and !by_codex) continue;
        if (found) |f| if (!std.mem.eql(u8, f.name, tool.name)) return "";
        found = found orelse tool;
        plain = plain or by_name;
        codex = codex or by_codex;
    }
    const tool = found orelse return "";
    if (plain and kindAllows(kind, .plain) and inputValid(a, tool.*, input)) return tool.name;
    if (codex and kindAllows(kind, .codex) and inputValid(a, tool.*, input.get("arguments"))) return tool.name;
    return "";
}

fn orKnown(patch: model.Patch([]const u8), known: []const u8) []const u8 {
    return switch (patch) {
        .set => |v| v,
        .clear => "",
        .keep => known,
    };
}

/// Kind `execute` is a host tool only through Codex's structured form;
/// the kinds of the agent's own actions never are.
fn kindAllows(kind: ?model.ToolKind, form: Form) bool {
    const k = kind orelse return true;
    return switch (k) {
        .read, .search, .other => true,
        .execute => form == .codex,
        .edit, .delete, .move, .think, .fetch, .switch_mode, .unknown => false,
    };
}

/// Whether a title, name, or `_meta` form names `tool` of the host server.
fn namesTool(tool: []const u8, title: []const u8, name: []const u8, meta: JsonView, input: JsonView) bool {
    const title_forms = [_][2][]const u8{
        .{ "", "" },
        .{ server ++ ": ", "" },
        .{ server ++ "-", "" },
        .{ server ++ "__", "" },
        .{ "mcp__" ++ server ++ "__", "" },
        .{ "", " (" ++ server ++ " MCP Server)" },
        .{ "@" ++ server ++ "/", "" },
    };
    for (title_forms) |form| if (isForm(title, form[0], tool, form[1])) return true;
    if (isNameForm(name, tool) or isNameForm(text(meta.get("claudeCode").get("toolName")), tool)) return true;
    if (isServer(meta.get("serverId")) and std.mem.eql(u8, text(meta.get("toolName")), tool)) return true;
    const goose = meta.get("goose").get("toolCall");
    if (isServer(goose.get("extensionName")) and std.mem.eql(u8, text(goose.get("toolName")), tool)) return true;
    if (isServer(meta.get("kiro").get("serverName")) and isForm(text(input.get("tool_id")), server ++ "::", tool, "")) return true;
    return false;
}

/// Codex's MCP call: `_meta.is_mcp_tool_call` with the server and tool in
/// `rawInput`.
fn codexNames(tool: []const u8, meta: JsonView, input: JsonView) bool {
    const flag = meta.get("is_mcp_tool_call").v orelse return false;
    if (flag != .bool or !flag.bool) return false;
    return isServer(input.get("server")) and std.mem.eql(u8, text(input.get("tool")), tool);
}

fn isNameForm(name: []const u8, tool: []const u8) bool {
    return std.mem.eql(u8, name, tool) or isForm(name, "mcp__" ++ server ++ "__", tool, "");
}

fn isServer(v: JsonView) bool {
    return std.mem.eql(u8, text(v), server);
}

/// Whether `s` is exactly `prefix ++ tool ++ suffix`.
fn isForm(s: []const u8, prefix: []const u8, tool: []const u8, suffix: []const u8) bool {
    return s.len == prefix.len + tool.len + suffix.len and
        std.mem.startsWith(u8, s, prefix) and
        std.mem.endsWith(u8, s, suffix) and
        std.mem.eql(u8, s[prefix.len..][0..tool.len], tool);
}

/// A JSON string's value; "" for anything else.
fn text(v: JsonView) []const u8 {
    const value = v.v orelse return "";
    return switch (value) {
        .string => |s| s,
        else => "",
    };
}

/// `input` is an object valid against the tool's schema, which is
/// `{"type":"object"}` when the tool has none.
fn inputValid(a: Allocator, tool: types.ToolDef, input: JsonView) bool {
    const value = input.v orelse return false;
    if (value != .object) return false;
    const raw_schema = tool.input_schema orelse return true;
    const schema = agent.json.valueOf(a, raw_schema) orelse return false;
    return agent.json_schema.valid(schema, value);
}
