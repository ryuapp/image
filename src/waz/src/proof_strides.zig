//! A checked quotient gives an unsigned bound on a mathematical product.
//! Only the low word of the numerator is available here. In particular,
//! end - start still requires a separate proof that start <= end.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Expr = proof.Expr;
const Value = proof.Value;
const Op = @import("proof_ir.zig").Op;
const same = State.same;

fn factor(p: *State, e: *const Expr) !?Value {
    const op = Op.fromCode(e.op) orelse return null;
    const v = p.guardedBounds(e.b.?);
    switch (op) {
        .div_u, .mul => return v,
        .shr_u, .shl => {
            if (v.lo != v.hi) return null;
            return try p.literal(@as(u32, 1) << @truncate(v.lo));
        },
        else => return null,
    }
}

// count <= floor(bytes / stride) implies count * stride <= bytes.
// Preserve this relation for addition, end checks and reservations.
fn expand(p: *State, count: *const Expr, quotient: *const Expr, strict: bool) !void {
    if (quotient.op != @backingInt(Op.div_u) and quotient.op != @backingInt(Op.shr_u)) return;
    const stride = try factor(p, quotient) orelse return;
    if (stride.hi == 0) return;
    const bytes = quotient.a.?;
    const size = try p.binary(@backingInt(Op.mul), p.guardedBounds(count), stride);
    if (size.expr == null) return;
    try relate(p, size, bytes);
    // For a strict comparison count is itself a valid index. Its
    // following element boundary still fits without an unsigned carry.
    if (strict) try relate(p, try p.binary(@backingInt(Op.add), size, stride), bytes);
}

fn relate(p: *State, size: Value, bytes: *const Expr) !void {
    if (size.expr == null) return;
    const limit = try p.binary(@backingInt(Op.le_u), size, p.guardedBounds(bytes));
    if (limit.expr) |bound| {
        if (bound.op == @backingInt(Op.le_u)) {
            for (p.guards.items) |guard| {
                if (guard.taken and same(guard.expr, bound)) break;
            } else try p.guards.append(p.report.a, .{ .expr = bound, .taken = true });
        }
    }
    // The numerator may itself be a previously checked byte length.
    // New ranges can reallocate the backing array.
    const n = p.ranges.items.len;
    for (0..n) |i| {
        if (p.ranges.items.len >= 128) break;
        const r = p.ranges.items[i];
        const base = r.partner(bytes) orelse continue;
        try p.range(r.mem, p.guardedBounds(base), size);
    }
}

const equivalent = @import("proof_affine.zig").equivalent;

fn quotientBounds(count: ?*const Expr, stride: ?*const Expr, n: *const Expr, q: *const Expr) bool {
    if (q.op != @backingInt(Op.div_u)) return false;
    return (equivalent(count, n) and equivalent(stride, q.b)) or
        (equivalent(stride, n) and equivalent(count, q.b));
}

// A shape may have been computed before its individual axes were
// checked. Re-evaluate products under the guards at the use site.
// Wrapping can only reduce the low word relative to this upper bound.
// This does not establish non-wrapping of the inner products.
fn upperFactor(p: *State, v: Value, fuel: *u8) u32 {
    if (fuel.* == 0) return v.hi;
    const e = v.expr orelse return v.hi;
    if (e.op != @backingInt(Op.mul) and e.op != @backingInt(Op.shl)) return v.hi;
    fuel.* -= 1;
    const x = upperFactor(p, p.guardedBounds(e.a.?), fuel);
    const y = if (e.op == @backingInt(Op.mul))
        upperFactor(p, p.guardedBounds(e.b.?), fuel)
    else if (e.b.?.op == 65)
        @as(u32, 1) << @truncate(e.b.?.value)
    else
        return v.hi;
    return @min(v.hi, x *| y);
}

// With a variable divisor, the largest count and largest stride need
// not occur together. Use the original quotient guard, not the relaxed
// low-word relation introduced by expand.
pub fn fits(p: *State, n: Value, stride: Value) bool {
    if (@as(u64, n.hi) * stride.hi <= std.math.maxInt(u32)) return true;
    var fuel: u8 = 12;
    if (@as(u64, upperFactor(p, n, &fuel)) * upperFactor(p, stride, &fuel) <= std.math.maxInt(u32)) return true;
    for (p.guards.items) |guard| {
        const g = guard.unsigned() orelse continue;
        if (quotientBounds(n.expr, stride.expr, g.left, g.right)) return true;
        if (g.equal and quotientBounds(n.expr, stride.expr, g.right, g.left)) return true;
    }
    return false;
}

