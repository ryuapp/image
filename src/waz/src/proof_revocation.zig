//! A saved cursor in a private global can outlive a call. Check the
//! transition from a pending value to the empty state over the linked
//! module. This proves single use per publication, not freshness of the
//! published value or the validity of any other handle.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const inference = @import("inference.zig");
const A = std.mem.Allocator;

pub const Consumption = struct {
    slot: u32,
    clear_instruction_index: usize,
};

// A successful publication must return through only tail forwarders.
// A trap between the cursor write and the clear would leave a reusable
// handle behind. Also reject earlier writes, including in called helpers.
pub fn terminal(funcs: anytype, effects: anytype, forwards: []const ?u32, bounded: []const bool, target: u32, cursor: u32) bool {
    var f = target;
    for (0..funcs.len) |_| {
        if (!bounded[f]) return false;
        if (forwards[f]) |next| {
            f = next;
            continue;
        }
        const code = (funcs[f].lowered orelse return false).code.items;
        if (code.len == 0) return false;
        const last = code[code.len - 1];
        if (last.op != 36 or last.arg != cursor) return false;
        for (code[0 .. code.len - 1]) |ins| {
            if (ins.op == 36 and ins.arg == cursor) return false;
            if (ins.op == 16 and effects[ins.arg].changes & inference.globalBit(cursor) != 0) return false;
        }
        return true;
    }
    return false;
}

// All reads except the consumed argument must feed only a branch. Do
// not allow any previously saved copy to escape into a local or memory.
// No unmodelled calls may reenter the instance during the transition.
fn confined(funcs: anytype, slot: u32, owner: usize, read: usize) bool {
    for (funcs, 0..) |d, f| {
        const code = (d.lowered orelse return false).code.items;
        for (code, 0..) |ins, pc| {
            if (ins.op != 35 or ins.aux != 0 or ins.arg != slot) continue;
            var next = pc + 1;
            if (f == owner and pc == read) continue;
            while (next < code.len and (code[next].op == 69 or code[next].op == 1)) next += 1;
            if (next == code.len or (code[next].op != 4 and code[next].op != 13)) return false;
        }
    }
    return true;
}

// Backward must analysis. Every incoming path must have tested the
// current definition, including paths through loop backedges.
fn nonzero(a: A, code: []const Inst, fx: anytype, effects: anytype, slot: u32, pc: usize) !bool {
    const cfg = fx.graph orelse return false;
    const s = fx.ssa orelse return false;
    const Point = struct { block: u32, stop: usize };
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = cfg.block_at[pc], .stop = pc }, {});
    var found = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        const p = work.keys()[i];
        const b = cfg.blocks[p.block];
        if (p.block == 0) return false;
        for (code[b.start..p.stop]) |ins| {
            if (ins.op == 36 and ins.arg == slot) return false;
            if (ins.op == 16 and effects[ins.arg].changes & inference.globalBit(slot) != 0) return false;
        }
        var incoming = false;
        for (b.incoming) |k| {
            const e = cfg.edges[k];
            const pred = cfg.blocks[e.from];
            if (!pred.reachable) continue;
            incoming = true;
            if (e.kind == .yes or e.kind == .no) {
                var cond = s.blocks[e.from].condition;
                var truth = e.kind == .yes;
                while (cond > pred.start and cond <= pred.end and code[cond - 1].op == 69) {
                    cond = s.uses[cond - 1].x;
                    truth = !truth;
                }
                if (truth and cond > pred.start and cond < pred.end) {
                    const read = code[cond - 1];
                    // confined() ensures the read flows straight into
                    // this condition with no intervening assignment.
                    if (read.op == 35 and read.aux == 0 and read.arg == slot) {
                        found = true;
                        continue;
                    }
                }
            }
            try work.put(a, .{ .block = e.from, .stop = pred.end }, {});
        }
        if (!incoming) return false;
    }
    return found;
}

pub fn consumption(a: A, funcs: anytype, effects: anytype, initial: anytype, forwards: []const ?u32, bounded: []const bool, f: usize, pc: usize, cursor: u32) !?Consumption {
    const code = funcs[f].lowered.?.code.items;
    const fx = effects[f];
    const cfg = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const block = cfg.blocks[cfg.block_at[pc]];
    const arg = s.uses[pc].x;
    if (arg <= block.start or arg != pc or code[pc].take != 1) return null;
    const get = code[arg - 1];
    if (get.op != 35 or get.aux != 0) return null;
    const slot = get.arg;
    if (slot == cursor or initial[slot].lo != 0 or initial[slot].hi != 0) return null;
    const target = code[pc].arg;
    if (effects[target].changes & inference.globalBit(slot) != 0) return null;
    if (!terminal(funcs, effects, forwards, bounded, target, cursor)) return null;
    if (!confined(funcs, slot, f, arg - 1) or !try nonzero(a, code, fx, effects, slot, pc)) return null;
    // No trap, call, exit or branch is allowed before the clear.
    for (pc + 1..block.end) |j| switch (code[j].op) {
        1, 32...34, 65 => {},
        36 => {
            const id = s.uses[j].x;
            if (code[j].arg != slot or id <= pc + 1 or id > j) return null;
            const v = code[id - 1];
            if (v.op != 65 or v.arg != 0) return null;
            return .{ .slot = slot, .clear_instruction_index = j };
        },
        else => return null,
    };
    return null;
}
