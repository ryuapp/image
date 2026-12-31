//! Infer bounds at a loop header with a single backedge.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const Inst = @import("stack_ir.zig").Inst;
const umax = std.math.maxInt(u32);
pub fn shape(code: []const Inst, ops: []const u16) bool {
    if (code.len != ops.len) return false;
    for (code, ops) |ins, op| if (ins.op != op) return false;
    return true;
}
pub fn literal(i: Inst) bool {
    return i.op == 65 or (i.op == 35 and i.aux == 1);
}
pub fn writtenLocal(ins: Inst, slot: u32) bool {
    return (ins.op == 33 or ins.op == 34) and ins.arg == slot;
}
pub fn invariantValue(p: *proof.State, body: []const Inst, ins: Inst) ?Value {
    if (literal(ins)) return .{ .lo = ins.arg, .hi = ins.arg };
    if (ins.op != 32) return null;
    for (body) |x| if (writtenLocal(x, ins.arg)) return null;
    return p.locals[ins.arg];
}

// For a single backedge guarded by i + k <= limit, induction can
// establish a relational invariant even when limit varies between calls.
// The entry edge must satisfy it too. Check the update and lookahead for
// wrap independently of the comparison (which uses wrapping arithmetic).
pub const Window = struct {
    index: u32,
    width: u32,
    bound: Inst,
    pub fn infer(p: *proof.State, saved: []Value, body: []const Inst) ?Window {
        if (body.len < 6) return null;
        const tail = body[body.len - 6 ..];
        if (tail[0].op != 32 or !literal(tail[1]) or tail[2].op != 106 or
            tail[4].op != 77 or tail[5].op != 13 or tail[5].arg != 0) return null;
        const index = tail[0].arg;
        const width = tail[1].arg;
        const limit = invariantValue(p, body, tail[3]) orelse return null;
        const first = p.locals[index];
        if (width == 0 or @as(u64, first.hi) + width > limit.lo) return null;
        var stride: ?Value = null;
        for (body, 0..) |ins, k| {
            if (ins.op == 3) return null;
            if (!writtenLocal(ins, index)) continue;
            if (stride != null or k < 3 or body[k - 3].op != 32 or body[k - 3].arg != index or body[k - 1].op != 106) return null;
            stride = invariantValue(p, body, body[k - 2]) orelse return null;
        }
        const step = stride orelse return null;
        if (limit.hi > umax - step.hi) return null;
        saved[index] = .{ .lo = first.lo, .hi = limit.hi - width, .alignment = @min(first.zeros(), step.zeros()) };
        return .{ .index = index, .width = width, .bound = tail[3] };
    }
    pub fn apply(w: Window, p: *proof.State) !void {
        const limit = if (literal(w.bound)) try p.literal(w.bound.arg) else try p.get(w.bound.arg);
        const end = try p.binary(106, try p.get(w.index), try p.literal(w.width));
        try p.assume(try p.binary(77, end, limit), true);
    }
};

// Consume exactly one invariant expression backwards from the flat
// instruction stream. Only pure, single-result operators with both inputs
// present are eligible. No control edge may enter the consumed suffix.
const Cursor = struct {
    body: []const Inst,
    pos: usize,
    movement: bool = false,

    fn pop(c: *Cursor, op: u16) ?Inst {
        if (c.pos == 0 or c.body[c.pos - 1].op != op) return null;
        c.pos -= 1;
        return c.body[c.pos];
    }

    // A variable increment only needs a bound per execution. Never
    // substitute this for a stable loop limit or an induction variable.
    // Consume all operand producers without crossing a control boundary.
    fn boundedResult(c: *Cursor, p: *proof.State, ins: Inst) ?Value {
        const result: Value = switch (ins.op) {
            16 => blk: {
                if (ins.arg >= p.summaries.len) return null;
                const summary = &p.summaries[ins.arg];
                if (!summary.has_exit or summary.results.len != 1) return null;
                const v = summary.results[0].value;
                break :blk .{ .lo = v.lo, .hi = v.hi, .alignment = v.zeros() };
            },
            45 => .{ .hi = 255 },
            47 => .{ .hi = 65535 },
            else => return null,
        };
        var need: usize = ins.take;
        while (need != 0) {
            if (c.pos == 0) return null;
            c.pos -= 1;
            const producer = c.body[c.pos];
            if (producer.op < 16 or producer.give != 1) return null;
            need = need - 1 + producer.take;
        }
        return result;
    }

    fn assigned(c: *Cursor, p: *proof.State, slot: u32) ?Value {
        var writer: ?usize = null;
        var depth: usize = 0;
        for (c.body, 0..) |ins, i| {
            if (writtenLocal(ins, slot)) {
                if (i == 0 or i >= c.pos or depth != 0 or writer != null) return null;
                writer = i;
            }
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                11 => depth -|= 1,
                else => {},
            }
        }
        const last = (writer orelse return null) - 1;
        var source = Cursor{ .body = c.body, .pos = last };
        return source.boundedResult(p, c.body[last]);
    }

    fn expression(c: *Cursor, p: *proof.State, depth: usize) !?Value {
        if (depth == 0 or c.pos == 0) return null;
        c.pos -= 1;
        const ins = c.body[c.pos];
        switch (ins.op) {
            106...108, 110, 112...118 => {
                const rhs = try c.expression(p, depth - 1) orelse return null;
                const lhs = try c.expression(p, depth - 1) orelse return null;
                return try p.binary(ins.op, lhs, rhs);
            },
            else => {
                if (invariantValue(p, c.body, ins)) |v| return v;
                if (!c.movement) return null;
                if (ins.op == 32) return c.assigned(p, ins.arg);
                return c.boundedResult(p, ins);
            },
        }
    }

    // A final read may be separated from its definition by arbitrary
    // instructions. A unique write at depth zero dominates that read:
    // branches can only reach block ends, exit, or take the backedge.
    // A write nested inside a block might be skipped.
    fn counter(c: *Cursor) ?u32 {
        if (c.pop(34)) |set| return set.arg;
        const slot = (c.pop(32) orelse return null).arg;
        var depth: usize = 0;
        var writer: ?usize = null;
        for (c.body[0..c.pos], 0..) |ins, i| {
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                11 => depth -= 1,
                else => {},
            }
            if (writtenLocal(ins, slot)) {
                if (depth != 0 or writer != null) return null;
                writer = i;
            }
        }
        c.pos = writer orelse return null;
        return slot;
    }

    fn increment(c: *Cursor, p: *proof.State, slot: u32) !?Value {
        return c.change(p, slot, 106);
    }

    fn change(c: *Cursor, p: *proof.State, slot: u32, op: u16) !?Value {
        _ = c.pop(op) orelse return null;
        const step = try c.expression(p, 8) orelse return null;
        const source = c.pop(32) orelse return null;
        return if (source.arg == slot) step else null;
    }
};