fn publish(p: *State, memory: u32, root: *const Expr, index: ?*const Expr, stride: Value, width: Value) !void {
    const base = p.guardedBounds(root);
    const at = if (index) |id|
        try p.binary(@backingInt(Op.add), base, try p.binary(@backingInt(Op.mul), p.guardedBounds(id), stride))
    else
        base;
    if (at.expr == null) return;
    if (width.lo != width.hi and p.ranges.items.len < 128) try p.range(memory, at, width);
    if (width.lo != 0 and p.facts.items.len < 256 and !p.covered(memory, at, width.lo))
        try p.remember(memory, at, width.lo);
}

// An array view need only include its last payload, without the
// following padding. i < n proves both n != 0 and i <= n - 1.
// Establish the product and the trailing addition independently.
fn view(p: *State, memory: u32, root: *const Expr, size: *const Expr, product: *const Expr, tail: *const Expr, count: *const Expr, index: ?*const Expr) !void {
    if (product.op != @backingInt(Op.mul) and product.op != @backingInt(Op.shl)) return;
    const last = for ([_]*const Expr{ product.a.?, product.b.? }) |x| {
        if (x.op == @backingInt(Op.sub) and same(x.a, count) and x.b.?.op == 65 and x.b.?.value == 1) break x;
        if (product.op != @backingInt(Op.mul)) return;
    } else return;
    const stride = if (last == product.a.?) try factor(p, product) orelse return else p.guardedBounds(product.a.?);
    if (!fits(p, p.guardedBounds(last), stride)) return;
    const width = p.guardedBounds(tail);
    if (!p.excludesCarry(size, p.guardedBounds(product), width)) return;
    try publish(p, memory, root, index, stride, width);
}

// Merely knowing that the wrapped product fits a memory gives no room
// for any one element.
fn element(p: *State, memory: u32, root: *const Expr, product: *const Expr, count: *const Expr, index: ?*const Expr) !void {
    if (product.op == @backingInt(Op.add)) {
        try view(p, memory, root, product, product.a.?, product.b.?, count, index);
        return view(p, memory, root, product, product.b.?, product.a.?, count, index);
    }
    if (product.op != @backingInt(Op.mul) and product.op != @backingInt(Op.shl)) return;
    const stride = if (same(product.a, count))
        try factor(p, product) orelse return
    else if (product.op == @backingInt(Op.mul) and same(product.b, count))
        p.guardedBounds(product.a.?)
    else
        return;
    if (stride.hi == 0 or !fits(p, p.guardedBounds(count), stride)) return;
    try publish(p, memory, root, index, stride, stride);
}

pub fn infer(p: *State, latest: proof.Guard) !void {
    if (p.pages.len == 0) return;
    var count: *const Expr = undefined;
    var index: ?*const Expr = null;
    if (latest.unsigned()) |order| {
        try expand(p, order.left, order.right, order.step == 1);
        if (order.equal) try expand(p, order.right, order.left, false);
        if (order.step == 0) return;
        count = order.right;
        index = order.left;
    } else {
        if (!latest.taken) return;
        count = latest.expr;
    }
    // index < count (or a nonzero count and index zero) guarantees a
    // whole element in the physical range. Do not create a borrow.
    const n = p.ranges.items.len;
    for (0..n) |i| {
        const r = p.ranges.items[i];
        try element(p, r.mem, r.base, r.width, count, index);
        try element(p, r.mem, r.width, r.base, count, index);
    }
}

test "checked quotient and strict index imply one complete element without a borrow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "elements", 4, 4);
    p.pages = try report.a.dupe(u32, &.{ 0, 0 });
    p.ceilings = try report.a.dupe(u32, &.{ 65536, 65536 });
    const base = try p.get(0);
    const end = try p.get(1);
    const count = try p.get(2);
    const index = try p.get(3);
    const stride = try p.literal(21);
    const left = try p.binary(@backingInt(Op.sub), end, base);
    const limit = try p.binary(@backingInt(Op.div_u), left, stride);
    try p.remember(1, end, 0);
    try p.assume(try p.binary(@backingInt(Op.gt_u), count, limit), false);
    try std.testing.expectEqual(0, p.ranges.items.len);
    try p.assume(try p.binary(@backingInt(Op.le_u), base, end), true);
    try std.testing.expect(!p.covered(1, base, 1));
    try p.assume(count, true);
    try std.testing.expect(p.covered(1, base, 21));
    const address = try p.binary(@backingInt(Op.add), base, try p.binary(@backingInt(Op.mul), index, stride));
    try p.assume(try p.binary(@backingInt(Op.le_u), index, count), true);
    try std.testing.expect(!p.covered(1, address, 1));
    try p.assume(try p.binary(@backingInt(Op.lt_u), index, count), true);
    try std.testing.expect(p.covered(1, address, 21));
    try std.testing.expect(!p.covered(1, address, 22));
    try std.testing.expect(!p.covered(0, address, 1));
    try std.testing.expect(p.refine(address).borrow == null);
}

