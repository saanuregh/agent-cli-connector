//! Creates providers by key (`<harness>` or `<harness>:<name>`), with
//! options given as JSON.
const std = @import("std");
const agent = @import("root.zig");
const errors = agent.providerkit.errors;
const RawJson = agent.json.RawJson;

const modules = .{ agent.claude, agent.codex, agent.pi, agent.acp, agent.fake };

/// The providers `create` knows, in the order `initialize` offers them.
pub const names = blk: {
    var list: []const []const u8 = &.{};
    for (modules) |m| if (@hasDecl(m, "create")) {
        list = list ++ .{m.name};
    };
    break :blk list;
};

/// The providers offered when the client names none: every real harness
/// that runs without options. ACP needs `Options.command`, so it is
/// offered only when named.
pub const default_names = blk: {
    var list: []const []const u8 = &.{};
    for (names) |n| if (!std.mem.eql(u8, n, agent.fake.name) and !std.mem.eql(u8, n, "acp")) {
        list = list ++ .{n};
    };
    break :blk list;
};

/// Creates the provider for `key`, a harness (`claude`) or a named
/// instance of one (`claude:work`), with its harness's `Options` parsed
/// from `options`.
pub fn create(env: agent.Env, key: []const u8, options: ?RawJson, diag: ?*errors.Diagnostics) agent.Error!agent.Provider {
    const colon = std.mem.indexOfScalar(u8, key, ':');
    const harness = key[0 .. colon orelse key.len];
    if (colon) |c| if (c + 1 == key.len) return errors.fail(diag, .invalid_params, "provider key \"{s}\" has an empty name after ':'", .{key});
    var arena: std.heap.ArenaAllocator = .init(env.gpa);
    defer arena.deinit();
    inline for (modules) |m| if (comptime @hasDecl(m, "create")) {
        if (std.mem.eql(u8, harness, m.name)) {
            const opts = try agent.providerkit.options(m.Options, arena.allocator(), key, options, diag);
            // Options are copied by the provider; the arena can go.
            return m.create(env, opts) catch |e| errors.fail(diag, .internal, "{s}: create provider: {t}", .{ key, e });
        }
    };
    return errors.fail(diag, .not_found, "unknown provider \"{s}\"", .{key});
}
