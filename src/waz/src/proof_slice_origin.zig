//! Trace the complete address of a borrowed slice to its acquisition.
//! A capacity witness alone does not identify an SSA lifetime. In
//! particular, a replay may also establish facts about other operands.
const std = @import("std");
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const Report = @import("proof_report.zig").Report;
const Projection = @import("proof_relative.zig").Projection;
const Site = @import("proof_report.zig").Site;
const SSA = @import("ssa_ir.zig");

const Point = struct { f: u32, block: u32, id: u32 };

// The consumer must derive every incoming address from the exact
// pointer slot. Across its calls, recover both arms of each choice
// and keep following the base through offsets and loop arguments.
pub fn trace(a: std.mem.Allocator, r: *const Report, funcs: anytype, ctx: Context, layout: Layout, f: usize, use: SSA.BlockValue, site: *const Site) ![]const Projection {
    if (!layout.complete) return &.{};
    const origin: Origin = if (site.published_slice) |w| .{
        .anchor = if (w.grid_view) |view| r.relative_views[view].anchor else w.boundary orelse return &.{},
        .object = if (r.reservation_sources[w.reservation].prefix) |pre| pre.object else null,
        .parameter = w.input.ptr,
        .nullable = w.input.nullable,
    } else if (site.published_endpoint) |w| .{
        .anchor = w.boundary,
        .object = r.reservation_sources[w.reservation].prefix.?.object,
        .parameter = w.ptr,
    } else if (site.published_tail) |w| .{
        // The end limits the borrow. Only the base read lends an address.
        .anchor = w.base_global,
        .object = null,
        .parameter = w.pointer_parameter,
        .nullable = true,
    } else if (site.published_chunk) |w| .{
        .anchor = w.boundary,
        .object = r.reservation_sources[w.reservation].prefix.?.object,
    } else return &.{};
    var start = use;
    if (site.published_chunk) |w| {
        // The checked displacement may occur on either side of the sum.
        // Its lifetime would say nothing about the slot being borrowed.
        const code = funcs[f].lowered.?.code.items;
        if (use.id == 0 or use.id > code.len or code[use.id - 1].op != 106) return &.{};
        const pair = ctx.effects[f].ssa.?.uses[use.id - 1];
        start.id = if (pair.x == w.offset) pair.y else if (pair.y == w.offset) pair.x else return &.{};
    }
    return collect(a, r, funcs, ctx, layout, f, start, origin);
}

const Origin = struct {
    object: ?u32,
    anchor: ?u32 = null,
    stable: []const ?u32 = &.{},
    parameter: ?u32 = null,
    nullable: bool = false,

    fn accepts(o: Origin, global: u32) bool {
        if (o.anchor) |slot| return global == slot;
        return o.object != null and global < o.stable.len and o.stable[global] == o.object;
    }
};

// A relocation or a reconstructed binding can lend an address to a
// consumer and return it to a different activation. Follow every
// alternative here. The caller then closes each root over return lanes.
pub fn symbol(a: std.mem.Allocator, r: *const Report, funcs: anytype, ctx: Context, layout: Layout, f: usize, use: SSA.BlockValue, object: u32, stable: []const ?u32) ![]const Projection {
    if (!layout.complete) return &.{};
    return collect(a, r, funcs, ctx, layout, f, use, .{ .object = object, .stable = stable });
}

fn collect(a: std.mem.Allocator, r: *const Report, funcs: anytype, ctx: Context, layout: Layout, f: usize, use: SSA.BlockValue, origin: Origin) ![]const Projection {
    var pending: std.array_hash_map.Auto(Point, void) = .empty;
    defer pending.deinit(a);
    var roots: std.array_hash_map.Auto(Projection, void) = .empty;
    defer roots.deinit(a);
    try pending.put(a, .{ .f = @intCast(f), .block = use.block, .id = use.id }, {});
    var budget: usize = 4096;
    var i: usize = 0;
    while (i < pending.count()) : (i += 1) {
        if (budget == 0) return &.{};
        budget -= 1;
        const p = pending.keys()[i];
        const fx = ctx.effects[p.f];
        const cfg = fx.graph orelse return &.{};
        const s = fx.ssa orelse return &.{};
        if (p.id == 0 or p.id >= s.size or cfg.blocks[0].incoming.len != 0) return &.{};
        if (s.parameter(p.id)) |param| {
            const slot = param - s.phi_start;
            if (origin.parameter) |ptr| if (p.f == f and slot != ptr) return &.{};
            const callers = layout.callers[p.f].items;
            if (ctx.old[p.f].external or callers.len == 0 or callers.len > budget) return &.{};
            budget -= callers.len;
            for (callers) |c| {
                if (c.caller == f) return &.{};
                const outer = ctx.effects[c.caller];
                const args = outer.ssa.?.uses[c.pc].args;
                if (slot >= args.len) return &.{};
                try pending.put(a, .{ .f = @intCast(c.caller), .block = outer.graph.?.block_at[c.pc], .id = args[slot] }, {});
            }
            continue;
        }
        if (p.id >= s.phi_start) {
            var incoming = false;
            for (cfg.blocks[p.block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                const id = s.edgeValue(cfg, edge, p.id) orelse return &.{};
                try pending.put(a, .{ .f = p.f, .block = edge.from, .id = id }, {});
                incoming = true;
            }
            if (!incoming) return &.{};
            continue;
        }
        const code = funcs[p.f].lowered.?.code.items;
        if (p.id > code.len) return &.{};
        const op = code[p.id - 1];
        const u = s.uses[p.id - 1];
        switch (op.op) {
            35, 65 => {
                if (origin.parameter != null and p.f == f) return &.{};
                if (op.op == 35) {
                    if (op.aux != 0 or !origin.accepts(op.arg)) return &.{};
                } else {
                    const object = origin.object orelse return &.{};
                    if (op.object != object or op.arg != r.static_objects[object].base) return &.{};
                }
                try roots.put(a, .{ .function = p.f, .id = p.id }, {});
            },
            106, 107, 27 => {
                const inputs = [_]u32{ u.x, u.y };
                for (inputs[0..if (op.op == 27) @as(usize, 2) else 1]) |id| {
                    // The nonzero check excludes either null arm at the call.
                    if (op.op == 27 and p.f != f and origin.nullable and id != 0 and id < p.id) {
                        const alt = code[id - 1];
                        if (alt.op == 65 and alt.arg == 0 and alt.object == null and alt.relative == null) continue;
                    }
                    try pending.put(a, .{ .f = p.f, .block = p.block, .id = id }, {});
                }
            },
            else => return &.{},
        }
    }
    return a.dupe(Projection, roots.keys());
}
