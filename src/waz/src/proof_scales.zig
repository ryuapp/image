//! Preserve exact dyadic sizes across SSA joins and recursive calls.
//! Bit k represents 2^k. Zero needs its own bit, since it is a real
//! result of division. Any other word forces the full i32 domain.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
pub const unknown = std.math.maxInt(u64);
pub const zero: u64 = 1 << 32;

fn encode(n: u32) u64 {
    if (n == 0) return zero;
    if (n & (n - 1) != 0) return unknown;
    return @as(u64, 1) << @intCast(@ctz(n));
}

fn literal(code: []const Inst, value: u32) ?u32 {
    if (value == 0 or value > code.len or code[value - 1].op != 65) return null;
    return code[value - 1].arg;
}

// Refine only the very SSA value compared on this edge. In particular,
// equality of residues is not equality of values.
pub fn incoming(code: []const Inst, s: SSA, cond: u32, taken: bool, id: u32, bits: u64) u64 {
    if (bits == 0 or cond == 0 or cond > code.len or id == 0) return bits;
    const u = s.uses[cond - 1];
    const op = code[cond - 1].op;
    const n = switch (op) {
        69 => if (u.x == id) @as(u32, 0) else return bits,
        70, 71 => literal(code, if (u.x == id) u.y else if (u.y == id) u.x else return bits) orelse return bits,
        else => return bits,
    };
    const k = encode(n);
    if (k == unknown) return bits;
    if (taken == (op != 71)) return bits & k;
    return if (bits == unknown) unknown else bits & ~k;
}

pub fn result(code: []const Inst, ins: Inst, use: SSA.Use, values: []const u64) u64 {
    return switch (ins.op) {
        65 => encode(ins.arg),
        32, 34 => values[use.x],
        27 => values[use.x] | values[use.y],
        69...78 => zero | 1,
        118 => blk: {
            const count: u5 = @truncate(literal(code, use.y) orelse return unknown);
            const x = values[use.x];
            if (x == unknown) return unknown;
            const surviving = (x & (zero - 1)) >> count;
            break :blk surviving | (if (surviving << count == x) @as(u64, 0) else zero);
        },
        else => unknown,
    };
}

pub fn residues(bits: u64) u64 {
    if (bits == unknown) return unknown;
    var output: u64 = @intFromBool(bits >= 64);
    var rest = bits & 63;
    while (rest != 0) : (rest &= rest - 1)
        output |= @as(u64, 1) << (@as(u6, 1) << @intCast(@ctz(rest)));
    return output;
}
