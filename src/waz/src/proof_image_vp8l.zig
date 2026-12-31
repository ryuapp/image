//! WebP lossless, RFC 9649 section 3.5.1. Check predictor arithmetic given
//! the four ARGB neighbours and a mode in 0..13. Border substitution, tile
//! dispatch and the reconstruction of previous pixels are outside this proof.
const std = @import("std");
const m = @import("proof_wat_math.zig");
const Query = @import("proof_numeric.zig");

test "image math VP8L packed average has four independent floor averages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try m.source(a, "vp8l/transforms");
    var expr: [1]m.Cursor = undefined;
    try m.shape(try m.nth(file, "func", "$avgARGB", 0), "(func $avgARGB (param $a i32) (param $b i32) (result i32) ?)", &expr);
    var q = Query{ .a = a };
    const x = try q.input(0, std.math.maxInt(u32));
    const y = try q.input(0, std.math.maxInt(u32));
    const actual = try q.lower(expr[0], &.{ .{ "$a", x }, .{ "$b", y } });
    // Independent reference over all 2^64 pairs. Add in 32 bits after
    // extraction so neither carry nor the low bit can leak between bytes.
    const mask = try q.literal(255);
    const one = try q.literal(1);
    var expected = try q.literal(0);
    for (0..4) |lane| {
        const shift = try q.literal(@intCast(lane * 8));
        const l = try q.op(.bit_and, try q.op(.shr_u, x, shift), mask);
        const r = try q.op(.bit_and, try q.op(.shr_u, y, shift), mask);
        const mean = try q.op(.shr_u, try q.op(.add, l, r), one);
        expected = try q.op(.bit_or, expected, try q.op(.shl, mean, shift));
    }
    try q.prove(std.testing.io, "VP8L Average2", try q.op(.eq, actual, expected));

    // The encoder's mode 7 starts from the upward-rounded SIMD average.
    const choose = try m.func(try m.source(a, "vp8l/encode"), "$choosePrediction");
    try m.shape(try m.nth(choose, "i8x16.sub", "", 0),
        \\(i8x16.sub (i8x16.avgr_u (local.get $l) (local.get $t))
        \\ (v128.and (v128.xor (local.get $l) (local.get $t)) (i8x16.splat (i32.const 1))))
    , &.{});
    for (0..256) |l| {
        for (0..256) |t| {
            const ceil: u8 = @intCast((l + t + 1) >> 1);
            const parity: u8 = @intCast((l ^ t) & 1);
            if (ceil -% parity != (l + t) / 2) return error.EncoderAverageMismatch;
        }
    }
}

fn clamp(x: i32) u8 {
    return @intCast(@min(255, @max(0, x)));
}

