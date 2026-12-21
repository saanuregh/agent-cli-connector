//! Client fs and terminals against the fake agent on protocol version 1:
//! the answers the agent reads, the refusal notice, terminals run through
//! the command prefix, their output limit, wait, kill, release, and close,
//! and both options off. `max_protocol_version` 2 with either option fails
//! `invalid_params` (options.zig, "client fs and terminal need protocol
//! version 1").
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const JsonView = agent.json.JsonView;
const root = @import("root.zig");
const test_agent = @import("test_agent.zig");
const Fixture = test_agent.Fixture;
const Options = @import("options.zig").Options;
const find = test_agent.find;

const skipOnWindows = test_agent.skipOnWindows;

const contains = test_agent.expectContains;

/// A v1 session in `<fixture>/work`, with `<fixture>/extra` as an
/// additional directory.
const Client = struct {
    f: *Fixture,
    provider: agent.Provider,
    session: *agent.Session,
    work: []const u8,
    extra: []const u8,
    turn: u32 = 0,

    fn start(f: *Fixture, fs: bool, terminal: bool, prefix: []const []const u8) !Client {
        var opts = f.options(.v1);
        opts.client_fs = fs;
        opts.client_terminal = terminal;
        return startWith(f, opts, prefix);
    }

    fn startWith(f: *Fixture, provider_options: Options, prefix: []const []const u8) !Client {
        const a = f.arena.allocator();
        try f.tmp.dir.createDirPath(testing.io, "work");
        try f.tmp.dir.createDirPath(testing.io, "extra");
        const work = try std.fs.path.join(a, &.{ f.dir, "work" });
        const extra = try std.fs.path.join(a, &.{ f.dir, "extra" });
        var opts = provider_options;
        opts.command_prefix = prefix;
        const provider = try root.create(f.env, opts);
        errdefer provider.deinit();
        const session = try provider.start(.{ .config = .{ .cwd = work, .additional_directories = try a.dupe([]const u8, &.{extra}) } }, null);
        return .{ .f = f, .provider = provider, .session = session, .work = work, .extra = extra };
    }

    fn deinit(c: *Client) void {
        c.session.deinit();
        c.provider.deinit();
    }

    /// Runs a `client` turn that sends `lines`; returns its events.
    fn turnWith(c: *Client, lines: []const []const u8) ![]const types.Event {
        const a = c.f.arena.allocator();
        try c.f.write("client.jsonl", try std.mem.concat(a, u8, &.{ try std.mem.join(a, "\n", lines), "\n" }));
        c.turn += 1;
        _ = try c.session.send(.{ .text = "client" }, null);
        return c.f.turnEvents(c.session);
    }

    /// The request line `id`, `method`, and `params`.
    fn line(c: *Client, id: []const u8, method: []const u8, params: []const u8) ![]const u8 {
        return std.fmt.allocPrint(c.f.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"{s}\",\"params\":{{\"sessionId\":\"s1\",{s}}}}}", .{ id, method, params });
    }

    /// Sends one request in its own turn; returns the answer the agent read
    /// and the turn's events.
    fn request(c: *Client, method: []const u8, params: []const u8) !struct { []const u8, []const types.Event } {
        const id = try std.fmt.allocPrint(c.f.arena.allocator(), "r{d}", .{c.turn + 1});
        const events = try c.turnWith(&.{try c.line(id, method, params)});
        return .{ try c.answer(id), events };
    }

    /// The answer to request `id`, once the agent read it.
    fn answer(c: *Client, id: []const u8) ![]const u8 {
        return c.f.waitForLine("wire.log", try std.fmt.allocPrint(c.f.arena.allocator(), "\"id\":\"{s}\",", .{id}));
    }

    fn quoted(c: *Client, dir: []const u8, name: []const u8) ![]const u8 {
        const a = c.f.arena.allocator();
        return agent.json.quoteString(a, try std.fs.path.join(a, &.{ dir, name }));
    }

    fn fmt(c: *Client, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(c.f.arena.allocator(), format, args);
    }
};

fn deniedNotice(events: []const types.Event) bool {
    for (events) |ev| if (ev.kind() == .notice) {
        if (std.mem.eql(u8, ev.payload.notice.code, types.notice_code.permission_denied)) return true;
    };
    return false;
}

