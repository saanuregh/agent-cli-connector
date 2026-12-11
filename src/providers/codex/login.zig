//! Sign-in and the provider event stream of the Codex provider. The
//! notifications of the shared app-server, and of the short-lived one a
//! sign-in keeps running until it ends, that name no thread reach the
//! provider stream: account/rateLimits/updated as `rate_limit_updated`,
//! account/updated and account/login/completed as `auth_updated`, and the
//! others as native events.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const provider_module = @import("provider.zig");
const client_module = @import("client.zig");
const Client = client_module.Client;
const Provider = provider_module.Provider;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = agent.types;
const providerkit = agent.providerkit;
const errors = providerkit.errors;
const JsonView = agent.json.JsonView;
const ObjectBuilder = agent.json.ObjectBuilder;
const Id = agent.Id;
const IdMap = providerkit.IdMap;
const Diagnostics = agent.Diagnostics;
const Error = errors.Error;
const eql = providerkit.eql;
const log = std.log.scoped(.agent);

/// Bounds the remembered sign-ins whose end was reported out of order.
const max_ended = 16;

/// The sign-ins in progress. Guarded by its own lock, which the reader
/// task takes: the provider lock is held while an app-server starts.
pub const Logins = struct {
    mutex: Io.Mutex = .init,
    /// The short-lived app-server of the sign-ins in progress, when the
    /// provider has no shared one.
    client: ?*Client = null,
    pending: IdMap(void) = .empty,
    /// `login` calls whose sign-in is not recorded yet.
    starting: u32 = 0,
    /// Sign-ins whose `auth_updated` was pushed while they were not
    /// pending: completed before `login` recorded them, or cancelled.
    ended: std.ArrayList(Id) = .empty,
    /// Stops the app-server of finished sign-ins off the reader task.
    tasks: providerkit.runtime.TaskScope = .{},
};

/// Stops the app-server of the sign-ins in progress and waits for the
/// tasks of finished ones. Call once the event stream closed and the
/// shared app-server, if any, stopped.
pub fn deinit(provider: *Provider) void {
    const logins = &provider.logins;
    const io = provider.env.io;
    // Taken first so no release task stops it too; stopped before the
    // state its reader uses is freed.
    logins.mutex.lockUncancelable(io);
    const own = logins.client;
    logins.client = null;
    logins.mutex.unlock(io);
    if (own) |client| client.close();
    logins.tasks.join(io);
    if (own) |client| client.release();
    logins.pending.deinit(provider.env.gpa);
    logins.ended.deinit(provider.env.gpa);
}

/// The listener that turns an app-server's thread-less notifications into
/// provider events.
pub fn listener(provider: *Provider) client_module.Listener {
    return .{ .context = provider, .run = onNotification };
}

const Notification = enum { @"account/rateLimits/updated", @"account/updated", @"account/login/completed" };

fn onNotification(context: *anyopaque, a: Allocator, method: []const u8, params: JsonView) void {
    const provider: *Provider = @ptrCast(@alignCast(context));
    const events = &provider.events;
    const known = std.meta.stringToEnum(Notification, method) orelse {
        events.push(.{ .native = .{ .name = method, .data = params.raw(a) catch null } });
        return;
    };
    switch (known) {
        .@"account/rateLimits/updated" => {
            const snapshot = params.get("rateLimits");
            const id = decode.limitId(snapshot);
            const limits = decode.rateLimits(a, snapshot, id) catch return log.err("codex: reporting rate limits failed: out of memory", .{});
            events.push(.{ .rate_limit_updated = .{ .limits = limits, .limit_id = id } });
        },
        .@"account/updated" => {
            const mode = params.str("authMode");
            events.push(.{ .auth_updated = .{ .ok = true, .auth = .{
                .authenticated = mode.len > 0,
                .method = mode,
                .plan = params.str("planType"),
                .raw = params.raw(a) catch null,
            } } });
        },
        .@"account/login/completed" => loginCompleted(provider, params),
    }
}

