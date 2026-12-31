//! Unsigned argument order is a semantic property of a call edge.
//! It may follow from different guards or arithmetic at different callers.
//! Keep only relations justified at every entry to a private function.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Value = proof.Value;
const Self = @This();
// Per-argument bitsets retain every pair for a bounded signature. A
// strict relation is also an inclusive one. Intersect both independently.
const Row = struct { le: u32 = 0, lt: u32 = 0 };
rows: []Row = &.{},

// A missing fact is different from a weak (non-strict) order. In
// particular, subtraction only moves left when it cannot borrow.
pub fn relation(p: *State, small: Value, large: Value) ?bool {
    if (small.hi < large.lo) return true;
    var weak = small.hi == large.lo;
    if (small.expr == null or large.expr == null) return if (weak) false else null;
    const x = small.expr.?;
    const y = large.expr.?;
    if (x.op == 112 and State.same(x.b, y)) return true;
    for (p.guards.items) |g| {
        const guard = g.unsigned() orelse continue;
        if (State.same(x, guard.left) and State.same(y, guard.right)) {
            if (guard.step != 0) return true;
            weak = true;
        } else if (guard.left.op == 107 and State.same(guard.left.a, y) and State.same(guard.left.b, x)) {
            // y - x <= cap cannot borrow when cap + x < 2^32.
            const cap = p.bounds(guard.right).hi -| guard.step;
            if (@as(u64, cap) + small.hi <= std.math.maxInt(u32)) weak = true;
        } else if (guard.equal and State.same(y, guard.left) and State.same(x, guard.right)) {
            weak = true;
        }
    }
    if (x.op == 107 and State.same(x.a, y)) {
        const amount = p.guardedBounds(x.b.?);
        // If the difference wrapped, it would be at least 2^32 - amount.
        if (large.lo >= amount.hi or @as(u64, small.hi) + amount.hi <= std.math.maxInt(u32) or
            @import("proof_inclusion.zig").ordered(p, x.b.?, y))
            return amount.lo != 0;
    }
    if (y.op == 106 and (State.same(y.a, x) or State.same(y.b, x))) {
        const amount = p.guardedBounds(if (State.same(y.a, x)) y.b.? else y.a.?);
        if (p.excludesCarry(y, small, amount)) return amount.lo != 0;
    }
    if (weak or State.atMost(x, y)) return false;
    return null;
}

pub fn observe(self: *Self, a: std.mem.Allocator, p: *State, args: []const Value, first: bool) !void {
    try self.observeFrom(a, p, args, 0, first);
}

fn observeFrom(self: *Self, a: std.mem.Allocator, p: *State, args: []const Value, prefix: usize, first: bool) !void {
    if (first and args.len >= 2 and args.len <= 32) {
        self.rows = try a.alloc(Row, args.len);
        @memset(self.rows, .{});
    }
    if (self.rows.len == 0) return;
    if (args.len != self.rows.len) {
        self.rows = &.{};
        return;
    }
    var values: [32]Value = undefined;
    for (args, 0..) |arg, i| values[i] = p.atExit(arg);
    const all: u32 = @as(u32, std.math.maxInt(u32)) >> @intCast(32 - args.len);
    for (self.rows, 0..) |*row, i| {
        var pending = if (first) all & ~(@as(u32, 1) << @intCast(i)) else row.le;
        if (i < prefix) pending &= @as(u32, std.math.maxInt(u32)) << @as(u5, @intCast(prefix));
        var next = Row{};
        while (pending != 0) : (pending &= pending - 1) {
            const j: u5 = @intCast(@ctz(pending));
            const strict = relation(p, values[i], values[j]) orelse continue;
            const bit = @as(u32, 1) << j;
            next.le |= bit;
            if (strict and (first or row.lt & bit != 0)) next.lt |= bit;
        }
        row.* = next;
    }
}

