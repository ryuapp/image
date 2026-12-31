//! Unsigned endpoint order over immutable expression IDs. A plan is only
//! an inequality. It becomes physical evidence at a successful reservation.

const proof = @import("proof.zig");

const State = proof.State;
const Value = proof.Value;
const Expr = proof.Expr;
const Op = @import("proof_ir.zig").Op;
const same = State.same;

fn value(p: *State, e: *const Expr) Value {
    var v = p.bounds(e);
    v.expr = e;
    return v;
}

fn noCarry(p: *State, sum: *const Expr) bool {
    const a = sum.a.?;
    const b = sum.b.?;
    return p.excludesCarry(sum, p.bounds(a), p.bounds(b));
}

// Each queued expression plus its minimum gap is at most the original
// endpoint in mathematical integers. A stronger path may improve the
// gap of an already processed word, but never queues it a second time.
const Closure = struct {
    items: [64]*const Expr = undefined,
    gaps: [64]u32 = undefined,
    len: usize = 0,

    fn add(c: *Closure, e: *const Expr, gap: u32) void {
        for (c.items[0..c.len], 0..) |prev, i| if (prev == e) {
            c.gaps[i] = @max(c.gaps[i], gap);
            return;
        };
        if (c.len == c.items.len) return;
        c.items[c.len] = e;
        c.gaps[c.len] = gap;
        c.len += 1;
    }

    fn build(c: *Closure, p: *State, root: *const Expr) void {
        c.add(root, 0);
        var i: usize = 0;
        while (i < c.len) : (i += 1) {
            const e = c.items[i];
            const gap = c.gaps[i];
            switch (e.op) {
                proof.max_u, 114 => {
                    c.add(e.a.?, gap);
                    c.add(e.b.?, gap);
                },
                106 => if (noCarry(p, e)) {
                    c.add(e.a.?, gap +| p.bounds(e.b.?).lo);
                    c.add(e.b.?, gap +| p.bounds(e.a.?).lo);
                },
                113 => {
                    // Rounding a nonwrapping sum down can clear at most
                    // the complement of the mask. Charge it to the addend.
                    const mask = if (e.a.?.op == 65) e.a.? else e.b.?;
                    const sum = if (e.a.?.op == 65) e.b.? else e.a.?;
                    if (mask.op == 65 and sum.op == 106 and noCarry(p, sum)) {
                        const x = p.bounds(sum.a.?).lo;
                        const y = p.bounds(sum.b.?).lo;
                        if (y >= ~mask.value) c.add(sum.a.?, gap +| (y - ~mask.value));
                        if (x >= ~mask.value) c.add(sum.b.?, gap +| (x - ~mask.value));
                    }
                },
                else => {},
            }
            for (p.guards.items) |g| {
                const order = g.unsigned() orelse continue;
                if (same(order.right, e)) c.add(order.left, gap +| order.minimumGap());
                if (order.equal and same(order.left, e)) c.add(order.right, gap);
            }
        }
    }

    fn includes(c: *const Closure, small: *const Expr) bool {
        return c.fits(small, 0);
    }

    fn fits(c: *const Closure, small: *const Expr, advance: u32) bool {
        for (c.items[0..c.len], 0..) |e, i| {
            if (advance <= c.gaps[i] and State.atMost(small, e)) return true;
        }
        return false;
    }
};

