//! Disjunctive low bits over the linked SSA graph. Each bit represents
//! one possible residue modulo 64. No provisional set reaches a proof.
const std = @import("std");
const A = std.mem.Allocator;
const all = std.math.maxInt(u64);
const Inst = @import("stack_ir.zig").Inst;
const Use = @import("ssa_ir.zig").Use;
const Address = @import("ssa_address.zig");
// Congruence of a displacement, independent of the absolute address of
// its owner. bits == 0 means unknown; 32 describes a single i32 value.
pub const Phase = struct {
    bits: u6 = 0,
    residue: u32 = 0,

    pub fn fixed(n: u32) Phase {
        return .{ .bits = 32, .residue = n };
    }

    fn reduce(bits: u6, n: u32) Phase {
        const mask: u32 = @truncate((@as(u64, 1) << bits) - 1);
        return .{ .bits = bits, .residue = n & mask };
    }

    pub fn add(x: Phase, y: Phase) Phase {
        return reduce(@min(x.bits, y.bits), x.residue +% y.residue);
    }

    pub fn join(x: Phase, y: Phase) Phase {
        return reduce(@min(x.bits, y.bits, @ctz(x.residue ^ y.residue)), x.residue);
    }

    // Given unsigned x <= y (or x < y), round the guaranteed gap up
    // to the first possible residue of y - x. Equal fixed words under
    // strict order have no solution. Keep the full modulus in that case.
    pub fn minimumGap(x: Phase, y: Phase, strict: bool) u64 {
        const period = @as(u64, 1) << @min(x.bits, y.bits);
        const difference = @as(u64, y.residue -% x.residue) & (period - 1);
        return if (strict and difference == 0) period else difference;
    }

    fn fromSet(values: []const u64, id: u32) Phase {
        if (id >= values.len or values[id] == 0 or values[id] == all) return .{};
        var positions = values[id];
        var common = Phase{ .bits = 6, .residue = @ctz(positions) };
        while (positions != 0) : (positions &= positions - 1) {
            common = common.join(fixed(@ctz(positions)));
            if (common.bits == 0) break;
        }
        return common;
    }

    // The affine projection can preserve periods wider than the 64-bit
    // residue set. Each multiplication adds the trailing zero count of
    // its coefficient. Both facts are over the same SSA operand.
    pub fn of(code: []const Inst, s: @import("ssa_ir.zig"), values: []const u64, id: u32) Phase {
        const known = fromSet(values, id);
        const form = Address.init(code, s, id, 0) catch return known;
        var total = fixed(form.bias);
        for (form.terms[0..form.len]) |term| {
            const p = fromSet(values, term.id);
            const bits = @min(32, @as(u7, p.bits) + @ctz(term.scale));
            total = total.add(reduce(@intCast(bits), p.residue *% term.scale));
        }
        return if (total.bits >= known.bits) total else known;
    }

    pub fn apart(x: Phase, y: Phase, left: u32, right: u32) bool {
        const distance = @import("proof_affine.zig").Separation{
            .bits = @min(x.bits, y.bits),
            .bias = x.residue -% y.residue,
        };
        return distance.disjoint(left, right);
    }
};

test "ordered residue gaps are tight for distinct and identical phases" {
    for (0..6) |a| {
        for (0..6) |b| {
            const step_x = @as(u32, 1) << @intCast(a);
            const step_y = @as(u32, 1) << @intCast(b);
            for (0..step_x) |left| {
                const x = Phase{ .bits = @intCast(a), .residue = @intCast(left) };
                for (0..step_y) |right| {
                    const y = Phase{ .bits = @intCast(b), .residue = @intCast(right) };
                    // Two consecutive periods witness every minimum,
                    // including a strict comparison with equal residues.
                    var weak: u32 = 64;
                    var strong: u32 = 64;
                    var i = x.residue;
                    while (i < 64) : (i += step_x) {
                        var j = y.residue;
                        while (j < 64) : (j += step_y) {
                            if (i <= j) weak = @min(weak, j - i);
                            if (i < j) strong = @min(strong, j - i);
                        }
                    }
                    try std.testing.expectEqual(weak, x.minimumGap(y, false));
                    try std.testing.expectEqual(strong, x.minimumGap(y, true));
                }
            }
        }
    }
    const max = Phase.fixed(std.math.maxInt(u32));
    try std.testing.expectEqual(1 << 32, max.minimumGap(max, true));
    try std.testing.expectEqual(0, max.minimumGap(max, false));
    try std.testing.expectEqual(std.math.maxInt(u32), Phase.fixed(0).minimumGap(max, true));
}

