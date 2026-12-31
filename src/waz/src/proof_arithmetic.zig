//! Arithmetic in memory32. Keep the mathematical sum distinct from
//! its low word until there is evidence that the carry is zero.
const std = @import("std");
const proof = @import("proof.zig");
const Ir = @import("proof_ir.zig");
const State = proof.State;
const Expr = proof.Expr;
const Value = proof.Value;
const max = std.math.maxInt(u32);
const modulus: i64 = 1 << 32;

pub const Interval = struct { lo: u32, hi: u32 };

// A logical right shift has an exact unsigned preimage. Retain every
// discarded bit and mask the count as required by memory32 arithmetic.
pub fn inverseShift(count: u32, lo: u32, hi: u32) ?Interval {
    const bits: u5 = @truncate(count);
    const last = @as(u32, max) >> bits;
    if (lo > last or lo > hi) return null;
    return .{ .lo = lo << bits, .hi = (@min(hi, last) << bits) | ((@as(u32, 1) << bits) - 1) };
}

// All bits up to and including the highest differing bit.
fn suffix(difference: u32) u32 {
    std.debug.assert(difference != 0);
    return @as(u32, max) >> @intCast(@clz(difference));
}

fn varying(i: Interval) u32 {
    return if (i.lo == i.hi) 0 else suffix(i.lo ^ i.hi);
}

fn complement(i: Interval) Interval {
    return .{ .lo = ~i.hi, .hi = ~i.lo };
}

// The highest useful change from the lower endpoints is at a common
// zero. Either operand can then raise that bit and clear its suffix.
// From the upper endpoints, drop a one opposite a zero and fill the
// suffix. The other operand's suffix is already maximal. Bits above
// each interval's first difference cannot change.
fn bitAnd(x: Interval, y: Interval) Interval {
    const a = varying(x);
    const b = varying(y);
    const up = ~x.lo & ~y.lo & (a | b);
    const left = x.hi & ~y.hi & a;
    const right = y.hi & ~x.hi & b;
    const bottom = x.lo & y.lo;
    const top = x.hi & y.hi;
    return .{
        .lo = if (up == 0) bottom else bottom & ~suffix(up),
        .hi = if (left > right) top | (suffix(left) & y.hi) else if (right != 0) top | (suffix(right) & x.hi) else top,
    };
}

// Intersecting intervals can choose the same value. Otherwise the high
// bit separating the nearest endpoints is unavoidable. Match the prefix
// above it, then keep exactly the remaining suffix of each interval.
fn leastXor(left: Interval, right: Interval) u32 {
    var x = left;
    var y = right;
    var value: u32 = 0;
    while (x.hi < y.lo or y.hi < x.lo) {
        if (x.lo > y.hi) std.mem.swap(Interval, &x, &y);
        const width = suffix(x.hi ^ y.lo);
        const mask = width >> 1;
        value |= width ^ mask;
        x = .{ .lo = @max(x.lo, x.hi & ~mask) & mask, .hi = x.hi & mask };
        const end = @min(y.hi, y.lo | mask);
        y = .{ .lo = y.lo & mask, .hi = end & mask };
    }
    return value;
}

pub fn bitwise(op: u16, x: Interval, y: Interval) Interval {
    if (x.lo > x.hi or y.lo > y.hi) return .{ .lo = 0, .hi = max };
    return switch (op) {
        113 => bitAnd(x, y),
        114 => complement(bitAnd(complement(x), complement(y))),
        115 => .{ .lo = leastXor(x, y), .hi = ~leastXor(x, complement(y)) },
        else => unreachable,
    };
}

test "bitwise interval endpoints agree with enumeration including the sign bit" {
    const bases = [_]u32{ 0, 0x7fff_fffc, 0x5555_5553, max - 7 };
    for (bases) |u| for (bases) |v| {
        for (0..8) |i| for (i..8) |j| for (0..8) |m| {
            const x = Interval{ .lo = u + @as(u32, @intCast(i)), .hi = u + @as(u32, @intCast(j)) };
            var actual: [3]Interval = @splat(.{ .lo = max, .hi = 0 });
            for (m..8) |n| {
                const y = Interval{ .lo = v + @as(u32, @intCast(m)), .hi = v + @as(u32, @intCast(n)) };
                for (i..j + 1) |p| {
                    const a = u + @as(u32, @intCast(p));
                    for ([_]u32{ a & y.hi, a | y.hi, a ^ y.hi }, &actual) |z, *span| {
                        span.lo = @min(span.lo, z);
                        span.hi = @max(span.hi, z);
                    }
                }
                for (actual, 113..) |expected, op| try std.testing.expectEqual(expected, bitwise(@intCast(op), x, y));
            }
        };
    };
}

