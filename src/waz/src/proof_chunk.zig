//! Inductive byte bounds for coupled cursors. One cursor consumes a
//! positive chunk n <= limit - p. Another may advance by a*n + b.
//! Since n >= 1, the second cursor travels at most (a+b)*(p - start).
//! Require an actual static origin at entry and check each backedge.
//! This is independent of how many iterations execute.
const std = @import("std");
const Report = @import("proof_report.zig");
const Context = @import("inference.zig").Context;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const Relative = @import("proof_dataflow.zig").Relative;

const Loop = struct {
    code: []const Inst,
    cfg: Graph,
    s: SSA,
    facts: []const Relative,
    stable: []const ?u32,
    enter: Graph.Edge,
    body: Graph.Edge,
    repeat: Graph.Edge,

    fn slot(l: Loop, block: u32, id: u32) ?u32 {
        const index = id -% l.s.blocks[block].first;
        return if (index < l.s.locals) index else null;
    }

    fn origin(l: Loop, index: u32) ?u32 {
        var edge = l.enter;
        var arg = index;
        for (0..32) |_| {
            const id = l.s.argument(l.cfg, edge, arg);
            if (id == 0) return null;
            if (id <= l.code.len) {
                const ins = l.code[id - 1];
                if (ins.op == 35 and ins.aux == 0) return l.stable[ins.arg];
                return if (ins.op == 65) ins.object else null;
            }
            arg = l.slot(edge.from, id) orelse return null;
            const pred = l.cfg.blocks[edge.from];
            if (edge.from == 0 or pred.incoming.len != 1) return null;
            edge = l.cfg.edges[pred.incoming[0]];
        }
        return null;
    }

    fn carried(l: Loop, id: u32) ?u32 {
        const index = l.slot(l.body.to, id) orelse return null;
        const param = l.s.blocks[l.body.from].first + index;
        if (l.s.argument(l.cfg, l.body, index) != param) return null;
        return l.s.argument(l.cfg, l.repeat, index);
    }

    fn chunk(l: Loop, funcs: anytype, ctx: Context, read: u32, limit: u32) ?u32 {
        const next = l.carried(read) orelse return null;
        if (next == 0 or next > l.code.len or l.code[next - 1].op != 106) return null;
        const add = l.s.uses[next - 1];
        const n = if (add.x == read) add.y else if (add.y == read) add.x else return null;
        const pair = @import("proof_minimum.zig").operands(funcs, ctx, l.code, l.s, n) orelse return null;
        for (pair, 0..) |rest, i| {
            if (rest == 0 or rest > l.code.len or l.code[rest - 1].op != 107) continue;
            const sub = l.s.uses[rest - 1];
            if (sub.x != limit or sub.y != read) continue;
            const cap = l.facts[pair[1 - i]];
            if (cap.low > 0 and cap.low <= cap.high) return n;
        }
        return null;
    }

    fn infer(l: Loop, funcs: anytype, ctx: Context, objects: []const Report.StaticObject, site: *Report.Site, pc: usize, id: u32) void {
        var cond = l.s.blocks[l.body.from].condition;
        var truth = l.body.kind == .yes;
        if (!truth and l.body.kind != .no) return;
        while (cond != 0 and cond <= l.code.len and l.code[cond - 1].op == 69) {
            truth = !truth;
            cond = l.s.uses[cond - 1].x;
        }
        if (cond == 0 or cond > l.code.len) return;
        const cmp = @import("proof.zig").Guard.comparison(l.code[cond - 1].op, truth) orelse return;
        if (cmp.equal or cmp.step != 1) return;
        const u = l.s.uses[cond - 1];
        const src = l.slot(l.body.from, if (cmp.reverse) u.y else u.x) orelse return;
        const end = l.slot(l.body.from, if (cmp.reverse) u.x else u.y) orelse return;
        if (l.s.argument(l.cfg, l.body, end) != l.s.blocks[l.body.from].first + end) return;
        const first = l.s.blocks[l.body.to].first;
        const read = first + src;
        const limit = first + end;
        const n = l.chunk(funcs, ctx, read, limit) orelse return;
        const input = objects[l.origin(src) orelse return];
        const range = l.facts[limit];
        if (range.low > range.high or range.high <= input.base or range.high > @as(u64, input.base) + input.bytes) return;
        const count = range.high - input.base;
        const at = Address.init(l.code, l.s, id, 0) catch return;
        if (at.len != 1 or at.terms[0].scale != 1) return;
        const cursor = at.terms[0].id;
        const index = l.slot(l.body.to, cursor) orelse return;
        const obj_id = l.origin(index) orelse return;
        const obj = objects[obj_id];
        if (obj.memory != site.memory or obj.record_bytes != 0) return;
        const next = l.carried(cursor) orelse return;
        var delta = Address.init(l.code, l.s, next, 0) catch return;
        delta.insert(cursor, std.math.maxInt(u32)) catch return;
        if (delta.len > 1 or (delta.len == 1 and delta.terms[0].id != n)) return;
        const scale: u64 = if (delta.len == 0) 0 else delta.terms[0].scale;
        // Explicitly prove no carry. Modulo arithmetic alone cannot
        // justify advancing either pointer in the same allocation.
        const stride = scale + delta.bias;
        const span = @as(u128, stride) * count;
        if (span > obj.bytes or span + obj.base > std.math.maxInt(u32)) return;
        const prefix = @as(u64, at.bias) + site.offset;
        const bulk = @import("proof_invocations.zig").isTransfer(l.code[pc].op) and l.s.uses[pc].z == n;
        if (bulk) {
            if (scale == 0 or prefix > delta.bias) return;
        } else if (prefix + site.width_max > stride) return;
        const high: u64 = @as(u64, obj.base) + @as(u64, @intCast(span)) - site.offset;
        const lower = @max(site.address_min, obj.base + at.bias);
        const upper = @min(site.endMax() - site.offset, high);
        if (lower > site.address_max or upper <= lower) return;
        site.address_min = lower;
        site.address_max = @min(site.address_max, @as(u32, @intCast(high - 1)));
        site.end_bound = upper;
        site.static_extent = obj_id;
        site.live_allocation = true;
    }
};

pub fn prove(funcs: anytype, ctx: Context, objects: []const Report.StaticObject, site: *Report.Site, f: usize, pc: usize, id: u32, stable: []const ?u32) void {
    if (site.live_allocation or site.imported_memory or site.status == .unproven or site.width_max == 0) return;
    const cfg = ctx.effects[f].graph orelse return;
    const s = ctx.effects[f].ssa orelse return;
    const body = cfg.block_at[pc];
    if (body == 0 or cfg.blocks[body].incoming.len != 1) return;
    const edge = cfg.edges[cfg.blocks[body].incoming[0]];
    const header = cfg.blocks[edge.from];
    if (edge.from == 0 or !header.reachable or header.incoming.len != 2) return;
    const one = cfg.edges[header.incoming[0]];
    const two = cfg.edges[header.incoming[1]];
    const enter = if (one.from == body) two else one;
    const repeat = if (one.from == body) one else two;
    if (enter.from == body or repeat.from != body or !cfg.blocks[enter.from].reachable) return;
    const l = Loop{ .code = funcs[f].lowered.?.code.items, .cfg = cfg, .s = s, .facts = (ctx.relative orelse return)[f], .stable = stable, .enter = enter, .body = edge, .repeat = repeat };
    l.infer(funcs, ctx, objects, site, pc, id);
}
