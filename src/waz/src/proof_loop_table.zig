//! Recover initialized cells on the regular exit of a counted loop.
//! Only the guaranteed prefix is materialized. The body itself cannot
//! rely on completion of a future iteration.
const std = @import("std");
const proof = @import("proof.zig");
const Flow = @import("proof_dataflow.zig");
const Address = @import("ssa_address.zig");
const Iteration = @import("proof_iteration.zig");
const bit = @import("inference.zig").bit;
const Table = @This();

fields: []const Field,
extents: []const Extent,

// Successful stores imply a lower bound on memory size even when the
// values they wrote are opaque or may have been overwritten since. This
// certificate never says anything about the contents or lifetime of a slot.
const Extent = struct {
    mem: u32,
    base: proof.Value,
    minimum: u64,
    stride: u32,
    first_end: u64,
    trip_limit: u32,
    length: ?*const proof.Expr,

    fn infer(w: Writer, mem: u32, capacity: u64, base: proof.Value, offset: u32, count: u32, limit: u32, length: ?*const proof.Expr) ?Extent {
        const modulus = @as(u64, 1) << 32;
        const end = @as(u64, offset) + w.width;
        if (end > capacity or count == 0 or limit < count or w.stride == 0) return null;
        const min = end + @as(u64, count - 1) * w.stride;
        if (min > capacity or base.lo > capacity - min) return null;
        const max = end + @as(u64, limit - 1) * w.stride;
        // Every successful effective address is in [offset, capacity-width].
        // Consecutive addresses differ by stride modulo 2^32. Either the
        // entry bounds suffice for all laps, or even the greatest possible
        // store address cannot wrap when advanced by one stride. Equality
        // in the latter test allows a wrap to zero and is not sufficient.
        if (max > modulus - base.hi and capacity - w.width + w.stride >= modulus) return null;
        // The final effective address includes all advances and its
        // field's complete width. The first lap is already paid for.
        const available = capacity - base.lo - end;
        return .{
            .mem = mem,
            .base = .{ .lo = base.lo, .hi = base.hi, .expr = base.expr, .alignment = base.zeros() },
            .minimum = min,
            .stride = w.stride,
            .first_end = end,
            .trip_limit = @intCast(@min(limit, 1 + available / w.stride)),
            // A 4 GiB endpoint can be a scalar fact, but cannot serve as
            // a positive i32 byte count.
            .length = if (@min(max, capacity) < modulus) length else null,
        };
    }

    fn publish(e: Extent, p: *proof.State) !void {
        if (!p.report.use_prior) return;
        try p.remember(e.mem, e.base, e.minimum);
        const length = e.length orelse return;
        // max(n, 1) <= trip_limit is also an upper bound on n. Do not
        // transfer the positive minimum of the trip count to the input.
        var n = p.guardedBounds(length);
        try p.constrain(n, 0, e.trip_limit);
        n.intersect(0, e.trip_limit);
        const one = try p.literal(1);
        // A zero bound still executes the first store in a do/while.
        // The tail of the last record may have unwritten padding.
        const trips = if (n.lo != 0) n else try p.select(n, one, try p.binary(75, n, one));
        const advance = try p.binary(108, try p.binary(107, trips, one), try p.literal(e.stride));
        const bytes = try p.binary(106, advance, try p.literal(@intCast(e.first_end)));
        try p.range(e.mem, e.base, bytes);
    }
};

const Field = struct {
    mem: u32,
    base: proof.Value,
    stride: u32,
    offset: u32,
    width: u32,
    count: u32,
    ceiling: u32,
    length: ?*const proof.Expr,
    value: proof.Value,

    fn publish(f: Field, p: *proof.State) !void {
        const i = p.cells.items.len;
        _ = try p.retainCell(f.mem, f.base, f.offset, f.width, f.value);
        if (p.cells.items.len > i and (f.count > 1 or f.length != null)) {
            p.cells.items[i].length = f.length;
            p.cells.items[i].series = .{
                .stride = f.stride,
                .count = f.count,
                .ceiling = f.ceiling,
                .lo = f.value.lo,
                .hi = f.value.hi,
                .zeros = f.value.zeros(),
            };
        }
    }
};

