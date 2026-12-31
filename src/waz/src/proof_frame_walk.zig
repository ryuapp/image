//! Walk a region allocated by a checked extension. Additional ranges
//! may coexist with the region only when each one starts at or after
//! its exclusive end. Prove this on all laps, including the first.
const std = @import("std");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Layout = @import("proof_layout.zig");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Report = @import("proof_report.zig");
const Strided = @import("proof_strided.zig");
const A = std.mem.Allocator;
const Need = @import("proof_cursor.zig").Need;
const Walk = @This();

a: A,
s: SSA,
cfg: Graph,
code: []const Inst,
facts: []const @import("proof_dataflow.zig").Relative,
base: u32,
end: u32,
ceiling: u32,
upper: ?u32 = null,
fuel: usize = 8192,

fn endpoint(w: *Walk, b: u32, id: u32) !bool {
    const src = try w.s.uniqueSource(w.a, w.cfg, .{ .block = b, .id = id }, &w.fuel) orelse return false;
    return src.block == 0 and src.id == w.end;
}

const Comparison = struct { low: u32, high: u32 };

fn order(w: Walk, c: SSA.Condition) ?Comparison {
    const pair = w.s.uses[c.id - 1];
    const forward = switch (w.code[c.id - 1].op) {
        73, 77 => c.taken,
        75, 79 => !c.taken,
        else => return null,
    };
    return if (forward) .{ .low = pair.x, .high = pair.y } else .{ .low = pair.y, .high = pair.x };
}

// A nested walk can use a shorter limit, for example the end of a
// row. Follow the actual value, not just its local or definition PC:
// on every path a comparison must occur after the last assignment.
fn withinEnd(w: *Walk, block: u32, id: u32) !bool {
    if (try w.endpoint(block, id)) return true;
    var work: std.array_hash_map.Auto(SSA.BlockValue, void) = .empty;
    defer work.deinit(w.a);
    try work.put(w.a, .{ .block = block, .id = id }, {});
    var checked = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (w.fuel == 0 or work.count() > 512) return false;
        w.fuel -= 1;
        const p = work.keys()[i];
        if (p.block == 0 or p.id < w.s.phi_start) return false;
        var any = false;
        edges: for (w.cfg.blocks[p.block].incoming) |k| {
            const e = w.cfg.edges[k];
            if (!w.cfg.blocks[e.from].reachable) continue;
            any = true;
            const value = w.s.edgeValue(w.cfg, e, p.id) orelse return false;
            var buf: [8]SSA.Condition = undefined;
            for (w.s.conditions(w.cfg, w.code, e, &buf) orelse &.{}) |c| {
                const cmp = w.order(c) orelse continue;
                if (cmp.low == value and try w.endpoint(e.from, cmp.high)) {
                    checked = true;
                    continue :edges;
                }
            }
            try work.put(w.a, .{ .block = e.from, .id = value }, {});
        }
        if (!any) return false;
    }
    return checked;
}

// A step is useful only if it cannot carry when applied to a
// pointer anywhere in the region. The upper test alone is modular.
fn advance(w: Walk, id: u32) ?struct { ptr: u32, step: u32 } {
    if (id == 0 or id > w.code.len or w.code[id - 1].op != 106) return null;
    const u = w.s.uses[id - 1];
    for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |ptr, k| {
        if (k == 0 or k > w.code.len or w.code[k - 1].op != 65) continue;
        const step = w.code[k - 1].arg;
        if (step != 0 and step <= std.math.maxInt(u32) - w.ceiling) return .{ .ptr = ptr, .step = step };
    }
    return null;
}

const Point = struct {
    block: u32,
    id: u32,
    // Width required at this position. Zero still needs an in-range
    // pointer (one past the last element is allowed).
    width: u32,
    bounded: bool = false,
};

