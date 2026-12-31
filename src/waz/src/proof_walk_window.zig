//! Link an induction variable to separately supplied lower and upper
//! parameters. Only comparisons on incoming edges can switch an upper
//! demand to another operand. Address origin and upper limit are solved
//! independently, then rebound together at every call.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Context = @import("inference.zig").Context;
const Need = @import("proof_cursor.zig").Need;
const Facts = @import("proof_dataflow.zig").Relative;
const A = std.mem.Allocator;
const Retreat = @import("proof_retreat.zig");
const Walk = @This();
const Work = std.array_hash_map.Auto(SSA.BlockValue, void);
const Address = @import("ssa_address.zig");

base: u32,
limit: u32,
trailing: ?u32 = null,

const Tables = @import("proof_slot_walk.zig");
const Layout = @import("proof_layout.zig");

// x <= y holds on this edge. Following y instead of x strengthens
// the obligation and never allows an untested successor to inherit it.
fn upper(s: SSA, code: []const Inst, facts: []const Facts, id: u32, c: SSA.Condition) ?u32 {
    const order = @import("proof.zig").Guard.comparison(code[c.id - 1].op, c.taken) orelse return null;
    const u = s.uses[c.id - 1];
    const a = if (order.reverse) u.y else u.x;
    const b = if (order.reverse) u.x else u.y;
    if (a == id or previous(s, code, facts, a) == id) return b;
    return if (order.equal and (b == id or previous(s, code, facts, b) == id)) a else null;
}

// An index scaled by an even factor cannot itself supply the unscaled
// origin. Even if the scaling wraps, its result is still an unsigned
// displacement. The subsequent address addition must be exact.
fn displacement(code: []const Inst, s: SSA, id: u32) bool {
    if (id == 0 or id > code.len) return false;
    const u = s.uses[id - 1];
    return switch (code[id - 1].op) {
        65 => true,
        116 => u.y != 0 and u.y < id and code[u.y - 1].op == 65 and code[u.y - 1].arg & 31 != 0,
        108 => for ([_]u32{ u.x, u.y }) |part| {
            if (part != 0 and part < id and code[part - 1].op == 65 and code[part - 1].arg & 1 == 0) break true;
        } else false,
        else => false,
    };
}

// Keep a single, unscaled origin. Every displacement is nonnegative,
// and every addition is exact in the mathematical address domain.
fn previous(s: SSA, code: []const Inst, facts: []const Facts, id: u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const u = s.uses[id - 1];
    if (code[id - 1].op == 106) {
        if (u.x == 0 or u.y == 0) return null;
        const x = facts[u.x];
        const y = facts[u.y];
        if (x.low > x.high or y.low > y.high or @as(u64, x.high) + y.high > std.math.maxInt(u32)) return null;
        if (displacement(code, s, u.x)) return u.y;
        if (displacement(code, s, u.y)) return u.x;
        return null;
    }
    const root = s.returnedBase(code, id) orelse return null;
    const summary = u.call_address orelse return null;
    var total: u64 = summary.result.bias;
    for (summary.result.terms[0..summary.result.len]) |t| {
        const slot = t.id -% summary.first;
        if (slot >= u.args.len or u.args[slot] == 0) return null;
        if (facts[u.args[slot]].low > facts[u.args[slot]].high) return null;
        total += @as(u64, facts[u.args[slot]].high) * t.scale;
        if (total > std.math.maxInt(u32)) return null;
    }
    return root;
}

fn lower(a: A, code: []const Inst, s: SSA, g: Graph, facts: []const Facts, n: Need, step: ?*u32) !?u32 {
    var todo: Work = .empty;
    defer todo.deinit(a);
    try todo.put(a, .{ .block = n.block, .id = n.id }, {});
    var result: ?u32 = null;
    var cursor: usize = 0;
    while (cursor < todo.count()) : (cursor += 1) {
        if (todo.count() > 512) return null;
        const p = todo.keys()[cursor];
        if (p.id == 0) return null;
        if (s.parameter(p.id)) |param| {
            const slot = param - s.phi_start;
            if (result != null and slot != result.?) return null;
            result = slot;
            continue;
        }
        if (p.id < s.phi_start) {
            const id = previous(s, code, facts, p.id) orelse return null;
            if (step) |gap| gap.* = @min(gap.*, Retreat.minimum(s, code, p.id, id));
            try todo.put(a, .{ .block = p.block, .id = id }, {});
            continue;
        }
        if (p.block == 0) return null;
        var any = false;
        for (g.blocks[p.block].incoming) |k| {
            const e = g.edges[k];
            if (!g.blocks[e.from].reachable) continue;
            const id = s.edgeValue(g, e, p.id) orelse return null;
            try todo.put(a, .{ .block = e.from, .id = id }, {});
            any = true;
        }
        if (!any) return null;
    }
    return result;
}

