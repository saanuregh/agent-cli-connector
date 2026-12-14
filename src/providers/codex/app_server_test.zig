//! Behavior tests against a scripted app-server: requests the library does
//! not know, close on a shared app-server, turn and thread parameters, item
//! details, approvals, host tools, interrupts, steers, compaction, history,
//! provider calls, and launch wrappers. The script logs every line it reads
//! to wire.log and its arguments to argv.log. Session and provider features
//! (terminals, rewind, goals, sign-in, archive) are tested in
//! app_server_features_test.zig with the same script.
const std = @import("std");
const agent = @import("agent");
const root = @import("root.zig");
const types = agent.types;

/// Answers every request, reporting the version in the file "version"
/// (0.163.0 without it). A turn's first word picks what it does: "ask"
/// sends the server request custom/ping and completes once it is answered,
/// "bg" is followed by a turn Codex starts itself, "usage" reports a new
/// context window, "items" reports one item of each kind the tests read,
/// "human" and "tool" send an approval and a host tool call, "spend" and
/// "unauth" fail, and "stuck", "long", and "drop" run until interrupted. A
/// "late" turn never answers turn/interrupt; it starts subagent thread ch1
/// when the parent's interrupt arrives. A
/// "stuck" turn's interrupt is refused naming the running turn "real". A
/// "refuse" turn's interrupt is refused and the turn completes right after. A
/// steer whose text starts with "keep" is recorded as a user message.
/// "bgterm" leaves background terminal pty-5 running until it is
/// terminated; "bgpages" lists 25 pages of one terminal each; "spawn" leaves subagent thread ch1 running, which ends 0.5 s
/// after its interrupt; "hang" leaves both running and never answers
/// turn/interrupt. A ChatGPT sign-in completes 0.3 s after it starts.
/// A turn without input (a continuation) runs like "drop". With the file
/// "login_on_exit", sign-in lg2 completes when the app-server's input ends.
const script =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\printf '%s\n' "$*" >> "$dir/argv.log"
    \\version=$(cat "$dir/version" 2>/dev/null || echo 0.163.0)
    \\turn=0
    \\mode=
    \\say() { printf '%s\n' "$1"; }
    \\done_turn() { say '{"method":"turn/completed","params":{"threadId":"th1","turn":{"id":"'"$1"'","status":"'"${2:-completed}"'","items":[]}}}'; }
    \\fail_turn() { say '{"method":"turn/completed","params":{"threadId":"th1","turn":{"id":"tu'"$turn"'","status":"failed","items":[],"error":{"message":"no","codexErrorInfo":"'"$1"'"}}}}'; }
    \\note() { say '{"method":"'"$1"'","params":{"threadId":"th1","turnId":"tu'"$turn"'",'"$2"'}}'; }
    \\while IFS= read -r l; do
    \\  printf '%s\n' "$l" >> "$dir/wire.log"
    \\  case "$l" in
    \\    '{"id":"srv'*|'{"error":'*) done_turn "tu$turn"; continue;;
    \\  esac
    \\  id=$(printf '%s' "$l" | sed -n 's/^{"id":\([0-9]*\),.*/\1/p')
    \\  method=$(printf '%s' "$l" | sed -n 's/^{"id":[0-9]*,"method":"\([^"]*\)".*/\1/p')
    \\  [ -z "$id" ] && continue
    \\  e=
    \\  case "$method" in
    \\    initialize) r='{"userAgent":"codex_cli_rs/'"$version"' (Linux)"}';;
    \\    thread/fork) r='{"thread":{"id":"th2"},"model":"m1","cwd":"/w"}';;
    \\    thread/list) r='{"data":[{"id":"l1","name":"Fix Bug in parser","preview":"fix it"},{"id":"l2","preview":"write docs"},{"id":"l3","preview":"PARSER cleanup"}],"nextCursor":null}';;
    \\    thread/backgroundTerminals/list)
    \\      r='{"data":[]}'
    \\      [ "$mode" = bgterm ] && [ ! -e "$dir/terminated" ] && r='{"data":[{"processId":"pty-5","itemId":"c5","command":"npm run dev","cwd":"/w"}]}'
    \\      if [ "$mode" = bgpages ]; then
    \\        p=$(printf '%s' "$l" | sed -n 's/.*"cursor":"c\([0-9]*\)".*/\1/p'); p=${p:-0}
    \\        next=null; [ "$p" -lt 24 ] && next='"c'"$((p+1))"'"'
    \\        r='{"data":[{"processId":"pty-p'"$p"'","itemId":"cp'"$p"'","command":"serve","cwd":"/w"}],"nextCursor":'"$next"'}'
    \\      fi;;
    \\    thread/backgroundTerminals/terminate) : > "$dir/terminated"; r='{"terminated":true}';;
    \\    account/login/start)
    \\      case "$l" in
    \\        *'"apiKey"'*) r='{"type":"apiKey"}';;
    \\        *'"chatgptDeviceCode"'*) r='{"type":"chatgptDeviceCode","loginId":"lg2","userCode":"ABCD","verificationUrl":"https://auth.invalid/device"}';;
    \\        *) r='{"type":"chatgpt","loginId":"lg1","authUrl":"https://auth.invalid/login"}';;
    \\      esac;;
    \\    account/login/cancel) r='{"status":"canceled"}';;
    \\    account/rateLimits/read) r='{"rateLimits":{"limitId":"codex","primary":{"usedPercent":40,"windowDurationMins":300,"resetsAt":1700000000}}}';;
    \\    thread/start|thread/resume)
    \\      r='{"thread":{"id":"th1"},"model":"m1","cwd":"/w"}'
    \\      case "$l" in *'"busy1"'*) e='{"code":-32600,"message":"cannot resume running thread busy1"}';; esac;;
    \\    config/read) r='{"config":{"model_context_window":272000}}';;
    \\    skills/list) r='{"data":[]}';;
    \\    model/list) r='{"data":[{"id":"m1","model":"m1","isDefault":true,"defaultReasoningEffort":"medium","serviceTiers":[{"id":"priority"}]}]}';;
    \\    thread/read)
    \\      case "$l" in
    \\        *'"empty1"'*) e='{"code":-32600,"message":"thread empty1 is not materialized yet; includeTurns is unavailable before first user message"}';;
    \\        *'"hist2"'*) r='{"thread":{"id":"hist2","turns":[{"id":"t1","status":"failed","items":[],"error":{"message":"no"}},{"id":"t2","status":"interrupted","items":[]},{"id":"t3","status":"completed","items":[]}]}}';;
    \\        *'"hist1"'*) r='{"thread":{"id":"hist1","turns":[{"id":"t1","status":"completed","items":[{"type":"commandExecution","id":"c1","command":"ls","cwd":"/w","status":"completed","startedAtMs":1000,"completedAtMs":1600}]}]}}';;
    \\        *) r='{"thread":{"id":"th1","historyMode":"legacy"}}';;
    \\      esac;;
    \\    turn/start) turn=$((turn+1)); mode=$(printf '%s' "$l" | sed -n 's/.*"text":"\([a-z]*\).*/\1/p'); case "$l" in *'"input":[]'*) mode=drop;; esac; r='{"turn":{"id":"tu'"$turn"'","status":"inProgress","items":[]}}';;
    \\    turn/steer) r='{"turnId":"tu'"$turn"'"}';;
    \\    turn/interrupt)
    \\      r='{}'
    \\      case "$mode:$l" in stuck:*'"turnId":"real"'*) ;; stuck:*) e='{"code":-32600,"message":"expected active turn id `tu'"$turn"'` but found `real`"}';; refuse:*) e='{"code":-32603,"message":"refused"}';; esac;;
    \\    *) r='{"method":"'"$method"'"}';;
    \\  esac
    \\  [ "$mode:$method" = hang:turn/interrupt ] && continue
    \\  if [ "$mode:$method" = late:turn/interrupt ]; then
    \\    case "$l" in *'"threadId":"ch1"'*) ;; *) say '{"method":"turn/started","params":{"threadId":"ch1","turn":{"id":"ct1","status":"inProgress","items":[],"rootTurnId":"tu'"$turn"'"}}}';; esac
    \\    continue
    \\  fi
    \\  if [ -n "$e" ]; then say "{\"id\":$id,\"error\":$e}"; [ "$mode:$method" = refuse:turn/interrupt ] && done_turn "tu$turn"; continue; fi
    \\  say "{\"id\":$id,\"result\":$r}"
    \\  case "$method" in
    \\    turn/start) ;;
    \\    turn/steer)
    \\      cid=$(printf '%s' "$l" | sed -n 's/.*"clientUserMessageId":"\([^"]*\)".*/\1/p')
    \\      case "$l" in *'"text":"keep'*) note item/completed '"item":{"type":"userMessage","id":"u-'"$cid"'","clientId":"'"$cid"'","content":[]}';; esac
    \\      continue;;
    \\    turn/interrupt)
    \\      case "$l" in
    \\        *'"threadId":"ch1"'*) sleep 0.5; say '{"method":"turn/completed","params":{"threadId":"ch1","turn":{"id":"ct1","status":"interrupted","items":[]}}}';;
    \\        *) done_turn "tu$turn" interrupted;;
    \\      esac
    \\      continue;;
    \\    account/login/start)
    \\      case "$l" in *'"type":"chatgpt"'*) (sleep 0.3; say '{"method":"account/login/completed","params":{"loginId":"lg1","success":true}}') & ;; esac
    \\      continue;;
    \\    account/rateLimits/read)
    \\      say '{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":41,"windowDurationMins":300,"resetsAt":1700000000}}}}'
    \\      say '{"method":"mcpServer/oauthLogin/completed","params":{"name":"docs","success":true}}'
    \\      continue;;
    \\    account/logout) say '{"method":"account/updated","params":{"authMode":null,"planType":null}}'; continue;;
    \\    thread/compact/start)
    \\      note item/started '"item":{"type":"contextCompaction","id":"cc1"}'
    \\      note item/completed '"item":{"type":"contextCompaction","id":"cc1"}'
    \\      continue;;
    \\    *) continue;;
    \\  esac
    \\  say '{"method":"turn/started","params":{"threadId":"th1","turn":{"id":"tu'"$turn"'","status":"inProgress","items":[]}}}'
    \\  case "$mode" in
    \\    ask) say '{"id":"srv'"$turn"'","method":"custom/ping","params":{"threadId":"th1","n":'"$turn"'}}';;
    \\    bg)
    \\      done_turn "tu$turn"
    \\      say '{"method":"turn/started","params":{"threadId":"th1","turn":{"id":"bg1","status":"inProgress","items":[]}}}'
    \\      done_turn bg1;;
    \\    usage)
    \\      note thread/tokenUsage/updated '"tokenUsage":{"total":{"inputTokens":5,"outputTokens":1},"last":{"inputTokens":5,"outputTokens":1},"modelContextWindow":258400}'
    \\      done_turn "tu$turn";;
    \\    items)
    \\      note item/started '"startedAtMs":1000,"item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/w","status":"inProgress"}'
    \\      note item/completed '"completedAtMs":1500,"item":{"type":"commandExecution","id":"c1","command":"ls","cwd":"/w","status":"completed","exitCode":0,"startedAtMs":1000,"completedAtMs":1500}'
    \\      note item/completed '"item":{"type":"imageGeneration","id":"ig1","status":"completed","fileId":"file-1"}'
    \\      note item/completed '"item":{"type":"agentMessage","id":"a1","text":"hi","moderation":{"moderated":true,"display":null}}'
    \\      note hook/completed '"run":{"id":"h1","eventName":"stop","sourcePath":"/h","status":"completed","entries":[{"kind":"warning","text":"careful"},{"kind":"stop","text":"halt"}],"statusMessage":"done"}'
    \\      note item/started '"item":{"type":"commandExecution","id":"c2","command":"rm","cwd":"/w","status":"inProgress"}'
    \\      note item/autoApprovalReview/completed '"reviewId":"r1","targetItemId":"c2","review":{"status":"denied","rationale":"too risky"}'
    \\      note item/completed '"item":{"type":"commandExecution","id":"c2","command":"rm","cwd":"/w","status":"declined"}'
    \\      done_turn "tu$turn";;
    \\    human) say '{"id":"srv'"$turn"'","method":"item/commandExecution/requestApproval","params":{"threadId":"th1","turnId":"tu'"$turn"'","itemId":"c1","kind":"humanCommand","command":"deploy"}}';;
    \\    tool) say '{"id":"srv'"$turn"'","method":"item/tool/call","params":{"threadId":"th1","turnId":"tu'"$turn"'","callId":"call1","tool":"lookup","arguments":{},"supportedResultFormat":"structuredContent"}}';;
    \\    spend) fail_turn projectSpendLimitExceeded;;
    \\    unauth) fail_turn unauthorized;;
    \\    stuck) say '{"method":"item/started","params":{"threadId":"th1","turnId":"real","item":{"type":"commandExecution","id":"c9","command":"sleep 99","cwd":"/w","status":"inProgress","processId":"pty-9"}}}';;
    \\    bgpages)
    \\      note item/started '"item":{"type":"commandExecution","id":"cp24","command":"serve","cwd":"/w","status":"inProgress","processId":"pty-p24"}'
    \\      done_turn "tu$turn";;
    \\    bgterm)
    \\      note item/started '"item":{"type":"commandExecution","id":"c5","command":"npm run dev","cwd":"/w","status":"inProgress","processId":"pty-5"}'
    \\      done_turn "tu$turn";;
    \\    spawn)
    \\      say '{"method":"turn/started","params":{"threadId":"ch1","turn":{"id":"ct1","status":"inProgress","items":[],"rootTurnId":"tu'"$turn"'"}}}'
    \\      done_turn "tu$turn";;
    \\    hang) say '{"method":"turn/started","params":{"threadId":"ch1","turn":{"id":"ct1","status":"inProgress","items":[],"rootTurnId":"tu'"$turn"'"}}}';;
    \\    long|drop|refuse|late) ;;
    \\    *) done_turn "tu$turn";;
    \\  esac
    \\done
    \\[ -e "$dir/login_on_exit" ] && say '{"method":"account/login/completed","params":{"loginId":"lg2","success":false}}'
