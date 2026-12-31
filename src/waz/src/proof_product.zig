//! Bounds for mixed-radix offsets in a checked allocation. Each term
//! consumes one factor of the length. Constants such as the row pitch
//! are tied to SSA values evaluated once at entry, even inside loops.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Context = @import("inference.zig").Context;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Phase = @import("proof_residues.zig").Phase;
const Need = @import("proof_cursor.zig").Need;
const Order = @import("ssa_order.zig");
const Product = @This();

const Value = SSA.BlockValue;
const Terms = struct {
    offsets: [8]Value = undefined,
    len: usize = 0,
    base: u32,
    found: bool = false,
};

a: std.mem.Allocator,
ctx: Context,
f: usize,
code: []const Inst,
s: SSA,
cfg: Graph,
facts: []const @import("proof_dataflow.zig").Relative,
fuel: usize = 4096,

fn next(p: *Product) bool {
    if (p.fuel == 0) return false;
    p.fuel -= 1;
    return true;
}

fn source(p: *Product, v: Value) !?Value {
    return p.s.uniqueSource(p.a, p.cfg, v, &p.fuel);
}

fn entry(p: *Product, b: u32, id: u32, expected: u32) !bool {
    const root = try p.source(.{ .block = b, .id = id }) orelse return false;
    return root.block == 0 and root.id == expected;
}

fn boundedBy(p: *Product, block: u32, id: u32, limit: u32) !bool {
    if (try p.entry(block, id, limit)) return true;
    return Order.atMostParameter(p.a, p.code, p.s, p.cfg, .{ .block = block, .id = id }, limit, &p.fuel);
}

fn collect(p: *Product, v: Value, terms: *Terms, depth: u8) !bool {
    if (depth == 0 or !p.next() or v.id == 0 or v.id >= p.facts.len) return false;
    const root = try p.source(v) orelse v;
    if (root.block == 0 and root.id == terms.base) {
        if (terms.found) return false;
        terms.found = true;
        return true;
    }
    if (root.id <= p.code.len and p.code[root.id - 1].op == 106) {
        const u = p.s.uses[root.id - 1];
        return try p.collect(.{ .block = root.block, .id = u.x }, terms, depth - 1) and
            try p.collect(.{ .block = root.block, .id = u.y }, terms, depth - 1);
    }
    if (terms.len == terms.offsets.len) return false;
    terms.offsets[terms.len] = root;
    terms.len += 1;
    return true;
}

// Turn byte ends into a count of records, including a partial last
// record. An overflowing byte demand cannot fit an exact u32 extent.
fn requiredRecords(bias: u32, end: u32, stride: u32) ?u32 {
    if (stride == 0 or end == 0) return null;
    const bytes = std.math.add(u32, bias, end) catch return null;
    return 1 + (bytes - 1) / stride;
}

// Include the distance already provided by a nonwrapping increment
// or decrement. The comparison constrains the resulting operands.
fn enough(p: *Product, order: Order.Comparison, delta: u32, width: u32) bool {
    if (@as(u64, delta) + @intFromBool(order.strict) >= width) return true;
    const residue = p.ctx.effects[p.f].residues;
    return order.minimumGap(p.code, p.s, residue) + delta >= width;
}

