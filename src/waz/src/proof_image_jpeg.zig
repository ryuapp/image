//! Static checks on the JPEG transform tables and selected arithmetic trees.
//! Assume 8-bit precision, correct block layout, table selection and SIMD
//! routing, and strict binary64 operations. Inputs here are centered samples
//! before FDCT, excluding color conversion, subsampling and entropy coding.
const std = @import("std");
const m = @import("proof_wat_math.zig");
const expect = std.testing.expect;
const Allocator = std.mem.Allocator;
const Matrix = [8][8]f64;

fn data(file: m.Cursor, name: []const u8) !m.Cursor {
    var it = try (try m.nth(file, "data", name, 0)).children();
    _ = try it.word();
    return it;
}

fn matrix(a: Allocator, it: *m.Cursor) !Matrix {
    var b: Matrix = undefined;
    for (&b) |*row| {
        const bytes = try it.string(a);
        try expect(bytes.len == 64);
        for (row, 0..) |*cell, x| cell.* = @bitCast(std.mem.readInt(u64, bytes[x * 8 ..][0..8], .little));
    }
    return b;
}

// Enclose cos(k*pi/16) on a 2^-56 grid without invoking libm. The
// positive half-angle root is monotone on the reduced first quadrant.
const unit: i128 = 1 << 56;
fn floorRoot(n: i128) i128 {
    var lo: i128 = 0;
    var hi: i128 = 2 * unit;
    while (lo + 1 < hi) {
        const mid = (lo + hi) >> 1;
        if (mid * mid <= n) lo = mid else hi = mid;
    }
    return lo;
}

fn cosine(k: usize) [2]i128 {
    const i = k % 32;
    if (i > 16) return cosine(32 - i);
    if (i > 8) {
        const part = cosine(16 - i);
        return .{ -part[1], -part[0] };
    }
    if (i == 8) return .{ 0, 0 };
    if (i == 0) return .{ unit, unit };
    const twice = cosine(2 * i);
    return .{
        floorRoot((unit + twice[0]) * (unit >> 1)),
        floorRoot((unit + twice[1]) * (unit >> 1)) + 1,
    };
}

test "image math JPEG basis agrees with the cosine formula and bounds both separable passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var full = try data(try m.source(a, "jpeg/tables"), "$jpegBasis");
    const b = try matrix(a, &full);
    for (b, 0..) |row, u| {
        for (row, 0..) |w, x| {
            // T.81 Annex A.3.3 has DC weight 1/sqrt(8) = cos(pi/4)/2.
            const interval = cosine(if (u == 0) 4 else (2 * x + 1) * u);
            const v = w * 0x1p56;
            try expect(@abs(w) <= 0.5 and @trunc(v) == v);
            const scaled: i128 = @intFromFloat(v);
            for (interval) |endpoint| try expect(@abs(2 * scaled - endpoint) < 1 << 11);
        }
    }
    // Each product of two basis weights deviates by < 2^-46 since
    // each weight has magnitude <= 1/2. At most 18 rounded operations
    // on any path through two eight-term dot products, gamma_18 < 2^-48.
    // The absolute term sum is at most 16*M plus the inverse level shift.
    // Both bounds precede quantization or packing. Assume normal-or-zero
    // intermediates and the ordered separable sums with correct lane routing.
    try expect(18 * (1 << 48) < (1 << 53) - 18);
    inline for (.{ 128, 32768 * 255 }, .{ 32, 16 }) |mag, bits| {
        const error_units = 4 * 64 * mag + 16 * mag + 128;
        try expect(error_units < 1 << (48 - bits));
    }
}

// All live coefficients are dyadics on the 2^-56 grid. Check that before
// computing both Gram matrices in exact signed integers. The largest product
// is 2^110, and a dot product contains at most eight terms.
fn gram(b: Matrix, n: usize) !void {
    var scaled: [8][8]i128 = undefined;
    for (0..n) |i| {
        var norm: u128 = 0;
        for (0..n) |j| {
            const value = b[i][j] * 0x1p56;
            try expect(@abs(value) <= 0x1p55 and @trunc(value) == value);
            scaled[i][j] = @intFromFloat(value);
            norm += @abs(scaled[i][j]);
        }
        try expect(norm < 3 << 56);
    }
    for (0..n) |i| {
        for (0..n) |j| {
            var rows: i128 = 0;
            var cols: i128 = 0;
            for (0..n) |k| {
                rows += scaled[i][k] * scaled[j][k];
                cols += scaled[k][i] * scaled[k][j];
            }
            // The retained n-by-n IDCT has squared row and column norm n/8.
            const target: i128 = if (i == j) @as(i128, n) << 109 else 0;
            try expect(@abs(rows - target) < 1 << 66 and @abs(cols - target) < 1 << 66);
        }
    }
}

