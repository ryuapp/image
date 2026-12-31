//! A checked interior pointer can have a shorter lifetime than its
//! parent. Require an actual, dominating reservation of this SSA value.
//! Never use the reservation to infer the existence of a backing object.
const std = @import("std");
const IR = @import("stack_ir.zig");
const Report = @import("proof_report.zig");
const SSA = @import("ssa_ir.zig");
const Context = @import("inference.zig").Context;
const Returned = @import("proof_return_flow.zig").Returned;

fn displacement(code: []const IR.Inst, id: u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const ins = code[id - 1];
    if (ins.op != 65 or ins.arg == 0 or ins.returnsRelocation() or ins.relative != null) return null;
    return ins.arg;
}

pub fn origin(a: std.mem.Allocator, r: *const Report.Report, ctx: Context, site: *const Report.Site, f: usize, pc: usize, code: []const IR.Inst, input: SSA.BlockValue, escaped: []const bool, returned: ?Returned) !?u32 {
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return null;
    const cfg = fx.graph orelse return null;
    const facts = (ctx.relative orelse return null)[f];
    const object = r.static_objects[site.static_extent orelse return null];
    if (site.width_max == 0 or !site.live_allocation or site.imported_memory or object.memory != site.memory) return null;
    if (input.id == 0 or input.id >= escaped.len or escaped[input.id]) return null;
    var fuel: usize = 96;
    const source = try s.uniqueSource(a, cfg, input, &fuel) orelse return null;
    if (source.id == 0 or source.id > code.len or escaped[source.id]) return null;
    if ((returned orelse return null).contains(.{ .function = @intCast(f), .id = source.id })) return null;
    const start = source.id - 1;
    if (code[start].op != 106 or start >= pc) return null;
    const operands = s.uses[start];
    const delta = displacement(code, operands.y) orelse displacement(code, operands.x) orelse return null;
    // The child begins strictly inside the same object. A wrapped
    // addition would have a result smaller than the displacement.
    if (@as(u64, object.base) + delta > site.address_min) return null;
    const end = @as(u64, site.offset) + site.width_max;
    if (@as(u64, site.address_max) + end > @as(u64, object.base) + object.bytes) return null;
    // A fresh computation of the same numeric address isn't the same
    // reference. Both uses must receive the very same block argument.
    var i = pc;
    while (i > cfg.blocks[input.block].start) {
        i -= 1;
        const op = code[i];
        if (op.op != 16) continue;
        const effect = ctx.effects[op.arg];
        if (effect.kind != .range or effect.mem != site.memory) continue;
        const args = s.uses[i].args;
        if (args.len != 2 or args[0] != input.id or args[1] == 0 or args[1] >= facts.len) continue;
        const bytes = facts[args[1]];
        if (bytes.low <= bytes.high and bytes.low >= end) return start;
    }
    return null;
}
