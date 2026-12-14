//! Sign-in and sign-out. ACP returns no link: `login` asks a short-lived
//! agent to run its own sign-in (`authenticate` in v1, `auth/login` in v2),
//! returns at once, and reports the answer as `auth_updated` on the
//! provider stream. The library never signs in on its own.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;

const model = @import("model.zig");
const encode = @import("encode.zig");
const provider_module = @import("provider.zig");
const Provider = provider_module.Provider;
const Scratch = provider_module.Scratch;

const name = @import("root.zig").name;

/// The sign-ins in progress.
pub const Logins = struct {
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(*Login) = .empty,
    next_id: u32 = 1,
    /// The tasks that wait for each sign-in's answer.
    tasks: kit.runtime.TaskScope = .{},
};

/// One sign-in: its agent and the request it waits for.
const Login = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    scratch: *Scratch,
    request: model.Request,
    /// The pending list holds one reference and the task one, so whoever
    /// takes it off the list may stop its agent after unlocking.
    refs: std.atomic.Value(u8) = .init(2),

    fn unref(l: *Login, gpa: Allocator) void {
        if (l.refs.fetchSub(1, .acq_rel) != 1) return;
        l.scratch.deinit();
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// Stops the agents of the sign-ins in progress, without reporting them,
/// and waits for their tasks.
pub fn deinit(provider: *Provider) void {
    const logins = &provider.logins;
    const io = provider.env.io;
    const gpa = provider.env.gpa;
    logins.mutex.lockUncancelable(io);
    var taken = logins.pending;
    logins.pending = .empty;
    logins.mutex.unlock(io);
    for (taken.items) |l| {
        l.scratch.stop();
        l.unref(gpa);
    }
    taken.deinit(gpa);
    logins.tasks.join(io);
    logins.pending.deinit(gpa);
}

/// Starts sign-in method `opts.method`, or the agent's first method of
/// type `agent`. Methods the host must run (terminal), API keys, and
/// pasted codes fail with `unsupported`; an agent reads keys from its
/// environment (`Options.env`).
pub fn login(ptr: *anyopaque, a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) Error!types.LoginStart {
    if (opts.api_key.len > 0) return errors.unsupported(diag, name, "sign-in with an API key (set the agent's key in Options.env)");
    if (opts.paste_code) return errors.unsupported(diag, name, "sign-in with a pasted code");
    const provider = Provider.of(ptr);
    const gpa = provider.env.gpa;
    const io = provider.env.io;
    const scratch = try Scratch.start(provider, "", diag);
    const l = gpa.create(Login) catch |e| {
        scratch.deinit();
        return e;
    };
    l.* = .{ .arena = .init(gpa), .id = "", .scratch = scratch, .request = undefined };
    errdefer {
        l.arena.deinit();
        gpa.destroy(l);
        scratch.deinit();
    }
    const la = l.arena.allocator();
    l.request = try encode.loginRequest(la, scratch.agent, opts.method, diag);

    const logins = &provider.logins;
    logins.mutex.lockUncancelable(io);
    defer logins.mutex.unlock(io);
    l.id = try std.fmt.allocPrint(la, "acp-login-{d}", .{logins.next_id});
    // Everything that can fail comes first: once the task runs, it owns `l`.
    const login_id = try a.dupe(u8, l.id);
    errdefer a.free(login_id);
    try logins.pending.append(gpa, l);
    logins.tasks.concurrent(io, wait, .{ provider, l }) catch |e| {
        _ = logins.pending.pop();
        return errors.fail(diag, .internal, "acp: cannot start the sign-in task: {t}", .{e});
    };
    logins.next_id += 1;
    return .{ .login_id = login_id };
}

/// Waits for the agent's answer, reports it unless the sign-in was
/// cancelled, and stops the agent.
fn wait(provider: *Provider, l: *Login) void {
    const gpa = provider.env.gpa;
    defer l.unref(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{};
    const answer = l.scratch.rpc(arena.allocator(), l.request.method, l.request.params, &diag);
    if (!take(provider, l)) return;
    // The pending list's reference, now this task's.
    defer l.unref(gpa);
    if (answer) |_| {
        const method = JsonView.parseBytes(arena.allocator(), l.request.params.bytes).str("methodId");
        provider.events.push(.{ .auth_updated = .{ .login_id = l.id, .ok = true, .auth = .{ .authenticated = true, .method = method } } });
    } else |e| {
        provider.events.push(.{ .auth_updated = .{ .login_id = l.id, .@"error" = Diagnostics.of(&diag, e).message } });
    }
}

/// Removes `l` from the pending sign-ins; false when `cancelLogin` or
/// `deinit` took it first.
fn take(provider: *Provider, l: *Login) bool {
    const logins = &provider.logins;
    const io = provider.env.io;
    logins.mutex.lockUncancelable(io);
    defer logins.mutex.unlock(io);
    for (logins.pending.items, 0..) |p, i| if (p == l) {
        _ = logins.pending.swapRemove(i);
        return true;
    };
    return false;
}

/// Abandons sign-in `login_id`: stops its agent and reports
/// `auth_updated` with the error "cancelled".
pub fn cancelLogin(ptr: *anyopaque, login_id: []const u8, diag: ?*Diagnostics) Error!void {
    const provider = Provider.of(ptr);
    const logins = &provider.logins;
    const io = provider.env.io;
    const l = blk: {
        logins.mutex.lockUncancelable(io);
        defer logins.mutex.unlock(io);
        const i = for (logins.pending.items, 0..) |l, i| {
            if (std.mem.eql(u8, l.id, login_id)) break i;
        } else return errors.fail(diag, .not_found, "acp: no sign-in {s} in progress", .{login_id});
        break :blk logins.pending.swapRemove(i);
    };
    // Stopped outside the lock, which other sign-ins need meanwhile; the
    // list's reference keeps `l` alive until then.
    l.scratch.stop();
    l.unref(provider.env.gpa);
    provider.events.push(.{ .auth_updated = .{ .login_id = login_id, .@"error" = "cancelled" } });
}

/// Signs out with `logout` (v1, when offered) or `auth/logout` (v2, when
/// the agent has sign-in methods).
pub fn logout(ptr: *anyopaque, diag: ?*Diagnostics) Error!void {
    const provider = Provider.of(ptr);
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const s = try Scratch.start(provider, "", diag);
    defer s.deinit();
    const request = try encode.logoutRequest(s.agent, diag);
    _ = try s.rpc(arena.allocator(), request.method, request.params, diag);
    provider.events.push(.{ .auth_updated = .{ .ok = true, .auth = .{} } });
}
