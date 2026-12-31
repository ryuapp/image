//! Symbolic byte demand of an indexed walk. Compare products modulo
//! i32 only after proving that the consuming count times stride is exact.
//! Parameters belong to one invocation. A global factor is a snapshot,
//! valid only across instructions that cannot write through any alias.
const std = @import("std");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Mask = Inference.GlobalMask;
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const tag = @import("ssa_address.zig").global_tag;
const Size = @This();

factor: u32,
// Bound on the *whole* expression along paths reaching the consumer.
// Only applicable after matching all its factors and snapshots.
upper: u32 = std.math.maxInt(u32),
terms: [6]u32 = @splat(0),
len: u8 = 0,

pub fn indexed(slot: u32, stride: u32, upper: u32) Size {
    var size = Size{ .factor = stride, .len = 1, .upper = upper };
    size.terms[0] = slot;
    return size;
}

pub fn rectangular(columns: u32, rows: u32, stride: u32, upper: u32) Size {
    var size = indexed(@min(columns, rows), stride, upper);
    size.terms[1] = @max(columns, rows);
    size.len = 2;
    return size;
}

pub fn globals(size: Size) Mask {
    var mask: Mask = 0;
    for (size.terms[0..size.len]) |t| if (t >= tag) {
        mask |= Inference.globalBit(t - tag);
    };
    return mask;
}

fn insert(size: *Size, term: u32) bool {
    if (size.len == size.terms.len) return false;
    var pos = size.len;
    while (pos != 0 and size.terms[pos - 1] > term) : (pos -= 1)
        size.terms[pos] = size.terms[pos - 1];
    size.terms[pos] = term;
    size.len += 1;
    return true;
}

const Scope = struct {
    f: usize,
    start: usize,
    stop: usize,
    crossed: bool = false,
    // Optional formal operands in the exact block of a reservation.
    // Unlike a parameter slot, a tuple result can be local to this block.
    factors: []const u32 = &.{},

    fn before(ctx: Context, f: usize, pc: usize) Scope {
        const g = ctx.effects[f].graph.?;
        return .{ .f = f, .start = g.blocks[g.block_at[pc]].start, .stop = pc };
    }
};

fn expand(size: *Size, funcs: anytype, ctx: Context, scope: Scope, id: u32, fuel: *u32) bool {
    if (fuel.* == 0 or id == 0) return false;
    fuel.* -= 1;
    const s = ctx.effects[scope.f].ssa.?;
    if (scope.factors.len != 0) {
        if (std.mem.indexOfScalar(u32, scope.factors, id)) |i| return size.insert(@intCast(i));
        if (s.parameter(id) != null) return false;
    } else if (s.parameter(id)) |param| return size.insert(param - s.phi_start);
    if (id <= scope.start or id > scope.stop) return false;
    const code = funcs[scope.f].lowered.?.code.items;
    const ins = code[id - 1];
    const u = s.uses[id - 1];
    switch (ins.op) {
        35 => {
            if (ins.aux != 0) return false;
            const mask = Inference.globalBit(ins.arg);
            if (scope.crossed and ctx.effects[scope.f].changes & mask != 0) return false;
            for (code[id..scope.stop]) |op| {
                if (op.op == 36 and ctx.aliases[op.arg] & mask != 0) return false;
                if (op.op == 16 and ctx.effects[op.arg].changes & mask != 0) return false;
            }
            return size.insert(tag | ins.arg);
        },
        65 => size.factor *%= ins.arg,
        108 => return size.expand(funcs, ctx, scope, u.x, fuel) and size.expand(funcs, ctx, scope, u.y, fuel),
        116 => {
            if (u.y <= scope.start or u.y >= id or code[u.y - 1].op != 65) return false;
            size.factor = size.factor << @truncate(code[u.y - 1].arg);
            return size.expand(funcs, ctx, scope, u.x, fuel);
        },
        16 => {
            // A pure arithmetic wrapper can compute the length from its
            // arguments. Bind the returned product at this exact call.
            const fx = ctx.effects[ins.arg];
            const g = fx.graph orelse return false;
            const body = fx.ssa orelse return false;
            if (ins.give != 1 or fx.changes != 0 or g.blocks[0].incoming.len != 0) return false;
            const incoming = g.blocks[g.blocks.len - 1].incoming;
            if (incoming.len != 1) return false;
            const edge = g.edges[incoming[0]];
            if (edge.from != 0) return false;
            const result = body.returnValue(edge, 1, 0) orelse return false;
            var product = Size{ .factor = 1 };
            if (!product.expand(funcs, ctx, .{ .f = ins.arg, .start = 0, .stop = g.blocks[0].end }, result, fuel)) return false;
            if (product.globals() != 0) return false;
            size.factor *%= product.factor;
            for (product.terms[0..product.len]) |slot| {
                if (slot >= u.args.len or !size.expand(funcs, ctx, scope, u.args[slot], fuel)) return false;
            }
        },
        else => return false,
    }
    return true;
}