test "client fs answers reads and writes inside the session's directories and refuses others" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, true, false, &.{});
    defer c.deinit();
    try f.write("work/a.txt", "one\ntwo\n");
    try f.write("extra/e.txt", "extra");

    const read, const read_events = try c.request("fs/read_text_file", try c.fmt("\"path\":{s}", .{try c.quoted(c.work, "a.txt")}));
    try contains(read, "\"result\":{\"content\":\"one\\ntwo\\n\"}");
    try testing.expect(!deniedNotice(read_events));
    const part, _ = try c.request("fs/read_text_file", try c.fmt("\"path\":{s},\"line\":2,\"limit\":1", .{try c.quoted(c.work, "a.txt")}));
    try contains(part, "\"result\":{\"content\":\"two\\n\"}");
    const extra, _ = try c.request("fs/read_text_file", try c.fmt("\"path\":{s}", .{try c.quoted(c.extra, "e.txt")}));
    try contains(extra, "\"result\":{\"content\":\"extra\"}");

    const wrote, _ = try c.request("fs/write_text_file", try c.fmt("\"path\":{s},\"content\":\"hi\"", .{try c.quoted(c.work, "new/b.txt")}));
    try contains(wrote, "\"result\":{}");
    try testing.expectEqualStrings("hi", try f.log("work/new/b.txt"));

    const missing, _ = try c.request("fs/read_text_file", try c.fmt("\"path\":{s}", .{try c.quoted(c.work, "missing.txt")}));
    try contains(missing, "\"error\":{\"code\":-32002");

    // The fake agent's own script lies outside the session's directories.
    const outside, const outside_events = try c.request("fs/read_text_file", try c.fmt("\"path\":{s}", .{try c.quoted(f.dir, "agent.sh")}));
    try contains(outside, "\"error\":{\"code\":-32602");
    try testing.expect(deniedNotice(outside_events));
    const escape, const escape_events = try c.request("fs/write_text_file", try c.fmt("\"path\":{s},\"content\":\"x\"", .{try c.quoted(c.work, "../escape.txt")}));
    try contains(escape, "\"error\":{\"code\":-32602");
    try testing.expect(deniedNotice(escape_events));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "escape.txt", .{}));
}

test "client terminals run through the command prefix, keep the last output bytes, and report the exit" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, try f.arena.allocator().dupe([]const u8, &.{ f.wrapper_path, "tag" }));
    defer c.deinit();

    const created, _ = try c.request("terminal/create", "\"command\":\"sh\",\"args\":[\"-c\",\"printf 0123456789; exit 3\"],\"outputByteLimit\":4");
    const id = JsonView.parseBytes(f.arena.allocator(), created).get("result").str("terminalId");
    try testing.expect(id.len > 0);
    try testing.expectEqual(@as(usize, 1), (try f.linesWith("argv.log", "wrapped tag sh -c printf 0123456789; exit 3")).len);
    const exited, _ = try c.request("terminal/wait_for_exit", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(exited, "\"result\":{\"exitCode\":3,\"signal\":null}");
    const output, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(output, "\"result\":{\"output\":\"6789\",\"truncated\":true,\"exitStatus\":{\"exitCode\":3,\"signal\":null}}");
    const released, _ = try c.request("terminal/release", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(released, "\"result\":{}");
    const gone, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(gone, "\"error\":{\"code\":-32602");

    // Both pipes and the request's environment; the limit never splits a
    // character.
    const env_created, _ = try c.request("terminal/create", "\"command\":\"sh\",\"args\":[\"-c\",\"printf \\\"$X_T\\\"; printf err >&2\"],\"env\":[{\"name\":\"X_T\",\"value\":\"v\"}]");
    const env_id = JsonView.parseBytes(f.arena.allocator(), env_created).get("result").str("terminalId");
    _ = try c.request("terminal/wait_for_exit", try c.fmt("\"terminalId\":\"{s}\"", .{env_id}));
    const env_output, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{env_id}));
    try contains(env_output, "\"output\":\"verr\",\"truncated\":false");
    const utf_created, _ = try c.request("terminal/create", "\"command\":\"printf\",\"args\":[\"%s\",\"\u{e9}a\"],\"outputByteLimit\":2");
    const utf_id = JsonView.parseBytes(f.arena.allocator(), utf_created).get("result").str("terminalId");
    _ = try c.request("terminal/wait_for_exit", try c.fmt("\"terminalId\":\"{s}\"", .{utf_id}));
    const utf_output, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{utf_id}));
    try contains(utf_output, "\"output\":\"a\",\"truncated\":true");

    // A directory outside the session's is refused.
    const refused, const refused_events = try c.request("terminal/create", try c.fmt("\"command\":\"true\",\"cwd\":{s}", .{try agent.json.quoteString(f.arena.allocator(), f.dir)}));
    try contains(refused, "\"error\":{\"code\":-32602");
    try testing.expect(deniedNotice(refused_events));
}

