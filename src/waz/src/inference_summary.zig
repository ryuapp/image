//! Join observations from all calls and returns into reusable function summaries.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const A = std.mem.Allocator;
const umax = std.math.maxInt(u32);
const projections = @import("inference_projection.zig");
const transferRefined = projections.transferRefined;
const unionValues = projections.unionValues;
const capacityJoin = projections.capacityJoin;
const GlobalSummary = projections.GlobalSummary;
const mergeGlobals = projections.mergeGlobals;
const ScalarExpr = projections.ScalarExpr;
const FieldRefs = projections.FieldRefs;
const Contents = projections.Contents;
const Projected = projections.Projected;
const PendingProjection = projections.PendingProjection;
const core = @import("inference.zig");
const bit = core.bit;
const GlobalMask = core.GlobalMask;
const globalBit = core.globalBit;

const Returned = struct {
    result_region: ?Projected = null,
    region: ?Projected = null,
    refs: FieldRefs = .{},
    value: Value = .{},
    expr: ?ScalarExpr = null,
    extent: ?ScalarExpr = null,
    length_slot: ?usize = null,
};
// Accumulate a conservative union of possible writes. Keep offsets
// separate from the wrapping address expression. A formal base can
// be rebound at each call, including through forwarding functions.
const Mutations = struct {
    // A may-write in the callee can straddle the i32 wrap boundary.
    // Keep the displacement relative to the original parameter, separate
    // from the ordinary absolute range and from the memarg offset.
    const Relative = struct {
        arg: usize,
        first: u32,
        last: u32,

        // A reverse traversal subtracts a step after adding the
        // remaining distance to the base. Locate the same formal
        // through both operations before asking for its displacement.
        fn rooted(e: *const proof.Expr, origin: *const proof.Expr) bool {
            if (proof.State.same(e, origin)) return true;
            if (e.op != 106 and e.op != 107) return false;
            return rooted(e.a.?, origin) or (e.op == 106 and rooted(e.b.?, origin));
        }

        fn infer(p: *proof.State, base: Value) ?Relative {
            const expr = base.expr orelse return null;
            if (expr.op != 106 and expr.op != 107) return null;
            for (p.params, 0..) |param, i| {
                const origin = param.expr orelse continue;
                if (!rooted(expr, origin)) continue;
                const range = @import("proof_affine.zig").indices(p, expr, origin, 0) orelse continue;
                return .{ .arg = i, .first = range.first, .last = range.last };
            }
            return null;
        }
    };
    const Write = struct {
        memory: u32,
        lo: u32,
        hi: u32,
        offset: u32,
        width: u32,
        param: ?usize = null,
        relative: ?Relative = null,

        // A call in a loop and an ordinary call must use the same
        // may-write footprint. A fresh displacement represents all
        // writes in the range, not a shared value across calls.
        pub fn address(w: @This(), p: *proof.State, stack: []const Value, arity: usize) !Value {
            const absolute = Value{ .lo = w.lo, .hi = w.hi };
            const index = w.param orelse (w.relative orelse return absolute).arg;
            if (index >= arity or stack.len < arity - index) return absolute;
            var base = stack[stack.len - (arity - index)];
            if (w.relative) |range| {
                const delta = try p.symbolic(.{ .lo = range.first, .hi = range.last });
                base = try p.binary(106, base, delta);
            }
            base.intersect(w.lo, w.hi);
            return base;
        }
    };
    analyzed: bool = false,
    unknown: u64 = 0,
    writes: std.ArrayList(Write) = .empty,

    pub fn record(self: *Mutations, a: A, p: *proof.State, mem: u32, base: Value, off: u32, width: u32) !void {
        if (width == 0 or self.unknown & bit(mem) != 0) return;
        var w = Write{ .memory = mem, .lo = base.lo, .hi = base.hi, .offset = off, .width = width };
        if (base.expr != null) for (p.params, 0..) |param, i| {
            if (proof.State.same(param.expr, base.expr)) {
                w.param = i;
                break;
            }
        };
        if (w.param == null) w.relative = Relative.infer(p, base);
        for (self.writes.items) |*prev| {
            if (prev.memory != mem or prev.param != w.param or !std.meta.eql(prev.relative, w.relative)) continue;
            if (prev.offset == off and prev.lo == w.lo and prev.hi == w.hi) {
                prev.width = @max(prev.width, width);
                return;
            }
        }
        if (self.writes.items.len >= 16) {
            self.unknown |= bit(mem);
            return;
        }
        try self.writes.append(a, w);
    }
    fn same(x: Mutations, y: Mutations) bool {
        if (x.analyzed != y.analyzed or x.unknown != y.unknown or x.writes.items.len != y.writes.items.len) return false;
        for (x.writes.items, y.writes.items) |u, v| if (!std.meta.eql(u, v)) return false;
        return true;
    }
};
// A whole memory32 interval, expressed in the immutable arguments of
// a call. The span remains physical after a rewind, never a lifetime.
const RangeSet = struct {
    const Relation = struct { mem: u32, base: ScalarExpr, width: ScalarExpr, refs: FieldRefs = .{}, scalar: bool = false };
    items: []Relation = &.{},

    pub fn observe(self: *RangeSet, a: A, p: *proof.State, args: []const Value, first: bool) !void {
        if (!first and self.items.len == 0) return;
        var found: [12]Relation = undefined;
        var n: usize = 0;
        for (p.ranges.items) |fact| {
            var refs = FieldRefs{};
            const base = refs.capture(p, args, fact.base) orelse continue;
            const width = refs.capture(p, args, fact.width) orelse continue;
            if (base.terms[0].op == 65 and base.n == 1 and width.terms[0].op == 65 and width.n == 1) continue;
            const next = Relation{ .refs = refs, .mem = fact.mem, .base = base, .width = width };
            for (found[0..n]) |old| {
                if (std.meta.eql(old, next)) break;
            } else {
                found[n] = next;
                n += 1;
                if (n == found.len) break;
            }
        }
        // A scalar access through a compound address (for example,
        // base + index * stride) cannot be summarized on a single formal.
        // Prefer the longest established prefix for identical bases.
        for (p.facts.items) |fact| {
            if (n == found.len) break;
            if (fact.implied or fact.finish == 0 or fact.finish > umax) continue;
            const e = fact.base orelse continue;
            if (e.op == 65) continue;
            var refs = FieldRefs{};
            const base = refs.capture(p, args, e) orelse continue;
            // Plain arguments already carry spans. A loaded field needs its
            // own relation even when the address consists of a single term.
            if (base.n < 2 and base.terms[0].op != 40) continue;
            const bytes: u32 = @intCast(fact.finish);
            for (found[0..n]) |*old| {
                if (!old.scalar or old.mem != fact.mem or !std.meta.eql(old.refs, refs) or !std.meta.eql(old.base, base)) continue;
                old.width.terms[0].arg = @max(old.width.terms[0].arg, bytes);
                break;
            } else {
                var width = ScalarExpr{ .n = 1 };
                width.terms[0] = .{ .op = 65, .arg = bytes };
                found[n] = .{ .mem = fact.mem, .refs = refs, .base = base, .width = width, .scalar = true };
                n += 1;
            }
        }
        // Project interior addresses even when the checked base itself
        // is not visible to the callee. Existing facts take precedence.
        for (args, 0..) |arg, i| {
            if (n == found.len) break;
            if (arg.expr == null or arg.expr.?.size == 1) continue;
            const part = Projected.physical(p, args, arg) orelse continue;
            var formal = ScalarExpr{ .n = 1 };
            formal.terms[0] = .{ .op = 32, .arg = @intCast(i) };
            const relation = Relation{ .base = formal, .mem = part.mem, .width = part.width };
            for (found[0..n]) |old| {
                if (std.meta.eql(old, relation)) break;
            } else {
                found[n] = relation;
                n += 1;
            }
        }
        if (first) {
            self.items = try a.dupe(Relation, found[0..n]);
        } else {
            var kept: usize = 0;
            for (self.items) |old| {
                for (found[0..n]) |candidate| {
                    if (old.scalar and candidate.scalar and old.mem == candidate.mem and std.meta.eql(old.refs, candidate.refs) and std.meta.eql(old.base, candidate.base)) {
                        self.items[kept] = old;
                        self.items[kept].width.terms[0].arg = @min(old.width.terms[0].arg, candidate.width.terms[0].arg);
                    } else if (std.meta.eql(old, candidate)) {
                        self.items[kept] = old;
                    } else continue;
                    kept += 1;
                    break;
                }
            }
            self.items.len = kept;
        }
    }

    pub fn apply(self: RangeSet, p: *proof.State, args: []const Value, globals: []const Value) !void {
        for (self.items) |fact| {
            var buf: [4]Value = undefined;
            const fields = try fact.refs.bind(p, args, globals, &buf);
            const x = try fact.base.bind(p, args, globals, fields);
            const y = try fact.width.bind(p, args, globals, fields);
            if (!fact.scalar) {
                try p.range(fact.mem, x, y);
                if (x.hi == 0) try p.reserveEnd(fact.mem, y);
            }
            try p.remember(fact.mem, x, y.lo);
        }
    }
    // Bind to immutable values at the call, before a later mutation
    // can replace a global or a field. No capacity is granted yet.
    pub fn deferUntil(self: RangeSet, p: *proof.State, args: []const Value, globals: []const Value, condition: *const proof.Expr, taken: bool, unconditional: RangeSet) !void {
        if (p.evidence.items.len >= 32) return;
        var ranges: std.ArrayList(proof.Range) = .empty;
        outer: for (self.items) |fact| {
            for (unconditional.items) |old| if (std.meta.eql(old, fact)) continue :outer;
            var buf: [4]Value = undefined;
            const fields = try fact.refs.bind(p, args, globals, &buf);
            const x = try fact.base.bind(p, args, globals, fields);
            const y = try fact.width.bind(p, args, globals, fields);
            try ranges.append(p.report.a, .{ .mem = fact.mem, .base = x.expr orelse continue, .width = y.expr orelse continue });
        }
        if (ranges.items.len != 0) try p.evidence.append(p.report.a, .{
            .condition = condition,
            .taken = taken,
            .facts = &.{},
            .ranges = ranges.items,
        });
    }

    fn eql(self: RangeSet, other: RangeSet) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};
