//! Lower symbolic state to one flat counterexample query per obligation.
//! Only this builder retains SSA identity pointers. The IR uses indexes.
const std = @import("std");
const proof = @import("proof.zig");
const Ir = @import("proof_ir.zig");
const smt = @import("proof_smt.zig");
const State = proof.State;
const Site = @import("proof_report.zig").Site;
const Value = proof.Value;
const Expr = proof.Expr;
const Formula = @This();
const max = std.math.maxInt(u32);
a: std.mem.Allocator,
ir: *Ir,
vars: [64]*const Expr = undefined,
n: usize = 0,
repeat: bool = false,
projected: u64 = 0,
scanned: usize = 0,
choices: usize = 0,
used_guards: [8]usize = undefined,
guard_count: usize = 0,

fn init(p: *State) Formula {
    p.report.scratch.reset();
    return .{ .a = p.report.a, .ir = &p.report.scratch };
}
// Keep symbolic division for interval refinement. For an unknown
// divisor the SMT backend abstracts the result as a bounded SSA word
// instead of expanding a full variable divider in every query.
fn abstractWord(e: *const Expr) bool {
    return e.op == 32 or ((e.op == 110 or e.op == 112) and e.b.?.op != 65);
}
fn shares(f: *const Formula, e: *const Expr) bool {
    if (abstractWord(e)) return std.mem.findScalar(*const Expr, f.vars[0..f.n], e) != null;
    if (Ir.Op.fromCode(e.op) == null) return false;
    return f.shares(e.a.?) or f.shares(e.b.?);
}
fn known(f: *const Formula, e: *const Expr) bool {
    if (e.op == 65) return true;
    if (abstractWord(e)) return f.shares(e);
    if (Ir.Op.fromCode(e.op) == null) return false;
    return f.known(e.a.?) and f.known(e.b.?);
}
fn lower(f: *Formula, e: *const Expr) !Ir.Ref {
    if (e.op == 65) return f.ir.add(f.a, .{ .literal = e.value });
    if (abstractWord(e)) {
        for (f.vars[0..f.n], 0..) |v, i| if (v == e) {
            f.repeat = true;
            return f.ir.add(f.a, .{ .variable = @intCast(i) });
        };
        if (f.n >= f.vars.len) return error.UnsupportedExpression;
        const id = f.n;
        f.vars[id] = e;
        f.n += 1;
        return f.ir.add(f.a, .{ .variable = @intCast(id) });
    }
    const op = Ir.Op.fromCode(e.op) orelse return error.UnsupportedExpression;
    const left = try f.lower(e.a.?);
    const right = try f.lower(e.b.?);
    return f.ir.add(f.a, .{ .binary = .{ .op = op, .lhs = left, .rhs = right } });
}
fn assume(f: *Formula, c: Ir.Clause) !void {
    try f.ir.assume(f.a, c);
}
fn guards(f: *Formula, p: *State) !void {
    // Missing definitions leave the symbol unconstrained.
    while (f.scanned < f.n and f.choices < 6) {
        const i = f.scanned;
        f.scanned += 1;
        const c = f.vars[i].choice orelse continue;
        const condition = try f.lower(c.condition);
        const yes = try f.lower(c.yes.expr.?);
        const no = try f.lower(c.no.expr.?);
        try f.assume(.{ .choice = .{ .id = @intCast(i), .condition = condition, .yes = yes, .no = no } });
        f.choices += 1;
    }
    var i = p.guards.items.len;
    while (i > 0 and f.guard_count < f.used_guards.len) {
        i -= 1;
        if (std.mem.findScalar(usize, f.used_guards[0..f.guard_count], i) != null) continue;
        const g = p.guards.items[i];
        if (g.induction_bound or !f.shares(g.expr)) continue;
        try f.assume(.{ .guard = .{ .condition = try f.lower(g.expr), .taken = g.taken } });
        f.used_guards[f.guard_count] = i;
        f.guard_count += 1;
    }
}
pub fn checkExtent(p: *State, mem: u32, base: Value, offset: u32, width: *const Expr) !?usize {
    var chain = base.displacement;
    const extent = base.liveExtent(p, mem) orelse return null;

    var f = init(p);
    var steps: [6]Ir.Ref = undefined;
    var count: usize = 0;
    while (chain) |d| {
        if (count == steps.len) return error.UnsupportedExpression;
        steps[count] = try f.lower(d.delta);
        count += 1;
        chain = d.previous;
    }
    const n = try f.lower(width);
    f.ir.goal = .{ .extent = .{ .steps = steps, .count = count, .offset = offset, .width = n, .length = try f.lower(extent) } };
    return f.finish(p);
}

