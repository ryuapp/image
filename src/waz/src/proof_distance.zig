//! An address minus the same relocation can produce a scalar distance.
//! Follow the base through every incoming edge. Keep the dependencies
//! of each displacement, including values added on a loop backedge.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const CFG = @import("flow_ir.zig");
const Object = @import("proof_report.zig").StaticObject;

const A = std.mem.Allocator;
const Context = @import("inference.zig").Context;
const Flow = @import("proof_return_flow.zig");
const Values = std.array_hash_map.Auto(SSA.BlockValue, void);

pub fn inputs(a: A, funcs: anytype, ctx: Context, f: usize, objects: []const Object, root: SSA.BlockValue) !?[]const SSA.BlockValue {
    const facts = (ctx.relative orelse return null)[f];
    const code = funcs[f].lowered.?.code.items;
    const s = ctx.effects[f].ssa orelse return null;
    const g = ctx.effects[f].graph orelse return null;
    if (root.id == 0 or root.id > code.len or code[root.id - 1].op != 107) return null;
    if (g.block_at[root.id - 1] != root.block) return null;
    const diff = s.uses[root.id - 1];
    var fuel: usize = 8192;
    if (diff.x == 0 or diff.y == 0) return null;
    const rhs = try s.uniqueSource(a, g, .{ .block = root.block, .id = diff.y }, &fuel) orelse return null;
    // A formal value is fixed for this activation, even inside cycles.
    // If each path adds displacements to exactly that SSA value, subtracting
    // it cancels the base modulo 2^32. The displacements still escape.
    const formal = rhs.block == 0 and g.blocks[0].incoming.len == 0 and
        rhs.id >= s.phi_start and rhs.id - s.phi_start < funcs[f].params.len;
    const relocation: ?u32 = if (formal) null else blk: {
        if (rhs.id == 0 or rhs.id > code.len) return null;
        const sub = code[rhs.id - 1];
        if (sub.op != 65 or sub.arg == 0) return null;
        const key = sub.object orelse return null;
        const obj = objects[key];
        // A folded relocation can include a fixed adjustment. Keep only
        // nonnegative distances strictly below the storage they describe.
        const span = facts[diff.x];
        if (sub.arg > obj.base or obj.base - sub.arg > obj.bytes) return null;
        if (span.low > span.high or span.low < obj.base or span.high - obj.base > obj.bytes or span.high - sub.arg >= obj.base) return null;
        break :blk key;
    };

    var pending: Values = .empty;
    defer pending.deinit(a);
    var terms: std.ArrayList(SSA.BlockValue) = .empty;
    defer terms.deinit(a);
    try pending.put(a, .{ .block = root.block, .id = diff.x }, {});
    var cursor: usize = 0;
    var anchored = false;
    while (cursor < pending.count()) : (cursor += 1) {
        if (fuel == 0) return null;
        fuel -= 1;
        const node = pending.keys()[cursor];
        if (node.id == 0) return null;
        if (formal and node.block == 0 and node.id == rhs.id) {
            anchored = true;
            continue;
        }
        if (node.id >= s.phi_start) {
            if (!try incoming(a, &pending, s, g, node, &fuel)) return null;
            continue;
        }
        const def = s.definition(code, node.id) orelse return null;
        if (g.block_at[def.pc] != node.block) return null;
        const ins = code[def.pc];
        const u = s.uses[def.pc];
        switch (ins.op) {
            16 => {
                if (u.args.len != funcs[ins.arg].params.len or u.args.len > fuel) return null;
                fuel -= u.args.len;
                const offsets = try a.alloc(bool, u.args.len);
                defer a.free(offsets);
                @memset(offsets, false);
                const base = try cursorParameter(a, funcs[ins.arg], ctx.effects[ins.arg], def.index, offsets, &fuel) orelse return null;
                try pending.put(a, .{ .block = node.block, .id = u.args[base] }, {});
                for (u.args, offsets) |arg, used| {
                    if (arg == 0) return null;
                    if (used) try terms.append(a, .{ .block = node.block, .id = arg });
                }
            },
            65 => {
                const key = relocation orelse return null;
                const obj = objects[key];
                if (ins.object != key or ins.arg < obj.base or ins.arg - obj.base > obj.bytes) return null;
                anchored = true;
            },
            27 => {
                try pending.put(a, .{ .block = node.block, .id = u.x }, {});
                try pending.put(a, .{ .block = node.block, .id = u.y }, {});
            },
            106, 107 => {
                if (u.y == 0) return null;
                try pending.put(a, .{ .block = node.block, .id = u.x }, {});
                try terms.append(a, .{ .block = node.block, .id = u.y });
            },
            else => return null,
        }
    }
    if (!anchored) return null;
    return try terms.toOwnedSlice(a);
}

