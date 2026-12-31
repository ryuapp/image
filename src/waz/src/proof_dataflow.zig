//! Product of unsigned intervals, low-zero bits and physical spans.
//! Only closed SSA invariants may be consumed
//! by the symbolic interpreter. Back edges widen, then a descending pass
//! recovers guard bounds. This pass never transfers ownership or epochs.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const proof = @import("proof.zig");
const Value = proof.Value;
const max = std.math.maxInt(u32);
pub const Bounds = struct {
    lo: u32 = 0,
    hi: u32 = max,
    zeros: u5 = 0,
    // Signed order is biased by 2^31. Retain both hulls when an
    // interval straddles zero in either interpretation.
    signed_lo: u32 = 0,
    signed_hi: u32 = max,
    memory: u32 = max,
    room: u32 = 0,
    pub fn include(b: *Bounds, m: u32, bytes: u64) void {
        if (b.memory != max and b.memory != m) return;
        b.memory = m;
        b.room = @max(b.room, @as(u32, @intCast(@min(max, bytes))));
    }
    fn of(v: Value) Bounds {
        var b = Bounds{ .lo = v.lo, .hi = v.hi, .zeros = v.zeros() };
        const order = proof.Guard.signedOrder(v);
        b.signed_lo = order.lo;
        b.signed_hi = order.hi;
        if (v.span) |span| b.include(span.memory, span.bytes);
        return b;
    }
    fn constant(k: u32) Bounds {
        return of(.{ .lo = k, .hi = k });
    }
    // Unsigned narrow loads see only the low bits of a stored integer.
    // A range crossing a wrap loses its endpoints. Even a lossless
    // truncation must not transport an allocation or a pointer span.
    fn truncated(b: Bounds, mask: u32) Bounds {
        const wraps = (b.lo ^ b.hi) & ~mask != 0;
        return of(.{
            .lo = if (wraps) 0 else b.lo & mask,
            .hi = if (wraps) mask else b.hi & mask,
            .alignment = b.zeros,
        });
    }
    fn value(b: Bounds) Value {
        var v = Value{ .lo = b.lo, .hi = b.hi, .alignment = b.zeros };
        if (b.memory != max) v.span = .{ .memory = b.memory, .bytes = b.room };
        return v;
    }
    pub fn join(b: *Bounds, x: Bounds) void {
        b.lo = @min(b.lo, x.lo);
        b.hi = @max(b.hi, x.hi);
        b.signed_lo = @min(b.signed_lo, x.signed_lo);
        b.signed_hi = @max(b.signed_hi, x.signed_hi);
        b.zeros = @min(b.zeros, x.zeros);
        if (b.memory != x.memory) b.memory = max;
        b.room = if (b.memory == max) 0 else @min(b.room, x.room);
    }
    pub fn restrict(b: Bounds, lo: u32, hi: u32) Bounds {
        var v = b.value();
        v.intersect(lo, hi);
        return b.signedMeet(of(v));
    }
    fn signedMeet(b: Bounds, incoming: Bounds) Bounds {
        var out = incoming;
        const low = @max(b.signed_lo, incoming.signed_lo);
        const high = @min(b.signed_hi, incoming.signed_hi);
        if (low > high) return out;
        out.signed_lo = low;
        out.signed_hi = high;
        var v = out.value();
        proof.Guard.signedBounds(&v, low, high);
        out.lo = v.lo;
        out.hi = v.hi;
        return out;
    }
    fn refine(numeric: Bounds, v: *Value) void {
        v.intersect(numeric.lo, numeric.hi);
        v.alignment = @max(v.alignment, numeric.zeros);
        if (numeric.memory != max and (v.span == null or (v.span.?.memory == numeric.memory and v.span.?.bytes < numeric.room)))
            v.span = .{ .memory = numeric.memory, .bytes = numeric.room };
    }
};
const Solution = @This();
pub const Relative = struct {
    low: u32 = 0,
    high: u32 = max,
    // Global value at a read or write. Indexed by instruction PC + 1,
    // since one SSA value can be stored under different guards.
    global_low: u32 = 0,
    global_high: u32 = max,
    travel: ?Travel = null,
    travel_bits: u6 = 0,

    // Translation of an entry value after any number of completed laps.
    pub const Travel = struct {
        back: u32 = 0,
        ahead: u32,

        const Interval = struct { lo: u32, hi: u32 };

        // A convex interval cannot represent a modular split. Consumers
        // that only track one range must keep their prior bounds on wrap.
        pub fn expand(d: Travel, lo: u32, hi: u32) ?Interval {
            if (lo > hi or lo < d.back or hi > max - d.ahead) return null;
            return .{ .lo = lo - d.back, .hi = hi + d.ahead };
        }
    };

    // Every visit, including the entry, is in the closed header interval.
    // Its diameter bounds each direction independently when the
    // translation in that direction cannot wrap.
    pub fn boundedTravel(fact: Relative) ?Travel {
        var distance = fact.travel orelse return null;
        if (fact.low <= fact.high) {
            const width = fact.high - fact.low;
            if (distance.ahead <= max - fact.high) distance.ahead = @min(distance.ahead, width);
            if (distance.back <= fact.low) distance.back = @min(distance.back, width);
        }
        return distance;
    }
};
relative: []Relative = &.{},
bounds: []Bounds,
after: []Bounds,
ssa: SSA,
graph: Graph,
code: []const Inst,
prior: bool,
residues: []const u64 = &.{},
// SSA argument bounding a call result in this sweep. A symbol here
// names an operand at the call, never the current value of a local.
upper_args: []u32 = &.{},
effects: []const @import("inference_effects.zig").Effect = &.{},