// Keep only predicates true on every incoming edge or every normal
// exit. A formula is portable only if its operands can be reconstructed
// from the arguments and the current global cells at that boundary.
const PredicateSet = struct {
    const Predicate = struct { expr: ScalarExpr, taken: bool, refs: FieldRefs };
    items: []Predicate = &.{},

    pub fn observe(self: *PredicateSet, a: A, p: *proof.State, args: []const Value, first: bool) !void {
        if (!first and self.items.len == 0) return;
        var found: [12]Predicate = undefined;
        var n: usize = 0;
        var i = p.guards.items.len;
        while (i > 0 and n < found.len) {
            i -= 1;
            const g = p.guards.items[i];
            if (g.expr.op < 70 or g.expr.op > 79) continue;
            var refs = FieldRefs{};
            const e = refs.capture(p, args, g.expr) orelse continue;
            if (e.n < 3) continue;
            const pred = Predicate{ .expr = e, .refs = refs, .taken = g.taken };
            for (found[0..n]) |old| {
                if (std.meta.eql(old, pred)) break;
            } else {
                found[n] = pred;
                n += 1;
            }
        }
        if (first) {
            self.items = try a.dupe(Predicate, found[0..n]);
            return;
        }
        var kept: usize = 0;
        for (self.items) |old| {
            for (found[0..n]) |candidate| {
                if (!std.meta.eql(old, candidate)) continue;
                self.items[kept] = old;
                kept += 1;
                break;
            }
        }
        self.items.len = kept;
    }

    pub fn apply(self: PredicateSet, p: *proof.State, args: []const Value, globals: []const Value) !void {
        var i = self.items.len;
        while (i > 0) {
            i -= 1;
            const pred = self.items[i];
            var buf: [4]Value = undefined;
            const fields = try pred.refs.bind(p, args, globals, &buf);
            const v = try pred.expr.bind(p, args, globals, fields);
            if (v.expr == null or v.expr.?.op == 65) continue;
            for (p.guards.items) |g| {
                if (g.taken == pred.taken and proof.State.same(g.expr, v.expr)) break;
            } else try p.assume(v, pred.taken);
        }
    }

    fn eql(self: PredicateSet, other: PredicateSet) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};
