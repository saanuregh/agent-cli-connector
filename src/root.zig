//! A uniform API over coding-agent CLIs: Claude Code, Codex, and Pi.
//!
//! A `Provider` starts `Session`s for one harness. A session is one live
//! conversation: input goes in with `send` or `run`, typed events come out of
//! `nextEvent`, and requests (permissions, questions, MCP elicitations) are
//! answered with `respond` or a `RequestHandler`. `Session.call` reaches
//! every native feature. Fallible calls take an optional `*Diagnostics`
//! that receives the failure's details.
const std = @import("std");

pub const types = @import("types.zig");
pub const json = @import("json.zig");
/// A JSON Schema subset that fails closed (`json_schema.valid`).
pub const json_schema = @import("json_schema.zig");
/// The provider-implementer API (`initSession`, the vtables, `Runtime`,
/// `Pending`) and helpers providers share.
pub const providerkit = @import("providerkit.zig");

const session = @import("session.zig");
const runtime = @import("runtime.zig");
const errors = @import("errors.zig");
pub const Session = session.Session;
pub const Provider = @import("provider.zig").Provider;
pub const StartOptions = session.StartOptions;
pub const Env = runtime.Env;
pub const Id = runtime.Id;
pub const OwnedEvent = runtime.OwnedEvent;
pub const EventSink = runtime.EventSink;

pub const Error = errors.Error;
pub const Diagnostics = errors.Diagnostics;
pub const RequestHandler = session.RequestHandler;
pub const Turn = session.Turn;
pub const NextEventError = session.NextEventError;

pub const fake = @import("providers/fake.zig");
pub const claude = @import("claude");
pub const codex = @import("codex");
pub const pi = @import("pi");
pub const acp = @import("acp");

pub const rpc = @import("rpc.zig");
pub const host_tools = @import("host_tools.zig");
/// Host tools for agents that start MCP servers themselves: the relay
/// process and the session-side listener.
pub const tool_relay = @import("tool_relay.zig");
pub const registry = @import("registry.zig");

test {
    _ = errors;
    _ = json;
    _ = json_schema;
    _ = runtime;
    _ = @import("runtime_state.zig");
    _ = @import("process.zig");
    _ = @import("process_test.zig");
    _ = @import("redact.zig");
    _ = @import("process_rpc_test.zig");
    _ = @import("tool_relay_test.zig");
    _ = @import("provider_events.zig");
    _ = providerkit;
    _ = fake;
    _ = rpc;
    _ = host_tools;
    _ = tool_relay;
}
