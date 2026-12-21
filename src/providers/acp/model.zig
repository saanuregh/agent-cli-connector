//! The version-neutral model of ACP messages. `decode.zig` reads wire JSON
//! of protocol version 1 or 2 into these types, so nothing past the decoder
//! looks at the generation except the few rules listed in `root.zig`.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const RawJson = agent.json.RawJson;

pub const Generation = enum {
    v1,
    v2,

    pub fn number(g: Generation) u16 {
        return switch (g) {
            .v1 => 1,
            .v2 => 2,
        };
    }
};

/// The initialize result, normalized.
pub const Agent = struct {
    generation: Generation = .v1,
    /// As the agent reported it; may disagree with `generation`.
    protocol_version: u16 = 1,
    name: []const u8 = "",
    title: []const u8 = "",
    version: []const u8 = "",
    caps: AgentCaps = .{},
    auth_methods: []const AuthMethod = &.{},
    /// Set when `protocol_version` disagrees with the shape of the result.
    warning: []const u8 = "",
    /// The result as received.
    raw: ?RawJson = null,
};

/// v1 booleans and v2 object markers land in the same flags.
pub const AgentCaps = struct {
    load_session: bool = false,
    resume_session: bool = false,
    list_sessions: bool = false,
    close_session: bool = false,
    delete_session: bool = false,
    set_title: bool = false,
    /// The unstable `session/options`, which reads options without a session.
    session_options: bool = false,
    additional_directories: bool = false,
    system_prompt_append: bool = false,
    system_prompt_override: bool = false,
    prompt_image: bool = false,
    prompt_embedded_context: bool = false,
    mcp_stdio: bool = false,
    mcp_http: bool = false,
    mcp_sse: bool = false,
    auth_status: bool = false,
    logout: bool = false,
};

pub const AuthMethodKind = enum { agent, terminal, other };

pub const AuthMethod = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    kind: AuthMethodKind = .agent,
    /// The wire `type`, kept for `other`.
    type_name: []const u8 = "",
};

/// A JSON-RPC request this layer built: the method and its params.
pub const Request = struct {
    method: []const u8,
    params: RawJson,
};

pub const RpcError = struct {
    code: i64 = 0,
    message: []const u8 = "",
    data: ?RawJson = null,

    /// JSON-RPC "auth required", ACP's signal that the user must sign in.
    pub const auth_required_code: i64 = -32000;
    /// JSON-RPC "request cancelled": the request was cancelled before it
    /// finished.
    pub const request_cancelled_code: i64 = -32800;

    /// The uniform error for this JSON-RPC error. `-32000` gets the code
    /// `auth_required`; every other code is kept only as `rpc_code`.
    pub fn info(e: RpcError, kind: types.ErrorKind) types.ErrorInfo {
        return .{
            .kind = kind,
            .message = e.message,
            .code = if (e.code == auth_required_code) types.error_code.auth_required else "",
            .rpc_code = e.code,
            .data = e.data,
        };
    }
};

// ---------------------------------------------------------------- config options

/// The categories the uniform setters use.
pub const Category = enum { model, thought_level, mode };

pub const ConfigOptionKind = enum { select, boolean, other };

/// The request that sets an option.
pub const SetVia = enum {
    /// `session/set_config_option`.
    config_option,
    /// v1 `session/set_mode` (the session's `modes`).
    mode,
    /// The removed, never-stabilized `session/set_model` older agents use.
    legacy_model,
};

pub const Choice = struct {
    value: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    /// The name of the group it came from, when the options were grouped.
    group: []const u8 = "",
};

/// Everything selectable is one kind of option; `via` says which request
/// sets it.
pub const ConfigOption = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    /// Such as "model", "mode", or "thought_level"; agents may send others.
    category: []const u8 = "",
    kind: ConfigOptionKind = .select,
    /// The current value; "true" or "false" for a boolean option.
    current: []const u8 = "",
    /// Groups flattened.
    choices: []const Choice = &.{},
    via: SetVia = .config_option,
};

// ---------------------------------------------------------------- updates

/// A field of an upsert: leave it, reset it to its default, or replace it.
pub fn Patch(comptime T: type) type {
    return union(enum) {
        keep,
        clear,
        set: T,
    };
}

pub const Role = enum { user, agent, thought };

