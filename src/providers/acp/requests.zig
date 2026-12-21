//! Requests from the agent: permissions and elicitations become uniform
//! request events, client fs and terminal requests are served when their
//! option is on, every other request becomes a `native_request`, and
//! `respond` sends their answers. Requests the agent withdraws with
//! `$/cancel_request`, and those of an interrupted turn, are answered
//! cancelled and withdrawn.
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
const ObjectBuilder = agent.json.ObjectBuilder;
const Session = agent.Session;
const log = std.log.scoped(.agent);

const model = @import("model.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");
const translate_tools = @import("translate_tools.zig");
const host_tool = @import("host_tool.zig");
const client_fs = @import("client_fs.zig");
const client_terminals = @import("client_terminals.zig");
const AcpSession = @import("session.zig").AcpSession;

/// The requests with a uniform meaning. Others become `native_request`
/// events, unless `clientRequest` answers them.
const Method = enum {
    @"session/request_permission",
    @"elicitation/create",
    // Older names, answered in the nested shape (`legacyElicitation`).
    @"session/elicitation",
    @"_session/elicitation",
};

/// Whether an elicitation came under an older name, whose answer nests
/// the action: `{"action":{"action":...,"content":...},"_meta":...}`.
fn legacyElicitation(method: []const u8) bool {
    return std.mem.eql(u8, method, "session/elicitation") or std.mem.eql(u8, method, "_session/elicitation");
}

/// Turns a request from the agent into a request event, or answers it.
/// Runs on the reader task. A request that cannot be handled is answered
/// with `-32603`.
pub fn handle(acp: *AcpSession, a: Allocator, id: RawJson, method: []const u8, params: JsonView, line: []const u8) void {
    handleInner(acp, a, id, method, params, line) catch |e| {
        log.warn("acp: handling request {s} failed: {t}", .{ method, e });
        const conn = acp.conn orelse return;
        var diag: Diagnostics = .{};
        conn.replyError(id, -32603, @errorName(e), &diag) catch |reply_error|
            log.err("acp: refusing request {s} failed: {s}", .{ method, Diagnostics.of(&diag, reply_error).message });
    };
}

fn handleInner(acp: *AcpSession, a: Allocator, id: RawJson, method: []const u8, params: JsonView, line: []const u8) !void {
    if (try clientRequest(acp, id, method, params)) return;
    const key = try requestKey(a, id);
    const native = try nativeData(a, id, method, params);
    const raw: RawJson = .of(line);
    const known = std.meta.stringToEnum(Method, method) orelse return nativeRequest(acp, a, key, method, params, raw, native);
    switch (known) {
        .@"session/request_permission" => try permission(acp, a, key, params, raw, native),
        .@"elicitation/create", .@"session/elicitation", .@"_session/elicitation" => {
            const Mode = enum { form, url };
            const mode = std.meta.stringToEnum(Mode, params.str("mode")) orelse
                return nativeRequest(acp, a, key, method, params, raw, native);
            const schema = params.get("requestedSchema");
            acp.rt().request(.{ .elicitation_request = .{
                .id = key,
                .message = params.str("message"),
                .mode = switch (mode) {
                    .form => .form,
                    .url => .url,
                },
                .schema = try schema.raw(a),
                .url = params.str("url"),
                .elicitation_id = params.str("elicitationId"),
                .title = schema.str("title"),
                .description = schema.str("description"),
            } }, raw, native);
        },
    }
}

/// The requests the client serves itself when its option is on.
const ClientMethod = union(enum) {
    fs: client_fs.Method,
    terminal: client_terminals.Method,

    fn of(method: []const u8) ?ClientMethod {
        if (std.meta.stringToEnum(client_fs.Method, method)) |m| return .{ .fs = m };
        if (std.meta.stringToEnum(client_terminals.Method, method)) |m| return .{ .terminal = m };
        return null;
    }
};

/// Answers the requests the client serves itself (client fs and
/// terminals), on a session task so slow work never holds up the reader,
/// and returns true; returns false to pass the request on as a
/// `native_request`.
fn clientRequest(acp: *AcpSession, id: RawJson, method: []const u8, params: JsonView) !bool {
    const known = ClientMethod.of(method) orelse return false;
    const opts = acp.provider.options;
    const on = switch (known) {
        .fs => opts.client_fs,
        .terminal => opts.client_terminal,
    };
    if (!on or acp.agent.generation != .v1) return false;
    const job = try ClientJob.create(acp.gpa, id, known, params);
    // The turn's timers pause until the answer is sent.
    _ = acp.host_work.fetchAdd(1, .acq_rel);
    acp.rt().spawn(ClientJob.run, .{ job, acp }) catch |e| {
        _ = acp.host_work.fetchSub(1, .acq_rel);
        job.destroy();
        return e;
    };
    return true;
}