// On an edge that permits a batch, normalize either operand order to
// index + advance <= count. A wrapping add does not imply that order.
// Match the incoming SSA index before walking any further predecessors.
fn allowsBatch(p: *Product, e: Graph.Edge, index: u32, limit: u32, width: u32) !bool {
    var buf: [8]SSA.Condition = undefined;
    const rules = p.s.conditions(p.cfg, p.code, e, &buf) orelse return false;
    const range = p.facts[index];
    if (range.low > range.high) return false;
    for (rules) |rule| {
        const order = Order.Comparison.fromCondition(p.code, p.s, rule) orelse continue;
        const low = order.low;
        const high = order.high;
        if (low == index) {
            if (p.enough(order, 0, width) and try p.boundedBy(e.from, high, limit)) return true;
            // index <= count - batch. If the subtraction could borrow,
            // the comparison says nothing about available capacity.
            const block = p.cfg.blocks[e.from];
            if (high > block.start and high <= block.end and p.code[high - 1].op == 107) {
                const sub = p.s.uses[high - 1];
                if (sub.x == 0 or sub.y == 0 or !try p.boundedBy(e.from, sub.x, limit)) continue;
                const count = p.facts[sub.x];
                const batch = p.facts[sub.y];
                if (count.low <= count.high and batch.low <= batch.high and
                    count.low >= batch.high and p.enough(order, batch.low, width)) return true;
            }
        }
        if (low <= p.cfg.blocks[e.from].start or low > p.cfg.blocks[e.from].end or p.code[low - 1].op != 106) continue;
        const add = p.s.uses[low - 1];
        const other = if (add.x == index) add.y else if (add.y == index) add.x else continue;
        if (other == 0 or other >= p.facts.len) continue;
        const delta = p.facts[other];
        if (delta.low > delta.high or !p.enough(order, delta.low, width)) continue;
        if (range.high > std.math.maxInt(u32) - delta.high) {
            // The interval can include unreachable values near the word
            // ceiling. Deduct only the known remainder above the last
            // compatible index. An unknown phase gives no extra room.
            const x = Phase.of(p.code, p.s, p.ctx.effects[p.f].residues, index);
            const gap = x.minimumGap(Phase.fixed(std.math.maxInt(u32)), false);
            if (gap < delta.high) continue;
        }
        if (try p.boundedBy(e.from, high, limit)) return true;
    }
    return false;
}

// Establish index + width <= limit. Keep one obligation for each
// incoming index before merging at the loop header.
fn below(p: *Product, funcs: anytype, v: Value, limit: u32, width: u32) !bool {
    const count = p.facts[limit];
    if (count.low > count.high) return false;
    var work: std.array_hash_map.Auto(Value, void) = .empty;
    defer work.deinit(p.a);
    try work.put(p.a, v, {});
    var hit = false;
    var i: usize = 0;
    values: while (i < work.count()) : (i += 1) {
        if (!p.next()) return false;
        const x = work.keys()[i];
        const range = p.facts[x.id];
        if (width == 0 and p.s.parameter(x.id) == limit) {
            hit = true;
            continue;
        }
        if (range.low <= range.high and @as(u64, range.high) + width <= count.low) {
            hit = true;
            continue;
        }
        if (x.block == 0 and x.id -% p.s.phi_start >= p.s.params and x.id -% p.s.phi_start < p.s.locals and width <= count.low) {
            hit = true;
            continue;
        }
        // min_u(i, count - d) + width <= count if width <= d <= count.
        // The subtraction can use a different d on each iteration. Only
        // the minuend must still denote the original count.
        if (width <= count.low) {
            const ends = @import("proof_minimum.zig").operands(funcs, p.ctx, p.code, p.s, x.id) orelse [2]u32{ x.id, x.id };
            for (ends) |e| {
                if (e == 0 or e > p.code.len or p.code[e - 1].op != 107) continue;
                const diff = p.s.uses[e - 1];
                if (diff.y == 0 or diff.y >= p.facts.len) continue;
                const tail = p.facts[diff.y];
                if (tail.low > tail.high or tail.low < width or tail.high > count.low) continue;
                if (try p.entry(x.block, diff.x, limit)) {
                    hit = true;
                    continue :values;
                }
            }
        }
        if (x.block == 0 or x.id < p.s.phi_start) return false;
        var any = false;
        for (p.cfg.blocks[x.block].incoming) |k| {
            const e = p.cfg.edges[k];
            if (!p.cfg.blocks[e.from].reachable) continue;
            const id = p.s.edgeValue(p.cfg, e, x.id) orelse return false;
            any = true;
            if (try p.allowsBatch(e, id, limit, width)) {
                hit = true;
                continue;
            }
            try work.put(p.a, .{ .block = e.from, .id = id }, {});
        }
        if (!any) return false;
    }
    return hit;
}

const Quotient = struct { index: Value, divisor: u32 };

// Equality with floor(x/d) only needs the unsigned operation and its
// actual divisor. Wasm masks shift counts to the low five bits.
fn quotient(p: *Product, v: Value) ?Quotient {
    if (v.id == 0 or v.id > p.code.len) return null;
    const u = p.s.uses[v.id - 1];
    if (u.x == 0 or u.y == 0 or u.y > p.code.len or p.code[u.y - 1].op != 65) return null;
    const imm = p.code[u.y - 1].arg;
    const d: u32 = switch (p.code[v.id - 1].op) {
        110 => if (imm != 0) imm else return null,
        118 => @as(u32, 1) << @truncate(imm),
        else => return null,
    };
    return .{ .index = .{ .block = v.block, .id = u.x }, .divisor = d };
}

