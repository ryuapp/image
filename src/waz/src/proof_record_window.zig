//! Relative offsets for a backwards walk whose record stride is known
//! only at the leaf. Each possible offset is in [low, high] plus an
//! integer multiple of period. A zero period means just the interval.
const std = @import("std");
const Value = @import("proof.zig").Value;
const Window = @This();

// The caller limits the address walk to 96 i32 operands.
low: i64 = 0,
high: i64 = 0,
period: u32 = 0,

pub fn shift(w: Window, n: i64) Window {
    return w.add(n, n);
}

pub fn add(w: Window, lo: i64, hi: i64) Window {
    return .{ .low = w.low + lo, .high = w.high + hi, .period = w.period };
}

// A wrapping product need not be divisible by its scale. In that case
// the ordinary interval and the independent low-bit proof still apply.
pub fn product(w: Window, x: Value, y: Value) ?Window {
    if (@as(u64, x.hi) * y.hi > std.math.maxInt(u32)) return null;
    const scale = if (x.lo == x.hi) x.lo else if (y.lo == y.hi) y.lo else return null;
    if (scale == 0) return w;
    var out = w;
    out.period = if (w.period == 0) scale else std.math.gcd(w.period, scale);
    return out;
}

pub fn fits(w: Window, stride: u32, bias: u64, width: u64) bool {
    if (stride == 0) return false;
    const cell = if (w.period == 0) stride else std.math.gcd(w.period, stride);
    const first: u64 = @intCast(@mod(w.low + @as(i64, @intCast(bias)), cell));
    return first + @as(u64, @intCast(w.high - w.low)) + width <= cell;
}

test "a row period requires an exact product and an in-row field" {
    const origin: Window = .{};
    const stride = Value{ .lo = 30, .hi = 30 };
    const rows = origin.product(stride, .{ .hi = 1000 }).?;
    try std.testing.expect(rows.shift(-16).fits(30, 28, 16));
    try std.testing.expect(rows.add(2, 14).fits(30, 0, 16));
    try std.testing.expect(!rows.add(2, 15).fits(30, 0, 16));
    try std.testing.expect(!rows.shift(-1).fits(30, 0, 2));
    try std.testing.expect(!rows.fits(28, 0, 16));
    try std.testing.expect(origin.product(.{}, stride) == null);
}