// Intersect the absolute interval with the closed congruence set.
// Rounding is inward and never wraps across a machine-word boundary.
fn reduce(s: Solution, id: usize, b: *Bounds) void {
    if (s.residues.len == 0) return;
    const bits = s.residues[id];
    if (bits == 0 or bits == std.math.maxInt(u64)) return;
    const low = @ctz(std.math.rotr(u64, bits, b.lo & 63));
    const high = @clz(std.math.rotr(u64, bits, (b.hi +% 1) & 63));
    if (@as(u64, b.lo) + low + high <= b.hi) {
        b.lo += low;
        b.hi -= high;
    }
    if (b.memory != max) {
        const extra = @import("proof_residues.zig").tail(bits, b.room);
        b.room +|= extra;
    }
}

// Only query this on a closed solution. During widening an infeasible
// edge can still become reachable on a later iteration.
pub fn mayTake(s: Solution, e: Graph.Edge) bool {
    const cond = s.ssa.blocks[e.from].condition;
    if (cond == 0 or (e.kind != .yes and e.kind != .no)) return true;
    const yes = e.kind == .yes;
    const test_value = s.bounds[cond];
    if (yes and test_value.hi == 0 or !yes and test_value.lo > 0) return false;
    if (cond > s.code.len) return true;
    const op = s.code[cond - 1].op;
    const u = s.ssa.uses[cond - 1];
    const a = s.bounds[u.x];
    if (op == 69) return if (yes) a.lo == 0 else a.hi != 0;
    const cmp = proof.comparisonOnEdge(op, yes) orelse return true;
    const b = s.bounds[u.y];
    return switch (cmp) {
        70 => a.lo <= b.hi and b.lo <= a.hi,
        71 => a.lo != a.hi or b.lo != b.hi or a.lo != b.lo,
        72 => a.signed_lo < b.signed_hi,
        73 => a.lo < b.hi,
        74 => a.signed_hi > b.signed_lo,
        75 => a.hi > b.lo,
        76 => a.signed_lo <= b.signed_hi,
        77 => a.lo <= b.hi,
        78 => a.signed_hi >= b.signed_lo,
        79 => a.hi >= b.lo,
        else => unreachable,
    };
}

pub fn edgeValue(s: Solution, e: Graph.Edge, id: u32) Bounds {
    const x = s.after[id];
    if (id == 0) return x;
    const cond = s.ssa.blocks[e.from].condition;
    if (cond == 0) return x;
    if (e.kind == .case or e.kind == .default) {
        if (id != cond) return x;
        return x.restrict(e.selector, if (e.kind == .case) e.selector else max);
    }
    if (e.kind != .yes and e.kind != .no) return x;
    var budget: usize = 32;
    var out = s.guard(id, x, cond, e.kind == .yes, &budget);
    s.reduce(id, &out);
    return out;
}

// Compute the preimage in Z/(2^32). When an interval straddles zero,
// keep both pieces until intersecting with the operand's current hull.
fn modular(x: Bounds, lo: i64, hi: i64) Bounds {
    if (hi - lo >= max) return x;
    const start: u32 = @truncate(@as(u64, @bitCast(lo)));
    const stop: u32 = @truncate(@as(u64, @bitCast(hi)));
    if (start <= stop) return x.restrict(start, stop);
    if (x.lo > stop) return x.restrict(start, max);
    if (x.hi < start) return x.restrict(0, stop);
    return x;
}

fn inverse(s: Solution, id: u32, x: Bounds, expr: u32, result: Bounds, budget: *usize) Bounds {
    if (expr == 0 or budget.* == 0) return x;
    budget.* -= 1;
    if (id == expr) {
        var v = x.restrict(result.lo, result.hi);
        v.zeros = @max(v.zeros, result.zeros);
        if (result.memory != max) v.include(result.memory, result.room);
        return result.signedMeet(v);
    }
    const pair = s.preimage(expr, result) orelse return x;
    const v = s.inverse(id, x, pair[0].id, pair[0].range, budget);
    return s.inverse(id, v, pair[1].id, pair[1].range, budget);
}

const Operand = struct { id: u32, range: Bounds };

