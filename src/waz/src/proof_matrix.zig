//! A moving row pointer and a column counter can borrow one contiguous
//! frame. Compare their recurrences at the two loop headers, then discharge
//! the byte demand once at the actual dominating reservation.
const std = @import("std");
const Address = @import("ssa_address.zig");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Context = @import("inference.zig").Context;
const Need = @import("proof_cursor.zig").Need;
const Matrix = @This();

code: []const Inst,
s: SSA,
cfg: Graph,
fuel: usize = 4096,

const Loop = struct { entry: Graph.Edge, back: Graph.Edge };
const Axis = struct { index: u32, limit: u32 };
pub const Walk = struct {
    base: u32,
    columns: u32,
    rows: u32,
    stride: u32,
    preheader: u32,
    last: u32,
};

fn scalar(x: Address) ?u32 {
    return if (x.bias == 0 and x.len == 1 and x.terms[0].scale == 1 and x.terms[0].id < Address.global_tag) x.terms[0].id else null;
}

// Require the same expression on every path, including paths that
// traverse a nested cycle before reaching the requested header.
fn at(m: *Matrix, block: u32, form: Address, stop: u32) ?Address {
    var paths: Address.Trace(1) = .{};
    paths.start(block, .{form});
    var result: ?Address = null;
    while (paths.nextLocal(m.code, m.s, m.cfg, &m.fuel, stop) catch return null) |tuple| {
        if (result) |old| if (!old.equal(&tuple[0])) return null;
        result = tuple[0];
    }
    return result;
}

fn fromEdge(m: *Matrix, id: u32, edge: Graph.Edge, stop: u32) ?Address {
    const value = m.s.edgeValue(m.cfg, edge, id) orelse return null;
    return m.at(edge.from, Address.init(m.code, m.s, value, 0) catch return null, stop);
}

fn carried(m: *Matrix, l: Loop, id: u32) bool {
    return scalar(m.fromEdge(id, l.back, l.back.to) orelse return false) == id;
}

fn loop(m: *const Matrix, edge: Graph.Edge) ?Loop {
    if (edge.from < edge.to or edge.to == 0 or !m.cfg.blocks[edge.from].reachable) return null;
    var entry: ?Graph.Edge = null;
    var latch = false;
    // A reservation outside this interval must dominate every iteration.
    for (edge.to..edge.from + 1) |b| {
        for (m.cfg.blocks[b].incoming) |k| {
            const e = m.cfg.edges[k];
            if (!m.cfg.blocks[e.from].reachable) continue;
            if (e.from > edge.from) return null;
            if (e.from < edge.to) {
                if (b != edge.to or entry != null) return null;
                entry = e;
            } else if (b == edge.to) {
                if (latch or !std.meta.eql(edge, e)) return null;
                latch = true;
            }
        }
    }
    return if (latch) .{ .entry = entry orelse return null, .back = edge } else null;
}

// The latch must compare the next counter, not the previous one.
// A post-tested walk needs a separate proof of a positive trip count.
fn axis(m: *Matrix, l: Loop) ?Axis {
    const e = l.back;
    var buf: [8]SSA.Condition = undefined;
    const rules = m.s.conditions(m.cfg, m.code, e, &buf) orelse return null;
    for (rules) |rule| {
        const cmp = @import("ssa_order.zig").Comparison.fromCondition(m.code, m.s, rule) orelse continue;
        if (!cmp.strict) continue;
        const low = m.at(e.from, Address.init(m.code, m.s, cmp.low, 0) catch continue, e.to) orelse continue;
        if (low.bias != 1 or low.len != 1 or low.terms[0].scale != 1) continue;
        const index = low.terms[0].id;
        const update = m.fromEdge(index, e, e.to) orelse continue;
        if (!update.equal(&low)) continue;
        const high = m.at(e.from, Address.init(m.code, m.s, cmp.high, 0) catch continue, e.to) orelse continue;
        const limit = scalar(high) orelse continue;
        if (!m.carried(l, limit)) continue;
        const zero = m.fromEdge(index, l.entry, 0) orelse continue;
        if (zero.len != 0 or zero.bias != 0) continue;
        return .{ .index = index, .limit = limit };
    }
    return null;
}

// A normal continuation after an integer division or remainder implies
// its denominator was nonzero. A homogeneous multiple of one parameter
// can be nonzero only when that parameter was nonzero. Only unconditional
// operations in the entry block of the actual callee qualify.
fn requiresNonzero(funcs: anytype, ctx: Context, callee: usize, slot: usize) bool {
    const fx = ctx.effects[callee];
    const s = fx.ssa orelse return false;
    const g = fx.graph orelse return false;
    if (g.blocks[0].incoming.len != 0 or slot >= s.params) return false;
    const code = funcs[callee].lowered.?.code.items;
    for (code[0..g.blocks[0].end], 0..) |op, pc| {
        if (op.op < 109 or op.op > 112) continue;
        const d = Address.init(code, s, s.uses[pc].y, 0) catch continue;
        if (d.bias == 0 and d.len == 1 and d.terms[0].id == s.phi_start + slot) return true;
    }
    return false;
}

