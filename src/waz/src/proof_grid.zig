//! Decompose a checked allocation into records consumed by a countdown.
//! A denser array may occupy the same allocation. This proves bounds for
//! each operand, not disjointness between different record layouts.
const std = @import("std");
const A = std.mem.Allocator;
const IR = @import("stack_ir.zig");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inference = @import("inference.zig");
const Layout = @import("proof_layout.zig");
const Report = @import("proof_report.zig");
const Slice = @import("proof_published.zig");
const Grid = @This();

code: []const IR.Inst,
s: SSA,
cfg: Graph,
entry: Graph.Edge,
back: Graph.Edge,
index: u32,
pitch: u32,
anchor: u32,
padding: u32,

fn is(code: []const IR.Inst, id: u32, op: u16) bool {
    return id != 0 and id <= code.len and code[id - 1].op == op;
}

fn literal(code: []const IR.Inst, id: u32) ?u32 {
    if (!is(code, id, 65) and !(is(code, id, 35) and code[id - 1].aux == 1)) return null;
    return code[id - 1].arg;
}

// Relate a loop-invariant block argument to its exact value at entry.
fn initial(g: Grid, id: u32) ?u32 {
    if (g.s.edgeValue(g.cfg, g.back, id) != id) return null;
    return g.s.edgeValue(g.cfg, g.entry, id);
}

fn predecessor(cfg: Graph, b: u32) ?Graph.Edge {
    var result: ?Graph.Edge = null;
    for (cfg.blocks[b].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        if (e.from >= b or result != null) return null;
        result = e;
    }
    return result;
}

fn nonzero(s: SSA, cfg: Graph, code: []const IR.Inst, block: u32, value: u32) bool {
    var b = block;
    var id = value;
    while (predecessor(cfg, b)) |e| {
        id = s.edgeValue(cfg, e, id) orelse return false;
        b = e.from;
        const c = s.blocks[b].condition;
        if (e.kind == .yes and c == id) return true;
        if (e.kind == .no and is(code, c, 69) and s.uses[c - 1].x == id) return true;
    }
    return false;
}

// The record pitch can include a fixed trailer. Reject a wrapped
// addition even if multiplication of the wrapped value succeeded.
fn trailer(g: Grid, len: u32) ?u32 {
    var size = g.initial(len) orelse return null;
    var width = g.pitch;
    var b = g.entry.from;
    if (width == size) return 0;
    while (predecessor(g.cfg, b)) |e| {
        if (width < g.s.phi_start) break;
        width = g.s.edgeValue(g.cfg, e, width) orelse return null;
        size = g.s.edgeValue(g.cfg, e, size) orelse return null;
        b = e.from;
    }
    if (!is(g.code, width, 106)) return null;
    const args = g.s.uses[width - 1];
    const delta = literal(g.code, if (args.x == size) args.y else if (args.y == size) args.x else return null) orelse return null;
    if (delta == 0) return 0;
    if (delta == 1 and nonzero(g.s, g.cfg, g.code, g.entry.from, g.pitch)) return delta;
    return null;
}

fn root(g: Grid, id: u32) bool {
    return is(g.code, id, 35) and g.code[id - 1].aux == 0 and g.code[id - 1].arg == g.anchor;
}

fn origin(g: Grid, id: u32) bool {
    const base = g.initial(id) orelse id;
    if (g.root(base)) return true;
    if (!is(g.code, base, 106)) return false;
    const sum = g.s.uses[base - 1];
    return g.root(sum.x) and (literal(g.code, sum.y) orelse return false) <= g.padding;
}

fn record(g: Grid, ptr: u32, len: u32) ?u32 {
    const extra = g.trailer(len) orelse return null;
    var at = ptr;
    // A clamped predecessor uses the current record at index zero.
    if (is(g.code, at, 27)) {
        const sel = g.s.uses[at - 1];
        if (sel.z != g.index or !is(g.code, sel.x, 107)) return null;
        const diff = g.s.uses[sel.x - 1];
        if (diff.x != sel.y or diff.y != len) return null;
        at = sel.y;
    }
    if (!is(g.code, at, 106)) return null;
    const u = g.s.uses[at - 1];
    if (!g.origin(u.x) or !is(g.code, u.y, 108)) return null;
    const mul = g.s.uses[u.y - 1];
    const scale = if (mul.x == g.index) mul.y else if (mul.y == g.index) mul.x else return null;
    if (scale == len) return 0;
    if (ptr == at and g.initial(scale) == g.pitch) return extra;
    return null;
}

