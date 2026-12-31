//! Split a bounded loop parameter for one iteration, including all
//! iterations of its nested loops. The header starts with the closed
//! facts for an arbitrary visit. No split is carried into the next visit.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Context = @import("inference.zig").Context;
const Ranges = @import("proof_ranges.zig");
const Replay = @import("proof_scalar_slice.zig");
const Proof = @import("proof.zig");
const Set = Ranges.Set;
const Window = @This();

numeric: *Proof.State,
ctx: Context,
f: usize,
g: Graph,
ssa: SSA,
code: []const Inst,
first: usize,
end: usize,
values: []Set,
merged: []Set,
alive: []bool,

fn call(w: Window, funcs: anytype, pc: usize) Set {
    const args = w.ssa.uses[pc].args;
    var params: [12]Proof.Value = undefined;
    if (args.len > params.len) return Ranges.top;
    for (args, 0..) |id, j| {
        const v = w.values[id];
        if (v.len == 0) return .{};
        params[j] = .{ .lo = v.parts[0].low, .hi = v.parts[v.len - 1].high };
    }
    var replay = Replay{ .ctx = w.ctx, .numeric = w.numeric, .fuel = 64 };
    const actual: []const Proof.Value = params[0..args.len];
    const frame = Replay.Call{ .caller = w.f, .pc = pc, .parent = null, .arguments = &actual };
    const result = replay.resultAtCall(funcs, w.code[pc].arg, 0, frame, 12) orelse return Ranges.top;
    return Set.single(result.lo, result.hi);
}

pub fn permits(w: Window, e: Graph.Edge) bool {
    if (!w.alive[e.from]) return false;
    if (e.kind != .yes and e.kind != .no) return true;
    const condition = w.values[w.ssa.blocks[e.from].condition];
    if (condition.len == 0) return false;
    return if (e.kind == .yes) condition.parts[condition.len - 1].high > 0 else condition.parts[0].low == 0;
}

pub fn initialize(w: Window) void {
    const s = w.ssa;
    const g = w.g;
    const v = w.values;
    // Unknown values, including projections from calls with multiple
    // returns, keep their closed interval. Only local definitions for
    // which we perform a full transfer may start at bottom.
    for (v, 0..) |*item, id| {
        const bound = Ranges.limits(w.ctx, w.f, id);
        item.* = Set.single(bound.low, bound.high);
    }
    v[0] = Ranges.top;
    @memset(w.alive, false);
    w.alive[w.first] = true;
    for (w.first..w.end) |i| {
        const b = g.blocks[i];
        if (!b.reachable) continue;
        if (i != w.first) for (s.blocks[i].live) |slot| {
            v[s.blocks[i].first + slot] = .{};
        };
        for (b.start..b.end) |pc| if (w.code[pc].give == 1) {
            v[pc + 1] = .{};
        };
    }
}

pub fn solve(w: Window, funcs: anytype, fuel: *usize) bool {
    const g = w.g;
    const s = w.ssa;
    const v = w.values;
    for (0..48) |_| {
        var changed = false;
        for (w.first..w.end) |i| {
            const b = g.blocks[i];
            if (!b.reachable) continue;
            const cost = b.end - b.start + s.blocks[i].live.len;
            if (cost > fuel.*) return false;
            fuel.* -= cost;
            if (i != w.first and !w.alive[i]) {
                for (b.incoming) |k| {
                    const edge = g.edges[k];
                    if (!g.blocks[edge.from].reachable) continue;
                    if (edge.from < w.first or edge.from >= w.end) return false;
                    if (!w.permits(edge)) continue;
                    w.alive[i] = true;
                    changed = true;
                    break;
                }
                if (!w.alive[i]) continue;
            }
            if (i != w.first) for (s.blocks[i].live) |slot| {
                const dest = s.blocks[i].first + slot;
                for (b.incoming) |k| {
                    const edge = g.edges[k];
                    if (!g.blocks[edge.from].reachable) continue;
                    if (edge.from < w.first or edge.from >= w.end) return false;
                    if (!w.permits(edge)) continue;
                    const id = s.argument(g, edge, slot);
                    const incoming = Ranges.edgeRange(w.code, s, g, edge, id, v);
                    v[dest].merge(incoming, Ranges.limits(w.ctx, w.f, dest), &changed);
                }
            };
            for (b.start..b.end) |pc| {
                const ins = w.code[pc];
                if (ins.give != 1) continue;
                const out = if (ins.op == 16) w.call(funcs, pc) else Ranges.scalar(w.code, b, pc, s, v);
                v[pc + 1].merge(out, Ranges.limits(w.ctx, w.f, pc + 1), &changed);
            }
        }
        if (changed) continue;
        return true;
    }
    return false;
}