fn preimage(s: Solution, expr: u32, result: Bounds) ?[2]Operand {
    if (expr == 0 or expr > s.code.len) return null;
    const op = s.code[expr - 1].op;
    const u = s.ssa.uses[expr - 1];
    const a = s.after[u.x];
    const b = s.after[u.y];
    var left = a;
    var right = b;
    switch (op) {
        106 => {
            left = modular(a, @as(i64, result.lo) - b.hi, @as(i64, result.hi) - b.lo);
            right = modular(b, @as(i64, result.lo) - a.hi, @as(i64, result.hi) - a.lo);
            if (result.memory != max and a.hi <= max - b.hi) {
                left.include(result.memory, @as(u64, result.room) + b.lo);
                right.include(result.memory, @as(u64, result.room) + a.lo);
            }
        },
        107 => {
            left = modular(a, @as(i64, result.lo) + b.lo, @as(i64, result.hi) + b.hi);
            right = modular(b, @as(i64, a.lo) - result.hi, @as(i64, a.hi) - result.lo);
        },
        114 => {
            left = a.restrict(0, result.hi);
            right = b.restrict(0, result.hi);
            if (result.memory != max) {
                left.include(result.memory, result.room);
                right.include(result.memory, result.room);
            }
        },
        113 => {
            left = a.restrict(result.lo, max);
            right = b.restrict(result.lo, max);
            const arithmetic = @import("proof_arithmetic.zig");
            if (b.lo == b.hi) if (arithmetic.inverseMask(.{ .lo = a.lo, .hi = a.hi }, b.lo, result.lo, result.hi)) |v| {
                left = a.restrict(v.lo, v.hi);
            };
            if (a.lo == a.hi) if (arithmetic.inverseMask(.{ .lo = b.lo, .hi = b.hi }, a.lo, result.lo, result.hi)) |v| {
                right = b.restrict(v.lo, v.hi);
            };
            if (result.hi == 0) {
                if (b.lo == b.hi) left.zeros = @max(left.zeros, @as(u5, @intCast(@min(16, @ctz(~b.lo)))));
                if (a.lo == a.hi) right.zeros = @max(right.zeros, @as(u5, @intCast(@min(16, @ctz(~a.lo)))));
            }
        },
        118 => {
            if (b.lo != b.hi) return null;
            const v = @import("proof_arithmetic.zig").inverseShift(b.lo, result.lo, result.hi) orelse return null;
            left = a.restrict(v.lo, v.hi);
        },
        108, 116 => {
            const factor = if (op == 116) blk: {
                if (b.lo != b.hi) return null;
                break :blk Bounds.constant(@as(u32, 1) << @truncate(b.lo));
            } else b;
            if (@as(u64, a.hi) * factor.hi > max) return null;
            if (factor.lo > 0) {
                left = a.restrict(std.math.divCeil(u32, result.lo, factor.hi) catch 0, result.hi / factor.lo);
                if (result.memory != max) left.include(result.memory, result.room);
            }
            if (op == 108 and a.lo > 0) {
                right = b.restrict(std.math.divCeil(u32, result.lo, a.hi) catch 0, result.hi / a.lo);
                if (result.memory != max) right.include(result.memory, result.room);
            }
        },
        else => return null,
    }
    return .{ .{ .id = u.x, .range = left }, .{ .id = u.y, .range = right } };
}

// Reuse the same inverse transfer as branch guards, but only narrow
// subsequent uses in this block. Never rewrite the definition's facts.
fn propagate(s: Solution, id: u32, budget: *usize) void {
    if (budget.* == 0) return;
    budget.* -= 1;
    const pair = s.preimage(id, s.after[id]) orelse return;
    for (pair) |operand| {
        if (operand.id == 0) continue;
        const old = &s.after[operand.id];
        const fact = operand.range;
        var next = fact.signedMeet(old.restrict(fact.lo, fact.hi));
        next.zeros = @max(old.zeros, fact.zeros);
        if (fact.memory != max) next.include(fact.memory, fact.room);
        if (std.meta.eql(old.*, next)) continue;
        old.* = next;
        s.propagate(operand.id, budget);
    }
}

