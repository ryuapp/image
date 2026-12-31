//! Inductive lower bounds on page counts across repeated module entries.
//! Candidates are private until a complete pass validates every edge.
//! Ordinary summaries remain immutable while testing the hypotheses.
const std = @import("std");
const proof = @import("proof.zig");

const page_bytes = @import("proof_ir.zig").page_bytes;
// At a memory.size instruction, the fresh count is at least any count
// already observed on the current path for the same memory. Keep the
// relation at the sampling point: the order in which saved counts are
// tested later says nothing about when they were read. At 65536 pages
// converting to a memory32 byte offset can wrap back to zero.
pub fn sample(p: *proof.State, mem: u32, fresh: proof.Value) !void {
    if (fresh.hi >= (@as(u64, 1) << 32) / page_bytes) return;
    const shift = std.math.log2_int(u64, page_bytes);
    var bytes: ?proof.Value = null;
    const count = p.guards.items.len;
    for (0..count) |k| {
        if (p.guards.items.len - count >= 16) return;
        const order = p.guards.items[k].unsigned() orelse continue;
        const prior = order.right;
        if (prior.op != 116 or prior.a.?.page_memory != mem) continue;
        if (prior.b.?.op != 65 or (prior.b.?.value & 31) != shift) continue;
        if (bytes == null) bytes = try p.binary(116, fresh, try p.literal(shift));
        const current = bytes.?.expr orelse return;
        for (p.guards.items[count..]) |added| {
            const bound = added.unsigned() orelse continue;
            if (proof.State.same(bound.left, prior)) break;
        } else {
            const cond = try p.binary(77, p.guardedBounds(prior), bytes.?);
            const expr = cond.expr orelse continue;
            if (expr.op == 77 and proof.State.same(expr.b, current))
                try p.guards.append(p.report.a, .{ .expr = expr, .taken = true });
        }
    }
}

const Split = struct {
    condition: *const proof.Expr,
    yes: u32,
    no: u32,

    fn from(e: *const proof.Expr) ?Split {
        if (e.choice) |c| return .{ .condition = c.condition, .yes = c.yes.lo, .no = c.no.lo };
        if (e.op >= 69 and e.op <= 79) return .{ .condition = e, .yes = 1, .no = 0 };
        if (e.op != 106) return null;
        const literal = if (e.a.?.op == 65) e.a.? else e.b.?;
        const test_expr = if (literal == e.a.?) e.b.? else e.a.?;
        if (literal.op != 65 or test_expr.op < 69 or test_expr.op > 79) return null;
        return .{ .condition = test_expr, .yes = literal.value +% 1, .no = literal.value };
    }
};

// A checked page request can be a function of an endpoint. Compute
// the slack on both edges, retaining only the smaller guarantee. The
// upper bound on the more expensive edge must be proved separately.
pub fn ensured(p: *proof.State, mem: u32, pages: proof.Value) !void {
    p.ensure(mem, @as(u64, pages.lo) * page_bytes);
    const split = Split.from(pages.expr orelse return) orelse return;
    if (split.yes == split.no or @max(split.yes, split.no) > p.ceilings[mem]) return;
    try p.conditional.append(p.report.a, .{ .memory = mem, .condition = split.condition, .yes = split.yes, .no = split.no });
    const cheaper = proof.Guard{ .expr = split.condition, .taken = split.yes < split.no };
    const order = cheaper.unsigned() orelse return;
    var end = p.bounds(order.left);
    end.expr = order.left;
    end = p.atExit(end);
    const small = page_bytes * @min(split.yes, split.no);
    const large = page_bytes * @max(split.yes, split.no);
    const cutoff = @min(end.hi, p.bounds(order.right).hi -| order.step);
    if (cutoff <= small and end.hi <= large)
        try p.remember(mem, end, @min(small - cutoff, large - end.hi));
    // A summand may have a tighter independent maximum than the sum.
    // On the cheaper edge it is bounded by the sum only without carry.
    if (order.left.op != 106) return;
    const terms = [_]*const proof.Expr{ order.left.a.?, order.left.b.? };
    if (p.bounds(terms[0]).hi > std.math.maxInt(u32) - p.bounds(terms[1]).hi) return;
    for (terms) |term| {
        if (term.op == 65) continue;
        var v = p.bounds(term);
        v.expr = term;
        const limit = @min(v.hi, cutoff);
        if (limit <= small and v.hi <= large)
            try p.remember(mem, v, @min(small - limit, large - v.hi));
    }
}

