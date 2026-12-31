//! A predicate belongs to the immutable operands at the branch. A
//! later comparison can select an earlier arm even when it uses a
//! different comparison operator or boundary.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;

pub fn compare(op: u16, a: Value, b: Value) ?bool {
    if (a.lo > a.hi or b.lo > b.hi) return null;
    if (op == 70 or op == 71) {
        if (a.hi < b.lo or b.hi < a.lo) return op == 71;
        if (a.lo == a.hi and b.lo == b.hi) return op == 70;
        return null;
    }
    if (op < 72 or op > 79) return null;
    const signed = op & 1 == 0;
    const left = if (signed) proof.Guard.signedOrder(a) else a;
    const right = if (signed) proof.Guard.signedOrder(b) else b;
    return switch (op) {
        72, 73, 78, 79 => if (left.hi < right.lo) op < 78 else if (left.lo >= right.hi) op >= 78 else null,
        74, 75, 76, 77 => if (left.lo > right.hi) op < 76 else if (left.hi <= right.lo) op >= 76 else null,
        else => unreachable,
    };
}

pub fn project(p: *proof.State, value: *Value) void {
    var fuel: usize = 32;
    var cursor = value.expr;
    while (cursor) |id| {
        const choice = id.choice orelse break;
        const taken = truth(p, choice.condition, &fuel) orelse break;
        const selected = if (taken) choice.yes else choice.no;
        value.intersect(selected.lo, selected.hi);
        cursor = selected.expr;
        if (cursor) |e| {
            const b = p.guardedBounds(e);
            value.intersect(b.lo, b.hi);
        }
    }
}

fn decide(p: *proof.State, e: *const proof.Expr) ?bool {
    var fuel: usize = 32;
    return truth(p, e, &fuel);
}

// Do not infer a bitwise intersection from two nonzero words. Only
// booleans have a guaranteed common bit in that case.
fn truth(p: *proof.State, e: *const proof.Expr, fuel: *usize) ?bool {
    if (fuel.* == 0) return null;
    fuel.* -= 1;
    const bound = p.guardedBounds(e);
    if (bound.lo > bound.hi) return null;
    if (bound.lo != 0) return true;
    if (bound.hi == 0) return false;
    const x = e.a orelse return null;
    if (e.op == 69) return !(truth(p, x, fuel) orelse return null);
    const y = e.b orelse return null;
    switch (e.op) {
        70...79 => return compare(e.op, p.guardedBounds(x), p.guardedBounds(y)),
        113, 114 => {
            const left = truth(p, x, fuel);
            const right = truth(p, y, fuel);
            if (e.op == 113) {
                if (left == false or right == false) return false;
                if (left == true and right == true and x.hi <= 1 and y.hi <= 1) return true;
            } else {
                if (left == true or right == true) return true;
                if (left == false and right == false) return false;
            }
            return null;
        },
        else => return null,
    }
}

test "later guards narrow choices over the original selector only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "merge", 2, 2);
    const x = try p.get(0);
    const y = try p.get(1);
    const short = try p.literal(7);
    const long = try p.literal(91);
    const lesser = try p.binary(73, x, try p.literal(12));
    const alternative = try p.binary(70, x, try p.literal(30));
    const nested = try p.select(long, try p.select(short, long, lesser), alternative);
    try p.assume(try p.binary(70, y, try p.literal(2)), true);
    try std.testing.expectEqual(long.hi, p.refine(nested).hi);
    p.locals[0] = .{};
    try p.assume(try p.binary(70, try p.get(0), try p.literal(2)), true);
    try std.testing.expectEqual(long.hi, p.refine(nested).hi);
    try p.assume(try p.binary(77, x, try p.literal(10)), true);
    try std.testing.expectEqual(short.hi, p.refine(nested).hi);
}

test "two nonzero words need not have a common bit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "mask", 2, 2);
    const x = try p.get(0);
    const y = try p.get(1);
    const both = try p.binary(113, x, y);
    try p.assume(x, true);
    try p.assume(y, true);
    try std.testing.expectEqual(@as(?bool, null), decide(&p, both.expr.?));
}

test "signed and unsigned decisions agree with every sampled pair inside their bounds" {
    const points = [_]u32{ 0, 1, 9, 0x7ffffffe, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff };
    for (points, 0..) |lo, i| for (points[i..]) |hi| {
        for (points, 0..) |min, j| for (points[j..]) |max| {
            const x = Value{ .lo = lo, .hi = hi };
            const y = Value{ .lo = min, .hi = max };
            for (70..80) |op| {
                const result = compare(@intCast(op), x, y) orelse continue;
                for (points) |a| for (points) |b| {
                    if (a < lo or a > hi or b < min or b > max) continue;
                    const sa: i32 = @bitCast(a);
                    const sb: i32 = @bitCast(b);
                    const expected = switch (op) {
                        70 => a == b,
                        71 => a != b,
                        72 => sa < sb,
                        73 => a < b,
                        74 => sa > sb,
                        75 => a > b,
                        76 => sa <= sb,
                        77 => a <= b,
                        78 => sa >= sb,
                        79 => a >= b,
                        else => unreachable,
                    };
                    try std.testing.expectEqual(expected, result);
                };
            }
        };
    };
}
