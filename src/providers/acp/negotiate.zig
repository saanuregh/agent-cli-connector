//! The initialize handshake: builds one request both generations can
//! read, reads the result into `model.Agent` (its shape decides the
//! generation), and narrows a session's capabilities to what the agent
//! advertised.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Value = std.json.Value;
const kit = agent.providerkit;
const Options = @import("options.zig").Options;
const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const config = @import("config.zig");

pub const Error = errors.Error;

/// The version to ask for: version 1 whenever client fs or terminal is on,
/// because version 2 removed both.
pub fn requestedVersion(opts: Options) u16 {
    if (opts.client_fs or opts.client_terminal) return 1;
    return opts.protocolVersion();
}

/// The initialize params. Asking for version 2 sends the v2 members and
/// the v1 members together, so a v1-only agent still reads real client
/// capabilities. `extra_client_capabilities` goes into both capability
/// objects.
pub fn initializeParams(a: Allocator, opts: Options, diag: ?*Diagnostics) Error!RawJson {
    const version = requestedVersion(opts);
    var info: ObjectBuilder = .init(a);
    try info.str("name", kit.firstOf(&.{ opts.client_name, "agent-cli-connector" }));
    try info.strIf("title", opts.client_title);
    try info.str("version", kit.firstOf(&.{ opts.client_version, agent.rpc.library_version }));

    var params: ObjectBuilder = .init(a);
    try params.put("protocolVersion", .{ .integer = version });
    if (version >= 2) {
        try params.put("info", info.value());
        var caps: ObjectBuilder = .init(a);
        try caps.put("elicitation", try elicitation(a));
        try encode.mergeExtra(&caps, opts.extra_client_capabilities, "extra_client_capabilities", diag);
        try params.put("capabilities", caps.value());
    }
    // v1 agents send notices, compaction, boolean options, plan updates,
    // and elicitations only to clients that declare them.
    var caps: ObjectBuilder = .init(a);
    if (opts.client_fs) {
        var fs: ObjectBuilder = .init(a);
        try fs.put("readTextFile", .{ .bool = true });
        try fs.put("writeTextFile", .{ .bool = true });
        try caps.put("fs", fs.value());
    }
    if (opts.client_terminal) try caps.put("terminal", .{ .bool = true });
    var session: ObjectBuilder = .init(a);
    try session.put("notices", emptyObject(a));
    try session.put("compaction", emptyObject(a));
    var config_options: ObjectBuilder = .init(a);
    try config_options.put("boolean", emptyObject(a));
    try session.put("configOptions", config_options.value());
    try caps.put("session", session.value());
    try caps.put("plan", emptyObject(a));
    try caps.put("elicitation", try elicitation(a));
    try encode.mergeExtra(&caps, opts.extra_client_capabilities, "extra_client_capabilities", diag);
    try params.put("clientCapabilities", caps.value());
    try params.put("clientInfo", info.value());
    return params.toRaw();
}

fn emptyObject(a: Allocator) Value {
    return (ObjectBuilder.init(a)).value();
}

fn elicitation(a: Allocator) Allocator.Error!Value {
    var e: ObjectBuilder = .init(a);
    try e.put("form", emptyObject(a));
    try e.put("url", emptyObject(a));
    return e.value();
}

