//! Transfer physical capacity through ordered, immutable endpoints.
//! A bound on a word never transfers the identity or lifetime of its storage.
const proof = @import("proof.zig");
const Expr = proof.Expr;
const State = proof.State;
const Value = proof.Value;
const same = State.same;
const ordered = @import("proof_inclusion.zig").ordered;

fn value(p: *State, e: *const Expr) Value {
    var v = p.bounds(e);
    if (e.global_index) |j| {
        if (p.globals.get(j)) |g| if (same(g.expr, e)) {
            v = g;
        };
    }
    v.expr = e;
    return v;
}

// A guard may narrow a count after an endpoint was computed. Walk the
// immutable operand DAG, preserving the original constraints. Even a
// known physical span needs fresh numeric bounds when an ancestor
// subtracts from it. Nothing here restores an allocation or a lifetime.
fn endpoint(p: *State, e: *const Expr, fuel: *usize, need_bounds: bool) Value {
    var v = p.refine(value(p, e));
    // A callee's comparison can be rebound to an argument that never
    // occupied a local. Use the physical bound carried by the exact
    // operand, without importing borrow or allocation identity.
    if (v.span == null) for (p.stack.items) |arg| {
        if (arg.span != null and same(arg.expr, e)) {
            v.span = arg.span;
            break;
        }
    };
    if ((!need_bounds and v.span != null) or fuel.* == 0) return v;
    const Op = @import("proof_ir.zig").Op;
    if (!Op.arithmetic(e.op) and e.op != proof.min_u and e.op != proof.max_u) return v;
    const left = e.a orelse return v;
    const right = e.b orelse return v;
    fuel.* -= 1;
    const numeric = need_bounds or e.op == @backingInt(Op.sub);
    const x = endpoint(p, left, fuel, numeric);
    const y = endpoint(p, right, fuel, numeric);
    var derived = Value{};
    const no_borrow = p.transferCapacity(&derived, e.op, x, y);
    if (need_bounds) {
        p.transferInteger(&derived, e.op, x, y, no_borrow);
        v.intersect(derived.lo, derived.hi);
    }
    if (derived.span) |span| {
        if (v.span == null or (v.span.?.memory == span.memory and v.span.?.bytes < span.bytes))
            v.span = span;
    }
    return v;
}

fn record(p: *State, mem: u32, v: Value, bytes: u64) !void {
    if (bytes > 1 << 32 or p.facts.items.len >= 256) return;
    if (v.span) |s| if (s.memory == mem and s.bytes >= bytes) return;
    if (@as(u64, v.hi) + bytes <= @as(u64, p.pages[mem]) << 16) return;
    if (!p.covered(mem, v, bytes)) try p.remember(mem, v, bytes);
}

// E <= capacity and N (+ 1) <= E - A give a window at A only
// once the subtraction is known not to borrow. Keep both operands
// symbolic so a later guard on N can refine the range.
fn window(p: *State, n: *const Expr, diff: *const Expr, strict: u32) !void {
    const end = diff.a.?;
    const start = diff.b.?;
    if (end.op == 65) return;
    var fuel: usize = 8;
    var high = endpoint(p, end, &fuel, false);
    const span = high.span orelse return;
    var a = value(p, start);
    if (!ordered(p, start, end)) {
        // A comparison folded while binding arguments can be absent
        // from the guard list. Reuse the bounds of those same SSA
        // words, even when the original local was less precise.
        for (p.stack.items) |arg| {
            if (same(arg.expr, start)) a.intersect(arg.lo, arg.hi);
            if (same(arg.expr, end)) high.intersect(arg.lo, arg.hi);
        }
        if (a.hi > high.lo) return;
    }
    const width = value(p, n);
    if (p.ranges.items.len < 128) try p.range(span.memory, a, width);
    // A following window may start exactly at this end. Preserve
    // any unused suffix, including the extra byte from a strict test.
    const stop = try p.binary(106, a, width);
    if (stop.expr != null) try record(p, span.memory, stop, span.bytes + strict);
    try record(p, span.memory, a, span.bytes + strict + width.lo);
    if (n.op != 65) try record(p, span.memory, width, span.bytes + strict + a.lo);
}

