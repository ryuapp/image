//! Induction over the dynamic order of scalar definitions. Every operand
//! feeding a reaching write was evaluated before the read it supplies.
//! Build one equation per SSA value, including shared joins, so branches
//! that reconverge do not multiply the cost of traversing a writer.
const std = @import("std");
const Flow = @import("inference.zig");
const Definitions = @import("proof_global_reaching.zig");
const A = std.mem.Allocator;
const Key = struct { f: usize, id: u32 };
const Graph = @This();
a: A,
ctx: *const Flow.Context,
layout: *const @import("proof_layout.zig"),
nodes: std.array_hash_map.Auto(Key, Node) = .empty,
terms: std.ArrayList(Term) = .empty,
order_fuel: usize = 1 << 18,

const Bounds = struct {
    low: u32 = 0,
    high: u32 = std.math.maxInt(u32),
    // Keep zero separate when a join mixes a sentinel and an interval.
    // The extra endpoint is conditional and cannot by itself exclude zero.
    positive: u32 = 1,

    fn leastPositive(x: Bounds) u32 {
        return if (x.high == 0) std.math.maxInt(u32) else @max(x.low, x.positive);
    }

    fn intersect(x: Bounds, y: Bounds) Bounds {
        const low = @max(x.low, y.low);
        const high = @min(x.high, y.high);
        const positive = @max(x.leastPositive(), y.leastPositive());
        // On a temporarily empty edge, keep the two tentative interval
        // endpoints. Propagating the empty positive set as a word value
        // can introduce a spurious wrap on the next trip around a loop.
        return .{
            .low = if (low > 0 and positive <= high) positive else low,
            .high = high,
            .positive = positive,
        };
    }

    fn join(x: Bounds, y: Bounds) Bounds {
        return .{
            .low = @min(x.low, y.low),
            .high = @max(x.high, y.high),
            .positive = @min(x.leastPositive(), y.leastPositive()),
        };
    }
};
const Term = struct {
    index: usize,
    guard: Bounds,

    fn value(t: Term, nodes: []const Node) Bounds {
        return t.guard.intersect(nodes[t.index].candidate);
    }
};

const Node = struct {
    block: u32,
    known: Bounds,
    candidate: Bounds,
    first: usize = 0,
    end: usize = 0,
    floors: usize = 0,
    ceilings: usize = 0,
    rule: enum { closed, meet, add, sub, either, both, mul, shl, shr, div, rem, clz } = .closed,
    reductions: u8 = 0,
    expansions: u8 = 0,
    gaps: u8 = 0,

    fn init(block: u32, low: u32, high: u32) Node {
        return .{
            .block = block,
            .known = .{ .low = low, .high = high },
            .candidate = .{ .low = high, .high = low, .positive = if (low == high) @max(1, low) else std.math.maxInt(u32) },
        };
    }

    // Every concrete operand satisfies both inequalities at the induction
    // step. A tentative wrap exclusion must survive the final replay,
    // including any weakening of the opposite endpoint.
    fn evaluate(n: Node, nodes: []const Node, all: []const Term) Bounds {
        const last = n.end - n.ceilings;
        const args = all[n.first .. last - n.floors];
        if (n.rule == .closed or args.len == 0) return n.known;
        const x = args[0].value(nodes);
        if (n.rule == .meet) {
            var v = x;
            for (args[1..]) |arg| v = v.join(arg.value(nodes));
            // Return edges are alternatives. In contrast, every verified
            // argument bound holds at this particular invocation.
            for (all[last - n.floors .. last]) |floor| v.low = @max(v.low, floor.value(nodes).low);
            for (all[last..n.end]) |ceiling| v.high = @min(v.high, ceiling.value(nodes).high);
            return v;
        }
        if (n.rule == .clz) return .{ .low = @clz(x.high), .high = @clz(x.low) };
        const y = args[1].value(nodes);
        const rhs = nodes[args[1].index].known;
        const max = std.math.maxInt(u32);
        if ((n.rule == .both or n.rule == .either) and x.low <= x.high and y.low <= y.high) {
            const bits = @import("proof_arithmetic.zig").bitwise(if (n.rule == .both) 113 else 114, .{ .lo = x.low, .hi = x.high }, .{ .lo = y.low, .hi = y.high });
            return .{ .low = bits.lo, .high = bits.hi };
        }
        return switch (n.rule) {
            .add => .{ .low = if (@as(u64, x.high) + y.high <= max) x.low +| y.low else 0, .high = x.high +| y.high },
            .sub => .{ .low = x.low -| y.high, .high = if (x.low >= y.high) x.high -| y.low else max },
            .mul => .{ .low = if (@as(u64, x.high) * y.high <= max) x.low *| y.low else 0, .high = x.high *| y.high },
            .either => .{ .low = @max(x.low, y.low), .high = x.high +| y.high },
            // The divisor is nonzero on the continuing path. A shift
            // with a singleton distance uses its low five bits.
            .div => .{ .low = x.low / @max(y.high, 1), .high = x.high / @max(y.low, 1) },
            .rem => .{ .high = @min(x.high, y.high -| 1) },
            .shl => blk: {
                const k: u5 = @truncate(rhs.low);
                const scale = @as(u32, 1) << k;
                break :blk .{ .low = if (x.high <= @as(u32, max) >> k) x.low *| scale else 0, .high = x.high *| scale };
            },
            .shr => .{ .low = x.low >> @as(u5, @truncate(rhs.low)), .high = x.high >> @as(u5, @truncate(rhs.low)) },
            // Clearing bits removes at most the complement of the
            // other operand, even for a mask computed at run time.
            .both => .{ .low = x.low -| ~y.low, .high = @min(x.high, y.high) },
            else => unreachable,
        };
    }

    fn relax(n: *Node, checked: Bounds) bool {
        const v = n.known.intersect(checked);
        var changed = false;
        if (v.low < n.candidate.low) {
            n.reductions += 1;
            n.candidate.low = if (n.reductions > 16) n.known.low else v.low;
            changed = true;
        }
        if (v.high > n.candidate.high) {
            n.expansions += 1;
            n.candidate.high = if (n.expansions > 16) n.known.high else v.high;
            changed = true;
        }
        if (v.leastPositive() < n.candidate.positive) {
            n.gaps += 1;
            n.candidate.positive = if (n.gaps > 16) 1 else v.leastPositive();
            changed = true;
        }
        return changed;
    }
};