pub fn collect(w: Window, id: usize) void {
    const bound = Ranges.limits(w.ctx, w.f, id);
    const values = w.values[id];
    var ignored = false;
    // Unresolved or unreachable producers must not narrow the aggregate.
    w.merged[id].merge(if (values.len == 0) Ranges.top else values, bound, &ignored);
}

fn refineKey(w: Window, funcs: anytype, key: usize, fuel: *usize) bool {
    const split = Ranges.limits(w.ctx, w.f, key);
    @memset(w.merged, .{});
    for (0..split.high - split.low + 1) |j| {
        w.initialize();
        w.values[key] = Set.single(split.low + @as(u32, @intCast(j)), split.low + @as(u32, @intCast(j)));
        if (!w.solve(funcs, fuel)) return false;
        for (w.first..w.end) |i| {
            const b = w.g.blocks[i];
            if (!w.alive[i]) continue;
            if (i != w.first) for (w.ssa.blocks[i].live) |slot| w.collect(w.ssa.blocks[i].first + slot);
            for (b.start..b.end) |pc| if (w.code[pc].give == 1) {
                w.collect(pc + 1);
            };
        }
    }
    return w.publish();
}

pub fn publish(w: Window) bool {
    var changed = false;
    for (w.merged, w.ctx.relative.?[w.f]) |set, *fact| {
        if (set.len == 0) continue;
        const lo = @max(fact.low, set.parts[0].low);
        const hi = @min(fact.high, set.parts[set.len - 1].high);
        if (lo > hi or (lo == fact.low and hi == fact.high)) continue;
        fact.low = lo;
        fact.high = hi;
        changed = true;
    }
    return changed;
}

pub fn refine(a: std.mem.Allocator, numeric: *Proof.State, funcs: anytype, ctx: Context, f: usize) !bool {
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return false;
    const g = fx.graph orelse return false;
    if (ctx.relative.?[f].len != s.size or !g.cyclic) return false;
    const code = funcs[f].lowered.?.code.items;
    var changed = false;
    var work: usize = 300000;
    var buffers: ?[]Set = null;
    const alive = try a.alloc(bool, g.blocks.len);
    for (code, 0..) |ins, pc| {
        if (ins.op != 3 or g.regions[pc].branches == 0) continue;
        const first = g.block_at[pc + 1];
        const end = g.block_at[g.regions[pc].end] + 1;
        if (!g.blocks[first].reachable or first >= end) continue;
        for (s.blocks[first].live) |slot| {
            if (work == 0) return changed;
            const key = s.blocks[first].first + slot;
            const limit = Ranges.limits(ctx, f, key);
            if (limit.low >= limit.high or limit.high - limit.low >= 8) continue;
            // A loop-carried definition with more than one possible
            // visit. Skip variables preserved on every back edge.
            const carried = for (g.blocks[first].incoming) |k| {
                const edge = g.edges[k];
                if (edge.from >= first and s.argument(g, edge, slot) != key and g.blocks[edge.from].reachable) break true;
            } else false;
            if (!carried) continue;
            if (buffers == null) buffers = try a.alloc(Set, 2 * s.size);
            const w = Window{ .numeric = numeric, .ctx = ctx, .f = f, .g = g, .ssa = s, .code = code, .first = first, .end = end, .values = buffers.?[0..s.size], .merged = buffers.?[s.size..], .alive = alive };
            changed = w.refineKey(funcs, key, &work) or changed;
        }
    }
    return changed;
}
