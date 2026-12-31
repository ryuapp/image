//! A callee can receive an interval as (start, end - start). Capture
//! the mathematical sum of the two actual arguments before joining the
//! separate parameter intervals. No address, object or lifetime is implied.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Value = proof.Value;
const Self = @This();
const max = std.math.maxInt(u32);
const Pair = struct { i: u5, j: u5, upper: u64 };
pairs: std.ArrayList(Pair) = .empty,

fn remainder(p: *State, x: Value, y: Value) ?u32 {
    const d = y.expr orelse return null;
    if (d.op != 107 or !State.same(d.b, x.expr)) return null;
    // A borrow would put the mathematical sum in the next period.
    if (x.hi > max - y.hi and !@import("proof_inclusion.zig").ordered(p, d.b.?, d.a.?)) return null;
    return p.guardedBounds(d.a.?).hi;
}

fn upper(p: *State, x: Value, y: Value) u64 {
    const high = @as(u64, x.hi) + y.hi;
    const limit = remainder(p, x, y) orelse remainder(p, y, x) orelse
        @import("proof_arithmetic.zig").ceiling(p, x.expr orelse return high, y.expr orelse return high) orelse return high;
    return @min(high, limit);
}

pub fn observe(self: *Self, a: std.mem.Allocator, p: *State, values: []const Value, previous: []const Value) !void {
    if (values.len < 2 or values.len > 32) {
        self.pairs.clearRetainingCapacity();
        return;
    }
    // Every caller contributes, even when it supplies unrelated values.
    for (self.pairs.items) |*pair| {
        pair.upper = @max(pair.upper, upper(p, values[pair.i], values[pair.j]));
    }
    for (values, 0..) |v, k| {
        const d = v.expr orelse continue;
        if (d.op != 107) continue;
        candidates: for (values, 0..) |base, b| {
            if (b == k or !State.same(base.expr, d.b)) continue;
            const i: u5 = @intCast(@min(b, k));
            const j: u5 = @intCast(@max(b, k));
            for (self.pairs.items) |pair| if (pair.i == i and pair.j == j) continue :candidates;
            // A later caller can reveal a pair. Cover all earlier calls
            // with the enclosing box, including calls merged into a tuple.
            const prior = if (previous.len == 0) 0 else @as(u64, previous[i].hi) + previous[j].hi;
            const cap = @max(prior, remainder(p, base, v) orelse continue);
            if (cap <= max) try self.pairs.append(a, .{ .i = i, .j = j, .upper = cap });
        }
    }
}

pub fn apply(self: Self, p: *State, args: []const Value) !void {
    for (self.pairs.items) |pair| {
        if (pair.upper > max or pair.j >= args.len) continue;
        const x = args[pair.i];
        const y = args[pair.j];
        if (x.expr == null or y.expr == null or @as(u64, x.hi) + y.hi <= pair.upper) continue;
        const cap = try p.literal(@intCast(pair.upper));
        // Express x + y <= cap without adding two potentially wide
        // words. Both unsigned terms are individually bounded by cap.
        if (y.hi > pair.upper) try p.assume(try p.binary(77, y, cap), true);
        const room = try p.binary(107, cap, y);
        try p.assume(try p.binary(77, x, room), true);
    }
}

pub fn eql(self: Self, other: Self) bool {
    if (self.pairs.items.len != other.pairs.items.len) return false;
    for (self.pairs.items, other.pairs.items) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}
