//! Induction over block arguments. Every path returning to a header must
//! translate the same argument, possibly by a different amount. A ranking
//! argument bounds the number of translations of all its siblings.
const std = @import("std");
const Flow = @import("proof_dataflow.zig");
const Address = @import("ssa_address.zig");
const Bounds = Flow.Bounds;
const proof = @import("proof.zig");
const max = std.math.maxInt(u32);
const Delta = struct {
    low: i64 = 0,
    high: i64 = 0,

    fn join(d: *Delta, other: Delta) void {
        d.low = @min(d.low, other.low);
        d.high = @max(d.high, other.high);
    }

    fn add(d: Delta, lo: i64, hi: i64) ?Delta {
        const low = d.low + lo;
        const high = d.high + hi;
        if (low < -max or high > max) return null;
        return .{ .low = low, .high = high };
    }

    // Include the entry value (zero completed laps). A trip count
    // bounds *back edges*, not executions of the header. The trace of
    // a particular exit accounts for its own final partial lap.
    fn closure(d: Delta, trips: u32) ?Delta {
        if (d.low == 0 and d.high == 0) return .{};
        if (trips == max) return null;
        const down = @as(u64, @intCast(-@min(0, d.low))) * trips;
        const up = @as(u64, @intCast(@max(0, d.high))) * trips;
        if (down > max or up > max) return null;
        return .{ .low = -@as(i64, @intCast(down)), .high = @intCast(up) };
    }
};

const Summary = struct {
    id: u32,
    delta: Delta,
};

const Trace = struct {
    s: Flow,
    header: usize,
    root: u32,
    fuel: usize = 128,
    summaries: []const Summary = &.{},

    // Compute y = root + [low, high] modulo 2^32. Only completed
    // blocks contribute operand ranges. Summaries are keyed by the
    // block argument, never by a mutable local number.
    fn trace(t: *Trace, block: usize, id: u32, depth: u32) ?Delta {
        if (id == 0 or t.fuel == 0 or depth == 0 or block < t.header) return null;
        t.fuel -= 1;
        const s = t.s;
        if (block == t.header and id == t.root) return .{};
        if (id >= s.ssa.phi_start) {
            if (block == t.header) return null;
            const slot = id - s.ssa.blocks[block].first;
            var result: ?Delta = null;
            var nested: ?Delta = null;
            for (s.graph.blocks[block].incoming) |k| {
                const e = s.graph.edges[k];
                if (!s.graph.blocks[e.from].reachable) continue;
                if (e.from >= block) {
                    // Each summary already joins *all* back edges.
                    if (nested == null) nested = t.summary(id) orelse
                        if (t.untouched(block, slot)) Delta{} else return null;
                    continue;
                }
                const d = t.trace(e.from, s.ssa.argument(s.graph, e, slot), depth - 1) orelse return null;
                if (result) |*r| r.join(d) else result = d;
            }
            const entry = result orelse return null;
            const delta = nested orelse return entry;
            return entry.add(delta.low, delta.high);
        }
        if (id > s.code.len) return null;
        const op = s.code[id - 1].op;
        const u = s.ssa.uses[id - 1];
        if (op == 16 and u.call_address != null) return t.affineCall(block, id, depth);
        if (op == 27) {
            var d = t.trace(block, u.x, depth - 1) orelse return null;
            d.join(t.trace(block, u.y, depth - 1) orelse return null);
            return d;
        }
        if (op != 106 and op != 107) return null;
        for ([_]u32{ u.x, u.y }, 0..) |base, side| {
            if (side == 1 and op == 107) break;
            const v = s.after[if (side == 0) u.y else u.x];
            // Both orders map to the same modular differences. When
            // a step can cross zero, prefer the tighter signed hull.
            if (v.lo > v.hi or v.signed_lo > v.signed_hi) continue;
            const signed = v.signed_hi - v.signed_lo < v.hi - v.lo;
            if (!signed and v.lo == 0 and v.hi == max) continue;
            const d = t.trace(block, base, depth - 1) orelse continue;
            const bias: i64 = if (signed) 1 << 31 else if (v.lo > max / 2) 1 << 32 else 0;
            const lo = @as(i64, if (signed) v.signed_lo else v.lo) - bias;
            const hi = @as(i64, if (signed) v.signed_hi else v.hi) - bias;
            return if (op == 106) d.add(lo, hi) else d.add(-hi, -lo);
        }
        return null;
    }

    // A helper may advance a cursor by a scaled runtime index.
    // Expand its summary into the caller's block, then trace one unit
    // term to the header. Other terms may vary on every iteration.
    fn affineCall(t: *Trace, block: usize, id: u32, depth: u32) ?Delta {
        const a = Address.init(t.s.code, t.s.ssa, id, 0) catch return null;
        const terms = a.terms[0..a.len];
        for (terms) |term| if (term.id >= Address.global_tag) return null;
        for (terms) |root| {
            if (root.scale != 1) continue;
            var low: i128 = a.bias;
            var high: i128 = a.bias;
            for (terms) |term| {
                if (term.id == root.id) continue;
                const scale: i128 = @as(i32, @bitCast(term.scale));
                const b = t.s.after[term.id];
                low += scale * if (scale >= 0) b.lo else b.hi;
                high += scale * if (scale >= 0) b.hi else b.lo;
            }
            const width = high - low;
            if (width >= max) continue;
            const start = @mod(low, 1 << 32);
            const bias = if (start > max / 2 or start + width > max) start - (1 << 32) else start;
            const d = t.trace(block, root.id, depth - 1) orelse continue;
            return d.add(@intCast(bias), @intCast(bias + width));
        }
        return null;
    }

    fn summary(t: *const Trace, id: u32) ?Delta {
        for (t.summaries) |entry| if (entry.id == id) return entry.delta;
        return null;
    }

    // A write after a branch can reach it via a deeper loop's back
    // edge. Without a summary, require absence of writes throughout
    // the structured region, not just up to the last direct latch.
    fn untouched(t: *Trace, block: usize, slot: u32) bool {
        const s = t.s;
        if (slot >= s.ssa.locals) return false;
        const start = s.graph.blocks[block].start;
        if (start == 0 or s.code[start - 1].op != 3) return false;
        const end = s.graph.regions[start - 1].end;
        if (end < start or end > s.code.len or end - start > t.fuel) return false;
        t.fuel -= end - start;
        for (s.code[start..end]) |ins| {
            if ((ins.op == 33 or ins.op == 34) and ins.arg == slot) return false;
        }
        return true;
    }

    // Express a complete edge value in the header's namespace. Substituting
    // all operands together keeps the correlation at diamonds. A nested
    // cycle is transparent only for slots it cannot write.
    fn expression(t: *Trace, block: usize, a: Address, depth: u8) ?Address {
        if (block < t.header or t.fuel == 0 or depth == 0) return null;
        t.fuel -= 1;
        if (block == t.header) return a;
        const s = t.s;
        var result: ?Address = null;
        for (s.graph.blocks[block].incoming) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            if (e.from >= block) {
                const first = s.ssa.blocks[block].first;
                for (a.terms[0..a.len]) |term| {
                    if (term.id < first or term.id - first >= s.ssa.locals) return null;
                    if (!t.untouched(block, term.id - first)) return null;
                }
                continue;
            }
            const prev = a.incoming(s.code, s.ssa, s.graph, e) catch return null;
            const form = t.expression(e.from, prev, depth - 1) orelse return null;
            if (result) |r| if (!r.equal(&form)) return null;
            result = form;
        }
        return result;
    }

    fn next(t: *Trace, slot: u32) ?Address {
        const s = t.s;
        var result: ?Address = null;
        for (s.graph.blocks[t.header].incoming) |k| {
            const e = s.graph.edges[k];
            if (e.from < t.header or !s.graph.blocks[e.from].reachable) continue;
            const arg = s.ssa.argument(s.graph, e, slot);
            const a = Address.init(s.code, s.ssa, arg, 0) catch return null;
            const form = t.expression(e.from, a, 48) orelse return null;
            if (result) |r| if (!r.equal(&form)) return null;
            result = form;
        }
        return result;
    }
};