// The index is independent for each writer. Cancelling it would only
// establish disjointness within a single iteration.
const Writer = struct {
    root: Address,
    stride: u32,
    width: u32,
    pc: usize,
    group: Iteration.Mask = 0,

    fn integer(w: Writer, s: Flow) bool {
        return switch (s.code[w.pc].op) {
            54, 58...62 => true,
            else => false,
        };
    }

    fn describe(it: *Iteration, pc: usize, index: u32, increment: u32) ?Writer {
        const s = it.flow;
        const ins = s.code[pc];
        const shift = @import("opcode.zig").memoryAlignment(ins.op) orelse return null;
        return affine(it, pc, s.ssa.uses[pc].x, ins.aux, @as(u32, 1) << shift, index, increment);
    }

    fn affine(it: *Iteration, pc: usize, id: u32, off: u32, width: u32, index: u32, increment: u32) ?Writer {
        const addr = it.form(it.flow.graph.block_at[pc], id, off) orelse return null;
        var root = Address{ .bias = addr.bias };
        var stride: u32 = 0;
        for (addr.terms[0..addr.len]) |term| {
            if (term.id == index) {
                // The ranking index starts at zero.
                stride +%= term.scale *% increment;
                continue;
            }
            // An independent pointer may advance alongside the counter.
            // Keep its initial value in the root and its update in stride.
            const delta = it.delta(term.id) orelse return null;
            stride +%= term.scale *% delta;
            root.insert(term.id, term.scale) catch return null;
        }
        return .{ .root = root, .stride = stride, .width = width, .pc = pc };
    }

    fn disjoint(a: Writer, b: Writer, limit: u32) bool {
        if (!a.root.sameTerms(&b.root)) return false;
        const d = b.root.bias -% a.root.bias;
        const gap = @import("proof_affine.zig").Separation{
            .bias = d,
            .bits = @min(@ctz(a.stride), @ctz(b.stride)),
        };
        if (gap.disjoint(b.width, a.width)) return true;

        // For e.g. 12-byte records, use the largest possible trip count
        // to rule out a collision across the memory32 wrap boundary.
        if (a.stride != b.stride) return false;
        return a.before(b, d, limit) or b.before(a, 0 -% d, limit);
    }

    fn before(a: Writer, b: Writer, d: u32, limit: u32) bool {
        if (d < a.width or d >= a.stride or b.width > a.stride - d) return false;
        return @as(u64, limit - 1) * a.stride + d + b.width <= 1 << 32;
    }
};

// Translate the callee's may-writes into the same iteration coordinates
// as ordinary stores. A call never counts as a guaranteed initialization.
// Check its entire footprint over every lap, including neighbouring records.
fn preserves(it: *Iteration, field: Writer, mem: u32, pc: usize, callee: *const @import("inference.zig").Summary, index: u32, increment: u32, limit: u32) bool {
    const m = callee.mutations;
    if (!m.analyzed or m.unknown & bit(mem) != 0) return false;
    const args = it.flow.ssa.uses[pc].args;
    for (m.writes.items) |w| {
        if (w.memory != mem) continue;
        var offset = w.offset;
        var width = w.width;
        const param = w.param orelse blk: {
            const range = w.relative orelse return false;
            offset +%= range.first;
            width = std.math.add(u32, width, range.last - range.first) catch return false;
            break :blk range.arg;
        };
        if (param >= args.len) return false;
        const other = Writer.affine(it, pc, args[param], offset, width, index, increment) orelse return false;
        if (!field.disjoint(other, limit)) return false;
    }
    return true;
}

