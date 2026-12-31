//! Bound a flattened index by the product of its digit ranges.
//! Unsigned wrapping may reduce the index, but the extent itself
//! must have an independent, nonwrapping mathematical interpretation.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Expr = proof.Expr;
const max = std.math.maxInt(u32);

// Prove a strict bound on a digit or on a recursively flattened
// prefix. A successful comparison is about the actual low word of
// the extent. Each product used as an extent must fit independently.
pub fn below(p: *State, index: *const Expr, extent: *const Expr) bool {
    var budget: u8 = 32;
    return digit(p, index, extent, &budget);
}

// For i < n and d > 0, floor(i/d) <= floor((n-1)/d). In particular
// n cannot be zero, so neither the subtraction nor the final +1 wraps.
// Accept both equivalent encodings of division by a power of two.
pub fn divisor(p: *State, e: *const Expr) ?proof.Value {
    if (e.op != 110 and e.op != 118) return null;
    const d = p.guardedBounds(e.b.?);
    if (e.op == 110) return if (d.lo > 0) d else null;
    if (d.lo != d.hi) return null;
    const scale = @as(u32, 1) << @truncate(d.lo);
    return .{ .lo = scale, .hi = scale };
}

pub fn insideGroups(p: *State, i: *const Expr, d: proof.Value, count: *const Expr, budget: *u8) bool {
    if (count.op != 106) return false;
    const q = if (count.b.?.op == 65 and count.b.?.value == 1)
        count.a.?
    else if (count.a.?.op == 65 and count.a.?.value == 1)
        count.b.?
    else
        return false;
    const scale = divisor(p, q) orelse return false;
    if (d.lo < scale.hi and !State.same(d.expr, scale.expr)) return false;
    const prev = q.a.?;
    if (prev.op != 107 or prev.b.?.op != 65 or prev.b.?.value != 1) return false;
    return digit(p, i, prev.a.?, budget);
}

fn digit(p: *State, i: *const Expr, n: *const Expr, budget: *u8) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    const size = p.guardedBounds(n);
    if (p.guardedBounds(i).hi < size.lo) return true;
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        if (order.step != 0 and State.atMost(i, order.left) and State.atMost(order.right, n)) return true;
    }
    if (n.op == 106) if (divisor(p, i)) |d| {
        if (insideGroups(p, i.a.?, d, n, budget)) return true;
    };
    // Either arm bounds an unsigned minimum or bit mask from above.
    // Subtraction is useful only if the limit cannot borrow.
    switch (i.op) {
        proof.min_u, 113 => return digit(p, i.a.?, n, budget) or digit(p, i.b.?, n, budget),
        107 => {
            if (!State.atMost(i.a, n)) return false;
            const delta = p.guardedBounds(i.b.?);
            return delta.lo != 0 and delta.hi <= p.guardedBounds(i.a.?).lo;
        },
        112 => return State.atMost(i.b, n),
        // floor((a * n mod 2^32) / d) < n for a < d and n positive.
        110 => {
            if (size.lo == 0 or i.a.?.op != 108) return false;
            const product = i.a.?;
            const factor = if (State.same(product.a, n)) product.b.? else if (State.same(product.b, n)) product.a.? else return false;
            return p.guardedBounds(factor).hi < p.guardedBounds(i.b.?).lo;
        },
        106 => return flattened(p, i, n, budget),
        else => return false,
    }
}

fn flattened(p: *State, index: *const Expr, extent: *const Expr, budget: *u8) bool {
    if (extent.op != 108) return false;
    if (!@import("proof_strides.zig").fits(p, p.guardedBounds(extent.a.?), p.guardedBounds(extent.b.?))) return false;
    // high * radix + low <= (limit - 1) * radix + (radix - 1).
    for ([_]*const Expr{ index.a.?, index.b.? }, [_]*const Expr{ index.b.?, index.a.? }) |product, low| {
        if (product.op != 108) continue;
        for ([_]*const Expr{ extent.a.?, extent.b.? }, [_]*const Expr{ extent.b.?, extent.a.? }) |radix, limit| {
            const high = if (State.same(product.a, radix)) product.b.? else if (State.same(product.b, radix)) product.a.? else continue;
            if (digit(p, low, radix, budget) and digit(p, high, limit, budget)) return true;
        }
    }
    return false;
}

