//! Compile-time placement for private, fixed-size scratch memories.
//! A slot's identity survives release until the defining scope ends.
const std = @import("std");
const Plan = @This();

const Allocation = struct {
    memory: []const u8,
    start: u64,
    end: u64,
    owner: u32,
    live: bool = true,
};
pub const Mark = struct { len: usize, live: usize };
pub const Placement = struct { id: usize, offset: u32 };

items: std.ArrayList(Allocation) = .empty,
live: usize = 0,

pub fn mark(self: Plan) Mark {
    return .{ .len = self.items.items.len, .live = self.live };
}

pub fn restore(self: *Plan, checkpoint: Mark) void {
    self.items.shrinkRetainingCapacity(checkpoint.len);
    self.live = checkpoint.live;
}

pub fn place(self: *Plan, a: std.mem.Allocator, memory: []const u8, capacity: u64, owner: u32, width: u32, count: u32) !Placement {
    const bytes = @as(u64, width) * count;
    if (bytes == 0) return error.EmptyAllocation;
    var start: u64 = 0;
    // Every conflict advances to the end of a live range. Restart because
    // a later allocation may have reused a hole before an earlier one.
    search: while (start + bytes <= capacity) {
        for (self.items.items) |other| {
            if (!other.live or !std.mem.eql(u8, memory, other.memory)) continue;
            if (start >= other.end or start + bytes <= other.start) continue;
            start = std.mem.alignForward(u64, other.end, width);
            continue :search;
        }
        const id = self.items.items.len;
        try self.items.append(a, .{ .memory = memory, .start = start, .end = start + bytes, .owner = owner });
        self.live += 1;
        return .{ .id = id, .offset = @intCast(start) };
    }
    return error.ArenaExhausted;
}

pub fn check(self: Plan, id: ?usize) !void {
    if (id) |i| if (!self.items.items[i].live) return error.UseAfterFree;
}

pub fn release(self: *Plan, scope: Mark, id: usize, slot: u32) !void {
    const item = &self.items.items[id];
    if (item.owner != slot) return error.NotAllocationOwner;
    if (!item.live) return error.DoubleFree;
    if (id < scope.len) return error.CrossScopeFree;
    item.live = false;
    self.live -= 1;
}
