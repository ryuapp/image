//! Proofs for memory32 accesses in linked WAT. Operand values are unsigned
//! intervals and optional exact bit-vector expressions. Unknown facts never
//! authorize an access. Only the report consumes these results.
const std = @import("std");
const S = []const u8;
const max = std.math.maxInt(u32);
const Ir = @import("proof_ir.zig");
const affine = @import("proof_affine.zig");
const arithmetic = @import("proof_arithmetic.zig");
const query = @import("proof_query.zig");
const report_types = @import("proof_report.zig");
pub const query_limit = report_types.query_limit;
pub const Report = report_types.Report;
const access_check = @import("proof_access.zig");
const domain = @import("proof_values.zig");
const Displacement = domain.Displacement;
const Choice = domain.Choice;
const Tagged = domain.Tagged;
const Residue = domain.Residue;
pub const min_u = domain.min_u;
pub const max_u = domain.max_u;

// Limit the size of each numeric expression. A predicate can compare
// two such terms without expanding either of them.
const term_limit = 25;

test "scanning repeated endpoints preserves distinct memories, symbols and larger spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = Report{ .a = arena.allocator() };
    var p = try State.init(&report, "endpoints", 2, 2);
    p.pages = try report.a.dupe(u32, &.{ 0, 0 });
    p.ceilings = try report.a.dupe(u32, &.{ 65536, 65536 });
    const a = try p.get(0);
    const b = try p.get(1);
    for (0..16) |_| try p.remember(0, a, 8);
    try std.testing.expect(!p.covered(1, a, 8));
    try std.testing.expect(!p.covered(0, b, 8));
    try p.remember(1, a, 8);
    try p.remember(0, a, 16);
    // All of these symbols have the same shape but distinct identities.
    for (0..80) |_| try p.remember(0, try p.symbolic(.{}), 8);
    try p.remember(0, b, 8);
    try std.testing.expect(p.covered(1, a, 8));
    try std.testing.expect(!p.covered(1, a, 9));
    try std.testing.expect(p.covered(0, b, 8));
    try std.testing.expect(!p.covered(0, b, 9));
    try std.testing.expectEqual(16, p.refine(a).span.?.bytes);
}

test "projection reuse requires unchanged locals, guards and range operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = Report{ .a = arena.allocator() };
    var p = try State.init(&report, "projection", 2, 2);
    const a = try p.get(0);
    const b = try p.get(1);
    var w = State.Projection{};
    p.locals[0].hi = 17;
    try std.testing.expectEqual(17, affine.Scan.limitsOf(w.acquire(&p), &p, a.expr.?).hi);
    p.locals[0].hi = 47;
    try std.testing.expectEqual(47, affine.Scan.limitsOf(w.acquire(&p), &p, a.expr.?).hi);
    p.locals[0].expr = b.expr;
    try std.testing.expectEqual(max, affine.Scan.limitsOf(w.acquire(&p), &p, a.expr.?).hi);
    const order = try p.binary(73, a, b);
    try p.guards.append(report.a, .{ .expr = order.expr.?, .taken = true });
    try p.ranges.append(report.a, .{ .base = a.expr.?, .width = b.expr.?, .mem = 0 });
    w.acquire(&p).mapped = true;
    try std.testing.expect(w.acquire(&p).mapped);
    p.guards.items[0].taken = false;
    try std.testing.expect(!w.acquire(&p).mapped);
    w.acquire(&p).mapped = true;
    p.ranges.items[0].width = a.expr.?;
    try std.testing.expect(!w.acquire(&p).mapped);
}

pub const Expr = domain.Expr;
pub const Value = domain.Value;
pub const Lower = domain.Lower;
pub const TupleRow = domain.TupleRow;
pub const TupleSlot = domain.TupleSlot;
pub const Guard = domain.Guard;
pub const Range = domain.Range;
pub const PageCases = domain.PageCases;

test "infeasible aligned intervals cannot invert an inverse multiplication bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = Report{ .a = arena.allocator() };
    var p = try State.init(&report, "inverse", 2, 2);
    const aligned = try p.symbolic(.{ .lo = 1, .hi = 3, .alignment = 2 });
    const factor = try p.binary(108, aligned, try p.literal(1));
    try std.testing.expect(factor.lo <= factor.hi);
    p.locals[0] = try p.symbolic(.{ .hi = 50 });
    p.locals[1] = factor;
    const product = try p.binary(108, p.locals[1], p.locals[0]);
    // A conflicting edge can be visited while refining candidate facts.
    // It must not publish a bound on the unrelated operand.
    p.locals[1].hi = 0;
    p.narrow(product.expr.?, 0, 5);
    try std.testing.expectEqual(50, p.locals[0].hi);
}

test "aligned masked addresses retain physical room without widening the allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = Report{ .a = arena.allocator() };
    var p = try State.init(&report, "bounds", 1, 1);
    var pages = [_]u32{1};
    var ceilings = [_]u32{32};
    p.pages = &pages;
    p.ceilings = &ceilings;
    const x = try p.symbolic(.{ .lo = 1, .hi = 90000, .span = .{ .memory = 0, .bytes = 1 } });
    const aligned = p.refine(try p.binary(113, x, try p.literal(0xfffffff0)));
    try std.testing.expectEqual(16, aligned.span.?.bytes);
    try std.testing.expect(aligned.borrow == null);
    const widened = try p.binary(114, x, try p.literal(15));
    try std.testing.expect(widened.span == null);
    const remainder = try p.binary(112, try p.get(0), x);
    try std.testing.expectEqual(2, remainder.span.?.bytes);
    try std.testing.expect(remainder.borrow == null);
}

pub fn comparisonOnEdge(op: u16, taken: bool) ?u16 {
    if (op < 70 or op > 79) return null;
    if (taken) return op;
    return switch (op) {
        70 => 71,
        71 => 70,
        72 => 78,
        74 => 76,
        76 => 74,
        78 => 72,
        73 => 79,
        75 => 77,
        77 => 75,
        79 => 73,
        else => unreachable,
    };
}