// For positive n and d, 1 + floor((n - 1)/d) is ceil(n/d) in
// memory32 arithmetic. Bind both inputs through the actual SSA call.
fn roundedCount(p: *Product, funcs: anytype, length: u32, d: u32) ?u32 {
    if (length == 0 or length > p.code.len) return null;
    const call = p.code[length - 1];
    if (call.op != 16 or call.give != 1) return null;
    const args = p.s.uses[length - 1].args;
    const body = (funcs[call.arg].lowered orelse return null).code.items;
    const fx = p.ctx.effects[call.arg];
    const s = fx.ssa orelse return null;
    const cfg = fx.graph orelse return null;
    if (cfg.blocks[0].incoming.len != 0) return null;
    var count: ?u32 = null;
    for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        const result = s.returnValue(e, 1, 0) orelse return null;
        if (result == 0 or result > body.len or body[result - 1].op != 106) return null;
        const sum = s.uses[result - 1];
        if (sum.y == 0 or sum.y > body.len or body[sum.y - 1].op != 65 or body[sum.y - 1].arg != 1) return null;
        if (sum.x == 0 or sum.x > body.len or body[sum.x - 1].op != 110) return null;
        const div = s.uses[sum.x - 1];
        if (div.x == 0 or div.x > body.len or body[div.x - 1].op != 107) return null;
        const sub = s.uses[div.x - 1];
        if (sub.y == 0 or sub.y > body.len or body[sub.y - 1].op != 65 or body[sub.y - 1].arg != 1) return null;
        const a = (s.parameter(sub.x) orelse return null) - s.phi_start;
        const b = (s.parameter(div.y) orelse return null) - s.phi_start;
        if (a >= args.len or b >= args.len or args[a] == 0 or args[b] == 0) return null;
        if (args[b] > p.code.len or p.code[args[b] - 1].op != 65 or p.code[args[b] - 1].arg != d) return null;
        const n = p.facts[args[a]];
        if (n.low == 0 or n.low > n.high) return null;
        if (count != null and count.? != args[a]) return null;
        count = args[a];
    }
    return count;
}

fn dimension(p: *Product, funcs: anytype, v: Value, stride: u32, count: u32) !bool {
    const outer = p.quotient(v);
    const product = if (outer) |q| try p.source(q.index) orelse return false else v;
    if (product.id > p.code.len or p.code[product.id - 1].op != 108) return false;
    const m = p.s.uses[product.id - 1];
    for ([_]u32{ m.x, m.y }, [_]u32{ m.y, m.x }) |unit, index| {
        if (index == 0 or !try p.entry(product.block, unit, stride)) continue;
        const x = Value{ .block = product.block, .id = index };
        if (outer) |q| {
            // floor(i * stride / d) <= floor(i / d) * stride
            // requires a multiple of d. A wrapping product can only
            // decrease the left side, so this remains an upper bound.
            if (!std.math.isPowerOfTwo(q.divisor)) continue;
            const phase = Phase.of(p.code, p.s, p.ctx.effects[p.f].residues, index);
            if (phase.bits < @ctz(q.divisor) or phase.residue & (q.divisor - 1) != 0) continue;
            const original = p.roundedCount(funcs, count, q.divisor) orelse continue;
            if (try p.below(funcs, x, original, 1)) return true;
        } else {
            if (try p.below(funcs, x, count, 1)) return true;
            const inner = p.quotient(try p.source(x) orelse continue) orelse continue;
            const original = p.roundedCount(funcs, count, inner.divisor) orelse continue;
            if (try p.below(funcs, inner.index, original, 1)) return true;
        }
    }
    return false;
}

