//! Masks secrets and the user's home directory in harness stderr before it
//! goes into errors or logs.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const replacement = "<redacted>";

/// Returns `text` with tokens, credential headers, pairing and sign-in links
/// replaced by `replacement`, and the `home` prefix replaced by `~`. An empty
/// or "/" `home` is not replaced.
pub fn redact(a: Allocator, text: []const u8, home: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len);
    errdefer out.deinit(a);
    const use_home = home.len > 0 and !std.mem.eql(u8, home, "/");
    var i: usize = 0;
    while (i < text.len) {
        const boundary = i == 0 or !isWordByte(text[i - 1]);
        if (boundary) {
            if (headerValue(text, i)) |value_start| {
                const end = scanWhile(text, value_start, notSpace);
                if (end > value_start) {
                    try out.appendSlice(a, text[i..value_start]);
                    try out.appendSlice(a, replacement);
                    i = end;
                    continue;
                }
            }
            if (tokenEnd(text, i)) |end| {
                try out.appendSlice(a, replacement);
                i = end;
                continue;
            }
            if (secretUrlEnd(text, i)) |end| {
                try out.appendSlice(a, replacement);
                i = end;
                continue;
            }
        }
        if (use_home and (i == 0 or !isPathByte(text[i - 1])) and std.mem.startsWith(u8, text[i..], home)) {
            const after = i + home.len;
            if (after == text.len or !isPathByte(text[after]) or text[after] == '/' or text[after] == '\\') {
                try out.append(a, '~');
                i = after;
                continue;
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Where the value of a `Bearer`, `Authorization: Basic` or `x-api-key:`
/// starting at `i` begins.
fn headerValue(text: []const u8, i: usize) ?usize {
    const rest = text[i..];
    if (std.ascii.startsWithIgnoreCase(rest, "bearer ")) return skipSpaces(text, i + "bearer ".len);
    if (std.ascii.startsWithIgnoreCase(rest, "authorization:")) {
        const j = skipSpaces(text, i + "authorization:".len);
        if (std.ascii.startsWithIgnoreCase(text[j..], "basic ")) return skipSpaces(text, j + "basic ".len);
        return null;
    }
    if (std.ascii.startsWithIgnoreCase(rest, "x-api-key:")) return skipSpaces(text, i + "x-api-key:".len);
    return null;
}

/// The end of an API token (`sk-`, GitHub, Slack) starting at `i`.
fn tokenEnd(text: []const u8, i: usize) ?usize {
    const rest = text[i..];
    if (std.mem.startsWith(u8, rest, "sk-")) {
        const end = scanWhile(text, i + 3, isWordByte);
        return if (end - (i + 3) >= 8) end else null;
    }
    for ([_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" }) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix)) {
            const end = scanWhile(text, i + prefix.len, std.ascii.isAlphanumeric);
            return if (end > i + prefix.len) end else null;
        }
    }
    if (rest.len > 4 and std.mem.startsWith(u8, rest, "xox") and std.ascii.isLower(rest[3]) and rest[4] == '-') {
        const end = scanWhile(text, i + 5, isSlackByte);
        return if (end > i + 5) end else null;
    }
    return null;
}

/// The end of a pairing (`/pair#`) or Google sign-in link starting at `i`.
fn secretUrlEnd(text: []const u8, i: usize) ?usize {
    const rest = text[i..];
    if (!std.ascii.startsWithIgnoreCase(rest, "http://") and !std.ascii.startsWithIgnoreCase(rest, "https://")) return null;
    const end = scanWhile(text, i, notSpace);
    const url = text[i..end];
    if (std.mem.indexOf(u8, url, "/pair#") != null or std.ascii.startsWithIgnoreCase(url, "https://accounts.google.com")) return end;
    return null;
}

fn scanWhile(text: []const u8, start: usize, comptime pred: fn (u8) bool) usize {
    var j = start;
    while (j < text.len and pred(text[j])) j += 1;
    return j;
}

fn skipSpaces(text: []const u8, start: usize) usize {
    var j = start;
    while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
    return j;
}

fn notSpace(c: u8) bool {
    return !std.ascii.isWhitespace(c);
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isSlackByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

fn isPathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/' or c == '\\';
}

test redact {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "Authorization: Bearer abc.def-123", .want = "Authorization: Bearer <redacted>" },
        .{ .in = "bearer   xyz", .want = "bearer   <redacted>" },
        .{ .in = "authorization: Basic dXNlcjpwYXNz rest", .want = "authorization: Basic <redacted> rest" },
        .{ .in = "X-Api-Key: k123 done", .want = "X-Api-Key: <redacted> done" },
        .{ .in = "key=sk-ant-api03_AbCdEf12 ok", .want = "key=<redacted> ok" },
        .{ .in = "sk-short", .want = "sk-short" },
        .{ .in = "token ghp_ABCdef0123456789,", .want = "token <redacted>," },
        .{ .in = "gho_x ghs_y ghr_z ghu_w", .want = "<redacted> <redacted> <redacted> <redacted>" },
        .{ .in = "slack xoxb-123-abc-XYZ.", .want = "slack <redacted>." },
        .{ .in = "open https://example.com/pair#code=123 now", .want = "open <redacted> now" },
        .{ .in = "visit https://accounts.google.com/o/oauth2/auth?x=1\nnext", .want = "visit <redacted>\nnext" },
        .{ .in = "https://example.com/pairs is fine", .want = "https://example.com/pairs is fine" },
        .{ .in = "read /home/sr/.config/x failed", .want = "read ~/.config/x failed" },
        .{ .in = "/home/sr", .want = "~" },
        .{ .in = "/home/srx/a /other/home/sr/b", .want = "/home/srx/a /other/home/sr/b" },
        .{ .in = "task-sk-12345678 skip risk-abcdefghij task- desk-12345678", .want = "task-sk-12345678 skip risk-abcdefghij task- desk-12345678" },
        .{ .in = "the bearer of news, xoxo-", .want = "the bearer <redacted> news, xoxo-" },
        .{ .in = "mixed: Bearer t1 at /home/sr/f with sk-abcdefgh12", .want = "mixed: Bearer <redacted> at ~/f with <redacted>" },
        .{ .in = "", .want = "" },
    };
    for (cases) |c| {
        const got = try redact(std.testing.allocator, c.in, "/home/sr");
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
    const root = try redact(std.testing.allocator, "/home/sr", "/");
    defer std.testing.allocator.free(root);
    try std.testing.expectEqualStrings("/home/sr", root);
}
