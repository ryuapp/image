//! Inductive unsigned sum bounds for direct recursion. Each row is a
//! set of possible companion parameters, intersected at every self edge.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const State = proof.State;

// For a constant seed and a common unsigned shift, every non-stationary
// recursive argument belongs to a finite descending chain. An excluded
// value is a lower bound only if the chain actually hits it and every
// advancing edge excludes it. Identity edges can repeat but never advance.
const ShiftChain = struct {
    step: u5 = 0,
    stop: ?u32 = null,
    unknown: bool = false,

    fn observe(chain: *ShiftChain, p: *State, param: Value, value: Value) void {
        if (chain.unknown or State.same(param.expr, value.expr)) return;
        chain.unknown = true;
        const expr = value.expr orelse return;
        if (expr.op != 118 or !State.same(expr.a, param.expr) or expr.b.?.op != 65) return;
        const step: u5 = @truncate(expr.b.?.value);
        if (step == 0 or (chain.step != 0 and chain.step != step)) return;
        for (p.guards.items) |guard| {
            const g = guard.expr;
            if (!((g.op == 70 and !guard.taken) or (g.op == 71 and guard.taken))) continue;
            const limit = if (State.same(g.a, param.expr)) g.b.? else if (State.same(g.b, param.expr)) g.a.? else continue;
            if (limit.op != 65 or limit.value == 0) continue;
            if (chain.stop) |prev| if (prev != limit.value) continue;
            chain.stop = limit.value;
            chain.step = step;
            chain.unknown = false;
            return;
        }
    }

    fn minimum(chain: ShiftChain, seed: Value) u32 {
        if (chain.unknown or chain.step == 0 or seed.lo != seed.hi) return 0;
        const stop = chain.stop orelse return 0;
        var n = seed.lo;
        while (n > stop) n >>= chain.step;
        return if (n == stop) stop else 0;
    }

    // Include the seed and every reachable descendant. The terminal
    // value's alignment alone says nothing about discarded low bits.
    fn commonZeros(chain: ShiftChain, seed: Value) u5 {
        const last = chain.minimum(seed);
        if (last == 0) return 0;
        var mask = seed.lo;
        var n = seed.lo;
        while (n > last) {
            n >>= chain.step;
            mask |= n;
        }
        return @intCast(@min(31, @ctz(mask)));
    }
};

test "alignment is common to the whole descending chain" {
    const chain = ShiftChain{ .step = 1, .stop = 4 };
    for (1..256) |v| {
        const seed: u32 = @intCast(v);
        var n = seed;
        var zeros: u5 = 31;
        while (n >= 4) {
            zeros = @min(zeros, @ctz(n));
            if (n == 4) break;
            n /= 2;
        }
        try std.testing.expectEqual(if (n == 4) zeros else 0, chain.commonZeros(.{ .lo = seed, .hi = seed }));
    }
    try std.testing.expectEqual(0, chain.commonZeros(.{ .lo = 4, .hi = 64 }));
}

pub const Sums = struct {
    rows: []u32,
    increments: []u32,
    chains: []ShiftChain,

    pub fn init(a: std.mem.Allocator, n: usize) !Sums {
        const rows = try a.alloc(u32, @min(32, n));
        @memset(rows, std.math.maxInt(u32));
        const chains = try a.alloc(ShiftChain, rows.len);
        @memset(chains, .{});
        return .{ .rows = rows, .increments = try a.dupe(u32, rows), .chains = chains };
    }

    fn halfOf(x: Value, y: Value) bool {
        if (x.hi <= y.lo / 2) return true;
        const e = x.expr orelse return false;
        if (e.op != 118 or e.b.?.op != 65 or (e.b.?.value & 31) == 0) return false;
        return State.atMost(e.a, y.expr);
    }

    fn preserves(x: Value, y: Value, a: Value, b: Value) bool {
        if (State.atMost(x.expr, a.expr) and State.atMost(y.expr, b.expr)) return true;
        if (@as(u64, x.hi) + y.hi <= @as(u64, a.lo) + b.lo) return true;
        // (a + delta) mod 2^32 <= a + delta. Two independent
        // terms bounded by floor(b/2) fit even when b is odd.
        const sum = x.expr orelse return false;
        if (sum.op != 106 or !halfOf(y, b)) return false;
        const delta = if (State.atMost(sum.a, a.expr)) sum.b.? else if (State.atMost(sum.b, a.expr)) sum.a.? else return false;
        return halfOf(.{ .expr = delta, .hi = if (delta.op == 65) delta.value else std.math.maxInt(u32) }, b);
    }

    // Each self-call either keeps this coordinate or advances it by
    // exactly the new companion. Congruence survives i32 wrapping.
    fn advances(before: Value, after: Value, by: Value) bool {
        if (State.same(before.expr, after.expr)) return true;
        const e = after.expr orelse return false;
        return e.op == 106 and ((State.same(e.a, before.expr) and State.same(e.b, by.expr)) or
            (State.same(e.b, before.expr) and State.same(e.a, by.expr)));
    }

    pub fn observe(self: Sums, p: *State) void {
        for (self.rows, 0..) |*mask, i| {
            const x = p.top(p.params.len - 1 - i);
            self.chains[i].observe(p, p.params[i], x);
            for (p.params[0..self.rows.len], 0..) |b, j| {
                const bit = @as(u32, 1) << @intCast(j);
                if ((mask.* | self.increments[i]) & bit == 0) continue;
                const y = p.top(p.params.len - 1 - j);
                if (i == j or !advances(p.params[i], x, y)) self.increments[i] &= ~bit;
                if (i == j or !preserves(x, y, p.params[i], b)) mask.* &= ~bit;
            }
        }
    }

    pub fn apply(self: Sums, seeds: []const Value, args: []Value) void {
        for (self.chains, 0..) |chain, i| {
            args[i].intersect(chain.minimum(seeds[i]), std.math.maxInt(u32));
            const zeros = chain.commonZeros(seeds[i]);
            if (zeros == 0) continue;
            args[i].alignment = @max(args[i].alignment, zeros);
            for (self.increments, 0..) |mask, j| {
                if (mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
                args[j].alignment = @max(args[j].alignment, @min(seeds[j].zeros(), zeros));
            }
        }
        for (self.rows, 0..) |mask, i| {
            for (seeds[0..self.rows.len], 0..) |b, j| {
                if (i == j or mask & (@as(u32, 1) << @intCast(j)) == 0) continue;
                // Subtract before saturation. A wrapped seed sum is not
                // an upper bound on either of its components.
                const ceiling = @as(u64, seeds[i].hi) + b.hi - self.chains[j].minimum(b);
                args[i].intersect(0, @intCast(@min(ceiling, std.math.maxInt(u32))));
            }
        }
    }

    // Keep the relation as well as its two projections. Predicates on
    // immutable entry values can travel through ordinary forwarding calls.
    // Do not materialize the sum if the unsigned seed ceiling needs 33 bits.
    pub fn bind(self: Sums, seeds: []const Value, p: *State) !void {
        for (self.rows, 0..) |mask, i| {
            for (seeds[0..self.rows.len], 0..) |b, j| {
                if (i == j or mask & (@as(u32, 1) << @intCast(j)) == 0) continue;
                const x = p.params[i];
                const y = p.params[j];
                const ceiling = std.math.add(u32, seeds[i].hi, b.hi) catch continue;
                if (@as(u64, x.hi) + y.hi <= ceiling) continue;
                const total = try p.binary(106, x, y);
                try p.assume(try p.binary(77, total, try p.literal(ceiling)), true);
            }
        }
    }
};
