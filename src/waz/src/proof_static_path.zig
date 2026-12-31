//! Prove static origins across joins without unrolling loop paths.
//! A demand is the byte position still needed modulo the record stride.
//! The absolute byte interval and physical backing are checked separately.
const std = @import("std");
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const Report = @import("proof_report.zig");
const Inst = @import("stack_ir.zig").Inst;
const Relative = @import("proof_dataflow.zig").Relative;
const SSA = @import("ssa_ir.zig");

const Replay = @import("proof_scalar_slice.zig");
// Possible first bytes form a circular interval modulo the record size.
// Keep its spread across calls and joins. A final interval that may cross
// the row boundary cannot justify a multi-byte load or store.
const Field = struct {
    start: u32,
    spread: u32 = 0,

    fn shift(field: Field, stride: u32, width: u32, subtract: bool, exact: ?u32, term: Relative) ?Field {
        const lo = exact orelse term.low;
        const hi = exact orelse term.high;
        if (lo > hi) return null;
        const spread = @as(u64, field.spread) + (hi - lo);
        if (spread + width > stride) return null;
        const delta = if (subtract) stride - (hi % stride) else lo % stride;
        return .{ .start = @intCast((@as(u64, field.start) + delta) % stride), .spread = @intCast(spread) };
    }
};

const Demand = struct {
    function: usize,
    block: usize,
    id: u32,
    field: Field,
    // Lower bound on the word itself, before the memarg. Only identity
    // edges preserve this fact. Arithmetic starts a new demand.
    floor: u32 = 0,
    caller: ?struct { f: usize, pc: usize } = null,
    tag: ?SSA.Tag = null,
    guard: @import("ssa_guard.zig") = .{},

    fn copy(d: Demand, block: usize, id: u32) Demand {
        var next = d.at(block, id, d.field);
        next.floor = d.floor;
        return next;
    }

    fn at(d: Demand, block: usize, id: u32, field: Field) Demand {
        return .{ .function = d.function, .block = block, .id = id, .field = field, .caller = d.caller, .tag = if (block == d.block) d.tag else null, .guard = if (block == d.block) d.guard else .{} };
    }
};
const Queue = std.array_hash_map.Auto(Demand, void);

// A joined pointer may start at different records of overlapping views.
// Keep the original symbols. Advancing without wrap preserves each lower
// bound, but a subtraction needs to respect every possible lower bound.
const Origins = struct {
    objects: []const Report.StaticObject,
    stable: []const ?u32,
    members: []const u32,
    read_window: ?u32 = null,
    earliest: u32,
    latest: u32,
    ceiling: u64,

    fn symbol(set: Origins, op: Inst) ?u32 {
        const slot = if (op.op == 35 and op.aux == 0 and op.arg < set.stable.len) set.stable[op.arg] else op.object;
        const id = slot orelse return null;
        if (std.mem.indexOfScalar(u32, set.members, id) == null) return null;
        return id;
    }
};

// Each set bit represents all indices r + 64*k. After scaling, these
// all lie in one field iff stride divides 64*scale and the fields for
// all represented residues agree. Only a divisor of 2^32 makes a lost
// carry irrelevant, so otherwise prove no wrap on the original operands.
fn scaledField(scale: u32, high: u32, bits: u64, stride: u32) ?u32 {
    const factor: u64 = scale;
    if (!std.math.isPowerOfTwo(stride) and factor * high > std.math.maxInt(u32)) return null;
    if (factor % stride == 0) return 0;
    if (bits == 0 or factor * 64 % stride != 0) return null;
    const field = factor * @ctz(bits) % stride;
    var rest = bits & (bits - 1);
    while (rest != 0) : (rest &= rest - 1) {
        if (factor * @ctz(rest) % stride != field) return null;
    }
    return @intCast(field);
}