/// A client request, owned by its session task.
const ClientJob = struct {
    arena: std.heap.ArenaAllocator,
    id: RawJson,
    method: ClientMethod,
    params: JsonView,

    fn create(gpa: Allocator, id: RawJson, method: ClientMethod, params: JsonView) Allocator.Error!*ClientJob {
        const job = try gpa.create(ClientJob);
        job.* = .{ .arena = .init(gpa), .id = undefined, .method = method, .params = undefined };
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.id = .of(try a.dupe(u8, id.bytes));
        job.params = JsonView.parseBytes(a, if (try params.raw(a)) |raw| raw.bytes else "null");
        return job;
    }

    fn destroy(job: *ClientJob) void {
        const gpa = job.arena.child_allocator;
        job.arena.deinit();
        gpa.destroy(job);
    }

    fn run(job: *ClientJob, acp: *AcpSession) Io.Cancelable!void {
        defer _ = acp.host_work.fetchSub(1, .acq_rel);
        defer job.destroy();
        const a = job.arena.allocator();
        const outcome = job.serve(acp, a) catch |e| switch (e) {
            // The session closed while the request waited.
            error.Canceled => return error.Canceled,
            error.OutOfMemory => client_fs.Outcome{ .failure = .{ .code = -32603, .message = "acp: out of memory" } },
        };
        const conn = acp.conn orelse return;
        var diag: Diagnostics = .{};
        switch (outcome) {
            .result => |result| conn.reply(job.id, result, &diag) catch |e|
                log.warn("acp: answering {t} failed: {s}", .{ job.method, Diagnostics.of(&diag, e).message }),
            .failure => |f| {
                if (f.denied) acp.rt().emitPayload(.{ .notice = .{ .level = .warning, .code = types.notice_code.permission_denied, .message = f.message } }, null);
                conn.replyError(job.id, f.code, f.message, &diag) catch |e|
                    log.warn("acp: refusing {t} failed: {s}", .{ job.method, Diagnostics.of(&diag, e).message });
            },
        }
    }

    fn serve(job: *ClientJob, acp: *AcpSession, a: Allocator) (Allocator.Error || Io.Cancelable)!client_fs.Outcome {
        const session_id = job.params.str("sessionId");
        if (!std.mem.eql(u8, session_id, acp.session_id))
            return .{ .failure = .{ .code = client_fs.invalid_params, .message = try std.fmt.allocPrint(a, "acp: unknown session \"{s}\"", .{session_id}) } };
        return switch (job.method) {
            .fs => |m| client_fs.serve(acp.io, a, acp.roots, m, job.params),
            .terminal => |m| client_terminals.serve(acp, a, m, job.params),
        };
    }
};

fn nativeRequest(acp: *AcpSession, a: Allocator, key: []const u8, method: []const u8, params: JsonView, raw: RawJson, native: []const u8) !void {
    acp.rt().request(.{ .native_request = .{ .id = key, .method = method, .params = try params.raw(a) } }, raw, native);
}

/// The request ID events and answers use: a string ID as is, any other ID
/// as written.
fn requestKey(a: Allocator, id: RawJson) Allocator.Error![]const u8 {
    const value = agent.json.parseValue(a, id.bytes) orelse return id.bytes;
    return switch (value) {
        .string => |s| s,
        else => id.bytes,
    };
}

/// The provider data kept with a pending request: its JSON-RPC ID, method,
/// and params.
fn nativeData(a: Allocator, id: RawJson, method: []const u8, params: JsonView) Allocator.Error![]const u8 {
    var out: ObjectBuilder = .init(a);
    try out.put("id", agent.json.parseValue(a, id.bytes) orelse .null);
    try out.str("method", method);
    try out.put("params", params.v orelse .null);
    return agent.json.encodeValue(a, out.value());
}

// ---------------------------------------------------------------- permission

/// What the session's translator knows of a tool call.
const KnownTool = struct {
    name: []const u8 = "",
    display_name: []const u8 = "",
    kind: types.ToolKind = .other,
    acp_kind: ?model.ToolKind = null,
    path: []const u8 = "",
    input: ?RawJson = null,
    changes: []const types.FileChange = &.{},
};