// Bound displacement from the shared origin by the largest ratio of
// matched advances. Use integer comparisons so rounding cannot tighten
// an upper bound. A debt spanning multiple steps retains the unit bound.
const Rate = struct {
    num: u32 = 0,
    den: u32 = 1,

    fn include(r: *Rate, low: u32, high: u32) void {
        if (@as(u64, low) * r.den > @as(u64, high) * r.num)
            r.* = .{ .num = @min(low, high), .den = high };
    }

    fn limit(r: Rate, w: *const Walk, step: u32, width: u32) u32 {
        if (step > w.ceiling) return w.ceiling;
        const last = w.ceiling - step;
        const origin = w.facts[w.base];
        const base = if (origin.low <= origin.high) @min(origin.high, last) else last;
        const delta = @as(u64, last - base) * r.num / r.den;
        return base + @as(u32, @intCast(delta)) + width;
    }
};

// Induct over *paired* incoming edges. At the use, require
// base <= follower <= leader. In reverse, an advance of the follower
// increases the required separation, an advance of the leader pays
// it down. Never carry credit across a join: a nonnegative separation
// on entry is sufficient. The leader has a separate nonwrapping walk;
// monotonicity then bounds every intermediate follower sum as well.
fn trails(w: *Walk, block: u32, follower: u32, leader: u32, rate: *Rate) !bool {
    const Pair = struct { block: u32, low: u32, high: u32, gap: u32 };
    var work: std.array_hash_map.Auto(Pair, void) = .empty;
    defer work.deinit(w.a);
    try work.put(w.a, .{ .block = block, .low = follower, .high = leader, .gap = 0 }, {});
    var reached = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (w.fuel == 0 or work.count() > 512) return false;
        w.fuel -= 1;
        var p = work.keys()[i];
        if (p.low == 0 or p.high == 0 or p.low >= w.s.size or p.high >= w.s.size) return false;
        if (p.low == p.high or (p.gap == 0 and w.s.parameter(p.low) == w.base)) {
            if (p.gap != 0) return false;
            // A shared *interior* cursor may have consumed the whole
            // prefix at unit rate before the two walks diverged.
            if (w.s.parameter(p.low) != w.base) rate.include(1, 1);
            reached = true;
            continue;
        }
        if (p.low < w.s.phi_start) {
            if (p.low > w.code.len or w.code[p.low - 1].op != 106) return false;
            const args = w.s.uses[p.low - 1];
            if (args.y == 0 or args.y >= w.facts.len) return false;
            const delta = w.facts[args.y];
            if (delta.low > delta.high or delta.high > w.ceiling - p.gap) return false;
            p.gap += delta.high;
            p.low = args.x;
            try work.put(w.a, p, {});
            continue;
        }
        if (p.high < w.s.phi_start) {
            const step = w.advance(p.high) orelse return false;
            rate.include(p.gap, step.step);
            p.gap -|= step.step;
            p.high = step.ptr;
            try work.put(w.a, p, {});
            continue;
        }
        if (p.block == 0) return false;
        var any = false;
        for (w.cfg.blocks[p.block].incoming) |k| {
            const e = w.cfg.edges[k];
            if (!w.cfg.blocks[e.from].reachable) continue;
            try work.put(w.a, .{
                .block = e.from,
                .low = w.s.edgeValue(w.cfg, e, p.low) orelse return false,
                .high = w.s.edgeValue(w.cfg, e, p.high) orelse return false,
                .gap = p.gap,
            }, {});
            any = true;
        }
        if (!any) return false;
    }
    return reached;
}

