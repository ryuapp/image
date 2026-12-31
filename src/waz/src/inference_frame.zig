//! Merge branch states and maintain loop invariants for structured control flow.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const Inst = @import("stack_ir.zig").Inst;
const projections = @import("inference_projection.zig");
const Cells = projections.Cells;
const capacityJoin = projections.capacityJoin;
const effects = @import("inference_effects.zig");
const Advance = effects.Advance;
const loops = @import("proof_loop.zig");
const core = @import("inference.zig");
const bit = core.bit;
const GlobalMask = core.GlobalMask;
const globalBit = core.globalBit;
const invalidate = core.invalidate;
const Context = core.Context;

// The preheader values of locals never written by the body are invariant.
// For a single back edge also prove i' = i + k < limit, ruling out wrap.
const writtenLocal = loops.writtenLocal;
const Window = loops.Window;
const arrayWalk = @import("proof_walk.zig").arrayWalk;
const loop_state = @import("proof_loop_state.zig");
const loopFacts = loop_state.infer;
const inferLoop = loops.inferLoop;

const common = @import("proof_join.zig").common;
const mergeLocal = loop_state.mergeLocal;
const invalidateContents = loop_state.invalidateContents;
const Cell = proof.State.Cell;
// A cell survives a join only when its address, width and memory
// match on every edge. Merge the base ranges too: a bound learned in
// just one arm cannot justify a later disjoint write.
const epochs = @import("proof_epochs.zig");
fn joinContents(saved: []Cell, incoming: []const Cell, versions: *const epochs.Join) []Cell {
    var kept: usize = 0;
    for (saved) |*cell| {
        for (incoming) |other| {
            if (other.mem != cell.mem or other.width != cell.width or other.offset != cell.offset) continue;
            if (!cell.matches(other.base, other.offset)) continue;
            cell.intersectLayout(other);
            mergeLocal(&cell.base, other.base);
            cell.value = versions.project(cell.value, .left);
            mergeLocal(&cell.value, versions.project(other.value, .right));
            saved[kept] = cell.*;
            kept += 1;
            break;
        }
    }
    return saved[0..kept];
}
pub const Frame = struct {
    initialized_table: ?*const @import("proof_loop_table.zig") = null,
    alternate_reachable: bool = false,
    entry_epochs: []const usize = &.{},
    entry_contents: []const Cell = &.{},
    base: usize,
    pages: []u32,
    saved: []Value,
    fact_count: usize,
    guard_count: usize,
    range_count: usize,
    unchanged: Cells = .empty,
    entry_changes: Cells = .empty,
    kind: u16,
    entry: []Value,
    condition: ?Value = null,
    split: ?Value = null,
    capacity_count: usize = 0,
    evidence_count: usize = 0,
    true_arm: ?proof.State.Evidence = null,
    false_arm: ?proof.State.Evidence = null,
    page_test: ?*const proof.Expr = null,
    true_pages: []u32 = &.{},
    false_pages: ?[]u32 = null,
    results: []Value = &.{},
    exits: ?struct {
        versions: []usize,
        locals: []Value,
        pages: []u32,
        contents: []Cell,
        cells: Cells = .empty,
        facts: []proof.State.Fact,
        guards: []proof.Guard,
        ranges: []proof.Range,
    } = null,
    unknown_target: bool = false,

    failed_condition: ?Value = null,
    growth: ?struct { mem: u32, bytes: u64 } = null,
    // A branch to a loop targets the header. All other branches
    // contribute to the state at the end of the target block.
    pub fn edge(f: *Frame, p: *proof.State, skip: usize) !void {
        if (f.kind == 3 or f.unknown_target) return;
        var view = proof.State.Snapshot{ .state = p };
        const facts = p.facts.items[f.fact_count..];
        const guards = p.guards.items[f.guard_count..];
        const ranges = p.ranges.items[f.range_count..];
        const a = p.report.a;
        if (f.page_test != null) {
            if (f.evidence_count < 32) {
                if (f.false_arm) |*arm| {
                    arm.facts = common(proof.State.Fact, arm.facts, facts);
                    arm.ranges = common(proof.Range, arm.ranges, ranges);
                } else f.false_arm = try proof.State.Evidence.capture(p, f.page_test.?, false, facts, ranges);
            }
            if (f.false_pages) |pages| {
                for (pages, p.pages) |*n, incoming| n.* = @min(n.*, incoming);
            } else f.false_pages = try a.dupe(u32, p.pages);
        }
        if (f.exits) |*e| {
            const versions = epochs.Join.init(e.versions, p);
            for (e.locals, p.locals) |*dest, raw| {
                dest.* = versions.project(dest.*, .left);
                const x = versions.project(if (raw.expr != null and (facts.len != 0 or guards.len != 0)) view.refine(raw) else raw, .right);
                const before = dest.*;
                capacityJoin(dest, x, e.pages, p.pages, true);
                if (f.split) |test_value| dest.* = try p.correlate(dest.*, before, x, test_value, e.pages);
            }
            for (f.results, 0..) |*dest, k| {
                dest.* = versions.project(dest.*, .left);
                const previous = dest.*;
                const incoming = versions.project(view.refine(p.top(skip + f.results.len - 1 - k)), .right);
                capacityJoin(dest, incoming, e.pages, p.pages, true);
                if (f.split) |test_value| dest.* = try p.correlate(dest.*, previous, incoming, test_value, e.pages);
            }

            e.contents = joinContents(e.contents, p.cells.items, &versions);
            e.facts = common(proof.State.Fact, e.facts, facts);
            e.guards = common(proof.Guard, e.guards, guards);
            e.ranges = common(proof.Range, e.ranges, ranges);
            var it = e.cells.iterator();
            while (it.next()) |entry| {
                const v2 = p.globals.get(entry.key_ptr.*) orelse Value{};
                entry.value_ptr.* = versions.project(entry.value_ptr.*, .left);
                const before = entry.value_ptr.*;
                const after = versions.project(view.refine(v2), .right);
                mergeLocal(entry.value_ptr, after);
                if (f.split) |test_value| entry.value_ptr.* = try p.correlate(entry.value_ptr.*, before, after, test_value, e.pages);
            }
            for (e.pages, p.pages) |*dest, n| dest.* = @min(dest.*, n);
            @memcpy(e.versions, versions.merged[0..e.versions.len]);
            f.split = null;
        } else {
            for (f.results, 0..) |*dest, k| dest.* = view.refine(p.top(skip + f.results.len - 1 - k));
            f.exits = .{ .versions = try epochs.capture(p), .contents = try a.dupe(Cell, p.cells.items), .locals = try a.dupe(Value, p.locals), .pages = try a.dupe(u32, p.pages), .facts = try a.dupe(proof.State.Fact, facts), .guards = try a.dupe(proof.Guard, guards), .ranges = try a.dupe(proof.Range, ranges) };
            // Freeze bounds while the incoming edge still owns its guards.
            if (facts.len != 0 or guards.len != 0) for (f.exits.?.locals) |*v| {
                if (v.expr != null) v.* = view.refine(v.*);
            };
            // Frame exits have the same arena as the current invocation.
            // Retain expression identities here, unlike interprocedural joins.
            var it = p.globals.iterator();
            while (it.next()) |entry| {
                if (f.unchanged.contains(entry.key_ptr.*)) continue;
                try f.exits.?.cells.put(a, entry.key_ptr.*, view.refine(entry.value_ptr.*));
            }
        }
    }
    fn resetCells(f: *const Frame, p: *proof.State) void {
        // The active map has previously held at least this many entries.
        p.globals.clearRetainingCapacity();
        var it = f.unchanged.iterator();
        while (it.next()) |e| p.globals.putAssumeCapacity(e.key_ptr.*, e.value_ptr.*);
    }
    pub fn alternate(f: *Frame, p: *proof.State) !void {
        p.cells.clearRetainingCapacity();
        try p.cells.appendSlice(p.report.a, f.entry_contents);
        @memcpy(p.locals, f.entry);
        @memcpy(p.pages, f.pages);
        f.resetCells(p);
        epochs.restore(p, f.entry_epochs);
        var it = f.entry_changes.iterator();
        while (it.next()) |e| try p.globals.put(p.report.a, e.key_ptr.*, e.value_ptr.*);
        p.facts.shrinkRetainingCapacity(f.fact_count);
        p.guards.shrinkRetainingCapacity(f.guard_count);
        p.ranges.shrinkRetainingCapacity(f.range_count);
        p.conditional.shrinkRetainingCapacity(f.capacity_count);
        p.evidence.shrinkRetainingCapacity(f.evidence_count);
        if (f.exits) |e| if (f.condition) |cond| {
            f.page_test = cond.expr;
            if (cond.expr != null) f.true_pages = try p.report.a.dupe(u32, e.pages);
            if (cond.expr != null and f.evidence_count < 32)
                f.true_arm = try proof.State.Evidence.capture(p, cond.expr.?, true, e.facts, e.ranges);
        };
        // All previously accumulated exits belong to the true arm.
        // Correlate with the first false edge only. Further edges use
        // the conservative join and can erase the relation.
        if (f.exits != null) f.split = f.condition;
        if (f.condition) |cond| try p.assume(cond, false);
        f.condition = null;
    }
    pub fn close(f: *Frame, p: *proof.State, fallthrough: bool) ![]const Value {
        // Loop branches target the header, so the only local exit is
        // the tail. Its facts are valid on that fallthrough.
        if (f.kind == 3 and fallthrough) {
            if (f.initialized_table) |table| try table.publish(p);
            for (f.results, 0..) |*dest, k| dest.* = p.top(f.results.len - 1 - k);
            return f.results;
        }
        if (fallthrough) try f.edge(p, 0);
        if (f.condition != null and f.alternate_reachable) {
            try f.alternate(p);
            try f.edge(p, 0);
        }
        if (!f.unknown_target) if (f.exits) |e| {
            epochs.restore(p, e.versions);
            // The pre-scan cleared every slot assigned anywhere in
            // the region. A surviving identity still names the exact
            // same word, even if arm refinement picked different
            // operands of a choice. Keep all lifetime data from the join.
            for (f.saved, e.locals) |*slot, merged| {
                const identity = slot.expr;
                slot.* = merged;
                if (identity != null) slot.expr = identity;
            }
            @memcpy(f.pages, e.pages);
        };
        if (f.unknown_target) p.expire(std.math.maxInt(u64));
        try f.restore(p);
        p.cells.clearRetainingCapacity();
        if (!f.unknown_target) if (f.exits) |*e| {
            if (f.false_pages) |pages| {
                for ([_]?proof.State.Evidence{ f.true_arm, f.false_arm }) |maybe| {
                    const arm = maybe orelse continue;
                    if (arm.facts.len + arm.ranges.len != 0) try p.evidence.append(p.report.a, arm);
                }
                for (f.true_pages, pages, 0..) |yes, no, k| {
                    if (yes == no or p.conditional.items.len >= 64) continue;
                    try p.conditional.append(p.report.a, .{ .condition = f.page_test.?, .memory = @intCast(k), .yes = yes, .no = no });
                }
            }
            try p.cells.appendSlice(p.report.a, e.contents);
            try p.facts.appendSlice(p.report.a, e.facts);
            try p.guards.appendSlice(p.report.a, e.guards);
            try p.ranges.appendSlice(p.report.a, e.ranges);
            var it = e.cells.iterator();
            while (it.next()) |item| {
                try p.globals.put(p.report.a, item.key_ptr.*, item.value_ptr.*);
            }
            return f.results;
        };
        @memset(f.results, .{});
        return f.results;
    }
    pub fn open(p: *proof.State, c: []const Inst, base: usize, ctx: Context, memories: anytype, region: @import("flow_ir.zig").Region, pc: usize, solution: ?@import("proof_dataflow.zig")) !Frame {
        const a = p.report.a;
        const saved = try a.dupe(Value, p.locals);
        var frame = Frame{ .kind = c[0].op, .entry = if (c[0].op == 4) try a.dupe(Value, p.locals) else &.{}, .condition = if (c[0].op == 4) p.top(0) else null, .base = base, .pages = try a.dupe(u32, p.pages), .saved = saved, .guard_count = p.guards.items.len, .range_count = p.ranges.items.len, .fact_count = p.facts.items.len };
        if (c[0].op == 4) frame.entry_epochs = try epochs.capture(p);
        frame.capacity_count = p.conditional.items.len;
        frame.evidence_count = p.evidence.items.len;
        if (c[0].op == 4) frame.entry_contents = try a.dupe(Cell, p.cells.items);
        var stores: u64 = 0;
        var changed: GlobalMask = 0;
        const backedges = if (region.table) @max(2, region.branches) else region.branches;
        const end = region.end - pc;
        for (c[1..end]) |ins| {
            if (ins.writesMemory()) stores |= if (memories[ins.arg].host) std.math.maxInt(u64) else bit(ins.arg);
            if (ins.op == 16) stores |= ctx.effects[ins.arg].stores;
            switch (ins.op) {
                33, 34 => saved[ins.arg] = .{},
                36 => changed |= ctx.written(ins.arg),
                16 => changed |= ctx.effects[ins.arg].changes,
                else => {},
            }
        }
        if (end == 0) return error.InvalidBlock;
        if (c[end].give > 0) frame.results = try a.alloc(Value, c[end].give);
        // Give an invariant global a single SSA identity before splitting
        // paths. Otherwise a first read in just one arm loses its relation
        // to a later use when the other arm joins without a cached value.
        if (c[0].op == 4) for (c[1..end]) |ins| {
            if (ins.op != 35 or ins.aux != 0 or globalBit(ins.arg) & changed != 0) continue;
            if (p.globals.get(ins.arg)) |v| if (v.expr != null) continue;
            _ = try p.readGlobal(ins.arg, ctx.globals[ins.arg]);
        };
        var it = p.globals.iterator();
        while (it.next()) |e| if (globalBit(e.key_ptr.*) & changed == 0) {
            try frame.unchanged.put(a, e.key_ptr.*, e.value_ptr.*);
        } else if (c[0].op == 4) {
            try frame.entry_changes.put(a, e.key_ptr.*, e.value_ptr.*);
        };
        if (c[0].op == 3) {
            // A loop label with no incoming branch executes at most once.
            if (backedges == 0) return frame;
            if (solution) |s| frame.initialized_table = try @import("proof_loop_table.zig").infer(s, p, pc + 1, region.end, ctx, memories);
            const window = if (backedges == 1) Window.infer(p, saved, c[1..end]) else null;
            const bound = if (backedges == 1 and window == null) try inferLoop(p, saved, c[1..end]) else null;
            var bounded = window != null or bound != null;
            const Counter = @import("proof_counter.zig");
            const counters = if (backedges == 1 and changed != 0)
                Counter.infer(p, ctx, c[1..end], if (bound) |b| b.backedges else null)
            else
                Counter{};
            if (!bounded) if (counters.trips) |n| {
                try loops.globalStrides(p, saved, c[1..end], n);
                bounded = true;
            };
            const walk = backedges == 1 and arrayWalk(p, saved, c[1..end]);
            if ((bounded or walk) and !p.report.collecting) p.report.induction_loops += 1;
            const header = if (backedges != 0) try loops.HeaderBound.infer(p, saved, c[1..end], ctx.globals) else null;
            if (backedges != 0) try loopFacts(p, saved, c[1..end], ctx, memories, stores, changed, pc + 1, solution);
            // The exit value need not satisfy the loop header bound.
            @memcpy(p.locals, saved);
            if (window) |w| try w.apply(p);
            if (header) |h| try h.apply(p);
            for (c[1..end]) |ins| if (ins.op == 33 or ins.op == 34) {
                saved[ins.arg] = .{};
            };
            const advance = Advance.inferBody(c[1..end], ctx.effects, ctx.aliases, ctx.initial);
            const increased = if (advance) |a1| a1.after(p.globals.get(a1.global) orelse ctx.globals[a1.global], true) else null;
            invalidate(&p.globals, changed);
            try counters.apply(p);
            if (increased) |value| try p.globals.put(a, advance.?.global, value);
            var revoked: u64 = 0;
            for (c[1..end]) |ins| {
                if (ins.op == 36) revoked |= ctx.cursors[ins.arg];
                if (ins.op == 16) revoked |= ctx.effects[ins.arg].rewinds;
            }
            p.expire(revoked);
        }
        // An exact trap on a failed grow proves the fallthrough edge.
        if (c[0].op == 4 and end == 2 and c[1].op == 0) {
            frame.failed_condition = p.top(0);
            if (p.top(0).growth) |g| frame.growth = .{ .mem = g.mem, .bytes = g.bytes };
        }
        return frame;
    }
    pub fn restore(f: Frame, p: *proof.State) !void {
        @memcpy(p.locals, f.saved);
        @memcpy(p.pages, f.pages);
        f.resetCells(p);
        p.facts.shrinkRetainingCapacity(f.fact_count);
        p.guards.shrinkRetainingCapacity(f.guard_count);
        p.ranges.shrinkRetainingCapacity(f.range_count);
        p.conditional.shrinkRetainingCapacity(f.capacity_count);
        p.evidence.shrinkRetainingCapacity(f.evidence_count);
        // Never resurrect a borrow across a possible release.
        for (p.locals) |*v| if (v.borrow) |b| {
            if (b.epoch != p.version(b.memory)) v.borrow = null;
        };
        if (f.failed_condition) |cond| try p.assume(cond, false);
        if (f.growth) |g| {
            p.ensure(g.mem, g.bytes);
            if (!p.report.collecting) p.report.checked_grows += 1;
        }
    }
};
