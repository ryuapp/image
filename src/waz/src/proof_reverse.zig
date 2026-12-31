//! Prove reverse walks over a reserved array by induction on the SSA
//! definitions of the cursor. The invariant is p + j * stride with
//! 0 <= j < count. Every decrement needs the strict guard on its own
//! input, even when several latches share the same loop header.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Product = @import("proof_product.zig");
const Indexed = Product.Indexed;
const Need = @import("proof_cursor.zig").Need;
const Context = @import("inference.zig").Context;
const A = std.mem.Allocator;

const State = struct {
    block: u32,
    id: u32,
    // An unsigned guard relative to an immutable entry parameter.
    floor: u32 = 0,
    strict_required: bool = false,
};

fn exact(p: *const Product, id: u32) ?u32 {
    if (id == 0 or id >= p.facts.len) return null;
    const v = p.facts[id];
    return if (v.low == v.high) v.low else null;
}

const Seed = struct { base: u32, records: u32, stride: u32 };

// Recover an exclusive record count from (count - 1) * stride.
// The multiplier may have a different value in another invocation.
fn seed(p: *const Product, ptr: u32) ?Seed {
    if (ptr == 0 or ptr > p.code.len or p.code[ptr - 1].op != 106) return null;
    const sum = p.s.uses[ptr - 1];
    const base = p.s.parameter(sum.x) orelse p.s.parameter(sum.y) orelse return null;
    const offset = p.s.copyRoot(if (p.s.parameter(sum.x) == base) sum.y else sum.x) orelse return null;
    if (offset == 0 or offset > p.code.len) return null;
    const scale = p.s.uses[offset - 1];
    const op = p.code[offset - 1].op;
    if (op != 108 and op != 116) return null;
    for ([_]u32{ scale.x, scale.y }, 0..) |term, i| {
        if (i == 1 and op == 116) break;
        const sub = p.s.copyRoot(term) orelse continue;
        if (sub == 0 or sub > p.code.len or p.code[sub - 1].op != 107) continue;
        const delta = p.s.uses[sub - 1];
        if (delta.x == 0 or exact(p, delta.y) != 1) continue;
        const k = exact(p, if (i == 0) scale.y else scale.x) orelse continue;
        return .{ .base = base, .records = delta.x, .stride = if (op == 116) @as(u32, 1) << @truncate(k) else k };
    }
    return null;
}

fn initial(p: *const Product, funcs: anytype, x: State, end: u32) ?Indexed {
    const shape = seed(p, x.id) orelse return null;
    if (shape.stride < end) return null;
    const total = p.s.copyRoot(shape.records) orelse return null;
    const terms = @import("proof_minimum.zig").operands(funcs, p.ctx, p.code, p.s, total) orelse [2]u32{ total, total };
    const start = p.facts[shape.base];
    const chosen = p.facts[shape.records];
    if (start.low > start.high or chosen.low > chosen.high) return null;
    // With p >= stride, zero records would produce p - stride. A
    // dominating cursor >= p therefore rules out that case too.
    if (chosen.low == 0 and (x.floor != shape.base or start.low < shape.stride)) return null;
    for (terms) |term| {
        const count = p.s.parameter(term) orelse continue;
        const n = p.facts[count];
        if (count == shape.base or n.low > n.high or n.high == 0) continue;
        const bytes = @as(u64, n.high) * shape.stride;
        if (bytes > std.math.maxInt(u32)) continue;
        // A sum of two u32 values can wrap only below its first
        // operand. Otherwise use the independent absolute ceiling.
        if (x.floor != shape.base and start.high + bytes > 1 << 32) continue;
        return .{ .base = shape.base - p.s.phi_start, .count = count - p.s.phi_start, .stride = shape.stride };
    }
    return null;
}

