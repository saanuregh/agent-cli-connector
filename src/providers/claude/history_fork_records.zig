//! The side records of the offline fork: the session-level records the
//! Agent SDK 0.3.341 reads from the parent transcript and writes into the
//! fork beside the copied conversation (its wV and the record writes of
//! its vV). Several are security latches, such as the restricted owner and
//! the connector isolation, so a fork keeps the parent's protections.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const kit = agent.providerkit;
const eql = kit.eql;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const chain_mod = @import("history_fork_chain.zig");
const Record = chain_mod.Record;
const stringOf = chain_mod.stringOf;
const truthy = chain_mod.truthy;
const jsStrictEqual = chain_mod.jsStrictEqual;
const jsNumber = chain_mod.jsNumber;
const isObject = chain_mod.isObject;
const data_flow = @import("history_fork_data_flow.zig");
const isIdentifier = data_flow.isIdentifier;

/// API providers an api-request-route record may name; others become
/// "other".
const route_providers = [_][]const u8{ "anthropic", "customEndpoint", "bedrock", "vertex", "foundry", "anthropicAws", "mantle", "gateway" };
const route_credentials = [_][]const u8{ "login", "key", "token", "cloud", "gateway", "none" };
/// The route written when the parent recorded none.
const unrecorded = "unrecorded";
/// Owner restrictions the SDK carries into a fork.
const owner_restrictions = [_][]const u8{"ldr"};
/// The ways a session can derive from another.
const derived_vias = [_][]const u8{ "clear", "fork", "branch", "background", "cloud", "teleport", "teammate", "launch", "subprocess", "resume", "import", "compact" };

/// The curious-sprout mark: who began the chat and when, or "mixed".
const ChatMark = union(enum) {
    empty,
    mixed,
    marked: struct { began: []const u8, account: []const u8, organization: []const u8 },
};

const Route = struct { provider: []const u8, credential: []const u8 };

const Derived = struct {
    type: []const u8,
    /// Null for an "unknown" session.
    id: ?[]const u8,
    via: []const u8,
    started: ?[]const u8 = null,
};