pub fn infer(s: Flow, p: *proof.State, start: usize, end: usize, ctx: anytype, memories: anytype) !?*const Table {
    var it = Iteration.init(s, start, end) orelse return null;
    const phi = s.ssa.blocks[it.header];
    const cond = s.ssa.blocks[it.tail].condition;
    if (cond == 0 or cond > s.code.len) return null;
    const op = s.code[cond - 1].op;
    if (op != 73 and op != 75) return null;
    const comparison = s.ssa.uses[cond - 1];
    const next = if (op == 73) comparison.x else comparison.y;
    const stop = if (op == 73) comparison.y else comparison.x;
    const bound = s.bounds[stop];
    const step = it.form(it.tail, next, 0) orelse return null;
    if (step.bias == 0 or step.len != 1 or step.terms[0].scale != 1) return null;
    const index = step.terms[0].id;
    const slot = it.local(index) orelse return null;
    if (p.locals[slot].hi != 0 or s.ssa.argument(s.graph, it.latch, slot) != next) return null;
    // Index starts at zero. The latch tests the incremented value.
    // Retain the guaranteed prefix, but check interference through
    // the *last possible* iteration, even if the bound varies.
    if (bound.hi <= step.bias or bound.hi - 1 > std.math.maxInt(u32) - step.bias) return null;
    // Only the invariant bound is a name for the number of initialized
    // records on the normal exit. A changing bound gives a minimum only.
    const length = blk: {
        if (step.bias != 1 or bound.lo == bound.hi) break :blk null;
        const limit_expr = it.form(it.tail, stop, 0) orelse break :blk null;
        if (limit_expr.len != 1 or limit_expr.bias != 0 or limit_expr.terms[0].scale != 1) break :blk null;
        const id = limit_expr.terms[0].id;
        const arg = it.local(id) orelse break :blk null;
        const change = it.delta(id) orelse break :blk null;
        if (change != 0) break :blk null;
        break :blk p.locals[arg].expr;
    };
    const count = 1 + (bound.lo -| 1) / step.bias;
    if (count < 2 and length == null) return null;
    const limit = 1 + (bound.hi - 1) / step.bias;
    var blocked: u64 = 0;
    var calls: [proof.State.cell_limit]usize = undefined;
    var call_count: usize = 0;
    var writers: [proof.State.cell_limit]Writer = undefined;
    var defined: [Iteration.max_blocks]Iteration.Mask = @splat(0);
    var n: usize = 0;
    for (s.code[start..end], start..) |ins, pc| {
        const block = s.graph.block_at[pc];
        if (!s.graph.blocks[block].reachable) continue;
        if (ins.op == 16 and ctx.effects[ins.arg].stores != 0) {
            if (call_count == calls.len) {
                blocked |= ctx.effects[ins.arg].stores;
            } else {
                calls[call_count] = pc;
                call_count += 1;
            }
        }
        if (!ins.writesMemory()) continue;
        if (memories[ins.arg].host or n == writers.len) return null;
        var w = Writer.describe(&it, pc, index, step.bias) orelse {
            blocked |= bit(ins.arg);
            continue;
        };
        // Equal stores in opposite arms define one field. Do not count
        // merely overlapping destinations as definitions of that field.
        w.group = @as(Iteration.Mask, 1) << @intCast(n);
        for (writers[0..n]) |prior| {
            if (s.code[prior.pc].arg != ins.arg or prior.width != w.width or prior.stride != w.stride) continue;
            if (!prior.root.equal(&w.root)) continue;
            w.group = prior.group;
            break;
        }
        defined[block - it.header] |= w.group;
        writers[n] = w;
        n += 1;
    }
    if (n == 0) return null;
    var guaranteed = it.coverage(&defined);
    var fields: std.ArrayList(Field) = .empty;
    var extents: std.ArrayList(Extent) = .empty;
    candidate: for (writers[0..n]) |w| {
        if (guaranteed & w.group == 0) continue;
        guaranteed &= ~w.group;
        const store = s.code[w.pc];
        if (w.stride == 0) continue;
        // The static offset must fit below every successful destination,
        // even when different arms split the bias differently.
        var offset = store.aux;
        for (writers[0..n]) |other| {
            if (other.group == w.group) offset = @min(offset, s.code[other.pc].aux);
        }
        var base = try p.literal(w.root.bias -% offset);
        for (w.root.terms[0..w.root.len]) |term| {
            const x = p.locals[term.id - phi.first];
            if (x.expr == null and x.hi != x.lo) continue :candidate;
            const part = if (term.scale == 1) x else try p.binary(108, x, try p.literal(term.scale));
            base = if (base.hi == 0) part else try p.binary(106, base, part);
        }
        if (p.report.use_prior and store.arg < p.ceilings.len) {
            const capacity = @as(u64, p.ceilings[store.arg]) << 16;
            if (Extent.infer(w, store.arg, capacity, base, offset, count, limit, length)) |extent| {
                try extents.append(p.report.a, extent);
            }
        }
        if (blocked & bit(store.arg) != 0 or !w.integer(s)) continue;
        // A repeated store to the same lane must replace it completely.
        if (w.stride % w.width != 0) continue;
        for (calls[0..call_count]) |pc| {
            const callee = s.code[pc].arg;
            if (ctx.effects[callee].stores & bit(store.arg) == 0) continue;
            if (!preserves(&it, w, store.arg, pc, &ctx.old[callee], index, step.bias, limit)) continue :candidate;
        }
        var v = s.bounds[s.ssa.uses[w.pc].y];
        for (writers[0..n]) |other| {
            if (other.pc == w.pc or s.code[other.pc].arg != store.arg) continue;
            if (other.group == w.group) {
                if (!other.integer(s)) continue :candidate;
                v.join(s.bounds[s.ssa.uses[other.pc].y]);
                continue;
            }
            if (!w.disjoint(other, limit)) continue :candidate;
        }
        if (w.width < 4 and v.hi >= @as(u32, 1) << @intCast(w.width * 8)) continue;
        if (v.lo == 0 and v.hi == std.math.maxInt(u32) and v.zeros == 0) continue;
        // Keep the maximum alias envelope representable. Without that
        // bound a later store might touch a lane beyond the static prefix.
        const capacity = 1 + (std.math.maxInt(u32) - w.width) / w.stride;
        if (count < 2 and limit > capacity) continue;
        try fields.append(p.report.a, .{
            .mem = store.arg,
            .base = base,
            .stride = w.stride,
            .offset = offset,
            .width = w.width,
            .count = @min(count, capacity),
            .ceiling = @min(limit, capacity),
            .length = if (limit <= capacity) length else null,
            .value = .{ .lo = v.lo, .hi = v.hi, .alignment = v.zeros },
        });
    }
    if (fields.items.len == 0 and extents.items.len == 0) return null;
    const t = try p.report.a.create(Table);
    t.* = .{ .fields = fields.items, .extents = extents.items };
    return t;
}

