//! A scripted CLI for behavior tests of the Claude provider, and the
//! harness that runs sessions against it.
const std = @import("std");
const agent = @import("agent");
const root = @import("root.zig");
const types = agent.types;
const JsonView = agent.json.JsonView;

/// Prints $FAKE_VERSION for --version, and runs `auth` commands as
/// `auth_script` describes. Otherwise records its arguments in argv.txt,
/// the two resume variables in env.txt, the initialize request in
/// init.txt, and the other lines the host sends in out.txt, and answers
/// every control request: initialize with $FAKE_INIT (and the response
/// fields $FAKE_INIT_EXTRA beside it), set_permission_mode with
/// $FAKE_MODE_REPLY, a subtype with $FAKE_REPLY_<subtype> when set, others
/// with {}; with $FAKE_DELAY_<subtype> it waits that many seconds first,
/// and with $FAKE_SILENT_<subtype> it never answers. A request
/// "trigger<name>" makes it print $FAKE_trigger<name> first, with @ID@
/// replaced by the request's ID.
pub const script =
    \\#!/bin/sh
    \\if [ "$1" = "--version" ]; then printf '%s (Claude Code)\n' "$FAKE_VERSION"; exit 0; fi
    \\if [ "$1" = "auth" ]; then . "$(dirname "$0")/auth.sh"; fi
    \\for arg in "$@"; do printf '%s\n' "$arg" >> argv.txt; done
    \\printf '%s|%s\n' "$CLAUDE_CODE_RESUME_INTERRUPTED_TURN" "$CLAUDE_CODE_RESUME_REASON" >> env.txt
    \\answer() { printf '%s\n' '{"type":"control_response","response":{"subtype":"success","request_id":"'"$1"'","response":'"$2$3"'}}'; }
    \\while read -r l; do
    \\  id=$(printf '%s' "$l" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
    \\  sub=$(printf '%s' "$l" | sed -n 's/.*"subtype":"\([a-z_]*\)".*/\1/p')
    \\  eval "reply=\${FAKE_REPLY_$sub:-}"
    \\  [ -n "$reply" ] || reply='{}'
    \\  eval "delay=\${FAKE_DELAY_$sub:-}; silent=\${FAKE_SILENT_$sub:-}"
    \\  [ -n "$delay" ] && sleep "$delay"
    \\  [ -n "$silent" ] && { printf '%s\n' "$l" >> out.txt; continue; }
    \\  case "$l" in
    \\    *'"type":"control_response"'*) printf '%s\n' "$l" >> out.txt ;;
    \\    *'"type":"user"'*) printf '%s\n' "$l" >> out.txt ;;
    \\    *'"subtype":"initialize"'*) printf '%s\n' "$l" >> init.txt; answer "$id" "$FAKE_INIT" "$FAKE_INIT_EXTRA" ;;
    \\    *'"subtype":"set_permission_mode"'*) printf '%s\n' "$l" >> out.txt; answer "$id" "$FAKE_MODE_REPLY" ;;
    \\    *'"subtype":"trigger'*)
    \\      name=$(printf '%s' "$l" | sed -n 's/.*"subtype":"\(trigger[a-z0-9_]*\)".*/\1/p')
    \\      eval "line=\$FAKE_$name"
    \\      printf '%s\n' "$line" | sed "s/@ID@/$id/g"
    \\      answer "$id" '{}' ;;
    \\    *'"type":"control_request"'*) printf '%s\n' "$l" >> out.txt; answer "$id" "$reply" ;;
    \\  esac
    \\done
;

/// `claude auth`, which runs in a directory of its own and so writes
/// beside the script: `logout` records logout.txt; `login` records its
/// arguments in login.txt, then with BROWSER=true prints its link and
/// writes the line it reads to code.txt (exit status 1 for the code
/// "bad"), otherwise opens the link with $BROWSER and exits. With
/// $FAKE_LOGIN_SILENT it shows no link and waits.
pub const auth_script =
    \\here=$(dirname "$0")
    \\if [ "$2" = "logout" ]; then : > "$here/logout.txt"; exit 0; fi
    \\printf '%s\n' "$@" > "$here/login.txt"
    \\if [ -n "$FAKE_LOGIN_SILENT" ]; then printf 'starting\n' >&2; sleep 30; exit 1; fi
    \\if [ "$BROWSER" = "true" ]; then
    \\  printf 'Open this link:\nhttps://claude.ai/oauth/authorize?code=true\n'
    \\  read -r code; printf '%s\n' "$code" > "$here/code.txt"
    \\  [ "$code" = "bad" ] && exit 1
    \\  exit 0
    \\fi
    \\"$BROWSER" "https://claude.ai/oauth/authorize?state=x"
    \\exit 0
;

pub const session_id = "0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e";
pub const short_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };

