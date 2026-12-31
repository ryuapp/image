const std = @import("std");
const S = []const u8;
const B = std.ArrayList(u8);
const A = std.mem.Allocator;
const Bytes = @This();
a: A,
b: B = .empty,
pub fn byte(w: *Bytes, x: u8) !void {
    try w.b.append(w.a, x);
}
pub fn raw(w: *Bytes, x: S) !void {
    try w.b.appendSlice(w.a, x);
}
pub fn uint(w: *Bytes, x: usize) !void {
    var v = std.math.cast(u32, x) orelse return error.TooLarge;
    while (v >= 128) : (v >>= 7) try w.byte(@as(u8, @truncate(v)) | 128);
    try w.byte(@intCast(v));
}
pub fn sint(w: *Bytes, x: i64) !void {
    var v = x;
    while (true) {
        const t: u8 = @intCast(v & 127);
        v >>= 7;
        if ((v == 0 and t < 64) or (v == -1 and t >= 64)) return w.byte(t);
        try w.byte(t | 128);
    }
}
pub fn vec(w: *Bytes, x: S) !void {
    try w.uint(x.len);
    try w.raw(x);
}
pub fn section(w: *Bytes, id: u8, s: *Bytes) !void {
    try w.byte(id);
    try w.vec(s.b.items);
    s.b.clearRetainingCapacity();
}
