//! Project a later test back through corresponding SSA block arguments.
//! A payload and a selector traverse the same predecessor on each edge.
//! Stop at fresh definitions and loop headers. On budget exhaustion use
//! the existing closed bound for the entire unexplored subtree.
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Solution = @import("proof_dataflow.zig");
const Bounds = Solution.Bounds;
const predicate = @import("proof_predicate.zig");

const Slice = struct {
    key: u32,
    lo: u32,
    hi: u32,

    // An interval cannot represent the hole on the unequal edge.
    // Re-evaluate the comparison with the restricted selector.
    fn possible(part: Slice, s: Solution, e: Graph.Edge) bool {
        var buf: [8]SSA.Condition = undefined;
        const conditions = s.ssa.conditions(s.graph, s.code, e, &buf) orelse return true;
        for (conditions) |c| {
            const op = s.code[c.id - 1].op;
            if (op < 70 or op > 79) continue;
            const u = s.ssa.uses[c.id - 1];
            if (u.x != part.key and u.y != part.key) continue;
            const x = if (u.x == part.key) Bounds{ .lo = part.lo, .hi = part.hi } else s.after[u.x];
            const y = if (u.y == part.key) Bounds{ .lo = part.lo, .hi = part.hi } else s.after[u.y];
            const truth = predicate.compare(op, .{ .lo = x.lo, .hi = x.hi }, .{ .lo = y.lo, .hi = y.hi }) orelse continue;
            if (truth != c.taken) return false;
        }
        return true;
    }

    fn trace(part: Slice, s: Solution, block: u32, id: u32, base: Bounds, fuel: *usize, depth: usize) ?Bounds {
        if (depth == 0 or block == 0 or id < s.ssa.phi_start or part.key < s.ssa.phi_start) return base;
        var result: ?Bounds = null;
        var incoming = false;
        for (s.graph.blocks[block].incoming) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            if (fuel.* == 0 or e.from >= block) return base;
            fuel.* -= 1;
            incoming = true;
            const key = s.ssa.edgeValue(s.graph, e, part.key) orelse return base;
            const value = s.ssa.edgeValue(s.graph, e, id) orelse return base;
            const prev = s.edgeValue(e, key);
            const path = Slice{ .key = key, .lo = @max(part.lo, prev.lo), .hi = @min(part.hi, prev.hi) };
            if (path.lo > path.hi or !path.possible(s, e)) continue;
            const bound = s.edgeValue(e, value).restrict(base.lo, base.hi);
            const sub = path.trace(s, e.from, value, bound, fuel, depth - 1) orelse continue;
            if (result) |*r| r.join(sub) else result = sub;
        }
        return if (incoming) result else base;
    }
};

fn project(s: Solution, e: Graph.Edge, key: u32) bool {
    if (key < s.ssa.phi_start) return false;
    const orig = s.after[key];
    const narrowed = s.edgeValue(e, key);
    if (orig.lo >= narrowed.lo and orig.hi <= narrowed.hi) return false;
    const part = Slice{ .key = key, .lo = narrowed.lo, .hi = narrowed.hi };
    const dst = s.ssa.blocks[e.to];
    var changed = false;
    for (dst.live) |slot| {
        const value = s.ssa.argument(s.graph, e, slot);
        if (value == key or value < s.ssa.phi_start) continue;
        const out = &s.bounds[dst.first + slot];
        if (out.lo >= out.hi) continue;
        var fuel: usize = 96;
        const bound = part.trace(s, e.from, value, out.*, &fuel, 24) orelse continue;
        if (bound.lo <= out.lo and bound.hi >= out.hi) continue;
        if (bound.lo > out.hi or bound.hi < out.lo) continue;
        out.* = out.restrict(bound.lo, bound.hi);
        changed = true;
    }
    return changed;
}

// Only intersect facts from a closed solution. Propagate them by a
// descending sweep, never by assuming one predecessor during widening.
pub fn refine(s: Solution) bool {
    var changed = false;
    for (s.graph.edges) |e| {
        if (e.to <= e.from or !s.graph.blocks[e.from].reachable) continue;
        const dst = s.graph.blocks[e.to];
        if (dst.incoming.len != 1 or dst.start == s.code.len) continue;
        if (e.kind != .yes and e.kind != .no and e.kind != .case and e.kind != .default) continue;
        const cond = s.ssa.blocks[e.from].condition;
        if (cond >= s.ssa.phi_start) {
            changed = project(s, e, cond) or changed;
            continue;
        }
        var buf: [8]SSA.Condition = undefined;
        const conditions = s.ssa.conditions(s.graph, s.code, e, &buf) orelse continue;
        for (conditions) |c| {
            const op = s.code[c.id - 1].op;
            if (op < 70 or op > 79) continue;
            const use = s.ssa.uses[c.id - 1];
            changed = project(s, e, use.x) or changed;
            changed = project(s, e, use.y) or changed;
        }
    }
    return changed;
}