test "logical shift scales a reserved length and a wrapped extent does not imply an element" {
    for ([_]bool{ false, true }) |checked| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "scaled", 4, 4);
        p.pages = try report.a.dupe(u32, &.{0});
        p.ceilings = try report.a.dupe(u32, &.{65536});
        const base = try p.get(0);
        const bytes = try p.get(1);
        const count = try p.get(2);
        const index = try p.get(3);
        const shift = try p.literal(35);
        if (checked) {
            try p.range(0, base, bytes);
            const q = try p.binary(@backingInt(Op.shr_u), bytes, shift);
            try p.assume(try p.binary(@backingInt(Op.le_u), count, q), true);
        } else {
            const width = try p.binary(@backingInt(Op.shl), count, shift);
            try p.range(0, base, width);
        }
        try p.assume(try p.binary(@backingInt(Op.lt_u), index, count), true);
        const address = try p.binary(@backingInt(Op.add), base, try p.binary(@backingInt(Op.shl), index, shift));
        try std.testing.expectEqual(checked, p.covered(0, address, 8));
        try std.testing.expect(!p.covered(0, address, 9));
    }
}

test "a strict quotient bound covers the indexed element and no additional byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "direct", 3, 3);
    p.pages = try report.a.dupe(u32, &.{0});
    p.ceilings = try report.a.dupe(u32, &.{65536});
    const base = try p.get(0);
    const end = try p.get(1);
    const i = try p.get(2);
    const stride = try p.literal(13);
    try p.remember(0, end, 0);
    try p.assume(try p.binary(@backingInt(Op.le_u), base, end), true);
    const left = try p.binary(@backingInt(Op.sub), end, base);
    const q = try p.binary(@backingInt(Op.div_u), left, stride);
    try p.assume(try p.binary(@backingInt(Op.lt_u), i, q), true);
    const offset = try p.binary(@backingInt(Op.mul), try p.get(2), stride);
    const at = try p.binary(@backingInt(Op.add), base, offset);
    try std.testing.expectEqual(13, at.span.?.bytes);
    try std.testing.expect(at.borrow == null);
}

test "variable strides require the same divisor as the checked quotient" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "variable", 6, 6);
    p.pages = try report.a.dupe(u32, &.{0});
    p.ceilings = try report.a.dupe(u32, &.{65536});
    const base = try p.get(0);
    const bytes = try p.get(1);
    const n = try p.get(2);
    const i = try p.get(3);
    const stride = try p.get(4);
    const other = try p.get(5);
    try p.range(0, base, bytes);
    try p.range(0, base, try p.binary(@backingInt(Op.mul), n, other));
    const q = try p.binary(@backingInt(Op.div_u), bytes, stride);
    try p.assume(try p.binary(@backingInt(Op.le_u), n, q), true);
    try p.assume(try p.binary(@backingInt(Op.lt_u), i, n), true);
    for ([_]Value{ stride, other }, [_]bool{ true, false }) |width, valid| {
        const offset = try p.binary(@backingInt(Op.mul), i, width);
        const at = try p.binary(@backingInt(Op.add), base, offset);
        const covered = for (p.ranges.items) |r| {
            if (same(r.partner(at.expr.?), width.expr)) break true;
        } else false;
        try std.testing.expectEqual(valid, covered);
    }
}

// The requested product can only decrease on unsigned wrap. The
// capacity must represent the full product. Keep one whole stride as
// a symbolic term when the index is strictly below the element count.
pub const Slack = struct { bytes: u64 = 0, unit: ?*const Expr = null };

const Product = struct {
    count: *const Expr,
    stride: Value,

    fn split(p: *State, e: *const Expr, swap: bool) ?Product {
        if (e.op == @backingInt(Op.mul))
            return .{ .count = if (swap) e.b.? else e.a.?, .stride = p.guardedBounds(if (swap) e.a.? else e.b.?) };
        if (swap or e.op != @backingInt(Op.shl) or e.b.?.op != 65) return null;
        const k = @as(u32, 1) << @truncate(e.b.?.value);
        return .{ .count = e.a.?, .stride = .{ .lo = k, .hi = k } };
    }
};