fn incoming(a: A, pending: *Values, s: SSA, g: CFG, node: SSA.BlockValue, fuel: *usize) !bool {
    if (node.block == 0) return false;
    var seen = false;
    for (g.blocks[node.block].incoming) |k| {
        const e = g.edges[k];
        if (!g.blocks[e.from].reachable) continue;
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        const prev = s.edgeValue(g, e, node.id) orelse return false;
        try pending.put(a, .{ .block = e.from, .id = prev }, {});
        seen = true;
    }
    return seen;
}

// A helper may advance the cursor by a varying amount on each path.
// Require exactly one common formal base on every normal exit. Check
// the displacement graph separately, including loop-carried values:
// e.g. p + (p & mask) is not a translation independent of p.
fn cursorParameter(a: A, callee: anytype, fx: anytype, lane: u32, used: []bool, fuel: *usize) !?u32 {
    const g = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const code = callee.lowered.?.code.items;
    var heads: Values = .empty;
    defer heads.deinit(a);
    var offsets: Values = .empty;
    defer offsets.deinit(a);
    for (g.blocks[g.blocks.len - 1].incoming) |k| {
        const e = g.edges[k];
        if (!g.blocks[e.from].reachable) continue;
        if (fuel.* == 0) return null;
        fuel.* -= 1;
        const id = s.returnValue(e, callee.results.len, lane) orelse return null;
        try heads.put(a, .{ .block = e.from, .id = id }, {});
    }
    var base: ?u32 = null;
    for ([_]*Values{ &heads, &offsets }) |pending| {
        var index: usize = 0;
        while (index < pending.count()) : (index += 1) {
            if (fuel.* == 0) return null;
            fuel.* -= 1;
            const v = pending.keys()[index];
            if (v.id == 0) return null;
            if (v.id >= s.phi_start) {
                if (v.block == 0) {
                    const slot = v.id - s.phi_start;
                    if (slot >= callee.params.len or g.blocks[0].incoming.len != 0) return null;
                    if (pending == &heads) {
                        if (base != null and base != slot) return null;
                        base = slot;
                    } else {
                        if (slot == base) return null;
                        used[slot] = true;
                    }
                } else if (!try incoming(a, pending, s, g, v, fuel)) return null;
                continue;
            }
            const def = s.definition(code, v.id) orelse return null;
            if (g.block_at[def.pc] != v.block) return null;
            const op = code[def.pc].op;
            const use = s.uses[def.pc];
            if (pending == &heads) {
                if (op != 106 and op != 107 and op != 27) return null;
                try heads.put(a, .{ .block = v.block, .id = use.x }, {});
                const rhs = if (op == 27) &heads else &offsets;
                try rhs.put(a, .{ .block = v.block, .id = use.y }, {});
            } else {
                // As in the return analysis, a load consumes its address.
                // For a nested call, conservatively include every operand.
                const args = [_]u32{ use.x, use.y };
                const deps: []const u32 = switch (op) {
                    16 => use.args,
                    35, 63, 65...68 => &.{},
                    else => blk: {
                        const n = Flow.inputs(code[def.pc]);
                        if (n == 0 and @import("opcode.zig").memoryAlignment(op) == null) return null;
                        break :blk args[0..n];
                    },
                };
                if (deps.len > fuel.*) return null;
                fuel.* -= deps.len;
                for (deps) |arg| try offsets.put(a, .{ .block = v.block, .id = arg }, {});
            }
        }
    }
    return base;
}
