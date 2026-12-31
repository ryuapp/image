//! Project unsigned comparisons onto a linear address difference.
//! For a guard G <= 0 and multiplier k >= 0, F <= F - kG.
//! Use the original box for each comparison, so constraints never
//! spend the same interval twice. A wrapped operand stays opaque.
const std = @import("std");
const proof = @import("proof.zig");
const Op = @import("proof_ir.zig").Op;
const arithmetic = @import("proof_arithmetic.zig");
const affine = @import("proof_affine.zig");
const State = proof.State;
const Expr = proof.Expr;
const Interval = affine.Interval;
const max = std.math.maxInt(u32);
const Cut = @This();

// Resolve operands by the immutable condition, never by a local number
// or by comparing intervals. Unrelated joins keep their full range.
pub const Arm = struct {
    condition: ?*const Expr = null,
    taken: bool = false,

    pub fn resolve(self: Arm, e: *const Expr) *const Expr {
        const c = e.choice orelse return e;
        if (!State.same(self.condition, c.condition)) return e;
        return (if (self.taken) c.yes.expr else c.no.expr) orelse e;
    }

    pub fn order(self: Arm, guard: proof.Guard) ?proof.Guard.Order {
        var edge = guard.unsigned() orelse return null;
        if (self.condition != null) {
            edge.left = self.resolve(edge.left);
            edge.right = self.resolve(edge.right);
        }
        return edge;
    }
};

const Term = struct {
    atom: *const Expr,
    scale: i64,
    objective: i64 = 0,
    lo: u32 = 0,
    hi: u32 = 0,
};

terms: [26]Term = undefined,
n: usize = 0,
bias: i128,
expanded: bool = false,
visits: u8 = 0,