// Bound a loop whose gate and recurrence share runtime operands. Pull the
// comparison back through one complete lap at a time. For example, a test
// i < step with i initially -step and update i += step must fail on the
// third visit, even when the interval for step contains zero. Only equal
// residue classes (or exact constants) decide the comparison, so no order
// is inferred by cancelling a common variable across wraparound.
fn affineTrips(s: Flow, h: usize, upper: u32) u32 {
    const Edge = @import("flow_ir.zig").Edge;
    const iterations = @import("ssa_iterations.zig");
    var back: ?Edge = null;
    for (s.graph.blocks[h].incoming) |k| {
        const e = s.graph.edges[k];
        if (e.from < h or !s.graph.blocks[e.from].reachable) continue;
        if (back != null) return upper;
        back = e;
    }
    const latch = back orelse return upper;
    // A branch to the header can be unconditional inside a guarded
    // update. Only cross blocks with a single reachable predecessor.
    var gate = latch;
    while (gate.kind != .yes and gate.kind != .no) {
        if (gate.from == h) return upper;
        var prev: ?Edge = null;
        for (s.graph.blocks[gate.from].incoming) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            if (prev != null or e.from < h or e.from >= gate.from) return upper;
            prev = e;
        }
        gate = prev orelse return upper;
    }
    const cond = s.ssa.blocks[gate.from].condition;
    if (cond == 0 or cond > s.code.len) return upper;
    const op = s.code[cond - 1].op;
    const test_op = proof.comparisonOnEdge(op, gate.kind == .yes) orelse return upper;
    const u = s.ssa.uses[cond - 1];
    var trace = Trace{ .s = s, .header = h, .root = 0, .fuel = 4096 };
    var operands: [2]Address = undefined;
    for (&operands, [_]u32{ u.x, u.y }) |*form, id| {
        const initial = Address.init(s.code, s.ssa, id, 0) catch return upper;
        form.* = trace.expression(gate.from, initial, 48) orelse return upper;
    }
    for (0..@min(upper, 16)) |laps| {
        var entered = false;
        for (s.graph.blocks[h].incoming) |k| {
            const e = s.graph.edges[k];
            if (e.from >= h or !s.graph.blocks[e.from].reachable) continue;
            const x = operands[0].incoming(s.code, s.ssa, s.graph, e) catch return upper;
            const y = operands[1].incoming(s.code, s.ssa, s.graph, e) catch return upper;
            if (!iterations.fails(test_op, x, y)) break;
            entered = true;
        } else if (entered) return @intCast(laps);
        var changed = false;
        for (&operands) |*form| {
            const carried = form.incoming(s.code, s.ssa, s.graph, latch) catch return upper;
            const prev = trace.expression(latch.from, carried, 48) orelse return upper;
            changed = changed or !form.equal(&prev);
            form.* = prev;
        }
        if (!changed) return upper;
    }
    return upper;
}

