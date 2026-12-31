//! Infer a bound on the mathematical sum of two private global words.
//! A subtraction suggests a pair. Only initializers and a separate scan
//! of every assignment can establish the invariant.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const State = proof.State;
const Expr = proof.Expr;
const same = State.same;
const max = std.math.maxInt(u32);
const Balance = @This();
const page = @import("proof_ir.zig").page_bytes;

pub const Pair = struct {
    slots: [2]u32,
    initial: [2]Value = undefined,
    bound: u32,
    // Bytes guaranteed beyond a nonzero sum, plus one. Zero means
    // unknown. Empty sums do not require an allocated page.
    slack: []u64 = &.{},
};

pairs: std.ArrayList(Pair) = .empty,
a: std.mem.Allocator,
checking: bool = false,

pub fn enter(self: *Balance, p: *State, globals: []const Value) !void {
    if (!self.checking) return;
    for (self.pairs.items) |*pair| {
        for (pair.slots, 0..) |j, i| pair.initial[i] = try p.readGlobal(j, globals[j]);
    }
}

fn ordered(p: *State, x: *const Expr, y: *const Expr) bool {
    if (State.atMost(x, y) or p.bounds(x).hi <= p.bounds(y).lo) return true;
    for (p.guards.items) |g| {
        const e = g.expr;
        const forward = switch (e.op) {
            73, 77 => g.taken,
            75, 79 => !g.taken,
            else => continue,
        };
        if (same(x, if (forward) e.a else e.b) and same(y, if (forward) e.b else e.a)) return true;
    }
    return false;
}

pub fn pairedDebit(p: *State, remainder: Value, source: *const Expr, dest: *const Expr, original: *const Expr, credit: *const Expr) bool {
    const debit = remainder.expr orelse return false;
    if (debit.op != 107 or !same(debit.a, source) or !ordered(p, dest, original)) return false;
    return ordered(p, debit.b.?, source) and ordered(p, credit, debit.b.?);
}

// A null contribution preserves the induction hypothesis. Otherwise
// the new sum needs a fresh bound independent of the old hypothesis.
fn contribution(p: *State, value: Value, other: Value, old: Value, entry: [2]Value) ?Value {
    // Setting either component to zero never increases the sum.
    if (value.hi == 0) return null;
    const direct = if (other.hi == 0) value else Value{ .hi = value.hi +| other.hi };
    const e = value.expr orelse return direct;
    if (old.expr) |prior| if (ordered(p, e, prior)) return null;
    if (e.op == 107 and ordered(p, e.b.?, e.a.?)) {
        if (same(e.a, old.expr)) return null;
        if (same(e.b, other.expr)) {
            var total = p.bounds(e.a.?);
            total.expr = e.a;
            total = p.atExit(total);
            total.hi = @min(total.hi, direct.hi);
            return total;
        }
    }
    // A partial transfer debits the companion before the credit. Match
    // both sides to the same entry snapshot. A debit from a later refill
    // does not authorize increasing the original total.
    if (e.op == 106) {
        for (0..2) |i| {
            const left = entry[i].expr orelse continue;
            const right = entry[1 - i].expr orelse continue;
            if (pairedDebit(p, other, right, e.a.?, left, e.b.?) or
                pairedDebit(p, other, right, e.b.?, left, e.a.?)) return null;
        }
    }
    // After clearing the companion, a transfer may use its previous
    // value. Both operands must be bounded by the same entry snapshot.
    // Unsigned wrapping can only decrease the mathematical sum.
    if (e.op == 106 and other.hi == 0) {
        for (0..2) |i| {
            const left = entry[i].expr orelse continue;
            const right = entry[1 - i].expr orelse continue;
            if (ordered(p, e.a.?, left) and ordered(p, e.b.?, right)) return null;
        }
    }
    return direct;
}

