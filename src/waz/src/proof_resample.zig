//! Static obligations for the image resampler. No image module is instantiated.
//! Run from src/waz with Zig and Z3 on PATH. See docs/verification/resampling.md.
const std = @import("std");
const wat = @import("proof_wat_math.zig");
const Query = @import("proof_numeric.zig");
const Report = @import("proof_report.zig").Report;
const Cursor = wat.Cursor;
const Word = Query.Word;
const io = std.testing.io;
const source = wat.source;
const nth = wat.nth;
const func = wat.func;
const assignment = wat.assignment;
const shape = wat.shape;

fn phase(q: *Query, expr: Cursor, i: Word, o: Word) !Word {
    return q.lower(expr, &.{ .{ "$i", i }, .{ "$offset", o } });
}

test "resample full, strip and ring rows have the same half-pixel phase" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scan = try func(try source(a, "pipeline"), "$scanResize");
    const bands = try source(a, "bands");
    const position = try func(try source(a, "transform"), "$resamplePosition");
    const lanczos = try func(try source(a, "lanczos"), "$lanczosWeights");
    var linear: [1]Cursor = undefined;
    var kernel: [1]Cursor = undefined;
    try shape(try nth(position, "f64.max", "", 0),
        \\(f64.max (f64.const 0) (f64.sub (f64.div
        \\  (f64.mul (f64.convert_i32_u ?) (f64.convert_i32_u (local.get $size)))
        \\  (f64.convert_i32_u (i32.mul (local.get $scaled) (i32.const 2)))) (f64.const 0.5)))
    , &linear);
    try shape(try assignment(lanczos, "$center", 0),
        \\(f64.sub (f64.div (f64.mul (f64.convert_i32_u ?) (local.get $extent))
        \\  (f64.convert_i32_u (i32.shl (local.get $scaled) (i32.const 1))))
        \\  (f64.add (f64.const 0.5) (f64.min (f64.const 0) (local.get $pad))))
    , &kernel);
    try shape(try nth(try func(bands, "$rsY"), "i32.add", "", 0),
        \\(i32.add (call $pipeline.stageRows.i32.load.116 (local.get $ctx))
        \\  (i32.shl (call $pipeline.stageRows.i32.load.148 (local.get $ctx)) (i32.const 1)))
    , &.{});
    try shape(try nth(try func(bands, "$rsWindow"), "call", "$lanczosWeights", 0),
        \\(call $lanczosWeights (local.get $v) (call $pipeline.stageRows.i32.load.100 (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $pipeline.stageRows.i32.load.148 (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.116 (local.get $ctx)) (f64.const 0))
    , &.{});
    try shape(try nth(scan, "call", "$stripWindow", 0),
        \\(call $stripWindow (local.get $h) (local.get $sh) (local.get $offset) (local.get $n))
    , &.{});
    const strip = try func(try source(a, "layout"), "$sampleStrip");
    const args = "(local.get $src) (local.get $dst) (local.get $w) (local.get $h) (local.get $sw) (local.get $sh) " ++
        "(local.get $ow) (local.get $oh) (local.get $ox) (local.get $oy)";
    try shape(try nth(strip, "call", "$areaFrom", 0), "(call $areaFrom " ++ args ++ " (i32.const 0))", &.{});
    try shape(try nth(strip, "call", "$resizeFrom", 0), "(call $resizeFrom " ++ args ++ ")", &.{});
    var buffers: [3]Cursor = undefined;
    try shape(try nth(try func(bands, "$rsPull"), "call", "$sampleStrip", 0),
        \\(call $sampleStrip ? ? ? (call $pipeline.stageRows.i32.load.96 (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.100 (local.get $ctx)) (call $pipeline.stageRows.i32.load.104 (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $pipeline.stageRows.i32.load.120 (local.get $ctx))
        \\  (i32.const 1) (call $pipeline.stageRows.i32.load.112 (local.get $ctx)) (call $rsY (local.get $ctx)))
    , &buffers);

    var q = Query{ .a = a };
    const start = try q.input(0, 16_383);
    const row = try q.input(0, 16_383);
    // A virtual cover axis can be larger than the visible rectangle.
    const size = try q.input(1, 1 << 28);
    const offset = try q.input(0, 1 << 29);
    const one = try q.literal(1);
    const two = try q.literal(2);
    const y = try q.op(.add, start, row);
    const origin = try q.lower(try assignment(scan, "$offset", 0), &.{ .{ "$oy", offset }, .{ "$y", start } });
    const ring = try q.op(.add, offset, try q.op(.mul, y, two));
    const twice = try q.op(.mul, size, two);
    try q.assume(try q.op(.lt_u, y, size));
    try q.assume(try q.op(.le_u, offset, try q.op(.mul, try q.op(.sub, size, try q.op(.add, y, one)), two)));
    const expected = try q.op(.add, ring, one);
    var ok = try q.op(.lt_u, expected, twice);
    for ([_]Word{
        try phase(&q, linear[0], y, offset),
        try phase(&q, linear[0], row, origin),
        try phase(&q, linear[0], try q.literal(0), ring),
        try q.lower(kernel[0], &.{ .{ "$index", y }, .{ "$offset", offset } }),
    }) |actual| ok = try q.op(.bit_and, ok, try q.op(.eq, expected, actual));
    try q.prove(io, "half-pixel phase", ok);
}

test "resample area interval induction from the strip origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scan = try func(try source(a, "pipeline"), "$scanResize");
    const area = try func(try source(a, "transform"), "$areaFrom");
    var q = Query{ .a = a };
    const start = try q.input(0, 16_383);
    const offset = try q.input(0, 32_768);
    const n = try q.input(1, 16_384);
    const origin = try q.lower(try assignment(scan, "$offset", 0), &.{ .{ "$oy", offset }, .{ "$y", start } });
    const top = try assignment(area, "$t", 0);
    const strip = try q.lower(top, &.{ .{ "$oy", origin }, .{ "$h", n } });
    const full = try q.lower(top, &.{ .{ "$oy", offset }, .{ "$h", n } });
    const step = try q.op(.mul, try q.literal(2), n);
    const expected = try q.op(.add, full, try q.op(.mul, start, step));
    const base = try q.op(.eq, full, try q.op(.mul, offset, n));
    try q.prove(io, "area strip base", try q.op(.bit_and, base, try q.op(.eq, strip, expected)));
    // Induction step for every next row and column, including partial strips.
    const lo = try q.input(0, 1 << 29);
    const hi = try q.op(.add, lo, step);
    const b = try q.lower(try assignment(area, "$b", 0), &.{ .{ "$t", lo }, .{ "$h", n } });
    const r = try q.lower(try assignment(area, "$r", 0), &.{ .{ "$l", lo }, .{ "$w", n } });
    try shape(try assignment(area, "$t", 1), "(local.get $b)", &.{});
    try shape(try assignment(area, "$l", 1), "(local.get $r)", &.{});
    try shape(try assignment(area, "$l", 0), "(i32.mul (local.get $ox) (local.get $w))", &.{});
    try q.prove(io, "area step", try q.op(.bit_and, try q.op(.eq, r, hi), try q.op(.eq, b, hi)));
}

fn prefix(q: *Query, x: Word, lo: Word, hi: Word) !Word {
    return q.op(.sub, try q.op(.min_u, hi, try q.op(.max_u, lo, x)), lo);
}

test "resample overlaps telescope to the full footprint on each axis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try source(a, "transform");
    const overlap = try func(file, "$overlap");
    const area = try func(file, "$areaFrom");
    const min_u = try func(try source(a, "layout"), "$minU");
    try shape(try nth(min_u, "select", "", 0), "(select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b)))", &.{});
    try shape(try assignment(overlap, "$a", 0), "(i32.mul (local.get $i) (local.get $step))", &.{});
    try shape(try assignment(overlap, "$b", 0), "(i32.add (local.get $a) (local.get $step))", &.{});
    var difference: [1]Cursor = undefined;
    try shape(try nth(overlap, "f32.convert_i32_u", "", 0), "(f32.convert_i32_u ?)", &difference);
    try shape(try assignment(area, "$weight", 0), "(f32.convert_i32_s (call $minU (local.get $edge) (local.get $end)))", &.{});
    try shape(try assignment(area, "$dx", 0), "(i32.mul (local.get $sw) (i32.const 2))", &.{});
    try shape(try assignment(area, "$dy", 0), "(i32.mul (local.get $sh) (i32.const 2))", &.{});
    try shape(try assignment(area, "$first", 0), "(i32.div_u (local.get $l) (local.get $dx))", &.{});
    try shape(try assignment(area, "$left", 0),
        \\(i32.sub (i32.mul (i32.add (local.get $first) (i32.const 1)) (local.get $dx)) (local.get $l))
    , &.{});
    try shape(try assignment(area, "$edge", 0), "(local.get $left)", &.{});
    try shape(try assignment(area, "$edge", 1), "(local.get $dx)", &.{});
    try shape(try assignment(area, "$end", 0), "(i32.sub (local.get $r) (local.get $l))", &.{});
    try shape(try assignment(area, "$end", 1), "(i32.sub (local.get $end) (local.get $edge))", &.{});
    try shape(try nth(area, "br_if", "$samples", 0), "(br_if $samples (i32.gt_s (local.get $end) (i32.const 0)))", &.{});
    try shape(try assignment(area, "$j", 0), "(i32.div_u (local.get $t) (local.get $dy))", &.{});
    try shape(try assignment(area, "$j", 1), "(i32.add (local.get $j) (i32.const 1))", &.{});
    try shape(try nth(area, "br_if", "$scan", 0),
        \\(br_if $scan (i32.lt_u (i32.mul (local.get $j) (local.get $dy)) (local.get $b)))
    , &.{});

    var q = Query{ .a = a };
    const lo = try q.input(0, 1 << 29);
    const hi = try q.input(1, 1 << 29);
    const left = try q.input(0, 1 << 29);
    const right = try q.input(1, 1 << 29);
    try q.assume(try q.op(.lt_u, lo, hi));
    try q.assume(try q.op(.lt_u, left, right));
    // Each visited cell intersects [lo,hi). Once its right edge reaches
    // hi the remaining length is nonpositive in signed word arithmetic.
    try q.assume(try q.op(.lt_u, left, hi));
    try q.assume(try q.op(.lt_u, lo, right));
    const vertical = try q.lower(difference[0], &.{ .{ "$a", left }, .{ "$b", right }, .{ "$lo", lo }, .{ "$hi", hi } });
    const here = try q.op(.max_u, lo, left);
    const horizontal = try q.op(.min_u, try q.op(.sub, right, here), try q.op(.sub, hi, here));
    const delta = try q.op(.sub, try prefix(&q, right, lo, hi), try prefix(&q, left, lo, hi));
    const positive = try q.op(.gt_u, delta, try q.literal(0));
    const remaining = try q.op(.sub, try q.op(.sub, hi, here), try q.op(.sub, right, here));
    const more = try q.op(.gt_s, remaining, try q.literal(0));
    try q.prove(io, "last partial sample", try q.op(.eq, more, try q.op(.lt_u, right, hi)));
    const same = try q.op(.bit_and, try q.op(.eq, vertical, delta), try q.op(.eq, horizontal, delta));
    try q.prove(io, "overlap as a prefix difference", try q.op(.bit_and, positive, same));
    const length = try q.op(.sub, hi, lo);
    const mass = try q.op(.sub, try prefix(&q, hi, lo, hi), try prefix(&q, lo, lo, hi));
    try q.prove(io, "total overlap", try q.op(.eq, mass, length));
}

const checkPixelMath = wat.checkPixelMath;

fn checkAreaMath(area: Cursor) !void {
    try shape(try assignment(area, "$norm", 0),
        \\(f32x4.splat (f32.div (f32.const 0.25) (f32.convert_i32_u (i32.mul (local.get $w) (local.get $h)))))
    , &.{});
    try shape(try assignment(area, "$row", 0), "(v128.const i32x4 0 0 0 0)", &.{});
    try shape(try assignment(area, "$sum", 0), "(v128.const i32x4 0 0 0 0)", &.{});
    var cmyk: [1]Cursor = undefined;
    try shape(try assignment(area, "$row", 1),
        \\(f32x4.add (local.get $row) (if (result v128) (local.get $cmyk)
        \\  (then ?) (else (call $weighted (local.get $p) (local.get $weight)))))
    , &cmyk);
    try shape(try assignment(area, "$sum", 1),
        \\(f32x4.add (local.get $sum) (f32x4.mul (local.get $row)
        \\  (f32x4.splat (call $overlap (local.get $t) (local.get $b) (local.get $j) (local.get $dy)))))
    , &.{});
    try shape(try nth(area, "call", "$packF", 1),
        \\(call $packF (f32x4.replace_lane 3 (call $straight (local.get $sum))
        \\  (f32.mul (f32x4.extract_lane 3 (local.get $sum)) (f32x4.extract_lane 3 (local.get $norm)))))
    , &.{});
}

test "resample area and bilinear preserve positive-alpha constant bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try source(arena.allocator(), "transform");
    try checkPixelMath(file);
    try checkAreaMath(try func(file, "$areaFrom"));
    const linear = try func(file, "$resizeFrom");
    try shape(try assignment(linear, "$u", 0), "(call $resamplePosition (local.get $x) (local.get $w) (local.get $sw) (local.get $ox))", &.{});
    try shape(try assignment(linear, "$v", 0), "(call $resamplePosition (local.get $y) (local.get $h) (local.get $sh) (local.get $oy))", &.{});
    try shape(try assignment(linear, "$x0", 0), "(i32.trunc_f64_u (local.get $u))", &.{});
    try shape(try assignment(linear, "$y0", 0), "(i32.trunc_f64_u (local.get $v))", &.{});
    try shape(try assignment(linear, "$dx", 0),
        \\(select (i32.const 4) (i32.const 0) (i32.lt_u (i32.add (local.get $x0) (i32.const 1)) (local.get $w)))
    , &.{});
    try shape(try assignment(linear, "$fx", 0), "(f32.demote_f64 (f64.sub (local.get $u) (f64.convert_i32_u (local.get $x0))))", &.{});
    try shape(try assignment(linear, "$fy", 0), "(f32.demote_f64 (f64.sub (local.get $v) (f64.convert_i32_u (local.get $y0))))", &.{});
    try shape(try assignment(linear, "$ax", 0), "(f32.sub (f32.const 1) (local.get $fx))", &.{});
    try shape(try assignment(linear, "$ay", 0), "(f32.sub (f32.const 1) (local.get $fy))", &.{});
    try shape(try assignment(linear, "$sum", 0),
        \\(f32x4.add (call $weighted (local.get $p) (f32.mul (local.get $ax) (local.get $ay)))
        \\  (call $weighted (i32.add (local.get $p) (local.get $dx)) (f32.mul (local.get $fx) (local.get $ay))))
    , &.{});
    try shape(try assignment(linear, "$sum", 1),
        \\(f32x4.add (local.get $sum) (f32x4.add (call $weighted (local.get $p) (f32.mul (local.get $ax) (local.get $fy)))
        \\  (call $weighted (i32.add (local.get $p) (local.get $dx)) (f32.mul (local.get $fx) (local.get $fy)))))
    , &.{});
    try shape(try nth(linear, "call", "$packF", 0), "(call $packF (call $straight (local.get $sum)))", &.{});
    // The stored fractions are exact reals here. The rounding of the
    // complements, products and sums is bounded separately below.
    try Query.check(io, "bilinear partition of unity",
        \\(set-logic QF_NRA)
        \\(set-option :timeout 5000)
        \\(declare-const x Real)
        \\(declare-const y Real)
        \\(assert (and (<= 0 x 1) (<= 0 y 1)))
        \\(check-sat)
        \\(assert (not (= 1 (+ (* (- 1 x) (- 1 y)) (* x (- 1 y)) (* (- 1 x) y) (* x y)))))
        \\(check-sat)
        \\
    );
    try @import("proof_resample_error.zig").prove();
}

