//! A single iteration of a natural loop. Remove the latch edge and
//! require a DAG so that both backward substitution and forward
//! must-definition analysis run once in block order.
const Flow = @import("proof_dataflow.zig");
const Graph = @import("flow_ir.zig");
const Address = @import("ssa_address.zig");
const iterations = @import("ssa_iterations.zig");
const proof = @import("proof.zig");
const Iteration = @This();

flow: Flow,
header: u32,
tail: u32,
latch: Graph.Edge,
fuel: usize = 4096,

pub const max_blocks = iterations.max_blocks;
pub const Mask = @Int(.unsigned, proof.State.cell_limit);

pub fn init(s: Flow, start: usize, end: usize) ?Iteration {
    if (start >= end or s.code[end - 1].op != 13 or !s.graph.summarize) return null;
    const h = s.graph.block_at[start];
    const t = s.graph.block_at[end - 1];
    if (t - h >= max_blocks or s.graph.blocks[h].start != start) return null;
    if (!s.graph.blocks[t].reachable or s.graph.blocks[t].end != end) return null;
    const latch = for (s.graph.blocks[t].outgoing) |e| {
        if (e.kind == .yes and e.to == h) break e;
    } else return null;
    // A jump to an enclosing label does not reach the normal loop exit.
    // All ways to repeat this iteration, however, must use this latch.
    for (s.graph.blocks[h .. t + 1], h..) |block, i| {
        if (!block.reachable) continue;
        for (block.incoming) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            if (i == h and (e.from < h or (e.from == t and e.kind == .yes))) continue;
            if (e.from < h or e.from >= i) return null;
        }
    }
    return .{ .flow = s, .header = h, .tail = t, .latch = latch };
}

// Substitute the entire affine form on every incoming edge together.
// A slot may have been assigned in both arms of a diamond. Agreement
// is required at their common predecessor, not just at the last use.
pub fn form(it: *Iteration, block: u32, id: u32, off: u32) ?Address {
    const s = it.flow;
    const initial = Address.init(s.code, s.ssa, id, off) catch return null;
    return iterations.project(s.graph, s.ssa, s.code, it.header, block, initial, &it.fuel);
}

pub fn local(it: *const Iteration, id: u32) ?u32 {
    const first = it.flow.ssa.blocks[it.header].first;
    if (id < first or id - first >= it.flow.ssa.locals) return null;
    return id - first;
}

// Express a cursor on lap n as its entry value plus n * delta, modulo
// 2^32. Zero is the special case of an invariant local.
pub fn delta(it: *Iteration, id: u32) ?u32 {
    const slot = it.local(id) orelse return null;
    const s = it.flow;
    const update = s.ssa.argument(s.graph, it.latch, slot);
    const next = it.form(it.tail, update, 0) orelse return null;
    if (next.len != 1 or next.terms[0].id != id or next.terms[0].scale != 1) return null;
    return next.bias;
}

// A bit denotes the same physical field in every block. A write is
// guaranteed on the latch only if every reaching path has set its bit.
pub fn coverage(it: *const Iteration, writes: *[max_blocks]Mask) Mask {
    const g = it.flow.graph;
    var i = it.header;
    while (i < it.tail) {
        i += 1;
        if (!g.blocks[i].reachable) continue;
        var common: ?Mask = null;
        for (g.blocks[i].incoming) |k| {
            const e = g.edges[k];
            if (!g.blocks[e.from].reachable) continue;
            const path = writes[e.from - it.header];
            common = if (common) |m| m & path else path;
        }
        writes[i - it.header] |= common orelse return 0;
    }
    return writes[it.tail - it.header];
}
