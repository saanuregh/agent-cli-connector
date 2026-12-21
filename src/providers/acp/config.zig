//! Finds config options by category and builds the request that sets one:
//! `session/set_config_option`, v1 `session/set_mode`, or the legacy
//! `session/set_model`, as the option's `via` says.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const errors = agent.providerkit.errors;
const Diagnostics = errors.Diagnostics;
const ObjectBuilder = agent.json.ObjectBuilder;
const model = @import("model.zig");

pub const Error = errors.Error;

/// The first option of `category`.
pub fn find(options: []const model.ConfigOption, category: model.Category) ?model.ConfigOption {
    for (options) |o| if (isCategory(o, category)) return o;
    return null;
}

/// Whether `option` is of `category`. A select option of category
/// `thinking` (Mistral Vibe) counts as `thought_level`.
fn isCategory(option: model.ConfigOption, category: model.Category) bool {
    if (std.mem.eql(u8, option.category, @tagName(category))) return true;
    return category == .thought_level and option.kind == .select and std.mem.eql(u8, option.category, "thinking");
}

/// The values of the mode option: the session's permission modes.
pub fn permissionModes(a: Allocator, options: []const model.ConfigOption) Allocator.Error![]const []const u8 {
    const mode = find(options, .mode) orelse return &.{};
    const out = try a.alloc([]const u8, mode.choices.len);
    for (mode.choices, out) |c, *v| v.* = c.value;
    return out;
}

/// The request that sets the option of `category` to `value`. Fails with
/// `unsupported` when the agent offers no such option or not that value.
pub fn setterRequest(a: Allocator, gen: model.Generation, session_id: []const u8, options: []const model.ConfigOption, category: model.Category, value: []const u8, diag: ?*Diagnostics) Error!model.Request {
    const option = find(options, category) orelse
        return errors.fail(diag, .unsupported, "acp: the agent offers no {t} option", .{category});
    var params: ObjectBuilder = .init(a);
    try params.str("sessionId", session_id);
    switch (option.kind) {
        .other => return errors.fail(diag, .unsupported, "acp: the {t} option {s} cannot be set: its type is unknown", .{ category, option.id }),
        .boolean => {
            const on = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else return errors.fail(diag, .invalid_params, "acp: the {t} option {s} is a switch: use true or false, not \"{s}\"", .{ category, option.id, value });
            try params.str("configId", option.id);
            try params.str("type", "boolean");
            try params.put("value", .{ .bool = on });
            return .{ .method = "session/set_config_option", .params = try params.toRaw() };
        },
        .select => if (option.choices.len > 0 and !offers(option, value)) {
            const names = try a.alloc([]const u8, option.choices.len);
            for (option.choices, names) |c, *n| n.* = c.value;
            return errors.fail(diag, .unsupported, "acp: {t} \"{s}\" is not offered ({s})", .{ category, value, try std.mem.join(a, ", ", names) });
        },
    }
    const method = switch (option.via) {
        .config_option => blk: {
            try params.str("configId", option.id);
            // v1 marks only boolean values; v2 tags every value.
            if (gen == .v2) try params.str("type", "id");
            try params.str("value", value);
            break :blk "session/set_config_option";
        },
        .mode => blk: {
            try params.str("modeId", value);
            break :blk "session/set_mode";
        },
        .legacy_model => blk: {
            try params.str("modelId", value);
            break :blk "session/set_model";
        },
    };
    return .{ .method = method, .params = try params.toRaw() };
}

fn offers(option: model.ConfigOption, value: []const u8) bool {
    for (option.choices) |c| if (std.mem.eql(u8, c.value, value)) return true;
    return false;
}

/// `options` with the option `id` set to `value`, for setters whose result
/// carries no option list.
pub fn withCurrent(a: Allocator, options: []const model.ConfigOption, id: []const u8, value: []const u8) Allocator.Error![]const model.ConfigOption {
    const out = try a.dupe(model.ConfigOption, options);
    for (out) |*o| if (std.mem.eql(u8, o.id, id)) {
        o.current = value;
    };
    return out;
}

// ---------------------------------------------------------------- tests