/// What the SDK reads from a transcript besides the conversation.
pub const SideRecords = struct {
    history_suppressed: bool = false,
    atis_latch: ?[]const u8 = null,
    relocated_cwd: []const u8 = "",
    content_replacements: std.ArrayList(Value) = .empty,
    held_to_connectors: bool = false,
    chat_mark: ?ChatMark = null,
    tools_used: ?[]const Value = null,
    tools_stated: ?std.ArrayList([]const u8) = null,
    organizations: ?std.ArrayList([]const u8) = null,
    routes: std.StringArrayHashMapUnmanaged(Route) = .empty,
    owner: ?ObjectMap = null,
    derived_from: ?std.ArrayList(Derived) = null,
    flow: data_flow.DataFlow = .{},

    /// Notes a conversation record: a main-conversation message written
    /// without data flow tracking leaves the data flow incomplete, and a
    /// compaction needs a later snapshot.
    pub fn observeMessage(side: *SideRecords, a: Allocator, record: *const ObjectMap) Allocator.Error!void {
        if (eql(stringOf(record.get("type")), "system") and eql(stringOf(record.get("subtype")), "compact_boundary") and
            !jsStrictEqual(record.get("isSidechain"), .{ .bool = true }))
        {
            if (record.get("sessionId")) |id| if (id == .string) try side.flow.uncovered.put(a, id.string, {});
        }
        if (!jsStrictEqual(record.get("dataFlowOn"), .{ .bool = true }) and !truthy(record.get("isSidechain")))
            try side.flow.markAll(a, data_flow.code_untracked_message);
    }

    /// Reads a record that is not part of the conversation.
    pub fn observe(side: *SideRecords, a: Allocator, record: *const ObjectMap, parent_id: []const u8) Allocator.Error!void {
        const record_type = stringOf(record.get("type"));
        const session_id = record.get("sessionId");
        const ours = jsStrictEqual(session_id, .{ .string = parent_id });
        if (eql(record_type, "history-suppression")) {
            side.history_suppressed = true;
        } else if (eql(record_type, "curious-sprout")) {
            side.chat_mark = markChat(side.chat_mark, record);
        } else if (eql(record_type, "atis-latch")) {
            const atis = record.get("atis") orelse return;
            if (ours and atis == .string and printableAscii(atis.string)) side.atis_latch = atis.string;
        } else if (eql(record_type, "isolation-latch")) {
            if (truthy(record.get("side")) and !jsStrictEqual(record.get("side"), .{ .string = "web" })) side.held_to_connectors = true;
        } else if (eql(record_type, "tools-used")) {
            const tools = record.get("tools") orelse return;
            if (!ours or tools != .array) return;
            var used: std.ArrayList(Value) = .empty;
            for (tools.array.items) |t| if (t == .string and t.string.len > 0) try used.append(a, t);
            side.tools_used = used.items;
            const stated = record.get("stated") orelse return;
            if (stated != .array) return;
            var list = side.tools_stated orelse std.ArrayList([]const u8).empty;
            for (stated.array.items) |t| if (t == .string and !kit.contains(list.items, t.string)) try list.append(a, t.string);
            side.tools_stated = list;
        } else if (eql(record_type, "data-flow-records") or eql(record_type, "data-flow-incomplete")) {
            const id = session_id orelse return;
            if (id != .string or record.get("agentId") != null) return;
            try side.flow.observe(a, record, id.string);
        } else if (eql(record_type, "derived-from")) {
            if (!ours) return;
            const sessions, const lost = try derivedSessions(a, record);
            if (lost) {
                var all: std.ArrayList(Derived) = .empty;
                if (side.derived_from) |previous| try all.appendSlice(a, previous.items);
                try all.appendSlice(a, sessions.items);
                side.derived_from = try dedupeDerived(a, all.items);
                try (try side.flow.entry(a, parent_id)).mark(a, data_flow.code_invalid_records);
            } else side.derived_from = sessions;
        } else if (eql(record_type, "hybrid-organization")) {
            const id = record.get("organizationUuid") orelse return;
            if (id != .string or !kit.isUuid(id.string)) return;
            const lower = try std.ascii.allocLowerString(a, id.string);
            var list = side.organizations orelse std.ArrayList([]const u8).empty;
            if (!kit.contains(list.items, lower)) try list.append(a, lower);
            side.organizations = list;
        } else if (eql(record_type, "api-request-route")) {
            const route = routeOf(record) orelse return;
            const route_key = try std.fmt.allocPrint(a, "{s}:{s}", .{ route.provider, route.credential });
            try side.routes.put(a, route_key, route);
        } else if (eql(record_type, "session-owner")) {
            if (side.owner != null) return;
            side.owner = try ownerOf(a, record);
        } else if (eql(record_type, "content-replacement")) {
            const replacements = record.get("replacements") orelse return;
            if (!ours or replacements != .array) return;
            for (replacements.array.items) |r| if (isObject(r)) try side.content_replacements.append(a, r);
        } else if (eql(record_type, "relocated")) {
            const cwd = stringOf(record.get("relocatedCwd"));
            if (ours and cwd.len > 0) side.relocated_cwd = cwd;
        }
    }

    /// The records written before the conversation.
    pub fn writeBefore(side: *const SideRecords, a: Allocator, out: *std.ArrayList(Value), session_id: []const u8, now: []const u8) Allocator.Error!void {
        if (side.history_suppressed) {
            var entry = try header(a, "history-suppression", session_id);
            try entry.put(a, "cause", .{ .string = "fork_inherit" });
            try entry.put(a, "ts", .{ .string = now });
            try out.append(a, .{ .object = entry });
        }
        if (side.organizations) |orgs| for (orgs.items) |org| {
            var entry = try header(a, "hybrid-organization", session_id);
            try entry.put(a, "organizationUuid", .{ .string = org });
            try out.append(a, .{ .object = entry });
        };
        if (side.owner) |owner| {
            var entry = try header(a, "session-owner", session_id);
            for (owner.keys(), owner.values()) |k, v| try entry.put(a, k, v);
            try out.append(a, .{ .object = entry });
        }
        if (side.chat_mark) |mark| {
            var entry = try header(a, "curious-sprout", session_id);
            switch (mark) {
                .empty => {},
                .mixed => try entry.put(a, "isMixed", .{ .bool = true }),
                .marked => |m| {
                    try entry.put(a, "began", .{ .string = m.began });
                    try entry.put(a, "account", .{ .string = m.account });
                    try entry.put(a, "organization", .{ .string = m.organization });
                },
            }
            try out.append(a, .{ .object = entry });
        }
        if (side.held_to_connectors) {
            var entry: ObjectMap = .empty;
            try entry.put(a, "type", .{ .string = "isolation-latch" });
            try entry.put(a, "side", .{ .string = "connectors" });
            try entry.put(a, "sessionId", .{ .string = session_id });
            try out.append(a, .{ .object = entry });
        }
        const routes: []const Route = if (side.routes.count() > 0) side.routes.values() else &.{.{ .provider = unrecorded, .credential = unrecorded }};
        for (routes) |route| {
            var entry: ObjectMap = .empty;
            try entry.put(a, "type", .{ .string = "api-request-route" });
            try entry.put(a, "provider", .{ .string = route.provider });
            try entry.put(a, "credential", .{ .string = route.credential });
            try entry.put(a, "sessionId", .{ .string = session_id });
            try out.append(a, .{ .object = entry });
        }
    }

    /// The records written after the conversation, before the relocation
    /// and the title. `transcript` is every conversation record of the
    /// parent, for the sessions it was forked from.
    pub fn writeAfter(side: *const SideRecords, a: Allocator, out: *std.ArrayList(Value), session_id: []const u8, parent_id: []const u8, transcript: []const Record, now: []const u8, uuid: []const u8) Allocator.Error!void {
        if (side.content_replacements.items.len > 0) {
            var entry = try header(a, "content-replacement", session_id);
            var list: std.json.Array = .init(a);
            try list.appendSlice(side.content_replacements.items);
            try entry.put(a, "replacements", .{ .array = list });
            try entry.put(a, "uuid", .{ .string = uuid });
            try entry.put(a, "timestamp", .{ .string = now });
            try out.append(a, .{ .object = entry });
        }
        if (side.atis_latch) |atis| {
            var entry = try header(a, "atis-latch", session_id);
            try entry.put(a, "atis", .{ .string = atis });
            try out.append(a, .{ .object = entry });
        }
        if (side.tools_used) |tools| {
            var entry = try header(a, "tools-used", session_id);
            var list: std.json.Array = .init(a);
            try list.appendSlice(tools);
            try entry.put(a, "tools", .{ .array = list });
            if (side.tools_stated) |stated| try entry.put(a, "stated", try agent.json.stringArray(a, stated.items));
            try out.append(a, .{ .object = entry });
        }
        const flow = try side.flow.merged(a, parent_id);
        if (flow) |merged| {
            if (merged.incomplete) |codes| {
                var entry = try versioned(a, "data-flow-incomplete", session_id);
                var list: std.json.Array = .init(a);
                for (codes.items) |code| try list.append(.{ .integer = code });
                try entry.put(a, "codes", .{ .array = list });
                try out.append(a, .{ .object = entry });
            }
            var entry = try versioned(a, "data-flow-records", session_id);
            var list: std.json.Array = .init(a);
            try list.appendSlice(merged.records.items);
            try entry.put(a, "records", .{ .array = list });
            try entry.put(a, "snapshot", .{ .bool = true });
            try out.append(a, .{ .object = entry });
        }
        if (flow != null or side.derived_from != null) {
            var sessions: std.ArrayList(Derived) = .empty;
            if (side.derived_from) |d| try sessions.appendSlice(a, (try dedupeDerived(a, d.items)).items);
            var ids: std.StringHashMapUnmanaged(void) = .empty;
            for (sessions.items) |s| if (s.id) |id| try ids.put(a, id, {});
            for (transcript) |record| {
                const forked = record.object.get("forkedFrom") orelse continue;
                if (forked != .object or !isIdentifier(forked.object.get("sessionId"))) continue;
                const id = forked.object.get("sessionId").?.string;
                if (ids.contains(id)) continue;
                try ids.put(a, id, {});
                try sessions.append(a, .{ .type = "claude_code_session", .id = id, .via = "fork" });
            }
            try sessions.append(a, .{ .type = "claude_code_session", .id = parent_id, .via = "fork" });
            var entry = try versioned(a, "derived-from", session_id);
            var list: std.json.Array = .init(a);
            for ((try dedupeDerived(a, sessions.items)).items) |s| try list.append(try derivedValue(a, s));
            try entry.put(a, "sessions", .{ .array = list });
            try out.append(a, .{ .object = entry });
        }
    }
};