// A numeric hull for the step loses the link between an allocation's
// element size and the stride of a loop walking it. Keep that SSA word
// only if every backedge advances by the same expression and preserves it.
const RuntimeStep = struct {
    stride: u32,
    multiplier: u32,

    fn find(s: Flow, h: usize, cursor: u32) ?RuntimeStep {
        const first = s.ssa.blocks[h].first;
        var t = Trace{ .s = s, .header = h, .root = first + cursor };
        const update = t.next(cursor) orelse return null;
        if (update.bias != 0 or update.len != 2) return null;
        const i: usize = @intFromBool(update.terms[0].id != t.root);
        if (update.terms[i].id != t.root or update.terms[i].scale != 1) return null;
        const term = update.terms[1 - i];
        if (term.id < first or term.id - first >= s.ssa.locals) return null;
        const stride = term.id - first;
        const kept = t.next(stride) orelse return null;
        if (kept.bias != 0 or kept.len != 1 or kept.terms[0].id != term.id or kept.terms[0].scale != 1) return null;
        return .{ .stride = stride, .multiplier = term.scale };
    }
};

// All backedges agree on the same translation. With a simultaneous
// unit counter, cursor = entry + counter * stride in memory32, even
// across wrap. The identity carries no live allocation or capacity.
fn relateCursor(s: Flow, h: usize, p: *proof.State, saved: []proof.Value, slot: u32, step: RuntimeStep, motion: Motion) !void {
    const n = motion.slot.?;
    if (n == slot or n == step.stride or motion.step.low != 1 or motion.step.high != 1) return;
    if (p.locals[n].hi != 0 or p.locals[slot].expr == null) return;
    const stride = p.locals[step.stride];
    if (stride.expr == null or step.multiplier != 1) return;
    var t = Trace{ .s = s, .header = h, .root = motion.id };
    const update = t.next(n) orelse return;
    if (update.len != 1 or update.terms[0].id != motion.id or update.terms[0].scale != 1 or update.bias != 1) return;
    saved[n] = try p.symbolic(saved[n]);
    const scaled = try p.binary(108, stride, saved[n]);
    const at = try p.binary(106, p.locals[slot], scaled);
    if (at.expr != null) saved[slot].expr = at.expr;
}

