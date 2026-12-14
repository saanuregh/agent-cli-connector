//! Builds the requests whose shape depends on the generation: session
//! setup (new, load, resume, replay), prompts, permission answers, and
//! sign-in. Option setters are in `config.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const Diagnostics = errors.Diagnostics;
const kit = agent.providerkit;
const RawJson = agent.json.RawJson;
const JsonView = agent.json.JsonView;
const Value = std.json.Value;
const ObjectBuilder = agent.json.ObjectBuilder;
const model = @import("model.zig");

pub const Error = errors.Error;

pub const SetupKind = enum {
    new,
    /// Continue a stored session; history is not wanted.
    @"resume",
    /// Load a stored session to read its history.
    replay,
};

pub const SessionRequest = struct {
    kind: SetupKind = .new,
    /// The stored session, for resume and replay.
    session_id: []const u8 = "",
};

pub const SessionParams = struct {
    method: []const u8,
    params: RawJson,
    /// The agent replays the history as session/update before the result
    /// (v1 session/load, v2 replay).
    replays: bool = false,
    /// MCP servers left out because the agent did not advertise their
    /// transport, for an `mcp_servers_not_applied` notice.
    dropped_servers: []const []const u8 = &.{},
    /// Config fields without an ACP form here, for `ignoredConfig`.
    ignored: []const []const u8 = &.{},
};

/// The session/new, session/load, or session/resume request. `config.cwd`
/// must be absolute. Model, effort, permission mode, and title are set
/// after the session opens, so they are not read here.
pub fn sessionParams(a: Allocator, ag: model.Agent, config: types.Config, request: SessionRequest, extra: ?RawJson, diag: ?*Diagnostics) Error!SessionParams {
    if (!std.fs.path.isAbsolute(config.cwd))
        return errors.fail(diag, .invalid_params, "acp: the session directory must be an absolute path, not \"{s}\"", .{config.cwd});
    const caps = ag.caps;
    var out: SessionParams = .{ .method = "session/new", .params = undefined };
    switch (request.kind) {
        .new => {},
        .@"resume" => out.method = switch (ag.generation) {
            .v2 => if (caps.resume_session) "session/resume" else return errors.unsupported(diag, "acp", "resuming a session (the agent offers no session/resume)"),
            .v1 => if (caps.resume_session) "session/resume" else if (caps.load_session) blk: {
                out.replays = true;
                break :blk "session/load";
            } else return errors.unsupported(diag, "acp", "resuming a session (the agent offers neither session/resume nor session/load)"),
        },
        .replay => {
            out.replays = true;
            out.method = switch (ag.generation) {
                .v2 => if (caps.resume_session) "session/resume" else return errors.unsupported(diag, "acp", "reading history (the agent offers no session/resume)"),
                .v1 => if (caps.load_session) "session/load" else return errors.unsupported(diag, "acp", "reading history (the agent offers no session/load)"),
            };
        },
    }
    var params: ObjectBuilder = .init(a);
    if (request.kind != .new) {
        if (request.session_id.len == 0) return errors.fail(diag, .invalid_params, "acp: {s} needs a session ID", .{out.method});
        try params.str("sessionId", request.session_id);
    }
    try params.str("cwd", config.cwd);

    var ignored: std.ArrayList([]const u8) = .empty;
    if (config.additional_directories.len > 0) {
        if (caps.additional_directories)
            try params.put("additionalDirectories", try agent.json.stringArray(a, config.additional_directories))
        else
            try ignored.append(a, "additional_directories");
    }
    // Always sent, even where optional: some agents reject a resume
    // without it.
    const servers = try mcpServers(a, ag, config, diag);
    try params.put("mcpServers", servers.list);
    if (try systemPrompt(a, caps, config, &ignored)) |prompt| try params.put("systemPrompt", prompt);
    if (request.kind == .replay and ag.generation == .v2) {
        var from: ObjectBuilder = .init(a);
        try from.str("type", "start");
        try params.put("replayFrom", from.value());
    }
    try mergeExtra(&params, extra, "extra_session_params", diag);

    try ignored.appendSlice(a, servers.ignored);
    out.params = try params.toRaw();
    out.dropped_servers = servers.dropped;
    out.ignored = ignored.items;
    return out;
}

const Servers = struct { list: Value, dropped: []const []const u8, ignored: []const []const u8 };