fn covers(w: *Walk, start: Point) !bool {
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(w.a);
    try work.put(w.a, start, {});
    var entry = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (w.fuel == 0 or work.count() > 512) return false;
        w.fuel -= 1;
        const p = work.keys()[i];
        if (p.id == 0 or p.id >= w.s.size) return false;
        if (w.s.parameter(p.id) == w.base) {
            if (p.width != 0) return false;
            entry = true;
            continue;
        }
        if (p.id < w.s.phi_start) {
            const step = w.advance(p.id) orelse return false;
            if (!p.bounded or p.width != 0) return false;
            try work.put(w.a, .{ .block = p.block, .id = step.ptr, .width = 0 }, {});
            continue;
        }
        if (p.block == 0) return false;
        var any = false;
        edges: for (w.cfg.blocks[p.block].incoming) |k| {
            const e = w.cfg.edges[k];
            if (!w.cfg.blocks[e.from].reachable) continue;
            const id = w.s.edgeValue(w.cfg, e, p.id) orelse return false;
            var next = Point{ .block = e.from, .id = id, .width = p.width, .bounded = p.bounded };
            var buf: [8]SSA.Condition = undefined;
            for (w.s.conditions(w.cfg, w.code, e, &buf) orelse &.{}) |c| {
                const cmp = w.order(c) orelse continue;
                if (!try w.withinEnd(e.from, cmp.high)) continue;
                if (cmp.low == id) next.bounded = true;
                const step = w.advance(cmp.low) orelse continue;
                if (next.width == 0 or step.step < next.width) continue;
                var rate = Rate{};
                if (step.ptr == id) {
                    rate.include(1, 1);
                    next.width = 0;
                } else {
                    if (!try w.trails(e.from, id, step.ptr, &rate) or
                        !try w.covers(.{ .block = e.from, .id = step.ptr, .width = 0 })) continue;
                    entry = true;
                    any = true;
                }
                w.upper = @max(w.upper orelse 0, rate.limit(w, step.step, p.width));
                if (step.ptr != id) continue :edges;
            }
            try work.put(w.a, next, {});
            any = true;
        }
        if (!any) return false;
    }
    return entry;
}

// Compare the exact SSA argument used by a later reservation with the
// original end, across every incoming edge. All following rebindings
// and advances need their own comparison.
fn suffix(w: *Walk, pc: usize, id: u32) !bool {
    const b = w.cfg.block_at[pc];
    if (b == 0) return false;
    var any = false;
    for (w.cfg.blocks[b].incoming) |k| {
        const edge = w.cfg.edges[k];
        if (!w.cfg.blocks[edge.from].reachable) continue;
        const arg = w.s.edgeValue(w.cfg, edge, id) orelse return false;
        var buf: [8]SSA.Condition = undefined;
        var matched = false;
        for (w.s.conditions(w.cfg, w.code, edge, &buf) orelse &.{}) |c| {
            const cmp = w.order(c) orelse continue;
            if (cmp.high == arg and try w.endpoint(edge.from, cmp.low)) matched = true;
        }
        if (!matched) return false;
        any = true;
    }
    return any;
}

fn survives(w: *Walk, ctx: Context, replaces: []const u64, mask: u64, anchor: u32) !bool {
    const bit = Inference.globalBit(anchor);
    for (w.code, 0..) |op, pc| switch (op.op) {
        36 => if (ctx.cursors[op.arg] & mask != 0 or ctx.aliases[op.arg] & bit != 0) return false,
        16 => {
            const effect = ctx.effects[op.arg];
            if (effect.changes & bit != 0 or effect.rewinds & mask != 0) return false;
            if (pc + 1 == w.end or replaces[op.arg] & mask == 0) continue;
            if (effect.kind != .range and effect.kind != .extend) return false;
            if (!try w.suffix(pc, w.s.uses[pc].x)) return false;
        },
        else => {},
    };
    return true;
}