const Motion = struct {
    id: u32,
    // Header arguments have a local slot as well as an SSA identity.
    // A recurrence carried through memory has only the latter.
    slot: ?u32 = null,
    initial: Bounds,
    back: Bounds,
    step: Delta,

    fn find(s: Flow, header: usize, slot: u32, summaries: []const Summary) ?Motion {
        const id = s.ssa.blocks[header].first + slot;
        var t = Trace{ .s = s, .header = header, .root = id, .summaries = summaries };
        var initial: ?Bounds = null;
        var back: ?Bounds = null;
        var step: Delta = undefined;
        for (s.graph.blocks[header].incoming) |k| {
            const e = s.graph.edges[k];
            if (!s.graph.blocks[e.from].reachable) continue;
            const arg = s.ssa.argument(s.graph, e, slot);
            const b = s.edgeValue(e, arg);
            if (e.from < header) {
                if (initial) |*v| v.join(b) else initial = b;
            } else {
                const d = t.trace(e.from, arg, 64) orelse return null;
                if (back) |*v| {
                    v.join(b);
                    step.join(d);
                } else {
                    back = b;
                    step = d;
                }
            }
        }
        return .{ .id = id, .slot = slot, .initial = initial orelse return null, .back = back orelse return null, .step = step };
    }

    fn limit(m: Motion, header: Bounds, comptime signed: bool) u32 {
        const first_lo = if (signed) m.initial.signed_lo else m.initial.lo;
        const first_hi = if (signed) m.initial.signed_hi else m.initial.hi;
        const header_lo = if (signed) header.signed_lo else header.lo;
        const header_hi = if (signed) header.signed_hi else header.hi;
        const back_lo = if (signed) m.back.signed_lo else m.back.lo;
        const back_hi = if (signed) m.back.signed_hi else m.back.hi;
        // Wrapping positive translations land below the largest step.
        // Negative translations wrap into the corresponding upper tail.
        if (m.step.low > 0) {
            if (@as(i64, header_hi) + m.step.high > max and back_lo < m.step.high) return max;
            return (back_hi -| first_lo) / @as(u32, @intCast(m.step.low));
        }
        if (m.step.high < 0) {
            if (@as(i64, header_lo) + m.step.low < 0 and back_hi > max + m.step.low) return max;
            return (first_hi -| back_lo) / @as(u32, @intCast(-m.step.high));
        }
        return max;
    }

    // A bound tested at the head may be lost when carried through an
    // inner loop. Every back edge must first pass an edge that stays
    // inside this structured loop. Join all such tests before ranking.
    fn gateBounds(m: Motion, s: Flow, h: usize) ?Bounds {
        const block = s.graph.blocks[h];
        if (block.start == 0 or s.code[block.start - 1].op != 3) return null;
        const end = s.graph.regions[block.start - 1].end;
        if (m.continuing(s, h, s.graph.block_at[end])) |path| return path;
        var gate: ?Bounds = null;
        for (block.outgoing) |e| {
            if (e.to < h or s.graph.blocks[e.to].start >= end) continue;
            const v = s.edgeValue(e, m.id);
            if (gate) |*old| old.join(v) else gate = v;
        }
        return gate;
    }

    // A loop may first return on an unrelated condition and only then
    // test its counter. Keep constraints about the original header word
    // along paths that can actually repeat, joining at every diamond.
    // After a reassignment, earlier constraints remain true but a test
    // of the replacement cannot constrain the old word.
    fn continuing(m: Motion, s: Flow, h: usize, end: usize) ?Bounds {
        const cap = @import("ssa_iterations.zig").max_blocks;
        if (!s.graph.summarize or end <= h + 1 or end - h > cap) return null;
        const slot = m.slot orelse return null;
        if (slot >= s.ssa.locals) return null;
        const Path = struct { bounds: Bounds, original: bool };
        var paths: [cap]?Path = undefined;
        @memset(paths[0 .. end - h], null);
        paths[0] = .{ .bounds = s.bounds[m.id], .original = true };
        var gate: ?Bounds = null;
        for (h..end) |i| {
            const path = paths[i - h] orelse continue;
            const id = s.ssa.blocks[i].first + slot;
            for (s.graph.blocks[i].outgoing) |e| {
                if (e.to < h or e.to >= end) continue;
                // An inner cycle needs a separate invariant. The caller
                // still has the direct header test as a weaker fallback.
                if (e.to != h and e.to <= i) return null;
                var carried = path;
                if (path.original) {
                    const edge = s.edgeValue(e, id);
                    const b = &carried.bounds;
                    b.lo = @max(b.lo, edge.lo);
                    b.hi = @min(b.hi, edge.hi);
                    b.signed_lo = @max(b.signed_lo, edge.signed_lo);
                    b.signed_hi = @min(b.signed_hi, edge.signed_hi);
                    if (b.lo > b.hi or b.signed_lo > b.signed_hi) return null;
                    carried.original = s.ssa.argument(s.graph, e, slot) == id;
                }
                if (e.to == h) {
                    if (gate) |*g| g.join(carried.bounds) else gate = carried.bounds;
                } else if (paths[e.to - h]) |*old| {
                    old.bounds.join(carried.bounds);
                    old.original = old.original and carried.original;
                } else paths[e.to - h] = carried;
            }
        }
        return gate;
    }

    fn gateLimit(m: Motion, s: Flow, h: usize) u32 {
        if (m.step.low <= 0 and m.step.high >= 0) return max;
        const g = m.gateBounds(s, h) orelse return max;
        // Biasing by 2^31 preserves the modular translation. Use either
        // order only if no permitted transition can wrap in that order.
        return @min(
            m.gated(m.initial.lo, m.initial.hi, g.lo, g.hi),
            m.gated(m.initial.signed_lo, m.initial.signed_hi, g.signed_lo, g.signed_hi),
        );
    }

    fn gated(m: Motion, lo: u32, hi: u32, gate_lo: u32, gate_hi: u32) u32 {
        if (m.step.low > 0 and @as(i64, gate_hi) + m.step.high <= max) {
            if (lo > gate_hi) return 0;
            return 1 + (gate_hi - lo) / @as(u32, @intCast(m.step.low));
        }
        if (m.step.high < 0 and @as(i64, gate_lo) + m.step.low >= 0) {
            if (hi < gate_lo) return 0;
            return 1 + (hi - gate_lo) / @as(u32, @intCast(-m.step.high));
        }
        return max;
    }

    fn narrow(m: Motion, b: *Bounds, trips: u32) bool {
        const delta = m.step.closure(trips) orelse return false;
        const down: u32 = @intCast(-delta.low);
        const up: u32 = @intCast(delta.high);
        if (down > m.initial.lo) return false;
        var next = b.*;
        if (up <= max - m.initial.hi)
            next = b.restrict(m.initial.lo - down, m.initial.hi + up);
        // For a physical span the absolute base may be unknown.
        // A positive wrap only decreases the resulting address.
        if (m.initial.memory != max and up <= m.initial.room)
            next.include(m.initial.memory, m.initial.room - up);
        if (std.meta.eql(next, b.*)) return false;
        b.* = next;
        return true;
    }
};

