//! Last writes reaching a mutable global read in a closed call graph.
//! Match normal returns to their calls. Only the still-open stack at
//! the original read can lead back to arbitrary callers.
//! An external entry may retain any value from an earlier invocation.
const std = @import("std");
const Flow = @import("inference.zig");
const Layout = @import("proof_layout.zig");
const A = std.mem.Allocator;
const Point = struct { f: usize, pc: usize };
const Need = struct { f: usize, block: u32, end: usize, nested: bool = false };
const Summary = struct { preserves: bool = false, waiting: ?usize = null };
const Continuation = struct { before: Need, next: ?usize };
const Read = struct { at: Point, stores: []const Point, seed: ?u32 = null };
const Definitions = @This();
reads: std.ArrayList(Read) = .empty,

const Search = struct {
    a: A,
    fuel: usize = 8_000_000,
    work: std.array_hash_map.Auto(Need, void) = .empty,
    stores: std.ArrayList(Point) = .empty,
    summaries: std.array_hash_map.Auto(usize, Summary) = .empty,
    continuations: std.ArrayList(Continuation) = .empty,

    fn enqueue(q: *Search, n: Need) !bool {
        if (q.fuel == 0 or q.work.count() >= 2048) return false;
        q.fuel -= 1;
        try q.work.put(q.a, n, {});
        return true;
    }

    // Each callee contributes its possible last writes once to this
    // query. Its callers can contribute earlier writes only if a path
    // from entry to normal exit preserves the queried cell. Delay this
    // edge until such a path is found, even in a recursive component.
    fn follow(q: *Search, ctx: Flow.Context, f: usize, before: Need) !bool {
        const entry = try q.summaries.getOrPut(q.a, f);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
            const callee = ctx.effects[f].graph orelse return false;
            const exit: u32 = @intCast(callee.blocks.len - 1);
            if (!callee.blocks[exit].reachable) return false;
            if (!try q.enqueue(.{ .f = f, .block = exit, .end = callee.blocks[exit].end, .nested = true })) return false;
        }
        const summary = entry.value_ptr;
        if (summary.preserves) return q.enqueue(before);
        try q.continuations.append(q.a, .{ .before = before, .next = summary.waiting });
        summary.waiting = q.continuations.items.len - 1;
        return true;
    }

    fn resumeCallers(q: *Search, f: usize) !bool {
        const summary = q.summaries.getPtr(f).?;
        summary.preserves = true;
        while (summary.waiting) |index| {
            const link = q.continuations.items[index];
            if (!try q.enqueue(link.before)) return false;
            summary.waiting = link.next;
        }
        return true;
    }

    fn trace(q: *Search, funcs: anytype, ctx: Flow.Context, layout: Layout, at: Point, id: u32) !bool {
        q.work.clearRetainingCapacity();
        q.stores.clearRetainingCapacity();
        q.summaries.clearRetainingCapacity();
        q.continuations.clearRetainingCapacity();
        const mask = Flow.globalBit(id);
        const initial = ctx.effects[at.f].graph.?;
        if (!try q.enqueue(.{ .f = at.f, .block = initial.block_at[at.pc], .end = at.pc })) return false;
        var i: usize = 0;
        next: while (i < q.work.count()) : (i += 1) {
            const n = q.work.keys()[i];
            const g = ctx.effects[n.f].graph orelse return false;
            const body = funcs[n.f].lowered orelse return false;
            const b = g.blocks[n.block];
            var pc = n.end;
            while (pc > b.start) {
                if (q.fuel == 0) return false;
                q.fuel -= 1;
                pc -= 1;
                const op = body.code.items[pc];
                if (op.op == 36) {
                    if (op.arg == id) {
                        try q.stores.append(q.a, .{ .f = n.f, .pc = pc });
                        continue :next;
                    }
                    if (ctx.aliases[op.arg] & mask != 0) return false;
                }
                if (op.op != 16 or ctx.effects[op.arg].changes & mask == 0) continue;
                var before = n;
                before.end = pc;
                if (!try q.follow(ctx, op.arg, before)) return false;
                continue :next;
            }
            var any = false;
            if (n.block == 0 and n.nested) {
                if (!try q.resumeCallers(n.f)) return false;
                any = true;
            } else if (n.block == 0) {
                if (ctx.old[n.f].external) return false;
                for (layout.callers[n.f].items) |call| {
                    const cg = ctx.effects[call.caller].graph orelse return false;
                    if (!try q.enqueue(.{ .f = call.caller, .block = cg.block_at[call.pc], .end = call.pc })) return false;
                    any = true;
                }
            }
            for (b.incoming) |key| {
                const e = g.edges[key];
                const pred = g.blocks[e.from];
                if (!pred.reachable) continue;
                if (!try q.enqueue(.{ .f = n.f, .block = e.from, .end = pred.end, .nested = n.nested })) return false;
                any = true;
            }
            if (!any) return false;
        }
        return q.stores.items.len != 0;
    }
};

