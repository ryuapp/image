//! Capacity of a moving pointer on entry to each loop iteration.
//! The caller proves a bound on travel. This pass distinguishes
//! physical memory ranges from allocations with a current epoch.
const std = @import("std");
const proof = @import("proof.zig");
const equivalent = @import("proof_affine.zig").equivalent;
const loops = @import("proof_loop.zig");
const literal = loops.literal;
const writtenLocal = loops.writtenLocal;
const invariantValue = loops.invariantValue;
const Inst = @import("stack_ir.zig").Inst;
const Value = proof.Value;
const umax = std.math.maxInt(u32);

// The SSA proof supplies the rate and establishes non-underflow on
// every edge. Attach the new range to header identities only. This is
// a physical span, never a new allocation or a renewed borrow.
pub fn carryWindow(p: *proof.State, saved: []Value, cursor: u32, counter: u32, advance: u32, consumed: u32) !void {
    if (advance == 0 or consumed == 0) return;
    const scale = advance / consumed + @as(u32, @intFromBool(advance % consumed != 0));
    if (try measured(p, saved, cursor, counter, scale, 1)) return;
    // A full iteration consumes at least one complete group. If the
    // checked range covers only those groups, preserve floor(n / group)
    // at the header. This never certifies the unprocessed remainder.
    if (consumed > 1) _ = try measured(p, saved, cursor, counter, advance, consumed);
}

fn groups(p: *proof.State, n: Value, group: u32) !Value {
    return if (group == 1) n else p.binary(110, n, try p.literal(group));
}

fn measured(p: *proof.State, saved: []Value, cursor: u32, counter: u32, scale: u32, group: u32) !bool {
    const base = p.refine(p.locals[cursor]);
    const count = p.refine(p.locals[counter]);
    if (count.hi < group or count.hi / group > umax / scale) return false;
    const n = try groups(p, count, group);
    const need = n.hi * scale;
    // Any fixed surplus above count * scale survives every iteration.
    // Keep it with the symbolic count so a second loop can consume the
    // tail at the same nonzero field offset, even with a smaller step.
    var memory: ?u32 = null;
    var surplus: u32 = 0;
    if (base.borrow) |b| {
        if (b.epoch == p.version(b.memory) and (b.bytes >= need or covers(b.extent, n, scale))) {
            memory = b.memory;
            surplus = @intCast(@min(umax, b.bytes) -| need);
        }
    }
    if (base.span) |span| {
        if ((memory == null or memory == span.memory) and span.bytes >= need) {
            memory = span.memory;
            surplus = @max(surplus, @as(u32, @intCast(@min(umax, span.bytes))) - need);
        }
    }
    if (base.expr != null and n.expr != null and p.ranges.items.len != 0) {
        const bytes = if (scale == 1) n else try p.binary(108, n, try p.literal(scale));
        const affine = @import("proof_affine.zig");
        for (p.ranges.items) |r| {
            if (memory != null and memory != r.mem) continue;
            if (memory == null and affine.contains(p, r, base, 0, bytes)) memory = r.mem;
            const extent = r.partner(base.expr.?) orelse continue;
            const gap = affine.room(p, extent, bytes.expr orelse continue) orelse continue;
            const extra = @min(gap, umax - need);
            if (extra <= surplus or !affine.contains(p, r, base, extra, bytes)) continue;
            memory = r.mem;
            surplus = extra;
        }
    }
    try publish(p, saved, cursor, counter, memory orelse return false, 0, count.hi, try p.literal(scale), .{ .group = group, .surplus = surplus });
    return true;
}

fn product(e: ?*const proof.Expr, n: Value, stride: Value) bool {
    const x = e orelse return false;
    return x.op == 108 and ((equivalent(x.a, n.expr) and equivalent(x.b, stride.expr)) or
        (equivalent(x.b, n.expr) and equivalent(x.a, stride.expr)));
}

