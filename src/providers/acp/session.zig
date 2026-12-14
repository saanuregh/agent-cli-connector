//! An ACP session. Task 3 of the ACP plan fills this in; until then every
//! session operation is unreachable, because `start` refuses.
const agent = @import("agent");
const types = agent.types;
const Diagnostics = agent.Diagnostics;
const Error = agent.Error;
const Session = agent.Session;

fn send(_: *Session, _: types.Input, _: []const u8, _: ?*Diagnostics) Error!void {
    unreachable;
}
fn interrupt(_: *Session, _: []const u8, _: ?*Diagnostics) Error!void {
    unreachable;
}
fn respond(_: *Session, _: *const agent.providerkit.Pending, _: types.Response, _: ?*Diagnostics) Error!void {
    unreachable;
}
fn close(_: *Session) void {
    unreachable;
}
fn destroy(_: *Session) void {
    unreachable;
}

pub const vtable: agent.providerkit.SessionVTable = .{
    .send = send,
    .interrupt = interrupt,
    .respond = respond,
    .close = close,
    .destroy = destroy,
};