// Match a product of SSA operands at the request, even through a
// private arithmetic helper. This proves equality in the i32 ring.
// The caller separately checks the upper bound of the entire product.
pub fn matchesProduct(funcs: anytype, ctx: Context, f: usize, pc: usize, request: u32, scale: u32, factors: []const u32) bool {
    var scope = Scope.before(ctx, f, pc);
    scope.factors = factors;
    var wanted = Size{ .factor = scale };
    for (factors) |id| {
        if (id == 0 or !wanted.insert(@intCast(std.mem.indexOfScalar(u32, factors, id).?))) return false;
    }
    var actual = Size{ .factor = 1 };
    var fuel: u32 = 64;
    return actual.expand(funcs, ctx, scope, request, &fuel) and std.meta.eql(actual, wanted);
}

// Resolve the exact product at a use. A value carried across a join
// needs one producer on every edge, and its snapshots must remain valid.
pub fn operand(a: std.mem.Allocator, funcs: anytype, ctx: Context, f: usize, pc: usize, id: u32, upper: u32) !?Size {
    var result = Size{ .factor = 1, .upper = upper };
    var fuel: u32 = 64;
    if (!try result.multiply(a, funcs, ctx, f, pc, id, &fuel)) return null;
    return result;
}

fn multiply(result: *Size, a: std.mem.Allocator, funcs: anytype, ctx: Context, f: usize, pc: usize, id: u32, fuel: *u32) !bool {
    const fx = ctx.effects[f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    if (cfg.blocks[0].incoming.len != 0) return false;
    var arg = id;
    var scope = Scope.before(ctx, f, pc);
    if (arg >= s.phi_start and s.parameter(arg) == null) {
        var budget: usize = 256;
        const root = try s.uniqueSource(a, cfg, .{ .block = cfg.block_at[pc], .id = arg }, &budget) orelse return false;
        const block = cfg.blocks[root.block];
        arg = root.id;
        scope.start = block.start;
        scope.stop = block.end;
        scope.crossed = true;
    }
    return result.expand(funcs, ctx, scope, arg, fuel);
}

pub fn caller(size: Size, a: std.mem.Allocator, funcs: anytype, ctx: Context, f: usize, pc: usize) !?Size {
    const s = ctx.effects[f].ssa.?;
    const args = s.uses[pc].args;
    var result = Size{ .factor = size.factor, .upper = size.upper };
    var fuel: u32 = 64;
    for (size.terms[0..size.len]) |term| {
        if (term >= tag) {
            if (!result.insert(term)) return null;
            continue;
        }
        if (term >= args.len) return null;
        if (!try result.multiply(a, funcs, ctx, f, pc, args[term], &fuel)) return null;
    }
    return result;
}

// Walking backwards into a helper reverses the substitution above.
// Only the actual SSA argument can bind a formal. The caller's original
// demand is restored on paths which return to the call's entry.
pub fn callee(size: Size, ctx: Context, f: usize, pc: usize) ?Size {
    const s = ctx.effects[f].ssa.?;
    var result = Size{ .factor = size.factor, .upper = size.upper };
    for (size.terms[0..size.len]) |term| {
        if (term >= tag) {
            if (!result.insert(term)) return null;
            continue;
        }
        for (s.uses[pc].args, 0..) |arg, slot| {
            if (s.parameter(arg) != s.phi_start + term) continue;
            if (!result.insert(@intCast(slot))) return null;
            break;
        } else return null;
    }
    return result;
}

// An indexed walk can touch a constant number of bytes past its
// last cursor. Pay for those bytes only from the lower bounds of
// sibling addends in the same non-wrapping request.
pub fn matchesPadded(size: Size, funcs: anytype, ctx: Context, f: usize, pc: usize, request: u32, padding: u32) bool {
    var fuel: u32 = 64;
    return size.coveredBy(funcs, ctx, Scope.before(ctx, f, pc), request, std.math.maxInt(u32), padding, &fuel);
}

// A constructor may reserve several adjacent arrays at once. Follow an
// addend only when the original sum is exact in unsigned arithmetic.
// The complete product still has to match at the same program point.
fn coveredBy(size: Size, funcs: anytype, ctx: Context, scope: Scope, id: u32, budget: u32, padding: u32, fuel: *u32) bool {
    if (fuel.* == 0 or id == 0) return false;
    const row = ctx.relative.?[scope.f];
    if (id >= row.len or row[id].low > row[id].high) return false;
    const code = funcs[scope.f].lowered.?.code.items;
    if (id > scope.start and id <= scope.stop and code[id - 1].op == 106) {
        fuel.* -= 1;
        const args = ctx.effects[scope.f].ssa.?.uses[id - 1];
        if (args.x == 0 or args.y == 0 or args.x >= row.len or args.y >= row.len) return false;
        const x = row[args.x];
        const y = row[args.y];
        if (x.low > x.high or y.low > y.high) return false;
        // Charge the other addend at each level. A tighter bound at
        // the eventual use can rule out wrap even if a reservation
        // also occurs on paths which do not reach that use.
        return (y.high <= budget and size.coveredBy(funcs, ctx, scope, args.x, budget - y.high, padding -| y.low, fuel)) or
            (x.high <= budget and size.coveredBy(funcs, ctx, scope, args.y, budget - x.high, padding -| x.low, fuel));
    }
    if (padding != 0 or @min(row[id].high, size.upper) > budget) return false;
    var actual = Size{ .factor = 1, .upper = size.upper };
    if (!actual.expand(funcs, ctx, scope, id, fuel)) return false;
    if (std.meta.eql(size, actual)) return true;
    // A reservation can hold multiple copies of a demand. Equality
    // modulo 2^32 alone does not give a lower bound. Prove that the
    // extra copies and every surrounding addend fit the same budget.
    if (size.factor == 0 or actual.factor < size.factor or actual.factor % size.factor != 0) return false;
    if (!std.mem.eql(u32, size.terms[0..size.len], actual.terms[0..actual.len])) return false;
    return size.upper <= budget / (actual.factor / size.factor);
}

// A nonzero tuple component can exclude normal returns that supply
// zero. Restrict this fact to the producing instruction in the predecessor.
pub fn selected(code: []const Inst, s: SSA, cfg: Graph, e: Graph.Edge) ?SSA.Definition {
    if (e.kind != .yes and e.kind != .no) return null;
    var id = s.blocks[e.from].condition;
    var taken = e.kind == .yes;
    const pred = cfg.blocks[e.from];
    while (id > pred.start and id <= pred.end and code[id - 1].op == 69) {
        id = s.uses[id - 1].x;
        taken = !taken;
    }
    if (!taken) return null;
    const def = s.definition(code, id) orelse return null;
    return if (def.pc >= pred.start and def.pc < pred.end and code[def.pc].op == 16) def else null;
}