// The normal return establishes old <= limit and/or result + arg <=
// limit. Record each independently, intersecting across all return paths.
pub const Bound = struct {
    global: u32,
    monotone: bool = false,
    widths: u32 = 0,

    pub fn infer(p: *State, global: u32, before: Value, after: Value, result: Value) Bound {
        var out = Bound{ .global = global };
        const end = after.expr orelse return out;
        var c = Closure{};
        c.build(p, end);
        if (before.expr) |old| out.monotone = c.includes(old);
        const base = result.expr orelse return out;
        for (c.items[0..c.len]) |sum| {
            if (sum.op != 106 or !noCarry(p, sum)) continue;
            const width = if (same(sum.a, base)) sum.b.? else if (same(sum.b, base)) sum.a.? else continue;
            var parts = Closure{};
            parts.build(p, width);
            for (p.params, 0..) |arg, i| {
                if (i >= 32) break;
                if (parts.includes(arg.expr orelse continue)) out.widths |= @as(u32, 1) << @intCast(i);
            }
        }
        return out;
    }

    pub fn apply(b: Bound, p: *State, old: Value, result: Value, args: []const Value, globals: []const Value) !void {
        const end = try p.readGlobal(b.global, globals[b.global]);
        if (b.monotone) try relate(p, old, end);
        if (b.widths == 0 or result.expr == null) return;
        try relate(p, result, end);
        const remaining = try p.binary(107, .{ .expr = end.expr }, .{ .expr = result.expr });
        var bits = b.widths;
        while (bits != 0) : (bits &= bits - 1) try relate(p, args[@ctz(bits)], remaining);
    }

    fn relate(p: *State, left: Value, right: Value) !void {
        if (left.expr == null or right.expr == null or same(left.expr, right.expr)) return;
        // Keep the relation over the original words even if a temporary
        // refinement at this call would fold the comparison to true.
        // The same words may outlive the local holding that refinement.
        const relation = try p.binary(77, .{ .expr = left.expr }, .{ .expr = right.expr });
        const e = relation.expr orelse return;
        if (e.op != 77) return;
        for (p.guards.items) |g| if (g.taken and same(g.expr, e)) return;
        try p.assume(relation, true);
    }
};

// Lower bound on the slack in a known unsigned comparison. Every
// member of the closure is an upper bound on the corresponding prefix.
pub fn minimumGap(p: *State, index: *const Expr, upper: *const Expr) u32 {
    var chain = Closure{};
    chain.build(p, upper);
    var gap: u32 = 0;
    for (chain.items[0..chain.len], 0..) |e, i| {
        if (State.atMost(index, e)) gap = @max(gap, chain.gaps[i]);
        if (e.op != 106 or !noCarry(p, e)) continue;
        if (State.atMost(index, e.a)) gap = @max(gap, chain.gaps[i] +| p.guardedBounds(e.b.?).lo);
        if (State.atMost(index, e.b)) gap = @max(gap, chain.gaps[i] +| p.guardedBounds(e.a.?).lo);
    }
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        if (State.atMost(index, order.left) and chain.includes(order.right))
            gap = @max(gap, order.minimumGap());
    }
    return gap;
}

pub fn ordered(p: *State, a: *const Expr, b: *const Expr) bool {
    var budget: u8 = 32;
    return visit(p, a, b, &budget);
}

fn visit(p: *State, a: *const Expr, b: *const Expr, budget: *u8) bool {
    if (State.atMost(a, b) or p.bounds(a).hi <= p.bounds(b).lo) return true;
    if (budget.* == 0) return false;
    budget.* -= 1;
    var chain = Closure{};
    chain.build(p, b);
    if (below(p, &chain, a, budget)) return true;
    for (p.guards.items) |guard| {
        const g = guard.unsigned() orelse continue;
        if (distance(p, a, &chain, g.left, g.right, budget)) return true;
        if (g.equal and distance(p, a, &chain, g.right, g.left, budget)) return true;
        if (budget.* == 0) return false;
    }
    if (a.op != 106) return false;
    for (p.guards.items) |guard| {
        const g = guard.unsigned() orelse continue;
        if (checkedSum(p, a, &chain, g.left, g.right, budget)) return true;
        if (g.equal and checkedSum(p, a, &chain, g.right, g.left, budget)) return true;
        if (budget.* == 0) break;
    }
    return false;
}

// A bound selected at a join is valid only if both alternatives
// imply it. In contrast, min and AND are bounded by either operand.
// Project the whole expression through the same upper closure, with
// no assumption that a guard from one arm holds on the other.
fn below(p: *State, chain: *const Closure, e: *const Expr, budget: *u8) bool {
    if (chain.includes(e)) return true;
    // A path with enough unused space proves the sum cannot carry.
    if (e.op == 106 and (chain.fits(e.a.?, p.bounds(e.b.?).hi) or
        chain.fits(e.b.?, p.bounds(e.a.?).hi))) return true;
    if (budget.* == 0 or (e.choice == null and e.size == 1)) return false;
    budget.* -= 1;
    if (e.choice) |choice| {
        return below(p, chain, choice.yes.expr orelse return false, budget) and
            below(p, chain, choice.no.expr orelse return false, budget);
    }
    return switch (Op.fromCode(e.op) orelse return false) {
        .min_u, .bit_and => below(p, chain, e.a.?, budget) or below(p, chain, e.b.?, budget),
        .div_u, .rem_u, .shr_u => below(p, chain, e.a.?, budget),
        // A distance is below its endpoint only when its subtraction
        // cannot borrow. Require the operand order independently.
        .sub => below(p, chain, e.a.?, budget) and visit(p, e.b.?, e.a.?, budget),
        else => false,
    };
}