// Bound completed iterations at the header. Other counters may execute
// at most once per iteration. Reject nested loops and multiple writers.
// The offset represents an arbitrary visit to the header. Secondary
// updates may be skipped on individual paths, so each gets a fresh
// symbol. The original base remains available for capacity and lifetime
// checks even if its unsigned interval crosses zero after addition.
fn advanced(p: *proof.State, init: Value, step: Value, trips: u32) !Value {
    const total = @as(u64, trips) * step.hi;
    const delta = Value{ .hi = @intCast(@min(umax, total)), .alignment = step.zeros() };
    if (total == 0) return init;
    if (total > umax) return .{ .alignment = @min(init.zeros(), step.zeros()) };
    // A constant start already has an exact interval translation.
    // Duplicating it in the syntax tree only consumes expression budget.
    const symbolic_base = init.lo != init.hi and init.expr != null;
    // The call summary also needs the initial parameter to name writes
    // through an advancing pointer. Its displacement is iteration-local.
    const formal = for (p.params) |arg| {
        if (proof.State.same(init.expr, arg.expr)) break true;
    } else false;
    const retain = if (p.report.collecting) symbolic_base and formal else symbolic_base or init.borrow != null or init.displacement != null;
    const offset = if (retain) try p.symbolic(delta) else delta;
    return p.binary(106, init, offset);
}

// An endpoint computed as base + distance is reached after exactly
// distance / step increments modulo 2^32. An unsigned < test can exit
// sooner, but neither < nor != can continue at equality.
fn endpointDistance(first: Value, limit: Value, step: Value) ?Value {
    if (step.lo != step.hi or step.lo == 0) return null;
    const end = limit.expr orelse return null;
    if (end.op != 106) return null;
    const e = if (proof.State.same(end.a, first.expr)) end.b.? else if (proof.State.same(end.b, first.expr)) end.a.? else return null;
    const d = if (e.op == 65) Value{ .lo = e.value, .hi = e.value, .expr = e } else Value{ .lo = e.lo, .hi = e.hi, .alignment = e.zeros, .expr = e };
    _ = distanceVisits(d, step.lo) orelse return null;
    return d;
}

fn distanceVisits(d: Value, step: u32) ?u64 {
    if (d.lo == 0 or step == 0 or d.hi < step) return null;
    if (d.lo == d.hi) {
        if (d.lo % step != 0) return null;
    } else if (!std.math.isPowerOfTwo(step) or @ctz(step) > d.zeros()) return null;
    return d.hi / step;
}

// A bound on (end - start) can be much tighter than bounds on either
// endpoint. In the memory32 ring a constant step reaches equality only
// when the positive distance is known to be a multiple of the step.
// A continuing unsigned-less-than edge can terminate earlier.
fn measuredDistance(p: *proof.State, start: Value, end: Value, step: Value) !?Value {
    if (step.lo == 0 or step.lo != step.hi) return null;
    var d = p.atExit(try p.binary(107, end, start));
    // The relative lattice may prove divisibility by non-power-of-two
    // strides even when the endpoints themselves are not aligned.
    if (start.expr != null and end.expr != null) {
        if (@import("proof_affine.zig").indices(p, end.expr.?, start.expr.?, 0)) |set| {
            d.intersect(set.first, set.last);
            if (d.lo != 0 and d.hi >= step.lo and set.first % step.lo == 0 and
                (set.first == set.last or set.step % step.lo == 0)) return d;
        }
    }
    // Even when identities are unavailable, the entire distance interval
    // must be covered. Its minimum cannot bound a variable number of laps.
    _ = distanceVisits(d, step.lo) orelse return null;
    return d;
}

