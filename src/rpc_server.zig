//! The JSON-RPC server behind `rpc.Server`: the outbox, request dispatch,
//! requests to the client, the sessions it owns, and one reader task per
//! provider that forwards its events as `provider/event`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("root.zig");
const types = agent.types;
const errors = agent.providerkit.errors;
const json = agent.json;
const rpc = @import("rpc.zig");
const registry = @import("registry.zig");
const methods = @import("rpc_methods.zig");
const RawJson = json.RawJson;
const Session = agent.Session;
const Diagnostics = errors.Diagnostics;
const Job = methods.Job;
const Method = methods.Method;
const code = rpc.code;
const log = std.log.scoped(.agent);

pub const Server = struct {
    env: agent.Env,

    mutex: Io.Mutex = .init,
    /// Signalled when the outbox gets a message, and when a shutdown starts
    /// or finishes.
    cond: Io.Condition = .init,
    outbox: std.Deque([:0]u8) = .empty,
    closed: bool = false,
    /// `shutdown` finished: no message is added to the outbox anymore.
    shut_down: bool = false,
    /// Requests being handled. Each is counted under the mutex, with the
    /// `closed` check, so `shutdown` waits for every request it let in.
    tasks: agent.providerkit.runtime.TaskScope = .{},
    /// One task per provider with an event stream; cancelled on shutdown.
    readers: agent.providerkit.runtime.TaskScope = .{},

    providers: std.StringArrayHashMapUnmanaged(agent.Provider) = .empty,
    initialized: bool = false,
    sessions: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Handles not in `sessions` that are still in use: sessions starting,
    /// and closed sessions not yet freed, whose last notifications must not
    /// reach a new session with the same handle.
    reserved: std.StringHashMapUnmanaged(void) = .empty,
    next_session: u64 = 1,

    calls: std.AutoHashMapUnmanaged(u64, *Call) = .empty,
    next_call: u64 = 1,

    pub fn create(env: agent.Env) Allocator.Error!*Server {
        const s = try env.gpa.create(Server);
        s.* = .{ .env = env };
        return s;
    }

    /// Closes every session and frees the server. Messages not yet read
    /// are dropped.
    pub fn destroy(s: *Server) void {
        s.shutdown();
        const gpa = s.env.gpa;
        while (s.outbox.popFront()) |m| gpa.free(m);
        s.outbox.deinit(gpa);
        s.sessions.deinit(gpa);
        s.reserved.deinit(gpa);
        s.calls.deinit(gpa);
        s.providers.deinit(gpa);
        gpa.destroy(s);
    }

    /// Stops accepting requests, closes every session, and waits for
    /// running requests to finish. Safe to call from several threads; each
    /// returns once the shutdown is complete. `recv` fails with
    /// `error.Closed` after that, once the queued messages are read.
    pub fn shutdown(s: *Server) void {
        const io = s.env.io;
        const gpa = s.env.gpa;
        var entries: std.ArrayList(*Entry) = .empty;
        defer entries.deinit(gpa);

        s.mutex.lockUncancelable(io);
        if (s.closed) {
            // Another caller is shutting down: wait until it is done, so
            // `destroy` never frees what it still uses.
            while (!s.shut_down) s.cond.waitUncancelable(io, &s.mutex);
            s.mutex.unlock(io);
            return;
        }
        s.closed = true;
        var calls = s.calls.valueIterator();
        while (calls.next()) |c| c.*.done.set(io);
        var it = s.sessions.valueIterator();
        while (it.next()) |e| {
            // A session left out here is closed when it is freed below.
            entries.append(gpa, e.*) catch break;
            e.*.refs += 1; // keeps it alive while it closes
        }
        s.cond.broadcast(io);
        s.mutex.unlock(io);

        for (entries.items) |e| {
            e.session.close();
            s.release(e);
        }

        s.tasks.join(io);
        // Before the providers go: the readers use them.
        s.readers.close(io);
        // No request runs anymore, so nothing else holds these. Each is
        // freed without the lock: freeing may still send notifications.
        while (true) {
            s.mutex.lockUncancelable(io);
            var rest = s.sessions.valueIterator();
            const e = (rest.next() orelse {
                s.mutex.unlock(io);
                break;
            }).*;
            _ = s.sessions.remove(e.handle);
            s.mutex.unlock(io);
            e.destroy();
        }
        for (s.providers.keys(), s.providers.values()) |k, p| {
            p.deinit();
            gpa.free(k);
        }
        s.providers.clearRetainingCapacity();

        s.mutex.lockUncancelable(io);
        s.shut_down = true;
        s.cond.broadcast(io);
        s.mutex.unlock(io);
    }

    /// Waits up to `timeout` for the next message to the client, a
    /// NUL-terminated JSON text. The caller owns it (free with the server's
    /// allocator). Returns null on timeout, and `error.Closed` once the
    /// server shut down and every message was read.
    pub fn recv(s: *Server, timeout: Io.Timeout) error{Closed}!?[:0]u8 {
        const io = s.env.io;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        const deadline = timeout.toDeadline(io);
        while (true) {
            if (s.outbox.popFront()) |m| return m;
            if (s.shut_down) return error.Closed;
            s.cond.waitTimeout(io, &s.mutex, deadline) catch return null;
        }
    }

    /// `recv` that takes every queued message at once: the messages joined
    /// by newlines (JSON texts contain no raw newline), NUL-terminated.
    pub fn recvBatch(s: *Server, timeout: Io.Timeout) error{Closed}!?[:0]u8 {
        const first = try s.recv(timeout) orelse return null;
        const io = s.env.io;
        const gpa = s.env.gpa;
        // Take the queued messages under the lock and join them without it:
        // producers push to the outbox while holding their session's lock.
        var queued: std.Deque([:0]u8) = .empty;
        s.mutex.lockUncancelable(io);
        std.mem.swap(std.Deque([:0]u8), &queued, &s.outbox);
        s.mutex.unlock(io);
        defer queued.deinit(gpa);
        if (queued.len == 0) return first;
        var total = first.len;
        for (0..queued.len) |i| total += 1 + queued.at(i).len;
        const out = gpa.allocSentinel(u8, total, 0) catch {
            // Hand the messages back, ahead of anything pushed meanwhile.
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            while (queued.popBack()) |m| s.outbox.pushFront(gpa, m) catch gpa.free(m);
            return first;
        };
        @memcpy(out[0..first.len], first);
        gpa.free(first);
        var at = first.len;
        while (queued.popFront()) |m| {
            out[at] = '\n';
            @memcpy(out[at + 1 ..][0..m.len], m);
            at += 1 + m.len;
            gpa.free(m);
        }
        return out;
    }

    /// Takes one message from the client. Requests are answered through
    /// `recv`.
    pub fn receive(s: *Server, bytes: []const u8) void {
        const gpa = s.env.gpa;
        const job = gpa.create(Job) catch return log.err("out of memory: message dropped", .{});
        job.* = .{ .server = s, .method = undefined, .arena = .init(gpa) };
        const a = job.arena.allocator();
        // Parsed into the job's memory, which the request keeps.
        const msg = json.JsonView.parseBytes(a, a.dupe(u8, bytes) catch "");
        const id: ?RawJson = msg.get("id").raw(a) catch null;
        const method_name = msg.str("method");
        if (msg.object() == null) {
            job.discard();
            return s.sendError(null, code.parse_error, .{ .kind = .invalid_params, .message = "invalid JSON message" });
        }
        if (method_name.len == 0) {
            if (id != null) s.answerCall(msg);
            return job.discard();
        }
        job.method = std.meta.stringToEnum(Method, method_name) orelse {
            if (id != null) s.sendError(id, code.method_not_found, .{ .kind = .unsupported, .message = method_name });
            return job.discard();
        };
        job.id = id;
        job.params = msg.get("params").v orelse .null;
        s.dispatch(job);
    }

    fn dispatch(s: *Server, job: *Job) void {
        const method = job.method;
        const needs_session = std.mem.startsWith(u8, @tagName(method), "session/") and method != .@"session/start";
        s.mutex.lockUncancelable(s.env.io);
        if (s.closed) {
            s.mutex.unlock(s.env.io);
            job.finishError(code.library_error, .{ .kind = .closed, .message = "server closed" });
            return;
        }
        if (needs_session) {
            const handle = (json.JsonView{ .v = job.params }).str("session");
            const entry = s.sessions.get(handle) orelse {
                s.mutex.unlock(s.env.io);
                job.finishError(code.library_error, .{ .kind = .session_not_found, .message = "unknown session handle" });
                return;
            };
            entry.refs += 1;
            job.entry = entry;
        }
        // The scope closes only after `closed` is set.
        s.tasks.reserve(s.env.io) catch {
            s.mutex.unlock(s.env.io);
            job.finishError(code.library_error, .{ .kind = .closed, .message = "server closed" });
            return;
        };
        s.mutex.unlock(s.env.io);
        // Taken on the receiving thread, so ordered requests keep their
        // arrival order.
        if (job.entry) |e| if (method.ordered()) {
            job.ticket = e.takeTicket();
        };
        // Initialize is quick and everything else depends on it: run it
        // here, so requests sent right after it see its providers.
        if (method == .initialize) return runReserved(s, job);
        if (s.tasks.concurrent(s.env.io, Job.run, .{job})) |_| {
            // The task holds its own place in the scope.
            s.tasks.release(s.env.io);
        } else |_| {
            // Running it here could block receiving the very answer it
            // waits for: try a plain thread first.
            const thread = std.Thread.spawn(.{}, runReserved, .{ s, job }) catch return runReserved(s, job);
            thread.detach();
        }
    }

    /// Runs a request outside the task scope and ends its reservation.
    fn runReserved(s: *Server, job: *Job) void {
        job.run();
        s.tasks.release(s.env.io);
    }

    fn push(s: *Server, msg: [:0]u8) void {
        s.mutex.lockUncancelable(s.env.io);
        defer s.mutex.unlock(s.env.io);
        s.outbox.pushBack(s.env.gpa, msg) catch return s.env.gpa.free(msg);
        s.cond.broadcast(s.env.io);
    }

    /// Queues a message built by `body`, which writes the members after
    /// `"jsonrpc":"2.0"`.
    fn send(s: *Server, ctx: anytype, comptime body: fn (@TypeOf(ctx), *std.json.Stringify) std.json.Stringify.Error!void) void {
        // Most messages are events of a few hundred bytes.
        var out = std.Io.Writer.Allocating.initCapacity(s.env.gpa, 512) catch return log.err("out of memory: message dropped", .{});
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        writeMessage(&jw, ctx, body) catch {
            out.deinit();
            return log.err("out of memory: message dropped", .{});
        };
        s.push(out.toOwnedSliceSentinel(0) catch return out.deinit());
    }

    fn writeMessage(jw: *std.json.Stringify, ctx: anytype, comptime body: fn (@TypeOf(ctx), *std.json.Stringify) std.json.Stringify.Error!void) std.json.Stringify.Error!void {
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try body(ctx, jw);
        try jw.endObject();
    }

    pub fn sendResult(s: *Server, id: ?RawJson, result: anytype) void {
        const Ctx = struct { id: ?RawJson, result: @TypeOf(result) };
        s.send(Ctx{ .id = id, .result = result }, struct {
            fn body(c: Ctx, jw: *std.json.Stringify) !void {
                try jw.objectField("id");
                try jw.write(c.id);
                try jw.objectField("result");
                try json.write(jw, c.result);
            }
        }.body);
    }

    pub fn sendError(s: *Server, id: ?RawJson, rpc_code: i64, info: types.ErrorInfo) void {
        const Ctx = struct { id: ?RawJson, code: i64, info: types.ErrorInfo };
        s.send(Ctx{ .id = id, .code = rpc_code, .info = info }, struct {
            fn body(c: Ctx, jw: *std.json.Stringify) !void {
                try jw.objectField("id");
                try jw.write(c.id);
                try jw.objectField("error");
                try jw.beginObject();
                try jw.objectField("code");
                try jw.write(c.code);
                try jw.objectField("message");
                try jw.write(if (c.info.message.len > 0) c.info.message else @tagName(c.info.kind));
                try jw.objectField("data");
                try json.write(jw, c.info);
                try jw.endObject();
            }
        }.body);
    }

    pub fn notify(s: *Server, method: []const u8, params: anytype) void {
        const Ctx = struct { method: []const u8, params: @TypeOf(params) };
        s.send(Ctx{ .method = method, .params = params }, struct {
            fn body(c: Ctx, jw: *std.json.Stringify) !void {
                try jw.objectField("method");
                try jw.write(c.method);
                try jw.objectField("params");
                try json.write(jw, c.params);
            }
        }.body);
    }

    // ------------------------------------------------------------ requests to the client

    const Call = struct {
        /// The session the call is for; `session/close` ends its calls.
        entry: ?*Entry,
        /// The tool call ID, for `tool/call`.
        tool_call_id: []const u8 = "",
        done: Io.Event = .unset,
        result: ?[]u8 = null,
        failed: bool = false,
    };

    /// Sends a request to the client and waits for the answer. Returns the
    /// result as JSON in `a`, or null when the client answered with an error
    /// or the server closed.
    pub fn callClient(s: *Server, a: Allocator, entry: ?*Entry, tool_call_id: []const u8, method: []const u8, params: anytype) ?[]const u8 {
        const io = s.env.io;
        var call: Call = .{ .entry = entry, .tool_call_id = tool_call_id };
        s.mutex.lockUncancelable(io);
        if (s.closed) {
            s.mutex.unlock(io);
            return null;
        }
        const call_id = s.next_call;
        s.next_call += 1;
        s.calls.put(s.env.gpa, call_id, &call) catch {
            s.mutex.unlock(io);
            return null;
        };
        s.mutex.unlock(io);

        const Ctx = struct { id: u64, method: []const u8, params: @TypeOf(params) };
        s.send(Ctx{ .id = call_id, .method = method, .params = params }, struct {
            fn body(c: Ctx, jw: *std.json.Stringify) !void {
                try jw.objectField("id");
                try jw.write(c.id);
                try jw.objectField("method");
                try jw.write(c.method);
                try jw.objectField("params");
                try json.write(jw, c.params);
            }
        }.body);
        call.done.waitUncancelable(io);

        s.mutex.lockUncancelable(io);
        _ = s.calls.remove(call_id);
        s.mutex.unlock(io);
        const result = call.result orelse return null;
        defer s.env.gpa.free(result);
        if (call.failed) return null;
        return a.dupe(u8, result) catch null;
    }

    fn answerCall(s: *Server, msg: json.JsonView) void {
        const call_id: u64 = @intCast(@max(0, msg.int("id")));
        const io = s.env.io;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        const call = s.calls.get(call_id) orelse return;
        if (call.done.isSet()) return;
        const failed = msg.has("error");
        const value = if (failed) msg.get("error") else msg.get("result");
        call.result = if (value.v) |v| std.json.Stringify.valueAlloc(s.env.gpa, v, .{}) catch null else s.env.gpa.dupe(u8, "null") catch null;
        call.failed = failed;
        call.done.set(io);
    }

    fn isClosing(s: *Server) bool {
        s.mutex.lockUncancelable(s.env.io);
        defer s.mutex.unlock(s.env.io);
        return s.closed;
    }

    /// Forwards provider `key`'s events as `provider/event` until its
    /// stream ends or shutdown cancels the wait.
    fn readProviderEvents(s: *Server, key: []const u8, p: agent.Provider) void {
        while (true) {
            const ev = p.nextEvent(.none) catch |e| switch (e) {
                error.EndOfStream => return,
                // Without a timeout, only a cancelled wait ends this way.
                error.Timeout => if (s.isClosing()) return else continue,
            };
            defer ev.destroy();
            s.notify("provider/event", rpc.ProviderEventNotification{ .provider = key, .event = ev.event });
        }
    }

    // ------------------------------------------------------------ sessions

    pub fn release(s: *Server, e: *Entry) void {
        s.mutex.lockUncancelable(s.env.io);
        e.refs -= 1;
        const last = e.refs == 0 and e.removed;
        s.mutex.unlock(s.env.io);
        if (last) e.destroy();
    }

    /// Where a new session comes from.
    pub const Origin = union(enum) { provider: agent.Provider, fork: struct { from: *Session, at_turn: []const u8 } };

    pub fn register(s: *Server, opts: agent.StartOptions, origin: Origin, handle: []const u8, diag: ?*Diagnostics) agent.Error!*Entry {
        const gpa = s.env.gpa;
        if (handle.len > agent.Id.capacity) return errors.fail(diag, .invalid_params, "session handle is longer than {d} bytes", .{agent.Id.capacity});
        const e = try gpa.create(Entry);
        errdefer gpa.destroy(e);
        e.* = .{ .server = s, .session = undefined };
        {
            s.mutex.lockUncancelable(s.env.io);
            defer s.mutex.unlock(s.env.io);
            if (handle.len > 0) {
                if (s.handleTakenLocked(handle)) return errors.fail(diag, .invalid_params, "session handle \"{s}\" is in use", .{handle});
                e.handle_id = .of(handle);
            } else while (true) {
                var buf: [24]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "s{d}", .{s.next_session}) catch unreachable;
                s.next_session += 1;
                if (!s.handleTakenLocked(name)) {
                    e.handle_id = .of(name);
                    break;
                }
            }
            e.handle = e.handle_id.slice();
            // Reserved while the session starts, so no other start takes it.
            try s.reserved.put(gpa, e.handle, {});
        }
        defer {
            s.mutex.lockUncancelable(s.env.io);
            _ = s.reserved.remove(e.handle);
            s.mutex.unlock(s.env.io);
        }

        var o = opts;
        o.sink = .{ .context = e, .emit = Entry.onEvent, .closed = Entry.onClosed };
        o.tool_handler = .{ .context = e, .call = Entry.onToolCall, .cancel = Entry.onToolCancel };
        e.session = switch (origin) {
            .provider => |p| try p.start(o, diag),
            .fork => |f| try f.from.fork(o, f.at_turn, diag),
        };

        s.mutex.lockUncancelable(s.env.io);
        const put = s.sessions.put(gpa, e.handle, e);
        s.mutex.unlock(s.env.io);
        put catch {
            e.session.deinit();
            return error.OutOfMemory;
        };
        return e;
    }

    pub fn handleTakenLocked(s: *Server, handle: []const u8) bool {
        return s.sessions.contains(handle) or s.reserved.contains(handle);
    }

    pub fn startResult(e: *Entry, a: Allocator) agent.Error!rpc.StartResult {
        return .{ .session = e.handle, .info = try e.session.info(a), .capabilities = e.session.capabilities };
    }

    pub fn provider(s: *Server, name: []const u8, diag: ?*Diagnostics) agent.Error!agent.Provider {
        s.mutex.lockUncancelable(s.env.io);
        defer s.mutex.unlock(s.env.io);
        if (!s.initialized) return errors.fail(diag, .invalid_params, "call initialize first", .{});
        return s.providers.get(name) orelse errors.fail(diag, .not_found, "provider \"{s}\" is not offered", .{name});
    }

    pub fn initialize(s: *Server, a: Allocator, p: rpc.InitializeParams, diag: ?*Diagnostics) agent.Error!rpc.InitializeResult {
        if (p.protocol_version != rpc.protocol_version)
            return errors.fail(diag, .invalid_params, "protocol version {d} is not supported (want {d})", .{ p.protocol_version, rpc.protocol_version });
        s.mutex.lockUncancelable(s.env.io);
        const already = s.initialized;
        s.mutex.unlock(s.env.io);
        if (already) return errors.fail(diag, .invalid_params, "already initialized", .{});

        var wanted: std.ArrayList(struct { []const u8, ?RawJson }) = .empty;
        if (p.providers) |m| {
            var it = m.map.iterator();
            while (it.next()) |kv| try wanted.append(a, .{ kv.key_ptr.*, kv.value_ptr.* });
        } else for (registry.default_names) |n| try wanted.append(a, .{ n, null });

        var created: std.StringArrayHashMapUnmanaged(agent.Provider) = .empty;
        errdefer {
            for (created.keys(), created.values()) |k, v| {
                v.deinit();
                s.env.gpa.free(k);
            }
            created.deinit(s.env.gpa);
        }
        for (wanted.items) |w| {
            const prov = try registry.create(s.env, w[0], w[1], diag);
            const key = s.env.gpa.dupe(u8, w[0]) catch |e| {
                prov.deinit();
                return e;
            };
            try created.put(s.env.gpa, key, prov);
        }

        const infos = try a.alloc(rpc.ProviderInfo, created.count());
        for (created.keys(), created.values(), infos) |key, prov, *info| info.* = .{ .name = key, .harness = prov.name(), .capabilities = prov.capabilities() };

        s.mutex.lockUncancelable(s.env.io);
        s.providers = created;
        s.initialized = true;
        s.mutex.unlock(s.env.io);

        // The keys and providers stay until shutdown, which stops the
        // readers first.
        for (s.providers.keys(), s.providers.values()) |key, prov| {
            if (prov.vtable.next_event == null) continue;
            s.readers.concurrent(s.env.io, readProviderEvents, .{ s, key, prov }) catch |e|
                log.warn("provider {s}: its events are not delivered: {t}", .{ key, e });
        }
        return .{ .protocol_version = rpc.protocol_version, .library_version = rpc.library_version, .providers = infos };
    }
};

