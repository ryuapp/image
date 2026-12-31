//! Exhaustive lane proofs for PNG rows. The inputs are the left, upper and
//! upper-left bytes of the same channel, zero for a missing neighbour.
//! Assume the caller selects the stated filter and supplies those bytes.
//! This does not prove row traversal, window shuffling or filter selection.
const std = @import("std");
const m = @import("proof_wat_math.zig");

fn checkPaeth(a: u8, b: u8, c: u8) !void {
    // PNG chooses the neighbour nearest a+b-c, preferring a, then b, then c.
    const x: i32 = a;
    const y: i32 = b;
    const z: i32 = c;
    const p = x + y - z;
    const da = @abs(p - x);
    const db = @abs(p - y);
    const dc = @abs(p - z);
    const expected = if (da <= db and da <= dc) a else if (db <= dc) b else c;

    // The extrema agree for unsigned bytes and zero-extended signed i16.
    // Both the scalar threshold and the decoder's intermediate differences
    // lie in [-510,765]. A comparison mask selects a whole lane.
    const lo = if (a < b) a else b;
    const hi = if (a < b) b else a;
    const t = 3 * z - (x + y);
    const scalar = if (t <= lo) hi else if (t >= hi) lo else c;
    const d = 3 * @as(i16, c) - b - a;
    const decoder = if (d > lo) (if (d < hi) c else lo) else hi;
    const u = c -| @min(a, b);
    const v = @max(a, b) -| c;
    const encoder = if (u <= v -| u) hi else if (v <= u -| v) lo else c;
    if (scalar != expected or decoder != expected or encoder != expected) return error.PaethMismatch;
    if ((b == 0 and c == 0 and expected != a) or (a == 0 and c == 0 and expected != b))
        return error.PaethEdgeMismatch;
}

test "image math PNG Paeth and Average match the specification on every byte tuple" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "png/rows");
    try m.shape(try m.nth(file, "func", "$paeth", 0),
        \\(func $paeth (param $a i32) (param $b i32) (param $c i32) (result i32)
        \\ (local $lo i32) (local $hi i32) (local $t i32)
        \\ (local.set $lo (select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b))))
        \\ (local.set $hi (select (local.get $b) (local.get $a) (i32.lt_u (local.get $a) (local.get $b))))
        \\ (local.set $t (i32.sub (i32.mul (local.get $c) (i32.const 3)) (i32.add (local.get $a) (local.get $b))))
        \\ (select (local.get $hi)
        \\   (select (local.get $lo) (local.get $c) (i32.ge_s (local.get $t) (local.get $hi)))
        \\   (i32.le_s (local.get $t) (local.get $lo))))
    , &.{});
    try m.shape(try m.nth(file, "func", "$paeth16", 0),
        \\(func $paeth16 (param $a v128) (param $b v128) (param $c v128) (result v128)
        \\ (local $lo v128) (local $hi v128) (local $u v128) (local $v v128)
        \\ (local.set $lo (i8x16.min_u (local.get $a) (local.get $b)))
        \\ (local.set $hi (i8x16.max_u (local.get $a) (local.get $b)))
        \\ (local.set $u (i8x16.sub_sat_u (local.get $c) (local.get $lo)))
        \\ (local.set $v (i8x16.sub_sat_u (local.get $hi) (local.get $c)))
        \\ (v128.bitselect (local.get $hi)
        \\   (v128.bitselect (local.get $lo) (local.get $c)
        \\     (i8x16.le_u (local.get $v) (i8x16.sub_sat_u (local.get $u) (local.get $v))))
        \\   (i8x16.le_u (local.get $u) (i8x16.sub_sat_u (local.get $v) (local.get $u)))))
    , &.{});
    try m.shape(try m.nth(file, "func", "$pngAverage16", 0),
        \\(func $pngAverage16 (param $a v128) (param $b v128) (result v128)
        \\ (v128.not (i8x16.avgr_u (v128.not (local.get $a)) (v128.not (local.get $b)))))
    , &.{});
    const restore = try m.func(file, "$restorePng");
    const pixel = try (try m.nth(restore, "loop", "$pixel", 0)).children();
    try m.shape(try m.nth(pixel, "if", "", 1),
        \\(if (i32.eq (local.get $filter) (i32.const 3))
        \\ (then (local.set $left (i16x8.shr_u (i16x8.add (local.get $left) (local.get $up)) (i32.const 1))))
        \\ (else
        \\   (local.set $lo (i16x8.min_s (local.get $left) (local.get $up)))
        \\   (local.set $hi (i16x8.max_s (local.get $left) (local.get $up)))
        \\   (local.set $t (i16x8.sub (i16x8.sub (i16x8.mul (local.get $upLeft) (i16x8.splat (i32.const 3)))
        \\     (local.get $up)) (local.get $left)))
        \\   (local.set $left (v128.bitselect
        \\     (v128.bitselect (local.get $upLeft) (local.get $lo) (i16x8.lt_s (local.get $t) (local.get $hi)))
        \\     (local.get $hi) (i16x8.gt_s (local.get $t) (local.get $lo))))))
    , &.{});
    const filter = try m.func(file, "$pngFilterRow");
    try m.shape(try m.assignment(filter, "$a", 2), "(call $paeth (local.get $a) (local.get $b) (local.get $c))", &.{});
    try m.shape(try m.assignment(filter, "$a", 3), "(i32.shr_u (i32.add (local.get $a) (local.get $b)) (i32.const 1))", &.{});
    const avg = try (try m.nth(restore, "loop", "$avg", 0)).children();
    try m.shape(try m.nth(avg, "i32.store8", "", 0),
        \\(i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
        \\ (i32.shr_u (i32.add (i32.load8_u (i32.add (local.get $row) (local.get $i))) (local.get $b)) (i32.const 1))))
    , &.{});
    const first = try (try m.nth(restore, "loop", "$first", 0)).children();
    try m.shape(try m.nth(first, "i32.store8", "", 0),
        \\(i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
        \\ (i32.shr_u (local.get $b) (i32.eq (local.get $filter) (i32.const 3)))))
    , &.{});
    for (0..256) |i| {
        const a: u8 = @intCast(i);
        for (0..256) |j| {
            const b: u8 = @intCast(j);
            // avgr_u rounds up. Complementing before and after rounds down.
            const inv: u8 = @intCast((@as(u16, ~a) + ~b + 1) >> 1);
            const expected = (i + j) / 2;
            if (~inv != expected or (@as(u16, a) + b) >> 1 != expected or (i + j) >> 1 != expected)
                return error.AverageMismatch;
            for (0..256) |k| try checkPaeth(a, b, @intCast(k));
        }
    }
}