const Scaled = struct {
    value: *const Expr,
    scale: u32 = 1,

    fn from(e: *const Expr) Scaled {
        if (e.op == 116 and e.b.?.op == 65)
            return .{ .value = e.a.?, .scale = @as(u32, 1) << @as(u5, @truncate(e.b.?.value)) };
        if (e.op == 108) {
            if (e.b.?.op == 65) return .{ .value = e.a.?, .scale = e.b.?.value };
            if (e.a.?.op == 65) return .{ .value = e.b.?, .scale = e.a.?.value };
        }
        return .{ .value = e };
    }
};

pub fn remaining(p: *State, addr: *const Expr, extent: *const Expr, extra: u64) ?u64 {
    const size = Scaled.from(extent);
    if (size.scale == 0 or size.value.op != 108) return null;
    const total = @as(u64, p.guardedBounds(size.value.a.?).hi) * p.guardedBounds(size.value.b.?).hi;
    if (total > max / size.scale) return null;
    const budget = extra + size.scale;
    const offset = Scaled.from(addr);
    if (offset.scale == size.scale and below(p, offset.value, size.value)) return budget;
    if (addr.op != 106) return null;
    for ([_]*const Expr{ addr.a.?, addr.b.? }, [_]*const Expr{ addr.b.?, addr.a.? }) |part, base| {
        const step = Scaled.from(part);
        if (step.scale != size.scale or p.bounds(base).hi > budget) continue;
        if (below(p, step.value, size.value)) return budget - p.bounds(base).hi;
    }
    return null;
}

test "dynamic cell widths preserve the final digit and require the entire rectangle to fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "rectangle", 5, 5);
    p.pages = try report.a.dupe(u32, &.{ 0, 0 });
    p.ceilings = try report.a.dupe(u32, &.{ 65536, 65536 });
    const rows = try p.get(0);
    const cols = try p.get(1);
    const y = try p.get(2);
    const x = try p.get(3);
    const width = try p.get(4);
    for ([_]proof.Value{ rows, cols, width }) |value| {
        try p.assume(try p.binary(77, value, try p.literal(256)), true);
    }
    try p.assume(try p.binary(73, y, rows), true);
    const count = try p.binary(108, rows, cols);
    const index = try p.binary(106, x, try p.binary(108, cols, y));
    const offset = try p.binary(108, width, index);
    const bytes = try p.binary(108, count, width);
    const strides = @import("proof_strides.zig");
    try std.testing.expect(strides.slack(&p, offset.expr.?, bytes.expr.?) == null);
    try p.assume(try p.binary(73, x, cols), true);
    const room = strides.slack(&p, offset.expr.?, bytes.expr.?).?;
    try std.testing.expect(State.same(width.expr, room.unit));
    const at_end = try p.binary(106, cols, try p.binary(108, cols, y));
    try std.testing.expect(!below(&p, at_end.expr.?, count.expr.?));
}

test "nested indices reject wrapped dimensions and a borrowed last index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "digits", 6, 6);
    const a = try p.get(0);
    const b = try p.get(1);
    const c = try p.get(2);
    const i = try p.get(3);
    const j = try p.get(4);
    const k = try p.get(5);
    const last = try p.binary(107, c, try p.literal(1));
    try std.testing.expect(!below(&p, last.expr.?, c.expr.?));
    for ([_]proof.Value{ i, j, k }, [_]proof.Value{ a, b, c }) |index, size| {
        try p.assume(try p.binary(73, index, size), true);
    }
    const prefix = try p.binary(106, try p.binary(108, i, b), j);
    const index = try p.binary(106, try p.binary(108, prefix, c), k);
    const extent = try p.binary(108, try p.binary(108, a, b), c);
    try std.testing.expect(!below(&p, index.expr.?, extent.expr.?));
    for ([_]proof.Value{ a, b, c }) |size| {
        try p.assume(try p.binary(77, size, try p.literal(128)), true);
    }
    const bounded = try p.binary(108, try p.binary(108, try p.get(0), try p.get(1)), try p.get(2));
    try std.testing.expect(below(&p, index.expr.?, bounded.expr.?));
}