/// v1 stdio servers are untagged; v2 tags every server and needs an
/// absolute stdio command. Servers go in name order.
fn mcpServers(a: Allocator, ag: model.Agent, config: types.Config, diag: ?*Diagnostics) Error!Servers {
    var list: std.json.Array = .init(a);
    var dropped: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    const configured = config.mcp_servers orelse return .{ .list = .{ .array = list }, .dropped = &.{}, .ignored = &.{} };
    for (try kit.sortedKeys(a, configured.map.keys())) |name| {
        const server = configured.map.get(name).?;
        if (server.disabled) continue;
        if (server.enabled_tools.len > 0)
            return errors.fail(diag, .unsupported, "acp: mcp_servers[{s}].enabled_tools is not supported: ACP cannot restrict a server's tools", .{name});
        const transport = server.resolvedTransport();
        const advertised = switch (transport) {
            .stdio => ag.caps.mcp_stdio,
            .http => ag.caps.mcp_http,
            .sse => ag.generation == .v1 and ag.caps.mcp_sse,
        };
        if (!advertised) {
            try dropped.append(a, name);
            continue;
        }
        var entry: ObjectBuilder = .init(a);
        if (transport != .stdio or ag.generation == .v2) try entry.str("type", @tagName(transport));
        try entry.str("name", name);
        switch (transport) {
            .stdio => {
                if (ag.generation == .v2 and !std.fs.path.isAbsolute(server.command))
                    return errors.fail(diag, .invalid_params, "acp: mcp_servers[{s}].command must be an absolute path for ACP protocol version 2, not \"{s}\"", .{ name, server.command });
                try entry.str("command", server.command);
                try entry.put("args", try agent.json.stringArray(a, server.args));
                try entry.put("env", try nameValues(a, server.env));
            },
            .http, .sse => {
                try entry.str("url", server.url);
                try entry.put("headers", try nameValues(a, server.headers));
            },
        }
        try list.append(entry.value());
        inline for (.{ "cwd", "oauth", "tool_timeout_ms", "startup_timeout_ms", "always_load", "approved_tools" }) |field| {
            const v = @field(server, field);
            const set = switch (@typeInfo(@TypeOf(v))) {
                .bool => v,
                .optional => v != null,
                .int => v != 0,
                .pointer => v.len > 0,
                else => @compileError("mcp server field " ++ field),
            };
            if (set) try ignored.append(a, try std.fmt.allocPrint(a, "mcp_servers[{s}]." ++ field, .{name}));
        }
    }
    return .{ .list = .{ .array = list }, .dropped = dropped.items, .ignored = ignored.items };
}

/// ACP's `[{name, value}]` form of a string map, in name order.
fn nameValues(a: Allocator, map: ?types.StringMap) Allocator.Error!Value {
    var out: std.json.Array = .init(a);
    const m = map orelse return .{ .array = out };
    for (try kit.sortedKeys(a, m.map.keys())) |key| {
        var pair: ObjectBuilder = .init(a);
        try pair.str("name", key);
        try pair.str("value", m.map.get(key).?);
        try out.append(pair.value());
    }
    return .{ .array = out };
}

/// Override when the agent can replace its prompt (and then the appended
/// text follows it), else append; what the agent cannot take is ignored.
fn systemPrompt(a: Allocator, caps: model.AgentCaps, config: types.Config, ignored: *std.ArrayList([]const u8)) Allocator.Error!?Value {
    var texts: std.ArrayList([]const u8) = .empty;
    var mode: []const u8 = "append";
    if (config.system_prompt.len > 0) {
        if (caps.system_prompt_override) {
            mode = "override";
            try texts.append(a, config.system_prompt);
        } else try ignored.append(a, "system_prompt");
    }
    if (config.append_system_prompt.len > 0) {
        if (caps.system_prompt_append or caps.system_prompt_override)
            try texts.append(a, config.append_system_prompt)
        else
            try ignored.append(a, "append_system_prompt");
    }
    if (texts.items.len == 0) return null;
    var blocks: std.json.Array = .init(a);
    for (texts.items) |t| try blocks.append(try textBlock(a, t));
    var prompt: ObjectBuilder = .init(a);
    try prompt.str("mode", mode);
    try prompt.put("content", .{ .array = blocks });
    return prompt.value();
}

