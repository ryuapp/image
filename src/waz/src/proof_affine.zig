//! Differences of memory32 address expressions. Coefficients wrap in
//! Z/(2^32). Interpreting a residue as a backward physical displacement
//! additionally requires proof that the subtraction cannot underflow.
const std = @import("std");
const proof = @import("proof.zig");
const Expr = proof.Expr;
const State = proof.State;
const Form = @This();
const Ir = @import("proof_ir.zig");
const linear = @import("proof_linear.zig");
pub const Scan = linear.Scan;
const Term = struct { atom: *const Expr, coefficient: u32 };
const modulus: i64 = 1 << 32;
constant: u32 = 0,
terms: [26]Term = undefined,
count: usize = 0,

pub fn accumulate(f: *Form, e: *const Expr, k: u32) bool {
    if (k == 0) return true;
    if (e.op == 65) {
        f.constant +%= e.value *% k;
        return true;
    }
    if (Ir.Op.fromCode(e.op)) |op| switch (op) {
        .add, .sub => return f.accumulate(e.a.?, k) and
            f.accumulate(e.b.?, if (op == .add) k else 0 -% k),
        .mul => {
            if (e.a.?.op == 65) return f.accumulate(e.b.?, k *% e.a.?.value);
            if (e.b.?.op == 65) return f.accumulate(e.a.?, k *% e.b.?.value);
        },
        .shl => if (e.b.?.op == 65) return f.accumulate(e.a.?, k << @truncate(e.b.?.value)),
        else => {},
    };
    // An unrecognized subexpression is an opaque atom. Equal ranges
    // alone never establish identity.
    for (f.terms[0..f.count]) |*term| {
        if (!State.same(term.atom, e)) continue;
        term.coefficient +%= k;
        return true;
    }
    if (f.count == f.terms.len) return false;
    f.terms[f.count] = .{ .atom = e, .coefficient = k };
    f.count += 1;
    return true;
}

fn difference(current: *const Expr, previous: *const Expr) ?Form {
    var f = Form{};
    if (!f.accumulate(current, 1) or !f.accumulate(previous, 0 -% @as(u32, 1))) return null;
    return f;
}

// Rebase a checked interval at an interior pointer. Cancellation in
// memory32 is exact modulo 2^32, but the suffix is only usable when
// both parts are nonnegative and their mathematical sum fits a word.
fn suffix(p: *State, width: *const Expr, delta: Form) ?Form {
    const before = delta.interval(p) orelse return null;
    if (before.lo < 0 or before.hi >= modulus) return null;
    var rest = Form{ .constant = 0 -% delta.constant };
    if (!rest.accumulate(width, 1)) return null;
    for (delta.terms[0..delta.count]) |term| {
        if (!rest.accumulate(term.atom, 0 -% term.coefficient)) return null;
    }
    const after = rest.interval(p) orelse return null;
    if (after.lo < 0 or after.hi >= modulus) return null;
    if (before.hi + after.hi >= modulus) return null;
    return rest;
}

// Infer a byte stride from the coefficients of a checked suffix. The
// ratio is only a candidate. Re-expand and cancel the entire expression,
// then prove that the ordinary product (including padding) fits a word.
pub const Layout = struct {
    stride: u32 = 1,
    padding: u32 = 0,

    pub fn bytes(l: Layout, count: u32) u64 {
        return @as(u64, count) * l.stride + l.padding;
    }

    pub fn intersect(l: Layout, other: Layout) Layout {
        return .{ .stride = @min(l.stride, other.stride), .padding = @min(l.padding, other.padding) };
    }
};

pub fn layout(f: Form, count: proof.Value) ?Layout {
    const e = count.expr orelse return null;
    var unit = Form{};
    if (!unit.accumulate(e, 1)) return null;
    for (unit.terms[0..unit.count]) |t| {
        if (t.coefficient == 0) continue;
        const a = @abs(coefficientOf(&f, t.atom));
        const b = @abs(@as(i32, @bitCast(t.coefficient)));
        if (a == 0 or a % b != 0) return null;
        const scale: u32 = @intCast(a / b);
        var diff = f;
        if (!diff.accumulate(e, 0 -% scale)) return null;
        for (diff.terms[0..diff.count]) |term| if (term.coefficient != 0) return null;
        const result = Layout{ .stride = scale, .padding = diff.constant };
        return if (result.bytes(count.hi) < modulus) result else null;
    }
    return null;
}

pub fn physicalSuffix(p: *State, range: proof.Range, addr: *const Expr) ?Form {
    const delta = difference(addr, range.base) orelse return null;
    return suffix(p, range.width, delta);
}

// A displacement may have been constructed before its factors were
// checked (including in a caller). Re-evaluate each word at the use.
// Combining steps first would erase carries between successive adds.
fn displacementUpper(p: *State, delta: *const Expr) u32 {
    var value = p.bounds(delta);
    if (delta.size > 1 and value.lo != value.hi) {
        value.expr = delta;
        refine(p, &value);
    }
    return value.hi;
}

pub fn liveSuffix(p: *State, v: proof.Value) ?Form {
    var step = v.displacement;
    const origin = step orelse return null;
    var sum = Form{};
    var upper: u64 = 0;
    while (step) |d| {
        if (d.memory != origin.memory or d.epoch != p.version(d.memory) or !State.same(d.extent, origin.extent)) return null;
        upper += displacementUpper(p, d.delta);
        if (upper >= modulus or !sum.accumulate(d.delta, 1)) return null;
        step = d.previous;
    }
    return suffix(p, origin.extent, sum);
}

pub fn lower(f: *const Form, p: *State) u32 {
    const b = f.interval(p) orelse return 0;
    return if (b.lo < 0 or b.hi >= modulus) 0 else @intCast(b.lo);
}

pub fn matches(f: Form, e: *const Expr) bool {
    var diff = f;
    if (!diff.accumulate(e, std.math.maxInt(u32)) or diff.constant != 0) return false;
    for (diff.terms[0..diff.count]) |term| if (term.coefficient != 0) return false;
    return true;
}

// The modular distance between two successful byte addresses is known
// modulo the common factor of their non-cancelled terms. Multiples of
// 2^32 cancel exactly. Never use this fact to establish physical bounds.
pub const Separation = struct {
    bias: u32,
    bits: u6,
    pub fn disjoint(s: Separation, left: u32, right: u32) bool {
        const mask = (@as(u64, 1) << s.bits) - 1;
        return (s.bias & mask) >= right and ((0 -% s.bias) & mask) >= left;
    }
};

pub fn separation(a: ?*const Expr, b: ?*const Expr) ?Separation {
    const f = difference(a orelse return null, b orelse return null) orelse return null;
    return f.residue();
}