;

/// Logs its arguments without the first, which it drops, then runs the
/// rest.
const wrapper =
    \\#!/bin/sh
    \\printf 'wrapped %s\n' "$*" >> "$(dirname "$0")/argv.log"
    \\shift
    \\exec "$@"
;

test {
    _ = @import("app_server_features_test.zig");
}

pub const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: agent.Env,
    path: []const u8,
    wrapper_path: []const u8,

    pub fn init() !Fixture {
        const io = std.testing.io;
        var fixture: Fixture = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(std.testing.allocator),
            .env = .{ .io = io, .gpa = std.testing.allocator, .environ = std.testing.environ },
            .path = "",
            .wrapper_path = "",
        };
        errdefer fixture.deinit();
        const a = fixture.arena.allocator();
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "codex.sh", .data = script, .flags = .{ .permissions = .executable_file } });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "wrap.sh", .data = wrapper, .flags = .{ .permissions = .executable_file } });
        fixture.path = try fixture.tmp.dir.realPathFileAlloc(io, "codex.sh", a);
        fixture.wrapper_path = try fixture.tmp.dir.realPathFileAlloc(io, "wrap.sh", a);
        return fixture;
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    /// The lines the script logged to `name`.
    pub fn log(fixture: *Fixture, name: []const u8) ![]const u8 {
        return fixture.tmp.dir.readFileAlloc(std.testing.io, name, fixture.arena.allocator(), .limited(1 << 20));
    }

    /// Makes app-servers started from now on report `version`.
    pub fn setVersion(fixture: *Fixture, version: []const u8) !void {
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "version", .data = version });
    }

    /// Waits up to the test timeout until a logged line holds `needle`.
    pub fn waitForLine(fixture: *Fixture, name: []const u8, needle: []const u8) ![]const u8 {
        for (0..200) |_| {
            const lines = fixture.linesWith(name, needle) catch &.{};
            if (lines.len > 0) return lines[0];
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return error.TestExpectedLine;
    }

    /// The logged lines holding `needle`.
    pub fn linesWith(fixture: *Fixture, name: []const u8, needle: []const u8) ![]const []const u8 {
        const a = fixture.arena.allocator();
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, try fixture.log(name), '\n');
        while (lines.next()) |line| if (std.mem.indexOf(u8, line, needle) != null) try out.append(a, line);
        return out.items;
    }
};

