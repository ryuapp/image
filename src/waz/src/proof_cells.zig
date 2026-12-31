//! Local memory-content facts. Retain only bytes guaranteed to be
//! present after a successful instruction. The abstract integer domain
//! represents the low word, including for i64 loads and stores.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Expr = proof.Expr;
const Value = proof.Value;
const same = State.same;
const max = std.math.maxInt(u32);

// Numeric contents shared by all initialized lanes of a counted store.
// A guard on a particular read can narrow that read, never this summary.
// The first lane remains an ordinary cell for scalar consumers.
pub const Series = struct {
    stride: u32,
    count: u32,
    // Invalidation must include every possible record, even when only
    // one is guaranteed before the caller checks the index.
    ceiling: u32 = 0,
    lo: u32,
    hi: u32,
    zeros: u5,

    fn select(a: Series, first: u32, last: u32, step: u64, lane_width: u32, width: u32) ?u32 {
        if (width > lane_width) return null;
        const delta = first % a.stride;
        if (delta > lane_width - width) return null;
        const n = (last - first) / step;
        if (n != 0 and step % a.stride != 0) return null;
        if ((first + n * step) / a.stride >= a.count) return null;
        return delta;
    }

    pub fn common(left: ?Series, right: ?Series) ?Series {
        const a = left orelse return null;
        const b = right orelse return null;
        if (a.stride != b.stride) return null;
        return .{
            .stride = a.stride,
            .count = @min(a.count, b.count),
            .ceiling = @max(a.ceiling, b.ceiling),
            .lo = @min(a.lo, b.lo),
            .hi = @max(a.hi, b.hi),
            .zeros = @min(a.zeros, b.zeros),
        };
    }

    fn value(a: Series) Value {
        return .{ .lo = a.lo, .hi = a.hi, .alignment = a.zeros };
    }
};

