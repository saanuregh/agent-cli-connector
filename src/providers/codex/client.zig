//! A connection to one `codex app-server` process: JSON-RPC calls, replies
//! to server requests, and routing of thread messages to sessions.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const Options = @import("options.zig").Options;
const CodexSession = @import("session.zig").CodexSession;
const translate = @import("translate.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = agent.providerkit.errors;
const types = agent.types;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const Id = agent.Id;
const Diagnostics = agent.Diagnostics;
const ObjectBuilder = agent.json.ObjectBuilder;
const providerkit = agent.providerkit;
const process_rpc = providerkit.process_rpc;
const IdMap = providerkit.IdMap;
const Value = std.json.Value;
const name = @import("root.zig").name;
const log = std.log.scoped(.agent);

/// Notifications for threads that are not registered yet, such as the
/// warnings Codex sends while thread/start runs, are kept within these
/// bounds until the thread registers.
const max_orphans = 256;
const max_orphan_threads = 32;

/// Names the client to Codex before initialize runs.
const originator_env = "CODEX_INTERNAL_ORIGINATOR_OVERRIDE";
/// The client name Codex reserves for hosts that must not become the
/// originator of model requests.
const daemon_client_name = "codex_app_server_daemon";

/// The app-server's wire: no "jsonrpc" member, and Codex's error texts.
const rpc_config: process_rpc.Config = .{ .dialect = .lite, .no_answer = "no reply within", .ended = "the app-server was closed" };

/// Receives, on the reader task, the notifications that name no thread,
/// such as account/login/completed. It must not block.
pub const Listener = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, a: Allocator, method: []const u8, params: JsonView) void,
};

pub const CallOptions = process_rpc.CallOptions;

/// Keeps a copy of a call's error answer, so the call's error can carry
/// its codexErrorInfo as the code, then runs the caller's `on_answer`.
const ErrorAnswer = struct {
    gpa: Allocator,
    next: ?process_rpc.Reply,
    rpc_code: i64 = 0,
    message: ?[]u8 = null,
    data: ?[]u8 = null,

    fn run(context: *anyopaque, a: Allocator, answer: process_rpc.Answer) void {
        const copy: *ErrorAnswer = @ptrCast(@alignCast(context));
        if (answer == .rpc_error) {
            const err = answer.rpc_error;
            copy.rpc_code = err.code;
            copy.message = copy.gpa.dupe(u8, err.message) catch null;
            if (err.data) |data| copy.data = copy.gpa.dupe(u8, data.bytes) catch null;
        }
        if (copy.next) |next| next.run(next.context, a, answer);
    }

    fn deinit(copy: *ErrorAnswer) void {
        if (copy.message) |m| copy.gpa.free(m);
        if (copy.data) |d| copy.gpa.free(d);
    }
};

/// Per-process settings for `start`.
pub const StartConfig = struct {
    cwd: []const u8 = "",
    env: ?types.StringMap = null,
    unset_env: []const []const u8 = &.{},
    /// Replaces `Options.command_prefix` when not empty.
    command_prefix: []const []const u8 = &.{},
    /// Receives every protocol line as wire events.
    tap: ?*agent.providerkit.runtime.Runtime = null,
    listener: ?Listener = null,
};

