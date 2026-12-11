//! Sign-in and sign-out of the Claude provider, outside the stream-json
//! protocol: `claude auth login --claudeai|--console` and `claude auth
//! logout`, as t3code runs them. Four limits keep it narrow:
//!   - Only the sign-in link is read: the URL a BROWSER helper receives
//!     (Linux and macOS; the CLI's localhost callback finishes the sign-in)
//!     or, for `LoginOptions.paste_code` and on Windows, a stdout line
//!     starting with "https://" (BROWSER=true makes the CLI print it; the
//!     code the page shows goes to the CLI's stdin through `finishLogin`).
//!   - The link must arrive within the provider's startup timeout, else
//!     `login` fails with `protocol` and the CLI's stderr tail.
//!   - Success is the CLI's exit status, confirmed by the sign-in state a
//!     short-lived initialize handshake reports.
//!   - The outcome is an `auth_updated` event on the provider stream.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Diagnostics = agent.Diagnostics;
const Id = agent.Id;
const Process = kit.process.Process;
const eql = kit.eql;

const provider_mod = @import("provider.zig");
const Provider = provider_mod.Provider;
const launch = @import("launch.zig");
const name = @import("root.zig").name;

/// How often `login` looks for the sign-in link.
const poll_ms = 50;
/// Bounds a sign-in link and a pasted code, as t3code does.
const max_url_bytes = 16384;
const max_code_bytes = 4096;
/// Hosts a sign-in link may point at, with their subdomains.
const sign_in_hosts = [_][]const u8{ "claude.ai", "claude.com", "anthropic.com" };
/// The CLI's sign-in methods, by `LoginOptions.method`.
const methods = [_][]const u8{ "claudeai", "console" };

/// The sign-ins in progress.
pub const Logins = struct {
    mutex: Io.Mutex = .init,
    active: kit.IdMap(*Login) = .empty,
    /// One task per sign-in waits for its CLI to end.
    tasks: kit.runtime.TaskScope = .{},
};

/// One `claude auth login` run.
const Login = struct {
    provider: *Provider,
    id: Id,
    process: *Process = undefined,
    /// The private directory of the run: the BROWSER helper and the link it
    /// captured. gpa-owned.
    dir: []u8,
    /// The sign-in takes a pasted code.
    paste: bool,
    /// Set by the exit handler, by a cancel, and when a link is printed.
    wake: Io.Event = .unset,
    exited: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    code_sent: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    /// The link printed on stdout (gpa-owned), and how the CLI exited.
    printed_url: []u8 = &.{},
    exit_arena: std.heap.ArenaAllocator,
    exit_info: ?types.ErrorInfo = null,

    fn onLine(context: *anyopaque, line: []const u8) void {
        const l: *Login = @ptrCast(@alignCast(context));
        if (!l.paste) return;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "https://") or !isSignInUrl(trimmed)) return;
        const io = l.provider.env.io;
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        if (l.printed_url.len > 0) return;
        l.printed_url = l.provider.env.gpa.dupe(u8, trimmed) catch return;
        l.wake.set(io);
    }

    fn onExit(context: *anyopaque, err: ?types.ErrorInfo) void {
        const l: *Login = @ptrCast(@alignCast(context));
        const io = l.provider.env.io;
        l.mutex.lockUncancelable(io);
        if (err) |e| l.exit_info = kit.clone(types.ErrorInfo, l.exit_arena.allocator(), e) catch e;
        l.mutex.unlock(io);
        l.exited.store(true, .release);
        l.wake.set(io);
    }

    /// The link found so far, copied into `a`, or "".
    fn url(l: *Login, a: Allocator) Allocator.Error![]const u8 {
        if (l.paste) {
            const io = l.provider.env.io;
            l.mutex.lockUncancelable(io);
            defer l.mutex.unlock(io);
            return a.dupe(u8, l.printed_url);
        }
        const path = try std.fs.path.join(a, &.{ l.dir, "url" });
        const text = Io.Dir.cwd().readFileAlloc(l.provider.env.io, path, a, .limited(max_url_bytes + 2)) catch return "";
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        return if (isSignInUrl(trimmed)) trimmed else "";
    }

    /// Stops the CLI and frees the run. The exit handler has run after the
    /// stop.
    fn destroy(l: *Login) void {
        const gpa = l.provider.env.gpa;
        l.process.stop(l.provider.shutdownGraceMs());
        l.process.destroy();
        // Best-effort cleanup of the private directory.
        Io.Dir.cwd().deleteTree(l.provider.env.io, l.dir) catch {};
        gpa.free(l.dir);
        gpa.free(l.printed_url);
        l.exit_arena.deinit();
        gpa.destroy(l);
    }
};