/// A provider whose CLI is `script` in a temporary directory, which is
/// also the sessions' working directory. Its Claude config directory is
/// the "config" folder there.
pub const Harness = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    provider: agent.Provider,
    cwd: []const u8,
    config_dir: []const u8,

    /// `vars` are environment variables of the script, over the defaults.
    pub fn init(h: *Harness, vars: []const [2][]const u8) !void {
        return h.initWith(vars, .{});
    }

    /// Like `init`, with provider options besides the CLI and its
    /// environment.
    pub fn initWith(h: *Harness, vars: []const [2][]const u8, provider_options: root.Options) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        h.tmp = std.testing.tmpDir(.{});
        errdefer h.tmp.cleanup();
        h.arena = .init(gpa);
        errdefer h.arena.deinit();
        const a = h.arena.allocator();
        try h.tmp.dir.writeFile(io, .{ .sub_path = "claude.sh", .data = script, .flags = .{ .permissions = .executable_file } });
        try h.tmp.dir.writeFile(io, .{ .sub_path = "auth.sh", .data = auth_script });
        const path = try h.tmp.dir.realPathFileAlloc(io, "claude.sh", a);
        h.cwd = try h.tmp.dir.realPathFileAlloc(io, ".", a);
        try h.tmp.dir.createDirPath(io, "config");
        h.config_dir = try std.fs.path.join(a, &.{ h.cwd, "config" });
        var env: types.StringMap = .{};
        try env.map.put(a, "CLAUDE_CONFIG_DIR", h.config_dir);
        try env.map.put(a, "FAKE_VERSION", "2.1.341");
        try env.map.put(a, "FAKE_INIT", "{\"models\":[]}");
        try env.map.put(a, "FAKE_MODE_REPLY", "{}");
        try env.map.put(a, "FAKE_INIT_EXTRA", "");
        for (vars) |v| try env.map.put(a, v[0], v[1]);
        var options = provider_options;
        options.path = path;
        options.env = env;
        h.provider = try root.create(.{ .io = io, .gpa = gpa, .environ = std.testing.environ }, options);
    }

    pub fn deinit(h: *Harness) void {
        h.provider.deinit();
        h.arena.deinit();
        h.tmp.cleanup();
    }

    pub fn startWith(h: *Harness, start_options: agent.StartOptions, diag: ?*agent.Diagnostics) !*agent.Session {
        var opts = start_options;
        opts.config.cwd = h.cwd;
        if (opts.config.resume_id.len == 0) opts.config.new_session_id = session_id;
        return h.provider.start(opts, diag);
    }

    pub fn start(h: *Harness, config: types.Config) !*agent.Session {
        return h.startWith(.{ .config = config }, null);
    }

    /// A file the script wrote, or "".
    pub fn file(h: *Harness, sub_path: []const u8) ![]const u8 {
        return h.tmp.dir.readFileAlloc(std.testing.io, sub_path, h.arena.allocator(), .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => "",
            else => e,
        };
    }

    /// Whether argv.txt has `arg` as one argument.
    pub fn hasArg(h: *Harness, arg: []const u8) !bool {
        var lines = std.mem.splitScalar(u8, try h.file("argv.txt"), '\n');
        while (lines.next()) |line| if (std.mem.eql(u8, line, arg)) return true;
        return false;
    }

    /// Whether some argument starts with `prefix`.
    pub fn hasArgPrefix(h: *Harness, prefix: []const u8) !bool {
        var lines = std.mem.splitScalar(u8, try h.file("argv.txt"), '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, prefix)) return true;
        return false;
    }

    /// Writes `lines` as the stored transcript of session `id` in the
    /// sessions' working directory.
    pub fn transcript(h: *Harness, id: []const u8, text: []const u8) !void {
        const a = h.arena.allocator();
        const project = try std.fs.path.join(a, &.{ "config", "projects", try @import("history.zig").projectDirName(a, h.cwd) });
        try h.tmp.dir.createDirPath(std.testing.io, project);
        try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ project, try std.fmt.allocPrint(a, "{s}.jsonl", .{id}) }), .data = text });
    }

    /// The lines of a file the script wrote.
    pub fn fileLines(h: *Harness, sub_path: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, try h.file(sub_path), "\n"), '\n');
        while (it.next()) |line| try out.append(h.arena.allocator(), line);
        return out.items;
    }

    /// The first initialize request the script received.
    pub fn initialize(h: *Harness) !JsonView {
        const text = try h.file("init.txt");
        const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        return JsonView.parseBytes(h.arena.allocator(), line).get("request");
    }
};

pub fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// The next event with payload `tag` (copied into `a`), waiting up to 10 s.
pub fn waitFor(s: *agent.Session, a: std.mem.Allocator, comptime tag: std.meta.Tag(types.Event.Payload)) !@FieldType(types.Event.Payload, @tagName(tag)) {
    var waits: usize = 0;
    while (waits < 50) : (waits += 1) {
        const owned = s.nextEvent(short_wait) catch continue;
        defer owned.destroy();
        if (owned.event.payload == tag) return agent.providerkit.clone(@FieldType(types.Event.Payload, @tagName(tag)), a, @field(owned.event.payload, @tagName(tag)));
    }
    return error.TestEventMissing;
}

/// The codes of the notices that arrive within a short wait.
pub fn noticeCodes(s: *agent.Session, a: std.mem.Allocator) ![]const []const u8 {
    var codes: std.ArrayList([]const u8) = .empty;
    while (s.nextEvent(short_wait)) |owned| {
        defer owned.destroy();
        if (owned.event.payload == .notice) try codes.append(a, try a.dupe(u8, owned.event.payload.notice.code));
    } else |_| {}
    return codes.items;
}