fn guard(s: Solution, id: u32, x: Bounds, cond: u32, yes: bool, budget: *usize) Bounds {
    if (cond == 0 or budget.* == 0) return x;
    budget.* -= 1;
    if (cond == id) return if (yes) x.restrict(1, max) else x.restrict(0, 0);
    if (cond > s.code.len) return x;
    const op = s.code[cond - 1].op;
    const u = s.ssa.uses[cond - 1];
    if (op == 69) return s.guard(id, x, u.x, !yes, budget);
    if (op == 16 and s.code[cond - 1].arg < s.effects.len) {
        var result = x;
        for (s.effects[s.code[cond - 1].arg].guard_limits) |limit| {
            if (limit.taken != yes or limit.argument >= u.args.len) continue;
            // Follow the actual operand, including simple translations,
            // rather than a local which may have been reassigned.
            result = s.inverse(id, result, u.args[limit.argument], .{ .lo = limit.low, .hi = limit.high }, budget);
        }
        return result;
    }
    if ((op == 113 and yes) or (op == 114 and !yes)) {
        const v = s.guard(id, x, u.x, yes, budget);
        const both = s.guard(id, v, u.y, yes, budget);
        if (op == 113 and (s.after[u.x].lo == s.after[u.x].hi or s.after[u.y].lo == s.after[u.y].hi))
            return s.inverse(id, both, cond, .{ .lo = 1 }, budget);
        return both;
    }
    if (op < 70 or op > 79) return s.inverse(id, x, cond, if (yes) .{ .lo = 1 } else Bounds.constant(0), budget);
    const a = s.after[u.x];
    const b = s.after[u.y];
    if (op == 70 or op == 71) {
        if (b.hi == 0) return s.guard(id, x, u.x, yes == (op == 71), budget);
        if (a.hi == 0) return s.guard(id, x, u.y, yes == (op == 71), budget);
    }
    var out = x;
    for ([_]u32{ u.x, u.y }, 0..) |operand, i| {
        const old = s.after[operand];
        const other = if (i == 0) b else a;
        var v = old;
        if (op == 70 or op == 71) {
            if (yes == (op == 70)) {
                v = v.restrict(other.lo, other.hi);
                if (other.memory != max) v.include(other.memory, other.room);
                v.zeros = @max(v.zeros, other.zeros);
            } else if (other.lo == other.hi) {
                if (other.lo == old.lo) v = v.restrict(old.lo +| 1, max);
                if (other.hi == old.hi) v = v.restrict(0, old.hi -| 1);
            }
        } else {
            const signed = op % 2 == 0;
            const cmp = proof.Guard.comparison(if (signed) op + 1 else op, yes) orelse continue;
            const upper = (i == 0) != cmp.reverse;
            if (signed) {
                var clipped = old;
                if (upper) clipped.signed_hi = other.signed_hi -| cmp.step else clipped.signed_lo = other.signed_lo +| cmp.step;
                v = clipped.signedMeet(old);
            } else {
                if (upper and other.memory != max) v.include(other.memory, @as(u64, other.room) + cmp.step);
                v = if (upper) v.restrict(0, other.hi -| cmp.step) else v.restrict(other.lo +| cmp.step, max);
            }
        }
        out = s.inverse(id, out, operand, v, budget);
    }
    return out;
}
// Distribute a binary transfer over *paired* phi arguments. A join of
// (a,b) and (c,d) must not invent the combinations (a,d) and (c,b).
// Follow straight-through blocks, stopping at the first merge or cycle.
// Back edges use the same previous iterate as the ordinary phi transfer.
fn paired(s: Solution, pc: usize, p: *proof.State, x: Bounds, y: Bounds) !Bounds {
    const ins = s.code[pc];
    const ordinary = Bounds.of(try p.binary(ins.op, x.value(), y.value()));
    if (ordinary.lo == ordinary.hi or x.lo == x.hi or y.lo == y.hi) return ordinary;
    var a = s.ssa.uses[pc].x;
    var b = s.ssa.uses[pc].y;
    var index = s.graph.block_at[pc];
    while (index != 0 and a >= s.ssa.phi_start and b >= s.ssa.phi_start) {
        const first = s.ssa.blocks[index].first;
        const sources = s.graph.blocks[index].incoming;
        if (sources.len == 1) {
            const edge = s.graph.edges[sources[0]];
            if (edge.from >= index) break;
            a = s.ssa.argument(s.graph, edge, a - first);
            b = s.ssa.argument(s.graph, edge, b - first);
            index = edge.from;
            continue;
        }
        var union_result: ?Bounds = null;
        for (sources) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            const left = s.edgeValue(e, s.ssa.argument(s.graph, e, a - first)).restrict(x.lo, x.hi);
            const right = s.edgeValue(e, s.ssa.argument(s.graph, e, b - first)).restrict(y.lo, y.hi);
            const r = Bounds.of(try p.binary(ins.op, left.value(), right.value()));
            if (union_result) |*all| all.join(r) else union_result = r;
        }
        var out = union_result orelse return ordinary;
        out = out.restrict(ordinary.lo, ordinary.hi);
        out.zeros = @max(out.zeros, ordinary.zeros);
        if (ordinary.memory != max) out.include(ordinary.memory, ordinary.room);
        return out;
    }
    return ordinary;
}
// Commit normal-exit facts only after evaluating all operands.
// In particular neither half of a copy can certify the other half,
// and a later load cannot justify its own address on an earlier edge.
fn completed(s: Solution, id: u32, mem: u32, offset: u32, width: u32, p: *proof.State) void {
    if (id == 0) return;
    const v = &s.after[id];
    const bytes = @as(u64, offset) + width;
    v.include(mem, bytes);
    const limit = @as(u64, p.ceilings[mem]) << 16;
    v.* = v.restrict(0, @intCast(@min(max, limit -| bytes)));
    var budget: usize = 24;
    s.propagate(id, &budget);
}
pub fn commit(s: Solution, pc: usize, p: *proof.State, ctx: anytype) void {
    const ins = s.code[pc];
    const u = s.ssa.uses[pc];
    const op = @import("opcode.zig");
    if (ins.op == 16) {
        const callee = ctx.old[ins.arg];
        for (u.args, callee.returned_args) |id, ret| {
            if (id == 0) continue;
            const arg = &s.after[id];
            arg.* = arg.restrict(ret.lo, ret.hi);
            arg.zeros = @max(arg.zeros, ret.zeros());
            if (ret.span) |span| arg.include(span.memory, span.bytes);
        }
        const f = ctx.effects[ins.arg];
        if (u.args.len == 0) return;
        const last = u.args[u.args.len - 1];
        switch (f.kind) {
            .reserve => s.completed(last, f.mem, 0, 0, p),
            .range, .extend => {
                s.completed(u.x, f.mem, 0, s.after[u.y].lo, p);
                s.completed(u.y, f.mem, 0, s.after[u.x].lo, p);
            },
            else => {},
        }
    } else if (s.prior) {
        if (op.memoryAlignment(ins.op)) |shift| {
            const slack = ctx.effects[ctx.at].page_slack;
            const extra = if (slack.len == 0) 0 else slack[pc];
            s.completed(u.x, ins.arg, ins.aux, (@as(u32, 1) << shift) + extra, p);
        } else if (ins.op == op.misc + 8 or ins.op == op.misc + 10 or ins.op == op.misc + 11) {
            s.completed(u.x, ins.arg, 0, s.after[u.z].lo, p);
            s.completed(u.z, ins.arg, 0, s.after[u.x].lo, p);
            if (ins.op == op.misc + 10) {
                s.completed(u.y, ins.aux, 0, s.after[u.z].lo, p);
                s.completed(u.z, ins.aux, 0, s.after[u.y].lo, p);
            }
        }
    }
}
fn callResult(s: Solution, pc: usize, p: *proof.State, ctx: anytype) !Bounds {
    const j = s.code[pc].arg;
    const f = ctx.effects[j];
    const use = s.ssa.uses[pc];
    var v = Bounds.of(ctx.old[j].results[0].value);
    const size = if (use.args.len == 0) Bounds{} else s.after[use.args[use.args.len - 1]];
    if (f.expression) |expr| {
        if (!expr.reads_mutable and use.args.len <= 24) {
            var actual: [24]Value = undefined;
            for (use.args, 0..) |arg, i| actual[i] = try p.symbolic(s.after[arg].value());
            const x = try expr.eval(p, ctx, actual[0..use.args.len]);
            if (s.upper_args.len != 0) {
                s.upper_args[pc] = 0;
                for (use.args, 0..) |arg, i| {
                    if (arg != 0 and proof.State.atMost(x.expr, actual[i].expr)) {
                        s.upper_args[pc] = arg;
                        break;
                    }
                }
            }
            v = v.restrict(x.lo, x.hi);
            v.zeros = @max(v.zeros, x.zeros());
            if (x.span) |span| v.include(span.memory, span.bytes);
        }
    }
    if (f.result_slice) |slice| {
        const narrow = slice.bounds(p, use.args, s.after);
        v = v.restrict(narrow.lo, narrow.hi);
    }
    if (f.finite) |spec| if (v.lo != v.hi and use.args.len == spec.ssa.params) {
        var args: [@import("proof_finite.zig").max_args]Value = undefined;
        for (use.args, 0..) |id, i| args[i] = s.after[id].value();
        if (spec.bounds(ctx, p, args[0..use.args.len])) |b| v = v.restrict(b.lo, b.hi);
    };
    switch (f.kind) {
        .allocate => {
            v.include(f.mem, size.lo);
            v = v.restrict(0, f.bound -| size.lo);
        },
        .aligned => {
            v = v.restrict(size.lo, (@min(size.hi, f.bound) +| f.padding) & ~f.padding);
            v.zeros = @max(v.zeros, @as(u5, @intCast(@min(16, @ctz(~f.padding)))));
        },
        .extend => {
            v.include(f.mem, 0);
            v = v.restrict(s.after[use.x].lo +| size.lo, f.bound);
        },
        .checked_product => v = v.restrict(0, f.bound),
        else => {},
    }
    return v;
}
// Keep a signed hull across zero. Project the mathematical result into
// both orders independently, since the cut at INT_MIN need not coincide
// with the cut at zero. All endpoint products of two i32 values fit i64.
fn signedTransfer(op: u16, normal: Bounds, x: Bounds, y: Bounds) Bounds {
    const bias: i64 = 1 << 31;
    const a = @as(i64, x.signed_lo) - bias;
    const b = @as(i64, x.signed_hi) - bias;
    const c = @as(i64, y.signed_lo) - bias;
    const d = @as(i64, y.signed_hi) - bias;
    const lo, const hi = switch (op) {
        106 => .{ a + c, b + d },
        107 => .{ a - d, b - c },
        108 => .{ @min(a * c, a * d, b * c, b * d), @max(a * c, a * d, b * c, b * d) },
        116, 117 => blk: {
            // Shifts mask their count before choosing the scale.
            const contiguous = y.lo >> 5 == y.hi >> 5;
            const small: u5 = if (contiguous) @truncate(y.lo) else 0;
            const large: u5 = if (contiguous) @truncate(y.hi) else 31;
            if (op == 117) break :blk .{ a >> (if (a < 0) small else large), b >> (if (b < 0) large else small) };
            break :blk .{ a << (if (a < 0) large else small), b << (if (b < 0) small else large) };
        },
        else => return normal,
    };
    if (hi - lo >= max) return normal;
    const out = modular(normal, lo, hi);
    const low: u32 = @truncate(@as(u64, @bitCast(lo + bias)));
    const high: u32 = @truncate(@as(u64, @bitCast(hi + bias)));
    if (low > high) return out;
    return (Bounds{ .signed_lo = low, .signed_hi = high }).signedMeet(out);
}

