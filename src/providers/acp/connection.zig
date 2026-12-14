//! One agent process speaking JSON-RPC 2.0 over stdio: calls with
//! timeouts, requests whose answer runs a callback, notifications, answers
//! to the agent's own requests, and exit handling. Incoming requests and
//! notifications go to a `Handler` on the reader task, in arrival order.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const Process = kit.process.Process;
const log = std.log.scoped(.agent);

/// Receives what the agent sends on its own. Every function runs on the
/// reader task and must not block on the agent: a call made there waits
/// for an answer only the reader task can read.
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

/// Runs on the reader task when a `request` is answered, before any later
/// message is handled, or on the exit task with `closed`. Must not block.
pub const Reply = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, a: Allocator, answer: Answer) void,
};

const Call = struct {
    done: Io.Event = .unset,
    /// Set for `request`: the reader answers it and frees the slot.
    reply: ?Reply = null,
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
    env: agent.Env,
    provider: []const u8,
    handler: Handler,
    proc: *Process = undefined,
    next_id: std.atomic.Value(i64) = .init(0),

    mutex: Io.Mutex = .init,
    calls: std.AutoArrayHashMapUnmanaged(i64, *Call) = .empty,
    /// The process exited: calls fail at once with `end_error`.
    ended: bool = false,
    end_arena: std.heap.ArenaAllocator,
    end_error: ?types.ErrorInfo = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Scratch for the line the reader handles; reset after each line.
    line_arena: std.heap.ArenaAllocator,

    /// Starts the process. `opts.tap` is replaced by the handler's tap.
    pub fn start(env: agent.Env, opts: kit.process.Options, handler: Handler, diag: ?*Diagnostics) Error!*Connection {
        const gpa = env.gpa;
        const c = try gpa.create(Connection);
        c.* = .{ .env = env, .provider = opts.provider, .handler = handler, .end_arena = .init(gpa), .line_arena = .init(gpa) };
        errdefer {
            c.end_arena.deinit();
            c.line_arena.deinit();
            gpa.destroy(c);
        }
        var proc_opts = opts;
        proc_opts.tap = if (handler.tap != null) .{ .context = c, .line = onTap } else null;
        c.proc = try Process.start(env, proc_opts, .{ .context = c, .on_line = onLine, .on_exit = onExit }, diag);
        return c;
    }

    /// Stops the process: closes its input, waits up to `grace_ms`, then
    /// terminates it. Returns after the exit handler ran. Idempotent.
    pub fn stop(c: *Connection, grace_ms: i64) void {
        c.stopping.store(true, .release);
        c.proc.stop(grace_ms);
    }

    /// Frees the connection. Call after `stop`.
    pub fn destroy(c: *Connection) void {
        const gpa = c.env.gpa;
        c.proc.destroy();
        for (c.calls.values()) |slot| slot.destroy(gpa);
        c.calls.deinit(gpa);
        c.end_arena.deinit();
        c.line_arena.deinit();
        gpa.destroy(c);
    }

    pub fn hasExited(c: *Connection) bool {
        return c.proc.hasExited();
    }

    /// How the process ended, copied into `a`; for start-up failures.
    pub fn exitInfo(c: *Connection, a: Allocator) Allocator.Error!types.ErrorInfo {
        return c.proc.exitInfo(a);
    }

    // ------------------------------------------------------------ outgoing

    /// Sends a request and returns its raw result, allocated in `a`. Zero
    /// `timeout_ms` waits until the answer arrives or the process exits.
    /// An error answer fails with `protocol`, carrying the agent's message,
    /// `rpc_code`, and `data`.
    pub fn call(c: *Connection, method: []const u8, params: ?RawJson, timeout_ms: i64, a: Allocator, diag: ?*Diagnostics) Error!RawJson {
        const gpa = c.env.gpa;
        const io = c.env.io;
        const slot = try gpa.create(Call);
        defer slot.destroy(gpa);
        slot.* = .{};
        const id = c.nextId();
        const line = try requestLine(a, id, method, params);
        try c.register(id, slot, diag);
        c.proc.writeLine(line, diag) catch |e| {
            _ = c.forget(id);
            return e;
        };
        if (timeout_ms > 0 and !kit.waitEvent(io, &slot.done, timeout_ms) and c.forget(id))
            return errors.fail(diag, .timeout, "{s}: {s}: no answer within {d} ms", .{ c.provider, method, timeout_ms });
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

    /// Sends a request without waiting. `on_answer` runs when it is answered;
    /// without it the answer is dropped.
    pub fn request(c: *Connection, method: []const u8, params: ?RawJson, on_answer: ?Reply, diag: ?*Diagnostics) Error!void {
        const gpa = c.env.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const id = c.nextId();
        const line = try requestLine(arena.allocator(), id, method, params);
        if (on_answer == null) return c.proc.writeLine(line, diag);
        const slot = try gpa.create(Call);
        slot.* = .{ .reply = on_answer };
        c.register(id, slot, diag) catch |e| {
            slot.destroy(gpa);
            return e;
        };
        c.proc.writeLine(line, diag) catch |e| {
            if (c.forget(id)) slot.destroy(gpa);
            return e;
        };
    }

    pub fn notify(c: *Connection, method: []const u8, params: ?RawJson, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const method_json = try agent.json.quoteString(a, method);
        const line = if (params) |p|
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":{s},\"params\":{s}}}", .{ method_json, p.bytes })
        else
            try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":{s}}}", .{method_json});
        return c.proc.writeLine(line, diag);
    }

    /// Answers the agent's request `id` with `result`.
    pub fn reply(c: *Connection, id: RawJson, result: RawJson, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        return c.proc.writeLine(try std.fmt.allocPrint(arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id.bytes, result.bytes }), diag);
    }

    pub fn replyError(c: *Connection, id: RawJson, code: i64, message: []const u8, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ id.bytes, code, try agent.json.quoteString(a, message) });
        return c.proc.writeLine(line, diag);
    }

    fn nextId(c: *Connection) i64 {
        return c.next_id.fetchAdd(1, .monotonic) + 1;
    }

    fn register(c: *Connection, id: i64, slot: *Call, diag: ?*Diagnostics) Error!void {
        c.mutex.lockUncancelable(c.env.io);
        defer c.mutex.unlock(c.env.io);
        if (c.ended) return c.endedErrorLocked(diag);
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
        return errors.fail(diag, .closed, "{s}: the agent process ended", .{c.provider});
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
        const err = message.get("error");
        if (slot.reply) |r| {
            defer slot.destroy(gpa);
            const answer: Answer = if (!err.isNull()) .{ .rpc_error = .{
                .code = err.int("code"),
                .message = err.str("message"),
                .data = err.get("data").raw(a) catch null,
            } } else .{ .result = message.get("result") };
            return r.run(r.context, a, answer);
        }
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
            c.end_error = kit.clone(types.ErrorInfo, c.end_arena.allocator(), info) catch .{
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
            if (slot.reply) |r| {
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

fn requestLine(a: Allocator, id: i64, method: []const u8, params: ?RawJson) Allocator.Error![]const u8 {
    const method_json = try agent.json.quoteString(a, method);
    if (params) |p| return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s},\"params\":{s}}}", .{ id, method_json, p.bytes });
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s}}}", .{ id, method_json });
}

