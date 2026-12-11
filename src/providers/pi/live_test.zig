//! Hand checks against the installed pi CLI, skipped unless PI_LIVE=1.
//! They run small turns on Pi's default model, store sessions in a
//! temporary folder, and print one "PASS", "FAIL", "OBSERVED", or "SKIP"
//! line per check; run with
//! `PI_LIVE=1 zig build test-pi -Dproviders=pi --summary all`. PI_PATH
//! picks the pi binary.
const std = @import("std");
const agent = @import("agent");
const pi = @import("root.zig");
const types = agent.types;

const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } };
const short: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } };
const check_dir = "/tmp/pi-live-checks";
const session_dir = check_dir ++ "/sessions";

const Report = struct {
    failed: u32 = 0,

    fn pass(_: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("PASS {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
    fn fail(r: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        r.failed += 1;
        std.debug.print("FAIL {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
    fn expect(r: *Report, ok: bool, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (ok) r.pass(name, fmt, args) else r.fail(name, fmt, args);
    }
    fn observed(_: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("OBSERVED {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
    fn skip(_: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("SKIP {s}: " ++ fmt ++ "\n", .{name} ++ args);
    }
};

/// What to send into a running turn once its first text delta arrives.
const Midrun = union(enum) { none, steer: types.Input };

const Ctx = struct {
    env: agent.Env,
    a: std.mem.Allocator,
    provider: agent.Provider,
    session: *agent.Session = undefined,
    r: Report = .{},
    diag: agent.Diagnostics = .{},
    /// The answer to the last mid-run send: its turn, or the error.
    midrun: ?(agent.Error!agent.Turn) = null,
    compaction_items: u32 = 0,
    /// `input_turn_id` of the last live user message item.
    user_input_turn_id: []const u8 = "",
    nested_tasks: u32 = 0,
    tasks: u32 = 0,

    fn step(c: *Ctx, name: []const u8, f: *const fn (*Ctx, []const u8) anyerror!void) void {
        c.diag = .{};
        f(c, name) catch |e| c.r.fail(name, "{t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });
    }

    fn note(c: *Ctx, event: types.Event) void {
        switch (event.payload) {
            .item_completed => |completed| switch (completed.item.kind) {
                .compaction => c.compaction_items += 1,
                .user_message => c.user_input_turn_id = c.a.dupe(u8, completed.item.input_turn_id) catch "",
                else => {},
            },
            .task_updated => |updated| if (updated.task.status == .running) {
                c.tasks += 1;
                if (updated.task.parent_task_id.len > 0) c.nested_tasks += 1;
            },
            else => {},
        }
    }

    /// Sends `in` and drains events until the session is idle, allowing
    /// permission requests and doing `midrun` on the first text delta.
    fn drive(c: *Ctx, in: types.Input, midrun: Midrun) !types.TurnResult {
        var turn = try c.session.send(in, &c.diag);
        var done_midrun = false;
        c.midrun = null;
        while (c.session.nextEvent(timeout)) |owned| {
            defer owned.destroy();
            c.note(owned.event);
            switch (owned.event.payload) {
                .permission_request => |request| try c.session.respond(request.id, .{ .permission = .{ .decision = .allow } }, &c.diag),
                .text_delta => if (!done_midrun) {
                    done_midrun = true;
                    switch (midrun) {
                        .none => {},
                        .steer => |steer| c.midrun = c.session.send(steer, &c.diag),
                    }
                },
                else => {},
            }
            if (c.session.rt.idle()) break;
        } else |_| {}
        return turn.wait(c.a, timeout, &c.diag);
    }
};

fn checkTurnId(c: *Ctx, name: []const u8) !void {
    const host_turn = try std.fmt.allocPrint(c.a, "host:turn/{d}", .{std.Io.Clock.real.now(c.env.io).toMilliseconds()});
    c.user_input_turn_id = "";
    const result = try c.drive(.{ .text = "Reply with just OK.", .turn_id = host_turn }, .none);
    c.r.expect(std.mem.eql(u8, result.turn_id, host_turn) and std.mem.eql(u8, c.user_input_turn_id, host_turn), name, "sent {s}; result turn {s}; live user item input_turn_id {s}", .{ host_turn, result.turn_id, c.user_input_turn_id });
    // Pi's session file has no field for the ID, so history cannot carry it.
    const id = try c.session.id(c.a);
    const items = try c.provider.readHistory(c.a, id, .{ .cwd = check_dir }, &c.diag);
    var found = false;
    for (items) |item| if (item.kind == .user_message and std.mem.eql(u8, item.input_turn_id, host_turn)) {
        found = true;
    };
    c.r.observed("D59 Input.turn_id in history", "history input_turn_id found={}", .{found});
}

fn checkSteer(c: *Ctx, name: []const u8) !void {
    const result = try c.drive(.{ .text = "Count from 1 to 30 in words, comma separated." }, .{ .steer = .{ .text = "Stop counting now and reply with only the word steered.", .delivery = .steer } });
    const midrun = c.midrun orelse return c.r.observed(name, "no text delta arrived, steer not sent (turn {t})", .{result.status});
    var steered = midrun catch |e| return c.r.fail(name, "steer refused: {t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });
    const steered_result = try steered.wait(c.a, timeout, &c.diag);
    const text = if (steered_result.text.len > 0) steered_result.text else result.text;
    c.r.expect(std.ascii.findIgnoreCase(text, "steered") != null, name, "turn {t}, steered turn {t}; tail: {s}", .{ result.status, steered_result.status, text[text.len -| 40..] });
}

fn checkGetCommands(c: *Ctx, name: []const u8) !void {
    const raw = try c.provider.call(c.a, "get_commands", null, .{}, &c.diag);
    const bytes = if (raw) |r| r.bytes else "";
    c.r.expect(std.mem.indexOf(u8, bytes, "commands") != null, name, "{d} bytes: {s}", .{ bytes.len, bytes[0..@min(bytes.len, 80)] });
}

fn checkTierMidrun(c: *Ctx, name: []const u8) !void {
    const models = try c.provider.listModels(c.a, .{}, &c.diag);
    var tier: []const u8 = "priority";
    for (models) |model| if (model.is_default and model.service_tiers.len > 0) {
        tier = model.service_tiers[0];
    };
    const result = try c.drive(.{ .text = "Count from 1 to 15 in words, comma separated." }, .{ .steer = .{ .text = "Then reply done.", .delivery = .steer, .service_tier = tier } });
    const midrun = c.midrun orelse return c.r.observed(name, "no text delta arrived, tier not sent (turn {t})", .{result.status});
    if (midrun) |turn| {
        const steered = try turn.wait(c.a, timeout, &c.diag);
        c.r.observed(name, "tier {s} sent mid-run; turn {t}, steered turn {t}", .{ tier, result.status, steered.status });
    } else |e| c.r.observed(name, "tier {s} mid-run refused: {t} {s}", .{ tier, e, agent.Diagnostics.of(&c.diag, e).message });
}

fn checkSubagents(c: *Ctx, name: []const u8) !void {
    // SessionInfo.tools lists only host tools on Pi, so the extension's
    // command list tells whether it is loaded.
    const raw = try c.provider.call(c.a, "get_commands", null, .{}, &c.diag);
    const commands = if (raw) |r| r.bytes else "";
    if (std.mem.indexOf(u8, commands, "@tintinweb/pi-subagents") == null) return c.r.skip(name, "@tintinweb/pi-subagents is not installed", .{});
    c.tasks = 0;
    c.nested_tasks = 0;
    const result = try c.drive(.{ .text = "Use the Agent tool to run one agent whose task is: use the Agent tool to run one agent that replies OK. Reply with just done." }, .none);
    // Agents report finished after the turn.
    while (c.session.nextEvent(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) |owned| {
        defer owned.destroy();
        c.note(owned.event);
    } else |_| {}
    c.r.observed(name, "turn {t}; {d} running task updates, {d} with parent_task_id", .{ result.status, c.tasks, c.nested_tasks });
}

fn checkCompaction(c: *Ctx, name: []const u8) !void {
    // Pi compacts only what lies before its last keepRecentTokens (20000
    // by default, estimated at four characters a token), so one large
    // prompt puts the earlier turns past that.
    const filler = try c.a.alloc(u8, 100_000);
    @memset(filler, 'a');
    for (0..filler.len / 10) |i| filler[i * 10] = ' ';
    _ = try c.drive(.{ .text = try std.fmt.allocPrint(c.a, "{s}\nIgnore the text above. Reply with just OK.", .{filler}) }, .none);
    c.compaction_items = 0;
    try c.session.compact("", &c.diag);
    while (c.session.nextEvent(.{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } })) |owned| {
        defer owned.destroy();
        c.note(owned.event);
    } else |_| {}
    c.r.expect(c.compaction_items == 1, name, "{d} compaction items completed", .{c.compaction_items});
}

test "live pi checks" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.testing.environ.getPosix("PI_LIVE") == null) return error.SkipZigTest;
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    std.Io.Dir.cwd().createDirPath(env.io, session_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(env.io, check_dir) catch {};

    const provider = try pi.create(env, .{ .path = std.testing.environ.getPosix("PI_PATH") orelse "", .session_dir = session_dir });
    defer provider.deinit();
    var c: Ctx = .{ .env = env, .a = a, .provider = provider };
    const status = try provider.check(a, null);
    std.debug.print("pi version={s}\n", .{status.version});

    c.step("Provider.call get_commands (--offline)", checkGetCommands);
    c.session = try provider.start(.{ .config = .{ .cwd = check_dir, .effort = "low", .permission_mode = types.permission_mode.bypass } }, &c.diag);
    defer c.session.deinit();
    const info = try c.session.info(a);
    std.debug.print("session {s} model={s}\n", .{ info.id, info.model });

    c.step("D59 Input.turn_id round-trip", checkTurnId);
    c.step("steer during a run is consumed", checkSteer);
    c.step("bridge control mid-run (service tier)", checkTierMidrun);
    c.step("pi-subagents nesting", checkSubagents);
    c.step("compaction item appears once", checkCompaction);
    std.debug.print("pi live checks: {d} failed\n", .{c.r.failed});
    try std.testing.expectEqual(@as(u32, 0), c.r.failed);
}