test "joined phases retain only shared low bits and test both directions across wrap" {
    const a = Phase.fixed(30).join(Phase.fixed(62));
    const b = Phase.fixed(2).join(Phase.fixed(66));
    try std.testing.expectEqual(5, a.bits);
    try std.testing.expect(a.apart(b, 4, 4));
    try std.testing.expect(!a.apart(b, 5, 1));
    try std.testing.expect(!b.apart(a, 1, 5));
    try std.testing.expect(!a.join(Phase.fixed(1)).apart(b, 1, 1));
    try std.testing.expect(!a.add(.{}).apart(b, 1, 1));
    try std.testing.expect(!Phase.fixed(std.math.maxInt(u32)).apart(Phase.fixed(0), 2, 1));
}

// A branch requiring an expression to be zero excludes all set bits
// of a constant mask. Split OR only on its zero edge. Bounded descent
// prevents a shared condition DAG from causing unbounded recomputation.
fn excluded(code: []const Inst, s: @import("ssa_ir.zig"), cond: u32, taken: bool, id: u32, fuel: *u8) u32 {
    if (fuel.* == 0 or cond == 0 or cond > code.len or id == 0) return 0;
    fuel.* -= 1;
    const use = s.uses[cond - 1];
    const op = code[cond - 1].op;
    if (op == 69) return excluded(code, s, use.x, !taken, id, fuel);
    if (taken) return 0;
    if (op == 114) {
        const left = excluded(code, s, use.x, false, id, fuel);
        return left | excluded(code, s, use.y, false, id, fuel);
    }
    if (op != 113) return 0;
    const mask = if (use.x == id) use.y else if (use.y == id) use.x else return 0;
    if (mask == 0 or mask > code.len or code[mask - 1].op != 65) return 0;
    return code[mask - 1].arg & 63;
}

fn without(mask: u32) u64 {
    var allowed: u64 = all;
    inline for (0..6) |bit| {
        // Alternate runs of 2^bit ones and zeroes in the residue set.
        const period = 1 << bit;
        const clear = all / ((1 << period) + 1);
        if (mask & (1 << bit) != 0) allowed &= clear;
    }
    return allowed;
}

const Scales = @import("proof_scales.zig");
const Frame = struct {
    scale_args: []u64,
    scales: []u64,
    args: []u64,
    results: []u64,
    values: []u64,
};

// Rotate the first candidate to bit zero, and the last to bit 63.
pub fn intersect(lo: u32, hi: u32, bits: u64) ?struct { u32, u32 } {
    if (bits == 0 or bits == all or hi <= lo) return null;
    const front = @ctz(std.math.rotr(u64, bits, lo & 63));
    const back = @clz(std.math.rotr(u64, bits, (hi +% 1) & 63));
    if (@as(u32, front) + back > hi - lo or (front == 0 and back == 0)) return null;
    return .{ lo + front, hi - back };
}

fn single(n: u32) u64 {
    return @as(u64, 1) << @truncate(n);
}

