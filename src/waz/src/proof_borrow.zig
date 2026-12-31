//! Last uses in the activation lending an address to another function.
//! The backwards owner walk supplies the complete set of source values.
//! Never infer an owner's lifetime from the callee's instruction numbers.
const std = @import("std");
const A = std.mem.Allocator;
const Flow = @import("proof_return_flow.zig");
const Liveness = @import("proof_liveness.zig");
const Context = @import("inference.zig").Context;

pub const Borrow = struct {
    function_index: u32,
    root_instruction: u32,
    root_result: u32 = 0,
    lifetime: Liveness.Lifetime,
};

pub const Roots = std.array_hash_map.Auto(Flow.Value, void);

// If the caller discards a result, a use can still occur inside its
// producer. Verify that the access is in the call subtree and retain the
// entire invocation through the drop. Never shorten other receivers.
fn discarded(scratch: A, output: A, calls: []const []const u32, target: usize, code: []const @import("stack_ir.zig").Inst, pc: u32, lane: u32, budget: *usize) !?Liveness.Lifetime {
    const op = code[pc];
    if (op.op != 16 or lane >= op.give) return null;
    const drops = op.give - lane;
    if (drops > code.len - pc - 1 or drops > budget.*) return null;
    budget.* -= drops;
    for (code[pc + 1 ..][0..drops]) |next| if (next.op != 26) return null;
    var pending: std.array_hash_map.Auto(u32, void) = .empty;
    defer pending.deinit(scratch);
    try pending.put(scratch, op.arg, {});
    var i: usize = 0;
    while (i < pending.count()) : (i += 1) {
        const f = pending.keys()[i];
        if (f == target) return .{
            .ranges = try output.dupe(Liveness.Range, &.{.{ .start = pc, .end = pc + 1 + drops }}),
            .calls = try output.dupe(u32, &.{op.arg}),
        };
        if (calls[f].len > budget.*) return null;
        budget.* -= calls[f].len;
        for (calls[f]) |callee| try pending.put(scratch, callee, {});
    }
    return null;
}

pub const Cache = struct {
    memo: std.AutoHashMapUnmanaged(Flow.Value, ?Liveness.Lifetime) = .empty,
    budget: usize = 4_000_000,

    pub fn infer(cache: *Cache, scratch: A, output: A, funcs: anytype, ctx: Context, owners: []const u32, roots: []const Flow.Value, confined: *const Roots, returns: ?Flow, calls: []const []const u32, target: usize) ![]const Borrow {
        const flow = returns orelse return &.{};
        if (owners.len == 0 or roots.len == 0) return &.{};
        // One function may create several independent values for the same
        // callee. Keep all of them, including alternatives on different edges.
        var loans: std.ArrayList(Borrow) = .empty;
        defer loans.deinit(scratch);
        for (roots) |root| {
            const f = root.function;
            if (root.id == 0 or f >= funcs.len) return &.{};
            // Edge exclusion belongs to one access, never to the cached
            // lifetime. Keep the latter conservative over every path.
            if (flow.returned.contains(root) and !confined.contains(root)) return &.{};
            if (std.mem.indexOfScalar(u32, owners, f) == null) return &.{};
            const fx = ctx.effects[f];
            const code = funcs[f].lowered.?.code.items;
            const def = fx.ssa.?.definition(code, root.id) orelse return &.{};
            const entry = try cache.memo.getOrPut(scratch, root);
            if (!entry.found_existing) {
                entry.value_ptr.* = try Liveness.traceValue(scratch, output, fx.graph.?, fx.ssa.?, code, root.id, null, flow, &cache.budget);
            }
            // Reachability depends on the access, not just the SSA root.
            const lifetime = entry.value_ptr.* orelse
                try discarded(scratch, output, calls, target, code, def.pc, def.index, &cache.budget) orelse return &.{};
            try loans.append(scratch, .{ .function_index = f, .root_instruction = def.pc, .root_result = def.index, .lifetime = lifetime });
        }
        for (owners) |f| {
            for (roots) |root| {
                if (f == root.function) break;
            } else return &.{};
        }
        return output.dupe(Borrow, loans.items);
    }
};
