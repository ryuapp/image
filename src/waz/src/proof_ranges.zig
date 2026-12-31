//! Disjoint unsigned intervals for SSA values. A suspended computation can
//! retain a pointer in a private global, with a separate sentinel value.
//! Joining those histories by their convex hull loses every gap between
//! them. These sets describe possible bytes, never a lease on an object.
const std = @import("std");
const Report = @import("proof_report.zig");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Block = @import("flow_ir.zig").Block;
const Address = @import("ssa_address.zig");
const Interval = Report.AnchorRange;
const Travel = @import("proof_dataflow.zig").Relative.Travel;
const A = std.mem.Allocator;
const Constraints = @import("proof_residues.zig").Constraints;
const max = std.math.maxInt(u32);
const word = @as(u64, 1) << 32;
const full = Interval{ .low = 0, .high = max };

// A bulk instruction has one SSA length even when it names two
// different memories. For every operand, start + length <= end.
// Project that joint bound onto the common length, then back onto
// each start. Never assume both address maxima occur together.
pub fn transfer(sites: []Report.Site, length: Interval) void {
    var high = length.high;
    for (sites) |site| {
        const end = site.endMax() - site.offset;
        if (end < site.address_min) return;
        high = @intCast(@min(high, site.width_max, end - site.address_min));
    }
    // No conclusion from contradictory facts or an empty footprint.
    if (high == 0 or high < length.low) return;
    for (sites) |site| {
        if (site.exact_bulk and site.width_max != high) return;
    }
    for (sites) |*site| {
        const end = site.endMax() - site.offset;
        site.width_max = high;
        site.address_max = @intCast(@min(site.address_max, end - length.low));
        if (site.end_bound != null)
            site.end_bound = @min(end, @as(u64, site.address_max) + high);
    }
}

test "transfer projects a shared length without correlating address maxima" {
    const dst = Report.Site{ .function = "", .instruction = "memory.copy", .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 100, .address_max = 150, .end_bound = 150, .width_max = 100, .offset = 0 };
    var src = dst;
    src.memory = 1;
    src.address_min = 40;
    src.address_max = 1000;
    src.end_bound = null;
    var pair = [_]Report.Site{ dst, src };
    transfer(&pair, .{ .low = 8, .high = 80 });
    try std.testing.expectEqual(142, pair[0].address_max);
    try std.testing.expectEqual(150, pair[0].endMax());
    try std.testing.expectEqual(50, pair[0].width_max);
    try std.testing.expectEqual(50, pair[1].width_max);
    try std.testing.expectEqual(1050, pair[1].endMax());
    try std.testing.expect(!pair[1].exact_bulk);

    pair = .{ src, dst };
    transfer(&pair, .{ .low = 51, .high = 80 });
    try std.testing.expectEqual(100, pair[0].width_max);
    try std.testing.expectEqual(150, pair[1].address_max);
    transfer(&pair, .{ .low = 0, .high = 0 });
    try std.testing.expectEqual(100, pair[1].width_max);
    transfer(&pair, .{ .low = 0, .high = 16 });
    try std.testing.expectEqual(16, pair[0].width_max);
    try std.testing.expectEqual(16, pair[1].width_max);
}

pub fn limits(ctx: @import("inference.zig").Context, f: usize, id: usize) Interval {
    const facts = ctx.relative orelse return full;
    const v = facts[f][id];
    return if (v.low <= v.high) .{ .low = v.low, .high = v.high } else full;
}

// A second global.get has a different SSA identity even if it still
// reads the value tested by an earlier branch. Carry that constraint
// through a unique predecessor chain up to the first possible clobber.
pub fn guardedLimits(ctx: @import("inference.zig").Context, code: []const Inst, f: usize, id: u32) Interval {
    var bounds = limits(ctx, f, id);
    if (id == 0 or id > code.len or code[id - 1].op != 35 or code[id - 1].aux != 0) return bounds;
    const facts = (ctx.relative orelse return bounds)[f];
    const s = ctx.effects[f].ssa orelse return bounds;
    const g = ctx.effects[f].graph orelse return bounds;
    const slot = code[id - 1].arg;
    const mask = @import("inference.zig").globalBit(slot);
    if (mask == 0) return bounds;
    var pc = id - 1;
    var block = g.block_at[pc];
    var edge: ?@import("flow_ir.zig").Edge = null;
    for (0..16) |_| {
        while (pc > g.blocks[block].start) {
            pc -= 1;
            const op = code[pc];
            if (op.op == 36 and ctx.aliases[op.arg] & mask != 0) return bounds;
            if (op.op == 16 and ctx.effects[op.arg].changes & mask != 0) return bounds;
            if (op.op != 35 or op.aux != 0 or op.arg != slot) continue;
            const test_edge = edge orelse continue;
            const guard = edgeInterval(code, s, g, test_edge, pc + 1, facts);
            if (bounds.high < guard.low or guard.high < bounds.low) return bounds;
            bounds.low = @max(bounds.low, guard.low);
            bounds.high = @min(bounds.high, guard.high);
        }
        const incoming = @import("proof_choice.zig").predecessor(g, block) orelse break;
        edge = incoming;
        block = incoming.from;
        pc = g.blocks[block].end;
    }
    return bounds;
}