fn propagate(p: *State, left: *const Expr, right: *const Expr, step: u32) !void {
    if (right.op == 65) return;
    if (right.op == 107) try window(p, left, right, step);
    var fuel: usize = 8;
    const bound = endpoint(p, right, &fuel, false).span orelse return;
    if (left.op != 65) {
        const lower = value(p, left);
        const upper = value(p, right);
        // A positive difference between multiples of a shared power
        // of two is at least that power. Equality gives no extra room.
        const alignment = @min(lower.zeros(), upper.zeros());
        const gap = @as(u64, step) << alignment;
        try record(p, bound.memory, lower, bound.bytes + gap);
    }
    // If the guarded end is a non-wrapping sum, retain the full
    // dynamic window, including across calls with separate operands.
    if (left.op == 106 and p.ranges.items.len < 128) {
        const base = value(p, left.a.?);
        const width = value(p, left.b.?);
        if (p.excludesCarry(left, base, width)) try p.range(bound.memory, base, width);
    }
    // The no-borrow check may come last, including in a conjunction.
    for (p.guards.items) |prev| {
        const g = prev.unsigned() orelse continue;
        if (g.right.op == 107 and same(g.right.a, right) and same(g.right.b, left))
            try window(p, g.left, g.right, g.step);
    }
}

pub fn assume(p: *State, guard: proof.Guard) !void {
    if (p.pages.len == 0) return;
    const g = guard.unsigned() orelse return;
    try propagate(p, g.left, g.right, g.step);
    if (g.equal) try propagate(p, g.right, g.left, 0);
}

test "operand intervals can discharge the borrow check lost to constant folding" {
    const std = @import("std");
    for ([_]u32{ 63, 64, 65 }) |maximum| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "stack", 2, 2);
        p.pages = try report.a.dupe(u32, &.{0});
        p.ceilings = try report.a.dupe(u32, &.{64});
        var start = try p.get(0);
        const width = try p.get(1);
        var end = try p.symbolic(.{ .hi = 1_000_000, .span = .{ .memory = 0, .bytes = 0 } });
        end.lo = 64;
        start.hi = maximum;
        try p.set(1, start);
        try p.set(2, end);
        try p.assume(try p.binary(77, width, try p.binary(107, end, start)), true);
        const found = for (p.ranges.items) |r| {
            if (same(r.base, start.expr) and same(r.width, width.expr)) break true;
        } else false;
        try std.testing.expectEqual(maximum <= 64, found);
    }
}

test "unnamed endpoint arithmetic preserves physical room but never assumes no borrow" {
    const std = @import("std");
    for ([_]u32{ 0, 32 }) |lo| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "bound", 2, 2);
        p.pages = try report.a.dupe(u32, &.{0});
        p.ceilings = try report.a.dupe(u32, &.{512});
        const addr = try p.get(0);
        p.locals[1] = try p.symbolic(.{ .lo = lo, .hi = 1_000_000, .span = .{ .memory = 0, .bytes = 0 } });
        const last = try p.binary(107, try p.get(1), try p.literal(32));
        try p.assume(try p.binary(77, addr, last), true);
        try std.testing.expectEqual(lo == 32, p.covered(0, addr, 32));
        try std.testing.expect(!p.covered(0, addr, 33));
        try std.testing.expect(p.refine(addr).borrow == null);
    }
}

test "later count guards tighten a precomputed endpoint only without wrap" {
    const std = @import("std");
    for ([_]u32{ 7, 8, 8 }, [_]u32{ 100_000, 100_000, 1 << 30 }, [_]bool{ false, true, false }) |minimum, maximum, expected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "late", 3, 3);
        p.pages = try report.a.dupe(u32, &.{0});
        p.ceilings = try report.a.dupe(u32, &.{512});
        const addr = try p.get(0);
        p.locals[1] = try p.symbolic(.{ .hi = maximum });
        const n = try p.get(1);
        p.locals[2] = try p.binary(116, n, try p.literal(2));
        try p.remember(0, p.locals[2], 0);
        try p.assume(try p.binary(79, n, try p.literal(minimum)), true);
        const last = try p.binary(107, try p.get(2), try p.literal(32));
        try p.assume(try p.binary(77, addr, last), true);
        try std.testing.expectEqual(expected, p.covered(0, addr, 32));
        try std.testing.expect(!p.covered(0, addr, 33));
    }
}

test "a comparison retains the identities of two independently bounded terms" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "terms", 2, 2);
    p.pages = try report.a.dupe(u32, &.{0});
    p.ceilings = try report.a.dupe(u32, &.{512});
    var addr = try p.get(0);
    var end = try p.get(1);
    for (0..7) |k| {
        addr = try p.binary(106, addr, try p.literal(@intCast(k + 1)));
        end = try p.binary(107, end, try p.literal(@intCast(k + 1)));
    }
    p.locals[0] = addr;
    p.locals[1] = end;
    try p.remember(0, end, 5);
    try std.testing.expect(!p.covered(0, addr, 5));
    const compare = try p.binary(75, addr, end);
    // Even when comparing both full terms, a selected value must still
    // be usable as an operand in the next address calculation.
    const selected = try p.select(addr, end, compare);
    const cursor = try p.symbolic(selected);
    const advance = try p.binary(106, cursor, try p.literal(1));
    try std.testing.expect(advance.expr != null);
    try p.assume(compare, false);
    try std.testing.expect(p.covered(0, addr, 5));
    try std.testing.expect(!p.covered(0, addr, 6));
}

