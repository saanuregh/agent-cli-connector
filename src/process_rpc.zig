//! One process speaking JSON-RPC over stdio: calls with timeouts and
//! owners, requests whose answer runs a callback, notifications, answers
//! to the process's own requests, and exit handling. Incoming requests and
//! notifications go to a `Handler` on the reader task, in arrival order.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const json = @import("json.zig");
const errors = @import("errors.zig");
const process = @import("process.zig");
const Env = @import("runtime.zig").Env;
const clone = @import("clone.zig").clone;
const waitEvent = @import("providerkit.zig").waitEvent;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = json.JsonView;
const RawJson = json.RawJson;
const Process = process.Process;
const log = std.log.scoped(.agent);

pub const Dialect = enum {
    /// JSON-RPC 2.0: "jsonrpc":"2.0" first in every message.
    jsonrpc2,
    /// No "jsonrpc" member, as the Codex app-server speaks it; error
    /// replies put "error" before "id".
    lite,
};

/// The wire dialect and the texts of the errors the connection makes.
pub const Config = struct {
    dialect: Dialect = .jsonrpc2,
    /// "{provider}: {method}: {no_answer} {d} ms"
    no_answer: []const u8 = "no answer within",
    /// "{provider}: {ended}" when the process ended without an error, was
    /// stopped, or the call's owner was cancelled.
    ended: []const u8 = "the agent process ended",
};

/// Receives what the agent sends on its own. Every function runs on the
/// reader task and must not block on the agent: a call made there waits
/// for an answer only the reader task can read. The reader starts in
/// `Connection.run`, so a function can use the connection the caller
/// stored between `create` and `run`.
pub const Handler = struct {
    context: *anyopaque,
    /// A request to answer with `reply` or `replyError`; `id` is its JSON
    /// ID as sent.
    request: *const fn (context: *anyopaque, a: Allocator, id: RawJson, method: []const u8, params: JsonView, line: []const u8) void,
    notification: *const fn (context: *anyopaque, a: Allocator, method: []const u8, params: JsonView, line: []const u8) void,
    /// The process exited and every call failed; `err` is null after a
    /// clean exit. Runs once, after the last line.
    exit: *const fn (context: *anyopaque, err: ?types.ErrorInfo) void,
    /// Sees every line written (`sent`) and read.
    tap: ?*const fn (context: *anyopaque, sent: bool, line: []const u8) void = null,
};

/// A JSON-RPC error answer.
pub const RpcError = struct {
    code: i64 = 0,
    message: []const u8 = "",
    data: ?RawJson = null,
};

/// How a request was answered.
pub const Answer = union(enum) {
    result: JsonView,
    rpc_error: RpcError,
    /// The process exited first.
    closed,
};

/// Runs on the reader task when a request is answered, before any later
/// message is handled; for `request`, also on the exit task with `closed`.
/// Must not block.
pub const Reply = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, a: Allocator, answer: Answer) void,
};

pub const CallOptions = struct {
    /// Zero waits until the answer arrives or the process exits.
    timeout_ms: i64 = 0,
    /// `cancelOwner` fails the calls made with it.
    owner: ?*const anyopaque = null,
    /// Runs on the reader when the answer is read, before the caller wakes
    /// and before any later line. Never on timeout, exit, or cancel: the
    /// caller sees those. Must not block.
    on_answer: ?Reply = null,
};

const Call = struct {
    done: Io.Event = .unset,
    owner: ?*const anyopaque = null,
    on_answer: ?Reply = null,
    /// Set for `request`: nobody waits, so `on_answer` also gets `closed`,
    /// and whoever takes the slot frees it.
    detached: bool = false,
    /// The raw result, owned by the gpa.
    result: ?[]u8 = null,
    rpc_code: i64 = 0,
    rpc_message: ?[]u8 = null,
    rpc_data: ?[]u8 = null,
    closed: bool = false,
    /// The answer arrived but could not be copied.
    out_of_memory: bool = false,

    fn destroy(slot: *Call, gpa: Allocator) void {
        if (slot.result) |r| gpa.free(r);
        if (slot.rpc_message) |m| gpa.free(m);
        if (slot.rpc_data) |d| gpa.free(d);
        gpa.destroy(slot);
    }
};

