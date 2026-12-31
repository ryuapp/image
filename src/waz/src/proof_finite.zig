//! Call-sensitive replay of integer SSA. Enumerate small pure domains
//! exactly. For cyclic graphs propagate intervals along forced edges,
//! discarding the entire result on ambiguity or budget exhaustion.
const State = @import("proof.zig").State;
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Op = @import("proof_ir.zig").Op;
const Value = @import("proof.zig").Value;
const Self = @This();

pub const max_args = 5;
const max_words = 512;
const max_depth = 6;
const max_tuples = 4096;
const Interval = struct { lo: u32, hi: u32 };
const Key = [max_args]Interval;
const Memo = struct { input: Key, result: ?Interval };

code: []const Inst,
graph: Graph,
ssa: SSA,
depth: usize,
cost: usize,
cache: [4]Memo = undefined,
used: usize = 0,
next: usize = 0,

pub fn discover(a: std.mem.Allocator, funcs: anytype, effects: anytype) !void {
    // Only callers of already admitted functions are eligible. This
    // also bounds call depth without guessing about recursive edges.
    for (0..max_depth) |_| {
        var changed = false;
        for (funcs, effects) |d, *f| {
            if (f.finite != null or !std.mem.eql(u8, d.results, "\x7f")) continue;
            const body = d.lowered orelse continue;
            const graph = f.graph orelse continue;
            const ssa = f.ssa orelse continue;
            if (ssa.params > max_args or ssa.size > max_words or !graph.summarize) continue;
            for (d.locals) |t| {
                if (t != 0x7f) break;
            } else {
                const spec = recognize(body.code.items, graph, ssa, funcs, effects) orelse continue;
                const entry = try a.create(Self);
                entry.* = spec;
                f.finite = entry;
                changed = true;
            }
        }
        if (!changed) break;
    }
}

fn recognize(code: []const Inst, graph: Graph, ssa: SSA, funcs: anytype, effects: anytype) ?Self {
    var depth: usize = 1;
    var cost: usize = ssa.size;
    for (code) |ins| switch (ins.op) {
        1, 2, 3, 4, 5, 11, 12, 13, 15, 26, 27, 32...34, 65, 69 => {},
        16 => {
            // Loop replay only consumes the range of normal returns. No
            // assumption about purity or correlation between calls.
            if (graph.cyclic) {
                if (!std.mem.eql(u8, funcs[ins.arg].results, "\x7f")) return null;
                continue;
            }
            const child = effects[ins.arg].finite orelse return null;
            if (child.graph.cyclic) return null;
            depth = @max(depth, child.depth + 1);
            cost += child.cost;
            if (depth > max_depth or cost > 1024) return null;
        },
        // Only an immutable, folded i32 initializer is a constant.
        35 => if (ins.aux != 1) return null,
        else => if (Op.fromCode(ins.op) == null) return null,
    };
    return .{ .code = code, .graph = graph, .ssa = ssa, .depth = depth, .cost = cost };
}

pub fn binary(op: Op, x: u32, y: u32) ?u32 {
    const signed_x: i32 = @bitCast(x);
    const signed_y: i32 = @bitCast(y);
    const shift: u5 = @truncate(y);
    return switch (op) {
        .eq => @intFromBool(x == y),
        .ne => @intFromBool(x != y),
        .lt_s => @intFromBool(signed_x < signed_y),
        .lt_u => @intFromBool(x < y),
        .gt_s => @intFromBool(signed_x > signed_y),
        .gt_u => @intFromBool(x > y),
        .le_s => @intFromBool(signed_x <= signed_y),
        .le_u => @intFromBool(x <= y),
        .ge_s => @intFromBool(signed_x >= signed_y),
        .ge_u => @intFromBool(x >= y),
        .add => x +% y,
        .sub => x -% y,
        .mul => x *% y,
        .div_u => if (y == 0) null else x / y,
        .rem_u => if (y == 0) null else x % y,
        .bit_and => x & y,
        .bit_or => x | y,
        .xor => x ^ y,
        .shl => x << shift,
        .shr_s => @bitCast(signed_x >> shift),
        .shr_u => x >> shift,
        .min_u => @min(x, y),
        .max_u => @max(x, y),
    };
}