/// A session the server owns.
pub const Entry = struct {
    server: *Server,
    handle_id: agent.Id = .{},
    /// `handle_id`'s text.
    handle: []const u8 = "",
    session: *Session,
    /// Guarded by the server mutex.
    refs: u32 = 0,
    removed: bool = false,

    order_mutex: Io.Mutex = .init,
    order_cond: Io.Condition = .init,
    next_ticket: u64 = 0,
    serving: u64 = 0,

    pub fn takeTicket(e: *Entry) u64 {
        const io = e.server.env.io;
        e.order_mutex.lockUncancelable(io);
        defer e.order_mutex.unlock(io);
        const t = e.next_ticket;
        e.next_ticket += 1;
        return t;
    }

    pub fn waitTurn(e: *Entry, ticket: u64) void {
        const io = e.server.env.io;
        e.order_mutex.lockUncancelable(io);
        defer e.order_mutex.unlock(io);
        while (e.serving != ticket) e.order_cond.waitUncancelable(io, &e.order_mutex);
    }

    pub fn doneTurn(e: *Entry) void {
        const io = e.server.env.io;
        e.order_mutex.lockUncancelable(io);
        defer e.order_mutex.unlock(io);
        e.serving += 1;
        e.order_cond.broadcast(io);
    }

    pub fn destroy(e: *Entry) void {
        e.session.deinit();
        const s = e.server;
        s.mutex.lockUncancelable(s.env.io);
        _ = s.reserved.remove(e.handle);
        s.mutex.unlock(s.env.io);
        s.env.gpa.destroy(e);
    }

    fn onEvent(ctx: ?*anyopaque, ev: *const types.Event) void {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        e.server.notify("session/event", rpc.EventNotification{ .session = e.handle, .event = ev.* });
    }

    fn onClosed(ctx: ?*anyopaque, err: ?types.ErrorInfo) void {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        e.server.notify("session/closed", rpc.ClosedNotification{ .session = e.handle, .@"error" = err });
    }

    fn onToolCancel(ctx: ?*anyopaque, call_id: []const u8) void {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        const s = e.server;
        s.mutex.lockUncancelable(s.env.io);
        var found = false;
        var calls = s.calls.valueIterator();
        while (calls.next()) |c| if (c.*.entry == e and std.mem.eql(u8, c.*.tool_call_id, call_id)) {
            c.*.done.set(s.env.io);
            found = true;
        };
        s.mutex.unlock(s.env.io);
        if (found) s.notify("tool/cancel", rpc.ToolCancelParams{ .session = e.handle, .call_id = call_id });
    }

    fn onToolCall(ctx: ?*anyopaque, arena: Allocator, call: types.ToolCallRequest) types.ToolResult {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        const result = e.server.callClient(arena, e, call.id, "tool/call", rpc.ToolCallParams{ .session = e.handle, .call = call }) orelse
            return types.ToolResult.err(arena, "the tool call was cancelled or the host could not run it") catch .out_of_memory;
        return json.parse(types.ToolResult, arena, result) catch
            types.ToolResult.err(arena, "the host returned an invalid tool result") catch .out_of_memory;
    }
};