pub fn apply(self: Self, p: *State, args: []const Value) !void {
    if (args.len != self.rows.len) return;
    for (self.rows, 0..) |row, i| {
        const x = args[i];
        if (x.expr == null) continue;
        var pending = row.le;
        while (pending != 0) : (pending &= pending - 1) {
            const j: u5 = @intCast(@ctz(pending));
            const y = args[j];
            if (y.expr == null or State.same(x.expr, y.expr)) continue;
            const strict = row.lt & (@as(u32, 1) << j) != 0;
            if (@as(u64, x.hi) + @intFromBool(strict) <= y.lo) continue;
            const bound = try p.binary(if (strict) 73 else 77, x, y);
            const e = bound.expr orelse continue;
            if (e.op == 65) continue;
            for (p.guards.items) |guard| {
                if (guard.taken and State.same(e, guard.expr)) break;
            } else try p.assume(bound, true);
        }
    }
}

pub fn eql(self: Self, other: Self) bool {
    if (self.rows.len != other.rows.len) return false;
    for (self.rows, other.rows) |x, y| if (x.le != y.le or x.lt != y.lt) return false;
    return true;
}

// A result can denote an input-bounded endpoint, or the distance
// between two endpoints. Build one comparison domain over immutable
// input words, output words and reconstituted ends. Never retain SSA
// nodes across functions. Pair indices refer to this signature alone.
pub const Returns = struct {
    order: Self = .{},
    pairs: []const Pair = &.{},

    const Pair = struct { base: u5, length: u5 };
    const capacity = 32;

    fn endpoint(p: *State, base: Value, length: Value) !Value {
        // x + (end - x) == end even modulo 2^32. This identity says
        // nothing about x <= end. That needs a separate order proof.
        if (length.expr) |d| if (d.op == 107 and State.same(d.b, base.expr)) {
            var end = p.bounds(d.a.?);
            end.expr = d.a;
            return end;
        };
        return p.binary(106, base, length);
    }

    fn fill(words: *[capacity]Value, args: []const Value, results: []const Value) usize {
        const n = args.len + results.len;
        @memcpy(words[0..args.len], args);
        @memcpy(words[args.len..n], results);
        return n;
    }

    pub fn observe(self: *Returns, a: std.mem.Allocator, p: *State, args: []const Value, results: []const Value, first: bool) !void {
        if (results.len == 0 or args.len + results.len > capacity) {
            self.* = .{};
            return;
        }
        if (!first and self.order.rows.len == 0) return;
        var words: [capacity]Value = undefined;
        const n = fill(&words, args, results);
        if (first) {
            var found: [capacity]Pair = undefined;
            var used: usize = 0;
            for (results, args.len..) |word, i| {
                if (used == capacity - n) break;
                const d = word.expr orelse continue;
                if (d.op != 107) continue;
                for (words[0..n], 0..) |base, k| {
                    if (i == k or !State.same(d.b, base.expr)) continue;
                    found[used] = .{ .base = @intCast(k), .length = @intCast(i) };
                    used += 1;
                    break;
                }
            }
            self.pairs = try a.dupe(Pair, found[0..used]);
        }
        for (self.pairs, n..) |pair, k| words[k] = try endpoint(p, words[pair.base], words[pair.length]);
        try self.order.observeFrom(a, p, words[0 .. n + self.pairs.len], args.len, first);
    }

    pub fn active(self: Returns) bool {
        for (self.order.rows) |row| if (row.le != 0) return true;
        return false;
    }

    pub fn apply(self: Returns, p: *State, args: []const Value, results: []Value) !void {
        if (self.order.rows.len == 0 or args.len + results.len + self.pairs.len != self.order.rows.len) return;
        var words: [capacity]Value = undefined;
        const n = fill(&words, args, results);
        for (self.pairs, n..) |pair, k| words[k] = try p.binary(106, words[pair.base], words[pair.length]);
        try self.order.apply(p, words[0 .. n + self.pairs.len]);
        for (results) |*v| v.* = p.atExit(v.*);
    }

    pub fn eql(self: Returns, other: Returns) bool {
        if (!self.order.eql(other.order) or self.pairs.len != other.pairs.len) return false;
        for (self.pairs, other.pairs) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

test "caller orders meet subtraction, strict guards and equality across all incoming edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report = proof.Report{ .a = a };
    var p = try State.init(&report, "caller", 2, 2);
    const x = try p.get(0);
    const y = try p.get(1);
    const z = try p.symbolic(.{ .lo = 4 });
    const four = try p.literal(4);
    var set = Self{};
    try set.observe(a, &p, &.{ try p.binary(107, z, four), z }, true);
    try p.assume(try p.binary(79, x, y), false);
    try set.observe(a, &p, &.{ x, y }, false);
    try std.testing.expectEqual(2, set.rows[0].le);
    try std.testing.expectEqual(2, set.rows[0].lt);
    var callee = try State.init(&report, "consumer", 2, 2);
    const i = try callee.get(0);
    const limit = try callee.get(1);
    try set.apply(&callee, &.{ i, limit });
    try std.testing.expect(State.same(callee.locals[0].below, limit.expr));
    try set.observe(a, &p, &.{ x, x }, false);
    try std.testing.expectEqual(0, set.rows[0].lt);
    // x < y does not imply x >= 4. A wrapping difference loses the order.
    try set.observe(a, &p, &.{ try p.binary(107, x, four), x }, false);
    try std.testing.expectEqual(0, set.rows[0].le);
}

test "modular gaps prove order only when a wrapped difference is excluded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "distance", 0, 0);
    const y = try p.symbolic(.{});
    const x = try p.symbolic(.{ .hi = 100 });
    const z = try p.symbolic(.{ .hi = 101 });
    const cap = try p.literal(std.math.maxInt(u32) - 100);
    try p.assume(try p.binary(77, try p.binary(107, y, x), cap), true);
    try p.assume(try p.binary(77, try p.binary(107, y, z), cap), true);
    try std.testing.expectEqual(false, relation(&p, x, y).?);
    try std.testing.expect(relation(&p, z, y) == null);
}