test "image math JPEG exact full and reduced basis Gram errors below 2^-46" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try m.source(a, "jpeg/tables");
    const container = try m.source(a, "jpeg/container");
    try m.shape(try m.nth(try m.func(tables, "$jpegInit"), "memory.init", "$jpegBasis", 0), "(memory.init $jpegBasis (global.get $dctBasis) (i32.const 0) (i32.const 512))", &.{});
    try m.shape(try m.nth(try m.func(container, "$jfPixelRows"), "memory.init", "$jpegReduced", 0),
        \\(memory.init $jpegReduced (global.get $dctBasis)
        \\  (i32.shl (i32.sub (local.get $shift) (i32.const 1)) (i32.const 9)) (i32.const 512))
    , &.{});
    var full = try data(tables, "$jpegBasis");
    const b = try matrix(a, &full);
    try full.done();
    try gram(b, 8);
    for (b[0]) |dc| try expect(dc > 0 and dc == b[0][0]);
    var reduced = try data(container, "$jpegReduced");
    for ([_]usize{ 4, 2, 1 }) |n| {
        const r = try matrix(a, &reduced);
        try gram(r, n);
        for (0..n) |u| {
            for (0..n) |x| try expect(r[u][x] == b[u * @divExact(8, n)][x]);
        }
    }
    try reduced.done();
}

fn level(v: f64) i32 {
    const bits: u64 = @bitCast(v + 0x1.8p52);
    return @bitCast(@as(u32, @truncate(bits)));
}

test "image math JPEG nearest-even levels and exact half-step AC mask" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const enc = try m.source(arena.allocator(), "jpeg/encode");
    try m.shape(try m.nth(try m.func(enc, "$jpgLevel"), "i32.wrap_i64", "", 0), "(i32.wrap_i64 (i64.reinterpret_f64 (f64.add (local.get $v) (f64.const 0x1.8p52))))", &.{});
    const quant = try m.func(enc, "$jpegQuantize");
    try m.shape(try m.assignment(quant, "$level", 0), "(call $jpgLevel (f64.div (f64.load (local.get $src)) (f64.convert_i32_u (i32.load8_u (local.get $q)))))", &.{});
    try m.shape(try m.assignment(quant, "$v", 0),
        \\(f64.div (f64.load (i32.add (local.get $src) (i32.shl (local.get $k) (i32.const 3))))
        \\  (f64.convert_i32_u (i32.load8_u (i32.add (local.get $q) (local.get $k)))))
    , &.{});
    try m.shape(try m.assignment(quant, "$level", 1), "(call $jpgLevel (local.get $v))", &.{});
    const forward = try m.func(enc, "$jpegForward");
    inline for (.{ "Y", "UV" }, .{ "", ".64" }) |plane, suffix| {
        const op = "$jpeg.jpgHalf" ++ plane ++ ".f64.store";
        try m.shape(try m.nth(forward, "call", op, 0), "(call " ++ op ++ " (local.get $v) " ++
            "(f64.mul (f64.const 0.5) (f64.convert_i32_u (call $jpeg.jpegSteps.i32.load8_u" ++ suffix ++ " (local.get $u)))))", &.{});
    }
    const mask = try m.func(enc, "$jpgMaskRow");
    inline for (.{ "$a", "$b", "$c", "$d" }, .{ "0", "16", "32", "48" }, 0..) |lane, offset, i| {
        try m.shape(try m.nth(mask, "f64x2.gt", "", i), "(f64x2.gt (f64x2.abs (local.get " ++ lane ++
            ")) (v128.load offset=" ++ offset ++ " (i32.add (local.get $q) (local.get $u))))", &.{});
    }

    // Adding the bias is monotone in a single binade of spacing one.
    // Its low word is a signed displacement from the bias throughout the
    // interval. Check both endpoints and every transition, including ties.
    try expect(level(-2048) == -2048 and level(2048) == 2048);
    var i: i32 = -2048;
    while (i < 2048) : (i += 1) {
        const tie = @as(f64, @floatFromInt(i)) + 0.5;
        try expect(level(std.math.nextAfter(f64, tie, -2048)) == i);
        try expect(level(tie) == i + (i & 1));
        try expect(level(std.math.nextAfter(f64, tie, 2048)) == i + 1);
    }
    // Division by positive q is monotone. These adjacent binary64 inputs
    // separate the zero and nonzero sets for every positive byte step.
    for (1..256) |step| {
        const q: f64 = @floatFromInt(step);
        const edge = q * 0.5;
        const next = std.math.nextAfter(f64, edge, 2048);
        try expect(level(edge / q) == 0 and level(-edge / q) == 0);
        try expect(level(next / q) == 1 and level(-next / q) == -1);
    }
}

fn constantDot(weights: [8]f64, c: f64) f64 {
    var sum: f64 = 0;
    for (weights) |w| sum += w * c;
    return sum;
}

