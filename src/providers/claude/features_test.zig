//! Behavior tests against the scripted CLI of the session and provider
//! features beside the conversation: crons as tasks, file rewind,
//! continuation, provider calls in a directory, and sign-in.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;

const test_cli = @import("test_cli.zig");
const Harness = test_cli.Harness;
const contains = test_cli.contains;
const waitFor = test_cli.waitFor;
const short_wait = test_cli.short_wait;
const session_id = test_cli.session_id;
const crons = @import("crons.zig");
const rewind = @import("rewind.zig");
const history = @import("history.zig");
const ClaudeSession = @import("session.zig").ClaudeSession;

/// The next `task_updated` task with `id` (copied into `a`).
fn taskUpdate(s: *agent.Session, a: std.mem.Allocator, id: []const u8) !types.Task {
    var waits: usize = 0;
    while (waits < 50) : (waits += 1) {
        const update = try waitFor(s, a, .task_updated);
        if (std.mem.eql(u8, update.task.id, id)) return update.task;
    }
    return error.TestEventMissing;
}

fn hookTrigger(a: std.mem.Allocator, crons_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"type\":\"control_request\",\"request_id\":\"c@ID@\",\"request\":{{\"subtype\":\"hook_callback\",\"callback_id\":\"cron_0\",\"input\":{{\"hook_event_name\":\"Stop\"{s}}}}}}}", .{crons_json});
}

test "crons from a Stop hook become tasks that stopTask refuses" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const listed = try hookTrigger(arena.allocator(), ",\"session_crons\":[{\"id\":\"c1\",\"schedule\":\"0 9 * * *\",\"recurring\":true,\"prompt\":\"standup\"},{\"id\":\"w1\",\"schedule\":\"30 10 11 12 *\",\"recurring\":false,\"prompt\":\"check\"}]");
    const cleared = try hookTrigger(arena.allocator(), ",\"session_crons\":[]");
    var h: Harness = undefined;
    try h.init(&.{ .{ "FAKE_triggerlist", listed }, .{ "FAKE_triggerclear", cleared } });
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.start(.{});
    defer s.deinit();
    const hooks = (try h.initialize()).get("hooks");
    try std.testing.expectEqualStrings("cron_0", hooks.get("Stop").items()[0].object.get("hookCallbackIds").?.array.items[0].string);
    try std.testing.expectEqualStrings("cron_1", hooks.get("SubagentStop").items()[0].object.get("hookCallbackIds").?.array.items[0].string);

    _ = try s.call("triggerlist", null, a, null);
    const cron = try taskUpdate(s, a, "c1");
    try std.testing.expectEqualStrings(types.task_native_kind.cron, cron.native_kind);
    try std.testing.expectEqual(types.TaskKind.other, cron.kind);
    try std.testing.expectEqualStrings("standup", cron.description);
    try std.testing.expectEqualStrings("0 9 * * *", cron.summary);
    const wakeup = try taskUpdate(s, a, "w1");
    try std.testing.expectEqualStrings(types.task_native_kind.wakeup, wakeup.native_kind);
    try std.testing.expect((try s.state(a)).background_work);
    try std.testing.expectError(error.Unsupported, s.stopTask("c1", null));

    _ = try s.call("triggerclear", null, a, null);
    try std.testing.expectEqual(types.TaskStatus.completed, (try taskUpdate(s, a, "c1")).status);
    try std.testing.expectEqual(types.TaskStatus.completed, (try taskUpdate(s, a, "w1")).status);

    // A cron tool call leaves the list unknown until the next Stop hook.
    crons.observeItem(ClaudeSession.of(s), .{ .id = "tu1", .kind = .tool_call, .tool = .{ .name = "CronCreate" } });
    const pending = try taskUpdate(s, a, crons.pending_id);
    try std.testing.expectEqual(types.TaskStatus.running, pending.status);
    try std.testing.expect((try s.state(a)).background_work);
    try std.testing.expectError(error.Unsupported, s.stopTask(crons.pending_id, null));
    _ = try s.call("triggerclear", null, a, null);
    try std.testing.expectEqual(types.TaskStatus.completed, (try taskUpdate(s, a, crons.pending_id)).status);
}