// A caller can make a conditional arm impossible by fixing its
// predicate. An unknown value never suppresses an incoming obligation.
fn reachable(s: SSA, g: Graph, e: Graph.Edge, facts: []const Facts) bool {
    if (!g.blocks[e.from].reachable) return false;
    const id = s.blocks[e.from].condition;
    if (id == 0 or id >= facts.len) return true;
    const v = facts[id];
    if (v.low > v.high) return true;
    return switch (e.kind) {
        .yes => v.high != 0,
        .no => v.low == 0,
        else => true,
    };
}

// Compute all parameters L for which the cursor is at most
// max(origin, L). An entry at origin needs no test, even for a zero
// length request. Each predecessor must prove the inequality, using
// either the incoming value or a bound implied on that edge. Keep
// both alternatives: following just one guard loses clipped limits.
const Bounds = std.array_hash_map.Auto(SSA.BlockValue, u64);

fn bounds(a: A, code: []const Inst, s: SSA, g: Graph, facts: []const Facts, n: Need, origin: ?u32, order: @import("proof_order.zig")) !u64 {
    if (s.params > 64) return 0;
    var all = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - s.params);
    if (origin) |slot| all &= ~(@as(u64, 1) << @intCast(slot));
    var pending: Bounds = .empty;
    defer pending.deinit(a);
    try pending.put(a, .{ .block = n.block, .id = n.id }, all);
    var fuel: usize = 16384;
    while (true) {
        var changed = false;
        var i: usize = 0;
        while (i < pending.count()) : (i += 1) {
            if (pending.count() > 512 or fuel == 0) return 0;
            fuel -= 1;
            const p = pending.keys()[i];
            if (pending.values()[i] == 0) continue;
            var value = all;
            if (p.block == 0) {
                const param = s.parameter(p.id) orelse {
                    pending.values()[i] = 0;
                    changed = true;
                    continue;
                };
                const slot = param - s.phi_start;
                if (slot != origin) {
                    const larger = if (slot < order.rows.len) order.rows[slot].le else 0;
                    value &= (@as(u64, 1) << @intCast(slot)) | larger;
                }
            } else if (p.id < s.phi_start) {
                value = 0;
            } else {
                var any = false;
                for (g.blocks[p.block].incoming) |k| {
                    const e = g.edges[k];
                    if (!g.blocks[e.from].reachable) continue;
                    const id = s.edgeValue(g, e, p.id) orelse return 0;
                    var choices = try lookup(a, &pending, e.from, id, all);
                    var buf: [8]SSA.Condition = undefined;
                    for (s.conditions(g, code, e, &buf) orelse &.{}) |c| {
                        const bound = upper(s, code, facts, id, c) orelse continue;
                        choices |= try lookup(a, &pending, e.from, bound, all);
                    }
                    value &= choices;
                    any = true;
                    if (value == 0) break;
                }
                if (!any) return 0;
            }
            if (value != pending.values()[i]) {
                pending.values()[i] = value;
                changed = true;
            }
        }
        if (!changed or pending.values()[0] == 0) return pending.values()[0];
    }
}

fn lookup(a: A, pending: *Bounds, block: u32, id: u32, all: u64) !u64 {
    if (id == 0) return 0;
    const entry = try pending.getOrPut(a, .{ .block = block, .id = id });
    if (!entry.found_existing) entry.value_ptr.* = all;
    return entry.value_ptr.*;
}

fn fromTable(a: A, funcs: anytype, ctx: Context, layout: Layout, tables: Tables, n: Need, leader: ?u32) !?u32 {
    var stores: std.ArrayList(Need) = .empty;
    defer stores.deinit(a);
    if (!try tables.sources(a, funcs, ctx, layout, n, leader, &stores)) return null;
    const fx = ctx.effects[n.f];
    var base: ?u32 = null;
    for (stores.items) |value| {
        const slot = try lower(a, funcs[n.f].lowered.?.code.items, fx.ssa.?, fx.graph.?, ctx.relative.?[n.f], value, null) orelse return null;
        if (base != null and base.? != slot) return null;
        base = slot;
    }
    return base;
}

