//! A load entirely within a reaching zero-filled suffix must return zero.
//! Conversely a nonzero load must start before that suffix. Follow the
//! index and the tested result together, including through branch joins.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Relative = @import("proof_dataflow.zig").Relative;

const Query = @This();
g: Graph,
s: SSA,
code: []const Inst,
pcs: []const usize,
high: []const u32,
fuel: usize = 16384,
const top = std.math.maxInt(u32);

fn bound(q: *Query, b: u32, index: u32, value: u32, depth: u8) u32 {
    if (q.fuel == 0 or index == 0 or value == 0 or depth == 0) return top;
    q.fuel -= 1;
    const block = q.g.blocks[b];
    if (value > block.start and value <= block.end) {
        const pc = value - 1;
        switch (q.code[pc].op) {
            40, 44...47 => {},
            else => return top,
        }
        if (index != q.s.uses[pc].x) return top;
        for (q.pcs, q.high) |at, hi| if (pc == at) return hi;
        return top;
    }
    if (b == 0) return top;
    var result: u32 = 0;
    var any = false;
    for (block.incoming) |k| {
        const e = q.g.edges[k];
        if (!q.g.blocks[e.from].reachable) continue;
        if (e.from >= b) return top;
        const offset = q.s.edgeValue(q.g, e, index) orelse return top;
        const tested = q.s.edgeValue(q.g, e, value) orelse return top;
        result = @max(result, q.bound(e.from, offset, tested, depth - 1));
        if (result == top) return top;
        any = true;
    }
    return if (any) result else top;
}

// Only implications valid for every value of the opposite operand.
fn edgeLimit(q: *Query, e: Graph.Edge, id: u32) u32 {
    const index = q.s.edgeValue(q.g, e, id) orelse return top;
    var buf: [8]SSA.Condition = undefined;
    const conditions = q.s.conditions(q.g, q.code, e, &buf) orelse return top;
    var hi: u32 = top;
    for (conditions) |c| {
        const u = q.s.uses[c.id - 1];
        const nonzero = switch (q.code[c.id - 1].op) {
            73 => if (c.taken) u.y else continue, // x <u y
            75 => if (c.taken) u.x else continue, // x >u y
            77 => if (!c.taken) u.x else continue, // !(x <=u y)
            79 => if (!c.taken) u.y else continue, // !(x >=u y)
            else => if (c.taken) c.id else continue,
        };
        hi = @min(hi, q.bound(e.from, index, nonzero, 24));
    }
    return hi;
}

pub fn refine(g: Graph, s: SSA, code: []const Inst, pcs: []const usize, high: []const u32, facts: []Relative, residues: []const u64) bool {
    if (std.mem.allEqual(u32, high, top)) return false;
    var q = Query{ .g = g, .s = s, .code = code, .pcs = pcs, .high = high };
    var changed = false;
    for (g.blocks[1..], s.blocks[1..]) |b, row| {
        if (!b.reachable) continue;
        slots: for (row.live) |slot| {
            if (q.fuel == 0) return changed;
            const id = row.first + slot;
            var any = false;
            var hi: u32 = 0;
            for (b.incoming) |k| {
                const e = g.edges[k];
                if (!g.blocks[e.from].reachable) continue;
                hi = @max(hi, q.edgeLimit(e, id));
                if (hi == top) continue :slots;
                any = true;
            }
            const v = &facts[id];
            if (!any or hi < v.low or hi >= v.high) continue;
            if (id < residues.len) {
                if (@import("proof_residues.zig").intersect(v.low, hi, residues[id])) |range| hi = range[1];
            }
            v.high = hi;
            changed = true;
        }
    }
    return changed;
}