fn header(a: Allocator, record_type: []const u8, session_id: []const u8) Allocator.Error!ObjectMap {
    var entry: ObjectMap = .empty;
    try entry.put(a, "type", .{ .string = record_type });
    try entry.put(a, "sessionId", .{ .string = session_id });
    return entry;
}

fn versioned(a: Allocator, record_type: []const u8, session_id: []const u8) Allocator.Error!ObjectMap {
    var entry: ObjectMap = .empty;
    try entry.put(a, "type", .{ .string = record_type });
    try entry.put(a, "v", .{ .integer = data_flow.format_version });
    try entry.put(a, "sessionId", .{ .string = session_id });
    return entry;
}

fn printableAscii(s: []const u8) bool {
    for (s) |c| if (c < 0x21 or c > 0x7e) return false;
    return true;
}

/// The SDK's CV: the earliest start of a chat begun by one account and
/// organization; any disagreement or bad value makes it "mixed".
fn markChat(previous: ?ChatMark, record: *const ObjectMap) ChatMark {
    const began = record.get("began");
    const account = record.get("account");
    const organization = record.get("organization");
    const is_mixed = record.get("isMixed");
    if (began == null and account == null and organization == null and is_mixed == null) return previous orelse .empty;
    if (previous != null and previous.? == .mixed) return .mixed;
    if (is_mixed != null) return .mixed;
    const b = began orelse return .mixed;
    const acc = account orelse return .mixed;
    const org = organization orelse return .mixed;
    if (b != .string or acc != .string or org != .string) return .mixed;
    const began_ms = isoTimeMs(b.string) orelse return .mixed;
    const old = if (previous) |p| switch (p) {
        .marked => |m| m,
        else => return .{ .marked = .{ .began = b.string, .account = acc.string, .organization = org.string } },
    } else return .{ .marked = .{ .began = b.string, .account = acc.string, .organization = org.string } };
    if (!eql(old.account, acc.string) or !eql(old.organization, org.string)) return .mixed;
    const old_ms = isoTimeMs(old.began) orelse return .mixed;
    const diff = old_ms - began_ms;
    if (diff > 0 or (diff == 0 and std.mem.order(u8, b.string, old.began) == .lt)) {
        var updated = old;
        updated.began = b.string;
        return .{ .marked = updated };
    }
    return .{ .marked = old };
}

