//! Translate endpoints measured in different units to a common integer
//! numerator. The quotient of a sum upper-bounds the sum of the floors.
//! The numerator must fit in a word before we can use a Wasm comparison.
const std = @import("std");
const proof = @import("proof.zig");
const Form = @import("proof_affine.zig");
const State = proof.State;
const Expr = proof.Expr;
const Op = @import("proof_ir.zig").Op;

const Fraction = struct {
    value: *const Expr,
    divisor: u32,

    fn split(atom: *const Expr) Fraction {
        const whole = Fraction{ .value = atom, .divisor = 1 };
        const op = Op.fromCode(atom.op) orelse return whole;
        if (op != .shr_u and op != .div_u) return whole;
        const rhs = atom.b orelse return whole;
        if (rhs.op != 65) return whole;
        const divisor = if (op == .shr_u) @as(u32, 1) << @truncate(rhs.value) else rhs.value;
        if (divisor <= 1) return whole;
        return .{ .value = atom.a.?, .divisor = divisor };
    }
};

// The caller rules out carry in the endpoint. Coefficients and the
// constant are unsigned representatives, so removing any modular wraps
// from the reconstructed sum can only increase it. Keep the constant
// outside the numerator: a byte address need not fit in bit units.
pub fn upper(f: *const Form, p: *State) ?u64 {
    if (p.guards.items.len == 0) return null;
    const terms = f.terms[0..f.count];
    var scale: u32 = 1;
    for (terms) |term| {
        if (term.coefficient == 0) continue;
        const d = Fraction.split(term.atom).divisor;
        if (d == 1) continue;
        scale = std.math.mul(u32, scale / std.math.gcd(scale, d), d) catch return null;
    }
    if (scale == 1) return null;

    var numerator = Form{};
    var high: u32 = 0;
    for (terms) |term| {
        if (term.coefficient == 0) continue;
        const part = Fraction.split(term.atom);
        const weight = std.math.mul(u32, term.coefficient, scale / part.divisor) catch return null;
        const product = std.math.mul(u32, weight, p.bounds(part.value).hi) catch return null;
        high = std.math.add(u32, high, product) catch return null;
        if (!numerator.accumulate(part.value, weight)) return null;
    }

    var best: ?u64 = null;
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        var diff = numerator;
        if (!diff.accumulate(order.left, std.math.maxInt(u32)) or diff.constant != 0) continue;
        for (diff.terms[0..diff.count]) |t| {
            if (t.coefficient != 0) break;
        } else {
            const ceiling = p.bounds(order.right).hi -| order.step;
            const end = @as(u64, f.constant) + ceiling / scale;
            best = @min(best orelse end, end);
        }
    }
    return best;
}

test "mixed-unit endpoints follow a guard on the exact common numerator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "units", 0, 0);
    const x = try p.symbolic(.{ .hi = 700 });
    const y = try p.symbolic(.{ .hi = 300 });
    const other = try p.symbolic(.{ .hi = 300 });
    const base = try p.literal(91);
    // (x >> 34) + y / 3 <= (3*x + 4*y) / 12 under Wasm shift masking.
    const offset = try p.binary(118, x, try p.literal(34));
    const length = try p.binary(110, y, try p.literal(3));
    const address = try p.binary(106, base, offset);
    const lhs = try p.binary(106, try p.binary(116, y, try p.literal(2)), try p.binary(108, try p.literal(3), x));
    try p.assume(try p.binary(73, lhs, try p.literal(1200)), true);
    try std.testing.expectEqual(@as(?u64, 190), Form.endBound(&p, address, length));
    // A different input has the same range, but no such correlation.
    const unbound = try p.binary(110, other, try p.literal(3));
    const independent = Form.endBound(&p, address, unbound);
    try std.testing.expect(independent == null or independent.? >= 91 + 175 + 100);
}

test "integer and fractional terms require a nonwrapping numerator" {
    for ([_]u32{ 4095, std.math.maxInt(u32) - 1 }) |high| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "scaled", 0, 0);
        const x = try p.symbolic(.{ .hi = high });
        const n = try p.symbolic(.{ .hi = 1023 });
        const address = try p.binary(106, try p.binary(118, x, try p.literal(3)), try p.literal(75));
        const stop = try p.binary(106, x, try p.binary(116, n, try p.literal(3)));
        try p.assume(try p.binary(77, stop, try p.literal(8192)), true);
        const end = Form.endBound(&p, address, n);
        if (high == 4095) {
            try std.testing.expectEqual(@as(?u64, 1099), end);
        } else {
            // The low word of stop can be small even with a large x.
            try std.testing.expect(end == null or end.? >= (high >> 3) + 75 + 1023);
        }
    }
}