pub const Connection = struct {
    env: Env,
    provider: []const u8,
    config: Config,
    handler: Handler,
    /// Set by `run`; null before it and after it failed.
    proc: ?*Process = null,
    next_id: std.atomic.Value(i64) = .init(0),

    mutex: Io.Mutex = .init,
    calls: std.AutoArrayHashMapUnmanaged(i64, *Call) = .empty,
    /// Owners whose calls fail (see `cancelOwner`).
    cancelled_owners: std.ArrayList(*const anyopaque) = .empty,
    /// The process exited: calls fail at once with `end_error`.
    ended: bool = false,
    end_arena: std.heap.ArenaAllocator,
    end_error: ?types.ErrorInfo = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Scratch for the line the reader handles; reset after each line.
    line_arena: std.heap.ArenaAllocator,

    /// Creates a connection without a process. Store it where the handler
    /// finds it, then call `run`.
    pub fn create(env: Env, provider: []const u8, config: Config, handler: Handler) Allocator.Error!*Connection {
        const c = try env.gpa.create(Connection);
        c.* = .{ .env = env, .provider = provider, .config = config, .handler = handler, .end_arena = .init(env.gpa), .line_arena = .init(env.gpa) };
        return c;
    }

    /// Starts the process and its reader. `opts.provider` and `opts.tap`
    /// are replaced by the connection's. After a failure, only `stop` and
    /// `destroy` remain to call.
    pub fn run(c: *Connection, opts: process.Options, diag: ?*Diagnostics) Error!void {
        var proc_opts = opts;
        proc_opts.provider = c.provider;
        proc_opts.tap = if (c.handler.tap != null) .{ .context = c, .line = onTap } else null;
        const proc = try Process.spawn(c.env, proc_opts, .{ .context = c, .on_line = onLine, .on_exit = onExit }, diag);
        c.proc = proc;
        proc.run(diag) catch |e| {
            // `run` stopped every task it started, so no handler still runs.
            c.proc = null;
            proc.destroy();
            return e;
        };
    }

    /// Stops the process: closes its input, waits up to `grace_ms`, then
    /// terminates it. Returns after the exit handler ran. Idempotent.
    pub fn stop(c: *Connection, grace_ms: i64) void {
        c.stopping.store(true, .release);
        if (c.proc) |proc| proc.stop(grace_ms);
    }

    /// Frees the connection. Call after `stop`, unless `run` failed or was
    /// never called.
    pub fn destroy(c: *Connection) void {
        const gpa = c.env.gpa;
        if (c.proc) |proc| proc.destroy();
        for (c.calls.values()) |slot| slot.destroy(gpa);
        c.calls.deinit(gpa);
        c.cancelled_owners.deinit(gpa);
        c.end_arena.deinit();
        c.line_arena.deinit();
        gpa.destroy(c);
    }

    pub fn hasExited(c: *Connection) bool {
        return c.proc.?.hasExited();
    }

    /// How the process ended, copied into `a`; for start-up failures.
    pub fn exitInfo(c: *Connection, a: Allocator) Allocator.Error!types.ErrorInfo {
        return c.proc.?.exitInfo(a);
    }

    /// The exit error that calls fail with; null while the process runs,
    /// after a clean exit, and after `stop`. Valid until `destroy`.
    pub fn endError(c: *Connection) ?types.ErrorInfo {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        return c.end_error;
    }

    // ------------------------------------------------------------ outgoing

    /// Sends a request and returns its raw result, allocated in `a`. An
    /// error answer fails with `protocol`, carrying the process's message,
    /// `rpc_code`, and `data`.
    pub fn call(c: *Connection, method: []const u8, params: ?RawJson, opts: CallOptions, a: Allocator, diag: ?*Diagnostics) Error!RawJson {
        const gpa = c.env.gpa;
        const io = c.env.io;
        const slot = try gpa.create(Call);
        defer slot.destroy(gpa);
        slot.* = .{ .owner = opts.owner, .on_answer = opts.on_answer };
        const id = c.nextId();
        const line = try requestLine(a, c.config.dialect, id, method, params);
        try c.register(id, slot, diag);
        c.proc.?.writeLine(line, diag) catch |e| {
            // A failed write can race the exit task, which may already hold
            // the slot; it must be done with it before the slot is freed.
            if (!c.forget(id)) slot.done.waitUncancelable(io);
            return e;
        };
        if (opts.timeout_ms > 0 and !waitEvent(io, &slot.done, opts.timeout_ms) and c.forget(id))
            return errors.fail(diag, .timeout, "{s}: {s}: {s} {d} ms", .{ c.provider, method, c.config.no_answer, opts.timeout_ms });
        // Also reached when the reader took the call as the timeout fired:
        // its answer is on the way.
        slot.done.waitUncancelable(io);
        if (slot.out_of_memory) return error.OutOfMemory;
        if (slot.closed) return c.endedError(diag);
        if (slot.rpc_message) |message| return errors.failWith(diag, .{
            .kind = .protocol,
            .message = message,
            .rpc_code = slot.rpc_code,
            .data = if (slot.rpc_data) |bytes| RawJson.of(bytes) else null,
        });
        return .{ .bytes = try a.dupe(u8, slot.result orelse "null") };
    }

    /// Sends a request without waiting. `on_answer` gets the answer, or
    /// `closed` on exit; without it the answer is dropped.
    pub fn request(c: *Connection, method: []const u8, params: ?RawJson, on_answer: ?Reply, diag: ?*Diagnostics) Error!void {
        const gpa = c.env.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const id = c.nextId();
        const line = try requestLine(arena.allocator(), c.config.dialect, id, method, params);
        if (on_answer == null) return c.proc.?.writeLine(line, diag);
        const slot = try gpa.create(Call);
        slot.* = .{ .on_answer = on_answer, .detached = true };
        c.register(id, slot, diag) catch |e| {
            slot.destroy(gpa);
            return e;
        };
        c.proc.?.writeLine(line, diag) catch |e| {
            if (c.forget(id)) slot.destroy(gpa);
            return e;
        };
    }

    pub fn notify(c: *Connection, method: []const u8, params: ?RawJson, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        return c.proc.?.writeLine(try notificationLine(arena.allocator(), c.config.dialect, method, params), diag);
    }

    /// Answers the process's request `id` with `result`.
    pub fn reply(c: *Connection, id: RawJson, result: RawJson, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        return c.proc.?.writeLine(try resultLine(arena.allocator(), c.config.dialect, id, result), diag);
    }

    pub fn replyError(c: *Connection, id: RawJson, code: i64, message: []const u8, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        return c.proc.?.writeLine(try errorLine(arena.allocator(), c.config.dialect, id, code, message), diag);
    }

    /// Fails the calls `owner` is waiting for, and those it makes until
    /// `restoreOwner`, so a closing owner does not wait for answers.
    pub fn cancelOwner(c: *Connection, owner: *const anyopaque) void {
        const io = c.env.io;
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        if (std.mem.indexOfScalar(*const anyopaque, c.cancelled_owners.items, owner) == null) {
            // Without the record, a later call waits until the process
            // answers it.
            c.cancelled_owners.append(c.env.gpa, owner) catch log.err("{s}: out of memory: calls of a closing session are not refused", .{c.provider});
        }
        var i: usize = 0;
        while (i < c.calls.count()) {
            const slot = c.calls.values()[i];
            if (slot.owner == owner) {
                slot.closed = true;
                c.calls.swapRemoveAt(i);
                slot.done.set(io);
            } else i += 1;
        }
    }

    /// Lets `owner` make calls again after `cancelOwner`.
    pub fn restoreOwner(c: *Connection, owner: *const anyopaque) void {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        if (std.mem.indexOfScalar(*const anyopaque, c.cancelled_owners.items, owner)) |i| _ = c.cancelled_owners.swapRemove(i);
    }

    fn nextId(c: *Connection) i64 {
        return c.next_id.fetchAdd(1, .monotonic) + 1;
    }

    fn register(c: *Connection, id: i64, slot: *Call, diag: ?*Diagnostics) Error!void {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        if (c.ended) return c.endedErrorLocked(diag);
        if (slot.owner) |owner| if (std.mem.indexOfScalar(*const anyopaque, c.cancelled_owners.items, owner) != null)
            return c.endedErrorLocked(diag);
        try c.calls.put(c.env.gpa, id, slot);
    }

    /// Removes an unanswered call; false when the reader took it meanwhile.
    fn forget(c: *Connection, id: i64) bool {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        return c.calls.swapRemove(id);
    }

    fn endedError(c: *Connection, diag: ?*Diagnostics) Error {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        return c.endedErrorLocked(diag);
    }

    fn endedErrorLocked(c: *Connection, diag: ?*Diagnostics) Error {
        if (c.end_error) |info| return errors.failWith(diag, info);
        return errors.fail(diag, .closed, "{s}: {s}", .{ c.provider, c.config.ended });
    }

    // ------------------------------------------------------------ incoming

    fn onTap(context: *anyopaque, sent: bool, line: []const u8) void {
        const c: *Connection = @ptrCast(@alignCast(context));
        if (c.handler.tap) |tap| tap(c.handler.context, sent, line);
    }

    fn onLine(context: *anyopaque, line: []const u8) void {
        const c: *Connection = @ptrCast(@alignCast(context));
        defer _ = c.line_arena.reset(.retain_capacity);
        const a = c.line_arena.allocator();
        const message = JsonView.parseBytes(a, line);
        if (message.object() == null) {
            log.warn("{s}: ignoring output that is not a JSON object", .{c.provider});
            return;
        }
        const method = message.str("method");
        const id = message.get("id");
        if (method.len == 0) {
            if (!id.isNull()) c.onAnswer(a, message);
            return;
        }
        const params = message.get("params");
        if (id.isNull()) return c.handler.notification(c.handler.context, a, method, params, line);
        const id_raw = (id.raw(a) catch return log.err("{s}: out of memory: request {s} dropped", .{ c.provider, method })).?;
        c.handler.request(c.handler.context, a, id_raw, method, params, line);
    }

    fn onAnswer(c: *Connection, a: Allocator, message: JsonView) void {
        const io = c.env.io;
        const gpa = c.env.gpa;
        const id = message.get("id");
        if (id.v.? != .integer) return;
        c.mutex.lockUncancelable(io);
        const slot = (c.calls.fetchSwapRemove(id.v.?.integer) orelse {
            c.mutex.unlock(io);
            return;
        }).value;
        c.mutex.unlock(io);
        if (slot.on_answer) |r| {
            const err = message.get("error");
            const answer: Answer = if (!err.isNull()) .{ .rpc_error = .{
                .code = err.int("code"),
                .message = err.str("message"),
                .data = err.get("data").raw(a) catch null,
            } } else .{ .result = message.get("result") };
            r.run(r.context, a, answer);
        }
        if (slot.detached) return slot.destroy(gpa);
        copyAnswer(gpa, a, slot, message) catch {
            log.err("{s}: out of memory: the answer to request {d} was lost", .{ c.provider, id.v.?.integer });
            slot.out_of_memory = true;
        };
        slot.done.set(io);
    }

    /// Copies the answer into `slot`, whose `destroy` frees it.
    fn copyAnswer(gpa: Allocator, a: Allocator, slot: *Call, message: JsonView) Allocator.Error!void {
        const err = message.get("error");
        if (!err.isNull()) {
            slot.rpc_code = err.int("code");
            slot.rpc_message = try gpa.dupe(u8, err.str("message"));
            if (!err.get("data").isNull()) {
                const data = try err.get("data").raw(a);
                slot.rpc_data = try gpa.dupe(u8, if (data) |raw| raw.bytes else "null");
            }
        } else {
            const result = try message.get("result").raw(a);
            slot.result = try gpa.dupe(u8, if (result) |raw| raw.bytes else "null");
        }
    }

    fn onExit(context: *anyopaque, err: ?types.ErrorInfo) void {
        const c: *Connection = @ptrCast(@alignCast(context));
        const io = c.env.io;
        const gpa = c.env.gpa;
        c.mutex.lockUncancelable(io);
        c.ended = true;
        if (!c.stopping.load(.acquire)) if (err) |info| {
            c.end_error = clone(types.ErrorInfo, c.end_arena.allocator(), info) catch .{
                .kind = info.kind,
                .rpc_code = info.rpc_code,
                .http_status = info.http_status,
                .retryable = info.retryable,
                .message = "the agent process exited (out of memory copying how)",
            };
        };
        // Taken whole, so failing every call needs no memory.
        var calls = c.calls;
        c.calls = .empty;
        c.mutex.unlock(io);
        defer calls.deinit(gpa);
        for (calls.values()) |slot| {
            if (slot.detached) {
                const r = slot.on_answer.?;
                r.run(r.context, c.line_arena.allocator(), .closed);
                slot.destroy(gpa);
            } else {
                slot.closed = true;
                slot.done.set(io);
            }
        }
        _ = c.line_arena.reset(.retain_capacity);
        c.handler.exit(c.handler.context, if (c.stopping.load(.acquire)) null else err);
    }
};