/// The time of `YYYY-MM-DDTHH:mm[:ss[.fff…]](Z|±HH:mm)` in milliseconds as
/// JavaScript's Date.parse reads it, or null for a string it rejects. The
/// day may run past the month's end, as there.
pub fn isoTimeMs(s: []const u8) ?i64 {
    if (s.len < 17 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':') return null;
    const year = digits(s[0..4]) orelse return null;
    const month = digits(s[5..7]) orelse return null;
    const day = digits(s[8..10]) orelse return null;
    const hour = digits(s[11..13]) orelse return null;
    const minute = digits(s[14..16]) orelse return null;
    var i: usize = 16;
    var second: i64 = 0;
    var ms: i64 = 0;
    if (i < s.len and s[i] == ':') {
        if (i + 3 > s.len) return null;
        second = digits(s[i + 1 .. i + 3]) orelse return null;
        i += 3;
        if (i < s.len and s[i] == '.') {
            i += 1;
            const start = i;
            var scale: i64 = 100;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                ms += @as(i64, s[i] - '0') * scale;
                scale = @divTrunc(scale, 10);
            }
            if (i == start) return null;
        }
    }
    var offset: i64 = 0;
    if (i < s.len and s[i] == 'Z') {
        i += 1;
    } else if (i + 6 == s.len and (s[i] == '+' or s[i] == '-') and s[i + 3] == ':') {
        const oh = digits(s[i + 1 .. i + 3]) orelse return null;
        const om = digits(s[i + 4 .. i + 6]) orelse return null;
        if (oh > 23 or om > 59) return null;
        offset = (oh * 60 + om) * @as(i64, if (s[i] == '-') -1 else 1);
        i += 6;
    } else return null;
    if (i != s.len) return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or minute > 59 or second > 59) return null;
    if (hour > 24 or (hour == 24 and (minute != 0 or second != 0 or ms != 0))) return null;
    // Days from 1970-01-01 to the first of the month (the civil-from-days
    // inverse), then the day, which may run past the month's end.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month_index = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_index + 2, 5);
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    const days = era * 146097 + day_of_era - 719468 + day - 1;
    return ((days * 24 + hour) * 60 + minute - offset) * 60_000 + second * 1000 + ms;
}

