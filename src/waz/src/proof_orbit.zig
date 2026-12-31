//! Close short single-block recurrences over simultaneous SSA arguments.
//! A trackable word is exact or unknown. Opaque loads, calls and vector
//! operations may coexist with the scalar slice that drives the loop.
const std = @import("std");
const Flow = @import("proof_dataflow.zig");
const Graph = @import("flow_ir.zig");
const Op = @import("proof_ir.zig").Op;

const max_slots = 64;
const max_ops = 192;
const Word = ?u32;
const Band = struct {
    low: u32 = std.math.maxInt(u32),
    high: u32 = 0,

    fn include(b: *Band, value: Word) void {
        b.low = @min(b.low, value orelse 0);
        b.high = @max(b.high, value orelse std.math.maxInt(u32));
    }

    fn publish(b: Band, target: *Flow.Bounds) bool {
        if (b.low > b.high or b.high < target.lo or b.low > target.hi) return false;
        if (b.low <= target.lo and target.hi <= b.high) return false;
        target.* = target.restrict(b.low, b.high);
        return true;
    }
};

const Frame = struct {
    first: u32,
    start: u32,
    args: [max_slots]Word = @splat(null),
    values: [max_ops]Word = undefined,

    fn get(frame: *const Frame, id: u32, pc: u32) Word {
        if (id >= frame.first and id - frame.first < max_slots) return frame.args[id - frame.first];
        if (id <= frame.start or id > pc) return null;
        return frame.values[id - frame.start - 1];
    }

    fn evaluate(frame: *const Frame, s: Flow, pc: u32) Word {
        const ins = s.code[pc];
        const u = s.ssa.uses[pc];
        switch (ins.op) {
            65 => return ins.arg,
            69 => return @intFromBool((frame.get(u.x, pc) orelse return null) == 0),
            27 => {
                const test_value = frame.get(u.z, pc) orelse return null;
                return frame.get(if (test_value == 0) u.y else u.x, pc);
            },
            else => {
                const op = Op.fromCode(ins.op) orelse return null;
                const x = frame.get(u.x, pc) orelse return null;
                const y = frame.get(u.y, pc) orelse return null;
                return @import("proof_finite.zig").binary(op, x, y);
            },
        }
    }
};

// Evaluate the entry expressions jointly. Independent choices still
// form a Cartesian product. Two uses of the same SSA input in this
// predecessor must select the same value on a given entry edge.
const Seeds = struct {
    const Axis = struct { id: u32, first: u32, count: usize, stride: usize, boolean: bool };
    const Vector = [16]u32;
    axes: [4]Axis = undefined,
    len: usize = 0,
    count: usize = 1,
    budget: usize = 256,

    fn axis(p: *Seeds, id: u32, lo: u32, hi: u32, boolean: bool) ?Vector {
        const dim = for (p.axes[0..p.len]) |a| {
            if (a.id == id and a.boolean == boolean) break a;
        } else blk: {
            if (hi < lo or p.len == p.axes.len or hi - lo >= 16 / p.count) return null;
            const a = Axis{ .id = id, .first = lo, .count = hi - lo + 1, .stride = p.count, .boolean = boolean };
            p.axes[p.len] = a;
            p.len += 1;
            p.count *= a.count;
            break :blk a;
        };
        var values: Vector = undefined;
        for (&values, 0..) |*v, i| v.* = dim.first + @as(u32, @intCast((i / dim.stride) % dim.count));
        return values;
    }

    fn eval(p: *Seeds, s: Flow, start: u32, id: u32, depth: usize) ?Vector {
        if (id == 0 or depth == 0 or p.budget == 0) return null;
        p.budget -= 1;
        const b = s.after[id];
        if (b.lo == b.hi) return @splat(b.lo);
        if (id > start and id <= s.code.len) {
            const u = s.ssa.uses[id - 1];
            const op = s.code[id - 1].op;
            if (op == 27) {
                const yes = p.eval(s, start, u.x, depth - 1) orelse return null;
                const no = p.eval(s, start, u.y, depth - 1) orelse return null;
                if (u.z == 0) return null;
                const cond = p.eval(s, start, u.z, depth - 1) orelse p.axis(u.z, 0, 1, true) orelse return null;
                var out: Vector = undefined;
                for (&out, cond, yes, no) |*v, c, x, y| v.* = if (c != 0) x else y;
                return out;
            }
            if (Op.fromCode(op)) |binary| {
                const x = p.eval(s, start, u.x, depth - 1) orelse return p.axis(id, b.lo, b.hi, false);
                const y = p.eval(s, start, u.y, depth - 1) orelse return p.axis(id, b.lo, b.hi, false);
                var out: Vector = undefined;
                for (&out, x, y) |*v, a, d| v.* = @import("proof_finite.zig").binary(binary, a, d) orelse return null;
                return out;
            }
        }
        return p.axis(id, b.lo, b.hi, false);
    }
};