// One row per normal exit. Store summaries rather than scratch Expr
// pointers. Merge overflow into the last row without dropping any exit.
pub const TaggedResults = struct {
    rows: std.ArrayList(proof.TupleRow) = .empty,
    pub fn start(self: *TaggedResults, a: A, n: usize, pages: []const u32) !?proof.TupleRow {
        if (n < 2 or n > 32) return null;
        if (self.rows.items.len < 16) {
            const row = proof.TupleRow{ .slots = try a.alloc(proof.TupleSlot, n), .pages = try a.dupe(u32, pages) };
            @memset(row.slots, .{ .value = .{} });
            try self.rows.append(a, row);
            return row;
        }
        const last = self.rows.items[15];
        for (last.pages, pages) |*known, incoming| known.* = @min(known.*, incoming);
        return last;
    }
    pub fn region(p: *proof.State, value: Value, length: ?usize, skip: usize, count: usize) ?proof.TupleSlot.Region {
        if (length) |k| if (value.borrow) |b| return .{ .memory = b.memory, .width = k };
        const base = value.expr orelse return null;
        for (p.ranges.items) |range| {
            if (!proof.State.same(base, range.base)) continue;
            for (0..count) |k| {
                if (proof.State.same(p.top(skip + count - 1 - k).expr, range.width))
                    return .{ .memory = range.mem, .width = k };
            }
        }
        return null;
    }

    pub fn record(a: A, p: *proof.State, slot: *proof.TupleSlot, exit: Value, v: Value, length: ?usize, merge: bool, skip: usize, count: usize) !void {
        const span = region(p, exit, length, skip, count);
        if (merge) {
            unionValues(&slot.value, v);
            slot.alternatives = &.{};
            if (slot.length != length) slot.length = null;
            if (!std.meta.eql(slot.region, span)) slot.region = null;
            return;
        }
        slot.* = .{ .value = v, .length = length, .region = span };
        const id = exit.expr orelse return;
        const cases = p.cases.alternatives(id);
        if (cases.len < 2) return;
        var pieces: [proof.PageCases.limit]proof.TupleSlot.Interval = undefined;
        var n: usize = 0;
        for (cases) |row| {
            const lo = @max(v.lo, row.lo);
            const hi = @min(v.hi, row.hi);
            if (lo > hi) continue;
            pieces[n] = .{ .lo = lo, .hi = hi };
            n += 1;
        }
        if (n > 0) slot.alternatives = try a.dupe(proof.TupleSlot.Interval, pieces[0..n]);
    }
    fn eql(x: TaggedResults, y: TaggedResults) bool {
        if (x.rows.items.len != y.rows.items.len) return false;
        for (x.rows.items, y.rows.items) |l, r| {
            if (!std.mem.eql(u32, l.pages, r.pages)) return false;
            for (l.slots, r.slots) |u, v| {
                if (!std.meta.eql(u.value, v.value) or !std.meta.eql(u.region, v.region) or u.length != v.length or u.alternatives.len != v.alternatives.len) return false;
                for (u.alternatives, v.alternatives) |a, b| if (!std.meta.eql(a, b)) return false;
            }
        }
        return true;
    }
};
// Direct recursion can keep a top-down join stuck at the unknown
// element. Seed an induction with all non-self calls. Pages never shrink,
// and an unchanged global retains its physical span. Do not inherit
// argument aliases, lifetime epochs or relations with mutable globals.
const RecursiveEntry = struct {
    sums: @import("proof_recursion.zig").Sums,
    pages: []u32,
    upper: []u32,
    unchanged: []bool,
    args: []Value,
    expired: u64 = 0,
    globals: GlobalSummary = .empty,
    seeded: bool = false,

    pub fn observe(self: *RecursiveEntry, s: *Summary, p: *proof.State, recursive: bool) !void {
        if (recursive) {
            self.sums.observe(p);
            for (p.epochs, 0..) |epoch, k| {
                if (epoch != 0) self.expired |= @as(u64, 1) << @intCast(k);
            }
            for (self.upper, 0..) |*hi, i| {
                const arg = p.top(self.upper.len - 1 - i);
                if (!proof.State.same(arg.expr, p.params[i].expr)) self.unchanged[i] = false;
                if (!proof.State.atMost(arg.expr, p.params[i].expr)) hi.* = @max(hi.*, arg.hi);
            }
            return;
        }
        for (self.upper, 0..) |*hi, i| {
            const actual = p.atExit(p.top(self.upper.len - 1 - i));
            hi.* = @max(hi.*, actual.hi);
            const x = transferRefined(p, actual);
            if (self.seeded) capacityJoin(&self.args[i], x, self.pages, p.pages, false) else self.args[i] = x;
        }
        for (self.pages, p.pages) |*pages, n| pages.* = @min(pages.*, n);
        try mergeGlobals(s.allocator, &self.globals, p, !self.seeded, &.{});
        self.seeded = true;
    }

    // Only data common to all seeds is eligible. At a recursive call
    // the epoch must still be the entry epoch on every path. The extent
    // is not rebound because its operands might have changed.
    pub fn preserve(self: *RecursiveEntry, v: *Value, x: Value) void {
        v.intersect(x.lo, x.hi);
        v.alignment = @max(v.alignment, x.zeros());
        if (x.span) |span| if (v.span == null or (v.span.?.memory == span.memory and v.span.?.bytes < span.bytes)) {
            v.span = span;
        };
        if (x.borrow) |b| if (self.expired & bit(b.memory) == 0 and v.borrow == null) {
            v.borrow = b;
        };
        if (x.nonzero_borrow) |b| if (self.expired & bit(b.memory) == 0 and v.nonzero_borrow == null) {
            v.nonzero_borrow = b;
        };
    }

    pub fn apply(self: *RecursiveEntry, s: *Summary, changes: GlobalMask) !void {
        if (!self.seeded) return;
        self.sums.apply(self.args, s.args);
        for (s.incoming, self.pages) |*pages, n| pages.* = @max(pages.*, n);
        for (s.args, self.upper, self.unchanged, self.args) |*v, hi, unchanged, arg| {
            v.intersect(0, hi);
            if (unchanged) self.preserve(v, arg);
        }
        var it = self.globals.iterator();
        while (it.next()) |item| {
            const j = item.key_ptr.*;
            if (globalBit(j) & changes != 0) continue;
            const slot = try s.entry_cells.getOrPut(s.allocator, j);
            if (!slot.found_existing) slot.value_ptr.* = .{ .value = .{}, .length = null };
            self.preserve(&slot.value_ptr.value, item.value_ptr.value);
        }
    }

    pub fn bind(self: RecursiveEntry, p: *proof.State) !void {
        if (self.seeded) try self.sums.bind(self.args, p);
    }
};
// A return may be possible on both edges. Intersect all participating
// exits for each polarity, including those returning an unknown value.
// A wrapper may forward a condition with its original evidence.
const ReturnRanges = struct {
    arms: [2]?RangeSet = .{ null, null },

    pub fn observe(self: *ReturnRanges, a: A, p: *proof.State, result: Value) !void {
        for (&self.arms, 0..) |*slot, k| {
            const taken = k != 0;
            if (if (taken) result.hi == 0 else result.lo != 0) continue;
            const first = slot.* == null;
            if (first) slot.* = .{};
            if (!first and slot.*.?.items.len == 0) continue;
            const nr = p.ranges.items.len;
            const nf = p.facts.items.len;
            defer p.ranges.shrinkRetainingCapacity(nr);
            defer p.facts.shrinkRetainingCapacity(nf);
            for (p.evidence.items) |entry| {
                if (entry.taken != taken or !proof.State.same(entry.condition, result.expr)) continue;
                try p.ranges.appendSlice(p.report.a, entry.ranges);
                try p.facts.appendSlice(p.report.a, entry.facts);
            }
            try slot.*.?.observe(a, p, p.params, first);
        }
    }

    pub fn bind(self: ReturnRanges, p: *proof.State, args: []const Value, globals: []const Value, result: *Value, unconditional: RangeSet) !void {
        for (self.arms, 0..) |slot, k| {
            const set = slot orelse continue;
            if (set.items.len == 0 or (if (k == 0) result.lo != 0 else result.hi == 0)) continue;
            result.* = try p.symbolic(result.*);
            try set.deferUntil(p, args, globals, result.expr.?, k != 0, unconditional);
        }
    }

    fn eql(self: ReturnRanges, other: ReturnRanges) bool {
        for (self.arms, other.arms) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x) |set| if (!set.eql(y.?)) return false;
        }
        return true;
    }
};