/// Reads events until one of kind `tag`, which the caller destroys.
pub fn waitFor(session: *agent.Session, tag: std.meta.Tag(types.Event.Payload)) !*agent.providerkit.runtime.OwnedEvent {
    while (true) {
        const owned = try session.nextEvent(timeout);
        if (owned.event.kind() == tag) return owned;
        owned.destroy();
    }
}

test "an unknown server request becomes native_request and is answered with a result or an error" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try std.testing.expect(provider.capabilities().native_requests);
    const session = try provider.start(.{}, null);
    defer session.deinit();

    const first = try session.send(.{ .text = "ask once" }, null);
    {
        const owned = try waitFor(session, .native_request);
        defer owned.destroy();
        const request = owned.event.payload.native_request;
        try std.testing.expectEqualStrings("custom/ping", request.method);
        try std.testing.expectEqualStrings("{\"threadId\":\"th1\",\"n\":1}", request.params.?.bytes);
        try std.testing.expectEqualStrings("", request.subagent_id);
        try session.respond(request.id, .{ .native = .{ .result = .of("{\"ok\":1}") } }, null);
    }
    try std.testing.expectEqual(types.TurnStatus.completed, (try first.wait(a, timeout, null)).status);

    const second = try session.send(.{ .text = "ask again" }, null);
    {
        const owned = try waitFor(session, .native_request);
        defer owned.destroy();
        try session.respond(owned.event.payload.native_request.id, .{ .native = .{ .@"error" = .{ .code = 7, .message = "nope" } } }, null);
    }
    try std.testing.expectEqual(types.TurnStatus.completed, (try second.wait(a, timeout, null)).status);

    try std.testing.expectEqualStrings("{\"id\":\"srv1\",\"result\":{\"ok\":1}}", (try fixture.linesWith("wire.log", "\"srv1\""))[0]);
    try std.testing.expectEqualStrings("{\"error\":{\"code\":7,\"message\":\"nope\"},\"id\":\"srv2\"}", (try fixture.linesWith("wire.log", "\"srv2\""))[0]);
}