// Project the already selected SSA variables onto their source tuples.
// Keep every row, including the summary row for overflow callers. A
// budget limit can omit an entire group but never just one caller.
fn alternatives(f: *Formula, p: *State, mem: u32, capacity: u64) !void {
    var budget: usize = 96;
    for (f.vars[0..f.n], 0..) |v, i| {
        const tag = v.tagged orelse continue;
        for (f.vars[0..i]) |prev| {
            if (prev.tagged == tag) break;
        } else {
            var columns: [64]struct { id: Ir.Variable, slot: usize } = undefined;
            var n: usize = 0;
            for (f.vars[i..f.n], i..) |x, j| {
                if (x.tagged != tag) continue;
                const slot = std.mem.findScalar(*const Expr, tag.symbols, x) orelse continue;
                columns[n] = .{ .id = @intCast(j), .slot = slot };
                n += 1;
            }
            if (n == 0) continue;
            const mask = p.feasible(tag);
            const feasible: usize = @popCount(mask);
            if (feasible == 0 or feasible * n > budget) continue;
            var varied: u64 = 0;
            var physical = false;
            for (tag.rows, 0..) |row, ri| {
                if (mask & (@as(u16, 1) << @intCast(ri)) == 0) continue;
                if (Ir.page_bytes * row.pages[mem] > capacity) physical = true;
                for (columns[0..n], 0..) |col, k| {
                    const x = f.vars[col.id];
                    const value = row.slots[col.slot].value;
                    if (value.lo > x.lo or value.hi < x.hi or value.zeros() > x.zeros)
                        varied |= @as(u64, 1) << @intCast(k);
                    if (row.slots[col.slot].region) |span| if (span.memory == mem and
                        std.mem.findScalar(*const Expr, f.vars[0..f.n], tag.symbols[span.width]) != null)
                    {
                        physical = true;
                    };
                    if (value.span) |s| if (s.memory == mem and s.bytes + value.hi > capacity) {
                        physical = true;
                    };
                }
            }
            // An independent scalar interval already has its own clause.
            if (!physical and @popCount(varied) < 2) continue;
            const rows = try f.a.alloc(Ir.Row, feasible);
            const fields = try f.a.alloc(Ir.Field, n * rows.len);
            var count: usize = 0;
            for (tag.rows, 0..) |row, ri| {
                if (mask & (@as(u16, 1) << @intCast(ri)) == 0) continue;
                const slice = fields[count * n ..][0..n];
                for (columns[0..n], slice) |col, *field| {
                    const value = row.slots[col.slot].value;
                    field.* = .{ .id = col.id, .lo = value.lo, .hi = value.hi, .zeros = value.zeros() };
                    if (row.slots[col.slot].region) |span| {
                        if (span.memory == mem) {
                            const sibling = tag.symbols[span.width];
                            if (std.mem.findScalar(*const Expr, f.vars[0..f.n], sibling)) |id| field.width = @intCast(id);
                        }
                    }
                    if (value.span) |s| if (s.memory == mem and s.bytes <= 1 << 32) {
                        field.room = s.bytes;
                    };
                }
                for (rows[0..count]) |*prev| {
                    for (prev.fields, slice) |a, b| {
                        if (!std.meta.eql(a, b)) break;
                    } else {
                        prev.pages = @min(prev.pages, row.pages[mem]);
                        break;
                    }
                } else {
                    rows[count] = .{ .fields = slice, .pages = row.pages[mem] };
                    count += 1;
                }
            }
            if (count == 0 or (count == 1 and !physical)) continue;
            budget -= fields.len;
            try f.assume(.{ .alternatives = rows[0..count] });
            for (columns[0..n], 0..) |col, k| {
                if (varied & (@as(u64, 1) << @intCast(k)) != 0)
                    f.projected |= @as(u64, 1) << @intCast(col.id);
            }
            f.repeat = true;
        }
    }
}

// Cases need not be sorted and can overlap after the overflow row
// coalesces. Check for gaps in the hull without enumerating its values.
// This decides only whether to emit a clause. All rows are retained.
fn hasGap(cases: anytype, lo: u32, hi: u32) bool {
    var next: u64 = lo;
    while (next <= hi) {
        var end = next;
        for (cases) |row| {
            if (row.lo <= next) end = @max(end, @as(u64, row.hi) + 1);
        }
        if (end == next) return true;
        next = end;
    }
    return false;
}