// Every path to the use must cross a success edge for this exact
// operand. A latch may revisit a block, but cannot be the only evidence.
fn positive(m: *Matrix, funcs: anytype, ctx: Context, n: Need, pre: u32, value: u32) bool {
    const fact = ctx.relative.?[n.f][value];
    if (fact.low > fact.high) return false;
    if (fact.low != 0) return true;
    const want = Address.init(m.code, m.s, value, 0) catch return false;
    var queue: [128]u32 = undefined;
    queue[0] = n.block;
    var len: usize = 1;
    var cursor: usize = 0;
    var hit = false;
    paths: while (cursor < len) : (cursor += 1) {
        const b = queue[cursor];
        if (b <= pre) return false;
        const blk = m.cfg.blocks[b];
        const stop = if (b == n.block) n.until orelse return false else blk.end;
        for (blk.start..stop) |i| {
            const op = m.code[i];
            if (op.op != 16) continue;
            for (m.s.uses[i].args, 0..) |arg, slot| {
                if (!requiresNonzero(funcs, ctx, op.arg, slot)) continue;
                const form = Address.init(m.code, m.s, arg, 0) catch continue;
                const source = m.at(b, form, pre) orelse continue;
                if (source.equal(&want)) {
                    hit = true;
                    continue :paths;
                }
            }
        }
        for (blk.incoming) |k| {
            const from = m.cfg.edges[k].from;
            if (!m.cfg.blocks[from].reachable or std.mem.indexOfScalar(u32, queue[0..len], from) != null) continue;
            if (len == queue.len) return false;
            queue[len] = from;
            len += 1;
        }
    }
    return hit;
}

// Substitute the inner access into the outer induction. At row y the
// pointer is base + y * pitch, and the largest column ends at pitch.
// The product and the two increments are exact before i32 narrowing.
fn match(m: *Matrix, funcs: anytype, ctx: Context, n: Need, outer: Loop, inner: Loop) ?Walk {
    const h = outer.back.to;
    const pre = outer.entry.from;
    const col = m.axis(inner) orelse return null;
    const row = m.axis(outer) orelse return null;
    const addr = Address.init(m.code, m.s, n.id, 0) catch return null;
    const access = m.at(n.block, addr, inner.back.to) orelse return null;
    if (access.len != 2) return null;
    const i: usize = if (access.terms[0].id == col.index) 0 else 1;
    if (access.terms[i].id != col.index or access.terms[1 - i].scale != 1) return null;
    const stride = access.terms[i].scale;
    if (@as(u64, access.bias) + n.end > stride) return null;
    const ptr = access.terms[1 - i].id;
    if (!m.carried(inner, ptr)) return null;
    const base = scalar(m.fromEdge(ptr, inner.entry, h) orelse return null) orelse return null;
    const width = scalar(m.fromEdge(col.limit, inner.entry, h) orelse return null) orelse return null;
    if (!m.carried(outer, width)) return null;
    const x = m.s.edgeValue(m.cfg, outer.entry, width) orelse return null;
    const y = m.s.edgeValue(m.cfg, outer.entry, row.limit) orelse return null;
    const start = m.s.edgeValue(m.cfg, outer.entry, base) orelse return null;
    const after = m.fromEdge(base, outer.back, h) orelse return null;
    var delta = after;
    delta.insert(base, 0 -% @as(u32, 1)) catch return null;
    // Each term of the increment must be invariant across the outer
    // loop, even if the first iteration happens to have the right pitch.
    for (delta.terms[0..delta.len]) |term| {
        if (term.id >= Address.global_tag or !m.carried(outer, term.id)) return null;
    }
    const pitch = delta.incoming(m.code, m.s, m.cfg, outer.entry) catch return null;
    var target = Address{};
    target.add(m.code, m.s, x, stride) catch return null;
    if (!pitch.equal(&target)) return null;
    const facts = ctx.relative.?[n.f];
    if (@as(u64, facts[x].high) * stride > std.math.maxInt(u32) or
        @as(u64, facts[x].high) * stride * facts[y].high > std.math.maxInt(u32)) return null;
    if (!m.positive(funcs, ctx, n, pre, x) or !m.positive(funcs, ctx, n, pre, y)) return null;
    return .{ .base = start, .columns = x, .rows = y, .stride = stride, .preheader = pre, .last = outer.back.from };
}

pub fn find(funcs: anytype, ctx: Context, n: Need) ?Walk {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph orelse return null;
    if (!cfg.cyclic or n.id == 0 or n.end == 0 or cfg.blocks[0].incoming.len != 0) return null;
    const code = funcs[n.f].lowered.?.code.items;
    var m = Matrix{ .code = code, .cfg = cfg, .s = fx.ssa orelse return null };
    var inner: ?Graph.Edge = null;
    var outer: ?Graph.Edge = null;
    for (cfg.edges) |e| {
        if (e.to > n.block or e.from < n.block or !cfg.blocks[e.from].reachable) continue;
        if (inner == null or e.to > inner.?.to) {
            outer = inner;
            inner = e;
        } else if (outer == null or e.to > outer.?.to) outer = e;
    }
    const rows = m.loop(outer orelse return null) orelse return null;
    const cols = m.loop(inner orelse return null) orelse return null;
    if (rows.back.to >= cols.back.to or rows.back.from <= cols.back.from) return null;
    return m.match(funcs, ctx, n, rows, cols);
}
