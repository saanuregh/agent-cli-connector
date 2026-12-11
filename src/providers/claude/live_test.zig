//! Hand checks against the installed claude CLI, skipped unless
//! CLAUDE_LIVE=1. They run small haiku turns, print what they saw, and
//! delete the sessions they made; run with
//! `CLAUDE_LIVE=1 zig build test-claude -Dproviders=claude --summary all`.
//! The second test prints one "PASS", "FAIL", "OBSERVED", or "SKIP" line
//! per check and fails when any check failed.
const std = @import("std");
const agent = @import("agent");
const claude = @import("root.zig");
const history = @import("history.zig");
const ClaudeProvider = @import("provider.zig").Provider;
const types = agent.types;

/// The folder the CLI keeps `dir`'s transcripts in, under its config
/// directory (`CLAUDE_CONFIG_DIR` or ~/.claude).
fn projectFolder(a: std.mem.Allocator, provider: agent.Provider, dir: []const u8) ![]const u8 {
    const impl: *const ClaudeProvider = @ptrCast(@alignCast(provider.ptr));
    return std.fs.path.join(a, &.{ try impl.configDir(a, .{}, null), "projects", try history.projectDirName(a, dir) });
}

const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } };

fn textOf(items: []const types.Item) bool {
    for (items) |item| if (std.mem.indexOf(u8, item.text, "giraffe") != null) return true;
    return false;
}

test "live claude fork persists before its first turn" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.testing.environ.getPosix("CLAUDE_LIVE") == null) return error.SkipZigTest;
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    const io = env.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const dir = "/tmp/claude-live-fork-check";
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const provider = try claude.create(env, .{});
    defer provider.deinit();
    const project = try projectFolder(a, provider, dir);
    const project_existed = if (std.Io.Dir.cwd().access(io, project, .{})) |_| true else |_| false;
    var created: std.ArrayList([]const u8) = .empty;
    defer {
        for (created.items) |id| provider.deleteSession(id, .{ .cwd = dir }, null) catch |e| std.debug.print("  delete {s}: {t}\n", .{ id, e });
        // Removes the project folder only when this check made it and left
        // it empty but for the CLI's empty memory folder.
        if (!project_existed) {
            const memory = std.fs.path.join(a, &.{ project, "memory" }) catch project;
            std.Io.Dir.cwd().deleteDir(io, memory) catch {};
            std.Io.Dir.cwd().deleteDir(io, project) catch |e| std.debug.print("  project folder {s} kept: {t}\n", .{ project, e });
        }
    }

    const config: types.Config = .{ .cwd = dir, .model = "haiku", .effort = "low" };
    const session = try provider.start(.{ .config = config }, null);
    defer session.deinit();
    const info = try session.info(a);
    try created.append(a, info.id);
    std.debug.print("started {s} context_window={d}\n", .{ info.id, (try session.state(a)).usage.context_window });

    const first = try session.run(.{ .text = "Remember the word zebra. Reply with just OK." }, a, timeout, null);
    std.debug.print("turn 1 {t}: {s}\n", .{ first.status, first.text });
    const second = try session.run(.{ .text = "Also remember the word giraffe. Reply with just OK." }, a, timeout, null);
    std.debug.print("turn 2 {t}: {s}\n", .{ second.status, second.text });

    // A fork closed before any turn stays readable and resumable.
    const fork = try session.fork(.{ .config = .{} }, "", null);
    const fork_id = try a.dupe(u8, (try fork.info(a)).id);
    try created.append(a, fork_id);
    fork.deinit();
    const fork_items = try provider.readHistory(a, fork_id, .{ .cwd = dir }, null);
    std.debug.print("fork {s}: {d} history items, giraffe={}\n", .{ fork_id, fork_items.len, textOf(fork_items) });
    try std.testing.expect(fork_items.len > 0);

    // A fork at the first turn leaves the second out.
    const at_first = try session.fork(.{ .config = .{} }, first.turn_id, null);
    const at_first_id = try a.dupe(u8, (try at_first.info(a)).id);
    try created.append(a, at_first_id);
    at_first.deinit();
    const at_first_items = try provider.readHistory(a, at_first_id, .{ .cwd = dir }, null);
    std.debug.print("fork at turn 1 {s}: {d} history items, giraffe={}\n", .{ at_first_id, at_first_items.len, textOf(at_first_items) });
    try std.testing.expect(at_first_items.len > 0 and !textOf(at_first_items));

    var resume_config = config;
    resume_config.resume_id = fork_id;
    const resumed = try provider.start(.{ .config = resume_config }, null);
    defer resumed.deinit();
    const answer = try resumed.run(.{ .text = "What was the first word I asked you to remember? Reply with the word only." }, a, timeout, null);
    std.debug.print("resumed fork {t}: {s}\n", .{ answer.status, answer.text });
    var lower: std.ArrayList(u8) = .empty;
    for (answer.text) |c| try lower.append(a, std.ascii.toLower(c));
    try std.testing.expect(std.mem.indexOf(u8, lower.items, "zebra") != null);
}