// Peel one dimension. Since count * stride is exact, the maximum
// index times stride plus a whole inner stride fits without wrapping.
fn fits(p: *Product, funcs: anytype, terms: *const Terms, mask: u8, length: u32, end: u32) !bool {
    if (!p.next() or length == 0 or length >= p.facts.len) return false;
    if (mask == 0) return end <= p.facts[length].low;
    if (@popCount(mask) == 1 and try p.below(funcs, terms.offsets[@ctz(mask)], length, end)) return true;
    if (length > p.code.len or p.code[length - 1].op != 108) return false;
    const product = p.s.uses[length - 1];
    if (product.x == 0 or product.y == 0) return false;
    const left = p.facts[product.x];
    const right = p.facts[product.y];
    if (left.low > left.high or right.low > right.high or @as(u64, left.high) * right.high > std.math.maxInt(u32)) return false;
    for (terms.offsets[0..terms.len], 0..) |v, i| {
        const bit = @as(u8, 1) << @intCast(i);
        if (mask & bit == 0) continue;
        for ([_]u32{ product.x, product.y }, [_]u32{ product.y, product.x }) |stride, count| {
            if (!try p.dimension(funcs, v, stride, count)) continue;
            if (try p.fits(funcs, terms, mask ^ bit, stride, end)) return true;
        }
    }
    return false;
}

pub const Indexed = struct {
    base: u32,
    count: u32,
    stride: u32,
    upper: u32 = std.math.maxInt(u32),
    excess: u32 = 0,
    carried: bool = false,
    rows: ?u32 = null,
};

// The bound on the count must hold on entry or be established on
// every path reaching this use. A later check or a check of a changed
// loop variable cannot bound the entry parameter.
fn exactScale(p: *Product, root: Value, count: u32, stride: u32) !bool {
    const ceiling = std.math.maxInt(u32) / stride;
    return try p.guardedHigh(root, count, ceiling) != null;
}

// Find a common unsigned ceiling on every reaching edge. The guarded
// value must be a copy of the same parameter through all loop latches.
fn guardedHigh(p: *Product, root: Value, count: u32, ceiling: u32) !?u32 {
    const initial = p.facts[count];
    if (initial.low <= initial.high and initial.high <= ceiling) return initial.high;
    var work: std.array_hash_map.Auto(u32, void) = .empty;
    defer work.deinit(p.a);
    try work.put(p.a, root.block, {});
    var hit = false;
    var high: u32 = 0;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        const id = work.keys()[i];
        const block = p.cfg.blocks[id];
        const stop = if (id == root.block) root.id - 1 else block.end;
        for (block.start..stop) |pc| {
            const op = p.code[pc];
            if (op.op != 16) continue;
            const target = p.ctx.old[op.arg];
            if (!target.has_exit) continue;
            for (p.s.uses[pc].args, target.returned_args) |arg, post| {
                if (post.lo <= post.hi and post.hi <= ceiling and p.s.parameter(arg) == count) {
                    hit = true;
                    high = @max(high, post.hi);
                    continue :paths;
                }
            }
        }
        if (id == 0) return null;
        for (block.incoming) |k| {
            const edge = p.cfg.edges[k];
            const pred = edge.from;
            if (!p.cfg.blocks[pred].reachable) continue;
            var buf: [8]SSA.Condition = undefined;
            const rules = p.s.conditions(p.cfg, p.code, edge, &buf) orelse &.{};
            var bounded = false;
            for (rules) |rule| {
                const order = Order.Comparison.fromCondition(p.code, p.s, rule) orelse continue;
                if (p.s.parameter(order.low) != count or order.high >= p.facts.len) continue;
                const limit = p.facts[order.high];
                if (limit.low > limit.high) continue;
                const gap = order.minimumGap(p.code, p.s, p.ctx.effects[p.f].residues);
                if (gap > limit.high) continue;
                const bound = limit.high - @as(u32, @intCast(gap));
                if (bound <= ceiling) {
                    bounded = true;
                    high = @max(high, bound);
                    hit = true;
                    break;
                }
            }
            if (!bounded) try work.put(p.a, pred, {});
        }
    }
    return if (hit) high else null;
}

pub fn parameterHigh(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, slot: usize, ceiling: u32) !?u32 {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const b = cfg.blocks[n.block];
    const root: u32 = if (n.id >= s.phi_start) @intCast(b.start + 1) else n.id;
    if (root <= b.start or root > b.end or slot >= s.params or cfg.blocks[0].incoming.len != 0) return null;
    var p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = funcs[n.f].lowered.?.code.items, .s = s, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    return p.guardedHigh(.{ .block = n.block, .id = root }, s.phi_start + @as(u32, @intCast(slot)), ceiling);
}

