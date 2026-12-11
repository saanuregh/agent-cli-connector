//! The initialize request: what a CLI version reads from it instead of the
//! command line, the request itself with the host hooks, and the checks of
//! its response.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Value = std.json.Value;
const Diagnostics = agent.Diagnostics;
const kit = agent.providerkit;

const options = @import("options.zig");
const launch_mod = @import("launch.zig");
const crons = @import("crons.zig");
const ClaudeSession = @import("session.zig").ClaudeSession;
const Provider = @import("provider.zig").Provider;

/// Hook events the effort hooks observe, in callback ID order.
pub const effort_hook_events = [_][]const u8{ "PostToolUse", "PreToolUse", "SubagentStop" };
/// Callback IDs of the host hooks: the prefix and the hook's index in
/// `SessionOptions.hooks`.
pub const host_hook_prefix = "host_";
/// The first Claude Code versions that read MCP servers, and settings,
/// disallowed tools, additional directories, and managed settings, from
/// the initialize request.
const mcp_in_initialize_version = "2.1.326";
const fields_in_initialize_version = "2.1.327";

/// The CLI version from `claude --version`, read once per provider;
/// launches choose from it what goes in the initialize request. Like
/// `check`, it runs the provider's executable without `Config.command_prefix`.
pub const VersionProbe = struct {
    mutex: Io.Mutex = .init,
    done: bool = false,
    buffer: [64]u8 = undefined,
    len: usize = 0,

    /// The version, copied into `a`; "" when unknown.
    pub fn get(probe: *VersionProbe, provider: *Provider, a: Allocator) Allocator.Error![]const u8 {
        const io = provider.env.io;
        probe.mutex.lockUncancelable(io);
        defer probe.mutex.unlock(io);
        if (!probe.done) {
            // An unknown version keeps the command-line delivery that every
            // version reads; a CLI that cannot run fails the launch itself.
            const out = kit.process.output(provider.env, a, &.{ provider.path(), "--version" }, provider.options.env, null) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
            const version = kit.parseVersion(out);
            probe.len = @min(version.len, probe.buffer.len);
            @memcpy(probe.buffer[0..probe.len], version[0..probe.len]);
            probe.done = true;
        }
        return a.dupe(u8, probe.buffer[0..probe.len]);
    }
};

/// What a CLI version reads from the initialize request.
pub const Delivery = struct {
    mcp_servers: bool = false,
    /// settings, disallowedTools, additionalDirectories, managedSettings.
    fields: bool = false,

    pub fn of(version: []const u8) Delivery {
        if (version.len == 0) return .{};
        return .{
            .mcp_servers = kit.compareVersions(version, mcp_in_initialize_version) >= 0,
            .fields = kit.compareVersions(version, fields_in_initialize_version) >= 0,
        };
    }
};

/// The launch values sent in the initialize request instead of on the
/// command line, which keeps secrets and long values off it.
pub const Values = struct {
    delivery: Delivery,
    /// MCP servers in the CLI's config shape; null when none go.
    mcp_servers: ?Value = null,
    settings: ?Value = null,
    managed_settings: ?Value = null,
    disallowed_tools: bool = false,
    additional_directories: bool = false,

    pub fn any(values: Values) bool {
        return values.mcp_servers != null or values.managed_settings != null or values.fieldCount() > 0;
    }

    pub fn fieldCount(values: Values) usize {
        return @as(usize, @intFromBool(values.settings != null)) + @intFromBool(values.disallowed_tools) + @intFromBool(values.additional_directories);
    }
};

/// Picks the launch values the CLI reads from initialize. Settings and
/// managed settings go there only as inline objects; a file path stays on
/// the command line, as the TypeScript SDK does.
pub fn pickValues(a: Allocator, cfg: types.Config, session_options: options.SessionOptions, delivery: Delivery, diag: ?*Diagnostics) errors.Error!Values {
    var out: Values = .{ .delivery = delivery };
    if (delivery.mcp_servers) {
        const servers = try launch_mod.mcpConfig(a, cfg.mcp_servers);
        if (servers.object.count() > 0) out.mcp_servers = servers;
    }
    if (!delivery.fields) return out;
    out.settings = inlineObject(a, try launch_mod.mergedSettings(a, session_options.settings, session_options.sandbox, diag));
    if (session_options.managed_settings) |managed| out.managed_settings = inlineObject(a, try launch_mod.settingsArg(a, managed));
    out.disallowed_tools = cfg.disallowed_tools.len > 0;
    out.additional_directories = cfg.additional_directories.len > 0;
    return out;
}