// Reuse the ordinary scalar and symbolic access verifier, including
// backedges in the consumer. A forwarded slice must have the same
// pointer and length on every path into the next function.
fn visit(a: A, r: *Report.Report, funcs: anytype, memories: anytype, ctx: Inference.Context, layout: Layout, starts: []const usize, addresses: []const u32, frames: anytype, replaces: []const u64, caller: usize, pc: usize, w: Slice.Witness, depth: u8) anyerror!void {
    if (depth == 0) return;
    const target = funcs[caller].lowered.?.code.items[pc].arg;
    const edges = layout.callers[target].items;
    if (ctx.old[target].external or edges.len != 1 or edges[0].caller != caller or edges[0].pc != pc) return;
    const memory = r.reservation_sources[w.reservation].memory;
    const fx = ctx.effects[target];
    if ((fx.rewinds | replaces[target]) & Inference.bit(memory) != 0) return;
    const s = fx.ssa orelse return;
    const body = funcs[target].lowered orelse return;
    const input = w.input;
    const needed = for (r.sites.items[starts[target]..starts[target + 1]]) |site| {
        if (site.memory == memory and !site.imported_memory and !site.live_allocation) break true;
    } else false;
    if (needed) try Slice.replay(a, r, funcs, memories, ctx, starts, addresses, frames, target, memory, w);
    for (body.code.items, 0..) |op, j| {
        if (op.op != 16) continue;
        const args = s.uses[j].args;
        for (args, 0..) |ptr, x| {
            if (s.parameter(ptr) != s.phi_start + input.ptr) continue;
            for (args, 0..) |size, y| {
                if (x == y or s.parameter(size) != s.phi_start + input.len) continue;
                var child = w;
                child.input.ptr = @intCast(x);
                child.input.len = @intCast(y);
                try visit(a, r, funcs, memories, ctx, layout, starts, addresses, frames, replaces, target, j, child, depth - 1);
            }
        }
    }
}

fn countdown(code: []const IR.Inst, s: SSA, cfg: Graph, pre: u32, count: u32, pitch: u32, anchor: u32, pad: u32) ?Grid {
    const out = cfg.blocks[pre].outgoing;
    if (out.len != 1 or out[0].kind != .next) return null;
    const b = out[0].to;
    const loop = cfg.blocks[b];
    if (loop.incoming.len != 2 or loop.outgoing.len != 2) return null;
    const back = loop.outgoing[0];
    if (back.kind != .yes or back.to != b) return null;
    const index = s.blocks[b].condition;
    if (!is(code, index, 107)) return null;
    const sub = s.uses[index - 1];
    if (literal(code, sub.y) != 1 or s.edgeValue(cfg, back, sub.x) != index or s.edgeValue(cfg, out[0], sub.x) != count) return null;
    if (!nonzero(s, cfg, code, pre, count)) return null;
    return .{ .s = s, .cfg = cfg, .code = code, .entry = out[0], .back = back, .index = index, .pitch = pitch, .anchor = anchor, .padding = pad };
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, memories: anytype, ctx: Inference.Context, layout: Layout, starts: []const usize, addresses: []const u32, frames: anytype, replaces: []const u64) !void {
    reservations: for (r.reservation_sources, 0..) |res, i| {
        if (res.kind != .reserve) continue;
        const f = res.function_index;
        const code = (funcs[f].lowered orelse continue).code.items;
        const fx = ctx.effects[f];
        const s = fx.ssa orelse continue;
        const cfg = fx.graph.?;
        const pc = res.instruction_index;
        const mask = Inference.bit(res.memory);
        const action = ctx.effects[code[pc].arg];
        if (action.kind != .range or action.changes != 0 or action.rewinds != 0) continue;
        const request = s.uses[pc];
        if (!is(code, request.x, 35) or code[request.x - 1].aux != 0) continue;
        const anchor = code[request.x - 1].arg;
        if (anchor >= r.initial_objects.len) continue;
        const obj = r.initial_objects[anchor] orelse continue;
        if (r.static_objects[obj].memory != res.memory) continue;
        const view = for (r.relative_views, 0..) |v, j| {
            if (v.flexible and v.anchor == anchor) break @as(u32, @intCast(j));
        } else continue;
        const pre = cfg.block_at[pc];
        var product = request.y;
        var pad: u32 = 0;
        if (is(code, product, 106)) {
            const add = s.uses[product - 1];
            pad = literal(code, add.x) orelse continue;
            product = add.y;
        }
        if (!is(code, product, 16)) continue;
        const checked = ctx.effects[code[product - 1].arg];
        if (checked.kind != .checked_product or checked.bound > std.math.maxInt(u32) - pad) continue;
        const factors = s.uses[product - 1];
        const grid = countdown(code, s, cfg, pre, factors.y, factors.x, anchor, pad) orelse continue;
        const loop = cfg.blocks[grid.back.from];
        // The reservation dominates the loop. Keep the same binding
        // through the final call and every trip around the backedge.
        for (code[cfg.blocks[pre].start..loop.end], cfg.blocks[pre].start..) |op, j| {
            if (j == pc) continue;
            if (op.op == 36 and (ctx.aliases[op.arg] & Inference.globalBit(anchor) != 0 or ctx.cursors[op.arg] & mask != 0)) continue :reservations;
            if (op.op == 16) {
                const callee = ctx.effects[op.arg];
                if (callee.changes & Inference.globalBit(anchor) != 0 or (replaces[op.arg] | callee.rewinds) & mask != 0) continue :reservations;
            }
        }
        for (code[loop.start..loop.end], loop.start..) |op, j| {
            if (op.op != 16) continue;
            const args = s.uses[j].args;
            for (args, 0..) |ptr, x| for (args, 0..) |len, y| {
                if (x == y) continue;
                const extra = grid.record(ptr, len) orelse continue;
                const input = Slice.Input{ .ptr = @intCast(x), .len = @intCast(y), .trailing = extra, .prefix = 0, .nullable = false };
                try visit(a, r, funcs, memories, ctx, layout, starts, addresses, frames, replaces, f, j, .{ .reservation = i, .grid_view = view, .input = input }, 8);
            };
        }
    }
}