pub fn store(self: *Balance, p: *State, j: u32, value: Value, ctx: anytype) !void {
    if (!self.checking) {
        const e = value.expr orelse return;
        if (e.op != 107 or self.pairs.items.len >= 64) return;
        const k = e.b.?.global_index orelse return;
        if (k == j) return;
        const slots = [2]u32{ @min(j, k), @max(j, k) };
        for (slots) |index| if (ctx.initial[index].lo != ctx.initial[index].hi) return;
        for (self.pairs.items) |pair| if (std.meta.eql(slots, pair.slots)) return;
        try self.pairs.append(self.a, .{ .slots = slots, .bound = ctx.initial[j].hi +| ctx.initial[k].hi });
        return;
    }
    for (self.pairs.items) |*pair| {
        if (pair.bound == max) continue;
        const k = if (j == pair.slots[0]) pair.slots[1] else if (j == pair.slots[1]) pair.slots[0] else continue;
        const old = p.globals.get(j) orelse ctx.globals[j];
        const other = p.globals.get(k) orelse ctx.globals[k];
        const total = contribution(p, p.atExit(value), p.atExit(other), old, pair.initial) orelse continue;
        pair.bound = @max(pair.bound, total.hi);
        if (total.hi == 0) continue;
        for (pair.slack, 0..) |*slack, m| {
            const capacity = @as(u64, p.pages[m]) * page;
            var room = (capacity + 1) -| total.hi;
            if (total.span) |s| if (s.memory == m) {
                room = @max(room, s.bytes + 1);
            };
            if (total.nonzero_span) |s| if (s.memory == m) {
                room = @max(room, s.bytes + 1);
            };
            slack.* = @min(slack.*, room);
        }
    }
}

pub fn strengthen(self: *Balance, funcs: anytype, memories: anytype, base: anytype, globals: []Value, use_prior: bool) !void {
    if (self.pairs.items.len == 0) return;
    self.checking = true;

    for (self.pairs.items) |*pair| {
        pair.slack = try self.a.alloc(u64, memories.len);
        for (pair.slack, memories) |*slack, mem| {
            slack.* = if (pair.bound == 0) (1 << 32) else (@as(u64, mem.lo) * page + 1) -| pair.bound;
        }
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        for (body.code.items) |ins| {
            if (ins.op != 36) continue;
            if (self.tracked(ins.arg)) break;
        } else continue;
        _ = scratch.reset(.retain_capacity);
        var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
        var ctx = base;
        ctx.at = i;
        ctx.balance = self;
        try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
    };
    for (self.pairs.items) |*pair| pair.initial = undefined;
    self.publish(globals, memories);
}

pub fn publish(self: *Balance, globals: []Value, memories: anytype) void {
    for (self.pairs.items) |*pair| {
        for (pair.slots) |j| {
            const v = &globals[j];
            v.intersect(0, pair.bound);
            if (pair.bound == max or v.hi == 0) continue;
            for (pair.slack, memories, 0..) |room, mem, m| {
                if (room <= (@as(u64, mem.lo) * page + 1) -| v.hi) continue;
                if (v.nonzero_span == null or (v.nonzero_span.?.memory == m and room - 1 > v.nonzero_span.?.bytes))
                    v.nonzero_span = .{ .memory = @intCast(m), .bytes = room - 1 };
            }
        }
    }
}

// The index on a symbol describes its origin. It is not enough to
// identify the current contents after an intervening write.
pub fn sumBound(p: *State, x: Value, y: Value) u32 {
    const a = x.expr orelse return max;
    const b = y.expr orelse return max;
    const j = a.global_index orelse return max;
    const k = b.global_index orelse return max;
    if (j == k) return max;
    for (p.balances) |pair| {
        if (pair.slots[0] != @min(j, k) or pair.slots[1] != @max(j, k)) continue;
        if ((p.globals.get(j) orelse return max).expr != a or
            (p.globals.get(k) orelse return max).expr != b) return max;
        return pair.bound;
    }
    return max;
}

fn tracked(self: *Balance, j: u32) bool {
    for (self.pairs.items) |pair| if (pair.slots[0] == j or pair.slots[1] == j) return true;
    return false;
}