/// Reads an initialize result. An `info` object means version 2; anything
/// else is version 1. A `protocolVersion` that disagrees with the shape
/// only sets `warning`, because shipped agents do that.
pub fn readResult(a: Allocator, requested: u16, result: JsonView, diag: ?*Diagnostics) Error!model.Agent {
    const version_field = result.get("protocolVersion");
    const is_number = if (version_field.v) |v| v == .integer or v == .number_string else false;
    if (!is_number)
        return errors.fail(diag, .protocol, "acp: the initialize result has no protocolVersion", .{});
    const version = version_field.integer();
    if (version < 1 or version > requested)
        return errors.fail(diag, .protocol, "acp: the agent chose protocol version {d}, but version {d} was requested{s}", .{
            version, requested, if (requested < 2) "; set max_protocol_version to 2 to allow version 2" else "",
        });
    const info = result.get("info");
    const gen: model.Generation = if (info.object() != null) .v2 else .v1;
    if (gen == .v2 and requested < 2)
        return errors.fail(diag, .protocol, "acp: the agent answered a version 1 request in the version 2 shape; set max_protocol_version to 2", .{});
    var out: model.Agent = .{
        .generation = gen,
        .protocol_version = @intCast(version),
        .raw = try result.raw(a),
    };
    if (version != gen.number()) out.warning = try std.fmt.allocPrint(a, "the agent reported protocol version {d} but answered in the version {d} shape; using version {d}", .{ version, gen.number(), gen.number() });
    switch (gen) {
        .v1 => {
            const agent_info = result.get("agentInfo");
            out.name = agent_info.str("name");
            out.title = agent_info.str("title");
            out.version = agent_info.str("version");
            out.auth_methods = try decode.authMethods(a, .v1, result.get("authMethods"));
            out.caps = v1Caps(result.get("agentCapabilities"));
        },
        .v2 => {
            out.name = info.str("name");
            out.title = info.str("title");
            out.version = info.str("version");
            out.auth_methods = try decode.authMethods(a, .v2, result.get("authMethods"));
            out.caps = v2Caps(result.get("capabilities"));
            // v2 requires auth/logout of any agent with sign-in methods.
            out.caps.logout = out.auth_methods.len > 0;
        },
    }
    return out;
}

/// A support marker: v2 `{}` objects, v1 objects or booleans.
fn marker(v: JsonView) bool {
    const value = v.v orelse return false;
    return value == .object or (value == .bool and value.bool);
}

fn v1Caps(c: JsonView) model.AgentCaps {
    const session = c.get("sessionCapabilities");
    const prompt = c.get("promptCapabilities");
    const mcp = c.get("mcpCapabilities");
    const system_prompt = session.get("systemPrompt");
    return .{
        .load_session = c.flag("loadSession"),
        .resume_session = marker(session.get("resume")),
        .list_sessions = marker(session.get("list")),
        .close_session = marker(session.get("close")),
        .delete_session = marker(session.get("delete")),
        .set_title = marker(session.get("title")),
        .session_options = marker(session.get("options")),
        .additional_directories = marker(session.get("additionalDirectories")),
        .system_prompt_append = marker(system_prompt),
        .system_prompt_override = marker(system_prompt.get("mode").get("override")),
        .prompt_image = marker(prompt.get("image")),
        .prompt_embedded_context = marker(prompt.get("embeddedContext")),
        // Every v1 agent must take stdio servers.
        .mcp_stdio = true,
        .mcp_http = marker(mcp.get("http")),
        .mcp_sse = marker(mcp.get("sse")),
        .auth_status = marker(c.get("auth").get("status")),
        .logout = marker(c.get("auth").get("logout")),
    };
}

fn v2Caps(c: JsonView) model.AgentCaps {
    const session = c.get("session");
    // A `session` group requires the baseline lifecycle methods.
    const baseline = marker(session);
    const system_prompt = session.get("systemPrompt");
    return .{
        .resume_session = baseline,
        .list_sessions = baseline,
        .close_session = baseline,
        .delete_session = marker(session.get("delete")),
        .set_title = marker(session.get("title")),
        .session_options = marker(session.get("options")),
        .additional_directories = marker(session.get("additionalDirectories")),
        .system_prompt_append = marker(system_prompt),
        .system_prompt_override = marker(system_prompt.get("mode").get("override")),
        .prompt_image = marker(session.get("prompt").get("image")),
        .prompt_embedded_context = marker(session.get("prompt").get("embeddedContext")),
        .mcp_stdio = marker(session.get("mcp").get("stdio")),
        .mcp_http = marker(session.get("mcp").get("http")),
        .auth_status = marker(c.get("auth").get("status")),
    };
}