test "image math VP8L Select, full gradient and half gradient match all channel inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "vp8l/transforms");
    const enc = try m.source(arena.allocator(), "vp8l/encode");
    // Mode 11 compares sums over one complete pixel. Pairwise widening
    // sums at most 510 and then 1020, exactly including the alpha byte.
    try m.shape(try m.nth(file, "func", "$sadARGB", 0),
        \\(func $sadARGB (param $a i32) (param $b i32) (result i32)
        \\ (local $x v128) (local $y v128)
        \\ (local.set $x (i32x4.splat (local.get $a)))
        \\ (local.set $y (i32x4.splat (local.get $b)))
        \\ (i32x4.extract_lane 0 (i32x4.extadd_pairwise_i16x8_u (i16x8.extadd_pairwise_i8x16_u
        \\   (i8x16.sub (i8x16.max_u (local.get $x) (local.get $y)) (i8x16.min_u (local.get $x) (local.get $y)))))))
    , &.{});
    try m.shape(try m.nth(enc, "func", "$gradient", 0),
        \\(func $gradient (param $left v128) (param $top v128) (param $corner v128) (result v128)
        \\ (i8x16.sub_sat_u (i8x16.add_sat_u (local.get $top) (i8x16.sub_sat_u (local.get $left) (local.get $corner)))
        \\  (i8x16.sub_sat_u (local.get $corner) (local.get $left))))
    , &.{});
    // Match the complete dispatch. Modes 5..10 use the proven floor
    // average at each call, including both inner calls of mode 10.
    try m.shape(try m.nth(file, "func", "$predictARGB", 0),
        \\(func $predictARGB (param $mode i32) (param $l i32) (param $t i32) (param $c i32) (param $r i32) (result i32)
        \\ (local $mid v128) (local $diff v128)
        \\ (if (i32.eqz (local.get $mode)) (then (return (i32.const 0xff000000))))
        \\ (if (i32.eq (local.get $mode) (i32.const 1)) (then (return (local.get $l))))
        \\ (if (i32.eq (local.get $mode) (i32.const 2)) (then (return (local.get $t))))
        \\ (if (i32.eq (local.get $mode) (i32.const 3)) (then (return (local.get $r))))
        \\ (if (i32.eq (local.get $mode) (i32.const 4)) (then (return (local.get $c))))
        \\ (if (i32.eq (local.get $mode) (i32.const 5))
        \\   (then (return (call $avgARGB (call $avgARGB (local.get $l) (local.get $r)) (local.get $t)))))
        \\ (if (i32.eq (local.get $mode) (i32.const 6)) (then (return (call $avgARGB (local.get $l) (local.get $c)))))
        \\ (if (i32.eq (local.get $mode) (i32.const 7)) (then (return (call $avgARGB (local.get $l) (local.get $t)))))
        \\ (if (i32.eq (local.get $mode) (i32.const 8)) (then (return (call $avgARGB (local.get $c) (local.get $t)))))
        \\ (if (i32.eq (local.get $mode) (i32.const 9)) (then (return (call $avgARGB (local.get $t) (local.get $r)))))
        \\ (if (i32.eq (local.get $mode) (i32.const 10)) (then (return (call $avgARGB
        \\   (call $avgARGB (local.get $l) (local.get $c)) (call $avgARGB (local.get $t) (local.get $r))))))
        \\ (if (i32.eq (local.get $mode) (i32.const 11)) (then
        \\   (return (select (local.get $l) (local.get $t)
        \\     (i32.lt_u (call $sadARGB (local.get $t) (local.get $c)) (call $sadARGB (local.get $l) (local.get $c)))))))
        \\ (if (i32.eq (local.get $mode) (i32.const 12)) (then
        \\   (return (i32x4.extract_lane 0 (call $gradient
        \\     (i32x4.splat (local.get $l)) (i32x4.splat (local.get $t)) (i32x4.splat (local.get $c)))))))
        \\ (if (i32.ne (local.get $mode) (i32.const 13)) (then unreachable))
        \\ (local.set $mid (i16x8.extend_low_i8x16_u (i32x4.splat (call $avgARGB (local.get $l) (local.get $t)))))
        \\ (local.set $diff (i16x8.sub (local.get $mid) (i16x8.extend_low_i8x16_u (i32x4.splat (local.get $c)))))
        \\ (local.set $diff (i16x8.add (local.get $diff) (i16x8.shr_u (local.get $diff) (i32.const 15))))
        \\ (local.set $mid (i16x8.add (local.get $mid) (i16x8.shr_s (local.get $diff) (i32.const 1))))
        \\ (i32x4.extract_lane 0 (i8x16.narrow_i16x8_u (local.get $mid) (local.get $mid))))
    , &.{});
    for (0..256) |i| {
        const l: u8 = @intCast(i);
        for (0..256) |j| {
            const t: u8 = @intCast(j);
            // The midpoint ranges over every byte (choose L=T=i). Check
            // mode 13 on the independent pair midpoint and corner here.
            const mid: i16 = @intCast(i);
            const corner: i16 = @intCast(j);
            const diff = mid - corner;
            const sign: i16 = @intCast(@as(u16, @bitCast(diff)) >> 15);
            const half = (diff + sign) >> 1;
            // i8x16.narrow_i16x8_u saturates signed i16 inputs to u8.
            // Before narrowing, the result lies in [-127,382].
            const value = mid + half;
            const narrowed: u8 = if (value < 0) 0 else if (value > 255) 255 else @intCast(value);
            const exact = @divTrunc(@as(i32, mid) - corner, 2);
            if (half != exact or narrowed != clamp(mid + exact)) return error.HalfGradientMismatch;
            for (0..256) |k| {
                const c: u8 = @intCast(k);
                const estimate = @as(i32, l) + t - c;
                // Equal per-channel distances imply equal sums. The strict
                // comparison above picks T in every whole-pixel tie.
                if (@max(t, c) - @min(t, c) != @abs(estimate - l) or
                    @max(l, c) - @min(l, c) != @abs(estimate - t)) return error.SelectDistanceMismatch;
                const gradient = (t +| (l -| c)) -| (c -| l);
                if (gradient != clamp(estimate)) return error.FullGradientMismatch;
            }
        }
    }
}