pub fn requestLine(a: Allocator, dialect: Dialect, id: i64, method: []const u8, params: ?RawJson) Allocator.Error![]const u8 {
    const method_json = try json.quoteString(a, method);
    const version = versionMember(dialect);
    if (params) |p| return std.fmt.allocPrint(a, "{{{s}\"id\":{d},\"method\":{s},\"params\":{s}}}", .{ version, id, method_json, p.bytes });
    return std.fmt.allocPrint(a, "{{{s}\"id\":{d},\"method\":{s}}}", .{ version, id, method_json });
}

pub fn notificationLine(a: Allocator, dialect: Dialect, method: []const u8, params: ?RawJson) Allocator.Error![]const u8 {
    const method_json = try json.quoteString(a, method);
    const version = versionMember(dialect);
    if (params) |p| return std.fmt.allocPrint(a, "{{{s}\"method\":{s},\"params\":{s}}}", .{ version, method_json, p.bytes });
    return std.fmt.allocPrint(a, "{{{s}\"method\":{s}}}", .{ version, method_json });
}

pub fn resultLine(a: Allocator, dialect: Dialect, id: RawJson, result: RawJson) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{{s}\"id\":{s},\"result\":{s}}}", .{ versionMember(dialect), id.bytes, result.bytes });
}

pub fn errorLine(a: Allocator, dialect: Dialect, id: RawJson, code: i64, message: []const u8) Allocator.Error![]const u8 {
    const message_json = try json.quoteString(a, message);
    return switch (dialect) {
        .jsonrpc2 => std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id.bytes, code, message_json }),
        .lite => std.fmt.allocPrint(a, "{{\"error\":{{\"code\":{d},\"message\":{s}}},\"id\":{s}}}", .{ code, message_json, id.bytes }),
    };
}

fn versionMember(dialect: Dialect) []const u8 {
    return switch (dialect) {
        .jsonrpc2 => "\"jsonrpc\":\"2.0\",",
        .lite => "",
    };
}