// Capacity beyond count * stride required by this access. Include the
// whole access when the induction only proves a non-strict upper bound.
fn headroom(p: *Product, funcs: anytype, x: Value, count: u32, stride: u32, bytes: u32, records: u32) !?u32 {
    if (try p.below(funcs, x, count, records)) return 0;
    if (records > 1 and try p.below(funcs, x, count, 1)) return bytes - stride;
    if (try p.below(funcs, x, count, 0)) return bytes;
    return null;
}

// Normalize base + (row * pitch + column + skip * pitch) * stride.
// Each index must fit its own dimension, including the complete trailing
// field. A bound on the flattened address alone would permit row spill.
fn rectangular(p: *Product, funcs: anytype, n: Need, form: @import("ssa_address.zig"), base_index: usize, slot: u32, carried: bool, out: *std.ArrayList(Indexed)) !void {
    const terms = form.terms[0..form.len];
    const block = p.cfg.blocks[n.block];
    for (terms, 0..) |mul, i| {
        if (i == base_index or mul.id <= block.start or mul.id > block.end or p.code[mul.id - 1].op != 108) continue;
        const records = requiredRecords(form.bias, n.end, mul.scale) orelse continue;
        const pair = p.s.uses[mul.id - 1];
        for ([_]u32{ pair.x, pair.y }, [_]u32{ pair.y, pair.x }) |unit, y| {
            const pitch = p.s.parameter(unit) orelse continue;
            if (y == 0 or y >= p.facts.len) continue;
            const width = p.facts[pitch];
            if (width.low > width.high) continue;
            const row_bytes = std.math.mul(u32, width.high, mul.scale) catch continue;
            for (terms, 0..) |col, j| {
                if (j == i or j == base_index or col.id >= p.facts.len or col.scale != mul.scale) continue;
                var rows: u32 = 1;
                if (form.len == 4) {
                    const delta = for (terms, 0..) |term, k| {
                        if (k != base_index and k != i and k != j) break term;
                    } else unreachable;
                    if (p.s.parameter(delta.id) != pitch or delta.scale % mul.scale != 0) continue;
                    rows = std.math.add(u32, rows, delta.scale / mul.scale) catch continue;
                }
                if (!try p.below(funcs, .{ .block = n.block, .id = col.id }, pitch, records)) continue;
                for (0..p.s.params) |k| {
                    const count = p.s.phi_start + @as(u32, @intCast(k));
                    const height = p.facts[count];
                    if (height.low > height.high) continue;
                    const bytes = std.math.mul(u32, row_bytes, height.high) catch continue;
                    if (!try p.below(funcs, .{ .block = n.block, .id = y }, count, rows)) continue;
                    try out.append(p.a, .{
                        .base = slot,
                        .count = pitch - p.s.phi_start,
                        .rows = @intCast(k),
                        .stride = mul.scale,
                        .upper = bytes,
                        .carried = carried,
                    });
                }
            }
        }
    }
}

// A global base plus a guarded subscript in records of fixed stride.
// Keep the anchor separate from the numeric factors of the byte demand.
pub fn anchored(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, anchors: []const bool, candidates: *std.ArrayList(Indexed)) !void {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const code = funcs[n.f].lowered.?.code.items;
    const b = cfg.blocks[n.block];
    if (n.id <= b.start or n.id > b.end or n.end == 0 or cfg.blocks[0].incoming.len != 0) return;
    var p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = code, .s = s, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    const Address = @import("ssa_address.zig");
    const form = Address.init(code, s, n.id, 0) catch return;
    if (form.len < 2 or form.len > 4) return;
    for (form.terms[0..form.len], 0..) |base, i| {
        if (base.scale != 1) continue;
        var carried = false;
        const slot = if (base.id >= Address.global_tag) base.id - Address.global_tag else blk: {
            const root = try p.source(.{ .block = n.block, .id = base.id }) orelse continue;
            if (root.id == 0 or root.id > code.len) continue;
            const op = code[root.id - 1];
            if (op.op != 35 or op.aux != 0) continue;
            // A block parameter may carry a snapshot from an earlier
            // iteration, even when its producer is in this block.
            carried = base.id != root.id or root.block != n.block;
            break :blk op.arg;
        };
        if (slot >= anchors.len or !anchors[slot]) continue;
        if (form.len > 2) {
            try p.rectangular(funcs, n, form, i, slot, carried, candidates);
            continue;
        }
        const index = form.terms[1 - i];
        if (index.id >= p.facts.len) continue;
        const records = requiredRecords(form.bias, n.end, index.scale) orelse continue;
        for (0..p.s.params) |arg| {
            const count = p.s.phi_start + @as(u32, @intCast(arg));
            const x = Value{ .block = n.block, .id = index.id };
            const excess = try p.headroom(funcs, x, count, index.scale, form.bias + n.end, records) orelse continue;
            if (!try p.exactScale(.{ .block = n.block, .id = n.id }, count, index.scale)) continue;
            const range = p.facts[count];
            if (range.low > range.high) continue;
            try candidates.append(a, .{
                .base = slot,
                .count = @intCast(arg),
                .stride = index.scale,
                .upper = range.high *| index.scale,
                .excess = excess,
                .carried = carried,
            });
        }
    }
}

