//! A test-only relay executable for the tests that spawn a relay. Exits 2
//! when started without `AGENT_CLI_TOOLS`.
const std = @import("std");
const agent = @import("agent");

pub fn main(init: std.process.Init) u8 {
    const env: agent.Env = .{ .io = init.io, .gpa = init.gpa, .environ = init.minimal.environ };
    return agent.tool_relay.main(env, false) orelse 2;
}