fn pair(opcode: u16, x: u64, y: u64) u64 {
    if (x == 0 or y == 0) return 0;
    // Projection modulo 64 commutes with wrapping add/sub/mul and
    // bitwise operations at either width. Shift counts still depend on
    // the original operand width, even if the result is later narrowed.
    const wide = opcode >= 124;
    const op = if (wide) opcode - 18 else opcode;
    if (op == 106 or op == 107) {
        if (x == all or y == all) return all;
    } else if (x == all and y == all) return all;
    var bits: u64 = 0;
    var right = y;
    while (right != 0) : (right &= right - 1) {
        const b: u32 = @ctz(right);
        if (bits == all) return all;
        if (op == 117 or op == 118) {
            // For either right shift the unknown high input bits can
            // enter the low six. Retain just the surviving suffix and
            // enumerate every possible prefix, including the sign bit.
            const shift = if (wide) b else b & 31;
            if (shift >= 6) return all;
            var suffixes: u64 = 0;
            var left = x;
            while (left != 0) : (left &= left - 1) {
                suffixes |= single(@as(u32, @ctz(left)) >> @intCast(shift));
            }
            var stride: u32 = @as(u32, 64) >> @as(u5, @intCast(shift));
            while (stride < 64) : (stride *= 2) suffixes |= suffixes << @intCast(stride);
            bits |= suffixes;
            continue;
        }
        if (op == 106 or op == 107) {
            bits |= if (op == 106) std.math.rotl(u64, x, b) else std.math.rotr(u64, x, b);
            continue;
        }
        var left = x;
        while (left != 0) : (left &= left - 1) {
            const a: u32 = @ctz(left);
            bits |= single(switch (op) {
                108 => a * b,
                113 => a & b,
                114 => a | b,
                115 => a ^ b,
                116 => if (wide and b >= 6) 0 else a << @as(u5, @truncate(b)),
                else => unreachable,
            });
        }
    }
    return bits;
}

// Keep disjunctions such as 6 or 7 modulo 8 even when they have no
// common low bit. For a strictly positive multiple of 64 the smallest
// possible gap is 64, which ctz(0) also represents.
pub fn orderedGap(left: u64, right: u64, strict: bool) u32 {
    if (left == 0 or right == 0 or left == all or right == all) return @intFromBool(strict);
    const gaps = pair(107, right, left);
    return @ctz(if (strict) gaps & ~@as(u64, 1) else gaps);
}

test "ordered residue sets retain alternatives in both directions" {
    const x = single(0) | single(1);
    const y = single(6) | single(7);
    try std.testing.expectEqual(5, orderedGap(x, y, false));
    try std.testing.expectEqual(57, orderedGap(y, x, true));
    try std.testing.expectEqual(0, orderedGap(x, x, false));
    try std.testing.expectEqual(1, orderedGap(x, x, true));
    try std.testing.expectEqual(64, orderedGap(single(2), single(2), true));
    try std.testing.expectEqual(1, orderedGap(0, y, true));
    try std.testing.expectEqual(0, orderedGap(x, all, false));
}

test "i64 address arithmetic preserves low bits across narrowing and uses six shift bits" {
    try std.testing.expectEqual(single(0), pair(126, all, single(192)));
    try std.testing.expectEqual(single(63), pair(125, single(0), single(1)));
    try std.testing.expectEqual(single(0), pair(124, single(63), single(1)));
    try std.testing.expectEqual(single(0), pair(134, single(1), single(32)));
    try std.testing.expectEqual(single(2), pair(134, single(1), single(65)));
    for ([_]u16{ 135, 136 }) |op| {
        try std.testing.expectEqual(all, pair(op, single(6), single(33)));
        try std.testing.expectEqual(single(3) | single(35), pair(op, single(6), single(65)));
    }
}

test "i32 shifts preserve known alignment with arbitrary upper bits and masked counts" {
    for ([_]u16{ 117, 118 }) |op| {
        try std.testing.expectEqual(single(3) | single(35), pair(op, single(6), single(33)));
        try std.testing.expectEqual(all, pair(op, single(0), single(6)));
        try std.testing.expectEqual(single(7), pair(op, single(7), single(32)));
        try std.testing.expectEqual(single(3) | single(35) | single(6), pair(op, single(6), single(1) | single(0)));
    }
    const even: u64 = 0x5555555555555555;
    try std.testing.expectEqual(even, pair(113, all, even));
    try std.testing.expectEqual(@as(u64, 0x1111111111111111), pair(108, even, even));
}

pub fn merge(dst: *u64, bits: u64, changed: *bool) void {
    if (bits & ~dst.* == 0) return;
    dst.* |= bits;
    changed.* = true;
}

