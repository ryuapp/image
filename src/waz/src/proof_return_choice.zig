//! Infer (object, maximum length) alternatives for a transfer whose
//! destination or source was selected by a helper. Keep the length bound
//! on its own return arm until every arm has been checked.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Context = @import("inference.zig").Context;
const Report = @import("proof_report.zig");
const original = @import("proof_dynamic.zig").original;
const Transfers = @import("proof_invocations.zig");
const Choice = @This();

objects: [64]u32 = undefined,
len: usize = 0,
max: u32 = 0,
end: u64 = 0,

const Selector = struct {
    code: []const Inst,
    s: SSA,
    args: []const u32,
    length: u32,
    objects: []const Report.StaticObject,
    site: *const Report.Site,
    budget: usize = 512,

    // A true bitwise AND implies both arguments are nonzero. A false
    // OR implies both are zero. Other polarities do not split this way.
    fn limit(q: *Selector, id: u32, yes: bool, cap: u32, depth: u32) u32 {
        if (depth == 0 or q.budget == 0 or id == 0 or id > q.code.len) return cap;
        q.budget -= 1;
        const u = q.s.uses[id - 1];
        const op = q.code[id - 1].op;
        if (op == 69) return q.limit(u.x, !yes, cap, depth - 1);
        if ((op == 113 and yes) or (op == 114 and !yes))
            return q.limit(u.y, yes, q.limit(u.x, yes, cap, depth - 1), depth - 1);
        const cmp = @import("proof.zig").Guard.comparison(op, yes) orelse return cap;
        for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }, 0..) |v, k, side| {
            if (!cmp.equal and cmp.reverse != (side == 1)) continue;
            const param = q.s.parameter(v) orelse continue;
            const slot = param - q.s.phi_start;
            if (slot >= q.args.len or q.args[slot] != q.length) continue;
            if (k == 0 or k > q.code.len or q.code[k - 1].op != 65) continue;
            return @min(cap, q.code[k - 1].arg -| cmp.step);
        }
        return cap;
    }

    fn visit(q: *Selector, out: *Choice, value: u32, cap: u32, depth: u32) bool {
        if (depth == 0 or q.budget == 0) return false;
        q.budget -= 1;
        const id = q.s.copyRoot(value) orelse return false;
        if (id > q.code.len) return false;
        const ins = q.code[id - 1];
        if (ins.op == 27) {
            const u = q.s.uses[id - 1];
            return q.visit(out, u.x, q.limit(u.z, true, cap, 12), depth - 1) and
                q.visit(out, u.y, q.limit(u.z, false, cap, 12), depth - 1);
        }
        if (ins.op != 65) return false;
        // A sentinel is excluded only by the independent address fact
        // at the transfer. Zero and negative values have no special role.
        if (ins.arg < q.site.address_min or ins.arg > q.site.address_max) return true;
        const object = ins.object orelse return false;
        var arm = q.site.*;
        arm.address_min = ins.arg;
        arm.address_max = ins.arg;
        arm.width_max = cap;
        arm.end_bound = null;
        if (!q.objects[object].covers(arm, 0)) return false;
        if (std.mem.indexOfScalar(u32, out.objects[0..out.len], object) == null) {
            if (out.len == out.objects.len) return false;
            out.objects[out.len] = object;
            out.len += 1;
        }
        out.max = @max(out.max, cap);
        out.end = @max(out.end, arm.endMax());
        return true;
    }
};

const Binding = struct {
    ptr: SSA.Definition,
    length: u32,
    bounds: Report.AnchorRange,
};

pub fn bind(funcs: anytype, ctx: Context, site: *const Report.Site, f: usize, pc: usize, ptr: u32) ?Binding {
    const code = funcs[f].lowered.?.code.items;
    if (site.offset != 0 or !Transfers.isTransfer(code[pc].op)) return null;
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return null;
    const cfg = fx.graph orelse return null;
    var block = cfg.block_at[pc];
    var address = ptr;
    var length = s.uses[pc].z;
    var bounds = Report.AnchorRange{ .low = 0, .high = site.width_max };
    // Walk the pair together. Never bind a length from a different
    // invocation or a different loop iteration to the pointer.
    for (0..16) |_| {
        const use = @import("proof_cursor.zig").Need{ .f = f, .block = block, .id = address, .end = 0 };
        address = original(ctx, code, use, address);
        length = original(ctx, code, use, length);
        if (address == 0 or length == 0) return null;
        if (address < s.phi_start) break;
        const edge = @import("proof_choice.zig").predecessor(cfg, block) orelse return null;
        address = s.edgeValue(cfg, edge, address) orelse return null;
        length = s.edgeValue(cfg, edge, length) orelse return null;
        if (ctx.relative) |facts| {
            const range = @import("proof_ranges.zig").edgeInterval(code, s, cfg, edge, length, facts[f]);
            bounds.low = @max(bounds.low, range.low);
            bounds.high = @min(bounds.high, range.high);
            if (bounds.low > bounds.high) return null;
        }
        block = edge.from;
    } else return null;
    const def = s.definition(code, address) orelse return null;
    const call = code[def.pc];
    if (call.op != 16 or cfg.block_at[def.pc] != block) return null;
    return .{ .ptr = def, .length = length, .bounds = bounds };
}

pub fn infer(funcs: anytype, ctx: Context, objects: []const Report.StaticObject, site: *const Report.Site, f: usize, pc: usize, ptr: u32) ?Choice {
    const pair = bind(funcs, ctx, site, f, pc, ptr) orelse return null;
    const def = pair.ptr;
    const length = pair.length;
    const s = ctx.effects[f].ssa.?;
    const call = funcs[f].lowered.?.code.items[def.pc];
    const target = ctx.effects[call.arg];
    const g = target.graph orelse return null;
    const body = target.ssa orelse return null;
    if (g.cyclic or g.blocks[0].incoming.len != 0) return null;
    var q = Selector{ .code = funcs[call.arg].lowered.?.code.items, .s = body, .args = s.uses[def.pc].args, .length = length, .objects = objects, .site = site };
    var out = Choice{};
    for (g.blocks[g.blocks.len - 1].incoming) |k| {
        const e = g.edges[k];
        if (!g.blocks[e.from].reachable) continue;
        const id = body.returnValue(e, call.give, def.index) orelse return null;
        if (!q.visit(&out, id, site.width_max, 16)) return null;
    }
    return if (out.len != 0 and out.max > 0) out else null;
}

// memory.copy consumes one length even when the operands come from
// different memories. A bound supplied by either end applies to both.
pub fn share(ctx: Context, funcs: anytype, f: usize, pc: usize, operands: []Report.Site) void {
    if (ctx.effects[f].ssa == null) return;
    var cap = Transfers.transferEnd(funcs, ctx, f, pc, &operands[0], operands[0].width_max);
    for (operands) |site| {
        if (site.offset != 0 or site.exact_bulk) return;
        cap = @min(cap, site.width_max);
        if (site.end_bound) |end| cap = @intCast(@min(cap, end -| site.address_min));
    }
    if (cap == 0) return;
    for (operands) |*site| {
        site.width_max = cap;
        const end = @as(u64, site.address_max) + cap;
        if (site.end_bound) |old| site.end_bound = @min(old, end);
    }
}
