//! A small JSON Schema subset: `type`, `properties`, `required`,
//! `additionalProperties`, `enum`, `const`, and `items`. The annotations
//! `description`, `title`, `default`, `examples`, and `$schema` are
//! ignored. A schema with any other keyword, at any depth, accepts no
//! value, so a check this subset cannot make fails closed.
const std = @import("std");
const Value = std.json.Value;

const Keyword = enum {
    type,
    properties,
    required,
    additionalProperties,
    @"enum",
    @"const",
    items,
    description,
    title,
    default,
    examples,
    @"$schema",
};

/// Whether `value` is valid against `schema`. A boolean schema accepts
/// everything (`true`) or nothing (`false`). A schema that uses a keyword
/// outside the subset anywhere, or is neither a boolean nor an object, is
/// met by no value.
pub fn valid(schema: Value, value: Value) bool {
    return supported(schema) and matches(schema, value);
}

/// Whether `schema` and the schemas inside it use only the subset.
fn supported(schema: Value) bool {
    const keywords = switch (schema) {
        .bool => return true,
        .object => |o| o,
        else => return false,
    };
    var it = keywords.iterator();
    while (it.next()) |entry| {
        const keyword = std.meta.stringToEnum(Keyword, entry.key_ptr.*) orelse return false;
        const arg = entry.value_ptr.*;
        switch (keyword) {
            .properties => switch (arg) {
                .object => |o| for (o.values()) |s| {
                    if (!supported(s)) return false;
                },
                else => return false,
            },
            .additionalProperties, .items => if (!supported(arg)) return false,
            .type, .required, .@"enum", .@"const", .description, .title, .default, .examples, .@"$schema" => {},
        }
    }
    return true;
}

fn matches(schema: Value, value: Value) bool {
    const keywords = switch (schema) {
        .bool => |b| return b,
        .object => |o| o,
        else => return false,
    };
    var it = keywords.iterator();
    while (it.next()) |entry| {
        const keyword = std.meta.stringToEnum(Keyword, entry.key_ptr.*) orelse return false;
        const arg = entry.value_ptr.*;
        const ok = switch (keyword) {
            .type => typeMatches(arg, value),
            .properties => properties(arg, value),
            .required => required(arg, value),
            .additionalProperties => additional(keywords, arg, value),
            .@"enum" => switch (arg) {
                .array => |list| for (list.items) |option| {
                    if (equal(option, value)) break true;
                } else false,
                else => false,
            },
            .@"const" => equal(arg, value),
            .items => items(arg, value),
            .description, .title, .default, .examples, .@"$schema" => true,
        };
        if (!ok) return false;
    }
    return true;
}

const JsonType = enum { null, boolean, object, array, number, integer, string };

fn typeMatches(arg: Value, value: Value) bool {
    return switch (arg) {
        .string => |name| isType(name, value),
        .array => |names| {
            if (names.items.len == 0) return false;
            var any = false;
            for (names.items) |name| switch (name) {
                .string => |s| {
                    // An unknown name fails the schema, not just this entry.
                    _ = std.meta.stringToEnum(JsonType, s) orelse return false;
                    any = any or isType(s, value);
                },
                else => return false,
            };
            return any;
        },
        else => false,
    };
}