/// Whether `text` is an https link to a Claude sign-in host, without
/// credentials or white space (t3code's claudeSignInUrl).
fn isSignInUrl(text: []const u8) bool {
    if (text.len > max_url_bytes or std.mem.indexOfAny(u8, text, " \t\r\n") != null) return false;
    const uri = std.Uri.parse(text) catch return false;
    if (!eql(uri.scheme, "https") or uri.user != null or uri.password != null) return false;
    const host_component = uri.host orelse return false;
    var buf: [256]u8 = undefined;
    const host = host_component.toRaw(&buf) catch return false;
    for (sign_in_hosts) |allowed| {
        if (std.ascii.eqlIgnoreCase(host, allowed)) return true;
        if (host.len > allowed.len and host[host.len - allowed.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - allowed.len ..], allowed)) return true;
    }
    return false;
}

/// Ends every sign-in and waits for their tasks. Call once the event stream
/// closed.
pub fn deinit(provider: *Provider) void {
    const io = provider.env.io;
    const logins = &provider.logins;
    logins.mutex.lockUncancelable(io);
    for (logins.active.values()) |l| {
        l.cancelled.store(true, .release);
        l.wake.set(io);
    }
    logins.mutex.unlock(io);
    logins.tasks.join(io);
    logins.active.deinit(provider.env.gpa);
}

/// `agent.providerkit.ProviderVTable.login`: starts `claude auth login`
/// and returns once it showed the sign-in link.
pub fn login(ptr: *anyopaque, a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) errors.Error!types.LoginStart {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const env = provider.env;
    const gpa = env.gpa;
    const io = env.io;
    const method = if (opts.method.len > 0) opts.method else methods[0];
    if (eql(method, "api_key")) return errors.unsupported(diag, name, "sign-in with an API key (set ANTHROPIC_API_KEY in the provider's env)");
    if (!kit.contains(&methods, method)) return errors.fail(diag, .invalid_params, "claude: unknown sign-in method \"{s}\" (use claudeai or console)", .{method});
    // Windows has no portable BROWSER helper.
    const paste = opts.paste_code or builtin.os.tag == .windows;

    const l = try gpa.create(Login);
    l.* = .{
        .provider = provider,
        .id = env.uuid(),
        .dir = &.{},
        .paste = paste,
        .exit_arena = .init(gpa),
    };
    var started = false;
    errdefer if (started) l.destroy() else {
        if (l.dir.len > 0) {
            // Best-effort cleanup of the private directory.
            Io.Dir.cwd().deleteTree(io, l.dir) catch {};
            gpa.free(l.dir);
        }
        l.exit_arena.deinit();
        gpa.destroy(l);
    };
    l.dir = try gpa.dupe(u8, try kit.tempDir(env, a, "agent-claude-login", diag));
    var process_env: types.StringMap = .{};
    if (provider.options.env) |extra| for (extra.map.keys(), extra.map.values()) |k, v| try process_env.map.put(a, k, v);
    if (paste) {
        // The CLI reads BROWSER=true as "no browser" and prints its link.
        try process_env.map.put(a, "BROWSER", "true");
    } else {
        const helper = try std.fs.path.join(a, &.{ l.dir, "browser" });
        const partial = try std.fs.path.join(a, &.{ l.dir, "url.partial" });
        const captured = try std.fs.path.join(a, &.{ l.dir, "url" });
        const script = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s\\n' \"$1\" > {s} && mv {s} {s}\n", .{ try shellQuote(a, partial), try shellQuote(a, partial), try shellQuote(a, captured) });
        const permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_file;
        Io.Dir.cwd().writeFile(io, .{ .sub_path = helper, .data = script, .flags = .{ .permissions = permissions } }) catch |e|
            return errors.fail(diag, .internal, "claude: sign-in: write the browser helper: {t}", .{e});
        try process_env.map.put(a, "BROWSER", helper);
    }
    l.process = try Process.start(env, .{
        .provider = name,
        .argv = &.{ provider.path(), "auth", "login", try std.fmt.allocPrint(a, "--{s}", .{method}) },
        .cwd = l.dir,
        .env = process_env,
        .unset_env = &launch.parent_session_env,
    }, .{ .context = l, .on_line = Login.onLine, .on_exit = Login.onExit }, diag);
    started = true;

    const link = try waitForUrl(l, a, provider.startupTimeoutMs(), diag);
    const login_id = try a.dupe(u8, l.id.slice());
    {
        provider.logins.mutex.lockUncancelable(io);
        defer provider.logins.mutex.unlock(io);
        try provider.logins.active.put(gpa, l.id, l);
        provider.logins.tasks.concurrent(io, watch, .{l}) catch {
            _ = provider.logins.active.swapRemove(l.id);
            return errors.fail(diag, .internal, "claude: sign-in: cannot start its task", .{});
        };
    }
    // `watch` owns `l` from here, so nothing below may fail and run the
    // errdefer.
    return .{ .login_id = login_id, .url = link, .needs_code = paste };
}