fn digits(s: []const u8) ?i64 {
    var n: i64 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// The SDK's EV: a route with providers and credentials it does not know
/// as "other".
fn routeOf(record: *const ObjectMap) ?Route {
    const provider = record.get("provider") orelse return null;
    const credential = record.get("credential") orelse return null;
    if (provider != .string or credential != .string) return null;
    if (eql(provider.string, unrecorded) and eql(credential.string, unrecorded)) return .{ .provider = unrecorded, .credential = unrecorded };
    return .{
        .provider = if (kit.contains(&route_providers, provider.string)) provider.string else "other",
        .credential = if (kit.contains(&route_credentials, credential.string)) credential.string else "other",
    };
}

/// The SDK's SV, kept only when the owner is restricted.
fn ownerOf(a: Allocator, record: *const ObjectMap) Allocator.Error!?ObjectMap {
    const account = record.get("accountUuid") orelse return null;
    if (account != .string or account.string.len == 0) return null;
    var restricted: std.json.Array = .init(a);
    if (record.get("restricted")) |list| if (list == .array) for (owner_restrictions) |r| {
        for (list.array.items) |item| if (jsStrictEqual(item, .{ .string = r })) {
            try restricted.append(.{ .string = r });
            break;
        };
    };
    if (restricted.items.len == 0) return null;
    var owner: ObjectMap = .empty;
    try owner.put(a, "accountUuid", account);
    if (record.get("organizationUuid")) |org| if (org == .string) try owner.put(a, "organizationUuid", org);
    try owner.put(a, "restricted", .{ .array = restricted });
    if (record.get("via")) |via| if (jsStrictEqual(via, .{ .string = "login" }) or jsStrictEqual(via, .{ .string = "console" })) try owner.put(a, "via", via);
    if (record.get("workspaceId")) |w| if (w == .string and std.mem.startsWith(u8, w.string, "wrkspc_")) try owner.put(a, "workspaceId", w);
    if (record.get("profileAccountUuid")) |p| if (p == .string and p.string.len > 0) try owner.put(a, "profileAccountUuid", p);
    return owner;
}

/// The SDK's mV: the valid sessions of a derived-from record, and whether
/// any was lost.
fn derivedSessions(a: Allocator, record: *const ObjectMap) Allocator.Error!struct { std.ArrayList(Derived), bool } {
    const sessions = record.get("sessions");
    if ((jsNumber(record.get("v")) orelse -1) != data_flow.format_version or sessions == null or sessions.? != .array) return .{ .empty, true };
    var valid: std.ArrayList(Derived) = .empty;
    var lost = false;
    for (sessions.?.array.items) |s| {
        if (derivedOf(s)) |d| try valid.append(a, d) else lost = true;
    }
    return .{ try dedupeDerived(a, valid.items), lost };
}

/// The SDK's qje.
fn derivedOf(value: Value) ?Derived {
    if (value != .object) return null;
    const v = value.object;
    const session_type = if (jsStrictEqual(v.get("type"), .{ .string = "claude_code_session" })) "claude_code_session" else if (jsStrictEqual(v.get("type"), .{ .string = "unknown" })) "unknown" else return null;
    const via_value = v.get("via") orelse return null;
    if (via_value != .string or !kit.contains(&derived_vias, via_value.string)) return null;
    const id: ?[]const u8 = if (eql(session_type, "unknown")) blk: {
        const raw = v.get("id") orelse return null;
        if (raw != .null) return null;
        break :blk null;
    } else blk: {
        if (!isIdentifier(v.get("id"))) return null;
        break :blk v.get("id").?.string;
    };
    return .{ .type = session_type, .id = id, .via = via_value.string, .started = if (isIdentifier(v.get("started"))) v.get("started").?.string else null };
}

/// The SDK's Rf: the first of each type, ID, via, and start.
fn dedupeDerived(a: Allocator, list: []const Derived) Allocator.Error!std.ArrayList(Derived) {
    var out: std.ArrayList(Derived) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (list) |d| {
        const k = try std.fmt.allocPrint(a, "{s}\n{s}\n{s}\n{s}", .{ d.type, d.id orelse "", d.via, d.started orelse "" });
        if (seen.contains(k)) continue;
        try seen.put(a, k, {});
        try out.append(a, d);
    }
    return out;
}

fn derivedValue(a: Allocator, d: Derived) Allocator.Error!Value {
    var entry: ObjectMap = .empty;
    try entry.put(a, "type", .{ .string = d.type });
    try entry.put(a, "id", if (d.id) |id| .{ .string = id } else .null);
    try entry.put(a, "via", .{ .string = d.via });
    if (d.started) |s| try entry.put(a, "started", .{ .string = s });
    return .{ .object = entry };
}

test "side records are carried into a fork as the SDK writes them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var side: SideRecords = .{};
    const lines = [_][]const u8{
        \\{"type":"session-owner","accountUuid":"acc","organizationUuid":"org","restricted":["x","ldr"],"via":"login","workspaceId":"other"}
        ,
        \\{"type":"session-owner","accountUuid":"acc2","restricted":["ldr"]}
        ,
        \\{"type":"curious-sprout","began":"2026-01-02T00:00:00Z","account":"a","organization":"o"}
        ,
        \\{"type":"curious-sprout","began":"2026-01-01T00:00:00Z","account":"a","organization":"o"}
        ,
        \\{"type":"isolation-latch","side":"connectors"}
        ,
        \\{"type":"hybrid-organization","organizationUuid":"0B4C3F0E-1D2A-4B5C-8D9E-0F1A2B3C4D5E"}
        ,
        \\{"type":"api-request-route","provider":"bedrock","credential":"weird"}
        ,
        \\{"type":"api-request-route","provider":"bedrock","credential":"other"}
        ,
        \\{"type":"tools-used","sessionId":"P","tools":["Bash","",3],"stated":["Read"]}
        ,
        \\{"type":"derived-from","v":1,"sessionId":"P","sessions":[{"type":"claude_code_session","id":"G","via":"clear"},{"type":"bad"}]}
    };
    for (lines) |line| {
        const value = try std.json.parseFromSliceLeaky(Value, a, line, .{ .parse_numbers = false });
        try side.observe(a, &value.object, "P");
    }
    var out: std.ArrayList(Value) = .empty;
    try side.writeBefore(a, &out, "F", "now");
    try side.writeAfter(a, &out, "F", "P", &.{}, "now", "u");
    var text: std.ArrayList(u8) = .empty;
    for (out.items) |v| {
        try text.appendSlice(a, try agent.json.encodeValue(a, v));
        try text.append(a, '\n');
    }
    try std.testing.expectEqualStrings(
        \\{"type":"hybrid-organization","sessionId":"F","organizationUuid":"0b4c3f0e-1d2a-4b5c-8d9e-0f1a2b3c4d5e"}
        \\{"type":"session-owner","sessionId":"F","accountUuid":"acc","organizationUuid":"org","restricted":["ldr"],"via":"login"}
        \\{"type":"curious-sprout","sessionId":"F","began":"2026-01-01T00:00:00Z","account":"a","organization":"o"}
        \\{"type":"isolation-latch","side":"connectors","sessionId":"F"}
        \\{"type":"api-request-route","provider":"bedrock","credential":"other","sessionId":"F"}
        \\{"type":"tools-used","sessionId":"F","tools":["Bash"],"stated":["Read"]}
        \\{"type":"data-flow-incomplete","v":1,"sessionId":"F","codes":[12]}
        \\{"type":"data-flow-records","v":1,"sessionId":"F","records":[],"snapshot":true}
        \\{"type":"derived-from","v":1,"sessionId":"F","sessions":[{"type":"claude_code_session","id":"G","via":"clear"},{"type":"claude_code_session","id":"P","via":"fork"}]}
        \\
    , text.items);

    var plain: SideRecords = .{};
    out.clearRetainingCapacity();
    try plain.writeBefore(a, &out, "F", "now");
    try std.testing.expectEqualStrings(
        \\{"type":"api-request-route","provider":"unrecorded","credential":"unrecorded","sessionId":"F"}
    , try agent.json.encodeValue(a, out.items[0]));
}

test "chat start times are read as JavaScript reads them" {
    try std.testing.expectEqual(@as(?i64, 1767312000000), isoTimeMs("2026-01-01T24:00Z"));
    try std.testing.expectEqual(@as(?i64, 1772409600000), isoTimeMs("2026-02-30T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1767258000000), isoTimeMs("2026-01-01T10:00+01:00"));
    try std.testing.expectEqual(@as(?i64, 1767261600123), isoTimeMs("2026-01-01T10:00:00.123456Z"));
    try std.testing.expectEqual(@as(?i64, null), isoTimeMs("2026-13-01T00:00Z"));
    try std.testing.expectEqual(@as(?i64, null), isoTimeMs("2026-01-01T24:01Z"));
    try std.testing.expectEqual(@as(?i64, null), isoTimeMs("2026-01-01T10:00:00.Z"));
}
