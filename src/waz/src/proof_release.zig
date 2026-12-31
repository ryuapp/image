//! Consumable checkpoints in a private global. A disarmed value above
//! the proven cursor ceiling cannot authorize another successful release.
//! A slot can serve several exits: account for all readers together.
const std = @import("std");
const A = std.mem.Allocator;
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const inference = @import("inference.zig");
const Context = inference.Context;
const Mark = @import("proof_mark.zig");

pub const Witness = struct {
    slot: u32,
    empty: u32,
    ceiling: u32,
    read: u32,
    clear: u32,
    retained: ?Retained = null,
    endpoint: Mark.Witness,
};

pub const Retained = struct {
    guard: u32,
    alignment_mask: u32,
};

const Body = struct {
    code: []const Inst,
    s: SSA,
    g: Graph,
    ctx: Context,
    cursor: u32,

    fn unchanged(b: Body, start: usize, end: usize, slot: u32) bool {
        for (b.code[start..end]) |ins| {
            if (ins.op == 36 and (ins.arg == b.cursor or ins.arg == slot)) return false;
            if (ins.op == 16 and b.ctx.effects[ins.arg].changes &
                (inference.globalBit(slot) | inference.globalBit(b.cursor)) != 0) return false;
        }
        return true;
    }

    fn constant(b: Body, id: u32) ?u32 {
        if (id == 0 or id > b.code.len or b.code[id - 1].op != 65) return null;
        return b.code[id - 1].arg;
    }

    fn checkpoint(b: Body, read: u32, clear: usize, endpoint: Mark.Witness) ?Witness {
        if (read == 0 or read > b.code.len or clear >= b.code.len) return null;
        const load = b.code[read - 1];
        if (load.op != 35 or load.aux != 0 or load.arg == b.cursor) return null;
        const slot = load.arg;
        const reset = b.code[clear];
        if (reset.op != 36 or reset.arg != slot or b.ctx.cursors[slot] != 0) return null;
        const empty = b.constant(b.s.uses[clear].x) orelse return null;
        const init = b.ctx.initial[slot];
        const ceiling = b.ctx.globals[b.cursor].hi;
        if (init.lo != empty or init.hi != empty or empty <= ceiling) return null;
        return .{ .slot = slot, .empty = empty, .ceiling = ceiling, .read = read - 1, .clear = @intCast(clear), .endpoint = endpoint };
    }

    // The normal edge of a rejecting predicate establishes
    // saved <= start <= start + length <= cursor. Only the saved
    // value or the checked start can supply the final base.
    fn gate(b: Body, edge: Graph.Edge, ptr: u32, len: u32, endpoint: Mark.Witness) ?Witness {
        const pred = b.g.blocks[edge.from];
        const next = b.g.blocks[edge.to];
        if (next.end - next.start < 2 or b.code[next.start].op != 65) return null;
        var buf: [32]SSA.Condition = undefined;
        const terms = b.s.conditions(b.g, b.code, edge, &buf) orelse return null;
        for (terms) |check| {
            const op = b.code[check.id - 1];
            if (!check.taken or op.op != 16 or b.ctx.effects[op.arg].kind != .fits) continue;
            const args = b.s.uses[check.id - 1].args;
            if (args.len != 3 or args[0] == 0 or args[1] != len or args[2] <= pred.start or args[2] > pred.end) continue;
            const top = b.code[args[2] - 1];
            if (top.op != 35 or top.aux != 0 or top.arg != b.cursor) continue;
            for (terms) |term| {
                const cmp = @import("proof.zig").Guard.comparison(b.code[term.id - 1].op, term.taken) orelse continue;
                const u = b.s.uses[term.id - 1];
                const read = if (cmp.reverse) u.y else u.x;
                const upper = if (cmp.reverse) u.x else u.y;
                if (upper != args[0] or read <= pred.start or read > pred.end) continue;
                if (ptr != upper and ptr != read) continue;
                var w = b.checkpoint(read, next.start + 1, endpoint) orelse continue;
                if (!b.unchanged(@min(read, args[2]), pred.end, w.slot)) continue;
                w.retained = .{ .guard = b.s.blocks[edge.from].condition - 1, .alignment_mask = 0 };
                return w;
            }
        }
        return null;
    }

    const End = struct { ptr: u32, len: u32, mask: u32 };
    fn sum(b: Body, id: u32) ?End {
        var value = id;
        var mask: u32 = 0;
        if (b.code[id - 1].op == 113) {
            const aligned = b.s.uses[id - 1];
            mask = ~(b.constant(aligned.y) orelse return null);
            if (mask & (mask +% 1) != 0 or b.ctx.globals[b.cursor].hi > std.math.maxInt(u32) - mask) return null;
            if (aligned.x == 0 or aligned.x > b.code.len or b.code[aligned.x - 1].op != 106) return null;
            const padded = b.s.uses[aligned.x - 1];
            if (b.constant(padded.y) != mask) return null;
            value = padded.x;
        }
        if (value == 0 or value > b.code.len or b.code[value - 1].op != 106) return null;
        const add = b.s.uses[value - 1];
        if (add.x == 0 or add.y == 0) return null;
        return .{ .ptr = add.x, .len = add.y, .mask = mask };
    }

    fn retained(b: Body, a: A, pc: usize, end: End, endpoint: Mark.Witness) !?Witness {
        const Point = struct { block: u32, ptr: u32, len: u32 };
        var work: std.array_hash_map.Auto(Point, void) = .empty;
        defer work.deinit(a);
        try work.put(a, .{ .block = b.g.block_at[pc], .ptr = end.ptr, .len = end.len }, {});
        var gate_hit: ?Witness = null;
        var i: usize = 0;
        while (i < work.count()) : (i += 1) {
            if (i >= 4096) return null;
            const p = work.keys()[i];
            const block = b.g.blocks[p.block];
            var any = false;
            for (block.incoming) |k| {
                const e = b.g.edges[k];
                if (!b.g.blocks[e.from].reachable) continue;
                if (e.from >= p.block) return null;
                any = true;
                const x = b.s.edgeValue(b.g, e, p.ptr) orelse return null;
                const y = b.s.edgeValue(b.g, e, p.len) orelse return null;
                if (b.gate(e, x, y, endpoint)) |w| {
                    if (gate_hit) |old| if (old.read != w.read or old.clear != w.clear) return null;
                    gate_hit = w;
                } else try work.put(a, .{ .block = e.from, .ptr = x, .len = y }, {});
            }
            if (!any) return null;
        }
        var w = gate_hit orelse return null;
        w.retained.?.alignment_mask = end.mask;
        // The same captured checkpoint must reach every alternative.
        for (work.keys()) |p| {
            const block = b.g.blocks[p.block];
            const start = if (b.g.block_at[w.clear] == p.block) w.clear + 1 else block.start;
            const stop = if (p.block == b.g.block_at[pc]) pc else block.end;
            if (start > stop or !b.unchanged(start, stop, w.slot)) return null;
        }
        return w;
    }
};

