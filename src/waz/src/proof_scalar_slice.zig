//! Re-evaluate a scalar SSA slice with the actual arguments from a call.
//! This can narrow integer intervals, but never establishes pointer identity.
const std = @import("std");
const Proof = @import("proof.zig");
const Context = @import("inference.zig").Context;
const Replay = @This();

ctx: Context,
numeric: *Proof.State,
fuel: usize = 2048,
checking_exit: bool = false,

// A return edge identifies the invocation that supplied the formal
// parameters. Only an unbound frame must meet every possible caller.
pub const Call = struct {
    caller: usize,
    pc: usize,
    parent: ?*const Call,
    activation: ?*const Activation = null,
    arguments: ?*const []const Proof.Value = null,
};

// A caller's loop may compute a different displacement for each incoming
// edge. Keep the solution on that edge, never on the function: two active
// frames (including recursive calls) can have different bounds for one ID.
pub const Activation = struct {
    function: usize,
    bounds: []const Interval,

    pub const Interval = struct { low: u32, high: u32 };
};

// A pointer can be formed before its index is checked. Re-evaluate the
// integer slice on the arm which forwards that pointer, using the same
// SSA values as the predicate. Stop at block entries: following a phi
// with this predicate could constrain a different loop iteration.
pub fn onArm(d: *Replay, code: []const @import("stack_ir.zig").Inst, f: usize, from: usize, arm: @import("ssa_ir.zig").Condition, id: u32, depth: usize) Proof.Value {
    const fx = d.ctx.effects[f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const facts = d.ctx.relative.?[f];
    if (id == 0 or id >= facts.len or d.fuel == 0) return .{};
    d.fuel -= 1;
    const block = cfg.blocks[from];
    const interval = @import("proof_ranges.zig").armInterval(code, s, block, arm, id, facts);
    const base = Proof.Value{ .lo = interval.low, .hi = interval.high };
    if (depth == 0 or base.lo == base.hi or id <= block.start or id > block.end) return base;
    const op = code[id - 1].op;
    if (op < 106 or op > 118) return base;
    const u = s.uses[id - 1];
    const x = d.onArm(code, f, from, arm, u.x, depth - 1);
    const y = d.onArm(code, f, from, arm, u.y, depth - 1);
    var out = Proof.Value{};
    d.numeric.transferInteger(&out, op, x, y, x.lo >= y.hi);
    const lo = @max(out.lo, base.lo);
    const hi = @min(out.hi, base.hi);
    return if (lo <= hi) .{ .lo = lo, .hi = hi } else base;
}

// A forwarded parameter still denotes the entry value, but it need not
// retain the entry interval. Replay the opposite operand in the same
// activation, so a caller's length stays paired with its own index.
fn guarded(d: *Replay, funcs: anytype, f: usize, block: usize, root: u32, call: *const Call, depth: usize, value: Proof.Value) Proof.Value {
    const fx = d.ctx.effects[f];
    const s = fx.ssa.?;
    const cfg = fx.graph.?;
    const code = funcs[f].lowered.?.code.items;
    if (cfg.blocks[0].incoming.len != 0) return value;
    var v = value;
    var at = block;
    while (at != 0 and d.fuel != 0 and depth != 0 and v.lo < v.hi) {
        d.fuel -= 1;
        var incoming: ?u32 = null;
        for (cfg.blocks[at].incoming) |k| {
            if (!cfg.blocks[cfg.edges[k].from].reachable) continue;
            if (incoming != null) return v;
            incoming = k;
        }
        const edge = cfg.edges[incoming orelse break];
        at = edge.from;
        // Only conjuncts required on this edge constrain the argument.
        // Bind the other operand to this call before applying the gap
        // between the two original SSA operands.
        var buf: [8]@import("ssa_ir.zig").Condition = undefined;
        const rules = s.conditions(cfg, code, edge, &buf) orelse continue;
        for (rules) |rule| {
            const args = s.uses[rule.id - 1];
            const left = s.parameter(args.x) == root;
            if (left == (s.parameter(args.y) == root)) continue;
            const other = if (left) args.y else args.x;
            if (@import("ssa_order.zig").Comparison.fromCondition(code, s, rule)) |order| {
                const limit = d.scalar(funcs, f, at, other, call, depth - 1);
                const gap = order.minimumGap(code, s, fx.residues);
                if (other == order.high) {
                    if (gap > limit.hi) return value;
                    v.hi = @min(v.hi, limit.hi - @as(u32, @intCast(gap)));
                } else {
                    if (gap > std.math.maxInt(u32) - limit.lo) return value;
                    v.lo = @max(v.lo, limit.lo + @as(u32, @intCast(gap)));
                }
            } else if (Proof.comparisonOnEdge(code[rule.id - 1].op, rule.taken) == 70) {
                const limit = d.scalar(funcs, f, at, other, call, depth - 1);
                v.lo = @max(v.lo, limit.lo);
                v.hi = @min(v.hi, limit.hi);
            }
            if (v.lo > v.hi) return value;
        }
    }
    return v;
}

// Walk the incoming edges of a return in the same invocation. An arm
// can be omitted only if every path from entry contradicts a condition.
// An offset reached through a loop must satisfy this on every lap.
// Bound this secondary search independently of the number of CFG nodes.
fn possibleReturn(d: *Replay, funcs: anytype, f: usize, call: *const Call, exit: u32, depth: usize) bool {
    const fx = d.ctx.effects[f];
    const graph = fx.graph.?;
    const s = fx.ssa.?;
    if (depth == 0 or graph.blocks[0].incoming.len != 0) return true;
    var pending: [64]u32 = undefined;
    pending[0] = exit;
    var count: usize = 1;
    var next: usize = 0;
    while (next < count) : (next += 1) {
        if (d.fuel == 0) return true;
        d.fuel -= 1;
        const edge = graph.edges[pending[next]];
        const from = edge.from;
        if (!graph.blocks[from].reachable) continue;
        if (edge.kind == .yes or edge.kind == .no) {
            const condition = s.blocks[from].condition;
            const test_value = d.scalar(funcs, f, from, condition, call, @min(depth - 1, 8));
            if (test_value.lo <= test_value.hi and
                (if (edge.kind == .yes) test_value.hi == 0 else test_value.lo != 0)) continue;
        }
        if (from == 0) return true;
        const inputs = graph.blocks[from].incoming;
        if (inputs.len == 0 or inputs.len > pending.len) return true;
        for (inputs) |pred| {
            if (std.mem.indexOfScalar(u32, pending[0..count], pred) != null) continue;
            if (count == pending.len) return true;
            pending[count] = pred;
            count += 1;
        }
    }
    return false;
}

// Replay one result slot in the calling context. Keep the join across
// all possible normal returns. A missing producer or exhausted budget
// retains the closed result, including on recursive calls.
pub fn resultAtCall(d: *Replay, funcs: anytype, f: usize, slot: usize, call: Call, depth: usize) ?Proof.Value {
    const callee = d.ctx.effects[f];
    const graph = callee.graph orelse return null;
    const body = callee.ssa orelse return null;
    const arity = funcs[f].results.len;
    if (slot >= arity) return null;
    var merged: ?Proof.Value = null;
    const exits = graph.blocks[graph.blocks.len - 1].incoming;
    // Checking reachability must not consume the caller's budget for
    // computing the actual values. A condition calling another helper
    // uses its full return union without spawning another path search.
    var guards = Replay{ .ctx = d.ctx, .numeric = d.numeric, .fuel = 128, .checking_exit = true };
    for (exits) |k| {
        const edge = graph.edges[k];
        if (!graph.blocks[edge.from].reachable) continue;
        if (!d.checking_exit and exits.len > 1 and !guards.possibleReturn(funcs, f, &call, k, depth)) continue;
        const value = body.returnValue(edge, arity, slot) orelse return null;
        const v = d.scalar(funcs, f, edge.from, value, &call, depth);
        if (merged) |*old| {
            old.lo = @min(old.lo, v.lo);
            old.hi = @max(old.hi, v.hi);
        } else merged = v;
    }
    return merged;
}

// A function summary joins the bounds from all invocations. Replay only
// the scalar SSA slice that computes a displacement with the actual
// arguments of the same invocation as the object. At a cut, retain
// the previously proven interval. In particular a cycle never yields
// a smaller bound just because the search ran out of fuel.
pub fn scalar(d: *Replay, funcs: anytype, f: usize, block: usize, id: u32, call: ?*const Call, depth: usize) Proof.Value {
    const facts = d.ctx.relative.?[f];
    if (id == 0 or id >= facts.len) return .{};
    var b = facts[id];
    if (call) |frame| if (frame.activation) |row| {
        if (row.function == f and id < row.bounds.len) {
            const range = row.bounds[id];
            const low = @max(b.low, range.low);
            const high = @min(b.high, range.high);
            if (low <= high) {
                b.low = low;
                b.high = high;
            }
        }
    };
    const fallback = Proof.Value{ .lo = b.low, .hi = b.high };
    if (b.low > b.high) return .{};
    if (b.low == b.high or depth == 0 or d.fuel == 0) return fallback;
    d.fuel -= 1;
    const fx = d.ctx.effects[f];
    const s = fx.ssa orelse return fallback;
    const cfg = fx.graph.?;
    const code = funcs[f].lowered.?.code.items;
    var result: Proof.Value = .{};
    if (id >= s.phi_start) {
        if (block != 0) if (s.parameter(id)) |root| {
            const actual = d.scalar(funcs, f, 0, root, call, depth - 1);
            if (actual.lo > b.high or b.low > actual.hi) return fallback;
            const v = Proof.Value{ .lo = @max(actual.lo, b.low), .hi = @min(actual.hi, b.high) };
            const first = s.blocks[block].first;
            if (call == null or id < first or id - first >= s.locals + cfg.blocks[block].height) return v;
            return d.guarded(funcs, f, block, root, call.?, depth - 1, v);
        };
        const slot = std.math.sub(u32, id, s.blocks[block].first) catch return fallback;
        if (slot >= s.locals + cfg.blocks[block].height) return fallback;
        if (block == 0) {
            const frame = call orelse return fallback;
            if (cfg.blocks[0].incoming.len != 0) return fallback;
            const outer = d.ctx.effects[frame.caller];
            const args = outer.ssa.?.uses[frame.pc].args;
            if (slot >= args.len) return fallback;
            result = if (frame.arguments) |values| values.*[slot] else d.scalar(funcs, frame.caller, outer.graph.?.block_at[frame.pc], args[slot], frame.parent, depth - 1);
        } else {
            // A closed induction already summarizes every
            // back edge. Replay its entry once with the actual arguments.
            // Re-entering the loop would lose the caller binding at the
            // recursion limit, even for a loop-invariant local.
            const travel = b.boundedTravel();
            var first = true;
            for (cfg.blocks[block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                if (travel != null and edge.from >= block) continue;
                const v = d.scalar(funcs, f, edge.from, s.argument(cfg, edge, slot), call, depth - 1);
                if (first) result = v else {
                    result.lo = @min(result.lo, v.lo);
                    result.hi = @max(result.hi, v.hi);
                }
                first = false;
            }
            if (first) return fallback;
            if (travel) |delta| {
                const range = delta.expand(result.lo, result.hi) orelse return fallback;
                result.lo = range.lo;
                result.hi = range.hi;
            }
        }
    } else {
        const def = s.definition(code, id) orelse return fallback;
        const op = code[def.pc];
        if (op.op == 65) return .{ .lo = op.arg, .hi = op.arg };
        if (op.op == 16) {
            const invocation = Call{ .caller = f, .pc = def.pc, .parent = call };
            result = d.resultAtCall(funcs, op.arg, def.index, invocation, depth - 1) orelse return fallback;
        } else if (op.op >= 69 and op.op <= 79 and call != null) {
            const u = s.uses[def.pc];
            const x = d.scalar(funcs, f, block, u.x, call, depth - 1);
            const y = if (op.op == 69) Proof.Value{} else d.scalar(funcs, f, block, u.y, call, depth - 1);
            result = @import("proof_ranges.zig").compare(op.op, x, y);
        } else if (op.op >= 103 and op.op <= 105 and call != null) {
            const x = d.scalar(funcs, f, block, s.uses[def.pc].x, call, depth - 1);
            result = x.bitCount(op.op);
        } else if (op.op == 27 and call != null) {
            const u = s.uses[def.pc];
            const condition = d.scalar(funcs, f, block, u.z, call, depth - 1);
            if (condition.lo > 0 or condition.hi == 0) {
                result = d.scalar(funcs, f, block, if (condition.lo > 0) u.x else u.y, call, depth - 1);
            } else {
                const yes = d.scalar(funcs, f, block, u.x, call, depth - 1);
                const no = d.scalar(funcs, f, block, u.y, call, depth - 1);
                result = if (@import("ssa_extremum.zig").selection(code, s, id)) |kind|
                    @import("proof_ranges.zig").extremumValue(kind, yes, no)
                else
                    .{ .lo = @min(yes.lo, no.lo), .hi = @max(yes.hi, no.hi) };
            }
        } else {
            if (call == null or op.op < 106 or op.op > 118) return fallback;
            const u = s.uses[def.pc];
            const x = d.scalar(funcs, f, block, u.x, call, depth - 1);
            const y = d.scalar(funcs, f, block, u.y, call, depth - 1);
            d.numeric.transferInteger(&result, op.op, x, y, x.lo >= y.hi);
        }
    }
    const lo = @max(result.lo, b.low);
    const hi = @min(result.hi, b.high);
    return if (lo <= hi) .{ .lo = lo, .hi = hi } else fallback;
}