// The SSA transfer certified that the stride is unchanged, the count
// decreases without underflow and the displacement costs at most the
// number of consumed elements times the stride. Establish the initial
// extent independently before attaching anything to the header.
pub fn carryStride(p: *proof.State, saved: []Value, cursor: u32, counter: u32, slot: u32, factor: u32, lower: u32) !void {
    const base = p.refine(p.locals[cursor]);
    const n = p.refine(p.locals[counter]);
    const unit = p.refine(p.locals[slot]);
    if (unit.expr == null or unit.hi == 0 or unit.hi > umax / factor or n.hi == 0) return;
    const stride = if (factor == 1) unit else try p.binary(108, unit, try p.literal(factor));
    if (stride.expr == null) return;
    const full = @import("proof_strides.zig").fits(p, n, stride);
    const needed = @as(u64, n.hi) * stride.hi;
    var tail: ?Value = null;
    const memory = blk: {
        if (full) {
            if (base.borrow) |b| {
                if (b.epoch == p.version(b.memory) and (needed <= b.bytes or product(b.extent, n, stride))) break :blk b.memory;
            }
            if (base.span) |span| if (needed <= span.bytes) break :blk span.memory;
        }
        if (base.expr == null or n.expr == null) return;
        for (p.ranges.items) |r| {
            const length = r.partner(base.expr.?) orelse continue;
            if (full and product(length, n, stride)) break :blk r.mem;
            // Padded final elements may have only a partial stride.
            // Each header must have at least one remaining element.
            if (length.op != 106 or lower == 0 or n.lo == 0) continue;
            const before = try p.binary(107, n, try p.literal(1));
            const last = if (product(length.a, before, stride))
                length.b.?
            else if (product(length.b, before, stride))
                length.a.?
            else
                continue;
            const bytes = p.guardedBounds(last);
            if (@as(u64, before.hi) * stride.hi + bytes.hi > umax) continue;
            tail = bytes;
            break :blk r.mem;
        }
        return;
    };
    if (saved[slot].expr == null) saved[slot].expr = unit.expr;
    try publish(p, saved, cursor, counter, memory, lower, n.hi, stride, .{ .tail = tail });
}

const Layout = struct {
    group: u32 = 1,
    surplus: u32 = 0,
    tail: ?Value = null,
};

fn publish(p: *proof.State, saved: []Value, cursor: u32, counter: u32, memory: u32, lower: u32, upper: u32, stride: Value, layout: Layout) !void {
    saved[counter].intersect(lower, upper);
    saved[counter] = try p.symbolic(saved[counter]);
    saved[cursor] = try p.symbolic(saved[cursor]);
    const count = if (layout.tail == null) try groups(p, saved[counter], layout.group) else try p.binary(107, saved[counter], try p.literal(1));
    var rest = if (stride.lo == 1 and stride.hi == 1) count else try p.binary(108, count, stride);
    if (layout.tail) |v| rest = try p.binary(106, rest, v);
    if (layout.surplus > 0) rest = try p.binary(106, rest, try p.literal(layout.surplus));
    try p.range(memory, saved[cursor], rest);
    if (lower > 0) try p.range(memory, saved[cursor], layout.tail orelse stride);
}

fn covers(width: ?*const proof.Expr, count: Value, scale: u32) bool {
    const e = width orelse return false;
    if (scale == 1 and equivalent(count.expr, e)) return true;
    if (e.op != 108 and e.op != 116) return false;
    const flipped = e.op == 108 and e.a.?.op == 65;
    const k = if (flipped) e.a.? else e.b.?;
    if (k.op != 65 or !equivalent(if (flipped) e.b else e.a, count.expr)) return false;
    const factor = if (e.op == 108) k.value else @as(u32, 1) << @as(u5, @truncate(k.value));
    return factor >= scale and count.hi <= umax / factor;
}

// At each header, displacement + room <= count * scale without wrap.
// For endpoint walks count is already in bytes and scale is one.
pub fn retain(p: *proof.State, v: *Value, init: Value, count: Value, scale: u32, room: u32) bool {
    const need = @as(u64, count.hi) * scale;
    if (init.borrow) |b| {
        if (b.epoch == p.version(b.memory) and (need <= b.bytes or covers(b.extent, count, scale))) {
            if (v.borrow == null or v.borrow.?.bytes < room)
                v.borrow = .{ .memory = b.memory, .bytes = room, .epoch = b.epoch, .origin = b.origin };
            return true;
        }
    }
    const memory = if (init.span != null and init.span.?.bytes >= need) init.span.?.memory else blk: {
        for (p.ranges.items) |r| {
            if (equivalent(r.base, init.expr) and covers(r.width, count, scale)) break :blk r.mem;
        }
        return false;
    };
    if (v.span == null or (v.span.?.memory == memory and v.span.?.bytes < room))
        v.span = .{ .memory = memory, .bytes = room };
    return true;
}