fn blank(a: A, n: usize, external: bool) ![]u64 {
    const out = try a.alloc(u64, n);
    @memset(out, if (external) all else 0);
    return out;
}

// A callee's result joins every call site. Evaluate its normal-return
// summary with this call's operands too. Reduction modulo 64 commutes
// with i32 addition and multiplication, including wrapping arithmetic.
fn instantiate(summary: ?*const Address.Summary, args: []const u32, values: []const u64, globals: []const u64, joined: u64) u64 {
    const form = summary orelse return joined;
    if (joined == 0 or joined & (joined - 1) == 0) return joined;
    var bits = single(form.result.bias);
    for (form.result.terms[0..form.result.len]) |term| {
        const root = if (term.id & Address.global_tag != 0)
            globals[term.id & ~Address.global_tag]
        else blk: {
            const i = term.id -% form.first;
            if (i >= args.len) return joined;
            break :blk values[args[i]];
        };
        bits = pair(106, bits, pair(108, root, single(term.scale)));
    }
    return joined & bits;
}

fn result(ins: Inst, use: Use, ssa: @import("ssa_ir.zig"), values: []const u64, frames: []const Frame, globals: []const u64) u64 {
    return switch (ins.op) {
        16 => instantiate(use.call_address, use.args, values, globals, frames[ins.arg].results[0]),
        35 => if (ins.aux != 0) single(ins.arg) else globals[ins.arg],
        40 => blk: {
            const defs = use.memory orelse break :blk all;
            var bits: u64 = 0;
            for (defs.stores) |pc| bits |= values[ssa.uses[pc].y];
            for (defs.callers) |src| bits |= frames[src.function].values[src.value];
            break :blk bits;
        },
        else => scalar(ins, use, values),
    };
}

pub fn scalar(ins: Inst, use: Use, values: []const u64) u64 {
    return switch (ins.op) {
        27 => values[use.x] | values[use.y],
        32, 34, 167, 172, 173 => values[use.x],
        65, 66 => single(ins.arg),
        69...102 => 3,
        106...108, 113...118, 124...126, 131...136 => pair(ins.op, values[use.x], values[use.y]),
        else => all,
    };
}

// Independently closed facts, indexed by SSA value (including block
// arguments and individual tuple results). An absent row admits every
// value. A contradiction never supplies evidence of unreachability.
pub const Constraints = struct {
    rows: [][]u64,
    allocator: A,
    pending: bool = false,

    pub fn init(a: A, count: usize) !Constraints {
        const rows = try a.alloc([]u64, count);
        @memset(rows, &.{});
        return .{ .rows = rows, .allocator = a };
    }

    pub fn restrict(c: *Constraints, f: usize, existing: []const u64, id: usize, bits: u64) !void {
        if (id == 0 or id >= existing.len or existing[id] & ~bits == 0) return;
        if (c.rows[f].len == 0) {
            c.rows[f] = try c.allocator.alloc(u64, existing.len);
            @memset(c.rows[f], all);
        }
        const prev = &c.rows[f][id];
        const next = prev.* & bits;
        if (next == prev.* or next & existing[id] == 0) return;
        prev.* = next;
        c.pending = true;
    }

    pub fn interval(lo: u32, hi: u32) u64 {
        if (lo > hi or hi - lo >= 63) return all;
        return std.math.rotl(u64, @as(u64, all) >> @intCast(63 - (hi - lo)), lo & 63);
    }
};

test "closed unsigned intervals project through the residue boundary" {
    try std.testing.expectEqual(single(63) | single(0) | single(1), Constraints.interval(127, 129));
    try std.testing.expectEqual(single(63), Constraints.interval(0xffffffff, 0xffffffff));
    try std.testing.expectEqual(all, Constraints.interval(17, 80));
    try std.testing.expectEqual(all, Constraints.interval(1, 0));
}

pub fn infer(a: A, funcs: anytype, effects: anytype, roots: []const bool, initial: anytype) !void {
    return inferConstrained(a, funcs, effects, roots, initial, &.{});
}

