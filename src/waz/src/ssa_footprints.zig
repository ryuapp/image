//! Absolute may-write sets for a single read demand. These bounds come
//! from an earlier analysis without the definitions recovered here.
const std = @import("std");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;
const Focus = @This();

const Store = struct { function: u32, site: *const Report.Site };
stores: std.ArrayList(Store) = .empty,
pending: []u32,
dirty: []bool,
memory: u32 = 0,
first: u32 = 0,
end: u64 = 0,
fuel: usize = 16_000_000,

pub fn init(a: A, n: usize) !Focus {
    return .{ .pending = try a.alloc(u32, n), .dirty = try a.alloc(bool, n) };
}

pub fn track(q: *Focus, a: A, f: usize, site: *const Report.Site) !void {
    try q.stores.append(a, .{ .function = @intCast(f), .site = site });
}

pub fn misses(q: *const Focus, site: *const Report.Site) bool {
    if (site.memory != q.memory) return true;
    if (site.status == .unproven) return false;
    return !@import("proof_storage.zig").touches(site, q.first, q.end);
}

fn mark(q: *Focus, n: *usize, f: u32) void {
    if (q.dirty[f]) return;
    q.dirty[f] = true;
    q.pending[n.*] = f;
    n.* += 1;
}

// Close over every direct caller, including recursive components. On
// budget exhaustion no part of this fixed point is usable.
pub fn prepare(q: *Focus, read: *const Report.Site, incoming: anytype) bool {
    if (read.status == .unproven or read.width_max == 0) return false;
    const first = @as(u64, read.address_min) + read.offset;
    const end = @as(u64, read.address_max) + read.offset + read.width_max;
    if (first >= end or end > 1 << 32) return false;
    q.memory = read.memory;
    q.first = @intCast(first);
    q.end = end;
    if (q.fuel < q.stores.items.len + q.dirty.len) return false;
    q.fuel -= q.stores.items.len + q.dirty.len;
    @memset(q.dirty, false);
    var n: usize = 0;
    for (q.stores.items) |w| {
        if (!q.dirty[w.function] and !q.misses(w.site)) q.mark(&n, w.function);
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const users = incoming[q.pending[i]].items;
        if (q.fuel < users.len) return false;
        q.fuel -= users.len;
        for (users) |user| q.mark(&n, user.function);
    }
    return true;
}