// Check the per-lane arithmetic assumed by the two-pass error bound.
// Both vertical paths multiply alpha first. Horizontal groups of four
// carry the previous partial sum through each tap in order.
fn checkLanczosPasses(file: Cursor) !void {
    const row = try func(file, "$lanczosRow");
    try shape(try assignment(row, "$weight", 0),
        \\(f32x4.mul (v128.load32_splat (local.get $entry))
        \\  (f32x4.convert_i32x4_s (i32x4.shr_u (local.get $pixels) (i32.const 24))))
    , &.{});
    try shape(try assignment(row, "$a", 1), "(f32x4.add (local.get $a) (local.get $weight))", &.{});
    inline for (.{ "$r", "$g", "$b" }) |lane| {
        var unpack: [1]Cursor = undefined;
        try shape(try assignment(row, lane, 1), "(f32x4.add (local.get " ++ lane ++ ") (f32x4.mul (local.get $weight) (f32x4.convert_i32x4_s ?)))", &unpack);
    }
    try shape(try assignment(row, "$sum", 1),
        \\(f32x4.add (local.get $sum) (call $weightedPixel
        \\  (f32x4.convert_i32x4_s (i32x4.extend_low_i16x8_u (i16x8.extend_low_i8x16_u (local.get $pixels))))
        \\  (f32.load (local.get $entry))))
    , &.{});
    const group = try func(file, "$lanczos4");
    inline for (0..4) |i| {
        try shape(try assignment(group, "$sum", i), std.fmt.comptimePrint(
            "(f32x4.add (local.get $sum) (f32x4.mul (v128.load offset={d} (local.get $p)) (v128.load32_splat offset={d} (local.get $entry))))",
            .{ 16 * i, 4 * i },
        ), &.{});
    }
    try shape(try nth(try func(file, "$lanczos1"), "f32x4.add", "", 0),
        \\(f32x4.add (local.get $sum) (f32x4.mul (v128.load (local.get $p)) (v128.load32_splat (local.get $entry))))
    , &.{});
}

