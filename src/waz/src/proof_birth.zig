//! Identify a bump allocation by its call chain, from the instruction
//! calling the actual cursor publisher out to the consuming caller.
//! A forwarding allocator and its initializer may observe the same bytes.
const std = @import("std");
const Report = @import("proof_report.zig");
const Inst = @import("stack_ir.zig").Inst;
const Birth = @This();

cursor: u32,
path: []const u32,

// A shared initial segment alone never distinguishes two reservations.
// The first differing call proves separate advances of the same cursor.
// A later reset can reuse the bytes, so this applies only during overlap
// of the two proven lifetimes.
pub fn separateWhileLive(x: Birth, y: Birth) bool {
    if (x.cursor != y.cursor) return false;
    const n = @min(x.path.len, y.path.len);
    return !std.mem.eql(u32, x.path[0..n], y.path[0..n]);
}

fn innerSource(sources: []const Report.Source, f: u32, pc: usize, memory: u32) ?u32 {
    for (sources, 0..) |source, id| {
        if (source.function_index != f or source.instruction_index != pc or source.memory != memory) continue;
        if (source.object == null and source.relative_view == null and source.layout_cursor == null) return @intCast(id);
    }
    return null;
}

// The effect recognizer permits one forwarded allocation (and optionally
// initialization). Recover the concrete call site instead of assuming a
// new allocation at every wrapper. Missing or ambiguous chains fail closed.
pub fn trace(r: *Report.Report, funcs: anytype, ctx: anytype, source: u32, memory: u32) !?Birth {
    var path: [32]u32 = undefined;
    var cursor: ?u32 = null;
    var id = source;
    for (0..path.len) |depth| {
        const origin = r.allocation_sources[id];
        if (origin.object != null or origin.relative_view != null or origin.layout_cursor != null or origin.memory != memory) return null;
        const call: Inst = funcs[origin.function_index].lowered.?.code.items[origin.instruction_index];
        if (call.op != 16 or call.give != 1) return null;
        const fx = ctx.effects[call.arg];
        if (fx.kind != .allocate or fx.mem != memory or ctx.initial[fx.global].lo != ctx.initial[fx.global].hi) return null;
        if (cursor != null and cursor.? != fx.global) return null;
        cursor = fx.global;
        path[depth] = id;
        const body = funcs[call.arg].lowered orelse return null;
        var publication = false;
        var child: ?u32 = null;
        for (body.code.items, 0..) |ins, pc| {
            if (ins.op == 36 and ins.arg == fx.global) {
                if (publication) return null;
                publication = true;
            }
            if (ins.op != 16 or ctx.effects[ins.arg].kind != .allocate) continue;
            if (child != null) return null;
            child = innerSource(r.allocation_sources, call.arg, pc, memory) orelse return null;
        }
        if (publication) {
            if (child != null) return null;
            const chain = path[0 .. depth + 1];
            std.mem.reverse(u32, chain);
            return .{ .cursor = fx.global, .path = try r.a.dupe(u32, chain) };
        }
        id = child orelse return null;
    }
    return null;
}

pub fn finish(r: *Report.Report, funcs: anytype, ctx: anytype) !void {
    for (r.sites.items) |*site| {
        if (site.pinned_source) |id| {
            site.birth = try trace(r, funcs, ctx, id, site.memory);
            continue;
        }
        // An exact range proof may outlive the numeric demand walk.
        // Recover the cursor only for the call carried by that proof.
        // A singleton in the may-source set alone would not suffice.
        if (site.birth != null or !site.live_allocation or site.imported_memory or site.joined_allocation) continue;
        const call = site.allocation_call orelse continue;
        if (site.provenance.sources.len != 1) continue;
        const id = site.provenance.sources[0];
        const src = r.allocation_sources[id];
        if (src.function_index != call.function_index or src.instruction_index != call.instruction_index) continue;
        site.birth = try trace(r, funcs, ctx, id, site.memory);
    }
    // The two operands of a copy are evaluated together. A copy between
    // these reservations cannot be a reuse in a later arena generation.
    for (r.sites.items, 0..) |*dst, i| {
        if (dst.copy_separation != .unknown or i + 1 >= r.sites.items.len) continue;
        const src = r.sites.items[i + 1];
        if (dst.memory != src.memory or dst.imported_memory or src.imported_memory or
            !dst.live_allocation or !src.live_allocation) continue;
        const x = dst.birth orelse continue;
        const y = src.birth orelse continue;
        if (x.separateWhileLive(y)) dst.copy_separation = .arena;
    }
}