fn input(g: *Graph, f: usize, block: u32, id: u32, guard: Bounds) !void {
    const result = try g.nodes.getOrPut(g.a, .{ .f = f, .id = id });
    if (!result.found_existing) {
        const fact = g.ctx.relative.?[f][id];
        result.value_ptr.* = if (id == 0 or fact.low > fact.high)
            .{ .block = block, .known = .{}, .candidate = .{} }
        else
            Node.init(block, fact.low, fact.high);
    }
    try g.terms.append(g.a, .{ .index = result.index, .guard = guard });
}

fn expand(g: *Graph, funcs: anytype, key: Key, n: *Node) !void {
    const f = key.f;
    const fx = g.ctx.effects[f];
    const s = fx.ssa orelse return;
    const cfg = fx.graph.?;
    const id = key.id;
    if (n.known.low == n.known.high or key.id == 0) return;
    if (id >= s.phi_start) {
        if (n.block == 0) {
            const slot = id - s.phi_start;
            if (!g.layout.complete or g.ctx.old[f].external or cfg.blocks[0].incoming.len != 0) return;
            if (slot >= funcs[f].params.len or funcs[f].params[slot] != 0x7f) return;
            for (g.layout.callers[f].items) |call| {
                const fx_caller = g.ctx.effects[call.caller];
                const caller = fx_caller.ssa orelse return;
                const args = caller.uses[call.pc].args;
                if (slot >= args.len or args[slot] == 0) return;
                try g.input(call.caller, fx_caller.graph.?.block_at[call.pc], args[slot], .{});
            }
            n.rule = .meet;
            return;
        }
        for (cfg.blocks[n.block].incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            const prev = s.edgeValue(cfg, edge, id) orelse return;
            const guard = @import("proof_ranges.zig").edgeInterval(funcs[f].lowered.?.code.items, s, cfg, edge, prev, g.ctx.relative.?[f]);
            try g.input(f, edge.from, prev, .{ .low = guard.low, .high = guard.high });
        }
        n.rule = .meet;
        return;
    }
    const code = funcs[f].lowered.?.code.items;
    const def = s.definition(code, id) orelse return;
    const op = code[def.pc];
    if (op.op == 16) {
        const callee = g.ctx.effects[op.arg];
        const graph = callee.graph orelse return;
        const body = callee.ssa orelse return;
        const results = funcs[op.arg].results;
        if (def.index >= results.len or results[def.index] != 0x7f) return;
        for (graph.blocks[graph.blocks.len - 1].incoming) |k| {
            const e = graph.edges[k];
            if (!graph.blocks[e.from].reachable) continue;
            const arg = body.returnValue(e, results.len, def.index) orelse return;
            if (arg == 0) return;
            try g.input(op.arg, e.from, arg, .{});
        }
        n.rule = .meet;
        const args = s.uses[def.pc].args;
        if (args.len != funcs[op.arg].params.len or n.first == g.terms.items.len) return;
        const body_code = funcs[op.arg].lowered.?.code.items;
        const checked_sum = callee.kind == .extend and args.len == 2 and results.len == 1;
        const Order = @import("ssa_order.zig");
        inline for (.{ .lower, .upper }) |direction| {
            for (args, funcs[op.arg].params, 0..) |actual, ty, slot| {
                if (ty != 0x7f or actual == 0) continue;
                const target = body.phi_start + @as(u32, @intCast(slot));
                const valid = if (checked_sum) direction == .lower else try Order.returnBound(
                    direction,
                    g.a,
                    body_code,
                    body,
                    graph,
                    results.len,
                    def.index,
                    target,
                    &g.order_fuel,
                );
                if (!valid) continue;
                try g.input(f, cfg.block_at[def.pc], actual, .{});
                if (direction == .lower) n.floors += 1 else n.ceilings += 1;
            }
        }
        return;
    }
    if (id > code.len) return;
    const pc = id - 1;
    const b = cfg.block_at[pc];
    const u = s.uses[pc];
    if (u.x == 0) return;
    if (code[pc].op == 103) {
        n.rule = .clz;
        return g.input(f, b, u.x, .{});
    }
    if (u.y == 0) return;
    const rhs = g.ctx.relative.?[f][u.y];
    n.rule = switch (code[pc].op) {
        27 => .meet,
        106 => .add,
        107 => .sub,
        108 => .mul,
        110 => .div,
        112 => .rem,
        116 => if (rhs.low == rhs.high) .shl else return,
        118 => if (rhs.low == rhs.high) .shr else return,
        113 => .both,
        114 => .either,
        else => return,
    };
    try g.input(f, b, u.x, .{});
    try g.input(f, b, u.y, .{});
}