fn distance(p: *State, a: *const Expr, chain: *const Closure, lower: *const Expr, upper: *const Expr, budget: *u8) bool {
    if (upper.choice == null and upper.size == 1) return false;
    return State.atMost(a, lower) and below(p, chain, upper, budget);
}

// A checked length L <= E - A permits advancing A by at most L,
// provided A <= E. Descend through the earlier cursor, so a sequence
// of checked additions needs no extra comparisons in the program.
fn checkedSum(p: *State, sum: *const Expr, chain: *const Closure, length: *const Expr, diff: *const Expr, budget: *u8) bool {
    if (diff.op != 107) return false;
    const start = diff.b.?;
    const end = diff.a.?;
    const delta = if (same(sum.a, start)) sum.b.? else if (same(sum.b, start)) sum.a.? else return false;
    if (!State.atMost(delta, length) and p.bounds(delta).hi > p.bounds(length).lo) return false;
    return chain.includes(end) and visit(p, start, end, budget);
}

// Given B + N <= capacity, a checked partition at D gives two
// requirements: address <= B + D and offset + width <= N - D.
// Neither B + D nor the physical end needs to fit a machine word.
fn partition(p: *State, parent: proof.Range, addr: *const Expr, offset: u32, width: Value, delta: *const Expr, length: *const Expr, strict: u32) bool {
    if (offset <= strict) {
        if (!ordered(p, width.expr.?, length)) return false;
    } else if (@as(u64, width.hi) + offset > @as(u64, p.bounds(length).lo) + strict) return false;
    if (ordered(p, addr, parent.base) or ordered(p, addr, delta)) return true;
    if (addr.op == 106) {
        if (ordered(p, addr.a.?, parent.base) and ordered(p, addr.b.?, delta)) return true;
        if (ordered(p, addr.b.?, parent.base) and ordered(p, addr.a.?, delta)) return true;
    }
    // The low word of (B + D) is no greater than the mathematical sum.
    const sum = Expr{ .op = 106, .a = parent.base, .b = delta, .size = 1 + parent.base.size + delta.size };
    return @import("proof_affine.zig").equivalent(addr, &sum);
}

pub fn contains(p: *State, parent: proof.Range, base: Value, offset: u32, width: Value) bool {
    const addr = base.expr orelse return false;
    if (width.expr == null) return false;
    for (p.guards.items) |guard| {
        const order = guard.unsigned() orelse continue;
        const diff = order.right;
        if (diff.op != 107) continue;
        if (!ordered(p, diff.a.?, parent.width) or !ordered(p, diff.b.?, diff.a.?)) continue;
        if (partition(p, parent, addr, offset, width, diff.b.?, order.left, order.step)) return true;
        // The two addends of the checked sum are interchangeable.
        if (partition(p, parent, addr, offset, width, order.left, diff.b.?, order.step)) return true;
    }
    return false;
}

pub fn commit(p: *State, mem: u32, end: Value) !void {
    var c = Closure{};
    c.build(p, end.expr orelse return);
    for (c.items[0..c.len]) |e| {
        if (e.op != 106 or !noCarry(p, e)) continue;
        const x = value(p, e.a.?);
        const y = value(p, e.b.?);
        if (y.lo != 0) try p.remember(mem, x, y.lo);
        if (x.lo != 0) try p.remember(mem, y, x.lo);
        if (y.lo != y.hi) try p.range(mem, x, y);
        if (x.lo != x.hi) try p.range(mem, y, x);
    }
    // A <= E and N <= E - A imply [A,A+N) is contained in [0,E).
    // The first inequality rules out unsigned subtraction underflow.
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        const diff = order.right;
        if (diff.op != 107 or !c.includes(diff.a.?)) continue;
        if (!ordered(p, diff.b.?, diff.a.?)) continue;
        const base = value(p, diff.b.?);
        const width = value(p, order.left);
        try p.range(mem, base, width);
        try p.remember(mem, base, width.lo);
    }
}

