//! A flexible member of a fixed header begins at its end. It owns no
//! bytes until a checked reservation succeeds for that specific member.
const std = @import("std");
const Address = @import("ssa_address.zig");
const Inst = @import("stack_ir.zig").Inst;
const Inference = @import("inference.zig");
const Report = @import("proof_report.zig");
const max = std.math.maxInt(u32);

pub const Witness = struct {
    prefix: u32,
    function_index: u32,
    instruction_index: u32,
    request: u32,
    max_spare: u32,
    root_instruction: u32,
};

// A constant difference in the word ring only represents spare capacity
// when demand + difference cannot carry. Substitute *all* operands on
// the same edge so a join cannot pair one path's size with another's write.
fn spare(ctx: Inference.Context, code: []const Inst, f: usize, pc: usize, ptr: u32, base: u32, request: u32, demand: u64) ?u32 {
    if (demand > max) return null;
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    var diff = Address.init(code, s, request, base) catch return null;
    diff.add(code, s, ptr, max) catch return null;
    diff.add(code, s, s.uses[pc].z, max) catch return null;
    if (diff.len == 0) return if (diff.bias <= max - demand) diff.bias else null;

    var paths: Address.Trace(1) = .{};
    paths.start(g.block_at[pc], .{diff});
    var fuel: usize = 512;
    var high: ?u32 = null;
    while (paths.next(code, s, g, &fuel) catch return null) |entry| {
        if (entry[0].len != 0 or entry[0].bias > max - demand) return null;
        high = @max(high orelse 0, entry[0].bias);
    }
    return high;
}

fn prefix(code: []const Inst, id: u32, pc: usize) ?u32 {
    if (id == 0 or id > pc or code[id - 1].op != 65) return null;
    return code[id - 1].tail_of;
}

pub fn prove(ctx: Inference.Context, code: []const Inst, objects: []const Report.StaticObject, replaces: []const u64, site: *const Report.Site, f: usize, pc: usize, ptr: u32) ?Witness {
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const g = fx.graph.?;
    const start = g.blocks[g.block_at[pc]].start;
    if (ptr <= start or ptr > pc) return null;
    const origin = if (code[ptr - 1].op == 106) blk: {
        const add = s.uses[ptr - 1];
        break :blk if (prefix(code, add.x, pc) != null) add.x else add.y;
    } else ptr;
    const root = prefix(code, origin, pc) orelse return null;
    const obj = objects[root];
    const base = std.math.add(u32, obj.base, obj.bytes) catch return null;
    if (obj.memory != site.memory or site.address_min < base or site.address_max < site.address_min) return null;
    const demand = @as(u64, site.address_max - base) + site.width_max;
    const mask = Inference.bit(site.memory);
    var pos = pc;
    while (pos > start) {
        pos -= 1;
        const op = code[pos];
        if (op.op == 36 and ctx.cursors[op.arg] & mask != 0) return null;
        if (op.op != 16) continue;
        const effect = ctx.effects[op.arg];
        if (effect.rewinds & mask != 0) return null;
        if (effect.changes != 0) for (ctx.cursors, 0..) |memories, cursor| {
            if (memories & mask != 0 and effect.changes & Inference.globalBit(@intCast(cursor)) != 0) return null;
        };
        if (replaces[op.arg] & mask == 0) continue;
        if (effect.kind != .range or effect.mem != site.memory or effect.changes != 0) return null;
        // The typed reference used by the transfer must be issued
        // inside this reservation's lifetime.
        if (origin <= pos + 1) return null;
        const reservation = s.uses[pos];
        if (prefix(code, reservation.x, pos) != root or reservation.y == 0) return null;
        return .{
            .prefix = root,
            .root_instruction = origin - 1,
            .function_index = @intCast(f),
            .instruction_index = @intCast(pos),
            .request = reservation.y,
            .max_spare = spare(ctx, code, f, pc, ptr, base, reservation.y, demand) orelse return null,
        };
    }
    return null;
}
