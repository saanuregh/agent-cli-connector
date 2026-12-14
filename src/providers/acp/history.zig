//! Stored sessions, each read through a short-lived agent: `listSessions`
//! (session/list), `readHistory` (a session/load or session/resume replay
//! through the translator), and `deleteSession` (session/delete).
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Payload = types.Event.Payload;
const log = std.log.scoped(.agent);

const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const translate = @import("translate.zig");
const launch = @import("launch.zig");
const provider_module = @import("provider.zig");
const Provider = provider_module.Provider;
const Scratch = provider_module.Scratch;

const name = @import("root.zig").name;

/// The agent's sessions, in its order, reading session/list pages until
/// offset and limit are covered. `opts.query` keeps the sessions whose
/// title contains it, ignoring case, before offset and limit apply.
pub fn listSessions(ptr: *anyopaque, a: Allocator, opts: types.ListSessionsOptions, diag: ?*Diagnostics) Error![]const types.SessionSummary {
    if (opts.archived) return errors.unsupported(diag, name, "listing archived sessions");
    const s = try Scratch.start(Provider.of(ptr), opts.cwd, diag);
    defer s.deinit();
    try requireList(s, diag);
    const Collect = struct {
        a: Allocator,
        opts: types.ListSessionsOptions,
        out: std.ArrayList(types.SessionSummary) = .empty,
        /// Matching sessions, counted towards the offset.
        matched: usize = 0,

        fn visit(c: *@This(), session: JsonView) Error!bool {
            const summary: types.SessionSummary = .{
                .id = session.str("sessionId"),
                .harness = name,
                .title = session.str("title"),
                .cwd = session.str("cwd"),
                .updated_at_ms = kit.parseTimeMs(session.str("updatedAt")),
                .raw = try session.raw(c.a),
            };
            if (summary.id.len == 0 or !kit.matchesQuery(summary, c.opts.query)) return true;
            c.matched += 1;
            if (c.matched <= c.opts.offset) return true;
            try c.out.append(c.a, summary);
            return c.opts.limit == 0 or c.out.items.len < c.opts.limit;
        }
    };
    var collect: Collect = .{ .a = a, .opts = opts };
    try eachSession(s, a, if (opts.cwd.len > 0) s.cwd else "", &collect, Collect.visit, diag);
    return collect.out.items;
}

