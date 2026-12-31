//! Unsigned transfers with a clipped size. The starting position, count
//! and cap have to agree at the subtraction, not just have similar bounds.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Relative = @import("proof_dataflow.zig").Relative;
const Guard = @import("proof.zig").Guard;
const Extremum = @import("ssa_extremum.zig");
const Walk = @This();

code: []const Inst,
s: SSA,
cfg: Graph,
facts: []const Relative,
fuel: usize = 160,

fn comparison(w: *Walk, edge: Graph.Edge, x: u32, y: u32, delta: u32) bool {
    var buf: [8]SSA.Condition = undefined;
    const conditions = w.s.conditions(w.cfg, w.code, edge, &buf) orelse return false;
    for (conditions) |cond| {
        const order = Guard.comparison(w.code[cond.id - 1].op, cond.taken) orelse continue;
        if (order.step < delta) continue;
        const args = w.s.uses[cond.id - 1];
        const a = if (order.reverse) args.y else args.x;
        const b = if (order.reverse) args.x else args.y;
        if ((a == x and b == y) or (order.equal and a == y and b == x)) return true;
    }
    return false;
}

// Establish x + delta <= y over the naturals. Crossing a latch requires
// a fresh guard or an independent interval bound, never circular evidence.
fn ordered(w: *Walk, block: u32, x: u32, y: u32, delta: u32) bool {
    if (x == 0 or y == 0 or w.fuel == 0) return false;
    w.fuel -= 1;
    const left = w.facts[x];
    const right = w.facts[y];
    if (left.low <= left.high and right.low <= right.high and @as(u64, left.high) + delta <= right.low) return true;
    if (x == y) return delta == 0;
    const b = w.cfg.blocks[block];
    if (x > b.start and x <= b.end and w.code[x - 1].op == 106) {
        const u = w.s.uses[x - 1];
        for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |part, other| {
            if (part <= b.start or part > b.end or w.code[part - 1].op != 65) continue;
            const shift = std.math.add(u32, delta, w.code[part - 1].arg) catch continue;
            if (w.ordered(block, other, y, shift)) return true;
        }
    }
    if (block == 0) return false;
    var reached = false;
    for (b.incoming) |i| {
        const e = w.cfg.edges[i];
        if (!w.cfg.blocks[e.from].reachable) continue;
        const a = w.s.edgeValue(w.cfg, e, x) orelse return false;
        const c = w.s.edgeValue(w.cfg, e, y) orelse return false;
        reached = true;
        if (w.comparison(e, a, c, delta)) continue;
        if (e.from >= block or !w.ordered(e.from, a, c, delta)) return false;
    }
    return reached;
}

// Resolve copies in lockstep. In particular a phi may not combine an
// offset from one predecessor with the remaining size of another.
fn ceiling(w: *Walk, block: u32, p: u32, n: u32, sub: bool) ?u32 {
    if (p == 0 or n == 0 or w.fuel == 0) return null;
    w.fuel -= 1;
    const b = w.cfg.blocks[block];
    if (w.s.definition(w.code, n)) |def| {
        if (def.pc < b.start or def.pc >= b.end) return null;
        if (sub) {
            if (w.code[def.pc].op != 107) return null;
            const args = w.s.uses[def.pc];
            if (!w.s.sameValue(w.cfg, block, p, args.y, &w.fuel)) return null;
            if (!w.ordered(block, p, args.x, 0)) return null;
            const cap = w.facts[args.x];
            return if (cap.low <= cap.high) cap.high else null;
        }
        const pair = Extremum.get(w.code, w.s, n) orelse return null;
        if (pair.kind != .min_u) return null;
        return w.ceiling(block, p, pair.x, true) orelse w.ceiling(block, p, pair.y, true);
    }
    if (block == 0) return null;
    var upper: ?u32 = null;
    for (b.incoming) |i| {
        const e = w.cfg.edges[i];
        if (!w.cfg.blocks[e.from].reachable) continue;
        if (e.from >= block) return null;
        const a = w.s.edgeValue(w.cfg, e, p) orelse return null;
        const count = w.s.edgeValue(w.cfg, e, n) orelse return null;
        const hi = w.ceiling(e.from, a, count, sub) orelse return null;
        upper = @max(upper orelse 0, hi);
    }
    return upper;
}

// p + min(n, end - p) <= end requires proof that end - p
// cannot borrow. The unique copy root is only a candidate filter.
pub fn limit(code: []const Inst, s: SSA, cfg: Graph, facts: []const Relative, block: u32, p: u32, n: u32) ?u32 {
    const origin = s.copyRoot(n) orelse return null;
    const pair = Extremum.get(code, s, origin) orelse return null;
    if (pair.kind != .min_u) return null;
    var w = Walk{ .code = code, .s = s, .cfg = cfg, .facts = facts };
    return w.ceiling(block, p, n, false);
}