// For two n-byte intervals, a modular distance d is sufficient when
// n <= d <= 2^32 - n. Cancel the shared base and length before taking
// bounds. This also covers padding between adjacent aligned buffers.
// Neither direction alone proves that either interval is accessible.
pub fn disjointSpans(p: *State, x: proof.Value, y: proof.Value, width: proof.Value) bool {
    const n = width.expr orelse return false;
    if (width.hi > modulus / 2) return false;
    const max_gap = modulus - 2 * @as(i64, width.hi);
    const a = x.expr orelse return false;
    const b = y.expr orelse return false;
    for ([_]*const Expr{ a, b }, [_]*const Expr{ b, a }) |first, second| {
        var gap = difference(second, first) orelse continue;
        if (!gap.accumulate(n, std.math.maxInt(u32))) continue;
        if (gap.interval(p)) |span| if (span.lo >= 0 and span.hi <= max_gap) return true;
        if (gap.maskedInterval(p)) |span| if (span.lo >= 0 and span.hi <= max_gap) return true;
        // Expanding the alignment mask alone keeps a masked length
        // available for cancellation in both the address and the size.
        for (gap.terms[0..gap.count]) |term| {
            if (term.coefficient == 0 or (term.atom.op != 113 and term.atom.op != 114)) continue;
            if (gap.expandMasks(p, term.atom)) |span| if (span.lo >= 0 and span.hi <= max_gap) return true;
        }
    }
    return false;
}

fn residue(f: Form) Separation {
    var bits: u6 = 32;
    for (f.terms[0..f.count]) |term| {
        bits = @min(bits, @ctz(term.coefficient) + @as(u6, term.atom.zeros));
    }
    return .{ .bias = f.constant, .bits = bits };
}

// Candidate offsets of a successful load relative to a known cell.
// These are addresses modulo the word size, never a physical span.
// Does this byte address select exactly one member of the indexed
// record, up to a constant displacement? Equality is modulo memory32
// and only identifies contents, never physical capacity.
pub fn laneOffset(addr: *const Expr, base: *const Expr, off: u32, index: *const Expr, stride: u32) ?u32 {
    var delta = difference(addr, base) orelse return null;
    if (!delta.accumulate(index, 0 -% stride)) return null;
    for (delta.terms[0..delta.count]) |term| if (term.coefficient != 0) return null;
    return delta.constant +% off;
}

pub const Indices = struct { first: u32, last: u32, step: u64 };
pub fn indices(p: *State, address: *const Expr, origin: *const Expr, bias: u32) ?Indices {
    var f = difference(address, origin) orelse return null;
    f.constant +%= bias;
    const box = f.interval(p) orelse return null;
    if (@divFloor(box.lo, modulus) != @divFloor(box.hi, modulus)) return null;
    const low: u32 = @intCast(@mod(box.lo, modulus));
    const high: u32 = @intCast(@mod(box.hi, modulus));
    // All candidates belong to the same turn of the memory32 ring.
    // In the signed lift used by interval(), each term is a multiple
    // of its coefficient times the atom's alignment. Keep their full
    // GCD here. Only its power-of-two factor survives arbitrary wraps.
    var step: u64 = 0;
    for (f.terms[0..f.count]) |term| {
        if (term.coefficient == 0) continue;
        const coefficient: i32 = @bitCast(term.coefficient);
        const factor = @as(u64, @abs(coefficient)) << term.atom.zeros;
        step = std.math.gcd(step, factor);
        if (step == 1) break;
    }
    if (step == 0) return .{ .first = low, .last = low, .step = 1 << 32 };

    // Find the first congruent point in the lifted interval, before
    // projecting it. Subtracting the low words instead would shift the
    // residue whenever the stride does not divide 2^32. The factor is
    // at most 2^62. Reduce the lower bound before subtracting so even
    // the most negative i64 bound is safe.
    const period: i64 = @intCast(step);
    const phase: i64 = @as(i32, @bitCast(f.constant));
    const skip: u64 = @intCast(@mod(phase - @mod(box.lo, period), period));
    const first = low + skip;
    if (first > high) return null;
    return .{
        .first = @intCast(first),
        .last = @intCast(high - (high - first) % step),
        .step = @min(step, 1 << 32),
    };
}

test "relative indices retain non-power-of-two record sizes and field offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "indices", 1, 1);
    const base = try p.get(0);
    const i = try p.symbolic(.{ .hi = 255 });
    for ([_]u32{ 12, 56 }) |stride| {
        const bytes = try p.binary(108, i, try p.literal(stride));
        const address = try p.binary(106, base, bytes);
        const set = indices(&p, address.expr.?, base.expr.?, 4).?;
        try std.testing.expectEqual(Indices{ .first = 4, .last = 4 + 255 * stride, .step = stride }, set);
    }
    const even = try p.symbolic(.{ .hi = 8, .alignment = 1 });
    const j = try p.symbolic(.{ .lo = 1, .hi = 4 });
    const left = try p.binary(108, even, try p.literal(6));
    const right = try p.binary(108, j, try p.literal(36));
    try std.testing.expectEqual(Indices{ .first = 16, .last = 172, .step = 12 }, indices(&p, left.expr.?, right.expr.?, 160).?);
}

test "index phase follows signed differences and rejects intervals crossing a word boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "phase", 0, 0);
    const zero = try p.literal(0);
    const stride = try p.literal(12);
    const small = try p.binary(108, try p.symbolic(.{ .lo = 1, .hi = 3 }), stride);
    try std.testing.expectEqual(Indices{ .first = 0xffffffdf, .last = 0xfffffff7, .step = 12 }, indices(&p, zero.expr.?, small.expr.?, 3).?);
    try std.testing.expect(indices(&p, zero.expr.?, small.expr.?, 24) == null);
    const boundary: u32 = @intCast(@divFloor(modulus, 12));
    const next = try p.binary(108, try p.symbolic(.{ .lo = boundary + 1, .hi = boundary + 3 }), stride);
    try std.testing.expectEqual(Indices{ .first = 8, .last = 32, .step = 12 }, indices(&p, next.expr.?, zero.expr.?, 0).?);
    const mixed = try p.binary(108, try p.symbolic(.{ .lo = boundary, .hi = boundary + 1 }), stride);
    try std.testing.expect(indices(&p, mixed.expr.?, zero.expr.?, 0) == null);
}

