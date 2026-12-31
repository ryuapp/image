//! Non-strict unsigned order against an entry parameter. Trace each
//! block argument on the edge that supplied it. Comparisons on that
//! same edge may replace the demanded value with another bound in
//! the requested direction. Cycles only preserve obligations; each
//! path entering a cycle must still establish the relation.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Value = SSA.BlockValue;

pub const Comparison = struct {
    low: u32,
    high: u32,
    strict: bool,

    // Both phases refer to the operands on this particular edge, before
    // replacing either operand with a weaker bound from another block.
    pub fn minimumGap(c: Comparison, code: []const Inst, s: SSA, residues: []const u64) u64 {
        const Residues = @import("proof_residues.zig");
        const Phase = Residues.Phase;
        const x = Phase.of(code, s, residues, c.low);
        const y = Phase.of(code, s, residues, c.high);
        const gap = x.minimumGap(y, c.strict);
        if (gap >= 64 or c.low >= residues.len or c.high >= residues.len) return gap;
        return @max(gap, Residues.orderedGap(residues[c.low], residues[c.high], c.strict));
    }

    pub fn fromCondition(code: []const Inst, s: SSA, rule: SSA.Condition) ?Comparison {
        const op = code[rule.id - 1].op;
        const forward = switch (op) {
            73, 77 => rule.taken,
            75, 79 => !rule.taken,
            else => return null,
        };
        const cmp = s.uses[rule.id - 1];
        if (cmp.x == 0 or cmp.y == 0) return null;
        return .{
            .low = if (forward) cmp.x else cmp.y,
            .high = if (forward) cmp.y else cmp.x,
            .strict = (op == 73 or op == 75) == rule.taken,
        };
    }
};

fn entry(s: SSA, id: u32, target: u32) bool {
    return id == target or s.parameter(id) == target;
}

// Record the inequalities that follow on this edge, including a chain
// extracted from a compound condition. Prefer a direct proof over a
// substitution. IDs here all belong to the same predecessor invocation.
fn lift(comptime direction: Direction, code: []const Inst, s: SSA, g: Graph, edge: Graph.Edge, id: u32, target: u32) u32 {
    var buf: [8]SSA.Condition = undefined;
    const rules = s.conditions(g, code, edge, &buf) orelse return id;
    var chain: [buf.len + 1]u32 = undefined;
    chain[0] = id;
    var n: usize = 1;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        for (rules) |rule| {
            const order = Comparison.fromCondition(code, s, rule) orelse continue;
            const from = if (direction == .upper) order.low else order.high;
            const to = if (direction == .upper) order.high else order.low;
            if (from != chain[i] or std.mem.indexOfScalar(u32, chain[0..n], to) != null) continue;
            if (entry(s, to, target)) return target;
            chain[n] = to;
            n += 1;
        }
    }
    return chain[n - 1];
}

pub fn atMostParameter(a: std.mem.Allocator, code: []const Inst, s: SSA, g: Graph, value: Value, target: u32, fuel: *usize) !bool {
    return compare(.upper, a, code, s, g, value, target, fuel);
}

pub const Direction = enum { lower, upper };

/// A relation with a call argument holds only if it follows from all
/// reachable normal exits, including early returns in the callee.
pub fn returnBound(comptime direction: Direction, a: std.mem.Allocator, code: []const Inst, s: SSA, g: Graph, results: usize, slot: usize, target: u32, fuel: *usize) !bool {
    var reached = false;
    for (g.blocks[g.blocks.len - 1].incoming) |k| {
        const edge = g.edges[k];
        if (!g.blocks[edge.from].reachable) continue;
        const arg = s.returnValue(edge, results, slot) orelse return false;
        if (!try compare(direction, a, code, s, g, .{ .block = edge.from, .id = arg }, target, fuel)) return false;
        reached = true;
    }
    return reached;
}

fn compare(comptime direction: Direction, a: std.mem.Allocator, code: []const Inst, s: SSA, g: Graph, value: Value, target: u32, fuel: *usize) !bool {
    if (target -% s.phi_start >= s.params or value.id == 0 or g.blocks[0].incoming.len != 0) return false;
    if (entry(s, value.id, target)) return true;
    if (value.block == 0 or value.id < s.phi_start) return false;
    var work: std.array_hash_map.Auto(Value, void) = .empty;
    defer work.deinit(a);
    try work.put(a, value, {});
    var reached = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        const point = work.keys()[i];
        var incoming = false;
        for (g.blocks[point.block].incoming) |k| {
            const edge = g.edges[k];
            if (!g.blocks[edge.from].reachable) continue;
            incoming = true;
            const arg = s.edgeValue(g, edge, point.id) orelse return false;
            if (entry(s, arg, target)) {
                reached = true;
                continue;
            }
            const bound = lift(direction, code, s, g, edge, arg, target);
            if (bound == target) {
                reached = true;
                continue;
            }
            if (edge.from == 0 or bound < s.phi_start) return false;
            try work.put(a, .{ .block = edge.from, .id = bound }, {});
        }
        if (!incoming) return false;
    }
    return reached;
}
