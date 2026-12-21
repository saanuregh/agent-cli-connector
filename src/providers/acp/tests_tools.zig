//! Host tools against the fake agent, on protocol version 1 and 2: the
//! "host" MCP server entry that runs the tool relay or, with
//! `tool_transport` http, reaches the listener over HTTP; calls reaching
//! the tool handler through either, the capability and notices, the
//! `host_tool` of permission requests, and the relay's lifetime.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const testing = std.testing;
const root = @import("root.zig");
const test_agent = @import("test_agent.zig");
const Fixture = test_agent.Fixture;
const Generation = test_agent.Generation;
const expectContains = test_agent.expectContains;

const skipOnWindows = test_agent.skipOnWindows;

/// The relay's command line: its absolute path, then `args`.
fn relay(f: *Fixture, args: []const []const u8) ![]const []const u8 {
    const a = f.arena.allocator();
    return std.mem.concat(a, []const u8, &.{ &.{try test_agent.relayPath(f.env.io, a)}, args });
}

const echo_tools: []const types.ToolDef = &.{.{
    .name = "echo",
    .description = "Echoes its arguments",
    .input_schema = .of("{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}"),
}};

/// Answers each call with "echo <arguments>" and keeps the last call.
const Recorder = struct {
    mutex: std.Io.Mutex = .init,
    calls: usize = 0,
    call_id: [64]u8 = undefined,
    call_id_len: usize = 0,
    session_id: [64]u8 = undefined,
    session_id_len: usize = 0,

    fn handler(r: *Recorder) types.ToolHandler {
        return .{ .context = r, .call = call };
    }

    fn call(context: ?*anyopaque, arena: std.mem.Allocator, req: types.ToolCallRequest) types.ToolResult {
        const r: *Recorder = @ptrCast(@alignCast(context.?));
        r.mutex.lockUncancelable(std.testing.io);
        defer r.mutex.unlock(std.testing.io);
        r.calls += 1;
        r.call_id_len = @min(req.id.len, r.call_id.len);
        @memcpy(r.call_id[0..r.call_id_len], req.id[0..r.call_id_len]);
        r.session_id_len = @min(req.session_id.len, r.session_id.len);
        @memcpy(r.session_id[0..r.session_id_len], req.session_id[0..r.session_id_len]);
        const args = if (req.arguments) |raw| raw.bytes else "";
        const text = std.fmt.allocPrint(arena, "echo {s}", .{args}) catch return .out_of_memory;
        return types.ToolResult.text(arena, text) catch .out_of_memory;
    }
};

/// A provider for the fake agent of `gen` that runs `tool_relay`.
fn providerFor(f: *Fixture, gen: Generation, tool_relay: []const []const u8) !agent.Provider {
    var opts = f.options(gen);
    opts.tool_relay = tool_relay;
    return root.create(f.env, opts);
}

/// The `config_ignored` notice queued at start, or null.
fn ignoredNotice(f: *Fixture, session: *agent.Session) !?@FieldType(types.Event.Payload, "notice") {
    for (try f.queuedEvents(session)) |ev| if (ev.kind() == .notice) {
        if (std.mem.eql(u8, ev.payload.notice.code, "config_ignored")) return ev.payload.notice;
    };
    return null;
}

/// The logged `mcpServers` params, one per session request.
fn servers(f: *Fixture) ![]const []const u8 {
    return f.linesWith("servers.log", "[");
}

/// The `AGENT_CLI_TOOLS_TOKEN` value in `line`.
fn tokenIn(line: []const u8) ![]const u8 {
    return between(line, "{\"name\":\"AGENT_CLI_TOOLS_TOKEN\",\"value\":\"", "\"");
}

fn processRuns(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |e| return e != error.ProcessNotFound;
    return true;
}