pub const Set = struct {
    const capacity = 8;
    parts: [capacity]Interval = undefined,
    len: u8 = 0,
    revisions: u8 = 0,

    pub fn single(lo: u32, hi: u32) Set {
        var s = Set{};
        if (lo <= hi) {
            s.parts[0] = .{ .low = lo, .high = hi };
            s.len = 1;
        }
        return s;
    }

    fn items(s: *const Set) []const Interval {
        return s.parts[0..s.len];
    }

    fn add(s: *Set, i: Interval) void {
        if (i.low > i.high) return;
        var start: usize = 0;
        while (start < s.len and s.parts[start].high +| 1 < i.low) start += 1;
        var stop = start;
        var r = i;
        while (stop < s.len and s.parts[stop].low <= r.high +| 1) : (stop += 1) {
            r.low = @min(r.low, s.parts[stop].low);
            r.high = @max(r.high, s.parts[stop].high);
        }
        if (stop > start) {
            s.parts[start] = r;
            std.mem.copyForwards(Interval, s.parts[start + 1 ..], s.parts[stop..s.len]);
            s.len -= @intCast(stop - start - 1);
        } else if (s.len < capacity) {
            std.mem.copyBackwards(Interval, s.parts[start + 1 ..], s.parts[start..s.len]);
            s.parts[start] = r;
            s.len += 1;
        } else {
            // Cover the closest pair. Never drop an alternative to fit.
            var tmp: [capacity + 1]Interval = undefined;
            @memcpy(tmp[0..start], s.parts[0..start]);
            tmp[start] = r;
            @memcpy(tmp[start + 1 ..], s.parts[start..]);
            var closest: usize = 0;
            for (1..capacity) |j| if (tmp[j + 1].low - tmp[j].high < tmp[closest + 1].low - tmp[closest].high) {
                closest = j;
            };
            tmp[closest].high = tmp[closest + 1].high;
            @memcpy(s.parts[0 .. closest + 1], tmp[0 .. closest + 1]);
            @memcpy(s.parts[closest + 1 ..], tmp[closest + 2 ..]);
        }
    }

    fn intersection(s: *const Set, other: Set) Set {
        if (other.len == 1) return s.restrict(other.parts[0]);
        var out = Set{};
        for (other.items()) |part| {
            for (s.restrict(part).items()) |narrowed| out.add(narrowed);
        }
        return out;
    }

    fn restrict(s: *const Set, bounds: Interval) Set {
        var out = Set{};
        for (s.items()) |r| out.add(.{ .low = @max(r.low, bounds.low), .high = @min(r.high, bounds.high) });
        return out;
    }

    // Widen only the moving ends of a recurrence. A forward cursor
    // can retain its lower bound even after losing its individual
    // steps. Subsequent writers (including wraparound) still join.
    pub fn merge(s: *Set, other: Set, bounds: Interval, changed: *bool) void {
        if (other.len == 0 or (s.len == 1 and s.parts[0].low == bounds.low and s.parts[0].high == bounds.high)) return;
        const before = s.*;
        for (other.items()) |r| s.add(.{ .low = @max(r.low, bounds.low), .high = @min(r.high, bounds.high) });
        if (before.len == s.len) {
            for (before.items(), s.items()) |x, y| {
                if (x.low != y.low or x.high != y.high) break;
            } else return;
        }
        changed.* = true;
        s.revisions += 1;
        if (s.revisions > capacity * 2) {
            const lo = s.parts[0].low;
            const hi = s.parts[s.len - 1].high;
            const low = if (lo < before.parts[0].low) bounds.low else lo;
            const high = if (hi > before.parts[before.len - 1].high) bounds.high else hi;
            s.* = single(low, high);
            // Keep widening active: each side can expand at most once
            // after this hull replaces the individual components.
            s.revisions = capacity * 2;
        }
    }

    pub fn wrap(s: *Set, low: u64, high: u64) void {
        if (high - low >= max) {
            s.* = top;
            return;
        }
        const lo: u32 = @truncate(low);
        const hi: u32 = @truncate(high);
        if (lo > hi) {
            s.add(.{ .low = lo, .high = max });
            s.add(.{ .low = 0, .high = hi });
        } else s.add(.{ .low = lo, .high = hi });
    }

    // Include the first visit and wrap each component on its own.
    fn travel(s: *const Set, distance: Travel) Set {
        var out = Set{};
        for (s.items()) |part| out.wrap(word + part.low - distance.back, word + part.high + distance.ahead);
        return out;
    }

    fn binary(x: *const Set, op: u16, y: Set) Set {
        var out = Set{};
        for (x.items()) |l| for (y.items()) |r| {
            const a: u64 = l.low;
            const b: u64 = l.high;
            const c: u64 = r.low;
            const d: u64 = r.high;
            switch (op) {
                106 => out.wrap(a + c, b + d),
                107 => out.wrap(a + word - d, b + word - c),
                108 => out.wrap(a * c, b * d),
                110 => if (d != 0) {
                    out.wrap(a / d, b / @max(c, 1));
                },
                112 => if (d != 0) {
                    out.wrap(0, @min(b, d - 1));
                },
                113...115 => {
                    const bits = @import("proof_arithmetic.zig").bitwise(op, .{ .lo = l.low, .hi = l.high }, .{ .lo = r.low, .hi = r.high });
                    out.add(.{ .low = bits.lo, .high = bits.hi });
                },
                116...118 => {
                    // Wasm observes only the low five count bits. Walk
                    // each possible count once, even across a word boundary.
                    // Arithmetic right shift is monotone in unsigned order
                    // on each side of the sign bit, with a gap in between.
                    for (0..@min(32, d - c + 1)) |k| {
                        const shift: u5 = @truncate(c + k);
                        switch (op) {
                            116 => out.wrap(a << shift, b << shift),
                            118 => out.wrap(a >> shift, b >> shift),
                            else => {
                                const sign = 1 << 31;
                                // @min can infer u31, but shifting by 31
                                // must remain a valid i32 operation.
                                const positive_end: u64 = @min(b, sign - 1);
                                if (a < sign) out.wrap(a >> shift, positive_end >> shift);
                                if (b >= sign) out.wrap(max - ((max - @max(a, sign)) >> shift), max - ((max - b) >> shift));
                            },
                        }
                        if (out.len == 1 and out.parts[0].low == 0 and out.parts[0].high == max) return top;
                    }
                },
                else => return top,
            }
        };
        return out;
    }
};
test "shift unions cover masked counts and both sides of the sign bit" {
    const x = Set.single(0x7fff_fffd, 0x8000_0002);
    for ([_]u16{ 116, 117, 118 }) |op| {
        const y = Set.single(30, 66);
        const z = x.binary(op, y);
        for (30..67) |i| for (0x7fff_fffd..0x8000_0003) |j| {
            const n: u5 = @truncate(i);
            const word32: u32 = @intCast(j);
            const value: u32 = switch (op) {
                116 => word32 << n,
                117 => @bitCast(@as(i32, @bitCast(word32)) >> n),
                else => word32 >> n,
            };
            for (z.items()) |part| {
                if (part.low <= value and value <= part.high) break;
            } else return error.MissingShift;
        };
    }
    const signed = x.binary(117, Set.single(31, 31));
    try std.testing.expectEqualSlices(Interval, &.{ .{ .low = 0, .high = 0 }, .{ .low = max, .high = max } }, signed.items());
    const reduced = Set.single(0, 2047).binary(118, Set.single(33, 42));
    try std.testing.expectEqualSlices(Interval, &.{.{ .low = 0, .high = 1023 }}, reduced.items());
}