/// `base` (a session's capabilities after `initSession`) narrowed to what
/// the agent advertised and the options it offers. A flag `base` lacks
/// stays off.
pub fn capabilities(a: Allocator, base: types.Capabilities, ag: model.Agent, opts: Options, options: []const model.ConfigOption) Allocator.Error!types.Capabilities {
    const caps = ag.caps;
    var c = base;
    c.images = base.images and caps.prompt_image;
    c.set_model = base.set_model and config.find(options, .model) != null;
    c.set_effort = base.set_effort and config.find(options, .thought_level) != null;
    c.set_permission_mode = base.set_permission_mode and config.find(options, .mode) != null;
    c.permission_modes = if (c.set_permission_mode) try config.permissionModes(a, options) else &.{};
    c.set_title = base.set_title and caps.set_title;
    c.system_prompt = base.system_prompt and (caps.system_prompt_append or caps.system_prompt_override);
    c.mcp_servers = base.mcp_servers and (caps.mcp_stdio or caps.mcp_http or caps.mcp_sse);
    c.resume_session = base.resume_session and (caps.resume_session or caps.load_session);
    c.list_sessions = base.list_sessions and caps.list_sessions;
    c.read_history = base.read_history and switch (ag.generation) {
        .v1 => caps.load_session,
        .v2 => caps.resume_session,
    };
    c.delete_session = base.delete_session and caps.delete_session;
    c.login = base.login and hasAgentMethod(ag.auth_methods);
    // v2 streams tool content and terminal output and reports work the
    // agent starts itself; v1 streams only the client terminals it runs.
    c.tool_output_stream = base.tool_output_stream and (ag.generation == .v2 or opts.client_terminal);
    c.background_turns = base.background_turns and ag.generation == .v2;
    return c;
}

fn hasAgentMethod(methods: []const model.AuthMethod) bool {
    for (methods) |m| if (m.kind == .agent) return true;
    return false;
}

// ---------------------------------------------------------------- tests

test "initialize params per requested version" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const common_v1 =
        \\"clientCapabilities":{"session":{"notices":{},"compaction":{},"configOptions":{"boolean":{}}},"plan":{},"elicitation":{"form":{},"url":{}}}
    ;
    const cases = [_]struct { []const u8, Options, []const u8 }{
        .{
            "default asks for 1", .{ .command = &.{"x"} },
            "{\"protocolVersion\":1," ++ common_v1 ++
                \\,"clientInfo":{"name":"agent-cli-connector","version":"
            ++ agent.rpc.library_version ++ "\"}}",
        },
        .{
            "fs and terminal on v1", .{ .command = &.{"x"}, .client_fs = true, .client_terminal = true, .client_name = "host", .client_title = "Host", .client_version = "9" },
            \\{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":true,"writeTextFile":true},"terminal":true,"session":{"notices":{},"compaction":{},"configOptions":{"boolean":{}}},"plan":{},"elicitation":{"form":{},"url":{}}},"clientInfo":{"name":"host","title":"Host","version":"9"}}
        },
        .{
            "2 sends both shapes and merges extra into both", .{ .command = &.{"x"}, .max_protocol_version = 2, .client_name = "host", .client_version = "9", .extra_client_capabilities = .of("{\"_meta\":{\"k\":1}}") },
            \\{"protocolVersion":2,"info":{"name":"host","version":"9"},"capabilities":{"elicitation":{"form":{},"url":{}},"_meta":{"k":1}},"clientCapabilities":{"session":{"notices":{},"compaction":{},"configOptions":{"boolean":{}}},"plan":{},"elicitation":{"form":{},"url":{}},"_meta":{"k":1}},"clientInfo":{"name":"host","version":"9"}}
        },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[2], (try initializeParams(a, c[1], null)).bytes);
    }
    try std.testing.expectEqual(@as(u16, 1), requestedVersion(.{ .command = &.{"x"}, .client_fs = true }));
    try std.testing.expectEqual(@as(u16, 2), requestedVersion(.{ .command = &.{"x"}, .max_protocol_version = 2 }));
    try std.testing.expectEqual(@as(u16, 1), requestedVersion(.{ .command = &.{"x"} }));
    try std.testing.expectError(error.InvalidParams, initializeParams(a, .{ .command = &.{"x"}, .extra_client_capabilities = .of("true") }, null));
}

