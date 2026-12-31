//! Prove unsigned non-increase relative to a global invariant, not to
//! the last write. Every feasible predecessor has to supply a witness.
//! Block parameters are transported in pairs so x - min(x, y) cannot
//! acquire a subtractand from a different predecessor or loop iteration.
const std = @import("std");
const Context = @import("inference.zig").Context;
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");

fn boundedBy(funcs: anytype, ctx: Context, code: []const Inst, s: SSA, id: u32, bound: u32) bool {
    if (id == 0 or bound == 0 or id > code.len) return false;
    const u = s.uses[id - 1];
    if (code[id - 1].op == 113) return u.x == bound or u.y == bound;
    const pair = @import("proof_minimum.zig").operands(funcs, ctx, code, s, id) orelse return false;
    return pair[0] == bound or pair[1] == bound;
}
const Guard = struct {
    slot: u32,
    truth: bool,

    fn stable(g: Guard, ctx: Context, code: []const Inst) bool {
        const mask = @import("inference.zig").globalBit(g.slot);
        for (code) |ins| {
            if (ins.op == 36 and ctx.aliases[ins.arg] & mask != 0) return false;
            if (ins.op == 16 and ctx.effects[ins.arg].changes & mask != 0) return false;
        }
        return true;
    }

    fn edge(ctx: Context, code: []const Inst, cfg: Graph, s: SSA, e: Graph.Edge) ?Guard {
        if (e.kind != .yes and e.kind != .no) return null;
        const b = cfg.blocks[e.from];
        var truth = e.kind == .yes;
        var id = s.blocks[e.from].condition;
        while (id > b.start and id <= b.end) {
            const ins = code[id - 1];
            if (ins.op == 35 and ins.aux == 0) {
                const fact = Guard{ .slot = ins.arg, .truth = truth };
                return if (fact.stable(ctx, code[id..b.end])) fact else null;
            }
            if (ins.op != 69) break;
            truth = !truth;
            id = s.uses[id - 1].x;
        }
        return null;
    }
};

const Point = struct {
    block: u32,
    end: usize,
    value: u32,
    sub: ?u32 = null,
    guard: ?Guard = null,
};

fn incoming(cfg: Graph, s: SSA, e: Graph.Edge, id: u32) u32 {
    const slot = id -% s.blocks[e.to].first;
    if (slot >= s.locals + cfg.blocks[e.to].height) return 0;
    return s.argument(cfg, e, slot);
}

fn preserves(a: std.mem.Allocator, funcs: anytype, ctx: Context, code: []const Inst, cfg: Graph, s: SSA, pc: usize) !bool {
    const slot = code[pc].arg;
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = cfg.block_at[pc], .end = pc, .value = s.uses[pc].x }, {});
    var witness = false;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        if (work.count() > 1024) return false;
        var p = work.keys()[i];
        const b = cfg.blocks[p.block];
        while (p.value != 0) {
            if (p.sub) |sub| {
                if (p.value == sub) {
                    witness = true;
                    continue :paths;
                }
                if (!boundedBy(funcs, ctx, code, s, sub, p.value)) break;
                p.sub = null;
            }
            if (p.value <= b.start or p.value > p.end) break;
            const ins = code[p.value - 1];
            if (ins.op == 35 and ins.aux == 0 and ins.arg == slot) {
                witness = true;
                continue :paths;
            }
            if (ins.op != 107) break;
            const u = s.uses[p.value - 1];
            p.value = u.x;
            p.sub = u.y;
        }
        // Even an opaque definition can be outside the feasible path.
        // Reaching entry without a witness always rejects that path.
        if (p.block == 0 or b.incoming.len == 0) return false;
        if (p.guard) |g| {
            if (!g.stable(ctx, code[b.start..p.end])) p.guard = null;
        }
        for (b.incoming) |k| {
            const e = cfg.edges[k];
            const pred = cfg.blocks[e.from];
            if (!pred.reachable) continue;
            var guard = p.guard;
            if (Guard.edge(ctx, code, cfg, s, e)) |test_guard| {
                if (guard) |g| {
                    if (g.slot == test_guard.slot and g.truth != test_guard.truth) continue;
                } else guard = test_guard;
            }
            try work.put(a, .{ .block = e.from, .end = pred.end, .value = incoming(cfg, s, e, p.value), .sub = if (p.sub) |sub| incoming(cfg, s, e, sub) else null, .guard = guard }, {});
        }
    }
    return witness;
}