// A single scan compares several endpoints with the same guards and
// local bounds. Exactness belongs to the expression, not to its
// coefficient in a particular cut. Never retain it across state changes.
pub const Scan = struct {
    const slots = 64;
    // An address scan compares one expression with a sequence of facts.
    // Its state is immutable, so expand each comparison only once. Keep
    // only the constraint, never its projection onto a specific address.
    const Record = struct { first: usize, count: usize, bias: i128 };
    records: [32]Record = undefined,
    terms: [64]Term = undefined,
    prepared: u32 = 0,
    used: usize = 0,
    projections: affine.Projections = .{},
    by_atom: [32]u64 = undefined,
    mapped: bool = false,
    limits: [slots]struct { atom: *const Expr, interval: affine.Interval } = undefined,
    bounded: u64 = 0,
    gaps: [slots]u32 = undefined,
    measured: u64 = 0,
    edges: [2][32]u64 = undefined,
    indexed: bool = false,
    keys: [slots]*const Expr = undefined,
    valid: u64 = 0,
    values: u64 = 0,

    pub fn limitsOf(cache: ?*Scan, p: *State, atom: *const Expr) affine.Interval {
        const s = cache orelse return limitsOfUncached(p, atom);
        // Arena objects are regularly spaced. Indexing by alignment alone
        // maps a whole expression tree to just a few slots. Keep the key
        // exact and probe neighbours before evicting the home entry.
        const home = indexOf(atom);
        var i = home;
        for (0..4) |_| {
            if (s.bounded & (@as(u64, 1) << i) == 0) break;
            if (s.limits[i].atom == atom) return s.limits[i].interval;
            i +%= 1;
        } else i = home;
        const interval = limitsOfUncached(p, atom);
        s.limits[i] = .{ .atom = atom, .interval = interval };
        s.bounded |= @as(u64, 1) << i;
        return interval;
    }

    fn indexOf(atom: *const Expr) u6 {
        const word = @intFromPtr(atom) / @alignOf(Expr);
        return @truncate((word *% 0x9e3779b9) >> 26);
    }

    fn limitsOfUncached(p: *State, atom: *const Expr) affine.Interval {
        const v = affine.termBounds(p, atom);
        return .{ .lo = v.lo, .hi = v.hi };
    }

    fn gap(cache: ?*Scan, order: proof.Guard.Order, i: usize) u32 {
        const s = cache orelse return order.minimumGap();
        if (i >= slots) return order.minimumGap();
        const bit = @as(u64, 1) << @intCast(i);
        if (s.measured & bit == 0) {
            s.gaps[i] = order.minimumGap();
            s.measured |= bit;
        }
        return s.gaps[i];
    }

    // Preserve guard order within a bucket. Structural equality still
    // decides every substitution and the unindexed tail is always read.
    fn related(s: *Scan, p: *State, atom: *const Expr, right: bool) u64 {
        if (!s.indexed) {
            for (&s.edges) |*row| @memset(row, 0);
            for (p.guards.items[0..@min(p.guards.items.len, slots)], 0..) |guard, i| {
                const e = guard.unsigned() orelse continue;
                const bit = @as(u64, 1) << @intCast(i);
                s.edges[0][bucket(e.left)] |= bit;
                s.edges[1][bucket(e.right)] |= bit;
            }
            s.indexed = true;
        }
        return s.edges[@intFromBool(right)][bucket(atom)];
    }

    // Transpose the support relation once per immutable state. A guard
    // is a candidate if either side mentions an atom of the objective.
    // Collisions only add work. Always examine the unindexed suffix.
    pub const Candidates = struct {
        bits: u64 = 0,
        tail: usize = 0,

        pub fn next(it: *Candidates, len: usize) ?usize {
            if (it.bits != 0) {
                const i = @ctz(it.bits);
                it.bits &= it.bits - 1;
                return i;
            }
            if (it.tail >= len) return null;
            it.tail += 1;
            return it.tail - 1;
        }
    };

    pub fn candidates(s: *Scan, p: *State, f: *const affine) Candidates {
        if (!s.mapped) {
            @memset(&s.by_atom, 0);
            for (p.guards.items[0..@min(slots, p.guards.items.len)], 0..) |g, i| {
                const order = g.unsigned() orelse continue;
                var atoms = support(order.left) | support(order.right);
                while (atoms != 0) : (atoms &= atoms - 1)
                    s.by_atom[@ctz(atoms)] |= @as(u64, 1) << @intCast(i);
            }
            s.mapped = true;
        }
        var bits: u64 = 0;
        for (f.terms[0..f.count]) |term| {
            if (term.coefficient != 0) bits |= s.by_atom[bucket(term.atom)];
        }
        return .{ .bits = bits, .tail = slots };
    }

    fn constraint(s: *Scan, i: usize, c: *Cut, p: *State, g: proof.Guard.Order) bool {
        if (i >= s.records.len) return c.expand(p, g, s);
        const bit = @as(u32, 1) << @intCast(i);
        if (s.prepared & bit != 0) {
            const rec = s.records[i];
            if (rec.count == 0) return false;
            c.n = rec.count;
            c.bias = rec.bias;
            c.expanded = true;
            @memcpy(c.terms[0..c.n], s.terms[rec.first..][0..c.n]);
            return true;
        }
        if (!c.expand(p, g, s) or !c.expanded or c.n == 0) {
            s.records[i] = .{ .first = 0, .count = 0, .bias = 0 };
            s.prepared |= bit;
            return false;
        }
        if (s.used + c.n <= s.terms.len) {
            s.records[i] = .{ .first = s.used, .count = c.n, .bias = c.bias };
            @memcpy(s.terms[s.used..][0..c.n], c.terms[0..c.n]);
            s.used += c.n;
            s.prepared |= bit;
        }
        return true;
    }

    fn exact(scan: ?*Scan, p: *State, e: *const Expr, op: Op) bool {
        const index = indexOf(e);
        const bit = @as(u64, 1) << index;
        if (scan) |s| {
            if (s.valid & bit != 0 and s.keys[index] == e) return s.values & bit != 0;
        }
        const x = e.a.?;
        const y = e.b.?;
        const ok = if (op == .add) p.excludesCarry(e, p.bounds(x), p.bounds(y)) else arithmetic.ordered(p, y, x);
        if (scan) |s| {
            s.keys[index] = e;
            s.valid |= bit;
            s.values = (s.values & ~bit) | if (ok) bit else 0;
        }
        return ok;
    }
};

test "an immutable projection scan retains distinct bounds through collisions and eviction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "limits", 0, 0);
    var atoms: [Scan.slots * 3]*const Expr = undefined;
    for (&atoms, 0..) |*slot, i| {
        const low: u32 = @intCast(i);
        slot.* = (try p.symbolic(.{ .lo = low, .hi = low + 9 })).expr.?;
    }
    var s = Scan{};
    for (0..3) |round| {
        for (0..atoms.len) |j| {
            const i = if (round == 1) atoms.len - 1 - j else j;
            try std.testing.expectEqual(Scan.limitsOf(null, &p, atoms[i]), Scan.limitsOf(&s, &p, atoms[i]));
        }
    }
}