pub fn candidate(a: A, out: A, funcs: anytype, ctx: Context, f: usize, pc: usize, cursor: u32) !?Witness {
    const fx = ctx.effects[f];
    const b = Body{ .code = funcs[f].lowered.?.code.items, .s = fx.ssa orelse return null, .g = fx.graph orelse return null, .ctx = ctx, .cursor = cursor };
    if (b.g.cyclic) return null;
    const block = b.g.blocks[b.g.block_at[pc]];
    const id = b.s.uses[pc].x;
    if (id <= block.start or id > pc) return null;
    const endpoint = try Mark.prove(a, out, funcs, ctx.effects, ctx.initial, ctx.cursors, f, pc, &.{id - 1}) orelse return null;
    if (id == pc and b.code[id - 1].op == 35 and pc + 2 < block.end and b.code[pc + 1].op == 65 and
        ctx.effects[b.code[pc].arg].changes & inference.globalBit(b.code[id - 1].arg) == 0)
    {
        if (b.checkpoint(id, pc + 2, endpoint)) |w| return w;
    }
    return b.retained(a, pc, b.sum(id) orelse return null, endpoint);
}

// A successful checked release must disarm its authorization before
// control can escape. Do not allow a second reader, even in a different
// function, to retain an unchecked copy of the same publication.
fn closed(funcs: anytype, events: anytype, w: Witness) bool {
    for (funcs, 0..) |d, f| {
        const code = (d.lowered orelse return false).code.items;
        for (code, 0..) |op, pc| {
            if (op.op != 35 or op.aux != 0 or op.arg != w.slot) continue;
            var found = false;
            for (events) |ev| {
                const other = ev.slot_consumption orelse continue;
                if (ev.function_index != f or other.read != pc or other.slot != w.slot) continue;
                if (found) return false;
                found = true;
            }
            if (!found) return false;
        }
    }
    return true;
}

pub fn finish(funcs: anytype, ctx: Context, events: anytype, forwards: []const ?u32) void {
    for (events) |*ev| {
        if (ev.slot_consumption) |w| {
            if (closed(funcs, events, w)) continue;
            // Reject the whole family together. Removing one of two
            // claims must not make the other appear unique.
            for (events) |*other| {
                const claim = other.slot_consumption orelse continue;
                if (claim.slot == w.slot) other.slot_consumption = null;
            }
        }
    }
    // A private forwarding edge always publishes its unique parameter
    // exactly once on normal return. Require certificates at *every*
    // invocation, without assuming a recursive cycle proves itself.
    while (true) {
        var changed = false;
        next: for (events) |*ev| {
            if (ev.singleUse() or !ev.nonincreasing) continue;
            const f = ev.function_index;
            if (ctx.old[f].external or forwards[f] == null) continue;
            var n: usize = 0;
            for (funcs, 0..) |d, j| {
                const body = d.lowered orelse continue :next;
                for (body.code.items, 0..) |op, pc| {
                    if (op.op != 16 or op.arg != f) continue;
                    for (events) |caller| {
                        if (caller.function_index != j or caller.instruction_index != pc) continue;
                        if (caller.cursor != ev.cursor or caller.forwarded_by != op.arg or !caller.singleUse()) continue :next;
                        n += 1;
                        break;
                    } else continue :next;
                }
            }
            if (n == 0) continue;
            ev.certified_callers = n;
            changed = true;
        }
        if (!changed) break;
    }
}