test "index stride handles a minimum signed coefficient and a maximally aligned atom" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "wide", 0, 0);
    const x = Expr{ .op = 32, .lo = 1 << 31, .hi = 1 << 31, .zeros = 31 };
    const k = Expr{ .op = 65, .value = 1 << 31 };
    const product = Expr{ .op = 108, .a = &x, .b = &k, .size = 3 };
    const zero = Expr{ .op = 65, .value = 0 };
    const expected = Indices{ .first = 7, .last = 7, .step = 1 << 32 };
    try std.testing.expectEqual(expected, indices(&p, &product, &zero, 7).?);
    try std.testing.expectEqual(expected, indices(&p, &x, &x, 7).?);
}

pub fn equivalent(a: ?*const Expr, b: ?*const Expr) bool {
    if (State.same(a, b)) return true;
    const f = difference(a orelse return false, b orelse return false) orelse return false;
    if (f.constant != 0) return false;
    for (f.terms[0..f.count]) |t| if (t.coefficient != 0) return false;
    return true;
}

pub const Interval = struct { lo: i64, hi: i64 };

pub fn find(f: *const Form, atom: *const Expr) ?Term {
    for (f.terms[0..f.count]) |t| if (State.same(t.atom, atom)) return t;
    return null;
}

fn coefficientOf(f: *const Form, atom: *const Expr) i64 {
    return @as(i32, @bitCast((f.find(atom) orelse return 0).coefficient));
}

// The quotient is an opaque atom for cancellation. A later branch
// can still narrow its operands, e.g. count >= batch implies at least
// one full batch. Use the same box for ordered() to avoid counting a
// narrowed endpoint twice when a guard compares the quotient itself.
pub fn termBounds(p: *State, e: *const Expr) proof.Value {
    var out = p.bounds(e);
    if (e.op == @backingInt(Ir.Op.div_u)) {
        const divisor = p.guardedBounds(e.b.?);
        if (divisor.lo > 0) {
            const dividend = p.guardedBounds(e.a.?);
            out.intersect(dividend.lo / divisor.hi, dividend.hi / divisor.lo);
        }
    }
    return out;
}

// For a fixed vector of coefficients, translating the constant by d
// translates both box extrema and every rational cut by d. Rounding
// commutes with an integer translation. Keep the exact expression identities
// (including cancelled terms), since equal intervals alone are insufficient.
pub const Projections = struct {
    const Record = struct { start: usize, len: usize, intercept: Interval };
    records: [32]Record = undefined,
    keys: [64]Term = undefined,
    present: u32 = 0,
    used: usize = 0,

    fn slot(f: *const Form) u5 {
        var hash: usize = f.count;
        for (f.terms[0..f.count]) |t| {
            hash = (hash +% @intFromPtr(t.atom) +% t.coefficient) *% 0x9e3779b9;
        }
        return @truncate(hash >> 19);
    }

    fn find(self: *const Projections, f: *const Form, id: u5) ?Interval {
        if (self.present & (@as(u32, 1) << id) == 0) return null;
        const rec = self.records[id];
        if (rec.len != f.count) return null;
        for (self.keys[rec.start..][0..rec.len], f.terms[0..f.count]) |a, b| {
            if (a.atom != b.atom or a.coefficient != b.coefficient) return null;
        }
        const addend: i64 = @as(i32, @bitCast(f.constant));
        return .{ .lo = rec.intercept.lo + addend, .hi = rec.intercept.hi + addend };
    }

    fn save(self: *Projections, f: *const Form, id: u5, projected: Interval) void {
        if (self.used + f.count > self.keys.len) {
            self.used = 0;
            self.present = 0;
        }
        const addend: i64 = @as(i32, @bitCast(f.constant));
        self.records[id] = .{ .start = self.used, .len = f.count, .intercept = .{
            .lo = projected.lo - addend,
            .hi = projected.hi - addend,
        } };
        @memcpy(self.keys[self.used..][0..f.count], f.terms[0..f.count]);
        self.used += f.count;
        self.present |= @as(u32, 1) << id;
    }
};

// Factor out k * (right - left) from terms with opposite signs.
// Each guard tightens the original box independently. Adding savings
// from multiple guards could spend the same coefficient twice.
fn ordered(f: *const Form, p: *State, box: Interval, scan: ?*Scan, arm: linear.Arm) Interval {
    if (f.count == 0 or box.lo == box.hi) return box;
    // A direct order adjusts an endpoint by at most 2^31 * 2^32.
    // Allow translations only where even that adjustment cannot saturate.
    // The box has already been accumulated with checked arithmetic.
    const headroom = 1 << 62;
    const memo = scan != null and arm.condition == null and box.lo > -headroom and box.hi < headroom;
    const id = if (memo) Projections.slot(f) else 0;
    if (memo) if (scan.?.projections.find(f, id)) |cached| return cached;
    var result = box;
    var candidates: Scan.Candidates = if (scan != null and arm.condition == null) scan.?.candidates(p, f) else .{};
    while (candidates.next(p.guards.items.len)) |i| {
        const order = arm.order(p.guards.items[i]) orelse continue;
        if (arm.condition != null or order.left.size > 1 or order.right.size > 1)
            linear.project(f, p, order, box, &result, scan, arm, i);
        const left = f.find(order.left) orelse continue;
        const a: i64 = @as(i32, @bitCast(left.coefficient));
        if (a == 0) continue;
        const right = f.find(order.right) orelse continue;
        const b: i64 = @as(i32, @bitCast(right.coefficient));
        if (b == 0 or (a < 0) == (b < 0)) continue;
        const k: i64 = @intCast(@min(@abs(a), @abs(b)));
        const x = Scan.limitsOf(scan, p, left.atom);
        const y = Scan.limitsOf(scan, p, right.atom);
        const loss = @max(0, @as(i64, x.hi) - y.lo + order.step);
        const excess = if (order.equal) @max(0, @as(i64, y.hi) - x.lo) else 0;
        result.lo = @max(result.lo, box.lo +| k * (if (a < 0) loss else excess));
        result.hi = @min(result.hi, box.hi -| k * (if (a > 0) loss else excess));
    }
    const final = if (result.lo <= result.hi) result else box;
    if (memo) scan.?.projections.save(f, id, final);
    return final;
}

fn interval(f: *const Form, p: *State) ?Interval {
    return f.scanInterval(p, null);
}

fn scanInterval(f: *const Form, p: *State, scan: ?*Scan) ?Interval {
    return f.intervalOn(p, scan, .{});
}

fn intervalOn(f: *const Form, p: *State, scan: ?*Scan, arm: linear.Arm) ?Interval {
    // Each product fits i64. Stop if an intermediate sum overflows.
    var lo: i64 = @as(i32, @bitCast(f.constant));
    var hi = lo;
    for (f.terms[0..f.count]) |term| {
        if (term.coefficient == 0) continue;
        const k: i64 = @as(i32, @bitCast(term.coefficient));
        const limits = Scan.limitsOf(scan, p, term.atom);
        const a = k * limits.lo;
        const b = k * limits.hi;
        lo = std.math.add(i64, lo, @min(a, b)) catch return null;
        hi = std.math.add(i64, hi, @max(a, b)) catch return null;
    }
    return f.ordered(p, .{ .lo = lo, .hi = hi }, scan, arm);
}