pub fn publish(t: *const Table, p: *proof.State) !void {
    for (t.extents) |e| try e.publish(p);
    for (t.fields) |f| try f.publish(p);
}

test "finite record separation ends at the first wrap onto another field" {
    const a = Writer{ .root = .{}, .stride = 12, .width = 4, .pc = 0 };
    const b = Writer{ .root = .{ .bias = 4 }, .stride = 12, .width = 1, .pc = 1 };
    const first_wrap = @divFloor(1 << 32, 12);
    try std.testing.expect(a.disjoint(b, first_wrap));
    try std.testing.expect(b.disjoint(a, first_wrap));
    try std.testing.expect(!a.disjoint(b, first_wrap + 1));
    try std.testing.expect(!b.disjoint(a, first_wrap + 1));
}

test "a successful progression ends at its final byte, never after an address wrap" {
    const cap = @as(u64, 1) << 32;
    var w = Writer{ .root = .{}, .stride = 12, .width = 4, .pc = 0 };
    const first = proof.Value{ .lo = 65536 - 44, .hi = 65536 - 44 };
    const last = Extent.infer(w, 0, 65536, first, 4, 4, 4, null).?;
    try std.testing.expectEqual(44, last.minimum);
    try std.testing.expect(Extent.infer(w, 0, 65536, first, 5, 4, 4, null) == null);
    try std.testing.expect(Extent.infer(w, 0, 65536, first, 4, 0, 4, null) == null);
    // A 4 GiB extent from address zero is valid. Do not narrow that
    // endpoint to a zero byte width or count another iteration at zero.
    w.stride = 4;
    const zero = proof.Value{ .hi = 0 };
    const exact = Extent.infer(w, 0, cap, zero, 0, 1 << 30, 1 << 30, null).?;
    try std.testing.expectEqual(cap, exact.minimum);
    try std.testing.expect(Extent.infer(w, 0, cap, zero, 0, 1 << 30, (1 << 30) + 1, null) == null);
    // 65532 -> 0 is possible even in a single-page memory. The
    // minimum prefix fits, but the dynamic endpoint cannot be used.
    w.stride = @intCast(cap - 65532);
    try std.testing.expect(Extent.infer(w, 0, 65536, .{}, 0, 1, 2, null) == null);
    w.stride = std.math.maxInt(u32);
    try std.testing.expect(Extent.infer(w, 0, cap, zero, 0, 1, std.math.maxInt(u32), null) == null);
}

