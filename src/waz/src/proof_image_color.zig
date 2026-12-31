//! Arithmetic on byte samples at the color matrix boundaries. Assume the
//! specified RGB or Y,U,V lanes after loading, pairing or interpolation.
//! Quantization, spatial filtering, profiles and the codecs are out of scope.
const std = @import("std");
const m = @import("proof_wat_math.zig");
const expect = std.testing.expect;

fn byte(x: i64) i64 {
    return @min(255, @max(0, x));
}

fn checkPacking(a: std.mem.Allocator) !void {
    const store = try m.func(try m.source(a, "color"), "$storeRgb8");
    try m.shape(try m.assignment(store, "$rg", 0), "(i8x16.narrow_i16x8_u (local.get $r) (local.get $g))", &.{});
    try m.shape(try m.assignment(store, "$ba", 0), "(i8x16.narrow_i16x8_u (local.get $b) (i16x8.splat (i32.const 255)))", &.{});
}

test "image math JPEG inverse matrix matches the scalar byte formula including ties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "jpeg/idct");
    try checkPacking(arena.allocator());
    try m.shape(try m.nth(try m.func(file, "$jWrite8"), "call", "$storeRgb8", 0),
        \\(call $storeRgb8 (call $addr (local.get $dst) (local.get $x)) (local.get $count) (local.get $r) (local.get $g) (local.get $b))
    , &.{});
    const rgb = try m.func(file, "$jpegRgb8");
    try m.shape(try m.assignment(rgb, "$u", 0), "(i16x8.sub (i16x8.extend_low_i8x16_u (local.get $uv)) (i16x8.splat (i32.const 128)))", &.{});
    try m.shape(try m.assignment(rgb, "$v", 0), "(i16x8.sub (i16x8.extend_high_i8x16_u (local.get $uv)) (i16x8.splat (i32.const 128)))", &.{});
    try m.shape(try m.assignment(rgb, "$r", 0),
        \\(i16x8.add (local.get $v) (i16x8.q15mulr_sat_s (local.get $v) (i16x8.splat (i32.const 13173))))
    , &.{});
    try m.shape(try m.assignment(rgb, "$b", 0),
        \\(i16x8.sub (i16x8.add (local.get $u) (i16x8.q15mulr_sat_s (local.get $u) (i16x8.splat (i32.const 25296))))
        \\  (i16x8.eq (local.get $u) (i16x8.splat (i32.const 125))))
    , &.{});
    try m.shape(try m.nth(try m.func(file, "$jpegGreen4"), "i32x4.shr_s", "", 0),
        \\(i32x4.shr_s (i32x4.sub (i32x4.splat (i32.const 2097184))
        \\ (i32x4.add (i32x4.shl (i32x4.dot_i16x8_s (local.get $pairs)
        \\  (v128.const i16x8 1409 2925 1409 2925 1409 2925 1409 2925)) (i32.const 10))
        \\ (i32x4.dot_i16x8_s (local.get $pairs) (v128.const i16x8 595 103 595 103 595 103 595 103)))) (i32.const 22))
    , &.{});
    try m.shape(try m.assignment(rgb, "$g", 0),
        \\(i16x8.add (local.get $l) (i16x8.narrow_i32x4_s
        \\ (call $jpegGreen4 (i8x16.shuffle 0 1 16 17 2 3 18 19 4 5 20 21 6 7 22 23 (local.get $u) (local.get $v)))
        \\ (call $jpegGreen4 (i8x16.shuffle 8 9 24 25 10 11 26 27 12 13 28 29 14 15 30 31 (local.get $u) (local.get $v)))))
    , &.{});
    try m.shape(try m.assignment(rgb, "$g", 1),
        \\(i16x8.add (local.get $g) (v128.and
        \\ (i16x8.lt_u (i16x8.sub (local.get $l) (i16x8.splat (i32.const 111))) (i16x8.splat (i32.const 36)))
        \\ (i16x8.eq (i8x16.shuffle 0 8 1 9 2 10 3 11 4 12 5 13 6 14 7 15 (local.get $uv) (local.get $uv))
        \\ (i16x8.splat (i32.const 0xb24e)))))
    , &.{});
    try m.shape(try m.nth(rgb, "call", "$jWrite8", 0),
        \\(call $jWrite8 (local.get $dst) (local.get $scratch) (local.get $x) (local.get $y) (local.get $count)
        \\ (i16x8.add (local.get $l) (local.get $r)) (local.get $g) (i16x8.add (local.get $l) (local.get $b)))
    , &.{});
    const scalar = try m.func(file, "$jpegRegion");
    try m.shape(try m.assignment(scalar, "$g", 3),
        \\(f64.sub (f64.sub (local.get $r) (f64.mul (f64.const 0.344136) (local.get $cb))) (f64.mul (f64.const 0.714136) (local.get $cr)))
    , &.{});
    try m.shape(try m.assignment(scalar, "$r", 1), "(f64.add (local.get $r) (f64.mul (f64.const 1.402) (local.get $cr)))", &.{});
    try m.shape(try m.assignment(scalar, "$b", 3), "(f64.add (local.get $r) (f64.mul (f64.const 1.772) (local.get $cb)))", &.{});
    try m.shape(try m.nth(try m.func(file, "$jpegClamp"), "i32.trunc_sat_f64_u", "", 0),
        \\(i32.trunc_sat_f64_u (f64.min (f64.const 255) (f64.add (local.get $x) (f64.const 0.5))))
    , &.{});
    // The largest green dot product including bias is below 2^30.
    // Rounded Q15 results and channel sums are well within signed i16.
    var ties: usize = 0;
    var jfif_differences: usize = 0;
    var u: i32 = -128;
    while (u < 128) : (u += 1) {
        var v: i32 = -128;
        while (v < 128) : (v += 1) {
            const r = v + ((13173 * v + 16384) >> 15);
            const b = u + ((25296 * u + 16384) >> 15) + @as(i32, @intFromBool(u == 125));
            const g = (2097184 - (((1409 * u + 2925 * v) << 10) + 595 * u + 103 * v)) >> 22;
            // Exact decimal coefficients, with ties toward positive infinity.
            try expect(r == @divFloor(1402 * v + 500, 1000));
            try expect(b == @divFloor(1772 * u + 500, 1000));
            try expect(g == @divFloor(500000 - 344136 * u - 714136 * v, 1000000));
            // JFIF 1.02 prints five digits after the point. Compare the
            // literal decimal matrix separately from the library's six.
            const jfif = @divFloor(50000 - 34414 * u - 71414 * v, 100000);
            const cb: f64 = @floatFromInt(u);
            const cr: f64 = @floatFromInt(v);
            var y: i32 = 0;
            while (y < 256) : (y += 1) {
                const l: f64 = @floatFromInt(y);
                const adjust: i32 = @intFromBool(u == 0x4e - 128 and v == 0xb2 - 128 and y >= 111 and y < 147);
                ties += @intCast(adjust);
                try expect(byte(y + r) == jpegClamp(l + 1.402 * cr));
                try expect(byte(y + b) == jpegClamp(l + 1.772 * cb));
                try expect(byte(y + g - adjust) == jpegClamp((l - 0.344136 * cb) - 0.714136 * cr));
                const difference = @abs(byte(y + g - adjust) - byte(y + jfif));
                try expect(difference <= 1);
                jfif_differences += @intCast(difference);
            }
        }
    }
    try expect(ties == 36);
    try expect(jfif_differences == 4952);
}