test "translated address differences preserve signed offsets and rational guard rounding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "translation", 0, 0);
    const a = try p.symbolic(.{ .hi = 100 });
    const b = try p.symbolic(.{ .hi = 100 });
    const prod = try p.binary(@backingInt(Ir.Op.mul), a, try p.literal(3));
    const test_value = try p.binary(@backingInt(Ir.Op.lt_u), prod, b);
    try p.guards.append(report.a, .{ .expr = test_value.expr.?, .taken = true });
    var scan = Scan{};
    var f = difference(a.expr.?, (try p.literal(0)).expr.?).?;
    for ([_]i32{ -8, 0, 1, std.math.minInt(i32), std.math.maxInt(i32) }) |offset| {
        f.constant = @bitCast(offset);
        const expected = f.interval(&p).?;
        try std.testing.expectEqual(@as(i64, offset) + 33, expected.hi);
        try std.testing.expectEqual(expected, f.scanInterval(&p, &scan).?);
    }
    try std.testing.expectEqual(1, scan.projections.used);
    // A wrapped interval must still fail even with a prior projection.
    const wide = try p.symbolic(.{});
    var wide_form = Form{ .constant = 0x80000000 };
    try std.testing.expect(wide_form.accumulate(wide.expr.?, 0x80000000));
    try std.testing.expectEqual(wide_form.interval(&p), wide_form.scanInterval(&p, &scan));
    try std.testing.expectEqual(1, scan.projections.used);
    try std.testing.expect(wide_form.accumulate(a.expr.?, 0xffffffff));
    try std.testing.expectEqual(null, wide_form.scanInterval(&p, &scan));
}

test "a shared guard index preserves ordered projections across collisions and beyond a word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "orders", 0, 0);
    var forms: [70]Form = undefined;
    for (&forms) |*form| {
        const a = try p.symbolic(.{ .hi = 100 });
        const b = try p.symbolic(.{ .hi = 100 });
        const test_value = try p.binary(@backingInt(Ir.Op.lt_u), a, b);
        try p.guards.append(report.a, .{ .expr = test_value.expr.?, .taken = true });
        form.* = difference(b.expr.?, a.expr.?).?;
    }
    var scan = Scan{};
    for (&forms) |*form| {
        const expected = form.interval(&p).?;
        try std.testing.expectEqual(1, expected.lo);
        try std.testing.expectEqual(expected, form.scanInterval(&p, &scan).?);
    }
}

test "a quotient and a subsequent order share the same narrowed endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "quotient", 0, 0);
    const n = try p.symbolic(.{ .hi = 12 });
    const d = try p.literal(4);
    const q = try p.binary(@backingInt(Ir.Op.div_u), n, d);
    const i = try p.symbolic(.{ .lo = 1, .hi = 4 });
    try p.assume(try p.binary(@backingInt(Ir.Op.ge_u), n, d), true);
    try std.testing.expectEqual(1, termBounds(&p, q.expr.?).lo);
    try p.assume(try p.binary(@backingInt(Ir.Op.lt_u), i, q), true);
    const gap = difference(q.expr.?, i.expr.?).?;
    try std.testing.expectEqual(Interval{ .lo = 1, .hi = 2 }, gap.interval(&p).?);
}

// Clearing a constant mask subtracts at most the cleared bits. Setting
// bits adds at most the set bits. Expand one layer after cancellation
// so repeated masks retain identity. Interpret the correction in the
// same modular ring as the coefficients, then widen before projecting.
fn maskedInterval(f: *const Form, p: *State) ?Interval {
    return f.expandMasks(p, null);
}

fn expandMasks(f: *const Form, p: *State, only: ?*const Expr) ?Interval {
    var expanded = Form{ .constant = f.constant };
    var lo: i64 = 0;
    var hi: i64 = 0;
    var changed = false;
    for (f.terms[0..f.count]) |term| {
        if (term.coefficient == 0) continue;
        const e = term.atom;
        if ((only == null or only == e) and (e.op == 113 or e.op == 114)) {
            const mask = if (e.a.?.op == 65) e.a.? else e.b.?;
            if (mask.op == 65) {
                const x = if (mask == e.a.?) e.b.? else e.a.?;
                if (!expanded.accumulate(x, term.coefficient)) return null;
                const scale: i64 = @as(i32, @bitCast(term.coefficient));
                const delta = if (e.op == 113) -scale * ~mask.value else scale * mask.value;
                lo = std.math.add(i64, lo, @min(delta, 0)) catch return null;
                hi = std.math.add(i64, hi, @max(delta, 0)) catch return null;
                changed = true;
                continue;
            }
        }
        if (!expanded.accumulate(e, term.coefficient)) return null;
    }
    if (!changed) return null;
    const span = expanded.interval(p) orelse return null;
    return .{
        .lo = std.math.add(i64, lo, span.lo) catch return null,
        .hi = std.math.add(i64, hi, span.hi) catch return null,
    };
}

// A constant stride need not divide 2^32. Work in signed affine
// coordinates and recover the word's residue only if every feasible
// representative uses the same lift, or all lifts agree modulo stride.
pub fn congruence(p: *State, base: proof.Value) ?@import("proof_report.zig").Congruence {
    if (base.lo == base.hi) return null;
    var form = Form{};
    if (!form.accumulate(base.expr orelse return null, 1)) return null;
    var stride: u32 = 0;
    for (form.terms[0..form.count]) |t| {
        const k = @abs(@as(i32, @bitCast(t.coefficient)));
        if (k == 0) continue;
        stride = if (stride == 0) k else std.math.gcd(stride, k);
        if (stride == 1) return null;
    }
    if (stride == 0 or 64 % stride == 0) return null;
    var origin: i128 = @as(i32, @bitCast(form.constant));
    if (@rem(modulus, stride) != 0) {
        const box = form.interval(p) orelse return null;
        const first = -@divFloor(@as(i128, box.hi) - base.lo, modulus);
        const last = @divFloor(@as(i128, base.hi) - box.lo, modulus);
        if (first != last) return null;
        origin += first * modulus;
    }
    return .{ .stride = stride, .residue = @intCast(@mod(origin, stride)) };
}

