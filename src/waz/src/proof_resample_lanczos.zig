//! Constant RGBA8 under the two separable Lanczos passes, before encoding.
//! Assumes the unpadded half-pixel map, 12 <= N <= 16384, N/2 <= S <= N,
//! a crop inside the scaled grid and the clipped 1..12 tap window. The caller
//! supplies the normalization, ordered f32 passes, straight division and pack
//! semantics. This checks the actual folded sinc expression and coefficients.
const std = @import("std");
const wat = @import("wat_tokens.zig");
const inf = std.math.inf(f64);
const Coefficients = [6]f64;

// Match the tree including subtree lengths so a change in grouping or the
// zero case cannot silently reuse the bounds for this Horner recurrence.
fn coefficients(sinc: wat.Cursor) !Coefficients {
    const shape =
        \\$sinc (param $x f64) (result f64)
        \\(local $n f64) (local $r f64) (local $z f64) (local $p f64)
        \\(if (f64.eq (local.get $x) (f64.const 0)) (then (return (f64.const 1))))
        \\(local.set $n (f64.nearest (local.get $x)))
        \\(local.set $r (f64.sub (local.get $x) (local.get $n)))
        \\(local.set $z (f64.mul (f64.const ?) (f64.mul (local.get $r) (local.get $r))))
        \\(local.set $p (f64.sub (f64.const ?) (f64.mul (local.get $z) (f64.const ?))))
        \\(local.set $p (f64.sub (f64.const ?) (f64.mul (local.get $z) (local.get $p))))
        \\(local.set $p (f64.sub (f64.const ?) (f64.mul (local.get $z) (local.get $p))))
        \\(local.set $p (f64.sub (f64.const ?) (f64.mul (local.get $z) (local.get $p))))
        \\(local.set $p (f64.sub (f64.const 1) (f64.mul (local.get $z) (local.get $p))))
        \\(f64.mul (f64.div (local.get $r) (local.get $x)) (select (f64.neg (local.get $p))
        \\  (local.get $p) (i32.and (i32.trunc_f64_s (local.get $n)) (i32.const 1))))
    ;
    var buf: [8192]u8 = undefined;
    var mem = std.heap.FixedBufferAllocator.init(&buf);
    var spec = try wat.parse(mem.allocator(), shape);
    var src = try sinc.children();
    if (!sinc.is("func") or src.end - src.i != spec.end) return error.UnsupportedSinc;
    var k: Coefficients = undefined;
    var i: usize = 0;
    while (spec.more()) : (spec.i += 1) {
        if (src.list() != spec.list()) return error.UnsupportedSinc;
        if (src.list() and (try src.children()).end - src.i != (try spec.children()).end - spec.i)
            return error.UnsupportedSinc;
        if (spec.is("?")) {
            k[i] = try std.fmt.parseFloat(f64, src.text());
            if (!(@abs(k[i]) <= 16)) return error.UnsupportedSinc;
            i += 1;
        } else if (!src.is(spec.text())) return error.UnsupportedSinc;
        src.i += 1;
    }
    return k;
}

const Interval = struct {
    lo: f64,
    hi: f64,

    fn outward(lo: f64, hi: f64) Interval {
        return .{ .lo = std.math.nextAfter(f64, lo, -inf), .hi = std.math.nextAfter(f64, hi, inf) };
    }
    fn add(a: Interval, b: Interval) Interval {
        return outward(a.lo + b.lo, a.hi + b.hi);
    }
    fn neg(a: Interval) Interval {
        return .{ .lo = -a.hi, .hi = -a.lo };
    }
    fn sub(a: Interval, b: Interval) Interval {
        return outward(a.lo - b.hi, a.hi - b.lo);
    }
    fn mul(a: Interval, b: Interval) Interval {
        const ll = a.lo * b.lo;
        const lh = a.lo * b.hi;
        const hl = a.hi * b.lo;
        const hh = a.hi * b.hi;
        return outward(@min(ll, lh, hl, hh), @max(ll, lh, hl, hh));
    }
    fn div(a: Interval, b: Interval) Interval {
        std.debug.assert(b.lo > 0);
        return a.mul(outward(1 / b.hi, 1 / b.lo));
    }
    fn expand(a: Interval, radius: f64) Interval {
        return outward(a.lo - radius, a.hi + radius);
    }
};

fn point(x: f64) Interval {
    return .{ .lo = x, .hi = x };
}

