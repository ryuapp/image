//! A checked extension returns the exclusive end of one region. It may
//! start the next region, but does not by itself authorize a single byte
//! there. Bind the transfer to the last reservation, then prove adjacency
//! back to a typed origin on every incoming edge.
const std = @import("std");
const Inference = @import("inference.zig");
const Report = @import("proof_report.zig");
const Inst = @import("stack_ir.zig").Inst;
const Dynamic = @import("proof_dynamic.zig");
const Address = @import("ssa_address.zig");
const A = std.mem.Allocator;

const Path = struct {
    block: u32,
    stop: usize,
    address: u32,
    changed: Inference.GlobalMask,
};

// The request may include unused suffix bytes. Compare the two SSA
// expressions at the transfer, before tracing the origin across edges.
// A small modular difference by itself does not rule out a wrapped sum.
fn covers(at: Dynamic.Use, ctx: Inference.Context, f: usize, request: u32, width: u32, maximum: u32) bool {
    const s = ctx.effects[f].ssa.?;
    var spare = Address.init(at.code, s, request, 0) catch return false;
    spare.add(at.code, s, width, std.math.maxInt(u32)) catch return false;
    return Dynamic.fitsSpare(ctx, f, at.snapshots(ctx, spare) orelse return false, maximum);
}

// The reservation may start inside a frame. This recovers the root
// of the reserved slice only. Never grant the gap before it, or use
// a numeric address to identify a base. An extension result must still
// be forwarded exactly; it is not an independent frame origin.
fn anchor(ctx: Inference.Context, code: []const Inst, direct: anytype, f: usize, begin: usize, pc: usize) ?u32 {
    const args = ctx.effects[f].ssa.?.uses[pc];
    const facts = ctx.relative.?[f];
    for ([_]u32{ args.x, args.y }, [_]u32{ args.y, args.x }) |base, offset| {
        if (base <= begin or base > pc or offset == 0 or offset >= facts.len) continue;
        const op = code[base - 1];
        if (op.op != 35 or op.aux != 0 or op.arg >= direct.len or direct[op.arg] == null) continue;
        const x = facts[base];
        const y = facts[offset];
        if (x.low > x.high or y.low > y.high or @as(u64, x.high) + y.high > std.math.maxInt(u32)) continue;
        return base;
    }
    return null;
}

pub fn transfer(a: A, ctx: Inference.Context, code: []const Inst, replaces: []const u64, direct: anytype, f: usize, pc: usize, ptr: u32, site: *const Report.Site) !?Report.FlexExtent {
    const memory = site.memory;
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const cfg = fx.graph.?;
    const block = cfg.block_at[pc];
    const mask = Inference.bit(memory);
    const use = @import("proof_cursor.zig").Need{ .f = f, .block = block, .until = pc, .id = ptr, .end = 0 };
    const address = Dynamic.original(ctx, code, use, ptr);
    const width = Dynamic.original(ctx, code, use, s.uses[pc].z);
    if (address == 0 or width == 0 or mask == 0) return null;
    var fuel: usize = 2048;
    var work: std.array_hash_map.Auto(Path, void) = .empty;
    defer work.deinit(a);
    var owner = pc;
    var changed: Inference.GlobalMask = 0;
    while (owner > cfg.blocks[block].start) {
        owner -= 1;
        const op = code[owner];
        if (op.op == 36) {
            if (ctx.cursors[op.arg] & mask != 0) return null;
            changed |= ctx.aliases[op.arg];
        }
        if (op.op != 16) continue;
        const action = ctx.effects[op.arg];
        if (action.rewinds & mask != 0) return null;
        changed |= action.changes;
        if (replaces[op.arg] & mask == 0) continue;
        if ((action.kind != .range and action.kind != .extend) or action.mem != memory or action.changes != 0) return null;
        const args = s.uses[owner];
        if (!s.sameValue(cfg, block, address, args.x, &fuel)) return null;
        const at = Dynamic.Use{ .code = code, .start = cfg.blocks[block].start, .pc = pc };
        if (!s.sameValue(cfg, block, width, args.y, &fuel) and !covers(at, ctx, f, args.y, width, site.width_max)) return null;
        try work.put(a, .{ .block = block, .stop = owner, .address = args.x, .changed = changed }, {});
        break;
    } else return null;

    var view: ?u32 = null;
    var i: usize = 0;
    paths: while (i < work.count()) : (i += 1) {
        const path = work.keys()[i];
        const b = cfg.blocks[path.block];
        var id = path.address;
        var j = path.stop;
        changed = path.changed;
        while (j > b.start) {
            if (fuel == 0) return null;
            fuel -= 1;
            j -= 1;
            const op = code[j];
            if (op.op == 36) {
                if (ctx.cursors[op.arg] & mask != 0) return null;
                changed |= ctx.aliases[op.arg];
            }
            if (id == j + 1 and op.op == 106) {
                id = anchor(ctx, code, direct, f, b.start, j) orelse return null;
                continue;
            }
            if (id == j + 1 and op.op == 35 and op.aux == 0) {
                if (op.arg >= direct.len or changed & Inference.globalBit(op.arg) != 0) return null;
                const frame = direct[op.arg] orelse return null;
                if (frame.memory != memory or (view != null and view.? != frame.view)) return null;
                view = frame.view;
                continue :paths;
            }
            if (op.op != 16) continue;
            const action = ctx.effects[op.arg];
            if (action.rewinds & mask != 0) return null;
            changed |= action.changes;
            if (replaces[op.arg] & mask == 0) continue;
            // Only the exact endpoint transports a predecessor's origin.
            // Reject arithmetic on it and unrelated intervening placements.
            if (id != j + 1 or action.kind != .extend or action.mem != memory or action.changes != 0) return null;
            id = s.uses[j].x;
        }
        if (path.block == 0) return null;
        var any = false;
        for (b.incoming) |k| {
            const e = cfg.edges[k];
            const pred = cfg.blocks[e.from];
            if (!pred.reachable) continue;
            if (fuel == 0) return null;
            fuel -= 1;
            try work.put(a, .{ .block = e.from, .stop = pred.end, .address = s.edgeValue(cfg, e, id) orelse return null, .changed = changed }, {});
            any = true;
        }
        if (!any) return null;
    }
    return .{ .view = view orelse return null, .constructor = code[owner].arg, .function_index = @intCast(f), .instruction_index = @intCast(owner), .request = s.uses[owner].y };
}