// A nonzero result may depend on one or both operands. For an
// alternative, take the smaller guarantee. A necessary operand can
// contribute its entire guarantee. Never treat a missing row as proof.
pub fn onNonzero(p: *proof.State, e: *const proof.Expr) void {
    for (p.pages, p.ceilings, 0..) |*pages, limit, mem| {
        if (pages.* >= limit) continue;
        var budget: usize = 24;
        pages.* = @max(pages.*, positive(p, e, mem, &budget));
    }
}

fn positive(p: *proof.State, e: *const proof.Expr, mem: usize, budget: *usize) u32 {
    if (budget.* == 0) return 0;
    budget.* -= 1;
    var best: u32 = 0;
    var found = false;
    for (p.cases.alternatives(e)) |row| {
        if (row.hi == 0) continue;
        if (mem >= row.pages.len) return 0;
        best = if (found) @min(best, row.pages[mem]) else row.pages[mem];
        found = true;
    }
    switch (e.op) {
        106, 107, 114, 115, proof.max_u => {
            const a = positive(p, e.a.?, mem, budget);
            if (a > best) best = @max(best, @min(a, positive(p, e.b.?, mem, budget)));
        },
        108, 110, 112, 113, proof.min_u => {
            best = @max(best, positive(p, e.a.?, mem, budget));
            best = @max(best, positive(p, e.b.?, mem, budget));
        },
        116...118 => best = @max(best, positive(p, e.a.?, mem, budget)),
        else => {},
    }
    // If this operand is positive, every unsigned upper bound in the
    // same path must be positive too. Follow direct guard edges only.
    for (p.guards.items) |guard| {
        if (budget.* == 0) break;
        const cmp = guard.expr;
        const forward = switch (cmp.op) {
            73, 77 => guard.taken,
            75, 79 => !guard.taken,
            else => continue,
        };
        const lo = if (forward) cmp.a.? else cmp.b.?;
        const hi = if (forward) cmp.b.? else cmp.a.?;
        if (lo == e and hi != e) best = @max(best, positive(p, hi, mem, budget));
    }
    return best;
}

// A lower entry floor can affect only the callee, a lower return
// floor its callers, and a global case its readers. This is a scheduling
// hint only. Always recheck the whole system before publishing any fact.
const Schedule = struct {
    const max_rounds = 32;
    const Readers = std.ArrayList(usize);
    dirty: []bool,
    callers: []Readers,
    readers: []Readers,

    fn init(a: std.mem.Allocator, funcs: anytype, globals: usize) !Schedule {
        const pending = try a.alloc(bool, funcs.len);
        @memset(pending, true);
        const callers = try a.alloc(Readers, funcs.len);
        const readers = try a.alloc(Readers, globals);
        @memset(callers, .empty);
        @memset(readers, .empty);
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            for (body.code.items) |ins| {
                const list = switch (ins.op) {
                    16 => &callers[ins.arg],
                    35 => if (ins.aux == 0 and ins.arg < readers.len) &readers[ins.arg] else continue,
                    else => continue,
                };
                if (list.getLastOrNull() != i) try list.append(a, i);
            }
        };
        return .{ .dirty = pending, .callers = callers, .readers = readers };
    }

    fn mark(self: Schedule, users: Readers) void {
        for (users.items) |i| self.dirty[i] = true;
    }

    fn take(self: Schedule, i: usize) bool {
        const pending = self.dirty[i];
        self.dirty[i] = false;
        return pending;
    }
};