// Evaluate a definition in its owner's SSA namespace. Only use the
// module-wide argument/result envelopes, never a replay's specific
// arguments, guards after the store, or the reader's local SSA IDs.
fn sourceBounds(src: @import("memory_ssa.zig").Source, p: *proof.State, ctx: anytype, block: u32, id: u32, fuel: *usize) !Bounds {
    if (id == 0 or fuel.* == 0) return .{};
    fuel.* -= 1;
    const fx = ctx.effects[src.function];
    const ssa = fx.ssa.?;
    if (id >= ssa.phi_start) {
        const first = ssa.blocks[block].first;
        if (id < first) return .{};
        const slot = id - first;
        if (block == 0) {
            if (slot >= ssa.params) return Bounds.constant(0);
            return Bounds.of(ctx.old[src.function].args[slot]);
        }
        const g = fx.graph.?;
        var all: ?Bounds = null;
        for (g.blocks[block].incoming) |k| {
            const edge = g.edges[k];
            if (!g.blocks[edge.from].reachable) continue;
            const b = try sourceBounds(src, p, ctx, edge.from, ssa.argument(g, edge, slot), fuel);
            if (all) |*total| total.join(b) else all = b;
        }
        return all orelse .{};
    }
    if (id > src.code.len) return .{};
    const ins = src.code[id - 1];
    const u = ssa.uses[id - 1];
    return switch (ins.op) {
        16 => Bounds.of(ctx.old[ins.arg].results[0].value),
        35 => if (ins.aux != 0) Bounds.constant(ins.arg) else .{},
        45, 49 => .{ .hi = 255 },
        47, 51 => .{ .hi = 65535 },
        65, 66 => Bounds.constant(ins.arg),
        69...102 => .{ .hi = 1 },
        106...108, 110, 112...118 => blk: {
            const x = try sourceBounds(src, p, ctx, block, u.x, fuel);
            const y = try sourceBounds(src, p, ctx, block, u.y, fuel);
            break :blk Bounds.of(try p.binary(ins.op, x.value(), y.value()));
        },
        else => .{},
    };
}

