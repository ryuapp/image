//! Reaching definitions of a global at one read. Keep these edges separate
//! from the module-wide writer set. This analysis recovers the value stored
//! in the cell, never a guarantee that the allocation is still live.
const std = @import("std");
const inference = @import("inference.zig");
const Layout = @import("proof_layout.zig");
const Search = @This();

const Point = struct {
    f: usize,
    block: u32,
    end: usize,
    // Null is the original function. A single caller can be matched
    // exactly. A longer call string loses context but keeps all writers.
    caller: ?usize = null,
    transitive: bool = false,
    // Index of the already visited caller block and the exact call in it.
    // Following a backedge must never resume a different invocation.
    continuation: ?struct { point: u32, pc: u32 } = null,
};

pub const Source = struct {
    f: usize,
    value: u32,
    caller: ?usize,
    transitive: bool,
    enter: ?u32 = null,
};

pub const Value = struct { f: usize, value: u32 };
pub const Definitions = std.AutoHashMapUnmanaged(u32, []const Value);

// Peel only identity copies of entry parameters. For any expression that
// depends on computation in the callee, retain its SSA definition there.
fn source(self: *Search, funcs: anytype, ctx: inference.Context, from: Point, stored: u32) ?Source {
    var p = from;
    var value = stored;
    while (p.continuation) |back| {
        const parent = self.points.keys()[back.point];
        const s = ctx.effects[p.f].ssa.?;
        const code = funcs[p.f].lowered.?.code.items;
        var id = value;
        while (id != 0 and id <= code.len) {
            const op = code[id - 1].op;
            if (op != 32 and op != 34) break;
            const next = s.uses[id - 1].x;
            if (next == 0 or next >= id) break;
            id = next;
        }
        const param = s.parameter(id) orelse {
            const exact = parent.continuation == null and parent.caller == null;
            return .{ .f = p.f, .value = value, .caller = null, .transitive = !exact, .enter = if (exact) back.pc else null };
        };
        const args = ctx.effects[parent.f].ssa.?.uses[back.pc].args;
        const slot = param - s.phi_start;
        if (slot >= args.len or args[slot] == 0) return null;
        value = args[slot];
        p = parent;
    }
    return .{ .f = p.f, .value = value, .caller = p.caller, .transitive = p.transitive };
}

points: std.array_hash_map.Auto(Point, void) = .empty,
sources: std.array_hash_map.Auto(Source, void) = .empty,

pub fn find(self: *Search, a: std.mem.Allocator, funcs: anytype, ctx: inference.Context, layout: Layout, f: usize, pc: usize, global: u32) !?[]const Source {
    self.points.clearRetainingCapacity();
    self.sources.clearRetainingCapacity();
    const mask = inference.globalBit(global);
    try self.points.put(a, .{ .f = f, .block = ctx.effects[f].graph.?.block_at[pc], .end = pc }, {});
    var fuel: usize = 8192;
    var index: usize = 0;
    next: while (index < self.points.count()) : (index += 1) {
        if (self.points.count() > 512) return null;
        const point = self.points.keys()[index];
        const fx = ctx.effects[point.f];
        const cfg = fx.graph orelse return null;
        const ssa = fx.ssa orelse return null;
        const body = (funcs[point.f].lowered orelse return null).code.items;
        const block = cfg.blocks[point.block];
        var pos = point.end;
        while (pos > block.start) {
            if (fuel == 0) return null;
            fuel -= 1;
            pos -= 1;
            const op = body[pos];
            if (op.op == 16 and ctx.effects[op.arg].changes & mask != 0) {
                // Starting at the synthetic exit covers explicit returns and
                // fallthrough alike. Only a path reaching entry without a
                // definition may continue before this call.
                if (funcs[op.arg].host) return null;
                const callee = ctx.effects[op.arg].graph orelse return null;
                const exit = callee.blocks.len - 1;
                if (!callee.blocks[exit].reachable) return null;
                try self.points.put(a, .{
                    .f = op.arg,
                    .block = @intCast(exit),
                    .end = callee.blocks[exit].end,
                    .continuation = .{ .point = @intCast(index), .pc = @intCast(pos) },
                }, {});
                continue :next;
            }
            if (op.op != 36) continue;
            if (op.arg != global) {
                if (ctx.aliases[op.arg] & mask != 0) return null;
                continue;
            }
            const value = ssa.uses[pos].x;
            if (value == 0) return null;
            try self.sources.put(a, self.source(funcs, ctx, point, value) orelse return null, {});
            continue :next;
        }

        var reached = false;
        if (point.block == 0) {
            if (point.continuation) |back| {
                var before = self.points.keys()[back.point];
                before.end = back.pc;
                try self.points.put(a, before, {});
            } else {
                if (!layout.complete or ctx.old[point.f].external) return null;
                const incoming = layout.callers[point.f].items;
                if (incoming.len == 0 or incoming.len > 512) return null;
                for (incoming) |call| {
                    const outer = ctx.effects[call.caller].graph orelse return null;
                    try self.points.put(a, .{
                        .f = call.caller,
                        .block = outer.block_at[call.pc],
                        .end = call.pc,
                        .caller = call.pc,
                        .transitive = point.caller != null,
                    }, {});
                }
            }
            reached = true;
        }
        for (block.incoming) |k| {
            const from = cfg.edges[k].from;
            const pred = cfg.blocks[from];
            if (!pred.reachable) continue;
            var p = point;
            p.block = from;
            p.end = pred.end;
            try self.points.put(a, p, {});
            reached = true;
        }
        if (!reached) return null;
    }
    return if (self.sources.count() == 0) null else self.sources.keys();
}
