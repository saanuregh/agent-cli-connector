//! Codex custom prompts: the Markdown files in CODEX_HOME/prompts, which
//! Codex offers as "/prompts:<name>" slash commands.
const std = @import("std");
const agent = @import("agent");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = agent.types;
const providerkit = agent.providerkit;

/// Bound the prompt files read and each file's size.
const max_prompts = 200;
const max_prompt_bytes = 1 << 20;

/// CODEX_HOME as the app-server sees it: from the session's environment,
/// the provider's, or this process's, else ~/.codex; "" without a home.
pub fn codexHome(env: agent.Env, a: Allocator, provider_env: ?types.StringMap, session_env: ?types.StringMap) []const u8 {
    for ([_]?types.StringMap{ session_env, provider_env }) |layer| if (layer) |vars| if (vars.map.get("CODEX_HOME")) |home| {
        if (home.len > 0) return home;
    };
    if (providerkit.getEnv(env, "CODEX_HOME")) |home| if (home.len > 0) return home;
    const home = providerkit.homeDir(env, null) catch return "";
    return std.fs.path.join(a, &.{ home, ".codex" }) catch "";
}

/// The custom prompts in `home`/prompts, sorted by name. A folder or file
/// that cannot be read lists nothing.
pub fn list(env: agent.Env, a: Allocator, home: []const u8) []const types.SlashCommand {
    if (home.len == 0) return &.{};
    const io = env.io;
    const folder = std.fs.path.join(a, &.{ home, "prompts" }) catch return &.{};
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList(types.SlashCommand) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (out.items.len >= max_prompts) break;
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md") or entry.name.len == ".md".len) continue;
        const path = std.fs.path.join(a, &.{ folder, entry.name }) catch continue;
        const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_prompt_bytes)) catch continue;
        const header = frontMatter(text);
        out.append(a, .{
            .name = std.fmt.allocPrint(a, "prompts:{s}", .{entry.name[0 .. entry.name.len - ".md".len]}) catch continue,
            .description = field(header, "description"),
            .argument_hint = providerkit.firstOf(&.{ field(header, "argument-hint"), field(header, "argument_hint") }),
            .kind = .prompt,
            .path = path,
        }) catch break;
    }
    std.mem.sort(types.SlashCommand, out.items, {}, struct {
        fn less(_: void, x: types.SlashCommand, y: types.SlashCommand) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    return out.items;
}

/// The lines between a leading "---" line and the next one, or "".
fn frontMatter(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return "";
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, "\r"), "---")) return "";
    const start = lines.index orelse return "";
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "---")) {
            const end = (lines.index orelse text.len) - line.len - 1;
            return text[start..@max(start, end)];
        }
    }
    return "";
}

/// The value of `key: value` in front matter, without quotes, or "".
fn field(header: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, key) or trimmed.len <= key.len or trimmed[key.len] != ':') continue;
        const value = std.mem.trim(u8, trimmed[key.len + 1 ..], " \t");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) return value[1 .. value.len - 1];
        return value;
    }
    return "";
}

test "front matter fields" {
    const text = "---\r\ndescription: \"Review the diff\"\nargument-hint: [file]\n---\nBody\n";
    const header = frontMatter(text);
    try std.testing.expectEqualStrings("Review the diff", field(header, "description"));
    try std.testing.expectEqualStrings("[file]", field(header, "argument-hint"));
    try std.testing.expectEqualStrings("", field(header, "argument"));
    try std.testing.expectEqualStrings("", frontMatter("Body only\n"));
}
