//! Backward byte demands over block-argument SSA. A demand includes the
//! last byte (exclusive) needed from the current pointer, not the size
//! of the linear memory. Nothing here grants a lifetime to an address.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const A = std.mem.Allocator;
const Cursor = @This();
const Replay = @import("proof_scalar_slice.zig");
const Phase = @import("proof_residues.zig").Phase;

pub const Need = struct {
    f: usize,
    block: u32,
    id: u32,
    end: u32,
    // Signed minimum pointer displacement. The range width is included
    // in end, separately from this minimum. Keep the memarg out of the
    // displacement: it cannot compensate for an underflowing pointer.
    displacement: i64 = 0,
    // Optional lower byte demand. A forward induction may only increase
    // this displacement, so its entry value remains a lower bound.
    start: ?u32 = null,
    phase: Phase = .{},
    // Absolute demands carry a use point. Integer displacements have no
    // lifetime and leave this null. Keep distinct uses in the work key.
    until: ?usize = null,
    // A return edge binds this frame's parameters. Parent bindings are
    // shared between the return trace and the saved-global trace.
    caller: ?Replay.Call = null,

    // Resolve the accumulated interval only at an allocation or view.
    // A demand crossing either end of the unsigned address domain fails.
    pub fn resolved(n: Need) ?Need {
        const low = std.math.cast(u32, n.displacement) orelse return null;
        var result = n;
        result.displacement = 0;
        result.end = std.math.add(u32, n.end, low) catch return null;
        if (n.start) |start| result.start = std.math.add(u32, start, low) catch return null;
        return result;
    }

    pub fn shifted(n: Need, low: u32, high: u32, phase: Phase, subtract: bool) ?Need {
        if (high < low) return null;
        var out = n;
        out.end = std.math.add(u32, out.end, high - low) catch return null;
        const delta = if (subtract) -@as(i64, high) else @as(i64, low);
        out.displacement = std.math.add(i64, out.displacement, delta) catch return null;
        if (n.start != null)
            out.phase = n.phase.add(if (subtract) .{ .bits = phase.bits, .residue = 0 -% phase.residue } else phase);
        return out;
    }

    pub fn at(n: Need, id: u32) Need {
        var next_need = n;
        next_need.id = id;
        return next_need;
    }
};

a: A,
replay: Replay,
invocations: *@import("proof_invocations.zig").Cache,
seen: std.array_hash_map.Auto(Need, void) = .empty,
pos: usize = 0,
spans: std.ArrayList(Span) = .empty,
cycle: std.array_hash_map.Auto(u32, void) = .empty,
slots: std.array_hash_map.Auto(Slot, void) = .empty,
slot_fuel: usize = 0,
parents: std.AutoHashMapUnmanaged(Replay.Call, *const Replay.Call) = .empty,
frames: std.ArrayList(*Replay.Call) = .empty,
const Slot = struct { f: usize, block: u32, end: usize, caller: ?Replay.Call };
const Span = struct { f: usize, start: usize, end: usize };

pub fn reset(q: *Cursor) void {
    q.seen.clearRetainingCapacity();
    q.parents.clearRetainingCapacity();
    q.spans.clearRetainingCapacity();
    q.pos = 0;
    q.replay.fuel = 2048;
    q.slot_fuel = 8192;
}

// Intern complete continuations, not just the returning instruction.
// The worklist compares frame pointers by identity, so two paths that
// rejoin at the same invocation must use the same parent. At a recursive
// edge widen to every outer caller instead of assuming one activation.
fn enter(q: *Cursor, f: usize, pc: usize, caller: ?Replay.Call) !Replay.Call {
    var frame = Replay.Call{ .caller = f, .pc = pc, .parent = null };
    const parent = caller orelse return frame;
    var it: ?Replay.Call = parent;
    while (it) |p| {
        if (p.caller == f and p.pc == pc) return frame;
        it = if (p.parent) |outer| outer.* else null;
    }
    const index = q.parents.count();
    const result = try q.parents.getOrPut(q.a, parent);
    if (!result.found_existing) {
        if (index == q.frames.items.len) try q.frames.append(q.a, try q.a.create(Replay.Call));
        const storage = q.frames.items[index];
        storage.* = parent;
        result.value_ptr.* = storage;
    }
    frame.parent = result.value_ptr.*;
    return frame;
}

pub fn push(q: *Cursor, n: Need) !void {
    try q.seen.put(q.a, n, {});
}

pub fn next(q: *Cursor) ?Need {
    if (q.pos == q.seen.count()) return null;
    const n = q.seen.keys()[q.pos];
    q.pos += 1;
    return n;
}