const Projection = @import("proof_relative.zig").Projection;
const Proof = struct {
    extent: Report.FlexExtent,
    end: u32,
    slot: u32,

    // covers() follows every lap back to the entry parameter. A bound
    // on the last byte alone cannot identify a loan. Retain the actual
    // source on *every* incoming call, including two calls from the same
    // function. Escape analysis and last-use checks run on those values.
    pub fn lenders(proof: Proof, a: A, funcs: anytype, ctx: Context, layout: Layout, anchor: u32, roots: *std.array_hash_map.Auto(Projection, void)) !bool {
        const f = proof.extent.function_index;
        if (!layout.complete or ctx.old[f].external or layout.callers[f].items.len == 0) return false;
        var fuel: usize = 4096;
        for (layout.callers[f].items) |c| {
            const fx = ctx.effects[c.caller];
            const s = fx.ssa.?;
            const cfg = fx.graph.?;
            const code = funcs[c.caller].lowered.?.code.items;
            const args = s.uses[c.pc].args;
            if (proof.slot >= args.len) return false;
            const src = try s.uniqueSource(a, cfg, .{ .block = cfg.block_at[c.pc], .id = args[proof.slot] }, &fuel) orelse return false;
            if (src.id == 0 or src.id > code.len) return false;
            var id = src.id;
            const op = code[id - 1];
            if (op.op == 16 and ctx.effects[op.arg].kind == .extend) {
                // Include the checked concatenation in the lifetime.
                // In particular, publishing its input also escapes it.
                id = s.uses[id - 1].x;
                if (id <= cfg.blocks[src.block].start or id >= src.id) return false;
            }
            const read = code[id - 1];
            if (read.op != 35 or read.aux != 0 or read.arg != anchor) return false;
            try roots.put(a, .{ .function = @intCast(c.caller), .id = id }, {});
        }
        return true;
    }
};

// The checked extension constructs the region once per activation.
// All callers must supply an offset into the same typed frame, with
// no carry in the base computation.
pub fn prove(a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, replaces: []const u64, memory: u32, n: Need) !?Proof {
    const demand = n.resolved() orelse return null;
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    if (replaces[n.f] & Inference.bit(memory) == 0 or n.id < s.phi_start or n.block == 0 or ctx.old[n.f].external or layout.callers[n.f].items.len == 0) return null;
    const code = funcs[n.f].lowered.?.code.items;
    const cfg = fx.graph.?;
    if (cfg.blocks[0].incoming.len != 0) return null;
    for (code[0..cfg.blocks[0].end], 0..) |op, pc| {
        if (op.op != 16) continue;
        const effect = ctx.effects[op.arg];
        if (effect.kind != .extend or effect.mem != memory) continue;
        const base = s.parameter(s.uses[pc].x) orelse continue;
        const slot = base - s.phi_start;
        var w = Walk{ .a = a, .s = s, .cfg = cfg, .code = code, .facts = ctx.relative.?[n.f], .base = base, .end = @intCast(pc + 1), .ceiling = effect.bound };
        if (!try w.covers(.{ .block = n.block, .id = n.id, .width = demand.end })) continue;
        views: for (r.relative_views, 0..) |view, v| {
            if (!view.flexible) continue;
            const prefix = r.initial_objects[view.anchor] orelse continue;
            const obj = r.static_objects[prefix];
            if (obj.memory != memory or obj.bytes != view.offset) continue;
            if (!try w.survives(ctx, replaces, Inference.bit(memory), view.anchor)) continue;
            for (layout.callers[n.f].items) |c| {
                const outer = ctx.effects[c.caller];
                const args = outer.ssa.?.uses[c.pc].args;
                if (slot >= args.len or args[slot] == 0) continue :views;
                const point = try outer.ssa.?.uniqueSource(a, outer.graph.?, .{ .block = outer.graph.?.block_at[c.pc], .id = args[slot] }, &w.fuel) orelse continue :views;
                const caller_code = funcs[c.caller].lowered.?.code.items;
                // A checked concatenation returns the exact one-past
                // pointer. Its offset can be unbounded before the call.
                var origin = point.id;
                if (origin > 0 and origin <= caller_code.len and caller_code[origin - 1].op == 16) {
                    const call = ctx.effects[caller_code[origin - 1].arg];
                    if (call.kind == .extend and call.mem == memory)
                        origin = outer.ssa.?.uses[origin - 1].x;
                }
                if (!try Strided.rooted(a, ctx, caller_code, c.caller, point.block, origin, view.anchor)) continue :views;
            }
            return .{
                .extent = .{ .view = @intCast(v), .constructor = op.arg, .function_index = @intCast(n.f), .instruction_index = @intCast(pc), .request = s.uses[pc].y },
                .end = w.upper orelse w.ceiling,
                .slot = slot,
            };
        }
    }
    return null;
}