pub const Client = struct {
    env: agent.Env,
    /// Holds the options copy and the initialize answer.
    arena: std.heap.ArenaAllocator,
    opts: Options,
    rpc: *process_rpc.Connection = undefined,
    user_agent: []const u8 = "",
    tap: ?*agent.providerkit.runtime.Runtime,
    listener: ?Listener,
    refs: std.atomic.Value(u32) = .init(1),
    closing: std.atomic.Value(bool) = .init(false),

    /// Guards the routes, the held notifications, and the end state; taken
    /// before the connection's own lock, never after it.
    mutex: Io.Mutex = .init,
    threads: IdMap(*CodexSession) = .empty,
    /// Subagent threads, routed to the session that spawned them.
    children: IdMap(*CodexSession) = .empty,
    orphans: IdMap(std.ArrayList([]u8)) = .empty,
    /// The app-server exited; a session registered later ends at once.
    ended: bool = false,
    end_arena: std.heap.ArenaAllocator,
    end_error: ?types.ErrorInfo = null,
    done: Io.Event = .unset,
    /// Held by the reader while it hands a message to a session, so a
    /// closing session can wait until no delivery to it is in flight.
    dispatch: Io.Mutex = .init,

    /// Starts an app-server and completes the initialize handshake.
    pub fn start(env: agent.Env, opts: Options, config: StartConfig, diag: ?*Diagnostics) errors.Error!*Client {
        const gpa = env.gpa;
        const client = try gpa.create(Client);
        client.* = .{ .env = env, .arena = .init(gpa), .opts = undefined, .tap = config.tap, .listener = config.listener, .end_arena = .init(gpa) };
        errdefer client.free();
        client.opts = try agent.providerkit.clone(Options, client.arena.allocator(), opts);

        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        var proc_env: types.StringMap = .{};
        for ([_]?types.StringMap{ opts.env, config.env }) |layer| if (layer) |extra| {
            for (extra.map.keys(), extra.map.values()) |key, value| try proc_env.map.put(a, key, value);
        };
        if (!proc_env.map.contains(originator_env) and opts.client_name.len > 0 and !std.mem.eql(u8, opts.client_name, daemon_client_name))
            try proc_env.map.put(a, originator_env, opts.client_name);
        var unset: std.ArrayList([]const u8) = .empty;
        try unset.appendSlice(a, opts.unset_env);
        try unset.appendSlice(a, config.unset_env);

        client.rpc = try process_rpc.Connection.start(env, .{
            .provider = name,
            .argv = try appServerArgs(a, opts),
            .command_prefix = if (config.command_prefix.len > 0) config.command_prefix else opts.command_prefix,
            .cwd = config.cwd,
            .env = proc_env,
            .unset_env = unset.items,
        }, rpc_config, .{ .context = client, .request = onRequest, .notification = onNotification, .exit = onExit, .tap = tapLine }, diag);
        errdefer {
            client.rpc.stop(0);
            client.rpc.destroy();
        }

        var initialize_diag: Diagnostics = .{};
        const result = client.initialize(a, &initialize_diag) catch |e| {
            const info = Diagnostics.of(&initialize_diag, e);
            client.close();
            if (client.rpc.hasExited()) {
                const exit = client.rpc.exitInfo(a) catch info;
                return errors.failWith(diag, .{ .kind = .exit, .message = try std.fmt.allocPrint(a, "codex: initialize: {s}", .{exit.message}), .stderr = exit.stderr });
            }
            var wrapped = info;
            wrapped.message = try std.fmt.allocPrint(a, "codex: initialize: {s}", .{info.message});
            return errors.failWith(diag, wrapped);
        };
        client.user_agent = try client.arena.allocator().dupe(u8, result.str("userAgent"));
        return client;
    }

    fn initialize(client: *Client, a: Allocator, diag: ?*Diagnostics) errors.Error!JsonView {
        const opts = client.opts;
        var capabilities: ObjectBuilder = .init(a);
        try capabilities.put("experimentalApi", .{ .bool = !opts.disable_experimental_api });
        try capabilities.put("requestAttestation", .{ .bool = false });
        if (opts.opt_out_notifications.len > 0) try capabilities.put("optOutNotificationMethods", try agent.json.stringArray(a, opts.opt_out_notifications));
        var extensions: ObjectBuilder = .init(a);
        try extensions.put("openai/form", .{ .object = .empty });
        if (agent.json.valueOf(a, opts.extra_initialize_capabilities)) |extra| if (extra == .object) {
            for (extra.object.keys(), extra.object.values()) |key, value| {
                if (std.mem.eql(u8, key, "extensions") and value == .object) {
                    try extensions.putAll(value.object);
                    continue;
                }
                try capabilities.put(key, value);
            }
        };
        if (!capabilities.has("extensions")) {
            var kept: ObjectBuilder = .init(a);
            for (extensions.map.keys(), extensions.map.values()) |key, value| if (value != .null) try kept.put(key, value);
            try capabilities.put("extensions", kept.value());
        }
        var info: ObjectBuilder = .init(a);
        try info.str("name", agent.providerkit.firstOf(&.{ opts.client_name, "agent-cli-connector" }));
        try info.put("title", if (opts.client_title.len > 0) .{ .string = opts.client_title } else .null);
        try info.str("version", agent.providerkit.firstOf(&.{ opts.client_version, "0.1.0" }));
        var params: ObjectBuilder = .init(a);
        try params.put("clientInfo", info.value());
        try params.put("capabilities", capabilities.value());
        const timeout = providerkit.orDefault(opts.startup_timeout_ms, providerkit.default_startup_timeout_ms);
        const result = try client.callJson(a, "initialize", params.value(), .{ .timeout_ms = timeout }, diag);
        try client.notifyServer(a, "initialized", diag);
        return result;
    }

    /// The Codex version from the initialize user agent, such as "0.163.0"
    /// in "codex_cli_rs/0.163.0 (Linux)", or "".
    pub fn version(client: *Client) []const u8 {
        const slash = std.mem.indexOfScalar(u8, client.user_agent, '/') orelse return "";
        const rest = client.user_agent[slash + 1 ..];
        return agent.providerkit.parseVersion(rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]);
    }

    /// Whether the app-server is `minimum` or later; false when its version
    /// is unknown.
    pub fn atLeast(client: *Client, minimum: []const u8) bool {
        const current = client.version();
        return current.len > 0 and providerkit.compareVersions(current, minimum) >= 0;
    }

    pub fn retain(client: *Client) void {
        _ = client.refs.fetchAdd(1, .monotonic);
    }

    /// Drops a reference; the last one stops the process and frees the
    /// client.
    pub fn release(client: *Client) void {
        if (client.refs.fetchSub(1, .acq_rel) != 1) return;
        client.close();
        client.rpc.destroy();
        client.free();
    }

    /// Frees what the client holds besides the connection, and the client.
    fn free(client: *Client) void {
        const gpa = client.env.gpa;
        for (client.orphans.values()) |*list| freeLines(gpa, list);
        client.orphans.deinit(gpa);
        client.threads.deinit(gpa);
        client.children.deinit(gpa);
        client.end_arena.deinit();
        client.arena.deinit();
        gpa.destroy(client);
    }

    /// Stops the app-server, ending every session on it. Returns after it
    /// exited.
    pub fn close(client: *Client) void {
        if (client.closing.swap(true, .acq_rel)) {
            while (!client.done.isSet()) client.done.waitUncancelable(client.env.io);
            return;
        }
        client.rpc.stop(client.shutdownGraceMs());
        while (!client.done.isSet()) client.done.waitUncancelable(client.env.io);
    }

    pub fn shutdownGraceMs(client: *Client) i64 {
        return providerkit.orDefault(client.opts.shutdown_grace_ms, providerkit.default_shutdown_grace_ms);
    }

    pub fn hasEnded(client: *Client) bool {
        return client.done.isSet();
    }

    // ------------------------------------------------------------ calls

    /// Sends a request and returns the raw result, allocated in `a`. A
    /// JSON-RPC error answer fails with `protocol`; its message, code, and
    /// data are in `diag`.
    pub fn call(client: *Client, a: Allocator, method: []const u8, params: ?Value, opts: CallOptions, diag: ?*Diagnostics) errors.Error!RawJson {
        const encoded: ?[]const u8 = if (params) |value| try agent.json.encodeValue(a, value) else null;
        return client.callRaw(a, method, encoded, opts, diag);
    }

    /// `call` with the result parsed.
    pub fn callJson(client: *Client, a: Allocator, method: []const u8, params: ?Value, opts: CallOptions, diag: ?*Diagnostics) errors.Error!JsonView {
        const result = try client.call(a, method, params, opts, diag);
        return JsonView.parseBytes(a, result.bytes);
    }

    /// Sends a request whose params are already encoded.
    pub fn callRaw(client: *Client, a: Allocator, method: []const u8, params: ?[]const u8, opts: CallOptions, diag: ?*Diagnostics) errors.Error!RawJson {
        const encoded: ?RawJson = if (params) |bytes| RawJson.of(bytes) else null;
        if (diag == null) return client.rpc.call(method, encoded, opts, a, null);
        var answer: ErrorAnswer = .{ .gpa = client.env.gpa, .next = opts.on_answer };
        defer answer.deinit();
        var watched = opts;
        watched.on_answer = .{ .context = &answer, .run = ErrorAnswer.run };
        return client.rpc.call(method, encoded, watched, a, diag) catch |e| {
            if (e != error.Protocol) return e;
            // No copied error answer: the app-server ended with a protocol
            // error, or the copy ran out of memory.
            const message = answer.message orelse return e;
            const data = JsonView.parseBytes(a, answer.data orelse "");
            return errors.failWith(diag, .{
                .kind = .protocol,
                .message = message,
                .rpc_code = answer.rpc_code,
                .code = decode.errorCode(a, data.get("codexErrorInfo")),
                .data = if (answer.data) |bytes| RawJson.of(bytes) else null,
            });
        };
    }

    /// Sends a request without waiting for its reply, which is dropped when
    /// it arrives.
    pub fn send(client: *Client, a: Allocator, method: []const u8, params: ?Value, diag: ?*Diagnostics) errors.Error!void {
        const encoded: ?RawJson = if (params) |value| .of(try agent.json.encodeValue(a, value)) else null;
        return client.rpc.request(method, encoded, null, diag);
    }

    /// Fails the calls `owner` is waiting for, and those it makes until
    /// `unregisterSession`, so a closing session does not wait for answers.
    pub fn cancelOwner(client: *Client, owner: *const anyopaque) void {
        client.rpc.cancelOwner(owner);
    }

    pub fn notifyServer(client: *Client, _: Allocator, method: []const u8, diag: ?*Diagnostics) errors.Error!void {
        return client.rpc.notify(method, null, diag);
    }

    /// Answers server request `id` (its raw JSON) with `result`; null sends
    /// an empty object.
    pub fn reply(client: *Client, a: Allocator, id: []const u8, result: ?Value, diag: ?*Diagnostics) errors.Error!void {
        const body = if (result) |value| try agent.json.encodeValue(a, value) else "{}";
        return client.rpc.reply(.of(id), .of(body), diag);
    }

    pub fn replyError(client: *Client, _: Allocator, id: []const u8, code: i64, message: []const u8, diag: ?*Diagnostics) errors.Error!void {
        return client.rpc.replyError(.of(id), code, message, diag);
    }

    // ------------------------------------------------------------ routing

    pub fn register(client: *Client, codex: *CodexSession, thread: []const u8) void {
        client.publish(thread, codex, false);
    }

    /// Replays a thread's held notifications to `codex`, then routes new ones
    /// to it. Until the held ones are drained, new ones keep queueing
    /// behind them, so `codex` sees them in arrival order. On an app-server
    /// that already exited, `codex` ends with its error instead.
    fn publish(client: *Client, thread: []const u8, codex: *CodexSession, child: bool) void {
        const io = client.env.io;
        const gpa = client.env.gpa;
        const key: Id = .of(thread);
        while (true) {
            client.mutex.lockUncancelable(io);
            var held = if (client.orphans.fetchOrderedRemove(key)) |kv| kv.value else std.ArrayList([]u8).empty;
            if (held.items.len == 0) {
                held.deinit(gpa);
                if (client.ended) {
                    const err = client.end_error;
                    client.mutex.unlock(io);
                    codex.endFromClient(err);
                    return;
                }
                const map = if (child) &client.children else &client.threads;
                const routed = if (map.put(gpa, key, codex)) true else |_| false;
                client.mutex.unlock(io);
                if (routed) return;
                log.err("codex: cannot route thread {s}: out of memory", .{thread});
                // A session whose thread is not routed would never hear
                // from it again.
                if (!child) codex.endFromClient(.{ .kind = .internal, .message = "codex: cannot route the thread's messages: out of memory" });
                return;
            }
            client.mutex.unlock(io);
            defer freeLines(gpa, &held);
            for (held.items) |line| client.deliverNotification(codex, line);
        }
    }

    fn deliverNotification(client: *Client, codex: *CodexSession, line: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(client.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const message = JsonView.parseBytes(a, line);
        translate.notify(codex, a, message.str("method"), message.get("params"), line);
    }

    /// Stops routing `thread` to its session, and the session's subagent
    /// threads with it.
    pub fn unregister(client: *Client, thread: []const u8) void {
        client.mutex.lockUncancelable(client.env.io);
        defer client.mutex.unlock(client.env.io);
        const codex = (client.threads.fetchOrderedRemove(.of(thread)) orelse return).value;
        removeValue(&client.children, codex);
    }

    /// Removes every route to `codex`, and forgets that its calls fail.
    pub fn unregisterSession(client: *Client, codex: *CodexSession) void {
        {
            client.mutex.lockUncancelable(client.env.io);
            defer client.mutex.unlock(client.env.io);
            removeValue(&client.threads, codex);
            removeValue(&client.children, codex);
        }
        client.rpc.restoreOwner(codex);
    }

    /// Waits until no message is being handed to a session.
    pub fn quiesce(client: *Client) void {
        client.dispatch.lockUncancelable(client.env.io);
        client.dispatch.unlock(client.env.io);
    }

    /// Drops the held notifications of a thread no session will register.
    pub fn forget(client: *Client, thread: []const u8) void {
        client.mutex.lockUncancelable(client.env.io);
        defer client.mutex.unlock(client.env.io);
        if (client.orphans.fetchOrderedRemove(.of(thread))) |kv| {
            var list = kv.value;
            freeLines(client.env.gpa, &list);
        }
    }

    /// Routes a subagent thread's messages to its parent session.
    pub fn registerChild(client: *Client, thread: []const u8, parent: *CodexSession) void {
        {
            client.mutex.lockUncancelable(client.env.io);
            defer client.mutex.unlock(client.env.io);
            if (client.threads.contains(.of(thread)) or client.children.contains(.of(thread))) return;
        }
        client.publish(thread, parent, true);
    }

    pub fn unregisterChild(client: *Client, thread: []const u8, parent: *CodexSession) void {
        client.mutex.lockUncancelable(client.env.io);
        defer client.mutex.unlock(client.env.io);
        if (client.children.get(.of(thread))) |routed| if (routed == parent) {
            _ = client.children.orderedRemove(.of(thread));
        };
    }

    // ------------------------------------------------------------ reader

    fn tapLine(context: *anyopaque, sent: bool, line: []const u8) void {
        const client: *Client = @ptrCast(@alignCast(context));
        if (client.tap) |rt| rt.tap(if (sent) .send else .receive, line);
    }

    fn onRequest(context: *anyopaque, a: Allocator, id: RawJson, method: []const u8, params: JsonView, line: []const u8) void {
        const client: *Client = @ptrCast(@alignCast(context));
        client.dispatch.lockUncancelable(client.env.io);
        defer client.dispatch.unlock(client.env.io);
        const id_raw = id.bytes;
        const thread = decode.threadOf(params);
        if (thread.len > 0) if (client.sessionFor(thread)) |codex| return @import("requests.zig").serverRequest(codex, a, id_raw, method, params, line);
        var diag: Diagnostics = .{};
        if (std.mem.eql(u8, method, "currentTime/read")) {
            const result = agent.json.toValue(a, .{ .currentTimeAt = client.env.nowMs() }) catch return;
            client.reply(a, id_raw, result, &diag) catch |e|
                log.err("codex: answering currentTime/read failed: {s}", .{Diagnostics.of(&diag, e).message});
            return;
        }
        // account/chatgptAuthTokens/refresh lands here too: hosts that
        // manage ChatGPT tokens themselves are not supported.
        client.replyError(a, id_raw, -32601, std.fmt.allocPrint(a, "unsupported request: {s}", .{method}) catch method, &diag) catch |e|
            log.err("codex: refusing request {s} failed: {s}", .{ method, Diagnostics.of(&diag, e).message });
    }

    fn sessionFor(client: *Client, thread: []const u8) ?*CodexSession {
        client.mutex.lockUncancelable(client.env.io);
        defer client.mutex.unlock(client.env.io);
        return client.threads.get(.of(thread)) orelse client.children.get(.of(thread));
    }

    fn onNotification(context: *anyopaque, a: Allocator, method: []const u8, params: JsonView, line: []const u8) void {
        const client: *Client = @ptrCast(@alignCast(context));
        const io = client.env.io;
        client.dispatch.lockUncancelable(io);
        defer client.dispatch.unlock(io);
        const thread = decode.threadOf(params);
        if (thread.len == 0) {
            client.mutex.lockUncancelable(io);
            const all = a.dupe(*CodexSession, client.threads.values()) catch &.{};
            client.mutex.unlock(io);
            for (all) |codex| translate.notify(codex, a, method, params, line);
            if (client.listener) |listener| listener.run(listener.context, a, method, params);
            return;
        }
        var owner: ?*CodexSession = null;
        client.mutex.lockUncancelable(io);
        const routed = client.threads.get(.of(thread)) orelse client.children.get(.of(thread));
        if (routed == null) {
            client.holdOrphanLocked(thread, line);
            if (std.mem.eql(u8, method, "turn/started")) {
                // A thread whose turn descends from one of our turns is a
                // subagent of that session, even before an item names it.
                const root = params.get("turn").str("rootTurnId");
                for (client.threads.values()) |codex| if (codex.ownsTurn(root)) {
                    owner = codex;
                    break;
                };
            }
        }
        client.mutex.unlock(io);
        if (routed) |codex| translate.notify(codex, a, method, params, line);
        if (owner) |parent| translate.addChild(parent, thread, "");
    }

    fn holdOrphanLocked(client: *Client, thread: []const u8, line: []const u8) void {
        const gpa = client.env.gpa;
        const key: Id = .of(thread);
        if (client.orphans.count() >= max_orphan_threads and !client.orphans.contains(key)) return;
        const gop = client.orphans.getOrPut(gpa, key) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        if (gop.value_ptr.items.len >= max_orphans) return;
        const copy = gpa.dupe(u8, line) catch return;
        gop.value_ptr.append(gpa, copy) catch gpa.free(copy);
    }

    /// Runs after the connection failed every call. Keeps its own copy of
    /// the error rather than asking the connection: the process can exit
    /// before `start` has stored `rpc`.
    fn onExit(context: *anyopaque, err: ?types.ErrorInfo) void {
        const client: *Client = @ptrCast(@alignCast(context));
        const io = client.env.io;
        const gpa = client.env.gpa;
        client.dispatch.lockUncancelable(io);
        defer client.dispatch.unlock(io);
        client.mutex.lockUncancelable(io);
        client.ended = true;
        if (!client.closing.load(.acquire)) if (err) |info| {
            client.end_error = agent.providerkit.clone(types.ErrorInfo, client.end_arena.allocator(), info) catch .{ .kind = .exit };
        };
        var sessions: std.ArrayList(*CodexSession) = .empty;
        defer sessions.deinit(gpa);
        // Without memory for a copy the routes are taken instead. No route
        // is added once the client ended, so every session still ends.
        var taken: IdMap(*CodexSession) = .empty;
        defer taken.deinit(gpa);
        sessions.appendSlice(gpa, client.threads.values()) catch {
            taken = client.threads;
            client.threads = .empty;
        };
        const end_error = client.end_error;
        client.mutex.unlock(io);
        for (sessions.items) |codex| codex.endFromClient(end_error);
        for (taken.values()) |codex| codex.endFromClient(end_error);
        client.done.set(io);
    }
};

fn appServerArgs(a: Allocator, opts: Options) Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, if (opts.path.len > 0) opts.path else "codex");
    try args.append(a, "app-server");
    if (opts.config) |overrides| {
        for (try providerkit.sortedKeys(a, overrides.map.keys())) |key| {
            try args.append(a, "-c");
            try args.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ key, overrides.map.get(key).? }));
        }
    }
    for (opts.enable) |feature| try args.appendSlice(a, &.{ "--enable", feature });
    for (opts.disable) |feature| try args.appendSlice(a, &.{ "--disable", feature });
    try args.appendSlice(a, opts.extra_args);
    return args.items;
}

fn freeLines(gpa: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |line| gpa.free(line);
    list.deinit(gpa);
}

fn removeValue(map: *IdMap(*CodexSession), codex: *CodexSession) void {
    var i: usize = 0;
    while (i < map.count()) {
        if (map.values()[i] == codex) map.orderedRemoveAt(i) else i += 1;
    }
}