test "directional widening preserves the stable endpoint and accepts late wraps" {
    var up = Set{};
    var down = Set{};
    var changed = false;
    for (0..24) |i| {
        const delta: u32 = @intCast(i);
        up.merge(Set.single(100, 100 + delta), full, &changed);
        down.merge(Set.single(100 - delta, 100), full, &changed);
    }
    try std.testing.expectEqualSlices(Interval, &.{.{ .low = 100, .high = max }}, up.items());
    try std.testing.expectEqualSlices(Interval, &.{.{ .low = 0, .high = 100 }}, down.items());
    changed = false;
    up.merge(Set.single(100, 200), full, &changed);
    try std.testing.expect(!changed);
    up.merge(Set.single(0, 0), full, &changed);
    down.merge(Set.single(max, max), full, &changed);
    try std.testing.expect(changed);
    try std.testing.expectEqualSlices(Interval, &.{full}, up.items());
    try std.testing.expectEqualSlices(Interval, &.{full}, down.items());
}

test "forward translation covers both sides of a wrapping component" {
    var seed = Set.single(max - 7, max - 3);
    seed.add(.{ .low = 256, .high = 257 });
    const out = seed.travel(.{ .ahead = 16 });
    try std.testing.expectEqualSlices(Interval, &.{
        .{ .low = 0, .high = 12 },
        .{ .low = 256, .high = 273 },
        .{ .low = max - 7, .high = max },
    }, out.items());
    const both = Set.single(3, 5).travel(.{ .back = 6, .ahead = 12 });
    try std.testing.expectEqualSlices(Interval, &.{
        .{ .low = 0, .high = 17 },
        .{ .low = max - 2, .high = max },
    }, both.items());
    const wide = seed.travel(.{ .ahead = max });
    try std.testing.expectEqualSlices(Interval, &.{full}, wide.items());
}

test "bounded unions keep every modular sum, product and difference" {
    const inputs = [_]u32{ 0, max, 2049, 31, 4, max - 1, 1 << 31, 31, 511, 2099, 2048 };
    var s = Set{};
    for (inputs) |x| s.add(.{ .low = x, .high = x });
    for (inputs) |x| {
        for (s.items()) |r| {
            if (r.low <= x and x <= r.high) break;
        } else return error.MissingAlternative;
        const y = Set.single(x, x);
        for ([_]u16{ 106, 107, 108 }) |op| {
            const out = s.binary(op, y);
            for (inputs) |a| {
                const z = switch (op) {
                    106 => a +% x,
                    107 => a -% x,
                    else => a *% x,
                };
                for (out.items()) |r| {
                    if (r.low <= z and z <= r.high) break;
                } else return error.MissingResult;
            }
        }
    }
}

pub const top = Set.single(0, max);
const Frame = struct { args: []Set, results: []Set, values: []Set };

fn blank(a: A, n: usize, unknown: bool) ![]Set {
    const sets = try a.alloc(Set, n);
    @memset(sets, if (unknown) top else Set{});
    return sets;
}

const Extremum = @import("ssa_extremum.zig");

// Keep the holes in a caller's input sets. An extremum must be one
// of its arguments and must satisfy the corresponding comparison.
fn orderedChoice(kind: Extremum.Kind, x: Set, y: Set) Set {
    const op: u16 = switch (kind) {
        .min_s => 76,
        .min_u => 77,
        .max_s => 78,
        .max_u => 79,
    };
    var out = filter(x, y, op, false, true);
    for (filter(y, x, op, true, false).items()) |r| out.add(r);
    return out;
}

pub fn extremumValue(kind: Extremum.Kind, x: @import("proof.zig").Value, y: @import("proof.zig").Value) @import("proof.zig").Value {
    switch (kind) {
        .min_u => return .{ .lo = @min(x.lo, y.lo), .hi = @min(x.hi, y.hi) },
        .max_u => return .{ .lo = @max(x.lo, y.lo), .hi = @max(x.hi, y.hi) },
        .min_s, .max_s => {},
    }
    const bound = intervalHull(orderedChoice(kind, Set.single(x.lo, x.hi), Set.single(y.lo, y.hi)));
    return .{ .lo = bound.low, .hi = bound.high };
}