fn infer(a: A, funcs: anytype, ctx: Context, layout: Layout, tables: Tables, n: Need) !?Walk {
    const code = funcs[n.f].lowered.?.code.items;
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    if (n.id == 0 or s.params < 2 or g.blocks[0].incoming.len != 0) return null;
    const facts = ctx.relative.?[n.f];
    var cursor = n;
    var offset: ?u32 = null;
    if (n.id < s.phi_start) {
        if (n.id > code.len or code[n.id - 1].op != 107) return null;
        const u = s.uses[n.id - 1];
        cursor.id = u.x;
        offset = u.y;
    }
    var gap: u32 = std.math.maxInt(u32);
    const base = try lower(a, code, s, g, facts, cursor, if (offset != null) &gap else null) orelse blk: {
        if (offset != null) return null;
        break :blk try fromTable(a, funcs, ctx, layout, tables, cursor, null) orelse return null;
    };
    if (offset) |step| {
        var retreat = Retreat{ .s = s, .g = g, .code = code, .facts = facts, .base = base };
        if (!retreat.holds(n.block, cursor.id, step)) {
            if (step == 0 or facts[step].low > facts[step].high or facts[step].high > gap) return null;
            if (!retreat.moved(n.block, cursor.id)) return null;
        }
    }
    const limits = try bounds(a, code, s, g, facts, cursor, base, .{});
    if (limits != 0) return .{ .base = base, .limit = @ctz(limits) };
    if (!g.cyclic or offset != null or s.params > 64 or cursor.id < s.phi_start) return null;
    const b = s.blocks[n.block];
    for (b.live) |slot| {
        var head = cursor;
        head.id = b.first + slot;
        if (head.id == cursor.id) continue;
        const leader = try @import("proof_parallel_walk.zig").implies(a, s, g, code, facts, n.block, cursor.id, head.id, base) orelse continue;
        if (leader == base) continue;
        const caps = try bounds(a, code, s, g, facts, head, leader, .{});
        if (caps != 0) return .{ .base = leader, .trailing = base, .limit = @ctz(caps) };
    }
    return null;
}

const Binding = struct { anchor: u32, length: u32, first_read: u32 };

// Both reads must denote the same invariant global. The caller checks
// intervening frame reservations and the identity of the byte count.
fn bind(w: Walk, a: A, code: []const Inst, s: SSA, g: Graph, pc: usize, anchors: []const bool) !?Binding {
    const args = s.uses[pc].args;
    if (w.trailing != null or w.limit >= args.len or w.base >= args.len) return null;
    const block = g.block_at[pc];
    var fuel: usize = 512;
    const base = try s.uniqueSource(a, g, .{ .block = block, .id = args[w.base] }, &fuel) orelse return null;
    if (base.id == 0 or base.id > code.len) return null;
    const read = code[base.id - 1];
    if (read.op != 35 or read.aux != 0 or !anchors[read.arg]) return null;
    const limit = try s.uniqueSource(a, g, .{ .block = block, .id = args[w.limit] }, &fuel) orelse return null;
    if (limit.id == 0 or limit.id > code.len or code[limit.id - 1].op != 106) return null;
    const sum = s.uses[limit.id - 1];
    for ([_]u32{ sum.x, sum.y }, [_]u32{ sum.y, sum.x }) |root, len| {
        if (root == 0 or root >= limit.id or len == 0) continue;
        const op = code[root - 1];
        if (op.op != 35 or op.aux != 0 or op.arg != read.arg) continue;
        const param = s.parameter(len) orelse continue;
        return .{ .anchor = read.arg, .length = param - s.phi_start, .first_read = @min(base.id, root) - 1 };
    }
    return null;
}

// A subsequent reservation may start at base + k * length + gap.
// Its start lies beyond a frame of length + prefix whenever k >= 1,
// gap >= prefix and the whole computation is free of unsigned carry.
pub fn clearance(code: []const Inst, ctx: Context, f: usize, pc: usize, pages: u32, anchor: u32, size: @import("proof_frame_size.zig")) ?u32 {
    if (size.len != 1 or size.factor != 1 or size.terms[0] >= ctx.effects[f].ssa.?.params) return null;
    const s = ctx.effects[f].ssa.?;
    const args = s.uses[pc];
    const form = Address.init(code, s, args.x, 0) catch return null;
    if (form.len != 2) return null;
    var hi: u64 = form.bias;
    var anchored = false;
    var sized = false;
    for (form.terms[0..form.len]) |t| {
        if (t.id == (Address.global_tag | anchor) and t.scale == 1) {
            const range = ctx.globals[anchor];
            if (range.lo > range.hi) return null;
            hi += range.hi;
            anchored = true;
        } else if (t.id < Address.global_tag and s.parameter(t.id) == s.phi_start + size.terms[0] and t.scale != 0) {
            // A completed range reservation bounds its length even when
            // the base computation itself has not yet been proved exact.
            const g = ctx.effects[f].graph.?;
            const cap: u32 = @intCast(@min(std.math.maxInt(u32), @as(u64, pages) * @import("proof_ir.zig").page_bytes));
            const range = @import("proof_ranges.zig").restrictOperand(code, s, g.blocks[g.block_at[pc]], ctx.relative.?[f], args.y, cap, t.id);
            hi += @as(u64, range.high) * t.scale;
            sized = true;
        } else return null;
        if (hi > std.math.maxInt(u32)) return null;
    }
    return if (anchored and sized) form.bias else null;
}