pub fn init(a: A, funcs: anytype, ctx: Flow.Context, layout: Layout, live: *const @import("proof_reachability.zig")) !Definitions {
    if (!layout.complete or ctx.relative == null) return .{};
    const writes = try a.alloc(std.ArrayList(Point), ctx.initial.len);
    const active = try a.alloc(std.ArrayList(Point), ctx.initial.len);
    @memset(writes, .empty);
    @memset(active, .empty);
    for (funcs, 0..) |d, f| {
        const body = d.lowered orelse return .{};
        for (body.code.items, 0..) |op, pc| {
            if (op.op >= 17 and op.op <= 25) return .{};
            if (op.op != 36) continue;
            const store = Point{ .f = f, .pc = pc };
            try writes[op.arg].append(a, store);
            if (live.includes(ctx, f, pc)) try active[op.arg].append(a, store);
        }
    }
    var out = Definitions{};
    var q = Search{ .a = a };
    defer q.work.deinit(a);
    defer q.stores.deinit(a);
    defer q.summaries.deinit(a);
    defer q.continuations.deinit(a);
    var fallback_budget: usize = 1 << 20;
    for (funcs, ctx.effects, 0..) |d, fx, f| {
        const g = fx.graph orelse continue;
        for (d.lowered.?.code.items, 0..) |ins, pc| {
            if (ins.op != 35 or ins.aux != 0 or !g.blocks[g.block_at[pc]].reachable) continue;
            const fact = ctx.relative.?[f][pc + 1];
            if (fact.low >= fact.high) continue;
            const at = Point{ .f = f, .pc = pc };
            if (q.fuel != 0 and try q.trace(funcs, ctx, layout, at, ins.arg)) {
                try out.reads.append(a, .{ .at = at, .stores = try a.dupe(Point, q.stores.items) });
                continue;
            }
            // An earlier external invocation can have stopped after any
            // store, including one followed by a trap. A private cell is
            // nevertheless either at its initial value or at some store
            // of this module. Never reuse a partial predecessor search.
            const seed = ctx.initial[ins.arg];
            // Preserve the structural definition set for a dormant read.
            const all = if (live.includes(ctx, f, pc)) active[ins.arg].items else writes[ins.arg].items;
            if (seed.lo != seed.hi or all.len + 1 > fallback_budget) continue;
            for (all) |point| {
                const effect = ctx.effects[point.f];
                const graph = effect.graph orelse break;
                if (effect.ssa == null or !graph.blocks[graph.block_at[point.pc]].reachable) break;
            } else {
                fallback_budget -= all.len + 1;
                try out.reads.append(a, .{ .at = at, .stores = all, .seed = seed.lo });
            }
        }
    }
    return out;
}

// Join only unconditional, already closed facts. The stored operand
// may also have a tighter range from a guard at the write itself.
pub fn refine(d: Definitions, ctx: Flow.Context, dirty: []bool) bool {
    const facts = ctx.relative.?;
    var changed = false;
    reads: for (d.reads.items) |read| {
        var lo: u32 = read.seed orelse std.math.maxInt(u32);
        var hi: u32 = read.seed orelse 0;
        for (read.stores) |write| {
            const s = ctx.effects[write.f].ssa orelse continue :reads;
            const id = s.uses[write.pc].x;
            const dest = facts[write.f][write.pc + 1];
            var lower = dest.global_low;
            var upper = dest.global_high;
            if (id != 0) {
                const src = facts[write.f][id];
                lower = @max(lower, src.low);
                upper = @min(upper, src.high);
            }
            if (lower > upper) continue :reads;
            lo = @min(lo, lower);
            hi = @max(hi, upper);
        }
        const at = read.at;
        const value = &facts[at.f][at.pc + 1];
        lo = @max(lo, value.low, value.global_low);
        hi = @min(hi, value.high, value.global_high);
        if (lo > hi) continue;
        if (lo != value.low or hi != value.high) {
            value.low = lo;
            value.high = hi;
            dirty[at.f] = true;
            changed = true;
        }
        value.global_low = lo;
        value.global_high = hi;
    }
    return changed;
}