const Updates = @import("proof_updates.zig");

pub const Summary = struct {
    updates: Updates = .{},
    induction: ?RecursiveEntry = null,
    tagged: TaggedResults = .{},
    incoming_rows: TaggedResults = .{},
    result_order: @import("proof_order.zig").Returns = .{},
    entry_order: @import("proof_order.zig") = .{},
    entry_sums: @import("proof_argument_sums.zig") = .{},
    entry_predicates: PredicateSet = .{},
    exit_predicates: PredicateSet = .{},
    entry_ranges: RangeSet = .{},
    exit_ranges: RangeSet = .{},
    return_ranges: ReturnRanges = .{},
    mutations: Mutations = .{},
    results: []Returned,
    argument_cases: proof.PageCases = .{},
    result_cases: proof.PageCases = .{},
    allocator: A,
    entry_contents: Contents = .{},
    exit_contents: Contents = .{},
    entry_cells: GlobalSummary = .empty,
    exit_cells: GlobalSummary = .empty,
    lengths: []?ScalarExpr,
    projections: []?PendingProjection,
    external: bool = false,
    args: []Value,
    returned_args: []Value,
    incoming: []u32,
    outgoing: []u32,
    calls: usize = 0,
    has_exit: bool = false,
    pub fn init(a: A, n: usize, nr: usize, m: usize, external: bool) !Summary {
        const s = Summary{ .allocator = a, .results = try a.alloc(Returned, nr), .argument_cases = try proof.PageCases.empty(a, n), .result_cases = try proof.PageCases.empty(a, nr), .projections = try a.alloc(?PendingProjection, n), .lengths = try a.alloc(?ScalarExpr, n), .args = try a.alloc(Value, n), .returned_args = try a.alloc(Value, n), .incoming = try a.alloc(u32, m), .outgoing = try a.alloc(u32, m), .external = external };
        @memset(s.results, .{});
        @memset(s.lengths, null);
        @memset(s.projections, null);
        @memset(s.args, .{});
        @memset(s.returned_args, .{});
        @memset(s.incoming, 0);
        @memset(s.outgoing, 0);
        return s;
    }
    pub fn observe(s: *Summary, p: *proof.State, recursive: bool) !void {
        if (s.external) return;
        if (s.induction) |*entry| try entry.observe(s, p, recursive);
        const stack = p.stack.items;
        const args = if (stack.len >= s.args.len) stack[stack.len - s.args.len ..] else &.{};
        try s.entry_order.observe(s.allocator, p, args, s.calls == 0);
        try s.entry_predicates.observe(s.allocator, p, args, s.calls == 0);
        try s.entry_ranges.observe(s.allocator, p, args, s.calls == 0);
        try mergeGlobals(s.allocator, &s.entry_cells, p, s.calls == 0, args);
        try s.entry_contents.observe(s.allocator, p, args, s.calls == 0);
        // Keep the argument tuple intact. The final row joins all
        // overflow callers, never sampling or dropping an incoming edge.
        const merge = s.incoming_rows.rows.items.len == 16;
        const row = try s.incoming_rows.start(s.allocator, s.args.len, p.pages);
        var view = proof.State.Snapshot{ .state = p };
        // Sample each actual once, before changing the aggregate. The
        // pair domain and tuple rows must see the same caller snapshot.
        var actual: [32]Value = undefined;
        const tracked = args.len >= 2 and args.len <= actual.len;
        if (tracked) {
            for (args, 0..) |arg, i| actual[i] = view.atExit(arg);
        }
        try s.entry_sums.observe(s.allocator, p, if (tracked) actual[0..args.len] else &.{}, if (s.calls == 0) &.{} else s.args);
        for (s.args, 0..) |*arg, i| {
            const input = if (tracked) actual[i] else view.atExit(p.top(s.args.len - 1 - i));
            // Couple each possible actual argument with the pages already
            // established by that caller, including through forwarding calls.
            try s.argument_cases.observeBoundary(s.allocator, i, input, p);
            var x = transferRefined(p, input);
            const length = Projected.live(p, args, input, &x);
            if (s.calls == 0 or s.projections[i] != null) {
                const projection = if (x.borrow == null) try PendingProjection.capture(s.allocator, p, args, input) else null;
                if (s.calls == 0) {
                    s.projections[i] = projection;
                } else PendingProjection.merge(&s.projections[i], projection);
            }
            if (row) |tuple| {
                var sibling: ?usize = null;
                if (x.borrow != null and input.borrow != null) if (input.borrow.?.extent) |extent| {
                    for (args, 0..) |candidate, k| {
                        if (i != k and proof.State.same(candidate.expr, extent)) {
                            sibling = k;
                            break;
                        }
                    }
                };
                try TaggedResults.record(s.allocator, p, &tuple.slots[i], input, x, sibling, merge, 0, s.args.len);
            }
            if (s.calls == 0) {
                arg.* = x;
                s.lengths[i] = length;
            } else {
                capacityJoin(arg, x, s.incoming, p.pages, false);
                if (!std.meta.eql(s.lengths[i], length)) s.lengths[i] = null;
            }
        }
        for (s.incoming, p.pages) |*dest, pages| dest.* = if (s.calls == 0) pages else @min(dest.*, pages);
        s.calls += 1;
    }
};

