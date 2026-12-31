//! Compare the complete end of a memory access against a flexible
//! reservation. SSA terms may cancel modulo 2^32 only after bounding
//! the mathematical displacement, width and spare capacity.
const std = @import("std");
const Context = @import("inference.zig").Context;
const Site = @import("proof_report.zig").Site;
const Address = @import("ssa_address.zig");
const Need = @import("proof_cursor.zig").Need;
const Dynamic = @import("proof_dynamic.zig");
const Inst = @import("stack_ir.zig").Inst;
const End = @This();

base: u32,
form: Address,
high: u32,
snapshot: Dynamic.Use,

pub fn fromAccess(ctx: Context, code: []const Inst, site: *const Site, use: Need) ?End {
    return fromRange(ctx, code, site, use, null);
}

// A borrowed slice is charged at its complete length in the caller.
// No part of the consumer's offset is added a second time.
pub fn fromRange(ctx: Context, code: []const Inst, site: *const Site, use: Need, length: ?u32) ?End {
    const pc = use.until orelse return null;
    const fx = ctx.effects[use.f];
    const s = fx.ssa.?;
    const begin = fx.graph.?.blocks[use.block].start;
    if (use.id <= begin or use.id > pc) return null;
    const snapshot = Dynamic.Use{ .code = code, .start = begin, .pc = pc };
    var high = std.math.add(u32, site.offset, site.width_max) catch return null;
    var end = Address{ .bias = high };
    if (length) |count| {
        if (count == 0 or count >= ctx.relative.?[use.f].len) return null;
        const bounds = ctx.relative.?[use.f][count];
        if (bounds.low > bounds.high) return null;
        high = bounds.high;
        end = Address.init(code, s, count, 0) catch return null;
    } else if (@import("proof_invocations.zig").isTransfer(code[pc].op)) {
        const width = Dynamic.original(ctx, code, use, s.uses[pc].z);
        if (width == 0) return null;
        end = Address.init(code, s, width, site.offset) catch return null;
    }
    var base = use.id;
    while (true) {
        if (code[base - 1].op == 16) {
            const u = s.uses[base - 1];
            const summary = u.call_address orelse return null;
            const parent = s.returnedBase(code, base) orelse return null;
            if (parent <= begin or parent >= base) return null;
            // The call summary is an equality modulo 2^32. Charge the
            // entire displacement in mathematical bytes as well. The
            // caller still validates the lifetime across this call.
            const form = summary.result;
            high = std.math.add(u32, high, form.bias) catch return null;
            end.bias +%= form.bias;
            for (form.terms[0..form.len]) |term| {
                if (term.scale == 1) continue;
                const slot = term.id -% summary.first;
                if (slot >= u.args.len) return null;
                const arg = u.args[slot];
                if (arg == 0 or arg == parent) return null;
                const bounds = ctx.relative.?[use.f][arg];
                if (bounds.low > bounds.high) return null;
                const limit = snapshot.upper(ctx, use.f, arg, bounds.high);
                const bytes = std.math.mul(u32, limit, term.scale) catch return null;
                high = std.math.add(u32, high, bytes) catch return null;
                end.add(code, s, arg, term.scale) catch return null;
            }
            base = parent;
            continue;
        }
        if (code[base - 1].op != 106) break;
        const args = s.uses[base - 1];
        const right = args.y > begin and args.y < base and code[args.y - 1].op == 35;
        const offset = if (right) args.x else args.y;
        const next = if (right) args.y else args.x;
        if (next <= begin or next >= base or offset == 0) return null;
        const bounds = ctx.relative.?[use.f][offset];
        if (bounds.low > bounds.high) return null;
        // Only the same SSA value can inherit the postcondition of a call.
        const limit = snapshot.upper(ctx, use.f, offset, bounds.high);
        high = std.math.add(u32, high, limit) catch return null;
        end.add(code, s, offset, 1) catch return null;
        base = next;
    }
    if (code[base - 1].op != 35 or code[base - 1].aux != 0) return null;
    return .{ .base = base, .form = end, .high = high, .snapshot = snapshot };
}

// A constructor reserves a tail independent of the fixed prefix. A
// reservation starting directly at the base has no additional prefix.
// Both sides must be expressed in the reservation's SSA block.
pub fn fits(end: End, ctx: Context, f: usize, local: bool, demand: Address, request: Address, prefix: u32) bool {
    var spare = request;
    spare.bias -%= demand.bias;
    for (demand.terms[0..demand.len]) |t| spare.insert(t.id, 0 -% t.scale) catch return false;
    const use: ?Dynamic.Use = if (local) end.snapshot else null;
    if (use) |at| spare = at.snapshots(ctx, spare) orelse return false;
    if (Dynamic.boundedSpare(ctx, f, spare, end.high, use)) return true;
    if (prefix == 0) return false;
    spare.bias +%= prefix;
    return Dynamic.boundedSpare(ctx, f, spare, end.high, use);
}
