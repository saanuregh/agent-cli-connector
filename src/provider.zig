//! The provider interface: a `Provider` is one configured harness. It
//! starts `Session`s and does the work that needs no session: checking the
//! installation, models, stored sessions, native calls, rate limits,
//! sign-in, and its own event stream.
//!
//! `ProviderVTable` is public through `providerkit`, not through the host
//! namespace.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const errors = @import("errors.zig");
const runtime = @import("runtime.zig");
const session = @import("session.zig");
const providerkit = @import("providerkit.zig");
const RawJson = @import("json.zig").RawJson;

const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const Session = session.Session;
const StartOptions = session.StartOptions;
const SessionVTable = session.SessionVTable;
const OwnedEvent = runtime.OwnedEvent;
const NextEventError = runtime.NextEventError;

/// A harness integration. Create one with a provider's `create`, such as
/// `agent.claude.create(env, .{})`. Free it after its sessions.
pub const Provider = struct {
    ptr: *anyopaque,
    vtable: *const ProviderVTable,

    /// The harness: "claude", "codex", "pi", or "fake".
    pub fn name(p: Provider) []const u8 {
        return p.vtable.name;
    }

    /// The provider's features. Method flags follow the vtables.
    pub fn capabilities(p: Provider) types.Capabilities {
        return providerkit.deriveCapabilities(p.vtable.capabilities, p.vtable.session, p.vtable);
    }

    /// Launches a new, resumed, or forked session. Returns after the
    /// harness finished its startup handshake, so startup failures surface
    /// here. Fails with `invalid_params` when the config sets both
    /// `resume_id` and `fork`.
    pub fn start(p: Provider, opts: StartOptions, diag: ?*Diagnostics) Error!*Session {
        try providerkit.checkResume(opts.config, diag);
        return p.vtable.start(p.ptr, opts, diag);
    }

    /// Reports whether the harness is installed and signed in, without
    /// starting a session. Problems with the harness are in the status's
    /// `error`; this fails only when the check could not run.
    pub fn check(p: Provider, a: Allocator, diag: ?*Diagnostics) Error!types.ProviderStatus {
        const f = p.vtable.check orelse return p.unsupported("check", diag);
        return f(p.ptr, a, diag);
    }

    pub fn listModels(p: Provider, a: Allocator, opts: types.ListModelsOptions, diag: ?*Diagnostics) Error![]const types.Model {
        const f = p.vtable.list_models orelse return p.unsupported("list_models", diag);
        return f(p.ptr, a, opts, diag);
    }

    /// Stored sessions, newest first: active ones, or archived ones with
    /// `opts.archived`.
    pub fn listSessions(p: Provider, a: Allocator, opts: types.ListSessionsOptions, diag: ?*Diagnostics) Error![]const types.SessionSummary {
        const f = p.vtable.list_sessions orelse return p.unsupported("list_sessions", diag);
        return f(p.ptr, a, opts, diag);
    }

    /// The stored transcript of a session, without starting it.
    pub fn readHistory(p: Provider, a: Allocator, session_id: []const u8, opts: types.ReadHistoryOptions, diag: ?*Diagnostics) Error![]const types.Item {
        const f = p.vtable.read_history orelse return p.unsupported("read_history", diag);
        return f(p.ptr, a, session_id, opts, diag);
    }

    /// Deletes a stored session. Cannot be undone.
    pub fn deleteSession(p: Provider, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.delete_session orelse return p.unsupported("delete_session", diag);
        return f(p.ptr, session_id, opts, diag);
    }

    /// Moves a stored session out of the default `listSessions`.
    pub fn archiveSession(p: Provider, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.set_session_archived orelse return p.unsupported("archive_session", diag);
        return f(p.ptr, session_id, opts, true, diag);
    }

    /// Brings an archived session back into the default `listSessions`.
    pub fn unarchiveSession(p: Provider, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.set_session_archived orelse return p.unsupported("archive_session", diag);
        return f(p.ptr, session_id, opts, false, diag);
    }

    /// The subagents a stored session ran.
    pub fn listSubagents(p: Provider, a: Allocator, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error![]const types.Task {
        const f = p.vtable.list_subagents orelse return p.unsupported("list_subagents", diag);
        return f(p.ptr, a, session_id, opts, diag);
    }

    /// Sends a native request without a session and returns the harness's
    /// answer, such as Codex's `account/read`.
    pub fn call(p: Provider, a: Allocator, method: []const u8, params: ?RawJson, opts: types.CallOptions, diag: ?*Diagnostics) Error!?RawJson {
        const f = p.vtable.call orelse return p.unsupported("call", diag);
        return f(p.ptr, a, method, params, opts, diag);
    }

    /// Reads the account's plan usage windows with the provider's own
    /// launch settings, without a session.
    pub fn rateLimits(p: Provider, a: Allocator, opts: types.CallOptions, diag: ?*Diagnostics) Error![]const types.RateLimit {
        const f = p.vtable.rate_limits orelse return p.unsupported("rate_limits", diag);
        return f(p.ptr, a, opts, diag);
    }

    /// Waits up to `timeout` for the next event that belongs to no
    /// session, such as `auth_updated`. Free it with `destroy`. A provider
    /// without such events ends at once with `EndOfStream`.
    pub fn nextEvent(p: Provider, timeout: Io.Timeout) NextEventError!*OwnedEvent {
        const f = p.vtable.next_event orelse return error.EndOfStream;
        return f(p.ptr, timeout);
    }

    /// Starts a sign-in. Open `url` for the user; when `needs_code` is
    /// set, pass the code the page shows to `finishLogin`. The result
    /// arrives as `auth_updated` from `nextEvent`.
    pub fn login(p: Provider, a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) Error!types.LoginStart {
        const f = p.vtable.login orelse return p.unsupported("login", diag);
        return f(p.ptr, a, opts, diag);
    }

    /// Finishes sign-in `login_id` with the code the user pasted.
    pub fn finishLogin(p: Provider, login_id: []const u8, code: []const u8, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.finish_login orelse return p.unsupported("finish_login", diag);
        return f(p.ptr, login_id, code, diag);
    }

    /// Abandons sign-in `login_id`.
    pub fn cancelLogin(p: Provider, login_id: []const u8, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.cancel_login orelse return p.unsupported("cancel_login", diag);
        return f(p.ptr, login_id, diag);
    }

    /// Signs the harness out of its account.
    pub fn logout(p: Provider, diag: ?*Diagnostics) Error!void {
        const f = p.vtable.logout orelse return p.unsupported("logout", diag);
        return f(p.ptr, diag);
    }

    pub fn deinit(p: Provider) void {
        p.vtable.deinit(p.ptr);
    }

    fn unsupported(p: Provider, feature: []const u8, diag: ?*Diagnostics) Error {
        return errors.unsupported(diag, p.name(), feature);
    }
};

/// Implemented by providers; see `Provider`. Optional entries left null are
/// reported as unsupported, and their capability flags as false.
pub const ProviderVTable = struct {
    name: []const u8,
    capabilities: types.Capabilities,
    /// The vtable of the provider's sessions, for their method flags.
    session: *const SessionVTable,
    start: *const fn (ptr: *anyopaque, opts: StartOptions, diag: ?*Diagnostics) Error!*Session,
    deinit: *const fn (ptr: *anyopaque) void,
    check: ?*const fn (ptr: *anyopaque, a: Allocator, diag: ?*Diagnostics) Error!types.ProviderStatus = null,
    list_models: ?*const fn (ptr: *anyopaque, a: Allocator, opts: types.ListModelsOptions, diag: ?*Diagnostics) Error![]const types.Model = null,
    list_sessions: ?*const fn (ptr: *anyopaque, a: Allocator, opts: types.ListSessionsOptions, diag: ?*Diagnostics) Error![]const types.SessionSummary = null,
    read_history: ?*const fn (ptr: *anyopaque, a: Allocator, session_id: []const u8, opts: types.ReadHistoryOptions, diag: ?*Diagnostics) Error![]const types.Item = null,
    delete_session: ?*const fn (ptr: *anyopaque, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error!void = null,
    /// Archives (`archived` true) or unarchives a stored session.
    set_session_archived: ?*const fn (ptr: *anyopaque, session_id: []const u8, opts: types.StoredSessionOptions, archived: bool, diag: ?*Diagnostics) Error!void = null,
    list_subagents: ?*const fn (ptr: *anyopaque, a: Allocator, session_id: []const u8, opts: types.StoredSessionOptions, diag: ?*Diagnostics) Error![]const types.Task = null,
    /// Sends a native request that needs no session, such as a Codex
    /// app-server method.
    call: ?*const fn (ptr: *anyopaque, a: Allocator, method: []const u8, params: ?RawJson, opts: types.CallOptions, diag: ?*Diagnostics) Error!?RawJson = null,
    rate_limits: ?*const fn (ptr: *anyopaque, a: Allocator, opts: types.CallOptions, diag: ?*Diagnostics) Error![]const types.RateLimit = null,
    /// Serves `Provider.nextEvent`, usually from a `ProviderEvents` queue
    /// (provider_events.zig).
    next_event: ?*const fn (ptr: *anyopaque, timeout: Io.Timeout) NextEventError!*OwnedEvent = null,
    login: ?*const fn (ptr: *anyopaque, a: Allocator, opts: types.LoginOptions, diag: ?*Diagnostics) Error!types.LoginStart = null,
    finish_login: ?*const fn (ptr: *anyopaque, login_id: []const u8, code: []const u8, diag: ?*Diagnostics) Error!void = null,
    cancel_login: ?*const fn (ptr: *anyopaque, login_id: []const u8, diag: ?*Diagnostics) Error!void = null,
    logout: ?*const fn (ptr: *anyopaque, diag: ?*Diagnostics) Error!void = null,
};