// When the loop tests remaining work before consuming it, the same
// iteration number determines the counter and every unconditional
// stride. A conditional write must not acquire this identity.
const Countdown = struct {
    slot: u32,
    step: u32,
    trips: u32,
    middle: []const Inst,

    fn match(p: *proof.State, body: []const Inst) ?Countdown {
        if (body.len < 8 or body.len > 2048 or body[0].op != 32) return null;
        const slot = body[0].arg;
        const first = p.locals[slot];
        const guarded = body[1].op == 4;
        const end = body.len - @as(usize, @intFromBool(guarded));
        if (guarded and body[end].op != 11) return null;
        const tail = body[end - 5 .. end];
        if (!shape(tail, &.{ 32, 65, 107, 33, 12 }) or tail[0].arg != slot or
            tail[3].arg != slot or tail[4].arg != @as(u32, @intFromBool(guarded))) return null;
        const step = tail[1].arg;
        if (step == 0) return null;
        var guard: u32 = 1;
        var start: usize = 2;
        if (!guarded and body[1].op == 69 and body[2].op == 13 and body[2].arg != 0) {
            start = 3;
        } else if (!guarded) {
            if (end < 9 or body[1].op != 65 or body[3].op != 13 or body[3].arg == 0) return null;
            const limit = body[1].arg;
            guard = switch (body[2].op) {
                73 => limit,
                77 => if (limit == umax) return null else limit + 1,
                70 => if (step == 1 and limit != umax and first.lo >= limit) limit + 1 else return null,
                else => return null,
            };
            start = 4;
        }
        // A nonzero test also excludes underflow for a counter that
        // starts at a multiple of the decrement and stays aligned.
        if (guard < step) {
            if (guard == 0) return null;
            if (first.lo == first.hi) {
                if (first.lo % step != 0) return null;
            } else if (!std.math.isPowerOfTwo(step) or first.zeros() < @ctz(step)) return null;
            guard = step;
        }
        const middle = body[start .. end - 5];
        var depth: usize = 0;
        for (middle) |ins| {
            if (writtenLocal(ins, slot)) return null;
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                5 => if (depth == 0) return null,
                11 => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                else => {},
            }
        }
        if (depth != 0) return null;
        return .{ .slot = slot, .step = step, .middle = middle, .trips = if (first.hi < guard) 0 else (first.hi - guard) / step + 1 };
    }

    fn apply(c: Countdown, p: *proof.State, saved: []Value) !void {
        const first = try p.get(c.slot);
        const visit = try p.symbolic(.{ .hi = c.trips });
        const used = try p.binary(108, visit, try p.literal(c.step));
        var remaining = try p.binary(107, first, used);
        remaining.intersect(first.lo -| used.hi, first.hi);
        saved[c.slot] = remaining;
        if (!p.report.collecting) {
            const guard = try p.binary(77, used, first);
            if (guard.expr) |id| try p.guards.append(p.report.a, .{ .expr = id, .taken = true });
        }
        var depth: usize = 0;
        for (c.middle, 0..) |ins, i| switch (ins.op) {
            2, 3, 4 => depth += 1,
            11 => depth -= 1,
            33, 34 => {
                if (depth != 0 or i < 3) continue;
                const slot = ins.arg;
                for (c.middle, 0..) |other, j| {
                    if (i != j and writtenLocal(other, slot)) break;
                } else {
                    var cursor = Cursor{ .body = c.middle, .pos = i };
                    const op = c.middle[i - 1].op;
                    if (op != 106 and op != 107) continue;
                    const stride = try cursor.change(p, slot, op) orelse continue;
                    if (stride.lo != stride.hi) continue;
                    const delta = if (stride.lo == c.step) used else try p.binary(108, visit, try p.literal(stride.lo));
                    saved[slot] = try p.binary(op, try p.get(slot), delta);
                }
            },
            else => {},
        };
    }
};

// A test at the head guards the update on every path to the only
// backedge. Decode the test operands separately from the recurrence.
// Compute bounds in u64, including the lookahead on the final test.
const Ascending = struct {
    index: u32,
    step: Value,
    high: u32,
    path: []const Inst,

    fn match(p: *proof.State, body: []const Inst) !?Ascending {
        if (body.len < 9 or body.len > 2048 or body[0].op != 32) return null;
        // The continuing path can be guarded by an exit branch or
        // enclosed in the true arm of an if that ends at the loop tail.
        const enclosed = body[body.len - 1].op == 11;
        const end = body.len - @as(usize, @intFromBool(enclosed));
        const edge = body[end - 1];
        if (edge.op != 12 or edge.arg != @intFromBool(enclosed)) return null;
        const slot = body[0].arg;
        const first = p.locals[slot];
        var stop: usize = 1;
        while (stop < end and body[stop].op != 13 and body[stop].op != 4) stop += 1;
        if (stop < 3 or stop >= end - 1) return null;
        if (enclosed != (body[stop].op == 4) or (!enclosed and body[stop].arg == 0)) return null;
        const strict = switch (body[stop - 1].op) {
            79 => if (!enclosed) true else return null,
            75 => if (!enclosed) false else return null,
            73 => if (enclosed) true else return null,
            77 => if (enclosed) false else return null,
            else => return null,
        };
        var test_expr = Cursor{ .body = body, .pos = stop - 1 };
        const limit = try test_expr.expression(p, 8) orelse return null;
        const look: u64 = switch (test_expr.pos) {
            1 => 0,
            3 => if (literal(body[1]) and body[2].op == 106) body[1].arg else return null,
            else => return null,
        };
        var depth: usize = 0;
        var update: ?Value = null;
        const path = body[stop + 1 .. end];
        for (path, stop + 1..) |ins, i| {
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                5 => if (depth == 0) return null,
                11 => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                else => {},
            }
            if (!writtenLocal(ins, slot)) continue;
            if (depth != 0 or update != null) return null;
            var cursor = Cursor{ .body = body, .pos = i };
            update = try cursor.increment(p, slot) orelse return null;
            if (cursor.pos <= stop) return null;
        }
        if (depth != 0) return null;
        const step = update orelse return null;
        if (step.lo == 0 or first.hi + look > umax) return null;
        const required = look + @intFromBool(strict);
        const high = if (limit.hi < required) first.hi else @max(first.hi, limit.hi - required + step.hi);
        if (high + look > umax) return null;
        return .{ .index = slot, .step = step, .high = @intCast(high), .path = path };
    }
};