// When an increasing word crosses the end of the unsigned domain the
// result is strictly smaller than the increment, even for a variable
// step. Only paths returning to the header have to exclude that case.
fn noCarry(m: Motion, head: Bounds) bool {
    return m.step.low >= 0 and (@as(i64, head.hi) + m.step.high <= max or m.back.lo >= m.step.high);
}

// Lift unsigned ordering from the preheader across every backedge.
// If i <= j, i advances by at most as much as j, and j cannot wrap,
// then i' <= j'. Independent extrema include all branch combinations.
fn preservesOrder(left: Motion, right: Motion, head: Bounds) bool {
    if (left.step.low < 0 or left.step.high > right.step.low) return false;
    return noCarry(right, head);
}

// An output cursor may advance on only some iterations. At the header
// its bound includes the final, exhausted iteration. Transport the
// ordering through the scan guard to distinguish the body from the exit.
// This constrains block arguments only, never the travel of the whole loop.
fn narrowOrderedEdges(s: Flow, h: usize, motions: []const Motion) bool {
    if (motions.len < 2 or s.ssa.blocks[h].condition == 0) return false;
    var changed = false;
    for (s.graph.blocks[h].outgoing) |edge| {
        if (edge.to <= h) continue;
        const dst = s.graph.blocks[edge.to];
        if (dst.incoming.len != 1 or !dst.reachable or dst.start == s.code.len) continue;
        for (motions) |right| {
            if (right.step.low <= 0) continue;
            const head = s.bounds[right.id];
            const high = s.edgeValue(edge, right.id).hi;
            if (high >= head.hi) continue;
            const safe = if (noCarry(right, head)) head else right.gateBounds(s, h) orelse continue;
            for (motions) |left| {
                const slot = left.slot orelse continue;
                if (slot >= s.ssa.locals or left.id == right.id) continue;
                if (left.initial.hi > right.initial.lo or !preservesOrder(left, right, safe)) continue;
                // A write to the slot in the header can invalidate its
                // relation to the tested value before the edge is taken.
                if (s.ssa.argument(s.graph, edge, slot) != left.id) continue;
                const out = &s.bounds[s.ssa.blocks[edge.to].first + slot];
                const cap = high -| (right.initial.lo - left.initial.hi);
                if (out.lo <= cap and cap < out.hi) {
                    out.hi = cap;
                    changed = true;
                }
            }
        }
    }
    return changed;
}

fn carryOrders(s: Flow, h: usize, cursors: []const Motion, p: *proof.State, saved: []proof.Value) !void {
    for (cursors) |right| {
        const j = right.slot.?;
        // A terminal lap may start near the word boundary. Only the
        // continuing paths have to preserve this induction hypothesis.
        var head = s.bounds[right.id];
        if (!noCarry(right, head)) head = right.gateBounds(s, h) orelse head;
        if (!noCarry(right, head)) continue;
        // Preserve the initial SSA value even if the local that
        // supplied it is overwritten, or there is only one cursor.
        const entry = p.locals[j];
        if (entry.expr != null and entry.hi > saved[j].lo) {
            saved[j] = try p.symbolic(saved[j]);
            const lower = try p.binary(77, entry, saved[j]);
            if (lower.expr) |e| if (e.op == 77)
                try p.guards.append(p.report.a, .{ .expr = e, .taken = true, .induction_bound = true });
        }
        for (cursors) |left| {
            const i = left.slot.?;
            if (i == j or !preservesOrder(left, right, head)) continue;
            const strict = @import("proof_order.zig").relation(p, p.locals[i], p.locals[j]) orelse continue;
            if (@as(u64, saved[i].hi) + @intFromBool(strict) <= saved[j].lo) continue;
            saved[i] = try p.symbolic(saved[i]);
            saved[j] = try p.symbolic(saved[j]);
            const value = try p.binary(if (strict) 73 else 77, saved[i], saved[j]);
            const cmp = value.expr orelse continue;
            if (cmp.op != 65) try p.guards.append(p.report.a, .{ .expr = cmp, .taken = true });
        }
    }
}

test "order induction checks every possible step and rules out wrapping the larger cursor" {
    const small = Motion{ .id = 0, .initial = .{}, .back = .{}, .step = .{ .low = 2, .high = 4 } };
    var big = Motion{ .id = 1, .initial = .{}, .back = .{}, .step = .{ .low = 4, .high = 8 } };
    try std.testing.expect(preservesOrder(small, big, .{ .hi = max - 8 }));
    try std.testing.expect(!preservesOrder(small, big, .{ .hi = max - 7 }));
    big.back.lo = 8;
    try std.testing.expect(preservesOrder(small, big, .{}));
    big.step.low = 3;
    try std.testing.expect(!preservesOrder(small, big, .{}));
}

