//! Recover the capacity requirement of a guarded window. The address
//! and its upper endpoint need not use the same induction variable.
//! Prove their common lower anchor separately from the unsigned order.
const std = @import("std");
const Address = @import("ssa_address.zig");
const Layout = @import("proof_layout.zig");
const Product = @import("proof_product.zig");
const Need = @import("proof_cursor.zig").Need;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Value = SSA.BlockValue;
const Context = @import("inference.zig").Context;
const Window = @This();

a: std.mem.Allocator,
ctx: Context,
s: SSA,
cfg: Graph,
code: []const @import("stack_ir.zig").Inst,
facts: []const @import("proof_dataflow.zig").Relative,
fuel: usize = 1024,

// A raw pointer can be compared with the end only after ruling out
// wrap below the original allocation. Include every predecessor of a
// selected pointer. Cyclic progress needs a separate induction proof.
fn anchored(w: *Window, v: Value, base: u32, depth: u8) std.mem.Allocator.Error!?u32 {
    if (depth == 0 or w.fuel == 0 or v.id == 0 or v.id >= w.facts.len) return null;
    w.fuel -= 1;
    const range = w.facts[v.id];
    if (range.low > range.high) return null;
    if (w.s.parameter(v.id) == base) return range.high;
    if (v.id >= w.s.phi_start) {
        if (v.block == 0) return null;
        // Collapse pure forwarding cycles before splitting a real join.
        // An induction with updates still has to prove each incoming arm.
        if (try w.root(v)) |source| {
            const limit = try w.anchored(source, base, depth - 1) orelse return null;
            return @min(range.high, limit);
        }
        var high: ?u32 = null;
        for (w.cfg.blocks[v.block].incoming) |k| {
            const e = w.cfg.edges[k];
            if (!w.cfg.blocks[e.from].reachable) continue;
            const id = w.s.edgeValue(w.cfg, e, v.id) orelse return null;
            const limit = try w.anchored(.{ .block = e.from, .id = id }, base, depth - 1) orelse return null;
            high = @max(high orelse 0, limit);
        }
        return @min(range.high, high orelse return null);
    }
    if (v.id > w.code.len or w.code[v.id - 1].op != 106) return null;
    const add = w.s.uses[v.id - 1];
    for ([_]u32{ add.x, add.y }, [_]u32{ add.y, add.x }) |ptr, term| {
        if (term == 0 or term >= w.facts.len) continue;
        const shift = w.facts[term];
        if (shift.low > shift.high) continue;
        const high = try w.anchored(.{ .block = v.block, .id = ptr }, base, depth - 1) orelse continue;
        return @min(range.high, std.math.add(u32, high, shift.high) catch continue);
    }
    return null;
}

fn root(w: *Window, v: Value) !?Value {
    return w.s.uniqueSource(w.a, w.cfg, v, &w.fuel);
}

fn match(w: *Window, funcs: anytype, n: Need, ptr: Value, upper: Value, walks: *std.ArrayList(Product.Indexed)) !void {
    var bound = try w.root(upper) orelse return;
    var tail: u32 = 0;
    if (bound.id != 0 and bound.id <= w.code.len and w.code[bound.id - 1].op == 107) {
        const sub = w.s.uses[bound.id - 1];
        if (sub.y == 0 or sub.y > w.code.len or w.code[sub.y - 1].op != 65) return;
        tail = w.code[sub.y - 1].arg;
        bound = try w.root(.{ .block = bound.block, .id = sub.x }) orelse return;
    }
    const pair = @import("proof_minimum.zig").operands(funcs, w.ctx, w.code, w.s, bound.id);
    const operands = pair orelse [2]u32{ bound.id, bound.id };
    for (operands, 0..) |id, i| {
        if (i != 0 and pair == null) break;
        const term = Address.init(w.code, w.s, id, 0) catch continue;
        const limit = Layout.entrySize(funcs, w.ctx.effects, n.f, bound.block, term, &w.fuel) orelse continue;
        if (limit.len != 2) continue;
        for (limit.terms[0..limit.len], 0..) |base, j| {
            const index = limit.terms[1 - j];
            if (base.scale != 1 or base.id -% w.s.phi_start >= w.s.params or index.id -% w.s.phi_start >= w.s.params) continue;
            const anchor = w.facts[base.id];
            if (anchor.low > anchor.high or anchor.low < tail) continue;
            _ = try w.anchored(ptr, base.id, 48) orelse continue;
            if (tail > 0 and pair != null) {
                // If either operand can fall below the subtrahend, a
                // wrapping upper limit cannot imply the desired order.
                _ = try w.anchored(.{ .block = bound.block, .id = operands[1 - i] }, base.id, 48) orelse continue;
            }
            const excess = std.math.sub(u32, std.math.add(u32, limit.bias, n.end) catch continue, tail) catch continue;
            try Product.endpoints(w.a, funcs, w.ctx, n, base.id, index.id, index.scale, limit.bias, excess, walks);
        }
    }
}

pub fn collect(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, walks: *std.ArrayList(Product.Indexed)) !void {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    if (n.id < s.phi_start or n.block == 0 or cfg.blocks[0].incoming.len != 0) return;
    var w = Window{ .a = a, .ctx = ctx, .s = s, .cfg = cfg, .code = funcs[n.f].lowered.?.code.items, .facts = ctx.relative.?[n.f] };
    var predecessor: ?Graph.Edge = null;
    for (cfg.blocks[n.block].incoming) |k| {
        const edge = cfg.edges[k];
        if (!cfg.blocks[edge.from].reachable) continue;
        if (predecessor != null) return;
        predecessor = edge;
    }
    const e = predecessor orelse return;
    const ptr = s.edgeValue(cfg, e, n.id) orelse return;
    var buf: [8]SSA.Condition = undefined;
    const conditions = s.conditions(cfg, w.code, e, &buf) orelse return;
    for (conditions) |rule| {
        const cmp = s.uses[rule.id - 1];
        const forward = switch (w.code[rule.id - 1].op) {
            73, 77 => rule.taken,
            75, 79 => !rule.taken,
            else => continue,
        };
        if (ptr != (if (forward) cmp.x else cmp.y)) continue;
        try w.match(funcs, n, .{ .block = e.from, .id = ptr }, .{ .block = e.from, .id = if (forward) cmp.y else cmp.x }, walks);
    }
}