test "a do while extent includes the first store for zero trips and no tail padding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    const w = Writer{ .root = .{}, .stride = 12, .width = 4, .pc = 0 };
    for ([_]u32{ 0, 1, 2, 77 }) |n| {
        var p = try proof.State.init(&report, "count", 0, 0);
        var pages = [_]u32{0};
        var ceilings = [_]u32{2};
        p.pages = &pages;
        p.ceilings = &ceilings;
        const base = try p.literal(128);
        const length = try p.literal(n);
        const e = Extent.infer(w, 0, 2 << 16, base, 4, 1, 77, length.expr).?;
        try e.publish(&p);
        try std.testing.expectEqual(1, p.ranges.items.len);
        const bytes = p.guardedBounds(p.ranges.items[0].width);
        try std.testing.expectEqual((n -| 1) * 12 + 8, bytes.lo);
        try std.testing.expectEqual(bytes.lo, bytes.hi);
        try std.testing.expectEqual(0, p.cells.items.len);
    }
}

test "inverting a completed progression preserves a possibly zero input bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var report = proof.Report{ .a = arena.allocator() };
    const w = Writer{ .root = .{}, .stride = 12, .width = 4, .pc = 0 };
    for ([_]bool{ false, true }) |prior| {
        report.use_prior = prior;
        var p = try proof.State.init(&report, "limit", 1, 1);
        var pages = [_]u32{1};
        var ceilings = [_]u32{1};
        p.pages = &pages;
        p.ceilings = &ceilings;
        const base = try p.literal(128);
        const n = try p.get(0);
        const e = Extent.infer(w, 0, 65536, base, 4, 1, std.math.maxInt(u32), n.expr).?;
        try std.testing.expectEqual(5451, e.trip_limit);
        try e.publish(&p);
        const after = try p.get(0);
        try std.testing.expectEqual(0, after.lo);
        try std.testing.expectEqual(if (prior) @as(u32, 5451) else std.math.maxInt(u32), after.hi);
    }
}