// An inductive solution is a sound starting interval for a descending
// pass. In particular a zero-only first iteration can become a mixed
// interval once a back edge supplies the first positive value. Revisit
// guards after convergence so the provisional lower bound does not
// permanently hide the gap. Every prefix of this pass is sound.
fn descend(g: *Graph) void {
    const nodes = g.nodes.values();
    for (0..8) |_| {
        var changed = false;
        var i = nodes.len;
        while (i != 0) {
            i -= 1;
            const n = &nodes[i];
            const x = n.candidate;
            if (x.low >= x.high) continue;
            const v = x.intersect(n.evaluate(nodes, g.terms.items));
            if (v.low > v.high) continue;
            if (x.low == v.low and x.high == v.high and x.leastPositive() == v.leastPositive()) continue;
            n.candidate = v;
            changed = true;
        }
        if (!changed) break;
    }
}

// A changed proposal invalidates only equations that consume it.
// Each endpoint can change at most seventeen times before widening.
// A FIFO with one pending entry per node bounds both work and memory.
fn solve(g: *Graph) !void {
    const nodes = g.nodes.values();
    if (nodes.len == 0) return;
    const users = try g.a.alloc(usize, g.terms.items.len);
    defer g.a.free(users);
    const start = try g.a.alloc(usize, nodes.len + 1);
    defer g.a.free(start);
    @memset(start, 0);
    for (g.terms.items) |term| start[term.index] += 1;
    for (1..nodes.len) |i| start[i] += start[i - 1];
    start[nodes.len] = users.len;
    for (nodes, 0..) |n, i| {
        for (g.terms.items[n.first..n.end]) |term| {
            start[term.index] -= 1;
            users[start[term.index]] = i;
        }
    }

    const pending = try g.a.alloc(bool, nodes.len);
    defer g.a.free(pending);
    @memset(pending, true);
    const queue = try g.a.alloc(usize, nodes.len);
    defer g.a.free(queue);
    for (queue, 0..) |*p, i| p.* = nodes.len - 1 - i;
    var head: usize = 0;
    var tail: usize = queue.len;
    while (head != tail) {
        const i = queue[head % queue.len];
        head += 1;
        pending[i] = false;
        const n = &nodes[i];
        if (n.known.low == n.known.high or !n.relax(n.evaluate(nodes, g.terms.items))) continue;
        for (users[start[i]..start[i + 1]]) |user| {
            if (pending[user]) continue;
            pending[user] = true;
            queue[tail % queue.len] = user;
            tail += 1;
        }
    }
}