fn displacement(code: []const Inst, s: SSA, facts: []const Relative, residues: []const u64, id: u32, stride: u32) ?u32 {
    if (stride == 1) return 0;
    const v = facts[id];
    if (v.low == v.high) return v.low % stride;
    if (64 % stride == 0 and id < residues.len and residues[id] != 0) {
        var bits = residues[id];
        const pos = @ctz(bits) % stride;
        while (bits != 0) : (bits &= bits - 1) {
            if (@ctz(bits) % stride != pos) break;
        } else return pos;
    }
    if (id == 0 or id > code.len) return null;
    const op = code[id - 1];
    if (op.op == 65) return op.arg % stride;
    const u = s.uses[id - 1];
    if (op.op == 27 and u.x != 0 and u.y != 0) {
        const x = facts[u.x];
        const y = facts[u.y];
        if (x.low == x.high and y.low == y.high and x.low % stride == y.low % stride) return x.low % stride;
    }
    if (op.op != 108 and op.op != 116) return null;
    for ([_]u32{ u.y, u.x }, [_]u32{ u.x, u.y }, 0..) |k, x, i| {
        if (op.op == 116 and i != 0) break;
        if (k == 0 or k > code.len or code[k - 1].op != 65 or x == 0) continue;
        const c = code[k - 1].arg;
        const scale = if (op.op == 116) @as(u32, 1) << @truncate(c) else c;
        if (scaledField(scale, facts[x].high, if (x < residues.len) residues[x] else 0, stride)) |pos| return pos;
    }
    return null;
}

test "scaled fields keep carries and every possible index residue" {
    const high = std.math.maxInt(u32);
    const pair = (@as(u64, 1) << 5) | (@as(u64, 1) << 37);
    try std.testing.expectEqual(@as(?u32, 20), scaledField(4, high, pair, 128));
    try std.testing.expectEqual(@as(?u32, 60), scaledField(12, 4096, pair, 384));
    try std.testing.expectEqual(null, scaledField(12, high, pair, 384));
    try std.testing.expectEqual(null, scaledField(4, high, pair | 1, 128));
    try std.testing.expectEqual(null, scaledField(4, high, 1, 512));
    try std.testing.expectEqual(null, scaledField(4, high, 0, 128));
}

// A guard d <= p - floor can keep p - d inside the object even
// when the independent intervals for p and d overlap. The subtraction
// *in the guard* must itself be ordered in unsigned arithmetic.
fn boundsRetreat(code: []const Inst, s: SSA, facts: []const Relative, p: u32, distance: u32, minimum: u32, cond: u32, yes: bool, fuel: *usize) bool {
    if (cond == 0 or cond > code.len or fuel.* == 0) return false;
    fuel.* -= 1;
    const op = code[cond - 1].op;
    const u = s.uses[cond - 1];
    if (op == 69) return boundsRetreat(code, s, facts, p, distance, minimum, u.x, !yes, fuel);
    if ((op == 114 and !yes) or (op == 113 and yes)) {
        return boundsRetreat(code, s, facts, p, distance, minimum, u.x, yes, fuel) or
            boundsRetreat(code, s, facts, p, distance, minimum, u.y, yes, fuel);
    }
    const cmp = @import("proof.zig").comparisonOnEdge(op, yes) orelse return false;
    const limit = if (u.x == distance and (cmp == 73 or cmp == 77 or cmp == 70))
        u.y
    else if (u.y == distance and (cmp == 75 or cmp == 79 or cmp == 70))
        u.x
    else
        return false;
    if (limit == 0 or limit > code.len or code[limit - 1].op != 107) return false;
    const sub = s.uses[limit - 1];
    return sub.x == p and sub.y != 0 and facts[sub.y].low >= minimum and facts[sub.y].high <= facts[p].low;
}

fn retreat(code: []const Inst, s: SSA, cfg: @import("flow_ir.zig"), facts: []const Relative, pc: usize, set: Origins) bool {
    const p = s.uses[pc].x;
    const distance = s.uses[pc].y;
    if (facts[p].high > set.ceiling or facts[p].low < set.latest) return false;
    if (facts[distance].high <= facts[p].low - set.latest) return true;
    // An independently narrowed result suffices if the operands cannot
    // borrow. A wrapped result alone cannot establish the pointer path.
    if (facts[distance].high <= facts[p].low and facts[pc + 1].low >= set.latest) return true;
    var fuel: usize = 64;
    return guardedRetreat(code, s, cfg, facts, cfg.block_at[pc], p, distance, set.latest, &fuel);
}