pub const Bound = enum { none, upper, lower };

// A completed bulk transfer implies start + width <= memory size.
// This excludes unsigned wrap only for a memory strictly smaller
// than the address space. Compare snapshots, not just slot numbers.
fn sameRead(ctx: Context, code: []const Inst, begin: usize, x: u32, y: u32) bool {
    if (x == 0 or y == 0) return false;
    if (x == y) return true;
    if (@min(x, y) <= begin or @max(x, y) > code.len) return false;
    const first = code[x - 1];
    const second = code[y - 1];
    if (first.op != 35 or first.aux != 0 or second.op != 35 or second.aux != 0 or first.arg != second.arg) return false;
    const g = Guard{ .slot = first.arg, .truth = false };
    return g.stable(ctx, code[@min(x, y) .. @max(x, y) - 1]);
}

fn advances(memories: anytype, ctx: Context, code: []const Inst, cfg: Graph, s: SSA, pc: usize) bool {
    var end = pc;
    var block = cfg.block_at[pc];
    var id = s.uses[pc].x;
    for (0..32) |_| {
        const b = cfg.blocks[block];
        if (id == 0) return false;
        if (id >= s.phi_start) {
            if (block == 0 or b.incoming.len != 1) return false;
            const e = cfg.edges[b.incoming[0]];
            id = incoming(cfg, s, e, id);
            block = e.from;
            end = cfg.blocks[block].end;
            continue;
        }
        if (id <= b.start or id > end or code[id - 1].op != 106) return false;
        const sum = s.uses[id - 1];
        for ([_]u32{ sum.x, sum.y }, [_]u32{ sum.y, sum.x }) |base, width| {
            if (base <= b.start or base >= id) continue;
            const read = code[base - 1];
            if (read.op != 35 or read.aux != 0 or read.arg != code[pc].arg) continue;
            for (b.start..end) |k| {
                const ins = code[k];
                if (!@import("proof_invocations.zig").isTransfer(ins.op)) continue;
                const op = s.uses[k];
                if (!sameRead(ctx, code, b.start, width, op.z)) continue;
                if (sameRead(ctx, code, b.start, base, op.x) and (memories[ins.arg].hi orelse 65536) < 65536) return true;
                if (ins.op == @import("opcode.zig").misc + 10 and sameRead(ctx, code, b.start, base, op.y) and (memories[ins.aux].hi orelse 65536) < 65536) return true;
            }
        }
        return false;
    }
    return false;
}

pub fn infer(a: std.mem.Allocator, funcs: anytype, ctx: Context, f: usize, memories: anytype, use_prior: bool) ![]const Bound {
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return &.{};
    const cfg = fx.graph orelse return &.{};
    const code = funcs[f].lowered.?.code.items;
    var updates: []Bound = &.{};
    for (code, 0..) |ins, pc| {
        if (ins.op != 36 or !cfg.blocks[cfg.block_at[pc]].reachable) continue;
        const id = s.uses[pc].x;
        if (id == 0) continue;
        const bound: Bound = if (id <= code.len and code[id - 1].op == 107 and try preserves(a, funcs, ctx, code, cfg, s, pc))
            .upper
        else if (use_prior and advances(memories, ctx, code, cfg, s, pc))
            .lower
        else
            continue;
        if (updates.len == 0) {
            updates = try a.alloc(Bound, code.len);
            @memset(updates, .none);
        }
        updates[pc] = bound;
    }
    return updates;
}
