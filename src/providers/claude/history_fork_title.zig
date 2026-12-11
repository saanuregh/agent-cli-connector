//! The title of an offline fork, found in the parent as the Agent SDK
//! finds it: the custom title record or sidecar file, else an AI title,
//! else the first prompt, with the SDK's cleaning.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;

const chain_mod = @import("history_fork_chain.zig");
const member = chain_mod.member;
const stringOf = chain_mod.stringOf;
const truthy = chain_mod.truthy;
const jsStrictEqual = chain_mod.jsStrictEqual;

/// The SDK reads titles from this much of the start and the end of a
/// transcript.
const title_window = 65536;
/// The longest title, in code points.
const title_limit = 200;

/// The parent's title as the SDK finds it: the latest custom title record
/// near the end, else the sidecar title or a custom title record near the
/// start, else an AI title record, else the first prompt; "" when there is
/// none.
pub fn transcriptTitle(a: Allocator, data: []const u8, sidecar_title: ?[]const u8) Allocator.Error![]const u8 {
    const head = data[0..@min(data.len, title_window)];
    const tail = data[data.len -| title_window..];
    const custom = if (try latestField(a, tail, "customTitle", "custom-title")) |found| found else if (sidecar_title) |found| found else try latestField(a, head, "customTitle", "custom-title");
    if (custom) |found| if (found.len > 0) return found;
    if (try latestField(a, tail, "aiTitle", "ai-title")) |found| if (found.len > 0) return found;
    if (try latestField(a, head, "aiTitle", "ai-title")) |found| if (found.len > 0) return found;
    return firstPromptTitle(a, head);
}

/// The `key` string of the latest line in `text` that is a record of
/// `record_type` (the SDK's FA in "older" mode). A line that does not
/// decode is retried from its last `{"type":"<record_type>"` that does not
/// follow a ':', ',', or '['.
fn latestField(a: Allocator, text: []const u8, key: []const u8, record_type: []const u8) Allocator.Error!?[]const u8 {
    const key_pattern = try std.fmt.allocPrint(a, "\"{s}\":", .{key});
    const type_patterns = [_][]const u8{
        try std.fmt.allocPrint(a, "\"type\":\"{s}\"", .{record_type}),
        try std.fmt.allocPrint(a, "\"type\": \"{s}\"", .{record_type}),
    };
    const object_start = try std.fmt.allocPrint(a, "{{{s}", .{type_patterns[0]});
    var end = text.len;
    while (end > 0) {
        const newline = std.mem.lastIndexOfScalar(u8, text[0..end], '\n');
        const line = text[if (newline) |n| n + 1 else 0..end];
        if (std.mem.indexOf(u8, line, key_pattern) != null and
            (std.mem.indexOf(u8, line, type_patterns[0]) != null or std.mem.indexOf(u8, line, type_patterns[1]) != null))
        {
            var found = try fieldOf(a, line, key, record_type);
            if (found == .unparsed) {
                found = .absent;
                if (std.mem.lastIndexOf(u8, line, object_start)) |at| if (at > 0 and std.mem.indexOfScalar(u8, ":,[", line[at - 1]) == null) {
                    found = try fieldOf(a, line[at..], key, record_type);
                };
            }
            if (found == .value) return found.value;
        }
        end = newline orelse break;
    }
    return null;
}

const Field = union(enum) { value: []const u8, absent, unparsed };

/// The SDK's _B: the `key` string of `line` decoded as a `record_type`
/// record.
fn fieldOf(a: Allocator, line: []const u8, key: []const u8, record_type: []const u8) Allocator.Error!Field {
    const value = std.json.parseFromSliceLeaky(Value, a, line, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last, .parse_numbers = false }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unparsed,
    };
    if (value != .object or !eql(stringOf(value.object.get("type")), record_type)) return .absent;
    const field = value.object.get(key) orelse return .absent;
    return if (field == .string) .{ .value = field.string } else .absent;
}