// A second induction can carry the address itself. Candidate steps
// come from the incoming expressions. Prove ptr - i * step == base
// modulo 2^32 on every predecessor, then use the unsigned bound on i.
fn parallel(p: *Product, funcs: anytype, root: Value, end: u32) !?Indexed {
    const Address = @import("ssa_address.zig");
    const block = p.cfg.blocks[root.block];
    if (root.block == 0 or root.id < p.s.blocks[root.block].first) return null;
    for (block.incoming) |k| {
        const e = p.cfg.edges[k];
        if (e.from < root.block or !p.cfg.blocks[e.from].reachable) continue;
        const ptr = p.s.edgeValue(p.cfg, e, root.id) orelse continue;
        const advance = Address.init(p.code, p.s, ptr, 0) catch continue;
        if (advance.bias < end or advance.len != 1 or advance.terms[0].scale != 1) continue;
        const stride = advance.bias;
        for (0..p.s.locals) |slot| {
            if (!p.next()) return null;
            const index = p.s.blocks[root.block].first + @as(u32, @intCast(slot));
            const update = p.s.edgeValue(p.cfg, e, index) orelse continue;
            const bound = @import("proof_checked_loop.zig").upper(p.code, p.s, p.cfg, e, update) orelse continue;
            const count = try p.source(.{ .block = e.from, .id = bound }) orelse continue;
            if (count.block != 0 or count.id -% p.s.phi_start >= p.s.params) continue;
            const range = p.facts[count.id];
            if (range.low > range.high or range.high > std.math.maxInt(u32) / stride) continue;
            if (!try p.below(funcs, .{ .block = root.block, .id = index }, count.id, 1)) continue;
            var difference = Address.init(p.code, p.s, root.id, 0) catch continue;
            difference.add(p.code, p.s, index, 0 -% stride) catch continue;
            var trace: Address.Trace(1) = .{};
            trace.start(root.block, .{difference});
            var base: ?u32 = null;
            while (trace.next(p.code, p.s, p.cfg, &p.fuel) catch return null) |result| {
                const value = result[0];
                if (value.bias != 0 or value.len != 1 or value.terms[0].scale != 1) return null;
                const local = value.terms[0].id -% p.s.phi_start;
                if (local >= p.s.params or (base != null and base.? != local)) return null;
                base = local;
            }
            if (base) |local| return .{ .base = local, .count = count.id - p.s.phi_start, .stride = stride };
        }
    }
    return null;
}

