//! A dynamic frame can end with an array of records. Bind its start
//! and element count together through the caller's CFG, including the
//! backedges that reuse an existing reservation.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Need = @import("proof_cursor.zig").Need;
const Address = @import("ssa_address.zig");
const Product = @import("proof_product.zig");
const Reverse = @import("proof_reverse.zig");
const Family = @import("proof_invocations.zig");
const Call = @import("proof_scalar_slice.zig").Call;
const A = std.mem.Allocator;
const Point = struct { f: usize, block: u32, stop: usize, base: u32, count: u32 };
const Work = std.array_hash_map.Auto(Point, void);
const Projection = @import("proof_relative.zig").Projection;

// callers() establishes that each reserved base is the same SSA value
// handed to the indexed consumer. Recover the *derived* reference at
// that instruction, not the lifetime of the enclosing frame. The caller
// still has to rule out publication of every one of these references.
pub fn reservationRoots(a: A, funcs: anytype, ctx: Context, consumer: usize, extents: []const Report.FlexExtent) ![]const Projection {
    var roots: std.array_hash_map.Auto(Projection, void) = .empty;
    defer roots.deinit(a);
    var fuel: usize = 4096;
    for (extents) |w| {
        const f = w.function_index;
        if (w.stride == null or f == consumer) return &.{};
        const fx = ctx.effects[f];
        const s = fx.ssa orelse return &.{};
        const cfg = fx.graph orelse return &.{};
        const code = funcs[f].lowered.?.code.items;
        const pc = w.instruction_index;
        const args = s.uses[pc].args;
        if (args.len != 2 or args[1] != w.request) return &.{};
        const base = try s.uniqueSource(a, cfg, .{ .block = cfg.block_at[pc], .id = args[0] }, &fuel) orelse return &.{};
        if (base.id == 0 or base.id > code.len) return &.{};
        const op = code[base.id - 1];
        if (op.op != 106 and !(op.op == 16 and op.give == 1 and s.uses[base.id - 1].call_address != null)) return &.{};
        try roots.put(a, .{ .function = f, .id = base.id }, {});
    }
    return a.dupe(Projection, roots.keys());
}

// Rebind both arguments on the same call edge. A wrapper may reorder
// them, but cannot supply a different count or hide an external origin.
fn enqueueCallers(a: A, ctx: Context, layout: Layout, work: *Work, callee: usize, base: u32, count: u32, direct: ?Call) !bool {
    if (ctx.old[callee].external or layout.callers[callee].items.len == 0) return false;
    const before = work.count();
    for (layout.callers[callee].items) |c| {
        if (direct) |d| if (d.caller != c.caller or d.pc != c.pc) continue;
        const fx = ctx.effects[c.caller];
        const args = fx.ssa.?.uses[c.pc].args;
        if (base >= args.len or count >= args.len or args[base] == 0 or args[count] == 0) return false;
        try work.put(a, .{ .f = c.caller, .block = fx.graph.?.block_at[c.pc], .stop = c.pc, .base = args[base], .count = args[count] }, {});
    }
    return direct == null or work.count() > before;
}

fn preserves(ctx: Context, replaces: []const u64, anchor: u32, mask: u64, op: Inst) bool {
    const bit = Inference.globalBit(anchor);
    return switch (op.op) {
        16 => (ctx.effects[op.arg].rewinds | replaces[op.arg]) & mask == 0 and ctx.effects[op.arg].changes & bit == 0,
        36 => ctx.cursors[op.arg] & mask == 0 and ctx.aliases[op.arg] & bit == 0,
        else => true,
    };
}

// The backing must be the invariant typed frame in this memory.
// Canonical forms are modular. Check the entire unsigned sum in a
// wider type before interpreting a displacement as physical placement.
pub fn rooted(a: A, ctx: Context, code: []const Inst, f: usize, block: u32, base: u32, anchor: u32) !bool {
    const fx = ctx.effects[f];
    const address = Address.init(code, fx.ssa.?, base, 0) catch return false;
    var found = false;
    var end: u64 = address.bias;
    for (address.terms[0..address.len]) |t| {
        var global = t.id == Address.global_tag | anchor;
        if (!global and t.id < Address.global_tag) {
            // A dominating read may have crossed a conditional return.
            var fuel: usize = 256;
            if (try fx.ssa.?.uniqueSource(a, fx.graph.?, .{ .block = block, .id = t.id }, &fuel)) |def| {
                if (def.id > 0 and def.id <= code.len) {
                    const op = code[def.id - 1];
                    global = op.op == 35 and op.aux == 0 and op.arg == anchor and fx.ssa.?.uses[def.id - 1].invariant_global;
                }
            }
        }
        if (global) {
            if (found or t.scale != 1) return false;
            end += ctx.globals[anchor].hi;
            found = true;
        } else {
            if (t.id >= ctx.relative.?[f].len) return false;
            const bound = ctx.relative.?[f][t.id];
            if (bound.low > bound.high) return false;
            end += @as(u64, bound.high) * t.scale;
        }
        if (end > std.math.maxInt(u32)) return false;
    }
    return found;
}

