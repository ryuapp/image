//! Match the upper bound of a strided access to a checked span and
//! follow that span's ceiling to the reservation that supplied it.
//! The caller proves the typed lower bound and the anchor lifetime.
const std = @import("std");
const A = std.mem.Allocator;
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Need = @import("proof_cursor.zig").Need;
const Effects = @import("proof_effect.zig");

const incoming = SSA.edgeValue;

// A latch establishes index < count only on the edge taking that
// comparison. Do not mix a bound from one arm with another arm's index.
pub fn upper(code: []const Inst, s: SSA, cfg: Graph, e: Graph.Edge, index: u32) ?u32 {
    const pred = cfg.blocks[e.from];
    const cond = s.blocks[e.from].condition;
    if (cond <= pred.start or cond > pred.end) return null;
    const pair = s.uses[cond - 1];
    const forward = switch (code[cond - 1].op) {
        73 => if (e.kind == .yes) true else return null,
        75 => if (e.kind == .yes) false else return null,
        77 => if (e.kind == .no) false else return null,
        79 => if (e.kind == .no) true else return null,
        else => return null,
    };
    if (index != (if (forward) pair.x else pair.y)) return null;
    const count = if (forward) pair.y else pair.x;
    return if (count == 0) null else count;
}

const Walk = struct {
    block: u32,
    stop: usize,
    id: u32,
    mode: enum { pointer, displacement, index, count } = .pointer,
    term: u32 = 0,
    shift: u5 = 0,
    end: u32,

    fn covered(w: Walk, code: []const Inst, ctx: Context, f: usize, length: u32) bool {
        const fx = ctx.effects[f];
        const s = fx.ssa.?;
        const facts = ctx.relative.?[f];
        if (length == 0 or length >= facts.len) return false;
        const bytes = facts[length];
        if (bytes.low > bytes.high) return false;
        if (w.mode == .pointer or w.mode == .displacement) return w.end <= bytes.low;
        const stride = @as(u32, 1) << w.shift;
        if (w.end > stride or length > code.len or code[length - 1].op != 116) return false;
        const size = s.uses[length - 1];
        if (size.y == 0 or size.y > code.len or code[size.y - 1].op != 65 or code[size.y - 1].arg != w.shift) return false;
        if (w.mode == .count) {
            if (w.term != size.x) return false;
            const count = facts[w.term];
            return count.low <= count.high and count.high <= std.math.maxInt(u32) / stride;
        }
        // The guard rejects empty spans. A nonzero shifted length
        // contains at least one whole stride, even for the first lap.
        if (w.term > 0 and w.term <= code.len and code[w.term - 1].op == 65) return code[w.term - 1].arg == 0;
        const slot = w.term -% s.phi_start;
        return w.block == 0 and slot >= s.params and slot < s.locals and fx.graph.?.blocks[0].incoming.len == 0;
    }
};

fn step(w: Walk, code: []const Inst, ctx: Context, f: usize, first: usize) ?Walk {
    if (w.mode != .pointer or w.id <= first or w.id > w.stop or code[w.id - 1].op != 106) return null;
    const s = ctx.effects[f].ssa.?;
    const pair = s.uses[w.id - 1];
    if (pair.x == 0 or pair.y == 0) return null;
    var next = w;
    next.id = pair.x;
    if (pair.y > first and pair.y < w.id and code[pair.y - 1].op == 116) {
        const scaled = s.uses[pair.y - 1];
        if (scaled.y > first and scaled.y < pair.y and code[scaled.y - 1].op == 65 and code[scaled.y - 1].arg < 32 and scaled.x != 0) {
            next.mode = .index;
            next.shift = @intCast(code[scaled.y - 1].arg);
            next.term = scaled.x;
            return next;
        }
    }
    const delta = ctx.relative.?[f][pair.y];
    if (delta.low > delta.high) return null;
    next.mode = .displacement;
    next.end = std.math.add(u32, w.end, delta.high) catch return null;
    return next;
}

fn preserves(ctx: Context, replacements: []const u64, mask: u64, op: Inst) bool {
    return switch (op.op) {
        16 => (ctx.effects[op.arg].rewinds | replacements[op.arg]) & mask == 0,
        36 => ctx.cursors[op.arg] & mask == 0,
        else => true,
    };
}

const Guard = struct { pc: usize, ceiling: u32 };

fn guard(a: A, funcs: anytype, ctx: Context, replacements: []const u64, mask: u64, n: Need, pc: usize) !?Guard {
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    const cfg = fx.graph.?;
    const code = funcs[n.f].lowered.?.code.items;
    var work: std.array_hash_map.Auto(Walk, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = n.block, .stop = pc, .id = n.id, .end = n.end }, {});
    var result: ?Guard = null;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        if (work.count() > 512) return null;
        var w = work.keys()[i];
        const block = cfg.blocks[w.block];
        const expanded = step(w, code, ctx, n.f, block.start);
        var j = w.stop;
        while (j > block.start) {
            j -= 1;
            const op = code[j];
            if (!preserves(ctx, replacements, mask, op)) return null;
            if (op.op != 16 or op.give != 1 or op.take < 3) continue;
            const target = funcs[op.arg];
            const shape = Effects.checkedSpan((target.lowered orelse continue).code.items, target.params.len, ctx.effects) orelse continue;
            const args = s.uses[j].args;
            if (args.len != target.params.len) continue;
            if (args[shape.base] != w.id) w = expanded orelse continue;
            if (args[shape.base] != w.id or !w.covered(code, ctx, n.f, args[shape.length])) continue;
            if (result) |r| if (r.pc != j) return null;
            result = .{ .pc = j, .ceiling = args[shape.limit] };
            continue :paths;
        }
        w = expanded orelse w;
        if (w.block == 0) return null;
        var reached = false;
        for (block.incoming) |k| {
            const edge = cfg.edges[k];
            const pred = cfg.blocks[edge.from];
            if (!pred.reachable) continue;
            reached = true;
            var prev = w;
            prev.id = incoming(s, cfg, edge, w.id) orelse return null;
            prev.block = edge.from;
            prev.stop = pred.end;
            if (w.term != 0) {
                prev.term = incoming(s, cfg, edge, w.term) orelse return null;
                if (w.mode == .index) if (upper(code, s, cfg, edge, prev.term)) |count| {
                    prev.mode = .count;
                    prev.term = count;
                };
            }
            try work.put(a, prev, {});
        }
        if (!reached) return null;
    }
    return result;
}