// Reaching definitions outside this function have their own SSA IDs.
// Use the same join for ordinary transfers and loop induction seeds.
pub fn foreignBounds(sources: []const @import("memory_ssa.zig").Source, p: *proof.State, ctx: anytype) !?Bounds {
    var result: ?Bounds = null;
    for (sources) |src| {
        var fuel: usize = 32;
        const b = try sourceBounds(src, p, ctx, src.block, src.value, &fuel);
        if (result) |*all| all.join(b) else result = b;
    }
    return result;
}

// Transport both operands along the same edges. Stop at a backedge:
// a different iteration's call is not a witness for this subtraction.
fn subtractsPart(s: Solution, pc: usize) bool {
    if (s.upper_args.len == 0) return false;
    var a = s.ssa.uses[pc].x;
    var b = s.ssa.uses[pc].y;
    var block = s.graph.block_at[pc];
    var fuel: usize = 64;
    while (b >= s.ssa.phi_start and fuel > 0) : (fuel -= 1) {
        const e = @import("proof_choice.zig").predecessor(s.graph, block) orelse return false;
        if (e.from >= block) return false;
        a = s.ssa.edgeValue(s.graph, e, a) orelse return false;
        b = s.ssa.edgeValue(s.graph, e, b) orelse return false;
        block = e.from;
    }
    if (b <= s.graph.blocks[block].start or b > s.graph.blocks[block].end) return false;
    return s.ssa.sameValue(s.graph, block, a, s.upper_args[b - 1], &fuel);
}

