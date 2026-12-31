//! Two SSA cursors can share an upper bound if the follower never
//! gains on the leader. Prove this on paired incoming values, not by
//! comparing independent sets of increments at a loop header.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Facts = @import("proof_dataflow.zig").Relative;

const Pair = struct { block: u32, low: u32, high: u32 };
const Step = struct { root: u32, delta: u32 };

fn step(s: SSA, code: []const Inst, facts: []const Facts, id: u32) ?Step {
    if (id >= s.phi_start) return .{ .root = id, .delta = 0 };
    if (id == 0 or id > code.len or code[id - 1].op != 106) return null;
    const u = s.uses[id - 1];
    if (u.x == 0 or u.y == 0) return null;
    for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |root, other| {
        if (other >= id or code[other - 1].op != 65) continue;
        const delta = code[other - 1].arg;
        if (facts[root].low > facts[root].high or facts[root].high > std.math.maxInt(u32) - delta) return null;
        return .{ .root = root, .delta = delta };
    }
    return null;
}

// Return the pair of entry arguments whose order is still required.
// All paths, including those which rejoin a previously visited pair,
// must preserve that order.
pub fn implies(a: std.mem.Allocator, s: SSA, g: Graph, code: []const Inst, facts: []const Facts, block: u32, low: u32, high: u32, follower: u32) !?u32 {
    var todo: std.array_hash_map.Auto(Pair, void) = .empty;
    defer todo.deinit(a);
    try todo.put(a, .{ .block = block, .low = low, .high = high }, {});
    var leader: ?u32 = null;
    var i: usize = 0;
    while (i < todo.count()) : (i += 1) {
        if (todo.count() > 512) return null;
        const n = todo.keys()[i];
        if (n.low == 0 or n.high == 0) return null;
        if (n.low == n.high) continue;
        if (n.block == 0) {
            if (s.parameter(n.low) != s.phi_start + follower) return null;
            const upper = s.parameter(n.high) orelse return null;
            const slot = upper - s.phi_start;
            if (leader != null and leader.? != slot) return null;
            leader = slot;
            continue;
        }
        var any = false;
        for (g.blocks[n.block].incoming) |k| {
            const edge = g.edges[k];
            if (!g.blocks[edge.from].reachable) continue;
            const x = s.edgeValue(g, edge, n.low) orelse return null;
            const y = s.edgeValue(g, edge, n.high) orelse return null;
            const lo = step(s, code, facts, x) orelse return null;
            const hi = step(s, code, facts, y) orelse return null;
            if (lo.delta > hi.delta) return null;
            try todo.put(a, .{ .block = edge.from, .low = lo.root, .high = hi.root }, {});
            any = true;
        }
        if (!any) return null;
    }
    return leader;
}
