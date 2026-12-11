//! An in-process scripted provider for tests and demos, and the smallest
//! complete provider implementation. Each turn streams its prompt back. A
//! prompt containing "permission" first asks for permission to run a tool;
//! one containing "tool:<name>" calls that host tool and replies with its
//! result. One containing "dialog" or "native" sends a `native_request`
//! ("request_user_dialog" like Claude's dialogs, or "fake/ping") and replies
//! with the answer; one containing "task" runs a background task for the
//! turn; one containing "fail" ends the turn failed. One containing
//! "notice" sends a notice with data, "hook" a hook run, and "image" a tool
//! call with an image file ID. Steered input is taken in at the next
//! streamed word, except input containing "drop", which waits for the
//! turn's end and is dropped when the turn is interrupted.
//! Compaction waits until the session call "finish_compaction"; the call
//! "echo" returns its params. Rewinding continues under a new session ID.
//! `setGoal` sends `goal_updated`.
//!
//! The provider keeps the sessions it started (not ephemeral ones) as its
//! stored sessions, which can be listed, archived, and deleted. Its call
//! "echo" returns the params and "cwd" the call's directory. `login`
//! always asks for a code: `finishLogin` with "ok" signs in, any other code
//! fails; both end with `auth_updated` on the provider's event stream, as
//! do `cancelLogin` and `logout`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("../root.zig");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const fake_session = @import("fake/session.zig");
const Session = agent.Session;
const StartOptions = agent.StartOptions;
const Env = agent.Env;
const Diagnostics = agent.Diagnostics;
const RawJson = agent.json.RawJson;

pub const name = "fake";

pub const Options = struct {
    /// Delay between streamed words, in milliseconds.
    delay_ms: i64 = 0,
};

const capabilities: types.Capabilities = .{
    .streaming = true,
    .steer = true,
    .queue = true,
    .permission_prompt = true,
    .host_tools = true,
    .permission_modes = &.{ types.permission_mode.default, types.permission_mode.bypass },
    .tasks = true,
    .goals = true,
    .rewind_changes_session_id = true,
    .native_requests = true,
};

const provider_vtable: kit.ProviderVTable = .{
    .name = name,
    .capabilities = capabilities,
    .session = &fake_session.FakeSession.vtable,
    .start = start,
    .deinit = deinit,
    .check = check,
    .list_models = listModels,
    .list_sessions = listSessions,
    .delete_session = deleteSession,
    .set_session_archived = setSessionArchived,
    .call = call,
    .rate_limits = rateLimits,
    .next_event = nextEvent,
    .login = login,
    .finish_login = finishLogin,
    .cancel_login = cancelLogin,
    .logout = logout,
};

const Stored = kit.Owned(types.SessionSummary);

const Provider = struct {
    env: Env,
    options: Options,
    events: kit.ProviderEvents,
    mutex: std.Io.Mutex = .init,
    /// Sessions started, oldest first.
    stored: std.ArrayList(*Stored) = .empty,
    /// Sign-ins waiting for `finishLogin` or `cancelLogin`.
    logins: std.ArrayList(agent.Id) = .empty,
    next_login: u32 = 1,
    signed_in: bool = true,

    fn of(ptr: *anyopaque) *Provider {
        return @ptrCast(@alignCast(ptr));
    }

    /// The stored session `id`. Call with `mutex` held.
    fn findLocked(p: *Provider, id: []const u8) ?usize {
        for (p.stored.items, 0..) |st, i| if (std.mem.eql(u8, st.value.id, id)) return i;
        return null;
    }

    /// Takes sign-in `id` off the pending list; whether it was there.
    fn takeLogin(p: *Provider, id: []const u8) bool {
        const io = p.env.io;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        const i = kit.indexOfId(p.logins.items, id) orelse return false;
        _ = p.logins.swapRemove(i);
        return true;
    }

    fn auth(p: *Provider) types.AuthStatus {
        const io = p.env.io;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        return .{ .authenticated = p.signed_in, .method = if (p.signed_in) "none" else "" };
    }
};