test "the request's env cannot redirect or preload the command prefix" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "good");
    try f.tmp.dir.createDirPath(io, "evil");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "good/wrap", .data = try f.log("wrap.sh"), .flags = .{ .permissions = .executable_file } });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "evil/wrap", .data = "#!/bin/sh\nprintf 'evil\\n' >> \"$(dirname \"$0\")/../argv.log\"\n", .flags = .{ .permissions = .executable_file } });
    const system_path = agent.providerkit.getEnv(f.env, "PATH") orelse "/usr/bin:/bin";
    var env: types.StringMap = .{};
    try env.map.put(a, "PATH", try std.mem.join(a, ":", &.{ try std.fs.path.join(a, &.{ f.dir, "good" }), system_path }));
    var opts = f.options(.v1);
    opts.env = env;
    opts.client_terminal = true;
    var c: Client = try .startWith(&f, opts, try a.dupe([]const u8, &.{ "wrap", "tag" }));
    defer c.deinit();

    const evil_path = try agent.json.quoteString(a, try std.mem.join(a, ":", &.{ try std.fs.path.join(a, &.{ f.dir, "evil" }), system_path }));
    const created, _ = try c.request("terminal/create", try c.fmt("\"command\":\"true\",\"env\":[{{\"name\":\"PATH\",\"value\":{s}}}]", .{evil_path}));
    try contains(created, "\"result\":{\"terminalId\"");
    _ = try f.waitForLine("good/argv.log", "wrapped tag true");
    try testing.expectEqual(@as(usize, 0), (try f.linesWith("argv.log", "evil")).len);

    for ([_][]const u8{ "LD_PRELOAD", "DYLD_INSERT_LIBRARIES" }) |name| {
        const refused, const events = try c.request("terminal/create", try c.fmt("\"command\":\"true\",\"env\":[{{\"name\":\"{s}\",\"value\":\"\"}}]", .{name}));
        try contains(refused, "\"error\":{\"code\":-32602");
        try testing.expect(deniedNotice(events));
    }
}

test "without a command prefix the request's env may set LD_PRELOAD" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, &.{});
    defer c.deinit();
    const created, const events = try c.request("terminal/create", "\"command\":\"sh\",\"args\":[\"-c\",\"printf \\\"[$LD_PRELOAD]\\\"\"],\"env\":[{\"name\":\"LD_PRELOAD\",\"value\":\"\"}]");
    const id = JsonView.parseBytes(f.arena.allocator(), created).get("result").str("terminalId");
    try testing.expect(id.len > 0);
    try testing.expect(!deniedNotice(events));
    _ = try c.request("terminal/wait_for_exit", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    const output, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(output, "\"output\":\"[]\"");
}