/// The title the CLI keeps in <project>/<session>/custom-title.json, cleaned
/// as the SDK does; null when there is none.
pub fn sidecarTitle(io: Io, a: Allocator, project_dir: []const u8, session_id: []const u8) Allocator.Error!?[]const u8 {
    const path = try std.fs.path.join(a, &.{ project_dir, session_id, "custom-title.json" });
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch return null;
    const value = std.json.parseFromSliceLeaky(Value, a, data, .{}) catch return null;
    if (value != .object) return null;
    const title = value.object.get("customTitle") orelse return null;
    if (title != .string) return null;
    const cleaned = try cleanTitle(a, title.string);
    return if (cleaned.len == 0) null else cleaned;
}

/// The SDK's title sanitizer (its Vh): trimmed and cut to 200 code points;
/// each run of control and format characters becomes a space, except a
/// zero-width (non-)joiner run between non-ASCII characters, which keeps
/// its joiner; trimmed again.
fn cleanTitle(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const cut = kit.truncateChars(jsTrim(text), title_limit);
    const view = std.unicode.Utf8View.init(cut) catch return jsTrim(cut);
    var out: std.ArrayList(u8) = .empty;
    var it = view.iterator();
    var previous: ?u21 = null;
    while (it.i < cut.len) {
        const start = it.i;
        const cp = it.nextCodepoint().?;
        if (!isControlOrFormat(cp)) {
            try out.appendSlice(a, cut[start..it.i]);
            previous = cp;
            continue;
        }
        var all_format = isFormat(cp);
        var joiner: ?u21 = if (cp == 0x200c or cp == 0x200d) cp else null;
        while (true) {
            const mark = it.i;
            const next = it.nextCodepoint() orelse break;
            if (!isControlOrFormat(next)) {
                it.i = mark;
                break;
            }
            all_format = all_format and isFormat(next);
            if (joiner == null and (next == 0x200c or next == 0x200d)) joiner = next;
        }
        const after: ?u21 = if (it.i < cut.len) blk: {
            var peek = it;
            break :blk peek.nextCodepoint();
        } else null;
        if (all_format and joiner != null and (nonAsciiNonSpace(previous) or nonAsciiNonSpace(after))) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(joiner.?, &buf) catch unreachable;
            try out.appendSlice(a, buf[0..n]);
        } else try out.append(a, ' ');
    }
    return jsTrim(out.items);
}

/// Whether the UTF-16 code unit next to a run is neither white space nor
/// ASCII; half of a surrogate pair counts as such.
fn nonAsciiNonSpace(cp: ?u21) bool {
    const c = cp orelse return false;
    return c > 0x7f and !isJsSpace(c);
}

/// Unicode categories Cc and Cf, and the line and paragraph separators.
fn isControlOrFormat(cp: u21) bool {
    return cp <= 0x1f or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or isFormat(cp);
}

/// Unicode category Cf.
fn isFormat(cp: u21) bool {
    return cp == 0xad or (cp >= 0x600 and cp <= 0x605) or cp == 0x61c or cp == 0x6dd or cp == 0x70f or
        cp == 0x890 or cp == 0x891 or cp == 0x8e2 or cp == 0x180e or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x2064) or (cp >= 0x2066 and cp <= 0x206f) or
        cp == 0xfeff or (cp >= 0xfff9 and cp <= 0xfffb) or cp == 0x110bd or cp == 0x110cd or
        (cp >= 0x13430 and cp <= 0x1343f) or (cp >= 0x1bca0 and cp <= 0x1bca3) or (cp >= 0x1d173 and cp <= 0x1d17a) or
        cp == 0xe0001 or (cp >= 0xe0020 and cp <= 0xe007f);
}

/// `text` without the leading and trailing white space JavaScript's trim
/// removes.
pub fn jsTrim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = text.len;
    while (start < end) {
        const n = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (start + n > end) break;
        const cp = std.unicode.utf8Decode(text[start .. start + n]) catch break;
        if (!isJsSpace(cp)) break;
        start += n;
    }
    while (end > start) {
        var begin = end - 1;
        while (begin > start and text[begin] & 0xC0 == 0x80) begin -= 1;
        const cp = std.unicode.utf8Decode(text[begin..end]) catch break;
        if (!isJsSpace(cp)) break;
        end = begin;
    }
    return text[start..end];
}

fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0b, 0x0c, '\r', ' ', 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => cp >= 0x2000 and cp <= 0x200a,
    };
}