test "advancing checked cursors requires a nonwrapping start and matching end at every step" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "cursor", 5, 5);
    const start = try p.get(0);
    const end = try p.get(1);
    const first = try p.get(2);
    const second = try p.get(3);
    const other = try p.get(4);
    const middle = try p.binary(106, first, start);
    const finish = try p.binary(106, middle, second);
    try p.assume(try p.binary(77, first, try p.binary(107, end, start)), true);
    try p.assume(try p.binary(77, second, try p.binary(107, end, middle)), true);
    const distance1 = try p.binary(107, end, start);
    try std.testing.expect(!ordered(&p, first.expr.?, end.expr.?));
    try std.testing.expect(!ordered(&p, distance1.expr.?, end.expr.?));
    try std.testing.expect(!ordered(&p, middle.expr.?, end.expr.?));
    try std.testing.expect(!ordered(&p, finish.expr.?, end.expr.?));
    try p.assume(try p.binary(77, start, end), true);
    try std.testing.expect(ordered(&p, first.expr.?, end.expr.?));
    try std.testing.expect(ordered(&p, distance1.expr.?, end.expr.?));
    try std.testing.expect(ordered(&p, second.expr.?, end.expr.?));
    try std.testing.expect(!ordered(&p, other.expr.?, end.expr.?));
    try std.testing.expect(ordered(&p, middle.expr.?, end.expr.?));
    try std.testing.expect(ordered(&p, finish.expr.?, end.expr.?));
    try std.testing.expect(!ordered(&p, finish.expr.?, other.expr.?));
    const unrelated = try p.binary(106, middle, other);
    try std.testing.expect(!ordered(&p, unrelated.expr.?, end.expr.?));
}

test "unsigned chains pay for advances once, including aligned strict gaps" {
    const std = @import("std");
    for ([_]u32{ 1, 4 }) |unit| {
        for (0..4) |edges| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var report = proof.Report{ .a = arena.allocator() };
            var p = try State.init(&report, "advances", 3, 3);
            const mask = try p.literal(0 -% unit);
            const x = try p.binary(113, try p.get(0), mask);
            const y = try p.binary(113, try p.get(1), mask);
            const z = try p.binary(113, try p.get(2), mask);
            try p.assume(try p.binary(if (edges & 1 != 0) 73 else 77, x, y), true);
            try p.assume(try p.binary(if (edges & 2 != 0) 73 else 77, y, z), true);
            const gap: u32 = unit * @as(u32, @popCount(edges));
            try std.testing.expectEqual(gap, minimumGap(&p, x.expr.?, z.expr.?));
            const last = try p.binary(106, try p.literal(gap), x);
            const extra = try p.binary(106, x, try p.literal(gap + 1));
            try std.testing.expect(ordered(&p, last.expr.?, z.expr.?));
            try std.testing.expect(!ordered(&p, extra.expr.?, z.expr.?));
        }
    }
}

test "ordered joins retain only a common endpoint with nonwrapping distances" {
    const std = @import("std");
    for ([_]bool{ false, true }) |unrelated| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try State.init(&report, "join", 6, 6);
        const left = try p.get(0);
        const end = try p.get(1);
        const other = try p.get(2);
        const flag = try p.get(3);
        const start = try p.get(4);
        const cursor = try p.get(5);
        const distance_to_end = try p.binary(107, end, start);
        const clipped = try p.select(left, distance_to_end, try p.binary(73, left, distance_to_end));
        const selected = try p.select(clipped, if (unrelated) other else distance_to_end, flag);
        try std.testing.expect(selected.expr.?.choice != null);
        try p.assume(try p.binary(77, cursor, selected), true);
        try std.testing.expect(!ordered(&p, cursor.expr.?, end.expr.?));
        try p.assume(try p.binary(77, start, end), true);
        try std.testing.expectEqual(!unrelated, ordered(&p, cursor.expr.?, end.expr.?));
        try std.testing.expectEqual(!unrelated, ordered(&p, selected.expr.?, end.expr.?));
        try std.testing.expect(!ordered(&p, cursor.expr.?, left.expr.?));
    }
}