// A positive count and a checked, nonwrapping count * stride
// provide at least one whole element at every iteration. Both a
// zero-based ascending index and a decrement-to-zero counter work.
pub fn arrayWalk(p: *proof.State, saved: []Value, body: []const Inst) bool {
    if (body.len < 6 or body.len > 1024) return false;
    const last = body.len - 1;
    if (body[last].op != 13 or body[last].arg != 0) return false;
    const ascending = body[last - 1].op == 73;
    const test_at = if (ascending) last - 3 else last - 1;
    const test_op = body[test_at];
    if (test_op.op != 32 and test_op.op != 34) return false;
    const counter = test_op.arg;
    var count = p.locals[counter];
    if (ascending) {
        if (count.hi != 0) return false;
        count = invariantValue(p, body, body[last - 2]) orelse return false;
    }
    // Branch refinement can leave an empty interval on a path that
    // has not been pruned yet. It cannot justify a positive trip count.
    if (count.lo == 0 or count.lo > count.hi) return false;
    var update = false;
    var depth: usize = 0;
    for (body, 0..) |ins, i| {
        if (ins.op == 3) return false;
        if (ins.op == 2 or ins.op == 4) depth += 1;
        if (ins.op == 11) depth -= 1;
        if (!writtenLocal(ins, counter)) continue;
        if (depth != 0 or update or i > test_at or i < 3) return false;
        if (body[i - 3].op != 32 or body[i - 3].arg != counter or !literal(body[i - 2]) or body[i - 2].arg != 1) return false;
        if (body[i - 1].op != @as(u16, if (ascending) 106 else 107)) return false;
        update = true;
    }
    if (!update) return false;
    var inferred = false;
    for (body, 0..) |write, i| {
        if (i < 3 or (write.op != 33 and write.op != 34) or write.arg == counter) continue;
        const j = write.arg;
        const init = p.locals[j];
        if (body[i - 3].op != 32 or body[i - 3].arg != j or !literal(body[i - 2]) or body[i - 1].op != 106) continue;
        const stride = body[i - 2].arg;
        if (stride == 0 or count.hi > umax / stride) continue;
        for (body, 0..) |ins, k| {
            if (k != i and writtenLocal(ins, j)) break;
        } else {
            const v = &saved[j];
            if (!retain(p, v, init, count, stride, stride)) continue;
            v.intersect(init.lo, init.hi +| ((count.hi - 1) * stride));
            inferred = true;
        }
    }
    return inferred;
}

test "an empty counter interval cannot establish a first element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "walk", 2, 2);
    p.locals[0] = .{ .lo = 128, .hi = 128, .span = .{ .memory = 0, .bytes = 16 } };
    p.locals[1] = .{ .lo = 1, .hi = 0 };
    const body = [_]Inst{
        .{ .op = 32, .arg = 0, .start = 0, .take = 0, .give = 1 },
        .{ .op = 65, .arg = 4, .start = 0, .take = 0, .give = 1 },
        .{ .op = 106, .start = 0, .take = 2, .give = 1 },
        .{ .op = 33, .arg = 0, .start = 0, .take = 1, .give = 0 },
        .{ .op = 32, .arg = 1, .start = 0, .take = 0, .give = 1 },
        .{ .op = 65, .arg = 1, .start = 0, .take = 0, .give = 1 },
        .{ .op = 107, .start = 0, .take = 2, .give = 1 },
        .{ .op = 34, .arg = 1, .start = 0, .take = 1, .give = 1 },
        .{ .op = 13, .arg = 0, .start = 0, .take = 1, .give = 0 },
    };
    var saved = [_]Value{ .{}, .{} };
    try std.testing.expect(!arrayWalk(&p, &saved, &body));
    try std.testing.expect(saved[0].span == null);
    p.locals[1].hi = 4;
    try std.testing.expect(arrayWalk(&p, &saved, &body));
    try std.testing.expectEqual(140, saved[0].hi);
}

test "a counted window needs a complete initial extent and preserves the remaining relation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    var p = try proof.State.init(&report, "window", 2, 2);
    var pages = [_]u32{1};
    var ceilings = [_]u32{32};
    p.pages = &pages;
    p.ceilings = &ceilings;
    p.locals[0] = try p.symbolic(.{ .hi = 100000 });
    p.locals[1] = try p.symbolic(.{ .hi = 100 });
    const size = try p.binary(108, p.locals[1], try p.literal(3));
    try p.range(0, p.locals[0], size);
    var header = [_]Value{ .{}, .{} };
    try carryWindow(&p, &header, 0, 1, 4, 1);
    try std.testing.expectEqual(1, p.ranges.items.len);
    try carryWindow(&p, &header, 0, 1, 3, 1);
    try std.testing.expectEqual(2, p.ranges.items.len);
    const span = p.ranges.items[1];
    try std.testing.expect(proof.State.same(header[0].expr, span.base));
    try std.testing.expect(equivalent(span.width, (try p.binary(108, header[1], try p.literal(3))).expr));
    try std.testing.expect(header[0].borrow == null);
}
