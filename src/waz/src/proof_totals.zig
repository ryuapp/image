//! Physical capacity for a sum of private words. A pair discovered by
//! subtraction suggests a third word written alongside it. Validate
//! every write, including writes from otherwise unrelated functions.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const State = proof.State;
const Expr = proof.Expr;
const Inst = @import("stack_ir.zig").Inst;
const same = State.same;
const page = @import("proof_ir.zig").page_bytes;
const Total = @This();

slots: [3]u32,
room: []u64,
maximum: u64,
entry: [3]Value = undefined,
pending: ?*const Expr = null,

fn index(t: Total, id: u32) ?usize {
    return std.mem.indexOfScalar(u32, &t.slots, id);
}

fn invalidate(t: *Total) void {
    @memset(t.room, 0);
    t.maximum = std.math.maxInt(u64);
}

fn le(p: *State, a: *const Expr, b: *const Expr) bool {
    if (State.atMost(a, b) or p.bounds(a).hi <= p.bounds(b).lo) return true;
    for (p.guards.items) |g| {
        const order = g.unsigned() orelse continue;
        if (same(a, order.left) and same(b, order.right)) return true;
    }
    return false;
}

// Upper bound on the increase to a single term. Masking the result
// and unsigned overflow of the addition can only reduce it.
fn increase(old: Value, new: Value) ?*const Expr {
    var e = new.expr orelse return null;
    if (e.op == 113) e = if (e.a.?.op == 65) e.b.? else e.a.?;
    if (e.op != 106) return null;
    if (same(e.a, old.expr)) return e.b;
    if (same(e.b, old.expr)) return e.a;
    return null;
}

// A partial update is invisible to bulk operations only until the
// next straight-line write. Even a possible trap ends that window.
fn consecutive(t: Total, tail: []const Inst, current: u32) bool {
    for (tail) |ins| switch (ins.op) {
        1, 32, 35, 65, 106, 107, 113 => continue,
        36 => return ins.arg != current and t.index(ins.arg) != null,
        else => return false,
    };
    return false;
}

pub fn enter(t: *Total, p: *State, globals: []const Value) !void {
    for (t.slots, 0..) |id, i| t.entry[i] = try p.readGlobal(id, globals[id]);
}

pub fn store(t: *Total, p: *State, id: u32, value: Value, tail: []const Inst, globals: []const Value) !void {
    const k = t.index(id) orelse return;
    const old = try p.readGlobal(id, globals[id]);
    const e = value.expr;
    const debit = if (e != null and e.?.op == 107 and le(p, e.?.b.?, e.?.a.?)) e else null;
    if (t.pending) |delta| {
        t.pending = null;
        if (debit) |sub| if (same(sub.a, old.expr) and le(p, delta, sub.b.?)) return;
        return t.invalidate();
    }
    if (value.hi == 0 or (e != null and le(p, e.?, old.expr.?))) return;
    if (debit) |sub| if (same(sub.a, old.expr)) return;
    var words: [3]Value = undefined;
    for (t.slots, 0..) |slot, i| words[i] = if (i == k) value else try p.readGlobal(slot, globals[slot]);
    if (increase(old, value)) |delta| {
        // A debit before the credit is already safe at the intermediate
        // point. Match all three terms against the same entry snapshot.
        for (words, 0..) |other, i| {
            if (i == k) continue;
            const j = 3 - i - k;
            if (other.hi != 0) {
                if (le(p, words[j].expr orelse continue, t.entry[j].expr orelse continue) and
                    @import("proof_balance.zig").pairedDebit(p, other, t.entry[i].expr orelse continue, old.expr orelse continue, t.entry[k].expr orelse continue, delta)) return;
                continue;
            }
            if (le(p, delta, t.entry[i].expr.?) and le(p, old.expr.?, t.entry[k].expr.?) and
                le(p, words[j].expr.?, t.entry[j].expr.?)) return;
        }
        if (t.consecutive(tail, id)) {
            t.pending = delta;
            return;
        }
    }
    // x + (n - x) = n, provided the subtraction did not borrow.
    if (debit) |sub| for (words, 0..) |other, i| {
        if (i == k or !same(other.expr, sub.b)) continue;
        words[k] = p.bounds(sub.a.?);
        words[k].expr = sub.a;
        words[i] = .{ .hi = 0 };
        break;
    };
    var sum: Value = .{ .hi = 0 };
    for (words) |word| {
        if (word.hi == 0) continue;
        if (word.hi > std.math.maxInt(u32) - sum.hi) return t.invalidate();
        sum = if (sum.hi == 0) word else try p.binary(106, sum, word);
    }
    sum = p.atExit(sum);
    t.maximum = @max(t.maximum, sum.hi);
    for (t.room, p.pages, 0..) |*room, count, mem| {
        var slack = (page * count + 1) -| sum.hi;
        if (sum.span) |s| if (s.memory == mem) {
            slack = @max(slack, s.bytes + 1);
        };
        room.* = @min(room.*, slack);
    }
}