// Cancellation in an affine form gives a residue interval only. Lift it
// into the last period whose lower endpoint can still meet the box.
// This keeps a possible carry even when the low word is exactly zero.
pub fn endBound(p: *State, address: proof.Value, width: proof.Value) ?u64 {
    const high = @as(u64, address.hi) + width.hi;
    const low = @as(u64, address.lo) + width.lo;
    if (low == high) return null;
    var total = Form{};
    if (!total.accumulate(address.expr orelse return null, 1) or
        !total.accumulate(width.expr orelse return null, 1)) return null;
    var best = total.upperLift(p, high) orelse high;
    // The form represents the low word. Exclude a second period in
    // the bulk endpoint itself as well as in the predicate.
    if (high < modulus) {
        if (@import("proof_scaled_sum.zig").upper(&total, p)) |bound| best = @min(best, bound);
    }
    best = total.withSlack(p, best);
    // min(a,b) is bounded by either operand. Each substitution needs
    // its own carry bound: the selected length may fit even when an
    // unselected subtraction has wrapped to a very large word.
    const n = width.expr.?;
    if (n.op == proof.min_u) {
        for ([_]*const Expr{ n.a.?, n.b.? }) |cap| {
            var limit = p.bounds(cap).hi;
            if (cap.op == 107 and @import("proof_inclusion.zig").ordered(p, cap.b.?, cap.a.?))
                limit = @min(limit, p.bounds(cap.a.?).hi -| p.bounds(cap.b.?).lo);
            var candidate = Form{};
            if (!candidate.accumulate(address.expr.?, 1) or !candidate.accumulate(cap, 1)) continue;
            const ceiling = @as(u64, address.hi) + limit;
            const lifted = candidate.upperLift(p, ceiling) orelse ceiling;
            best = @min(best, candidate.withSlack(p, lifted));
        }
    }
    return if (best <= address.lo or best < low or best >= high) null else best;
}

fn withSlack(total: Form, p: *State, high: u64) u64 {
    var best = high;
    // For L <= R the slack R-L is nonnegative. Add it before
    // collecting terms: even a wrapped subexpression shared by the
    // endpoint and guard can then cancel exactly modulo 2^32.
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        var padded = total;
        if (!padded.accumulate(order.right, 1) or
            !padded.accumulate(order.left, 0 -% @as(u32, 1))) continue;
        const slack = if (order.equal) 0 else p.bounds(order.right).hi -| p.bounds(order.left).lo;
        const upper = padded.upperLift(p, best + slack) orelse continue;
        best = @min(best, upper -| order.step);
    }
    return best;
}

// After cancelling a cursor, an endpoint may be a displacement plus
// a subset of an inferred sum. All remaining terms have unit weight.
fn sumCeiling(f: *const Form, p: *State) ?i64 {
    if (p.balances.len == 0 and p.totals.len == 0) return null;
    var terms: [3]*const Expr = undefined;
    var count: usize = 0;
    for (f.terms[0..f.count]) |t| {
        if (t.coefficient == 0) continue;
        if (t.coefficient != 1 or count == terms.len) return null;
        terms[count] = t.atom;
        count += 1;
    }
    if (count < 2) return null;
    var best = @import("proof_totals.zig").upper(p, terms[0..count]) orelse std.math.maxInt(u64);
    if (count == 2) {
        const sum = @import("proof_balance.zig").sumBound(p, .{ .expr = terms[0] }, .{ .expr = terms[1] });
        if (sum != std.math.maxInt(u32)) best = @min(best, sum);
    }
    const bound = @as(i128, @as(i32, @bitCast(f.constant))) + best;
    return std.math.cast(i64, bound);
}

fn upperLift(f: *const Form, p: *State, high: u64) ?u64 {
    var box = f.interval(p) orelse return null;
    if (f.sumCeiling(p)) |bound| {
        if (bound >= box.lo) box.hi = @min(box.hi, bound);
    }
    const period = @divFloor(@as(i128, high) - box.lo, modulus);
    const end = @as(i128, box.hi) + period * modulus;
    return if (end < 0 or end > high) null else @intCast(end);
}

test "a clamped remainder cancels only with a proved order and current sum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "slice", 0, 0);
    p.balances = &.{.{ .slots = .{ 0, 1 }, .bound = 512 }};
    const base = try p.readGlobal(0, .{ .hi = 512 });
    const count = try p.readGlobal(1, .{ .hi = 512 });
    const i = try p.symbolic(.{ .hi = 511 });
    const addr = try p.binary(106, try p.binary(106, base, try p.literal(32)), i);
    const rest = try p.binary(107, count, i);
    const cap = try p.literal(27);
    const length = try p.select(cap, rest, try p.binary(73, cap, rest));
    // With count=0, base=512 and i=511, the full cap is possible.
    try std.testing.expectEqual(@as(?u64, null), endBound(&p, addr, length));
    try p.assume(try p.binary(77, i, count), true);
    try std.testing.expectEqual(@as(?u64, 544), endBound(&p, addr, length));
    p.balances = &.{};
    p.totals = &.{.{ .slots = .{ 0, 1, 2 }, .maximum = 512, .room = &.{} }};
    try std.testing.expectEqual(@as(?u64, 544), endBound(&p, addr, length));
    p.globals.clearRetainingCapacity();
    const stale = endBound(&p, addr, length);
    try std.testing.expect(stale == null or stale.? >= 1056);
}

// Project the whole interval through the same wrap. Projecting only
// the two endpoints across a wrap would exclude possible addresses.
pub fn refine(p: *State, value: *proof.Value) void {
    var f = Form{};
    if (!f.accumulate(value.expr orelse return, 1)) return;
    f.tighten(p, value);
}

fn tighten(f: *const Form, p: *State, value: *proof.Value) void {
    if (f.interval(p)) |bound| project(value, bound);
    if (value.lo != value.hi) if (f.maskedInterval(p)) |bound| project(value, bound);
}

