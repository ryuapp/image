//! Recover pointer origins through a mutable array of whole words.
//! Every call must initialize the read footprint. Every later definition
//! of a lane is either the initial sentinel or a cursor from this frame.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Context = @import("inference.zig").Context;
const Site = @import("proof_report.zig").Site;
const Need = @import("proof_cursor.zig").Need;
const Layout = @import("proof_layout.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const Tables = @This();

starts: []const usize,
pcs: []const usize,
sites: []const Site,
closed: bool,

// Compute once for all reads. Unsupported calls could bypass a fill or
// re-enter a reader with a different binding of the table's pointees.
pub fn direct(funcs: anytype) bool {
    for (funcs) |d| {
        if (d.host) return false;
        const body = d.lowered orelse return false;
        for (body.code.items) |op| if (op.op >= 17 and op.op <= 25) return false;
    }
    return true;
}

fn operand(t: Tables, f: usize, pc: usize, write: bool) ?*const Site {
    for (t.starts[f]..t.starts[f + 1]) |i| {
        if (t.pcs[i] == pc and t.sites[i].write == write) return &t.sites[i];
    }
    return null;
}

fn aligned(site: *const Site) bool {
    if (site.width_max != 4) return false;
    if (site.address_min == site.address_max) return (site.address_min +% site.offset) & 3 == 0;
    const bits = site.address_residues orelse return false;
    const allowed = std.math.rotr(u32, 0x11111111, site.offset & 3);
    return bits[0] | bits[1] != 0 and (bits[0] | bits[1]) & ~allowed == 0;
}

const Slots = struct {
    memory: u32,
    first: u32,
    end: u64,

    fn touches(range: Slots, site: *const Site) bool {
        return site.memory == range.memory and (site.status == .unproven or
            @import("proof_storage.zig").touches(site, range.first, range.end));
    }

    // The last overlapping write before the call must cover all cells.
    // Reentry, an intervening opaque effect or a partial fill ends the proof.
    fn sentinel(range: Slots, t: Tables, ctx: Context, code: []const Inst, f: usize, pc: usize) ?u32 {
        const fx = ctx.effects[f];
        const g = fx.graph orelse return null;
        const s = fx.ssa orelse return null;
        var at = pc;
        while (at > g.blocks[g.block_at[pc]].start) {
            at -= 1;
            const op = code[at];
            if (op.op == 16 and ctx.effects[op.arg].stores & @import("inference.zig").bit(range.memory) != 0) return null;
            if (!op.writesMemory() or op.arg != range.memory) continue;
            const w = t.operand(f, at, true) orelse return null;
            if (!range.touches(w)) continue;
            if (op.op != @import("opcode.zig").misc + 11 or w.status == .unproven or
                w.address_max > range.first or !w.exact_bulk or @as(u64, w.address_min) + w.width_max < range.end) return null;
            const value = s.uses[at].y;
            if (value == 0 or value > at) return null;
            const byte = code[value - 1];
            if (byte.op != 65) return null;
            return (byte.arg & 255) * 0x01010101;
        }
        return null;
    }
};

// The value from the fill must be impossible at the use. A comparison
// can also establish order with a separate induction variable.
fn guarded(s: SSA, g: Graph, code: []const Inst, n: Need, leader: ?u32, sentinel: u32, facts: []const @import("proof_dataflow.zig").Relative) bool {
    var block = n.block;
    var id = n.id;
    var other = leader;
    var fuel: usize = 256;
    var ordered = leader == null;
    var excluded = facts[id].low <= facts[id].high and (sentinel < facts[id].low or sentinel > facts[id].high);
    while (block != 0 and g.blocks[block].incoming.len == 1) {
        const edge = g.edges[g.blocks[block].incoming[0]];
        if (edge.from >= block) break;
        block = edge.from;
        id = s.edgeValue(g, edge, id) orelse break;
        if (other) |p| other = s.edgeValue(g, edge, p) orelse break;
        var buf: [8]SSA.Condition = undefined;
        for (s.conditions(g, code, edge, &buf) orelse &.{}) |c| {
            const op = code[c.id - 1].op;
            const u = s.uses[c.id - 1];
            if (u.x == 0 or u.y == 0) continue;
            if ((op == 71 and c.taken) or (op == 70 and !c.taken)) {
                for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |x, y| {
                    if (facts[y].low == sentinel and facts[y].high == sentinel and s.sameValue(g, block, id, x, &fuel)) excluded = true;
                }
                continue;
            }
            const cmp = @import("proof.zig").Guard.comparison(op, c.taken) orelse continue;
            const lo = if (cmp.reverse) u.y else u.x;
            const hi = if (cmp.reverse) u.x else u.y;
            if (s.sameValue(g, block, id, lo, &fuel)) {
                if (other) |p| if (s.sameValue(g, block, p, hi, &fuel)) {
                    ordered = true;
                };
                if (@as(u64, sentinel) + cmp.step > facts[hi].high) excluded = true;
            }
            if (@as(u64, facts[lo].low) + cmp.step > sentinel and s.sameValue(g, block, id, hi, &fuel)) excluded = true;
        }
        if (ordered and excluded) break;
    }
    return ordered and excluded;
}

// Return the SSA inputs of all possible stores. A definition in another
// activation may hold a different pointer even for the very same function.
pub fn sources(t: Tables, a: A, funcs: anytype, ctx: Context, layout: Layout, n: Need, leader: ?u32, out: *std.ArrayList(Need)) !bool {
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    const code = funcs[n.f].lowered.?.code.items;
    if (!t.closed or !layout.complete or ctx.old[n.f].external or n.id == 0) return false;
    var fuel: usize = 256;
    const src = try s.uniqueSource(a, g, .{ .block = n.block, .id = n.id }, &fuel) orelse return false;
    if (src.id == 0 or src.id > code.len or code[src.id - 1].op != 40) return false;
    const read = t.operand(n.f, src.id - 1, false) orelse return false;
    if (read.status == .unproven or read.imported_memory or !aligned(read)) return false;
    const first = @as(u64, read.address_min) + read.offset;
    const end = @as(u64, read.address_max) + read.offset + 4;
    if (first >= end or end > 1 << 32) return false;
    const slots = Slots{ .memory = read.memory, .first = @intCast(first), .end = end };
    const calls = layout.callers[n.f].items;
    if (calls.len == 0) return false;
    for (calls) |c| {
        const initial = slots.sentinel(t, ctx, funcs[c.caller].lowered.?.code.items, c.caller, c.pc) orelse return false;
        if (!guarded(s, g, code, n, leader, initial, ctx.relative.?[n.f])) return false;
    }
    var pending: std.array_hash_map.Auto(usize, void) = .empty;
    defer pending.deinit(a);
    var index: usize = 0;
    try pending.put(a, n.f, {});
    while (index < pending.count()) : (index += 1) {
        const f = pending.keys()[index];
        const body = (funcs[f].lowered orelse return false).code.items;
        const cfg = ctx.effects[f].graph orelse return false;
        for (body, 0..) |op, pc| {
            if (!cfg.blocks[cfg.block_at[pc]].reachable) continue;
            if (op.op == 16) {
                if (op.arg == n.f) return false;
                try pending.put(a, op.arg, {});
                continue;
            }
            if (!op.writesMemory() or op.arg != slots.memory) continue;
            const w = t.operand(f, pc, true) orelse return false;
            if (!slots.touches(w)) continue;
            if (f != n.f or op.op != 54 or w.status == .unproven or !aligned(w)) return false;
            try out.append(a, .{ .f = f, .block = g.block_at[pc], .id = s.uses[pc].y, .end = 0 });
        }
    }
    return out.items.len != 0;
}