// The largest submask not exceeding x must clear the first forbidden
// bit. All allowed bits below it can then be set independently.
fn floorSubmask(x: u32, mask: u32) u32 {
    const forbidden = x & ~mask;
    return if (forbidden == 0) x else mask & (x | suffix(forbidden));
}

// Both endpoints of allowed are attainable submasks. If the selected
// bits exceed the upper bound, they can only decrease by carrying into
// an unselected bit above the first mismatch. If too small, preserve
// the common prefix and use the least possible suffix.
fn firstMasked(start: u32, mask: u32, allowed: Interval) ?u32 {
    var x = start;
    if (x & mask > allowed.hi) {
        const skip = suffix((x & mask) ^ allowed.hi);
        const free = ~(x | mask | skip);
        if (free == 0) return null;
        const pivot = free & (0 -% free);
        x = (x | (pivot - 1)) + 1;
    }
    if (x & mask < allowed.lo) {
        const change = suffix((x & mask) ^ allowed.lo);
        x = (x & ~change) | allowed.lo;
    }
    return x;
}

// Exact unsigned hull of { x in input | lo <= (x & mask) <= hi }.
// Complementing the input reverses order and reflects the masked
// result about mask. This handles endpoints without signed arithmetic.
pub fn inverseMask(input: Interval, mask: u32, lo: u32, hi: u32) ?Interval {
    if (lo > hi or lo > mask or input.lo > input.hi) return null;
    const lower = mask - floorSubmask(mask - lo, mask);
    const upper = floorSubmask(hi, mask);
    if (lower > upper) return null;
    const first = firstMasked(input.lo, mask, .{ .lo = lower, .hi = upper }) orelse return null;
    if (first > input.hi) return null;
    const last = firstMasked(~input.hi, mask, .{ .lo = mask - upper, .hi = mask - lower }) orelse return null;
    return .{ .lo = first, .hi = ~last };
}

test "masked preimages agree with enumeration on sparse masks, empty gaps and word boundaries" {
    for ([_]u32{ 0, max - 15 }) |base| {
        for (0..16) |m| {
            const mask = base | @as(u32, @intCast(m));
            for (0..16) |l| for (l..16) |h| {
                const lo = base + @as(u32, @intCast(l));
                const hi = base + @as(u32, @intCast(h));
                for (0..16) |a| {
                    var expected: ?Interval = null;
                    for (a..16) |b| {
                        const x = base + @as(u32, @intCast(b));
                        if (x & mask >= lo and x & mask <= hi) {
                            if (expected) |*v| v.hi = x else expected = .{ .lo = x, .hi = x };
                        }
                        const input = Interval{ .lo = base + @as(u32, @intCast(a)), .hi = x };
                        try std.testing.expectEqual(expected, inverseMask(input, mask, lo, hi));
                    }
                }
            };
        }
    }
    try std.testing.expectEqual(Interval{ .lo = 0x80000000, .hi = max }, inverseMask(.{ .lo = 0, .hi = max }, 0x80000000, 1, max).?);
    try std.testing.expectEqual(Interval{ .lo = 0x80000000, .hi = 0x80000002 }, inverseMask(.{ .lo = 0x7ffffffe, .hi = 0x80000007 }, 7, 0, 2).?);
}

// Reassemble a sum after one operand was conditionally replaced.
// If an edge tested this very sum, the unsigned edge bound applies
// to that arm only. The other arm must justify its own maximum.
pub fn selectedSum(p: *State, x: Value, y: Value) u32 {
    const c = (x.expr orelse return max).choice orelse return max;
    const other = y.expr orelse return max;
    var high: u32 = 0;
    for ([_]Value{ c.yes, c.no }, [_]bool{ true, false }) |arm, taken| {
        var cap = arm.hi +| y.hi;
        const guard = proof.Guard{ .expr = c.condition, .taken = taken };
        if (guard.unsigned()) |g| {
            const e = g.left;
            if (e.op == 106 and ((State.same(e.a, arm.expr) and State.same(e.b, other)) or
                (State.same(e.b, arm.expr) and State.same(e.a, other))))
                cap = @min(cap, p.bounds(g.right).hi -| g.step);
        }
        high = @max(high, cap);
    }
    return high;
}