// Join edges may pass different pairs. Each reachable edge must supply
// the same lower bound on its own pair. A backedge cannot justify itself.
fn guardedRetreat(code: []const Inst, s: SSA, cfg: @import("flow_ir.zig"), facts: []const Relative, block: u32, p: u32, distance: u32, minimum: u32, fuel: *usize) bool {
    if (block == 0) return false;
    const first = s.blocks[block].first;
    if (p < first or distance < first) return false;
    var reached = false;
    for (cfg.blocks[block].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        if (e.from >= block or fuel.* == 0) return false;
        fuel.* -= 1;
        reached = true;
        const x = s.argument(cfg, e, p - first);
        const y = s.argument(cfg, e, distance - first);
        if (x == 0 or y == 0) return false;
        if (e.kind == .yes or e.kind == .no) {
            if (boundsRetreat(code, s, facts, x, y, minimum, s.blocks[e.from].condition, e.kind == .yes, fuel)) continue;
        }
        if (!guardedRetreat(code, s, cfg, facts, e.from, x, y, minimum, fuel)) return false;
    }
    return reached;
}

// A relative index may cross zero even though the resulting address
// never wraps. Interpret p + (i - j) as one displacement in the integers.
// The i32 result agrees modulo 2^32, and both endpoints must remain
// inside every candidate object. A wrapped pointer is never a witness.
fn relativeIndex(code: []const Inst, s: SSA, facts: []const Relative, residues: []const u64, base: u32, term: u32, set: Origins, field: Field, stride: u32, width: u32) ?Field {
    if (term > code.len or code[term - 1].op != 107) return null;
    const u = s.uses[term - 1];
    if (u.x == 0 or u.y == 0) return null;
    const p = facts[base];
    const i = facts[u.x];
    const j = facts[u.y];
    if (p.low > p.high or i.low > i.high or j.low > j.high) return null;
    if (p.low < set.latest or p.high > set.ceiling) return null;
    // A one-past endpoint is usable as an intermediate pointer only
    // when it can be represented, even in a full 4 GiB memory.
    const last = @min(set.ceiling, std.math.maxInt(u32));
    if (@as(u64, p.low) + i.low < @as(u64, set.latest) + j.high or
        @as(u64, p.high) + i.high > @as(u64, last) + j.low) return null;
    // A borrow in i - j changes residues for strides that do not
    // divide 2^32. Project the two terms before taking the difference.
    const plus = displacement(code, s, facts, residues, u.x, stride);
    const minus = displacement(code, s, facts, residues, u.y, stride);
    const shifted = field.shift(stride, width, false, plus, i) orelse return null;
    return shifted.shift(stride, width, true, minus, j);
}

test "a relative index may reach the final byte but cannot wrap the end of memory" {
    const max = std.math.maxInt(u32);
    const code = [_]Inst{.{ .op = 107, .take = 2, .give = 1, .start = 0 }};
    var uses = [_]SSA.Use{.{ .x = 3, .y = 4 }};
    const s = SSA{ .uses = &uses, .blocks = &.{}, .locals = 0, .size = 5, .phi_start = 2 };
    const set = Origins{ .objects = &.{}, .stable = &.{}, .members = &.{}, .earliest = max - 15, .latest = max - 15, .ceiling = 1 << 32 };
    var facts = [_]Relative{ .{}, .{}, .{ .low = max - 7, .high = max - 7 }, .{ .high = 7 }, .{ .high = 8 } };
    try std.testing.expect(relativeIndex(&code, s, &facts, &.{}, 2, 1, set, .{ .start = 0 }, 1, 0) != null);
    facts[3].high += 1;
    try std.testing.expect(relativeIndex(&code, s, &facts, &.{}, 2, 1, set, .{ .start = 0 }, 1, 0) == null);
    facts[3].high -= 1;
    facts[4].high += 1;
    try std.testing.expect(relativeIndex(&code, s, &facts, &.{}, 2, 1, set, .{ .start = 0 }, 1, 0) == null);
}