/// Waits up to five seconds for process `pid` to end; whether it did.
fn processEnds(pid: std.posix.pid_t) bool {
    for (0..200) |_| {
        if (!processRuns(pid)) return true;
        std.testing.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return false;
}

fn relayPid(f: *Fixture) !std.posix.pid_t {
    for (0..200) |_| {
        const text = f.log("relay.pid") catch "";
        const trimmed = std.mem.trim(u8, text, " \n");
        if (trimmed.len > 0) return std.fmt.parseInt(std.posix.pid_t, trimmed, 10);
        std.testing.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return error.TestExpectedRelayPid;
}

test "host tools reach the tool handler through the relay" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        var recorder: Recorder = .{};
        const provider = try providerFor(&f, gen, try relay(&f, &.{}));
        defer provider.deinit();
        const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
        defer session.deinit();
        try testing.expect((try session.state(a)).capabilities.host_tools);
        try testing.expectEqual(null, try ignoredNotice(&f, session));

        _ = try session.send(.{ .text = "hosttool" }, null);
        _ = try f.turnEvents(session);
        const answers = try f.linesWith("mcp.log", "\"jsonrpc\"");
        try testing.expectEqual(@as(usize, 3), answers.len);
        try expectContains(answers[0], "\"serverInfo\":{\"name\":\"host\",\"version\":\"" ++ agent.rpc.library_version ++ "\"}");
        try expectContains(answers[1], "\"tools\":[{\"name\":\"echo\",\"description\":\"Echoes its arguments\"");
        try expectContains(answers[2], "\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"echo {\\\"text\\\":\\\"hi\\\"}\"}]}");
        try testing.expectEqual(@as(usize, 1), recorder.calls);
        try testing.expectEqualStrings("relay-1-3", recorder.call_id[0..recorder.call_id_len]);
        try testing.expectEqualStrings("s1", recorder.session_id[0..recorder.session_id_len]);
    }
}

/// Sends `askhost` and returns its permission request's `host_tool`,
/// after allowing it and ending the turn.
fn askHostTool(f: *Fixture, session: *agent.Session) ![]const u8 {
    _ = try session.send(.{ .text = "askhost" }, null);
    const a = f.arena.allocator();
    while (true) {
        const owned = try session.nextEvent(test_agent.timeout);
        defer owned.destroy();
        if (owned.event.kind() != .permission_request) continue;
        const req = owned.event.payload.permission_request;
        const host_tool = try a.dupe(u8, req.host_tool);
        try session.respond(req.id, .{ .permission = .{ .decision = .allow } }, null);
        _ = try f.turnEvents(session);
        return host_tool;
    }
}

test "a permission for a served host tool names it, and none without served tools" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var recorder: Recorder = .{};
        const served = try providerFor(&f, gen, try relay(&f, &.{}));
        defer served.deinit();
        const session = try served.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
        defer session.deinit();
        try testing.expectEqualStrings("echo", try askHostTool(&f, session));

        // Without a relay the tools are not served, so nothing is marked.
        const ignored = try providerFor(&f, gen, &.{});
        defer ignored.deinit();
        const plain = try ignored.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
        defer plain.deinit();
        try testing.expectEqualStrings("", try askHostTool(&f, plain));
    }
}

test "the host entry runs the relay with the listener's address and token, beside the host's servers" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        var configured: std.json.ArrayHashMap(types.McpServer) = .{};
        try configured.map.put(a, "files", .{ .command = "/bin/true" });
        var recorder: Recorder = .{};
        const command = try relay(&f, &.{"--flag"});
        const provider = try providerFor(&f, gen, command);
        defer provider.deinit();
        const session = try provider.start(.{ .config = .{ .tools = echo_tools, .mcp_servers = configured }, .tool_handler = recorder.handler() }, null);
        defer session.deinit();
        const line = (try servers(&f))[0];
        try expectContains(line, "\"name\":\"files\",\"command\":\"/bin/true\"");
        const tag = if (gen == .v2) "{\"type\":\"stdio\"," else "{";
        try expectContains(line, try std.fmt.allocPrint(a, "{s}\"name\":\"host\",\"command\":\"{s}\",\"args\":[\"--flag\"],\"env\":[{{\"name\":\"AGENT_CLI_TOOLS\",\"value\":\"127.0.0.1:", .{ tag, command[0] }));
        const token = try tokenIn(line);
        try testing.expectEqual(@as(usize, 64), token.len);
        for (token) |c| try testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    }

    // Version 2 looks a relative relay command up on PATH.
    var f: Fixture = try .init();
    defer f.deinit();
    var recorder: Recorder = .{};
    const provider = try providerFor(&f, .v2, &.{"sh"});
    defer provider.deinit();
    const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
    defer session.deinit();
    const line = (try servers(&f))[0];
    try expectContains(line, "\"name\":\"host\",\"command\":\"/");
    try expectContains(line, "/sh\",\"args\":[]");
}