// Two header arguments can describe a sliding window. If each lap
// consumes at least as many bytes as the cursor advances, the remaining
// window stays in the initial physical range, even if the cursor wraps
// to zero. A signed ranking alone does not exclude unsigned underflow.
pub fn conserve(s: Flow, start: usize, p: *proof.State, saved: []proof.Value) !void {
    const h = s.graph.block_at[start];
    const phi = s.ssa.blocks[h];
    if (s.graph.blocks[h].start != start or phi.live.len < 2) return;
    var counters: [16]Motion = undefined;
    var cursors: [16]Motion = undefined;
    var nc: usize = 0;
    var np: usize = 0;
    for (phi.live) |slot| {
        if (slot >= s.ssa.locals) continue;
        const m = Motion.find(s, h, slot, &.{}) orelse continue;
        if (m.step.high < 0 and nc < counters.len) {
            if (m.limit(s.bounds[m.id], false) == max) {
                const gate = m.gateBounds(s, h) orelse continue;
                if (@as(i64, gate.lo) + m.step.low < 0) continue;
            }
            counters[nc] = m;
            nc += 1;
        } else if (m.step.low >= 0 and m.step.high > 0 and np < cursors.len) {
            cursors[np] = m;
            np += 1;
        }
    }
    try carryOrders(s, h, cursors[0..np], p, saved);
    for (counters[0..nc]) |counter| {
        const n = counter.slot.?;
        // Every incoming translation decreases this word without
        // unsigned underflow. Retain the actual entry expression as
        // the ceiling, even when no cursor advances alongside it.
        const entry = p.locals[n];
        if (entry.expr != null and entry.lo < saved[n].hi) {
            saved[n] = try p.symbolic(saved[n]);
            const order = try p.binary(77, saved[n], entry);
            if (order.expr) |e| if (e.op == 77)
                try p.guards.append(p.report.a, .{ .expr = e, .taken = true, .induction_bound = true });
        }
        const consumed: u32 = @intCast(-counter.step.high);
        for (cursors[0..np]) |cursor| {
            const i = cursor.slot.?;
            const advance: u32 = @intCast(cursor.step.high);
            try @import("proof_walk.zig").carryWindow(p, saved, i, n, advance, consumed);
        }
    }
    if (nc == 0 and np == 0) return;
    for (phi.live) |slot| {
        if (slot >= s.ssa.locals) continue;
        const step = RuntimeStep.find(s, h, slot) orelse continue;
        for (cursors[0..np]) |motion| try relateCursor(s, h, p, saved, slot, step, motion);
        for (counters[0..nc]) |counter| {
            const n = counter.slot.?;
            if (n == slot or n == step.stride) continue;
            const consumed: u32 = @intCast(-counter.step.high);
            const multiplier = 1 + (step.multiplier - 1) / consumed;
            const lower = @min(counter.initial.lo, counter.back.lo);
            try @import("proof_walk.zig").carryStride(p, saved, slot, n, step.stride, multiplier, lower);
        }
    }
}

// A strict comparison or inequality cannot take an edge at equality.
// If two affine recurrences meet after n steps in i32 arithmetic, at
// most n-1 back edges are possible. Neither address needs a known base.
fn meeting(s: Flow, h: usize, motions: []const Motion) u32 {
    var pair: ?[2]u32 = null;
    for (s.graph.blocks[h].incoming) |k| {
        const e = s.graph.edges[k];
        if (e.from < h or !s.graph.blocks[e.from].reachable) continue;
        if (e.kind != .yes) return max;
        const cond = s.ssa.blocks[e.from].condition;
        if (cond == 0 or cond > s.code.len) return max;
        switch (s.code[cond - 1].op) {
            71...75 => {},
            else => return max,
        }
        const use = s.ssa.uses[cond - 1];
        var current: [2]u32 = undefined;
        for ([_]u32{ use.x, use.y }, 0..) |id, i| {
            if (id == 0) return max;
            for (motions, 0..) |m, j| {
                if (m.step.low != m.step.high) continue;
                if (s.ssa.argument(s.graph, e, m.slot.?) == id) {
                    current[i] = @intCast(j);
                    break;
                }
            } else return max;
        }
        if (pair) |prev| {
            if (!std.mem.eql(u32, &prev, &current)) return max;
        } else pair = current;
    }
    const indices = pair orelse return max;
    const x = motions[indices[0]];
    const y = motions[indices[1]];
    const step = x.step.low - y.step.low;
    if (step == 0) return max;
    var most: u32 = 0;
    for (s.graph.blocks[h].incoming) |k| {
        const e = s.graph.edges[k];
        if (e.from >= h or !s.graph.blocks[e.from].reachable) continue;
        const a = s.ssa.argument(s.graph, e, x.slot.?);
        const b = s.ssa.argument(s.graph, e, y.slot.?);
        if (a == 0 or b == 0) return max;
        var forward = Trace{ .s = s, .header = e.from, .root = a };
        var reverse = Trace{ .s = s, .header = e.from, .root = b };
        const distance = if (forward.trace(e.from, b, 32)) |d| d else if (reverse.trace(e.from, a, 32)) |d|
            Delta{ .low = -d.high, .high = -d.low }
        else
            return max;
        if (distance.low != distance.high or @rem(distance.low, step) != 0) return max;
        const count = @divTrunc(distance.low, step);
        if (count <= 0 or count > max) return max;
        most = @max(most, @as(u32, @intCast(count - 1)));
    }
    return most;
}

