//! Physical windows held in two private mutable words. For each store,
//! intersect the pairs witnessed on that edge. A cleared component makes
//! the descriptor inactive. No tentative relation is used in its own pass.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const affine = @import("proof_affine.zig");
const Layout = affine.Layout;
const Value = proof.Value;
const A = std.mem.Allocator;
const Self = @This();

pub const Window = struct {
    base: u32,
    length: u32,
    memory: u32,
    layout: Layout,

    fn within(p: *State, v: Value, mem: u32) bool {
        if (v.hi <= @as(u64, p.pages[mem]) << 16) return true;
        if (v.span) |span| if (span.memory == mem) return true;
        if (v.nonzero_span) |span| if (span.memory == mem) return true;
        return false;
    }

    // If a component may be zero, the other word must independently
    // fit in this memory. An inactive pointer alone says nothing about
    // the length. Do not carry ownership or cell contents across calls.
    fn publish(w: Window, p: *State, a: Value, b: Value) !void {
        if (a.expr == null or b.expr == null) return;
        if (b.lo == 0 and !within(p, a, w.memory)) return;
        // Clearing either field deactivates the descriptor. The array
        // itself can still be used at count zero, but not its padding.
        const padding = if (b.lo != 0) w.layout.padding else 0;
        const cap = @as(u64, p.pages[w.memory]) << 16;
        if (a.lo == 0 and @as(u64, b.hi) * w.layout.stride + padding > cap) {
            if (w.layout.stride != 1 or padding != 0 or !within(p, b, w.memory)) return;
        }
        var size = b;
        if (w.layout.stride != 1) {
            const stride = w.layout.stride;
            size = if (std.math.isPowerOfTwo(stride))
                try p.binary(116, b, try p.literal(@ctz(stride)))
            else
                try p.binary(108, b, try p.literal(stride));
        }
        try p.range(w.memory, a, size);
        if (padding != 0) try p.range(w.memory, a, try p.binary(106, size, try p.literal(padding)));
    }

    pub fn apply(windows: []const Window, p: *State, id: ?u32) !void {
        for (windows) |w| {
            if (id) |j| if (j != w.base and j != w.length) continue;
            const a = p.atExit(p.globals.get(w.base) orelse continue);
            const b = p.atExit(p.globals.get(w.length) orelse continue);
            if (p.ranges.items.len >= 128) break;
            try w.publish(p, a, b);
        }
    }
};

pub fn eql(a: []const Window, b: []const Window) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

// The orientation is significant for scaled windows. A write made
// while the opposite field was zero imposes no constraint in either
// direction. Keep separate candidates for each backing memory.
const Witness = struct {
    peer: u32,
    base_here: bool = true,
    memory: ?u32 = null,
    layout: Layout = .{},
};

const Row = struct {
    peers: ?[]Witness = null,

    fn admitted(self: Row, peer: u32, w: Witness) ?Layout {
        for (self.peers orelse return w.layout) |item| {
            if (item.peer != peer) continue;
            if (item.memory == null) return w.layout;
            if (item.memory == w.memory and item.base_here != w.base_here)
                return item.layout.intersect(w.layout);
        }
        return null;
    }
};

const Write = struct { function: usize, pc: usize };
a: A,
rows: []Row,
seen: std.AutoHashMapUnmanaged(Write, void) = .empty,

pub fn init(a: A, n: usize) !Self {
    const rows = try a.alloc(Row, n);
    @memset(rows, .{});
    return .{ .a = a, .rows = rows };
}

fn evidence(p: *State, r: proof.Range, ptr: Value, count: Value) ?Layout {
    const e = ptr.expr orelse return null;
    const f = count.expr orelse return null;
    if (State.same(r.partner(e), f)) return .{};
    if (!State.same(e, r.base) and e.op != 106 and ptr.displacement == null) return null;
    if (f.op == 65) return null;
    const rest = affine.physicalSuffix(p, r, e) orelse return null;
    return rest.layout(count);
}

fn observe(self: *Self, p: *State, out: *std.ArrayList(Witness), k: u32, value: Value, other: Value) !void {
    if (other.hi == 0) return out.append(self.a, .{ .peer = k });
    const start = out.items.len;
    for (p.ranges.items) |r| {
        for ([_]bool{ true, false }) |here| {
            const l = if (here) evidence(p, r, value, other) else evidence(p, r, other, value);
            const layout = l orelse continue;
            for (out.items[start..]) |*candidate| {
                if (candidate.base_here != here or candidate.memory != r.mem) continue;
                if (layout.bytes(1) > candidate.layout.bytes(1)) candidate.layout = layout;
                break;
            } else try out.append(self.a, .{ .peer = k, .memory = r.mem, .base_here = here, .layout = layout });
        }
    }
}

pub fn store(self: *Self, p: *State, j: u32, v: Value, function: usize, pc: usize) !void {
    try self.seen.put(self.a, .{ .function = function, .pc = pc }, {});
    const row = &self.rows[j];
    if (v.hi == 0) return;
    var found: std.ArrayList(Witness) = .empty;
    if (row.peers) |peers| {
        for (peers) |candidate| {
            const other = p.globals.get(candidate.peer) orelse continue;
            if (other.hi == 0) {
                try found.append(self.a, candidate);
            } else if (candidate.memory) |m| {
                for (p.ranges.items) |r| {
                    if (m != r.mem) continue;
                    const result = if (candidate.base_here) evidence(p, r, v, other) else evidence(p, r, other, v);
                    var next = candidate;
                    next.layout = next.layout.intersect(result orelse continue);
                    try found.append(self.a, next);
                    break;
                }
            } else try self.observe(p, &found, candidate.peer, v, other);
        }
    } else {
        var iter = p.globals.iterator();
        while (iter.next()) |item| {
            const k = item.key_ptr.*;
            if (k != j) try self.observe(p, &found, k, v, item.value_ptr.*);
        }
    }
    row.peers = found.items;
}

// Only publish after checking all syntactic writers, in both directions.
// This also excludes unobserved code and host-controlled mutable words.
pub fn finish(self: *Self, funcs: anytype, initial: []const Value, memories: anytype) ![]const Window {
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        for (body.code.items, 0..) |ins, pc| if (ins.op == 36) {
            if (!self.seen.contains(.{ .function = i, .pc = pc })) return &.{};
        };
    };
    var list: std.ArrayList(Window) = .empty;
    for (self.rows, initial, 0..) |row, a, index| {
        const j: u32 = @intCast(index);
        if (a.lo != a.hi) continue;
        for (row.peers orelse continue) |candidate| {
            const k = candidate.peer;
            const b = initial[k];
            if (b.lo != b.hi) continue;
            const mem = candidate.memory orelse continue;
            const layout = self.rows[k].admitted(j, candidate) orelse continue;
            const w = Window{
                .base = if (candidate.base_here) j else k,
                .length = if (candidate.base_here) k else j,
                .memory = mem,
                .layout = layout,
            };
            if (a.lo != 0 and b.lo != 0) {
                const bytes = layout.bytes(initial[w.length].lo);
                if (bytes > std.math.maxInt(u32) or
                    bytes + initial[w.base].lo > @as(u64, memories[mem].lo) << 16) continue;
            }
            for (list.items) |old| {
                if (std.meta.eql(old, w)) break;
                if (old.base == w.length and old.length == w.base and old.memory == mem and
                    layout.stride == 1 and old.layout.stride == 1 and old.layout.padding == layout.padding) break;
            } else try list.append(self.a, w);
        }
    }
    return list.items;
}
