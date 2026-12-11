//! The methods of the JSON-RPC protocol and how each request is handled.
const std = @import("std");
const Io = std.Io;
const agent = @import("root.zig");
const types = agent.types;
const errors = agent.providerkit.errors;
const json = agent.json;
const rpc = @import("rpc.zig");
const rpc_server = @import("rpc_server.zig");
const RawJson = json.RawJson;
const Server = rpc_server.Server;
const Entry = rpc_server.Entry;
const Diagnostics = errors.Diagnostics;
const code = rpc.code;
const log = std.log.scoped(.agent);

pub const Method = enum {
    initialize,
    @"provider/check",
    @"provider/listModels",
    @"provider/listSessions",
    @"provider/readHistory",
    @"provider/deleteSession",
    @"provider/archiveSession",
    @"provider/unarchiveSession",
    @"provider/listSubagents",
    @"provider/call",
    @"provider/rateLimits",
    @"provider/login",
    @"provider/finishLogin",
    @"provider/cancelLogin",
    @"provider/logout",
    @"session/start",
    @"session/fork",
    @"session/send",
    @"session/wait",
    @"session/state",
    @"session/interrupt",
    @"session/setModel",
    @"session/setEffort",
    @"session/setPermissionMode",
    @"session/setTitle",
    @"session/setGoal",
    @"session/compact",
    @"session/rewind",
    @"session/stopTask",
    @"session/rateLimits",
    @"session/call",
    @"session/respond",
    @"session/close",

    /// Methods that change a session run in arrival order. `session/call`
    /// runs at once, so a native call is not stuck behind a compaction.
    /// Provider methods have no session and are never ordered.
    pub fn ordered(m: Method) bool {
        return switch (m) {
            .@"session/wait", .@"session/state", .@"session/interrupt", .@"session/call", .@"session/respond", .@"session/close" => false,
            else => std.mem.startsWith(u8, @tagName(m), "session/"),
        };
    }
};