// The value consumed by a checked call may be an element count,
// while the step carried by the loop is a byte count. Trace the
// two operands together, stopping at the first common definition on
// each path. Never equate two iterations by their instruction number.
const Bound = struct {
    const Address = @import("ssa_address.zig");
    const Graph = @import("flow_ir.zig");
    code: []const Inst,
    s: SSA,
    cfg: Graph,
    fuel: usize = 128,

    fn scaled(t: *Bound, block: u32, value: Address, argument: Address, high: u32, depth: u8) ?u32 {
        if (value.len == 0) return value.bias;
        if (value.equal(&argument)) return high;
        if (argument.bias == 0 and argument.len == 1 and argument.terms[0].scale == 1 and
            value.len == 1 and value.terms[0].id == argument.terms[0].id)
        {
            const limit = @as(u64, value.terms[0].scale) * high + value.bias;
            return std.math.cast(u32, limit);
        }
        if (block == 0 or depth == 0) return null;
        var max: ?u32 = null;
        for (t.cfg.blocks[block].incoming) |k| {
            const edge = t.cfg.edges[k];
            if (!t.cfg.blocks[edge.from].reachable) continue;
            if (t.fuel == 0 or edge.from >= block) return null;
            t.fuel -= 1;
            const x = value.incoming(t.code, t.s, t.cfg, edge) catch return null;
            const y = argument.incoming(t.code, t.s, t.cfg, edge) catch return null;
            const incoming = t.scaled(edge.from, x, y, high, depth - 1) orelse return null;
            max = @max(max orelse 0, incoming);
        }
        return max;
    }

    fn upper(t: *Bound, ctx: Context, pc: usize, id: u32, limit: u32) u32 {
        const block = t.cfg.block_at[pc];
        const value = Address.init(t.code, t.s, id, 0) catch return limit;
        var bound = limit;
        for (t.cfg.blocks[block].start..pc) |j| {
            const op = t.code[j];
            if (op.op != 16) continue;
            const target = ctx.old[op.arg];
            if (!target.has_exit) continue;
            for (t.s.uses[j].args, target.returned_args) |actual, post| {
                if (actual == 0 or post.lo > post.hi or post.hi >= bound) continue;
                const arg = Address.init(t.code, t.s, actual, 0) catch continue;
                const high = t.scaled(block, value, arg, post.hi, 16) orelse continue;
                bound = @min(bound, high);
            }
        }
        return bound;
    }
};