fn jpegClamp(x: f64) i64 {
    return @intFromFloat(@max(0, @min(255, x + 0.5)));
}

test "image math JPEG white matte preserves all neutral gray and alpha pairs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "jpeg/encode");
    const forward = try m.func(file, "$jpegForward");
    const pixel = try m.func(file, "$jpegPair");
    try m.shape(try m.nth(forward, "f64.div", "", 0), "(f64.div (f64.convert_i32_u (local.get $i)) (f64.const 255))", &.{});
    try m.shape(try m.nth(try m.func(file, "$jpegMatte"), "f64x2.sub", "", 0),
        \\(f64x2.sub (f64x2.splat (f64.const 255)) (f64x2.mul (local.get $alpha)
        \\ (f64x2.convert_low_i32x4_s (v128.and (local.get $pair) (i32x4.splat (i32.const 255))))))
    , &.{});
    try m.shape(try m.assignment(pixel, "$pair", 2), "(v128.not (local.get $pair))", &.{});
    try m.shape(try m.assignment(pixel, "$l", 0),
        \\(f64x2.add (f64x2.mul (local.get $r) (f64x2.splat (f64.const 0.299)))
        \\ (f64x2.add (f64x2.mul (local.get $g) (f64x2.splat (f64.const 0.587))) (f64x2.mul (local.get $b) (f64x2.splat (f64.const 0.114)))))
    , &.{});
    try m.shape(try m.nth(pixel, "f64x2.div", "", 0), "(f64x2.div (f64x2.sub (local.get $b) (local.get $l)) (local.get $cbDiv))", &.{});
    try m.shape(try m.nth(pixel, "f64x2.div", "", 1), "(f64x2.div (f64x2.sub (local.get $r) (local.get $l)) (local.get $crDiv))", &.{});
    // Before division and subsampling, compare neutral chroma numerators
    // with zero and rounded luma with the exact rational white composite.
    for (0..256) |alpha| {
        for (0..256) |gray| {
            const x = 255 - (@as(f64, @floatFromInt(alpha)) / 255) * @as(f64, @floatFromInt(255 - gray));
            const y = 0.299 * x + (0.587 * x + 0.114 * x);
            try expect(@abs(x - y) < 1e-12);
            try expect(jpegClamp(y) == (255 * 255 - alpha * (255 - gray) + 127) / 255);
        }
    }
}