// Include both choices at half-integers. With n=0 the ratio is identically
// one for nonzero x, and the polynomial contains the special value at zero.
fn folded(k: Coefficients, x: Interval) Interval {
    var result: Interval = .{ .lo = inf, .hi = -inf };
    for (0..4) |n| {
        const f: f64 = @floatFromInt(n);
        const part: Interval = .{ .lo = @max(x.lo, f - 0.5), .hi = @min(x.hi, f + 0.5) };
        if (part.lo > part.hi) continue;
        const r = part.sub(point(f));
        const z = point(k[0]).mul(r.mul(r));
        var p = point(k[2]);
        for ([_]f64{ k[1], k[3], k[4], k[5], 1 }) |c| p = point(c).sub(z.mul(p));
        if (n % 2 == 1) p = p.neg();
        if (n != 0) p = r.div(part).mul(p);
        result.lo = @min(result.lo, p.lo);
        result.hi = @max(result.hi, p.hi);
    }
    return result;
}

pub fn prove(sinc: wat.Cursor) !void {
    const k = try coefficients(sinc);
    var near: f64 = inf;
    var first: f64 = inf;
    var second: f64 = inf;
    var negative: f64 = 0;
    var spill: f64 = 0;
    // Cover complete intervals in t=|(j-center)S/N|. The center numerator
    // is exact. Each f64 coordinate operation costs <= 2^-38 at this size,
    // including propagation of the scale error. Allow 2^-30 also at radius 3.
    for (0..3 * 128) |i| {
        const a: f64 = @floatFromInt(i);
        const x = (Interval{ .lo = a / 128, .hi = (a + 1) / 128 }).expand(0x1p-30);
        const w = folded(k, x).mul(folded(k, x.div(point(3))));
        if (!(w.lo >= -2 and w.hi <= 2)) return error.UnboundedLanczosTap;
        const lo: f64 = @as(f32, @floatCast(w.lo));
        if (i < 40) near = @min(near, lo);
        if (i < 64) first = @min(first, lo);
        if (i < 88) second = @min(second, lo);
        if (i >= 128 and i < 256) negative = @max(negative, -lo) else spill = @max(spill, -lo);
    }

    // Either the nearest tap is within 5/16 or both bracketing taps
    // survive clipping at distances <= 1/2 and <= 11/16. At spacing >= 1/2,
    // at most two per side are strictly inside (1,2). Include errors at
    // integer zeros and at the support boundary in the extra spill term.
    const mass = point(4 * negative).add(point(12).mul(point(spill)));
    const positive = @min(near, point(first).add(point(second)).lo);
    const total = point(positive).sub(mass);
    if (!(total.lo > 0.125)) {
        std.debug.print("Lanczos near={d}, first={d}, second={d}, negative={d}, spill={d}, total={d}\n", .{ near, first, second, negative, spill, total.lo });
        return error.LanczosDenominator;
    }
    const one = point(1);
    const condition = one.add(point(2).mul(mass).div(total));
    if (!(condition.hi < 16)) return error.LanczosCondition;

    // gamma_14 bounds each summation path (up to 12 adds and two
    // products). The extra 2^-80 covers absolute f32 subnormal errors
    // below 2^-149 per op, with taps <= 2 and byte products <= 65025.
    const u = 0x1p-24;
    const gamma = point(14 * u).div(point(1 - 14 * u));
    const denom = one.expand(condition.mul(gamma).hi).expand(0x1p-80);
    const norm = condition.div(denom);
    const sum = one.div(denom).expand(norm.hi * u).expand(0x1p-80);
    const l1 = norm.mul(point(1 + u)).expand(0x1p-80);
    const axis = sum.expand(l1.mul(gamma).hi).expand(0x1p-80);
    // A constant gives identical vertical columns. Bound both alpha and
    // RGB gains independently, including unpremultiplication and +0.5.
    // A zero input lane stays zero, and A=0 always emits transparent black.
    const gain = axis.mul(axis);
    if (!(gain.lo > 0.5 and gain.hi < 2)) return error.LanczosAlpha;
    const rgb = gain.div(gain).mul(one.expand(u));
    const drift = point(@max(gain.hi, rgb.hi)).sub(point(@min(gain.lo, rgb.lo)));
    if (!(drift.mul(point(255)).expand(0x1p-15).hi < 0.5)) return error.LanczosRounding;
}