pub const Floors = struct {
    schedule: Schedule,
    incoming: [][]u32,
    outgoing: [][]u32 = &.{},
    observed_exit: bool = false,
    cases: proof.PageCases,
    changed: bool = false,

    fn lower(self: *Floors, dst: []u32, src: []const u32) bool {
        var changed = false;
        for (dst, src[0..dst.len]) |*x, y| if (y < x.*) {
            x.* = y;
            self.changed = true;
            changed = true;
        };
        return changed;
    }

    pub fn call(self: *Floors, j: usize, pages: []const u32) void {
        if (self.outgoing.len == 0 and self.lower(self.incoming[j], pages)) self.schedule.dirty[j] = true;
    }

    pub fn finish(self: *Floors, j: usize, pages: []const u32) void {
        self.observed_exit = true;
        if (self.outgoing.len != 0 and self.lower(self.outgoing[j], pages)) self.schedule.mark(self.schedule.callers[j]);
    }

    pub fn returned(self: *const Floors, j: usize, pages: []u32) void {
        if (self.outgoing.len != 0) for (pages, self.outgoing[j]) |*n, low| {
            n.* = @max(n.*, low);
        };
    }

    // Arguments and return values occupy consecutive stack slots in
    // declaration order. Branches can leave a selector above the results.
    pub fn boundary(self: *Floors, j: usize, direction: enum { argument, result }, cases: proof.PageCases, p: *proof.State, skip: usize) void {
        if (self.outgoing.len != 0) return;
        for (cases.rows, 0..) |rows, i| {
            if (rows.items.len < 2) continue;
            if (!self.observe(rows.items, p.atExit(p.top(skip + cases.rows.len - i - 1)), p)) continue;
            switch (direction) {
                .argument => self.schedule.dirty[j] = true,
                .result => self.schedule.mark(self.schedule.callers[j]),
            }
        }
    }

    pub fn write(self: *Floors, j: usize, v: proof.Value, p: *proof.State) void {
        if (self.outgoing.len == 0 and self.observe(self.cases.rows[j].items, v, p)) self.schedule.mark(self.schedule.readers[j]);
    }

    // Each possible definition contributes its lower bound. Multiple
    // sources can overlap, including the coalesced overflow entry.
    fn observe(self: *Floors, rows: anytype, v: proof.Value, p: *proof.State) bool {
        var changed = false;
        const sources = if (v.expr) |id| p.cases.alternatives(id) else &.{};
        for (rows) |row| {
            const lo = @max(row.lo, v.lo);
            const hi = @min(row.hi, v.hi);
            if (lo > hi) continue;
            for (row.pages, 0..) |*floor, mem| {
                var pages = p.pages[mem];
                if (floor.* <= pages) continue;
                var bound: ?u32 = null;
                for (sources) |src| {
                    if (src.hi < lo or hi < src.lo) continue;
                    const count = if (mem < src.pages.len) src.pages[mem] else 0;
                    bound = @min(bound orelse count, count);
                }
                pages = @max(pages, bound orelse 0);
                if (lo > 0 and floor.* > pages) if (v.expr) |expr| {
                    var budget: usize = 24;
                    pages = @max(pages, positive(p, expr, mem, &budget));
                };
                if (pages < floor.*) {
                    floor.* = pages;
                    self.changed = true;
                    changed = true;
                }
            }
        }
        return changed;
    }
};

pub fn strengthen(funcs: anytype, memories: anytype, base: anytype, use_prior: bool) !void {
    if (memories.len == 0 or memories.len > 64) return;
    if (base.old.len != 0) try base.cases.partition(base.old[0].allocator);
    for (base.old) |s| {
        try s.argument_cases.partition(s.allocator);
        try s.result_cases.partition(s.allocator);
    }
    try entries(funcs, memories, base, use_prior);
    try returns(funcs, memories, base, use_prior);
}

