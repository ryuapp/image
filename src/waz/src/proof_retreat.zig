//! A look-behind p - n remains between the same two endpoints when
//! n <= p - origin. The caller independently proves p >= origin.
//! Both operands must reach the same guard along each incoming edge.
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Facts = @import("proof_dataflow.zig").Relative;
const Guard = @import("proof.zig").Guard;
const Check = @This();

s: SSA,
g: Graph,
code: []const Inst,
facts: []const Facts,
base: u32,
fuel: usize = 256,

fn covers(w: *Check, e: Graph.Edge, p: u32, n: u32) bool {
    var buf: [8]SSA.Condition = undefined;
    const conditions = w.s.conditions(w.g, w.code, e, &buf) orelse return false;
    const pred = w.g.blocks[e.from];
    for (conditions) |c| {
        const order = Guard.comparison(w.code[c.id - 1].op, c.taken) orelse continue;
        const u = w.s.uses[c.id - 1];
        for ([_]bool{ order.reverse, !order.reverse }, 0..) |reverse, i| {
            if (i == 1 and !order.equal) break;
            const amount = if (reverse) u.y else u.x;
            const used = if (reverse) u.x else u.y;
            if (used <= pred.start or used > pred.end or w.code[used - 1].op != 107) continue;
            const sub = w.s.uses[used - 1];
            if (w.s.parameter(sub.y) != w.s.phi_start + w.base) continue;
            if (!w.s.sameValue(w.g, e.from, p, sub.x, &w.fuel)) continue;
            if (w.s.sameValue(w.g, e.from, n, amount, &w.fuel)) return true;
        }
    }
    return false;
}

pub fn holds(w: *Check, block: u32, p: u32, n: u32) bool {
    if (p == 0 or n == 0 or w.fuel == 0) return false;
    w.fuel -= 1;
    const x = w.facts[p];
    const step = w.facts[n];
    const head = w.facts[w.s.phi_start + w.base];
    if (x.low <= x.high and step.low <= step.high and head.low <= head.high and
        @as(u64, head.high) + step.high <= x.low) return true;
    if (block == 0) return false;
    var reached = false;
    for (w.g.blocks[block].incoming) |k| {
        const e = w.g.edges[k];
        if (!w.g.blocks[e.from].reachable) continue;
        const at = w.s.edgeValue(w.g, e, p) orelse return false;
        const shift = w.s.edgeValue(w.g, e, n) orelse return false;
        reached = true;
        if (w.covers(e, at, shift)) continue;
        if (e.from >= block or !w.holds(e.from, at, shift)) return false;
    }
    return reached;
}

// Smallest strictly positive increment, after the forward proof has
// excluded carry. A zero increment preserves the previous distance.
// A multiple can be zero or at least the coefficient itself.
pub fn minimum(s: SSA, code: []const Inst, id: u32, prior: u32) u32 {
    const u = s.uses[id - 1];
    if (code[id - 1].op == 106) {
        const delta = if (u.x == prior) u.y else u.x;
        if (delta == 0 or delta > code.len) return 1;
        if (code[delta - 1].op == 65) return code[delta - 1].arg;
        const operands = s.uses[delta - 1];
        if (code[delta - 1].op == 116 and operands.y != 0 and operands.y < delta and code[operands.y - 1].op == 65)
            return @as(u32, 1) << @truncate(code[operands.y - 1].arg);
        return 1;
    }
    const summary = u.call_address orelse return 1;
    if (summary.result.bias != 0) return summary.result.bias;
    var step: u32 = 0xffffffff;
    for (summary.result.terms[0..summary.result.len]) |term| {
        if (term.scale != 1) step = @min(step, term.scale);
    }
    return step;
}

fn advanced(w: *Check, e: Graph.Edge, p: u32) bool {
    var buf: [8]SSA.Condition = undefined;
    const conditions = w.s.conditions(w.g, w.code, e, &buf) orelse return false;
    for (conditions) |c| {
        const order = Guard.comparison(w.code[c.id - 1].op, c.taken) orelse continue;
        if (order.step == 0) continue;
        const u = w.s.uses[c.id - 1];
        const origin = if (order.reverse) u.y else u.x;
        const value = if (order.reverse) u.x else u.y;
        if (w.s.parameter(origin) == w.s.phi_start + w.base and
            w.s.sameValue(w.g, e.from, p, value, &w.fuel)) return true;
    }
    return false;
}

pub fn moved(w: *Check, block: u32, p: u32) bool {
    if (block == 0 or p == 0 or w.fuel == 0) return false;
    w.fuel -= 1;
    var reached = false;
    for (w.g.blocks[block].incoming) |k| {
        const e = w.g.edges[k];
        if (!w.g.blocks[e.from].reachable) continue;
        const at = w.s.edgeValue(w.g, e, p) orelse return false;
        reached = true;
        if (w.advanced(e, at)) continue;
        if (e.from >= block or !w.moved(e.from, at)) return false;
    }
    return reached;
}