test "resample Lanczos3 clipped kernel and positive-alpha constant bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try source(arena.allocator(), "lanczos");
    try checkPixelMath(try source(arena.allocator(), "transform"));
    try checkLanczosPasses(file);
    const weights = try func(file, "$lanczosWeights");
    try shape(try assignment(weights, "$extent", 0), "(f64.sub (f64.convert_i32_u (local.get $size)) (f64.abs (local.get $pad)))", &.{});
    try shape(try assignment(weights, "$scale", 0), "(f64.div (f64.convert_i32_u (local.get $scaled)) (local.get $extent))", &.{});
    try shape(try assignment(weights, "$radius", 0), "(f64.div (f64.const 3) (local.get $scale))", &.{});
    try shape(try assignment(weights, "$end", 0),
        \\(call $minU (local.get $size) (i32.trunc_sat_f64_u (f64.ceil (f64.add (local.get $center) (local.get $radius)))))
    , &.{});
    try shape(try assignment(weights, "$first", 0),
        \\(call $minU (local.get $end) (i32.trunc_sat_f64_u (f64.ceil (f64.sub (local.get $center) (local.get $radius)))))
    , &.{});
    try shape(try assignment(weights, "$count", 0), "(i32.sub (local.get $end) (local.get $first))", &.{});
    try shape(try assignment(weights, "$x", 0),
        \\(f64.mul (f64.sub (f64.convert_i32_u (i32.add (local.get $first) (local.get $i))) (local.get $center)) (local.get $scale))
    , &.{});
    try shape(try assignment(weights, "$weight", 0),
        \\(f32.demote_f64 (f64.mul (call $sinc (local.get $x)) (call $sinc (f64.div (local.get $x) (f64.const 3)))))
    , &.{});
    try shape(try assignment(weights, "$total", 0), "(f32.add (local.get $total) (local.get $weight))", &.{});
    try shape(try nth(weights, "f32.store", "", 0), "(f32.store (local.get $p) (local.get $weight))", &.{});
    try shape(try nth(weights, "f32.store", "", 1),
        \\(f32.store (local.get $p) (f32.div (f32.load (local.get $p)) (local.get $total)))
    , &.{});
    try shape(try assignment(try func(file, "$lanczosRow"), "$packedRow", 0),
        \\(if (result i32) (f32.lt (f32x4.extract_lane 3 (local.get $sum)) (f32.const 0.5))
        \\  (then (i32.const 0)) (else (call $packF (call $straight (local.get $sum)))))
    , &.{});
    try @import("proof_resample_lanczos.zig").prove(try nth(file, "func", "$sinc", 0));
}