/// Waits for the sign-in link, the CLI's exit, or the timeout.
fn waitForUrl(l: *Login, a: Allocator, timeout_ms: i64, diag: ?*Diagnostics) errors.Error![]const u8 {
    const io = l.provider.env.io;
    var waited: i64 = 0;
    while (true) : (waited += poll_ms) {
        const link = try l.url(a);
        if (link.len > 0) return link;
        if (l.exited.load(.acquire)) return noUrl(l, a, "claude: sign-in: Claude Code stopped before it showed a sign-in link", diag);
        if (waited >= timeout_ms) return noUrl(l, a, "claude: sign-in: Claude Code showed no sign-in link in time", diag);
        l.wake.reset();
        l.wake.waitTimeout(io, (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } }).toDeadline(io)) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => return errors.fail(diag, .cancelled, "claude: sign-in was cancelled", .{}),
        };
    }
}

fn noUrl(l: *Login, a: Allocator, message: []const u8, diag: ?*Diagnostics) errors.Error {
    return errors.failWith(diag, .{
        .kind = .protocol,
        .code = "login_url_missing",
        .message = message,
        .stderr = try l.process.stderrTail(a),
    });
}

/// Waits for the CLI to end, or for a cancel, which stops it; then reports
/// the outcome as `auth_updated` and frees the run.
fn watch(l: *Login) void {
    const provider = l.provider;
    const io = provider.env.io;
    while (!l.exited.load(.acquire) and !l.cancelled.load(.acquire)) {
        l.wake.waitUncancelable(io);
        l.wake.reset();
    }
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cancelled = l.cancelled.load(.acquire) and !l.exited.load(.acquire);
    l.process.stop(provider.shutdownGraceMs());
    var event: @FieldType(types.Event.Payload, "auth_updated") = .{ .login_id = a.dupe(u8, l.id.slice()) catch "" };
    if (cancelled) {
        event.@"error" = "sign-in cancelled";
    } else if (l.exit_info) |info| {
        const stderr = std.mem.trim(u8, info.stderr, " \t\r\n");
        event.@"error" = std.fmt.allocPrint(a, "Claude Code could not finish sign-in ({s}){s}{s}", .{ info.message, if (stderr.len > 0) ": " else "", stderr }) catch info.message;
    } else {
        // The CLI may report success without a usable account.
        const status = provider_mod.check(provider, a, null) catch |e| types.ProviderStatus{ .@"error" = .{ .kind = errors.toKind(e), .message = "the sign-in check failed" } };
        event.auth = status.auth;
        event.ok = if (status.auth) |auth| auth.authenticated else false;
        if (!event.ok) event.@"error" = if (status.@"error") |e| e.message else "Claude Code did not report a signed-in account";
    }
    provider.events.push(.{ .auth_updated = event });
    provider.logins.mutex.lockUncancelable(io);
    _ = provider.logins.active.swapRemove(l.id);
    provider.logins.mutex.unlock(io);
    l.destroy();
}