// For D = stop - cursor or cursor - start, the upper bound on the
// minuend also bounds D once subtraction is known to be exact. Do
// this before returning D to a caller: a shifted distance otherwise
// looks as if it might wrap during reconstruction.
pub fn refineDistances(a: A, ctx: Context, f: usize, code: []const Inst) !void {
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    if (s.params == 0 or g.blocks[0].incoming.len != 0) return;
    const facts = ctx.relative.?[f];
    const summary = ctx.old[f];
    const order = if (!summary.external and summary.calls > 0 and summary.entry_order.rows.len == s.params)
        summary.entry_order
    else
        @import("proof_order.zig"){};
    for (code, 0..) |op, pc| {
        if (op.op != 107) continue;
        const u = s.uses[pc];
        if (u.x == 0 or u.y == 0) continue;
        const x = facts[u.x];
        const y = facts[u.y];
        const result = &facts[pc + 1];
        if (x.low > x.high or y.low > y.high or x.high < y.low or x.low >= y.high) continue;
        const high = x.high - y.low;
        if (result.high <= high or high < result.low) continue;
        const block = g.block_at[pc];
        if (!g.blocks[block].reachable) continue;
        var proven = false;
        if (s.parameter(u.y)) |start| {
            const cursor = Need{ .f = f, .id = u.x, .block = block, .end = 0 };
            proven = try lower(a, code, s, g, facts, cursor, null) == start - s.phi_start;
        }
        if (!proven and s.params <= 64) {
            if (s.parameter(u.x)) |stop| {
                const cursor = Need{ .f = f, .id = u.y, .block = block, .end = 0 };
                const limits = try bounds(a, code, s, g, facts, cursor, null, order);
                proven = limits & (@as(u64, 1) << @intCast(stop - s.phi_start)) != 0;
            }
        }
        if (!proven) continue;
        result.high = high;
    }
}

// An infeasible edge can leave a whole chain of blocks without an
// entry. Retain the original block and instruction numbering so a
// clipped stop does not have to meet values from such a chain.
fn activeGraph(a: A, s: SSA, g: Graph, facts: []const Facts) !Graph {
    const blocks = try a.dupe(Graph.Block, g.blocks);
    for (blocks) |*block| block.reachable = false;
    var work: std.ArrayList(u32) = .empty;
    defer work.deinit(a);
    blocks[0].reachable = true;
    try work.append(a, 0);
    while (work.pop()) |at| {
        for (blocks[at].outgoing) |edge| {
            if (blocks[edge.to].reachable or !reachable(s, g, edge, facts)) continue;
            blocks[edge.to].reachable = true;
            try work.append(a, edge.to);
        }
    }
    // Indices in the SSA graph stay unchanged. Keep an explicit list
    // of feasible edges, including joins that are still reachable via
    // a different arm. Unfiltered proofs continue to use their own CFG.
    const indices = try a.alloc(u32, g.edges.len);
    var used: usize = 0;
    for (blocks) |*block| {
        const first = used;
        for (block.incoming) |k| {
            const edge = g.edges[k];
            if (!blocks[edge.from].reachable or !reachable(s, g, edge, facts)) continue;
            indices[used] = k;
            used += 1;
        }
        block.incoming = indices[first..used];
    }
    var filtered = g;
    filtered.blocks = blocks;
    return filtered;
}

