//! Compare two unsigned physical endpoints as mathematical sums. A
//! wrapped address may decrease the requested end, but a wrapped limit
//! cannot be widened to its unwrapped sum without excluding carry.
const proof = @import("proof.zig");
const State = proof.State;
const Expr = proof.Expr;
const Value = proof.Value;
const same = State.same;
const Side = enum { request, capacity };

const Terms = struct {
    values: [8]*const Expr = undefined,
    len: u8 = 0,
    fixed: u64 = 0,

    fn add(t: *Terms, e: *const Expr) bool {
        if (e.op == 65) {
            t.fixed += e.value;
            return true;
        }
        if (t.len == t.values.len) return false;
        t.values[t.len] = e;
        t.len += 1;
        return true;
    }
    fn remove(t: *Terms, i: usize) void {
        t.len -= 1;
        t.values[i] = t.values[t.len];
    }
};

const Comparison = struct {
    request: Terms = .{},
    capacity: Terms = .{},

    // Cancel identical terms first. Each remaining term can pay for at
    // most one comparison, even when several guards mention it.
    fn cancel(c: *Comparison, p: *State) void {
        var i: usize = 0;
        outer: while (i < c.request.len) {
            const x = c.request.values[i];
            for (c.capacity.values[0..c.capacity.len], 0..) |y, j| {
                if (!same(x, y)) continue;
                c.request.remove(i);
                c.capacity.remove(j);
                continue :outer;
            }
            i += 1;
        }
        i = 0;
        while (i < c.request.len) {
            const x = c.request.values[i];
            var best: ?usize = null;
            var gap: u32 = 0;
            for (p.guards.items) |g| {
                const order = g.unsigned() orelse continue;
                const lower = if (State.atMost(x, order.left)) order.right else if (order.equal and State.atMost(x, order.right)) order.left else continue;
                for (c.capacity.values[0..c.capacity.len], 0..) |y, j| {
                    if (!State.atMost(lower, y)) continue;
                    // Several guards may compare the same terms. Keep
                    // the strongest gap, without adding it twice.
                    const step = order.minimumGap();
                    if (best == null or gap < step) {
                        best = j;
                        gap = step;
                    }
                }
            }
            if (best) |j| {
                c.request.remove(i);
                c.capacity.remove(j);
                c.capacity.fixed += gap;
            } else i += 1;
        }
    }
    fn prove(c: Comparison, p: *State, budget: *u8) bool {
        if (budget.* == 0) return false;
        budget.* -= 1;
        var rest = c;
        rest.cancel(p);
        var cost = rest.request.fixed;
        var room = rest.capacity.fixed;
        for (rest.request.values[0..rest.request.len]) |x| cost += p.bounds(x).hi;
        for (rest.capacity.values[0..rest.capacity.len]) |x| room += p.bounds(x).lo;
        if (cost <= room) return true;
        // Compare matched products before decomposing sums further.
        for (rest.request.values[0..rest.request.len], 0..) |x, i| {
            for (rest.capacity.values[0..rest.capacity.len], 0..) |y, j| {
                if (budget.* == 0) return false;
                const gap = @import("proof_strides.zig").slack(p, x, y) orelse continue;
                var next = rest;
                next.request.remove(i);
                next.capacity.remove(j);
                next.capacity.fixed += gap.bytes;
                if (gap.unit) |unit| if (!next.capacity.add(unit)) continue;
                if (next.prove(p, budget)) return true;
            }
        }
        // Subtraction on the requested side needs an unsigned lower
        // bound. On the capacity side a borrow only increases the word.
        inline for (.{ Side.request, Side.capacity }) |side| {
            const request = side == .request;
            const terms = if (request) rest.request else rest.capacity;
            for (terms.values[0..terms.len], 0..) |e, i| {
                if (budget.* == 0) return false;
                if (e.op != 106 and e.op != 107 and e.op != (if (request) proof.min_u else proof.max_u)) continue;
                const a = e.a.?;
                const b = e.b.?;
                var next = rest;
                const here = if (request) &next.request else &next.capacity;
                const other = if (request) &next.capacity else &next.request;
                here.remove(i);
                if (e.op == 106) {
                    if (!request and !p.excludesCarry(e, p.bounds(a), p.bounds(b))) continue;
                    if (here.add(a) and here.add(b) and next.prove(p, budget)) return true;
                } else if (e.op == 107) {
                    if (request and !@import("proof_inclusion.zig").ordered(p, b, a)) continue;
                    if (here.add(a) and other.add(b) and next.prove(p, budget)) return true;
                } else {
                    // Either operand bounds a minimum from above or a
                    // maximum from below. Never assume which was selected.
                    const saved = here.*;
                    if (here.add(a) and next.prove(p, budget)) return true;
                    here.* = saved;
                    if (here.add(b) and next.prove(p, budget)) return true;
                }
            }
        }
        return false;
    }
};