// Intersect an integer interval modulo 2^32 with the original operand.
// At most two pieces remain. Do not choose between two feasible pieces.
fn project(known: Value, lo: i64, hi: i64) ?Interval {
    if (lo > hi or hi - lo >= max) return null;
    const first: u32 = @intCast(@mod(lo, modulus));
    const last: u32 = @intCast(@mod(hi, modulus));
    if (first <= last) {
        if (known.hi < first or known.lo > last) return null;
        return .{ .lo = @max(known.lo, first), .hi = @min(known.hi, last) };
    }
    if (known.hi < first and known.lo <= last) return .{ .lo = known.lo, .hi = @min(last, known.hi) };
    if (known.lo > last and known.hi >= first) return .{ .lo = @max(first, known.lo), .hi = known.hi };
    return null;
}

pub const Operands = struct { left: ?Interval, right: ?Interval };
pub fn inverse(sub: bool, x: Value, y: Value, lo: u32, hi: u32) Operands {
    const lower: i64 = lo;
    const upper: i64 = hi;
    if (sub) return .{
        .left = project(x, lower + y.lo, upper + y.hi),
        .right = project(y, @as(i64, x.lo) - upper, @as(i64, x.hi) - lower),
    };
    return .{
        .left = project(x, lower - y.hi, upper - y.lo),
        .right = project(y, lower - x.hi, upper - x.lo),
    };
}

// For each successful division, q*d <= n < (q+1)*d. The strict
// endpoint can be 2^32 even though all four inputs are words.
pub fn inverseQuotient(n: Value, d: Value, lo: u32, hi: u32) ?Operands {
    if (d.hi == 0 or lo > hi) return null;
    const first = @max(d.lo, @as(u64, n.lo) / (@as(u64, hi) + 1) + 1);
    const last = if (lo == 0) d.hi else @min(d.hi, n.hi / lo);
    if (first > last) return null;
    const low = @max(n.lo, first * lo);
    const high = @min(n.hi, (@as(u64, hi) + 1) * last - 1);
    if (low > high) return null;
    return .{ .left = .{ .lo = @intCast(low), .hi = @intCast(high) }, .right = .{ .lo = @intCast(first), .hi = last } };
}

fn ceilRatio(x: u32, y: u32) u32 {
    return x / y + @as(u32, @intFromBool(x % y != 0));
}

// n = q*d + r and 0 <= r < d. Enclose all possible quotients
// before projecting back to both operands. A feasible q == 0
// leaves the divisor unbounded above by the dividend.
pub fn inverseRemainder(n: Value, d: Value, lo: u32, hi: u32) ?Operands {
    if (lo >= d.hi or lo > n.hi or lo > hi) return null;
    const upper = @min(hi, d.hi - 1, n.hi);
    const least = @max(d.lo, lo + 1);
    const min_product = n.lo -| upper;
    const max_product = n.hi - lo;
    const q_min = ceilRatio(min_product, d.hi);
    const q_max = max_product / least;
    if (q_min > q_max) return null;
    const first = if (q_max == 0) least else @max(least, ceilRatio(min_product, q_max));
    const last = if (q_min == 0) d.hi else @min(d.hi, max_product / q_min);
    if (first > last) return null;
    const low = @max(n.lo, @as(u64, q_min) * first + lo);
    const high = @min(n.hi, @as(u64, q_max) * last + upper);
    if (low > high) return null;
    return .{ .left = .{ .lo = @intCast(low), .hi = @intCast(high) }, .right = .{ .lo = first, .hi = last } };
}

pub fn remainder(n: Value, d: Value) Interval {
    const first = @max(1, d.lo);
    const q_min = n.lo / d.hi;
    const q_max = n.hi / first;
    return .{ .lo = n.lo -| (q_max *| d.hi), .hi = @min(d.hi - 1, n.hi - q_min * first) };
}

// The quotient times its own divisor cannot wrap. Require the
// original dividend and divisor identities, not matching intervals.
pub fn remainderDivisor(n: *const Expr, product: *const Expr) ?*const Expr {
    if (product.op != @backingInt(Ir.Op.mul)) return null;
    for ([_]*const Expr{ product.a.?, product.b.? }, [_]*const Expr{ product.b.?, product.a.? }) |q, d| {
        if (q.op == @backingInt(Ir.Op.div_u) and State.same(q.a, n) and State.same(q.b, d)) return d;
    }
    return null;
}

