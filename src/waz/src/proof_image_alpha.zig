//! Porter-Duff on straight RGBA8. The two input colors are in the
//! same encoded color space. The JS options order gives the mode numbers.
const std = @import("std");
const m = @import("proof_wat_math.zig");
const Query = @import("proof_numeric.zig");
const io = std.testing.io;

fn checkFactors(a: std.mem.Allocator) !void {
    const options = try std.Io.Dir.cwd().readFileAlloc(io, "../js/options.js", a, .limited(1024 * 1024));
    if (std.mem.find(u8, options,
        \\["over", "in", "atop", "out", "xor", "lighter"].indexOf(composite)
    ) == null) return error.CompositeOrder;
    const file = try m.source(a, "transform");
    try m.checkPixelMath(file);
    const compose = try m.func(file, "$composite");
    try m.shape(try m.assignment(compose, "$front", 0), "(call $weighted (local.get $q) (local.get $opacity))", &.{});
    try m.shape(try m.nth(compose, "if", "", 0),
        \\(if (local.get $mode)
        \\ (then (call $composePixel (local.get $p) (local.get $front) (local.get $mode)))
        \\ (else
        \\  (local.set $back (call $weighted (local.get $p) (f32.sub (f32.const 1)
        \\   (f32.div (f32x4.extract_lane 3 (local.get $front)) (f32.const 255)))))
        \\  (if (f32.gt (f32x4.extract_lane 3 (local.get $front)) (f32.const 0))
        \\   (then (i32.store (local.get $p) (call $packF (call $straight (f32x4.add (local.get $front) (local.get $back)))))))))
    , &.{});
    const pixel = try m.func(file, "$composePixel");
    try m.shape(try m.assignment(pixel, "$pixel", 0), "(call $pixelF (local.get $p))", &.{});
    try m.shape(try m.assignment(pixel, "$a", 0), "(f32.div (f32x4.extract_lane 3 (local.get $front)) (f32.const 255))", &.{});
    try m.shape(try m.assignment(pixel, "$b", 0), "(f32.div (f32x4.extract_lane 3 (local.get $pixel)) (f32.const 255))", &.{});
    try m.shape(try m.nth(pixel, "if", "", 0),
        \\(if (i32.eq (local.get $mode) (i32.const 5)) (then
        \\ (local.set $sum (f32x4.add (local.get $front) (call $weightedPixel (local.get $pixel) (f32.const 1))))
        \\ (local.set $sum (f32x4.replace_lane 3 (local.get $sum)
        \\  (f32.min (f32.const 255) (f32x4.extract_lane 3 (local.get $sum))))))
        \\ (else
        \\  (if (i32.gt_u (local.get $mode) (i32.const 2))
        \\   (then (local.set $b (f32.sub (f32.const 1) (local.get $b)))))
        \\  (if (i32.eqz (i32.and (local.get $mode) (i32.const 1)))
        \\   (then (local.set $back (call $weightedPixel (local.get $pixel) (f32.sub (f32.const 1) (local.get $a))))))
        \\  (local.set $sum (f32x4.add (f32x4.mul (local.get $front) (f32x4.splat (local.get $b))) (local.get $back)))))
    , &.{});
    try m.shape(try m.nth(pixel, "i32.store", "", 0), "(i32.store (local.get $p) (call $packF (call $straight (local.get $sum))))", &.{});
}

test "image math six Porter-Duff operators match coverage and premultiplied color" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try checkFactors(a);
    // Reference from disjoint regions of a unit pixel. The two source
    // and destination only parts and their overlap have masses s, d, z.
    const ref = [_][2][]const u8{
        .{ "(+ s z d)", "(+ (* (+ s z) x) (* d y))" },
        .{ "z", "(* z x)" },
        .{ "b", "(+ (* z x) (* d y))" },
        .{ "s", "(* s x)" },
        .{ "(+ s d)", "(+ (* s x) (* d y))" },
        .{ "(cap (+ a b))", "(+ (* a x) (* b y))" },
    };
    for (ref, 0..) |spec, mode| {
        const script = try std.fmt.allocPrint(a,
            \\(set-logic QF_NRA)
            \\(set-option :timeout 5000)
            \\(declare-const a Real)
            \\(declare-const b Real)
            \\(declare-const x Real)
            \\(declare-const y Real)
            \\(assert (and (<= 0 a 1) (<= 0 b 1) (<= 0 x 1) (<= 0 y 1)))
            \\(define-fun cap ((v Real)) Real (ite (> v 1) 1.0 v))
            \\(define-fun s () Real (* a (- 1 b)))
            \\(define-fun d () Real (* b (- 1 a)))
            \\(define-fun z () Real (* a b))
            \\(define-fun m () Real {d}.0)
            \\(define-fun f () Real (ite (or (= m 0) (= m 5)) 1.0 (ite (> m 2) (- 1 b) b)))
            \\(define-fun g () Real (ite (= m 5) 1.0 (ite (or (= m 1) (= m 3)) 0.0 (- 1 a))))
            \\(define-fun mass () Real (+ (* a f) (* b g)))
            \\(define-fun alpha () Real (ite (= m 5) (cap mass) mass))
            \\(define-fun color () Real (+ (* a x f) (* b y g)))
            \\(check-sat)
            \\(assert (not (and (= alpha {s}) (= color {s}) (<= 0 alpha 1)
            \\ (<= 0 color mass) (=> (= alpha 0) (= color 0)))))
            \\(check-sat)
            \\
        , .{ mode, spec[0], spec[1] });
        try Query.check(io, "Porter-Duff", script);
    }
}