// Read a repeated pair of signed dot-product coefficients directly from WAT.
fn pair(vector: m.Cursor) ![2]i64 {
    var lanes: [8]m.Cursor = undefined;
    try m.shape(vector, "(v128.const i16x8 ? ? ? ? ? ? ? ?)", &lanes);
    for (lanes, 0..) |lane, i| try expect(lane.is(lanes[i % 2].text()));
    return .{ try std.fmt.parseInt(i16, lanes[0].text(), 10), try std.fmt.parseInt(i16, lanes[1].text(), 10) };
}

test "image math VP8 studio range forward matrix bounds for every RGB and 2x2 sum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "vp8/predict");
    const uv = try m.func(file, "$vpStoreUV");
    const outputs = [_]m.Cursor{ try m.nth(try m.func(file, "$vpLuma4"), "i32x4.add", "", 0), try m.assignment(uv, "$u", 0), try m.assignment(uv, "$v", 0) };
    for (outputs, 0..) |out, c| {
        var vectors: [2]m.Cursor = undefined;
        if (c == 0) {
            try m.shape(out,
                \\(i32x4.add (local.get $g) (i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 1081344))
                \\ (i32x4.add (i32x4.dot_i16x8_s (local.get $rb) ?) (i32x4.dot_i16x8_s (local.get $g) ?))) (i32.const 16)))
            , &vectors);
        } else {
            try m.shape(out,
                \\(i32x4.shr_s (i32x4.add (i32x4.splat (i32.const 33685504))
                \\ (i32x4.add (i32x4.dot_i16x8_s (local.get $r) ?) (i32x4.dot_i16x8_s (local.get $g) ?))) (i32.const 18))
            , &vectors);
        }
        const rb = try pair(vectors[0]);
        const green = try pair(vectors[1]);
        try expect(green[1] == 0);
        const kg = green[0] + @as(i64, if (c == 0) 65536 else 0);
        const n: i64 = if (c == 0) 1 else 4;
        const bias: i64 = if (c == 0) 16 else 128;
        const q = 65536 * n;
        try expect(bias * q + @divExact(q, 2) == @as(i64, if (c == 0) 1081344 else 33685504));
        if (c != 0) try expect(rb[0] + kg + rb[1] == 0); // neutral chroma is exactly 128
        // BT.601 weights (299,587,114)/1000 with excursions 219 and 224.
        // All affine extrema occur at vertices, before final half-up rounding.
        const ends = [_]i64{ 0, 255 * n };
        for (0..8) |corner| {
            const r = ends[corner & 1];
            const g = ends[(corner >> 1) & 1];
            const b = ends[corner >> 2];
            const y = 299 * r + 587 * g + 114 * b;
            const num = [_]i64{ 219 * y, 224 * (1000 * b - y), 224 * (1000 * r - y) };
            const den = 255 * n * ([_]i64{ 1000, 1772, 1402 })[c];
            const dot = rb[0] * r + kg * g + rb[1] * b;
            try expect(4 * @abs(dot * den - num[c] * q) < den * q);
            const code = bias + @divFloor(dot + @divExact(q, 2), q);
            try expect(if (c == 0) code >= 16 and code <= 235 else code >= 16 and code <= 240);
        }
    }
}

