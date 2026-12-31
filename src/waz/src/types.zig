//! Compile-time types live for one Plan. Composite IDs are stable indices
//! into an append-only table, independent of syntax nodes and value storage.
const std = @import("std");
const R = @import("ast.zig").Ref;
const A = std.mem.Allocator;

pub const Id = enum(u32) {
    none,
    boolean,
    int,
    byte,
    bytes,
    field,
    ref,
    memory,
    namespace,
    wat,
    debug,
    mem,
    builder,
    root,
    package,
    meta,
    literal,
    _,
};

const names = std.StaticStringMap(Id).initComptime(.{
    .{ "void", .none },         .{ "bool", .boolean }, .{ "int", .int },       .{ "u8", .byte },
    .{ "WatField", .field },    .{ "WatRef", .ref },   .{ "Memory", .memory }, .{ "Namespace", .namespace },
    .{ "Wat", .wat },           .{ "Debug", .debug },  .{ "Module", .root },
    .{ "WatModule", .package },
});

pub const Key = struct {
    kind: enum { slice, array, array_list },
    element: Id,
    len: usize = 0,
};

pub const Pool = struct {
    table: std.array_hash_map.Auto(Key, void) = .empty,
    const base = @backingInt(Id.literal) + 1;

    pub fn intern(pool: *Pool, a: A, key: Key) !Id {
        if (key.kind == .slice and key.element == .byte) return .bytes;
        const slot = try pool.table.getOrPut(a, key);
        return @fromBackingInt(@intCast(base + slot.index));
    }

    pub fn get(pool: *const Pool, id: Id) ?Key {
        if (id == .bytes) return .{ .kind = .slice, .element = .byte };
        if (@backingInt(id) < base) return null;
        return pool.table.keys()[@backingInt(id) - base];
    }

    pub fn resolve(pool: *Pool, a: A, t: R, std_name: []const u8) !Id {
        if (t.id == 0) return .none;
        switch (t.tag()) {
            .name => return names.get(t.text()) orelse error.UnknownParameterType,
            .member => {
                if (std_name.len == 0 or !std.mem.eql(u8, t.at(0).text(), std_name)) return error.UnknownParameterType;
                if (std.mem.eql(u8, t.text(), "Build")) return .builder;
                return error.UnknownParameterType;
            },
            .sequence_type => {
                const elem = try pool.resolve(a, t.at(1), std_name);
                if (t.at(0).id == 0) return pool.intern(a, .{ .kind = .slice, .element = elem });
                const len = try std.fmt.parseInt(usize, t.at(0).text(), 10);
                return pool.intern(a, .{ .kind = .array, .element = elem, .len = len });
            },
            else => return error.UnknownParameterType,
        }
    }
};

test "structural type IDs survive growth and distinguish shape and element" {
    const a = std.testing.allocator;
    var pool: Pool = .{};
    defer pool.table.deinit(a);
    const ints = Key{ .kind = .slice, .element = .int };
    const first = try pool.intern(a, ints);
    for (0..256) |len| {
        const x = try pool.intern(a, .{ .kind = .array, .element = first, .len = len });
        try std.testing.expectEqual(len, pool.get(x).?.len);
    }
    try std.testing.expectEqual(first, try pool.intern(a, ints));
    try std.testing.expect(first != try pool.intern(a, .{ .kind = .array_list, .element = .int }));
    try std.testing.expect(first != try pool.intern(a, .{ .kind = .slice, .element = .boolean }));
    try std.testing.expectEqual(Id.bytes, try pool.intern(a, .{ .kind = .slice, .element = .byte }));
}
