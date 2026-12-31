//! Closed cycles of block arguments and selects. Each dynamic value in
//! a cycle is a copy of one of its outside inputs, possibly many trips
//! ago. This gives a range invariant, never equality with a current SSA
//! value. Arithmetic, calls and loads are inputs, not copy edges.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;

const Input = struct {
    id: u32,
    edge: ?u32 = null,
};
pub const Cycle = struct {
    inputs: []const Input,
    targets: []const u32,

    /// Every value in a closed cycle is a copy of an outside input.
    /// Read each input in its own edge context, including all latches.
    pub fn hull(c: Cycle, state: anytype, comptime read: anytype) ?struct { lo: u32, hi: u32 } {
        var lo: u32 = std.math.maxInt(u32);
        var hi: u32 = 0;
        for (c.inputs) |input| {
            if (input.id == 0) return null;
            const v = read(state, input.id, input.edge);
            if (v.lo > v.hi) return null;
            lo = @min(lo, v.lo);
            hi = @max(hi, v.hi);
        }
        return if (lo <= hi) .{ .lo = lo, .hi = hi } else null;
    }
};

const Node = struct {
    block: u32 = 0,
    order: u32 = 0,
    low: u32 = 0,
    member: bool = false,
};

const Index = struct {
    s: SSA,
    cfg: Graph,
    code: []const Inst,
    nodes: []Node,

    fn copies(g: Index, id: u32) bool {
        if (id == 0) return false;
        if (id <= g.code.len) return g.code[id - 1].op == 27;
        // Entry arguments have initial values even with incoming edges.
        // Treat them as leaves, just like opaque tuple projections.
        return g.nodes[id].block != 0;
    }

    const Cursor = struct {
        id: u32,
        pos: usize = 0,

        fn next(c: *Cursor, g: Index) ?Input {
            if (c.id <= g.code.len) {
                const use = g.s.uses[c.id - 1];
                defer c.pos += 1;
                return switch (c.pos) {
                    0 => .{ .id = use.x },
                    1 => .{ .id = use.y },
                    else => null,
                };
            }
            const b = g.nodes[c.id].block;
            const edges = g.cfg.blocks[b].incoming;
            while (c.pos < edges.len) {
                const k = edges[c.pos];
                c.pos += 1;
                const e = g.cfg.edges[k];
                if (!g.cfg.blocks[e.from].reachable) continue;
                return .{ .id = g.s.argument(g.cfg, e, c.id - g.s.blocks[b].first), .edge = k };
            }
            return null;
        }
    };
};

// Iterative Tarjan traversal. Start only at live loop parameters. Every
// copy cycle crosses a control-flow back edge, even with several latches.
pub fn build(a: A, tmp: A, s: SSA, cfg: Graph, code: []const Inst) ![]const Cycle {
    if (!cfg.cyclic) return &.{};
    const nodes = try tmp.alloc(Node, s.size);
    @memset(nodes, .{});
    for (s.blocks, 0..) |b, i| for (b.live) |slot| {
        nodes[b.first + slot].block = @intCast(i);
    };
    const g = Index{ .s = s, .cfg = cfg, .nodes = nodes, .code = code };
    var dfs: std.ArrayList(Index.Cursor) = .empty;
    var active: std.ArrayList(u32) = .empty;
    var inputs: std.ArrayList(Input) = .empty;
    var targets: std.ArrayList(u32) = .empty;
    var cycles: std.ArrayList(Cycle) = .empty;
    var order: u32 = 0;
    for (cfg.blocks, s.blocks, 0..) |b, block, i| {
        if (i == 0 or !b.reachable) continue;
        for (b.incoming) |k| {
            if (cfg.edges[k].from >= i) break;
        } else continue;
        for (block.live) |slot| {
            const root = block.first + slot;
            if (nodes[root].order != 0 or s.parameter(root) != null) continue;
            try dfs.append(tmp, .{ .id = root });
            while (dfs.items.len != 0) {
                const cursor = &dfs.items[dfs.items.len - 1];
                const id = cursor.id;
                const node = &nodes[id];
                if (node.order == 0) {
                    order += 1;
                    node.order = order;
                    node.low = order;
                    try active.append(tmp, id);
                }
                if (cursor.next(g)) |v| {
                    if (!g.copies(v.id)) continue;
                    const other = nodes[v.id];
                    if (other.order == 0) {
                        try dfs.append(tmp, .{ .id = v.id });
                    } else if (other.low != 0) node.low = @min(node.low, other.order);
                    continue;
                }
                _ = dfs.pop();
                if (dfs.items.len != 0) {
                    const parent = &nodes[dfs.items[dfs.items.len - 1].id];
                    parent.low = @min(parent.low, node.low);
                }
                if (node.order != node.low) continue;
                var start = active.items.len;
                while (true) {
                    start -= 1;
                    const member = active.items[start];
                    nodes[member].low = 0;
                    nodes[member].member = true;
                    if (member == id) break;
                }
                inputs.clearRetainingCapacity();
                targets.clearRetainingCapacity();
                var cyclic = false;
                for (active.items[start..]) |member| {
                    if (member >= s.phi_start) try targets.append(tmp, member);
                    var edges = Index.Cursor{ .id = member };
                    while (edges.next(g)) |v| {
                        if (nodes[v.id].member) {
                            cyclic = true;
                        } else try inputs.append(tmp, v);
                    }
                }
                for (active.items[start..]) |member| nodes[member].member = false;
                active.shrinkRetainingCapacity(start);
                if (cyclic and inputs.items.len != 0 and targets.items.len != 0) {
                    try cycles.append(tmp, .{ .inputs = try a.dupe(Input, inputs.items), .targets = try a.dupe(u32, targets.items) });
                }
            }
        }
    }
    return a.dupe(Cycle, cycles.items);
}
