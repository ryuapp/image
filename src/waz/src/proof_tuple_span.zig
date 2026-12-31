//! Paired return lanes carry a pointer and the length of its valid span.
//! Check each normal return before joining, preserving the caller's path
//! constraints on the length and the callee's remaining-capacity expression.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Context = @import("inference.zig").Context;
const Report = @import("proof_report.zig");
const Ranges = @import("proof_ranges.zig");
const Range = Report.AnchorRange;
const Choice = @import("proof_choice.zig");

const Body = struct {
    ctx: Context,
    f: usize,
    code: []const Inst,
    s: SSA,
    g: Graph,

    fn init(funcs: anytype, ctx: Context, f: usize) ?Body {
        const fx = ctx.effects[f];
        return .{ .ctx = ctx, .f = f, .s = fx.ssa orelse return null, .g = fx.graph orelse return null, .code = funcs[f].lowered.?.code.items };
    }

    fn literal(b: Body, id: u32) ?u32 {
        if (id == 0 or id > b.code.len or b.code[id - 1].op != 65) return null;
        return b.code[id - 1].arg;
    }

    // For a nonzero unsigned interval [l,h], the preimage under modular
    // negation is exactly [-h,-l]. Do not drop a possible zero result.
    fn possible(b: Body, id: u32, range: Range) bool {
        const v = Ranges.limits(b.ctx, b.f, id);
        if (v.high < range.low or v.low > range.high) return false;
        if (id == 0 or id > b.code.len or b.code[id - 1].op != 107) return true;
        const u = b.s.uses[id - 1];
        if (b.literal(u.x) != 0 or u.y == 0) return true;
        const n = Ranges.guardedLimits(b.ctx, b.code, b.f, u.y);
        if (range.low == 0 and n.low == 0) return true;
        return range.high != 0 and n.high >= 0 -% range.high and n.low <= 0 -% @max(range.low, 1);
    }

    // Only an unsigned comparison of the two selected operands implies
    // a bound by both. The helper must return that value on every path.
    fn minimum(b: Body, args: []const u32) ?[2]u32 {
        const edge = Choice.predecessor(b.g, @intCast(b.g.blocks.len - 1)) orelse return null;
        if (edge.from != 0 or b.g.blocks[0].incoming.len != 0) return null;
        const id = b.s.returnValue(edge, 1, 0) orelse return null;
        if (id == 0 or id > b.code.len or b.code[id - 1].op != 27) return null;
        const pick = b.s.uses[id - 1];
        if (pick.z == 0 or pick.z > b.code.len) return null;
        const cmp = b.s.uses[pick.z - 1];
        switch (b.code[pick.z - 1].op) {
            73, 77 => if (pick.x != cmp.x or pick.y != cmp.y) return null,
            75, 79 => if (pick.x != cmp.y or pick.y != cmp.x) return null,
            else => return null,
        }
        const x = (b.s.parameter(pick.x) orelse return null) - b.s.phi_start;
        const y = (b.s.parameter(pick.y) orelse return null) - b.s.phi_start;
        if (x >= args.len or y >= args.len) return null;
        return .{ args[x], args[y] };
    }

    fn remaining(b: Body, funcs: anytype, block: u32, offset: u32, high: u32, length: u32) ?u32 {
        var count = length;
        var check: ?Choice.Comparison = null;
        if (count >= b.s.phi_start) {
            const edge = Choice.predecessor(b.g, block) orelse return null;
            count = b.s.edgeValue(b.g, edge, count) orelse return null;
            check = .{ .code = b.code, .ctx = b.ctx, .s = b.s, .cfg = b.g, .edge = edge };
        }
        if (count == 0 or count > b.code.len) return null;
        const ins = b.code[count - 1];
        const bounds = if (ins.op == 16 and ins.give == 1) blk: {
            const helper = Body.init(funcs, b.ctx, ins.arg) orelse return null;
            break :blk helper.minimum(b.s.uses[count - 1].args) orelse return null;
        } else [2]u32{ count, 0 };
        for (bounds) |id| {
            if (id == 0 or id > b.code.len or b.code[id - 1].op != 107) continue;
            const diff = b.s.uses[id - 1];
            const capacity = b.literal(diff.x) orelse continue;
            if (high > capacity) continue;
            const equal = if (check) |c| c.same(diff.y, offset, 8) else diff.y == offset;
            if (equal) return capacity;
        }
        return null;
    }
};