// A check in the entry block dominates all subsequent loop iterations.
// Require the epoch to survive even across backedges and nested calls.
fn productGuard(a: A, funcs: anytype, ctx: Context, replacements: []const u64, mask: u64, n: Need, pc: usize) !?Guard {
    const fx = ctx.effects[n.f];
    const code = funcs[n.f].lowered.?.code.items;
    for (code) |op| if (!preserves(ctx, replacements, mask, op)) return null;
    for (code[0..@min(pc, fx.graph.?.blocks[0].end)], 0..) |op, j| {
        if (op.op != 16 or op.give != 1 or op.take < 3) continue;
        const target = funcs[op.arg];
        const args = fx.ssa.?.uses[j].args;
        if (args.len != target.params.len) continue;
        const shape = Effects.checkedSpan((target.lowered orelse continue).code.items, args.len, ctx.effects) orelse continue;
        if (try @import("proof_product.zig").covers(a, funcs, ctx, n, args[shape.base], args[shape.length]))
            return .{ .pc = j, .ceiling = args[shape.limit] };
    }
    return null;
}

// A numeric ceiling alone is insufficient. Follow the exact SSA operand
// back to the endpoint passed to this reservation, including loop phis.
pub fn prove(a: A, funcs: anytype, ctx: Context, layout: @import("proof_layout.zig"), replacements: []const u64, n: Need, pc: usize, memory: u32, owner_f: usize, owner_pc: usize) !?u32 {
    if (n.id == 0 or n.end == 0 or ctx.relative == null) return null;
    const mask = Inference.bit(memory);
    const checked = try guard(a, funcs, ctx, replacements, mask, n, pc) orelse
        try productGuard(a, funcs, ctx, replacements, mask, n, pc) orelse return null;
    if (!layout.complete or checked.ceiling == 0) return null;
    const Point = struct { f: usize, block: u32, stop: usize, id: u32, caller: ?@import("proof_scalar_slice.zig").Call };
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .f = n.f, .block = ctx.effects[n.f].graph.?.block_at[checked.pc], .stop = checked.pc, .id = checked.ceiling, .caller = n.caller }, {});
    var hit = false;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        if (work.count() > 1024) return null;
        const p = work.keys()[i];
        const fx = ctx.effects[p.f];
        const cfg = fx.graph.?;
        const s = fx.ssa.?;
        const block = cfg.blocks[p.block];
        const code = funcs[p.f].lowered.?.code.items;
        var j = p.stop;
        while (j > block.start) {
            j -= 1;
            const op = code[j];
            if (p.f == owner_f and j == owner_pc) {
                if (op.op != 16) return null;
                const action = ctx.effects[op.arg];
                if (action.mem != memory or (action.kind != .range and action.kind != .reserve and action.kind != .extend)) return null;
                // A conditional later argument can forward the same
                // value in both a local and a stack slot at this join.
                var fuel: usize = 128;
                if (!s.sameValue(cfg, p.block, s.uses[j].x, p.id, &fuel)) return null;
                hit = true;
                continue :paths;
            }
            if (!preserves(ctx, replacements, mask, op)) return null;
        }
        if (p.block == 0) {
            if (block.incoming.len != 0) return null;
            const slot = p.id -% s.phi_start;
            if (slot >= s.params or ctx.old[p.f].external) return null;
            var caller_found = false;
            for (layout.callers[p.f].items) |c| {
                if (p.caller) |edge| if (edge.caller != c.caller or edge.pc != c.pc) continue;
                const parent = if (p.caller) |edge| edge.parent else null;
                const outer = ctx.effects[c.caller];
                const args = outer.ssa.?.uses[c.pc].args;
                if (slot >= args.len or args[slot] == 0) return null;
                try work.put(a, .{ .f = c.caller, .block = outer.graph.?.block_at[c.pc], .stop = c.pc, .id = args[slot], .caller = if (parent) |up| up.* else null }, {});
                caller_found = true;
            }
            if (!caller_found) return null;
            continue;
        }
        var any = false;
        for (block.incoming) |k| {
            const edge = cfg.edges[k];
            const pred = cfg.blocks[edge.from];
            if (!pred.reachable) continue;
            const id = incoming(s, cfg, edge, p.id) orelse return null;
            try work.put(a, .{ .f = p.f, .block = edge.from, .stop = pred.end, .id = id, .caller = p.caller }, {});
            any = true;
        }
        if (!any) return null;
    }
    return if (hit) @intCast(checked.pc) else null;
}