test "physical windows survive either comparison order without transferring ownership" {
    const std = @import("std");
    for ([_]bool{ false, true }) |reverse| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "window", 3, 3);
        p.pages = try report.a.dupe(u32, &.{ 0, 0 });
        p.ceilings = try report.a.dupe(u32, &.{ 512, 512 });
        const a = try p.get(0);
        const end = try p.get(1);
        const n = try p.get(2);
        try p.remember(1, end, 0);
        const bounds = try p.binary(77, a, end);
        const fits = try p.binary(73, n, try p.binary(107, end, a));
        try p.assume(if (reverse) fits else bounds, true);
        try std.testing.expect(!p.covered(1, a, 1));
        try std.testing.expectEqual(0, p.ranges.items.len);
        try p.assume(if (reverse) bounds else fits, true);
        try std.testing.expect(p.covered(1, a, 1));
        try std.testing.expect(!p.covered(0, a, 1));
        try std.testing.expect(p.refine(a).borrow == null);
        try std.testing.expectEqual(1, p.ranges.items.len);
    }
}

test "comparing a wrapped difference to a size does not prove a physical span" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "borrow", 2, 2);
    p.pages = try report.a.dupe(u32, &.{0});
    p.ceilings = try report.a.dupe(u32, &.{4});
    const a = try p.get(0);
    const end = try p.get(1);
    try p.remember(0, end, 0);
    try p.assume(try p.binary(77, try p.literal(16), try p.binary(107, end, a)), true);
    try std.testing.expect(!p.covered(0, a, 16));
    try p.assume(try p.binary(77, a, end), true);
    try std.testing.expect(p.covered(0, a, 16));
    try std.testing.expect(!p.covered(0, a, 17));
}

test "the exclusive endpoint of a range can bound a second cursor" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "cursor", 4, 3);
    p.pages = try report.a.dupe(u32, &.{0});
    p.ceilings = try report.a.dupe(u32, &.{65536});
    const a = try p.get(0);
    const n = try p.get(1);
    const cursor = try p.get(2);
    try p.range(0, a, n);
    const end = try p.binary(106, a, n);
    try std.testing.expectEqual(0, end.span.?.bytes);
    try std.testing.expect(end.borrow == null);
    p.locals[3] = end;
    try p.assume(try p.binary(73, cursor, try p.get(3)), true);
    try std.testing.expect(p.covered(0, cursor, 1));
    try std.testing.expect(!p.covered(0, cursor, 2));
    try std.testing.expect(!p.covered(0, end, 1));
}

test "unsigned minimum retains either span and strict order respects both alignments" {
    const std = @import("std");
    for ([_]bool{ false, true }) |swap| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "clip", 3, 0);
        p.pages = try report.a.dupe(u32, &.{0});
        p.ceilings = try report.a.dupe(u32, &.{65536});
        const limit = try p.symbolic(.{ .alignment = 4, .span = .{ .memory = 0, .bytes = 3 } });
        const other = try p.symbolic(.{ .alignment = 3 });
        const x = if (swap) other else limit;
        const y = if (swap) limit else other;
        const less = try p.binary(73, x, y);
        const clipped = try p.select(x, y, less);
        try std.testing.expectEqual(3, clipped.span.?.bytes);
        try std.testing.expect(clipped.borrow == null);
        try std.testing.expect((try p.select(y, x, less)).span == null);
        try std.testing.expect((try p.select(x, y, try p.binary(72, x, y))).span == null);
        p.locals[0] = clipped;
        p.locals[1] = try p.symbolic(.{ .alignment = 2 });
        p.locals[2] = try p.symbolic(.{});
        const aligned = try p.get(1);
        const byte = try p.get(2);
        try p.assume(try p.binary(73, aligned, clipped), true);
        try p.assume(try p.binary(73, byte, clipped), true);
        // The clipped endpoint is 8-byte aligned. Three remaining
        // bytes round to eight at a page boundary.
        try std.testing.expect(p.covered(0, aligned, 12));
        try std.testing.expect(!p.covered(0, aligned, 13));
        try std.testing.expect(p.covered(0, byte, 9));
        try std.testing.expect(!p.covered(0, byte, 10));
    }
}