pub const Cell = struct {
    mem: u32,
    base: Value,
    offset: u32,
    width: u32,
    value: Value,
    // A fill is a one-byte cell with a guaranteed repetition count.
    // Scalar summaries may forget the repetitions and keep the first byte.
    repetitions: u32 = 1,
    series: ?Series = null,
    length: ?*const Expr = null,

    // The envelope may contain holes and is used only to disprove aliasing.
    fn envelope(c: Cell) u32 {
        const a = c.series orelse return c.size();
        const count = if (c.length != null) @max(a.count, a.ceiling) else a.count;
        return (count - 1) * a.stride + c.width;
    }

    pub fn intersectLayout(c: *Cell, other: Cell) void {
        c.repetitions = @min(c.repetitions, other.repetitions);
        c.series = Series.common(c.series, other.series);
        if (c.series == null or !same(c.length, other.length)) c.length = null;
    }

    pub fn copyLayout(c: *Cell, source: Cell, bytes: u32) void {
        c.repetitions = @min(source.repetitions, bytes);
        var a = source.series orelse return;
        a.count = @min(a.count, 1 + (bytes - c.width) / a.stride);
        c.length = if (bytes >= source.envelope()) source.length else null;
        if (a.count > 1 or c.length != null) c.series = a;
    }

    fn size(c: Cell) u32 {
        return @max(c.width, c.repetitions);
    }

    fn distance(c: Cell, addr: Value, off: u32) ?u32 {
        if (addr.lo == addr.hi and c.base.lo == c.base.hi)
            return addr.lo +% off -% c.base.lo -% c.offset;
        const a = address(c.base, c.offset);
        const b = address(addr, off);
        if (same(a.base, b.base)) return b.offset -% a.offset;
        const diff = @import("proof_affine.zig").separation(b.base, a.base) orelse return null;
        if (diff.bits != 32) return null;
        return diff.bias +% b.offset -% a.offset;
    }
    // Content equality uses the low 32 address bits. Two *successful*
    // accesses with equal residues have equal byte addresses. This
    // normalization must never be used to justify physical bounds.
    pub const Address = struct { base: ?*const Expr, offset: u32 };
    pub fn address(addr: Value, off: u32) Address {
        var offset = off;
        var root = addr.expr;
        while (root) |x| {
            if (x.op != 106 and x.op != 107) break;
            if (x.b.?.op == 65) {
                offset = if (x.op == 106) offset +% x.b.?.value else offset -% x.b.?.value;
                root = x.a;
            } else if (x.op == 106 and x.a.?.op == 65) {
                offset +%= x.a.?.value;
                root = x.b;
            } else break;
        }
        return .{ .base = root, .offset = offset };
    }
    pub fn matches(c: Cell, addr: Value, off: u32) bool {
        if (addr.lo == addr.hi and c.base.lo == c.base.hi)
            return @as(u64, c.base.lo) + c.offset == @as(u64, addr.lo) + off;
        return c.distance(addr, off) == 0;
    }
    // On the normal edge of memory.copy both ranges fit memory32.
    // A modular distance inside the guaranteed prefix therefore names
    // a real source byte even when the original expression wrapped.
    pub fn relative(c: Cell, src: Value, guaranteed: u32) ?u32 {
        if (c.width > guaranteed) return null;
        const delta = 0 -% (c.distance(src, 0) orelse return null);
        return if (delta <= guaranteed - c.width) delta else null;
    }
    fn misses(c: Cell, first: u32, last: u32, step: u64, width: u32) bool {
        if (@as(u64, last) + width > 1 << 32) return false;
        if (first >= c.envelope()) return true;
        const series = c.series orelse return false;
        // Every candidate has the same position within a record. The
        // complete write must stay in the gap before the next lane.
        if (first != last and step % series.stride != 0) return false;
        const lane = first % series.stride;
        return lane >= c.width and width <= series.stride - lane;
    }

    fn disjoint(c: Cell, p: *State, addr: Value, off: u32, width: u32) bool {
        if (width == 0) return true;
        const a = address(c.base, c.offset);
        const b = address(addr, off);
        // Both circular distances must accommodate their respective
        // interval, including a store spanning the zero residue.
        if (same(a.base, b.base)) {
            const d = b.offset -% a.offset;
            return c.misses(d, d, 0, width);
        }
        if (@import("proof_affine.zig").separation(a.base, b.base)) |diff| {
            var gap = diff;
            gap.bias +%= a.offset -% b.offset;
            if (gap.disjoint(c.envelope(), width)) return true;
        }
        // A variable-length prefix and its following array may share
        // every low bit. Cancel the common origin, then test both ends
        // of the remaining interval against the entire possible array,
        // including displacement across memory32 address zero.
        if (c.series != null and a.base != null and b.base != null) {
            if (@import("proof_affine.zig").indices(p, b.base.?, a.base.?, b.offset -% a.offset)) |gap| {
                if (c.misses(gap.first, gap.last, gap.step, width)) return true;
            }
        }
        if (@as(u64, c.base.hi) + c.offset + c.envelope() > @as(u64, max) + 1) return false;
        return @as(u64, c.base.hi) + c.offset + c.envelope() <= @as(u64, addr.lo) + off or
            @as(u64, addr.hi) + off + width <= @as(u64, c.base.lo) + c.offset;
    }
};
pub fn invalidateCells(p: *State, private_memory: ?u32, addr: Value, off: u32, width: u32) void {
    var i = p.cells.items.len;
    while (i > 0) {
        i -= 1;
        if (private_memory) |mem| if (p.cells.items[i].mem != mem) continue;
        if (!p.cells.items[i].disjoint(p, addr, off, width)) _ = p.cells.swapRemove(i);
    }
}

// An aligned store with the same residue as a tracked word either
// replaces it completely or misses it. Join both possibilities for
// a loop header. A fill cannot be weakened this way, because all of
// its bytes would no longer be known equal.
pub fn loopStore(p: *State, mem: u32, addr: Value, off: u32, width: u32, value: Value) void {
    var i = p.cells.items.len;
    while (i != 0) {
        i -= 1;
        const c = &p.cells.items[i];
        if (c.mem != mem or c.disjoint(p, addr, off, width)) continue;
        if (c.series != null or c.width != width or c.repetitions != 1 or value.hi > mask(width) or
            !sameLane(c.*, addr, off, width))
        {
            _ = p.cells.swapRemove(i);
            continue;
        }
        c.value = .{
            .lo = @min(c.value.lo, value.lo),
            .hi = @max(c.value.hi, value.hi),
            .alignment = @min(c.value.zeros(), value.zeros()),
        };
    }
}

