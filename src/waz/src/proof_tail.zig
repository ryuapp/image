//! Prove the geometry of a same-memory suffix move at a checked rewind.
//! This is a statement about the copied bytes, not identities of objects
//! inside them or uses of old pointers after the move.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const inference = @import("inference.zig");
const SSA = @import("ssa_ir.zig");

pub const Move = struct {
    memory: u32,
    copy_instruction_index: usize,

    // The checked copy proves that old_top - displacement is the
    // mathematical end of the destination. Require a new cursor read
    // after that copy, with an independently computed displacement.
    // No incoming or loop-carried mark can supply the left operand.
    pub fn snapshot(move: Move, code: []const Inst, s: SSA, pc: usize, cursor: u32) ?u32 {
        const value = s.uses[pc].x;
        if (value <= move.copy_instruction_index + 1 or value > pc or code[value - 1].op != 107) return null;
        const operands = s.uses[value - 1];
        const top = operands.x;
        if (top <= move.copy_instruction_index + 1 or top >= value) return null;
        const read = code[top - 1];
        if (read.op != 35 or read.aux != 0 or read.arg != cursor) return null;
        // A block parameter is already defined at block entry. Reject
        // opaque tuple results as well as data computed after the read.
        if (operands.y == 0 or (operands.y >= top and operands.y < s.phi_start)) return null;
        return top - 1;
    }
};

const minus_one = std.math.maxInt(u32);

// Only merge reads in the suffix where the private cursor cannot change.
// Use a real SSA value rather than inventing a function-invariant global.
fn canonical(form: Address, code: []const Inst, first: usize, anchor: usize) Address.Error!Address {
    var result = Address{ .bias = form.bias };
    for (form.terms[0..form.len]) |term| {
        var id = term.id;
        if (id > first and id <= code.len) {
            const ins = code[id - 1];
            if (ins.op == 35 and ins.aux == 0 and ins.arg == code[anchor].arg)
                id = @intCast(anchor + 1);
        }
        try result.insert(id, term.scale);
    }
    return result;
}

fn difference(code: []const Inst, s: SSA, start: u32, len: u32, end: u32, first: usize, anchor: usize) Address.Error!Address {
    var d = try Address.init(code, s, start, 0);
    try d.add(code, s, len, 1);
    try d.add(code, s, end, minus_one);
    return canonical(d, code, first, anchor);
}

pub fn recognize(code: []const Inst, fx: anytype, effects: anytype, memories: anytype, pc: usize, cursor: u32, binding: u64) ?Move {
    const g = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const block = g.block_at[pc];
    if (!g.summarize or memories.len > @bitSizeOf(u64)) return null;
    if (effects[code[pc].arg].stores & binding != 0) return null;
    var copy: ?usize = null;
    var anchor: ?usize = null;
    var first = pc;
    while (first > g.blocks[block].start) {
        const pos = first - 1;
        const ins = code[pos];
        if (ins.op == 36 and ins.arg == cursor) break;
        if (ins.op == 16) {
            const call = effects[ins.arg];
            if (call.changes & inference.globalBit(cursor) != 0) break;
            if (copy == null and call.stores & binding != 0) return null;
        }
        if (copy == null and ins.writesMemory() and binding & inference.bit(ins.arg) != 0) {
            if (ins.op != @import("opcode.zig").misc + 10 or ins.arg != ins.aux) return null;
            if (binding != inference.bit(ins.arg) or memories[ins.arg].host) return null;
            // On normal execution the copy bounds both mathematical sums.
            // Exclude a memory whose one-past address can wrap to zero.
            if ((memories[ins.arg].hi orelse 65536) >= 65536) return null;
            copy = pos;
        }
        if (ins.op == 35 and ins.aux == 0 and ins.arg == cursor) anchor = pos;
        first = pos;
    }
    const at = copy orelse return null;
    const read = anchor orelse return null;
    const operands = s.uses[at];
    const src = difference(code, s, operands.y, operands.z, @intCast(read + 1), first, read) catch return null;
    const dst = difference(code, s, operands.x, operands.z, s.uses[pc].x, first, read) catch return null;
    // Keep the two equations correlated through joins and loop backedges.
    // The checked end <= old end then also proves dst <= src.
    var trace: Address.Trace(2) = .{};
    trace.start(block, .{ src, dst });
    var fuel: usize = 1024;
    var reached = false;
    while (trace.next(code, s, g, &fuel) catch return null) |pair| {
        for (pair) |d| if (d.bias != 0 or d.len != 0) return null;
        reached = true;
    }
    if (!reached) return null;
    return .{ .memory = code[at].arg, .copy_instruction_index = at };
}