fn actual(address: ?*const Address.Summary, order: ?*const Extremum, args: []const u32, values: anytype, globals: []const Set, joined: Set) Set {
    if (order) |pair| return orderedChoice(pair.kind, valueSet(values, pair.x), valueSet(values, pair.y));
    const affine = address orelse return joined;
    var acc = Set.single(affine.result.bias, affine.result.bias);
    for (affine.result.terms[0..affine.result.len]) |t| {
        const base = if (t.id >= Address.global_tag) blk: {
            if (t.id - Address.global_tag >= globals.len) return joined;
            break :blk globals[t.id - Address.global_tag];
        } else blk: {
            const slot = t.id -% affine.first;
            if (slot >= args.len) return joined;
            break :blk valueSet(values, args[slot]);
        };
        acc = acc.binary(106, base.binary(108, Set.single(t.scale, t.scale)));
    }
    return acc;
}

fn result(code: []const Inst, block: Block, pc: usize, s: SSA, v: []const Set, frames: []const Frame, globals: []const Set) Set {
    const op = code[pc];
    const u = s.uses[pc];
    return switch (op.op) {
        16 => actual(u.call_address, u.extremum, u.args, v, globals, frames[op.arg].results[0]),
        35 => if (op.aux == 0) globals[op.arg] else Set.single(op.arg, op.arg),
        40 => blk: {
            const defs = u.memory orelse return top;
            var out = Set{};
            for (defs.stores) |store| for (v[s.uses[store].y].items()) |r| {
                out.add(r);
            };
            for (defs.callers) |src| for (frames[src.function].values[src.value].items()) |r| {
                out.add(r);
            };
            break :blk out;
        },
        else => scalar(code, block, pc, s, v),
    };
}

pub fn scalar(code: []const Inst, block: Block, pc: usize, s: SSA, v: []const Set) Set {
    const op = code[pc];
    const u = s.uses[pc];
    return switch (op.op) {
        27 => blk: {
            const choose = v[u.z];
            if (choose.len == 0) break :blk Set{};
            // Both expressions have already executed. Restrict only the
            // result, never the operands or effects of the other arm.
            var union_set = Set{};
            if (choose.parts[choose.len - 1].high != 0)
                union_set = underCondition(code, s, block, u.z, true, u.x, v);
            if (choose.parts[0].low == 0) {
                const alt = underCondition(code, s, block, u.z, false, u.y, v);
                for (alt.items()) |r| union_set.add(r);
            }
            break :blk union_set;
        },
        32, 34 => v[u.x],
        65 => Set.single(op.arg, op.arg),
        69 => blk: {
            const arg = v[u.x];
            if (arg.len == 0) break :blk Set{};
            break :blk Set.single(@intFromBool(arg.parts[arg.len - 1].high == 0), @intFromBool(arg.parts[0].low == 0));
        },
        70...79 => blk: {
            const x = v[u.x];
            const y = v[u.y];
            if (x.len == 0 or y.len == 0) break :blk Set{};
            const no = filter(x, y, op.op, false, false);
            const yes = filter(x, y, op.op, false, true);
            break :blk Set.single(@intFromBool(no.len == 0), @intFromBool(yes.len != 0));
        },
        80...102 => Set.single(0, 1),
        103...105 => blk: {
            var counts = Set{};
            for (v[u.x].items()) |range| {
                const input = @import("proof.zig").Value{ .lo = range.low, .hi = range.high };
                const out = input.bitCount(op.op);
                counts.add(.{ .low = out.lo, .high = out.hi });
            }
            break :blk counts;
        },
        118 => blk: {
            const ordinary = v[u.x].binary(op.op, v[u.y]);
            const f = @import("proof_shift.zig").recognize(code, s, pc) orelse break :blk ordinary;
            var shifted = Set{};
            for (v[u.x].items()) |range| {
                const bound = f.project(range);
                for (ordinary.restrict(bound).items()) |r| shifted.add(r);
            }
            break :blk shifted;
        },
        106...108, 110, 112...117 => v[u.x].binary(op.op, v[u.y]),
        else => top,
    };
}

// Toggle the sign bit so signed order becomes unsigned order. Splitting
// across zero is essential when either side contains both signs.
fn ordered(values: Set, signed: bool) Set {
    if (!signed) return values;
    var out = Set{};
    const bit = word >> 1;
    for (values.items()) |p| out.wrap(bit + p.low, bit + p.high);
    return out;
}

// Existential projection of x cmp y onto x. Both sets are provisional
// during iteration. As y grows, replaying the edge must allow all newly
// possible values of x, including a formerly excluded singleton.
fn filter(incoming: Set, other: Set, op: u16, reverse: bool, taken: bool) Set {
    if (incoming.len == 0 or other.len == 0) return .{};
    if (op == 70 or op == 71) {
        var out = Set{};
        if (taken == (op == 70)) {
            for (other.items()) |r| for (incoming.restrict(r).items()) |i| {
                out.add(i);
            };
            return out;
        }
        const k = other.parts[0].low;
        if (other.parts[other.len - 1].high != k) return incoming;
        if (k > 0) out = incoming.restrict(.{ .low = 0, .high = k - 1 });
        if (k < max) for (incoming.restrict(.{ .low = k + 1, .high = max }).items()) |i| {
            out.add(i);
        };
        return out;
    }
    const signed = op & 1 == 0;
    const below = ((op == 72 or op == 73 or op == 76 or op == 77) != reverse) == taken;
    const strict = (op <= 75) == taken;
    const y = ordered(other, signed);
    const limit = if (below) y.parts[y.len - 1].high else y.parts[0].low;
    if (strict and limit == (if (below) @as(u32, 0) else max)) return .{};
    const bound = if (below)
        Interval{ .low = 0, .high = limit - @as(u32, @intFromBool(strict)) }
    else
        Interval{ .low = limit + @as(u32, @intFromBool(strict)), .high = max };
    return ordered(ordered(incoming, signed).restrict(bound), signed);
}