test "a branched loop must initialize each record on every path with a common cursor update" {
    const Body = @import("stack_ir.zig");
    const Fixture = struct {
        fn get(b: *Body, slot: u32) !void {
            try b.add(32, 0, 1);
            b.last().arg = slot;
        }
        fn literal(b: *Body, value: u32) !void {
            try b.add(65, 0, 1);
            b.last().arg = value;
        }
        fn increment(b: *Body, slot: u32, amount: u32) !void {
            try get(b, slot);
            try literal(b, amount);
            try b.add(106, 2, 1);
        }
    };
    const Case = enum { both, missing, other_field, different_step, overwrite, second_latch };
    for (std.meta.tags(Case)) |scenario| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Locals are the advancing pointer, length, branch input and counter.
        var b = Body{ .extra = .{ .a = a } };
        try b.add(3, 0, 0);
        try Fixture.get(&b, 2);
        try b.add(4, 1, 0);
        if (scenario == .second_latch) {
            try Fixture.get(&b, 2);
            try b.add(13, 1, 0);
            b.last().arg = 1;
        }
        try Fixture.get(&b, 0);
        try Fixture.literal(&b, 17);
        try b.add(54, 2, 0);
        b.last().aux = 4;
        if (scenario == .different_step) {
            try Fixture.increment(&b, 0, 4);
            try b.add(33, 1, 0);
        }
        try b.add(5, 0, 0);
        if (scenario != .missing) {
            try Fixture.increment(&b, 0, if (scenario == .other_field) 8 else 4);
            try Fixture.literal(&b, 29);
            try b.add(54, 2, 0);
        }
        try b.add(11, 0, 0);
        if (scenario == .overwrite) {
            try Fixture.get(&b, 0);
            try Fixture.literal(&b, 255);
            try b.add(58, 2, 0);
            b.last().aux = 19;
        }
        try Fixture.increment(&b, 0, 12);
        try b.add(33, 1, 0);
        try Fixture.increment(&b, 3, 1);
        try b.add(34, 1, 1);
        b.last().arg = 3;
        try Fixture.get(&b, 1);
        try b.add(73, 2, 1);
        try b.add(13, 1, 0);
        try b.add(11, 0, 0);

        const graph = try @import("flow_ir.zig").init(a, &b);
        const code = b.code.items;
        var ssa = (try @import("ssa_ir.zig").init(a, graph, code, 4, 0)).?;
        ssa.params = 3;
        const bounds = try a.alloc(Flow.Bounds, ssa.size);
        @memset(bounds, .{});
        for (code, 0..) |ins, pc| {
            if (ins.op == 65) bounds[pc + 1] = .{ .lo = ins.arg, .hi = ins.arg };
            if (ins.op == 73) bounds[ssa.uses[pc].y] = .{ .hi = 256 };
        }
        const s = Flow{ .ssa = ssa, .graph = graph, .code = code, .bounds = bounds, .after = bounds, .prior = false };
        var report = proof.Report{ .a = a };
        var p = try proof.State.init(&report, "records", 4, 3);
        const base = try p.get(0);
        p.locals[1] = try p.symbolic(.{ .hi = 256 });
        const Context = struct { effects: []const struct { stores: u64 }, old: []const @import("inference.zig").Summary = &.{} };
        const ctx = Context{ .effects = &.{.{ .stores = 0 }} };
        const memories = [_]struct { host: bool }{.{ .host = false }};
        const result = try infer(s, &p, 1, code.len - 1, ctx, &memories);
        if (scenario != .both) {
            try std.testing.expect(result == null);
            continue;
        }
        try (result orelse return error.MissingSeries).publish(&p);
        const index = try p.symbolic(.{});
        try p.assume(try p.binary(73, index, p.locals[1]), true);
        const selected = try p.binary(106, base, try p.binary(108, index, try p.literal(12)));
        const value = try @import("proof_cells.zig").lookup(&p, 0, selected, 4, 4);
        try std.testing.expectEqual(17, value.?.lo);
        try std.testing.expectEqual(29, value.?.hi);
    }
}