test "without a relay, tools are ignored, or refused under strict, and the capability is off" {
    try skipOnWindows();
    try testing.expectEqual(@as(usize, 0), agent.tool_relay.defaultCommand().len);
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        var recorder: Recorder = .{};
        const provider = try providerFor(&f, gen, &.{});
        defer provider.deinit();
        try testing.expect(provider.capabilities().host_tools);
        {
            const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
            defer session.deinit();
            try testing.expect(!(try session.state(a)).capabilities.host_tools);
            try testing.expectEqualStrings("acp ignores tools", (try ignoredNotice(&f, session)).?.message);
            try testing.expect(std.mem.indexOf(u8, (try servers(&f))[0], "\"host\"") == null);
        }
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .tools = echo_tools, .strict = true }, .tool_handler = recorder.handler() }, &diag));
        try expectContains(diag.info.?.message, "tool_relay");
        try expectContains(diag.info.?.message, "EnableToolRelay");

        // With a relay, the capability holds without tools, and no entry is sent.
        const served = try providerFor(&f, gen, try relay(&f, &.{}));
        defer served.deinit();
        const session = try served.start(.{}, null);
        defer session.deinit();
        try testing.expect((try session.state(a)).capabilities.host_tools);
        try testing.expectEqual(@as(usize, 2), (try servers(&f)).len);
        try testing.expect(std.mem.indexOf(u8, (try servers(&f))[1], "\"host\"") == null);
    }
}

test "the process default relay serves sessions without tool_relay" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    const command = try relay(&f, &.{});
    const previous = agent.tool_relay.defaultCommand();
    agent.tool_relay.setDefaultCommand(command);
    defer agent.tool_relay.setDefaultCommand(previous);
    var recorder: Recorder = .{};
    const provider = try providerFor(&f, .v1, &.{});
    defer provider.deinit();
    const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
    defer session.deinit();
    try testing.expect((try session.state(f.arena.allocator())).capabilities.host_tools);
    try expectContains((try servers(&f))[0], try std.fmt.allocPrint(f.arena.allocator(), "\"name\":\"host\",\"command\":\"{s}\"", .{command[0]}));
}

test "needs_approval is reported ignored, or refused under strict" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var recorder: Recorder = .{};
        const tools: []const types.ToolDef = &.{ echo_tools[0], .{ .name = "drop", .needs_approval = true } };
        const provider = try providerFor(&f, gen, try relay(&f, &.{}));
        defer provider.deinit();
        {
            const session = try provider.start(.{ .config = .{ .tools = tools }, .tool_handler = recorder.handler() }, null);
            defer session.deinit();
            try testing.expectEqualStrings("acp ignores tools[].needs_approval", (try ignoredNotice(&f, session)).?.message);
        }
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .tools = tools, .strict = true }, .tool_handler = recorder.handler() }, &diag));
        try expectContains(diag.info.?.message, "tools[].needs_approval");
    }
}

test "a host MCP server named host clashes with the tools" {
    try skipOnWindows();
    var f: Fixture = try .init();
    defer f.deinit();
    var configured: std.json.ArrayHashMap(types.McpServer) = .{};
    try configured.map.put(f.arena.allocator(), "host", .{ .command = "/bin/true" });
    const provider = try providerFor(&f, .v1, try relay(&f, &.{}));
    defer provider.deinit();
    var diag: agent.Diagnostics = .{};
    try testing.expectError(error.InvalidParams, provider.start(.{ .config = .{ .tools = echo_tools, .mcp_servers = configured } }, &diag));
    try expectContains(diag.info.?.message, "mcp_servers[host]");
    // No session was opened.
    try testing.expectEqual(@as(usize, 0), (try servers(&f)).len);
    // Without tools the name is free.
    const session = try provider.start(.{ .config = .{ .mcp_servers = configured } }, null);
    session.deinit();
    // So it is without a relay: the tools are ignored, not served.
    const no_relay = try providerFor(&f, .v1, &.{});
    defer no_relay.deinit();
    const ignored = try no_relay.start(.{ .config = .{ .tools = echo_tools, .mcp_servers = configured } }, null);
    ignored.deinit();
    // And with http for an agent that takes no HTTP MCP servers.
    try f.touch("no_http");
    var http_opts = f.options(.v1);
    http_opts.tool_transport = .http;
    const no_http = try root.create(f.env, http_opts);
    defer no_http.deinit();
    const unserved = try no_http.start(.{ .config = .{ .tools = echo_tools, .mcp_servers = configured } }, null);
    unserved.deinit();
}