// A branch restricts all values carried across the edge, including
// expressions computed before the comparison. Replay pure operations
// inside this one dynamic block. The restricted values never flow to
// the other successor or back to the definition before the branch.
const EdgeValues = struct {
    code: []const Inst,
    s: SSA,
    block: Block,
    condition: ?SSA.Condition = null,
    inputs: union(enum) {
        facts: []const @import("proof_dataflow.zig").Relative,
        sets: []const Set,
        completed: []const @import("proof_dataflow.zig").Bounds,
    },
    fuel: usize = 12,

    fn get(v: *EdgeValues, id: u32) Set {
        const direct = switch (v.inputs) {
            .completed => |facts| if (v.condition) |c|
                underCondition(v.code, v.s, v.block, c.id, c.taken, id, facts)
            else
                valueSet(facts, id),
            inline else => |inputs| underCondition(v.code, v.s, v.block, v.condition.?.id, v.condition.?.taken, id, inputs),
        };
        if (v.fuel == 0 or direct.len == 0) return direct;
        const def = v.s.definition(v.code, id) orelse return direct;
        if (def.pc < v.block.start or def.pc >= v.block.end) return direct;
        v.fuel -= 1;
        const op = v.code[def.pc];
        const u = v.s.uses[def.pc];
        const projected = switch (op.op) {
            16 => blk: {
                const part = if (op.give > 1) v.s.projections[id - v.code.len - 1] else null;
                break :blk actual(if (part) |p| p.address else u.call_address, if (part) |p| p.extremum else u.extremum, u.args, v, &.{}, direct);
            },
            106...108, 110, 112...118 => v.get(u.x).binary(op.op, v.get(u.y)),
            else => return direct,
        };
        return projected.intersection(direct);
    }
};

pub fn atUse(code: []const Inst, s: SSA, block: Block, facts: []const @import("proof_dataflow.zig").Bounds, id: u32) Interval {
    var projected = EdgeValues{
        .code = code,
        .s = s,
        .block = block,
        .inputs = .{ .completed = facts },
    };
    return intervalHull(projected.get(id));
}

// Evaluate the predecessor's outgoing argument after every instruction
// in that block returned. Keep the branch condition local to this edge.
pub fn atExit(code: []const Inst, s: SSA, graph: @import("flow_ir.zig"), edge: @import("flow_ir.zig").Edge, facts: []const @import("proof_dataflow.zig").Bounds, id: u32) Interval {
    if (id == 0) return full;
    var projected = EdgeValues{
        .code = code,
        .s = s,
        .block = graph.blocks[edge.from],
        .inputs = .{ .completed = facts },
    };
    if (edge.kind == .yes or edge.kind == .no)
        projected.condition = .{ .id = s.blocks[edge.from].condition, .taken = edge.kind == .yes };
    return intervalHull(projected.get(id));
}

fn valueSet(values: anytype, id: u32) Set {
    if (@TypeOf(values) == *EdgeValues) return values.get(id);
    if (@TypeOf(values[id]) == Set) return values[id];
    const b = values[id];
    if (@TypeOf(b) == @import("proof_dataflow.zig").Bounds)
        return if (id != 0 and b.lo <= b.hi) Set.single(b.lo, b.hi) else top;
    return if (id != 0 and b.low <= b.high) Set.single(b.low, b.high) else top;
}

// Project the same branch relation onto closed scalar intervals or a
// provisional union. An unavailable scalar is unknown, never bottom.
pub fn edgeInterval(code: []const Inst, s: SSA, graph: @import("flow_ir.zig"), e: @import("flow_ir.zig").Edge, id: u32, facts: []const @import("proof_dataflow.zig").Relative) Interval {
    return intervalHull(edgeRange(code, s, graph, e, id, facts));
}

pub fn armInterval(code: []const Inst, s: SSA, block: Block, arm: SSA.Condition, id: u32, facts: []const @import("proof_dataflow.zig").Relative) Interval {
    return intervalHull(underCondition(code, s, block, arm.id, arm.taken, id, facts));
}

fn intervalHull(set: Set) Interval {
    if (set.len == 0) return full;
    return .{ .low = set.parts[0].low, .high = set.parts[set.len - 1].high };
}

pub fn edgeRange(code: []const Inst, s: SSA, graph: @import("flow_ir.zig"), e: @import("flow_ir.zig").Edge, id: u32, values: anytype) Set {
    if (e.kind != .yes and e.kind != .no) return valueSet(values, id);
    var projected = EdgeValues{
        .code = code,
        .s = s,
        .block = graph.blocks[e.from],
        .condition = .{ .id = s.blocks[e.from].condition, .taken = e.kind == .yes },
        .inputs = if (@TypeOf(values[id]) == Set) .{ .sets = values } else .{ .facts = values },
    };
    return projected.get(id);
}