fn instruction(s: Solution, pc: usize, p: *proof.State, ctx: anytype, relational: bool) !Bounds {
    const ins = s.code[pc];
    const u = s.ssa.uses[pc];
    const x = s.after[u.x];
    const y = s.after[u.y];
    return switch (ins.op) {
        16 => try s.callResult(pc, p, ctx),
        27 => blk: {
            const cond = s.after[u.z];
            if (cond.lo != 0) break :blk x;
            if (cond.hi == 0) break :blk y;
            // Select evaluates both arms. Refine only the chosen value,
            // never the operands or any accesses used to compute them.
            var yes: usize = 24;
            var no: usize = 24;
            var r = if (u.x != 0) s.guard(u.x, x, u.z, true, &yes) else x;
            r.join(if (u.y != 0) s.guard(u.y, y, u.z, false, &no) else y);
            break :blk r;
        },
        32, 34, 167, 172, 173 => x,
        35 => if (ins.aux != 0) Bounds.constant(ins.arg) else Bounds.of(ctx.globals[ins.arg]),
        40, 45, 47 => blk: {
            // Use definition-time facts only. In particular a check after
            // the store cannot narrow values on a different incoming edge.
            const mask: u32 = switch (ins.op) {
                45 => 255,
                47 => 65535,
                else => max,
            };
            const defs = u.memory orelse break :blk .{ .hi = mask };
            var result = try foreignBounds(defs.callers, p, ctx);
            if (ins.op != 40) if (result) |b| {
                result = b.truncated(mask);
            };
            for (defs.stores) |store| {
                const written = s.bounds[s.ssa.uses[store].y];
                const b = if (ins.op == 40) written else written.truncated(mask);
                if (result) |*all| all.join(b) else result = b;
            }
            break :blk result orelse .{ .hi = mask };
        },
        49 => .{ .hi = 255 },
        51 => .{ .hi = 65535 },
        65, 66 => Bounds.constant(ins.arg),
        69 => .{ .lo = @intFromBool(x.hi == 0), .hi = @intFromBool(x.lo == 0) },
        70...79, 106...108, 110, 112...118 => blk: {
            const out = if (relational) try s.paired(pc, p, x, y) else Bounds.of(try p.binary(ins.op, x.value(), y.value()));
            const bounded = if (ins.op == 107 and out.hi > x.hi and s.subtractsPart(pc)) out.restrict(0, x.hi) else out;
            if (ins.op == 118) if (@import("proof_shift.zig").recognize(s.code, s.ssa, pc)) |f| {
                const image = f.project(.{ .low = x.lo, .high = x.hi });
                break :blk bounded.restrict(image.low, image.high);
            };
            break :blk signedTransfer(ins.op, bounded, x, y);
        },
        80...102 => .{ .hi = 1 },
        103...105, 121...123 => blk: {
            var count = x.value().bitCount(ins.op);
            if (u.nonzero_operand) switch (ins.op) {
                103, 104 => count.intersect(0, 31),
                121, 122 => count.intersect(0, 63),
                105, 123 => count.intersect(1, 64),
                else => unreachable,
            };
            break :blk Bounds.of(count);
        },
        else => if (@import("opcode.zig").simdInteger(ins.op)) |range| .{
            .hi = range.unsignedMax(),
            .signed_lo = @as(u32, @bitCast(range.lo)) ^ (1 << 31),
            .signed_hi = @as(u32, @bitCast(range.hi)) ^ (1 << 31),
        } else .{},
    };
}
// Induction closes inner loops before their parents. During the subsequent
// forward sweep, reapply both displacement bounds to the new entry
// range. The first pass may have used the widened outer cursor as the seed.
fn applyTravel(s: Solution, index: usize, slot: u32, distance: Relative.Travel, out: *Bounds) void {
    if (index == 0) return;
    var entry: ?Bounds = null;
    for (s.graph.blocks[index].incoming) |k| {
        const edge = s.graph.edges[k];
        if (edge.from >= index or !s.graph.blocks[edge.from].reachable) continue;
        const b = s.edgeValue(edge, s.ssa.argument(s.graph, edge, slot));
        if (entry) |*seed| seed.join(b) else entry = b;
    }
    const seed = entry orelse return;
    if (distance.expand(seed.lo, seed.hi)) |range| {
        const lo = @max(out.lo, range.lo);
        const hi = @min(out.hi, range.hi);
        if (lo <= hi) out.* = out.restrict(lo, hi);
    }
}

fn sweep(s: Solution, p: *proof.State, ctx: anytype, round: usize, descending: bool) !bool {
    var changed = false;
    for (s.graph.blocks, s.ssa.blocks, 0..) |b, block, index| {
        if (!b.reachable or b.start == s.code.len) continue;
        for (block.live) |slot| {
            const out = &s.bounds[block.first + slot];
            var candidate: ?Bounds = if (index == 0) Bounds.of(p.locals[slot]) else null;
            var cyclic = false;
            for (b.incoming) |k| {
                const e = s.graph.edges[k];
                if (!s.graph.blocks[e.from].reachable) continue;
                if (e.from >= index) {
                    cyclic = true;
                    if (round == 0) continue;
                }
                const input = s.ssa.argument(s.graph, e, slot);
                const v = s.edgeValue(e, input);
                if (candidate) |*c| c.join(v) else candidate = v;
            }
            var next = candidate orelse Bounds{};
            if (round != 0 and !descending) {
                next.join(out.*);
                if (cyclic and round >= 3) {
                    if (next.lo < out.lo) next.lo = 0;
                    if (next.hi > out.hi) next.hi = max;
                    if (next.signed_lo < out.signed_lo) next.signed_lo = 0;
                    if (next.signed_hi > out.signed_hi) next.signed_hi = max;
                    if (next.room < out.room) next.room = 0;
                }
            }
            if (descending) {
                next.lo = @max(next.lo, out.lo);
                next.hi = @min(next.hi, out.hi);
                next.zeros = @max(next.zeros, out.zeros);
                if (out.memory != max) next.include(out.memory, out.room);
                if (next.lo > next.hi) next = out.* else next = out.signedMeet(next);
                if (cyclic and s.relative.len != 0) {
                    if (s.relative[block.first + slot].travel) |distance|
                        s.applyTravel(index, slot, distance, &next);
                }
            }
            // Widening a cyclic join can forget the actual argument even
            // when every latch forwards it unchanged. The copy graph is
            // independent of this fixpoint. Retain tighter edge guards.
            if (cyclic and index != 0) {
                if (s.ssa.parameter(block.first + slot)) |root| {
                    const entry = s.bounds[root];
                    if (next.lo < entry.lo or next.hi > entry.hi)
                        next = next.restrict(entry.lo, entry.hi);
                }
            }
            s.reduce(block.first + slot, &next);
            if (!std.meta.eql(next, out.*)) changed = true;
            out.* = next;
        }
        for (block.live) |slot| s.after[block.first + slot] = s.bounds[block.first + slot];
        for (b.start..b.end) |pc| {
            const ins = s.code[pc];
            if (ins.op > 15 and ins.give == 1) {
                // Acyclic components admit a single topological pass.
                // In cycles, establish the interval invariant before
                // using predecessor-specific correlations to narrow it.
                var v = try s.instruction(pc, p, ctx, descending or !s.graph.cyclic);
                // A loop-carried memory version is a phi too. Keep the
                // ascending phase inflationary, then intersect with the
                // inductive bound during descending sweeps.
                if (!descending and round != 0) if (s.ssa.uses[pc].memory) |reaching| {
                    for (reaching.stores) |def| if (def >= pc) {
                        v.join(s.bounds[pc + 1]);
                        break;
                    };
                };
                if (descending) {
                    // A closed recurrence may relate operands more precisely
                    // than a fresh transfer on their separate intervals.
                    const established = s.bounds[pc + 1];
                    if (established.lo > v.lo or established.hi < v.hi)
                        v = v.restrict(established.lo, established.hi);
                    if (s.ssa.uses[pc].memory != null and established.memory != max)
                        v.include(established.memory, established.room);
                }
                s.reduce(pc + 1, &v);
                if (!std.meta.eql(v, s.bounds[pc + 1])) changed = true;
                s.bounds[pc + 1] = v;
                s.after[pc + 1] = v;
            } else if (ins.op == 16 and ins.give > 1) {
                const start = s.ssa.uses[pc].results;
                for (ctx.old[ins.arg].results, 0..) |result, i| {
                    const value = Bounds.of(result.value);
                    s.bounds[start + i] = value;
                    s.after[start + i] = value;
                }
            }
            s.commit(pc, p, ctx);
        }
    }
    return changed;
}

