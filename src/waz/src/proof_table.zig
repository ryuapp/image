//! Evaluate a closed, finite table initializer over the stack SSA. Only a
//! normal exit proves the contents. A back edge never publishes a prefix.
const std = @import("std");
const IR = @import("stack_ir.zig");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Table = @This();

low: u32,
bytes: []const u8,

const Value = union(enum) {
    unknown,
    int: u32,
    float: f64,

    fn number(v: Value) ?u32 {
        return if (v == .int) v.int else null;
    }
};

fn nearest(x: f64) f64 {
    const y = @round(x);
    if (@abs(y - x) != 0.5 or @mod(@abs(y), 2.0) == 0) return y;
    return if (y > 0) y - 1 else y + 1;
}

test "Wasm nearest chooses the even neighbour at an exact tie" {
    for ([_]f64{ 0.5, 1.5, 2.5, -1.5, -2.5, 3.51 }, [_]f64{ 0, 2, 2, -2, -2, 4 }) |x, expected|
        try std.testing.expectEqual(expected, nearest(x));
}

// No bit reinterpretation or approximations. Unsupported inputs can only
// flow to dead values, never an address, stored value or branch decision.
fn eval(body: *const IR, pc: usize, a: Value, b: Value) Value {
    const ins = body.code.items[pc];
    switch (ins.op) {
        65 => return .{ .int = ins.arg },
        68 => {
            const data = body.extra.b.items;
            if (ins.start > data.len or data.len - ins.start < 8) return .unknown;
            return .{ .float = @bitCast(std.mem.readInt(u64, data[ins.start..][0..8], .little)) };
        },
        69 => return .{ .int = @intFromBool((a.number() orelse return .unknown) == 0) },
        184 => return .{ .float = @floatFromInt(a.number() orelse return .unknown) },
        171 => {
            if (a != .float or !(a.float > -1 and a.float < 4294967296.0)) return .unknown;
            return .{ .int = @intFromFloat(a.float) };
        },
        158, 159 => {
            if (a != .float or !std.math.isFinite(a.float)) return .unknown;
            if (ins.op == 158) return .{ .float = nearest(a.float) };
            if (a.float < 0) return .unknown;
            return .{ .float = @sqrt(a.float) };
        },
        160...162 => {
            if (a != .float or b != .float) return .unknown;
            return .{ .float = switch (ins.op) {
                160 => a.float + b.float,
                161 => a.float - b.float,
                else => a.float * b.float,
            } };
        },
        else => {},
    }
    const x = a.number() orelse return .unknown;
    const y = b.number() orelse return .unknown;
    return .{ .int = switch (ins.op) {
        70 => @intFromBool(x == y),
        71 => @intFromBool(x != y),
        73 => @intFromBool(x < y),
        75 => @intFromBool(x > y),
        77 => @intFromBool(x <= y),
        79 => @intFromBool(x >= y),
        106 => x +% y,
        107 => x -% y,
        108 => x *% y,
        113 => x & y,
        114 => x | y,
        115 => x ^ y,
        116 => x << @truncate(y),
        118 => x >> @truncate(y),
        else => return .unknown,
    } };
}

fn initial(a: std.mem.Allocator, body: *const IR, s: SSA, g: Graph, edge: Graph.Edge, slot: u32) !Value {
    const id = s.argument(g, edge, slot);
    var fuel: usize = 64;
    const root = try s.uniqueSource(a, g, .{ .block = edge.from, .id = id }, &fuel) orelse return .unknown;
    if (root.id <= body.code.items.len)
        return eval(body, root.id - 1, .unknown, .unknown);
    // Unspecified Wasm locals start at zero. Never assume this for
    // parameters, stack slots or a block with a re-entry edge.
    if (root.block == 0 and g.blocks[0].incoming.len == 0) {
        const local = root.id -% s.blocks[0].first;
        if (local >= s.params and local < s.locals) return .{ .int = 0 };
    }
    return .unknown;
}

pub fn collect(a: std.mem.Allocator, body: *const IR, s: SSA, g: Graph, pc: usize, fuel: *usize) !?Table {
    const code = body.code.items;
    const store = code[pc];
    const width: u32 = switch (store.op) {
        54 => 4,
        58 => 1,
        59 => 2,
        else => return null,
    };
    const index = g.block_at[pc];
    const block = g.blocks[index];
    if (index == 0 or !block.reachable or block.outgoing.len != 2 or block.incoming.len != 2) return null;
    const back = block.outgoing[@intFromBool(block.outgoing[0].to != index)];
    const entry = g.edges[block.incoming[@intFromBool(g.edges[block.incoming[0]].from == index)]];
    if (back.to != index or back.kind != .yes or entry.from == index or code[block.end - 1].op != 13) return null;
    if (block.outgoing[0].to == block.outgoing[1].to) return null;
    for (code[block.start..block.end]) |op| {
        if (op.op == 16 or op.op == 36) return null;
    }
    const phi = s.blocks[index];
    const slots = s.locals + block.height;
    if (slots > 256 or block.end - block.start > 256 or s.size > 65536 or fuel.* < s.size) return null;
    fuel.* -= s.size;
    const values = try a.alloc(Value, s.size);
    defer a.free(values);
    @memset(values, .unknown);
    for (phi.live) |slot| values[phi.first + slot] = try initial(a, body, s, g, entry, slot);
    var next: [256]Value = undefined;
    var bytes: [4096]u8 = undefined;
    var used: u32 = 0;
    var low: u32 = 0;
    while (used + width <= bytes.len) {
        const cost = block.end - block.start + phi.live.len;
        if (fuel.* < cost) return null;
        fuel.* -= cost;
        for (block.start..block.end) |i| {
            const use = s.uses[i];
            values[i + 1] = eval(body, i, values[use.x], values[use.y]);
        }
        const address = values[s.uses[pc].x].number() orelse return null;
        const start = @as(u64, address) + store.aux;
        if (start + width > 1 << 32) return null;
        if (used == 0) low = @intCast(start);
        if (start != @as(u64, low) + used) return null;
        const value = values[s.uses[pc].y].number() orelse return null;
        for (0..width) |j| bytes[used + j] = @truncate(value >> @intCast(8 * j));
        used += width;
        if ((values[phi.condition].number() orelse return null) == 0)
            return .{ .low = low, .bytes = try a.dupe(u8, bytes[0..used]) };
        for (phi.live) |slot| next[slot] = values[s.argument(g, back, slot)];
        for (phi.live) |slot| values[phi.first + slot] = next[slot];
    }
    return null;
}