// A single loop-carried word can determine both its own successor and
// the back-edge test. Interpret that pure SSA slice at exact i32 values.
// A budget limits compiler work only: a partial trace supplies no bound.
const Orbit = struct {
    code: []const Inst,
    ssa: SSA,
    root: u32,
    current: u32,
    fuel: usize = 1536,

    fn word(o: *Orbit, id: u32, depth: u8) ?u32 {
        if (id == o.root) return o.current;
        if (id == 0 or id > o.code.len or depth == 0 or o.fuel == 0) return null;
        o.fuel -= 1;
        const ins = o.code[id - 1];
        const u = o.ssa.uses[id - 1];
        switch (ins.op) {
            65 => return ins.arg,
            69 => return @intFromBool((o.word(u.x, depth - 1) orelse return null) == 0),
            27 => {
                const cond = o.word(u.z, depth - 1) orelse return null;
                return o.word(if (cond != 0) u.x else u.y, depth - 1);
            },
            else => {
                const op = Op.fromCode(ins.op) orelse return null;
                const x = o.word(u.x, depth - 1) orelse return null;
                const y = o.word(u.y, depth - 1) orelse return null;
                return binary(op, x, y);
            },
        }
    }
};

pub fn closeOrbit(s: anytype, h: usize, slot: u32) bool {
    const header = s.ssa.blocks[h];
    const root = header.first + slot;
    const range = &s.bounds[root];
    if (range.lo == range.hi) return false;
    var seed: ?u32 = null;
    var step: ?u32 = null;
    var taken = false;
    for (s.graph.blocks[h].incoming) |k| {
        const e = s.graph.edges[k];
        if (!s.graph.blocks[e.from].reachable) continue;
        const arg = s.ssa.argument(s.graph, e, slot);
        if (arg == 0) return false;
        if (e.from < h) {
            const entry = s.edgeValue(e, arg);
            if (entry.lo != entry.hi or (seed != null and seed.? != entry.lo)) return false;
            seed = entry.lo;
        } else {
            if (e.from != h or step != null or (e.kind != .yes and e.kind != .no)) return false;
            step = arg;
            taken = e.kind == .yes;
        }
    }
    const first = seed orelse return false;
    const update = step orelse return false;
    if (update == root or header.condition == 0) return false;
    var o = Orbit{ .code = s.code, .ssa = s.ssa, .root = root, .current = first };
    var lo = first;
    var hi = first;
    for (0..64) |_| {
        const cond = o.word(header.condition, 24) orelse return false;
        if ((cond != 0) != taken) break;
        const next = o.word(update, 24) orelse return false;
        if (next == first or next == o.current) break;
        lo = @min(lo, next);
        hi = @max(hi, next);
        o.current = next;
    } else return false;
    if (lo < range.lo or hi > range.hi or (lo == range.lo and hi == range.hi)) return false;
    range.* = range.restrict(lo, hi);
    return true;
}

fn constant(comptime Word: type, n: u32) Word {
    return if (Word == u32) n else .{ .lo = n, .hi = n };
}

fn truth(v: anytype) ?bool {
    if (@TypeOf(v) == u32) return v != 0;
    return if (v.lo != 0) true else if (v.hi == 0) false else null;
}

fn apply(p: ?*State, op: Op, x: anytype, y: @TypeOf(x)) ?@TypeOf(x) {
    if (@TypeOf(x) == u32) return binary(op, x, y);
    if (x.lo == x.hi and y.lo == y.hi) return constant(Interval, binary(op, x.lo, y.lo) orelse return null);
    if (@backingInt(op) <= @backingInt(Op.ge_u)) return .{ .lo = 0, .hi = 1 };
    var out = Value{};
    p.?.transferInteger(&out, @backingInt(op), .{ .lo = x.lo, .hi = x.hi }, .{ .lo = y.lo, .hi = y.hi }, x.lo >= y.hi);
    return .{ .lo = out.lo, .hi = out.hi };
}