fn copyInput(s: Solution, id: u32, edge: ?u32) Bounds {
    return if (edge) |k| s.edgeValue(s.graph.edges[k], id) else s.bounds[id];
}

// Widening can forget a saved value even after the source counter
// stabilizes. At a closed solution the hull of exits from each copy
// cycle bounds every member by induction on the dynamic copy chain.
// Only narrow scalar intervals. A copied pointer's lifetime may differ.
fn narrowCopies(s: Solution) bool {
    var changed = false;
    for (s.ssa.copy_cycles) |cycle| {
        const input = cycle.hull(s, copyInput) orelse continue;
        for (cycle.targets) |id| {
            const b = &s.bounds[id];
            const lo = @max(input.lo, b.lo);
            const hi = @min(input.hi, b.hi);
            if (lo > hi or (lo == b.lo and hi == b.hi)) continue;
            b.lo = lo;
            b.hi = hi;
            changed = true;
        }
    }
    return changed;
}

pub fn solve(p: *proof.State, ctx: anytype, code: []const Inst) !?Solution {
    const fx = ctx.effects[ctx.at];
    const ssa = fx.ssa orelse return null;
    // The scalar transfer allocates transient literal expressions. No
    // expression escapes into the numeric solution or the next function.
    const scratch = fx.dataflow_scratch.?;
    _ = scratch.reset(.retain_capacity);
    var temp = proof.Report{ .a = scratch.allocator(), .collecting = true };
    var state = p.*;
    state.report = &temp;
    const cells = try temp.a.alloc(Bounds, ssa.size);
    @memset(cells, .{});
    const relative: []Relative = if (ctx.relative) |facts| facts[ctx.at] else &.{};
    const upper_args = try temp.a.alloc(u32, code.len);
    @memset(upper_args, 0);
    const s = Solution{ .relative = relative, .ssa = ssa, .residues = fx.residues, .graph = fx.graph.?, .code = code, .bounds = cells, .after = try temp.a.dupe(Bounds, cells), .prior = p.report.use_prior, .effects = ctx.effects, .upper_args = upper_args };
    for (0..16) |round| {
        const changed = try s.sweep(&state, ctx, round, false);
        if (!s.graph.cyclic) {
            if (@import("proof_correlated.zig").refine(s)) _ = try s.sweep(&state, ctx, round, true);
            return s;
        }
        if (round == 0 or changed) continue;
        for (0..3) |_| if (!try s.sweep(&state, ctx, round, true)) break;
        const orbit = @import("proof_orbit.zig").refine(s);
        const inferred = try @import("proof_induction.zig").infer(s, &state, ctx);
        const correlated = @import("proof_correlated.zig").refine(s);
        if (s.narrowCopies() or inferred or orbit or correlated) {
            for (0..3) |_| if (!try s.sweep(&state, ctx, round, true)) break;
        }
        return s;
    }
    return null;
}
pub fn refineResult(s: Solution, pc: usize, v: *Value) void {
    if (!s.graph.blocks[s.graph.block_at[pc]].reachable) return;
    s.bounds[pc + 1].refine(v);
}
pub fn refineRead(s: Solution, pc: usize, v: *Value) void {
    if (!s.graph.blocks[s.graph.block_at[pc]].reachable) return;
    s.bounds[pc + 1].refine(v);
}

pub fn enter(s: Solution, pc: usize, p: *proof.State) void {
    const i = s.graph.block_at[pc];
    const b = s.graph.blocks[i];
    if (!b.reachable or b.start != pc) return;
    const block = s.ssa.blocks[i];
    for (block.live) |slot| {
        const numeric = s.bounds[block.first + slot];
        const v = if (slot < s.ssa.locals) &p.locals[slot] else if (p.stack.items.len == b.height) &p.stack.items[slot - s.ssa.locals] else continue;
        numeric.refine(v);
    }
}
