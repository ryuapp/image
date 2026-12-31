//! Compute a post-fixed point over the assignments in a structured loop.
//! A load may only contribute a value after its source is known invariant.
const std = @import("std");
const proof = @import("proof.zig");
const cells = @import("proof_cells.zig");
const literal = @import("proof_loop.zig").literal;
const inference = @import("inference.zig");
const Context = inference.Context;
const GlobalMask = inference.GlobalMask;
const bit = inference.bit;
const globalBit = inference.globalBit;
const Inst = @import("stack_ir.zig").Inst;
const Value = proof.Value;
const umax = std.math.maxInt(u32);

pub fn mergeLocal(dest: *Value, x: Value) void {
    if (std.meta.eql(dest.*, x)) return;
    const first = dest.*;
    dest.* = first.summary();
    dest.join(x);
    dest.lower = proof.Lower.common(first, x);
    dest.nonzero_borrow = Value.nonzeroBorrow(first, x);
    if (first.expr == x.expr) dest.expr = first.expr;
    if (first.below == x.below) dest.below = first.below;
    dest.borrow = Value.commonBorrow(first.borrow, x.borrow, .identity);
}
pub fn invalidateContents(p: *proof.State, stores: u64) void {
    if (stores == 0) return;
    var i = p.cells.items.len;
    while (i != 0) {
        i -= 1;
        if (bit(p.cells.items[i].mem) & stores != 0) _ = p.cells.swapRemove(i);
    }
}

// Meet every assignment, including nested loops, with the entry values.
// Only a post-fixed point can be used at the header. Forget expression
// identities: the same instruction may compute a new value each trip.
fn loopValue(x: Value) Value {
    var v = x.summary();
    v.borrow = x.borrow;
    return v;
}
// The first pass ignores cells in possibly modified memories. It can
// filter them in place using every potential write. Even if an early
// round was too narrow, the final invariant round checks all stores
// again. Aborted passes fall back to the complete memory write mask.
fn loopClobber(p: *proof.State, ins: Inst, stack: []const Value, ctx: Context, memories: anytype) !void {
    if (p.cells.items.len == 0) return;
    if (ins.op == 16) {
        const stores = ctx.effects[ins.arg].stores;
        if (stores == 0) return;
        const m = ctx.old[ins.arg].mutations;
        if (!m.analyzed) return invalidateContents(p, stores);
        invalidateContents(p, m.unknown);
        for (m.writes.items) |write| {
            const base = try write.address(p, stack, ctx.old[ins.arg].args.len);
            p.invalidateCells(write.memory, base, write.offset, write.width);
        }
        return;
    }
    if (!ins.writesMemory()) return;
    if (memories[ins.arg].host) return p.cells.clearRetainingCapacity();
    if (@import("opcode.zig").memoryAlignment(ins.op)) |shift| {
        if (stack.len < 2) return invalidateContents(p, bit(ins.arg));
        const addr = stack[stack.len - 2];
        const width = @as(u32, 1) << shift;
        switch (ins.op) {
            54, 58...62 => cells.loopStore(p, ins.arg, addr, ins.aux, width, stack[stack.len - 1]),
            else => p.invalidateCells(ins.arg, addr, ins.aux, width),
        }
    } else {
        if (stack.len < 3) return invalidateContents(p, bit(ins.arg));
        p.invalidateCells(ins.arg, stack[stack.len - 3], 0, stack[stack.len - 1].hi);
    }
}

// A write on a path that only exits this loop cannot reach its header.
// Walk backwards from the header, stopping at the region boundary so
// re-entry via an enclosing loop never counts as a local backedge.
fn headerIdentities(p: *proof.State, saved: []Value, body: []const Inst, graph: @import("flow_ir.zig"), start: usize) !void {
    const header = graph.block_at[start];
    const last = graph.block_at[start + body.len];
    if (header == last) return;
    const a = p.report.a;
    const seen = try a.alloc(bool, last - header + 1);
    defer a.free(seen);
    const work = try a.alloc(u32, seen.len);
    defer a.free(work);
    @memset(seen, false);
    seen[0] = true;
    work[0] = header;
    var n: usize = 1;
    while (n != 0) {
        n -= 1;
        for (graph.blocks[work[n]].incoming) |i| {
            const from = graph.edges[i].from;
            if (from < header or from > last or seen[from - header]) continue;
            seen[from - header] = true;
            work[n] = from;
            n += 1;
        }
    }
    const modified = try a.alloc(bool, saved.len);
    defer a.free(modified);
    @memset(modified, false);
    for (body, start..) |ins, pc| {
        if (ins.op != 33 and ins.op != 34) continue;
        if (seen[graph.block_at[pc] - header]) modified[ins.arg] = true;
    }
    for (saved, p.locals, modified) |*dest, entry, changes| {
        if (changes) continue;
        // Only preserve the numeric word. A call may invalidate a borrow
        // or change memory contents even when the local is unchanged.
        if (entry.expr) |id| dest.expr = id;
        dest.intersect(entry.lo, entry.hi);
        dest.alignment = @max(dest.alignment, entry.zeros());
    }
}