test "only a nonwrapping sum bounded by a limit justifies subtracting a summand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "sub", 0, 0);
    const n = try p.symbolic(.{ .hi = 600 });
    const i = try p.symbolic(.{ .hi = 800 });
    const j = try p.symbolic(.{});
    const padding = try p.literal(1);
    try p.assume(try p.binary(77, try p.binary(106, i, padding), n), true);
    try p.assume(try p.binary(77, try p.binary(106, j, padding), n), true);
    try std.testing.expect((try p.binary(107, n, i)).hi <= n.hi);
    try std.testing.expectEqual(std.math.maxInt(u32), (try p.binary(107, n, j)).hi);
}

test "recombined tuple ends survive a call but the sum alone cannot prove a nonwrapping interval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = proof.Report{ .a = a };
    var callee = try State.init(&r, "split", 0, 0);
    const high = try callee.symbolic(.{});
    const origin = try callee.symbolic(.{});
    const end = try callee.symbolic(.{});
    try callee.assume(try callee.binary(73, end, high), true);
    const dist = try callee.binary(107, end, origin);
    var summary = Returns{};
    try summary.observe(a, &callee, &.{high}, &.{ origin, dist }, true);
    var caller = try State.init(&r, "read", 0, 0);
    const limit = try caller.symbolic(.{});
    var ret = [_]Value{ try caller.symbolic(.{}), try caller.symbolic(.{}) };
    try summary.apply(&caller, &.{limit}, &ret);
    const stop = try caller.binary(106, ret[0], ret[1]);
    try std.testing.expectEqual(true, relation(&caller, stop, limit).?);
    try std.testing.expect(relation(&caller, ret[0], stop) == null);
    try std.testing.expect(relation(&caller, ret[1], stop) == null);
    // A second normal return may construct the tuple differently.
    try summary.observe(a, &callee, &.{high}, &.{ origin, end }, false);
    var other = try State.init(&r, "other", 0, 0);
    const bound = try other.symbolic(.{});
    var fresh = [_]Value{ try other.symbolic(.{}), try other.symbolic(.{}) };
    try summary.apply(&other, &.{bound}, &fresh);
    try std.testing.expect(relation(&other, try other.binary(106, fresh[0], fresh[1]), bound) == null);
}