const prompt_transcript =
    \\{"type":"user","uuid":"p1","parentUuid":null,"timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"edit the file"}}
    \\{"type":"assistant","uuid":"a1","parentUuid":"p1","timestamp":"2026-01-01T00:00:01.000Z","message":{"id":"m1","model":"claude","content":[{"type":"text","text":"done"}]}}
    \\
;

test "rewind files restores files first and reports them; it needs checkpointing" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    {
        var h: Harness = undefined;
        try h.init(&.{});
        defer h.deinit();
        try h.transcript(session_id, prompt_transcript);
        const s = try h.start(.{});
        defer s.deinit();
        try std.testing.expect(!s.capabilities.rewind_files);
        try std.testing.expectError(error.Unsupported, s.rewind("p1", .{ .what = .files }, h.arena.allocator(), null));
    }
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ "FAKE_REPLY_rewind_files", "{\"canRewind\":true,\"filesChanged\":[\"a.txt\",\"b.txt\"]}" },
            .{ "FAKE_REPLY_rewind_conversation", "{\"rewound\":true,\"targetMessageUuid\":\"p1\"}" },
        });
        defer h.deinit();
        const a = h.arena.allocator();
        try h.transcript(session_id, prompt_transcript);
        const s = try h.start(.{ .provider_options = .of("{\"enable_file_checkpointing\":true}") });
        defer s.deinit();
        try std.testing.expect(s.capabilities.rewind_files);
        const files = try s.rewind("p1", .{ .what = .files }, a, null);
        try std.testing.expectEqual(@as(usize, 2), files.files_changed.len);
        try std.testing.expectEqualStrings("b.txt", files.files_changed[1]);
        try std.testing.expectEqualStrings(session_id, files.session_id);
        try std.testing.expect(!contains(try h.file("out.txt"), "rewind_conversation"));
        // Only a dry run lists the files, so one runs before the rewind.
        var dry_runs: usize = 0;
        var rewinds: usize = 0;
        for (try h.fileLines("out.txt")) |line| if (contains(line, "\"subtype\":\"rewind_files\"")) {
            if (contains(line, "\"dry_run\":true")) {
                try std.testing.expectEqual(@as(usize, 0), rewinds);
                dry_runs += 1;
            } else if (contains(line, "\"dry_run\":false")) rewinds += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), dry_runs);
        try std.testing.expectEqual(@as(usize, 1), rewinds);

        const both = try s.rewind("p1", .{ .what = .both }, a, null);
        try std.testing.expectEqualStrings("a.txt", both.files_changed[0]);
        var files_line: ?usize = null;
        var conversation_line: ?usize = null;
        for (try h.fileLines("out.txt"), 0..) |line, i| {
            if (contains(line, "\"subtype\":\"rewind_files\"") and contains(line, "\"user_message_id\":\"p1\"")) files_line = i;
            if (contains(line, "\"subtype\":\"rewind_conversation\"")) conversation_line = i;
        }
        try std.testing.expect(files_line.? < conversation_line.?);
    }
    {
        var h: Harness = undefined;
        try h.init(&.{.{ "FAKE_REPLY_rewind_files", "{\"canRewind\":false,\"error\":\"no checkpoint for that message\"}" }});
        defer h.deinit();
        try h.transcript(session_id, prompt_transcript);
        const s = try h.start(.{ .provider_options = .of("{\"enable_file_checkpointing\":true}") });
        defer s.deinit();
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Protocol, s.rewind("p1", .{ .what = .both }, h.arena.allocator(), &diag));
        try std.testing.expect(contains(diag.info.?.message, "no checkpoint for that message"));
        try std.testing.expectEqualStrings("rewind_files_refused", diag.info.?.code);
    }
    {
        // Files restored, then the conversation rewind refused: the error
        // still names the files.
        var h: Harness = undefined;
        try h.init(&.{
            .{ "FAKE_REPLY_rewind_files", "{\"canRewind\":true,\"filesChanged\":[\"a.txt\"]}" },
            .{ "FAKE_REPLY_rewind_conversation", "{\"rewound\":false,\"reason\":\"in_progress\",\"error\":\"a turn runs\"}" },
        });
        defer h.deinit();
        try h.transcript(session_id, prompt_transcript);
        const s = try h.start(.{ .provider_options = .of("{\"enable_file_checkpointing\":true}") });
        defer s.deinit();
        var diag: agent.Diagnostics = .{};
        try std.testing.expectError(error.Protocol, s.rewind("p1", .{ .what = .both }, h.arena.allocator(), &diag));
        try std.testing.expectEqualStrings("in_progress", diag.info.?.code);
        try std.testing.expectEqualStrings("{\"files_changed\":[\"a.txt\"]}", diag.info.?.data.?.bytes);
    }
}

