//! Preservation of a caller's live prefix on every normal return.
//! A restoration inside the callee still expires its own later allocations.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;

// A memory can have several independent cursors. Every one of them
// must preserve the incoming prefix before its rewind bit can be removed.
// Keep unknown effects for imported storage and uncovered memories.
pub fn refine(a: std.mem.Allocator, funcs: anytype, effects: anytype, cursors: []const u64, initial: anytype) !void {
    const restores = try a.alloc(?u32, effects.len);
    const stable = try a.alloc(bool, effects.len);
    const revoked = try a.alloc(u64, effects.len);
    @memset(revoked, 0);
    for (effects, restores) |fx, *target| target.* = fx.restores;
    var tracked: u64 = 0;
    for (cursors, initial, 0..) |mask, value, cursor| {
        if (mask == 0) continue;
        if (mask == std.math.maxInt(u64) or value.lo != value.hi) return;
        tracked |= mask;
        try prefixes(a, funcs, effects, restores, @intCast(cursor), stable);
        for (stable, revoked) |ok, *bits| {
            if (!ok) bits.* |= mask;
        }
    }
    for (effects, revoked) |*fx, bits| fx.rewinds &= ~tracked | bits;
}

// A mark is fresh if every reaching definition reads the same cursor
// and every intervening action preserves storage below that mark.
// The backward demand includes the SSA slot and the instruction cutoff:
// going around a loop can encounter the very restore being checked.
const Demand = struct { block: u32, end: u32, id: u32 };

pub fn fresh(a: std.mem.Allocator, code: []const Inst, fx: anytype, pc: usize, cursor: u32, preserves: []const bool, reads: ?*std.ArrayList(u32)) !bool {
    const s = fx.ssa orelse return false;
    const g = fx.graph orelse return false;
    var work: std.array_hash_map.Auto(Demand, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = g.block_at[pc], .end = @intCast(pc), .id = s.uses[pc].x }, {});
    var found = false;
    var i: usize = 0;
    next: while (i < work.count()) : (i += 1) {
        const d = work.keys()[i];
        if (d.id == 0) return false;
        var pos = d.end;
        while (pos > g.blocks[d.block].start) {
            pos -= 1;
            const ins = code[pos];
            if (d.id == pos + 1) {
                if (ins.op != 35 or ins.aux != 0 or ins.arg != cursor) return false;
                if (reads) |positions| {
                    if (std.mem.indexOfScalar(u32, positions.items, pos) == null) try positions.append(a, pos);
                }
                found = true;
                continue :next;
            }
            if (ins.op == 36 and ins.arg == cursor) return false;
            if (ins.op == 16 and !preserves[ins.arg]) return false;
        }
        if (d.block == 0 or d.id < s.blocks[d.block].first) return false;
        const slot = d.id - s.blocks[d.block].first;
        if (slot >= s.locals + g.blocks[d.block].height) return false;
        var reached = false;
        for (g.blocks[d.block].incoming) |k| {
            const edge = g.edges[k];
            const pred = g.blocks[edge.from];
            if (!pred.reachable) continue;
            try work.put(a, .{ .block = edge.from, .end = pred.end, .id = s.argument(g, edge, slot) }, {});
            reached = true;
        }
        if (!reached) return false;
    }
    return found;
}

// Greatest fixed point over *normal returns*. Induction on finite call
// trees allows a recursive child to allocate and unwind its own marks.
// Only an allocator, or a body checked in full, may preserve the prefix.
// A restore helper itself never preserves its caller's prefix.
pub fn prefixes(a: std.mem.Allocator, funcs: anytype, effects: anytype, restores: []const ?u32, cursor: u32, stable: []bool) !void {
    for (funcs, restores, stable) |d, target, *ok| ok.* = d.lowered != null and target != cursor;
    var changed = true;
    while (changed) {
        changed = false;
        for (funcs, effects, stable) |d, fx, *ok| {
            if (!ok.* or (fx.kind == .allocate and fx.global == cursor)) continue;
            const code = d.lowered.?.code.items;
            const g = fx.graph.?;
            for (code, 0..) |ins, pc| {
                if (!g.blocks[g.block_at[pc]].reachable) continue;
                if (ins.op == 16) {
                    if (stable[ins.arg]) continue;
                    if (restores[ins.arg] == cursor and try fresh(a, code, fx, pc, cursor, stable, null)) continue;
                } else if (ins.op != 36 or ins.arg != cursor) continue;
                ok.* = false;
                changed = true;
                break;
            }
        }
    }
}