// Ideal geometry for two consecutive rows on the same unpadded grid.
// Enlarging the domain to any ordered centers and any common radius in
// [3,6] also covers clipped windows at both ends of an image.
test "resample Lanczos windows advance monotonically and retain the bracketing taps" {
    try Query.check(io, "Lanczos support",
        \\(set-logic QF_LIRA)
        \\(set-option :timeout 5000)
        \\(declare-const n Int)
        \\(declare-const c Real)
        \\(declare-const d Real)
        \\(declare-const r Real)
        \\(assert (and (<= 12 n 16384) (<= 0.0 c d (- (to_real n) 1.0)) (<= 3.0 r 6.0)))
        \\(define-fun ceil ((x Real)) Int (- (to_int (- x))))
        \\(define-fun first ((x Real)) Int (ite (< x r) 0 (ceil (- x r))))
        \\(define-fun end ((x Real)) Int (ite (> (+ x r) (to_real n)) n (ceil (+ x r))))
        \\(check-sat)
        \\(assert (not (and (<= (first c) (first d)) (<= (end c) (end d))
        \\  (<= 1 (- (end c) (first c)) 12) (<= (first c) (to_int c)) (< (ceil c) (end c)))))
        \\(check-sat)
        \\
    );
    // With tap spacing s, the next bracketing distance is s - t.
    // Any third negative tap on the same side is at least two steps away.
    try Query.check(io, "Lanczos positive and negative lobes",
        \\(set-logic QF_LRA)
        \\(set-option :timeout 5000)
        \\(declare-const s Real)
        \\(declare-const t Real)
        \\(declare-const x Real)
        \\(assert (and (<= 0.5 s 1.0) (<= 0.0 t (/ s 2.0)) (< 1.0 x 2.0)))
        \\(check-sat)
        \\(assert (not (and (> (+ x (* 2.0 s)) 2.0)
        \\  (or (<= t 0.3125) (and (<= t 0.5) (<= (- s t) 0.6875))))))
        \\(check-sat)
        \\
    );
}

