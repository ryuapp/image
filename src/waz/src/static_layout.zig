//! Storage described by Waz comptime values. No WAT parser extensions.
const std = @import("std");
const S = []const u8;

pub const Slot = struct {
    base: u32,
    bytes: u32,
    alignment: u32,
    record_bytes: u32,
    view: bool,
    relative: bool = false,
    flexible: bool = false,
    window: bool = false,

    pub fn init(offset: u32, scalar: S, count: u32, lanes: u32, view: bool) !Slot {
        const size = try elementSize(scalar);
        if (count == 0) return error.BadStaticSlot;
        const stride = std.math.mul(u32, size, @max(lanes, 1)) catch return error.BadStaticSlot;
        const bytes = std.math.mul(u32, stride, count) catch return error.BadStaticSlot;
        return .{ .base = offset, .bytes = bytes, .alignment = size, .record_bytes = if (lanes == 0) 0 else stride, .view = view };
    }
};

fn elementSize(t: S) !u32 {
    inline for (.{ "i8", "i16", "i32", "i64", "f32", "f64", "v128" }, .{ 1, 2, 4, 8, 4, 8, 16 }) |name, bytes| {
        if (std.mem.eql(u8, t, name)) return bytes;
    }
    return error.UnknownType;
}

test "static array shape is checked before placement" {
    const a = try Slot.init(4, "i32", 2, 3, true);
    try std.testing.expectEqual(24, a.bytes);
    try std.testing.expectEqual(12, a.record_bytes);
    try std.testing.expectError(error.BadStaticSlot, Slot.init(0, "i32", 0, 1, false));
    try std.testing.expectError(error.BadStaticSlot, Slot.init(0, "v128", 1 << 28, 0, false));
    try std.testing.expectError(error.BadStaticSlot, Slot.init(0, "i64", 1, 1 << 29, true));
}