// Remove functions with no incoming calls, then their successors.
// Only the residual graph can contain recursion. Residual leaves are
// harmless: every normal edge must justify the same postcondition.
fn returns(funcs: anytype, memories: anytype, base: anytype, use_prior: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    const degree = try temp.alloc(usize, funcs.len);
    @memset(degree, 0);
    for (funcs) |d| if (d.lowered) |body| {
        for (body.code.items) |ins| if (ins.op == 16) {
            degree[ins.arg] += 1;
        };
    };
    var queue: std.ArrayList(usize) = .empty;
    for (degree, 0..) |n, i| if (n == 0) try queue.append(temp, i);
    var at: usize = 0;
    while (at < queue.items.len) : (at += 1) {
        const body = funcs[queue.items[at]].lowered orelse continue;
        for (body.code.items) |ins| if (ins.op == 16) {
            degree[ins.arg] -= 1;
            if (degree[ins.arg] == 0) try queue.append(temp, ins.arg);
        };
    }
    // The peeled functions form a DAG. Once residual callees have a
    // stable summary, visit these exactly once in callee-first order.
    // Their entry floors and value partitions may have improved since
    // the original summary was computed.
    const acyclic = try temp.dupe(usize, queue.items);
    const cap = try temp.alloc(u32, memories.len);
    for (memories, cap) |m, *n| n.* = m.hi orelse 65536;
    var floors = Floors{
        .incoming = try temp.alloc([]u32, funcs.len),
        .outgoing = try temp.alloc([]u32, funcs.len),
        .schedule = try Schedule.init(temp, funcs, 0),
        .cases = .{},
    };
    queue.clearRetainingCapacity();
    for (base.old, 0..) |s, i| {
        floors.incoming[i] = s.incoming;
        const candidate = degree[i] != 0 and s.has_exit and funcs[i].lowered != null;
        floors.outgoing[i] = try temp.dupe(u32, if (candidate) cap else s.outgoing);
        if (candidate) try queue.append(temp, i);
    }
    // Induct on the height of a finite call tree, holding entry and
    // global invariants fixed. Imports and incomplete bodies are opaque.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (0..Schedule.max_rounds) |round| {
        floors.changed = false;
        var skipped = false;
        for (queue.items) |i| {
            if (!floors.schedule.take(i) and round + 1 != Schedule.max_rounds) {
                skipped = true;
                continue;
            }
            const d = funcs[i];
            _ = scratch.reset(.retain_capacity);
            var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
            var ctx = base;
            ctx.at = i;
            ctx.floors = &floors;
            try d.lowered.?.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
        }
        if (!floors.changed) {
            if (!skipped) break;
            @memset(floors.schedule.dirty, true);
        }
    } else return;
    var index = acyclic.len;
    while (index > 0) {
        index -= 1;
        const i = acyclic[index];
        const d = funcs[i];
        const body = d.lowered orelse continue;
        if (!base.old[i].has_exit) continue;
        @memcpy(floors.outgoing[i], cap);
        floors.observed_exit = false;
        _ = scratch.reset(.retain_capacity);
        var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
        var ctx = base;
        ctx.at = i;
        ctx.floors = &floors;
        try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
        if (!floors.observed_exit) @memcpy(floors.outgoing[i], base.old[i].outgoing);
    }
    for (base.old, floors.outgoing) |s, counts| for (s.outgoing, counts) |*n, low| {
        n.* = @max(n.*, low);
    };
}

fn propose(a: std.mem.Allocator, original: proof.PageCases, cap: []const u32, eligible: bool) !proof.PageCases {
    const result = try proof.PageCases.empty(a, original.rows.len);
    if (!eligible) return result;
    for (original.rows, result.rows) |from, *to| {
        for (from.items) |row| {
            var clone = row;
            clone.pages = try a.dupe(u32, if (from.items.len > 1) cap else row.pages);
            try to.append(a, clone);
        }
    }
    return result;
}

fn commit(original: proof.PageCases, candidate: proof.PageCases) void {
    for (original.rows, candidate.rows) |old, row| {
        if (row.items.len == 0) continue;
        for (old.items, row.items) |dst, src| for (dst.pages, src.pages) |*n, low| {
            n.* = @max(n.*, low);
        };
    }
}