test "resample 2x2 integer and SIMD channel division agree and preserve constants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try source(arena.allocator(), "thumbnail");
    const cell = try func(file, "$averagePixels");
    const four = try func(file, "$halfFour");
    try shape(try assignment(try func(file, "$halfLevel"), "$right", 0),
        \\(call $minU (i32.add (local.get $x) (i32.const 1)) (i32.sub (local.get $w) (i32.const 1)))
    , &.{});
    inline for (.{ "a", "b", "c", "d" }) |id| {
        try shape(try assignment(cell, "$w" ++ id, 0), "(i32.shr_u (local.get $" ++ id ++ ") (i32.const 24))", &.{});
    }
    try shape(try assignment(cell, "$sum", 0),
        \\(i32.add (i32.add (local.get $wa) (local.get $wb)) (i32.add (local.get $wc) (local.get $wd)))
    , &.{});
    try shape(try assignment(cell, "$bias", 0), "(i32.shr_u (local.get $sum) (i32.const 1))", &.{});
    try shape(try nth(cell, "i32.div_u", "", 0),
        \\(i32.div_u (i32.add (local.get $bias) (i32.add
        \\  (i32.add (i32.mul (local.get $wa) (i32.and (local.get $a) (i32.const 255)))
        \\           (i32.mul (local.get $wb) (i32.and (local.get $b) (i32.const 255))))
        \\  (i32.add (i32.mul (local.get $wc) (i32.and (local.get $c) (i32.const 255)))
        \\           (i32.mul (local.get $wd) (i32.and (local.get $d) (i32.const 255)))))) (local.get $sum))
    , &.{});
    try shape(try nth(cell, "i32.store8", "", 1),
        \\(i32.store8 offset=3 (local.get $out) (i32.shr_u (i32.add (local.get $sum) (i32.const 2)) (i32.const 2)))
    , &.{});
    try shape(try assignment(four, "$sum", 0),
        \\(i32x4.dot_i16x8_s (i16x8.add (local.get $wa) (local.get $wb)) (i16x8.splat (i32.const 1)))
    , &.{});
    try shape(try assignment(four, "$bias", 0), "(i32x4.shr_u (local.get $sum) (i32.const 1))", &.{});
    try shape(try assignment(four, "$denom", 0), "(f32x4.convert_i32x4_s (local.get $sum))", &.{});
    try shape(try nth(four, "i32x4.shr_u", "", 1),
        \\(i32x4.shr_u (i32x4.add (local.get $sum) (i32x4.splat (i32.const 2))) (i32.const 2))
    , &.{});
    try shape(try nth(try func(file, "$halfChannel"), "i32x4.trunc_sat_f32x4_s", "", 0),
        \\(i32x4.trunc_sat_f32x4_s (f32x4.div
        \\  (f32x4.convert_i32x4_s (i32x4.add (local.get $bias)
        \\    (i32x4.add (i32x4.dot_i16x8_s (local.get $a) (local.get $wa))
        \\               (i32x4.dot_i16x8_s (local.get $b) (local.get $wb)))))
        \\  (local.get $denom)))
    , &.{});

    // For each positive alpha sum d and each possible integer quotient q,
    // the biased numerator lies in [q*d, (q+1)*d-1]. All these integers
    // are exact in f32. Rounded division and truncation are monotone, so
    // the endpoint checks cover every numerator, including nonconstant RGB.
    for (1..4 * 255 + 1) |d| {
        const denom: f32 = @floatFromInt(d);
        for (0..256) |q| {
            const lo = q * d;
            const hi = lo + d - 1;
            if (hi >= 1 << 24) return error.InexactHalfNumerator;
            for ([_]usize{ lo, hi }) |n| {
                const biased: f32 = @floatFromInt(n);
                if (@as(usize, @intFromFloat(biased / denom)) != q) return error.HalfDivision;
            }
            // A constant cell has d=4*A and biased numerator q*d+floor(d/2).
            if ((lo + d / 2) / d != q) return error.HalfColor;
        }
        if (d % 4 == 0 and (d + 2) / 4 != d / 4) return error.HalfAlpha;
    }
}

