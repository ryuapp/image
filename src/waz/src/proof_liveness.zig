//! Last uses of an already nonescaping address. A local name is not a
//! lifetime: SSA renames each assignment, and only live block arguments
//! can carry the old value across an edge. Keep all paths at joins.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const opcode = @import("opcode.zig");
const ReturnFlow = @import("proof_return_flow.zig");
const A = std.mem.Allocator;

pub const Range = struct { start: u32, end: u32 };
pub const Lifetime = struct {
    ranges: []const Range,
    calls: []const u32,
    // Specific to a local use. A loan to a descendant has no local use.
    no_live_backedge: bool = false,
};

pub fn apart(left: []const Range, right: []const Range) bool {
    if (left.len == 0 or right.len == 0) return false;
    var i: usize = 0;
    var j: usize = 0;
    while (i < left.len and j < right.len) {
        if (left[i].end <= right[j].start) {
            i += 1;
        } else if (right[j].end <= left[i].start) {
            j += 1;
        } else return false;
    }
    return true;
}

// This analysis runs only after escape and return analysis. An opaque
// consumer, a missing operand or a budget limit loses the refinement.
// For a borrowed address, the memory operation can be in a descendant.
// Include every call that received the value, even if its result is dropped.
pub fn trace(a: A, output: A, cfg: Graph, s: SSA, code: []const Inst, root: u32, access: ?u32, returns: ?ReturnFlow, budget: *usize) !?Lifetime {
    if (code[root].give != 1) return null;
    return traceValue(a, output, cfg, s, code, root + 1, access, returns, budget);
}

// Tuple components start at the same instruction, but a use of an
// unrelated result must not extend this reference's lifetime.
pub fn traceValue(a: A, output: A, cfg: Graph, s: SSA, code: []const Inst, value: u32, access: ?u32, returns: ?ReturnFlow, budget: *usize) !?Lifetime {
    const def = s.definition(code, value) orelse return null;
    const root = def.pc;
    switch (code[root].op) {
        16, 35, 65, 106 => {},
        else => return null,
    }
    const derived = try a.alloc(bool, s.size);
    defer a.free(derived);
    @memset(derived, false);
    derived[value] = true;
    const spans = try a.alloc(Range, cfg.blocks.len);
    defer a.free(spans);
    @memset(spans, .{ .start = std.math.maxInt(u32), .end = 0 });
    var work: std.ArrayList(u32) = .empty;
    defer work.deinit(a);
    const first = cfg.block_at[root];
    try work.append(a, first);
    spans[first] = .{ .start = root, .end = root + 1 };
    var witnessed = false;
    const use_block = if (access) |pc| cfg.block_at[pc] else null;
    var no_live_backedge = use_block != null;
    while (work.pop()) |id| {
        const b = cfg.blocks[id];
        const span = &spans[id];
        const cost = 1 + b.end - b.start;
        if (cost > budget.*) return null;
        budget.* -= cost;
        for (b.start..b.end) |pc| {
            const ins = code[pc];
            const u = s.uses[pc];
            if (ins.op == 16) {
                if (u.args.len != ins.take) return null;
                var passed = false;
                for (u.args) |arg| {
                    if (arg == 0) return null;
                    passed = passed or derived[arg];
                }
                if (!passed) continue;
                if (access == null) witnessed = true;
                // The loan covers the call even when no result forwards it.
                // Use the same per-result dependencies as the escape walk.
                if (ins.give > 1 and u.results == 0) return null;
                const base = if (ins.give == 1) pc + 1 else u.results;
                if (returns) |flow| {
                    const results = flow.results[ins.arg];
                    if (results.len != ins.give) return null;
                    for (results, 0..) |result, i| {
                        const slots = result.parameters.items;
                        if (slots.len > budget.*) return null;
                        budget.* -= slots.len;
                        for (slots) |slot| {
                            if (slot >= u.args.len) return null;
                            if (derived[u.args[slot]]) {
                                derived[base + i] = true;
                                break;
                            }
                        }
                    }
                } else if (ins.give != 0) @memset(derived[base..][0..ins.give], true);
            } else {
                if (ins.take > 3) return null;
                const args = [_]u32{ u.x, u.y, u.z };
                if (!derived[u.x] and !derived[u.y] and !derived[u.z]) continue;
                // memory.copy borrows both endpoints. The source of
                // memory.init is a data segment offset, not an address.
                const address_use = switch (ins.op) {
                    opcode.misc + 8, opcode.misc + 11 => derived[u.x],
                    opcode.misc + 10 => derived[u.x] or derived[u.y],
                    else => opcode.memoryAlignment(ins.op) != null and derived[u.x],
                };
                if (if (access) |use| pc == use else address_use) witnessed = true;
                const n = ReturnFlow.inputs(ins);
                if (n != 0) {
                    if (ins.give != 1) return null;
                    for (args[0..n]) |arg| if (derived[arg]) {
                        derived[pc + 1] = true;
                    };
                } else switch (ins.op) {
                    // Local reads and writes already share an SSA id.
                    26, 32...34, 64, opcode.misc + 8, opcode.misc + 10, opcode.misc + 11 => {},
                    // A store to a global is an escape sink. The prior
                    // backwards walk has excluded any root that reaches
                    // it as an address. The forward overapproximation
                    // may still reach it as a scalar distance. Charge
                    // the full use, just like a store to linear memory.
                    36 => if (returns == null) return null,
                    else => if (opcode.memoryAlignment(ins.op) == null) return null,
                }
            }
            span.end = @intCast(pc + 1);
        }
        if (derived[s.blocks[id].condition]) span.end = b.end;
        for (b.outgoing) |edge| {
            const next = cfg.blocks[edge.to];
            if (next.start == code.len) continue;
            const block = s.blocks[edge.to];
            if (block.live.len > budget.*) return null;
            budget.* -= block.live.len;
            var changed = false;
            for (block.live) |slot| {
                const arg = s.argument(cfg, edge, slot);
                if (arg == 0) return null;
                if (!derived[arg]) continue;
                // Any path from the use block back to itself crosses
                // from a block >= use to one <= use. Record even an
                // already marked phi, since a forward edge may have
                // marked it before the latch was visited.
                if (use_block) |use| {
                    if (edge.to <= use and use <= edge.from) no_live_backedge = false;
                }
                span.end = b.end;
                if (!derived[block.first + slot]) {
                    derived[block.first + slot] = true;
                    changed = true;
                }
            }
            if (changed) {
                spans[edge.to].start = next.start;
                try work.append(a, edge.to);
            }
        }
    }
    if (!witnessed) return null;
    var calls: std.array_hash_map.Auto(u32, void) = .empty;
    defer calls.deinit(a);
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(a);
    for (spans) |span| {
        if (span.start >= span.end) continue;
        if (ranges.getLastOrNull()) |last| if (last.end > span.start) return null;
        try ranges.append(a, span);
        for (code[span.start..span.end]) |ins| if (ins.op == 16) {
            try calls.put(a, ins.arg, {});
        };
    }
    return .{
        .ranges = try output.dupe(Range, ranges.items),
        .calls = try output.dupe(u32, calls.keys()),
        .no_live_backedge = no_live_backedge,
    };
}