/// `text` as a JSON object when it is one, else null (such as a path).
fn inlineObject(a: Allocator, text: []const u8) ?Value {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return null;
    const value = agent.json.parseValue(a, trimmed) orelse return null;
    return if (value == .object) value else null;
}

/// Checks the initialize response the way the TypeScript SDK does: a
/// field sent in the request that the CLI does not confirm fails the
/// start, except MCP servers it read but did not load, which is a warning.
/// A blocking host hook needs a CLI that honors onFailure.
pub fn checkApplied(claude: *ClaudeSession, a: Allocator, values: Values, session_options: options.SessionOptions, response: JsonView, diag: ?*Diagnostics) errors.Error!void {
    for (session_options.hooks) |hook| if (hook.block_on_failure and !response.flag("hook_on_failure_supported")) {
        return errors.fail(diag, .unsupported, "claude: this Claude Code does not honor block_on_failure on hooks; update it or drop block_on_failure", .{});
    };
    var missing: std.ArrayList([]const u8) = .empty;
    if (values.managed_settings != null and !response.flag("managed_settings_applied")) try missing.append(a, "managed settings");
    if (values.settings != null and !response.flag("settings_applied")) try missing.append(a, "settings");
    if (values.disallowed_tools and !response.flag("disallowed_tools_applied")) try missing.append(a, "disallowed tools");
    if (values.additional_directories and !response.flag("additional_directories_applied")) try missing.append(a, "additional directories");
    if (values.mcp_servers != null) {
        const applied = response.get("mcp_servers_applied").v;
        if (applied == null or applied.? != .bool) {
            try missing.append(a, "MCP servers");
        } else if (!applied.?.bool) {
            claude.emit(.{ .payload = .{ .notice = .{
                .level = .warning,
                .code = types.notice_code.mcp_servers_not_applied,
                .message = "claude: the CLI did not load the MCP servers sent in the initialize request; the session may run without them",
            } } });
        }
    }
    if (missing.items.len == 0) return;
    return errors.failWith(diag, .{
        .kind = .protocol,
        .code = types.error_code.initialize_fields_not_delivered,
        .message = try std.fmt.allocPrint(a, "claude: Claude Code did not confirm the {s} sent in the initialize request", .{try std.mem.join(a, ", ", missing.items)}),
    });
}

