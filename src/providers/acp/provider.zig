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
const AcpSession = @import("session.zig").AcpSession;
const launch = @import("launch.zig");

const name = @import("root.zig").name;

pub const Provider = struct {
    env: agent.Env,
    arena: std.heap.ArenaAllocator,
    options: options.Options,

    pub fn of(ptr: *anyopaque) *Provider {
        return @ptrCast(@alignCast(ptr));
    }

    pub fn startupTimeoutMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.startup_timeout_ms, kit.default_startup_timeout_ms);
    }

    pub fn shutdownGraceMs(provider: *const Provider) i64 {
        return kit.orDefault(provider.options.shutdown_grace_ms, kit.default_shutdown_grace_ms);
    }
};

/// The upper bound: what the library can do with an agent that advertises
/// everything. Each session narrows it to what its agent advertised.
/// The method flags come from the vtables.
pub const capabilities: types.Capabilities = .{
    .streaming = true,
    .reasoning_stream = true,
    .images = true,
    .queue = true,
    .permission_prompt = true,
    .elicitation = true,
    .mcp_servers = true,
    .resume_session = true,
    .system_prompt = true,
    .plans = true,
    .tool_output_stream = true,
    .background_turns = true,
    .native_requests = true,
};

pub const vtable: kit.ProviderVTable = .{
    .name = name,
    .capabilities = capabilities,
    .session = &AcpSession.vtable,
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
    return launch.start(Provider.of(ptr), opts, diag);
}