fn knownTool(acp: *AcpSession, a: Allocator, id: []const u8) Allocator.Error!?KnownTool {
    if (id.len == 0) return null;
    acp.lock();
    defer acp.unlock();
    for (acp.translator.tools.items) |t| if (std.mem.eql(u8, t.item.id, id)) {
        const tool = t.item.tool.?;
        return try kit.clone(KnownTool, a, .{
            .name = tool.name,
            .display_name = tool.display_name,
            .kind = tool.kind,
            .acp_kind = t.acp_kind,
            .path = tool.path,
            .input = tool.input,
            .changes = t.changes.items,
        });
    };
    return null;
}

fn permission(acp: *AcpSession, a: Allocator, key: []const u8, params: JsonView, raw: RawJson, native: []const u8) !void {
    var diag: Diagnostics = .{};
    const ask = decode.permission(a, acp.agent.generation, params, &diag) catch |e| {
        log.warn("acp: session/request_permission: {s}", .{Diagnostics.of(&diag, e).message});
        return e;
    };
    var out: types.PermissionRequest = .{
        .id = key,
        .input = try params.raw(a),
        .title = ask.title,
        .description = ask.description,
        .decisions = try encode.permissionDecisions(a, ask.options),
    };
    switch (ask.subject) {
        .none, .other => {},
        .command => |c| {
            out.kind = .command;
            out.command = c.command;
            out.cwd = c.cwd;
            out.tool_call_id = c.tool_call_id;
        },
        .tool_call => |patch| try fromToolCall(acp, a, &out, patch, host_tool.requestMeta(acp.agent.generation, params)),
    }
    acp.rt().request(.{ .permission_request = out }, raw, native);
}

/// Fills `out` from the tool call a permission names, completed by what
/// earlier updates said of it. `meta` is the tool call's `_meta`.
fn fromToolCall(acp: *AcpSession, a: Allocator, out: *types.PermissionRequest, patch: model.ToolCallPatch, meta: JsonView) !void {
    const known = try knownTool(acp, a, patch.tool_call_id) orelse KnownTool{};
    if (acp.tools_listener != null) out.host_tool = host_tool.find(a, acp.cfg.tools, patch, meta, .{
        .kind = known.acp_kind,
        .name = known.name,
        .title = known.display_name,
        .input = known.input,
    });
    out.tool_call_id = patch.tool_call_id;
    out.tool_name = switch (patch.name) {
        .set => |v| v,
        .keep, .clear => known.name,
    };
    if (out.title.len == 0) out.title = switch (patch.title) {
        .set => |v| v,
        .keep, .clear => known.display_name,
    };
    out.kind = switch (patch.kind) {
        .set => |k| switch (k) {
            .execute => .command,
            .edit, .delete, .move => .file_change,
            .read, .search, .think, .fetch, .switch_mode, .other, .unknown => .tool,
        },
        .keep, .clear => switch (known.kind) {
            .shell => .command,
            .edit => .file_change,
            else => .tool,
        },
    };
    const input: ?RawJson = switch (patch.raw_input) {
        .set => |v| v,
        .keep, .clear => known.input,
    };
    if (out.kind == .command) if (agent.json.valueOf(a, input)) |value| {
        const view: JsonView = .of(value);
        const command = view.get("command");
        out.command = if (command.len() > 0) try std.mem.join(a, " ", try command.strings(a)) else command.string();
        out.cwd = view.str("cwd");
    };
    var changes: std.ArrayList(types.FileChange) = .empty;
    switch (patch.content) {
        .set => |list| for (list) |content| switch (content) {
            .diff => |d| for (d.changes) |change| try changes.append(a, try translate_tools.fileChange(a, change, d.patch)),
            else => {},
        },
        .keep, .clear => {},
    }
    out.changes = if (changes.items.len > 0) changes.items else known.changes;
    var paths: std.ArrayList([]const u8) = .empty;
    switch (patch.locations) {
        .set => |list| for (list) |location| try paths.append(a, location.path),
        .keep, .clear => if (known.path.len > 0) try paths.append(a, known.path),
    }
    out.paths = paths.items;
}

// ---------------------------------------------------------------- answers

