//! Abstract values, immutable expression identities and their page alternatives.
const std = @import("std");
const Ir = @import("proof_ir.zig");
const State = @import("proof.zig").State;
const max = std.math.maxInt(u32);
const A = std.mem.Allocator;
// A static allocation call, not an invocation number. Matching sites
// can denote distinct dynamic allocations on different loop iterations.
pub const AllocationCall = struct {
    function_index: u32,
    instruction_index: u32,

    pub fn common(x: ?AllocationCall, y: ?AllocationCall) ?AllocationCall {
        return if (std.meta.eql(x, y)) x else null;
    }
};
pub const Displacement = struct {
    origin: ?AllocationCall = null,
    memory: u32,
    epoch: usize,
    extent: *const Expr,
    delta: *const Expr,
    previous: ?*const Displacement = null,
    before: ?Borrow = null,
    depth: u8 = 1,
};
pub const TupleSlot = struct {
    pub const Region = struct { memory: u32, width: usize };
    pub const Interval = struct { lo: u32, hi: u32 };
    value: Value,
    alternatives: []const Interval = &.{},
    length: ?usize = null,
    // The sibling width describes physical capacity only. It can outlive
    // the allocation and is meaningful only inside this complete tuple.
    region: ?Region = null,

    pub fn overlaps(slot: TupleSlot, key: Value) bool {
        if (slot.value.hi < key.lo or slot.value.lo > key.hi) return false;
        if (slot.alternatives.len == 0) return true;
        for (slot.alternatives) |a| if (a.lo <= key.hi and a.hi >= key.lo) return true;
        return false;
    }
};
pub const TupleRow = struct { slots: []TupleSlot, pages: []u32 };
pub const Tagged = struct {
    callers: usize,
    symbols: []const *const Expr,
    rows: []const TupleRow,
    epochs: [64]usize,
};
pub const Choice = struct { condition: *const Expr, yes: Value, no: Value };
pub const Expr = struct {
    choice: ?*const Choice = null,
    tagged: ?*const Tagged = null,
    page_memory: ?u32 = null,
    global_index: ?u32 = null,
    result_cases: []const PageCases.Case = &.{},
    op: u16,
    a: ?*const Expr = null,
    b: ?*const Expr = null,
    value: u32 = 0,
    size: u32 = 1,
    lo: u32 = 0,
    hi: u32 = max,
    zeros: u5 = 0,
};
// Known low bits give the address residue within a page, including
// non-zero residues that ordinary power-of-two alignment cannot express.
pub const Residue = struct {
    bits: u5,
    low: u32,
    pub fn of(e: *const Expr) Residue {
        if (e.op == 65) return .{ .bits = 16, .low = e.value & 65535 };
        const fallback = Residue{ .bits = e.zeros, .low = 0 };
        if (e.op < 106 or e.op > 116 or e.a == null or e.b == null) return fallback;
        const x = of(e.a.?);
        const y = of(e.b.?);
        var n = @min(x.bits, y.bits);
        const low = switch (e.op) {
            106 => x.low +% y.low,
            107 => x.low -% y.low,
            108 => blk: {
                const ax = @min(x.bits, @ctz(x.low));
                const ay = @min(y.bits, @ctz(y.low));
                n = @intCast(@min(16, x.bits +| ay, y.bits +| ax));
                break :blk x.low *% y.low;
            },
            113 => x.low & y.low,
            114 => x.low | y.low,
            115 => x.low ^ y.low,
            116 => blk: {
                if (y.bits < 5) return fallback;
                const shift: u5 = @truncate(y.low);
                n = @min(16, x.bits +| shift);
                break :blk x.low << shift;
            },
            else => return fallback,
        };
        if (n <= e.zeros) return fallback;
        return .{ .bits = n, .low = low & ((@as(u32, 1) << n) - 1) };
    }
};
const Borrow = struct {
    memory: u32,
    bytes: u32,
    epoch: usize,
    extent: ?*const Expr = null,
    origin: ?AllocationCall = null,
};
const Growth = struct { mem: u32, bytes: u64 };
// Capacity is monotone in memory32. This fact says nothing about
// reservation ownership, so it survives invalidation of a borrow.
const Span = struct { memory: u32, bytes: u64 };
// A lower bound relative to an immutable SSA value. Unlike an exact
// expression this can survive loss of the dynamic part of a sum.
pub const Lower = struct {
    base: *const Expr,
    delta: u32,
    // Independently guaranteed dynamic prefix. Do not add it to delta.
    width: ?*const Expr = null,

    fn from(v: Value) ?Lower {
        if (v.lower) |l| return l;
        const id = v.expr orelse return null;
        return if (id.op == 65) null else .{ .base = id, .delta = 0 };
    }

    pub fn add(x: Value, y: Value) ?Lower {
        if (x.hi > max - y.hi) return null;
        const prefer_y = (y.span != null and x.span == null) or
            (x.span == null and x.lower == null and y.lower != null);
        for ([_]Value{ x, y }, [_]Value{ y, x }) |first, second| {
            const root = if (prefer_y) second else first;
            const offset = if (prefer_y) first else second;
            const l = from(root) orelse continue;
            if (l.delta > max - offset.lo) continue;
            var width = l.width;
            if (width == null and offset.hi != offset.lo) width = offset.expr;
            return .{ .base = l.base, .delta = l.delta + offset.lo, .width = width };
        }
        return null;
    }

    pub fn common(x: Value, y: Value) ?Lower {
        if (x.lower == null and y.lower == null) return null;
        const a = from(x) orelse return null;
        const b = from(y) orelse return null;
        if (a.base != b.base) return null;
        return .{ .base = a.base, .delta = @min(a.delta, b.delta), .width = if (a.width == b.width) a.width else null };
    }
};
pub const Value = struct {
    lower: ?Lower = null,
    span: ?Span = null,
    nonzero_span: ?Span = null,
    nonzero_borrow: ?Borrow = null,
    // Guaranteed low zero bits, capped at memory32 page alignment.
    alignment: u5 = 0,
    borrow: ?Borrow = null,
    grown: ?Growth = null,
    growth: ?Growth = null,
    lo: u32 = 0,
    hi: u32 = max,
    expr: ?*const Expr = null,
    below: ?*const Expr = null,
    // One-way implication on the low word of an unsigned wide comparison.
    on_false: ?*const Expr = null,
    displacement: ?*const Displacement = null,
    pub fn intersect(v: *Value, lo: u32, hi: u32) void {
        if (@max(lo, v.lo) <= @min(hi, v.hi)) {
            v.lo = @max(lo, v.lo);
            v.hi = @min(hi, v.hi);
        }
    }
    // Wide integers retain only their low word in the address domain.
    // An unknown high word can add up to 32 set bits, change the leading
    // count, or change the trailing count only when the low word is zero.
    pub fn bitCount(v: Value, op: u16) Value {
        const wide = op >= 121;
        const high: u32 = if (wide) 32 else 0;
        const kind = if (wide) op - 121 else op - 103;
        const leading: u32 = @clz(v.hi);
        const trailing: u32 = if (v.hi == 0) 32 else v.zeros();
        if (v.lo == v.hi) {
            const n: u32 = switch (kind) {
                0 => @clz(v.lo),
                1 => @ctz(v.lo),
                2 => @popCount(v.lo),
                else => unreachable,
            };
            return switch (kind) {
                0 => .{ .lo = if (wide) 0 else n, .hi = n + high },
                1 => .{ .lo = n, .hi = if (v.hi == 0) n + high else n },
                else => .{ .lo = n, .hi = n + high },
            };
        }
        return switch (kind) {
            0 => .{ .lo = if (wide) 0 else leading, .hi = high + @as(u32, @clz(v.lo)) },
            1 => .{ .lo = trailing, .hi = if (v.lo == 0) 32 + high else 31 - leading },
            2 => .{ .lo = @intFromBool(v.lo != 0), .hi = high + (32 - leading -| trailing) },
            else => unreachable,
        };
    }
    // Both the affine and solver paths need the extent at the origin
    // of the displacement chain. An expired chain cannot be rescued by
    // a separate borrow of the current address.
    pub fn liveExtent(v: Value, p: *const State, memory: u32) ?*const Expr {
        if (v.displacement) |d| {
            if (d.memory != memory or d.epoch != p.version(memory)) return null;
            return d.extent;
        }
        const loan = v.borrow orelse return null;
        if (loan.memory != memory or loan.epoch != p.version(memory)) return null;
        return loan.extent;
    }

    pub fn zeros(v: Value) u5 {
        return if (v.lo == v.hi) @intCast(@min(16, @ctz(v.lo))) else v.alignment;
    }
    pub fn summary(v: Value) Value {
        return .{ .lo = v.lo, .hi = v.hi, .span = v.span, .nonzero_span = v.nonzero_span, .alignment = v.zeros() };
    }
    // Zero is a legal address. Keep a conditional fact separate until
    // the consuming path establishes that this value is nonzero.
    fn nonzeroSpan(x: Value, y: Value) ?Span {
        if (x.hi == 0) return y.nonzero_span orelse y.span;
        if (y.hi == 0) return x.nonzero_span orelse x.span;
        if (x.nonzero_span == null and y.nonzero_span == null) return null;
        const a = x.nonzero_span orelse x.span orelse return null;
        const b = y.nonzero_span orelse y.span orelse return null;
        if (a.memory != b.memory) return null;
        return .{ .memory = a.memory, .bytes = @min(a.bytes, b.bytes) };
    }
    pub fn nonzeroBorrow(x: Value, y: Value) ?Borrow {
        if (x.hi == 0) return y.nonzero_borrow orelse y.borrow;
        if (y.hi == 0) return x.nonzero_borrow orelse x.borrow;
        if (x.nonzero_borrow == null and y.nonzero_borrow == null) return null;
        return commonBorrow(x.nonzero_borrow orelse x.borrow, y.nonzero_borrow orelse y.borrow, .expression);
    }

    // A join can retain the common prefix even when it loses the
    // allocating call. Across loop iterations, only an identical
    // expression node may name the same extent.
    pub fn commonBorrow(x: ?Borrow, y: ?Borrow, comptime match: enum { identity, expression }) ?Borrow {
        const a = x orelse return null;
        const b = y orelse return null;
        if (a.memory != b.memory or a.epoch != b.epoch) return null;
        const equal = switch (match) {
            .identity => a.extent == b.extent,
            .expression => State.same(a.extent, b.extent),
        };
        return .{
            .memory = a.memory,
            .epoch = a.epoch,
            .bytes = @min(a.bytes, b.bytes),
            .origin = AllocationCall.common(a.origin, b.origin),
            .extent = if (equal) a.extent else null,
        };
    }
    pub fn join(v: *Value, x: Value) void {
        v.lower = null;
        v.nonzero_span = nonzeroSpan(v.*, x);
        v.alignment = @min(v.zeros(), x.zeros());
        v.lo = @min(v.lo, x.lo);
        v.hi = @max(v.hi, x.hi);
        if (v.span) |*a| {
            if (x.span) |b| {
                if (a.memory == b.memory) {
                    a.bytes = @min(a.bytes, b.bytes);
                    return;
                }
            }
            v.span = null;
        }
    }
};
pub const min_u = @backingInt(Ir.Op.min_u);
pub const max_u = @backingInt(Ir.Op.max_u);
pub const Guard = struct {
    expr: *const Expr,
    taken: bool,
    induction_bound: bool = false,

    pub const Order = struct {
        left: *const Expr,
        right: *const Expr,
        step: u32,
        equal: bool,

        // The nonnegative difference right-left has a fixed residue
        // modulo the common alignment. For strict order, a zero residue
        // leaves at least one complete unit between the two endpoints.
        pub fn minimumGap(order: Order) u32 {
            if (order.equal) return 0;
            const a = Residue.of(order.left);
            const b = Residue.of(order.right);
            const Phase = @import("proof_residues.zig").Phase;
            const x = Phase{ .bits = a.bits, .residue = a.low };
            return @intCast(x.minimumGap(.{ .bits = b.bits, .residue = b.low }, order.step != 0));
        }
    };

    // Normalize the observed edge to left + step <= right over the
    // unsigned integers. Signed order is not order on memory32 offsets.
    pub const Comparison = struct { reverse: bool, step: u32, equal: bool };
    // Signed ordering is unsigned ordering after flipping the sign bit.
    // An interval crossing that boundary maps to two disjoint pieces.
    // Clip each separately before taking the unsigned hull.
    pub fn signedBounds(v: *Value, lo: u32, hi: u32) void {
        const sign = @as(u32, 1) << 31;
        const low = @max(v.lo, if (lo < sign) 0 else lo ^ sign);
        const high = @min(v.hi, hi ^ sign);
        const positive = hi >= sign and low <= high;
        const start = @max(v.lo, lo ^ sign);
        const end = @min(v.hi, if (hi >= sign) std.math.maxInt(u32) else hi ^ sign);
        const negative = lo < sign and start <= end;
        if (positive or negative)
            v.intersect(if (positive) low else start, if (negative) end else high);
    }
    pub fn signedOrder(v: Value) Value {
        const sign = @as(u32, 1) << 31;
        if (v.lo < sign and v.hi >= sign) return .{};
        return .{ .lo = v.lo ^ sign, .hi = v.hi ^ sign };
    }
    pub fn comparison(op: u16, taken: bool) ?Comparison {
        const equal = switch (op) {
            70 => if (taken) true else return null,
            71 => if (!taken) true else return null,
            73, 75, 77, 79 => false,
            else => return null,
        };
        return .{
            .reverse = (op == 75 or op == 79) == taken,
            .step = @intFromBool(!equal and ((op < 77) == taken)),
            .equal = equal,
        };
    }

    pub fn unsigned(g: Guard) ?Order {
        const e = g.expr;
        const cmp = comparison(e.op, g.taken) orelse return null;
        return .{
            .left = if (cmp.reverse) e.b.? else e.a.?,
            .right = if (cmp.reverse) e.a.? else e.b.?,
            .step = cmp.step,
            .equal = cmp.equal,
        };
    }
};
test "order gap respects unequal residues and the direction of comparison" {
    const lo = Expr{ .op = 32, .zeros = 5 };
    const hi = Expr{ .op = 32, .zeros = 3 };
    const three = Expr{ .op = 65, .value = 3 };
    const bumped = Expr{ .op = 106, .a = &hi, .b = &three };
    const cmp = Expr{ .op = 73, .a = &lo, .b = &bumped };
    const less = Guard{ .expr = &cmp, .taken = true };
    const ge = Guard{ .expr = &cmp, .taken = false };
    try std.testing.expectEqual(3, less.unsigned().?.minimumGap());
    try std.testing.expectEqual(5, ge.unsigned().?.minimumGap());
    const aligned = Expr{ .op = 73, .a = &lo, .b = &hi };
    try std.testing.expectEqual(8, (Guard{ .expr = &aligned, .taken = true }).unsigned().?.minimumGap());
    try std.testing.expectEqual(0, (Guard{ .expr = &aligned, .taken = false }).unsigned().?.minimumGap());
}