/// `agent.providerkit.ProviderVTable.finish_login`: passes the code the
/// sign-in page showed to the CLI. An empty code cancels the sign-in.
pub fn finishLogin(ptr: *anyopaque, login_id: []const u8, code_in: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const io = provider.env.io;
    const code = std.mem.trim(u8, code_in, " \t\r\n");
    if (code.len == 0) return cancelLogin(ptr, login_id, diag);
    if (code.len > max_code_bytes or std.mem.indexOfAny(u8, code, " \t\r\n") != null)
        return errors.fail(diag, .invalid_params, "claude: paste the code the sign-in page shows", .{});
    provider.logins.mutex.lockUncancelable(io);
    defer provider.logins.mutex.unlock(io);
    const l = provider.logins.active.get(.of(login_id)) orelse return errors.fail(diag, .not_found, "claude: no sign-in {s} in progress", .{login_id});
    if (!l.paste) return errors.fail(diag, .invalid_params, "claude: sign-in {s} finishes in the browser; it takes no code", .{login_id});
    if (l.code_sent.swap(true, .acq_rel)) return errors.fail(diag, .invalid_params, "claude: a code was already sent for sign-in {s}; start sign-in again to retry", .{login_id});
    // The code is a secret: never logged.
    try l.process.writeLine(code, diag);
}

/// `agent.providerkit.ProviderVTable.cancel_login`: stops the CLI of the
/// sign-in; its `auth_updated` reports the cancel.
pub fn cancelLogin(ptr: *anyopaque, login_id: []const u8, diag: ?*Diagnostics) errors.Error!void {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    const io = provider.env.io;
    provider.logins.mutex.lockUncancelable(io);
    defer provider.logins.mutex.unlock(io);
    const l = provider.logins.active.get(.of(login_id)) orelse return errors.fail(diag, .not_found, "claude: no sign-in {s} in progress", .{login_id});
    l.cancelled.store(true, .release);
    l.wake.set(io);
}

/// `agent.providerkit.ProviderVTable.logout`: runs `claude auth logout`
/// and reports the sign-in state afterwards as `auth_updated`.
pub fn logout(ptr: *anyopaque, diag: ?*Diagnostics) errors.Error!void {
    const provider: *Provider = @ptrCast(@alignCast(ptr));
    var arena: std.heap.ArenaAllocator = .init(provider.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var run_diag: Diagnostics = .{};
    _ = kit.process.output(provider.env, a, &.{ provider.path(), "auth", "logout" }, provider.options.env, &run_diag) catch |e| {
        var info = Diagnostics.of(&run_diag, e);
        info.message = try std.fmt.allocPrint(a, "claude: sign-out: {s}", .{info.message});
        return errors.failWith(diag, info);
    };
    const status = provider_mod.check(provider, a, null) catch types.ProviderStatus{};
    provider.events.push(.{ .auth_updated = .{ .ok = true, .auth = status.auth } });
}

/// `value` quoted for /bin/sh.
fn shellQuote(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, a, value, "'", "'\"'\"'");
    return std.fmt.allocPrint(a, "'{s}'", .{escaped});
}

test isSignInUrl {
    try std.testing.expect(isSignInUrl("https://claude.ai/oauth/authorize?code=true"));
    try std.testing.expect(isSignInUrl("https://console.anthropic.com/oauth"));
    try std.testing.expect(!isSignInUrl("http://claude.ai/oauth"));
    try std.testing.expect(!isSignInUrl("https://user:pw@claude.ai/"));
    try std.testing.expect(!isSignInUrl("https://evilclaude.ai/"));
    try std.testing.expect(!isSignInUrl("https://claude.ai/a b"));
}