pub const Difference = struct { left: *const Expr, right: *const Expr };

// max(a,b)-b and a-min(a,b) both compute max(0,a-b).
pub fn saturating(x: *const Expr, y: *const Expr) ?Difference {
    if (x.op == proof.max_u) {
        if (State.same(y, x.a)) return .{ .left = x.b.?, .right = y };
        if (State.same(y, x.b)) return .{ .left = x.a.?, .right = y };
    }
    if (y.op == proof.min_u) {
        if (State.same(x, y.a)) return .{ .left = x, .right = y.b.? };
        if (State.same(x, y.b)) return .{ .left = x, .right = y.a.? };
    }
    return null;
}

pub fn ordered(p: *State, x: *const Expr, y: *const Expr) bool {
    if (State.atMost(x, y) or p.bounds(x).hi <= p.bounds(y).lo) return true;
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        if (State.same(x, order.left) and State.same(y, order.right)) return true;
        if (order.equal and State.same(y, order.left) and State.same(x, order.right)) return true;
    }
    return false;
}

// x <= (x + y) mod M excludes a carry. For x <= bound - y,
// first establish that the subtraction itself does not borrow.
fn guardLimit(p: *State, x: *const Expr, y: *const Expr, left: *const Expr, right: *const Expr) ?u32 {
    if (right.op == 106 and
        ((State.same(x, right.a) and State.same(y, right.b)) or
            (State.same(y, right.a) and State.same(x, right.b))) and
        (State.same(left, x) or State.same(left, y))) return p.guardedBounds(right).hi;
    if (right.op != 107) return null;
    if (!((State.same(left, x) and State.same(y, right.b)) or
        (State.same(left, y) and State.same(x, right.b)))) return null;
    if (!ordered(p, right.b.?, right.a.?)) return null;
    return p.bounds(right.a.?).hi;
}

pub fn ceiling(p: *State, a: *const Expr, b: *const Expr) ?u32 {
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        if (guardLimit(p, a, b, order.left, order.right)) |limit| return limit;
        if (order.equal) if (guardLimit(p, a, b, order.right, order.left)) |limit| return limit;
    }
    for (p.ranges.items) |r| {
        if (!State.same(r.partner(a), b)) continue;
        const cap = @as(u64, p.ceilings[r.mem]) * Ir.page_bytes;
        if (cap <= max) return @intCast(cap);
    }
    return null;
}

test "modular preimages keep both sides of a possible carry" {
    const x = Value{ .hi = 100 };
    const y = Value{ .lo = 2, .hi = 8 };
    const a = inverse(false, x, y, 1, 20);
    try std.testing.expectEqual(18, a.left.?.hi);
    try std.testing.expect(inverse(false, .{}, y, 1, 20).left == null);
    const b = inverse(true, .{ .lo = 8, .hi = 16 }, .{}, 0, 8);
    try std.testing.expectEqual(16, b.right.?.hi);
    const c = inverse(false, .{ .lo = max - 10 }, y, 0, 3);
    try std.testing.expectEqual(max - 7, c.left.?.lo);
}

fn admits(pair: ?Operands, n: u32, d: u32) bool {
    const result = pair orelse return false;
    const left = result.left orelse return false;
    const right = result.right orelse return false;
    return left.lo <= n and n <= left.hi and right.lo <= d and d <= right.hi;
}

test "inverse division encloses every successful point at small and memory32 endpoints" {
    const points = [_]u32{ 0, 1, 2, 3, 5, 7, 8, max / 2, max / 2 + 1, max - 1, max };
    for (points) |n| {
        for (points[1..]) |d| {
            const q = n / d;
            const r = n % d;
            for ([_]u32{ 0, 1, 7, max }) |slack| {
                const x = Value{ .lo = n -| slack, .hi = n +| slack };
                const y = Value{ .lo = d -| slack, .hi = d +| slack };
                const rem = remainder(x, y);
                try std.testing.expect(rem.lo <= r and r <= rem.hi);
                for ([_]u32{ 0, 1, max }) |margin| {
                    try std.testing.expect(admits(inverseRemainder(x, y, r -| margin, r +| margin), n, d));
                    try std.testing.expect(admits(inverseQuotient(x, y, q -| margin, q +| margin), n, d));
                }
            }
        }
    }
    try std.testing.expect(inverseRemainder(.{}, .{ .hi = 0 }, 0, max) == null);
    try std.testing.expect(inverseQuotient(.{}, .{ .hi = 0 }, 0, max) == null);
}