fn sameLane(c: Cell, addr: Value, off: u32, width: u32) bool {
    const shift = @ctz(width);
    const residue = off -% c.offset;
    if (addr.zeros() >= shift and c.base.zeros() >= shift and residue % width == 0) return true;
    const d = @import("proof_affine.zig").separation(addr.expr, c.base.expr) orelse return false;
    return d.bits >= shift and (d.bias +% residue) % width == 0;
}
pub const Read = struct {
    width: u32,
    signed: bool,

    pub fn decode(op: u16) ?Read {
        return switch (op) {
            40, 41, 52, 53 => .{ .width = 4, .signed = false },
            44, 45, 48, 49 => .{ .width = 1, .signed = op % 2 == 0 },
            46, 47, 50, 51 => .{ .width = 2, .signed = op % 2 == 0 },
            else => null,
        };
    }

    pub fn extend(r: Read, p: *State, v: Value) !Value {
        if (!r.signed or v.hi <= mask(r.width) / 2) return v;
        const shift = try p.literal(32 - 8 * r.width);
        return p.binary(117, try p.binary(116, v, shift), shift);
    }
};

fn mask(width: u32) u32 {
    return switch (width) {
        1 => 255,
        2 => 65535,
        4 => max,
        else => unreachable,
    };
}

pub fn truncateWord(p: *State, v: Value, width: u32) !Value {
    const limit = mask(width);
    return if (v.hi <= limit) v else p.binary(113, v, try p.literal(limit));
}

fn extract(p: *State, c: Cell, delta: u32, width: u32) !Value {
    const v = p.refine(c.value);
    if (c.repetitions > 1) {
        if (width == 1) return v;
        return p.binary(108, v, try p.literal(mask(width) / 255));
    }
    return subword(p, v, delta, width);
}

fn subword(p: *State, word: Value, delta: u32, width: u32) !Value {
    var v = word;
    if (delta != 0) v = try p.binary(118, v, try p.literal(8 * delta));
    return truncateWord(p, v, width);
}

// Cancel the common base before enumerating lanes. Each possible
// offset must be covered by a complete cell, including bytes between
// entries if alignment is not known. Never splice allocation epochs
// or reuse a particular lane's expression as the selected value.
fn indexed(p: *State, mem: u32, addr: Value, off: u32, width: u32) !?Value {
    const pointer = addr.expr orelse return null;
    if (p.cells.items.len == 0 or (pointer.op == 65 and addr.lo == addr.hi)) return null;
    for (p.cells.items) |anchor| {
        if (anchor.mem != mem or anchor.size() < width) continue;
        if (anchor.series == null and
            (@as(u64, anchor.base.hi) + anchor.offset + anchor.size() <= @as(u64, addr.lo) + off or
                @as(u64, addr.hi) + off + width <= @as(u64, anchor.base.lo) + anchor.offset)) continue;
        const origin = anchor.base.expr orelse continue;
        if (anchor.length) |len| if (anchor.series) |series| {
            // The trip count is symbolic. A strict guard relating this
            // particular index to that same count selects a whole lane.
            for (p.guards.items) |guard| {
                const g = guard.unsigned() orelse continue;
                if (g.step == 0 or !State.atMost(g.right, len)) continue;
                const d = @import("proof_affine.zig").laneOffset(pointer, origin, off -% anchor.offset, g.left, series.stride) orelse continue;
                if (d <= anchor.width - width) return try subword(p, series.value(), d, width);
            }
        };
        const set = @import("proof_affine.zig").indices(p, pointer, origin, off -% anchor.offset) orelse continue;
        if (anchor.series) |a| {
            if (a.select(set.first, set.last, set.step, anchor.width, width)) |delta|
                return try subword(p, a.value(), delta, width);
        }
        if (set.first > anchor.size() - width) continue;
        if (anchor.repetitions > 1 and set.last <= anchor.size() - width)
            return (try extract(p, anchor, set.first, width)).summary();
        const count = (set.last - set.first) / set.step + 1;
        if (count > State.cell_limit) continue;
        var combined: ?Value = null;
        var offset: u64 = set.first;
        while (offset <= set.last) : (offset += set.step) {
            for (p.cells.items) |cell| {
                if (cell.mem != mem or cell.size() < width) continue;
                const base = cell.distance(anchor.base, anchor.offset) orelse continue;
                const delta = base +% @as(u32, @intCast(offset));
                if (delta > cell.size() - width) continue;
                const v = (try extract(p, cell, delta, width)).summary();
                if (combined) |*previous| previous.join(v) else combined = v;
                break;
            } else return null;
        }
        return combined;
    }
    return null;
}