test "request lines carry jsonrpc 2.0 first" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{\"cwd\":\"/w\"}}", try requestLine(a, 3, "session/new", .of("{\"cwd\":\"/w\"}")));
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x\"}", try requestLine(a, 4, "x", null));
}

const TestHandler = struct {
    fn request(_: *anyopaque, _: Allocator, _: RawJson, _: []const u8, _: JsonView, _: []const u8) void {}
    fn notification(_: *anyopaque, _: Allocator, _: []const u8, _: JsonView, _: []const u8) void {}
    fn exit(_: *anyopaque, _: ?types.ErrorInfo) void {}
};

test "a call that runs out of memory before it is sent leaves no call behind" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const env: agent.Env = .{ .io = std.testing.io, .gpa = std.testing.allocator, .environ = std.testing.environ };
    var context: u8 = 0;
    const c = try Connection.start(env, .{ .provider = "test", .argv = &.{ "/bin/sh", "-c", "cat >/dev/null" } }, .{
        .context = &context,
        .request = TestHandler.request,
        .notification = TestHandler.notification,
        .exit = TestHandler.exit,
    }, null);
    defer c.destroy();
    defer c.stop(1000);
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, c.call("x", null, 0, failing.allocator(), null));
    try std.testing.expectEqual(@as(usize, 0), c.calls.count());
}
