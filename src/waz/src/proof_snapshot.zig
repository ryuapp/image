//! Equality of two snapshots at one control-flow point. Follow the same
//! predecessor for every operand. A loop may carry equal values without
//! the two variables having the same SSA producer. Equality is numeric
//! only and never transfers the borrow lifetime of either expression.
const std = @import("std");
const Inference = @import("inference.zig");
const Inst = @import("stack_ir.zig").Inst;

const Pair = struct { block: u32, x: u32, y: u32 };
const Work = std.array_hash_map.Auto(Pair, void);

fn unchanged(ctx: Inference.Context, code: []const Inst, slot: u32) bool {
    const mask = Inference.globalBit(slot);
    for (code) |op| switch (op.op) {
        36 => if (ctx.aliases[op.arg] & mask != 0) return false,
        16 => if (ctx.effects[op.arg].changes & mask != 0) return false,
        17...25 => return false,
        else => {},
    };
    return true;
}

// At a join, every incoming edge must establish the same relation.
// Cycles carry the obligation back to their entries. Match instructions
// only within one dynamic execution of their block.
pub fn equal(a: std.mem.Allocator, ctx: Inference.Context, f: usize, code: []const Inst, block: u32, x: u32, y: u32, fuel: *usize) !bool {
    if (x == 0 or y == 0) return false;
    if (x == y) return true;
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return false;
    const cfg = fx.graph orelse return false;
    var work: Work = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = block, .x = x, .y = y }, {});
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        const p = work.keys()[i];
        if (p.x == 0 or p.y == 0) return false;
        if (p.x == p.y) continue;
        const b = cfg.blocks[p.block];
        if (!b.reachable) return false;
        if (p.x >= s.phi_start and p.y >= s.phi_start) {
            if (p.block == 0) return false;
            var incoming = false;
            for (b.incoming) |k| {
                const e = cfg.edges[k];
                if (!cfg.blocks[e.from].reachable) continue;
                incoming = true;
                const left = s.edgeValue(cfg, e, p.x) orelse return false;
                const right = s.edgeValue(cfg, e, p.y) orelse return false;
                try work.put(a, .{ .block = e.from, .x = left, .y = right }, {});
            }
            if (!incoming) return false;
            continue;
        }
        const lo = @min(p.x, p.y);
        const hi = @max(p.x, p.y);
        if (lo <= b.start or hi > b.end) return false;
        const left = code[lo - 1];
        const right = code[hi - 1];
        if (left.op != right.op) return false;
        switch (left.op) {
            35 => if (left.aux != 0 or right.aux != 0 or left.arg != right.arg or
                !unchanged(ctx, code[lo .. hi - 1], left.arg)) return false,
            65 => if (left.arg != right.arg) return false,
            106...108, 113...120 => {
                const u = s.uses[lo - 1];
                const v = s.uses[hi - 1];
                try work.put(a, .{ .block = p.block, .x = u.x, .y = v.x }, {});
                try work.put(a, .{ .block = p.block, .x = u.y, .y = v.y }, {});
            },
            else => return false,
        }
    }
    return true;
}
