//! Follow the base and byte count of a bounded slice as a single pair.
//! A forwarding call can rename both arguments, but may not mix the
//! base from one incoming edge with a length taken from another.
const std = @import("std");
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const End = @import("proof_frame_end.zig");
const Report = @import("proof_report.zig");
const Indexed = @import("proof_product.zig").Indexed;
const A = std.mem.Allocator;
const Pair = struct { f: usize, base: u32, count: u32 };
pub const Root = struct { f: usize, block: u32, pc: usize, end: End };
pub const Family = struct { frames: []const Pair, roots: []const Root };

pub fn trace(a: A, funcs: anytype, ctx: Context, layout: Layout, site: *const Report.Site, f: usize, index: Indexed) !?Family {
    if (index.stride != 1 or index.excess != 0) return null;
    var todo: std.array_hash_map.Auto(Pair, void) = .empty;
    defer todo.deinit(a);
    var roots: std.ArrayList(Root) = .empty;
    defer roots.deinit(a);
    try todo.put(a, .{ .f = f, .base = index.base, .count = index.count }, {});
    var fuel: usize = 4096;
    var i: usize = 0;
    while (i < todo.count()) : (i += 1) {
        const pair = todo.keys()[i];
        const callers = layout.callers[pair.f].items;
        if (ctx.old[pair.f].external or callers.len == 0) return null;
        for (callers) |c| {
            if (fuel == 0) return null;
            fuel -= 1;
            const fx = ctx.effects[c.caller];
            const g = fx.graph orelse return null;
            const s = fx.ssa orelse return null;
            const args = s.uses[c.pc].args;
            if (@max(pair.base, pair.count) >= args.len) return null;
            const base = args[pair.base];
            const count = args[pair.count];
            const block = g.block_at[c.pc];
            const code = funcs[c.caller].lowered.?.code.items;
            if (End.fromRange(ctx, code, site, .{ .f = c.caller, .id = base, .until = c.pc, .block = block, .end = 0 }, count)) |end| {
                try roots.append(a, .{ .f = c.caller, .block = block, .pc = c.pc, .end = end });
                continue;
            }
            const p = try s.uniqueSource(a, g, .{ .block = block, .id = base }, &fuel) orelse return null;
            const n = try s.uniqueSource(a, g, .{ .block = block, .id = count }, &fuel) orelse return null;
            const x = p.id -% s.phi_start;
            const y = n.id -% s.phi_start;
            if (p.block != 0 or n.block != 0 or @max(x, y) >= s.params) return null;
            try todo.put(a, .{ .f = c.caller, .base = x, .count = y }, {});
        }
    }
    if (roots.items.len == 0) return null;
    return .{ .frames = try a.dupe(Pair, todo.keys()), .roots = try roots.toOwnedSlice(a) };
}