/// Reports a finished sign-in unless `cancelLogin` already did, and stops
/// the short-lived app-server once no sign-in is left.
fn loginCompleted(provider: *Provider, params: JsonView) void {
    const logins = &provider.logins;
    const io = provider.env.io;
    const id = params.str("loginId");
    var report = true;
    logins.mutex.lockUncancelable(io);
    if (id.len > 0) {
        if (providerkit.indexOfId(logins.ended.items, id)) |i| {
            _ = logins.ended.swapRemove(i);
            report = false;
        } else if (!logins.pending.orderedRemove(.of(id))) rememberEndedLocked(provider, id);
    }
    const idle = logins.pending.count() == 0 and logins.client != null;
    logins.mutex.unlock(io);
    if (report) provider.events.push(.{ .auth_updated = .{ .login_id = id, .ok = params.flag("success"), .@"error" = params.str("error") } });
    // The reader task cannot stop its own app-server. Without a task the
    // app-server stays for the next sign-in, or until deinit.
    if (idle) logins.tasks.concurrent(io, releaseIdle, .{provider}) catch
        log.debug("codex: cannot start a task to stop the sign-in app-server", .{});
}

fn rememberEndedLocked(provider: *Provider, id: []const u8) void {
    const ended = &provider.logins.ended;
    if (ended.items.len >= max_ended) _ = ended.orderedRemove(0);
    ended.append(provider.env.gpa, .of(id)) catch log.err("codex: remembering a finished sign-in failed: out of memory", .{});
}

/// Stops the short-lived sign-in app-server when no sign-in is left or
/// starting.
fn releaseIdle(provider: *Provider) void {
    const logins = &provider.logins;
    logins.mutex.lockUncancelable(provider.env.io);
    var idle: ?*Client = null;
    if (logins.pending.count() == 0 and logins.starting == 0) {
        idle = logins.client;
        logins.client = null;
    }
    logins.mutex.unlock(provider.env.io);
    if (idle) |client| client.release();
}

/// The app-server for a sign-in, with a reference for the caller: the
/// shared one, or a short-lived one that stays while sign-ins are pending.
fn loginClient(provider: *Provider, diag: ?*Diagnostics) Error!*Client {
    if (provider.opts.shared_server) return provider_module.sharedClient(provider, diag);
    const logins = &provider.logins;
    const io = provider.env.io;
    logins.mutex.lockUncancelable(io);
    if (logins.client) |client| if (!client.hasEnded()) {
        client.retain();
        logins.mutex.unlock(io);
        return client;
    };
    logins.mutex.unlock(io);
    // Started without the lock, which the new app-server's reader takes.
    const started = try Client.start(provider.env, provider.opts, .{ .listener = listener(provider) }, diag);
    logins.mutex.lockUncancelable(io);
    defer logins.mutex.unlock(io);
    const ended = if (logins.client) |client| client.hasEnded() else true;
    if (!ended) {
        // Another sign-in installed one meanwhile.
        const client = logins.client.?;
        client.retain();
        started.release();
        return client;
    }
    if (logins.client) |old| old.release();
    logins.client = started;
    started.retain();
    return started;
}

/// The account/login/start params for `opts`.
fn loginParams(a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) Error!std.json.Value {
    if (opts.paste_code) return errors.fail(diag, .unsupported, "codex: sign-in has no code to paste back; use method \"chatgptDeviceCode\"", .{});
    var params: ObjectBuilder = .init(a);
    const method = providerkit.firstOf(&.{ opts.method, "chatgpt" });
    if (eql(method, "chatgpt") or eql(method, "chatgptDeviceCode")) {
        try params.str("type", method);
    } else if (eql(method, "apiKey") or eql(method, "api_key")) {
        if (opts.api_key.len == 0) return errors.fail(diag, .invalid_params, "codex: sign-in with an API key needs api_key", .{});
        try params.str("type", "apiKey");
        try params.str("apiKey", opts.api_key);
    } else {
        return errors.fail(diag, .invalid_params, "codex: unknown sign-in method \"{s}\"; use chatgpt, chatgptDeviceCode, or apiKey", .{method});
    }
    return params.value();
}