// A header may be bounded without a known number of visits.
pub const Bound = struct { backedges: ?u32 = null };

// At a decreasing backedge the next iteration starts at or above
// floor. If that does not exclude underflow, the initial residue
// must guarantee that the recurrence hits zero before wrapping.
fn decreasing(p: *proof.State, saved: []Value, tail: *Cursor, slot: u32, floor: u32) !?Bound {
    const first = p.locals[slot];
    const amount = try tail.change(p, slot, 107) orelse return null;
    const step = amount.lo;
    if (step == 0 or amount.hi != step or first.lo < step or floor == 0) return null;
    if (floor < step) {
        if (first.lo == first.hi) {
            if (first.lo % step != 0) return null;
        } else if (!std.math.isPowerOfTwo(step) or @ctz(step) > first.zeros()) return null;
    }
    for (tail.body[0..tail.pos]) |ins| if (writtenLocal(ins, slot)) return null;
    const low = @min(first.lo, @max(step, floor));
    const trips = (first.hi -| @max(step, floor)) / step;
    saved[slot] = .{ .lo = low, .hi = first.hi, .alignment = @min(first.zeros(), @as(u5, @intCast(@ctz(step)))) };
    return inferStrides(p, saved, tail.body, slot, trips, .{ .step = amount, .descending = true });
}

// A signed lower bound keeps the next header nonnegative. Subtracting
// a positive i32 from such a header cannot overflow the signed domain.
// The last subtraction may produce a negative value on the exit edge.
fn signedDescent(p: *proof.State, saved: []Value, tail: *Cursor, slot: u32, limit: Value, strict: bool) !?Bound {
    const max = std.math.maxInt(i32);
    const first = p.locals[slot];
    if (first.hi > max) return null;
    const floor = if (strict and limit.lo == umax) 0 else if (limit.hi <= max)
        limit.lo + @as(u32, @intFromBool(strict))
    else
        return null;
    const amount = try tail.change(p, slot, 107) orelse return null;
    if (amount.lo == 0 or amount.hi > max) return null;
    for (tail.body[0..tail.pos]) |ins| if (writtenLocal(ins, slot)) return null;
    const trips = (first.hi -| floor) / amount.lo;
    saved[slot] = .{ .lo = @min(first.lo, floor), .hi = first.hi, .alignment = @min(first.zeros(), amount.zeros()) };
    return inferStrides(p, saved, tail.body, slot, trips, .{ .step = amount, .descending = true });
}