fn close(s: Flow, h: usize, entry: Graph.Edge, latch: Graph.Edge) bool {
    const b = s.graph.blocks[h];
    const phi = s.ssa.blocks[h];
    if (b.end - b.start > max_ops or phi.condition == 0) return false;
    if (latch.kind != .yes and latch.kind != .no) return false;
    var initial = Frame{ .first = phi.first, .start = b.start };
    var seeds = Seeds{};
    var choices: [max_slots]struct { slot: u32, values: Seeds.Vector } = undefined;
    var count: usize = 0;
    for (phi.live) |slot| {
        if (slot >= max_slots) return false;
        const id = s.ssa.argument(s.graph, entry, slot);
        if (id == 0) continue;
        const value = s.edgeValue(entry, id);
        if (value.lo == value.hi) {
            initial.args[slot] = value.lo;
        } else if (id <= s.code.len and s.code[id - 1].op == 27) {
            const start = s.graph.blocks[entry.from].start;
            var next = seeds;
            const values = next.eval(s, start, id, 12) orelse continue;
            seeds = next;
            choices[count] = .{ .slot = slot, .values = values };
            count += 1;
        }
    }
    var args: [max_slots]Band = @splat(.{});
    var values: [max_ops]Band = @splat(.{});
    var fuel: usize = 8192;
    // Unknown choices stay unknown. A failed trace publishes nothing.
    for (0..seeds.count) |index| {
        var frame = initial;
        for (choices[0..count]) |c| frame.args[c.slot] = c.values[index];
        while (true) {
            fuel = std.math.sub(usize, fuel, 1 + phi.live.len + (b.end - b.start)) catch return false;
            for (phi.live) |slot| args[slot].include(frame.args[slot]);
            for (b.start..b.end) |pc| {
                const value = frame.evaluate(s, @intCast(pc));
                frame.values[pc - b.start] = value;
                values[pc - b.start].include(value);
            }
            const cond = frame.get(phi.condition, b.end) orelse return false;
            if ((cond != 0) != (latch.kind == .yes)) break;
            var next: [max_slots]Word = @splat(null);
            for (phi.live) |slot| next[slot] = frame.get(s.ssa.argument(s.graph, latch, slot), b.end);
            if (std.mem.eql(Word, &next, &frame.args)) break;
            frame.args = next;
        }
    }
    var changed = false;
    for (phi.live) |slot| changed = args[slot].publish(&s.bounds[phi.first + slot]) or changed;
    for (b.start..b.end) |pc| changed = values[pc - b.start].publish(&s.bounds[pc + 1]) or changed;
    return changed;
}

pub fn refine(s: Flow) bool {
    var changed = false;
    for (s.graph.blocks, 0..) |b, h| {
        if (!b.reachable or h == 0 or b.incoming.len != 2) continue;
        const x = s.graph.edges[b.incoming[0]];
        const y = s.graph.edges[b.incoming[1]];
        const entry = if (x.from == h) y else x;
        const latch = if (x.from == h) x else y;
        if (entry.from < h and latch.from == h and s.graph.blocks[entry.from].reachable)
            changed = close(s, h, entry, latch) or changed;
    }
    return changed;
}