test "read initialize results: v1, v2, dual, odd, and invalid" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v1_result =
        \\{"protocolVersion":1,"agentInfo":{"name":"goose","title":"Goose","version":"1.2"},"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"embeddedContext":true},"mcpCapabilities":{"http":true,"sse":false},"sessionCapabilities":{"list":{},"resume":{},"close":{},"delete":null,"title":{},"systemPrompt":{"mode":{"override":{}}},"additionalDirectories":{},"options":{}},"auth":{"logout":{},"status":{}}},"authMethods":[{"id":"oauth","name":"Sign in"}]}
    ;
    const v2_result =
        \\{"protocolVersion":2,"info":{"name":"claude-agent-acp","version":"0.117"},"capabilities":{"session":{"prompt":{"image":{}},"mcp":{"stdio":{},"http":{}},"delete":{},"systemPrompt":{}},"auth":{"status":{}}},"authMethods":[{"type":"agent","methodId":"login","name":"Log in"}]}
    ;
    const odd_result =
        \\{"protocolVersion":2,"agentInfo":{"name":"antigravity","version":"1"},"agentCapabilities":{"loadSession":true}}
    ;
    const Case = struct { name: []const u8, requested: u16, json: []const u8, want: model.Agent = .{}, err: ?Error = null, message: []const u8 = "" };
    const cases = [_]Case{
        .{ .name = "v1", .requested = 1, .json = v1_result, .want = .{
            .generation = .v1,
            .protocol_version = 1,
            .name = "goose",
            .title = "Goose",
            .version = "1.2",
            .caps = .{ .load_session = true, .resume_session = true, .list_sessions = true, .close_session = true, .set_title = true, .session_options = true, .additional_directories = true, .system_prompt_append = true, .system_prompt_override = true, .prompt_image = true, .prompt_embedded_context = true, .mcp_stdio = true, .mcp_http = true, .auth_status = true, .logout = true },
            .auth_methods = &.{.{ .id = "oauth", .name = "Sign in" }},
        } },
        .{ .name = "dual agent asked for 2 answers 1 in the v1 shape", .requested = 2, .json = v1_result, .want = .{
            .generation = .v1,
            .protocol_version = 1,
            .name = "goose",
            .title = "Goose",
            .version = "1.2",
            .caps = .{ .load_session = true, .resume_session = true, .list_sessions = true, .close_session = true, .set_title = true, .session_options = true, .additional_directories = true, .system_prompt_append = true, .system_prompt_override = true, .prompt_image = true, .prompt_embedded_context = true, .mcp_stdio = true, .mcp_http = true, .auth_status = true, .logout = true },
            .auth_methods = &.{.{ .id = "oauth", .name = "Sign in" }},
        } },
        .{ .name = "v2", .requested = 2, .json = v2_result, .want = .{
            .generation = .v2,
            .protocol_version = 2,
            .name = "claude-agent-acp",
            .version = "0.117",
            .caps = .{ .resume_session = true, .list_sessions = true, .close_session = true, .delete_session = true, .system_prompt_append = true, .prompt_image = true, .mcp_stdio = true, .mcp_http = true, .auth_status = true, .logout = true },
            .auth_methods = &.{.{ .id = "login", .name = "Log in", .type_name = "agent" }},
        } },
        .{ .name = "odd: version 2 in the v1 shape runs v1 with a warning", .requested = 2, .json = odd_result, .want = .{
            .generation = .v1,
            .protocol_version = 2,
            .name = "antigravity",
            .version = "1",
            .caps = .{ .load_session = true, .mcp_stdio = true },
            .warning = "the agent reported protocol version 2 but answered in the version 1 shape; using version 1",
        } },
        .{ .name = "v2 shape for a v1 request", .requested = 1, .json = v2_result, .err = error.Protocol, .message = "max_protocol_version" },
        .{ .name = "a version above the request", .requested = 1, .json = odd_result, .err = error.Protocol, .message = "protocol version 2" },
        .{ .name = "version zero", .requested = 2, .json = "{\"protocolVersion\":0,\"agentCapabilities\":{}}", .err = error.Protocol, .message = "protocol version 0" },
        .{ .name = "no version", .requested = 2, .json = "{\"agentCapabilities\":{}}", .err = error.Protocol, .message = "protocolVersion" },
        .{ .name = "not an object", .requested = 1, .json = "[]", .err = error.Protocol, .message = "protocolVersion" },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        var diag: Diagnostics = .{};
        const got = readResult(a, c.requested, JsonView.parseBytes(a, c.json), &diag);
        if (c.err) |e| {
            try std.testing.expectError(e, got);
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, c.message) != null);
            continue;
        }
        var want = c.want;
        want.raw = .of(c.json);
        try std.testing.expectEqualDeep(want, try got);
    }
    // The library's own reader keeps numbers as written.
    const kept = try readResult(a, 1, .of(agent.json.parseValue(a, "{\"protocolVersion\":1}")), null);
    try std.testing.expectEqual(@as(u16, 1), kept.protocol_version);
}