test "closing the session or a failed start ends the relay" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var recorder: Recorder = .{};
        const provider = try providerFor(&f, gen, try relay(&f, &.{}));
        defer provider.deinit();
        const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
        const pid = try relayPid(&f);
        try testing.expect(processRuns(pid));
        session.deinit();
        try testing.expect(processEnds(pid));

        // A start that fails after session/new frees its listener (the
        // testing allocator checks) and ends its relay.
        try f.write("relay.pid", "");
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .tools = echo_tools, .permission_mode = "bypass" }, .tool_handler = recorder.handler() }, null));
        try testing.expect(processEnds(try relayPid(&f)));
    }
}

test "a resumed session gets a new listener token" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var recorder: Recorder = .{};
        const provider = try providerFor(&f, gen, try relay(&f, &.{}));
        defer provider.deinit();
        const first = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
        first.deinit();
        const resumed = try provider.start(.{ .config = .{ .tools = echo_tools, .resume_id = "old1" }, .tool_handler = recorder.handler() }, null);
        defer resumed.deinit();
        const lines = try servers(&f);
        try testing.expectEqual(@as(usize, 2), lines.len);
        try testing.expect(!std.mem.eql(u8, try tokenIn(lines[0]), try tokenIn(lines[1])));

        // The resumed session's relay serves its tools.
        _ = try resumed.send(.{ .text = "hosttool" }, null);
        _ = try f.turnEvents(resumed);
        try expectContains((try f.linesWith("mcp.log", "\"id\":3"))[0], "echo {");
    }
}

/// A tool that runs until it is cancelled.
const Blocker = struct {
    started: std.Io.Event = .unset,
    cancelled: std.Io.Event = .unset,
    cancelled_id: [64]u8 = undefined,
    cancelled_id_len: usize = 0,

    fn handler(b: *Blocker) types.ToolHandler {
        return .{ .context = b, .call = call, .cancel = cancel };
    }

    fn call(context: ?*anyopaque, arena: std.mem.Allocator, _: types.ToolCallRequest) types.ToolResult {
        const b: *Blocker = @ptrCast(@alignCast(context.?));
        b.started.set(std.testing.io);
        b.cancelled.waitTimeout(std.testing.io, test_agent.timeout) catch {};
        return types.ToolResult.err(arena, "cancelled") catch .out_of_memory;
    }

    fn cancel(context: ?*anyopaque, call_id: []const u8) void {
        const b: *Blocker = @ptrCast(@alignCast(context.?));
        b.cancelled_id_len = @min(call_id.len, b.cancelled_id.len);
        @memcpy(b.cancelled_id[0..b.cancelled_id_len], call_id[0..b.cancelled_id_len]);
        b.cancelled.set(std.testing.io);
    }
};

test "closing the session cancels a running host tool call, waits for it, and refuses later ones" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        var blocker: Blocker = .{};
        const provider = try providerFor(&f, gen, try relay(&f, &.{}));
        defer provider.deinit();
        const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = blocker.handler() }, null);
        _ = try session.send(.{ .text = "hosttool" }, null);
        try blocker.started.waitTimeout(std.testing.io, test_agent.timeout);
        defer session.deinit();
        session.close();
        try testing.expect(blocker.cancelled.isSet());
        try testing.expectEqualStrings("relay-1-3", blocker.cancelled_id[0..blocker.cancelled_id_len]);
        // A call that arrives after close cancelled the running ones would
        // run uncancelled, so it is refused.
        const late = session.callTool(f.arena.allocator(), .{ .id = "late", .name = "echo" });
        try testing.expect(late.is_error);
        try testing.expectEqualStrings("the session is closing", late.content[0].text);
    }
}