// A function may have to revisit a loop even when its callers do not.
// Index direct dependents once. The final dense pass also covers any
// implicit dependency in a summary, so scheduling only affects cost.
const Schedule = struct {
    const Consumers = std.ArrayList(usize);
    pending: []bool,
    callers: []Consumers,
    loads: []Consumers,
    readers: []Consumers,

    fn init(a: A, funcs: anytype, effects: anytype, globals: usize) !Schedule {
        const q = Schedule{
            .pending = try a.alloc(bool, funcs.len),
            .callers = try a.alloc(Consumers, funcs.len),
            .loads = try a.alloc(Consumers, funcs.len),
            .readers = try a.alloc(Consumers, globals),
        };
        @memset(q.pending, true);
        @memset(q.callers, .empty);
        @memset(q.loads, .empty);
        @memset(q.readers, .empty);
        for (funcs, effects, 0..) |d, fx, f| {
            const s = fx.ssa orelse continue;
            for (d.lowered.?.code.items, s.uses) |op, u| switch (op.op) {
                16 => if (op.give != 0) try q.callers[op.arg].append(a, f),
                35 => if (op.aux == 0) try q.readers[op.arg].append(a, f),
                40 => if (u.memory) |defs| {
                    for (defs.callers) |src| try q.loads[src.function].append(a, f);
                },
                else => {},
            };
        }
        return q;
    }

    fn wake(q: Schedule, list: Consumers) void {
        for (list.items) |f| q.pending[f] = true;
    }
};