// ---------------------------------------------------------------- checks

const Report = struct {
    failed: u32 = 0,

    fn pass(r: *Report, name: []const u8, comptime fmt: []const u8, args: anytype) void {
        _ = r;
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

const check_dir = "/tmp/claude-live-checks";
const check_config: types.Config = .{ .cwd = check_dir, .model = "haiku", .effort = "low" };

const Ctx = struct {
    env: agent.Env,
    a: std.mem.Allocator,
    provider: agent.Provider,
    r: Report = .{},
    diag: agent.Diagnostics = .{},
    created: std.ArrayList([]const u8) = .empty,
    /// What the host Stop hook saw.
    stop_hooks: u32 = 0,
    stop_hook_crons: ?bool = null,

    fn remember(c: *Ctx, session: *agent.Session) !void {
        const id = try session.id(c.a);
        for (c.created.items) |known| if (std.mem.eql(u8, known, id)) return;
        try c.created.append(c.a, id);
    }

    fn start(c: *Ctx, cfg: types.Config) !*agent.Session {
        const session = try c.provider.start(.{ .config = cfg }, &c.diag);
        try c.remember(session);
        return session;
    }

    /// Runs `f` as check `name`; an error from it is that check's failure.
    fn step(c: *Ctx, name: []const u8, f: *const fn (*Ctx, []const u8) anyerror!void) void {
        c.diag = .{};
        f(c, name) catch |e| c.r.fail(name, "{t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });
    }

    fn millis(c: *Ctx) i64 {
        return std.Io.Clock.awake.now(c.env.io).toMilliseconds();
    }
};

/// Sends `in` and drains events until its turn ends: allows permission
/// requests, answers host hooks with {} (noting session_crons in Stop hook
/// input), and interrupts on the first text delta when asked.
fn drive(c: *Ctx, session: *agent.Session, in: types.Input, interrupt_on_delta: bool) !types.TurnResult {
    var turn = try session.send(in, &c.diag);
    var interrupted = false;
    while (session.nextEvent(timeout)) |owned| {
        defer owned.destroy();
        switch (owned.event.payload) {
            .permission_request => |request| try session.respond(request.id, .{ .permission = .{ .decision = .allow } }, &c.diag),
            .native_request => |request| {
                if (std.mem.eql(u8, request.method, "hook_callback")) if (request.params) |params| {
                    const value = std.json.parseFromSliceLeaky(std.json.Value, c.a, params.bytes, .{}) catch null;
                    if (value) |v| if (v == .object) if (v.object.get("input")) |input| if (input == .object) {
                        const event = if (input.object.get("hook_event_name")) |e| (if (e == .string) e.string else "") else "";
                        if (std.mem.eql(u8, event, "Stop")) {
                            c.stop_hooks += 1;
                            c.stop_hook_crons = input.object.get("session_crons") != null;
                        }
                    };
                };
                try session.respond(request.id, .{ .native = .{ .result = .of("{}") } }, &c.diag);
            },
            .text_delta => if (interrupt_on_delta and !interrupted) {
                interrupted = true;
                try session.interrupt("", &c.diag);
            },
            .turn_completed => |completed| if (std.mem.eql(u8, completed.result.turn_id, turn.id.slice())) break,
            else => {},
        }
    } else |_| {}
    return turn.wait(c.a, timeout, &c.diag);
}

fn checkProviderCalls(c: *Ctx, _: []const u8) !void {
    const began = c.millis();
    const limits = c.provider.rateLimits(c.a, .{ .cwd = check_dir }, &c.diag);
    const took = c.millis() - began;
    if (limits) |list| {
        c.r.pass("provider rateLimits", "{d} limits in {d} ms", .{ list.len, took });
        for (list) |limit| std.debug.print("  limit {s}/{s} {d:.1}% status={t}\n", .{ limit.limit_id, limit.name, limit.used_percent, limit.status });
    } else |e| c.r.fail("provider rateLimits", "{t} after {d} ms: {s}", .{ e, took, agent.Diagnostics.of(&c.diag, e).message });

    c.diag = .{};
    if (c.provider.call(c.a, "initialize", null, .{ .cwd = check_dir }, &c.diag)) |raw| {
        const bytes = if (raw) |r| r.bytes else "";
        c.r.observed("call initialize contextWindow", "{d} bytes, mentions contextWindow={}", .{ bytes.len, std.mem.indexOf(u8, bytes, "contextWindow") != null });
    } else |e| c.r.fail("call initialize", "{t} {s}", .{ e, agent.Diagnostics.of(&c.diag, e).message });

    c.diag = .{};
    const models = try c.provider.listModels(c.a, .{}, &c.diag);
    var with_window: usize = 0;
    for (models) |model| {
        if (model.context_window > 0) with_window += 1;
        std.debug.print("  model {s} default={} context_window={d}\n", .{ model.id, model.is_default, model.context_window });
    }
    c.r.observed("listModels contextWindow", "{d} of {d} models carry a context window", .{ with_window, models.len });
}

/// D59, native capabilities, F2, and F6 on one session.
fn checkTranscript(c: *Ctx, _: []const u8) !void {
    const session = try c.start(check_config);
    const info = try session.info(c.a);
    c.r.expect(info.native_capabilities.len > 0, "native_capabilities", "{d} names", .{info.native_capabilities.len});
    for (info.native_capabilities) |cap| std.debug.print("  {s}\n", .{cap});

    var prior_cost: f64 = 0;
    const host_turn = try std.fmt.allocPrint(c.a, "host-turn-{d}", .{c.millis()});
    const first = try drive(c, session, .{ .text = "Reply with just OK.", .turn_id = host_turn }, false);
    prior_cost += first.usage.cost_usd;

    try session.setModel("haiku", &c.diag);
    const second = try drive(c, session, .{ .text = "Reply with just OK." }, false);
    prior_cost += second.usage.cost_usd;
    const id = try session.id(c.a);
    session.deinit();

    const items = try c.provider.readHistory(c.a, id, .{ .cwd = check_dir }, &c.diag);
    var echoed = false;
    var model_rows: usize = 0;
    var prompts: usize = 0;
    for (items) |item| {
        if (item.kind != .user_message) continue;
        prompts += 1;
        if (std.mem.eql(u8, item.input_turn_id, host_turn)) echoed = true;
        if (std.mem.indexOf(u8, item.text, "/model") != null or std.mem.indexOf(u8, item.text, "<command-name>") != null) model_rows += 1;
        std.debug.print("  history prompt input_turn_id={s} text={s}\n", .{ item.input_turn_id, item.text[0..@min(item.text.len, 60)] });
    }
    c.r.expect(echoed, "D59 Input.turn_id -> Item.input_turn_id", "sent {s}, found={}", .{ host_turn, echoed });

    // Whether the CLI wrote a /model row at all decides if F2 was exercised.
    const file = try std.fmt.allocPrint(c.a, "{s}/{s}.jsonl", .{ try projectFolder(c.a, c.provider, check_dir), id });
    const transcript = std.Io.Dir.cwd().readFileAlloc(c.env.io, file, c.a, .limited(64 << 20)) catch "";
    if (std.mem.indexOf(u8, transcript, "/model") == null)
        c.r.observed("F2 /model row", "the transcript has no /model row; not exercised ({d} prompts)", .{prompts})
    else
        c.r.expect(model_rows == 0, "F2 /model row", "{d} history prompts look like /model rows ({d} prompts)", .{ model_rows, prompts });

    var resume_config = check_config;
    resume_config.resume_id = id;
    const resumed = try c.start(resume_config);
    defer resumed.deinit();
    const after = try drive(c, resumed, .{ .text = "Reply with just OK." }, false);
    c.r.expect(after.usage.cost_usd > 0 and after.usage.cost_usd < prior_cost, "F6 cost after resume", "first turn after resume ${d:.6}, two turns before ${d:.6} (should be one turn's cost)", .{ after.usage.cost_usd, prior_cost });
}

/// File rewind, the host Stop hook, and continuation on one session.
fn checkFilesAndContinuation(c: *Ctx, _: []const u8) !void {
    var cfg = check_config;
    cfg.permission_mode = types.permission_mode.accept_edits;
    cfg.provider_options = .of("{\"enable_file_checkpointing\":true,\"hooks\":[{\"event\":\"Stop\"}]}");
    const session = try c.start(cfg);
    defer session.deinit();

    if (!session.capabilities.rewind_files) {
        c.r.skip("rewind files", "capabilities.rewind_files is false", .{});
    } else {
        const write = try drive(c, session, .{ .text = "Use the Write tool to create note.txt containing the word hi. Then reply done." }, false);
        const existed = if (std.Io.Dir.cwd().access(c.env.io, check_dir ++ "/note.txt", .{})) true else |_| false;
        c.diag = .{};
        const rewound = try session.rewind(write.turn_id, .{ .what = .files }, c.a, &c.diag);
        const exists = if (std.Io.Dir.cwd().access(c.env.io, check_dir ++ "/note.txt", .{})) true else |_| false;
        c.r.expect(rewound.files_changed.len > 0, "rewind what=files", "files_changed={d} forked={} note.txt before={} after={}", .{ rewound.files_changed.len, rewound.forked, existed, exists });
        for (rewound.files_changed) |path| std.debug.print("  changed {s}\n", .{path});
    }

    if (c.stop_hook_crons) |has| {
        c.r.observed("Stop hook session_crons", "{d} Stop hooks; input has session_crons={}", .{ c.stop_hooks, has });
    } else c.r.observed("Stop hook session_crons", "no host Stop hook call seen", .{});

    if (!session.capabilities.continue_turn) {
        c.r.skip("continuation after interrupt", "capabilities.continue_turn is false", .{});
        return;
    }
    const cut = try drive(c, session, .{ .text = "Count from 1 to 30 in words, comma separated." }, true);
    c.diag = .{};
    const continued = try drive(c, session, .{ .continuation = true }, false);
    c.r.expect(continued.status == .completed, "continuation after interrupt", "interrupted turn {t}, continuation {t}: {s}", .{ cut.status, continued.status, continued.text[0..@min(continued.text.len, 60)] });
}

test "live claude checks" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.testing.environ.getPosix("CLAUDE_LIVE") == null) return error.SkipZigTest;
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = std.testing.environ };
    const io = env.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    std.Io.Dir.cwd().createDirPath(io, check_dir) catch {};
    const provider = try claude.create(env, .{});
    defer provider.deinit();
    const project = try projectFolder(a, provider, check_dir);
    const project_existed = if (std.Io.Dir.cwd().access(io, project, .{})) |_| true else |_| false;
    var c: Ctx = .{ .env = env, .a = a, .provider = provider };
    defer {
        for (c.created.items) |id| provider.deleteSession(id, .{ .cwd = check_dir }, null) catch |e| std.debug.print("  delete {s}: {t}\n", .{ id, e });
        if (!project_existed) {
            const memory = std.fs.path.join(a, &.{ project, "memory" }) catch project;
            std.Io.Dir.cwd().deleteDir(io, memory) catch {};
            std.Io.Dir.cwd().deleteDir(io, project) catch |e| std.debug.print("  project folder {s} kept: {t}\n", .{ project, e });
        }
        std.Io.Dir.cwd().deleteTree(io, check_dir) catch {};
    }

    c.step("provider calls", checkProviderCalls);
    c.step("transcript", checkTranscript);
    c.step("files and continuation", checkFilesAndContinuation);
    std.debug.print("claude live checks: {d} failed\n", .{c.r.failed});
    try std.testing.expectEqual(@as(u32, 0), c.r.failed);
}
