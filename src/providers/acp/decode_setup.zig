//! Reads the session-level shapes of either generation: session/new,
//! session/load, and session/resume results, config options (with v1
//! modes and legacy models folded in), slash commands, and sign-in
//! methods.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const JsonView = agent.json.JsonView;
const model = @import("model.zig");

/// A session/new, session/load, or session/resume result.
pub fn sessionSetup(a: Allocator, gen: model.Generation, result: JsonView) Allocator.Error!model.SessionSetup {
    var options: std.ArrayList(model.ConfigOption) = .empty;
    try options.appendSlice(a, try configOptions(a, gen, result.get("configOptions")));
    // Agents that send both describe one selector twice; config options win.
    const modes = result.get("modes");
    if (!modes.isNull() and !hasCategory(options.items, .mode)) try options.append(a, .{
        .id = "mode",
        .name = "Mode",
        .category = @tagName(model.Category.mode),
        .current = modes.str("currentModeId"),
        .choices = try choiceList(a, modes.get("availableModes"), "id"),
        .via = .mode,
    });
    const models = result.get("models");
    if (!models.isNull() and !hasCategory(options.items, .model)) try options.append(a, .{
        .id = "model",
        .name = "Model",
        .category = @tagName(model.Category.model),
        .current = models.str("currentModelId"),
        .choices = try choiceList(a, models.get("availableModels"), "modelId"),
        .via = .legacy_model,
    });
    return .{
        .session_id = result.str("sessionId"),
        .config_options = options.items,
        .commands = try commands(a, result.get("availableCommands")),
    };
}

fn hasCategory(options: []const model.ConfigOption, category: model.Category) bool {
    for (options) |o| if (std.mem.eql(u8, o.category, @tagName(category))) return true;
    return false;
}

fn choiceList(a: Allocator, list: JsonView, id_key: []const u8) Allocator.Error![]const model.Choice {
    const all = list.items();
    const out = try a.alloc(model.Choice, all.len);
    for (all, out) |v, *c| {
        const item = JsonView.of(v);
        c.* = .{ .value = item.str(id_key), .name = item.str("name"), .description = item.str("description") };
    }
    return out;
}

/// A `configOptions` list: v1 `id` and `group`, v2 `configId` and
/// `groupId`. Groups are flattened.
pub fn configOptions(a: Allocator, gen: model.Generation, list: JsonView) Allocator.Error![]const model.ConfigOption {
    const id_key, const other_key = switch (gen) {
        .v1 => .{ "id", "configId" },
        .v2 => .{ "configId", "id" },
    };
    const all = list.items();
    const out = try a.alloc(model.ConfigOption, all.len);
    for (all, out) |v, *o| {
        const item = JsonView.of(v);
        const kind = std.meta.stringToEnum(model.ConfigOptionKind, item.str("type")) orelse .other;
        const current = item.get("currentValue");
        o.* = .{
            .id = kit.firstOf(&.{ item.str(id_key), item.str(other_key) }),
            .name = item.str("name"),
            .description = item.str("description"),
            .category = item.str("category"),
            .kind = kind,
            .current = switch (kind) {
                .select => current.string(),
                .boolean => if (current.boolean()) "true" else "false",
                .other => "",
            },
            .choices = if (kind == .select) try selectChoices(a, item.get("options")) else &.{},
        };
    }
    return out;
}

/// Plain choices, or groups of them; a group is recognized by its list.
fn selectChoices(a: Allocator, list: JsonView) Allocator.Error![]const model.Choice {
    var out: std.ArrayList(model.Choice) = .empty;
    for (list.items()) |v| {
        const item = JsonView.of(v);
        const group = item.get("options");
        if (group.v != null and group.v.? == .array) {
            for (group.items()) |g| {
                const choice = JsonView.of(g);
                try out.append(a, .{ .value = choice.str("value"), .name = choice.str("name"), .description = choice.str("description"), .group = item.str("name") });
            }
        } else try out.append(a, .{ .value = item.str("value"), .name = item.str("name"), .description = item.str("description") });
    }
    return out.items;
}

/// An `availableCommands` list.
pub fn commands(a: Allocator, list: JsonView) Allocator.Error![]const types.SlashCommand {
    const all = list.items();
    const out = try a.alloc(types.SlashCommand, all.len);
    for (all, out) |v, *c| {
        const item = JsonView.of(v);
        c.* = .{ .name = item.str("name"), .description = item.str("description"), .argument_hint = item.get("input").str("hint") };
    }
    return out;
}