fn entries(funcs: anytype, memories: anytype, base: anytype, use_prior: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const temp = arena.allocator();
    // A disconnected component has no evidence from a real caller.
    const seen = try temp.alloc(bool, funcs.len);
    var queue: std.ArrayList(usize) = .empty;
    for (base.old, 0..) |s, i| {
        seen[i] = s.external;
        if (seen[i]) try queue.append(temp, i);
    }
    var at: usize = 0;
    while (at < queue.items.len) : (at += 1) {
        const body = funcs[queue.items[at]].lowered orelse continue;
        for (body.code.items) |ins| if (ins.op == 16 and !seen[ins.arg]) {
            seen[ins.arg] = true;
            try queue.append(temp, ins.arg);
        };
    }
    const cap = try temp.alloc(u32, memories.len);
    for (memories, cap) |m, *n| n.* = m.lo;
    for (base.old) |s| for (s.outgoing, cap) |n, *high| {
        high.* = @max(high.*, n);
    };
    for (base.cases.rows) |row| for (row.items) |entry| for (entry.pages, cap) |n, *high| {
        high.* = @max(high.*, n);
    };
    var floors = Floors{
        .incoming = try temp.alloc([]u32, funcs.len),
        .cases = try proof.PageCases.empty(temp, base.cases.rows.len),
        .schedule = try Schedule.init(temp, funcs, base.cases.rows.len),
    };
    for (base.old, 0..) |s, i| {
        floors.incoming[i] = try temp.dupe(u32, if (s.external or !seen[i]) s.incoming else cap);
    }
    // Only the page vectors are provisional. Use the exact partitions
    // from the value pass, including its conservative overflow rows.
    const summaries = try temp.dupe(@TypeOf(base.old[0]), base.old);
    for (summaries, 0..) |*s, i| {
        const internal = seen[i] and funcs[i].lowered != null;
        s.argument_cases = try propose(temp, s.argument_cases, cap, internal and !s.external);
        s.result_cases = try propose(temp, s.result_cases, cap, internal and s.has_exit);
    }
    for (base.cases.rows, base.initial, 0..) |row, init, j| {
        for (row.items) |entry| {
            const seeded = entry.lo <= init.hi and entry.hi >= init.lo;
            // Preserve row identity even when a coalesced tail overlaps
            // an earlier interval or becomes identical to it.
            var clone = entry;
            clone.pages = try temp.dupe(u32, if (seeded) entry.pages else cap);
            try floors.cases.rows[j].append(temp, clone);
        }
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (0..Schedule.max_rounds) |round| {
        floors.changed = false;
        var skipped = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            if (!floors.schedule.take(i) and round + 1 != Schedule.max_rounds) {
                skipped = true;
                continue;
            }
            _ = scratch.reset(.retain_capacity);
            var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
            var ctx = base;
            ctx.at = i;
            ctx.floors = &floors;
            ctx.cases = floors.cases;
            ctx.old = summaries;
            try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
        };
        if (floors.changed) continue;
        if (skipped) {
            @memset(floors.schedule.dirty, true);
            continue;
        }
        for (base.old, floors.incoming) |s, counts| for (s.incoming, counts) |*n, low| {
            n.* = @max(n.*, low);
        };
        for (base.old, summaries) |old, candidate| {
            commit(old.argument_cases, candidate.argument_cases);
            commit(old.result_cases, candidate.result_cases);
        }
        commit(base.cases, floors.cases);
        return;
    }
}

test "a checked start survives a fresh page sample only in chronological order" {
    const Case = enum { same, distinct, reverse, wrap };
    for (std.enums.values(Case)) |kind| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var report = proof.Report{ .a = arena.allocator() };
        var p = try proof.State.init(&report, "window", 2, 2);
        p.pages = try report.a.dupe(u32, &.{ 0, 0 });
        p.ceilings = try report.a.dupe(u32, &.{ if (kind == .wrap) 65536 else 1024, 1024 });
        const start = try p.get(0);
        const size = try p.get(1);
        const shift = try p.literal(16);
        const first = try p.binary(116, try p.memorySize(0), shift);
        const saved = if (kind == .reverse) try p.binary(116, try p.memorySize(0), shift) else first;
        try p.assume(try p.binary(77, start, saved), true);
        const second = if (kind == .reverse) first else try p.binary(116, try p.memorySize(if (kind == .distinct) 1 else 0), shift);
        try p.assume(try p.binary(77, size, try p.binary(107, second, start)), true);
        const has_window = for (p.ranges.items) |r| {
            if (proof.State.same(r.base, start.expr) and proof.State.same(r.width, size.expr)) break true;
        } else false;
        try std.testing.expectEqual(kind == .same, has_window);
    }
}