pub const Range = struct {
    mem: u32,
    base: *const Expr,
    width: *const Expr,

    pub fn partner(r: Range, value: *const Expr) ?*const Expr {
        if (State.same(r.base, value)) return r.width;
        if (State.same(r.width, value)) return r.base;
        return null;
    }

    pub fn mentions(r: Range, condition: *const Expr) bool {
        if (condition.op >= 70 and condition.op <= 79)
            return r.partner(condition.a.?) != null or r.partner(condition.b.?) != null;
        return r.partner(condition) != null;
    }
};
// A global read observes its initializer or a value installed by a writer.
// Page counts at the point of the write remain valid lower bounds even
// across calls. Unknown or exported globals have a full-range initializer.
pub const PageCases = struct {
    pub const limit = 64;
    const Case = struct { lo: u32, hi: u32, pages: []u32 };
    rows: []std.ArrayList(Case) = &.{},
    pub fn empty(a: std.mem.Allocator, n: usize) !PageCases {
        const rows = try a.alloc(std.ArrayList(Case), n);
        @memset(rows, .empty);
        return .{ .rows = rows };
    }
    pub fn init(a: std.mem.Allocator, initial: []const Value, memories: anytype) !PageCases {
        const cases = try empty(a, initial.len);
        const pages = try a.alloc(u32, @min(64, memories.len));
        for (pages, 0..) |*v, i| v.* = memories[i].lo;
        for (initial, 0..) |v, j| try cases.record(a, j, v, pages);
        return cases;
    }
    pub fn record(self: PageCases, a: std.mem.Allocator, j: usize, v: Value, pages: []const u32) !void {
        const row = &self.rows[j];
        for (row.items, 0..) |*entry, i| {
            if (i != limit - 1 and (entry.lo != v.lo or entry.hi != v.hi)) continue;
            entry.lo = @min(entry.lo, v.lo);
            entry.hi = @max(entry.hi, v.hi);
            for (entry.pages, 0..) |*n, k| n.* = @min(n.*, pages[k]);
            return;
        }
        try row.append(a, .{ .lo = v.lo, .hi = v.hi, .pages = try a.dupe(u32, pages[0..@min(64, pages.len)]) });
    }
    // An unconstrained backedge may overlap several precise seeds.
    // Cut at definition endpoints before induction, meeting the page
    // counts of *all* covering rows. Use a wide exclusive end so the
    // interval containing maxInt(u32) participates normally.
    pub fn partition(self: PageCases, a: A) !void {
        for (self.rows) |*list| {
            const rows = list.items;
            if (rows.len < 2) continue;
            var cuts: [2 * limit + 1]u64 = undefined;
            for (rows, 0..) |row, i| {
                cuts[2 * i] = row.lo;
                cuts[2 * i + 1] = @as(u64, row.hi) + 1;
            }
            cuts[2 * rows.len] = 1;
            const points = cuts[0 .. 2 * rows.len + 1];
            std.mem.sort(u64, points, {}, std.sort.asc(u64));
            var pieces: [limit]Case = undefined;
            var n: usize = 0;
            for (points[0 .. points.len - 1], points[1..]) |lo, end| {
                if (lo == end) continue;
                var low: ?[]u32 = null;
                for (rows) |row| {
                    if (row.lo > lo or row.hi < lo) continue;
                    if (low) |counts| {
                        for (counts, row.pages) |*x, y| x.* = @min(x.*, y);
                    } else low = try a.dupe(u32, row.pages);
                }
                if (low) |pages| {
                    if (n == limit) break;
                    pieces[n] = .{ .lo = @intCast(lo), .hi = @intCast(end - 1), .pages = pages };
                    n += 1;
                }
            } else {
                // Never publish a partial cover if the limit is exceeded.
                list.clearRetainingCapacity();
                try list.appendSlice(a, pieces[0..n]);
            }
        }
    }

    // A fresh summary can merge values that induction distinguished.
    // Intersect two independently established covers of the same slot.
    // Preserve uncovered gaps and never publish a truncated partition.
    pub fn retainFloors(self: PageCases, a: A, prior: PageCases) !void {
        for (self.rows, prior.rows) |*list, previous| {
            if (previous.items.len == 0 or list.items.len == 0) continue;
            var pieces: [limit]Case = undefined;
            var n: usize = 0;
            var improved = false;
            outer: for (list.items) |entry| {
                var pos: u64 = entry.lo;
                while (pos <= entry.hi) {
                    if (n == limit) break :outer;
                    var end = @as(u64, entry.hi) + 1;
                    var floor: [64]u32 = undefined;
                    var covered = false;
                    for (previous.items) |row| {
                        if (row.hi < pos) continue;
                        if (row.lo > pos) {
                            end = @min(end, row.lo);
                            continue;
                        }
                        end = @min(end, @as(u64, row.hi) + 1);
                        if (entry.pages.len != row.pages.len) break :outer;
                        for (floor[0..row.pages.len], row.pages) |*v, low|
                            v.* = if (covered) @min(v.*, low) else low;
                        covered = true;
                    }
                    var pages = entry.pages;
                    if (covered) for (floor[0..pages.len], pages) |low, count| {
                        if (low <= count) continue;
                        improved = true;
                        pages = try a.dupe(u32, entry.pages);
                        for (pages, floor[0..pages.len]) |*v, bound| v.* = @max(v.*, bound);
                        break;
                    };
                    pieces[n] = .{ .lo = @intCast(pos), .hi = @intCast(end - 1), .pages = pages };
                    n += 1;
                    pos = end;
                }
            } else {
                if (!improved) continue;
                list.clearRetainingCapacity();
                for (pieces[0..n]) |piece|
                    try list.append(a, .{ .lo = piece.lo, .hi = piece.hi, .pages = try a.dupe(u32, piece.pages) });
            }
        }
    }

    pub fn eql(self: PageCases, other: PageCases) bool {
        if (self.rows.len != other.rows.len) return false;
        for (self.rows, other.rows) |l, r| {
            if (l.items.len != r.items.len) return false;
            for (l.items, r.items) |x, y| {
                if (x.lo != y.lo or x.hi != y.hi or !std.mem.eql(u32, x.pages, y.pages)) return false;
            }
        }
        return true;
    }
    pub fn alternatives(self: PageCases, e: *const Expr) []const Case {
        if (e.global_index) |j| if (j < self.rows.len) return self.rows[j].items;
        return e.result_cases;
    }
    pub fn observeBoundary(self: PageCases, a: std.mem.Allocator, i: usize, v: Value, p: *State) !void {
        var found = false;
        if (v.expr) |e| for (p.cases.alternatives(e)) |entry| {
            const lo = @max(v.lo, entry.lo);
            const hi = @min(v.hi, entry.hi);
            if (lo > hi) continue;
            var pages: [64]u32 = undefined;
            for (entry.pages, 0..) |count, k| pages[k] = @max(p.pages[k], count);
            try self.record(a, i, .{ .lo = lo, .hi = hi }, pages[0..entry.pages.len]);
            found = true;
        };
        if (!found) try self.record(a, i, v, p.pages);
    }
    pub fn bind(self: PageCases, i: usize, v: Value, p: *State) !Value {
        if (v.expr != null or self.rows[i].items.len == 0) return v;
        var ret = v;
        ret.expr = try p.node(.{ .op = 32, .lo = v.lo, .hi = v.hi, .zeros = v.zeros(), .result_cases = self.rows[i].items });
        return ret;
    }
    pub fn imply(self: PageCases, p: *State, e: *const Expr, lo: u32, hi: u32) void {
        // Equality can be inverted modulo 2^32 even for a wrapped index.
        if (lo == hi and (e.op == 106 or e.op == 107) and e.b.?.op == 65) {
            const x = if (e.op == 106) lo -% e.b.?.value else lo +% e.b.?.value;
            return self.imply(p, e.a.?, x, x);
        }
        // A mask or comparison can rule out a whole range even when
        // the source was not an exact constant.
        if (e.op == 113 or e.op == 71 or e.op == 70) {
            const flipped = e.a.?.op == 65;
            const k = if (flipped) e.a.? else e.b.?;
            if (k.op == 65) {
                const operand = if (flipped) e.b.? else e.a.?;
                return self.meet(p, operand, lo, hi, e.op, k.value);
            }
        }
        self.meet(p, e, lo, hi, 0, 0);
    }
    fn meet(self: PageCases, p: *State, e: *const Expr, lo: u32, hi: u32, op: u16, k: u32) void {
        var minimum: [64]u32 = undefined;
        var n: usize = 0;
        for (self.alternatives(e)) |entry| {
            if (op == 0) {
                if (entry.hi < lo or hi < entry.lo) continue;
            } else if (op == 113) {
                // Bits above the leading difference are common to every
                // value in the interval. Lower bits may vary independently.
                const varying: u6 = 32 - @clz(entry.hi ^ entry.lo);
                const common: u32 = @truncate(@as(u64, max) << varying);
                const first = entry.lo & common & k;
                const last = @min(entry.hi, (entry.hi | ~common) & k);
                if (last < lo or first > hi) continue;
            } else {
                const equal = entry.lo <= k and k <= entry.hi;
                const different = entry.lo != k or entry.hi != k;
                if (lo > 0 and !(if (op == 70) equal else different)) continue;
                if (hi == 0 and !(if (op == 70) different else equal)) continue;
            }
            if (n == 0) {
                n = entry.pages.len;
                @memcpy(minimum[0..n], entry.pages);
            } else {
                for (minimum[0..n], entry.pages) |*d, count| d.* = @min(d.*, count);
            }
        }
        for (minimum[0..n], 0..) |count, i| p.pages[i] = @max(p.pages[i], count);
    }
};