fn incoming(p: *const Product, x: State, edge: @import("flow_ir.zig").Edge) ?State {
    const id = p.s.edgeValue(p.cfg, edge, x.id) orelse return null;
    var next = x;
    next.block = edge.from;
    next.id = id;
    var buf: [8]SSA.Condition = undefined;
    const conditions = p.s.conditions(p.cfg, p.code, edge, &buf) orelse return next;
    for (conditions) |rule| {
        const cmp = @import("proof.zig").Guard.comparison(p.code[rule.id - 1].op, rule.taken) orelse continue;
        const u = p.s.uses[rule.id - 1];
        if ((if (cmp.reverse) u.x else u.y) != id) continue;
        if (next.strict_required and cmp.step == 0) continue;
        const base = p.s.parameter(if (cmp.reverse) u.y else u.x) orelse continue;
        if (next.floor != 0 and next.floor != base) continue;
        next.floor = base;
        next.strict_required = false;
    }
    return next;
}

// Only the shape is used to schedule numeric refinement. The proof
// below must still account for every reachable input of each join.
pub fn candidate(a: A, ctx: Context, code: []const @import("stack_ir.zig").Inst, n: Need) !bool {
    const s = ctx.effects[n.f].ssa.?;
    if (s.params < 2 or n.end == 0 or n.displacement != 0) return false;
    const cfg = ctx.effects[n.f].graph.?;
    const id = s.copyRoot(n.id) orelse {
        // A header load can precede the decrement. Its block argument
        // then has both a seed and a latch, not a unique definition.
        if (!cfg.cyclic) return false;
        var fuel: usize = 256;
        const v = try s.loopSource(a, cfg, .{ .block = n.block, .id = n.id }, &fuel) orelse return false;
        if (v.id < s.phi_start) return false;
        for (cfg.blocks[v.block].incoming) |k| {
            const e = cfg.edges[k];
            if (!cfg.blocks[e.from].reachable) continue;
            const input = s.edgeValue(cfg, e, v.id) orelse continue;
            const step = s.copyRoot(input) orelse continue;
            if (step > 0 and step <= code.len and code[step - 1].op == 107) return true;
        }
        return false;
    };
    if (id == 0 or id > code.len) return false;
    return switch (code[id - 1].op) {
        106 => for ([_]u32{ s.uses[id - 1].x, s.uses[id - 1].y }) |arg| {
            const scale = s.copyRoot(arg) orelse continue;
            if (scale > 0 and scale <= code.len and (code[scale - 1].op == 108 or code[scale - 1].op == 116)) break true;
        } else false,
        107 => cfg.cyclic,
        else => false,
    };
}

pub fn prove(a: A, funcs: anytype, ctx: Context, n: Need) !?Indexed {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    if (cfg.blocks[0].incoming.len != 0 or n.id == 0 or n.end == 0 or n.displacement != 0) return null;
    const p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = funcs[n.f].lowered.?.code.items, .s = fx.ssa.?, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    var work: std.array_hash_map.Auto(State, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = n.block, .id = n.id }, {});
    var step: ?u32 = null;
    var base: ?u32 = null;
    var answer: ?Indexed = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (work.count() > p.fuel) return null;
        const x = work.keys()[i];
        if (x.id == 0) return null;
        if (x.id >= p.s.phi_start) {
            if (x.block == 0) return null;
            var any = false;
            for (cfg.blocks[x.block].incoming) |k| {
                const e = cfg.edges[k];
                if (!cfg.blocks[e.from].reachable) continue;
                try work.put(a, incoming(&p, x, e) orelse return null, {});
                any = true;
            }
            if (!any) return null;
            continue;
        }
        if (x.strict_required or x.id > p.code.len) return null;
        if (x.floor != 0) {
            if (base != null and base.? != x.floor) return null;
            base = x.floor;
        }
        if (p.code[x.id - 1].op == 107) {
            const diff = p.s.uses[x.id - 1];
            const stride = exact(&p, diff.y) orelse return null;
            if (stride < n.end or (step != null and step.? != stride)) return null;
            step = stride;
            try work.put(a, .{ .id = diff.x, .block = x.block, .strict_required = true }, {});
        } else {
            const span = initial(&p, funcs, x, n.end) orelse return null;
            if (answer) |old| if (!std.meta.eql(span, old)) return null;
            answer = span;
        }
    }
    const span = answer orelse return null;
    if (step != null and step.? != span.stride) return null;
    if (base != null and base.? != span.base + p.s.phi_start) return null;
    return span;
}