pub fn inferLoop(p: *proof.State, saved: []Value, body: []const Inst) !?Bound {
    if (try Ascending.match(p, body)) |asc| {
        const first = p.locals[asc.index];
        const trips = (asc.high - first.lo) / asc.step.lo;
        saved[asc.index] = try advanced(p, first, asc.step, trips);
        if (trips != 0) saved[asc.index].expr = null;
        saved[asc.index].intersect(first.lo, asc.high);
        return inferStrides(p, saved, asc.path, asc.index, trips, .{ .step = asc.step });
    }
    if (Countdown.match(p, body)) |counter| {
        try counter.apply(p, saved);
        return .{};
    }
    if (Guarded.infer(p, body, 0, body.len, false)) |bound| {
        return inferStrides(p, saved, body, bound.slot, bound.trips, null);
    }
    if (body.len < 5) return null;
    const edge = body[body.len - 1];
    if (edge.op != 13 or edge.arg != 0) return null;
    const op = body[body.len - 2].op;
    if (op == 32 or op == 34) {
        // A separate local.get may test an earlier unconditional write.
        var tail = Cursor{ .body = body, .pos = body.len - 1 };
        const slot = tail.counter() orelse return null;
        return decreasing(p, saved, &tail, slot, 1);
    }
    if (body.len < 7 or (op != 71 and op != 73 and op != 77 and op != 75 and op != 79 and op != 74 and op != 78)) return null;
    var cursor = Cursor{ .body = body, .pos = body.len - 2 };
    const limit = try cursor.expression(p, 8) orelse return null;
    const slot = cursor.counter() orelse return null;
    if (op == 74 or op == 78) return signedDescent(p, saved, &cursor, slot, limit, op == 74);
    if (op == 71 and cursor.pos != 0 and body[cursor.pos - 1].op == 107) {
        if (limit.hi == 0) return decreasing(p, saved, &cursor, slot, 1);
        const amount = try cursor.change(p, slot, 107) orelse return null;
        for (body[0..cursor.pos]) |ins| if (writtenLocal(ins, slot)) return null;
        const d = try measuredDistance(p, limit, p.locals[slot], amount) orelse return null;
        const trips = d.hi / amount.lo - 1;
        // Before the subtraction the remaining distance is positive.
        // Rebuild a numeric address only, never a borrow on a new epoch.
        const delta = try p.symbolic(.{ .lo = amount.lo, .hi = d.hi, .alignment = amount.zeros() });
        const origin = Value{ .expr = limit.expr, .lo = limit.lo, .hi = limit.hi, .alignment = limit.zeros() };
        saved[slot] = try p.binary(106, origin, delta);
        return inferStrides(p, saved, body, slot, trips, .{ .step = amount, .descending = true });
    }
    if (op == 75 or op == 79) return decreasing(p, saved, &cursor, slot, limit.lo +| @as(u32, @intFromBool(op == 75)));
    const first = p.locals[slot];
    const step = try cursor.increment(p, slot) orelse return null;
    if (step.lo == 0) return null;
    for (body[0..cursor.pos]) |ins| if (writtenLocal(ins, slot)) return null;
    if (op == 71 or op == 73) {
        if (endpointDistance(first, limit, step)) |distance| {
            const trips = distance.hi / step.lo - 1;
            var v = try advanced(p, first, step, trips);
            _ = @import("proof_walk.zig").retain(p, &v, first, distance, 1, step.lo);
            saved[slot] = v;
            return inferStrides(p, saved, body, slot, trips, .{ .step = step });
        }
        if (try measuredDistance(p, first, limit, step)) |distance| {
            const high = @max(first.hi, limit.hi -| 1);
            const trips = distance.hi / step.lo - 1;
            if (op == 71 or high > umax - step.hi or trips < (high - first.lo) / step.lo) {
                saved[slot] = try advanced(p, first, step, trips);
                if (op == 73) saved[slot].intersect(0, high);
                return inferStrides(p, saved, body, slot, trips, .{ .step = step });
            }
        }
    }
    const last = switch (op) {
        73 => limit.hi -| 1,
        77 => limit.hi,
        else => return null,
    };
    const high = @max(first.hi, last);
    if (high > umax - step.hi) return null;
    const trips = (high - first.lo) / step.lo;
    // The loop comparison directly constrains the primary counter.
    // Keep its symbol short enough to encode the disjunction between
    // the entry edge and the backedge. An allocation displacement has
    // its own expression, independent of the physical address symbol.
    saved[slot] = try advanced(p, first, step, trips);
    if (trips != 0) saved[slot].expr = null;
    saved[slot].intersect(first.lo, high);
    return inferStrides(p, saved, body, slot, trips, .{ .step = step });
}