test "image math JPEG constant FDCT AC suppression and DC reconstruction bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const enc = try m.source(a, "jpeg/encode");
    const forward = try m.func(enc, "$jpegForward");
    try m.shape(try m.assignment(forward, "$u", 0), "(call $jpeg.dctOrder.i32.load8_u (local.get $i))", &.{});
    try m.shape(try m.assignment(forward, "$v", 0),
        \\(i32.or (i32.and (local.get $u) (i32.const 56))
        \\  (i32.shl (i32.and (local.get $u) (i32.const 7)) (i32.const 6)))
    , &.{});
    try m.shape(try m.nth(forward, "call", "$jpeg.dctColumns.f64.store", 0),
        \\(call $jpeg.dctColumns.f64.store (local.get $v)
        \\  (call $jpeg.dctBasis.f64.load (i32.shl (local.get $u) (i32.const 3))))
    , &.{});
    const tables = try m.source(a, "jpeg/tables");
    var order = try data(tables, "$jpegOrder");
    const indices = try order.string(a);
    try expect(indices.len == 64 and indices[0] == 0);
    try order.done();
    var pos: usize = 0;
    for (0..15) |diagonal| {
        const first: usize = diagonal -| 7;
        const last: usize = @min(7, diagonal);
        for (first..last + 1) |j| {
            const row = if (diagonal % 2 == 0) first + last - j else j;
            const col = diagonal - row;
            const index: usize = indices[pos];
            try expect(index == 8 * row + col);
            try expect(((index & 56) | ((index & 7) << 6)) == 8 * (col * 8 + row));
            pos += 1;
        }
    }
    try expect(pos == 64);
    const quant = try m.func(enc, "$jpegQuantize");
    try m.shape(try m.nth(quant, "call", "$jpegFDCT", 0), "(call $jpegFDCT (global.get $dctBasis) (local.get $src) (global.get $dctScratch) (i32.const 0))", &.{});
    var hole: [1]m.Cursor = undefined;
    try m.shape(try m.nth(quant, "call", "$jpegFDCT", 1), "(call $jpegFDCT (global.get $dctScratch) (global.get $dctColumns) (local.get $src) ?)", &hole);
    const fdct = try m.func(enc, "$jpegFDCT");
    // Bind all eight terms of the representative DC lane in each pass.
    for (0..8) |i| {
        try m.shape(try m.assignment(fdct, "$weight", i), "(v128.load64_splat ? (local.get $rows))", &hole);
        try expect(hole[0].is(try std.fmt.allocPrint(a, "offset={d}", .{8 * i})));
        const product = "(f64x2.mul (local.get $weight) (local.tee $v (v128.load ? (local.get $src))))";
        try m.shape(try m.assignment(fdct, "$a", i), if (i == 0) product else "(f64x2.add (local.get $a) " ++ product ++ ")", &hole);
        try expect(hole[0].is(try std.fmt.allocPrint(a, "offset={d}", .{64 * i})));
    }
    const dec = try m.source(a, "jpeg/idct");
    const idct = try m.func(dec, "$jpegIDCT");
    try m.shape(try m.assignment(idct, "$v", 4), "(f64x2.splat (f64.convert_i32_s (i32.mul (local.get $value) (call $jpeg.jpegSteps.i32.load16_u (local.get $i)))))", &.{});
    try m.shape(try m.assignment(idct, "$a", 5), "(f64x2.add (local.get $a) (f64x2.mul (local.get $v) (call $jpeg.dctBasis.v128.load (local.get $i))))", &.{});
    try m.shape(try m.assignment(idct, "$a", 6), "(v128.const f64x2 128 128)", &.{});
    try m.shape(try m.assignment(idct, "$a", 7), "(f64x2.add (local.get $a) (f64x2.mul (local.get $t) (local.get $v)))", &.{});
    try m.shape(try m.nth(try m.func(dec, "$jPack"), "i32x4.trunc_sat_f64x2_s_zero", "", 0), "(i32x4.trunc_sat_f64x2_s_zero (f64x2.add (local.get $a) (v128.const f64x2 0.5 0.5)))", &.{});

    var full = try data(tables, "$jpegBasis");
    const b = try matrix(a, &full);
    // For a constant block the first pass has identical columns. The
    // second pass is another constant dot, even for a nonzero AC residual.
    for (0..256) |gray| {
        const sample: f64 = @floatFromInt(gray);
        const c = sample - 128;
        const dc = constantDot(b[0], constantDot(b[0], c));
        try expect(@abs(dc - 8 * c) < 0x1p-36);
        for (b, 0..) |row, u| {
            const first = constantDot(row, c);
            for (b, 0..) |col, v| {
                if (u + v != 0) try expect(@abs(constantDot(col, first)) < 0x1p-36);
            }
        }
        // The quantizer sees the actual f64 DC. At ideal half steps the
        // small transform error can change the chosen integer level.
        for (1..256) |step| {
            const q: f64 = @floatFromInt(step);
            const dequantized = @as(f64, @floatFromInt(level(dc / q))) * q;
            const value = 128 + (dequantized * b[0][0]) * b[0][0];
            try expect(@abs(value - sample) <= q / 16 + 0x1p-32);
            const byte = @min(255, @max(0, @trunc(value + 0.5)));
            try expect(@abs(byte - sample) <= q / 16 + 0.5);
            if (step < 8) try expect(byte == sample);
        }
    }
}