pub fn prove(r: *Report.Report, funcs: anytype, ctx: Context, site: *Report.Site, f: usize, pc: usize, ptr: u32) !void {
    if (ctx.relative == null or site.live_allocation or site.static_extent != null or site.exact_bulk or site.status == .unproven) return;
    const pair = @import("proof_return_choice.zig").bind(funcs, ctx, site, f, pc, ptr) orelse return;
    const caller = funcs[f].lowered.?.code.items;
    const count = ctx.effects[f].ssa.?.definition(caller, pair.length) orelse return;
    if (count.pc != pair.ptr.pc or count.index == pair.ptr.index) return;
    const call = caller[count.pc];
    const b = Body.init(funcs, ctx, call.arg) orelse return;
    var objects: [64]u32 = undefined;
    var len: usize = 0;
    var low: u32 = std.math.maxInt(u32);
    var high: u32 = 0;
    var width: u32 = 0;
    var end: u64 = 0;
    for (b.g.blocks[b.g.blocks.len - 1].incoming) |k| {
        const e = b.g.edges[k];
        if (!b.g.blocks[e.from].reachable) continue;
        const n = b.s.returnValue(e, call.give, count.index) orelse return;
        const p = b.s.returnValue(e, call.give, pair.ptr.index) orelse return;
        if (p == 0 or n == 0) return;
        if (!b.possible(n, pair.bounds)) continue;
        if (p > b.code.len) return;
        var base = p;
        var offset: u32 = 0;
        if (b.code[p - 1].op == 106) {
            const u = b.s.uses[p - 1];
            base = u.x;
            offset = u.y;
            if (offset == 0 or base == 0 or base > b.code.len) return;
        }
        const start = b.literal(base) orelse return;
        const object = b.code[base - 1].object orelse return;
        const obj = r.static_objects[object];
        if (obj.memory != site.memory or start < obj.base or obj.record_bytes != 0) return;
        const off = if (offset == 0) Range{ .low = 0, .high = 0 } else Ranges.limits(ctx, b.f, offset);
        const last = @as(u64, start) + off.high;
        if (last > std.math.maxInt(u32)) return;
        var cap = @min(pair.bounds.high, Ranges.limits(ctx, b.f, n).high);
        var finish = last + cap;
        if (offset != 0) {
            const remaining = b.remaining(funcs, e.from, offset, off.high, n) orelse return;
            finish = @min(finish, @as(u64, start) + remaining);
            cap = @min(cap, remaining - off.low);
        }
        if (finish > @as(u64, obj.base) + obj.bytes) return;
        if (std.mem.indexOfScalar(u32, objects[0..len], object) == null) {
            if (len == objects.len) return;
            objects[len] = object;
            len += 1;
        }
        low = @min(low, start + off.low);
        high = @max(high, @as(u32, @intCast(last)));
        end = @max(end, finish);
        width = @max(width, cap);
    }
    if (len == 0 or width == 0 or low > site.address_max or high < site.address_min) return;
    try Ranges.publish(r.a, site, Ranges.Set.single(low, high));
    if (site.address_min < low or site.address_max > high) return;
    site.end_bound = @min(site.end_bound orelse end, end);
    site.width_max = width;
    std.mem.sort(u32, objects[0..len], {}, std.sort.asc(u32));
    if (len == 1) site.static_extent = objects[0] else site.static_alternatives = try r.a.dupe(u32, objects[0..len]);
    site.live_allocation = true;
}