/// The initialize request for the session's settings.
pub fn request(claude: *ClaudeSession, a: Allocator, cfg: types.Config, session_options: options.SessionOptions, values: Values) Allocator.Error![]const u8 {
    var out: ObjectBuilder = .init(a);
    var hooks: ObjectBuilder = .init(a);
    if (session_options.track_subagent_effort) {
        // Observation-only hooks that read the effort a subagent runs at,
        // which the CLI reports only to hooks.
        for (effort_hook_events, 0..) |event, n| {
            var entry: ObjectBuilder = .init(a);
            try entry.put("hookCallbackIds", try agent.json.stringArray(a, &.{try std.fmt.allocPrint(a, "hook_{d}", .{n})}));
            try addHook(a, &hooks, event, entry.value());
        }
    }
    for (session_options.hooks, 0..) |hook, n| {
        var entry: ObjectBuilder = .init(a);
        try entry.strIf("matcher", hook.matcher);
        try entry.put("hookCallbackIds", try agent.json.stringArray(a, &.{try std.fmt.allocPrint(a, host_hook_prefix ++ "{d}", .{n})}));
        if (hook.timeout_ms > 0) try entry.put("timeout", .{ .integer = @divFloor(hook.timeout_ms + 999, 1000) });
        if (hook.block_on_failure) try entry.str("onFailure", "block");
        try addHook(a, &hooks, hook.event, entry.value());
    }
    // Observation-only hooks that list the session's crons and wakeups
    // (crons.zig), which the CLI reports only to these hooks.
    for (crons.hook_events, 0..) |event, n| {
        var entry: ObjectBuilder = .init(a);
        try entry.put("hookCallbackIds", try agent.json.stringArray(a, &.{try std.fmt.allocPrint(a, crons.callback_prefix ++ "{d}", .{n})}));
        try addHook(a, &hooks, event, entry.value());
    }
    if (hooks.map.count() > 0) try out.put("hooks", hooks.value());
    if (claude.tools) |tools| {
        try out.put("sdkMcpServers", try agent.json.stringArray(a, &.{tools.name}));
        if (try launch_mod.toolServerSettings(claude, a)) |settings| {
            var configs: ObjectBuilder = .init(a);
            try configs.put(tools.name, settings);
            try out.put("sdkMcpServerConfigs", configs.value());
        }
    }
    if (cfg.output_schema) |schema| try out.put("jsonSchema", agent.json.valueOf(a, schema) orelse .null);
    if (session_options.system_prompt_blocks.len > 0) {
        try out.put("systemPrompt", try agent.json.stringArray(a, session_options.system_prompt_blocks));
    } else if (cfg.system_prompt.len > 0) {
        try out.put("systemPrompt", try agent.json.stringArray(a, &.{cfg.system_prompt}));
    }
    try out.strIf("appendSystemPrompt", cfg.append_system_prompt);
    try out.strIf("planModeInstructions", session_options.plan_mode_instructions);
    if (session_options.system_prompt_snapshot) |snapshot| try out.put("systemPromptSnapshot", .{ .bool = snapshot });
    try out.strIf("appendSubagentSystemPrompt", session_options.append_subagent_system_prompt);
    if (session_options.tool_aliases) |aliases| try out.put("toolAliases", agent.json.valueOf(a, aliases) orelse .null);
    if (session_options.exclude_dynamic_sections) try out.put("excludeDynamicSections", .{ .bool = true });
    if (session_options.agents) |agents| try out.put("agents", agent.json.valueOf(a, agents) orelse .null);
    try out.strIf("title", cfg.title);
    if (session_options.skills) |skills| if (!launch_mod.allSkills(skills)) try out.put("skills", try agent.json.stringArray(a, skills));
    if (session_options.prompt_suggestions) try out.put("promptSuggestions", .{ .bool = true });
    if (session_options.agent_progress_summaries) try out.put("agentProgressSummaries", .{ .bool = true });
    try out.put("forwardSubagentText", .{ .bool = !session_options.hide_subagent_text });
    if (!session_options.no_per_task_stop_affordance) try out.put("perTaskStopAffordance", .{ .bool = true });
    if (session_options.supported_dialog_kinds.len > 0) try out.put("supportedDialogKinds", try agent.json.stringArray(a, session_options.supported_dialog_kinds));
    if (session_options.ask_when_auto_mode_cannot_check) try out.put("askWhenAutoModeCannotCheck", .{ .bool = true });
    if (values.managed_settings) |managed| try out.put("managedSettings", managed);
    if (values.settings) |settings| try out.put("settings", settings);
    if (values.disallowed_tools) try out.put("disallowedTools", try agent.json.stringArray(a, cfg.disallowed_tools));
    if (values.additional_directories) try out.put("additionalDirectories", try agent.json.stringArray(a, cfg.additional_directories));
    if (values.mcp_servers) |servers| try out.put("mcpServers", servers);
    return agent.json.mergeObject(a, try agent.json.encodeValue(a, out.value()), session_options.extra_initialize);
}

/// Appends a hook matcher to the matchers of `event`.
fn addHook(a: Allocator, hooks: *ObjectBuilder, event: []const u8, matcher: Value) Allocator.Error!void {
    if (hooks.map.getPtr(event)) |list| if (list.* == .array) return list.array.append(matcher);
    var list: std.json.Array = .init(a);
    try list.append(matcher);
    try hooks.put(event, .{ .array = list });
}