pub fn segment(q: *Cursor, ctx: Context, n: Need, start: usize) !bool {
    const end = n.until orelse return true;
    const block = ctx.effects[n.f].graph.?.blocks[n.block];
    if (start < block.start or start > end or end > block.end) return false;
    if (start != end) try q.spans.append(q.a, .{ .f = n.f, .start = start, .end = end });
    return true;
}

// A numeric induction summary says nothing about memory effects.
// Include every path returning to the header, even for zero travel.
fn lap(q: *Cursor, ctx: Context, n: Need, tail: u32) !bool {
    const cfg = ctx.effects[n.f].graph.?;
    q.cycle.clearRetainingCapacity();
    try q.cycle.put(q.a, tail, {});
    var i: usize = 0;
    while (i < q.cycle.count()) : (i += 1) {
        const id = q.cycle.keys()[i];
        const b = cfg.blocks[id];
        if (q.spans.items.len >= 4096) return false;
        try q.spans.append(q.a, .{ .f = n.f, .start = b.start, .end = b.end });
        if (id == n.block) continue;
        if (id == 0) return false;
        for (b.incoming) |k| {
            const from = cfg.edges[k].from;
            if (cfg.blocks[from].reachable) try q.cycle.put(q.a, from, {});
        }
    }
    return q.cycle.contains(n.block);
}

// The call's result is defined *after* its effects. Follow all normal
// returns to account for those effects inside the callee, and resume
// immediately before the invocation when following a parameter.
fn returned(q: *Cursor, funcs: anytype, ctx: Context, n: Need, call: Inst, producer: @import("ssa_ir.zig").Definition) !bool {
    if (!try q.segment(ctx, n, producer.pc + 1)) return false;
    const callee = ctx.effects[call.arg];
    const cfg = callee.graph orelse return false;
    const body = callee.ssa orelse return false;
    const feasible = try q.invocations.reachable(funcs, call.arg, n.f, producer.pc);
    var any = false;
    for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
        if (feasible) |edges| if (!edges[k]) continue;
        const edge = cfg.edges[k];
        const block = cfg.blocks[edge.from];
        if (!block.reachable) continue;
        const result = body.returnValue(edge, call.give, producer.index) orelse return false;
        try q.push(.{
            .f = call.arg,
            .block = edge.from,
            .id = result,
            .end = n.end,
            .start = n.start,
            .phase = n.phase,
            .displacement = n.displacement,
            .until = if (n.until != null) block.end else null,
            .caller = try q.enter(n.f, producer.pc, n.caller),
        });
        any = true;
    }
    return any;
}

// Only an induction summary covering every back edge may replace the
// back edges. Charge its complete travel exactly once at loop entry.
// Without one, a stationary cycle can still close by identical demand.
fn incoming(q: *Cursor, funcs: anytype, ctx: Context, n: Need, slot: u32) !bool {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const travel = if (ctx.relative) |facts| facts[n.f][n.id].boundedTravel() else null;
    var translated = n;
    if (travel) |d| {
        // A demand is [displacement + start, displacement + end).
        // Moving its origin back must leave its old upper endpoint intact.
        translated.displacement = std.math.sub(i64, n.displacement, d.back) catch return false;
        translated.end = std.math.add(u32, n.end, d.back) catch return false;
        translated.end = std.math.add(u32, translated.end, d.ahead) catch return false;
        translated.phase = n.phase.add(.{ .bits = ctx.relative.?[n.f][n.id].travel_bits });
    }
    const feasible = if (n.caller) |c| try q.invocations.reachable(funcs, n.f, c.caller, c.pc) else null;
    var entry = false;
    for (cfg.blocks[n.block].incoming) |k| {
        if (feasible) |edges| if (!edges[k]) continue;
        const edge = cfg.edges[k];
        if (!cfg.blocks[edge.from].reachable) continue;
        if (edge.from < n.block) entry = true else if (travel != null) {
            if (n.until != null and !try q.lap(ctx, n, edge.from)) return false;
            continue;
        }
        var source = translated.at(s.argument(cfg, edge, slot));
        source.block = edge.from;
        source.until = if (n.until != null) cfg.blocks[edge.from].end else null;
        try q.push(source);
    }
    return entry;
}