// Project one split at a time, retaining the correlation between operands
// of the address and the comparisons that constrain it. This uses the
// original state on both edges: a branch cannot transfer a borrow or
// page fact to its sibling. No expression is allocated in the caller.
pub fn refineAccess(p: *State, value: *proof.Value) void {
    var f = Form{};
    if (!f.accumulate(value.expr orelse return, 1)) return;
    f.tighten(p, value);
    // A bound on the start plus the remaining length can combine
    // with a separate guard on the index. Lift the address alone;
    // its memory immediate and access width are added without wrapping.
    if (f.count >= 2 and value.lo != value.hi) {
        const high = f.withSlack(p, value.hi);
        if (high >= value.lo) value.hi = @intCast(high);
    }
    if (value.lo == value.hi) return;
    split: for (f.terms[0..f.count], 0..) |term, i| {
        if (term.coefficient == 0) continue;
        const choice = term.atom.choice orelse continue;
        for (f.terms[0..i]) |prior| {
            if (prior.coefficient == 0) continue;
            const other = prior.atom.choice orelse continue;
            if (State.same(choice.condition, other.condition)) continue :split;
        }
        var low: u32 = std.math.maxInt(u32);
        var high: u32 = 0;
        for ([_]bool{ true, false }) |taken| {
            const arm = linear.Arm{ .condition = choice.condition, .taken = taken };
            var path = Form{ .constant = f.constant };
            for (f.terms[0..f.count]) |t| {
                if (!path.accumulate(arm.resolve(t.atom), t.coefficient)) continue :split;
            }
            const range = path.intervalOn(p, null, arm) orelse continue :split;
            // Wrap each alternative separately before joining unsigned words.
            var part = value.*;
            project(&part, range);
            low = @min(low, part.lo);
            high = @max(high, part.hi);
        }
        value.intersect(low, high);
    }
}

fn project(value: *proof.Value, bound: Interval) void {
    if (@divFloor(bound.lo, modulus) != @divFloor(bound.hi, modulus)) return;
    value.intersect(@intCast(@mod(bound.lo, modulus)), @intCast(@mod(bound.hi, modulus)));
}

// Lift two residues to ordinary integers before taking their difference.
// For example i < n implies (n << 2) - 4*i >= 4 only when the extent
// does not wrap. A positive wrap of the index can only increase room.
// Reject any coefficient or constant that would change during subtraction.
pub fn room(p: *State, extent: *const Expr, index: *const Expr) ?u32 {
    if (index.size == 1 and extent.size == 1) return null;
    var size = Form{};
    var offset = Form{};
    if (!size.accumulate(extent, 1) or !offset.accumulate(index, 1)) return null;
    const limit = size.interval(p) orelse return null;
    if (limit.hi >= modulus or limit.hi <= 0) return null;
    const start = offset.interval(p) orelse return null;
    if (start.lo < 0 or start.lo >= limit.hi) return null;
    const a: i32 = @bitCast(size.constant);
    const b: i32 = @bitCast(offset.constant);
    size.constant = @bitCast(std.math.sub(i32, a, b) catch return null);
    for (offset.terms[0..offset.count]) |t| {
        const k = size.coefficientOf(t.atom) - @as(i32, @bitCast(t.coefficient));
        if (std.math.cast(i32, k) == null) return null;
        if (!size.accumulate(t.atom, 0 -% t.coefficient)) return null;
    }
    const gap = size.interval(p) orelse return null;
    if (gap.lo <= 0 or gap.lo > limit.hi) return null;
    return @intCast(gap.lo);
}

pub fn remaining(p: *State, current: proof.Value, prev: *const Expr, bytes: u64, scan: *Scan) ?u64 {
    const now = current.expr orelse return null;
    if (now.size == 1 and prev.size == 1) return null;
    const f = difference(now, prev) orelse return null;
    const bound = f.scanInterval(p, scan) orelse return null;
    const lo = bound.lo;
    const hi = bound.hi;
    // A positive wrap only lowers the new address. A negative wrap
    // must be ruled out by a bound on one of the two addresses.
    if (lo < 0 and (lo <= -modulus or (current.hi >= modulus + lo and @as(i64, p.bounds(prev).lo) + lo < 0))) return null;
    if (hi > bytes) return null;
    return @min(1 << 32, @as(u64, @intCast(@as(i64, @intCast(bytes)) - hi)));
}

// The previous end is nonnegative, and congruent to the new end plus
// the gap. If the latter stays in [0, 2^32), it is the least possible
// representative. This also handles a previous end of exactly 4 GiB.
fn covers(gap: *const Form, p: *State, upper: u64) bool {
    if (upper >= modulus) return false;
    const room_left = modulus - @as(i64, @intCast(upper));
    if (gap.interval(p)) |b| if (b.lo >= 0 and b.hi < room_left) return true;
    // A rounded capacity may contain the same variable as the
    // access, e.g. a counted record array reserved at an alignment.
    // Bound the discarded bits *after* cancelling common terms and
    // apply the same no-wrap condition to the new representative.
    const masked = gap.maskedInterval(p) orelse return false;
    return masked.lo >= 0 and masked.hi < room_left;
}

pub fn contains(p: *State, previous: proof.Range, base: proof.Value, offset: u32, width: proof.Value) bool {
    const end = @as(u64, base.hi) + offset + width.hi;
    var gap = Form{ .constant = 0 -% offset };
    const minus = std.math.maxInt(u32);
    if (!gap.accumulate(previous.base, 1) or !gap.accumulate(previous.width, 1) or
        !gap.accumulate(base.expr orelse return false, minus) or
        !gap.accumulate(width.expr orelse return false, minus)) return false;
    if (gap.covers(p, end)) return true;

    // A dynamic base can be anywhere in memory32. Cancel it first:
    // new_base <= previous.base + unsigned(new_base - previous.base).
    // Only the relative end plus the gap must fit in a word, even
    // when the absolute end is exactly 2^32.
    const delta = difference(base.expr.?, previous.base) orelse return false;
    const bound = delta.interval(p) orelse return false;
    if (bound.lo < 0 or bound.hi >= modulus) return false;
    const relative = @as(u64, @intCast(bound.hi)) + offset + width.hi;
    return gap.covers(p, relative);
}

test "ordered affine bounds share coefficients and respect rejected edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "order", 3, 3);
    const x = try p.get(0);
    const y = try p.get(1);
    const z = try p.get(2);
    const scale = try p.literal(4);
    try p.assume(try p.binary(79, x, y), false);
    try p.assume(try p.binary(73, x, z), true);
    const remaining_bytes = try p.binary(107, y, x);
    try std.testing.expectEqual(1, remaining_bytes.lo);
    const backwards = try p.binary(107, x, y);
    try std.testing.expectEqual(1, backwards.lo);
    // Both comparisons share x. The minimum difference is one, even
    // with an unrelated second guard.
    const n = try p.symbolic(.{ .hi = 1024 });
    const i = try p.symbolic(.{ .hi = 1024 });
    try p.assume(try p.binary(75, n, i), true);
    const end = try p.binary(108, n, scale);
    const offset = try p.binary(108, i, scale);
    const gap = try p.binary(107, end, offset);
    try std.testing.expectEqual(4, gap.lo);
    try std.testing.expectEqual(4096, gap.hi);
    const span = proof.Range{ .mem = 0, .base = x.expr.?, .width = end.expr.? };
    const address = try p.binary(106, x, offset);
    try std.testing.expect(contains(&p, span, address, 0, scale));
    try std.testing.expect(!contains(&p, span, address, 1, scale));
}