/// A turn cut off while a tool waited: the tool was refused and the turn
/// interrupted.
const interrupted_transcript =
    \\{"type":"user","uuid":"u1","parentUuid":null,"timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"run the tests"}}
    \\{"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-01-01T00:00:01.000Z","message":{"id":"m1","model":"claude","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}
    \\{"type":"user","uuid":"r1","parentUuid":"a1","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"The user doesn't want to proceed with this tool use. The tool use was rejected."}]}}
    \\{"type":"user","uuid":"i1","parentUuid":"r1","timestamp":"2026-01-01T00:00:03.000Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}
    \\
;

fn resumePointOf(text: []const u8) !rewind.ResumePoint {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "t.jsonl", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "t.jsonl", a);
    const point = try rewind.resumePoint(a, try history.Graph.read(std.testing.io, a, path));
    return .{ .resume_at = try std.testing.allocator.dupe(u8, point.resume_at), .ends_on_failed_request = point.ends_on_failed_request };
}

test "the resume point of a continuation drops trailing interrupts, refused tools, and queued commands" {
    const interrupted = try resumePointOf(interrupted_transcript);
    defer std.testing.allocator.free(interrupted.resume_at);
    try std.testing.expectEqualStrings("a1", interrupted.resume_at);
    try std.testing.expect(!interrupted.ends_on_failed_request);

    const queued = try resumePointOf(
        \\{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"start"}}
        \\{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","content":[{"type":"text","text":"working"}]}}
        \\{"type":"attachment","uuid":"q1","parentUuid":"a1","attachment":{"type":"queued_command","prompt":"also this"}}
        \\{"type":"user","uuid":"i1","parentUuid":"q1","message":{"role":"user","content":"[Request interrupted by user]"}}
        \\
    );
    defer std.testing.allocator.free(queued.resume_at);
    try std.testing.expectEqualStrings("a1", queued.resume_at);

    // The refused tool result alone is no interrupt row.
    const refused_only = try resumePointOf(interrupted_transcript[0..std.mem.indexOf(u8, interrupted_transcript, "{\"type\":\"user\",\"uuid\":\"i1\"").?]);
    defer std.testing.allocator.free(refused_only.resume_at);
    try std.testing.expectEqualStrings("", refused_only.resume_at);

    const failed = try resumePointOf(
        \\{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"start"}}
        \\{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","model":"<synthetic>","content":[{"type":"text","text":"API Error"}]}}
        \\
    );
    defer std.testing.allocator.free(failed.resume_at);
    try std.testing.expectEqualStrings("", failed.resume_at);
    try std.testing.expect(failed.ends_on_failed_request);
}

test "a continuation restarts at the resume point and sends Claude Code's resume prompt" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    const a = h.arena.allocator();
    try h.transcript(session_id, interrupted_transcript);
    const s = try h.start(.{ .resume_id = session_id });
    defer s.deinit();
    try std.testing.expect(s.capabilities.continue_turn);
    try std.testing.expectError(error.InvalidParams, s.send(.{ .continuation = true, .text = "no" }, null));
    // Refused before the CLI restarts.
    try std.testing.expectError(error.Unsupported, s.send(.{ .continuation = true, .output_schema = .of("{\"type\":\"object\"}") }, null));
    try std.testing.expectError(error.InvalidParams, s.send(.{ .continuation = true, .provider_options = .of("{\"priority\":7}") }, null));
    try std.testing.expect(!try h.hasArg("--resume-session-at=a1"));
    try std.testing.expectEqual(@as(usize, 1), (try h.fileLines("env.txt")).len);
    _ = try s.send(.{ .continuation = true }, null);
    _ = try s.call("sync", null, a, null);
    try std.testing.expect(try h.hasArg("--resume-session-at=a1"));
    const env = try h.fileLines("env.txt");
    try std.testing.expectEqualStrings("|", env[0]);
    try std.testing.expectEqualStrings("1|user_resume", env[env.len - 1]);
    const out = try h.file("out.txt");
    try std.testing.expect(contains(out, "{\"type\":\"text\",\"text\":\"" ++ rewind.continuation_prompt ++ "\"}"));
    var waits: usize = 0;
    const item = while (waits < 50) : (waits += 1) {
        const done = try waitFor(s, a, .item_completed);
        if (done.item.kind == .user_message) break done.item;
    } else return error.TestEventMissing;
    try std.testing.expect(item.synthetic);
    try std.testing.expectEqualStrings(rewind.continuation_prompt, item.text);
    try std.testing.expectEqualStrings(session_id, try s.id(a));
}

test "provider calls, rate limits, and models run a short-lived process in the directory" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{
        .{ "FAKE_INIT", "{\"settings_applied\":true,\"models\":[{\"value\":\"default\",\"displayName\":\"Default\"},{\"value\":\"opus\",\"displayName\":\"Opus\",\"contextWindow\":1000000}],\"account\":{\"email\":\"me@example.com\"}}" },
        .{ "FAKE_REPLY_get_settings", "{\"applied\":{\"effort\":\"high\"}}" },
        .{ "FAKE_REPLY_get_usage", "{\"rate_limits_available\":true,\"rate_limits\":{\"five_hour\":{\"utilization\":40,\"resets_at\":\"2026-01-01T05:00:00Z\"}}}" },
        .{ "FAKE_REPLY_get_context_usage", "{\"maxTokens\":200000}" },
    });
    defer h.deinit();
    const a = h.arena.allocator();
    try std.testing.expect(h.provider.capabilities().provider_call);
    const settings = (try h.provider.call(a, "get_settings", null, .{ .cwd = h.cwd }, null)).?;
    try std.testing.expectEqualStrings("high", JsonView.parseBytes(a, settings.bytes).get("applied").str("effort"));
    try std.testing.expect(try h.hasArg("--no-session-persistence"));
    try std.testing.expect(try h.hasArg("--setting-sources=user,project,local"));
    const init = (try h.provider.call(a, "initialize", null, .{ .cwd = h.cwd }, null)).?;
    try std.testing.expectEqualStrings("me@example.com", JsonView.parseBytes(a, init.bytes).get("account").str("email"));

    const limits = try h.provider.rateLimits(a, .{ .cwd = h.cwd }, null);
    try std.testing.expectEqual(@as(usize, 1), limits.len);
    try std.testing.expectEqualStrings("five_hour", limits[0].name);

    const models = try h.provider.listModels(a, .{ .cwd = h.cwd }, null);
    try std.testing.expectEqual(@as(i64, 200000), models[0].context_window);
    try std.testing.expectEqual(@as(i64, 1000000), models[1].context_window);
    // Every call ran in the directory and saved no session.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, try h.file("argv.txt"), "--no-session-persistence"));
}

/// The next provider event (copied into `a`).
fn providerEvent(p: agent.Provider, a: std.mem.Allocator) !types.Event.Payload {
    var waits: usize = 0;
    while (waits < 100) : (waits += 1) {
        const owned = p.nextEvent(short_wait) catch |e| switch (e) {
            error.Timeout => continue,
            else => return e,
        };
        defer owned.destroy();
        return agent.providerkit.clone(types.Event.Payload, a, owned.event.payload);
    }
    return error.TestEventMissing;
}

const signed_in = "{\"settings_applied\":true,\"models\":[],\"account\":{\"email\":\"me@example.com\",\"subscriptionType\":\"max\",\"tokenSource\":\"claude.ai\"}}";

test "sign-in reads the link the browser helper receives and reports the account" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{.{ "FAKE_INIT", signed_in }});
    defer h.deinit();
    const a = h.arena.allocator();
    try std.testing.expect(h.provider.capabilities().login);
    const start = try h.provider.login(a, .{}, null);
    try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?state=x", start.url);
    try std.testing.expect(!start.needs_code);
    const event = (try providerEvent(h.provider, a)).auth_updated;
    try std.testing.expectEqualStrings(start.login_id, event.login_id);
    try std.testing.expect(event.ok);
    try std.testing.expectEqualStrings("me@example.com", event.auth.?.email);

    try std.testing.expect(contains(try h.file("login.txt"), "--claudeai"));
    try h.provider.logout(null);
    try h.tmp.dir.access(std.testing.io, "logout.txt", .{});
    const after = (try providerEvent(h.provider, a)).auth_updated;
    try std.testing.expect(after.ok);
    try std.testing.expectEqualStrings("", after.login_id);
}