fn callers(a: A, funcs: anytype, ctx: Context, layout: Layout, replaces: []const u64, memory: u32, view: u32, anchor: u32, callee: usize, index: Product.Indexed, direct: ?Call, found: *std.ArrayList(Report.FlexExtent)) !bool {
    const stride = index.stride;
    const mask = Inference.bit(memory);
    var work: Work = .empty;
    defer work.deinit(a);
    const start = found.items.len;
    if (!try enqueueCallers(a, ctx, layout, &work, callee, index.base, index.count, direct)) return false;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        if (work.count() > 1024) return false;
        const p = work.keys()[i];
        const f = p.f;
        const fx = ctx.effects[f];
        const code = funcs[f].lowered.?.code.items;
        const cfg = fx.graph.?;
        const s = fx.ssa.?;
        const b = cfg.blocks[p.block];
        var pc = p.stop;
        while (pc > b.start) {
            pc -= 1;
            const op = code[pc];
            if (preserves(ctx, replaces, anchor, mask, op)) continue;
            if (op.op != 16) return false;
            const action = ctx.effects[op.arg];
            if (action.kind != .range or action.mem != memory or action.rewinds & mask != 0 or action.changes != 0) return false;
            const args = s.uses[pc].args;
            if (args.len != 2 or args[0] == 0 or args[1] == 0) return false;
            var fuel: usize = 128;
            if (!s.sameValue(cfg, p.block, p.base, args[0], &fuel)) return false;
            if (!try rooted(a, ctx, code, f, p.block, args[0], anchor)) return false;
            const bytes = Address.init(code, s, args[1], 0) catch return false;
            const count = Address.init(code, s, p.count, 0) catch return false;
            var expected = Address{ .bias = count.bias *% stride };
            for (count.terms[0..count.len]) |t| expected.insert(t.id, t.scale *% stride) catch return false;
            if (!bytes.equal(&expected)) return false;
            try found.append(a, .{ .view = view, .constructor = op.arg, .function_index = @intCast(f), .instruction_index = @intCast(pc), .request = args[1], .stride = stride });
            continue :paths;
        }
        if (p.block == 0) {
            if (b.incoming.len != 0) return false;
            const base = s.parameter(p.base) orelse return false;
            const count = s.parameter(p.count) orelse return false;
            if (!try enqueueCallers(a, ctx, layout, &work, f, base - s.phi_start, count - s.phi_start, null)) return false;
            continue;
        }
        var any = false;
        for (b.incoming) |k| {
            const e = cfg.edges[k];
            const pred = cfg.blocks[e.from];
            if (!pred.reachable) continue;
            try work.put(a, .{ .f = f, .block = e.from, .stop = pred.end, .base = s.edgeValue(cfg, e, p.base) orelse return false, .count = s.edgeValue(cfg, e, p.count) orelse return false }, {});
            any = true;
        }
        if (!any) return false;
    }
    return found.items.len > start;
}

pub fn prove(a: A, funcs: anytype, ctx: Context, layout: Layout, invocations: *Family.Cache, r: *const Report.Report, replaces: []const u64, n: Need, memory: u32, found: *std.ArrayList(Report.FlexExtent)) !bool {
    if (!layout.complete or ctx.old[n.f].external or layout.callers[n.f].items.len == 0) return false;
    // Several parameters may bound the index. Only a bound matched
    // to the exact size operand of every reservation is admissible.
    var candidates: std.ArrayList(Product.Indexed) = .empty;
    defer candidates.deinit(a);
    try Product.indexed(a, funcs, ctx, n, &candidates);
    const code = funcs[n.f].lowered.?.code.items;
    const reverse = try Reverse.candidate(a, ctx, code, n);
    if (reverse) {
        if (try Reverse.prove(a, funcs, ctx, n)) |span| try candidates.append(a, span);
    }
    if (candidates.items.len == 0 and !reverse) return false;
    views: for (r.relative_views, 0..) |view, v| {
        if (!view.flexible) continue;
        const prefix = r.initial_objects[view.anchor] orelse continue;
        const obj = r.static_objects[prefix];
        if (obj.memory != memory or obj.bytes != view.offset) continue;
        for (code) |op| if (!preserves(ctx, replaces, view.anchor, Inference.bit(memory), op)) continue :views;
        for (candidates.items) |index| {
            found.clearRetainingCapacity();
            if (try callers(a, funcs, ctx, layout, replaces, memory, @intCast(v), view.anchor, n.f, index, null, found)) return true;
        }
        if (!reverse and layout.callers[n.f].items.len < 2) continue;
        // Match each reachable use to its actual operands. Every row
        // must supply a complete proof, even for a shared direct call.
        const family = try invocations.get(funcs, ctx, layout, n.f, .sized);
        found.clearRetainingCapacity();
        const Request = struct { caller: usize, pc: usize, index: Product.Indexed };
        var matched: std.AutoHashMapUnmanaged(Request, void) = .empty;
        defer matched.deinit(a);
        var choices: std.ArrayList(Product.Indexed) = .empty;
        defer choices.deinit(a);
        rows: for (family.paths, 0..) |call, i| {
            if (!family.reaches(i, n.block)) continue;
            const row = family.bind(ctx, i);
            choices.clearRetainingCapacity();
            try Product.indexed(a, funcs, row, n, &choices);
            if (reverse) {
                if (try Reverse.prove(a, funcs, row, n)) |span| try choices.append(a, span);
            }
            for (choices.items) |index| {
                // Only the consumer uses the scoped facts. The outer
                // proof below checks all parents of this direct call.
                const key = Request{ .caller = call.caller, .pc = call.pc, .index = index };
                if (matched.contains(key)) continue :rows;
                const saved = found.items.len;
                if (try callers(a, funcs, ctx, layout, replaces, memory, @intCast(v), view.anchor, n.f, index, call, found)) {
                    try matched.put(a, key, {});
                    continue :rows;
                }
                found.shrinkRetainingCapacity(saved);
            }
            continue :views;
        }
        if (found.items.len != 0) return true;
    }
    return false;
}