// A global.get is a snapshot. Find the last global.set on each path
// before that read. Carry every intervening span back to the lifetime
// checker, including calls, loop backedges and the tail of each setter.
// An initializer observed at an external entry has no allocation proof.
fn snapshot(q: *Cursor, funcs: anytype, ctx: Context, layout: Layout, n: Need, pc: usize, slot: u32) !bool {
    if (n.until == null or !try q.segment(ctx, n, pc)) return false;
    const bit = @import("inference.zig").globalBit(slot);
    q.slots.clearRetainingCapacity();
    try q.slots.put(q.a, .{ .f = n.f, .block = n.block, .end = pc, .caller = n.caller }, {});
    var i: usize = 0;
    var found = false;
    scan: while (i < q.slots.count()) : (i += 1) {
        if (q.slots.count() > 512 or q.spans.items.len >= 4096) return false;
        const point = q.slots.keys()[i];
        const fx = ctx.effects[point.f];
        const cfg = fx.graph orelse return false;
        const s = fx.ssa orelse return false;
        const code = funcs[point.f].lowered.?.code.items;
        const b = cfg.blocks[point.block];
        var use = Need{ .f = point.f, .block = point.block, .id = 0, .end = n.end, .displacement = n.displacement, .start = n.start, .phase = n.phase, .until = point.end, .caller = point.caller };
        var pos = point.end;
        while (pos > b.start) {
            if (q.slot_fuel == 0) return false;
            q.slot_fuel -= 1;
            pos -= 1;
            const op = code[pos];
            if (op.op == 36) {
                if (op.arg != slot) {
                    if (ctx.aliases[op.arg] & bit != 0) return false;
                    continue;
                }
                // Leave the publication itself in the interval: a store
                // to the arena cursor must still invalidate old demands.
                if (!try q.segment(ctx, use, pos)) return false;
                use.id = s.uses[pos].x;
                use.until = pos;
                if (use.id == 0) return false;
                try q.push(use);
                found = true;
                continue :scan;
            }
            if (op.op != 16 or ctx.effects[op.arg].changes & bit == 0) continue;
            if (!try q.segment(ctx, use, pos + 1)) return false;
            const callee = ctx.effects[op.arg].graph orelse return false;
            const feasible = try q.invocations.reachable(funcs, op.arg, point.f, pos);
            var returned_normally = false;
            for (callee.blocks[callee.blocks.len - 1].incoming) |k| {
                if (feasible) |edges| if (!edges[k]) continue;
                const from = callee.edges[k].from;
                const tail = callee.blocks[from];
                if (!tail.reachable) continue;
                try q.slots.put(q.a, .{
                    .f = op.arg,
                    .block = from,
                    .end = tail.end,
                    .caller = try q.enter(point.f, pos, point.caller),
                }, {});
                returned_normally = true;
            }
            if (!returned_normally) return false;
            continue :scan;
        }
        if (!try q.segment(ctx, use, b.start)) return false;
        if (point.block == 0) {
            if (b.incoming.len != 0) return false;
            if (point.caller) |call| {
                const outer = ctx.effects[call.caller].graph orelse return false;
                try q.slots.put(q.a, .{
                    .f = call.caller,
                    .block = outer.block_at[call.pc],
                    .end = call.pc,
                    .caller = if (call.parent) |parent| parent.* else null,
                }, {});
            } else {
                if (!layout.complete or ctx.old[point.f].external or layout.callers[point.f].items.len == 0) return false;
                for (layout.callers[point.f].items) |call| {
                    const outer = ctx.effects[call.caller].graph orelse return false;
                    try q.slots.put(q.a, .{ .f = call.caller, .block = outer.block_at[call.pc], .end = call.pc, .caller = null }, {});
                }
            }
        } else {
            const feasible = if (point.caller) |c| try q.invocations.reachable(funcs, point.f, c.caller, c.pc) else null;
            var incoming_edge = false;
            for (b.incoming) |k| {
                if (feasible) |edges| if (!edges[k]) continue;
                const from = cfg.edges[k].from;
                const pred = cfg.blocks[from];
                if (!pred.reachable) continue;
                try q.slots.put(q.a, .{ .f = point.f, .block = from, .end = pred.end, .caller = point.caller }, {});
                incoming_edge = true;
            }
            if (!incoming_edge) return false;
        }
    }
    return found;
}