// Restart from bottom. Filtering at definitions keeps every incoming
// edge, including latches, subject to the same independently proved set.
pub fn inferConstrained(a: A, funcs: anytype, effects: anytype, roots: []const bool, initial: anytype, constraints: []const []u64) !void {
    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const temp = pool.allocator();
    const frames = try temp.alloc(Frame, funcs.len);
    const globals = try temp.alloc(u64, initial.len);
    for (globals, initial) |*g, v| g.* = if (v.lo == v.hi) single(v.lo) else all;
    for (frames, funcs, effects, roots) |*frame, d, fx, external| {
        if (fx.ssa == null and d.lowered != null and d.lowered.?.code.items.len != 0) return;
        frame.* = .{
            .args = try blank(temp, d.params.len, external or d.host),
            .scale_args = try blank(temp, d.params.len, external or d.host),
            .scales = try blank(temp, if (fx.ssa) |s| s.size else 1, false),
            .results = try blank(temp, d.results.len, fx.ssa == null),
            .values = try blank(temp, if (fx.ssa) |s| s.size else 1, false),
        };
        frame.values[0] = all;
        frame.scales[0] = Scales.unknown;
    }
    const queue = try Schedule.init(temp, funcs, effects, globals.len);
    // A single cycle may add a new residue on each traversal. Discard
    // the whole candidate if the work budget expires before closure.
    var dense = true;
    for (0..4 * @bitSizeOf(u64)) |_| {
        var progress = false;
        for (frames, funcs, effects, 0..) |frame, d, fx, f| {
            if (!dense and !queue.pending[f]) continue;
            queue.pending[f] = false;
            var changed = false;
            const s = fx.ssa orelse continue;
            const cfg = fx.graph.?;
            const code = d.lowered.?.code.items;
            const v = frame.values;
            const row: []const u64 = if (constraints.len == 0) &.{} else constraints[f];
            for (cfg.blocks, s.blocks, 0..) |b, block, i| {
                if (!b.reachable or b.start == code.len) continue;
                for (0..s.locals + b.height) |k| {
                    const dest = &v[block.first + k];
                    const exact = &frame.scales[block.first + k];
                    if (dest.* == all and exact.* == Scales.unknown) continue;
                    const allowed = if (row.len == 0) all else row[block.first + k];
                    if (i == 0) merge(exact, if (k < frame.scale_args.len) frame.scale_args[k] else Scales.zero, &changed);
                    if (i == 0) merge(dest, allowed & (if (k < frame.args.len) frame.args[k] else 1), &changed);
                    for (b.incoming) |index| {
                        const edge = cfg.edges[index];
                        if (!cfg.blocks[edge.from].reachable) continue;
                        const id = s.argument(cfg, edge, @intCast(k));
                        var possible = frame.scales[id];
                        var bits = v[id];
                        if (edge.kind == .yes or edge.kind == .no) {
                            const cond = s.blocks[edge.from].condition;
                            possible = Scales.incoming(code, s, cond, edge.kind == .yes, id, possible);
                            var fuel: u8 = 16;
                            const mask = excluded(code, s, cond, edge.kind == .yes, id, &fuel);
                            if (mask != 0) bits &= without(mask);
                        }
                        merge(exact, possible, &changed);
                        merge(dest, allowed & bits & Scales.residues(possible), &changed);
                    }
                }
                for (b.start..b.end) |pc| {
                    const ins = code[pc];
                    const u = s.uses[pc];
                    if (ins.op == 36) {
                        var wrote = false;
                        merge(&globals[ins.arg], v[u.x], &wrote);
                        if (wrote) {
                            queue.wake(queue.readers[ins.arg]);
                            progress = true;
                        }
                    }
                    if (ins.op == 16) {
                        const target = frames[ins.arg];
                        var passed = false;
                        for (u.args, target.scale_args) |arg, *dest| merge(dest, frame.scales[arg], &passed);
                        for (u.args, target.args) |arg, *dest| merge(dest, v[arg], &passed);
                        if (passed) {
                            queue.pending[ins.arg] = true;
                            progress = true;
                        }
                        if (ins.give > 1) for (target.results, 0..) |bits, j| {
                            const projection = s.projections[u.results + j - code.len - 1];
                            merge(&frame.scales[u.results + j], Scales.unknown, &changed);
                            const allowed = if (row.len == 0) all else row[u.results + j];
                            merge(&v[u.results + j], allowed & instantiate(projection.address, u.args, v, globals, bits), &changed);
                        };
                    }
                    if (ins.give == 1) {
                        const possible = Scales.result(code, ins, u, frame.scales);
                        merge(&frame.scales[pc + 1], possible, &changed);
                        if (v[pc + 1] != all) {
                            const observed = if (row.len == 0) all else row[pc + 1];
                            const bits = result(ins, u, s, v, frames, globals) & Scales.residues(possible);
                            merge(&v[pc + 1], bits & observed, &changed);
                        }
                    }
                }
            }
            var returned = false;
            for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
                const pred = cfg.edges[k].from;
                if (!cfg.blocks[pred].reachable) continue;
                for (frame.results, 0..) |*dest, j| {
                    const id = s.returnValue(cfg.edges[k], frame.results.len, j) orelse return;
                    merge(dest, v[id], &returned);
                }
            }
            if (returned) queue.wake(queue.callers[f]);
            if (changed) {
                queue.pending[f] = true;
                queue.wake(queue.loads[f]);
            }
            progress = progress or returned or changed;
        }
        if (progress or !dense) {
            dense = !progress;
            continue;
        }
        for (frames, funcs, effects) |frame, d, *fx| {
            const s = fx.ssa orelse continue;
            const code = d.lowered.?.code.items;
            const slack = try a.alloc(u8, code.len);
            @memset(slack, 0);
            for (code, s.uses, slack) |ins, u, *extra| {
                const shift = @import("opcode.zig").memoryAlignment(ins.op) orelse continue;
                const finish = ins.aux +% (@as(u32, 1) << shift);
                const bits = frame.values[u.x];
                if (bits != 0) extra.* = tail(bits, finish);
            }
            fx.page_slack = slack;
            fx.residues = try a.dupe(u64, frame.values);
        }
        return;
    }
}

// Every possible end must fit before a page boundary on normal return.
// Take the minimum distance to the next multiple of 64 over all residues.
pub fn tail(bits: u64, finish: u32) u8 {
    const ends = std.math.rotl(u64, bits, finish & 63);
    return if (ends & 1 != 0) 0 else @intCast(1 + @clz(ends));
}
