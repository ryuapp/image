//! A checked trim consumes a newly computed endpoint inside the span
//! that ends at the current cursor. It does not consume the span base.
//! No judgement about the ownership of the retained bytes follows.
const std = @import("std");
const inference = @import("inference.zig");
const Mark = @import("proof_mark.zig");
const A = std.mem.Allocator;
const Id = u32;
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const Context = inference.Context;

pub const Witness = struct {
    guard: u32,
    cursor_read: u32,
    base_max: u32,
    length_max: u32,
    retained_max: u32,
    endpoint: Mark.Witness,
};

const Span = struct { read: Id, base: Id, length: Id, guard: Id };

fn forwarded(a: A, s: SSA, g: Graph, block: u32, value: Id, origin: Id) !bool {
    var fuel: usize = 4096;
    const root = try s.uniqueSource(a, g, .{ .block = block, .id = value }, &fuel) orelse return false;
    return root.block == 0 and root.id == origin;
}

fn guard(code: []const Inst, s: SSA, g: Graph, e: Graph.Edge, cursor: Id) ?Span {
    if (e.from != 0 or (e.kind != .yes and e.kind != .no)) return null;
    var id = s.blocks[0].condition;
    var truth = e.kind == .yes;
    while (id > 0 and id <= g.blocks[0].end and code[id - 1].op == 69) {
        id = s.uses[id - 1].x;
        truth = !truth;
    }
    if (id == 0 or id > g.blocks[0].end or code[id - 1].op != @as(u16, if (truth) 70 else 71)) return null;
    const cmp = s.uses[id - 1];
    for ([_]Id{ cmp.x, cmp.y }, [_]Id{ cmp.y, cmp.x }) |read, sum| {
        if (read == 0 or read > g.blocks[0].end or sum == 0 or sum > g.blocks[0].end) continue;
        const op = code[read - 1];
        if (op.op != 35 or op.aux != 0 or op.arg != cursor or code[sum - 1].op != 106) continue;
        const args = s.uses[sum - 1];
        return .{ .read = read, .base = args.x, .length = args.y, .guard = id };
    }
    return null;
}

fn unchanged(code: []const Inst, ctx: Context, cursor: Id) bool {
    for (code) |op| {
        if (op.op == 36 and op.arg == cursor) return false;
        if (op.op == 16 and ctx.effects[op.arg].changes & inference.globalBit(cursor) != 0) return false;
    }
    return true;
}

// Must analysis over edges: every path observes the same equality, and
// no cursor publication, even in the body of a loop, may intervene.
fn checked(a: A, code: []const Inst, s: SSA, g: Graph, ctx: Context, pc: usize, cursor: Id) !?Span {
    const Point = struct { b: u32, end: usize };
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .b = g.block_at[pc], .end = pc }, {});
    var span: ?Span = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        const p = work.keys()[i];
        const b = g.blocks[p.b];
        if (p.b == 0 or !unchanged(code[b.start..p.end], ctx, cursor)) return null;
        for (b.incoming) |k| {
            const e = g.edges[k];
            const pred = g.blocks[e.from];
            if (!pred.reachable) continue;
            if (e.from == 0) {
                const hit = guard(code, s, g, e, cursor) orelse return null;
                if (!unchanged(code[hit.read..pred.end], ctx, cursor)) return null;
                span = hit;
            } else try work.put(a, .{ .b = e.from, .end = pred.end }, {});
        }
    }
    return span;
}

// A size must be a function of the checked length, without additional
// mutable inputs. Track a pointwise upper bound alongside the interval
// so that subtraction of a smaller subrange cannot silently wrap.
const Size = struct { high: u32, subset: bool, identity: bool = false };