/// Starts a sign-in with account/login/start: "chatgpt" (the default)
/// returns the page to open, "chatgptDeviceCode" also the code to enter
/// there, and they end with account/login/completed. "apiKey" ends at
/// once. Every sign-in ends with `auth_updated` on the provider stream.
pub fn login(ptr: *anyopaque, a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) Error!types.LoginStart {
    const provider = provider_module.of(ptr);
    const params = try loginParams(a, opts, diag);
    const api_key = opts.api_key.len > 0 and eql(params.object.get("type").?.string, "apiKey");
    const logins = &provider.logins;
    const io = provider.env.io;
    logins.mutex.lockUncancelable(io);
    logins.starting += 1;
    logins.mutex.unlock(io);
    defer {
        logins.mutex.lockUncancelable(io);
        logins.starting -= 1;
        logins.mutex.unlock(io);
        releaseIdle(provider);
    }
    const client = try loginClient(provider, diag);
    defer client.release();
    var call_diag: Diagnostics = .{};
    const response = client.callJson(a, "account/login/start", params, .{}, &call_diag) catch |e| {
        var failure = Diagnostics.of(&call_diag, e);
        // The request carried the key, so nothing Codex said about it is
        // kept.
        if (api_key and failure.kind == .protocol) {
            failure.message = "codex: account/login/start refused the API key";
            failure.data = null;
        } else failure.message = try std.fmt.allocPrint(a, "codex: account/login/start: {s}", .{failure.message});
        return errors.failWith(diag, failure);
    };
    const id = response.str("loginId");
    if (id.len > 0) {
        logins.mutex.lockUncancelable(io);
        defer logins.mutex.unlock(io);
        // Codex may report the end before its answer to the start.
        if (providerkit.indexOfId(logins.ended.items, id)) |i| {
            _ = logins.ended.swapRemove(i);
        } else try logins.pending.put(provider.env.gpa, .of(id), {});
    }
    if (eql(response.str("type"), "apiKey") and !provider.opts.shared_server) {
        // The short-lived app-server is gone before it could report it.
        provider.events.push(.{ .auth_updated = .{ .ok = true, .auth = .{ .authenticated = true, .method = "apikey" } } });
    }
    return .{
        .login_id = id,
        .url = providerkit.firstOf(&.{ response.str("authUrl"), response.str("verificationUrl") }),
        .user_code = response.str("userCode"),
    };
}

/// Abandons sign-in `login_id` with account/login/cancel; it ends with
/// `auth_updated` and the error "cancelled".
pub fn cancelLogin(ptr: *anyopaque, login_id: []const u8, diag: ?*Diagnostics) Error!void {
    const provider = provider_module.of(ptr);
    const logins = &provider.logins;
    const io = provider.env.io;
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    logins.mutex.lockUncancelable(io);
    const own = logins.client;
    if (own) |client| client.retain();
    logins.mutex.unlock(io);
    const client = own orelse if (provider.opts.shared_server)
        try provider_module.sharedClient(provider, diag)
    else
        return errors.fail(diag, .not_found, "codex: no sign-in {s} in progress", .{login_id});
    defer client.release();
    const response = try client.callJson(a, "account/login/cancel", try agent.json.toValue(a, .{ .loginId = login_id }), .{}, diag);
    logins.mutex.lockUncancelable(io);
    const pending = logins.pending.orderedRemove(.of(login_id));
    if (pending) rememberEndedLocked(provider, login_id);
    logins.mutex.unlock(io);
    releaseIdle(provider);
    if (eql(response.str("status"), "notFound") and !pending) return errors.fail(diag, .not_found, "codex: no sign-in {s} in progress", .{login_id});
    if (pending) provider.events.push(.{ .auth_updated = .{ .login_id = login_id, .@"error" = "cancelled" } });
}

/// Signs out with account/logout.
pub fn logout(ptr: *anyopaque, diag: ?*Diagnostics) Error!void {
    const provider = provider_module.of(ptr);
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const client = try provider_module.acquire(provider, diag);
    defer client.release();
    _ = try client.call(arena.allocator(), "account/logout", null, .{}, diag);
    // The shared app-server reports it with account/updated; a short-lived
    // one is gone before it could.
    if (!provider.opts.shared_server) provider.events.push(.{ .auth_updated = .{ .ok = true, .auth = .{} } });
}