fn textBlock(a: Allocator, text: []const u8) Allocator.Error!Value {
    var block: ObjectBuilder = .init(a);
    try block.str("type", "text");
    try block.str("text", text);
    return block.value();
}

/// The session/prompt params. Image parts must carry their bytes (read
/// them with `providerkit.readPart` first) and file paths must be
/// absolute. Skills and mentions become "/name" text, as
/// `Input.plainText` writes them.
pub fn promptParams(a: Allocator, ag: model.Agent, session_id: []const u8, in: types.Input, extra: ?RawJson, diag: ?*Diagnostics) Error!RawJson {
    var blocks: std.json.Array = .init(a);
    for (try in.allParts(a)) |part| switch (part.type) {
        .text => if (part.text.len > 0) try blocks.append(try textBlock(a, part.text)),
        .skill, .mention => if (part.name.len > 0) try blocks.append(try textBlock(a, try std.mem.concat(a, u8, &.{ "/", part.name }))),
        .image => {
            if (!ag.caps.prompt_image) return errors.unsupported(diag, "acp", "image input (the agent does not accept images)");
            if (part.data.len == 0) return errors.fail(diag, .invalid_params, "acp: an image part needs its data", .{});
            var block: ObjectBuilder = .init(a);
            try block.str("type", "image");
            try block.str("data", part.data);
            try block.str("mimeType", kit.firstOf(&.{ part.media_type, kit.mediaType(part.path) }));
            try blocks.append(block.value());
        },
        .file => {
            if (part.path.len == 0) return errors.unsupported(diag, "acp", "a file part without a path");
            if (!std.fs.path.isAbsolute(part.path))
                return errors.fail(diag, .invalid_params, "acp: a file part needs an absolute path, not \"{s}\"", .{part.path});
            var block: ObjectBuilder = .init(a);
            try block.str("type", "resource_link");
            try block.str("uri", try fileUri(a, part.path));
            try block.str("name", std.fs.path.basename(part.path));
            const media = kit.firstOf(&.{ part.media_type, knownMediaType(part.path) });
            try block.strIf("mimeType", media);
            try blocks.append(block.value());
        },
    };
    if (blocks.items.len == 0) return errors.fail(diag, .invalid_params, "acp: the input is empty", .{});
    var params: ObjectBuilder = .init(a);
    try params.str("sessionId", session_id);
    try params.put("prompt", .{ .array = blocks });
    try mergeExtra(&params, extra, "extra_prompt_params", diag);
    return params.toRaw();
}

/// The media type of a known extension, or empty.
fn knownMediaType(path: []const u8) []const u8 {
    const media = kit.mediaType(path);
    return if (std.mem.eql(u8, media, "application/octet-stream")) "" else media;
}

fn fileUri(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    out.writer.writeAll("file://") catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(&out.writer, path, isPathChar) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn isPathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '/', '-', '.', '_', '~' => true,
        else => false,
    };
}

pub const PermissionOutcome = struct {
    result: RawJson,
    /// Send session/cancel too: a v1 `cancelled` answer means the client
    /// cancelled the turn.
    cancel_turn: bool = false,
};

/// The answer to a session/request_permission. Never picks an option
/// wider than the decision: a one-time allow never becomes "always", and
/// "always" falls back to a one-time allow.
pub fn permissionOutcome(a: Allocator, ask: model.PermissionAsk, resp: types.PermissionResponse, gen: model.Generation, diag: ?*Diagnostics) Error!PermissionOutcome {
    if (resp.native) |native| {
        const v = agent.json.valueOf(a, native) orelse .null;
        if (v != .object) return errors.fail(diag, .invalid_answer, "acp: a native permission answer must be an object", .{});
        const option_id = JsonView.of(v).get("optionId");
        if (option_id.isNull()) return .{ .result = native };
        for (ask.options) |o| if (std.mem.eql(u8, o.id, option_id.string())) return .{ .result = try selectedOutcome(a, o.id) };
        return errors.fail(diag, .invalid_answer, "acp: option \"{s}\" was not offered", .{option_id.string()});
    }
    const cancel: PermissionOutcome = .{ .result = .of("{\"outcome\":{\"outcome\":\"cancelled\"}}"), .cancel_turn = true };
    const pick: ?model.PermissionOption = switch (resp.decision) {
        .allow => firstOf(ask.options, .allow_once) orelse
            return errors.fail(diag, .invalid_answer, "acp: the agent offers no one-time allow", .{}),
        .allow_session, .allow_always => firstOf(ask.options, .allow_always) orelse firstOf(ask.options, .allow_once) orelse
            return errors.fail(diag, .invalid_answer, "acp: the agent offers no allow option", .{}),
        .deny => firstOf(ask.options, .reject_once) orelse firstOf(ask.options, .reject_always),
        .cancel => return cancel,
    };
    if (pick) |o| return .{ .result = try selectedOutcome(a, o.id) };
    // A deny without a reject option: v1 `cancelled` means the client
    // cancelled the turn, so it must cancel; v2 lets the turn go on.
    return switch (gen) {
        .v1 => cancel,
        .v2 => .{ .result = cancel.result },
    };
}