// Value ranges observed at different stores or exits imply different
// page minima. Each alternative is a whole row, never an independent
// lower bound on the capacity of every invocation.
fn pageCases(f: *Formula, p: *State, mem: u32, capacity: u64) !void {
    if (mem >= 64) return;
    var budget: usize = 32;
    for (f.vars[0..f.n], 0..) |v, i| {
        const cases = p.cases.alternatives(v);
        if (cases.len < 2 or cases.len > budget) continue;
        var stronger = false;
        var unrestricted = false;
        for (cases) |row| {
            if (mem >= row.pages.len) {
                unrestricted = true;
                break;
            }
            if (Ir.page_bytes * row.pages[mem] > capacity) {
                stronger = true;
            } else if (row.lo <= v.lo and row.hi >= v.hi) {
                unrestricted = true;
                break;
            }
        }
        // Avoid duplicating scalar projections of a correlated tuple.
        const covered = f.projected & (@as(u64, 1) << @intCast(i)) != 0;
        if (unrestricted or (!stronger and (covered or !hasGap(cases, v.lo, v.hi)))) continue;
        const rows = try f.a.alloc(Ir.Row, cases.len);
        const fields = try f.a.alloc(Ir.Field, cases.len);
        for (cases, rows, 0..) |row, *out, j| {
            fields[j] = .{ .id = @intCast(i), .lo = row.lo, .hi = row.hi, .zeros = 0 };
            out.* = .{ .fields = fields[j..][0..1], .pages = row.pages[mem] };
        }
        try f.assume(.{ .alternatives = rows });
        f.repeat = true;
        budget -= rows.len;
    }
}

// A pointer's guaranteed span may be lost by address arithmetic even
// though the original SSA operand is still part of the query.
fn collectRoom(f: *Formula, mem: u32, rooms: *[64]u64, value: Value) void {
    const span = value.span orelse return;
    if (span.memory != mem or span.bytes == 0) return;
    const id = value.expr orelse return;
    const k = std.mem.findScalar(*const Expr, f.vars[0..f.n], id) orelse return;
    rooms[k] = @max(rooms[k], span.bytes);
}
fn spans(f: *Formula, p: *State, mem: u32, capacity: u64, ceiling: u64) !void {
    var rooms: [64]u64 = @splat(0);
    for (p.params) |value| f.collectRoom(mem, &rooms, value);
    for (p.locals) |value| f.collectRoom(mem, &rooms, value);
    var globals = p.globals.valueIterator();
    while (globals.next()) |value| f.collectRoom(mem, &rooms, value.*);
    for (p.cells.items) |cell| f.collectRoom(mem, &rooms, cell.value);
    for (f.vars[0..f.n], 0..) |id, k| {
        const bytes = rooms[k];
        if (bytes == 0 or bytes > ceiling or bytes + id.hi <= capacity) continue;
        for (p.facts.items) |fact| {
            if (!fact.implied and fact.mem == mem and fact.base == id and fact.finish >= bytes) break;
        } else {
            try f.assume(.{ .completed = .{ .base = try f.lower(id), .width = .{ .fixed = bytes }, .ceiling = ceiling } });
        }
    }
}

