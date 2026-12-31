//! Unsigned byte intervals for stores of a SIMD value. A lane is
//! independent of the other lanes. An unknown input can still acquire a
//! bound through a clamp, a mask or an in-range shuffle.
const std = @import("std");
const IR = @import("stack_ir.zig");
const SSA = @import("ssa_ir.zig");
const simd = @import("opcode.zig").simd;

const Lane = struct {
    lo: u8 = 0,
    hi: u8 = 255,

    fn exact(x: u8) Lane {
        return .{ .lo = x, .hi = x };
    }
};

const Vector = [16]Lane;
const unknown: Vector = @splat(.{});

fn op(comptime v: std.wasm.SimdOpcode) u16 {
    return simd + @as(u16, @backingInt(v));
}

fn combine(inst: u16, x: Lane, y: Lane) Lane {
    return switch (inst) {
        op(.i8x16_min_u) => .{ .lo = @min(x.lo, y.lo), .hi = @min(x.hi, y.hi) },
        op(.i8x16_max_u) => .{ .lo = @max(x.lo, y.lo), .hi = @max(x.hi, y.hi) },
        op(.i8x16_add_sat_u) => .{ .lo = x.lo +| y.lo, .hi = x.hi +| y.hi },
        op(.i8x16_sub_sat_u) => .{ .lo = x.lo -| y.hi, .hi = x.hi -| y.lo },
        op(.i8x16_avgr_u) => .{
            .lo = @intCast((@as(u16, x.lo) + y.lo + 1) >> 1),
            .hi = @intCast((@as(u16, x.hi) + y.hi + 1) >> 1),
        },
        op(.i8x16_add), op(.i8x16_sub) => {
            const add = inst == op(.i8x16_add);
            // Bias subtraction by a full period. Crossing a wrap point
            // gives two pieces whose interval hull spans the byte.
            const lo = if (add) @as(u16, x.lo) + y.lo else 256 + @as(u16, x.lo) - y.hi;
            const hi = if (add) @as(u16, x.hi) + y.hi else 256 + @as(u16, x.hi) - y.lo;
            if (lo >> 8 != hi >> 8) return .{};
            return .{ .lo = @truncate(lo), .hi = @truncate(hi) };
        },
        op(.v128_and) => if (x.lo == x.hi and y.lo == y.hi) Lane.exact(x.lo & y.lo) else .{ .hi = @min(x.hi, y.hi) },
        else => unreachable,
    };
}

fn lanes(body: *const IR, s: SSA, id: u32, fuel: *u8) Vector {
    const code = body.code.items;
    if (id == 0 or id > code.len or fuel.* == 0) return unknown;
    fuel.* -= 1;
    const ins = code[id - 1];
    const use = s.uses[id - 1];
    var out: Vector = undefined;
    switch (ins.op) {
        op(.v128_const), op(.i8x16_shuffle) => {
            const data = body.extra.b.items;
            if (ins.start > data.len or data.len - ins.start < 16) return unknown;
            const bytes = data[ins.start..][0..16];
            if (ins.op == op(.v128_const)) {
                for (&out, bytes) |*lane, v| lane.* = Lane.exact(v);
            } else {
                const a = lanes(body, s, use.x, fuel);
                const b = lanes(body, s, use.y, fuel);
                for (&out, bytes) |*lane, v| {
                    if (v >= 32) return unknown;
                    lane.* = if (v < 16) a[v] else b[v - 16];
                }
            }
        },
        op(.i8x16_splat) => {
            if (use.x == 0 or use.x > code.len or code[use.x - 1].op != 65) return unknown;
            return @splat(Lane.exact(@truncate(code[use.x - 1].arg)));
        },
        op(.i8x16_min_u), op(.i8x16_max_u), op(.i8x16_add_sat_u), op(.i8x16_sub_sat_u), op(.i8x16_avgr_u), op(.i8x16_add), op(.i8x16_sub), op(.v128_and) => {
            const a = lanes(body, s, use.x, fuel);
            const b = lanes(body, s, use.y, fuel);
            for (&out, a, b) |*lane, x, y| lane.* = combine(ins.op, x, y);
        },
        else => return unknown,
    }
    return out;
}

pub fn stored(body: *const IR, s: SSA, pc: usize) ?Vector {
    if (body.code.items[pc].op != op(.v128_store)) return null;
    var fuel: u8 = 96;
    const bytes = lanes(body, s, s.uses[pc].y, &fuel);
    for (bytes) |v| if (v.lo != 0 or v.hi != 255) return bytes;
    return null;
}
