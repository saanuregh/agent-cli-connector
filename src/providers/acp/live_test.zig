//! Hand checks against a real ACP agent, skipped unless ACP_LIVE=1. They
//! run small turns and print one "PASS", "FAIL", "OBSERVED", or "SKIP"
//! line per check. ACP_COMMAND is the agent's command line as a JSON
//! array, and ACP_PROTOCOL is the highest protocol version to request (the
//! library default when unset); run with
//! `ACP_LIVE=1 ACP_COMMAND='["npx","-y","@agentclientprotocol/claude-agent-acp@0.117.1"]' ACP_PROTOCOL=2 zig build test-acp -Dproviders=acp --summary all`.
//! ACP_MODEL sets the session's model option. The host tools check runs
//! the test relay helper, or HTTP with ACP_TOOL_TRANSPORT=http.
const std = @import("std");
const agent = @import("agent");
const acp = @import("root.zig");
const types = agent.types;

const turn_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } };
const check_dir = "/tmp/acp-live-checks";

const Report = struct {
    failed: u32 = 0,

    fn expect(r: *Report, ok: bool, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (!ok) r.failed += 1;
        std.debug.print("{s} {s}: " ++ fmt ++ "\n", .{ if (ok) "PASS" else "FAIL", name } ++ args);
    }
    fn observed(_: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("OBSERVED {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
    fn skip(_: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("SKIP {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
};

const Ctx = struct {
    a: std.mem.Allocator,
    provider: agent.Provider,
    session: *agent.Session = undefined,
    r: Report = .{},
    diag: agent.Diagnostics = .{},

    fn step(c: *Ctx, name: []const u8, f: *const fn (*Ctx, []const u8) anyerror!void) void {
        c.diag = .{};
        f(c, name) catch |e| c.r.expect(false, name, "{t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });
    }

    /// Runs `text` as a turn, allowing every permission request, and
    /// returns its result. With `interrupt_at_first_delta`, interrupts the
    /// turn when its first text or reasoning delta arrives.
    fn drive(c: *Ctx, text: []const u8, interrupt_at_first_delta: bool) !types.TurnResult {
        var turn = try c.session.send(.{ .text = text }, &c.diag);
        var interrupted = false;
        while (turn.nextEvent(turn_timeout)) |owned| {
            defer owned.destroy();
            switch (owned.event.payload) {
                .permission_request => |req| try c.session.respond(req.id, .{ .permission = .{ .decision = .allow } }, &c.diag),
                .text_delta, .reasoning_delta => if (interrupt_at_first_delta and !interrupted) {
                    interrupted = true;
                    try turn.interrupt(&c.diag);
                },
                else => {},
            }
        } else |_| {}
        return turn.wait(c.a, turn_timeout, &c.diag);
    }
};

fn checkTurn(c: *Ctx, name: []const u8) !void {
    const result = try c.drive("Reply with just the word OK.", false);
    c.r.expect(result.status == .completed and std.mem.indexOf(u8, result.text, "OK") != null, name, "status {t}, stop {s}, text \"{s}\"", .{ result.status, result.stop_reason, result.text });
}

fn checkInterrupt(c: *Ctx, name: []const u8) !void {
    const result = try c.drive("Count slowly from 1 to 200, one number per line.", true);
    c.r.expect(result.status == .interrupted, name, "status {t}, stop {s}", .{ result.status, result.stop_reason });
}

fn checkHistory(c: *Ctx, name: []const u8) !void {
    if (!c.provider.capabilities().read_history) return c.r.skip(name, "the provider cannot read history", .{});
    const info = try c.session.info(c.a);
    const items = try c.provider.readHistory(c.a, info.id, .{ .cwd = check_dir }, &c.diag);
    var assistant: usize = 0;
    for (items) |item| if (item.kind == .assistant_message) {
        assistant += 1;
    };
    c.r.expect(assistant > 0, name, "{d} items, {d} assistant messages", .{ items.len, assistant });
}

/// The live host tool: answers a fixed value the model cannot guess, and
/// counts its calls.
const LookupTool = struct {
    calls: std.atomic.Value(u32) = .init(0),

    const value = "zebra-4711";

    fn handler(t: *LookupTool) types.ToolHandler {
        return .{ .context = t, .call = call };
    }

    fn call(context: ?*anyopaque, arena: std.mem.Allocator, _: types.ToolCallRequest) types.ToolResult {
        const t: *LookupTool = @ptrCast(@alignCast(context.?));
        _ = t.calls.fetchAdd(1, .monotonic);
        return types.ToolResult.text(arena, value) catch .out_of_memory;
    }
};

const lookup_tools: []const types.ToolDef = &.{.{
    .name = "lookup_value",
    .description = "Returns the secret value stored under a key.",
    .input_schema = .of("{\"type\":\"object\",\"properties\":{\"key\":{\"type\":\"string\"}},\"required\":[\"key\"]}"),
}};

/// A session with one host tool: the agent calls it through the relay (or
/// HTTP), the handler answers, and the answer reaches the reply. Every
/// permission request is allowed, and its `host_tool` printed.
fn checkHostTools(c: *Ctx, name: []const u8, provider: agent.Provider) !void {
    var tool: LookupTool = .{};
    const session = try provider.start(.{
        .config = .{ .cwd = check_dir, .model = std.testing.environ.getPosix("ACP_MODEL") orelse "", .tools = lookup_tools },
        .tool_handler = tool.handler(),
    }, &c.diag);
    defer session.deinit();
    const caps = (try session.state(c.a)).capabilities;
    if (!caps.host_tools) return c.r.expect(false, name, "capabilities.host_tools is false", .{});
    var turn = try session.send(.{ .text = "Call the lookup_value tool of the host MCP server with key \"alpha\", then reply with exactly the value it returned." }, &c.diag);
    while (turn.nextEvent(turn_timeout)) |owned| {
        defer owned.destroy();
        switch (owned.event.payload) {
            .permission_request => |req| {
                c.r.observed(name, "permission title \"{s}\" tool_name \"{s}\" host_tool \"{s}\"", .{ req.title, req.tool_name, req.host_tool });
                try session.respond(req.id, .{ .permission = .{ .decision = .allow } }, &c.diag);
            },
            else => {},
        }
    } else |_| {}
    const result = try turn.wait(c.a, turn_timeout, &c.diag);
    const calls = tool.calls.load(.monotonic);
    c.r.expect(calls > 0 and std.mem.indexOf(u8, result.text, LookupTool.value) != null, name, "{d} calls, status {t}, text \"{s}\"", .{ calls, result.status, result.text });
}

fn checkListSessions(c: *Ctx, name: []const u8) !void {
    const sessions = c.provider.listSessions(c.a, .{ .cwd = check_dir }, &c.diag) catch |e| {
        if (e == error.Unsupported) return c.r.skip(name, "the agent does not list sessions", .{});
        return e;
    };
    c.r.observed(name, "{d} sessions in {s}", .{ sessions.len, check_dir });
}

test "live acp checks" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.testing.environ.getPosix("ACP_LIVE") == null) return error.SkipZigTest;
    const command_json = std.testing.environ.getPosix("ACP_COMMAND") orelse {
        std.debug.print("ACP_LIVE needs ACP_COMMAND, the agent's command line as a JSON array\n", .{});
        return error.MissingAcpCommand;
    };
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    std.Io.Dir.cwd().createDirPath(env.io, check_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(env.io, check_dir) catch {};

    const command = try std.json.parseFromSliceLeaky([]const []const u8, a, command_json, .{});
    const protocol = try std.fmt.parseInt(u16, std.testing.environ.getPosix("ACP_PROTOCOL") orelse "0", 10);
    const provider = try acp.create(env, .{ .command = command, .max_protocol_version = protocol });
    defer provider.deinit();
    var c: Ctx = .{ .a = a, .provider = provider };

    const status = try provider.check(a, &c.diag);
    std.debug.print("agent version={s} installed={} error={s}\n", .{ status.version, status.installed, if (status.@"error") |e| e.message else "" });
    if (status.@"error") |e| {
        std.debug.print("acp live checks: check failed: {s}\n", .{e.message});
        return error.AgentCheckFailed;
    }
    c.step("listSessions", checkListSessions);

    c.session = try provider.start(.{ .config = .{
        .cwd = check_dir,
        .model = std.testing.environ.getPosix("ACP_MODEL") orelse "",
    } }, &c.diag);
    defer c.session.deinit();
    const info = try c.session.info(a);
    const raw = if (info.raw) |r| r.bytes else "";
    std.debug.print("session {s} model={s} setup={s}\n", .{ info.id, info.model, raw[0..@min(raw.len, 400)] });

    c.step("a turn completes with text", checkTurn);
    c.step("interrupt ends the turn interrupted", checkInterrupt);
    c.step("readHistory replays the session", checkHistory);

    const http = std.mem.eql(u8, std.testing.environ.getPosix("ACP_TOOL_TRANSPORT") orelse "", "http");
    const tools_provider = try acp.create(env, .{
        .command = command,
        .max_protocol_version = protocol,
        .tool_relay = &.{try @import("test_agent.zig").relayPath(env.io, a)},
        .tool_transport = if (http) .http else .stdio,
    });
    defer tools_provider.deinit();
    c.diag = .{};
    checkHostTools(&c, if (http) "a host tool call over http reaches the handler" else "a host tool call through the relay reaches the handler", tools_provider) catch |e|
        c.r.expect(false, "host tools", "{t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });
    std.debug.print("acp live checks: {d} failed\n", .{c.r.failed});
    try std.testing.expectEqual(@as(u32, 0), c.r.failed);
}