pub fn infer(p: *proof.State, saved: []Value, body: []const Inst, ctx: Context, memories: anytype, stores: u64, changed_globals: GlobalMask, start: usize, solution: ?@import("proof_dataflow.zig")) !void {
    if (solution) |s| try @import("proof_induction.zig").conserve(s, start, p, saved);
    const stable = try iterate(p, saved, body, ctx, memories, stores, changed_globals, start, solution);
    try headerIdentities(p, saved, body, ctx.effects[ctx.at].graph.?, start);
    if (!stable) return invalidateContents(p, stores);
    // Retained cells are untouched or cover every complete replacement.
    // A second pass can now use them without circular justification.
    var preserved: u64 = 0;
    for (p.cells.items) |cell| preserved |= bit(cell.mem) & stores;
    if (preserved == 0) return;
    for (body) |ins| if (cells.Read.decode(ins.op) != null and preserved & bit(ins.arg) != 0) {
        _ = try iterate(p, saved, body, ctx, memories, 0, changed_globals, start, solution);
        break;
    };
}

// The SSA solution supplies edge-sensitive numeric facts. This pass
// supplements them with symbolic cells and live borrows that cannot
// cross a local redefinition or a basic block boundary unchanged.
fn iterate(p: *proof.State, saved: []Value, body: []const Inst, ctx: Context, memories: anytype, stores: u64, changed_globals: GlobalMask, start: usize, solution: ?@import("proof_dataflow.zig")) !bool {
    const globals = ctx.globals;
    var locals: [256]Value = undefined;
    if (saved.len > locals.len or body.len > 4096) return false;
    for (p.locals, 0..) |v, j| locals[j] = loopValue(v);
    var written: [256]bool = @splat(false);
    for (body) |ins| if (ins.op == 33 or ins.op == 34) {
        written[ins.arg] = true;
    };
    // A prefix read is still the value at the outer header. After
    // crossing a nested loop a syntactically later assignment can reach
    // it, so fall back to the whole-loop envelope at that point.
    var narrowed = false;
    for (0..12) |round| {
        var assigned: [256]bool = @splat(false);
        var definitions: [256]Value = undefined;
        var owner: [256]?u32 = @splat(null);
        const graph = ctx.effects[ctx.at].graph.?;
        var changed = false;
        // Widening helps find a post-fixed point, but its artificial
        // extrema need not occur on any edge. Collect the image of
        // this round separately and consume it only after convergence.
        var image: [256]struct { lo: u32, hi: u32 } = undefined;
        for (p.locals, 0..) |v, i| image[i] = .{ .lo = v.lo, .hi = v.hi };
        var stack: [64]Value = undefined;
        var n: usize = 0;
        for (body, 0..) |ins, pc| {
            if (ins.op <= 15) {
                if (ins.op == 3) assigned = written;
                // Values below a structured control boundary are unknown.
                n = 0;
                continue;
            }
            if (stores != 0) try loopClobber(p, ins, stack[0..n], ctx, memories);
            const x: Value = if (n > 0) stack[n - 1] else .{};
            const y: Value = if (n > 1) stack[n - 2] else .{};
            const z: Value = switch (ins.op) {
                16 => blk: {
                    // Replay only deterministic integer helpers. A loop
                    // may change a global between any two invocations.
                    const results = ctx.old[ins.arg].results;
                    const fallback = if (results.len == 1) results[0].value.summary() else Value{};
                    const helper = ctx.effects[ins.arg].expression orelse break :blk fallback;
                    if (helper.reads_mutable or helper.params > n) break :blk fallback;
                    var args: [24]Value = undefined;
                    for (stack[n - helper.params .. n], 0..) |arg, i| {
                        args[i] = try p.symbolic(arg);
                    }
                    break :blk try helper.eval(p, ctx, args[0..helper.params]);
                },
                32 => blk: {
                    const j = ins.arg;
                    var v = if (owner[j] == graph.block_at[start + pc]) definitions[j] else locals[j];
                    if (!assigned[j]) {
                        const header = saved[j];
                        // For a solved recurrence use its interval directly.
                        // A provisional interval would grow one step per
                        // round and force widening of dependent assignments.
                        if (header.hi != umax or header.lo != 0) {
                            v.lo = header.lo;
                            v.hi = header.hi;
                        }
                        v.alignment = @max(v.zeros(), header.zeros());
                        if (header.span) |s| if (v.span == null or (v.span.?.memory == s.memory and v.span.?.bytes < s.bytes)) {
                            v.span = s;
                        };
                    }
                    if (solution) |sol| sol.refineRead(start + pc, &v);
                    break :blk v;
                },
                33, 34 => blk: {
                    assigned[ins.arg] = true;
                    definitions[ins.arg] = loopValue(x);
                    owner[ins.arg] = graph.block_at[start + pc];
                    image[ins.arg].lo = @min(image[ins.arg].lo, x.lo);
                    image[ins.arg].hi = @max(image[ins.arg].hi, x.hi);
                    const v = &locals[ins.arg];
                    const old = v.*;
                    mergeLocal(v, x);
                    if (round >= 3) {
                        if (v.hi > old.hi) v.hi = umax;
                        if (v.lo < old.lo) v.lo = 0;
                        if (!std.meta.eql(v.span, old.span)) v.span = null;
                        if (!std.meta.eql(v.borrow, old.borrow)) v.borrow = null;
                    }
                    if (!std.meta.eql(old, v.*)) changed = true;
                    break :blk x;
                },
                35 => if (ins.aux != 0) .{ .lo = ins.arg, .hi = ins.arg } else if (changed_globals & globalBit(ins.arg) == 0)
                    (p.globals.get(ins.arg) orelse globals[ins.arg]).summary()
                else
                    globals[ins.arg].summary(),
                65 => .{ .lo = ins.arg, .hi = ins.arg },
                40, 41, 44...53 => blk: {
                    const read = cells.Read.decode(ins.op) orelse break :blk .{};
                    if (stores & bit(ins.arg) == 0) {
                        if (try cells.lookup(p, ins.arg, x, ins.aux, read.width)) |v|
                            break :blk try read.extend(p, v);
                    }
                    break :blk switch (ins.op) {
                        45, 49 => .{ .hi = 255 },
                        47, 51 => .{ .hi = 65535 },
                        else => .{},
                    };
                },
                63 => .{ .hi = 65536 },
                69...90 => .{ .hi = 1 },
                27 => if (n >= 3) try p.select(stack[n - 3], y, x) else .{},
                103...105, 121...123 => x.bitCount(ins.op),
                106...118 => try p.binary(ins.op, y, x),
                167, 172, 173 => x,
                else => .{},
            };
            n -|= ins.take;
            if (ins.give > stack.len - n) return false;
            if (ins.give > 1) {
                @memset(stack[n..][0..ins.give], .{});
                if (ins.op == 16 and ctx.old[ins.arg].results.len == ins.give) {
                    for (ctx.old[ins.arg].results, 0..) |result, i| stack[n + i] = result.value.summary();
                }
                n += ins.give;
                continue;
            }
            if (ins.give == 1) {
                stack[n] = loopValue(z);
                // Preserve identities for immutable operands until their
                // use, never across a write or a loop iteration.
                if (ins.op == 32 and !written[ins.arg]) stack[n].expr = p.locals[ins.arg].expr;
                if (p.cells.items.len != 0) {
                    if (literal(ins)) stack[n] = try p.literal(ins.arg);
                    if (ins.op == 35 and ins.aux == 0 and changed_globals & globalBit(ins.arg) == 0) {
                        if (p.globals.get(ins.arg)) |known| stack[n] = known;
                    }
                    if (ins.op >= 106 and ins.op <= 118 and x.expr != null and y.expr != null)
                        stack[n].expr = z.expr;
                }
                n += 1;
            }
        }
        if (!changed) {
            var tighter = false;
            for (saved, 0..) |*v, j| {
                const fact = locals[j];
                v.intersect(image[j].lo, image[j].hi);
                v.alignment = @max(v.alignment, fact.zeros());
                if (v.borrow == null) v.borrow = fact.borrow;
                if (v.span == null) v.span = fact.span;
                if (image[j].lo > fact.lo or image[j].hi < fact.hi) {
                    tighter = true;
                    locals[j].intersect(image[j].lo, image[j].hi);
                }
            }
            // Propagate a smaller post-fixed envelope to consumers on
            // subsequent iterations. Retain the last certified bounds
            // even if recomputing the transfer loses precision.
            narrowed = true;
            if (tighter) continue;
            return true;
        }
    }
    return narrowed;
}