// A forwarding call can pass both an advanced cursor and a clipped
// stop. A child may access up to max(cursor, stop), so a parent
// limit must bound both actual arguments on every path to this call.
// Discharge the callee's entry relation in the invoking frame. For a
// retreat from the leader both the nonnegative gap and the identity of
// the displaced argument must hold on the same incoming path.
fn follows(a: A, funcs: anytype, ctx: Context, layout: Layout, tables: Tables, n: Need, prior: u32, base: u32, gap: u32) !bool {
    const code = funcs[n.f].lowered.?.code.items;
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    if (s.parameter(prior) == s.phi_start + base) return true;
    var fuel: usize = 256;
    if (s.sameValue(g, n.block, n.id, prior, &fuel)) return true;
    if (prior != 0 and prior <= code.len and code[prior - 1].op == 107) {
        const u = s.uses[prior - 1];
        if (!s.sameValue(g, n.block, u.x, n.id, &fuel) or u.y == 0) return false;
        const facts = ctx.relative.?[n.f];
        var retreat = Retreat{ .s = s, .g = g, .code = code, .facts = facts, .base = base };
        if (retreat.holds(n.block, n.id, u.y)) return true;
        const delta = facts[u.y];
        return delta.low <= delta.high and delta.high <= gap and retreat.moved(n.block, n.id);
    }
    var follower = n;
    follower.id = prior;
    return try fromTable(a, funcs, ctx, layout, tables, follower, n.id) == base;
}

fn lift(w: Walk, a: A, funcs: anytype, ctx: Context, layout: Layout, tables: Tables, f: usize, pc: usize) !?Walk {
    const code = funcs[f].lowered.?.code.items;
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    if (s.params < 2 or s.params > 64 or fx.graph.?.blocks[0].incoming.len != 0) return null;
    const args = s.uses[pc].args;
    if (w.base >= args.len or w.limit >= args.len) return null;
    const facts = ctx.relative.?[f];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const g = try activeGraph(arena.allocator(), s, fx.graph.?, facts);
    if (!g.blocks[g.block_at[pc]].reachable) return null;
    const position = Need{ .f = f, .block = g.block_at[pc], .id = args[w.base], .end = 0 };
    const stop = Need{ .f = f, .block = position.block, .id = args[w.limit], .end = 0 };
    var gap: u32 = std.math.maxInt(u32);
    const base = try lower(a, code, s, g, facts, position, if (w.trailing != null) &gap else null) orelse return null;
    if (w.trailing) |slot| {
        if (slot >= args.len or !try follows(a, funcs, ctx, layout, tables, position, args[slot], base, gap)) return null;
    }
    const first = try bounds(a, code, s, g, facts, position, base, .{});
    if (first == 0) return null;
    const limits = first & try bounds(a, code, s, g, facts, stop, base, .{});
    if (limits == 0) return null;
    return .{ .base = base, .limit = @ctz(limits) };
}

pub const Owners = struct {
    pub const Frame = struct { f: usize, walk: Walk };
    pub const Owner = struct { caller: usize, pc: usize, first_read: u32, length: u32, anchor: u32 };

    frames: []const Frame,
    bindings: []const Owner,
};

// Collapse equivalent edges only after checking each pair of actual
// arguments together. All intermediate functions still participate in
// the lifetime proof, even if several paths lead to the same owner.
pub fn owners(a: A, funcs: anytype, ctx: Context, layout: Layout, anchors: []const bool, tables: Tables, n: Need) !?Owners {
    const initial = try infer(a, funcs, ctx, layout, tables, n) orelse return null;
    var pending: std.array_hash_map.Auto(Owners.Frame, void) = .empty;
    defer pending.deinit(a);
    var found: std.array_hash_map.Auto(Owners.Owner, void) = .empty;
    defer found.deinit(a);
    try pending.put(a, .{ .f = n.f, .walk = initial }, {});
    var i: usize = 0;
    var fuel: usize = 256;
    while (i < pending.count()) : (i += 1) {
        const frame = pending.keys()[i];
        const callers = layout.callers[frame.f].items;
        if (ctx.old[frame.f].external or callers.len == 0 or callers.len > fuel) return null;
        fuel -= callers.len;
        for (callers) |c| {
            const code = funcs[c.caller].lowered.?.code.items;
            const fx = ctx.effects[c.caller];
            const g = fx.graph.?;
            if (g.blocks[0].incoming.len != 0) return null;
            if (try frame.walk.bind(a, code, fx.ssa.?, g, c.pc, anchors)) |b| {
                try found.put(a, .{ .caller = c.caller, .pc = c.pc, .first_read = b.first_read, .length = b.length, .anchor = b.anchor }, {});
            } else {
                const parent = try frame.walk.lift(a, funcs, ctx, layout, tables, c.caller, c.pc) orelse return null;
                try pending.put(a, .{ .f = c.caller, .walk = parent }, {});
            }
        }
    }
    if (found.count() == 0) return null;
    return .{ .frames = try a.dupe(Owners.Frame, pending.keys()), .bindings = try a.dupe(Owners.Owner, found.keys()) };
}