test "closing on a shared app-server interrupts the turn, unsubscribes, and withdraws pending requests locally" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const provider = try root.create(fixture.env, .{ .path = fixture.path, .shared_server = true });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();

    _ = try session.send(.{ .text = "ask and wait" }, null);
    const request_id = blk: {
        const owned = try waitFor(session, .native_request);
        defer owned.destroy();
        break :blk try fixture.arena.allocator().dupe(u8, owned.event.payload.native_request.id);
    };
    session.close();
    const owned = try waitFor(session, .request_resolved);
    defer owned.destroy();
    const resolved = owned.event.payload.request_resolved;
    try std.testing.expectEqualStrings(request_id, resolved.request_id);
    try std.testing.expectEqual(types.RequestKind.native, resolved.kind);
    try std.testing.expectEqual(types.RequestOutcome.withdrawn, resolved.outcome);

    try std.testing.expectEqual(@as(usize, 1), (try fixture.linesWith("wire.log", "\"thread/unsubscribe\"")).len);
    const interrupts = try fixture.linesWith("wire.log", "\"turn/interrupt\"");
    try std.testing.expectEqual(@as(usize, 1), interrupts.len);
    try std.testing.expect(std.mem.indexOf(u8, interrupts[0], "\"turnId\":\"tu1\"") != null);
    const wire = try fixture.log("wire.log");
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"turn/interrupt\"").? < std.mem.indexOf(u8, wire, "\"thread/unsubscribe\"").?);
    try std.testing.expectEqual(@as(usize, 0), (try fixture.linesWith("wire.log", "\"srv1\"")).len);
}