test "sign-in with a pasted code reads the printed link and passes the code on" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{.{ "FAKE_INIT", signed_in }});
    defer h.deinit();
    const a = h.arena.allocator();
    try std.testing.expectError(error.InvalidParams, h.provider.login(a, .{ .method = "bogus" }, null));
    const start = try h.provider.login(a, .{ .method = "console", .paste_code = true }, null);
    try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?code=true", start.url);
    try std.testing.expect(start.needs_code);
    try std.testing.expectError(error.InvalidParams, h.provider.finishLogin(start.login_id, "two words", null));
    try h.provider.finishLogin(start.login_id, "abc123", null);
    const event = (try providerEvent(h.provider, a)).auth_updated;
    try std.testing.expect(event.ok);
    try std.testing.expect(contains(try h.file("login.txt"), "--console"));
    try std.testing.expectEqualStrings("abc123\n", try h.file("code.txt"));

    const failing = try h.provider.login(a, .{ .paste_code = true }, null);
    try h.provider.finishLogin(failing.login_id, "bad", null);
    const failed = (try providerEvent(h.provider, a)).auth_updated;
    try std.testing.expect(!failed.ok);
    try std.testing.expect(contains(failed.@"error", "exit status 1"));

    const cancelled = try h.provider.login(a, .{ .paste_code = true }, null);
    try h.provider.cancelLogin(cancelled.login_id, null);
    const ended = (try providerEvent(h.provider, a)).auth_updated;
    try std.testing.expectEqualStrings(cancelled.login_id, ended.login_id);
    try std.testing.expect(!ended.ok);
    try std.testing.expectError(error.NotFound, h.provider.finishLogin(cancelled.login_id, "abc", null));
}