// A loop header is reached either from entry or via a branch targeting
// this loop. The comparison sees the updated index, so its bound survives
// arbitrary (even wrapping) steps. Do not apply it to the loop exit.
pub const HeaderBound = struct {
    index: u32,
    limit: Value,
    local: ?u32,
    strict: bool,
    initial: Value,
    relational: bool,

    high: u32,

    pub const Bounds = struct {
        items: []HeaderBound,
        pub fn apply(self: Bounds, p: *proof.State) !void {
            for (self.items) |h| try h.apply(p);
        }
    };

    const Edge = struct {
        body: []const Inst,
        globals: []const Value,
        branch: usize,
        facts: std.ArrayList(HeaderBound) = .empty,

        // Recover a self-contained operand by its stack effect. Never
        // follow control edges or guess the origin of a multi-value result.
        fn start(e: Edge, stop: usize) ?usize {
            var need: usize = 1;
            var i = stop;
            while (need != 0) {
                if (i == 0) return null;
                i -= 1;
                const ins = e.body[i];
                if (ins.op < 16 or ins.give != 1) return null;
                need = need - 1 + ins.take;
            }
            return i;
        }

        fn predicate(e: *Edge, p: *proof.State, stop: usize, taken: bool, fuel: u8) anyerror!void {
            if (stop == 0 or fuel == 0) return;
            const op = e.body[stop - 1].op;
            if (op == 69) return e.predicate(p, stop - 1, !taken, fuel - 1);
            // A nonzero AND requires both operands nonzero. A zero OR
            // requires both zero. Neither converse holds for arbitrary i32.
            if ((op == 113 and taken) or (op == 114 and !taken)) {
                try e.predicate(p, stop - 1, taken, fuel - 1);
                const split = e.start(stop - 1) orelse return;
                return e.predicate(p, split, taken, fuel - 1);
            }
            if (stop < 3) return;
            const cmp: u16 = if (taken) op else switch (op) {
                73 => 79,
                79 => 73,
                75 => 77,
                77 => 75,
                71 => 70,
                else => return,
            };
            if (cmp == 73 or cmp == 77 or cmp == 70) try e.bound(p, stop, false, cmp == 73);
            if (cmp == 75 or cmp == 79 or cmp == 70) try e.bound(p, stop, true, cmp == 75);
        }

        fn bound(e: *Edge, p: *proof.State, stop: usize, reverse: bool, strict: bool) !void {
            var cursor = Cursor{ .body = e.body, .pos = stop - 1 - @as(usize, @intFromBool(reverse)) };
            const rhs = e.body[cursor.pos - 1];
            const mutable = rhs.op == 35 and rhs.aux == 0;
            const limit = if (mutable) blk: {
                cursor.pos -= 1;
                break :blk e.globals[rhs.arg].summary();
            } else try cursor.expression(p, 8) orelse return;
            if (!reverse and cursor.pos == 0) return;
            const at = if (reverse) stop - 2 else cursor.pos - 1;
            const lhs = e.body[at];
            if (lhs.op != 32 and (reverse or lhs.op != 34)) return;
            // A sibling expression or an intervening statement can
            // overwrite the tested local before the branch is taken.
            for (e.body[at + 1 .. e.branch]) |ins| if (writtenLocal(ins, lhs.arg)) return;
            const local: ?u32 = if (rhs.op == 32) rhs.arg else null;
            const high = limit.hi -| @as(u32, @intFromBool(strict));
            for (e.facts.items) |*old| if (old.index == lhs.arg) {
                old.high = @min(old.high, high);
                return;
            };
            try e.facts.append(p.report.a, .{ .index = lhs.arg, .limit = limit, .local = local, .strict = strict, .initial = p.locals[lhs.arg], .relational = local != null or (!mutable and !literal(rhs) and limit.expr != null), .high = high });
        }

        fn guards(e: *Edge, p: *proof.State, depth: usize) !void {
            if (e.body[e.branch].op == 13) try e.predicate(p, e.branch, true, 8);
            var remaining = depth;
            var nested: usize = 0;
            var i = e.branch;
            var taken = true;
            while (remaining != 0 and i > 0) {
                i -= 1;
                switch (e.body[i].op) {
                    11 => nested += 1,
                    5 => if (nested == 0) {
                        taken = false;
                    },
                    2, 3, 4 => |op| {
                        if (nested != 0) {
                            nested -= 1;
                            continue;
                        }
                        // An inner loop may revisit this branch after a
                        // later write without evaluating an outer guard.
                        if (op == 3) break;
                        if (op == 4) try e.predicate(p, i, taken, 8);
                        taken = true;
                        remaining -= 1;
                    },
                    else => {},
                }
            }
        }
    };

    pub fn infer(p: *proof.State, saved: []Value, body: []const Inst, globals: []const Value) !?Bounds {
        var depth: usize = 0;
        var common: ?[]HeaderBound = null;
        var edge = Edge{ .body = body, .globals = globals, .branch = 0 };
        for (body, 0..) |ins, k| {
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                11 => depth -= 1,
                14 => return null,
                12, 13 => if (ins.arg == depth) {
                    edge.branch = k;
                    edge.facts.clearRetainingCapacity();
                    try edge.guards(p, depth);
                    if (edge.facts.items.len == 0) return null;
                    if (common) |items| {
                        var count: usize = 0;
                        for (items) |old| {
                            for (edge.facts.items) |next| {
                                if (old.index != next.index) continue;
                                var h = old;
                                h.high = @max(old.high, next.high);
                                h.strict = old.strict and next.strict;
                                if (!next.relational or old.local != next.local or (old.local == null and !proof.State.same(old.limit.expr, next.limit.expr))) h.relational = false;
                                items[count] = h;
                                count += 1;
                                break;
                            }
                        }
                        if (count == 0) return null;
                        common = items[0..count];
                    } else {
                        common = edge.facts.items;
                        edge.facts = .empty;
                    }
                },
                else => {},
            }
        }
        const items = common orelse return null;
        for (items) |h| saved[h.index].intersect(0, @max(h.initial.hi, h.high));
        return .{ .items = items };
    }

    pub fn apply(h: HeaderBound, p: *proof.State) !void {
        if (!h.relational) return;
        const limit = if (h.local) |slot| try p.get(slot) else h.limit;
        const index = try p.get(h.index);
        const cmp = try p.binary(if (h.strict) 73 else 77, index, limit);
        if (h.initial.hi < limit.lo or (!h.strict and h.initial.hi == limit.lo) or
            (h.strict and proof.State.same(h.initial.below, limit.expr)))
        {
            try p.assume(cmp, true);
        } else if (!p.report.collecting and h.initial.expr != null) {
            // The first iteration may have index == limit. Every latch
            // still establishes the weaker unsigned ordering, even
            // for an empty range. Keep it for subtraction and minima.
            if (h.strict and h.initial.hi == limit.lo)
                try p.assume(try p.binary(77, index, limit), true);
            const entry = try p.binary(70, index, h.initial);
            try p.assume(try p.binary(114, entry, cmp), true);
            // A post-tested loop can enter even with a zero limit. Its
            // counter stays below max(initial+1, limit) on every lap.
            // Keep the convex bound as well as the exact disjunction so
            // affine offsets can cancel the extent of a completed loop.
            if (h.initial.hi < umax) {
                const floor = try p.literal(h.initial.hi + @as(u32, @intFromBool(h.strict)));
                const bound = try p.select(limit, floor, try p.binary(75, limit, floor));
                try p.assume(try p.binary(if (h.strict) 73 else 77, index, bound), true);
            }
        }
    }
};