// Project a guard through arithmetic in the same SSA block. For a
// modular sum or difference, existentially eliminate the other operand
// using word arithmetic. A nonzero result also rules out a zero factor,
// even if the product may have wrapped. Never divide a modular bound.
fn preimage(code: []const Inst, s: SSA, pred: Block, values: anytype, root: u32, allowed: Set, id: u32, incoming: Set, fuel: *usize) Set {
    if (root == id) return incoming.intersection(allowed);
    if (fuel.* == 0 or root <= pred.start or root > pred.end or allowed.len == 0) return incoming;
    const op = code[root - 1].op;
    const u = s.uses[root - 1];
    fuel.* -= 1;
    switch (op) {
        106, 107 => {
            const left = allowed.binary(if (op == 106) 107 else 106, valueSet(values, u.y));
            const right = if (op == 106) allowed.binary(107, valueSet(values, u.x)) else valueSet(values, u.x).binary(107, allowed);
            const narrowed = preimage(code, s, pred, values, u.x, left, id, incoming, fuel);
            return preimage(code, s, pred, values, u.y, right, id, narrowed, fuel);
        },
        113, 114 => {
            // Unsigned AND is at most each operand, OR at least each.
            // The opposite endpoint cannot be inverted in general.
            const range = intervalHull(allowed);
            const limit = if (op == 113) Set.single(range.low, max) else Set.single(0, range.high);
            const narrowed = preimage(code, s, pred, values, u.x, limit, id, incoming, fuel);
            return preimage(code, s, pred, values, u.y, limit, id, narrowed, fuel);
        },
        108, 110, 112, 116...118 => {
            if (op == 118) {
                const count = intervalHull(valueSet(values, u.y));
                if (count.low == count.high) {
                    var dividend = Set{};
                    for (allowed.items()) |part| {
                        const v = @import("proof_arithmetic.zig").inverseShift(count.low, part.low, part.high) orelse continue;
                        dividend.add(.{ .low = v.lo, .high = v.hi });
                    }
                    return preimage(code, s, pred, values, u.x, dividend, id, incoming, fuel);
                }
            }
            if (allowed.parts[0].low == 0) return incoming;
            // A quotient, remainder or logical right shift cannot
            // exceed its dividend. Remainders are below their divisor.
            const low = allowed.parts[0].low;
            const minimum = if (op == 110 or op == 112 or op == 118) low else 1;
            const narrowed = preimage(code, s, pred, values, u.x, Set.single(minimum, max), id, incoming, fuel);
            if (op == 108) return preimage(code, s, pred, values, u.y, Set.single(1, max), id, narrowed, fuel);
            if (op == 112) return preimage(code, s, pred, values, u.y, Set.single(low +| 1, max), id, narrowed, fuel);
            return narrowed;
        },
        else => return incoming,
    }
}

pub fn restrictOperand(code: []const Inst, s: SSA, pred: Block, values: []const @import("proof_dataflow.zig").Relative, root: u32, limit: u32, id: u32) Interval {
    var fuel: usize = 16;
    const allowed = valueSet(values, root).restrict(.{ .low = 0, .high = limit });
    return intervalHull(preimage(code, s, pred, values, root, allowed, id, valueSet(values, id), &fuel));
}

fn guardInput(code: []const Inst, s: SSA, pred: Block, values: anytype, root: u32, other: u32, op: u16, reverse: bool, taken: bool, id: u32, incoming: Set) Set {
    if (root == id) return filter(incoming, valueSet(values, other), op, reverse, taken);
    if (root <= pred.start or root > pred.end) return incoming;
    switch (code[root - 1].op) {
        106...108, 110, 112...114, 116...118 => {},
        else => return incoming,
    }
    const allowed = filter(valueSet(values, root), valueSet(values, other), op, reverse, taken);
    var fuel: usize = 8;
    return preimage(code, s, pred, values, root, allowed, id, incoming, &fuel);
}

fn underCondition(code: []const Inst, s: SSA, pred: Block, source: u32, yes: bool, id: u32, values: anytype) Set {
    var incoming = valueSet(values, id);
    if (id == 0) return incoming;
    if (source == id) return incoming.restrict(if (yes) .{ .low = 1, .high = max } else .{ .low = 0, .high = 0 });
    var buf: [8]SSA.Condition = undefined;
    const condition = SSA.Condition{ .id = source, .taken = yes };
    const conditions = s.splitCondition(pred, code, condition, &buf) orelse &[_]SSA.Condition{condition};
    for (conditions) |cond| {
        var test_id = cond.id;
        var taken = cond.taken;
        while (test_id != 0) {
            if (test_id == id) {
                incoming = incoming.restrict(if (taken) .{ .low = 1, .high = max } else .{ .low = 0, .high = 0 });
                break;
            }
            if (test_id <= pred.start or test_id > pred.end) break;
            const args = s.uses[test_id - 1];
            const op = code[test_id - 1].op;
            if (op == 69) {
                test_id = args.x;
                taken = !taken;
                continue;
            }
            if (op < 70 or op > 79) {
                // br_if and if test a full i32 directly. Give such
                // predicates the same preimage as a comparison to zero.
                const allowed = if (taken) Set.single(1, max) else Set.single(0, 0);
                var fuel: usize = 8;
                incoming = preimage(code, s, pred, values, test_id, allowed, id, incoming, &fuel);
                break;
            }
            incoming = guardInput(code, s, pred, values, args.x, args.y, op, false, taken, id, incoming);
            incoming = guardInput(code, s, pred, values, args.y, args.x, op, true, taken, id, incoming);
            break;
        }
    }
    return incoming;
}