test "image math VP8 inverse studio range matrix has less than 0.6 byte error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try m.source(arena.allocator(), "vp8/filter");
    try checkPacking(arena.allocator());
    const rgba = try m.func(file, "$vpRGBA");
    try m.shape(try m.nth(try m.func(file, "$vpScale8"), "i16x8.add", "", 0),
        \\(i16x8.add (i16x8.mul (local.get $v) (i16x8.splat (i32.shr_u (local.get $k) (i32.const 8))))
        \\ (i16x8.shr_u (i16x8.mul (local.get $v) (i16x8.splat (i32.and (local.get $k) (i32.const 255)))) (i32.const 8)))
    , &.{});
    try m.shape(try m.assignment(rgba, "$l", 0), "(call $vpScale8 (v128.load8x8_u (i32.add (local.get $row) (local.get $x))) (i32.const 19077))", &.{});
    try m.shape(try m.nth(rgba, "call", "$storeRgb8", 0),
        \\(call $storeRgb8 (call $addr (local.get $dst) (local.get $x)) (i32.sub (local.get $w) (local.get $x))
        \\ (i16x8.shr_u (i16x8.sub_sat_u (i16x8.add (local.get $l) (call $vpScale8 (local.get $v) (i32.const 26149))) (i16x8.splat (i32.const 14234))) (i32.const 6))
        \\ (i16x8.shr_u (i16x8.sub_sat_u (i16x8.add (local.get $l) (i16x8.splat (i32.const 8708)))
        \\ (i16x8.add (call $vpScale8 (local.get $u) (i32.const 6419)) (call $vpScale8 (local.get $v) (i32.const 13320)))) (i32.const 6))
        \\ (i16x8.shr_u (i16x8.sub_sat_u (i16x8.add (local.get $l) (call $vpScale8 (local.get $u) (i32.const 33050))) (i16x8.splat (i32.const 17685))) (i32.const 6)))
    , &.{});
    // BT.601 inverse with exact decimal Kr=.299, Kb=.114. Split products
    // fit u16 (255*255), as do sums (19077+33050). Signs follow scaling.
    const d = 219 * 224 * 1000 * 587;
    const y = 255 * (d / 219);
    const cb = 255 * 1772 * 219;
    const cr = 255 * 1402 * 219;
    const ref = [3][3]i64{ .{ y, 0, cr * 587 }, .{ y, -cb * 114, -cr * 299 }, .{ y, cb * 587, 0 } };
    const fixed = [3][3]i64{ .{ 19077, 0, 26149 }, .{ 19077, -6419, -13320 }, .{ 19077, 33050, 0 } };
    for (ref, fixed, [_]i64{ -14234, 8708, -17685 }) |ideal, q, bias| {
        // Remove the +32 half-step. Triangle inequality over independent
        // Y,U,V residuals covers all triples, including out-of-gamut bytes.
        var bound = @abs((bias - 32) * d + 64 * (16 * y + 128 * (ideal[1] + ideal[2])));
        for (ideal, q) |k, coeff| {
            var peak: u64 = 0;
            var x: i64 = 0;
            while (x < 256) : (x += 1) peak = @max(peak, @abs(@divTrunc(x * coeff, 256) * d - 64 * x * k));
            bound += peak;
        }
        // Rounding adds at most 0.5 and saturation is nonexpansive.
        try expect(10 * bound < 64 * d);
    }
}