pub fn sameValues(a: []const Value, b: []const Value) bool {
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}
fn sameCells(a: *const GlobalSummary, b: *const GlobalSummary) bool {
    if (a.count() != b.count()) return false;
    var it = a.iterator();
    while (it.next()) |e| if (!std.meta.eql(e.value_ptr.*, b.get(e.key_ptr.*) orelse return false)) return false;
    return true;
}
pub fn stable(old: []const Summary, next: []const Summary) bool {
    for (old, next) |*a, *b| {
        if (!a.updates.eql(b.updates)) return false;
        if (!a.result_order.eql(b.result_order)) return false;
        if (!a.entry_order.eql(b.entry_order)) return false;
        if (!a.entry_sums.eql(b.entry_sums)) return false;
        if (!a.entry_predicates.eql(b.entry_predicates) or !a.exit_predicates.eql(b.exit_predicates)) return false;
        if (!a.entry_ranges.eql(b.entry_ranges) or !a.exit_ranges.eql(b.exit_ranges) or !a.return_ranges.eql(b.return_ranges)) return false;
        if (!a.argument_cases.eql(b.argument_cases) or !a.result_cases.eql(b.result_cases) or !a.mutations.same(b.mutations)) return false;
        const left = [_]Contents{ a.entry_contents, a.exit_contents };
        const right = [_]Contents{ b.entry_contents, b.exit_contents };
        for (left, right) |x, y| {
            if (x.fields.len != y.fields.len) return false;
            for (x.fields, y.fields) |u, v| if (!std.meta.eql(u, v)) return false;
        }
        if (!a.tagged.eql(b.tagged) or !a.incoming_rows.eql(b.incoming_rows)) return false;
        for (a.results, b.results) |x, y| if (!std.meta.eql(x, y)) return false;
        for (a.lengths, b.lengths) |x, y| if (!std.meta.eql(x, y)) return false;
        for (a.projections, b.projections) |x, y| if (!PendingProjection.eql(x, y)) return false;
        if (!sameValues(a.args, b.args) or !sameValues(a.returned_args, b.returned_args) or
            !std.mem.eql(u32, a.incoming, b.incoming) or !std.mem.eql(u32, a.outgoing, b.outgoing) or
            !sameCells(&a.entry_cells, &b.entry_cells) or !sameCells(&a.exit_cells, &b.exit_cells)) return false;
    }
    return true;
}