// Only pointer-preserving edges are followed. Every reachable predecessor
// must discharge its demand, even if another predecessor is a loop edge.
// Revisiting a state closes the induction. A concrete anchor is mandatory.
fn check(a: std.mem.Allocator, funcs: anytype, ctx: Context, layout: Layout, start: Demand, set: Origins, stride: u32, width: u32, replay: *Replay) !bool {
    const relative = ctx.relative orelse return false;
    if (!layout.complete) return false;
    var queue: Queue = .empty;
    defer queue.deinit(a);
    try queue.put(a, start, {});
    var anchored = false;
    var i: usize = 0;
    while (i < queue.count()) : (i += 1) {
        if (queue.count() > 4096) return false;
        const d = queue.keys()[i];
        const f = d.function;
        const fx = ctx.effects[f];
        const s = fx.ssa orelse return false;
        const cfg = fx.graph.?;
        const code = funcs[f].lowered.?.code.items;
        if (d.id == 0 or d.id >= s.size) return false;
        if (d.id >= s.phi_start) {
            const first = s.blocks[d.block].first;
            if (d.id < first) return false;
            const slot = d.id - first;
            if (slot >= s.locals + cfg.blocks[d.block].height) return false;
            var reached = false;
            if (d.block == 0) {
                if (d.caller) |call| {
                    if (cfg.blocks[0].incoming.len != 0) return false;
                    const outer = ctx.effects[call.f];
                    const args = outer.ssa.?.uses[call.pc].args;
                    if (slot >= args.len) return false;
                    try queue.put(a, .{ .function = call.f, .block = outer.graph.?.block_at[call.pc], .id = args[slot], .field = d.field, .floor = d.floor }, {});
                    continue;
                }
                if (ctx.old[f].external or slot >= funcs[f].params.len) return false;
                for (layout.callers[f].items) |call| {
                    const outer = ctx.effects[call.caller];
                    const args = outer.ssa.?.uses[call.pc].args;
                    if (slot >= args.len) return false;
                    try queue.put(a, .{ .function = call.caller, .block = outer.graph.?.block_at[call.pc], .id = args[slot], .field = d.field, .floor = d.floor }, {});
                    reached = true;
                }
            }
            for (cfg.blocks[d.block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                var prev = d.copy(edge.from, s.argument(cfg, edge, slot));
                reached = true;
                prev.guard = d.guard.incoming(s, code, cfg, edge) orelse continue;
                prev.tag = SSA.Tag.incomingTag(d.tag, s, code, cfg, edge);
                try queue.put(a, prev, {});
            }
            if (!reached) return false;
            continue;
        }
        const producer = s.definition(code, d.id) orelse return false;
        const pc = producer.pc;
        const b = cfg.block_at[pc];
        const op = code[pc];
        const u = s.uses[pc];
        switch (op.op) {
            16 => {
                const callee = ctx.effects[op.arg];
                const graph = callee.graph orelse return false;
                const body = callee.ssa orelse return false;
                var reached = false;
                for (graph.blocks[graph.blocks.len - 1].incoming) |k| {
                    const edge = graph.edges[k];
                    if (!graph.blocks[edge.from].reachable) continue;
                    if (d.tag) |tag| {
                        if (op.give > 1 and d.block == b) {
                            if (tag.siblingResult(s, code, pc, body, edge)) |other| {
                                // Use only a closed range on this exact return edge.
                                // A variable discriminator may include the tested value.
                                if (other != 0 and other < relative[op.arg].len) {
                                    const range = relative[op.arg][other];
                                    if (range.low <= range.high and (tag.value < range.low or tag.value > range.high)) continue;
                                }
                            }
                        }
                    }
                    const result = body.returnValue(edge, op.give, producer.index) orelse return false;
                    try queue.put(a, .{ .function = op.arg, .block = edge.from, .id = result, .field = d.field, .floor = d.floor, .caller = .{ .f = f, .pc = pc } }, {});
                    reached = true;
                }
                if (!reached) return false;
            },
            35, 65 => {
                const index = set.symbol(op) orelse return false;
                const obj = set.objects[set.read_window orelse index];
                const pointer = if (op.op == 35) set.objects[index].base else op.arg;
                // A folded end pointer may be stepped back into its array.
                // The separate absolute range check still excludes a load
                // or store starting at this one-past address.
                if (pointer < obj.base or pointer - obj.base > obj.bytes) return false;
                const pos = (@as(u64, pointer - obj.base) + d.field.start) % stride;
                if (pos + d.field.spread + width > stride) return false;
                anchored = true;
            },
            27 => for ([_]u32{ u.x, u.y }) |id| {
                try queue.put(a, d.copy(b, id), {});
            },
            106, 107 => {
                const facts = relative[f];
                if (u.x == 0 or u.y == 0) return false;
                // After an unsigned carry the result is strictly smaller
                // than BOTH operands. A use-site lower bound can therefore
                // exclude carry even when the index has a wide interval.
                var left = facts[u.x].high;
                var right = facts[u.y].high;
                if (op.op == 106 and @min(left, right) > d.floor and @as(u64, left) + right > std.math.maxInt(u32)) {
                    var trace = Bound{ .code = code, .s = s, .cfg = cfg };
                    left = trace.upper(ctx, pc, u.x, left);
                    right = trace.upper(ctx, pc, u.y, right);
                }
                if (op.op == 106 and @min(left, right) > d.floor and
                    @as(u64, left) + right > std.math.maxInt(u32))
                {
                    const relative_base = for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, term| {
                        const field = relativeIndex(code, s, facts, fx.residues, base, term, set, d.field, stride, width) orelse continue;
                        break d.at(b, base, field);
                    } else null;
                    if (relative_base) |next| {
                        try queue.put(a, next, {});
                        continue;
                    }
                    const call = d.caller orelse return false;
                    const frame = Replay.Call{ .caller = call.f, .pc = call.pc, .parent = null };
                    const x = replay.scalar(funcs, f, b, u.x, &frame, 24);
                    const y = replay.scalar(funcs, f, b, u.y, &frame, 24);
                    const xhi = @min(left, x.hi);
                    const yhi = @min(right, y.hi);
                    if (@min(xhi, yhi) > d.floor and @as(u64, xhi) + yhi > std.math.maxInt(u32)) return false;
                }
                // Subtraction can return from a larger displacement. Its
                // source must itself stay in the allocation (or one past).
                if (op.op == 107 and !retreat(code, s, cfg, facts, pc, set)) return false;
                var candidate: ?Demand = null;
                for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }, 0..) |base, term, j| {
                    if (j != 0 and op.op == 107) break;
                    if (term <= code.len and code[term - 1].returnsRelocation()) continue;
                    if (facts[base].high < set.earliest or facts[base].low > set.ceiling) continue;
                    const delta = displacement(code, s, facts, fx.residues, term, stride);
                    const field = d.field.shift(stride, width, op.op == 107, delta, facts[term]) orelse continue;
                    // Prefer the exact displacement when both operands
                    // look like possible bases.
                    if (candidate == null or delta != null) candidate = d.at(b, base, field);
                    if (delta != null) break;
                }
                try queue.put(a, candidate orelse return false, {});
            },
            else => return false,
        }
    }
    return anchored;
}