fn derived(a: A, funcs: anytype, ctx: Context, f: usize, block: u32, id: Id, length: Id, limit: u32, fuel: *usize) std.mem.Allocator.Error!?Size {
    if (id == 0 or fuel.* == 0) return null;
    fuel.* -= 1;
    const s = ctx.effects[f].ssa orelse return null;
    const g = ctx.effects[f].graph orelse return null;
    const code = funcs[f].lowered.?.code.items;
    if (try forwarded(a, s, g, block, id, length)) return .{ .high = limit, .subset = true, .identity = true };
    if (id <= g.blocks[block].start or id > g.blocks[block].end) return null;
    const op = code[id - 1];
    const use = s.uses[id - 1];
    if (op.op == 16) {
        const h = op.arg;
        if (use.args.len != 1 or op.give != 1 or !try forwarded(a, s, g, block, use.args[0], length)) return null;
        const hs = ctx.effects[h].ssa orelse return null;
        const hg = ctx.effects[h].graph orelse return null;
        const exit = hg.blocks[hg.blocks.len - 1];
        if (exit.incoming.len != 1) return null;
        const e = hg.edges[exit.incoming[0]];
        const result = hs.returnValue(e, 1, 0) orelse return null;
        return derived(a, funcs, ctx, h, e.from, result, hs.blocks[0].first, limit, fuel);
    }
    if (op.op != 106 and op.op != 107 and op.op != 118) return null;
    const x = try derived(a, funcs, ctx, f, block, use.x, length, limit, fuel) orelse return null;
    if (op.op == 107) {
        const y = try derived(a, funcs, ctx, f, block, use.y, length, limit, fuel) orelse return null;
        if (!x.identity or !y.subset or y.identity) return null;
        return .{ .high = x.high, .subset = true };
    }
    if (use.y <= g.blocks[block].start or use.y > g.blocks[block].end or code[use.y - 1].op != 65) return null;
    const k = code[use.y - 1].arg;
    if (op.op == 118) {
        const shift: u5 = @truncate(k);
        return if (shift == 0) x else .{ .high = x.high >> shift, .subset = x.subset };
    }
    if (k == 0) return x;
    return .{ .high = std.math.add(u32, x.high, k) catch return null, .subset = false };
}

pub fn prove(a: A, out: A, funcs: anytype, ctx: Context, f: usize, pc: usize, cursor: Id) !?Witness {
    const fx = ctx.effects[f];
    const code = funcs[f].lowered.?.code.items;
    const g = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const facts = (ctx.relative orelse return null)[f];
    const block = g.block_at[pc];
    const value = s.uses[pc].x;
    if (value <= g.blocks[block].start or value > pc or code[value - 1].op != 106) return null;
    const span = try checked(a, code, s, g, ctx, pc, cursor) orelse return null;
    const add = s.uses[value - 1];
    for ([_]Id{ span.base, span.length }, [_]Id{ span.length, span.base }) |base, length| {
        if (base == 0 or length == 0 or base == length) continue;
        for ([_]Id{ add.x, add.y }, [_]Id{ add.y, add.x }) |x, y| {
            if (x == 0 or y == 0 or !try forwarded(a, s, g, block, x, base)) continue;
            // Both endpoints are mathematical sums. The terminal helper
            // bounds the new one by the old on every normal return.
            const max = std.math.maxInt(u32);
            // The equality was tested at entry, but a successful call or
            // later edge may further constrain either operand. Intersect
            // only uses of the very same SSA definitions, dominated by
            // those refinements and guaranteed to reach this publication.
            var hi = @min(facts[base].high, facts[x].high);
            var len = facts[length].high;
            for (g.blocks[block].start..pc) |pos| {
                if (code[pos].op != 32 and code[pos].op != 34) continue;
                const arg = s.uses[pos].x;
                if (arg == 0) continue;
                if (arg == x) hi = @min(hi, facts[pos + 1].high);
                if (facts[pos + 1].high < len and try forwarded(a, s, g, block, arg, length))
                    len = facts[pos + 1].high;
            }
            if (hi > max - len) continue;
            // Require a newly computed size. An arbitrary second saved
            // pointer or a constant endpoint is not a derived trim.
            var fuel: usize = 64;
            const result = try derived(a, funcs, ctx, f, block, y, length, len, &fuel) orelse continue;
            const kept = @min(result.high, facts[y].high);
            if (result.identity or hi > max - kept) continue;
            const endpoint = try Mark.prove(a, out, funcs, ctx.effects, ctx.initial, ctx.cursors, f, pc, &.{value - 1}) orelse return null;
            return .{ .guard = span.guard - 1, .cursor_read = span.read - 1, .base_max = hi, .length_max = len, .retained_max = kept, .endpoint = endpoint };
        }
    }
    return null;
}