test "sign-in that shows no link in time fails with the CLI's stderr" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.initWith(&.{.{ "FAKE_LOGIN_SILENT", "1" }}, .{ .startup_timeout_ms = 300, .shutdown_grace_ms = 100 });
    defer h.deinit();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Protocol, h.provider.login(h.arena.allocator(), .{}, &diag));
    try std.testing.expectEqualStrings("login_url_missing", diag.info.?.code);
    try std.testing.expect(contains(diag.info.?.stderr, "starting"));
}

test "an interrupt of a named turn waits once in all for the cancel and the interrupt" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init(&.{
        .{ "FAKE_DELAY_cancel_async_message", "3" },
        .{ "FAKE_REPLY_cancel_async_message", "{\"cancelled\":false}" },
        .{ "FAKE_SILENT_interrupt", "1" },
    });
    defer h.deinit();
    const s = try h.start(.{});
    defer s.deinit();
    const turn = try s.send(.{ .text = "go" }, null);
    const io = std.testing.io;
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    try std.testing.expectError(error.Timeout, turn.interrupt(null));
    const waited = std.Io.Clock.awake.now(io).toMilliseconds() - began;
    try std.testing.expect(waited < agent.providerkit.interrupt_ack_timeout_ms + 1000);
}

test "a steer the interrupt cancels before it ran ends with prompt_dropped" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const steer_id = "22222222-2222-4222-8222-222222222222";
    var h: Harness = undefined;
    try h.init(&.{.{ "FAKE_REPLY_interrupt", "{\"still_queued\":[],\"cancelled\":[\"" ++ steer_id ++ "\"]}" }});
    defer h.deinit();
    const a = h.arena.allocator();
    const s = try h.start(.{});
    defer s.deinit();
    _ = try s.send(.{ .text = "go" }, null);
    const steer = try s.send(.{ .text = "and this", .turn_id = steer_id, .delivery = .steer }, null);
    try s.interrupt("", null);
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.Cancelled, steer.wait(a, test_cli.short_wait, &diag));
    try std.testing.expectEqualStrings(types.error_code.prompt_dropped, diag.info.?.code);
}