pub fn infer(funcs: anytype, memories: anytype, base: anytype, report: *proof.Report) ![]const Total {
    var list: std.ArrayList(Total) = .empty;
    for (base.balances) |pair| {
        if (pair.bound == std.math.maxInt(u32)) continue;
        for (funcs) |d| if (d.lowered) |body| {
            const code = body.code.items;
            for (code) |ins| {
                if (ins.op == 36 and (ins.arg == pair.slots[0] or ins.arg == pair.slots[1])) break;
            } else continue;
            for (code) |ins| {
                if (ins.op != 36 or list.items.len >= 32) continue;
                if (ins.arg == pair.slots[0] or ins.arg == pair.slots[1]) continue;
                const init = base.initial[ins.arg];
                if (init.lo != init.hi) continue;
                var slots = [3]u32{ pair.slots[0], pair.slots[1], ins.arg };
                std.mem.sort(u32, &slots, {}, std.sort.asc(u32));
                for (list.items) |prior| {
                    if (std.meta.eql(prior.slots, slots)) break;
                } else {
                    var start: u64 = 0;
                    for (slots) |id| start += base.initial[id].hi;
                    const room = try report.a.alloc(u64, memories.len);
                    for (room, memories) |*n, m| n.* = if (start == 0) 1 << 32 else (page * m.lo + 1) -| start;
                    try list.append(report.a, .{ .slots = slots, .room = room, .maximum = start });
                }
            }
        };
    }
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var count: usize = 0;
    for (list.items) |*t| {
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            for (body.code.items) |ins| {
                if (ins.op == 36 and t.index(ins.arg) != null) break;
            } else continue;
            _ = scratch.reset(.retain_capacity);
            var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = report.use_prior };
            var ctx = base;
            ctx.total_check = t;
            ctx.at = i;
            try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
            if (t.pending != null) {
                t.invalidate();
                t.pending = null;
            }
            if (t.maximum == std.math.maxInt(u64)) break;
        };
        if (t.maximum == std.math.maxInt(u64)) continue;
        t.entry = undefined;
        list.items[count] = t.*;
        count += 1;
    }
    return list.items[0..count];
}

fn match(t: Total, p: *State, e: *const Expr, used: *[3]bool, fixed: *u64) bool {
    if (e.op == 65) {
        fixed.* += e.value;
        return true;
    }
    if (e.op == 106) return t.match(p, e.a.?, used, fixed) and t.match(p, e.b.?, used, fixed);
    // Spend each term at most once. Unsigned minima and edge checks
    // can justify smaller operands. A stale global index alone cannot.
    for (t.slots, 0..) |id, i| {
        if (used[i]) continue;
        const current = (p.globals.get(id) orelse continue).expr orelse continue;
        if (!le(p, e, current)) continue;
        used[i] = true;
        return true;
    }
    return false;
}

// A subset of a nonnegative sum is bounded by the same total. Share
// the single-use matching rule with ordinary bulk endpoint checks.
pub fn upper(p: *State, terms: []const *const Expr) ?u64 {
    var best: ?u64 = null;
    for (p.totals) |t| {
        if (t.maximum >= (best orelse std.math.maxInt(u64))) continue;
        var used = [_]bool{ false, false, false };
        var fixed: u64 = 0;
        for (terms) |term| {
            if (!t.match(p, term, &used, &fixed)) break;
        } else best = @min(best orelse std.math.maxInt(u64), t.maximum +| fixed);
    }
    return best;
}

fn displacement(t: Total, p: *State, base: Value, length: Value) ?u64 {
    var used = [_]bool{ false, false, false };
    var fixed: u64 = 0;
    if (!t.match(p, base.expr orelse return null, &used, &fixed) or
        !t.match(p, length.expr orelse return null, &used, &fixed)) return null;
    return fixed;
}

// An invariant on a mathematical sum also bounds any subset of its
// nonnegative terms. This remains useful when an allocated page has
// trailing padding or a memory has no known minimum capacity.
pub fn endBound(p: *State, base: Value, length: Value, prior: ?u64) ?u64 {
    const high = @as(u64, base.hi) + length.hi;
    var best = prior orelse high;
    for (p.totals) |t| {
        if (t.maximum >= best) continue;
        const fixed = t.displacement(p, base, length) orelse continue;
        const end = t.maximum +| fixed;
        if (end >= @as(u64, base.lo) + length.lo) best = @min(best, end);
    }
    return if (best < high) best else prior;
}

pub fn covers(p: *State, mem: u32, base: Value, length: Value) bool {
    for (p.totals) |t| {
        if (t.room[mem] == 0) continue;
        const fixed = t.displacement(p, base, length) orelse continue;
        if (fixed >= t.room[mem]) continue;
        // If the sum is zero, even the fixed part must fit.
        if (length.lo > fixed or base.lo > fixed or fixed <= page * p.pages[mem]) return true;
    }
    return false;
}
