//! Classify dormant accesses independently of allocation and address proofs.
//! No inferred range, successful access, or call summary can prune an edge.
const std = @import("std");
const Context = @import("inference.zig").Context;
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Site = @import("proof_report.zig").Site;
const Block = struct { function: usize, index: u32 };

fn literal(op: Inst) ?u32 {
    return switch (op.op) {
        65 => op.arg,
        35 => if (op.aux != 0) op.arg else null,
        else => null,
    };
}

// Only fold expressions built from constants and invariant globals.
// Block parameters and projected results are deliberately unknown.
const Reads = struct {
    const budget = 32;
    globals: [budget]u32 = undefined,
    len: usize = 0,
    fuel: usize = budget,
};

fn constant(code: []const Inst, s: SSA, fixed: []const ?u32, id: u32, reads: *Reads) ?u32 {
    if (id == 0 or id > code.len or reads.fuel == 0) return null;
    reads.fuel -= 1;
    const op = code[id - 1];
    if (literal(op)) |v| return v;
    if (op.op == 35) {
        const v = fixed[op.arg] orelse return null;
        reads.globals[reads.len] = op.arg;
        reads.len += 1;
        return v;
    }
    if (op.op < 69 or op.op > 79) return null;
    const args = s.uses[id - 1];
    const x = constant(code, s, fixed, args.x, reads) orelse return null;
    if (op.op == 69) return @intFromBool(x == 0);
    const y = constant(code, s, fixed, args.y, reads) orelse return null;
    const v = @import("proof_ranges.zig").compare(op.op, .{ .lo = x, .hi = x }, .{ .lo = y, .hi = y });
    return if (v.lo == v.hi) v.lo else null;
}

const Reachability = @This();
const Layout = @import("proof_layout.zig");
blocks: std.array_hash_map.Auto(Block, void) = .empty,

// Empty means the module is not closed. Keep every possible call.
pub fn includes(view: *const Reachability, ctx: Context, f: usize, pc: usize) bool {
    if (view.blocks.count() == 0) return true;
    return view.blocks.contains(.{ .function = f, .index = ctx.effects[f].graph.?.block_at[pc] });
}

// Use a separate list for proofs quantified over live invocations. A
// function without a feasible incoming call gets no new witnesses.
pub fn invocations(view: *const Reachability, a: std.mem.Allocator, ctx: Context, layout: Layout) !Layout {
    if (view.blocks.count() == 0) return layout;
    var result = layout;
    result.callers = try a.dupe(std.meta.Child(@TypeOf(layout.callers)), layout.callers);
    for (result.callers) |*list| {
        const all = list.items;
        for (all) |call| {
            if (!view.includes(ctx, call.caller, call.pc)) break;
        } else continue;
        list.* = .empty;
        for (all) |call| {
            if (view.includes(ctx, call.caller, call.pc)) try list.append(a, call);
        }
    }
    return result;
}

// Numeric analysis also describes functions with no active calls. In
// those functions keep the structural join over all original callers.
// A lifetime witness must still use the actual invocation set.
pub fn withFallback(view: *const Reachability, a: std.mem.Allocator, active: Layout, original: Layout) !Layout {
    if (view.blocks.count() == 0) return original;
    var result = active;
    result.callers = try a.dupe(std.meta.Child(@TypeOf(active.callers)), active.callers);
    for (result.callers, original.callers) |*list, all| {
        if (list.items.len == 0) list.* = all;
    }
    return result;
}

// Solve reachable blocks and invariant globals together. Seed every
// external entry, including setters callable between invocations. A
// reachable nonconstant write opens every edge that relied on the old
// value. This includes edges in previously scanned callers and loops.
// Neither blocks nor edges are ever removed from the worklist.
pub fn classify(a: std.mem.Allocator, funcs: anytype, ctx: Context, starts: []const usize, pcs: []const usize, sites: []Site) !Reachability {
    if (!@import("proof_slot_walk.zig").direct(funcs)) return .{};
    const fixed = try a.alloc(?u32, ctx.initial.len);
    defer a.free(fixed);
    for (fixed, ctx.initial) |*slot, init| slot.* = if (init.lo == init.hi) init.lo else null;
    const waiting = try a.alloc(std.ArrayList(Block), fixed.len);
    @memset(waiting, .empty);
    defer {
        for (waiting) |*list| list.deinit(a);
        a.free(waiting);
    }
    var work: std.array_hash_map.Auto(Block, void) = .empty;
    errdefer work.deinit(a);
    for (funcs, ctx.effects, ctx.old, 0..) |d, fx, summary, f| {
        const code = (d.lowered orelse return .{}).code.items;
        if (fx.ssa == null or fx.graph == null) return .{};
        if (summary.external) try work.put(a, .{ .function = f, .index = 0 }, {});
        for (code) |op| if (op.op == 0xd2) return .{}; // ref.func may expose another entry.
    }
    if (work.count() == 0) return .{};
    var next: usize = 0;
    while (next < work.count()) : (next += 1) {
        const point = work.keys()[next];
        const f = point.function;
        const fx = ctx.effects[f];
        const code = funcs[f].lowered.?.code.items;
        const block = fx.graph.?.blocks[point.index];
        const s = fx.ssa.?;
        for (code[block.start..block.end], block.start..) |op, pc| {
            if (op.op == 16) try work.put(a, .{ .function = op.arg, .index = 0 }, {});
            if (op.op != 36 or fixed[op.arg] == null) continue;
            const id = s.uses[pc].x;
            if (id != 0 and id <= pc and literal(code[id - 1]) == fixed[op.arg]) continue;
            fixed[op.arg] = null;
            for (waiting[op.arg].items) |target| try work.put(a, target, {});
        }
        var reads: Reads = .{};
        const predicate = constant(code, s, fixed, s.blocks[point.index].condition, &reads);
        for (block.outgoing) |edge| {
            const target = Block{ .function = f, .index = edge.to };
            if (predicate) |v| {
                if ((edge.kind == .yes and v == 0) or (edge.kind == .no and v != 0)) {
                    for (reads.globals[0..reads.len]) |global| try waiting[global].append(a, target);
                    continue;
                }
            }
            try work.put(a, target, {});
        }
    }
    for (ctx.effects, 0..) |fx, f| {
        for (starts[f]..starts[f + 1]) |i| {
            const index = fx.graph.?.block_at[pcs[i]];
            sites[i].control_excluded = !work.contains(.{ .function = f, .index = index });
        }
    }
    return .{ .blocks = work };
}
