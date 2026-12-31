//! Preimages of a side-effect-free integer function used as a branch.
//! Interpret the body with fresh independent parameters. Keep only
//! numeric consequences of each outcome, never identities, storage
//! facts, or values read from a particular invocation.
const std = @import("std");
const proof = @import("proof.zig");
const Context = @import("inference.zig").Context;
const A = std.mem.Allocator;

pub const Limit = struct {
    argument: u32,
    taken: bool,
    low: u32,
    high: u32,
};

pub fn infer(a: A, tmp: A, ctx: Context, target: usize) ![]const Limit {
    const expr = ctx.effects[target].expression orelse return &.{};
    if (expr.reads_mutable or expr.params == 0) return &.{};
    var limits: std.ArrayList(Limit) = .empty;
    for ([_]bool{ false, true }) |taken| {
        var report = proof.Report{ .a = tmp, .collecting = true, .use_prior = false };
        var state = try proof.State.init(&report, "", expr.params, expr.params);
        for (state.locals) |*v| v.* = try state.symbolic(.{});
        const result = try expr.eval(&state, ctx, state.locals);
        if (result.expr == null or result.hi == 0 or result.lo != 0) continue;
        try state.assume(result, taken);
        for (state.locals, 0..) |v, slot| {
            const bound = state.refine(v);
            if (bound.lo > bound.hi or (bound.lo == 0 and bound.hi == std.math.maxInt(u32))) continue;
            try limits.append(tmp, .{ .argument = @intCast(slot), .taken = taken, .low = bound.lo, .high = bound.hi });
        }
    }
    return a.dupe(Limit, limits.items);
}

test "pure summaries distinguish argument positions and outcomes and exclude mutable reads" {
    const fx = @import("inference_effects.zig");
    const Inst = @import("stack_ir.zig").Inst;
    const code = [_]Inst{
        .{ .op = 32, .arg = 1, .take = 0, .give = 1, .start = 0 },
        .{ .op = 65, .arg = 19, .take = 0, .give = 1, .start = 1 },
        .{ .op = 73, .take = 2, .give = 1, .start = 2 },
    };
    var effects = [_]fx.Effect{.{
        .expression = fx.Expression.recognize(&code, 2, &.{ 0x7f, 0x7f }, &.{}).?,
    }};
    const ctx = Context{
        .segments = &.{},
        .cases = .{},
        .aliases = &.{},
        .initial = &.{},
        .effects = &effects,
        .globals = &.{},
        .cursors = &.{},
        .old = &.{},
    };
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = std.testing.allocator;
    const limits = try infer(a, tmp.allocator(), ctx, 0);
    defer a.free(limits);
    try std.testing.expectEqualSlices(Limit, &.{
        .{ .argument = 1, .taken = false, .low = 19, .high = std.math.maxInt(u32) },
        .{ .argument = 1, .taken = true, .low = 0, .high = 18 },
    }, limits);
    effects[0].expression.?.reads_mutable = true;
    try std.testing.expectEqual(0, (try infer(a, tmp.allocator(), ctx, 0)).len);
}
