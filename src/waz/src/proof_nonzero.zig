//! Full-word nonzero facts for SSA operands. A nonzero i64 need not
//! have any bit set in the low word tracked by the address domain.
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;

fn literal(code: []const Inst, id: u32) ?u64 {
    if (id == 0 or id > code.len) return null;
    const ins = code[id - 1];
    return switch (ins.op) {
        65 => ins.arg,
        66 => (@as(u64, ins.aux) << 32) | ins.arg,
        else => null,
    };
}

// Match the exact value on this edge, before the destination renames
// it. Neither a test of a previous iteration nor a test of a different
// definition of the same local is a witness.
fn guarded(code: []const Inst, s: SSA, edge: Graph.Edge, id: u32) bool {
    if (edge.kind != .yes and edge.kind != .no) return false;
    var truth = edge.kind == .yes;
    var cond = s.blocks[edge.from].condition;
    while (cond != 0) {
        if (cond == id) return truth;
        if (cond > code.len) return false;
        const u = s.uses[cond - 1];
        switch (code[cond - 1].op) {
            69, 80 => {
                truth = !truth;
                cond = u.x;
            },
            70, 71, 81, 82 => |op| {
                const other = if (u.x == id) u.y else if (u.y == id) u.x else return false;
                const k = literal(code, other) orelse return false;
                const equal = truth == (op == 70 or op == 81);
                return equal == (k != 0);
            },
            else => return false,
        }
    }
    return false;
}

const Demand = struct { block: u32, id: u32 };

// A cycle only forwards the same outstanding requirement. Every finite
// execution must enter through a checked edge or a nonzero definition.
pub fn proven(code: []const Inst, s: SSA, g: Graph, block: u32, operand: u32) bool {
    var work: [128]Demand = undefined;
    work[0] = .{ .block = block, .id = operand };
    var count: usize = 1;
    var witnessed = false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const d = work[i];
        if (d.id == 0) return false;
        if (literal(code, d.id)) |k| {
            if (k == 0) return false;
            witnessed = true;
            continue;
        }
        if (d.block == 0) return false;
        const first = s.blocks[d.block].first;
        const slot = d.id -% first;
        if (slot >= s.locals + g.blocks[d.block].height) return false;
        var incoming = false;
        edges: for (g.blocks[d.block].incoming) |edge_index| {
            const e = g.edges[edge_index];
            if (!g.blocks[e.from].reachable) continue;
            incoming = true;
            const arg = s.argument(g, e, slot);
            if (arg == 0) return false;
            if (guarded(code, s, e, arg)) {
                witnessed = true;
                continue;
            }
            for (work[0..count]) |prior| {
                if (prior.block == e.from and prior.id == arg) continue :edges;
            }
            if (count == work.len) return false;
            work[count] = .{ .block = e.from, .id = arg };
            count += 1;
        }
        if (!incoming) return false;
    }
    return witnessed;
}

pub fn index(code: []const Inst, s: SSA, g: Graph) void {
    for (code, s.uses, 0..) |ins, *use, pc| switch (ins.op) {
        103...105, 121...123 => {
            const block = g.block_at[pc];
            if (g.blocks[block].reachable)
                use.nonzero_operand = proven(code, s, g, block, use.x);
        },
        else => {},
    };
}