fn execute(self: *const Self, comptime Word: type, env: anytype, p: ?*State, args: []const Word) ?Word {
    const s = self.ssa;
    var values: [max_words]Word = undefined;
    var budget: usize = 4096;
    const base = s.blocks[0].first;
    @memcpy(values[base..][0..args.len], args);
    @memset(values[base + args.len .. base + s.locals], constant(Word, 0));
    var block: u32 = 0;
    while (true) {
        const b = self.graph.blocks[block];
        const names = s.blocks[block];
        if (Word == Interval) {
            const work = 1 + (b.end - b.start) + s.locals + b.height;
            if (work > budget) return null;
            budget -= work;
        }
        for (b.start..b.end) |pc| {
            const ins = self.code[pc];
            const u = s.uses[pc];
            values[pc + 1] = switch (ins.op) {
                // Local operations already renamed their values in SSA.
                1, 2, 3, 4, 5, 11, 12, 13, 15, 26, 32...34 => continue,
                16 => value: {
                    if (Word == Interval) {
                        const results = env[ins.arg].results;
                        if (results.len != 1) return null;
                        const v = results[0].value;
                        if (v.lo > v.hi) return null;
                        break :value .{ .lo = v.lo, .hi = v.hi };
                    }
                    const child = env[ins.arg].finite orelse return null;
                    if (u.args.len != child.ssa.params) return null;
                    var actual: [max_args]u32 = undefined;
                    for (u.args, 0..) |id, i| actual[i] = if (id != 0) values[id] else return null;
                    break :value child.execute(u32, env, null, actual[0..u.args.len]) orelse return null;
                },
                27 => value: {
                    if (u.x == 0 or u.y == 0 or u.z == 0) return null;
                    if (truth(values[u.z])) |yes| break :value if (yes) values[u.x] else values[u.y];
                    if (Word == u32) unreachable;
                    break :value .{ .lo = @min(values[u.x].lo, values[u.y].lo), .hi = @max(values[u.x].hi, values[u.y].hi) };
                },
                35, 65 => constant(Word, ins.arg),
                69 => value: {
                    if (u.x == 0) return null;
                    if (truth(values[u.x])) |yes| break :value constant(Word, @intFromBool(!yes));
                    if (Word == u32) unreachable;
                    break :value .{ .lo = 0, .hi = 1 };
                },
                else => if (u.x == 0 or u.y == 0) return null else apply(p, Op.fromCode(ins.op) orelse return null, values[u.x], values[u.y]) orelse return null,
            };
        }
        const edge = for (b.outgoing) |e| {
            switch (e.kind) {
                .yes, .no => if (names.condition == 0) return null else if ((truth(values[names.condition]) orelse return null) != (e.kind == .yes)) continue,
                .case, .default => return null,
                else => {},
            }
            break e;
        } else return null;
        const next = self.graph.blocks[edge.to];
        if (next.start == self.code.len) {
            const id = s.returnValue(edge, 1, 0) orelse return null;
            return if (id == 0) null else values[id];
        }
        if (Word == u32 and edge.to <= block) return null;
        // A self-edge may permute arguments. Read every source before
        // replacing any name at the loop header.
        const dest = values[s.blocks[edge.to].first..][0 .. s.locals + next.height];
        var scratch: [max_words]Word = undefined;
        const parallel = Word == Interval and edge.to == block;
        const incoming = if (parallel) scratch[0..dest.len] else dest;
        for (incoming, 0..) |*slot, k| {
            const id = s.argument(self.graph, edge, @intCast(k));
            if (id == 0) return null;
            slot.* = values[id];
        }
        if (parallel) @memcpy(dest, incoming);
        block = edge.to;
    }
}

fn enumerate(self: *const Self, effects: anytype, key: Key, count: usize) ?Interval {
    var args: [max_args]u32 = undefined;
    const input = key[0..self.ssa.params];
    for (input, 0..) |span, i| args[i] = span.lo;
    var out = Interval{ .lo = std.math.maxInt(u32), .hi = 0 };
    for (0..count) |_| {
        const result = self.execute(u32, effects, null, args[0..input.len]) orelse return null;
        out.lo = @min(out.lo, result);
        out.hi = @max(out.hi, result);
        for (input, 0..) |span, i| {
            if (args[i] < span.hi) {
                args[i] += 1;
                break;
            }
            args[i] = span.lo;
        }
    }
    return out;
}

// Return summaries may already have restricted operands that remain on
// the stack. Only immutable words on the current path can narrow them.
pub fn atCall(self: *Self, ctx: anytype, p: *State, args: []const Value) ?Interval {
    if (args.len != self.ssa.params) return null;
    var narrowed: [max_args]Value = undefined;
    for (args, 0..) |arg, i| narrowed[i] = p.atExit(arg);
    return self.bounds(ctx, p, narrowed[0..args.len]);
}

// Cache by value intervals only. No expression, mutable memory or
// caller-specific facts survive this invocation.
pub fn bounds(self: *Self, ctx: anytype, p: *State, args: []const Value) ?Interval {
    if (args.len != self.ssa.params) return null;
    var key: Key = @splat(.{ .lo = 0, .hi = 0 });
    // Mutable summaries change between analysis rounds. Never cache them.
    if (self.graph.cyclic) {
        for (args, 0..) |arg, i| {
            if (arg.lo > arg.hi) return null;
            key[i] = .{ .lo = arg.lo, .hi = arg.hi };
        }
        return self.execute(Interval, ctx.old, p, key[0..args.len]);
    }
    var count: usize = 1;
    for (args, 0..) |arg, i| {
        if (arg.lo > arg.hi or arg.hi - arg.lo >= max_tuples / count) return null;
        count *= arg.hi - arg.lo + 1;
        key[i] = .{ .lo = arg.lo, .hi = arg.hi };
    }
    if (count * self.cost > 512 * 1024) return null;
    for (self.cache[0..self.used]) |entry| if (std.meta.eql(entry.input, key)) return entry.result;
    const result = self.enumerate(ctx.effects, key, count);
    self.cache[self.next] = .{ .input = key, .result = result };
    self.used = @min(self.used + 1, self.cache.len);
    self.next = (self.next + 1) % self.cache.len;
    return result;
}