// A guarded update compares the old counter, then increments only on
// the continuing arm. Compute the number of taken edges in widened
// arithmetic. Signed counters may cross zero, but never INT_MAX.
const Guarded = struct {
    slot: u32,
    trips: u32,

    // A loop entered immediately after "stop = cursor + distance"
    // can be bounded without knowing the absolute cursor. Equality
    // is reached modulo 2^32 if every distance is a positive multiple
    // of the invariant step. An unsigned comparison may stop earlier.
    fn nestedVisits(p: *proof.State, scope: []const Inst, start: usize, end: usize) !?u64 {
        if (infer(p, scope, start, end, true)) |bound| return @as(u64, bound.trips) + 1;
        if (end - start < 7 or start < 5) return null;
        const edge = scope[end - 1];
        const op = scope[end - 2].op;
        if (edge.op != 13 or edge.arg != 0 or (op != 71 and op != 73) or scope[end - 3].op != 32) return null;
        const stop = scope[end - 3].arg;
        if (scope[start - 2].op != 33 or scope[start - 2].arg != stop) return null;
        var tail = Cursor{ .body = scope, .pos = end - 3 };
        const slot = (tail.pop(34) orelse return null).arg;
        if (slot == stop) return null;
        const step = try tail.increment(p, slot) orelse return null;
        if (tail.pos < start or step.lo == 0 or step.lo != step.hi) return null;
        var init = Cursor{ .body = scope, .pos = start - 2 };
        const delta = try init.increment(p, slot) orelse return null;
        if (!singlePath(scope[start..tail.pos], slot)) return null;
        for (scope[start..tail.pos]) |ins| if (writtenLocal(ins, stop)) return null;
        return distanceVisits(delta, step.lo);
    }

    fn singlePath(prefix: []const Inst, slot: u32) bool {
        var depth: usize = 0;
        for (prefix) |ins| {
            if (writtenLocal(ins, slot)) return false;
            switch (ins.op) {
                2, 3, 4 => depth += 1,
                11 => depth -= 1,
                12, 13 => if (ins.arg == depth) return false,
                14 => return false,
                else => {},
            }
        }
        return depth == 0;
    }

    fn infer(p: *proof.State, scope: []const Inst, start: usize, end: usize, nested: bool) ?Guarded {
        if (end - start < 10) return null;
        const tail = scope[end - 10 .. end];
        if (tail[0].op != 32 or (tail[2].op != 72 and tail[2].op != 73) or tail[3].op != 4 or
            tail[4].op != 32 or tail[6].op != 106 or tail[7].op != 33 or tail[8].op != 12 or tail[8].arg != 1 or tail[9].op != 11) return null;
        const slot = tail[0].arg;
        if (slot != tail[4].arg or slot != tail[7].arg) return null;
        const limit = invariantValue(p, scope, tail[1]) orelse return null;
        const step = invariantValue(p, scope, tail[5]) orelse return null;
        if (!singlePath(scope[start .. end - 10], slot)) return null;
        var first = p.locals[slot];
        if (nested) {
            // An adjacent initialization dominates every fresh entry.
            if (start < 3 or scope[start - 2].op != 33 or scope[start - 2].arg != slot) return null;
            const init = scope[start - 3];
            if (init.op == 107 and start >= 5 and literal(scope[start - 5]) and scope[start - 5].arg == 0) {
                const rhs = invariantValue(p, scope, scope[start - 4]) orelse return null;
                if (rhs.lo != rhs.hi) return null;
                first = .{ .lo = 0 -% rhs.lo, .hi = 0 -% rhs.lo };
            } else first = invariantValue(p, scope, init) orelse return null;
        }
        const signed = tail[2].op == 72;
        const low: i64 = if (!signed) first.lo else if (first.lo <= 0x7fffffff and first.hi > 0x7fffffff) -2147483648 else @as(i32, @bitCast(first.lo));
        const high: i64 = if (!signed) limit.hi else if (limit.lo <= 0x7fffffff and limit.hi > 0x7fffffff) 2147483647 else @as(i32, @bitCast(limit.hi));
        if (low >= high) return .{ .slot = slot, .trips = 0 };
        const max: i64 = if (signed) 2147483647 else umax;
        if (step.lo == 0 or high - 1 + step.hi > max) return null;
        return .{ .slot = slot, .trips = @intCast(@divFloor(high - low - 1, step.lo) + 1) };
    }
};

// Compose displacements along structured control flow. Forward exits
// can only skip nonnegative increments. Keep one upper bound per arm,
// and multiply only when the nested loop has a proven visit bound.
const Movement = struct {
    bytes: u64 = 0,
    exact: bool = true,
    zeros: u5 = 16,

    fn summarize(p: *proof.State, body: []const Inst, slot: u32, op: u16) !?Movement {
        const Scope = struct { start: usize, prior: Movement, arm: Movement = .{} };
        var stack: [32]Scope = undefined;
        var depth: usize = 0;
        var total = Movement{};
        for (body, 0..) |ins, i| switch (ins.op) {
            2, 3, 4 => {
                if (depth == stack.len) return null;
                stack[depth] = .{ .start = i, .prior = total };
                depth += 1;
                total = .{};
            },
            5 => {
                stack[depth - 1].arm = total;
                total = .{};
            },
            11 => {
                depth -= 1;
                const f = stack[depth];
                total.bytes = @max(total.bytes, f.arm.bytes);
                total.zeros = @min(total.zeros, f.arm.zeros);
                if (body[f.start].op == 3 and total.bytes != 0) {
                    const count = try Guarded.nestedVisits(p, body, f.start + 1, i) orelse return null;
                    total.bytes *|= count;
                }
                total.exact = f.prior.exact and total.bytes == 0;
                total.bytes +|= f.prior.bytes;
                total.zeros = @min(total.zeros, f.prior.zeros);
            },
            33, 34 => if (ins.arg == slot) {
                var cursor = Cursor{ .body = body, .pos = i, .movement = true };
                const stride = try cursor.change(p, slot, op) orelse return null;
                total.exact = total.exact and stride.lo == stride.hi;
                total.bytes +|= stride.hi;
                total.zeros = @min(total.zeros, stride.zeros());
            },
            else => {},
        };
        return if (total.bytes <= umax and depth == 0) total else null;
    }
};

