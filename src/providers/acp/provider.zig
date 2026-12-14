//! The ACP provider: options, static capabilities, and the operations
//! that need no session.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const kit = agent.providerkit;
const errors = kit.errors;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const options = @import("options.zig");
const acp_session = @import("session.zig");

const name = @import("root.zig").name;

pub const Provider = struct {
    env: agent.Env,
    arena: std.heap.ArenaAllocator,
    options: options.Options,

    pub fn of(ptr: *anyopaque) *Provider {
        return @ptrCast(@alignCast(ptr));
    }
};

/// The upper bound: what the library can do with an agent that advertises
/// everything. Each session narrows it to what its agent advertised.
pub const capabilities: types.Capabilities = .{
    .streaming = true,
};

const vtable: kit.ProviderVTable = .{
    .name = name,
    .capabilities = capabilities,
    .session = &acp_session.vtable,
    .start = start,
    .deinit = deinit,
};

/// Creates the provider. Options are checked when first used, because
/// `registry.create` reports `create` errors without details.
pub fn create(env: agent.Env, opts: options.Options) !agent.Provider {
    const provider = try env.gpa.create(Provider);
    provider.* = .{ .env = env, .arena = .init(env.gpa), .options = .{} };
    provider.options = kit.clone(options.Options, provider.arena.allocator(), opts) catch |e| {
        provider.arena.deinit();
        env.gpa.destroy(provider);
        return e;
    };
    return .{ .ptr = provider, .vtable = &vtable };
}

fn deinit(ptr: *anyopaque) void {
    const provider = Provider.of(ptr);
    provider.arena.deinit();
    provider.env.gpa.destroy(provider);
}

fn start(ptr: *anyopaque, opts: agent.StartOptions, diag: ?*Diagnostics) Error!*agent.Session {
    _ = opts;
    const provider = Provider.of(ptr);
    try provider.options.validate(name, diag);
    return errors.unsupported(diag, name, "start");
}