// The cursor may skip updates on some paths. At the loop header its
// displacement is then between zero and index * stride. Establish this
// by induction on each latch separately, without ordering machine words
// across a possible wrap. The caller must still reserve count * stride.
fn lagging(p: *Product, funcs: anytype, value: Value, end: u32) !?Indexed {
    const head = try p.s.loopSource(p.a, p.cfg, value, &p.fuel) orelse return null;
    const h = head.block;
    if (h == 0 or head.id < p.s.blocks[h].first) return null;
    var base: ?u32 = null;
    var stride: u32 = 0;
    const edges = p.cfg.blocks[h].incoming;
    for (edges) |k| {
        const e = p.cfg.edges[k];
        if (!p.cfg.blocks[e.from].reachable) continue;
        const ptr = p.s.edgeValue(p.cfg, e, head.id) orelse return null;
        if (e.from < h) {
            const arg = try p.source(.{ .block = e.from, .id = ptr }) orelse return null;
            if (arg.block != 0 or arg.id -% p.s.phi_start >= p.s.params) return null;
            if (base != null and base.? != arg.id) return null;
            base = arg.id;
            continue;
        }
        const step = traceStep(p, h, head.id, e.from, ptr) orelse return null;
        stride = @max(stride, step.high);
    }
    if (stride < end or base == null) return null;

    candidates: for (p.s.blocks[h].live) |slot| {
        if (!p.next()) return null;
        const index = p.s.blocks[h].first + slot;
        var count: ?u32 = null;
        for (edges) |k| {
            const e = p.cfg.edges[k];
            if (!p.cfg.blocks[e.from].reachable or e.from < h) continue;
            const update = p.s.edgeValue(p.cfg, e, index) orelse continue :candidates;
            const upper = @import("proof_checked_loop.zig").upper(p.code, p.s, p.cfg, e, update) orelse continue :candidates;
            const source_value = try p.source(.{ .block = e.from, .id = upper }) orelse continue :candidates;
            const size = source_value.id;
            if (source_value.block != 0 or size -% p.s.phi_start >= p.s.params) continue :candidates;
            if (count != null and count.? != size) continue :candidates;
            count = size;
            const step = traceStep(p, h, index, e.from, update) orelse continue :candidates;
            if (step.low != 1 or step.high != 1) continue :candidates;
        }
        const n = count orelse continue;
        const range = p.facts[n];
        if (range.low > range.high or range.high > std.math.maxInt(u32) / stride) continue;
        // A nonnegative entry index covers displacement zero. The bound
        // also rules out wrapping an increment of one before the latch.
        if (!try p.below(funcs, .{ .block = h, .id = index }, n, 1)) continue;
        return .{ .base = base.? - p.s.phi_start, .count = n - p.s.phi_start, .stride = stride };
    }
    return null;
}

fn traceStep(p: *Product, h: u32, id: u32, from: u32, value: u32) ?struct { low: u32, high: u32 } {
    const Address = @import("ssa_address.zig");
    var trace: Address.Trace(1) = .{};
    trace.start(from, .{Address.init(p.code, p.s, value, 0) catch return null});
    var low: u32 = std.math.maxInt(u32);
    var high: u32 = 0;
    while (trace.nextAt(p.code, p.s, p.cfg, &p.fuel, h) catch return null) |tuple| {
        const a = tuple[0];
        if (a.len != 1 or a.terms[0].id != id or a.terms[0].scale != 1) return null;
        low = @min(low, a.bias);
        high = @max(high, a.bias);
    }
    return if (low <= high) .{ .low = low, .high = high } else null;
}

// Expose the two entry parameters of a bounded strided walk. Require
// exact scaling of the count independently of the caller's reservation.
pub fn indexed(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, candidates: *std.ArrayList(Indexed)) !void {
    return findIndexed(a, funcs, ctx, n, candidates, false);
}

// Consumers of this form must prove that the additional fixed bytes
// fit the same object and that the complete demand cannot wrap.
pub fn padded(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, candidates: *std.ArrayList(Indexed)) !void {
    return findIndexed(a, funcs, ctx, n, candidates, true);
}

fn findIndexed(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, candidates: *std.ArrayList(Indexed), comptime padding: bool) !void {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    if (n.id == 0 or n.end == 0 or cfg.blocks[0].incoming.len != 0) return;
    var p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = funcs[n.f].lowered.?.code.items, .s = fx.ssa.?, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    const value = Value{ .block = n.block, .id = n.id };
    const root = try p.source(value) orelse value;
    const form = @import("ssa_address.zig").init(p.code, p.s, root.id, 0) catch return;
    if (form.len != 2) {
        if (padding) return;
        if (try p.parallel(funcs, root, n.end)) |walk| {
            try candidates.append(a, walk);
        } else if (try p.lagging(funcs, value, n.end)) |walk| {
            try candidates.append(a, walk);
        } else if (try @import("proof_capped.zig").prove(&p, value, n.end)) |walk| try candidates.append(a, walk);
        return;
    }
    for (form.terms[0..2], 0..) |base, i| {
        const index = form.terms[1 - i];
        if (base.scale != 1 or index.id >= p.facts.len) continue;
        const records = requiredRecords(form.bias, n.end, index.scale) orelse continue;
        const id = try p.source(.{ .id = base.id, .block = root.block }) orelse continue;
        if (id.block != 0 or id.id -% p.s.phi_start >= p.s.params) continue;
        for (0..p.s.params) |slot| {
            const count = p.s.phi_start + @as(u32, @intCast(slot));
            const size = p.facts[count];
            // A zero count is admissible at entry if every path to
            // this access proves there is room for the entire record.
            if (count == id.id or size.low > size.high) continue;
            const x = Value{ .block = root.block, .id = index.id };
            const extra = if (padding)
                try p.headroom(funcs, x, count, index.scale, form.bias + n.end, records) orelse continue
            else if (try p.below(funcs, x, count, records)) 0 else continue;
            const ceiling = (std.math.maxInt(u32) - extra) / index.scale;
            const high = if (size.high <= ceiling) size.high else if (padding)
                try p.guardedHigh(root, count, ceiling) orelse continue
            else
                continue;
            try candidates.append(a, .{ .base = id.id - p.s.phi_start, .count = @intCast(slot), .stride = index.scale, .excess = extra, .upper = if (padding) high * index.scale else std.math.maxInt(u32) });
        }
    }
}