fn add(c: *Cut, p: *State, e: *const Expr, k: i64, scan: ?*Scan) bool {
    if (c.visits == 64) return false;
    c.visits += 1;
    if (e.op == 65) {
        c.bias += @as(i128, k) * e.value;
        return true;
    }
    if (Op.fromCode(e.op)) |op| switch (op) {
        .add, .sub => {
            const x = e.a.?;
            const y = e.b.?;
            if (Scan.exact(scan, p, e, op)) {
                c.expanded = true;
                return c.add(p, x, k, scan) and c.add(p, y, if (op == .add) k else -k, scan);
            }
        },
        .mul, .shl => if (scale(op, e)) |s| {
            if (s.factor == 0) return true;
            if (p.bounds(s.word).hi <= max / s.factor and @abs(k) <= max / s.factor) {
                c.expanded = true;
                return c.add(p, s.word, k * s.factor, scan);
            }
        },
        else => {},
    };
    for (c.terms[0..c.n]) |*t| if (State.same(t.atom, e)) {
        t.scale += k;
        return true;
    };
    if (c.n == c.terms.len) return false;
    c.terms[c.n] = .{ .atom = e, .scale = k };
    c.n += 1;
    return true;
}

fn extreme(k: i128, t: Term, high: bool) i128 {
    return k * if ((k > 0) == high) @as(i128, t.hi) else @as(i128, t.lo);
}

// The box optimum changes slope when a coefficient vanishes. Try
// those rational multipliers exactly. Only terms shared with the
// constraint need replacing. At most 26 bounded memory32 terms
// participate, with products of two coefficients and one word.
fn numerator(c: *const Cut, box: Interval, num: i128, den: i128, high: bool) i128 {
    var x = @as(i128, if (high) box.hi else box.lo) * den - c.bias * num;
    for (c.terms[0..c.n]) |t| {
        const old = t.objective * den;
        x += extreme(old - num * t.scale, t, high) - extreme(old, t, high);
    }
    return x;
}

const Scale = struct { word: *const Expr, factor: u32 };

fn scale(op: Op, e: *const Expr) ?Scale {
    const a = e.a.?;
    const b = e.b.?;
    if (op == .mul and a.op == 65) return .{ .word = b, .factor = a.value };
    if (b.op != 65) return null;
    return .{ .word = a, .factor = if (op == .shl) @as(u32, 1) << @truncate(b.value) else b.value };
}

fn expandable(e: *const Expr) bool {
    const op = Op.fromCode(e.op) orelse return false;
    return switch (op) {
        .add, .sub => true,
        .mul, .shl => scale(op, e) != null,
        else => false,
    };
}

// A comparison whose affine support is disjoint cannot narrow this
// objective. Check before looking for carry witnesses in the guard set.
fn touches(f: *const affine, e: *const Expr) bool {
    if (e.op == 65) return false;
    if (expandable(e)) return touches(f, e.a.?) or touches(f, e.b.?);
    return if (f.find(e)) |term| term.coefficient != 0 else false;
}

// A necessary condition for sharing an atom. Symbolic reads compare
// by identity. Composite expressions may be equal across allocations,
// so only their operator and size contribute to this filter. A bit
// collision always falls through to the full structural comparison.
fn bucket(e: *const Expr) u5 {
    const tag: usize = if (e.op == 32) @intFromPtr(e) / @alignOf(Expr) else @as(usize, e.size) *% 31 +% e.op;
    return @truncate((tag *% 0x9e3779b9) >> 19);
}

fn bitFor(e: *const Expr) u64 {
    return @as(u64, 1) << bucket(e);
}

fn support(e: *const Expr) u64 {
    if (e.op == 65) return 0;
    return bitFor(e) | if (expandable(e)) support(e.a.?) | support(e.b.?) else @as(u64, 0);
}

fn expand(c: *Cut, p: *State, g: proof.Guard.Order, scan: ?*Scan) bool {
    return c.add(p, g.left, 1, scan) and c.add(p, g.right, -1, scan);
}