test "turns ask for detailed reasoning summaries unless an option sets one" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    {
        const session = try provider.start(.{}, null);
        defer session.deinit();
        _ = try session.run(.{ .text = "one" }, a, timeout, null);
        _ = try session.run(.{ .text = "two", .provider_options = .of("{\"reasoning_summary\":\"concise\"}") }, a, timeout, null);
    }
    {
        const session = try provider.start(.{ .config = .{ .provider_options = .of("{\"reasoning_summary\":\"auto\"}") } }, null);
        defer session.deinit();
        _ = try session.run(.{ .text = "three" }, a, timeout, null);
    }
    const starts = try fixture.linesWith("wire.log", "\"turn/start\"");
    try std.testing.expectEqual(@as(usize, 3), starts.len);
    const want = [_][]const u8{ "\"summary\":\"detailed\"", "\"summary\":\"concise\"", "\"summary\":\"auto\"" };
    for (starts, want) |line, summary| {
        try std.testing.expect(std.mem.indexOf(u8, line, summary) != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"summary\""));
    }
}

test "turn_started carries the Codex turn ID, the client ID, and the origin of turns Codex starts" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    try std.testing.expectEqual(@as(i64, 272000), (try session.state(a)).usage.context_window);

    const turn = try session.send(.{ .text = "bg please", .turn_id = "c1" }, null);
    {
        const owned = try waitFor(session, .turn_started);
        defer owned.destroy();
        const started = owned.event.payload.turn_started;
        try std.testing.expectEqualStrings("c1", turn.id.slice());
        try std.testing.expectEqualStrings(turn.id.slice(), owned.event.turn_id);
        try std.testing.expectEqualStrings("tu1", started.native_turn_id);
        try std.testing.expectEqualStrings("", started.origin);
    }
    {
        const owned = try waitFor(session, .turn_started);
        defer owned.destroy();
        const started = owned.event.payload.turn_started;
        try std.testing.expectEqualStrings("bg1", started.native_turn_id);
        try std.testing.expectEqualStrings("codex", started.origin);
        try std.testing.expect(!std.mem.eql(u8, "c1", owned.event.turn_id));
    }

    _ = try session.run(.{ .text = "usage" }, a, timeout, null);
    try std.testing.expectEqual(@as(i64, 258400), (try session.state(a)).usage.context_window);
}

test "provider call reaches a short-lived and a shared app-server" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    for ([_]bool{ false, true }) |shared| {
        const provider = try root.create(fixture.env, .{ .path = fixture.path, .shared_server = shared });
        defer provider.deinit();
        try std.testing.expect(provider.capabilities().provider_call);
        const result = try provider.call(a, "account/read", .of("{}"), .{}, null);
        try std.testing.expectEqualStrings("{\"method\":\"account/read\"}", result.?.bytes);
    }
    const calls = try fixture.linesWith("wire.log", "\"account/read\"");
    try std.testing.expectEqual(@as(usize, 2), calls.len);
    try std.testing.expectEqualStrings("{\"id\":2,\"method\":\"account/read\",\"params\":{}}", calls[0]);
}

test "command prefixes wrap the app-server; a shared app-server ignores the session's" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const prefix: []const []const u8 = &.{ fixture.wrapper_path, "provider-level" };
    {
        const provider = try root.create(fixture.env, .{ .path = fixture.path, .command_prefix = prefix });
        defer provider.deinit();
        _ = try provider.call(a, "account/read", null, .{}, null);
        const session = try provider.start(.{ .config = .{ .command_prefix = &.{ fixture.wrapper_path, "session-level" } } }, null);
        session.deinit();
    }
    {
        const provider = try root.create(fixture.env, .{ .path = fixture.path, .shared_server = true });
        defer provider.deinit();
        const session = try provider.start(.{ .config = .{ .command_prefix = &.{ fixture.wrapper_path, "ignored" } } }, null);
        defer session.deinit();
        const owned = try waitFor(session, .notice);
        defer owned.destroy();
        try std.testing.expectEqualStrings("config_ignored", owned.event.payload.notice.code);
        try std.testing.expect(std.mem.indexOf(u8, owned.event.payload.notice.message, "command_prefix on a shared app-server") != null);
    }
    const wrapped = try fixture.linesWith("argv.log", "wrapped");
    try std.testing.expectEqual(@as(usize, 2), wrapped.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "wrapped provider-level {s} app-server", .{fixture.path}), wrapped[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "wrapped session-level {s} app-server", .{fixture.path}), wrapped[1]);
    try std.testing.expectEqual(@as(usize, 0), (try fixture.linesWith("argv.log", "ignored")).len);
}

test "MCP server settings Codex cannot apply get a config_ignored notice, and strict refuses them" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    var servers: std.json.ArrayHashMap(types.McpServer) = .{};
    try servers.map.put(a, "docs", .{ .url = "https://docs.invalid/mcp", .always_load = true, .oauth = .{ .client_id = "app" } });
    {
        const session = try provider.start(.{ .config = .{ .mcp_servers = servers } }, null);
        defer session.deinit();
        const owned = try waitFor(session, .notice);
        defer owned.destroy();
        try std.testing.expectEqualStrings("config_ignored", owned.event.payload.notice.code);
        try std.testing.expect(std.mem.indexOf(u8, owned.event.payload.notice.message, "mcp_servers[docs].always_load, mcp_servers[docs].oauth") != null);
    }
    try std.testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .mcp_servers = servers, .strict = true } }, null));
}