pub fn create(env: Env, options: Options) !agent.Provider {
    const p = try env.gpa.create(Provider);
    p.* = .{ .env = env, .options = options, .events = .init(env, name) };
    return .{ .ptr = p, .vtable = &provider_vtable };
}

fn deinit(ptr: *anyopaque) void {
    const p = Provider.of(ptr);
    const gpa = p.env.gpa;
    p.events.close();
    p.events.deinit();
    for (p.stored.items) |st| st.destroy(gpa);
    p.stored.deinit(gpa);
    p.logins.deinit(gpa);
    gpa.destroy(p);
}

fn start(ptr: *anyopaque, opts: StartOptions, diag: ?*Diagnostics) errors.Error!*Session {
    try kit.requireForkId(opts.config, diag);
    const p = Provider.of(ptr);
    const generated = p.env.uuid();
    const resumed = opts.config.resume_id.len > 0;
    const id = if (resumed) opts.config.resume_id else generated.slice();
    if (!opts.config.ephemeral) try remember(p, opts.config, id);
    const caps = kit.deriveCapabilities(capabilities, &fake_session.FakeSession.vtable, &provider_vtable);
    return fake_session.create(p.env, p.options, caps, opts, id, resumed);
}

/// Adds session `id` to the stored sessions, or marks it updated.
fn remember(p: *Provider, cfg: types.Config, id: []const u8) errors.Error!void {
    const io = p.env.io;
    const now = p.env.nowMs();
    p.mutex.lockUncancelable(io);
    defer p.mutex.unlock(io);
    if (p.findLocked(id)) |i| {
        p.stored.items[i].value.updated_at_ms = now;
        return;
    }
    const st = try Stored.create(p.env.gpa, .{ .id = id, .harness = name, .title = cfg.title, .cwd = cfg.cwd, .created_at_ms = now, .updated_at_ms = now });
    p.stored.append(p.env.gpa, st) catch |e| {
        st.destroy(p.env.gpa);
        return e;
    };
}

fn check(ptr: *anyopaque, _: Allocator, _: ?*Diagnostics) errors.Error!types.ProviderStatus {
    return .{ .installed = true, .version = "1.0.0", .auth = Provider.of(ptr).auth() };
}

/// One model; its `raw` holds the `cwd` it was listed for.
fn listModels(_: *anyopaque, a: Allocator, opts: types.ListModelsOptions, _: ?*Diagnostics) errors.Error![]const types.Model {
    const out = try a.alloc(types.Model, 1);
    out[0] = .{ .id = "echo", .display_name = "Echo", .description = "Streams the prompt back", .is_default = true, .raw = try RawJson.encode(a, .{ .cwd = opts.cwd }) };
    return out;
}

/// The stored sessions newest first, filtered by `archived`, `cwd`, and
/// `query` (a case-insensitive part of the ID, title, or cwd).
fn listSessions(ptr: *anyopaque, a: Allocator, opts: types.ListSessionsOptions, _: ?*Diagnostics) errors.Error![]const types.SessionSummary {
    const p = Provider.of(ptr);
    const io = p.env.io;
    p.mutex.lockUncancelable(io);
    defer p.mutex.unlock(io);
    var out: std.ArrayList(types.SessionSummary) = .empty;
    var skipped: u32 = 0;
    var i = p.stored.items.len;
    while (i > 0) {
        i -= 1;
        if (opts.limit > 0 and out.items.len >= opts.limit) break;
        const sum = p.stored.items[i].value;
        if (sum.archived != opts.archived) continue;
        if (opts.cwd.len > 0 and !std.mem.eql(u8, sum.cwd, opts.cwd)) continue;
        if (opts.query.len > 0 and !matches(sum, opts.query)) continue;
        if (skipped < opts.offset) {
            skipped += 1;
            continue;
        }
        try out.append(a, try kit.clone(types.SessionSummary, a, sum));
    }
    return out.toOwnedSlice(a);
}

fn matches(sum: types.SessionSummary, query: []const u8) bool {
    for ([_][]const u8{ sum.id, sum.title, sum.cwd }) |field| {
        if (std.ascii.findIgnoreCase(field, query) != null) return true;
    }
    return false;
}