pub fn forward(q: *Cursor, funcs: anytype, ctx: Context, layout: Layout, n: Need) !bool {
    const f = n.f;
    const fx = ctx.effects[f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const code = funcs[f].lowered.?.code.items;
    if (n.id >= s.phi_start) {
        // A numeric displacement can bypass unchanged copies. A pointer
        // with a lifetime obligation still traverses every intervening use.
        if (n.until == null and n.block != 0) if (s.parameter(n.id)) |root| {
            var entry = n.at(root);
            entry.block = 0;
            try q.push(entry);
            return true;
        };
        if (!try q.segment(ctx, n, cfg.blocks[n.block].start)) return false;
        const slot = std.math.sub(u32, n.id, s.blocks[n.block].first) catch return false;
        if (slot >= s.locals + cfg.blocks[n.block].height) return false;
        if (n.block != 0) return q.incoming(funcs, ctx, n, slot);
        if (n.caller) |call| {
            if (cfg.blocks[0].incoming.len != 0) return false;
            const outer = ctx.effects[call.caller];
            const args = outer.ssa.?.uses[call.pc].args;
            if (slot >= args.len) return false;
            try q.push(.{ .f = call.caller, .block = outer.graph.?.block_at[call.pc], .id = args[slot], .end = n.end, .displacement = n.displacement, .start = n.start, .phase = n.phase, .until = if (n.until != null) call.pc else null, .caller = if (call.parent) |parent| parent.* else null });
            return true;
        }
        // A demand may cross all incoming calls. For absolute addresses the
        // consumer must also validate the epochs of all traversed bodies.
        if (ctx.old[f].external or !layout.complete or slot >= funcs[f].params.len or
            cfg.blocks[0].incoming.len != 0 or layout.callers[f].items.len == 0) return false;
        for (layout.callers[f].items) |call| {
            const outer = ctx.effects[call.caller];
            const args = outer.ssa.?.uses[call.pc].args;
            if (slot >= args.len) return false;
            try q.push(.{ .f = call.caller, .block = outer.graph.?.block_at[call.pc], .id = args[slot], .end = n.end, .displacement = n.displacement, .start = n.start, .phase = n.phase, .until = if (n.until != null) call.pc else null });
        }
        return true;
    }
    const producer = s.definition(code, n.id) orelse return false;
    const op = code[producer.pc];
    const u = s.uses[producer.pc];
    switch (op.op) {
        16 => return q.returned(funcs, ctx, n, op, producer),
        35 => return if (op.aux == 0) q.snapshot(funcs, ctx, layout, n, producer.pc, op.arg) else false,
        27 => for ([_]u32{ u.x, u.y }) |id| try q.push(n.at(id)),
        106, 107 => {
            const facts = (ctx.relative orelse return false)[f];
            // Prefer an explicitly typed base. Otherwise try the narrower
            // unsigned displacement. The base must still reach a typed
            // definition on all paths, regardless of the choice here.
            var best: ?Need = null;
            for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, term| {
                if (op.op == 107 and base != u.x) continue;
                if (base == 0 or term == 0 or term >= facts.len) continue;
                if (typedOperand(funcs, ctx, n, term, 8)) continue;
                // A scaled index can be wider than the source address.
                // Neither multiplication nor shift preserves an allocation
                // identity, so do not choose either as the pointer root.
                if (base <= code.len) switch (code[base - 1].op) {
                    65 => if (!tagged(code[base - 1])) continue,
                    108, 116 => continue,
                    else => {},
                };
                var low = facts[term].low;
                var high = facts[term].high;
                if (term <= code.len and code[term - 1].op == 65) {
                    low = code[term - 1].arg;
                    high = low;
                } else if (n.caller) |call| {
                    const bound = q.replay.scalar(funcs, f, n.block, term, &call, 24);
                    low = bound.lo;
                    high = bound.hi;
                }
                const phase = if (low == high) Phase.fixed(low) else Phase.of(code, s, fx.residues, term);
                const next_need = n.at(base).shifted(low, high, phase, op.op == 107) orelse continue;
                if (best == null or next_need.displacement + next_need.end < best.?.displacement + best.?.end)
                    best = next_need;
            }
            try q.push(best orelse return false);
        },
        else => return false,
    }
    return true;
}

fn tagged(i: Inst) bool {
    return i.relative != null or i.object != null;
}

// A typed offset can be numerically smaller than its index, even zero.
// Keep it on the base side across argument copies and constant additions.
// This only guides the search. The ordinary walk must still prove every
// incoming definition and every displacement.
fn typedOperand(funcs: anytype, ctx: Context, n: Need, id: u32, depth: u8) bool {
    if (id == 0 or depth == 0) return false;
    const code = funcs[n.f].lowered.?.code.items;
    const s = ctx.effects[n.f].ssa orelse return false;
    if (id <= code.len) {
        const op = code[id - 1];
        if (op.op == 65) return tagged(op);
        if (op.op != 106) return false;
        const u = s.uses[id - 1];
        return typedOperand(funcs, ctx, n, u.x, depth - 1) or typedOperand(funcs, ctx, n, u.y, depth - 1);
    }
    const call = n.caller orelse return false;
    const root = s.parameter(id) orelse return false;
    const slot = root - s.phi_start;
    const args = ctx.effects[call.caller].ssa.?.uses[call.pc].args;
    if (slot >= args.len) return false;
    var parent = n;
    parent.f = call.caller;
    parent.caller = if (call.parent) |p| p.* else null;
    return typedOperand(funcs, ctx, parent, args[slot], depth - 1);
}