pub const Media = struct {
    /// Base64 bytes.
    data: []const u8 = "",
    mime_type: []const u8 = "",
    uri: []const u8 = "",
};

/// A content block.
pub const Content = union(enum) {
    text: []const u8,
    image: Media,
    audio: Media,
    resource_link: struct { uri: []const u8 = "", name: []const u8 = "", title: []const u8 = "", mime_type: []const u8 = "" },
    resource: struct { uri: []const u8 = "", mime_type: []const u8 = "", text: []const u8 = "", blob: []const u8 = "" },
    /// A block type this library does not read, by its wire name.
    other: []const u8,
};

pub const ToolKind = enum {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    switch_mode,
    other,
    /// A kind this library does not know; shown as `other`, but never a
    /// host tool (`host_tool.zig`).
    unknown,

    pub fn uniform(k: ToolKind) types.ToolKind {
        return switch (k) {
            .read => .read,
            .edit, .delete, .move => .edit,
            .search => .search,
            .execute => .shell,
            .fetch => .web,
            .think, .switch_mode, .other, .unknown => .other,
        };
    }
};

/// `paused` and `cancelled` exist only in v2.
pub const ToolStatus = enum { pending, in_progress, paused, completed, failed, cancelled, other };

pub const Location = struct { path: []const u8 = "", line: ?i64 = null };

pub const DiffOperation = enum { add, delete, modify, move, copy, other };

/// One file of a diff. v1 gives one change with the old and new text; v2
/// gives the operations and, at the diff level, an optional patch.
pub const DiffChange = struct {
    operation: DiffOperation = .modify,
    path: []const u8 = "",
    /// The source of a move or copy.
    old_path: []const u8 = "",
    old_text: ?[]const u8 = null,
    new_text: ?[]const u8 = null,
};

pub const Diff = struct {
    changes: []const DiffChange = &.{},
    /// v2 `patch.text` (Git patch format), when sent.
    patch: []const u8 = "",
};

pub const ToolContent = union(enum) {
    content: Content,
    diff: Diff,
    terminal: []const u8,
    /// A reference to another session, such as a subagent's.
    session: []const u8,
    other: []const u8,
};

/// A tool call upsert keyed by `tool_call_id`.
pub const ToolCallPatch = struct {
    tool_call_id: []const u8 = "",
    /// v1 `tool_call`: a new tool call whose fields not given take their
    /// defaults. Otherwise an update of the stored one (or a v2 create).
    create: bool = false,
    name: Patch([]const u8) = .keep,
    title: Patch([]const u8) = .keep,
    kind: Patch(ToolKind) = .keep,
    status: Patch(ToolStatus) = .keep,
    content: Patch([]const ToolContent) = .keep,
    locations: Patch([]const Location) = .keep,
    raw_input: Patch(RawJson) = .keep,
    raw_output: Patch(RawJson) = .keep,
};

pub const ExitStatus = struct { exit_code: ?i64 = null, signal: []const u8 = "" };

/// A v2 agent-owned display terminal upsert.
pub const TerminalPatch = struct {
    terminal_id: []const u8 = "",
    command: Patch([]const u8) = .keep,
    cwd: Patch([]const u8) = .keep,
    /// Decoded bytes; a snapshot that replaces the stored output.
    output: Patch([]const u8) = .keep,
    exit: Patch(ExitStatus) = .keep,
};

pub const Cost = struct { amount: f64 = 0, currency: []const u8 = "" };

pub const CompactionStatus = enum { in_progress, completed, failed, cancelled, other };

pub const CompactionPatch = struct {
    compaction_id: []const u8 = "",
    status: Patch(CompactionStatus) = .keep,
    summary: Patch([]const Content) = .keep,
    @"error": Patch([]const u8) = .keep,
};

pub const Notice = struct {
    level: types.NoticeLevel = .info,
    title: []const u8 = "",
    description: []const u8 = "",
};

pub const State = enum { running, idle, requires_action, unknown, other };

pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, refusal, cancelled, @"error", other };

pub const Stop = struct {
    reason: StopReason = .other,
    /// The wire value, kept for `other` and for `TurnResult.stop_reason`.
    name: []const u8 = "",
    /// v2 `error` stop only.
    @"error": ?RpcError = null,
};