pub const State = struct {
    pub const Evidence = struct {
        condition: *const Expr,
        taken: bool,
        facts: []Fact,
        ranges: []Range,

        pub fn capture(p: *State, condition: *const Expr, taken: bool, facts: []const Fact, ranges: []const Range) !Evidence {
            return .{
                .condition = condition,
                .taken = taken,
                .facts = try p.report.a.dupe(Fact, facts[0..@min(32, facts.len)]),
                .ranges = try p.report.a.dupe(Range, ranges[0..@min(16, ranges.len)]),
            };
        }
    };
    pub const cell_limit = 32;
    projection: ?*Projection = null,
    evidence: std.ArrayList(Evidence) = .empty,
    cases: PageCases = .{},
    balances: []const @import("proof_balance.zig").Pair = &.{},
    totals: []const @import("proof_totals.zig") = &.{},
    summaries: []const @import("inference.zig").Summary = &.{},

    report: *Report,
    name: S,
    locals: []Value,
    stack: std.ArrayList(Value) = .empty,
    conditional: std.ArrayList(struct { condition: *const Expr, memory: u32, yes: u32, no: u32 }) = .empty,
    facts: std.ArrayList(Fact) = .empty,
    guards: std.ArrayList(Guard) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    params: []Value = &.{},
    globals: std.AutoHashMapUnmanaged(u32, Value) = .empty,
    epochs: [64]usize = @splat(0),
    issued: [64]usize = @splat(0),
    pages: []u32 = &.{},
    ceilings: []u32 = &.{},
    // Memory contents are versioned separately from capacity. The native
    // IR has only unshared memories. Imported memories may alias, hence
    // stores must invalidate even other indices unless disjoint by offset.
    const contents = @import("proof_cells.zig");
    pub const Cell = contents.Cell;
    pub const invalidateCells = contents.invalidateCells;
    pub const loadInt = contents.loadInt;
    pub const retainCell = contents.retainCell;
    pub fn completedRange(p: *State, capacity: u64, base: Value, width: Value) void {
        if (!p.report.use_prior) return;
        if (base.expr) |e| p.narrow(e, 0, @intCast(@min(max, capacity -| width.lo)));
        if (width.expr) |e| p.narrow(e, 0, @intCast(@min(max, capacity -| base.lo)));
    }
    pub fn range(p: *State, mem: u32, base: Value, width: Value) !void {
        p.ensure(mem, @as(u64, base.lo) + width.lo);
        p.completedRange(@as(u64, p.ceilings[mem]) << 16, base, width);
        if (base.expr == null or width.expr == null) return;
        for (p.ranges.items) |saved| {
            if (saved.mem != mem) continue;
            if (same(saved.base, base.expr) and same(saved.width, width.expr)) return;
            // A checked [x, x+y) also covers [0, (x+y) mod 2^32).
            // Avoid spending a second solver slot on the weaker end.
            if (base.hi == 0 and width.expr.?.op == 106) {
                const sum = width.expr.?;
                if ((same(saved.base, sum.a) and same(saved.width, sum.b)) or
                    (same(saved.base, sum.b) and same(saved.width, sum.a))) return;
            }
        }
        try p.ranges.append(p.report.a, .{ .mem = mem, .base = base.expr.?, .width = width.expr.? });
    }
    // A completed physical range gives base + width <= capacity in
    // widened arithmetic. Later guards on either immutable operand may
    // raise the page floor or lower the opposite operand's ceiling.
    fn revisitRanges(p: *State, condition: *const Expr) void {
        if (p.ranges.items.len == 0) return;
        for (p.ranges.items) |r| {
            if (!r.mentions(condition)) continue;
            const x = p.guarded(p.expressionValue(r.base));
            const y = p.guarded(p.expressionValue(r.width));
            p.ensure(r.mem, @as(u64, x.lo) + y.lo);
            p.completedRange(@as(u64, p.ceilings[r.mem]) << 16, x, y);
        }
    }

    pub fn memorySize(p: *State, mem: u32) !Value {
        const pages = p.pages[mem];
        const hi = @max(pages, p.ceilings[mem]);
        const fresh = Value{ .lo = pages, .hi = hi, .expr = try p.node(.{ .op = 32, .lo = pages, .hi = hi, .page_memory = mem }) };
        try @import("proof_pages.zig").sample(p, mem, fresh);
        return fresh;
    }
    pub fn symbolic(p: *State, x: Value) !Value {
        var v = x;
        if (v.expr == null) v.expr = try p.node(.{ .op = 32, .lo = v.lo, .hi = v.hi, .zeros = v.zeros() });
        return v;
    }
    pub fn readGlobal(p: *State, j: u32, default: Value) !Value {
        const slot = try p.globals.getOrPut(p.report.a, j);
        if (!slot.found_existing) {
            slot.value_ptr.* = default;
        } else {
            // Joining paths can drop a local fact. The initializer and
            // all-writer summary still apply on every path to this read.
            const v = slot.value_ptr;
            const lo = @max(v.lo, default.lo);
            const hi = @min(v.hi, default.hi);
            if (lo <= hi) {
                v.alignment = @max(v.zeros(), default.zeros());
                v.lo = lo;
                v.hi = hi;
            }
            if (default.span) |span| if (v.span == null or (v.span.?.memory == span.memory and v.span.?.bytes < span.bytes)) {
                v.span = span;
            };
        }
        const current = slot.value_ptr;
        if (current.nonzero_span == null) current.nonzero_span = default.nonzero_span;
        if (current.expr == null) current.expr = try p.node(.{ .op = 32, .lo = current.lo, .hi = current.hi, .zeros = current.zeros(), .global_index = j });
        p.cases.imply(p, current.expr.?, current.lo, current.hi);
        return p.refine(slot.value_ptr.*);
    }
    pub fn same(x: ?*const Expr, y: ?*const Expr) bool {
        const a = x orelse return false;
        const b = y orelse return false;
        if (a == b) return true;
        if (a.op != b.op or a.size != b.size or a.op == 32) return false;
        if (a.op == 65) return a.value == b.value;
        return same(a.a, b.a) and same(a.b, b.b);
    }
    // A value may be read again through a global, a tracked field or a
    // different alias after its guard. Narrow the read, never the backing
    // storage: br_if and br_table only save locals for temporary edges.
    fn guarded(p: *State, value: Value) Value {
        var v = value;
        const id = v.expr orelse return v;
        if (v.lo == v.hi) return v;
        for (p.guards.items) |g| {
            const e = g.expr;
            if (same(id, e)) v.intersect(@intFromBool(g.taken), if (g.taken) max else 0);
            if (e.op < 70 or e.op > 79) continue;
            const equal = (e.op == 70 and g.taken) or (e.op == 71 and !g.taken);
            if ((e.op == 70 or e.op == 71) and !equal) {
                const other = if (same(id, e.a)) e.b.? else if (same(id, e.b)) e.a.? else continue;
                const bound = p.bounds(other);
                if (bound.lo == bound.hi) {
                    if (v.lo == bound.lo) v.intersect(v.lo +| 1, max);
                    if (v.hi == bound.hi) v.intersect(0, v.hi -| 1);
                }
                continue;
            }
            const order = g.unsigned() orelse continue;
            const left = order.left;
            const right = order.right;
            const step = order.step;
            if (same(id, left)) {
                const y = p.bounds(right);
                v.intersect(if (equal) y.lo else 0, y.hi -| step);
            }
            if (same(id, right)) {
                const x = p.bounds(left);
                v.intersect(x.lo +| step, if (equal) x.hi else max);
            }
        }
        // Keep gaps between writer ranges until the read is guarded.
        // Do not treat an empty set of candidates as a proof.
        if (v.lo != 0 or v.hi != max) {
            var lo: u32 = max;
            var hi: u32 = 0;
            for (p.cases.alternatives(id)) |entry| {
                if (entry.hi < v.lo or entry.lo > v.hi) continue;
                lo = @min(lo, entry.lo);
                hi = @max(hi, entry.hi);
            }
            if (lo <= hi) v.intersect(lo, hi);
        }
        return v;
    }
    // A tuple belongs to one invocation. Correlate only fresh payload
    // symbols, never a caller's pre-existing expression or another call.
    pub fn tagTuple(p: *State, values: []Value, results: anytype, rows: []const TupleRow, callers: usize) !void {
        if (rows.len < 2) return;
        const a = p.report.a;
        const tagged = try a.create(Tagged);
        const symbols = try a.alloc(*const Expr, values.len);
        tagged.* = .{ .symbols = symbols, .rows = rows, .epochs = p.epochs, .callers = callers };
        for (values, results, symbols) |*v, result, *symbol| {
            const id = v.expr.?;
            if (result.expr == null and id.op == 32) {
                var copy = id.*;
                copy.tagged = tagged;
                v.expr = try p.node(copy);
            }
            symbol.* = v.expr.?;
        }
    }
    // Keep the feasible rows as a bit set. Each return contributes a
    // whole tuple, so two guards cannot select components from different
    // exits. Only use direct bounds here to avoid recursive refinement.
    pub fn feasible(p: *State, tagged: *const Tagged) u16 {
        var mask: u16 = @as(u16, std.math.maxInt(u16)) >> @intCast(16 - tagged.rows.len);
        for (tagged.symbols, 0..) |id, i| {
            var key = p.bounds(id);
            key.expr = id;
            key = p.guarded(key);
            if (key.lo == 0 and key.hi == max) continue;
            for (tagged.rows, 0..) |row, j| {
                if (!row.slots[i].overlaps(key)) mask &= ~(@as(u16, 1) << @intCast(j));
            }
            if (mask == 0) break;
        }
        return mask;
    }
    fn tuplePages(p: *State, e: *const Expr) void {
        const tagged = e.tagged orelse return;
        const mask = p.feasible(tagged);
        if (mask == 0) return;
        for (p.pages, 0..) |*pages, k| {
            var lower: u32 = max;
            for (tagged.rows, 0..) |row, j| {
                if (mask & (@as(u16, 1) << @intCast(j)) != 0)
                    lower = @min(lower, row.pages[k]);
            }
            pages.* = @max(pages.*, lower);
        }
    }
    fn narrowTagged(p: *State, v: *Value) void {
        const id = v.expr orelse return;
        const tagged = id.tagged orelse return;
        const i = std.mem.findScalar(*const Expr, tagged.symbols, id) orelse return;
        const mask = p.feasible(tagged);
        var matched: ?Value = null;
        for (tagged.rows, 0..) |row, j| {
            if (mask & (@as(u16, 1) << @intCast(j)) == 0) continue;
            const slot = row.slots[i];
            var payload = slot.value;
            if (payload.borrow) |*b| {
                b.epoch = tagged.epochs[@as(u6, @truncate(b.memory))];
                if (slot.length) |k| b.extent = tagged.symbols[k];
            }
            if (matched) |*m| {
                m.borrow = Value.commonBorrow(m.borrow, payload.borrow, .expression);
                m.join(payload);
            } else matched = payload;
        }
        const x = matched orelse return;
        v.intersect(x.lo, x.hi);
        v.alignment = @max(v.alignment, x.zeros());
        if (x.span) |s| if (v.span == null or (v.span.?.memory == s.memory and v.span.?.bytes < s.bytes)) {
            v.span = s;
        };
        if (x.borrow) |b| if (p.version(b.memory) == b.epoch and
            (v.borrow == null or (v.borrow.?.memory == b.memory and v.borrow.?.bytes < b.bytes)))
        {
            v.borrow = b;
        };
    }
    // A scan projects comparisons and expression intervals, never a
    // memory fact. Within one verification the expression arena, page
    // alternatives and memory ceilings are immutable. Validate all
    // remaining inputs by value, including order and identity, before
    // sharing arithmetic across transfers. No address, lifetime or
    // successful-access conclusion is retained here.
    pub const Projection = struct {
        const Local = struct { expr: ?*const Expr, lo: u32, hi: u32 };
        locals: [96]Local = undefined,
        guards: [64]Guard = undefined,
        ranges: [32]Range = undefined,
        counts: ?[3]usize = null,
        scan: affine.Scan = .{},

        fn matches(w: *const Projection, p: *const State, counts: [3]usize) bool {
            if (!std.meta.eql(w.counts orelse return false, counts)) return false;
            for (p.guards.items, 0..) |g, i| {
                if (g.expr != w.guards[i].expr or g.taken != w.guards[i].taken) return false;
            }
            for (p.ranges.items, 0..) |r, i| {
                const old = w.ranges[i];
                if (r.mem != old.mem or r.base != old.base or r.width != old.width) return false;
            }
            for (p.locals, 0..) |*v, i| {
                const old = w.locals[i];
                if (v.expr != old.expr or v.lo != old.lo or v.hi != old.hi) return false;
            }
            return true;
        }

        fn acquire(w: *Projection, p: *const State) *affine.Scan {
            const counts = [3]usize{ p.locals.len, p.guards.items.len, p.ranges.items.len };
            if (w.matches(p, counts)) return &w.scan;
            w.scan = .{};
            w.counts = null;
            if (counts[0] <= w.locals.len and counts[1] <= w.guards.len and counts[2] <= w.ranges.len) {
                w.counts = counts;
                @memcpy(w.guards[0..counts[1]], p.guards.items);
                @memcpy(w.ranges[0..counts[2]], p.ranges.items);
                for (p.locals, 0..) |*v, i| w.locals[i] = .{ .expr = v.expr, .lo = v.lo, .hi = v.hi };
            }
            return &w.scan;
        }
    };

    fn projectionScan(p: *State, scratch: *affine.Scan) *affine.Scan {
        if (p.facts.items.len == 0) return scratch;
        const w = p.projection orelse return scratch;
        return w.acquire(p);
    }

    // Each batched read has its own snapshot, independent of nested reads.
    pub const Snapshot = struct {
        state: *State,
        scan: affine.Scan = .{},

        pub fn refine(view: *Snapshot, original: Value) Value {
            return view.state.refineWith(original, &view.scan);
        }

        pub fn atExit(view: *Snapshot, x: Value) Value {
            return view.state.exitWith(x, &view.scan);
        }
    };
    pub fn refine(p: *State, original: Value) Value {
        var scan: affine.Scan = .{};
        return p.refineWith(original, p.projectionScan(&scan));
    }
    fn refineWith(p: *State, original: Value, scan: *affine.Scan) Value {
        var v = p.guarded(original);
        // The condition names the value tested at the split. Reusing a
        // local slot for a later test must not choose the earlier arm.
        while (v.expr) |id| {
            const c = id.choice orelse break;
            const key = p.guardedBounds(c.condition);
            const selected = if (key.lo > 0) c.yes else if (key.hi == 0) c.no else {
                // Earlier arithmetic guards may mention the joined word
                // itself. Keep its identity when projecting more precise
                // bounds from a later comparison of its selector.
                @import("proof_predicate.zig").project(p, &v);
                break;
            };
            var arm = p.guarded(selected);
            arm.intersect(v.lo, v.hi);
            arm.alignment = @max(arm.alignment, v.zeros());
            if (v.span) |span| if (arm.span == null or (arm.span.?.memory == span.memory and arm.span.?.bytes < span.bytes)) {
                arm.span = span;
            };
            v = arm;
        }
        p.narrowTagged(&v);
        var out = v;
        if (v.nonzero_span) |span| {
            const bytes = if (v.lo != 0) span.bytes else @min(span.bytes, @as(u64, p.pages[span.memory]) << 16);
            if (bytes > 0 and (out.span == null or (out.span.?.memory == span.memory and out.span.?.bytes < bytes)))
                out.span = .{ .memory = span.memory, .bytes = bytes };
        }
        if (v.lo != 0 and out.borrow == null) if (v.nonzero_borrow) |b| {
            if (b.epoch == p.version(b.memory)) out.borrow = b;
        };
        if (out.borrow) |b| if (out.span == null or (out.span.?.memory == b.memory and out.span.?.bytes < b.bytes)) {
            out.span = .{ .memory = b.memory, .bytes = b.bytes };
        };
        if (v.expr != null) {
            // A range constrains the physical memory symmetrically.
            // No allocation, epoch or stored contents follow from this.
            for (p.ranges.items) |r| {
                if (out.span != null and out.span.?.memory != r.mem) continue;
                // A completed range includes its one-past endpoint. The
                // memory32 sum may wrap to zero, which is also in bounds.
                const e = v.expr.?;
                if (out.span == null and e.op == 106) {
                    if (r.partner(e.a.?)) |length| if (same(length, e.b)) {
                        out.span = .{ .memory = r.mem, .bytes = 0 };
                    };
                }
                const other = r.partner(e) orelse continue;
                const room = p.bounds(other).lo;
                // A zero-length range is still evidence of a valid
                // one-past endpoint, never of a readable byte.
                if (out.span == null or out.span.?.bytes < room)
                    out.span = .{ .memory = r.mem, .bytes = room };
            }
            const addr = Cell.address(out, 0);
            var facts = FactScan.init(p);
            while (facts.next()) |f| {
                if (out.span != null and out.span.?.memory != f.mem) continue;
                const room = p.relativeSpan(f, out, addr, scan) orelse continue;
                if (out.span == null or out.span.?.bytes < room)
                    out.span = .{ .memory = f.mem, .bytes = room };
            }
        }
        if (out.alignment != 0 and out.lo < out.hi) {
            const step = @as(u64, 1) << out.alignment;
            const lo = std.mem.alignForward(u64, out.lo, step);
            const hi = std.mem.alignBackward(u64, out.hi, step);
            if (lo <= hi) out.intersect(@intCast(lo), @intCast(hi));
        }
        if (out.span) |*span| if (span.memory < p.ceilings.len) {
            // Physical capacity is page aligned. This says nothing about
            // the end of an individual allocation in that memory.
            const step = @as(u64, 1) << @min(16, out.zeros());
            span.bytes = std.mem.alignForward(u64, span.bytes, step);
            const ceiling = @as(u64, p.ceilings[span.memory]) << 16;
            if (span.bytes <= ceiling) out.intersect(0, @intCast(@min(max, ceiling - span.bytes)));
        };
        return out;
    }
    // Collisions conservatively invalidate both memories.
    pub fn version(p: *const State, memory: u32) usize {
        return p.epochs[@as(u6, @truncate(memory))];
    }
    pub fn freshEpoch(p: *State, i: usize) usize {
        p.issued[i] += 1;
        return p.issued[i];
    }
    pub fn expire(p: *State, mask: u64) void {
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const i = @ctz(remaining);
            p.epochs[i] = p.freshEpoch(i);
        }
    }
    pub fn ensure(p: *State, mem: u32, bytes: u64) void {
        if (bytes <= 1 << 32) p.pages[mem] = @max(p.pages[mem], @as(u32, @intCast((bytes + Ir.page_bytes - 1) / Ir.page_bytes)));
    }
    // A physical interval remains valid across calls and cursor resets.
    // Its minimum end gives a page floor even for unrelated addresses.
    pub fn observeCapacity(p: *State, v: Value) void {
        if (v.span) |s| p.ensure(s.memory, @as(u64, v.lo) + s.bytes);
        if (v.lo != 0) if (v.nonzero_span) |s| p.ensure(s.memory, @as(u64, v.lo) + s.bytes);
    }

    // On fallthrough the prior access completed. A memory32 memory can
    // grow but never shrink. Keep this proof category separate.
    pub const Fact = struct { mem: u32, base: ?*const Expr, finish: u64, minimum: u64, implied: bool };

    // Several calls may establish the same endpoint. Keep the original
    // evidence for control-flow joins and SMT, but visit each distinct
    // physical endpoint only once when asking about a single address.
    // The small index is optional: collisions never discard a fact.
    const FactScan = struct {
        entries: []const Fact,
        cursor: usize = 0,
        seen: [64]usize = undefined,
        used: u64 = 0,

        fn init(p: *const State) FactScan {
            return .{ .entries = p.facts.items };
        }

        fn next(it: *FactScan) ?Fact {
            outer: while (it.cursor < it.entries.len) {
                const index = it.cursor;
                it.cursor += 1;
                const f = it.entries[index];
                const e = f.base orelse return f;
                if (it.entries.len < 8) return f;
                var slot: u6 = @truncate(f.finish *% 17 +% e.size *% 13 +% e.op);
                for (0..8) |_| {
                    const bit = @as(u64, 1) << slot;
                    if (it.used & bit == 0) {
                        it.seen[slot] = index;
                        it.used |= bit;
                        break;
                    }
                    const old = it.entries[it.seen[slot]];
                    if (old.mem == f.mem and old.finish == f.finish and old.minimum >= f.minimum and same(old.base, e)) continue :outer;
                    slot +%= 1;
                }
                return f;
            }
            return null;
        }
    };
    // Equal roots only prove an address difference modulo 2^32. To
    // translate a physical end, either rule out wrap in the backward
    // direction, or pay the full unsigned forward displacement.
    fn relativeSpan(p: *State, f: Fact, v: Value, addr: Cell.Address, scan: *affine.Scan) ?u64 {
        const e = f.base orelse return null;
        if (atMost(v.expr, e)) return f.finish;
        if (v.expr) |address| if (@import("proof_radix.zig").remaining(p, address, e, f.finish)) |bytes| return bytes;
        // Adding a bounded unsigned displacement can only increase
        // the address by that much, even when the addition wraps.
        if (v.expr) |sum| if (sum.op == 106) {
            if (atMost(sum.a, e)) {
                const delta = p.bounds(sum.b.?).hi;
                if (delta <= f.finish) return f.finish - delta;
            }
            if (atMost(sum.b, e)) {
                const delta = p.bounds(sum.a.?).hi;
                if (delta <= f.finish) return f.finish - delta;
            }
        };
        const prev = Cell.address(.{ .expr = e }, 0);
        if (!same(prev.base, addr.base)) return affine.remaining(p, v, e, f.finish, scan);
        const back = prev.offset -% addr.offset;
        if (back == 0) return f.finish;
        if (v.hi <= max - back or p.bounds(e).lo >= back)
            return @min(1 << 32, f.finish + back);
        const forward = addr.offset -% prev.offset;
        return if (forward <= f.finish) f.finish - forward else null;
    }
    pub fn covered(p: *State, mem: u32, base: Value, finish: u64) bool {
        const addr = Cell.address(base, 0);
        var scratch: affine.Scan = .{};
        const scan = p.projectionScan(&scratch);
        var facts = FactScan.init(p);
        while (facts.next()) |f| {
            if (f.mem != mem) continue;
            if (f.minimum >= @as(u64, base.hi) + finish) return true;
            if (p.relativeSpan(f, base, addr, scan)) |room| if (room >= finish) return true;
            if (f.finish >= finish and f.base != null and base.expr != null) {
                for (p.guards.items) |g| {
                    const order = g.unsigned() orelse continue;
                    if (same(order.left, base.expr) and same(order.right, f.base)) return true;
                    if (order.equal and same(order.right, base.expr) and same(order.left, f.base)) return true;
                }
            }
        }
        return false;
    }

    pub fn init(r: *Report, name: S, n: usize, params: usize) !State {
        var p = State{ .report = r, .name = name, .locals = try r.a.alloc(Value, n) };
        @memset(p.locals, .{});
        p.globals.clearRetainingCapacity();
        if (n > params) @memset(p.locals[params..], try p.literal(0));
        return p;
    }
    pub fn forget(p: *State) void {
        @memset(p.locals, .{});
        // Prior successful accesses remain true of their immutable expression identities.
    }
    pub fn sync(p: *State, n: usize) !void {
        const old = p.stack.items.len;
        try p.stack.resize(p.report.a, n);
        if (old < n) @memset(p.stack.items[old..], .{});
    }
    pub fn top(p: *State, depth: usize) Value {
        const s = p.stack.items;
        return if (s.len > depth) s[s.len - 1 - depth] else .{};
    }
    pub fn set(p: *State, n: usize, v: Value) !void {
        try p.sync(n);
        if (n > 0) p.stack.items[n - 1] = v;
    }
    pub fn node(p: *State, v: Expr) !*const Expr {
        const e = try p.report.a.create(Expr);
        e.* = v;
        return e;
    }
    pub fn literal(p: *State, v: u32) !Value {
        return .{ .lo = v, .hi = v, .expr = try p.node(.{ .op = 65, .value = v }) };
    }
    pub fn get(p: *State, i: u32) !Value {
        const v = &p.locals[i];
        v.* = try p.symbolic(v.*);
        return p.refine(v.*);
    }
    // Restrict a selected operand by the comparison that chooses it.
    // Signed order is unsigned order rotated by 2^31. After rotating
    // back, a contiguous signed interval can have two unsigned pieces.
    fn selectArm(p: *State, cases: PageCases, v: Value, cmp: *const Expr, taken: bool) !void {
        const lhs = same(v.expr, cmp.a);
        const other = if (lhs) cmp.b.? else cmp.a.?;
        const a = p.report.a;
        if ((!lhs and !same(v.expr, cmp.b)) or other.op != 65)
            return cases.observeBoundary(a, 0, v, p);
        const sign: u32 = if (cmp.op % 2 == 0) 0x80000000 else 0;
        const bound: u64 = other.value ^ sign;
        const less = cmp.op == 72 or cmp.op == 73 or cmp.op == 76 or cmp.op == 77;
        const upper = (lhs == less) == taken;
        const strict = (cmp.op < 76) == taken;
        const first = if (upper) 0 else bound + @as(u64, @intFromBool(strict));
        const stop = if (upper) bound + @as(u64, @intFromBool(!strict)) else @as(u64, 1) << 32;
        if (stop <= first) return;
        const lo = @as(u32, @intCast(first)) ^ sign;
        const hi = @as(u32, @intCast(stop - 1)) ^ sign;
        if (lo <= hi) {
            if (v.lo <= hi and v.hi >= lo)
                try cases.record(a, 0, .{ .lo = @max(lo, v.lo), .hi = @min(hi, v.hi) }, p.pages);
        } else {
            if (v.lo <= hi) try cases.record(a, 0, .{ .lo = v.lo, .hi = @min(hi, v.hi) }, p.pages);
            if (v.hi >= lo) try cases.record(a, 0, .{ .lo = @max(lo, v.lo), .hi = v.hi }, p.pages);
        }
    }
    fn splitSelect(p: *State, x: Value, y: Value, cmp: *const Expr, merged: Value) !Value {
        if (cmp.a.?.op != 65 and cmp.b.?.op != 65) return merged;
        if (!same(x.expr, cmp.a) and !same(x.expr, cmp.b) and !same(y.expr, cmp.a) and !same(y.expr, cmp.b)) return merged;
        const cases = try PageCases.empty(p.report.a, 1);
        try p.selectArm(cases, x, cmp, true);
        try p.selectArm(cases, y, cmp, false);
        var lo: u32 = max;
        var hi: u32 = 0;
        for (cases.rows[0].items) |row| {
            lo = @min(lo, row.lo);
            hi = @max(hi, row.hi);
        }
        var out = merged;
        out.intersect(lo, hi);
        return cases.bind(0, out, p);
    }
    pub fn correlate(p: *State, merged: Value, yes: Value, no: Value, cond: Value, yes_pages: []const u32) !Value {
        if ((merged.expr != null and std.meta.eql(yes.borrow, no.borrow)) or merged.lo == merged.hi) return merged;
        const test_id = cond.expr orelse return merged;
        const a = yes.expr orelse return merged;
        const b = no.expr orelse return merged;
        const size = test_id.size + a.size + b.size + 1;
        if (size > term_limit) return merged;
        var out = merged;
        const choice = try p.report.a.create(Choice);
        choice.* = .{ .condition = test_id, .yes = yes, .no = no };
        var node_data = Expr{ .op = 32, .choice = choice, .lo = out.lo, .hi = out.hi, .zeros = out.zeros() };
        // Keep the capacity at the two predecessor edges on the fresh
        // choice identity only. Reusing an operand's symbol here would
        // also constrain uses that occurred before the branch.
        if (!std.mem.eql(u32, yes_pages, p.pages) and (yes.lo != no.lo or yes.hi != no.hi)) {
            const cases = try PageCases.empty(p.report.a, 1);
            try cases.record(p.report.a, 0, yes, yes_pages);
            try cases.record(p.report.a, 0, no, p.pages);
            node_data.result_cases = cases.rows[0].items;
        }
        out.expr = try p.node(node_data);
        return out;
    }
    pub fn select(p: *State, x: Value, y: Value, cond: Value) !Value {
        const merged = try p.selectBounds(x, y, cond);
        if (cond.lo != 0 or cond.hi == 0) return merged;
        return p.correlate(merged, x, y, cond, p.pages);
    }
    fn retainRoom(out: *Value, operand: Value, extra: u32) void {
        const span = operand.span orelse return;
        const room = span.bytes + extra;
        if (out.span == null or (out.span.?.memory == span.memory and out.span.?.bytes < room))
            out.span = .{ .memory = span.memory, .bytes = room };
    }
    fn selectBounds(p: *State, x: Value, y: Value, cond: Value) !Value {
        if (cond.lo != 0) return x;
        if (cond.hi == 0) return y;
        var out = x.summary();
        out.join(y);
        out.lower = Lower.common(x, y);
        out.nonzero_borrow = Value.nonzeroBorrow(x, y);
        out.borrow = Value.commonBorrow(x.borrow, y.borrow, .expression);
        const cmp = cond.expr orelse return out;
        if (cmp.op < 72 or cmp.op > 79) return out;
        if (cmp.op % 2 == 0 and @max(x.hi, y.hi) > 0x7fffffff) return p.splitSelect(x, y, cmp, out);
        const left = same(cmp.a, x.expr) and same(cmp.b, y.expr);
        if (!left and !(same(cmp.a, y.expr) and same(cmp.b, x.expr))) return p.splitSelect(x, y, cmp, out);
        const less = cmp.op == 72 or cmp.op == 73 or cmp.op == 76 or cmp.op == 77;
        if (left == less) {
            out.hi = @min(x.hi, y.hi);
            // The minimum cannot exceed either endpoint. This transfers
            // physical room only, never a borrow from one alternative.
            retainRoom(&out, x, 0);
            retainRoom(&out, y, 0);
        } else out.lo = @max(x.lo, y.lo);
        // A select produces a numeric term again. Keep the inferred
        // interval and room, but do not concatenate two large DAGs into
        // the operand of a subsequent calculation.
        if (cmp.size > term_limit) return out;
        out.expr = try p.node(.{ .op = if (left == less) min_u else max_u, .a = x.expr, .b = y.expr, .size = cmp.size, .lo = out.lo, .hi = out.hi, .zeros = out.zeros() });
        return out;
    }
    // Each descent removes a node. Never infer unsigned order from
    // signed comparisons that can cross the sign boundary.
    // On the normal edge of div_u the divisor is positive. An unsigned
    // remainder or d - 1 then lies in [0,d), even for a dynamic d.
    fn belowDivisor(r: *const Expr, d: *const Expr) bool {
        // At loop entry the divisor may still be a singleton. Folding
        // d - 1 then leaves a literal with no structural link to d.
        const high = if (r.op == 65) r.value else r.hi;
        const low = if (d.op == 65) d.value else d.lo;
        if (high < low) return true;
        return (r.op == 112 and same(r.b, d)) or
            (r.op == 107 and same(r.a, d) and r.b.?.op == 65 and r.b.?.value == 1);
    }

    pub fn atMost(small: ?*const Expr, large: ?*const Expr) bool {
        const a = small orelse return false;
        const b = large orelse return false;
        if (same(a, b)) return true;
        if (a.op == min_u or a.op == 113) return atMost(a.a, b) or atMost(a.b, b);
        if (a.op == 110 and a.a.?.op == 106) {
            // floor((x + r) / d) <= x for 0 <= r < d. Wrapping
            // addition can only decrease this unsigned quotient.
            const sum = a.a.?;
            if (belowDivisor(sum.a.?, a.b.?) and atMost(sum.b, b)) return true;
            if (belowDivisor(sum.b.?, a.b.?) and atMost(sum.a, b)) return true;
        }
        if (a.op == 118 or a.op == 110 or a.op == 112) return atMost(a.a, b);
        if (b.op == max_u or b.op == 114) return atMost(a, b.a) or atMost(a, b.b);
        return false;
    }
    // For an unsigned quotient Q = N / D, any q <= Q and d <= D
    // give q*d <= N in the integers. A clamp or mask can only lower
    // its operand. A trapping division has no normal successor.
    fn scaledQuotientBound(p: *State, q: *const Expr, d: *const Expr, budget: *usize) u32 {
        if (budget.* == 0) return max;
        budget.* -= 1;
        switch (q.op) {
            110 => if (atMost(d, q.b)) return p.bounds(q.a.?).hi,
            min_u, 113 => {
                const left = p.scaledQuotientBound(q.a.?, d, budget);
                return @min(left, p.scaledQuotientBound(q.b.?, d, budget));
            },
            else => {},
        }
        return max;
    }

    // For d > 0, a <= d and r < d imply (a*b + r) / d <= b.
    // Wrapping a nonnegative product or sum can only lower its value
    // relative to the mathematical expression. No lower bound follows.
    fn productQuotient(p: *State, product: *const Expr, divisor: *const Expr) u32 {
        if (product.op != 108) return max;
        var high: u32 = max;
        if (atMost(product.a, divisor)) high = p.bounds(product.b.?).hi;
        if (atMost(product.b, divisor)) high = @min(high, p.bounds(product.a.?).hi);
        return high;
    }

    fn quotientBound(p: *State, numerator: *const Expr, d: *const Expr) u32 {
        if (atMost(numerator, d)) return 1;
        if (numerator.op != 106) return p.productQuotient(numerator, d);
        var high: u32 = max;
        for ([_]*const Expr{ numerator.a.?, numerator.b.? }, [_]*const Expr{ numerator.b.?, numerator.a.? }) |product, r| {
            const small = p.bounds(r).hi < @max(1, p.bounds(d).lo) or
                belowDivisor(r, d) or
                (r.op == 118 and r.b.?.op == 65 and (r.b.?.value & 31) != 0 and atMost(r.a, d));
            if (small) high = @min(high, p.bounds(product).hi, p.productQuotient(product, d));
        }
        return high;
    }

    pub fn binary(p: *State, op: u16, x: Value, y: Value) !Value {
        // Give an expanded remainder the same bounds, identity and
        // inverse transfer as a direct rem_u instruction.
        if (op == @backingInt(Ir.Op.sub) and x.expr != null and y.expr != null) {
            if (arithmetic.remainderDivisor(x.expr.?, y.expr.?)) |d|
                return p.evaluate(@backingInt(Ir.Op.rem_u), x, p.guardedBounds(d));
        }
        return p.evaluate(op, x, y);
    }
    // Physical memory is monotone. Keep this transfer independent of
    // expression construction, allocation epochs and stored values so
    // guards can recover room at an unnamed intermediate endpoint too.
    // Returns whether an unsigned subtraction is known not to borrow.
    pub fn transferCapacity(p: *State, out: *Value, op: u16, x: Value, y: Value) bool {
        // The low word of a page count expressed in bytes is always
        // within that memory, including the 4 GiB wrap to zero.
        if (x.expr) |e| if (e.page_memory) |mem| {
            if (y.lo == y.hi and ((op == 116 and (y.lo & 31) <= 16) or (op == 108 and y.lo <= Ir.page_bytes)))
                out.span = .{ .memory = mem, .bytes = 0 };
        };
        // Unsigned operations that cannot increase an operand preserve
        // physical room. A remainder is strictly below its divisor.
        // Neither fact transfers an allocation identity.
        if (op == 110 or op == 112 or op == 113 or op == 118 or op == min_u) retainRoom(out, x, 0);
        if (op == 113 or op == min_u or op == 112) retainRoom(out, y, @intFromBool(op == 112));
        const no_borrow = op == 107 and (x.lo >= y.hi or atMost(y.expr, x.expr) or
            (p.guards.items.len != 0 and x.expr != null and y.expr != null and
                @import("proof_inclusion.zig").ordered(p, y.expr.?, x.expr.?)));
        if (no_borrow) {
            if (x.span) |span| out.span = .{ .memory = span.memory, .bytes = span.bytes + y.lo };
        }
        if (op == 106) {
            const addr = if (x.span != null) x else y;
            const displacement = if (x.span != null) y else x;
            if (addr.span) |b| if (displacement.hi <= b.bytes) {
                out.span = .{ .memory = b.memory, .bytes = b.bytes - displacement.hi };
            };
        }
        return no_borrow;
    }
    // Reuse the unsigned interval operations for existing expression
    // nodes without allocating new expressions or replaying any effects.
    pub fn transferInteger(p: *State, out: *Value, op: u16, x: Value, y: Value, no_borrow: bool) void {
        const shift: u5 = @truncate(y.lo);
        switch (op) {
            min_u => {
                out.lo = @min(x.lo, y.lo);
                out.hi = @min(x.hi, y.hi);
            },
            max_u => {
                out.lo = @max(x.lo, y.lo);
                out.hi = @max(x.hi, y.hi);
            },
            106 => if (x.hi <= max - y.hi) {
                out.lo = x.lo + y.lo;
                out.hi = x.hi + y.hi;
                out.lower = Lower.add(x, y);
            },
            @backingInt(Ir.Op.sub) => {
                if (no_borrow) {
                    out.lo = x.lo -| y.hi;
                    out.hi = if (same(x.expr, y.expr)) 0 else x.hi -| y.lo;
                }
                if (x.expr != null and y.expr != null) {
                    if (arithmetic.saturating(x.expr.?, y.expr.?)) |diff| {
                        const a = p.guardedBounds(diff.left);
                        const b = p.guardedBounds(diff.right);
                        out.intersect(a.lo -| b.hi, a.hi -| b.lo);
                    }
                }
            },
            108 => if (@as(u64, x.hi) * y.hi <= max) {
                out.lo = x.lo * y.lo;
                out.hi = x.hi * y.hi;
            },
            110 => if (y.hi > 0) {
                out.lo = x.lo / y.hi;
                out.hi = x.hi / @max(1, y.lo);
                if (x.expr != null and y.expr != null)
                    out.intersect(0, p.quotientBound(x.expr.?, y.expr.?));
            },
            @backingInt(Ir.Op.rem_u) => if (y.hi > 0) {
                out.below = y.expr;
                const rem = arithmetic.remainder(x, y);
                out.lo = rem.lo;
                out.hi = rem.hi;
            },
            113...115 => {
                const bits = arithmetic.bitwise(op, .{ .lo = x.lo, .hi = x.hi }, .{ .lo = y.lo, .hi = y.hi });
                out.lo = bits.lo;
                out.hi = bits.hi;
            },
            116...118 => {
                const lhs = x.zeros();
                // Masking a shift count can turn a contiguous interval
                // into two ranges. Use all counts across a 32-bit boundary.
                const contiguous = y.lo >> 5 == y.hi >> 5;
                const min_shift: u5 = if (contiguous) shift else 0;
                const max_shift: u5 = if (contiguous) @truncate(y.hi) else 31;
                if (op == 116) {
                    out.alignment = @min(16, lhs +| min_shift);
                    if (x.hi <= @as(u32, max) >> max_shift) {
                        out.lo = x.lo << min_shift;
                        out.hi = x.hi << max_shift;
                    }
                } else {
                    out.alignment = lhs -| max_shift;
                    if (op == 118 or x.hi < 0x80000000) {
                        out.lo = x.lo >> max_shift;
                        out.hi = x.hi >> min_shift;
                    } else if (x.lo >= 0x80000000) {
                        out.lo = @bitCast(@as(i32, @bitCast(x.lo)) >> min_shift);
                        out.hi = @bitCast(@as(i32, @bitCast(x.hi)) >> max_shift);
                    }
                }
            },
            else => {},
        }
    }

    fn evaluate(p: *State, op: u16, x: Value, y: Value) !Value {
        var out = Value{};
        // A zero divisor traps. Avoid producing a value or a symbolic
        // equality from an impossible normal edge during abstract replay.
        if ((op == 110 or op == 112) and y.hi == 0) return out;
        const lhs = x.zeros();
        const rhs = y.zeros();
        out.alignment = switch (op) {
            106, 107, 114, 115 => @min(lhs, rhs),
            108 => @min(16, lhs +| rhs),
            110 => if (y.lo == y.hi and std.math.isPowerOfTwo(y.lo)) lhs -| @as(u5, @intCast(@ctz(y.lo))) else 0,
            112 => @min(lhs, rhs),
            113 => @max(lhs, rhs),
            116 => if (y.lo == y.hi) @min(16, lhs +| @as(u5, @truncate(y.lo))) else lhs,
            118 => if (y.lo == y.hi) lhs -| @as(u5, @truncate(y.lo)) else 0,
            else => 0,
        };
        if (op == 70 and y.lo == max) out.growth = x.grown;
        const no_borrow = p.transferCapacity(&out, op, x, y);
        // The inverse step restores exactly the original address, even
        // across a wrapping addition. Never reverse a lifetime change.
        if (op == 107) if (x.displacement) |d| {
            if (d.epoch == p.version(d.memory) and same(y.expr, d.delta)) {
                out.displacement = d.previous;
                if (d.before) |b| if (b.epoch == p.version(b.memory)) {
                    out.borrow = b;
                };
            }
        };
        if (op == 106) {
            // With [base, base + length) checked, an index strictly
            // below length leaves at least one common alignment unit.
            // Addition is commutative, including for a copied range.
            if (p.ranges.items.len != 0) {
                for ([_]Value{ x, y }, [_]Value{ y, x }) |root, index| {
                    const displacement_id = index.expr;
                    const id = root.expr orelse continue;
                    for (p.ranges.items) |r| {
                        if (out.span != null and out.span.?.memory != r.mem) continue;
                        const extent = r.partner(id) orelse continue;
                        const room: u64 = if (atMost(index.below, extent))
                            @as(u64, 1) << @min(index.zeros(), p.bounds(extent).zeros())
                        else
                            affine.room(p, extent, displacement_id orelse continue) orelse
                                if (atMost(displacement_id, extent)) 0 else continue;
                        if (out.span == null or out.span.?.bytes < room)
                            out.span = .{ .memory = r.mem, .bytes = room };
                    }
                }
            }
            const ptr = if (x.borrow != null) x else y;
            const delta = if (x.borrow != null) y else x;
            // Summary construction needs the offset chain too. The
            // boundary projects it before this body's arena is released.
            {
                const root = if (x.borrow != null or x.displacement != null) x else y;
                const step = if (x.borrow != null or x.displacement != null) y else x;
                if (step.expr) |expr| {
                    var next: ?Displacement = null;
                    if (root.displacement) |d| {
                        if (d.epoch == p.version(d.memory) and d.depth < 6) next = .{ .memory = d.memory, .epoch = d.epoch, .extent = d.extent, .delta = expr, .previous = d, .depth = d.depth + 1, .origin = d.origin };
                    } else if (root.borrow) |b| {
                        if (b.epoch == p.version(b.memory) and (b.extent != null or b.bytes != 0)) {
                            const extent = b.extent orelse (try p.literal(b.bytes)).expr.?;
                            next = .{ .memory = b.memory, .epoch = b.epoch, .extent = extent, .delta = expr, .origin = b.origin };
                        }
                    }
                    if (next) |d| {
                        const record = try p.report.a.create(Displacement);
                        record.* = d;
                        record.before = root.borrow;
                        out.displacement = record;
                    }
                }
            }
            if (ptr.borrow) |b| if (b.epoch == p.version(b.memory)) {
                if (delta.hi <= b.bytes) {
                    out.borrow = .{ .memory = b.memory, .bytes = b.bytes - delta.hi, .epoch = b.epoch, .extent = if (delta.hi == 0) b.extent else null };
                } else if (affine.equivalent(delta.below, b.extent)) {
                    // A positive difference between aligned values is at
                    // least one common unit, even for a dynamic extent.
                    const bits = @min(delta.zeros(), p.bounds(b.extent.?).zeros());
                    out.borrow = .{ .memory = b.memory, .bytes = @as(u32, 1) << bits, .epoch = b.epoch };
                }
                if (b.extent) |extent| if (delta.expr) |index| {
                    if (affine.room(p, extent, index)) |room| {
                        if (out.borrow == null or out.borrow.?.bytes < room)
                            out.borrow = .{ .memory = b.memory, .bytes = room, .epoch = b.epoch };
                    }
                };
                if (out.borrow) |*remaining| {
                    remaining.origin = b.origin;
                    if (delta.hi != 0 and b.extent != null and delta.expr != null) {
                        const size = b.extent.?.size + delta.expr.?.size + 1;
                        if (size <= term_limit) remaining.extent = try p.node(.{ .op = 107, .a = b.extent, .b = delta.expr, .size = size });
                    }
                }
            };
        }
        const shift: u5 = @truncate(y.lo);
        if (x.lo == x.hi and y.lo == y.hi and Ir.Op.arithmetic(op)) {
            const folded = try p.literal(switch (op) {
                106 => x.lo +% y.lo,
                107 => x.lo -% y.lo,
                108 => x.lo *% y.lo,
                110 => x.lo / y.lo,
                112 => x.lo % y.lo,
                113 => x.lo & y.lo,
                114 => x.lo | y.lo,
                115 => x.lo ^ y.lo,
                116 => x.lo << shift,
                117 => @bitCast(@as(i32, @bitCast(x.lo)) >> shift),
                118 => x.lo >> shift,
                else => unreachable,
            });
            out.expr = folded.expr;
            out.hi = folded.hi;
            out.lo = folded.lo;
            return out;
        }
        switch (op) {
            70...79 => {
                out.hi = 1;
                if (@import("proof_predicate.zig").compare(op, x, y)) |truth|
                    return p.literal(@intFromBool(truth));
            },
            else => p.transferInteger(&out, op, x, y, no_borrow),
        }
        if (op == 108 and x.expr != null and y.expr != null) {
            for ([_]Value{ x, y }, [_]Value{ y, x }) |q, d| {
                var budget: usize = 32;
                out.intersect(0, p.scaledQuotientBound(q.expr.?, d.expr.?, &budget));
            }
        }
        // A checked remaining length also bounds a nonwrapping sum.
        // Independent maxima otherwise double-count the same capacity.
        if (op == 106 and x.expr != null and y.expr != null and
            (x.hi > max - y.hi or (x.lo != x.hi and y.lo != y.hi)))
        {
            if (arithmetic.ceiling(p, x.expr.?, y.expr.?)) |cap|
                out.intersect(x.lo +| y.lo, cap);
        }
        if (op == 106) {
            out.intersect(0, @min(arithmetic.selectedSum(p, x, y), arithmetic.selectedSum(p, y, x)));
        }
        if (op == 106 and p.balances.len != 0)
            out.intersect(0, @import("proof_balance.zig").sumBound(p, x, y));
        if (out.alignment != 0) {
            const mask = (@as(u32, 1) << out.alignment) - 1;
            // Abstract replay also visits infeasible edges. Rounding the
            // upper endpoint below the lower one would create an inverted
            // interval, which cannot be used as an arithmetic operand.
            out.intersect(0, out.hi & ~mask);
        }
        if ((Ir.Op.arithmetic(op) or (op >= 70 and op <= 79)) and x.expr != null and y.expr != null) {
            const size = x.expr.?.size + y.expr.?.size + 1;
            const comparison = op >= 70 and op <= 79;
            if (size <= term_limit or (comparison and x.expr.?.size <= term_limit and y.expr.?.size <= term_limit)) {
                out.expr = try p.node(.{ .op = op, .a = x.expr, .b = y.expr, .size = size, .lo = out.lo, .hi = out.hi, .zeros = out.zeros() });
                if ((op == 106 or op == 107) and out.lo != out.hi and
                    (size >= 5 or (op == 107 and p.guards.items.len != 0))) affine.refine(p, &out);
                if (op >= 106 and op <= 116) {
                    const r = Residue.of(out.expr.?);
                    const mask = (@as(u32, 1) << r.bits) - 1;
                    out.intersect(out.lo +| ((r.low -% out.lo) & mask), out.hi -| ((out.hi -% r.low) & mask));
                }
            }
        }
        return out;
    }
    pub fn excludesCarry(p: *State, e: *const Expr, x: Value, y: Value) bool {
        if (x.hi <= max - y.hi) return true;
        // A wrapped result is at most (max(x) + max(y)) mod 2^32.
        // The lower bound frozen at the addition can still exclude that
        // interval after a local holding a narrowed operand was reassigned.
        if (e.lo > x.hi +% y.hi) return true;
        return arithmetic.ceiling(p, e.a.?, e.b.?) != null;
    }
    // Joining the hull of a sparse set loses its holes. A zero test
    // on the same immutable word can recover these exclusions even
    // when other branches have already narrowed the interval.
    fn narrowMask(p: *State, e: *const Expr, input: Value, mask: u32, lo: u32, hi: u32) void {
        var selected = mask;
        if (hi == 0) for (p.guards.items) |g| {
            if (g.taken or g.expr.op != @backingInt(Ir.Op.bit_and)) continue;
            const a = g.expr.a.?;
            const b = g.expr.b.?;
            if (a.op == 65 and same(b, e)) selected |= a.value;
            if (b.op == 65 and same(a, e)) selected |= b.value;
        };
        if (arithmetic.inverseMask(.{ .lo = input.lo, .hi = input.hi }, selected, lo, hi)) |v| p.narrow(e, v.lo, v.hi);
    }
    fn narrow(p: *State, e: *const Expr, lo: u32, hi: u32) void {
        if (e.op == 65 or lo > hi or (lo == 0 and hi == max)) return;
        // An inverse image constrains the original immutable read,
        // including its page alternatives even without a local slot.
        if (e.global_index != null or e.result_cases.len != 0) p.cases.imply(p, e, lo, hi);
        for (p.locals) |*v| if (same(v.expr, e)) v.intersect(lo, hi);
        const op = Ir.Op.fromCode(e.op) orelse return;
        switch (op) {
            .add, .sub, .mul, .div_u, .rem_u, .shl, .shr_u, .bit_and, .bit_or, .min_u, .max_u => {},
            else => return,
        }
        const a = e.a.?;
        const b = e.b.?;
        const x = p.bounds(a);
        const y = p.bounds(b);
        // Inverse transfer requires a nonempty domain on both sides.
        if (x.lo > x.hi or y.lo > y.hi) return;
        // Invert only the unsigned order that holds for both operands.
        // The other bound applies to a selected operand only if its
        // sibling lies strictly outside the result interval.
        if (op == .max_u) {
            p.narrow(a, if (y.hi < lo) lo else 0, hi);
            p.narrow(b, if (x.hi < lo) lo else 0, hi);
        } else if (op == .min_u) {
            p.narrow(a, lo, if (y.lo > hi) hi else max);
            p.narrow(b, lo, if (x.lo > hi) hi else max);
        } else if (op == .bit_or) {
            p.narrow(a, 0, hi);
            p.narrow(b, 0, hi);
        } else if (op == .bit_and) {
            if (y.lo == y.hi) p.narrowMask(a, x, y.lo, lo, hi) else p.narrow(a, lo, max);
            if (x.lo == x.hi) p.narrowMask(b, y, x.lo, lo, hi) else p.narrow(b, lo, max);
        } else if (op == .add or op == .sub) {
            if (op == .sub) if (arithmetic.saturating(a, b)) |diff| {
                const lhs = p.bounds(diff.left);
                const rhs = p.bounds(diff.right);
                // Zero also includes every lhs <= rhs. Only a positive
                // result establishes the opposite direction.
                p.narrow(diff.left, if (lo == 0) 0 else rhs.lo +| lo, rhs.hi +| hi);
                p.narrow(diff.right, lhs.lo -| hi, if (lo == 0) max else lhs.hi -| lo);
                return;
            };
            if (op == .add and p.excludesCarry(e, x, y)) {
                p.narrow(a, lo -| y.hi, hi -| y.lo);
                p.narrow(b, lo -| x.hi, hi -| x.lo);
            } else if (op == .sub and x.lo >= y.hi) {
                p.narrow(a, lo +| y.lo, hi +| y.hi);
                p.narrow(b, x.lo -| hi, x.hi -| lo);
            } else {
                const possible = arithmetic.inverse(op == .sub, x, y, lo, hi);
                if (possible.left) |v| p.narrow(a, v.lo, v.hi);
                if (possible.right) |v| p.narrow(b, v.lo, v.hi);
            }
        } else if (op == .div_u or op == .rem_u) {
            const possible = (if (op == .div_u)
                arithmetic.inverseQuotient(x, y, lo, hi)
            else
                arithmetic.inverseRemainder(x, y, lo, hi)) orelse return;
            if (possible.left) |v| p.narrow(a, v.lo, v.hi);
            if (possible.right) |v| p.narrow(b, v.lo, v.hi);
        } else if (op == .shr_u and y.lo == y.hi) {
            if (arithmetic.inverseShift(y.lo, lo, hi)) |v| p.narrow(a, v.lo, v.hi);
        } else if (op == .shl and y.lo == y.hi) {
            const bits: u5 = @truncate(y.lo);
            if (x.hi <= @as(u32, max) >> bits) p.narrow(a, lo >> bits, hi >> bits);
        } else if (op == .mul and @as(u64, x.hi) * y.hi <= max) {
            if (y.lo > 0) p.narrow(a, lo / y.hi, hi / y.lo);
            if (x.lo > 0) p.narrow(b, lo / x.hi, hi / x.lo);
        }
    }

    // A successful reservation of a nonwrapping sum also establishes
    // a physical span at each addend. It confers no ownership.
    pub fn reserveEnd(p: *State, mem: u32, size: Value) !void {
        try p.remember(mem, size, 0);
        try @import("proof_inclusion.zig").commit(p, mem, size);
    }
    // Narrow only aliases of the immutable expression at the call site.
    // In particular, assigning to the local holding a parameter must not
    // establish a postcondition on the old parameter value.
    pub fn constrain(p: *State, x: Value, lo: u32, hi: u32) !void {
        if (x.expr == null or (lo <= x.lo and hi >= x.hi)) return;
        if (!p.report.collecting and x.expr.?.op != 65) {
            if (lo > x.lo) try p.assume(try p.binary(79, x, try p.literal(lo)), true);
            if (hi < x.hi) try p.assume(try p.binary(77, x, try p.literal(hi)), true);
        }
        p.narrow(x.expr.?, lo, hi);
        var it = p.globals.valueIterator();
        while (it.next()) |v| if (same(v.expr, x.expr)) v.intersect(lo, hi);
    }
    // If the low bits of an OR are clear, the same bits must be
    // clear in each input. Follow immutable identities, not slot numbers.
    pub fn aligned(p: *State, operand: ?*const Expr, bits: u5) void {
        const e = operand orelse return;
        if (bits == 0 or e.op == 65) return;
        for (p.locals) |*v| if (same(v.expr, e)) {
            v.alignment = @max(v.alignment, bits);
        };
        if (e.op == 114) {
            p.aligned(e.a, bits);
            p.aligned(e.b, bits);
        }
    }
    pub fn atExit(p: *State, x: Value) Value {
        var scan: affine.Scan = .{};
        return p.exitWith(x, p.projectionScan(&scan));
    }
    fn exitWith(p: *State, x: Value, scan: *affine.Scan) Value {
        var v = p.refineWith(x, scan);
        if (x.expr != null) for (p.locals) |local| {
            if (same(local.expr, x.expr)) {
                v.intersect(local.lo, local.hi);
                v.alignment = @max(v.alignment, local.zeros());
            }
        };
        return v;
    }
    fn expressionValue(p: *State, e: *const Expr) Value {
        var v = p.bounds(e);
        v.expr = e;
        return v;
    }
    pub fn guardedBounds(p: *State, e: *const Expr) Value {
        return p.guarded(p.expressionValue(e));
    }
    pub fn bounds(p: *State, e: *const Expr) Value {
        if (e.op == 65) return .{ .lo = e.value, .hi = e.value };
        for (p.locals) |v| if (same(v.expr, e)) return v;
        // Immutable expression bounds outlive the local that held the
        // value, including its guaranteed trailing zero bits.
        return .{ .lo = e.lo, .hi = e.hi, .alignment = e.zeros };
    }
    // Facts refer to immutable values, not to local slots that may be
    // overwritten after a comparison. Refine both sides on each edge.
    pub fn assume(p: *State, cond: Value, taken: bool) !void {
        if (!taken) if (cond.on_false) |guard| try p.assume(.{ .expr = guard }, false);
        const e = cond.expr orelse return;
        // The sampled page count is an immutable lower bound even if
        // the memory has grown since the sample was taken.
        p.cases.imply(p, e, if (taken) 1 else 0, if (taken) max else 0);
        if (taken and e.op >= 106 and e.op <= 118)
            @import("proof_pages.zig").onNonzero(p, e);
        defer {
            p.revisitRanges(e);
            for (p.locals) |v| {
                if (v.span == null and v.nonzero_span == null) continue;
                if (same(v.expr, e) or (e.op >= 70 and e.op <= 79 and (same(v.expr, e.a) or same(v.expr, e.b))))
                    p.observeCapacity(v);
            }
            p.tuplePages(e);
            if (e.op >= 70 and e.op <= 79) {
                p.tuplePages(e.a.?);
                p.tuplePages(e.b.?);
            }
        }
        for (p.conditional.items) |c| if (same(c.condition, e)) {
            p.pages[c.memory] = @max(p.pages[c.memory], if (taken) c.yes else c.no);
        };
        // Restore physical bounds only. A matching test cannot bring
        // back the contents or allocation epoch of an earlier arm.
        for (p.evidence.items) |entry| {
            if (entry.taken != taken or !same(entry.condition, e)) continue;
            if (p.facts.items.len < 256) try p.facts.appendSlice(p.report.a, entry.facts);
            if (p.ranges.items.len < 128) try p.ranges.appendSlice(p.report.a, entry.ranges);
        }
        if (taken) if (e.page_memory) |mem| p.ensure(mem, Ir.page_bytes);
        if (e.op != 65) for (p.locals) |*v| if (same(v.expr, e)) {
            if (taken) v.intersect(1, max) else v.intersect(0, 0);
        };
        if (e.op != 65) try p.guards.append(p.report.a, .{ .expr = e, .taken = taken });
        if (e.op == @backingInt(Ir.Op.bit_and)) p.narrow(e, @intFromBool(taken), if (taken) max else 0);
        // A zero OR or a nonzero AND constrains both operands. The
        // converse does not hold. Comparison with zero flips truth.
        if ((e.op == 114 and !taken) or (e.op == 113 and taken)) {
            try p.assume(.{ .expr = e.a }, taken);
            try p.assume(.{ .expr = e.b }, taken);
            return;
        }
        if ((e.op == 70 or e.op == 71) and e.b.?.op == 65 and e.b.?.value == 0)
            try p.assume(.{ .expr = e.a }, taken == (e.op == 71));
        if (!taken and e.op == 113) {
            const mask = if (e.a.?.op == 65) e.a.? else e.b.?;
            const operand = if (mask == e.a.?) e.b else e.a;
            if (mask.op == 65) {
                // Bits selected by a zero-valued AND are absent from
                // the operand, including every selected high bit.
                p.narrow(operand.?, 0, ~mask.value);
                p.aligned(operand, @intCast(@min(16, @ctz(~mask.value))));
            }
        }
        if (e.op < 70 or e.op > 79) {
            if (e.op == @backingInt(Ir.Op.rem_u) or e.op == @backingInt(Ir.Op.div_u))
                p.narrow(e, @intFromBool(taken), if (taken) max else 0);
            if (taken and e.op != 65) try @import("proof_strides.zig").infer(p, .{ .expr = e, .taken = true });
            return;
        }
        const op = comparisonOnEdge(e.op, taken) orelse return;
        if (op == 72 or op == 74 or op == 76 or op == 78) {
            const reverse = op == 74 or op == 78;
            const left = if (reverse) e.b.? else e.a.?;
            const right = if (reverse) e.a.? else e.b.?;
            const x = Guard.signedOrder(p.bounds(left));
            const y = Guard.signedOrder(p.bounds(right));
            const step: u32 = @intFromBool(op == 72 or op == 74);
            var lhs = p.bounds(left);
            var rhs = p.bounds(right);
            Guard.signedBounds(&lhs, 0, y.hi -| step);
            Guard.signedBounds(&rhs, x.lo +| step, max);
            p.narrow(left, lhs.lo, lhs.hi);
            p.narrow(right, rhs.lo, rhs.hi);
            for (p.locals) |*v| {
                if (same(v.expr, left)) Guard.signedBounds(v, 0, y.hi -| step);
                if (same(v.expr, right)) Guard.signedBounds(v, x.lo +| step, max);
            }
            return;
        }
        if (op != 70 and op != 73 and op != 75 and op != 77 and op != 79) return;
        const reversed = op == 75 or op == 79;
        const left = if (reversed) e.b.? else e.a.?;
        const right = if (reversed) e.a.? else e.b.?;
        const x = p.bounds(left);
        const y = p.bounds(right);
        const strict = op == 73 or op == 75;
        const step: u32 = @intFromBool(strict);
        if (left.size > 1) p.narrow(left, if (op == 70) y.lo else 0, y.hi -| step);
        if (right.size > 1) p.narrow(right, x.lo +| step, if (op == 70) x.hi else max);
        p.cases.imply(p, left, if (op == 70) y.lo else 0, y.hi -| step);
        p.cases.imply(p, right, x.lo +| step, if (op == 70) x.hi else max);
        if (right.page_memory) |mem| p.ensure(mem, (@as(u64, x.lo) + step) << 16);
        if (op == 70) if (left.page_memory) |mem| p.ensure(mem, @as(u64, y.lo) << 16);
        for (p.locals) |*v| {
            if (v.expr == null) continue;
            var lo = v.lo;
            var hi = v.hi;
            if (same(v.expr, left)) {
                hi = @min(hi, y.hi -| step);
                if (strict) v.below = right;
                if (op == 70) lo = @max(lo, y.lo);
            }
            if (same(v.expr, right)) {
                lo = @max(lo, x.lo +| step);
                if (op == 70) hi = @min(hi, x.hi);
            }
            if (lo <= hi) {
                v.lo = lo;
                v.hi = hi;
            }
        }
        const guard = Guard{ .expr = e, .taken = taken };
        const n = p.guards.items.len;
        try @import("proof_strides.zig").infer(p, guard);
        try @import("proof_windows.zig").assume(p, guard);
        for (p.guards.items[n..]) |derived| try @import("proof_windows.zig").assume(p, derived);
    }
    pub const access = access_check.check;
    pub fn remember(p: *State, mem: u32, base: Value, finish: u64) !void {
        const lower = @as(u64, base.lo) + finish;
        if (lower > 1 << 32) return;
        p.ensure(mem, lower);
        // Recover the common prefix even when a join or the expression
        // budget erased the exact endpoint. Never revive a borrow.
        if (base.lower) |bound| {
            if ((base.expr == null or base.expr.?.op == 32) and bound.base != base.expr) {
                const root = Value{ .expr = bound.base, .lo = bound.base.lo, .hi = bound.base.hi };
                if (bound.width) |width| try p.range(mem, root, p.expressionValue(width));
                if (finish + bound.delta <= 1 << 32) try p.remember(mem, root, finish + bound.delta);
            }
        }
        if (base.expr == null) return;
        const e = base.expr.?;
        const ceiling = @as(u64, p.ceilings[mem]) << 16;
        if (lower <= ceiling) p.narrow(e, 0, @intCast(@min(max, ceiling - finish)));
        // Recover a span at each base when the completed address cannot
        // be smaller. An unsigned subtraction may wrap upwards, so its
        // worst possible loss is still bounded by the subtrahend.
        var start = p.facts.items.len;
        if (e.op == 106 or e.op == 107 or e.op == 114 or e.op == max_u) {
            const x = p.refine(p.expressionValue(e.a.?));
            const y = p.refine(p.expressionValue(e.b.?));
            if (e.op == 106 and p.excludesCarry(e, x, y)) {
                if (e.a.?.op != 65 and y.lo > 0) try p.remember(mem, x, finish + y.lo);
                if (e.b.?.op != 65 and x.lo > 0) try p.remember(mem, y, finish + x.lo);
                start = p.facts.items.len;
                if (e.a.?.op != 65 and y.lo == 0) try p.remember(mem, x, finish);
                if (e.b.?.op != 65 and x.lo == 0 and !same(e.a, e.b)) try p.remember(mem, y, finish);
            } else if (e.op == 107 and e.a.?.op != 65 and y.hi <= finish) {
                try p.remember(mem, x, finish - y.hi);
            } else if (e.op == 114 or e.op == max_u) {
                if (e.a.?.op != 65) try p.remember(mem, x, finish);
                if (e.b.?.op != 65 and !same(e.a, e.b)) try p.remember(mem, y, finish);
            }
        }
        // Algebraic consequences help the interval pass but must not
        // displace the original, stronger facts in the bounded SMT slice.
        for (p.facts.items[start..]) |*fact| fact.implied = true;
        const residue = Residue.of(base.expr.?);
        const multiple = @as(u64, 1) << @as(u6, @max(residue.bits, base.zeros()));
        const room = std.mem.alignForward(u64, finish + residue.low, multiple) - residue.low;
        try p.facts.append(p.report.a, .{ .mem = mem, .base = base.expr, .finish = room, .minimum = std.mem.alignForward(u64, lower, Ir.page_bytes), .implied = false });
    }
    pub fn segmentQuery(p: *State, src: Value, len: Value, available: u32) !?usize {
        return query.segment(p, src, len, available);
    }
};