/// An `authMethods` list: v1 `id`, v2 `methodId`; a missing `type` means
/// `agent`.
pub fn authMethods(a: Allocator, gen: model.Generation, list: JsonView) Allocator.Error![]const model.AuthMethod {
    const id_key, const other_key = switch (gen) {
        .v1 => .{ "id", "methodId" },
        .v2 => .{ "methodId", "id" },
    };
    const all = list.items();
    const out = try a.alloc(model.AuthMethod, all.len);
    for (all, out) |v, *m| {
        const item = JsonView.of(v);
        const type_name = item.str("type");
        m.* = .{
            .id = kit.firstOf(&.{ item.str(id_key), item.str(other_key) }),
            .name = item.str("name"),
            .description = item.str("description"),
            .kind = if (type_name.len == 0) .agent else std.meta.stringToEnum(model.AuthMethodKind, type_name) orelse .other,
            .type_name = type_name,
        };
    }
    return out;
}

test "session results fold v1 modes and legacy models into options" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { model.Generation, []const u8, model.SessionSetup }{
        .{
            .v1,
            \\{"sessionId":"s1","modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"code","name":"Code","description":"Edits"}]},"models":{"currentModelId":"m1","availableModels":[{"modelId":"m1","name":"One"}]}}
            ,
            .{
                .session_id = "s1",
                .config_options = &.{
                    .{ .id = "mode", .name = "Mode", .category = "mode", .current = "ask", .choices = &.{ .{ .value = "ask", .name = "Ask" }, .{ .value = "code", .name = "Code", .description = "Edits" } }, .via = .mode },
                    .{ .id = "model", .name = "Model", .category = "model", .current = "m1", .choices = &.{.{ .value = "m1", .name = "One" }}, .via = .legacy_model },
                },
            },
        },
        // Config options of the same category win over modes and models.
        .{
            .v1,
            \\{"configOptions":[{"id":"m","name":"Mode","category":"mode","type":"select","currentValue":"a","options":[{"value":"a","name":"A"}]},{"id":"llm","name":"Model","category":"model","type":"select","currentValue":"x","options":[]}],"modes":{"currentModeId":"ask","availableModes":[]},"models":{"currentModelId":"m1","availableModels":[]}}
            ,
            .{
                .config_options = &.{
                    .{ .id = "m", .name = "Mode", .category = "mode", .current = "a", .choices = &.{.{ .value = "a", .name = "A" }} },
                    .{ .id = "llm", .name = "Model", .category = "model", .current = "x" },
                },
            },
        },
        .{
            .v2,
            \\{"sessionId":"s2","configOptions":[{"configId":"mode","name":"Mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"}]},{"configId":"x","name":"X","type":"_slider","currentValue":3}],"availableCommands":[{"type":"command","name":"init","description":"Set up"}]}
            ,
            .{
                .session_id = "s2",
                .config_options = &.{
                    .{ .id = "mode", .name = "Mode", .category = "mode", .current = "plan", .choices = &.{.{ .value = "plan", .name = "Plan" }} },
                    .{ .id = "x", .name = "X", .kind = .other },
                },
                .commands = &.{.{ .name = "init", .description = "Set up" }},
            },
        },
        .{ .v2, "{}", .{} },
    };
    for (cases) |c| try std.testing.expectEqualDeep(c[2], try sessionSetup(a, c[0], JsonView.parseBytes(a, c[1])));
}

test "sign-in methods of both generations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v1 = try authMethods(a, .v1, JsonView.parseBytes(a,
        \\[{"id":"oauth","name":"Sign in","description":"Browser"},{"type":"terminal","id":"tty","name":"Terminal","args":["login"]}]
    ));
    try std.testing.expectEqualDeep(@as([]const model.AuthMethod, &.{
        .{ .id = "oauth", .name = "Sign in", .description = "Browser" },
        .{ .id = "tty", .name = "Terminal", .kind = .terminal, .type_name = "terminal" },
    }), v1);
    const v2 = try authMethods(a, .v2, JsonView.parseBytes(a,
        \\[{"type":"agent","methodId":"oauth","name":"Sign in"},{"type":"_device","methodId":"dev","name":"Device"}]
    ));
    try std.testing.expectEqualDeep(@as([]const model.AuthMethod, &.{
        .{ .id = "oauth", .name = "Sign in", .type_name = "agent" },
        .{ .id = "dev", .name = "Device", .kind = .other, .type_name = "_device" },
    }), v2);
}