pub fn memory(p: *State, site: *Site, base: *const Expr, offset: u32, width: *const Expr, capacity: u64) !?usize {
    var f = init(p);
    const start = try f.lower(base);
    f.ir.goal = .{ .memory = .{ .base = start, .offset = offset, .width = try f.lower(width), .capacity = capacity } };
    try f.guards(p);
    for (p.conditional.items) |c| {
        if (c.memory != site.memory or Ir.page_bytes * @max(c.yes, c.no) <= capacity or !f.shares(c.condition)) continue;
        try f.assume(.{ .conditional = .{ .condition = try f.lower(c.condition), .yes = c.yes, .no = c.no } });
    }
    const ceiling = Ir.page_bytes * p.ceilings[site.memory];
    var used: usize = 0;
    var i = p.ranges.items.len;
    while (i > 0 and used < 4) {
        i -= 1;
        const fact = p.ranges.items[i];
        if (fact.mem != site.memory or (!f.shares(fact.base) and !f.shares(fact.width))) continue;
        const b = try f.lower(fact.base);
        try f.assume(.{ .completed = .{ .base = b, .width = .{ .word = try f.lower(fact.width) }, .ceiling = ceiling } });
        used += 1;
    }
    i = p.facts.items.len;
    while (i > 0 and used < 6) {
        i -= 1;
        const fact = p.facts.items[i];
        if (fact.implied or fact.mem != site.memory or fact.base == null or !f.shares(fact.base.?)) continue;
        try f.assume(.{ .completed = .{ .base = try f.lower(fact.base.?), .width = .{ .fixed = fact.finish }, .ceiling = ceiling } });
        site.prior_access = true;
        used += 1;
    }
    try f.alternatives(p, site.memory, capacity);
    try f.pageCases(p, site.memory, capacity);
    try f.spans(p, site.memory, capacity, ceiling);
    for (f.vars[0..f.n], 0..) |v, k| if (v.page_memory == site.memory) {
        try f.assume(.{ .pages = @intCast(k) });
        f.repeat = true;
    };
    const index = try f.finish(p);
    if (index == null) site.query_skip = if (f.repeat) .query_limit else .no_relation;
    return index;
}
test "loop bounds supplement path guards without introducing unrelated SSA inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try State.init(&report, "projection", 12, 12);
    const index = try p.get(0);
    const stop = try p.get(1);
    const start = try p.get(2);
    const check = try p.binary(73, index, stop);
    try p.guards.append(report.a, .{ .expr = check.expr.?, .taken = true });
    for (2..12) |slot| {
        const floor = try p.binary(77, try p.get(@intCast(slot)), index);
        try p.guards.append(report.a, .{ .expr = floor.expr.?, .taken = true, .induction_bound = true });
    }
    const offset = try p.binary(107, index, start);
    try std.testing.expect(try segment(&p, offset, try p.literal(1), 1024) != null);
    const clauses = report.scratch.clauses.items;
    try std.testing.expectEqual(2, clauses.len);
    try std.testing.expect(clauses[0] == .guard and clauses[1] == .guard);
}

test "a stored span constrains only its original SSA operand and memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator(), .use_prior = false };
    var p = try State.init(&report, "span", 2, 2);
    p.pages = try report.a.dupe(u32, &.{ 1, 1 });
    p.ceilings = try report.a.dupe(u32, &.{ 4, 4 });
    p.locals[0].span = .{ .memory = 0, .bytes = 64 };
    const base = try p.get(0);
    const delta = try p.get(1);
    const address = try p.binary(106, base, delta);
    const width = try p.literal(1);
    try p.access(.{ .instruction = "i32.load8_u", .kind = .scalar, .memory = 0, .initial_pages = 1, .base = address, .offset = 0, .width = width });
    try p.access(.{ .instruction = "i32.load8_u", .kind = .scalar, .memory = 1, .initial_pages = 1, .base = address, .offset = 0, .width = width });
    p.locals[0] = try p.symbolic(.{ .span = .{ .memory = 0, .bytes = 64 } });
    try p.access(.{ .instruction = "i32.load8_u", .kind = .scalar, .memory = 0, .initial_pages = 1, .base = address, .offset = 0, .width = width });
    try std.testing.expect(report.sites.items[0].query != null);
    try std.testing.expect(report.sites.items[1].query_skip == .no_relation);
    try std.testing.expect(report.sites.items[2].query_skip == .no_relation);
}

pub fn segment(p: *State, src: Value, len: Value, available: u32) !?usize {
    const offset = src.expr orelse return null;
    const width = len.expr orelse return null;
    var f = init(p);
    const start = try f.lower(offset);
    f.ir.goal = .{ .segment = .{ .start = start, .width = try f.lower(width), .available = available } };
    return f.finish(p);
}
fn finish(f: *Formula, p: *State) !?usize {
    const r = p.report;
    try f.guards(p);
    // Induction can introduce a bound for every cursor. Do not let
    // these displace the guards selecting this path or pull unrelated
    // loop inputs into the query. Project them onto the final variables.
    for (p.guards.items) |g| {
        if (!g.induction_bound or !f.known(g.expr)) continue;
        try f.assume(.{ .guard = .{ .condition = try f.lower(g.expr), .taken = g.taken } });
    }
    if (!f.repeat) return null;
    for (f.vars[0..f.n], 0..) |v, k| {
        const local = p.bounds(v);
        const lo = @max(v.lo, local.lo);
        const hi = @min(v.hi, local.hi);
        const zeros = @max(v.zeros, local.zeros());
        if (lo != 0 or hi != max or zeros != 0)
            try f.assume(.{ .bounds = .{ .id = @intCast(k), .lo = lo, .hi = hi, .zeros = zeros } });
    }
    const text = try smt.render(r.a, f.ir);
    if (r.queries.getIndex(text)) |idx| return idx;
    if (r.queries.count() >= proof.query_limit) return null;
    return (try r.queries.getOrPut(r.a, text)).index;
}