// A subword has no independent lifetime. Only a full word can
// transport the pointer metadata unless all discarded bits are zero.
pub fn lookup(p: *State, mem: u32, addr: Value, off: u32, width: u32) !?Value {
    var lo: u32 = 0;
    var hi = mask(width);
    for (p.cells.items) |c| {
        if (c.mem != mem) continue;
        const delta = c.distance(addr, off) orelse continue;
        if (width <= c.size() and delta <= c.size() - width) return try extract(p, c, delta, width);
        if (c.series) |a| {
            if (a.select(delta, delta, 1, c.width, width)) |at|
                return try subword(p, a.value(), at, width);
        }
        // Combine disjoint and partially overlapping fields in little-endian
        // order. A byte crossing a carry boundary has the full range. Keep
        // unknown bytes unconstrained and never splice pointer provenance.
        if (delta >= c.size() and 0 -% delta >= width) continue;
        const v = p.refine(c.value);
        for (0..width) |i| {
            const j = delta +% @as(u32, @intCast(i));
            if (j >= c.size()) continue;
            const src: u5 = if (c.repetitions > 1) 0 else @intCast(j * 8);
            const dst: u5 = @intCast(i * 8);
            const a = v.lo >> src;
            const b = v.hi >> src;
            if (a >> 8 != b >> 8) continue;
            const lower = @max((lo >> dst) & 255, a & 255);
            const upper = @min((hi >> dst) & 255, b & 255);
            if (lower > upper) return null;
            const keep = ~(@as(u32, 255) << dst);
            lo = (lo & keep) | (lower << dst);
            hi = (hi & keep) | (upper << dst);
        }
    }
    if (lo == 0 and hi == mask(width)) return indexed(p, mem, addr, off, width);
    if (lo == hi) return try p.literal(lo);
    return .{ .lo = lo, .hi = hi };
}

pub fn loadInt(p: *State, mem: u32, addr: Value, off: u32, read: Read) !Value {
    const v = try lookup(p, mem, addr, off, read.width) orelse
        try retainCell(p, mem, addr, off, read.width, .{ .hi = mask(read.width) });
    return read.extend(p, v);
}

pub fn retainFill(p: *State, mem: u32, addr: Value, byte: Value, count: u32) !void {
    if (count == 0) return;
    const i = p.cells.items.len;
    _ = try retainCell(p, mem, addr, 0, 1, try truncateWord(p, byte, 1));
    if (i < p.cells.items.len) p.cells.items[i].repetitions = count;
}

// A passive segment is immutable until dropped. The linker supplies
// no bytes for active or possibly dropped segments. Only the prefix
// copied on every normal edge is available to a subsequent read.
pub fn retainInit(p: *State, mem: u32, addr: Value, segment: []const u8, src: Value, count: Value) !void {
    if (count.lo == 0 or count.lo > State.cell_limit or count.lo > segment.len) return;
    if (!p.report.use_prior and @as(u64, src.hi) + count.hi > segment.len) return;
    const width = @min(count.lo, State.cell_limit - p.cells.items.len);
    if (width == 0) return;

    // Round the first candidate upwards in widened arithmetic. A
    // successful initialization cannot start past len - count.lo.
    const step = @as(u64, 1) << src.zeros();
    const first = std.mem.alignForward(u64, src.lo, step);
    const last: u64 = @min(src.hi, segment.len - count.lo);
    if (first > last) return;
    const candidates = (last - first) / step + 1;
    // Bound the work per instruction. Never sample a subset of starts.
    const max_bytes = 4096;
    if (candidates * width > max_bytes) return;
    for (0..width) |i| {
        var minimum: u8 = 255;
        var maximum: u8 = 0;
        var bits: u8 = 0;
        var offset = first;
        while (offset <= last) : (offset += step) {
            const byte = segment[@as(usize, @intCast(offset)) + i];
            minimum = @min(minimum, byte);
            maximum = @max(maximum, byte);
            bits |= byte;
        }
        const byte: Value = if (minimum == maximum) try p.literal(minimum) else .{
            .lo = minimum,
            .hi = maximum,
            .alignment = @ctz(bits),
        };
        _ = try retainCell(p, mem, addr, @intCast(i), 1, byte);
    }
}