pub fn refine(a: A, funcs: anytype, ctx: Flow.Context, layout: @import("proof_layout.zig"), defs: Definitions, dirty: []bool) !void {
    const reads = defs.reads.items;
    if (ctx.relative == null) return;
    var g = Graph{ .ctx = &ctx, .a = a, .layout = &layout };
    defer g.nodes.deinit(a);
    defer g.terms.deinit(a);
    const facts = ctx.relative.?;
    for (reads) |r| {
        const key = Key{ .f = r.at.f, .id = @intCast(r.at.pc + 1) };
        const v = facts[key.f][key.id];
        if (v.low > v.high) return;
        try g.nodes.putNoClobber(a, key, Node.init(ctx.effects[key.f].graph.?.block_at[r.at.pc], v.low, v.high));
    }
    // Seed the loop-carried SSA parameters as well. All reachable
    // entries must be covered, including latches from nested loops.
    for (ctx.effects, 0..) |fx, f| {
        const s = fx.ssa orelse continue;
        const cfg = fx.graph.?;
        if (layout.complete and !ctx.old[f].external and cfg.blocks[0].incoming.len == 0) {
            for (funcs[f].params, 0..) |ty, j| {
                if (ty != 0x7f) continue;
                const id = s.phi_start + @as(u32, @intCast(j));
                const value = facts[f][id];
                if (value.low >= value.high) continue;
                try g.nodes.putNoClobber(a, .{ .f = f, .id = id }, Node.init(0, value.low, value.high));
            }
        }
        if (!cfg.cyclic) continue;
        for (cfg.blocks, s.blocks, 0..) |b, values, block| {
            if (!b.reachable or block == 0 or b.start == funcs[f].lowered.?.code.items.len) continue;
            const cycle = for (b.incoming) |k| {
                const pred = cfg.edges[k].from;
                if (pred >= block and cfg.blocks[pred].reachable) break true;
            } else false;
            if (!cycle) continue;
            for (values.live) |slot| {
                const id = values.first + slot;
                const value = facts[f][id];
                if (value.low >= value.high) continue;
                try g.nodes.putNoClobber(a, .{ .f = f, .id = id }, Node.init(@intCast(block), value.low, value.high));
            }
        }
    }
    var i: usize = 0;
    while (i < g.nodes.count()) : (i += 1) {
        // Inserting operands can move the backing store. Keep a copy
        // and address all edges by index until construction finishes.
        var n = g.nodes.values()[i];
        n.first = g.terms.items.len;
        if (i < reads.len) {
            if (reads[i].seed) |seed| {
                // SSA zero is the unconditional unknown. Restrict just
                // this edge to the cell's private initial definition.
                try g.input(reads[i].at.f, 0, 0, .{ .low = seed, .high = seed });
            }
            for (reads[i].stores) |w| {
                const fx = ctx.effects[w.f];
                const dest = facts[w.f][w.pc + 1];
                const src = if (fx.ssa) |s| s.uses[w.pc].x else 0;
                try g.input(w.f, fx.graph.?.block_at[w.pc], src, .{ .low = dest.global_low, .high = dest.global_high });
            }
            n.rule = .meet;
        } else try g.expand(funcs, g.nodes.keys()[i], &n);
        n.end = g.terms.items.len;
        g.nodes.values()[i] = n;
    }
    // No provisional result reaches the ordinary scalar analysis.
    try g.solve();
    // Check the simultaneous invariant once more before exporting it.
    for (g.nodes.values()) |n| {
        const v = n.known.intersect(n.evaluate(g.nodes.values(), g.terms.items));
        if (n.candidate.low > v.low or n.candidate.high < v.high or n.candidate.leastPositive() > v.leastPositive()) return;
    }
    g.descend();
    // Consumers may use intermediate definitions directly, without
    // passing through a loop header or another private call first.
    for (g.nodes.keys(), g.nodes.values(), 0..) |key, n, idx| {
        if (key.id == 0) continue;
        const v = &facts[key.f][key.id];
        if (n.candidate.low > n.candidate.high) continue;
        if (n.candidate.low == v.low and n.candidate.high == v.high) continue;
        v.low = n.candidate.low;
        v.high = n.candidate.high;
        if (idx < reads.len) {
            v.global_low = @max(v.low, v.global_low);
            v.global_high = @min(v.high, v.global_high);
        }
        dirty[key.f] = true;
    }
}