/// Deletes a stored session with session/delete. `opts.cwd` is where the
/// agent runs.
pub fn deleteSession(ptr: *anyopaque, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error!void {
    const provider = Provider.of(ptr);
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try Scratch.start(provider, opts.cwd, diag);
    defer s.deinit();
    if (!s.agent.caps.delete_session) return errors.unsupported(diag, name, "deleting sessions (the agent offers no session/delete)");
    var params: ObjectBuilder = .init(a);
    try params.str("sessionId", session_id);
    _ = try sessionCall(s, a, "session/delete", try params.toRaw(), diag);
}

/// The items of a stored session, as a live session would have built
/// them: the agent replays the history (v1 session/load, v2 session/resume
/// from the start) and the translator turns it into items. An empty
/// `opts.cwd` is looked up with session/list when the agent offers it,
/// else the replay runs in a temporary directory.
pub fn readHistory(ptr: *anyopaque, a: Allocator, session_id: []const u8, opts: types.ReadHistoryOptions, diag: ?*Diagnostics) Error![]const types.Item {
    if (opts.subagent_id.len > 0) return errors.unsupported(diag, name, "subagent transcripts");
    const provider = Provider.of(ptr);
    const s = try Scratch.start(provider, opts.cwd, diag);
    defer s.deinit();
    const cwd = if (opts.cwd.len > 0 or !s.agent.caps.list_sessions) s.cwd else try storedCwd(s, a, session_id, diag) orelse s.cwd;
    const setup = try encode.sessionParams(a, s.agent, .{ .cwd = cwd }, .{ .kind = .replay, .session_id = session_id }, null, diag);

    var replay: Replay = .init(provider.env.gpa, s.agent.generation);
    defer replay.deinit();
    s.setUpdates(.{ .context = &replay, .run = Replay.onUpdate });
    // The reader hands over every update before the answer that follows
    // them, so the replay is complete once the call returns.
    const answer = sessionCall(s, a, setup.method, setup.params, diag);
    s.setUpdates(null);
    _ = try answer;
    const items = try replay.finish(a);
    return kit.lastPage(types.Item, items, opts.limit, opts.offset);
}

fn requireList(s: *Scratch, diag: ?*Diagnostics) Error!void {
    if (!s.agent.caps.list_sessions) return errors.unsupported(diag, name, "listing sessions (the agent offers no session/list)");
}

/// A request naming a stored session; the agent's "not found" becomes
/// `session_not_found`.
fn sessionCall(s: *Scratch, a: Allocator, method: []const u8, params: agent.json.RawJson, diag: ?*Diagnostics) Error!agent.json.RawJson {
    var call_diag: Diagnostics = .{};
    return s.rpc(a, method, params, &call_diag) catch |e| {
        var info = Diagnostics.of(&call_diag, e);
        if (info.rpc_code == launch.not_found_code) info.kind = .session_not_found;
        return errors.failWith(diag, info);
    };
}

/// The directory session/list reports for `session_id`, or null.
fn storedCwd(s: *Scratch, a: Allocator, session_id: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
    const Find = struct {
        id: []const u8,
        cwd: ?[]const u8 = null,

        fn visit(f: *@This(), session: JsonView) Error!bool {
            if (!std.mem.eql(u8, session.str("sessionId"), f.id)) return true;
            const cwd = session.str("cwd");
            if (cwd.len > 0) f.cwd = cwd;
            return false;
        }
    };
    var find: Find = .{ .id = session_id };
    try eachSession(s, a, "", &find, Find.visit, diag);
    return find.cwd;
}

/// Pages session/list (in `cwd` when set) until `visit` returns false or
/// the last page.
fn eachSession(s: *Scratch, a: Allocator, cwd: []const u8, context: anytype, comptime visit: fn (@TypeOf(context), JsonView) Error!bool, diag: ?*Diagnostics) Error!void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var cursor: []const u8 = "";
    while (true) {
        var params: ObjectBuilder = .init(a);
        try params.strIf("cwd", cwd);
        try params.strIf("cursor", cursor);
        const result = try s.rpcJson(a, "session/list", try params.toRaw(), diag);
        for (result.get("sessions").items()) |v| if (!try visit(context, JsonView.of(v))) return;
        cursor = result.str("nextCursor");
        if (cursor.len == 0) return;
        // A cursor the agent already returned would page forever.
        if ((try seen.getOrPut(a, cursor)).found_existing) return errors.fail(diag, .protocol, "acp: session/list repeated the page cursor {s}", .{cursor});
    }
}

/// Folds a replayed history into items with the runtime's `LiveItems`, so
/// they match a live turn's. Session-level payloads, such as
/// `session_updated`, are ignored. Updates arrive under the scratch lock,
/// and `finish` runs after `setUpdates(null)`, so no lock of its own is
/// needed.
const Replay = struct {
    gpa: Allocator,
    gen: model.Generation,
    translator: translate.TranslateState,
    items: kit.LiveItems = .{},
    /// A v2 replay_complete arrived; later updates are not history.
    complete: bool = false,
    /// An update was lost to a failed allocation.
    lost: bool = false,

    fn init(gpa: Allocator, gen: model.Generation) Replay {
        return .{ .gpa = gpa, .gen = gen, .translator = .init(gpa, gen) };
    }

    fn deinit(r: *Replay) void {
        r.translator.deinit();
        r.items.deinit(r.gpa);
    }

    fn onUpdate(context: *anyopaque, a: Allocator, params: JsonView) void {
        const r: *Replay = @ptrCast(@alignCast(context));
        r.update(a, params) catch {
            log.err("acp: out of memory: a replayed update was lost", .{});
            r.lost = true;
        };
    }

    fn update(r: *Replay, a: Allocator, params: JsonView) Allocator.Error!void {
        if (r.complete) return;
        var diag: Diagnostics = .{};
        const u = decode.update(a, r.gen, params, &diag) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return log.warn("acp: ignoring a replayed session/update: {s}", .{Diagnostics.of(&diag, e).message}),
        };
        if (u == .replay_complete) {
            r.complete = true;
            return;
        }
        const raw = try params.get("update").raw(a);
        try r.fold(try translate.apply(a, &r.translator, u, raw));
    }

    /// Ends the replay as a completed turn ends and copies the items into
    /// `a`, in the order they started.
    fn finish(r: *Replay, a: Allocator) Error![]const types.Item {
        if (r.lost) return error.OutOfMemory;
        try r.fold(try translate.endTurn(a, &r.translator, .completed));
        return r.items.snapshot(a);
    }

    fn fold(r: *Replay, payloads: []const Payload) Allocator.Error!void {
        for (payloads) |p| {
            const ev: types.Event = .{ .payload = p };
            try r.items.applyOrFail(r.gpa, &ev);
        }
    }
};