test "session capabilities narrow to the agent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: types.Capabilities = .{
        .streaming = true,
        .images = true,
        .set_model = true,
        .set_effort = true,
        .set_permission_mode = true,
        .set_title = true,
        .system_prompt = true,
        .mcp_servers = true,
        .resume_session = true,
        .list_sessions = true,
        .read_history = true,
        .delete_session = true,
        .login = true,
        .tool_output_stream = true,
        .background_turns = true,
        .call = true,
        .plans = true,
    };
    const options = [_]model.ConfigOption{
        .{ .id = "llm", .category = "model" },
        .{ .id = "mode", .category = "mode", .choices = &.{ .{ .value = "ask" }, .{ .value = "code" } }, .via = .mode },
    };
    const v1 = try capabilities(a, base, .{
        .generation = .v1,
        .caps = .{ .load_session = true, .mcp_stdio = true, .system_prompt_append = true },
        .auth_methods = &.{.{ .id = "tty", .kind = .terminal }},
    }, .{ .command = &.{"x"} }, &options);
    try std.testing.expectEqualDeep(types.Capabilities{
        .streaming = true,
        .set_model = true,
        .set_permission_mode = true,
        .permission_modes = &.{ "ask", "code" },
        .system_prompt = true,
        .mcp_servers = true,
        .resume_session = true,
        .read_history = true,
        .call = true,
        .plans = true,
    }, v1);

    const v1_terminal = try capabilities(a, base, .{ .generation = .v1 }, .{ .command = &.{"x"}, .client_terminal = true }, &.{});
    try std.testing.expect(v1_terminal.tool_output_stream);
    try std.testing.expect(!v1_terminal.mcp_servers);

    const v2 = try capabilities(a, base, .{
        .generation = .v2,
        .caps = .{ .resume_session = true, .list_sessions = true, .delete_session = true, .set_title = true, .prompt_image = true, .mcp_http = true },
        .auth_methods = &.{.{ .id = "login" }},
    }, .{ .command = &.{"x"}, .max_protocol_version = 2 }, &.{});
    try std.testing.expectEqualDeep(types.Capabilities{
        .streaming = true,
        .images = true,
        .set_title = true,
        .mcp_servers = true,
        .resume_session = true,
        .list_sessions = true,
        .read_history = true,
        .delete_session = true,
        .login = true,
        .tool_output_stream = true,
        .background_turns = true,
        .call = true,
        .plans = true,
    }, v2);

    // A flag the base lacks stays off.
    const narrow = try capabilities(a, .{}, .{ .generation = .v2, .caps = .{ .prompt_image = true } }, .{ .command = &.{"x"} }, &options);
    try std.testing.expect(!narrow.images and !narrow.set_model and !narrow.background_turns);
    try std.testing.expectEqual(@as(usize, 0), narrow.permission_modes.len);
}