pub fn covers(p: *State, mem: u32, base: Value, offset: u32, width: Value) bool {
    const addr = base.expr orelse return false;
    const len = width.expr orelse return false;
    var request = Terms{ .fixed = offset };
    if (!request.add(addr) or !request.add(len)) return false;
    var budget: u8 = 96;
    for (p.ranges.items) |r| {
        if (r.mem != mem) continue;
        var c = Comparison{ .request = request };
        if (c.capacity.add(r.base) and c.capacity.add(r.width) and c.prove(p, &budget)) return true;
        if (budget == 0) break;
    }
    budget = 96;
    for (p.facts.items) |fact| {
        if (fact.mem != mem) continue;
        var c = Comparison{ .request = request, .capacity = .{ .fixed = fact.finish } };
        if (c.capacity.add(fact.base orelse continue) and c.prove(p, &budget)) return true;
        if (budget == 0) break;
    }
    return false;
}

test "strict order preserves the common alignment of a dynamic inner dimension" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "aligned", 2, 2);
    const base = try p.get(0);
    const i = try p.get(1);
    const count = try p.symbolic(.{ .lo = 1, .hi = 1024 });
    const stride = try p.symbolic(.{ .lo = 32, .hi = 256, .alignment = 5 });
    const lane = try p.symbolic(.{ .alignment = 3 });
    const bytes = try p.binary(108, count, stride);
    const row = try p.binary(106, base, try p.binary(108, i, stride));
    const addr = try p.binary(106, row, lane);
    const chunk = try p.literal(8);
    try p.ranges.append(report.a, .{ .mem = 0, .base = base.expr.?, .width = bytes.expr.? });
    try p.assume(try p.binary(73, i, count), true);
    try p.assume(try p.binary(77, lane, stride), true);
    try std.testing.expect(!covers(&p, 0, addr, 0, chunk));
    try p.assume(try p.binary(73, lane, stride), true);
    try std.testing.expect(covers(&p, 0, addr, 0, chunk));
    try std.testing.expect(!covers(&p, 0, addr, 1, chunk));
    try std.testing.expect(!covers(&p, 1, addr, 0, chunk));
}

test "endpoint order handles a clamped remainder only when subtraction cannot borrow" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "clamp", 4, 4);
    p.pages = try report.a.dupe(u32, &.{ 1, 1 });
    p.ceilings = try report.a.dupe(u32, &.{ 65536, 65536 });
    const b = try p.get(0);
    const n = try p.get(1);
    const d = try p.get(2);
    const limit = try p.get(3);
    const addr = try p.binary(106, b, d);
    const left = try p.binary(107, n, d);
    const clamped = try p.select(left, limit, try p.binary(73, left, limit));
    try p.ranges.append(report.a, .{ .mem = 0, .base = b.expr.?, .width = n.expr.? });
    try std.testing.expect(!covers(&p, 0, addr, 0, clamped));
    try p.assume(try p.binary(77, d, n), true);
    try std.testing.expect(covers(&p, 0, addr, 0, clamped));
    try std.testing.expect(!covers(&p, 0, addr, 1, clamped));
    try std.testing.expect(!covers(&p, 1, addr, 0, clamped));
}

test "endpoint order requires separate evidence for both summands and carry" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "limits", 4, 4);
    const x = try p.get(0);
    const y = try p.get(1);
    const a = try p.get(2);
    const b = try p.get(3);
    const total = try p.binary(106, a, b);
    try p.facts.append(report.a, .{ .mem = 0, .base = total.expr, .finish = 0, .minimum = 0, .implied = false });
    try p.assume(try p.binary(73, x, a), true);
    try p.assume(try p.binary(77, y, a), true);
    try std.testing.expect(!covers(&p, 0, x, 0, y));
    try p.assume(try p.binary(77, a, total), true);
    try std.testing.expect(!covers(&p, 0, x, 0, y));
    try p.assume(try p.binary(77, y, b), true);
    try std.testing.expect(covers(&p, 0, x, 1, y));
    try std.testing.expect(!covers(&p, 0, x, 2, y));
}

test "a guarded remainder pays for complete elements only with a nonwrapping capacity" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "products", 3, 3);
    const i = try p.get(0);
    const n = try p.get(1);
    const base = try p.get(2);
    const stride = try p.literal(12);
    const at = try p.binary(106, base, try p.binary(108, stride, i));
    const total = try p.binary(108, n, stride);
    const width = try p.literal(4);
    // A wrapped product alone says nothing about how many entries fit.
    try p.ranges.append(report.a, .{ .mem = 0, .base = base.expr.?, .width = total.expr.? });
    try p.assume(try p.binary(79, try p.binary(107, n, i), try p.literal(3)), true);
    try std.testing.expect(!covers(&p, 0, at, 32, width));
    try p.assume(try p.binary(77, n, try p.literal(1000)), true);
    try std.testing.expect(!covers(&p, 0, at, 32, width));
    try p.assume(try p.binary(77, i, n), true);
    try std.testing.expect(covers(&p, 0, at, 32, width));
    try std.testing.expect(!covers(&p, 0, at, 33, width));
}