pub fn compare(op: u16, x: @import("proof.zig").Value, y: @import("proof.zig").Value) @import("proof.zig").Value {
    if (op == 69) return .{ .lo = @intFromBool(x.hi == 0), .hi = @intFromBool(x.lo == 0) };
    const truth = @import("proof_predicate.zig").compare(op, x, y) orelse return .{ .hi = 1 };
    return .{ .lo = @intFromBool(truth), .hi = @intFromBool(truth) };
}

test "branch projection covers both operand orders at signed and unsigned endpoints" {
    const values = [_]u32{ 0, 1, 2, 127, 128, 0x7fff_fffe, 0x7fff_ffff, 0x8000_0000, 0x8000_0001, 0xffff_fffe, max };
    for (values) |left| for (values) |right| {
        const x: i32 = @bitCast(left);
        const y: i32 = @bitCast(right);
        const expected = [_]bool{ x == y, x != y, x < y, left < right, x > y, left > right, x <= y, left <= right, x >= y, left >= right };
        for (expected, 70..) |outcome, op| for ([_]bool{ true, false }) |reverse| for ([_]bool{ true, false }) |taken| {
            const value = if (reverse) right else left;
            const other = if (reverse) left else right;
            const result_set = filter(top, Set.single(other, other), @intCast(op), reverse, taken);
            try std.testing.expectEqual(taken == outcome, result_set.restrict(.{ .low = value, .high = value }).len != 0);
        };
    };
}

pub fn publish(a: A, site: *Report.Site, values: Set) !void {
    const chosen = values.restrict(.{ .low = site.address_min, .high = site.address_max });
    if (chosen.len == 0) return;
    // Two sorted unions of at most N components have at most 2N-1
    // intersections. Never widen the intersection back to N parts.
    var pieces: [2 * Set.capacity - 1]Interval = undefined;
    var parts = chosen.items();
    if (site.address_ranges.len != 0) {
        var count: usize = 0;
        for (site.address_ranges) |old| for (chosen.items()) |candidate| {
            const lo = @max(old.low, candidate.low);
            const hi = @min(old.high, candidate.high);
            if (lo > hi) continue;
            if (count == pieces.len) return;
            pieces[count] = .{ .low = lo, .high = hi };
            count += 1;
        };
        if (count == 0) return;
        parts = pieces[0..count];
    }
    site.address_min = parts[0].low;
    site.address_max = parts[parts.len - 1].high;
    if (site.end_bound) |limit| site.end_bound = @min(limit, @as(u64, site.address_max) + site.width_max);
    site.address_ranges = if (parts.len > 1) try a.dupe(Interval, parts) else &.{};
}

// Scalar propagation and residues can tighten the hull after the
// disjoint fixed point. Keep the alternatives and the hull consistent.
pub fn intersectBounds(a: A, site: *Report.Site) !void {
    if (site.address_ranges.len == 0) return;
    if (site.address_ranges[0].low >= site.address_min and site.address_ranges[site.address_ranges.len - 1].high <= site.address_max) return;
    try publish(a, site, Set.single(site.address_min, site.address_max));
}

// Only publish after a complete post-fixpoint sweep. A call or SSA
// edge we cannot enumerate makes this analysis unavailable.
pub fn infer(r: *Report.Report, funcs: anytype, ctx: @import("inference.zig").Context, frames: anytype, starts: []const usize, addresses: []const u32, definitions: *const @import("proof_global_defs.zig").Definitions, constraints: *Constraints) !void {
    // Ordinary propagation keeps holes between a few discrete steps.
    // Induction preserves holes between distant bases even for long loops.
    // Meet the two independently closed results, never provisional sets.
    for ([_]bool{ false, true }) |use_travel| {
        if (use_travel and ctx.relative == null) break;
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer pool.deinit();
        try solve(pool.allocator(), r, funcs, ctx, frames, starts, addresses, definitions, use_travel, constraints);
    }
}