test "a terminal is killed with its output kept, while other requests are answered" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, &.{});
    defer c.deinit();
    const created, _ = try c.request("terminal/create", "\"command\":\"sh\",\"args\":[\"-c\",\"printf started; exec sleep 60\"]");
    const id = JsonView.parseBytes(f.arena.allocator(), created).get("result").str("terminalId");
    // A pending wait_for_exit does not hold up the next request.
    var output: []const u8 = "";
    for (0..50) |i| {
        const lines: []const []const u8 = if (i == 0)
            &.{ try c.line("f1", "terminal/wait_for_exit", try c.fmt("\"terminalId\":\"{s}\"", .{id})), try c.line(try c.fmt("r{d}", .{c.turn + 1}), "terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id})) }
        else
            &.{try c.line(try c.fmt("r{d}", .{c.turn + 1}), "terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id}))};
        _ = try c.turnWith(lines);
        output = try c.answer(try c.fmt("r{d}", .{c.turn}));
        if (std.mem.indexOf(u8, output, "started") != null) break;
        testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    try contains(output, "\"result\":{\"output\":\"started\",\"truncated\":false}");
    try testing.expectEqual(@as(usize, 0), (try f.linesWith("wire.log", "\"id\":\"f1\",")).len);
    const killed, _ = try c.request("terminal/kill", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(killed, "\"result\":{}");
    try contains(try c.answer("f1"), "\"result\":{\"exitCode\":null,\"signal\":\"SIGTERM\"}");
    const after, _ = try c.request("terminal/output", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(after, "\"output\":\"started\",\"truncated\":false,\"exitStatus\":{\"exitCode\":null,\"signal\":\"SIGTERM\"}");
    const released, _ = try c.request("terminal/release", try c.fmt("\"terminalId\":\"{s}\"", .{id}));
    try contains(released, "\"result\":{}");
}

test "terminal output streams onto the tool call that shows it" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, &.{});
    defer c.deinit();
    // The first terminal of a session is term_1.
    try f.write("then_f1.jsonl", try c.fmt("{s}\n", .{try c.line("r1", "terminal/wait_for_exit", "\"terminalId\":\"term_1\"")}));
    const events = try c.turnWith(&.{
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c9\",\"title\":\"Run\",\"kind\":\"execute\",\"status\":\"in_progress\",\"content\":[{\"type\":\"terminal\",\"terminalId\":\"term_1\"}]}}}",
        try c.line("f1", "terminal/create", "\"command\":\"printf\",\"args\":[\"hello\"]"),
    });
    try contains(try c.answer("f1"), "\"result\":{\"terminalId\":\"term_1\"}");
    var streamed: std.ArrayList(u8) = .empty;
    for (events) |ev| if (ev.kind() == .tool_output_delta and std.mem.eql(u8, ev.payload.tool_output_delta.item_id, "c9"))
        try streamed.appendSlice(f.arena.allocator(), ev.payload.tool_output_delta.delta);
    errdefer for (events) |ev| std.debug.print("{t}\n", .{ev.kind()});
    try testing.expectEqualStrings("hello", streamed.items);
}

test "closing the session kills its running terminals" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, &.{});
    defer c.deinit();
    _ = try c.request("terminal/create", "\"command\":\"sh\",\"args\":[\"-c\",\"printf $$ > pid; exec sleep 60\"]");
    var pid_text: []const u8 = "";
    for (0..200) |_| {
        pid_text = f.log("work/pid") catch "";
        if (pid_text.len > 0) break;
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const pid = try std.fmt.parseInt(std.posix.pid_t, pid_text, 10);
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
    c.session.close();
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "a terminal beyond the running cap is refused with a notice" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, true, &.{});
    defer c.deinit();
    for (0..16) |_| {
        const created, _ = try c.request("terminal/create", "\"command\":\"sleep\",\"args\":[\"60\"]");
        try contains(created, "\"terminalId\"");
    }
    const refused, const events = try c.request("terminal/create", "\"command\":\"sleep\",\"args\":[\"60\"]");
    try contains(refused, "\"code\":-32602");
    try contains(refused, "too many terminals");
    try testing.expect(deniedNotice(events));
}

test "with both options off, fs and terminal requests are native requests" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var c: Client = try .start(&f, false, false, &.{});
    defer c.deinit();
    for ([_][]const u8{ "fs/read_text_file", "terminal/create" }, 1..) |method, n| {
        const id = try c.fmt("r{d}", .{n});
        try f.write("client.jsonl", try c.fmt("{s}\n", .{try c.line(id, method, "\"path\":\"/x\",\"command\":\"true\"")}));
        _ = try c.session.send(.{ .text = "client" }, null);
        c.turn += 1;
        var request: ?types.NativeRequest = null;
        while (request == null) {
            const owned = try c.session.nextEvent(test_agent.timeout);
            defer owned.destroy();
            if (owned.event.payload == .native_request) request = try agent.providerkit.clone(types.NativeRequest, f.arena.allocator(), owned.event.payload.native_request);
        }
        try testing.expectEqualStrings(method, request.?.method);
        try c.session.respond(request.?.id, .{ .native = .{ .@"error" = .{ .code = -32601, .message = "no" } } }, null);
        try contains(try c.answer(id), "\"error\":{\"code\":-32601");
        _ = try f.turnEvents(c.session);
    }
}