/// The text in `line` between `before` and the next `after`.
fn between(line: []const u8, before: []const u8, after: []const u8) ![]const u8 {
    const at = (std.mem.indexOf(u8, line, before) orelse return error.TestExpectedField) + before.len;
    const end = std.mem.indexOfPos(u8, line, at, after) orelse return error.TestExpectedField;
    return line[at..end];
}

/// POSTs `body` to the session's HTTP endpoint on `port` with `token` and
/// returns the raw response, allocated in `a`.
fn postTools(io: std.Io, a: std.mem.Allocator, port: u16, token: []const u8, body: []const u8) ![]const u8 {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out = stream.writer(io, &.{});
    try out.interface.print("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ token, body.len, body });
    var buf: [4096]u8 = undefined;
    var in = stream.reader(io, &buf);
    return in.interface.allocRemaining(a, .limited(1 << 16));
}

test "tool_transport http gives an HTTP entry with the token, and calls through it reach the handler" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        const a = f.arena.allocator();
        var recorder: Recorder = .{};
        var opts = f.options(gen);
        opts.tool_transport = .http;
        const provider = try root.create(f.env, opts);
        defer provider.deinit();
        const port, const token = blk: {
            const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
            defer session.deinit();
            try testing.expect((try session.state(a)).capabilities.host_tools);
            try testing.expectEqual(null, try ignoredNotice(&f, session));

            const line = (try servers(&f))[0];
            try expectContains(line, "{\"type\":\"http\",\"name\":\"host\",\"url\":\"http://127.0.0.1:");
            try testing.expect(std.mem.indexOf(u8, line, "AGENT_CLI_TOOLS") == null);
            const port = try std.fmt.parseInt(u16, try between(line, "\"url\":\"http://127.0.0.1:", "/mcp\""), 10);
            const token = try between(line, "\"headers\":[{\"name\":\"Authorization\",\"value\":\"Bearer ", "\"}]");
            try testing.expectEqual(@as(usize, 64), token.len);

            const response = try postTools(f.env.io, a, port, token, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}}");
            try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 "));
            try expectContains(response, "\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"echo {\\\"text\\\":\\\"hi\\\"}\"}]}");
            try testing.expectEqual(@as(usize, 1), recorder.calls);
            try testing.expectEqualStrings("relay-1-7", recorder.call_id[0..recorder.call_id_len]);
            break :blk .{ port, token };
        };
        // The listener closes with the session.
        try testing.expectError(error.ConnectionRefused, postTools(f.env.io, a, port, token, "{}"));
    }
}

test "tool_transport http ignores tools for an agent without HTTP MCP servers, or refuses them under strict" {
    try skipOnWindows();
    for (test_agent.generations) |gen| {
        errdefer std.debug.print("generation {t}\n", .{gen});
        var f: Fixture = try .init();
        defer f.deinit();
        try f.touch("no_http");
        const a = f.arena.allocator();
        var recorder: Recorder = .{};
        var opts = f.options(gen);
        opts.tool_transport = .http;
        const provider = try root.create(f.env, opts);
        defer provider.deinit();
        {
            const session = try provider.start(.{ .config = .{ .tools = echo_tools }, .tool_handler = recorder.handler() }, null);
            defer session.deinit();
            try testing.expect(!(try session.state(a)).capabilities.host_tools);
            try expectContains((try ignoredNotice(&f, session)).?.message, "tool_transport http");
            try testing.expect(std.mem.indexOf(u8, (try servers(&f))[0], "\"host\"") == null);
        }
        var diag: agent.Diagnostics = .{};
        try testing.expectError(error.Unsupported, provider.start(.{ .config = .{ .tools = echo_tools, .strict = true }, .tool_handler = recorder.handler() }, &diag));
        try expectContains(diag.info.?.message, "tool_transport http");
    }
}