// A load can act like a loop parameter. Outside definitions give the
// initial hull. Inside definitions must all derive from this iteration's
// read. A reaching store may be older than one lap, so the step hull
// always includes zero. Never propagate an allocation epoch this way.
fn carriedLoads(s: Flow, h: usize, trips: u32, summaries: []const Summary, p: *@import("proof.zig").State, ctx: anytype) !bool {
    const block = s.graph.blocks[h];
    if (trips == 0) return false;
    for (s.ssa.uses[block.start..block.end]) |u| {
        if (u.memory) |m| if (m.stores.len != 0 and m.stores.len + m.callers.len > 1) break;
    } else return false;
    var last = h;
    for (block.incoming) |k| {
        const edge = s.graph.edges[k];
        if (s.graph.blocks[edge.from].reachable) last = @max(last, edge.from);
    }
    // A surrounding loop could carry the same store across invocations.
    for (s.graph.edges) |edge| {
        if (edge.from >= h and edge.to < h and s.graph.blocks[edge.from].reachable) return false;
    }
    var changed = false;
    loads: for (block.start..block.end) |pc| {
        // Truncating stores cannot carry a full-word recurrence.
        if (s.code[pc].op != 40) continue;
        const reaching = s.ssa.uses[pc].memory orelse continue;
        if (reaching.stores.len == 0 or reaching.stores.len + reaching.callers.len < 2) continue;
        const id: u32 = @intCast(pc + 1);
        var trace = Trace{ .s = s, .root = id, .header = h, .summaries = summaries };
        // A helper may supply the seed on any incoming edge. Its result
        // is a new start, not an update of the reader's local recurrence.
        var first = try Flow.foreignBounds(reaching.callers, p, ctx);
        var delta = Delta{};
        var carried = false;
        for (reaching.stores) |store| {
            const value = s.ssa.uses[store].y;
            if (store < block.start) {
                if (first) |*b| b.join(s.bounds[value]) else first = s.bounds[value];
            } else {
                const origin = s.graph.block_at[store];
                if (store <= pc or origin > last) continue :loads;
                delta.join(trace.trace(origin, value, 32) orelse continue :loads);
                carried = true;
            }
        }
        if (!carried) continue;
        const motion = Motion{ .id = id, .initial = first orelse continue, .step = delta, .back = .{} };
        changed = motion.narrow(&s.bounds[id], trips) or changed;
    }
    return changed;
}

// A zero step has no ranking function, but a loop can still be one-shot.
// Explore a superset of all paths from entry, including nested back edges.
// A branch leaving this structured loop cannot return to this activation.
fn singlePass(s: Flow, h: usize) bool {
    const cap = @import("ssa_iterations.zig").max_blocks;
    const start = s.graph.blocks[h].start;
    if (start == 0 or s.code[start - 1].op != 3) return false;
    const end = s.graph.block_at[s.graph.regions[start - 1].end];
    if (end < h or end - h >= cap) return false;
    var seen: [cap]bool = @splat(false);
    var queue: [cap]usize = undefined;
    seen[0] = true;
    queue[0] = h;
    var count: usize = 1;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        for (s.graph.blocks[queue[i]].outgoing) |e| {
            if (e.to < h or e.to > end or !s.mayTake(e)) continue;
            if (e.to == h) return false;
            if (seen[e.to - h]) continue;
            seen[e.to - h] = true;
            queue[count] = e.to;
            count += 1;
        }
    }
    return true;
}

pub fn infer(s: Flow, p: *@import("proof.zig").State, ctx: anytype) !bool {
    var changed = false;
    // In structured Wasm every nested header follows its parent.
    // Close inner translations first, so that outer inductions can
    // compose them without repeated or recursive CFG traversal.
    var summaries: [256]Summary = undefined;
    var used: usize = 0;
    var h = s.graph.blocks.len;
    while (h > 0) {
        h -= 1;
        const block = s.graph.blocks[h];
        const phi = s.ssa.blocks[h];
        if (h == 0 or !block.reachable or block.start == s.code.len) continue;
        for (block.incoming) |k| {
            if (s.graph.edges[k].from >= h) break;
        } else continue;
        var motions: [128]Motion = undefined;
        var n: usize = 0;
        var trips: u32 = max;
        for (phi.live) |slot| {
            if (@import("proof_finite.zig").closeOrbit(s, h, slot)) changed = true;
            const m = Motion.find(s, h, slot, summaries[0..used]) orelse continue;
            trips = @min(trips, m.limit(s.bounds[m.id], false), m.limit(s.bounds[m.id], true));
            trips = @min(trips, m.gateLimit(s, h));
            motions[n] = m;
            n += 1;
            if (n == motions.len) break;
        }
        changed = narrowOrderedEdges(s, h, motions[0..n]) or changed;
        trips = @min(trips, meeting(s, h, motions[0..n]));
        if (trips > 0 and n != 0) trips = affineTrips(s, h, trips);
        if (trips != 0 and n != 0 and singlePass(s, h)) trips = 0;

        if (trips != max) changed = try carriedLoads(s, h, trips, summaries[0..used], p, ctx) or changed;
        for (motions[0..n]) |m| {
            if (trips != max) changed = m.narrow(&s.bounds[m.id], trips) or changed;
            if (used == summaries.len) continue;
            const delta = m.step.closure(trips) orelse continue;
            if (s.relative.len != 0) {
                s.relative[m.id].travel = .{ .back = @intCast(-delta.low), .ahead = @intCast(delta.high) };
                // Include the zero-lap path. Only a common exact step
                // constrains all nonzero multiples of the translation.
                s.relative[m.id].travel_bits = if (delta.high == 0 and delta.low == 0) 32 else if (m.step.low == m.step.high)
                    @ctz(@as(u32, @intCast(@abs(m.step.high))))
                else
                    0;
            }
            summaries[used] = .{ .id = m.id, .delta = delta };
            used += 1;
        }
    }
    return changed;
}

