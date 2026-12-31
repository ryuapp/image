//! Linked control flow. Positions refer to the immutable stack IR. Both
//! front ends use the same labels, including the implicit function label.
const std = @import("std");
const Body = @import("stack_ir.zig");
const A = std.mem.Allocator;
const Graph = @This();
pub const none = std.math.maxInt(u32);
pub const Block = struct {
    start: u32,
    end: u32,
    height: u32,
    incoming: []const u32 = &.{},
    outgoing: []const Edge = &.{},
    reachable: bool = false,
};
pub const Edge = struct {
    from: u32,
    to: u32,
    kind: enum { next, yes, no, jump, case, default, exit },
    depth: u32 = 0,
    selector: u32 = 0,
    // Number of values taken from the top at a nonlocal jump.
    results: u32 = 0,
    function_label: bool = false,
};
pub const Region = struct {
    parent: u32 = none,
    end: u32 = none,
    alternate: u32 = none,
    branches: u32 = 0,
    table: bool = false,
    in_loop: bool = false,
};
blocks: []Block,
edges: []const Edge,
regions: []Region,
block_at: []const u32,
summarize: bool = true,
cyclic: bool = false,

pub fn outgoing(g: Graph, pc: usize) []const Edge {
    return g.blocks[g.block_at[pc]].outgoing;
}

fn label(bytes: *[]const u8) !u32 {
    var value: u32 = 0;
    var shift: u5 = 0;
    while (bytes.len != 0) {
        const byte = bytes.*[0];
        bytes.* = bytes.*[1..];
        if (shift == 28 and byte > 15) return error.InvalidBranch;
        value |= @as(u32, byte & 127) << shift;
        if (byte < 128) return value;
        shift += 7;
    }
    return error.InvalidBranch;
}

pub fn init(a: A, b: *const Body) !Graph {
    const code = b.code.items;
    const n: u32 = @intCast(code.len);
    const regions = try a.alloc(Region, n);
    @memset(regions, .{});
    const at = try a.alloc(u32, code.len + 1);
    var list: std.ArrayList(Block) = .empty;
    var scope: u32 = none;
    var height: u32 = 0;
    var begin: u32 = 0;
    var entry: u32 = 0;
    var bases: std.ArrayList(u32) = .empty;
    defer bases.deinit(a);
    for (code, 0..) |ins, i| {
        const pc: u32 = @intCast(i);
        at[i] = @intCast(list.items.len);
        regions[i].parent = scope;
        regions[i].in_loop = scope != none and (regions[scope].in_loop or code[scope].op == 3);
        const floor = bases.getLastOrNull() orelse 0;
        height = @max(floor, height -| ins.take) + ins.give;
        switch (ins.op) {
            2...4 => {
                scope = pc;
                try bases.append(a, height);
            },
            5 => {
                if (scope == none) return error.InvalidBlock;
                regions[scope].alternate = pc;
                height = floor;
            },
            11 => {
                if (scope == none) return error.InvalidBlock;
                regions[scope].end = pc;
                scope = regions[scope].parent;
                height = (bases.pop() orelse return error.InvalidBlock) + ins.give;
            },
            0, 12, 14, 15 => height = floor,
            13 => {},
            else => if (i + 1 != n) continue,
        }
        try list.append(a, .{ .start = begin, .end = pc + 1, .height = entry });
        begin = pc + 1;
        entry = height;
    }
    if (scope != none) return error.InvalidBlock;
    at[n] = @intCast(list.items.len);
    try list.append(a, .{ .start = n, .end = n, .height = entry });
    var edges: std.ArrayList(Edge) = .empty;
    var summarize = true;
    const counts = try a.alloc(u32, list.items.len);
    defer a.free(counts);
    @memset(counts, 0);
    for (list.items[0..at[n]], 0..) |block, index| {
        const pc = block.end - 1;
        const ins = code[pc];
        const start = edges.items.len;
        const from: u32 = @intCast(index);
        const r = regions[pc];
        const next = at[block.end];
        switch (ins.op) {
            0 => {},
            15 => try edges.append(a, .{ .from = from, .to = at[n], .kind = .exit }),
            4 => {
                const alt = if (r.alternate == none) r.end else r.alternate;
                try edges.append(a, .{ .from = from, .to = next, .kind = .yes });
                try edges.append(a, .{ .from = from, .to = at[alt + 1], .kind = .no });
            },
            5 => try edges.append(a, .{ .from = from, .to = at[regions[r.parent].end + 1], .kind = .next }),
            12...14 => {
                var bytes: []const u8 = b.extra.b.items[ins.start..];
                const cases = if (ins.op == 14) try label(&bytes) else 0;
                if (cases > 128) summarize = false;
                for (0..@as(usize, cases) + 1) |k| {
                    const d = if (ins.op == 14) try label(&bytes) else ins.arg;
                    var target = r.parent;
                    for (0..d) |_| {
                        if (target == none) return error.InvalidBranch;
                        target = regions[target].parent;
                    }
                    var dest = n;
                    var results: u32 = 0;
                    if (target != none) {
                        regions[target].branches += 1;
                        if (ins.op == 14) regions[target].table = true;
                        if (code[target].op == 3) dest = target + 1 else {
                            dest = regions[target].end + 1;
                            results = code[dest - 1].give;
                        }
                    }
                    try edges.append(a, .{ .from = from, .to = at[dest], .kind = switch (ins.op) {
                        12 => .jump,
                        13 => .yes,
                        else => if (k == cases) .default else .case,
                    }, .depth = d, .selector = @intCast(k), .results = results, .function_label = target == none });
                }
                if (ins.op == 13) try edges.append(a, .{ .from = from, .to = next, .kind = .no });
            },
            else => try edges.append(a, .{ .from = from, .to = next, .kind = .next }),
        }
        for (edges.items[start..]) |e| counts[e.to] += 1;
    }
    const incoming = try a.alloc(u32, edges.items.len);
    var offset: usize = 0;
    for (list.items, counts) |*block, *count| {
        block.incoming = incoming[offset..][0..count.*];
        const size = count.*;
        count.* = @intCast(offset);
        offset += size;
    }
    var cyclic = false;
    for (edges.items, 0..) |edge, i| {
        if (edge.to <= edge.from) cyclic = true;
        incoming[counts[edge.to]] = @intCast(i);
        counts[edge.to] += 1;
        const block = &list.items[edge.from];
        const size = block.outgoing.len;
        block.outgoing = edges.items[i - size .. i + 1];
    }
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(a);
    list.items[0].reachable = true;
    try queue.append(a, 0);
    while (queue.pop()) |index| for (list.items[index].outgoing) |edge| {
        if (list.items[edge.to].reachable) continue;
        list.items[edge.to].reachable = true;
        try queue.append(a, edge.to);
    };
    return .{ .cyclic = cyclic, .blocks = list.items, .regions = regions, .edges = edges.items, .block_at = at, .summarize = summarize };
}
