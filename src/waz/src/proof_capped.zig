//! A pointer clamped to a dynamically sized array. Keep the lower
//! proof separate from the unsigned upper bound at a branch join.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Value = SSA.BlockValue;
const Product = @import("proof_product.zig");
const Indexed = Product.Indexed;

// At a join the cursor may be capped by the last complete record.
// A numeric maximum alone is insufficient: every upper bound must
// refer to the same entry parameters, and the lower bound must hold
// independently, including on the branch that did not clamp.
fn capShape(p: *Product, v: Value, end: u32) ?Indexed {
    const Address = @import("ssa_address.zig");
    var paths: Address.Trace(1) = .{};
    paths.start(v.block, .{Address.init(p.code, p.s, v.id, 0) catch return null});
    var answer: ?Indexed = null;
    while (paths.next(p.code, p.s, p.cfg, &p.fuel) catch return null) |tuple| {
        const a = tuple[0];
        if (a.len != 2) return null;
        const base = if (a.terms[0].scale == 1) a.terms[0] else a.terms[1];
        const count = if (a.terms[0].scale == 1) a.terms[1] else a.terms[0];
        if (base.scale != 1 or count.scale <= 1 or count.scale < end or a.bias != 0 -% count.scale) return null;
        if (base.id -% p.s.phi_start >= p.s.params or count.id -% p.s.phi_start >= p.s.params) return null;
        const n = p.facts[count.id];
        const start = p.facts[base.id];
        if (n.low == 0 or n.low > n.high or start.low > start.high or
            @as(u64, n.high) * count.scale + start.high > std.math.maxInt(u32)) return null;
        const result = Indexed{ .base = base.id - p.s.phi_start, .count = count.id - p.s.phi_start, .stride = count.scale };
        if (answer) |old| if (!std.meta.eql(old, result)) return null;
        answer = result;
    }
    return answer;
}

fn pointerFloor(p: *Product, v: Value, bound: Indexed) !bool {
    const base = p.s.phi_start + bound.base;
    const ceiling = p.facts[base].high + (p.facts[p.s.phi_start + bound.count].high - 1) * bound.stride;
    var work: std.array_hash_map.Auto(Value, void) = .empty;
    defer work.deinit(p.a);
    try work.put(p.a, v, {});
    var hit = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (p.fuel == 0) return false;
        p.fuel -= 1;
        const x = work.keys()[i];
        if (p.s.parameter(x.id) == base) {
            hit = true;
            continue;
        }
        if (x.id == 0) return false;
        if (x.id <= p.code.len) {
            if (p.code[x.id - 1].op != 106) return false;
            const pair = p.s.uses[x.id - 1];
            if (pair.x == 0 or pair.y == 0) return false;
            const left = p.facts[pair.x];
            // The just-proved upper bound is also available on the
            // next iteration, before proving the lower invariant.
            const hi = if (x.block == v.block and pair.x == v.id) ceiling else left.high;
            const right = p.facts[pair.y];
            if (left.low > left.high or right.low > right.high or @as(u64, hi) + right.high > std.math.maxInt(u32)) {
                // An intermediate expression may have lost the positive
                // lower bound of the count. The normalized last record
                // already has a nonwrapping proof at function entry.
                const cap = capShape(p, x, bound.stride) orelse return false;
                if (!std.meta.eql(bound, cap)) return false;
                hit = true;
                continue;
            }
            const id = if (p.s.parameter(pair.y) == base) pair.y else pair.x;
            try work.put(p.a, .{ .block = x.block, .id = id }, {});
            continue;
        }
        if (x.block == 0 or x.id < p.s.phi_start) return false;
        var any = false;
        for (p.cfg.blocks[x.block].incoming) |k| {
            const e = p.cfg.edges[k];
            if (!p.cfg.blocks[e.from].reachable) continue;
            const id = p.s.edgeValue(p.cfg, e, x.id) orelse return false;
            try work.put(p.a, .{ .block = e.from, .id = id }, {});
            any = true;
        }
        if (!any) return false;
    }
    return hit;
}

pub fn prove(p: *Product, v: Value, end: u32) !?Indexed {
    if (v.id < p.s.phi_start or v.block == 0) return null;
    // The upper bound must be established at this join, not just
    // before a loop that might have overwritten the cursor.
    if (p.cfg.blocks[v.block].incoming.len < 2) return null;
    var result: ?Indexed = null;
    var guarded = false;
    for (p.cfg.blocks[v.block].incoming) |k| {
        const e = p.cfg.edges[k];
        if (!p.cfg.blocks[e.from].reachable) continue;
        const id = p.s.edgeValue(p.cfg, e, v.id) orelse return null;
        var upper = id;
        var buf: [8]SSA.Condition = undefined;
        const conditions = p.s.conditions(p.cfg, p.code, e, &buf) orelse &.{};
        for (conditions) |rule| {
            const cmp = @import("proof.zig").Guard.comparison(p.code[rule.id - 1].op, rule.taken) orelse continue;
            const u = p.s.uses[rule.id - 1];
            if (id != (if (cmp.reverse) u.y else u.x)) continue;
            upper = if (cmp.reverse) u.x else u.y;
            guarded = true;
            break;
        }
        const shape = capShape(p, .{ .block = e.from, .id = upper }, end) orelse return null;
        if (result) |old| if (!std.meta.eql(old, shape)) return null;
        result = shape;
    }
    const bound = result orelse return null;
    if (!guarded or !try pointerFloor(p, v, bound)) return null;
    return bound;
}