test "resample the 122 by 1 half-coverage tie rounds to 127 in binary32" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try source(arena.allocator(), "transform");
    try checkPixelMath(file);
    try checkAreaMath(try func(file, "$areaFrom"));
    // 61 opaque and 61 transparent pixels, each overlap = 2 on both axes.
    // The integer accumulation through 4*61*255 is exact in binary32.
    const script =
        \\(set-logic QF_FPBV)
        \\(set-option :timeout 5000)
        \\(define-fun f ((v (_ BitVec 32))) Float32 ((_ to_fp_unsigned 8 24) RNE v))
        \\(define-fun norm () Float32 (fp.div RNE (fp.div RNE (f #x00000001) (f #x00000004)) (f #x0000007a)))
        \\(define-fun alpha () Float32 (fp.mul RNE (f (_ bv62220 32)) norm))
        \\(define-fun biased () Float32 (fp.add RNE alpha (fp.div RNE (f #x00000001) (f #x00000002))))
        \\(assert (not (= ((_ fp.to_sbv 32) RTZ biased) (_ bv127 32))))
        \\(check-sat)
        \\
    ;
    var answer: [1]Report.Answer = undefined;
    try Report.checkScript(io, script, &answer);
    try std.testing.expectEqual(Report.Answer.proved, answer[0]);
}

test "resample strip and ring windows include every contributing area and bilinear row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const layout = try source(arena.allocator(), "layout");
    const ring = try func(layout, "$rowWindow");
    try shape(try nth(try func(try source(arena.allocator(), "bands"), "$rsWindow"), "call", "$rowWindow", 0),
        \\(call $rowWindow (call $pipeline.stageRows.i32.load.100 (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.108 (local.get $ctx)) (call $rsY (local.get $ctx))
        \\  (call $pipeline.stageRows.i32.load.128 (local.get $ctx)))
    , &.{});
    try shape(try assignment(ring, "$d", 0), "(f64.convert_i32_u (i32.shl (local.get $sh) (i32.const 1)))", &.{});
    try shape(try nth(ring, "return", "", 0),
        \\(return (i32.trunc_f64_u (f64.div (f64.mul (f64.convert_i32_u (local.get $offset))
        \\  (f64.convert_i32_u (local.get $h))) (local.get $d)))
        \\  (i32.trunc_f64_u (f64.ceil (f64.div (f64.mul (f64.convert_i32_u (i32.add (local.get $offset) (i32.const 2)))
        \\  (f64.convert_i32_u (local.get $h))) (local.get $d)))))
    , &.{});
    try shape(try assignment(ring, "$first", 0),
        \\(i32.trunc_sat_f64_u (f64.sub (f64.div (f64.mul (f64.convert_i32_u (i32.add (local.get $offset) (i32.const 1)))
        \\  (f64.convert_i32_u (local.get $h))) (local.get $d)) (f64.const 0.5)))
    , &.{});
    try shape(try nth(ring, "call", "$minU", 0), "(call $minU (local.get $h) (i32.add (local.get $first) (i32.const 2)))", &.{});
    const window = try func(layout, "$stripWindow");
    try shape(try assignment(window, "$d", 0), "(f64.convert_i32_u (i32.shl (local.get $sh) (i32.const 1)))", &.{});
    try shape(try assignment(window, "$a", 0),
        \\(f64.div (f64.mul (f64.convert_i32_u (local.get $offset)) (f64.convert_i32_u (local.get $h))) (local.get $d))
    , &.{});
    try shape(try assignment(window, "$b", 0),
        \\(f64.div (f64.mul (f64.convert_i32_u (i32.add (local.get $offset) (i32.shl (local.get $rows) (i32.const 1))))
        \\  (f64.convert_i32_u (local.get $h))) (local.get $d))
    , &.{});
    try shape(try nth(window, "i32.trunc_sat_f64_u", "", 0), "(i32.trunc_sat_f64_u (f64.sub (local.get $a) (f64.const 1)))", &.{});
    try shape(try nth(window, "call", "$minU", 0),
        \\(call $minU (local.get $h) (i32.add (i32.trunc_f64_u (f64.ceil (local.get $b))) (i32.const 1)))
    , &.{});
    const linear = try func(try source(arena.allocator(), "transform"), "$resizeFrom");
    try shape(try assignment(linear, "$dy", 0),
        \\(select (i32.mul (local.get $w) (i32.const 4)) (i32.const 0)
        \\  (i32.lt_u (i32.add (local.get $y0) (i32.const 1)) (local.get $h)))
    , &.{});
    // [lo,hi) is any one output footprint inside strip [a,b).
    // j is any source row. The two taps straddle the clamped center.
    try Query.check(io, "strip and ring support",
        \\(set-logic QF_LIRA)
        \\(set-option :timeout 5000)
        \\(declare-const h Int)
        \\(declare-const j Int)
        \\(declare-const a Real)
        \\(declare-const b Real)
        \\(declare-const lo Real)
        \\(declare-const hi Real)
        \\(assert (and (<= 0.0 a lo) (< lo hi) (<= hi b (to_real h)) (<= 0 j) (< j h)))
        \\(define-fun first () Int (ite (< a 1.0) 0 (to_int (- a 1.0))))
        \\(define-fun stop () Int (- 1 (to_int (- b))))
        \\(define-fun inside ((k Int)) Bool (and (<= first k) (< k stop) (< k h)))
        \\(define-fun center () Real (/ (- (+ lo hi) 1.0) 2.0))
        \\(define-fun k () Int (ite (< center 0.0) 0 (to_int center)))
        \\(define-fun next () Int (ite (< (+ k 1) h) (+ k 1) k))
        \\(define-fun ringStop () Int (ite (< (+ k 2) h) (+ k 2) h))
        \\(define-fun areaRow () Bool (and (< (to_real j) hi) (< lo (+ (to_real j) 1.0))))
        \\(define-fun ringArea () Bool (and (<= (to_int lo) j) (< j (- (to_int (- hi))))))
        \\(check-sat)
        \\(assert (or (not (inside k)) (not (inside next))
        \\  (not (<= 0 k next)) (>= next ringStop)
        \\  (distinct areaRow ringArea) (and areaRow (not (inside j)))))
        \\(check-sat)
        \\
    );
}