test "items carry their times, file images, auto-review denials, hook entries, and a moderation notice" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    _ = try session.send(.{ .text = "items" }, null);
    var checked: [6]bool = @splat(false);
    while (true) {
        const owned = try session.nextEvent(timeout);
        defer owned.destroy();
        switch (owned.event.payload) {
            .item_completed => |done| {
                const item = done.item;
                if (std.mem.eql(u8, item.id, "c1")) {
                    try std.testing.expectEqual(@as(i64, 1000), item.started_at_ms);
                    try std.testing.expectEqual(@as(i64, 1500), item.completed_at_ms);
                    try std.testing.expectEqual(@as(i64, 500), item.tool.?.duration_ms);
                    checked[0] = true;
                } else if (std.mem.eql(u8, item.id, "ig1")) {
                    try std.testing.expectEqualStrings("file-1", item.tool.?.images[0].file_id);
                    checked[1] = true;
                } else if (std.mem.eql(u8, item.id, "c2")) {
                    try std.testing.expectEqual(types.ItemStatus.declined, item.status);
                    try std.testing.expectEqualStrings("too risky", item.tool.?.output);
                    checked[2] = true;
                }
            },
            .notice => |notice| if (std.mem.eql(u8, notice.code, types.notice_code.moderated)) {
                try std.testing.expectEqual(types.NoticeLevel.warning, notice.level);
                try std.testing.expectEqualStrings("{\"moderated\":true,\"display\":null}", notice.data.?.bytes);
                checked[3] = true;
            },
            .hook_run => |run| {
                try std.testing.expectEqual(@as(usize, 3), run.entries.len);
                const kinds = [_]types.HookEntryKind{ .warning, .stop, .other };
                const texts = [_][]const u8{ "careful", "halt", "done" };
                for (run.entries, kinds, texts) |entry, kind, text| {
                    try std.testing.expectEqual(kind, entry.kind);
                    try std.testing.expectEqualStrings(text, entry.text);
                }
                checked[4] = true;
            },
            .native => |native| if (std.mem.eql(u8, native.name, "codex/item/autoApprovalReview/completed")) {
                checked[5] = true;
            },
            .turn_completed => break,
            else => {},
        }
    }
    for (checked) |seen| try std.testing.expect(seen);
}

test "a human-command approval offers only accept, decline, and cancel" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const turn = try session.send(.{ .text = "human" }, null);
    {
        const owned = try waitFor(session, .permission_request);
        defer owned.destroy();
        const request = owned.event.payload.permission_request;
        try std.testing.expectEqualSlices(types.PermissionDecision, &.{ .allow, .deny, .cancel }, request.decisions);
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.InvalidAnswer, session.respond(request.id, .{ .permission = .{ .decision = .allow_session } }, &diag));
        try session.respond(request.id, .{ .permission = .{ .decision = .allow } }, null);
    }
    _ = try turn.wait(a, timeout, null);
    try std.testing.expectEqualStrings("{\"id\":\"srv1\",\"result\":{\"decision\":\"accept\"}}", (try fixture.linesWith("wire.log", "\"srv1\""))[0]);
}

test "additional context is restored after compaction only before Codex 0.171" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_][]const u8{ "0.163.0", "0.171.0" }) |version| {
        var fixture: Fixture = try .init();
        defer fixture.deinit();
        const a = fixture.arena.allocator();
        try fixture.setVersion(version);
        const provider = try root.create(fixture.env, .{ .path = fixture.path });
        defer provider.deinit();
        const session = try provider.start(.{}, null);
        defer session.deinit();
        const context = "{\"additional_context\":{\"note\":{\"kind\":\"application\",\"value\":\"v\"}}}";
        _ = try session.run(.{ .text = "one", .provider_options = .of(context) }, a, timeout, null);
        try session.compact("", null);
        if (std.mem.eql(u8, version, "0.163.0")) {
            const inject = try fixture.waitForLine("wire.log", "\"thread/inject_items\"");
            try std.testing.expect(std.mem.indexOf(u8, inject, "<note>v</note>") != null);
        } else {
            _ = try session.run(.{ .text = "two" }, a, timeout, null);
            try std.testing.expectEqual(@as(usize, 0), (try fixture.linesWith("wire.log", "\"thread/inject_items\"")).len);
        }
    }
}

test "an interrupt refused for another running turn stops that turn and its background terminals" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const turn = try session.send(.{ .text = "stuck" }, null);
    (try waitFor(session, .item_started)).destroy();
    // A named turn Codex does not run is not swapped for the one it runs.
    try std.testing.expectError(error.Protocol, turn.interrupt(null));
    try std.testing.expectEqual(@as(usize, 1), (try fixture.linesWith("wire.log", "\"turn/interrupt\"")).len);
    try session.interrupt("", null);
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try turn.wait(a, timeout, null)).status);
    const interrupts = try fixture.linesWith("wire.log", "\"turn/interrupt\"");
    try std.testing.expectEqual(@as(usize, 3), interrupts.len);
    try std.testing.expect(std.mem.indexOf(u8, interrupts[0], "\"turnId\":\"tu1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, interrupts[1], "\"turnId\":\"tu1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, interrupts[2], "\"turnId\":\"real\"") != null);
    const terminate = try fixture.waitForLine("wire.log", "\"thread/backgroundTerminals/terminate\"");
    try std.testing.expect(std.mem.indexOf(u8, terminate, "\"processId\":\"pty-9\"") != null);
}