pub fn project(f: *const affine, p: *State, g: proof.Guard.Order, box: Interval, result: *Interval, scan: ?*Scan, arm: Arm, index: usize) void {
    // The ordinary state already narrowed simple comparisons. The
    // operands chosen for this arm can have new, narrower endpoints.
    if (arm.condition == null and !expandable(g.left) and !expandable(g.right)) return;
    if (!touches(f, g.left) and !touches(f, g.right)) return;
    var c = Cut{ .bias = 0 };
    if (scan != null and arm.condition == null) {
        if (!scan.?.constraint(index, &c, p, g)) return;
    } else if (!c.expand(p, g, scan)) return;
    if (!c.expanded and arm.condition == null) return;
    var shared: usize = 0;
    for (c.terms[0..c.n]) |*t| {
        // Reuse the exact atom whose bounds contributed to the box.
        if (f.find(t.atom)) |term| {
            t.atom = term.atom;
            t.objective = @as(i32, @bitCast(term.coefficient));
        }
        if (t.objective != 0) shared += 1;
    }
    if (shared == 0) return;
    c.bias += Scan.gap(scan, g, index);
    for (c.terms[0..c.n]) |*t| {
        const limits = Scan.limitsOf(scan, p, t.atom);
        t.lo = @intCast(limits.lo);
        t.hi = @intCast(limits.hi);
    }
    c.tighten(box, result, g.equal);
    if (shared == c.n or shared == f.count) return;
    // Eliminate a missing variable using an ordered pair. For example
    // x + n <= limit and i + gap <= n imply x + i + gap <= limit.
    // The substituted comparison is one-sided even for an equality.
    // Always project from the original box, never from a previous bound.
    for (c.terms[0..c.n]) |*t| {
        if (t.objective != 0 or t.scale == 0) continue;
        const old = t.*;
        var candidates = if (scan) |s| s.related(p, old.atom, old.scale > 0) else 0;
        var tail: usize = if (scan != null) Scan.slots else 0;
        next: while (candidates != 0 or tail < p.guards.items.len) {
            const j: usize = if (candidates != 0) blk: {
                const first = @ctz(candidates);
                candidates &= candidates - 1;
                break :blk first;
            } else blk: {
                tail += 1;
                break :blk tail - 1;
            };
            const guard = p.guards.items[j];
            const edge = arm.order(guard) orelse continue;
            const source = if (old.scale > 0) edge.right else edge.left;
            if (!State.same(source, old.atom)) continue;
            const target = if (old.scale > 0) edge.left else edge.right;
            const term = f.find(target) orelse continue;
            if (term.coefficient == 0) continue;
            for (c.terms[0..c.n]) |other| if (State.same(other.atom, target)) continue :next;
            const limits = Scan.limitsOf(scan, p, term.atom);
            t.* = .{ .atom = term.atom, .scale = old.scale, .lo = @intCast(limits.lo), .hi = @intCast(limits.hi), .objective = @as(i32, @bitCast(term.coefficient)) };
            const gap = @as(i128, @abs(old.scale)) * Scan.gap(scan, edge, j);
            c.bias += gap;
            c.tighten(box, result, false);
            c.bias -= gap;
            t.* = old;
        }
    }
}

// Intersect in rational coordinates before rounding. A cut which
// would cross the other endpoint must leave the interval unchanged.
// The positive denominator is the absolute value of an i64 scale.
fn intersect(result: *Interval, x: i128, den: i128, high: bool) void {
    const low = @as(i128, result.lo) * den;
    const upper = @as(i128, result.hi) * den;
    if (x < low or x > upper) return;
    if (high) {
        if (x < upper) result.hi = @intCast(@divFloor(x, den));
    } else {
        if (x > low) result.lo = @intCast(-@divFloor(-x, den));
    }
}

test "rational cuts preserve signed rounding at both ends including contradictory constraints" {
    for ([_]i128{ 1, 3, 1 << 31, 1 << 63 }) |den| {
        for ([_]i64{ std.math.minInt(i64), -17, -1, 0, 9, std.math.maxInt(i64) - 4 }) |base| {
            for ([_]i128{ -1, 0, 1, den - 1, den, 3 * den + 1, 4 * den, 4 * den + 1 }) |delta| {
                const x = @as(i128, base) * den + delta;
                for ([_]bool{ false, true }) |high| {
                    var got = Interval{ .lo = base, .hi = base + 4 };
                    var expected = got;
                    const rounded = if (high) @divFloor(x, den) else -@divFloor(-x, den);
                    if (rounded >= expected.lo and rounded <= expected.hi) {
                        if (high) expected.hi = @intCast(rounded) else expected.lo = @intCast(rounded);
                    }
                    intersect(&got, x, den, high);
                    try std.testing.expectEqual(expected, got);
                }
            }
        }
    }
}

fn tighten(c: *const Cut, box: Interval, result: *Interval, equal: bool) void {
    for (c.terms[0..c.n]) |t| {
        if (t.objective == 0 or t.scale == 0) continue;
        const den: i128 = @abs(t.scale);
        const num: i128 = if (t.scale > 0) t.objective else -t.objective;
        if (num > 0 or equal) {
            intersect(result, c.numerator(box, num, den, true), den, true);
        }
        if (num < 0 or equal) {
            intersect(result, c.numerator(box, num, den, false), den, false);
        }
    }
}