fn firstOf(options: []const model.PermissionOption, kind: model.PermissionOptionKind) ?model.PermissionOption {
    for (options) |o| if (o.kind == kind) return o;
    return null;
}

fn selectedOutcome(a: Allocator, option_id: []const u8) Allocator.Error!RawJson {
    var outcome: ObjectBuilder = .init(a);
    try outcome.str("outcome", "selected");
    try outcome.str("optionId", option_id);
    var result: ObjectBuilder = .init(a);
    try result.put("outcome", outcome.value());
    return result.toRaw();
}

/// The decisions `permissionOutcome` can honor for these options.
pub fn permissionDecisions(a: Allocator, options: []const model.PermissionOption) Allocator.Error![]const types.PermissionDecision {
    var out: std.ArrayList(types.PermissionDecision) = .empty;
    if (firstOf(options, .allow_once) != null) try out.append(a, .allow);
    if (firstOf(options, .allow_once) != null or firstOf(options, .allow_always) != null)
        try out.appendSlice(a, &.{ .allow_session, .allow_always });
    try out.appendSlice(a, &.{ .deny, .cancel });
    return out.items;
}

/// The sign-in request for `method`, or for the first method of type
/// `agent` when it is empty. Only methods the agent runs itself work.
pub fn loginRequest(a: Allocator, ag: model.Agent, method: []const u8, diag: ?*Diagnostics) Error!model.Request {
    const chosen: model.AuthMethod = blk: {
        for (ag.auth_methods) |m| {
            if (method.len == 0 and m.kind == .agent) break :blk m;
            if (method.len > 0 and std.mem.eql(u8, m.id, method)) break :blk m;
        }
        if (method.len == 0) return errors.unsupported(diag, "acp", "sign-in (the agent offers no method it runs itself)");
        return errors.fail(diag, .invalid_params, "acp: the agent offers no sign-in method \"{s}\"", .{method});
    };
    if (chosen.kind != .agent)
        return errors.fail(diag, .unsupported, "acp: sign-in method {s} is of type {s}, which the host must run itself", .{ chosen.id, kit.firstOf(&.{ chosen.type_name, @tagName(chosen.kind) }) });
    var params: ObjectBuilder = .init(a);
    try params.str("methodId", chosen.id);
    return .{ .method = switch (ag.generation) {
        .v1 => "authenticate",
        .v2 => "auth/login",
    }, .params = try params.toRaw() };
}

pub fn logoutRequest(ag: model.Agent, diag: ?*Diagnostics) Error!model.Request {
    return switch (ag.generation) {
        .v1 => if (ag.caps.logout) .{ .method = "logout", .params = .of("{}") } else errors.unsupported(diag, "acp", "sign-out (the agent offers no logout)"),
        .v2 => if (ag.auth_methods.len > 0) .{ .method = "auth/logout", .params = .of("{}") } else errors.unsupported(diag, "acp", "sign-out (the agent has no sign-in methods)"),
    };
}

/// Copies the fields of the JSON object `extra` over `b`. `what` names the
/// option in the error when `extra` is not an object.
pub fn mergeExtra(b: *ObjectBuilder, extra: ?RawJson, what: []const u8, diag: ?*Diagnostics) Error!void {
    const raw = extra orelse return;
    const v = agent.json.valueOf(b.a, raw) orelse .null;
    if (v != .object) return errors.fail(diag, .invalid_params, "acp: {s} must be a JSON object", .{what});
    try b.putAll(v.object);
}

test {
    _ = @import("encode_test.zig");
}