fn solve(a: A, r: *Report.Report, funcs: anytype, ctx: @import("inference.zig").Context, frames: anytype, starts: []const usize, addresses: []const u32, definitions: *const @import("proof_global_defs.zig").Definitions, use_travel: bool, constraints: *Constraints) !void {
    const rows = try a.alloc(Frame, funcs.len);
    const globals = try a.alloc(Set, ctx.initial.len);
    for (globals, ctx.initial) |*g, init| g.* = if (init.lo <= init.hi) Set.single(init.lo, init.hi) else top;
    for (rows, funcs, ctx.effects, ctx.old) |*row, d, fx, summary| {
        const s = fx.ssa orelse return;
        if (d.host or d.lowered == null or fx.graph == null) return;
        row.* = .{ .args = try blank(a, d.params.len, summary.external), .results = try blank(a, d.results.len, false), .values = try blank(a, s.size, false) };
        row.values[0] = top;
    }
    for (0..64) |_| {
        var changed = false;
        for (rows, funcs, ctx.effects, 0..) |row, d, fx, f| {
            const s = fx.ssa.?;
            const cfg = fx.graph.?;
            const code = d.lowered.?.code.items;
            const v = row.values;
            for (cfg.blocks, s.blocks, 0..) |b, block, i| {
                if (!b.reachable or b.start == code.len) continue;
                for (0..s.locals + b.height) |k| {
                    const dest = &v[block.first + k];
                    const bounds = limits(ctx, f, block.first + k);
                    if (i == 0) dest.merge(if (k < row.args.len) row.args[k] else Set.single(0, 0), bounds, &changed);
                    // The induction pass closes all reachable latches. Lift
                    // that independently proved displacement to each entry
                    // separately, even when a caller later adds a new seed.
                    const distance = if (use_travel and i != 0) ctx.relative.?[f][block.first + k].travel else null;
                    for (b.incoming) |index| {
                        const e = cfg.edges[index];
                        if (!cfg.blocks[e.from].reachable) continue;
                        if (distance != null and e.from >= i) continue;
                        const id = s.argument(cfg, e, @intCast(k));
                        const incoming = edgeRange(code, s, cfg, e, id, v);
                        dest.merge(if (distance) |delta| incoming.travel(delta) else incoming, bounds, &changed);
                    }
                }
                for (b.start..b.end) |pc| {
                    const op = code[pc];
                    const u = s.uses[pc];
                    if (op.op == 36) globals[op.arg].merge(v[u.x], full, &changed);
                    if (op.op == 16) {
                        const callee = rows[op.arg];
                        if (u.args.len != callee.args.len) return;
                        for (u.args, callee.args) |arg, *dst| dst.merge(v[arg], full, &changed);
                        if (op.give > 1) for (callee.results, 0..) |val, j| {
                            const projection = s.projections[u.results + j - code.len - 1];
                            v[u.results + j].merge(actual(projection.address, projection.extremum, u.args, v, globals, val), limits(ctx, f, u.results + j), &changed);
                        };
                    }
                    // Use the same reaching definitions as provenance. Join
                    // their current values in every fixed-point iteration.
                    if (op.op == 35 and op.aux == 0) {
                        if (definitions.get(frames[f].base + @as(u32, @intCast(pc + 1)))) |defs| {
                            const bounds = limits(ctx, f, pc + 1);
                            for (defs) |def| v[pc + 1].merge(rows[def.f].values[def.value], bounds, &changed);
                            continue;
                        }
                    }
                    if (op.give == 1) {
                        var value = result(code, b, pc, s, v, rows, globals);
                        // A discrete scale can consume the entire component
                        // budget before a later join with a separate base.
                        // Let the first pass retain gaps between bases and
                        // the induction pass retain gaps between scales.
                        if (!use_travel and op.op >= 116 and op.op <= 118 and value.len > 1) {
                            const counts = v[u.y];
                            // A constant shift cannot introduce competing
                            // scales. Keep the input's separate components.
                            if (counts.len > 1 or counts.parts[0].low != counts.parts[0].high)
                                value = Set.single(value.parts[0].low, value.parts[value.len - 1].high);
                        }
                        v[pc + 1].merge(value, limits(ctx, f, pc + 1), &changed);
                    }
                }
            }
            for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
                const e = cfg.edges[k];
                if (!cfg.blocks[e.from].reachable) continue;
                for (row.results, 0..) |*dest, j| {
                    const id = s.returnValue(e, row.results.len, j) orelse return;
                    dest.merge(edgeRange(code, s, cfg, e, id, v), full, &changed);
                }
            }
        }
        if (changed) continue;
        // Consumers walking the SSA graph backwards need intermediate
        // operand bounds too. Publish the convex hull only after every
        // incoming edge has stabilized. Preserve the independent loop
        // travel and global snapshots, and never infer from bottom.
        if (ctx.relative) |facts| {
            for (rows, facts, ctx.effects, 0..) |row, limits_row, fx, f| {
                for (row.values, 0..) |values, id| {
                    if (id == 0 or id >= limits_row.len or values.len == 0) continue;
                    const bound = &limits_row[id];
                    const low = @max(bound.low, values.parts[0].low);
                    const high = @min(bound.high, values.parts[values.len - 1].high);
                    if (low > high) continue;
                    // Project each disjoint piece before taking the hull.
                    // Distant values can still agree modulo a power of two.
                    var bits: u64 = 0;
                    for (values.items()) |part| {
                        const lo = @max(part.low, low);
                        const hi = @min(part.high, high);
                        if (lo <= hi) bits |= Constraints.interval(lo, hi);
                    }
                    try constraints.restrict(f, fx.residues, id, bits);
                    bound.low = low;
                    bound.high = high;
                }
            }
        }
        for (rows, frames, 0..) |row, frame, f| for (starts[f]..starts[f + 1]) |i| {
            const id = addresses[i] -% frame.base;
            if (id == 0 or id >= row.values.len) continue;
            try publish(r.a, &r.sites.items[i], row.values[id]);
        };
        return;
    }
}

test "ordered projection preserves sign boundaries and disjoint alternatives" {
    const values = [_]u32{ 0, 1, 7, 8, 0x7fffffff, 0x80000000, 0xfffffffe, 0xffffffff };
    for (values) |left| for (values) |right| {
        const x: i32 = @bitCast(left);
        const y: i32 = @bitCast(right);
        const expected = [_]u32{ @min(left, right), @max(left, right), @bitCast(@min(x, y)), @bitCast(@max(x, y)) };
        for ([_]Extremum.Kind{ .min_u, .max_u, .min_s, .max_s }, expected) |kind, want| {
            const out = orderedChoice(kind, Set.single(left, left), Set.single(right, right));
            try std.testing.expectEqual(1, out.len);
            try std.testing.expectEqual(want, out.parts[0].low);
            try std.testing.expectEqual(want, out.parts[0].high);
        }
    };
    var a = Set.single(1, 3);
    a.add(.{ .low = 20, .high = 25 });
    const cap = orderedChoice(.min_u, a, Set.single(7, 7));
    try std.testing.expectEqual(2, cap.len);
    try std.testing.expectEqual(3, cap.parts[0].high);
    try std.testing.expectEqual(7, cap.parts[1].low);
    try std.testing.expectEqual(7, cap.parts[1].high);
}
