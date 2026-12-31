//! Partition an immutable SSA word at the unsigned comparison boundaries
//! of its uses. Missing cuts lose precision, never values. A key tested
//! against UINT32_MAX needs 33 bits for the exclusive upper endpoint.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Domain = @This();
const limit = 32;

tests: [limit]Test = undefined,
len: usize = 0,

pub const Test = struct {
    arg: u32,
    value: u32 = 0,
    kind: enum { equality, below } = .equality,
    positive: bool,

    fn same(t: Test, other: Test) bool {
        return t.arg == other.arg and t.value == other.value and t.kind == other.kind;
    }

    // An instruction identity is stable only outside all enclosing loops.
    // In particular, two loads never share a key just because they read
    // the same address. A loop may still test a value computed before it.
    fn stable(s: SSA, g: Graph, code: []const Inst, v: u32) bool {
        if (v >= s.phi_start) return v - s.phi_start < s.params;
        return v != 0 and v <= code.len and code[v - 1].give == 1 and code[v - 1].op != 65 and !g.regions[v - 1].in_loop;
    }

    fn compare(s: SSA, g: Graph, code: []const Inst, op: u32, x: u32, y: u32, inverted: bool) ?Test {
        const left = s.copyRoot(x) orelse return null;
        const right = s.copyRoot(y) orelse return null;
        const swap = left <= code.len and code[left - 1].op == 65;
        const arg = if (swap) right else left;
        const k = if (swap) left else right;
        if (k > code.len or code[k - 1].op != 65 or !stable(s, g, code, arg)) return null;
        const value = code[k - 1].arg;
        if (op == 70 or op == 71) return .{ .arg = arg, .value = value, .positive = (op == 70) != inverted };
        // Normalize unsigned comparisons to x < boundary or its complement.
        const below = (op == 73 or op == 77) != swap;
        const strict = op == 73 or op == 75;
        const boundary = if (below == strict) value else std.math.add(u32, value, 1) catch return null;
        if (boundary == 0) return null;
        if (boundary == 1) return .{ .arg = arg, .positive = below != inverted };
        return .{ .arg = arg, .value = boundary, .kind = .below, .positive = below != inverted };
    }

    pub fn identify(s: SSA, g: Graph, code: []const Inst, id: u32) ?Test {
        var v = s.copyRoot(id) orelse return null;
        var inverted = false;
        while (v <= code.len) {
            const use = s.uses[v - 1];
            switch (code[v - 1].op) {
                69 => {
                    const root = s.copyRoot(use.x) orelse break;
                    if (root >= v and root < s.phi_start) break;
                    v = root;
                    inverted = !inverted;
                },
                70, 71, 73, 75, 77, 79 => |op| {
                    if (compare(s, g, code, op, use.x, use.y, inverted)) |t| return t;
                    break;
                },
                else => break,
            }
        }
        if (!stable(s, g, code, v)) return null;
        return .{ .arg = v, .positive = inverted };
    }
};

pub fn record(d: *Domain, t: Test) void {
    for (d.tests[0..d.len]) |old| if (old.same(t)) return;
    if (d.len == limit) return;
    d.tests[d.len] = t;
    d.len += 1;
}

pub const Part = struct {
    arg: u32,
    low: u32,
    high: u32,

    pub fn decide(p: Part, predicate: ?Test) ?bool {
        const t = predicate orelse return null;
        if (p.arg != t.arg) return null;
        const yes = switch (t.kind) {
            .below => if (p.high < t.value) true else if (p.low >= t.value) false else return null,
            .equality => if (t.value < p.low or t.value > p.high) false else if (p.low == p.high) true else return null,
        };
        return yes == t.positive;
    }
};

pub const Cuts = struct {
    arg: u32,
    bounds: [2 * limit + 2]u64 = undefined,
    len: usize = 0,
    pos: usize = 1,

    pub fn next(c: *Cuts) ?Part {
        while (c.pos < c.len) {
            const lo = c.bounds[c.pos - 1];
            const stop = c.bounds[c.pos];
            c.pos += 1;
            if (lo < stop) return .{ .arg = c.arg, .low = @intCast(lo), .high = @intCast(stop - 1) };
        }
        return null;
    }
};

pub fn split(d: *const Domain, i: usize, lo: u32, hi: u32) ?Cuts {
    if (lo >= hi) return null;
    const arg = d.tests[i].arg;
    for (d.tests[0..i]) |old| if (old.arg == arg) return null;
    var c = Cuts{ .arg = arg };
    c.bounds[0] = lo;
    c.bounds[1] = @as(u64, hi) + 1;
    c.len = 2;
    for (d.tests[i..d.len]) |t| {
        if (t.arg != arg) continue;
        if (lo < t.value and t.value <= hi) {
            c.bounds[c.len] = t.value;
            c.len += 1;
        }
        if (t.kind == .equality and lo <= t.value and t.value < hi) {
            c.bounds[c.len] = t.value + 1;
            c.len += 1;
        }
    }
    if (c.len == 2) return null;
    std.mem.sort(u64, c.bounds[0..c.len], {}, std.sort.asc(u64));
    return c;
}

test "unsigned guard partitions retain both extremes and every overlapping threshold" {
    const max = std.math.maxInt(u32);
    var d = Domain{};
    d.record(.{ .arg = 1, .value = 0, .positive = true });
    d.record(.{ .arg = 1, .value = 9, .kind = .below, .positive = true });
    d.record(.{ .arg = 1, .value = 9, .positive = false });
    d.record(.{ .arg = 1, .value = max, .positive = true });
    d.record(.{ .arg = 2, .value = 3, .positive = true });
    var cuts = d.split(0, 0, max).?;
    for ([_]u32{ 0, 1, 9, 10, max }, [_]u32{ 0, 8, 9, max - 1, max }) |lo, hi| {
        const part = cuts.next().?;
        try std.testing.expectEqual(lo, part.low);
        try std.testing.expectEqual(hi, part.high);
        try std.testing.expectEqual(hi < 9, part.decide(d.tests[1]).?);
        try std.testing.expectEqual(lo != 9, part.decide(d.tests[2]).?);
        try std.testing.expect(part.decide(d.tests[4]) == null);
    }
    try std.testing.expect(cuts.next() == null);
    try std.testing.expect(d.split(1, 0, max) == null);
    try std.testing.expect((Part{ .arg = 1, .low = 0, .high = max }).decide(d.tests[2]) == null);
}
