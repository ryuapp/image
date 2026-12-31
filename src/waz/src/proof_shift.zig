//! Correlate an unsigned shift with the leading-zero count of its
//! own input. The shift amount lives in Z/32; wrapping a subtraction
//! or the clz(0) case must not turn it into an unbounded signed shift.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Range = @import("proof_report.zig").AnchorRange;
const Shift = @This();

bias: u5,
scale: u5,

// Match only definitions referring to this exact SSA word. A new phi,
// a second load, or a replacement of the counted operand ends the proof.
pub fn recognize(code: []const Inst, s: SSA, pc: usize) ?Shift {
    const use = s.uses[pc];
    if (code[pc].op != 118 or use.x == 0) return null;
    var id = use.y;
    var f = Shift{ .bias = 0, .scale = 1 };
    for (0..12) |_| {
        if (id == 0 or id > code.len) return null;
        const op = code[id - 1].op;
        const args = s.uses[id - 1];
        if (op == 103) return if (args.x == use.x) f else null;
        if (op != 106 and op != 107 and op != 108 and op != 113) return null;
        const first = literal(code, args.x);
        const k = first orelse literal(code, args.y) orelse return null;
        id = if (first != null) args.y else args.x;
        switch (op) {
            106 => f.bias +%= f.scale *% k,
            107 => if (first != null) {
                f.bias +%= f.scale *% k;
                f.scale = 0 -% f.scale;
            } else {
                f.bias -%= f.scale *% k;
            },
            108 => f.scale *%= k,
            113 => if (k != 31) return null,
            else => unreachable,
        }
    }
    return null;
}

fn literal(code: []const Inst, id: u32) ?u5 {
    if (id == 0 or id > code.len or code[id - 1].op != 65) return null;
    return @truncate(code[id - 1].arg);
}

// Within each bin the amount is constant and shr_u is monotone, so
// evaluating its two endpoints gives the exact hull over the bin.
pub fn project(f: Shift, range: Range) Range {
    if (range.low > range.high) return range;
    var lo = range.low;
    var out = Range{ .low = std.math.maxInt(u32), .high = 0 };
    while (true) {
        const zeros = @clz(lo);
        const top = if (lo == 0) 0 else @as(u32, std.math.maxInt(u32)) >> @as(u5, @intCast(zeros));
        const hi = @min(top, range.high);
        const amount = f.bias +% (f.scale *% @as(u5, @truncate(zeros)));
        out.low = @min(out.low, lo >> amount);
        out.high = @max(out.high, hi >> amount);
        if (hi == range.high) return out;
        lo = hi + 1;
    }
}

test "leading-bit partitions include zero, masked counts and both ends of every bin" {
    const last: u32 = std.math.maxInt(u32);
    for ([_]u5{ 0, 1, 16, 29, 31 }) |bias| for ([_]u5{ 0, 1, 7, 31 }) |scale| {
        const f = Shift{ .bias = bias, .scale = scale };
        for ([_]Range{ .{ .low = 0, .high = last }, .{ .low = 5, .high = 229 }, .{ .low = 0, .high = 0 }, .{ .low = last - 1, .high = last } }) |input| {
            var lo: u32 = last;
            var hi: u32 = 0;
            for (0..33) |z| {
                const begin: u32 = if (z == 32) 0 else @as(u32, 1) << @intCast(31 - z);
                const end: u32 = if (z == 32) 0 else last >> @intCast(z);
                if (begin > input.high or end < input.low) continue;
                for ([_]u32{ @max(input.low, begin), @min(input.high, end) }) |n| {
                    const k = @as(u32, bias) + @as(u32, scale) * @clz(n);
                    const result = n >> @intCast(k & 31);
                    lo = @min(lo, result);
                    hi = @max(hi, result);
                }
            }
            try std.testing.expectEqual(Range{ .low = lo, .high = hi }, f.project(input));
        }
    };
}