test "image math PNG subtract and restore are inverses on every byte pair" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "png/rows");
    const filter = try m.func(file, "$pngFilterRow");
    const restore = try m.func(file, "$restorePng");
    try m.shape(try m.nth(filter, "i8x16.sub", "", 0),
        \\(i8x16.sub (v128.load (i32.add (local.get $p) (local.get $x)))
        \\ (call $pngAverage16 (v128.load (i32.add (local.get $p) (local.get $left)))
        \\   (v128.load (i32.add (local.get $above) (local.get $x)))))
    , &.{});
    try m.shape(try m.nth(filter, "i8x16.sub", "", 1),
        \\(i8x16.sub (v128.load (i32.add (local.get $p) (local.get $x)))
        \\ (call $paeth16 (v128.load (i32.add (local.get $p) (local.get $left)))
        \\   (v128.load (i32.add (local.get $above) (local.get $x)))
        \\   (v128.load (i32.add (local.get $above) (local.get $left)))))
    , &.{});
    try m.shape(try m.nth(filter, "i32.store8", "", 0),
        \\(i32.store8 offset=1 (i32.add (local.get $out) (local.get $x))
        \\ (i32.sub (i32.load8_u (i32.add (local.get $p) (local.get $x))) (local.get $a)))
    , &.{});
    try m.shape(try m.assignment(restore, "$mask", 0),
        \\(i16x8.lt_u (v128.const i16x8 0 1 2 3 4 5 6 7) (i16x8.splat (local.get $stride)))
    , &.{});
    try m.shape(try m.assignment(restore, "$left", 3),
        \\(i8x16.add (v128.and (local.get $left) (local.get $mask)) (i16x8.extend_low_i8x16_u (local.get $window)))
    , &.{});
    try m.shape(try m.nth(restore, "i8x16.narrow_i16x8_u", "", 0),
        \\(i8x16.narrow_i16x8_u (local.get $left) (local.get $left))
    , &.{});
    const tail = try (try m.nth(restore, "loop", "$paethRow", 0)).children();
    try m.shape(try m.nth(tail, "i32.store8", "", 0),
        \\(i32.store8 (local.get $p) (i32.add (i32.load8_u (local.get $p))
        \\ (call $paeth (i32.load8_u (i32.add (local.get $row) (local.get $i))) (i32.load8_u (local.get $q))
        \\   (i32.load8_u (i32.add (local.get $prev) (local.get $i))))))
    , &.{});
    // For lanes below stride the mask is all ones. Each high byte is zero
    // and i8x16.add has no carry across bytes, so narrowing changes nothing.
    for (0..256) |i| {
        const x: u8 = @intCast(i);
        for (0..256) |j| {
            const p: u8 = @intCast(j);
            const residual = x -% p;
            const scalar: u8 = @truncate(@as(u32, x) -% p);
            if (scalar != residual or residual +% p != x or ((@as(u32, scalar) + p) & 255) != x)
                return error.ResidualMismatch;
        }
    }
}

test "image math PNG big-endian 16-bit samples round to the nearest byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "png/rows");
    try m.shape(try m.nth(file, "func", "$pngScale", 0),
        \\(func $pngScale (param $v i32) (param $max i32) (result i32)
        \\ (i32.div_u (i32.add (i32.mul (local.get $v) (i32.const 255)) (i32.shr_u (local.get $max) (i32.const 1))) (local.get $max)))
    , &.{});
    try m.shape(try m.nth(file, "func", "$pngScale8", 0),
        \\(func $pngScale8 (param $v v128) (result v128)
        \\ (local.set $v (i16x8.add_sat_u
        \\   (i8x16.shuffle 1 0 3 2 5 4 7 6 9 8 11 10 13 12 15 14 (local.get $v) (local.get $v))
        \\   (i16x8.splat (i32.const 128))))
        \\ (i16x8.shr_u (i16x8.sub (local.get $v) (i16x8.shr_u (local.get $v) (i32.const 8))) (i32.const 8)))
    , &.{});
    // The shuffle swaps both bytes in each pair before little-endian lane arithmetic.
    for (0..65_536) |sample| {
        const v: u16 = @intCast(sample);
        const t = v +| 128;
        const simd = (t - (t >> 8)) >> 8;
        const scalar = (sample * 255 + (65_535 >> 1)) / 65_535;
        const nearest = (sample + 128) / 257;
        if (scalar != nearest or simd != nearest) return error.SampleMismatch;
    }
}