pub const Plan = struct {
    /// Empty for a v1 `plan` update.
    plan_id: []const u8 = "",
    steps: []const types.PlanStep = &.{},
    /// Set for a Markdown plan.
    markdown: []const u8 = "",
    /// The update as received; it keeps statuses `PlanStep` has no value
    /// for, which read as `pending`.
    raw: ?RawJson = null,
};

pub const Update = union(enum) {
    message_chunk: struct { role: Role, message_id: []const u8 = "", content: Content },
    /// v2 whole-message upsert; the content replaces the stored content.
    message: struct { role: Role, message_id: []const u8 = "", content: Patch([]const Content) = .keep },
    tool_call: ToolCallPatch,
    tool_call_content: struct { tool_call_id: []const u8 = "", content: ToolContent },
    terminal: TerminalPatch,
    terminal_output: struct { terminal_id: []const u8 = "", bytes: []const u8 = "" },
    plan: Plan,
    plan_removed: []const u8,
    commands: []const types.SlashCommand,
    /// The complete list of `config_option` options. A v1 `modes` option
    /// is not part of it.
    config_options: []const ConfigOption,
    /// v1 `current_mode_update`: the current value of the mode option.
    mode: []const u8,
    session_info: struct { title: Patch([]const u8) = .keep, updated_at_ms: Patch(i64) = .keep },
    usage: struct { used: Patch(i64) = .keep, size: Patch(i64) = .keep, cost: Patch(Cost) = .keep },
    notice: Notice,
    compaction: CompactionPatch,
    compaction_summary: struct { compaction_id: []const u8 = "", content: Content },
    /// `usage`: the turn's tokens an idle state may carry.
    state: struct { state: State, stop: ?Stop = null, usage: ?types.Usage = null },
    replay_complete,
    /// An update without a uniform meaning (unknown, `_`-prefixed, or
    /// subagent updates), by its wire name.
    other: []const u8,
};

// ---------------------------------------------------------------- requests

pub const PermissionOptionKind = enum { allow_once, allow_always, reject_once, reject_always, other };

pub const PermissionOption = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    kind: PermissionOptionKind = .other,
};

pub const PermissionSubject = union(enum) {
    none,
    tool_call: ToolCallPatch,
    /// v2 command subject.
    command: struct { command: []const u8 = "", cwd: []const u8 = "", tool_call_id: []const u8 = "", terminal_id: []const u8 = "" },
    /// A subject type this library does not read, by its wire name.
    other: []const u8,
};

/// A `session/request_permission`, normalized.
pub const PermissionAsk = struct {
    title: []const u8 = "",
    description: []const u8 = "",
    subject: PermissionSubject = .none,
    options: []const PermissionOption = &.{},
    /// The params as received.
    raw: ?RawJson = null,
};

/// The result of session/new, session/load, or session/resume.
pub const SessionSetup = struct {
    /// Empty for load and resume, whose result has none.
    session_id: []const u8 = "",
    /// `config_option` options, then the v1 `modes` and legacy `models`
    /// when no option of their category exists.
    config_options: []const ConfigOption = &.{},
    /// v2 `availableCommands`.
    commands: []const types.SlashCommand = &.{},
};

test "a -32000 error becomes auth_required, others keep only their number" {
    const auth: RpcError = .{ .code = -32000, .message = "sign in" };
    const info = auth.info(.protocol);
    try std.testing.expectEqualStrings(types.error_code.auth_required, info.code);
    try std.testing.expectEqual(types.ErrorKind.protocol, info.kind);
    try std.testing.expectEqual(@as(i64, -32000), info.rpc_code);
    const other = (RpcError{ .code = -32603, .message = "boom" }).info(.turn_failed);
    try std.testing.expectEqualStrings("", other.code);
    try std.testing.expectEqual(@as(i64, -32603), other.rpc_code);
}

test "tool kinds map onto uniform kinds" {
    const cases = [_]struct { ToolKind, types.ToolKind }{
        .{ .read, .read },         .{ .edit, .edit },     .{ .delete, .edit }, .{ .move, .edit },
        .{ .search, .search },     .{ .execute, .shell }, .{ .fetch, .web },   .{ .think, .other },
        .{ .switch_mode, .other }, .{ .other, .other },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], c[0].uniform());
}