// The difference is evaluated modulo 2^32. To recover the visit
// number the displacement, not the absolute address, has to fit u32.
const Recurrence = struct {
    step: Value,
    descending: bool = false,

    fn visits(r: Recurrence, p: *proof.State, saved: []Value, slot: u32, trips: u32) !?Value {
        if (p.report.collecting or trips == 0 or r.step.lo != r.step.hi or
            r.step.lo == 0 or trips > umax / r.step.lo) return null;
        const first = try p.get(slot);
        saved[slot] = try p.symbolic(saved[slot]);
        const current = saved[slot];
        const delta = if (r.descending) try p.binary(107, first, current) else if (first.hi == 0) current else try p.binary(107, current, first);
        var v = if (r.step.lo == 1) delta else if (std.math.isPowerOfTwo(r.step.lo))
            try p.binary(118, delta, try p.literal(@ctz(r.step.lo)))
        else
            try p.binary(110, delta, try p.literal(r.step.lo));
        v.intersect(0, trips);
        return v;
    }
};

pub fn globalStrides(p: *proof.State, saved: []Value, body: []const Inst, trips: u32) !void {
    _ = try inferStrides(p, saved, body, null, trips, null);
}

fn inferStrides(p: *proof.State, saved: []Value, body: []const Inst, slot: ?u32, trips: u32, recurrence: ?Recurrence) !?Bound {
    if (body.len > 2048) return .{ .backedges = trips };
    var visit: ?Value = null;
    for (body, 0..) |write, i| {
        if (i < 3 or (write.op != 33 and write.op != 34) or write.arg == slot) continue;
        const op = body[i - 1].op;
        if (op != 106 and op != 107) continue;
        const j = write.arg;
        for (body[0..i]) |ins| {
            if (writtenLocal(ins, j)) break;
        } else {
            const motion = try Movement.summarize(p, body, j, op) orelse continue;
            if (motion.exact and motion.bytes != 0 and visit == null) {
                if (recurrence) |r| visit = try r.visits(p, saved, slot.?, trips);
            }
            if (visit) |v| if (motion.exact and motion.bytes != 0) {
                const offset = if (motion.bytes == 1) v else try p.binary(108, v, try p.literal(@intCast(motion.bytes)));
                saved[j] = try p.binary(op, try p.get(j), offset);
                continue;
            };
            if (op == 106) {
                saved[j] = try advanced(p, p.locals[j], .{ .hi = @intCast(motion.bytes), .alignment = motion.zeros }, trips);
            } else if (motion.bytes * trips <= umax) {
                const delta = Value{ .hi = @intCast(motion.bytes * trips), .alignment = motion.zeros };
                saved[j] = try p.binary(107, p.locals[j], delta);
            }
        }
    }
    return .{ .backedges = trips };
}

test "a reverse walk requires a positive and exactly reachable endpoint distance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "descending", 1, 1);
    const start = try p.get(0);
    const stride = try p.literal(4);
    try std.testing.expect(distanceVisits(.{ .lo = 1, .hi = 3, .alignment = 2 }, 4) == null);
    for ([_]u32{ 0, 3, 4, 9, 16 }, [_]bool{ false, false, true, false, true }) |n, reachable| {
        const end = try p.binary(106, start, try p.literal(n));
        try std.testing.expectEqual(reachable, (try measuredDistance(&p, start, end, stride)) != null);
    }
}

test "an unknown endpoint identity still uses the maximum reachable distance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "count", 2, 2);
    p.locals[0] = .{ .hi = 0 };
    p.locals[1] = .{ .lo = 1, .hi = 100 };
    var saved = [_]Value{ .{}, p.locals[1] };
    var body: [7]Inst = undefined;
    for (&body, [_]u16{ 32, 65, 106, 34, 32, 71, 13 }, [_]u32{ 0, 1, 0, 0, 1, 0, 0 }, 0..) |*inst, op, arg, pc| {
        inst.* = .{ .op = op, .take = switch (op) {
            106, 71 => 2,
            34, 13 => 1,
            else => 0,
        }, .give = @intFromBool(op != 13), .arg = arg, .start = @intCast(pc) };
    }
    const loop = (try inferLoop(&p, &saved, &body)).?;
    try std.testing.expectEqual(99, loop.backedges.?);
    try std.testing.expectEqual(99, saved[0].hi);

    const first = try p.symbolic(.{});
    const n = try p.symbolic(.{ .lo = 1, .hi = 150 });
    const stride = try p.literal(12);
    const at = try p.binary(106, first, try p.binary(108, n, stride));
    const dist = (try measuredDistance(&p, first, at, stride)).?;
    try std.testing.expectEqual(1800, dist.hi);
    try std.testing.expect(try measuredDistance(&p, first, try p.binary(106, at, try p.literal(4)), stride) == null);
}
