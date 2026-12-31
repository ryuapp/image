const std = @import("std");
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub const misc = 0x100;
pub const simd = 0x200;
pub const ops = blk: {
    @setEvalBranchQuota(2000000);
    const Pair = struct { []const u8, u16 };
    var table: [800]Pair = undefined;
    var n = 0;
    for (.{ std.wasm.Opcode, std.wasm.MiscOpcode, std.wasm.SimdOpcode }, .{ 0, misc, simd }) |E, base| {
        for (std.meta.tags(E)) |t| {
            const name = @tagName(t);
            const j = std.mem.findScalar(u8, name, '_') orelse name.len;
            const dotted = if (j < name.len and !eq(name[0..j], "br") and !eq(name[0..j], "call")) name[0..j] ++ "." ++ name[j + 1 ..] else name;
            table[n] = .{ dotted, base + @as(u16, @intCast(@backingInt(t))) };
            n += 1;
        }
    }
    break :blk std.StaticStringMap(u16).initComptime(table[0..n]);
};

pub fn memoryAlignment(op: u16) ?u5 {
    return switch (op) {
        40...62 => ([_]u5{ 2, 3, 2, 3, 0, 0, 1, 1, 0, 0, 1, 1, 2, 2, 2, 3, 2, 3, 0, 1, 0, 1, 2 })[op - 40],
        simd, simd + 11 => 4,
        simd + 1...simd + 6, simd + 93 => 3,
        simd + 92 => 2,
        simd + 7...simd + 10, simd + 84...simd + 91 => @intCast(if (op < simd + 11) op - simd - 7 else (op - simd - 84) % 4),
        else => null,
    };
}

pub const IntegerRange = struct {
    lo: i32,
    hi: i32,

    fn of(comptime T: type) IntegerRange {
        return .{ .lo = std.math.minInt(T), .hi = std.math.maxInt(T) };
    }

    // A signed extraction may produce -1, the largest memory32 index.
    pub fn unsignedMax(r: IntegerRange) u32 {
        return if (r.lo < 0) std.math.maxInt(u32) else @intCast(r.hi);
    }
};

// Only instructions returning a bounded i32. A bitmask contains one
// bit per lane. Vector comparisons instead return a full v128.
pub fn simdInteger(op: u16) ?IntegerRange {
    if (op < simd) return null;
    const V = std.wasm.SimdOpcode;
    return switch (op - simd) {
        @backingInt(V.i8x16_extract_lane_s) => IntegerRange.of(i8),
        @backingInt(V.i16x8_extract_lane_s) => IntegerRange.of(i16),
        @backingInt(V.i8x16_extract_lane_u), @backingInt(V.i16x8_bitmask) => IntegerRange.of(u8),
        @backingInt(V.i16x8_extract_lane_u), @backingInt(V.i8x16_bitmask) => IntegerRange.of(u16),
        @backingInt(V.i32x4_bitmask) => IntegerRange.of(u4),
        @backingInt(V.i64x2_bitmask) => IntegerRange.of(u2),
        @backingInt(V.v128_any_true),
        @backingInt(V.i8x16_all_true),
        @backingInt(V.i16x8_all_true),
        @backingInt(V.i32x4_all_true),
        @backingInt(V.i64x2_all_true),
        => IntegerRange.of(u1),
        else => null,
    };
}