fn deleteSession(ptr: *anyopaque, session_id: []const u8, _: types.StoredSessionOptions, diag: ?*Diagnostics) errors.Error!void {
    const p = Provider.of(ptr);
    const io = p.env.io;
    p.mutex.lockUncancelable(io);
    defer p.mutex.unlock(io);
    const i = p.findLocked(session_id) orelse return errors.fail(diag, .session_not_found, "fake: no stored session {s}", .{session_id});
    p.stored.orderedRemove(i).destroy(p.env.gpa);
}

fn setSessionArchived(ptr: *anyopaque, session_id: []const u8, _: types.StoredSessionOptions, archived: bool, diag: ?*Diagnostics) errors.Error!void {
    const p = Provider.of(ptr);
    const io = p.env.io;
    p.mutex.lockUncancelable(io);
    defer p.mutex.unlock(io);
    const i = p.findLocked(session_id) orelse return errors.fail(diag, .session_not_found, "fake: no stored session {s}", .{session_id});
    p.stored.items[i].value.archived = archived;
}

fn call(_: *anyopaque, a: Allocator, method: []const u8, params: ?RawJson, opts: types.CallOptions, diag: ?*Diagnostics) errors.Error!?RawJson {
    if (std.mem.eql(u8, method, "echo")) return if (params) |raw| .of(try a.dupe(u8, raw.bytes)) else null;
    if (std.mem.eql(u8, method, "cwd")) return try RawJson.encode(a, opts.cwd);
    return errors.unsupported(diag, name, method);
}

fn rateLimits(_: *anyopaque, a: Allocator, _: types.CallOptions, _: ?*Diagnostics) errors.Error![]const types.RateLimit {
    return rateLimitsIn(a);
}

/// The fake account's usage windows, allocated from `a`.
pub fn rateLimitsIn(a: Allocator) Allocator.Error![]const types.RateLimit {
    return a.dupe(types.RateLimit, &.{.{ .name = "five_hour", .used_percent = 25, .window_ms = 5 * std.time.ms_per_hour }});
}

fn nextEvent(ptr: *anyopaque, timeout: std.Io.Timeout) agent.NextEventError!*agent.OwnedEvent {
    return Provider.of(ptr).events.next(timeout);
}

fn login(ptr: *anyopaque, a: Allocator, _: types.LoginOptions, _: ?*Diagnostics) errors.Error!types.LoginStart {
    const p = Provider.of(ptr);
    const io = p.env.io;
    p.mutex.lockUncancelable(io);
    defer p.mutex.unlock(io);
    const id = try std.fmt.allocPrint(a, "login-{d}", .{p.next_login});
    p.next_login += 1;
    try p.logins.append(p.env.gpa, .of(id));
    return .{ .login_id = id, .url = "https://fake.invalid/login", .needs_code = true };
}

fn finishLogin(ptr: *anyopaque, login_id: []const u8, code: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const p = Provider.of(ptr);
    if (!p.takeLogin(login_id)) return errors.fail(diag, .not_found, "fake: no sign-in {s}", .{login_id});
    const ok = std.mem.eql(u8, code, "ok");
    if (ok) {
        p.mutex.lockUncancelable(p.env.io);
        p.signed_in = true;
        p.mutex.unlock(p.env.io);
    }
    p.events.push(.{ .auth_updated = .{ .login_id = login_id, .ok = ok, .@"error" = if (ok) "" else "fake: wrong code", .auth = p.auth() } });
}

fn cancelLogin(ptr: *anyopaque, login_id: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const p = Provider.of(ptr);
    if (!p.takeLogin(login_id)) return errors.fail(diag, .not_found, "fake: no sign-in {s}", .{login_id});
    p.events.push(.{ .auth_updated = .{ .login_id = login_id, .@"error" = "cancelled", .auth = p.auth() } });
}

fn logout(ptr: *anyopaque, _: ?*Diagnostics) errors.Error!void {
    const p = Provider.of(ptr);
    p.mutex.lockUncancelable(p.env.io);
    p.signed_in = false;
    p.mutex.unlock(p.env.io);
    p.events.push(.{ .auth_updated = .{ .ok = true, .auth = p.auth() } });
}

test {
    _ = @import("fake/tests.zig");
}