/// One request being handled.
pub const Job = struct {
    server: *Server,
    method: Method,
    arena: std.heap.ArenaAllocator,
    id: ?RawJson = null,
    params: std.json.Value = .null,
    entry: ?*Entry = null,
    ticket: ?u64 = null,
    diag: Diagnostics = .{},

    pub fn run(job: *Job) void {
        if (job.ticket) |t| job.entry.?.waitTurn(t);
        job.handle() catch |err| {
            const info = Diagnostics.of(&job.diag, err);
            job.finishError(if (info.kind == .invalid_params) code.invalid_params else code.library_error, info);
            return;
        };
        job.finish();
    }

    /// Frees a job that was never dispatched.
    pub fn discard(job: *Job) void {
        job.arena.deinit();
        job.server.env.gpa.destroy(job);
    }

    /// Releases the job's session and ordering ticket and frees the job.
    fn finish(job: *Job) void {
        const s = job.server;
        if (job.entry) |e| {
            if (job.ticket != null) e.doneTurn();
            s.release(e);
        }
        job.arena.deinit();
        s.env.gpa.destroy(job);
    }

    pub fn finishError(job: *Job, rpc_code: i64, info: types.ErrorInfo) void {
        if (job.id != null) job.server.sendError(job.id, rpc_code, info);
        job.finish();
    }

    fn reply(job: *Job, result: anytype) void {
        if (job.id != null) job.server.sendResult(job.id, result);
    }

    fn param(job: *Job, comptime T: type) agent.Error!T {
        return json.fromValue(T, job.arena.allocator(), job.params) catch |e|
            errors.fail(&job.diag, .invalid_params, "invalid params for {s}: {t}", .{ @tagName(job.method), e });
    }

    fn handle(job: *Job) agent.Error!void {
        const s = job.server;
        const a = job.arena.allocator();
        const diag = &job.diag;
        const sess = if (job.entry) |e| e.session else undefined;
        switch (job.method) {
            .initialize => job.reply(try s.initialize(a, try job.param(rpc.InitializeParams), diag)),
            .@"provider/check" => {
                const p = try job.param(rpc.ProviderParams);
                job.reply(try (try s.provider(p.provider, diag)).check(a, diag));
            },
            .@"provider/listModels" => {
                const p = try job.param(rpc.ListModelsParams);
                job.reply(try (try s.provider(p.provider, diag)).listModels(a, p.options, diag));
            },
            .@"provider/listSessions" => {
                const p = try job.param(rpc.ListSessionsParams);
                job.reply(try (try s.provider(p.provider, diag)).listSessions(a, p.options, diag));
            },
            .@"provider/readHistory" => {
                const p = try job.param(rpc.ReadHistoryParams);
                job.reply(try (try s.provider(p.provider, diag)).readHistory(a, p.session_id, p.options, diag));
            },
            .@"provider/deleteSession" => {
                const p = try job.param(rpc.StoredSessionParams);
                try (try s.provider(p.provider, diag)).deleteSession(p.session_id, .{ .cwd = p.cwd }, diag);
                job.reply(no_result);
            },
            .@"provider/archiveSession" => {
                const p = try job.param(rpc.StoredSessionParams);
                try (try s.provider(p.provider, diag)).archiveSession(p.session_id, .{ .cwd = p.cwd }, diag);
                job.reply(no_result);
            },
            .@"provider/unarchiveSession" => {
                const p = try job.param(rpc.StoredSessionParams);
                try (try s.provider(p.provider, diag)).unarchiveSession(p.session_id, .{ .cwd = p.cwd }, diag);
                job.reply(no_result);
            },
            .@"provider/listSubagents" => {
                const p = try job.param(rpc.StoredSessionParams);
                job.reply(try (try s.provider(p.provider, diag)).listSubagents(a, p.session_id, .{ .cwd = p.cwd }, diag));
            },
            .@"provider/call" => {
                const p = try job.param(rpc.ProviderCallParams);
                job.reply(try (try s.provider(p.provider, diag)).call(a, p.method, p.params, .{ .cwd = p.cwd }, diag));
            },
            .@"provider/rateLimits" => {
                const p = try job.param(rpc.ProviderRateLimitsParams);
                job.reply(try (try s.provider(p.provider, diag)).rateLimits(a, .{ .cwd = p.cwd }, diag));
            },
            .@"provider/login" => {
                const p = try job.param(rpc.LoginParams);
                job.reply(try (try s.provider(p.provider, diag)).login(a, p.options, diag));
            },
            .@"provider/finishLogin" => {
                const p = try job.param(rpc.FinishLoginParams);
                try (try s.provider(p.provider, diag)).finishLogin(p.login_id, p.code, diag);
                job.reply(no_result);
            },
            .@"provider/cancelLogin" => {
                const p = try job.param(rpc.CancelLoginParams);
                try (try s.provider(p.provider, diag)).cancelLogin(p.login_id, diag);
                job.reply(no_result);
            },
            .@"provider/logout" => {
                const p = try job.param(rpc.ProviderParams);
                try (try s.provider(p.provider, diag)).logout(diag);
                job.reply(no_result);
            },
            .@"session/start" => {
                const p = try job.param(rpc.StartParams);
                const prov = try s.provider(p.provider, diag);
                const e = try s.register(.{ .config = p.config }, .{ .provider = prov }, p.session, diag);
                job.reply(try Server.startResult(e, a));
            },
            .@"session/fork" => {
                const p = try job.param(rpc.ForkParams);
                const e = try s.register(.{ .config = p.config }, .{ .fork = .{ .from = sess, .at_turn = p.at_turn } }, p.new_session, diag);
                job.reply(try Server.startResult(e, a));
            },
            .@"session/send" => {
                const p = try job.param(rpc.SendParams);
                var input = p.input;
                if (p.turn_id.len > 0) input.turn_id = p.turn_id;
                const turn = try sess.send(input, diag);
                job.reply(rpc.SendResult{ .turn_id = turn.id.slice() });
            },
            .@"session/wait" => {
                const p = try job.param(rpc.WaitParams);
                const timeout: Io.Timeout = if (p.timeout_ms > 0) .{ .duration = .{ .raw = .fromMilliseconds(p.timeout_ms), .clock = .awake } } else .none;
                job.reply(try sess.wait(p.turn_id, a, timeout, diag));
            },
            .@"session/state" => job.reply(try sess.state(a)),
            .@"session/interrupt" => {
                try sess.interrupt((try job.param(rpc.InterruptParams)).turn_id, diag);
                job.reply(no_result);
            },
            .@"session/setModel" => {
                try sess.setModel((try job.param(rpc.SetModelParams)).model, diag);
                job.reply(no_result);
            },
            .@"session/setEffort" => {
                try sess.setEffort((try job.param(rpc.SetEffortParams)).effort, diag);
                job.reply(no_result);
            },
            .@"session/setPermissionMode" => {
                try sess.setPermissionMode((try job.param(rpc.SetPermissionModeParams)).mode, diag);
                job.reply(no_result);
            },
            .@"session/setTitle" => {
                try sess.setTitle((try job.param(rpc.SetTitleParams)).title, diag);
                job.reply(no_result);
            },
            .@"session/setGoal" => {
                try sess.setGoal((try job.param(rpc.SetGoalParams)).goal, diag);
                job.reply(no_result);
            },
            .@"session/compact" => {
                try sess.compact((try job.param(rpc.CompactParams)).instructions, diag);
                job.reply(no_result);
            },
            .@"session/rewind" => {
                const params = try job.param(rpc.RewindParams);
                job.reply(try sess.rewind(params.turn_id, .{ .what = params.what }, a, diag));
            },
            .@"session/stopTask" => {
                try sess.stopTask((try job.param(rpc.StopTaskParams)).task_id, diag);
                job.reply(no_result);
            },
            .@"session/rateLimits" => job.reply(try sess.rateLimits(a, diag)),
            .@"session/call" => {
                const p = try job.param(rpc.CallParams);
                job.reply(try sess.call(p.method, p.params, a, diag));
            },
            .@"session/respond" => {
                const p = try job.param(rpc.RespondParams);
                try sess.respond(p.request_id, p.response, diag);
                job.reply(no_result);
            },
            .@"session/close" => {
                const e = job.entry.?;
                s.mutex.lockUncancelable(s.env.io);
                const was_removed = e.removed;
                if (!was_removed) {
                    _ = s.sessions.remove(e.handle);
                    e.removed = true;
                    // Kept until the entry is freed (`Entry.destroy`).
                    s.reserved.put(s.env.gpa, e.handle, {}) catch log.warn("out of memory: handle {s} may be reused while it closes", .{e.handle});
                }
                // Tool calls still waiting for the client fail, so closing
                // does not wait on them.
                var calls = s.calls.valueIterator();
                while (calls.next()) |c| if (c.*.entry == e) c.*.done.set(s.env.io);
                s.mutex.unlock(s.env.io);
                if (!was_removed) sess.close();
                job.reply(no_result);
            },
        }
    }
};

/// The result of methods that return nothing.
const no_result: ?bool = null;
