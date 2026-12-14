//! The ACP provider: drives any agent that speaks the Agent Client
//! Protocol (agentclientprotocol.com), such as `gemini --acp`,
//! `copilot --acp`, or `goose acp`, through its stdio JSON-RPC interface.
//! It speaks protocol version 1 and, when `Options.max_protocol_version`
//! is 2, version 2.
const std = @import("std");
const agent = @import("agent");
const options = @import("options.zig");
const provider = @import("provider.zig");

pub const name = "acp";
pub const Options = options.Options;
pub const SessionOptions = options.SessionOptions;
pub const TurnOptions = options.TurnOptions;
pub const create = provider.create;

test {
    _ = options;
    _ = provider;
    _ = @import("model.zig");
    _ = @import("negotiate.zig");
    _ = @import("decode.zig");
    _ = @import("encode.zig");
    _ = @import("config.zig");
    _ = @import("turn_end.zig");
    _ = @import("connection.zig");
    _ = @import("translate.zig");
    _ = @import("tests.zig");
    _ = @import("tests_requests.zig");
    _ = @import("tests_provider.zig");
    _ = @import("client_fs.zig");
    _ = @import("tests_client.zig");
}

test "registry creates named acp instances, and acp is not a default provider" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    var diag: agent.Diagnostics = .{};
    const p = try agent.registry.create(env, "acp:gemini", .of("{\"command\":[\"gemini\",\"--acp\"]}"), &diag);
    defer p.deinit();
    try std.testing.expectEqualStrings("acp", p.name());
    for (agent.registry.default_names) |n| try std.testing.expect(!std.mem.eql(u8, n, name));
}

test "start without a command fails with invalid_params" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = gpa, .environ = .empty };
    const p = try create(env, .{});
    defer p.deinit();
    var diag: agent.Diagnostics = .{};
    try std.testing.expectError(error.InvalidParams, p.start(.{}, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.info.?.message, "options.command is required") != null);
}