/// The first prompt among the user records in `head` that the SDK would
/// title a session with, else the first slash command's name.
pub fn firstPromptTitle(a: Allocator, head: []const u8) Allocator.Error![]const u8 {
    var command_fallback: []const u8 = "";
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"type\":\"user\"") == null and std.mem.indexOf(u8, line, "\"type\": \"user\"") == null) continue;
        if (std.mem.indexOf(u8, line, "\"tool_result\"") != null) continue;
        if (std.mem.indexOf(u8, line, "\"isMeta\":true") != null or std.mem.indexOf(u8, line, "\"isMeta\": true") != null) continue;
        if (std.mem.indexOf(u8, line, "\"isCompactSummary\":true") != null or std.mem.indexOf(u8, line, "\"isCompactSummary\": true") != null) continue;
        const value = std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false, .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (try promptTitle(a, value, &command_fallback, true)) |title| return title;
    }
    return command_fallback;
}

/// Whether message `content` has text the SDK titles a session with (its
/// Ms in "stored" mode).
pub fn hasTitleText(a: Allocator, content: Value) Allocator.Error!bool {
    var message: std.json.ObjectMap = .empty;
    try message.put(a, "content", content);
    var record: std.json.ObjectMap = .empty;
    try record.put(a, "type", .{ .string = "user" });
    try record.put(a, "message", .{ .object = message });
    var command_fallback: []const u8 = "";
    return try promptTitle(a, .{ .object = record }, &command_fallback, false) != null;
}

/// The title text of one user record, or null (the SDK's Ms). `shown`
/// names a plugin's prompt by the plugin, as the SDK shows it.
fn promptTitle(a: Allocator, value: Value, command_fallback: *[]const u8, shown: bool) Allocator.Error!?[]const u8 {
    if (value != .object) return null;
    const record = value.object;
    if (!eql(stringOf(record.get("type")), "user")) return null;
    if (jsStrictEqual(record.get("isMeta"), .{ .bool = true }) or jsStrictEqual(record.get("isCompactSummary"), .{ .bool = true })) return null;
    const message = record.get("message") orelse return null;
    if (!truthy(message)) return null;
    const content = member(message, "content") orelse return null;
    var texts: std.ArrayList([]const u8) = .empty;
    // A prompt a plugin submitted is shown by the plugin's name; it is no
    // slash command or shell input.
    var rewritten = false;
    switch (content) {
        .string => |s| {
            const plugin = if (shown) try pluginPrompt(a, s, record.get("pluginPrompt")) else null;
            rewritten = plugin != null;
            try texts.append(a, plugin orelse s);
        },
        .array => |blocks| for (blocks.items) |block| {
            if (block != .object) continue;
            const block_type = stringOf(block.object.get("type"));
            if (eql(block_type, "tool_result")) return null;
            if (eql(block_type, "text")) if (block.object.get("text")) |t| if (t == .string) try texts.append(a, t.string);
        },
        else => {},
    }
    for (texts.items) |raw_text| {
        const unwrapped = try unwrapPastedContent(a, raw_text);
        const text = jsTrim(try std.mem.replaceOwned(u8, a, unwrapped, "\n", " "));
        if (text.len == 0) continue;
        if (!rewritten) {
            if (betweenTags(text, "<command-name>", "</command-name>", false)) |name| {
                if (command_fallback.len == 0) command_fallback.* = name;
                continue;
            }
            if (betweenTags(text, "<bash-input>", "</bash-input>", true)) |input| return try std.fmt.allocPrint(a, "! {s}", .{jsTrim(input)});
        }
        if (startsWithTagOrInterruption(text)) continue;
        if (utf16Length(text) > 200) return try std.fmt.allocPrint(a, "{s}…", .{jsTrim(utf16Prefix(text, 200))});
        return text;
    }
    return null;
}

/// The text between the first `open` and the next `close` after it. Without
/// `any`, a line break ends the search, as "." in a JavaScript pattern.
fn betweenTags(text: []const u8, open: []const u8, close: []const u8, any: bool) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, open)) |at| {
        const start = at + open.len;
        const end = std.mem.indexOfPos(u8, text, start, close) orelse return null;
        const between = text[start..end];
        if (any or (std.mem.indexOfScalar(u8, between, '\r') == null and std.mem.indexOf(u8, between, "\u{2028}") == null and std.mem.indexOf(u8, between, "\u{2029}") == null)) return between;
        from = at + 1;
    }
    return null;
}