test "an interrupt waits once for Codex, not once more per subagent turn" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    _ = try session.send(.{ .text = "hang" }, null);
    (try waitFor(session, .task_updated)).destroy();
    const io = std.testing.io;
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectError(error.Timeout, session.interrupt("", null));
    const waited = std.Io.Clock.awake.now(io).toMilliseconds() - began;
    try std.testing.expect(waited < agent.providerkit.interrupt_ack_timeout_ms + 1000);
    const interrupts = try fixture.linesWith("wire.log", "\"turn/interrupt\"");
    errdefer std.debug.print("waited {d} ms; wire.log:\n{s}\n", .{ waited, fixture.log("wire.log") catch "" });
    try std.testing.expectEqual(@as(usize, 2), interrupts.len);
}

test "a steer Codex records starts its own turn and one it never records is dropped" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const first = try session.send(.{ .text = "long", .turn_id = "L1" }, null);
    (try waitFor(session, .turn_started)).destroy();
    const kept = try session.send(.{ .text = "keep it", .turn_id = "s1", .delivery = .steer }, null);
    {
        const owned = try waitFor(session, .turn_started);
        defer owned.destroy();
        try std.testing.expectEqualStrings("s1", owned.event.turn_id);
        try std.testing.expectEqualStrings("L1", owned.event.payload.turn_started.joined_turn_id);
    }
    const lost = try session.send(.{ .text = "lose it", .turn_id = "s2", .delivery = .steer }, null);
    try first.interrupt(null);
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Cancelled, lost.wait(a, timeout, &diag));
    try std.testing.expectEqualStrings(types.error_code.prompt_dropped, diag.info.?.code);
    try std.testing.expectEqual(types.TurnStatus.interrupted, (try kept.wait(a, timeout, null)).status);
    const result = try first.wait(a, timeout, null);
    try std.testing.expectEqualStrings(types.error_code.interrupted, result.@"error".?.code);
}

test "a turn interrupted before Codex recorded its prompt ends with prompt_dropped" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const turn = try session.send(.{ .text = "drop" }, null);
    (try waitFor(session, .turn_started)).destroy();
    try turn.interrupt(null);
    const result = try turn.wait(a, timeout, null);
    try std.testing.expectEqual(types.TurnStatus.interrupted, result.status);
    try std.testing.expectEqualStrings(types.error_code.prompt_dropped, result.@"error".?.code);
}

fn structuredTool(_: ?*anyopaque, arena: std.mem.Allocator, _: types.ToolCallRequest) types.ToolResult {
    return .{ .content = arena.dupe(types.ToolContent, &.{.{ .text = "42" }}) catch &.{}, .structured_content = .of("{\"answer\":42}") };
}

test "host tools declare output schemas on Codex 0.177 and answer with structured content" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const tools = [_]types.ToolDef{.{ .name = "lookup", .input_schema = .of("{\"type\":\"object\"}"), .output_schema = .of("{\"type\":\"object\"}") }};
    const start: agent.StartOptions = .{ .config = .{ .tools = &tools }, .tool_handler = .{ .call = structuredTool } };
    try fixture.setVersion("0.163.0");
    (try provider.start(start, null)).deinit();
    try fixture.setVersion("0.177.0");
    const session = try provider.start(start, null);
    defer session.deinit();
    // Codex does not report its tools; host tools stay in the config.
    try std.testing.expect((try session.info(a)).tools == null);
    try std.testing.expectEqual(types.TurnStatus.completed, (try session.run(.{ .text = "tool" }, a, timeout, null)).status);
    const starts = try fixture.linesWith("wire.log", "\"thread/start\"");
    try std.testing.expectEqual(@as(usize, 2), starts.len);
    try std.testing.expect(std.mem.indexOf(u8, starts[0], "outputSchema") == null);
    try std.testing.expect(std.mem.indexOf(u8, starts[1], "\"outputSchema\":{\"type\":\"object\"}") != null);
    try std.testing.expectEqualStrings("{\"id\":\"srv1\",\"result\":{\"structuredContent\":{\"answer\":42},\"success\":true}}", (try fixture.linesWith("wire.log", "\"srv1\""))[0]);
}

test "models list the flex service tier from Codex 0.156" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    try fixture.setVersion("0.155.0");
    const old = try provider.listModels(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 1), old[0].service_tiers.len);
    try fixture.setVersion("0.156.0");
    const new = try provider.listModels(a, .{}, null);
    try std.testing.expectEqual(@as(usize, 2), new[0].service_tiers.len);
    try std.testing.expectEqualStrings("priority", new[0].service_tiers[0]);
    try std.testing.expectEqualStrings("flex", new[0].service_tiers[1]);
}