// A join can forget a lower bound on a difference even when every edge
// checked its own operand pair. Only the final subtraction may supply this
// missing bound. A later arithmetic use needs its own interval proof.
fn startsInside(funcs: anytype, ctx: Context, site: *const Report.Site, f: usize, id: u32, set: Origins) bool {
    if (site.address_min >= set.earliest) return true;
    const code = funcs[f].lowered.?.code.items;
    if (id == 0 or id > code.len or code[id - 1].op != 107 or site.address_max < set.earliest) return false;
    const fx = ctx.effects[f];
    const facts = ctx.relative orelse return false;
    const operands = fx.ssa.?.uses[id - 1];
    if (operands.x == 0 or operands.y == 0) return false;
    return retreat(code, fx.ssa.?, fx.graph.?, facts[f], id - 1, set);
}

// Derive a parallel index from the operand, independently of the
// relocated destination. Equal bases allow an overlay to start at a
// shared cursor. Only the target's own length bounds that typed index.
// For distinct bases the operand must also index the source view.
pub fn project(a: std.mem.Allocator, r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, site: *const Report.Site, f: usize, pc: usize, id: u32, residues: u64, stable: []const ?u32, source: u32, target: u32) !bool {
    const src = r.static_objects[source];
    const dst = r.static_objects[target];
    if (site.imported_memory or src.memory != site.memory or dst.memory != site.memory or
        (src.backing orelse source) != (dst.backing orelse target) or dst.base < src.base or
        site.offset < dst.base - src.base or site.address_min < src.base or
        site.endMax() > @as(u64, dst.base) + dst.bytes) return false;
    const limit = if (src.base == dst.base) dst.bytes else @min(src.bytes, dst.bytes);
    if (site.address_max - src.base >= limit) return false;
    const set = Origins{
        .objects = r.static_objects,
        .stable = stable,
        .members = &.{source},
        .earliest = src.base,
        .latest = src.base,
        .ceiling = @as(u64, src.base) + limit,
    };
    const record = if (dst.withinRecord(site.*, residues)) 0 else dst.record_bytes;
    const stride = @max(record, 1);
    const width = if (record == 0) 0 else site.width_max;
    if (width > stride) return false;
    const field = site.offset - (dst.base - src.base);
    const start = Demand{ .function = f, .block = ctx.effects[f].graph.?.block_at[pc], .id = id, .floor = site.address_min, .field = .{ .start = field % stride } };
    var numeric = try @import("proof.zig").State.init(r, "", 0, 0);
    var replay = Replay{ .ctx = ctx, .numeric = &numeric };
    return check(a, funcs, ctx, layout, start, set, stride, width, &replay);
}