/// Whether text starts with an HTML-like tag or an interruption marker,
/// which the SDK does not title sessions with.
fn startsWithTagOrInterruption(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "[Request interrupted by user")) {
        if (std.mem.indexOfScalarPos(u8, text, "[Request interrupted by user".len, ']')) |_| return true;
    }
    var i: usize = 0;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    if (i + 2 >= text.len or text[i] != '<' or !std.ascii.isLower(text[i + 1])) return false;
    i += 2;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or text[i] == '-')) i += 1;
    return i < text.len and (std.ascii.isWhitespace(text[i]) or text[i] == '>');
}

/// The number of UTF-16 code units of `text`.
fn utf16Length(text: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

/// The first `units` UTF-16 code units of `text`, without a split
/// surrogate pair.
fn utf16Prefix(text: []const u8, units: usize) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (true) {
        const start = it.i;
        const cp = it.nextCodepoint() orelse return text;
        const width: usize = if (cp >= 0x10000) 2 else 1;
        if (n + width > units) return text[0..start];
        n += width;
    }
}

/// `text` with pasted-content blocks replaced by their bodies.
fn unwrapPastedContent(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const open = "<pasted_content id=\"";
    var out: std.ArrayList(u8) = .empty;
    var parts: usize = 0;
    var only_text = true;
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, open)) |at| {
        const id_start = at + open.len;
        const id_end = id_start + 4;
        if (id_end > text.len or !isPasteId(text[id_start..id_end]) or !std.mem.startsWith(u8, text[id_end..], "\">\n")) {
            from = id_start;
            continue;
        }
        const body_start = id_end + 3;
        const close = try std.fmt.allocPrint(a, "\n</pasted_content id=\"{s}\">", .{text[id_start..id_end]});
        const close_at = std.mem.indexOfPos(u8, text, body_start - 1, close) orelse break;
        var text_end = at;
        var newlines: usize = 0;
        while (newlines < 2 and text_end > copied and text[text_end - 1] == '\n') : (newlines += 1) text_end -= 1;
        if (text_end > copied) {
            try out.appendSlice(a, text[copied..text_end]);
            parts += 1;
        }
        var next = close_at + close.len;
        newlines = 0;
        while (newlines < 2 and next < text.len and text[next] == '\n') : (newlines += 1) next += 1;
        try out.appendSlice(a, text[body_start..close_at]);
        parts += 1;
        only_text = false;
        copied = next;
        from = next;
    }
    if (copied < text.len) {
        try out.appendSlice(a, text[copied..]);
        parts += 1;
    }
    if (only_text and parts == 1) return text;
    return out.items;
}

fn isPasteId(id: []const u8) bool {
    for (id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The text a plugin-submitted prompt starts its turn with, after the
/// plugin's first line.
const plugin_prompt_suffix = "\n\nThis is how Claude Code surfaces a prompt a plugin submits between turns — it starts this turn in the user's place. Address the message above.";
const plugin_prompt_first_line_end = " plugin sent a message:\n";

/// "Prompt from the <label> plugin: <text>" for a prompt a plugin submitted
/// (the SDK's KUe and jUe), or null.
fn pluginPrompt(a: Allocator, content: []const u8, prompt: ?Value) Allocator.Error!?[]const u8 {
    const p = prompt orelse return null;
    if (p != .object) return null;
    const text = p.object.get("text") orelse return null;
    if (text != .string or text.string.len == 0) return null;
    const first_line = content[0..if (std.mem.indexOfScalar(u8, content, '\n')) |n| n + 1 else 0];
    if (utf16Length(first_line) <= 28 or !std.mem.startsWith(u8, first_line, "The ") or !std.mem.endsWith(u8, first_line, plugin_prompt_first_line_end)) return null;
    const rest = content[first_line.len..];
    if (!std.mem.startsWith(u8, rest, text.string) or !eql(rest[text.string.len..], plugin_prompt_suffix)) return null;
    const label = first_line[4 .. first_line.len - plugin_prompt_first_line_end.len];
    return try std.fmt.allocPrint(a, "Prompt from the {s} plugin: {s}", .{ label, text.string });
}