test "threads get the model's default effort when none is set, and the service tier" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    {
        const session = try provider.start(.{ .config = .{ .service_tier = "flex" } }, null);
        defer session.deinit();
        _ = try session.run(.{ .text = "one", .service_tier = "priority" }, a, timeout, null);
        _ = try session.run(.{ .text = "two", .provider_options = .of("{\"service_tier\":\"flex\"}") }, a, timeout, null);
    }
    (try provider.start(.{ .config = .{ .effort = "high" } }, null)).deinit();
    (try provider.start(.{ .config = .{ .resume_id = "th0", .model = "m1" } }, null)).deinit();
    (try provider.start(.{ .config = .{ .resume_id = "th0" } }, null)).deinit();
    const starts = try fixture.linesWith("wire.log", "\"thread/start\"");
    try std.testing.expect(std.mem.indexOf(u8, starts[0], "\"model_reasoning_effort\":\"medium\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, starts[0], "\"serviceTier\":\"flex\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, starts[1], "\"model_reasoning_effort\":\"high\"") != null);
    const resumes = try fixture.linesWith("wire.log", "\"thread/resume\"");
    try std.testing.expect(std.mem.indexOf(u8, resumes[0], "\"model_reasoning_effort\":\"medium\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumes[1], "model_reasoning_effort") == null);
    try std.testing.expectEqual(@as(usize, 2), (try fixture.linesWith("wire.log", "\"model/list\"")).len);
    const turns = try fixture.linesWith("wire.log", "\"turn/start\"");
    try std.testing.expect(std.mem.indexOf(u8, turns[0], "\"serviceTier\":\"priority\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, turns[0], "serviceTierForTurn") == null);
    try std.testing.expect(std.mem.indexOf(u8, turns[1], "\"serviceTierForTurn\":\"flex\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, turns[1], "\"serviceTier\"") == null);
}

test "turn and resume errors carry uniform or native codes; spend limits are not retryable" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const spend = try session.run(.{ .text = "spend" }, a, timeout, null);
    try std.testing.expectEqual(types.TurnStatus.failed, spend.status);
    try std.testing.expectEqualStrings("projectSpendLimitExceeded", spend.@"error".?.code);
    try std.testing.expect(!spend.@"error".?.retryable);
    const unauthorized = try session.run(.{ .text = "unauth" }, a, timeout, null);
    try std.testing.expectEqualStrings(types.error_code.auth_required, unauthorized.@"error".?.code);
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Protocol, provider.start(.{ .config = .{ .resume_id = "busy1" } }, &diag));
    try std.testing.expectEqualStrings(types.error_code.thread_in_use, diag.info.?.code);
}

test "history carries item times and the error items of failed and interrupted turns; a thread without turns has no items" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const provider = try root.create(fixture.env, .{ .path = fixture.path });
    defer provider.deinit();
    const items = try provider.readHistory(a, "hist1", .{}, null);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(i64, 1000), items[0].started_at_ms);
    try std.testing.expectEqual(@as(i64, 1600), items[0].completed_at_ms);
    try std.testing.expectEqual(@as(i64, 600), items[0].tool.?.duration_ms);
    try std.testing.expectEqual(@as(usize, 0), (try provider.readHistory(a, "empty1", .{}, null)).len);

    // A failed and an interrupted turn end with the error item the live
    // session emits.
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const live = try session.run(.{ .text = "spend" }, a, timeout, null);
    const live_error = live.items[live.items.len - 1];
    const stored = try provider.readHistory(a, "hist2", .{}, null);
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expectEqual(types.ItemKind.@"error", stored[0].kind);
    try std.testing.expectEqualStrings("error-t1", stored[0].id);
    try std.testing.expectEqualStrings("t1", stored[0].turn_id);
    try std.testing.expectEqual(live_error.status, stored[0].status);
    try std.testing.expectEqualStrings(live_error.text, stored[0].text);
    try std.testing.expectEqualStrings("error-t2", stored[1].id);
    try std.testing.expectEqual(types.ItemStatus.cancelled, stored[1].status);
    try std.testing.expectEqualStrings("turn interrupted", stored[1].text);
}

test "custom prompts in CODEX_HOME are slash commands" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const io = std.testing.io;
    try fixture.tmp.dir.createDirPath(io, "home/prompts");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "home/prompts/review.md", .data = "---\ndescription: Review the diff\nargument-hint: [file]\n---\nReview $1\n" });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "home/prompts/notes.txt", .data = "not a prompt" });
    var env: types.StringMap = .{};
    try env.map.put(a, "CODEX_HOME", try fixture.tmp.dir.realPathFileAlloc(io, "home", a));
    const provider = try root.create(fixture.env, .{ .path = fixture.path, .env = env });
    defer provider.deinit();
    const session = try provider.start(.{}, null);
    defer session.deinit();
    const owned = try waitFor(session, .session_updated);
    defer owned.destroy();
    const commands = owned.event.payload.session_updated.info.commands;
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqualStrings("prompts:review", commands[0].name);
    try std.testing.expectEqual(types.SlashCommandKind.prompt, commands[0].kind);
    try std.testing.expectEqualStrings("Review the diff", commands[0].description);
    try std.testing.expectEqualStrings("[file]", commands[0].argument_hint);
}