test "image math opacity one has exact alpha bytes and bounded straight RGB error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkFactors(arena.allocator());
    for (0..256) |s| {
        const a: f32 = @floatFromInt(s);
        for (0..256) |d| {
            const b: f32 = @floatFromInt(d);
            const u = a / 255;
            const v = b / 255;
            const front = [_]f32{ 1, v, v, 1 - v, 1 - v, 1 };
            const back = [_]f32{ 1 - u, 0, 1 - u, 0, 1 - u, 1 };
            // Exact reference masses scaled by 255, in byte units.
            const fs = [_]usize{ 255, d, d, 255 - d, 255 - d, 255 };
            const fb = [_]usize{ 255 - s, 0, 255 - s, 0, 255 - s, 255 };
            for (0..6) |mode| {
                const left = s * fs[mode];
                const right = d * fb[mode];
                const mass = @min(255 * 255, left + right);
                const dest = b * back[mode];
                const raw = a * front[mode] + dest;
                const alpha = if (mode == 5) @min(255, raw) else raw;
                const byte: usize = @intFromFloat(alpha + 0.5);
                if (byte != (mass + 127) / 255) return error.CompositeAlpha;
                if (mass == 0) {
                    if (alpha != 0) return error.CompositeZero;
                    continue;
                }
                // The source RGB product a*x is exact before multiplying
                // by the factor. The destination applies its factor first.
                // f64 holds each exact scaled coefficient and difference.
                const z = @as(f64, alpha) * 255;
                if (!(z > 0)) return error.CompositeZero;
                const measured = [_]f64{ @as(f64, a) * front[mode] * 255, @as(f64, dest) * 255, z };
                for (measured, [_]usize{ left, right, mass }) |got, expected| {
                    if (@abs(got - @as(f64, @floatFromInt(expected))) > z * 0x1p-22)
                        return error.CompositeWeight;
                }
            }
        }
    }
    // The exact channel is <=510 even for lighter. Two coefficient
    // deviations and one denominator deviation cost (255+255+510)*2^-22.
    // Each nonnegative term sees one rounded product, the sum and division.
    // Include the final addition of 0.5. Saturating never increases error.
    const drift = 1020 * 0x1p-22;
    const u = 0x1p-24;
    if (510 + drift + 0.5 >= 512 or drift + 512 * 4 * u / (1 - 4 * u) >= 0x1p-11)
        return error.CompositeRounding;
}

fn pack(v: f32) i64 {
    return @intFromFloat(@min(255, v + 0.5));
}

// Sampled regression only. Compare binary32 results with independent
// rational channel and alpha rounding on a grid of fractional opacities.
test "image math sampled composite colors and fractional opacities stay within one byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkFactors(arena.allocator());
    const alphas = [_]i64{ 0, 1, 2, 3, 15, 64, 127, 128, 129, 192, 253, 254, 255 };
    const colors = [_]i64{ 0, 1, 64, 127, 128, 191, 254, 255 };
    const unit = 255 * 256;
    for ([_]i64{ 0, 1, 64, 127, 128, 167, 192, 255 }) |opacity| {
        for (alphas) |src| {
            for (alphas) |dst| {
                const s = src * opacity;
                const d = dst * 256;
                const a = @as(f32, @floatFromInt(s)) / 256;
                const b: f32 = @floatFromInt(dst);
                const fs = [_]i64{ unit, d, d, unit - d, unit - d, unit };
                const fb = [_]i64{ unit - s, 0, unit - s, 0, unit - s, unit };
                const f = [_]f32{ 1, b / 255, b / 255, 1 - b / 255, 1 - b / 255, 1 };
                const g = [_]f32{ 1 - a / 255, 0, 1 - a / 255, 0, 1 - a / 255, 1 };
                for (0..6) |mode| {
                    const left = s * fs[mode];
                    const right = d * fb[mode];
                    const mass = @min(unit * unit, left + right);
                    const back = b * g[mode];
                    const raw = a * f[mode] + back;
                    const alpha = if (mode == 5) @min(255, raw) else raw;
                    const ref_alpha = @divFloor(255 * mass + unit * unit / 2, unit * unit);
                    try std.testing.expect(@abs(pack(alpha) - ref_alpha) <= 1);
                    for (colors) |x| {
                        for (colors) |y| {
                            // Over with zero source coverage preserves hidden destination RGB.
                            if (mode == 0 and s == 0) continue;
                            const ref = if (mass == 0) 0 else @min(255, @divFloor(left * x + right * y + @divFloor(mass, 2), mass));
                            const sum = (@as(f32, @floatFromInt(x)) * a) * f[mode] + @as(f32, @floatFromInt(y)) * back;
                            const got = if (alpha == 0) 0 else pack(sum / alpha);
                            try std.testing.expect(@abs(got - ref) <= 1);
                        }
                    }
                }
            }
        }
    }
}
