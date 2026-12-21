//! The HTTP transport of a tool relay `Listener`: MCP Streamable HTTP
//! (protocol 2025-06-18) without sessions, for agents that take HTTP MCP
//! servers. Each request is authenticated with `Authorization: Bearer
//! <token>`; a POST to `/mcp` carries one JSON-RPC message, answered with
//! `application/json` (no event streams, no `Mcp-Session-Id`).
const std = @import("std");
const Io = std.Io;
const http = std.http;
const tool_relay = @import("tool_relay.zig");
const Listener = tool_relay.Listener;
const log = std.log.scoped(.agent);

/// The endpoint's path.
pub const path = "/mcp";

/// The `MCP-Protocol-Version` values a request may name. Without the header
/// a request counts as 2025-03-26, as the specification says.
const protocol_versions = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };

/// Whether a connection's first line starts an HTTP request this transport
/// answers (other methods on a later request get 405).
pub fn isRequestLine(line: []const u8) bool {
    for ([_][]const u8{ "POST ", "GET ", "DELETE " }) |method| {
        if (std.mem.startsWith(u8, line, method)) return true;
    }
    return false;
}

/// Answers requests on one connection, one at a time, until it closes or
/// a response closes it. `in` holds the first request from its start; its
/// buffer bounds a request head. `first_head` shuts the connection down
/// unless canceled first; it is canceled once the first head arrived.
/// `number` is the connection's number, set from the listener's counter at
/// the first authenticated request.
pub fn serve(l: *Listener, number: *u64, in: *Io.Reader, out: *Io.Writer, first_head: *Io.Future(bool)) void {
    const io = l.env.io;
    var server: http.Server = .init(in, out);
    var first = true;
    while (true) {
        var request = server.receiveHead() catch |e| switch (e) {
            error.HttpConnectionClosing, error.ReadFailed, error.HttpRequestTruncated => return,
            error.HttpHeadersOversize, error.HttpHeadersInvalid => {
                log.warn("tool relay http: {t}, closing", .{e});
                return;
            },
        };
        if (first) {
            first = false;
            if (first_head.cancel(io)) return;
        }
        if (!answer(l, number, &request)) return;
    }
}

/// Answers one request; whether the connection stays open for the next.
fn answer(l: *Listener, number: *u64, request: *http.Server.Request) bool {
    const head = request.head;
    const target = head.target[0 .. std.mem.indexOfScalar(u8, head.target, '?') orelse head.target.len];
    if (!std.mem.eql(u8, target, path)) return refuse(request, .not_found, &.{});
    var authorized = false;
    var authorizations: usize = 0;
    var origin = false;
    var version_ok = true;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            authorizations += 1;
            authorized = isBearer(l, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            origin = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) {
            version_ok = for (protocol_versions) |v| {
                if (std.mem.eql(u8, header.value, v)) break true;
            } else false;
        }
    }
    if (!authorized or authorizations != 1)
        return refuse(request, .unauthorized, &.{.{ .name = "www-authenticate", .value = "Bearer" }});
    // A browser page: loopback servers refuse them (DNS rebinding).
    if (origin) return refuse(request, .forbidden, &.{});
    if (head.method != .POST) return refuse(request, .method_not_allowed, &.{.{ .name = "allow", .value = "POST" }});
    if (!version_ok) return refuse(request, .bad_request, &.{});
    if (head.content_length) |n| if (n > tool_relay.max_line_bytes) return refuse(request, .payload_too_large, &.{});

    if (number.* == 0) number.* = l.connections.fetchAdd(1, .monotonic) + 1;
    var arena: std.heap.ArenaAllocator = .init(l.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body_reader = request.readerExpectContinue(&.{}) catch |e| switch (e) {
        error.HttpExpectationFailed => return refuse(request, .expectation_failed, &.{}),
        error.WriteFailed => return false,
    };
    const body = body_reader.allocRemaining(a, .limited(tool_relay.max_line_bytes)) catch |e| switch (e) {
        error.StreamTooLong => {
            log.warn("tool relay http connection {d}: a body over {d} bytes, closing", .{ number.*, tool_relay.max_line_bytes });
            return respond(request, .payload_too_large, "", false, &.{});
        },
        error.ReadFailed, error.OutOfMemory => return false,
    };
    const reply = l.handler.handle(l.handler.context, a, number.*, body);
    const valid = std.json.validate(a, body) catch return false;
    const json_type: []const http.Header = &.{.{ .name = "content-type", .value = "application/json" }};
    // The handler answers a message it cannot parse with a JSON-RPC parse
    // error; notifications and responses get no answer.
    if (!valid) return respond(request, .bad_request, reply orelse "", true, json_type);
    const content = reply orelse return respond(request, .accepted, "", true, &.{});
    return respond(request, .ok, content, true, json_type);
}

/// Answers before the body is read and closes the connection, so an
/// unauthenticated body is never read. No `100 Continue` is sent.
fn refuse(request: *http.Server.Request, status: http.Status, headers: []const http.Header) bool {
    request.head.expect = null;
    return respond(request, status, "", false, headers);
}

/// Writes the response; whether the connection stays open.
fn respond(request: *http.Server.Request, status: http.Status, content: []const u8, keep_alive: bool, headers: []const http.Header) bool {
    const reuse = keep_alive and request.head.keep_alive;
    request.respond(content, .{ .status = status, .keep_alive = reuse, .extra_headers = headers }) catch return false;
    return reuse and request.server.reader.state == .ready;
}

/// Whether `value` is `Bearer <token>`; the token is compared in constant
/// time.
fn isBearer(l: *const Listener, value: []const u8) bool {
    const scheme = "Bearer ";
    if (value.len != scheme.len + tool_relay.token_len) return false;
    if (!std.ascii.eqlIgnoreCase(value[0..scheme.len], scheme)) return false;
    return std.crypto.timing_safe.eql([tool_relay.token_len]u8, value[scheme.len..][0..tool_relay.token_len].*, l.token_hex);
}