// Unlike a loop induction, both sides of this order can be dead by
// the time of the access. Compare their entry identities on the
// guarding edges, never the incidental contents of a reused local.
fn orderedParameters(p: *Product, block: u32, lower: u32, upper: u32) !bool {
    if (lower == upper) return true;
    var pending: std.array_hash_map.Auto(u32, void) = .empty;
    defer pending.deinit(p.a);
    try pending.put(p.a, block, {});
    var i: usize = 0;
    var found = false;
    while (i < pending.count()) : (i += 1) {
        const at = pending.keys()[i];
        if (at == 0 or !p.next()) return false;
        paths: for (p.cfg.blocks[at].incoming) |k| {
            const edge = p.cfg.edges[k];
            if (!p.cfg.blocks[edge.from].reachable) continue;
            var buf: [8]SSA.Condition = undefined;
            const rules = p.s.conditions(p.cfg, p.code, edge, &buf) orelse &.{};
            for (rules) |rule| {
                const order = Order.Comparison.fromCondition(p.code, p.s, rule) orelse continue;
                if (p.s.parameter(order.low) != lower or p.s.parameter(order.high) != upper) continue;
                found = true;
                continue :paths;
            }
            try pending.put(p.a, edge.from, {});
        }
    }
    return found;
}

// Attach an inclusive pointer ceiling to its entry
// index. The index can be bounded by another formal parameter. Its
// complete scaled value, anchor and bias must fit before subtracting
// a tail or using the comparison as an order over byte positions.
pub fn endpoints(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, base: u32, index: u32, stride: u32, bias: u32, excess: u32, candidates: *std.ArrayList(Indexed)) !void {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const b = cfg.blocks[n.block];
    if (stride == 0 or b.start == b.end or index -% s.phi_start >= s.params) return;

    var p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = funcs[n.f].lowered.?.code.items, .s = s, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    const room = std.math.sub(u32, std.math.maxInt(u32) - p.facts[base].high, @max(bias, excess)) catch return;
    const root = Value{ .block = n.block, .id = @intCast(b.start + 1) };
    for (0..s.params) |slot| {
        const count = s.phi_start + @as(u32, @intCast(slot));
        if (count == base) continue;
        if (!try p.orderedParameters(n.block, index, count)) continue;
        const high = try p.guardedHigh(root, count, room / stride) orelse continue;
        try candidates.append(a, .{ .base = base - s.phi_start, .count = @intCast(slot), .stride = stride, .excess = excess, .upper = high * stride });
    }
}

pub fn covers(a: std.mem.Allocator, funcs: anytype, ctx: Context, n: Need, base: u32, length: u32) !bool {
    const fx = ctx.effects[n.f];
    const cfg = fx.graph.?;
    if (base == 0 or length == 0 or cfg.blocks[0].incoming.len != 0) return false;
    var p = Product{ .a = a, .ctx = ctx, .f = n.f, .code = funcs[n.f].lowered.?.code.items, .s = fx.ssa.?, .cfg = cfg, .facts = ctx.relative.?[n.f] };
    var terms = Terms{ .base = base };
    if (!try p.collect(.{ .block = n.block, .id = n.id }, &terms, 16) or !terms.found) return false;
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(terms.len)) - 1);
    return p.fits(funcs, &terms, mask, length, n.end);
}
