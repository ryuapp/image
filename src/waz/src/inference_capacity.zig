//! Infer the minimum physical capacity guaranteed by every writer of a global.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const A = std.mem.Allocator;

// A memory32 cannot shrink. If every write has room for k bytes
// after its value, that fact survives subsequent calls and memory.grow.
// Keep one minimum per (global, memory) until all writers have been seen.
// Encode capacity as bytes + 1. Zero means no evidence; one proves
// a valid one-past endpoint, useful after checked subtraction.
pub fn roomAfter(pages: u32, limit: u32) u64 {
    return ((@as(u64, pages) << 16) + 1) -| limit;
}
pub const Capacities = struct {
    const Room = struct {
        always: u64,
        nonzero: u64,
    };
    const unset = std.math.maxInt(u64);
    data: []Room,
    stride: usize,
    pub fn init(a: A, initial: []const Value, memories: anytype) !Capacities {
        // Avoid quadratic storage on modules with many memories.
        const stride = @min(memories.len, 64);
        const data = try a.alloc(Room, initial.len * stride);
        const self = Capacities{ .data = data, .stride = stride };
        for (initial, 0..) |v, j| {
            for (self.row(j), memories[0..stride]) |*d, mem| {
                const bytes = if (v.lo != v.hi) 0 else roomAfter(mem.lo, v.hi);
                d.* = .{ .always = bytes, .nonzero = if (v.hi == 0) unset else bytes };
            }
        }
        return self;
    }
    fn row(self: Capacities, j: usize) []Room {
        return self.data[j * self.stride ..][0..self.stride];
    }
    pub fn observe(self: Capacities, j: usize, p: *proof.State, v: Value, reserved_end: ?usize) void {
        for (self.row(j), 0..) |*d, mem| {
            if (d.nonzero == 0) continue;
            var room = roomAfter(p.pages[mem], v.hi);
            // The allocation effect proves its single publication follows
            // a reservation through this exact endpoint. The cursor may
            // be one past the last byte. It carries no payload or borrow.
            if (reserved_end == mem) room = @max(room, 1);
            if (v.span) |span| if (span.memory == mem) {
                room = @max(room, span.bytes + 1);
            };
            d.always = @min(d.always, room);
            if (v.hi == 0) continue;
            if (v.nonzero_span) |span| if (span.memory == mem) {
                room = @max(room, span.bytes + 1);
            };
            d.nonzero = @min(d.nonzero, room);
        }
    }
    pub fn publish(self: Capacities, writes: []Value, memories: anytype) void {
        for (writes, 0..) |*v, j| {
            var best: u64 = 0;
            var conditional: u64 = 0;
            for (self.row(j), 0..) |entry, mem| {
                const bytes = entry.always;
                const trivial = roomAfter(memories[mem].lo, v.hi);
                if (bytes > trivial and bytes - trivial > best) {
                    best = bytes - trivial;
                    v.span = .{ .memory = @intCast(mem), .bytes = bytes - 1 };
                }
                if (entry.nonzero == unset) continue;
                var base = @max(trivial, bytes);
                if (v.nonzero_span) |s| if (s.memory == mem) {
                    base = @max(base, s.bytes + 1);
                };
                if (entry.nonzero > base and entry.nonzero - base > conditional) {
                    conditional = entry.nonzero - base;
                    v.nonzero_span = .{ .memory = @intCast(mem), .bytes = entry.nonzero - 1 };
                }
            }
        }
    }
};
test "conditional global capacity excludes zero only and includes all other writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const memories = [_]struct { lo: u32 }{.{ .lo = 0 }};
    const initial = [_]Value{.{ .hi = 0 }};
    const caps = try Capacities.init(a, &initial, &memories);
    var report = proof.Report{ .a = a };
    var p = try proof.State.init(&report, "writer", 0, 0);
    var pages = [_]u32{0};
    p.pages = &pages;
    caps.observe(0, &p, initial[0], null);
    pages[0] = 1;
    caps.observe(0, &p, .{ .hi = 65520 }, null);
    pages[0] = 2;
    caps.observe(0, &p, .{ .lo = 70000, .hi = 131064 }, null);
    var writes = [_]Value{.{ .hi = 131064 }};
    caps.publish(&writes, &memories);
    try std.testing.expectEqual(0, writes[0].span.?.bytes);
    try std.testing.expectEqual(8, writes[0].nonzero_span.?.bytes);
    caps.observe(0, &p, .{}, null);
    writes[0] = .{};
    caps.publish(&writes, &memories);
    try std.testing.expect(writes[0].nonzero_span == null);
}
