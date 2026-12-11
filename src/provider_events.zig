//! The event stream of a provider: events that belong to no session, such
//! as a finished sign-in (`auth_updated`) or account-wide rate limits. A
//! provider embeds a `ProviderEvents`, pushes into it, and serves
//! `Provider.nextEvent` from it. Events have an empty `session_id`.
const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const runtime = @import("runtime.zig");
const runtime_state = @import("runtime_state.zig");

const Env = runtime.Env;
const OwnedEvent = runtime.OwnedEvent;
const NextEventError = runtime.NextEventError;

pub const ProviderEvents = struct {
    env: Env,
    /// Native event names start with it, as in sessions.
    harness: []const u8,
    mutex: Io.Mutex = .init,
    /// Signalled when an event is queued or the stream closes.
    cond: Io.Condition = .init,
    events: std.Deque(*OwnedEvent) = .empty,
    /// The `seq` of the last event pushed.
    seq: u64 = 0,
    /// Events lost to a full queue or a failed allocation, not yet reported.
    dropped: u64 = 0,
    closed: bool = false,

    /// Events kept for a reader that does not keep up; older ones are
    /// dropped and reported with `events_dropped`.
    pub const limit = 1000;

    pub fn init(env: Env, harness: []const u8) ProviderEvents {
        return .{ .env = env, .harness = harness };
    }

    /// Frees the events nobody read. Call after `close`, once no reader
    /// waits.
    pub fn deinit(q: *ProviderEvents) void {
        while (q.events.popFront()) |ev| ev.destroy();
        q.events.deinit(q.env.gpa);
    }

    /// Stamps the time and the next `seq` on an event with `payload` and
    /// queues it. Ignored once the stream closed.
    pub fn push(q: *ProviderEvents, payload: types.Event.Payload) void {
        var ev: types.Event = .{ .time_ms = q.env.nowMs(), .payload = payload };
        var prefixed: ?[]u8 = null;
        defer if (prefixed) |n| q.env.gpa.free(n);
        if (ev.payload == .native) {
            prefixed = runtime_state.prefixedName(q.env.gpa, q.harness, ev.payload.native.name) catch null;
            if (prefixed) |n| ev.payload.native.name = n;
        }
        const io = q.env.io;
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        if (q.closed) return;
        q.seq += 1;
        ev.seq = q.seq;
        const owned = OwnedEvent.create(q.env.gpa, ev) catch {
            q.dropped += 1;
            return q.cond.broadcast(io);
        };
        if (q.events.len >= limit) {
            q.events.popFront().?.destroy();
            q.dropped += 1;
        }
        q.events.pushBack(q.env.gpa, owned) catch {
            owned.destroy();
            q.dropped += 1;
        };
        q.cond.broadcast(io);
    }

    /// Waits up to `timeout` for the next event; the caller destroys it.
    /// Ends with `EndOfStream` after `close`, once every event was read. A
    /// cancelled wait returns `Timeout`.
    pub fn next(q: *ProviderEvents, timeout: Io.Timeout) NextEventError!*OwnedEvent {
        const io = q.env.io;
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        const deadline = timeout.toDeadline(io);
        while (true) {
            if (q.dropped > 0) {
                const ev: types.Event = .{ .time_ms = q.env.nowMs(), .payload = .{ .events_dropped = .{ .count = q.dropped } } };
                if (OwnedEvent.create(q.env.gpa, ev)) |owned| {
                    q.dropped = 0;
                    return owned;
                } else |_| {}
            }
            if (q.events.popFront()) |ev| return ev;
            if (q.closed) return error.EndOfStream;
            q.cond.waitTimeout(io, &q.mutex, deadline) catch return error.Timeout;
        }
    }

    /// Ends the stream: later pushes are ignored and readers get
    /// `EndOfStream` once the queue is empty.
    pub fn close(q: *ProviderEvents) void {
        const io = q.env.io;
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        q.closed = true;
        q.cond.broadcast(io);
    }
};

test "provider events: numbered, prefixed, and ended by close" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var q: ProviderEvents = .init(.{ .io = threaded.io(), .gpa = gpa, .environ = .empty }, "fake");
    defer q.deinit();
    q.push(.{ .auth_updated = .{ .login_id = "l1", .ok = true } });
    q.push(.{ .native = .{ .name = "account/updated" } });
    const first = try q.next(.none);
    defer first.destroy();
    try std.testing.expectEqual(@as(u64, 1), first.event.seq);
    try std.testing.expectEqualStrings("", first.event.session_id);
    try std.testing.expectEqualStrings("l1", first.event.payload.auth_updated.login_id);
    const second = try q.next(.none);
    defer second.destroy();
    try std.testing.expectEqualStrings("fake/account/updated", second.event.payload.native.name);
    try std.testing.expectError(error.Timeout, q.next(.{ .duration = .{ .raw = .zero, .clock = .awake } }));
    q.close();
    try std.testing.expectError(error.EndOfStream, q.next(.none));
}