test "signed and non-strict comparisons cannot establish a positive unsigned gap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "order", 2, 2);
    const x = try p.get(0);
    const y = try p.get(1);
    try p.assume(try p.binary(72, x, y), true);
    const signed = try p.binary(107, y, x);
    try std.testing.expectEqual(0, signed.lo);
    try std.testing.expectEqual(std.math.maxInt(u32), signed.hi);
    p.guards.clearRetainingCapacity();
    try p.assume(try p.binary(77, x, y), true);
    try std.testing.expectEqual(0, (try p.binary(107, y, x)).lo);
}

test "relative end fits even when an absolute end can reach four GiB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "relative", 2, 2);
    const base = try p.get(0);
    const n = try p.symbolic(.{ .hi = 512 });
    const tail = try p.binary(106, base, n);
    const extent = try p.binary(106, n, try p.literal(16));
    const range = proof.Range{ .mem = 0, .base = base.expr.?, .width = extent.expr.? };
    const width = try p.literal(16);
    try std.testing.expect(contains(&p, range, tail, 0, width));
    try std.testing.expect(!contains(&p, range, tail, 1, width));
    const unbounded = try p.get(1);
    const wrapped = try p.binary(106, unbounded, width);
    const past = try p.binary(106, base, unbounded);
    try std.testing.expect(!contains(&p, .{ .mem = 0, .base = base.expr.?, .width = wrapped.expr.? }, past, 0, width));
}

pub fn withinAllocation(p: *State, mem: u32, base: proof.Value, offset: u32, width: proof.Value) bool {
    var step = base.displacement;
    // A transfer of the first field of a variable-size object has no
    // displacement chain. Keep the symbolic size even at offset zero.
    const extent = base.liveExtent(p, mem) orelse return false;
    var upper = @as(u64, offset) + width.hi;
    if (step != null and step.?.previous == null) {
        const first = step.?;
        // Relative displacement within a live allocation. A zero-length
        // endpoint at exactly 4 GiB may have wrapped to address zero.
        if (width.lo != 0 or offset != 0 or (mem < p.ceilings.len and p.ceilings[mem] < 65536)) {
            const zero = Expr{ .op = 65, .value = 0, .hi = 0 };
            const region = proof.Range{ .mem = mem, .base = &zero, .width = first.extent };
            if (@import("proof_inclusion.zig").contains(p, region, .{ .expr = first.delta }, offset, width)) return true;
        }
        if (@import("proof_radix.zig").remaining(p, first.delta, first.extent, 0)) |available|
            if (upper <= available) return true;
    }
    var gap = Form{ .constant = 0 -% offset };
    const minus = std.math.maxInt(u32);
    if (!gap.accumulate(extent, 1) or !gap.accumulate(width.expr orelse return false, minus)) return false;
    while (step) |d| {
        upper += displacementUpper(p, d.delta);
        if (upper >= modulus or !gap.accumulate(d.delta, minus)) return false;
        step = d.previous;
    }
    return gap.covers(p, upper);
}

test "late bounds tighten each displacement without cancelling a wrapped prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "projection", 2, 2);
    const count = try p.get(0);
    const unrelated = try p.get(1);
    const scaled = try p.binary(@backingInt(Ir.Op.shl), count, try p.literal(3));
    const head = try p.literal(32);
    const tail = try p.literal(8);
    const size = try p.binary(@backingInt(Ir.Op.add), scaled, try p.literal(40));
    const base = proof.Value{ .borrow = .{ .memory = 0, .epoch = 0, .bytes = 0, .extent = size.expr } };
    const prefix = try p.binary(@backingInt(Ir.Op.add), base, head);
    const interior = try p.binary(@backingInt(Ir.Op.add), prefix, scaled);
    try p.constrain(unrelated, 0, 4096);
    try std.testing.expect(!withinAllocation(&p, 0, interior, 0, tail));
    try std.testing.expect(liveSuffix(&p, interior) == null);
    try p.constrain(count, 0, 4096);
    try std.testing.expect(withinAllocation(&p, 0, interior, 0, tail));
    try std.testing.expectEqual(8, liveSuffix(&p, interior).?.lower(&p));
    try std.testing.expect(!withinAllocation(&p, 0, interior, 1, tail));
    p.epochs[0] = p.freshEpoch(0);
    try std.testing.expect(!withinAllocation(&p, 0, interior, 0, tail));
}

test "prefix transfers require a live, non-wrapping allocation sum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "prefix", 0, 0);
    const head = try p.symbolic(.{ .hi = 128 });
    const tail = try p.symbolic(.{ .lo = 3, .hi = 50 });
    const total = try p.binary(106, head, tail);
    const base = proof.Value{ .borrow = .{ .memory = 0, .epoch = 0, .bytes = 3, .extent = total.expr } };
    try std.testing.expect(withinAllocation(&p, 0, base, 0, head));
    try std.testing.expect(withinAllocation(&p, 0, base, 3, head));
    try std.testing.expect(!withinAllocation(&p, 0, base, 4, head));
    try std.testing.expect(!withinAllocation(&p, 1, base, 0, head));
    const other = try p.symbolic(.{ .hi = 128 });
    try std.testing.expect(!withinAllocation(&p, 0, base, 0, other));
    const wide = try p.symbolic(.{});
    const wrapped = try p.binary(106, head, wide);
    const unknown = proof.Value{ .borrow = .{ .memory = 0, .epoch = 0, .bytes = 0, .extent = wrapped.expr } };
    try std.testing.expect(!withinAllocation(&p, 0, unknown, 0, head));
    p.epochs[0] = p.freshEpoch(0);
    try std.testing.expect(!withinAllocation(&p, 0, base, 0, head));
}

test "affine scan agrees with independent projections past both storage limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "projection", 0, 0);
    const x = try p.symbolic(.{ .hi = 100 });
    const y = try p.symbolic(.{ .hi = 100 });
    const z = try p.symbolic(.{ .hi = 100 });
    const sum = try p.binary(106, try p.binary(106, x, y), z);
    const zero = try p.literal(0);
    // Distinct comparisons share the same expression. The tightest one
    // comes after both the record pool and the support masks are full.
    for (0..80) |i| {
        const edge = try p.binary(73, sum, try p.literal(@intCast(91 - i)));
        try p.guards.append(report.a, .{ .expr = edge.expr.?, .taken = true });
    }
    var scan: Scan = .{};
    const unrelated = try p.symbolic(.{ .hi = 100 });
    for ([_]proof.Value{ unrelated, x, y, z, sum, x }) |v| {
        const form = difference(v.expr.?, zero.expr.?).?;
        const expected = form.interval(&p).?;
        try std.testing.expectEqual(if (State.same(v.expr, unrelated.expr)) @as(i64, 100) else 11, expected.hi);
        try std.testing.expectEqual(expected, form.scanInterval(&p, &scan).?);
        const neg = difference(zero.expr.?, v.expr.?).?;
        try std.testing.expectEqual(neg.interval(&p).?, neg.scanInterval(&p, &scan).?);
    }
}