pub fn retainCell(p: *State, mem: u32, addr: Value, off: u32, width: u32, x: Value) !Value {
    const v = try p.symbolic(x);
    if (p.cells.items.len < State.cell_limit and (addr.expr != null or addr.lo == addr.hi)) {
        try p.cells.append(p.report.a, .{ .mem = mem, .base = addr, .offset = off, .width = width, .value = v });
    }
    return v;
}

test "record gaps only protect fields when every possible write fits in a gap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator(), .use_prior = false };
    var p = try State.init(&report, "fields", 1, 1);
    const base = try p.get(0);
    const length = try p.symbolic(.{ .lo = 1, .hi = 1024 });
    const c = Cell{
        .mem = 0,
        .base = base,
        .offset = 0,
        .width = 4,
        .value = .{ .hi = 100 },
        .series = .{ .count = 1, .ceiling = 1024, .stride = 12, .lo = 0, .hi = 100, .zeros = 0 },
        .length = length.expr,
    };
    const index = try p.symbolic(.{ .hi = 1023 });
    const record = try p.binary(106, base, try p.binary(108, index, try p.literal(12)));
    try std.testing.expect(c.disjoint(&p, record, 4, 8));
    try std.testing.expect(!c.disjoint(&p, record, 3, 8));
    try std.testing.expect(!c.disjoint(&p, record, 4, 9));
    const other = try p.binary(106, base, try p.binary(108, index, try p.literal(8)));
    try std.testing.expect(!c.disjoint(&p, other, 4, 4));
    const before = try p.binary(107, base, try p.literal(3));
    try std.testing.expect(c.disjoint(&p, before, 0, 3));
    try std.testing.expect(!c.disjoint(&p, before, 0, 4));
    try std.testing.expect(!c.disjoint(&p, base, 1023 * 12 + 3, 1));
}

test "a dynamic subword must fit completely inside its fill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "fill", 1, 1);
    const base = try p.get(0);
    try retainFill(&p, 0, base, try p.literal(1), 256);
    const addr = try p.binary(106, base, try p.symbolic(.{ .hi = 252 }));
    const word = (try lookup(&p, 0, addr, 0, 4)).?;
    try std.testing.expectEqual(@as(u32, 0x01010101), word.lo);
    try std.testing.expectEqual(word.lo, word.hi);
    try std.testing.expect(try lookup(&p, 0, addr, 1, 4) == null);
    try std.testing.expect(try lookup(&p, 1, addr, 0, 4) == null);
}

test "initialization ranges respect alignment, guaranteed length and enumeration budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator(), .use_prior = false };
    var p = try State.init(&report, "segment", 1, 1);
    const dst = try p.get(0);
    const data = [_]u8{ 0, 250, 2, 250, 10, 250, 4, 250 };
    const byte = Value{ .lo = 1, .hi = 1 };
    try retainInit(&p, 0, dst, &data, .{ .lo = 1, .hi = 7, .alignment = 1 }, byte);
    const aligned = (try lookup(&p, 0, dst, 0, 1)).?;
    try std.testing.expectEqual(2, aligned.lo);
    try std.testing.expectEqual(10, aligned.hi);
    try std.testing.expectEqual(1, aligned.zeros());
    p.cells.clearRetainingCapacity();
    try retainInit(&p, 0, dst, &data, .{ .hi = 7 }, .{ .lo = 1, .hi = 2 });
    try retainInit(&p, 0, dst, &data, .{ .hi = 1 }, .{ .hi = 2 });
    try std.testing.expectEqual(0, p.cells.items.len);
    report.use_prior = true;
    try retainInit(&p, 0, dst, &data, .{ .lo = 7, .hi = max }, .{ .lo = 1, .hi = 2 });
    try std.testing.expectEqual(250, (try lookup(&p, 0, dst, 0, 1)).?.lo);
    try std.testing.expect(try lookup(&p, 0, dst, 1, 1) == null);
    p.cells.clearRetainingCapacity();
    const large: [4097]u8 = @splat(1);
    try retainInit(&p, 0, dst, &large, .{ .hi = 4096 }, byte);
    try retainInit(&p, 0, dst, &data, .{ .lo = max - 2, .hi = max, .alignment = 2 }, byte);
    try std.testing.expectEqual(0, p.cells.items.len);
}