/// Answers a pending request natively.
pub fn respond(session: *Session, pending: *const kit.Pending, response: types.Response, diag: ?*Diagnostics) Error!void {
    const acp = AcpSession.of(session);
    const conn = acp.conn orelse return errors.fail(diag, .closed, "acp: no agent process", .{});
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const native = JsonView.parseBytes(a, pending.native);
    const id = (try native.get("id").raw(a)) orelse RawJson.of("null");
    const params = native.get("params");
    switch (response) {
        .permission => |answer| {
            if (answer.updated_input != null and answer.native == null and answer.decision != .deny and answer.decision != .cancel)
                return errors.unsupported(diag, @import("root.zig").name, "permission response updated_input");
            const gen = acp.agent.generation;
            const ask = try decode.permission(a, gen, params, diag);
            const outcome = try encode.permissionOutcome(a, ask, answer, gen, diag);
            try conn.reply(id, outcome.result, diag);
            // The agent learns of the cancel through session/cancel; the
            // turn ends when it says so.
            if (outcome.cancel_turn and acp.beginInterrupt("").isEmpty()) acp.sendCancel();
        },
        .elicitation => |answer| {
            var action: ObjectBuilder = .init(a);
            try action.str("action", @tagName(answer.action));
            if (answer.action == .accept) if (agent.json.valueOf(a, answer.content)) |content| try action.put("content", content);
            const legacy = legacyElicitation(native.str("method"));
            var out: ObjectBuilder = if (legacy) .init(a) else action;
            if (legacy) try out.put("action", action.value());
            if (agent.json.valueOf(a, answer.mcp_meta)) |meta| try out.put("_meta", meta);
            try conn.reply(id, try out.toRaw(), diag);
        },
        .native => |answer| {
            if (answer.@"error") |failure| return conn.replyError(id, failure.code, failure.message, diag);
            const result = answer.result orelse RawJson.of("null");
            if (agent.json.parseValue(a, result.bytes) == null) return errors.fail(diag, .invalid_answer, "acp: the native result is not JSON", .{});
            try conn.reply(id, result, diag);
        },
        // The runtime refuses answers of another kind; ACP has no
        // user-input request.
        .user_input => return errors.fail(diag, .invalid_answer, "acp: request {s} takes no user input", .{pending.id.slice()}),
    }
}

/// Answers every pending permission and elicitation cancelled and
/// withdraws it, for an interrupted turn.
pub fn cancelPending(acp: *AcpSession) void {
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const pending = acp.rt().pendingRequests(arena.allocator()) catch
        return log.err("acp: out of memory: the pending requests of an interrupted turn stay open", .{});
    for (pending) |ev| switch (ev.payload) {
        .permission_request => |r| cancelRequest(acp, r.id),
        .elicitation_request => |r| cancelRequest(acp, r.id),
        else => {},
    };
}

/// `$/cancel_request`: the agent no longer waits for request
/// `requestId`. A request that is not pending is ignored.
pub fn cancelRequested(acp: *AcpSession, a: Allocator, params: JsonView) void {
    const id = params.get("requestId").raw(a) catch return log.err("acp: out of memory: a $/cancel_request was lost", .{});
    const key = requestKey(a, id orelse return) catch return log.err("acp: out of memory: a $/cancel_request was lost", .{});
    cancelRequest(acp, key);
}

/// Withdraws pending request `key` and answers it cancelled: a
/// permission with the `cancelled` outcome, an elicitation with the
/// `cancel` action, and any other request with `-32800`.
fn cancelRequest(acp: *AcpSession, key: []const u8) void {
    var diag: Diagnostics = .{};
    acp.rt().answer(key, acp, &diag, answerCancelled) catch |e| switch (e) {
        // Answered or withdrawn meanwhile, or never pending.
        error.RequestDone => {},
        else => log.err("acp: answering request {s} cancelled failed: {s}", .{ key, Diagnostics.of(&diag, e).message }),
    };
}

fn answerCancelled(acp: *AcpSession, pending: *const kit.Pending, diag: ?*Diagnostics) Error!void {
    // Withdrawn first, so the request ends withdrawn even when the answer
    // cannot be sent.
    acp.rt().withdrawRequest(pending.id.slice());
    const conn = acp.conn orelse return errors.fail(diag, .closed, "acp: no agent process", .{});
    var arena: std.heap.ArenaAllocator = .init(acp.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const native = JsonView.parseBytes(a, pending.native);
    const id = (try native.get("id").raw(a)) orelse RawJson.of("null");
    return switch (pending.kind) {
        .permission => conn.reply(id, .of("{\"outcome\":{\"outcome\":\"cancelled\"}}"), diag),
        .elicitation => conn.reply(id, if (legacyElicitation(native.str("method"))) .of("{\"action\":{\"action\":\"cancel\"}}") else .of("{\"action\":\"cancel\"}"), diag),
        .native, .user_input => conn.replyError(id, model.RpcError.request_cancelled_code, "Request cancelled", diag),
    };
}

test "request keys keep string IDs and write other IDs as sent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("r1", try requestKey(a, .of("\"r1\"")));
    try std.testing.expectEqualStrings("7", try requestKey(a, .of("7")));
    try std.testing.expectEqualStrings(
        \\{"id":"r1","method":"x","params":{"n":1}}
    , try nativeData(a, .of("\"r1\""), "x", JsonView.parseBytes(a, "{\"n\":1}")));
}