const sample = [_]model.ConfigOption{
    .{ .id = "llm", .name = "Model", .category = "model", .current = "fast", .choices = &.{ .{ .value = "fast" }, .{ .value = "smart" } } },
    .{ .id = "effort", .name = "Effort", .category = "thought_level", .current = "low", .choices = &.{ .{ .value = "low" }, .{ .value = "high" } } },
    .{ .id = "mode", .name = "Mode", .category = "mode", .current = "ask", .choices = &.{ .{ .value = "ask" }, .{ .value = "code" } }, .via = .mode },
    .{ .id = "model", .name = "Model", .category = "model", .current = "old", .via = .legacy_model },
};
const boolean_effort = [_]model.ConfigOption{
    .{ .id = "think", .name = "Thinking", .category = "thought_level", .kind = .boolean, .current = "false" },
};
const legacy_only = [_]model.ConfigOption{
    .{ .id = "model", .name = "Model", .category = "model", .current = "m1", .choices = &.{.{ .value = "m1" }}, .via = .legacy_model },
};
const thinking_select = [_]model.ConfigOption{
    .{ .id = "think", .name = "Thinking", .category = "thinking", .kind = .boolean, .current = "false" },
    .{ .id = "reasoning", .name = "Reasoning", .category = "thinking", .current = "low", .choices = &.{ .{ .value = "low" }, .{ .value = "max" } } },
};
const other_kind = [_]model.ConfigOption{
    .{ .id = "x", .name = "X", .category = "model", .kind = .other },
};

test "setter requests by via and generation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        gen: model.Generation,
        options: []const model.ConfigOption,
        category: model.Category,
        value: []const u8,
        method: []const u8 = "",
        params: []const u8 = "",
        err: ?Error = null,
        message: []const u8 = "",
    };
    const cases = [_]Case{
        .{ .gen = .v1, .options = &sample, .category = .model, .value = "smart", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"llm\",\"value\":\"smart\"}" },
        .{ .gen = .v2, .options = &sample, .category = .model, .value = "smart", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"llm\",\"type\":\"id\",\"value\":\"smart\"}" },
        .{ .gen = .v2, .options = &sample, .category = .thought_level, .value = "high", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"effort\",\"type\":\"id\",\"value\":\"high\"}" },
        .{ .gen = .v1, .options = &sample, .category = .mode, .value = "code", .method = "session/set_mode", .params = "{\"sessionId\":\"s1\",\"modeId\":\"code\"}" },
        .{ .gen = .v1, .options = &legacy_only, .category = .model, .value = "m1", .method = "session/set_model", .params = "{\"sessionId\":\"s1\",\"modelId\":\"m1\"}" },
        .{ .gen = .v1, .options = &boolean_effort, .category = .thought_level, .value = "true", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"think\",\"type\":\"boolean\",\"value\":true}" },
        .{ .gen = .v2, .options = &boolean_effort, .category = .thought_level, .value = "false", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"think\",\"type\":\"boolean\",\"value\":false}" },
        .{ .gen = .v2, .options = &boolean_effort, .category = .thought_level, .value = "high", .err = error.InvalidParams, .message = "true or false" },
        .{ .gen = .v2, .options = &thinking_select, .category = .thought_level, .value = "max", .method = "session/set_config_option", .params = "{\"sessionId\":\"s1\",\"configId\":\"reasoning\",\"type\":\"id\",\"value\":\"max\"}" },
        .{ .gen = .v2, .options = &sample, .category = .model, .value = "huge", .err = error.Unsupported, .message = "model \"huge\" is not offered (fast, smart)" },
        .{ .gen = .v2, .options = &boolean_effort, .category = .mode, .value = "ask", .err = error.Unsupported, .message = "no mode option" },
        .{ .gen = .v2, .options = &.{}, .category = .model, .value = "a", .err = error.Unsupported, .message = "no model option" },
        .{ .gen = .v2, .options = &other_kind, .category = .model, .value = "a", .err = error.Unsupported, .message = "cannot be set" },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s} {s} {s}\n", .{ @tagName(c.gen), @tagName(c.category), c.value });
        var diag: agent.Diagnostics = .{};
        const got = setterRequest(a, c.gen, "s1", c.options, c.category, c.value, &diag);
        if (c.err) |e| {
            try std.testing.expectError(e, got);
            try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, c.message) != null);
            continue;
        }
        const req = try got;
        try std.testing.expectEqualStrings(c.method, req.method);
        try std.testing.expectEqualStrings(c.params, req.params.bytes);
    }
}

test "find, permission modes, and a new current value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("llm", find(&sample, .model).?.id);
    try std.testing.expectEqualStrings("effort", find(&sample, .thought_level).?.id);
    try std.testing.expect(find(&boolean_effort, .mode) == null);
    const modes = try permissionModes(a, &sample);
    try std.testing.expectEqual(@as(usize, 2), modes.len);
    try std.testing.expectEqualStrings("code", modes[1]);
    try std.testing.expectEqual(@as(usize, 0), (try permissionModes(a, &boolean_effort)).len);
    const changed = try withCurrent(a, &sample, "mode", "code");
    try std.testing.expectEqualStrings("code", changed[2].current);
    try std.testing.expectEqualStrings("ask", sample[2].current);
    try std.testing.expectEqualStrings("fast", changed[0].current);
}