fn gap(p: *State, index: *const Expr, limit: *const Expr) ?u32 {
    const i = p.guardedBounds(index);
    const end = p.guardedBounds(limit);
    var guaranteed = end.lo -| i.hi;
    if (guaranteed == 0 and @import("proof_radix.zig").below(p, index, limit)) guaranteed = 1;
    if (guaranteed == 0 and !@import("proof_inclusion.zig").ordered(p, index, limit)) return null;
    for (p.guards.items) |guard| {
        const g = guard.unsigned() orelse continue;
        if (State.atMost(index, g.left) and State.atMost(g.right, limit))
            guaranteed = @max(guaranteed, g.minimumGap());
        // Only subtract after proving the operands ordered.
        if (g.right.op == @backingInt(Op.sub) and same(g.right.a, limit) and same(g.right.b, index))
            guaranteed = @max(guaranteed, p.guardedBounds(g.left).lo +| g.minimumGap());
    }
    return if (guaranteed == 0) @import("proof_inclusion.zig").minimumGap(p, index, limit) else guaranteed;
}

pub fn slack(p: *State, x: *const Expr, y: *const Expr) ?Slack {
    if (y.op != 108 and y.op != 116) return null;
    const radix = @import("proof_radix.zig");
    const scale = radix.divisor(p, x);
    const product = if (scale != null) x.a.? else x;
    if (product.op != 108 and product.op != 116) return null;
    for ([_]bool{ false, true }) |flip_y| {
        const b = Product.split(p, y, flip_y) orelse continue;
        if (!fits(p, p.guardedBounds(b.count), b.stride)) continue;
        for ([_]bool{ false, true }) |flip_x| {
            const a = Product.split(p, product, flip_x) orelse continue;
            if (a.stride.hi > b.stride.lo and !equivalent(a.stride.expr, b.stride.expr)) continue;
            const n = if (scale) |d| grouped: {
                // floor((i * stride mod 2^32) / d) <= (i / d) * stride
                // only when i is a multiple of d. Otherwise the partial
                // group may consume bytes in the last element.
                if (d.lo != d.hi or !std.math.isPowerOfTwo(d.lo)) continue;
                if (p.guardedBounds(a.count).zeros() < @ctz(d.lo)) continue;
                var budget: u8 = 32;
                if (!radix.insideGroups(p, a.count, d, b.count, &budget)) continue;
                break :grouped @as(u32, 1);
            } else gap(p, a.count, b.count) orelse continue;
            if (@as(u64, n) * b.stride.lo > std.math.maxInt(u32)) continue;
            if (n == 0) return .{};
            if (b.stride.expr == null) return .{ .bytes = @as(u64, n) * b.stride.lo };
            return .{ .bytes = @as(u64, n - 1) * b.stride.lo, .unit = b.stride.expr };
        }
    }
    return null;
}

test "rounding the count up covers only aligned starts when the byte product is divided" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "groups", 0, 0);
    const n = try p.symbolic(.{ .lo = 1, .hi = 8192 });
    const stride = try p.symbolic(.{ .lo = 16, .hi = 256 });
    const one = try p.literal(1);
    const prev = try p.binary(107, n, one);
    const groups = try p.binary(106, try p.binary(110, prev, try p.literal(4)), one);
    const total = try p.binary(108, groups, stride);
    for ([_]u5{ 0, 2 }) |alignment| {
        const index = try p.symbolic(.{ .alignment = alignment });
        const offset = try p.binary(108, index, stride);
        const halved = try p.binary(118, offset, one);
        const quarter = try p.binary(118, offset, try p.literal(2));
        try std.testing.expect(slack(&p, quarter.expr.?, total.expr.?) == null);
        try p.assume(try p.binary(73, index, n), true);
        try std.testing.expect(slack(&p, halved.expr.?, total.expr.?) == null);
        const room = slack(&p, quarter.expr.?, total.expr.?);
        try std.testing.expectEqual(alignment == 2, room != null);
        if (room) |s| try std.testing.expect(same(s.unit, stride.expr));
        const cell = try p.binary(118, index, try p.literal(2));
        try std.testing.expect(@import("proof_radix.zig").below(&p, cell.expr.?, groups.expr.?));
    }
}

test "scaled guard preserves the direction of shifts and a checked multiplier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "scaled", 2, 2);
    const index = try p.get(0);
    const count = try p.get(1);
    const bytes = try p.binary(116, count, try p.literal(2));
    const words = try p.binary(116, index, try p.literal(2));
    const wide = try p.binary(116, index, try p.literal(3));
    try p.assume(try p.binary(73, index, count), true);
    try std.testing.expect(slack(&p, words.expr.?, bytes.expr.?) == null);
    try p.assume(try p.binary(77, count, try p.literal(1024)), true);
    try std.testing.expectEqual(@as(u64, 4), slack(&p, words.expr.?, bytes.expr.?).?.bytes);
    try std.testing.expect(slack(&p, wide.expr.?, bytes.expr.?) == null);
}