test "project a strict strided limit onto positive and negative linear objectives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "scaled", 0, 0);
    const x = try p.symbolic(.{ .hi = 15 });
    const y = try p.symbolic(.{ .hi = 15 });
    const zero = try p.literal(0);
    const upper = try p.literal(32);
    const sum = try p.binary(106, try p.binary(108, x, try p.literal(3)), try p.binary(116, y, try p.literal(1)));
    try p.assume(try p.binary(73, sum, upper), true);
    try std.testing.expectEqual(10, difference(x.expr.?, zero.expr.?).?.interval(&p).?.hi);
    try std.testing.expectEqual(-10, difference(zero.expr.?, x.expr.?).?.interval(&p).?.lo);
    const gap = difference(upper.expr.?, sum.expr.?).?.interval(&p).?;
    try std.testing.expectEqual(1, gap.lo);
    var scan: Scan = .{};
    inline for (.{ -5, -1, 1, 4 }) |a| {
        inline for (.{ -2, 1, 3, 6 }) |b| {
            var f = Form{};
            try std.testing.expect(f.accumulate(x.expr.?, @bitCast(@as(i32, a))));
            try std.testing.expect(f.accumulate(y.expr.?, @bitCast(@as(i32, b))));
            const bounds = f.interval(&p).?;
            try std.testing.expectEqual(bounds, f.scanInterval(&p, &scan).?);
            for (0..16) |i| for (0..16) |j| {
                if (3 * i + 2 * j >= 32) continue;
                const v = @as(i64, @intCast(i)) * a + @as(i64, @intCast(j)) * b;
                try std.testing.expect(v >= bounds.lo and v <= bounds.hi);
            };
        }
    }
}

test "wrap joined addresses before taking their union and distinguish independent conditions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "alternatives", 0, 0);
    const first = try p.symbolic(.{ .hi = 1 });
    const second = try p.symbolic(.{ .hi = 1 });
    const base = try p.select(try p.literal(0xfffffff0), try p.literal(5), first);
    for ([_]bool{ true, false }) |paired| {
        const offset = try p.select(try p.literal(20), try p.literal(7), if (paired) first else second);
        var address = try p.binary(106, base, offset);
        refineAccess(&p, &address);
        if (paired) {
            try std.testing.expectEqual(4, address.lo);
            try std.testing.expectEqual(12, address.hi);
        }
        for ([_]u32{ 0xfffffff0, 5 }, 0..) |x, i| {
            for ([_]u32{ 20, 7 }, 0..) |y, j| {
                if (paired and i != j) continue;
                const actual = x +% y;
                try std.testing.expect(address.lo <= actual and actual <= address.hi);
            }
        }
    }
}

test "eliminating an aligned limit gives a one-sided bound even for an equality" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "projection", 0, 0);
    const x = try p.symbolic(.{ .hi = 32 });
    const n = try p.symbolic(.{ .hi = 16, .alignment = 2 });
    const index = try p.symbolic(.{ .hi = 16, .alignment = 2 });
    const sum = try p.binary(106, x, try p.binary(108, n, try p.literal(2)));
    try p.assume(try p.binary(70, sum, try p.literal(32)), true);
    try p.assume(try p.binary(73, index, n), true);
    var scan: Scan = .{};
    for ([_]i32{ -5, -1, 1, 3 }) |a| {
        for ([_]i32{ -2, 1, 2, 6 }) |b| {
            var f = Form{};
            try std.testing.expect(f.accumulate(x.expr.?, @bitCast(a)));
            try std.testing.expect(f.accumulate(index.expr.?, @bitCast(b)));
            const bounds = f.interval(&p).?;
            try std.testing.expectEqual(bounds, f.scanInterval(&p, &scan).?);
            if (a == 1 and b == 2) try std.testing.expectEqual(24, bounds.hi);
            if (a == -1 and b == -2) try std.testing.expectEqual(-24, bounds.lo);
            for (1..5) |k| for (0..k) |j| {
                const position: i64 = @intCast(32 - 8 * k);
                const item: i64 = @intCast(4 * j);
                const value = position * a + item * b;
                try std.testing.expect(value >= bounds.lo and value <= bounds.hi);
            };
        }
    }
}

test "a comparison on a possibly wrapped index cannot bound the underlying word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "wrap", 0, 0);
    const x = try p.symbolic(.{});
    const y = try p.symbolic(.{ .hi = 7 });
    const zero = try p.literal(0);
    const upper = try p.literal(32);
    const doubled = try p.binary(116, x, try p.literal(1));
    try p.assume(try p.binary(73, try p.binary(106, doubled, y), upper), true);
    try p.assume(try p.binary(73, try p.binary(106, x, try p.literal(1)), upper), true);
    const bounds = difference(x.expr.?, zero.expr.?).?.interval(&p).?;
    try std.testing.expectEqual(std.math.maxInt(u32), bounds.hi);
}

test "alignment padding covers a full final record only with sufficient rounding and no wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "records", 0, 0);
    const base = try p.symbolic(.{ .hi = 4096 });
    const n = try p.symbolic(.{ .lo = 1, .hi = 1000 });
    const i = try p.symbolic(.{ .hi = 999 });
    try p.assume(try p.binary(73, i, n), true);
    const stride = try p.literal(20);
    const bytes = try p.binary(108, n, stride);
    const addr = try p.binary(106, base, try p.binary(108, i, stride));
    const word = try p.literal(4);
    const mask = try p.literal(0xfffffff0);
    const up = try p.binary(113, try p.binary(106, bytes, try p.literal(15)), mask);
    const down = try p.binary(113, bytes, mask);
    var r = proof.Range{ .mem = 0, .base = base.expr.?, .width = up.expr.? };
    try std.testing.expect(contains(&p, r, addr, 16, word));
    try std.testing.expect(!contains(&p, r, addr, 17, word));
    r.width = down.expr.?;
    try std.testing.expect(!contains(&p, r, addr, 16, word));
    const huge = try p.symbolic(.{ .lo = 0xfffffff1 });
    r.width = (try p.binary(113, try p.binary(106, huge, try p.literal(15)), mask)).expr.?;
    try std.testing.expect(!contains(&p, r, base, 0, huge));
}