fn isType(name: []const u8, value: Value) bool {
    const t = std.meta.stringToEnum(JsonType, name) orelse return false;
    return switch (t) {
        .null => value == .null,
        .boolean => value == .bool,
        .object => value == .object,
        .array => value == .array,
        .string => value == .string,
        .number => number(value) != null,
        .integer => if (number(value)) |n| switch (value) {
            .integer => true,
            else => std.math.isFinite(n) and @floor(n) == n,
        } else false,
    };
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Each property `value` has is valid against its schema in `arg`.
fn properties(arg: Value, value: Value) bool {
    const schemas = switch (arg) {
        .object => |o| o,
        else => return false,
    };
    const object = switch (value) {
        .object => |o| o,
        else => return true,
    };
    var it = schemas.iterator();
    while (it.next()) |entry| {
        const property = object.get(entry.key_ptr.*) orelse continue;
        if (!matches(entry.value_ptr.*, property)) return false;
    }
    return true;
}

fn required(arg: Value, value: Value) bool {
    const names = switch (arg) {
        .array => |list| list.items,
        else => return false,
    };
    for (names) |name| if (name != .string) return false;
    const object = switch (value) {
        .object => |o| o,
        else => return true,
    };
    for (names) |name| if (!object.contains(name.string)) return false;
    return true;
}

/// The properties `properties` does not name are valid against `arg`.
fn additional(keywords: std.json.ObjectMap, arg: Value, value: Value) bool {
    if (arg != .bool and arg != .object) return false;
    const object = switch (value) {
        .object => |o| o,
        else => return true,
    };
    const named: ?std.json.ObjectMap = if (keywords.get("properties")) |p| switch (p) {
        .object => |o| o,
        else => return false,
    } else null;
    var it = object.iterator();
    while (it.next()) |entry| {
        if (named) |n| if (n.contains(entry.key_ptr.*)) continue;
        if (!matches(arg, entry.value_ptr.*)) return false;
    }
    return true;
}

/// Each item is valid against `arg`. The tuple form (an array of schemas)
/// is outside the subset.
fn items(arg: Value, value: Value) bool {
    if (arg != .bool and arg != .object) return false;
    const list = switch (value) {
        .array => |l| l.items,
        else => return true,
    };
    for (list) |item| if (!matches(arg, item)) return false;
    return true;
}

/// JSON equality: numbers by exact value (1 equals 1.0), objects
/// regardless of key order.
fn equal(x: Value, y: Value) bool {
    if (numberEqual(x, y)) |eq| return eq;
    return switch (x) {
        .null => y == .null,
        .bool => |b| y == .bool and y.bool == b,
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .integer, .float, .number_string => false,
        .array => |a| switch (y) {
            .array => |b| a.items.len == b.items.len and for (a.items, b.items) |p, q| {
                if (!equal(p, q)) break false;
            } else true,
            else => false,
        },
        .object => |a| switch (y) {
            .object => |b| a.count() == b.count() and for (a.keys(), a.values()) |key, p| {
                const q = b.get(key) orelse break false;
                if (!equal(p, q)) break false;
            } else true,
            else => false,
        },
    };
}

/// A JSON number read exactly: an integer that fits i64, a float, or the
/// text of a larger integer.
const Number = union(enum) { int: i64, float: f64, big: []const u8 };

fn exactNumber(v: Value) ?Number {
    return switch (v) {
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |text| if (std.fmt.parseInt(i64, text, 10)) |i|
            .{ .int = i }
        else |_| if (std.mem.indexOfAny(u8, text, ".eE") == null)
            .{ .big = text }
        else if (std.fmt.parseFloat(f64, text)) |f|
            .{ .float = f }
        else |_|
            .{ .big = text },
        else => null,
    };
}

/// Whether two numbers are equal, exactly: an integer and a float only when
/// the float is that integer, and an integer beyond i64 only the same
/// text, so a check this cannot make fails closed. Null unless both are
/// numbers.
fn numberEqual(x: Value, y: Value) ?bool {
    const p = exactNumber(x) orelse return null;
    const q = exactNumber(y) orelse return null;
    return switch (p) {
        .int => |i| switch (q) {
            .int => |j| i == j,
            .float => |f| floatIsInt(f, i),
            .big => false,
        },
        .float => |f| switch (q) {
            .int => |j| floatIsInt(f, j),
            .float => |g| f == g,
            .big => false,
        },
        .big => |t| q == .big and std.mem.eql(u8, t, q.big),
    };
}

fn floatIsInt(f: f64, i: i64) bool {
    // 2^63 is exact in f64; anything in range converts without overflow.
    const limit: f64 = 9223372036854775808.0;
    if (!std.math.isFinite(f) or @trunc(f) != f or f < -limit or f >= limit) return false;
    return @as(i64, @intFromFloat(f)) == i;
}

test "each keyword of the subset accepts and rejects; other keywords fail closed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { schema: []const u8, value: []const u8, valid: bool };
    const cases = [_]Case{
        .{ .schema = "{}", .value = "{\"x\":1}", .valid = true },
        .{ .schema = "true", .value = "1", .valid = true },
        .{ .schema = "false", .value = "1", .valid = false },
        .{ .schema = "3", .value = "1", .valid = false },
        // type
        .{ .schema = "{\"type\":\"object\"}", .value = "{}", .valid = true },
        .{ .schema = "{\"type\":\"object\"}", .value = "[]", .valid = false },
        .{ .schema = "{\"type\":\"string\"}", .value = "\"s\"", .valid = true },
        .{ .schema = "{\"type\":\"string\"}", .value = "1", .valid = false },
        .{ .schema = "{\"type\":\"integer\"}", .value = "2", .valid = true },
        .{ .schema = "{\"type\":\"integer\"}", .value = "2.0", .valid = true },
        .{ .schema = "{\"type\":\"integer\"}", .value = "2.5", .valid = false },
        .{ .schema = "{\"type\":\"number\"}", .value = "2.5", .valid = true },
        .{ .schema = "{\"type\":\"number\"}", .value = "\"2\"", .valid = false },
        .{ .schema = "{\"type\":\"boolean\"}", .value = "false", .valid = true },
        .{ .schema = "{\"type\":\"null\"}", .value = "null", .valid = true },
        .{ .schema = "{\"type\":\"array\"}", .value = "{}", .valid = false },
        .{ .schema = "{\"type\":[\"string\",\"null\"]}", .value = "null", .valid = true },
        .{ .schema = "{\"type\":[\"string\",\"null\"]}", .value = "1", .valid = false },
        .{ .schema = "{\"type\":[]}", .value = "1", .valid = false },
        .{ .schema = "{\"type\":\"thing\"}", .value = "1", .valid = false },
        .{ .schema = "{\"type\":[\"number\",\"thing\"]}", .value = "1", .valid = false },
        // properties
        .{ .schema = "{\"properties\":{\"n\":{\"type\":\"integer\"}}}", .value = "{\"n\":1,\"m\":\"x\"}", .valid = true },
        .{ .schema = "{\"properties\":{\"n\":{\"type\":\"integer\"}}}", .value = "{\"n\":\"1\"}", .valid = false },
        .{ .schema = "{\"properties\":{\"n\":{\"type\":\"integer\"}}}", .value = "\"not an object\"", .valid = true },
        .{ .schema = "{\"properties\":[]}", .value = "{}", .valid = false },
        // required
        .{ .schema = "{\"required\":[\"n\"]}", .value = "{\"n\":null}", .valid = true },
        .{ .schema = "{\"required\":[\"n\"]}", .value = "{\"m\":1}", .valid = false },
        .{ .schema = "{\"required\":[1]}", .value = "{}", .valid = false },
        // additionalProperties
        .{ .schema = "{\"properties\":{\"n\":{}},\"additionalProperties\":false}", .value = "{\"n\":1}", .valid = true },
        .{ .schema = "{\"properties\":{\"n\":{}},\"additionalProperties\":false}", .value = "{\"n\":1,\"m\":2}", .valid = false },
        .{ .schema = "{\"additionalProperties\":{\"type\":\"string\"}}", .value = "{\"m\":\"x\"}", .valid = true },
        .{ .schema = "{\"additionalProperties\":{\"type\":\"string\"}}", .value = "{\"m\":2}", .valid = false },
        .{ .schema = "{\"additionalProperties\":1}", .value = "{}", .valid = false },
        // enum and const
        .{ .schema = "{\"enum\":[\"a\",1,{\"k\":[true]}]}", .value = "{\"k\":[true]}", .valid = true },
        .{ .schema = "{\"enum\":[\"a\",1]}", .value = "1.0", .valid = true },
        .{ .schema = "{\"enum\":[\"a\",1]}", .value = "\"b\"", .valid = false },
        // Integers compare exactly, even past 2^53.
        .{ .schema = "{\"const\":9007199254740993}", .value = "9007199254740992", .valid = false },
        .{ .schema = "{\"const\":9007199254740993}", .value = "9007199254740992.0", .valid = false },
        .{ .schema = "{\"const\":9007199254740992}", .value = "9007199254740992.0", .valid = true },
        .{ .schema = "{\"enum\":\"a\"}", .value = "\"a\"", .valid = false },
        .{ .schema = "{\"const\":{\"a\":1,\"b\":2}}", .value = "{\"b\":2,\"a\":1}", .valid = true },
        .{ .schema = "{\"const\":{\"a\":1}}", .value = "{\"a\":1,\"b\":2}", .valid = false },
        .{ .schema = "{\"const\":\"1\"}", .value = "1", .valid = false },
        // items
        .{ .schema = "{\"items\":{\"type\":\"string\"}}", .value = "[\"a\",\"b\"]", .valid = true },
        .{ .schema = "{\"items\":{\"type\":\"string\"}}", .value = "[\"a\",2]", .valid = false },
        .{ .schema = "{\"items\":[{\"type\":\"string\"}]}", .value = "[\"a\"]", .valid = false },
        // annotations are ignored
        .{ .schema = "{\"$schema\":\"x\",\"title\":\"T\",\"description\":\"D\",\"default\":{},\"examples\":[1],\"type\":\"object\"}", .value = "{}", .valid = true },
        // keywords outside the subset fail closed, nested ones too
        .{ .schema = "{\"type\":\"string\",\"pattern\":\".*\"}", .value = "\"s\"", .valid = false },
        .{ .schema = "{\"minimum\":0}", .value = "1", .valid = false },
        .{ .schema = "{\"oneOf\":[{}]}", .value = "1", .valid = false },
        .{ .schema = "{\"$ref\":\"#\"}", .value = "1", .valid = false },
        .{ .schema = "{\"properties\":{\"n\":{\"format\":\"uri\"}}}", .value = "{}", .valid = false },
        .{ .schema = "{\"items\":{\"maxLength\":1}}", .value = "[]", .valid = false },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}: {s} against {s}\n", .{ i, c.value, c.schema });
        // Both number readings the library uses.
        for ([_]bool{ true, false }) |parse_numbers| {
            const options: std.json.ParseOptions = .{ .parse_numbers = parse_numbers };
            const schema = try std.json.parseFromSliceLeaky(Value, a, c.schema, options);
            const value = try std.json.parseFromSliceLeaky(Value, a, c.value, options);
            try std.testing.expectEqual(c.valid, valid(schema, value));
        }
    }
}