test "loop translation closure covers partial iterations and rejects unbounded movement" {
    const d = Delta{ .low = -3, .high = 7 };
    try std.testing.expectEqual(Delta{ .low = -15, .high = 35 }, d.closure(5).?);
    try std.testing.expectEqual(Delta{}, d.closure(0).?);
    try std.testing.expect(d.closure(max) == null);
    try std.testing.expect(d.closure(max - 1) == null);
    try std.testing.expectEqual(Delta{}, (Delta{}).closure(max).?);
}

test "a deeper back edge can carry a late write to an earlier exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body = @import("stack_ir.zig"){ .extra = .{ .a = a } };
    try body.add(3, 0, 0); // outer loop
    for (0..2) |_| {
        try body.add(3, 0, 0); // middle and inner loops
        try body.add(32, 0, 1); // local.get 0
        try body.add(13, 1, 0); // br_if to the enclosing loop
        body.last().arg = 1;
    }
    try body.add(65, 0, 1);
    body.last().arg = 1;
    try body.add(33, 1, 0); // local.set 0
    try body.add(12, 0, 0); // repeat the innermost loop
    for (0..3) |_| try body.add(11, 0, 0);
    const graph = try @import("flow_ir.zig").init(a, &body);
    const ssa = (try @import("ssa_ir.zig").init(a, graph, body.code.items, 2, 0)).?;
    const cells = try a.alloc(Bounds, ssa.size);
    @memset(cells, .{});
    const s = Flow{ .ssa = ssa, .graph = graph, .code = body.code.items, .bounds = cells, .after = cells, .prior = false };
    const outer = graph.block_at[1];
    try std.testing.expect(Motion.find(s, outer, 0, &.{}) == null);
    try std.testing.expectEqual(Delta{}, Motion.find(s, outer, 1, &.{}).?.step);
}

test "a signed ranking bound does not certify unsigned subtraction" {
    const zero = 1 << 31;
    const m = Motion{
        .id = 1,
        .initial = .{ .lo = 2, .hi = 2, .signed_lo = zero + 2, .signed_hi = zero + 2 },
        .back = .{ .signed_lo = zero - 5, .signed_hi = zero + 1 },
        .step = .{ .low = -1, .high = -1 },
    };
    const header = Bounds{ .signed_lo = zero - 5, .signed_hi = zero + 2 };
    try std.testing.expectEqual(7, m.limit(header, true));
    try std.testing.expectEqual(max, m.limit(header, false));
}

test "induction keeps physical room when the base has no absolute bound" {
    var m = Motion{ .id = 1, .initial = .{ .memory = 2, .room = 60 }, .step = .{ .low = 1, .high = 4 }, .back = .{} };
    var b = Bounds{};
    try std.testing.expect(m.narrow(&b, 12));
    try std.testing.expectEqual(@as(u32, 12), b.room);
    try std.testing.expectEqual(@as(u32, max), b.hi);
    m.step.low = -1;
    b = .{};
    try std.testing.expect(!m.narrow(&b, 12));
}

test "nested induction composes a cursor across two independently counted loops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const m=@memory(1,1);
        \\export fn run():i32 {
        \\  var x = 65408;
        \\  var i = 0;
        \\  while(i < 8) {
        \\    var j = 0;
        \\    while(j < 4) {
        \\      x = x + 4;
        \\      j = j + 1;
        \\    }
        \\    i = i + 1;
        \\  }
        \\  const p:*u8=@ptrFromInt(x - 1);
        \\  return p.*;
        \\}
    ;
    var report = @import("proof.zig").Report{ .a = a };
    _ = try @import("native.zig").buildModule(a, std.testing.io, "test.waz", source, .{ .level = 0 }, .{ .report = &report });
    try std.testing.expectEqual(1, report.sites.items.len);
    try std.testing.expect(report.sites.items[0].independent);
}