pub fn prove(a: std.mem.Allocator, r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, site: *Report.Site, f: usize, pc: usize, id: u32, residues: u64, stable: []const ?u32) !void {
    if (site.live_allocation or site.status == .unproven or site.provenance.sources.len == 0) return;
    var ids: [64]u32 = undefined;
    var set = Origins{ .objects = r.static_objects, .stable = stable, .members = &.{}, .earliest = std.math.maxInt(u32), .latest = 0, .ceiling = std.math.maxInt(u64) };
    var record: u32 = 0;
    // The candidate graph follows both operands of additions. An index
    // may depend on other memories or a dynamic allocation. Use only
    // static objects of the addressed memory as hypotheses here. check()
    // still walks EVERY pointer edge and rejects any unanchored path,
    // including a phi/select arm from a different allocation.
    for (site.provenance.sources) |src| {
        const index = r.allocation_sources[src].object orelse continue;
        const obj = r.static_objects[index];
        if (obj.memory != site.memory) continue;
        // Only propose objects that can cover the full end bound.
        // The graph walk must still prove every origin is in this set.
        if (site.endMax() > @as(u64, obj.base) + obj.bytes) continue;
        if (std.mem.indexOfScalar(u32, set.members, index) != null) continue;
        if (set.members.len == ids.len) return;
        ids[set.members.len] = index;
        set.members = ids[0 .. set.members.len + 1];
        set.earliest = @min(set.earliest, obj.base);
        set.latest = @max(set.latest, obj.base);
        set.ceiling = @min(set.ceiling, @as(u64, obj.base) + obj.bytes);
        if (!obj.withinRecord(site.*, residues))
            record = if (record == 0) obj.record_bytes else std.math.gcd(record, obj.record_bytes);
    }
    if (set.members.len == 0) return;
    // The interval join may forget the minimum of a loop-carried
    // pointer. The origin walk independently enforces that minimum:
    // roots start inside, additions cannot carry, and each subtraction
    // has a lower-bound proof. Only a declared read window can lower
    // the floor used by this walk.
    if (!site.write and set.members.len == 1 and set.objects[set.members[0]].read_window != null and
        !startsInside(funcs, ctx, site, f, id, set))
    {
        // A window has two distinct spans at the same cursor. Permit a
        // backward read only through the declared immediate container.
        // The write path and ordinary subviews retain the narrower extent.
        const index = set.objects[set.members[0]].read_window.?;
        const window = set.objects[index];
        if (window.memory != site.memory or window.record_bytes != 0 or site.endMax() > @as(u64, window.base) + window.bytes) return;
        set.read_window = index;
        set.earliest = window.base;
        set.latest = window.base;
        if (!startsInside(funcs, ctx, site, f, id, set)) return;
    }
    if (site.address_max < set.earliest or site.endMax() < @as(u64, set.earliest) + site.offset) return;
    const stride = @max(record, 1);
    const width = if (record == 0) 0 else site.width_max;
    if (width > stride) return;
    const start = Demand{ .function = f, .block = ctx.effects[f].graph.?.block_at[pc], .id = id, .floor = site.address_min, .field = .{ .start = site.offset % stride } };
    var numeric = try @import("proof.zig").State.init(r, "", 0, 0);
    var replay = Replay{ .ctx = ctx, .numeric = &numeric };
    if (!try check(a, funcs, ctx, layout, start, set, stride, width, &replay)) {
        // A helper shared by unrelated arrays can lose the congruence of
        // its result. A field inside a cell dividing every row still fits.
        if (width <= 1 or width > 64) return;
        const cell = std.math.ceilPowerOfTwo(u32, width) catch return;
        if (cell >= stride or stride % cell != 0) return;
        var lane = start;
        lane.field.start %= cell;
        replay.fuel = 2048;
        if (!try check(a, funcs, ctx, layout, lane, set, cell, width, &replay)) return;
    }
    if (set.members.len == 1) {
        site.static_extent = set.read_window orelse set.members[0];
        if (set.read_window != null) site.read_window_origin = set.members[0];
    } else {
        std.mem.sort(u32, ids[0..set.members.len], {}, std.sort.asc(u32));
        site.static_alternatives = try r.a.dupe(u32, set.members);
    }
    site.address_min = @max(site.address_min, set.earliest);
    site.live_allocation = true;
}
