//! Recover a previous iteration's cursor. Work backwards in the i32
//! ring: an equality here never establishes storage bounds on its own.
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const Iterations = @import("ssa_iterations.zig");
const Loop = Iterations.Loop;

// Follow both operands of (base + step) - step together. Comparing
// separate reaching definitions would conflate executions of the same
// instruction in different loop iterations. Stop at any join. The
// recovered base still needs its ordinary spatial and lifetime proofs.
pub fn cancelStep(g: Graph, s: SSA, code: []const Inst, block: u32, left: u32, right: u32) ?SSA.BlockValue {
    var b = block;
    var sum = left;
    var step = right;
    for (0..32) |_| {
        if (sum == 0 or step == 0) return null;
        if (sum <= code.len) {
            if (g.block_at[sum - 1] != b or code[sum - 1].op != 106) return null;
            const add = s.uses[sum - 1];
            const base = if (add.y == step) add.x else if (add.x == step) add.y else return null;
            if (base == 0) return null;
            return .{ .block = b, .id = base };
        }
        if (g.blocks[b].incoming.len != 1) return null;
        const edge = g.edges[g.blocks[b].incoming[0]];
        if (edge.from >= b or !g.blocks[edge.from].reachable) return null;
        sum = s.edgeValue(g, edge, sum) orelse return null;
        step = s.edgeValue(g, edge, step) orelse return null;
        b = edge.from;
    }
    return null;
}

// Every execution of the use must take an edge that is impossible on
// entry. Keep the predicate intact through joins and nested backedges.
fn excludesEntry(loop: Loop, use: u32, fuel: *usize) bool {
    const g = loop.graph;
    const s = loop.ssa;
    if (g.blocks[use].incoming.len != 1) return false;
    const edge = g.edges[g.blocks[use].incoming[0]];
    if (edge.kind != .yes or edge.from < loop.jump.to) return false;
    const cond = s.blocks[edge.from].condition;
    const guard = Address.init(loop.code, s, cond, 0) catch return false;
    var paths: Address.Trace(1) = .{};
    paths.start(edge.from, .{guard});
    var found = false;
    while (paths.nextAt(loop.code, s, g, fuel, loop.jump.to) catch return false) |forms| {
        const initial = forms[0].incoming(loop.code, s, g, loop.entry) catch return false;
        if (initial.len != 0 or initial.bias != 0) return false;
        found = true;
    }
    return found;
}

// On the fallthrough of br_if, its condition is zero. If the demanded
// expression moves by d each lap and that condition by +/-1, adding
// a suitable multiple of the condition cancels d. The resulting form
// has the same value on every lap and equals the demand at the exit.
fn exitValue(inner: Loop, expr: Address) ?Address {
    const cond = inner.ssa.blocks[inner.jump.from].condition;
    const test_value = Address.init(inner.code, inner.ssa, cond, 0) catch return null;
    const counter = inner.motion(test_value) orelse return null;
    const value = inner.motion(expr) orelse return null;
    const factor = switch (counter.step) {
        1 => 0 -% value.step,
        0xffffffff => value.step,
        else => return null,
    };
    var result = value.first;
    result.bias +%= counter.first.bias *% factor;
    for (counter.first.terms[0..counter.first.len]) |t|
        result.insert(t.id, t.scale *% factor) catch return null;
    return result;
}

// Express the next iteration's address in the current header's SSA
// variables. A nested loop may be collapsed only at its unique normal
// exit. Other paths must project to a single expression.
fn preceding(loop: Loop, expr: Address, fuel: *usize) ?Address {
    const g = loop.graph;
    const s = loop.ssa;
    const code = loop.code;
    const header = loop.jump.to;
    var block = loop.jump.from;
    var value = expr.incoming(code, s, g, loop.jump) catch return null;
    while (block > header and g.blocks[block].incoming.len == 1) {
        if (fuel.* == 0) return null;
        fuel.* -= 1;
        const edge = g.edges[g.blocks[block].incoming[0]];
        if (edge.from < header or edge.from >= block) return null;
        value = value.incoming(code, s, g, edge) catch return null;
        block = edge.from;
        if (edge.kind != .no) continue;
        for (g.blocks[block].outgoing) |jump| {
            if (jump.kind != .yes or jump.to > block or jump.to <= header) continue;
            const inner = Loop.at(g, s, code, jump.to) orelse return null;
            if (inner.jump.from != block or inner.entry.from < header) return null;
            value = exitValue(inner, value) orelse return null;
            block = inner.entry.from;
            break;
        }
    }
    return Iterations.project(g, s, code, header, block, value, fuel);
}

pub fn recovers(g: Graph, s: SSA, code: []const Inst, header: u32, use: u32, id: u32) bool {
    if (!g.summarize or id == 0 or id > code.len or g.block_at[id - 1] != header) return false;
    const base = s.uses[id - 1].x;
    const first = s.blocks[header].first;
    if (base < first or base - first >= s.locals) return false;
    const loop = Loop.at(g, s, code, header) orelse return false;
    var fuel: usize = 1024;
    if (!excludesEntry(loop, use, &fuel)) return false;
    const address = Address.init(code, s, id, 0) catch return false;
    const prev = preceding(loop, address, &fuel) orelse return false;
    return prev.bias == 0 and prev.len == 1 and prev.terms[0].id == base and prev.terms[0].scale == 1;
}
