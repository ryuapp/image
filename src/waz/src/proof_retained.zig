//! A fixed member can be patched after a producer publishes the suffix.
//! Keep evidence for the old reference distinct from a projection based
//! on the current global. No equality between the old and new frame.
const std = @import("std");
const Report = @import("proof_report.zig");
const Inference = @import("inference.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;

pub const Witness = struct {
    owner_site: usize,
    anchor: u32,
    view: u32,
    start: u32,
    end: u32,
    publications: []const u32,
};

const Search = struct {
    a: A,
    ctx: Inference.Context,
    anchor: u32,
    memory: u32,
    fuel: usize = 8192,

    fn take(q: *Search) bool {
        if (q.fuel == 0) return false;
        q.fuel -= 1;
        return true;
    }

    // Inspect all paths from the update back to the read of the same
    // private cursor. A second assignment or a possible call mutation
    // between those two operations could make the read stale.
    fn current(q: *Search, code: []const Inst, f: usize, pc: usize, base: u32, amount: u32) !bool {
        const fx = q.ctx.effects[f];
        const cfg = fx.graph orelse return false;
        const s = fx.ssa orelse return false;
        const Point = struct { block: u32, end: usize, id: u32 };
        var todo: std.array_hash_map.Auto(Point, void) = .empty;
        defer todo.deinit(q.a);
        try todo.put(q.a, .{ .block = cfg.block_at[pc], .end = pc, .id = base }, {});
        var seen = false;
        var i: usize = 0;
        outer: while (i < todo.count()) : (i += 1) {
            const p = todo.keys()[i];
            const b = cfg.blocks[p.block];
            var k = p.end;
            while (k > b.start) {
                if (!q.take()) return false;
                k -= 1;
                const op = code[k];
                if (k + 1 == p.id) {
                    if (op.op != 35 or op.aux != 0 or op.arg != q.anchor) return false;
                    const facts = q.ctx.relative.?[f];
                    if (p.id >= facts.len or facts[p.id].low > facts[p.id].high) return false;
                    const hi = @min(q.ctx.globals[q.anchor].hi, facts[p.id].high);
                    if (amount > std.math.maxInt(u32) - hi) return false;
                    seen = true;
                    continue :outer;
                }
                if (op.op == 36 and op.arg == q.anchor) return false;
                if (op.op == 16 and q.ctx.effects[op.arg].changes & Inference.globalBit(q.anchor) != 0) return false;
            }
            if (p.block == 0 or p.id < s.phi_start) return false;
            for (b.incoming) |edge| {
                const e = cfg.edges[edge];
                if (!cfg.blocks[e.from].reachable) continue;
                const id = s.edgeValue(cfg, e, p.id) orelse return false;
                try todo.put(q.a, .{ .block = e.from, .end = cfg.blocks[e.from].end, .id = id }, {});
            }
        }
        return seen;
    }

    // Closed direct call graph. Check every syntactic writer in the
    // entire component, including mutually recursive callees.
    fn monotone(q: *Search, funcs: anytype, target: u32) !bool {
        const bit = Inference.globalBit(q.anchor);
        var todo: std.array_hash_map.Auto(u32, void) = .empty;
        defer todo.deinit(q.a);
        try todo.put(q.a, target, {});
        var i: usize = 0;
        while (i < todo.count()) : (i += 1) {
            const f = todo.keys()[i];
            const fx = q.ctx.effects[f];
            if (fx.rewinds & Inference.bit(q.memory) != 0) return false;
            if (fx.changes & bit == 0) continue;
            const code = (funcs[f].lowered orelse return false).code.items;
            const s = fx.ssa orelse return false;
            for (code, 0..) |ins, pc| {
                if (!q.take()) return false;
                if (ins.op == 16) try todo.put(q.a, ins.arg, {});
                if (ins.op != 36 or ins.arg != q.anchor) continue;
                const id = s.uses[pc].x;
                if (id == 0 or id > code.len or code[id - 1].op != 106) return false;
                const u = s.uses[id - 1];
                const facts = q.ctx.relative.?[f];
                if (u.x == 0 or u.y == 0 or u.x >= facts.len or u.y >= facts.len) return false;
                if (facts[u.x].low > facts[u.x].high or facts[u.y].low > facts[u.y].high) return false;
                if (!try q.current(code, f, pc, u.x, facts[u.y].high) and !try q.current(code, f, pc, u.y, facts[u.x].high)) return false;
            }
        }
        return true;
    }

    // Trace the actual operand along each edge. The prefix is committed
    // by setting the cursor to the saved address plus at least the
    // demanded length. No path may bypass the original member access.
    fn trace(q: *Search, funcs: anytype, f: usize, use: usize, first: usize, bytes: u32, high: u32, pubs: *std.ArrayList(u32)) !bool {
        const fx = q.ctx.effects[f];
        const cfg = fx.graph.?;
        const s = fx.ssa.?;
        if (s.uses[use].x == 0 or s.uses[first].x == 0) return false;
        const code = funcs[f].lowered.?.code.items;
        const facts = q.ctx.relative.?[f];
        const Point = struct { block: u32, end: usize, id: u32, published: bool };
        var todo: std.array_hash_map.Auto(Point, void) = .empty;
        defer todo.deinit(q.a);
        try todo.put(q.a, .{ .block = cfg.block_at[use], .end = use, .id = s.uses[use].x, .published = false }, {});
        var i: usize = 0;
        var seen = false;
        outer: while (i < todo.count()) : (i += 1) {
            const p = todo.keys()[i];
            const b = cfg.blocks[p.block];
            var k = p.end;
            var published = p.published;
            while (k > b.start) {
                if (!q.take()) return false;
                k -= 1;
                if (k == first) {
                    if (!published or p.id != s.uses[first].x) return false;
                    seen = true;
                    continue :outer;
                }
                const op = code[k];
                if (op.op == 16) {
                    const call = q.ctx.effects[op.arg];
                    if (call.rewinds & Inference.bit(q.memory) != 0) return false;
                    if (call.changes & Inference.globalBit(q.anchor) != 0 and
                        (published or !try q.monotone(funcs, op.arg))) return false;
                }
                if (op.op != 36) continue;
                if (q.ctx.cursors[op.arg] & Inference.bit(q.memory) != 0) return false;
                if (op.arg != q.anchor) continue;
                if (published) return false;
                const id = s.uses[k].x;
                if (id == 0 or id > code.len or code[id - 1].op != 106) return false;
                const u = s.uses[id - 1];
                if (cfg.block_at[id - 1] != p.block) return false;
                const same = @import("proof_snapshot.zig").equal;
                const delta = if (u.x == p.id) u.y else if (u.y == p.id) u.x else if (try same(q.a, q.ctx, f, code, p.block, u.x, p.id, &q.fuel))
                    u.y
                else if (try same(q.a, q.ctx, f, code, p.block, u.y, p.id, &q.fuel))
                    u.x
                else
                    return false;
                if (delta == 0 or delta >= facts.len) return false;
                const n = facts[delta];
                if (n.low > n.high or n.low < bytes or n.high > std.math.maxInt(u32) - high) return false;
                if (std.mem.indexOfScalar(u32, pubs.items, @intCast(k)) == null) try pubs.append(q.a, @intCast(k));
                published = true;
            }
            if (p.block == 0 or p.id < s.phi_start) return false;
            for (b.incoming) |edge| {
                const e = cfg.edges[edge];
                if (!cfg.blocks[e.from].reachable) continue;
                const id = s.edgeValue(cfg, e, p.id) orelse return false;
                try todo.put(q.a, .{ .block = e.from, .end = cfg.blocks[e.from].end, .id = id, .published = published }, {});
            }
        }
        return seen;
    }
};

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: Inference.Context, starts: []const usize, pcs: []const usize) !void {
    var origins: std.ArrayList(usize) = .empty;
    defer origins.deinit(a);
    var pubs: std.ArrayList(u32) = .empty;
    defer pubs.deinit(a);
    for (ctx.effects, 0..) |fx, f| {
        if (fx.graph == null or fx.ssa == null or starts[f] == starts[f + 1]) continue;
        const code = funcs[f].lowered.?.code.items;
        origins.clearRetainingCapacity();
        for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.imported_memory or site.status == .unproven or site.width_max == 0) continue;
            const pc = pcs[i];
            const op = code[pc];
            if (site.live_allocation) {
                if (site.offset == 0 and site.projection_anchor != null and site.relative_extents.len == 1 and
                    site.relative_spans.len == 1 and op.relative == site.relative_extents[0] and
                    @import("opcode.zig").memoryAlignment(op.op) != null) try origins.append(a, i);
                continue;
            }
            if (@import("opcode.zig").memoryAlignment(op.op) == null or op.object != null or op.projection_base != null) continue;
            const demand = std.math.add(u32, site.offset, site.width_max) catch continue;
            var count = origins.items.len;
            while (count > 0) {
                count -= 1;
                const j = origins.items[count];
                const prev = r.sites.items[j];
                if (prev.memory != site.memory) continue;
                const anchor = prev.projection_anchor.?;
                const index = prev.relative_extents[0];
                if (op.relative != null and op.relative != index) continue;
                const v = r.relative_views[index];
                const span = prev.relative_spans[0];
                if (v.flexible or v.anchor != anchor or span.view != index or span.start < v.offset or span.end < @as(u64, span.start) + prev.width_max) continue;
                const last = std.math.add(u32, span.end - prev.width_max, demand) catch continue;
                if (last > @as(u64, v.offset) + v.bytes) continue;
                var q = Search{ .a = a, .ctx = ctx, .anchor = anchor, .memory = site.memory };
                pubs.clearRetainingCapacity();
                if (!try q.trace(funcs, f, pc, pcs[j], demand, prev.address_max, &pubs)) continue;
                site.retained_prefix = .{
                    .owner_site = j,
                    .anchor = anchor,
                    .view = index,
                    .start = span.start + site.offset,
                    .end = last,
                    .publications = try r.a.dupe(u32, pubs.items),
                };
                site.live_allocation = true;
                break;
            }
        }
    }
}
