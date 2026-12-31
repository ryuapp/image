//! Interpret calls and propagate checked effects through each function body.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const Inst = @import("stack_ir.zig").Inst;
const umax = std.math.maxInt(u32);
const S = []const u8;
const Descriptors = @import("proof_descriptors.zig");
const projections = @import("inference_projection.zig");
const Cells = projections.Cells;
const transferRefined = projections.transferRefined;
const capacityJoin = projections.capacityJoin;
const refineBorrow = projections.refineBorrow;
const mergeGlobals = projections.mergeGlobals;
const applyGlobals = projections.applyGlobals;
const FieldRefs = projections.FieldRefs;
const Projected = projections.Projected;
const summary = @import("inference_summary.zig");
const TaggedResults = summary.TaggedResults;
const Updates = @import("proof_updates.zig");
pub const Summary = summary.Summary;
const effects = @import("inference_effects.zig");
const Advance = effects.Advance;
const Trace = @import("proof_trace.zig");
const Effect = effects.Effect;
const literal = @import("proof_loop.zig").literal;
const bindWindow = effects.bindWindow;
const capacity = @import("inference_capacity.zig");
const Capacities = capacity.Capacities;
const replay = @import("inference_replay.zig");
const ReplayPlan = replay.ReplayPlan;
const Calls = replay.Calls;
const writtenLocal = @import("proof_loop.zig").writtenLocal;
const invalidateContents = @import("proof_loop_state.zig").invalidateContents;
pub const ScalarExpr = projections.ScalarExpr;
const frame = @import("inference_frame.zig");
pub const Frame = frame.Frame;
pub const initialEffects = effects.initialEffects;
const analysis = @import("inference_analysis.zig");
pub const verify = analysis.verify;

// Colliding slots lose precision only. Imports may reenter or alias
// another cell, so a call or store involving them clobbers the whole set.
pub fn bit(j: u32) u64 {
    return @as(u64, 1) << @as(u6, @truncate(j));
}
pub const GlobalMask = u512;
pub fn globalBit(j: u32) GlobalMask {
    return @as(GlobalMask, 1) << @as(std.math.Log2Int(GlobalMask), @truncate(j));
}
pub fn invalidate(cells: *Cells, mask: GlobalMask) void {
    if (mask == 0) return;
    if (mask == std.math.maxInt(GlobalMask)) return cells.clearRetainingCapacity();
    var iter = cells.iterator();
    while (iter.next()) |e| if ((globalBit(e.key_ptr.*) & mask) != 0) {
        cells.removeByPtr(e.key_ptr);
    };
}

// A reservation can precede publication of its end. Limit this witness
// to straight-line initialization. Never export it as a local or a field:
// the subsequent cursor assignment has its own lifetime effects.
pub const PendingAppend = struct {
    base: Value,
    memory: u32,
    bytes: u32,
    until: usize,

    pub fn address(self: PendingAppend, p: *proof.State, index: usize, mem: u32, addr: Value) Value {
        if (index >= self.until or mem != self.memory or !proof.State.same(self.base.expr, addr.expr)) return addr;
        var out = addr;
        out.borrow = .{ .memory = mem, .bytes = self.bytes, .epoch = p.version(mem) };
        return out;
    }

    fn equal(p: *proof.State, left: Value, right: Value) bool {
        const same = proof.State.same;
        if (same(left.expr, right.expr)) return true;
        for (p.guards.items) |g| {
            const e = g.expr;
            if (e.op != @as(u16, if (g.taken) 70 else 71)) continue;
            if ((same(left.expr, e.a) and same(right.expr, e.b)) or
                (same(left.expr, e.b) and same(right.expr, e.a))) return true;
        }
        return false;
    }
};

// Function-level snapshots dominate the restore. Keep pre-mark borrows,
// never infer lifetime from an address that might have been reused.
pub const Checkpoint = struct {
    cursor: u32,
    mark: u32,
    index: usize,
    locals: []const Value,

    pub fn capture(ctx: Context, p: *proof.State, code: []const Inst, index: usize) !?Checkpoint {
        if (index == 0) return null;
        const get = code[index - 1];
        if (get.op != 35 or get.aux != 0 or ctx.cursors[get.arg] == 0 or
            ctx.initial[get.arg].lo != ctx.initial[get.arg].hi) return null;
        for (p.locals) |v| {
            const b = v.borrow orelse continue;
            if (ctx.cursors[get.arg] & bit(b.memory) == 0 or b.epoch != p.version(b.memory)) continue;
            return .{ .cursor = get.arg, .mark = code[index].arg, .index = index, .locals = try p.report.a.dupe(Value, p.locals) };
        }
        return null;
    }

    pub fn restore(self: Checkpoint, ctx: Context, p: *proof.State, code: []const Inst, index: usize) void {
        const effect = ctx.effects[code[index].arg];
        if (effect.restores != self.cursor or effect.rewinds == 0) return;
        const arg = code[index - 1];
        if (arg.op != 32 or arg.arg != self.mark) return;
        const body = code[self.index + 1 .. index];
        for (body) |ins| if (writtenLocal(ins, self.mark)) return;
        for (self.locals, p.locals, 0..) |saved, *current, i| {
            var b = saved.borrow orelse continue;
            // Exactly one epoch change, from this restore itself.
            if (effect.rewinds & bit(b.memory) == 0 or b.epoch + 1 != p.version(b.memory)) continue;
            if (i == self.mark) continue;
            for (body) |ins| {
                if (writtenLocal(ins, @intCast(i))) break;
            } else {
                b.epoch = p.version(b.memory);
                current.borrow = b;
                current.displacement = null;
            }
        }
    }
};

const partition = @import("proof_partition.zig");
const Split = struct { cut: partition.Cut, upper: bool };
const Balance = @import("proof_balance.zig");
pub const Context = struct {
    published_slice: ?@import("proof_published.zig").Slice = null,
    entry_values: ?*const Updates.Inputs = null,
    balance: ?*Balance = null,
    descriptor_check: ?*Descriptors = null,
    windows: []const Descriptors.Window = &.{},
    total_check: ?*@import("proof_totals.zig") = null,
    totals: []const @import("proof_totals.zig") = &.{},
    relative: ?[][]@import("proof_dataflow.zig").Relative = null,
    balances: []const Balance.Pair = &.{},
    numeric: ?[]@import("proof_globals.zig").Entry = null,
    preserved_bound: []const @import("proof_global_update.zig").Bound = &.{},
    floors: ?*@import("proof_pages.zig").Floors = null,
    split: ?Split = null,
    path: ?partition.Path = null,
    inputs: ?[]?*Summary = null,
    visited: ?[]bool = null,
    segments: []const []const u8,
    calls: ?[]Calls = null,
    plans: ?[]const ReplayPlan = null,
    caller: ?*const proof.State = null,
    capacities: ?Capacities = null,
    room_check: ?*@import("proof_capacity.zig") = null,
    cases: proof.PageCases,
    observed: ?proof.PageCases = null,
    aliases: []const GlobalMask,
    initial: []const Value,
    effects: []const Effect,
    globals: []const Value,
    cursors: []const u64,
    writes: ?[]Value = null,
    old: []Summary,
    next: ?[]Summary = null,
    at: usize = 0,
    pub fn pendingAppend(ctx: Context, p: *proof.State, code: []const Inst, i: usize) ?PendingAppend {
        if (p.report.collecting or i < 2 or code[i - 2].op != 32 or !literal(code[i - 1])) return null;
        const size = code[i - 1].arg;
        const check = ctx.effects[code[i].arg];
        if (check.kind != .range or size == 0 or size > check.bound) return null;
        const base = p.top(1);
        if (base.expr == null) return null;
        for (code[i + 1 ..], i + 1..) |inst, k| {
            switch (inst.op) {
                32, 35, 65...68 => continue,
                106 => {
                    if (k < i + 3 or k + 1 >= code.len or code[k + 1].op != 36) return null;
                    if (code[k - 2].op != 32 or code[k - 2].arg != code[i - 2].arg or
                        !literal(code[k - 1]) or code[k - 1].arg != size) return null;
                    const j = code[k + 1].arg;
                    if (ctx.initial[j].lo != ctx.initial[j].hi) return null;
                    const cursor = p.globals.get(j) orelse return null;
                    if (!PendingAppend.equal(p, base, cursor)) return null;
                    return .{ .base = base, .memory = check.mem, .bytes = size, .until = k };
                },
                else => if (!inst.writesMemory()) return null,
            }
        }
        return null;
    }
    pub fn written(ctx: Context, j: u32) GlobalMask {
        return ctx.aliases[j];
    }
    pub fn store(ctx: Context, p: *proof.State, j: u32, value: Value, pc: usize) !void {
        if (ctx.descriptor_check) |check| try check.store(p, j, value, ctx.at, pc);
        if (ctx.balance) |b| try b.store(p, j, value, ctx);
        if (ctx.floors) |f| f.write(j, value, p);
        if (ctx.writes) |w| {
            var incoming = value;
            if (pc < ctx.preserved_bound.len) switch (ctx.preserved_bound[pc]) {
                .none => {},
                .upper => if (value.lo <= ctx.globals[j].hi) {
                    incoming.hi = @min(value.hi, ctx.globals[j].hi);
                },
                .lower => if (value.hi >= ctx.globals[j].lo) {
                    incoming.lo = @max(value.lo, ctx.globals[j].lo);
                },
            };
            w[j].join(incoming);
        }
        if (ctx.observed) |cases| {
            const a = ctx.next.?[ctx.at].allocator;
            if (value.lo == 0 and value.hi != 0 and ctx.initial[j].hi == 0) {
                var part = value;
                part.hi = 0;
                try cases.observeBoundary(a, j, part, p);
                part.lo = 1;
                part.hi = value.hi;
                try cases.observeBoundary(a, j, part, p);
            } else try cases.observeBoundary(a, j, value, p);
        }
        if (ctx.capacities) |caps| {
            const effect = ctx.effects[ctx.at];
            const reserved = effect.kind == .allocate and effect.global == j;
            caps.observe(j, p, value, if (reserved) effect.mem else null);
        }
        if (ctx.room_check) |check| check.store(j, p, value);
        // Strict forward movement cannot release earlier allocations.
        // A mutable external cursor may alias another global.
        const old = p.globals.get(j) orelse ctx.globals[j];
        if (ctx.initial[j].lo != ctx.initial[j].hi or value.lo <= old.hi)
            p.expire(ctx.cursors[j]);
        invalidate(&p.globals, ctx.written(j));
        try p.globals.put(p.report.a, j, value);
    }
    pub fn writeMemory(ctx: Context, p: *proof.State, mem: ?u32, base: Value, offset: u32, width: u32) !void {
        p.invalidateCells(mem, base, offset, width);
        const next = ctx.next orelse return;
        const dest = &next[ctx.at];
        if (mem) |idx| {
            try dest.mutations.record(dest.allocator, p, idx, base, offset, width);
        } else dest.mutations.unknown = std.math.maxInt(u64);
    }
    fn applyWrites(ctx: Context, p: *proof.State, s: *const Summary, mask: u64) !void {
        if (mask == 0) return;
        const m = s.mutations;
        const unknown = if (m.analyzed) m.unknown else mask;
        invalidateContents(p, unknown);
        if (ctx.next) |next| next[ctx.at].mutations.unknown |= unknown;
        for (m.writes.items) |w| {
            if (bit(w.memory) & unknown != 0) continue;
            const base = try w.address(p, p.stack.items, s.args.len);
            try ctx.writeMemory(p, w.memory, base, w.offset, w.width);
        }
    }
    pub fn enter(ctx: Context, p: *proof.State) !void {
        p.cases = ctx.cases;
        p.balances = ctx.balances;
        p.totals = ctx.totals;
        p.summaries = ctx.old;
        if (ctx.floors) |f| for (p.pages, f.incoming[ctx.at]) |*n, low| {
            n.* = @max(n.*, low);
        };
        if (ctx.caller) |entry| {
            try Calls.restore(p, entry);
            const envelope = ctx.old[ctx.at];
            for (p.pages, envelope.incoming) |*pages, floor| pages.* = @max(pages.*, floor);
            for (envelope.args, p.params, 0..) |outer, *param, i| {
                param.intersect(outer.lo, outer.hi);
                param.alignment = @max(param.zeros(), outer.zeros());
                p.locals[i] = param.*;
            }
            if (envelope.induction) |entry_bounds| try entry_bounds.bind(p);
            try envelope.entry_predicates.apply(p, p.params, ctx.globals);
            try envelope.entry_ranges.apply(p, p.params, ctx.globals);
            return;
        }
        if (ctx.next) |next| next[ctx.at].mutations.analyzed = true;
        const specialized = if (ctx.inputs) |inputs| inputs[ctx.at] else null;
        const s = if (specialized) |entry| entry.* else ctx.old[ctx.at];
        for (s.args, 0..) |arg, i|
            p.locals[i] = try s.argument_cases.bind(i, arg, p);
        if (ctx.numeric) |entries| entries[ctx.at].restrict(p.locals);
        if (ctx.split) |split| {
            if (!split.cut.restrict(split.upper, &p.locals[split.cut.param])) return error.InvalidBlock;
        }
        if (s.incoming_rows.rows.items.len >= 2) {
            const locals = p.locals[0..s.args.len];
            for (locals) |*v| v.* = try p.symbolic(v.*);
            try p.tagTuple(locals, s.args, s.incoming_rows.rows.items, s.calls);
        }
        p.params = try p.report.a.alloc(Value, s.args.len);
        for (p.params, 0..) |*v, i| v.* = try p.get(@intCast(i));
        try applyGlobals(p, &s.entry_cells, p.params, ctx.globals);
        try s.entry_contents.apply(p, p.params, ctx.globals);
        try s.entry_order.apply(p, p.params);
        try s.entry_sums.apply(p, p.params);
        if (s.induction) |entry_bounds| try entry_bounds.bind(p);
        try s.entry_predicates.apply(p, p.params, ctx.globals);
        try s.entry_ranges.apply(p, p.params, ctx.globals);
        for (s.lengths, 0..) |length, i| if (length) |ext| {
            if (p.locals[i].borrow) |*b| {
                const len = try ext.bindBoundary(p, p.params, ctx.globals);
                b.extent = len.expr;
                b.bytes = @max(b.bytes, len.lo);
                try p.range(b.memory, p.params[i], len);
            }
        };
        for (s.projections, 0..) |projection, i| if (projection) |path| {
            try path.bind(p, &p.locals[i]);
        };
        if (ctx.published_slice) |slice| try slice.apply(p);
        for (p.pages, s.incoming) |*dest, in| dest.* = @max(dest.*, in);
        if (ctx.balance) |b| try b.enter(p, ctx.globals);
        if (ctx.total_check) |t| try t.enter(p, ctx.globals);
    }
    // An inlined append captures the old cursor in a local and publishes
    // its successor before reserving storage. Issue the borrow only on the
    // normal edge of reserve, after the publication invalidated old epochs.
    pub fn appended(ctx: Context, p: *proof.State, code: []const Inst, call_index: usize) void {
        if (call_index < 7) return;
        const i = call_index - 2;
        if (code[i - 3].op != 32) return;
        const advance = Advance.update(code, i, ctx.effects) orelse return;
        const mem = ctx.effects[code[call_index].arg].mem;
        if (ctx.initial[advance.global].lo != ctx.initial[advance.global].hi or
            ctx.cursors[advance.global] & bit(mem) == 0) return;
        const old = &p.locals[code[i - 3].arg];
        if (old.hi > umax - advance.step) return;
        old.borrow = .{ .memory = mem, .bytes = advance.step, .epoch = p.version(mem) };
        old.displacement = null;
    }
    pub fn roundUp(p: *proof.State, x: Value, mask: u32) !Value {
        if (mask == 0 or (@as(u32, 1) << x.zeros()) > mask) return x;
        const sum = try p.binary(106, x, try p.literal(mask));
        return p.binary(113, sum, try p.literal(~mask));
    }
    pub fn call(ctx: Context, p: *proof.State, j: u32, pc: usize, reachable: bool) !Value {
        // Keep the context-free envelope for every syntactic call,
        // including functions with no reachable contextual snapshots.
        try Descriptors.Window.apply(ctx.windows, p, null);
        if (ctx.numeric) |entries| entries[j].observe(p);
        if (ctx.floors) |floors| {
            floors.call(j, p.pages);
            floors.boundary(j, .argument, ctx.old[j].argument_cases, p, 0);
        }
        if (ctx.next) |next| try next[j].observe(p, ctx.at == j);
        if (reachable and j != ctx.at) if (ctx.inputs) |inputs| {
            if (inputs[j]) |entry| try entry.observe(p, false);
        };
        const selected = ctx.plans == null or ctx.plans.?[j].specialized(ctx.at) == (ctx.caller != null);
        if (selected and reachable) {
            if (ctx.calls) |calls| try calls[j].capture(p, ctx.old[j].args.len);
        } else if (selected) if (ctx.calls) |calls| {
            // Count this edge explicitly. A callee still needs a nonempty
            // family of real callers to benefit from contextual proofs.
            calls[j].unreachable_edges += 1;
        };
        const f = ctx.effects[j];
        const s = ctx.old[j];
        var trace = Trace{};
        const traced = reachable and f.trace != null and p.stack.items.len >= s.args.len and
            try trace.run(p, ctx, f.trace.?, p.stack.items[p.stack.items.len - s.args.len ..], 0);
        var previous: Updates.Previous = undefined;
        if (f.kind == .unknown) try s.updates.snapshot(p, ctx.globals, &previous);
        const cursor = if (f.kind == .allocate and ctx.initial[f.global].lo == ctx.initial[f.global].hi)
            try p.readGlobal(f.global, ctx.globals[f.global])
        else
            null;
        const increased = if (f.advance) |a| a.after(p.globals.get(a.global) orelse ctx.globals[a.global], false) else null;
        const saved = if (f.preserved) |k| p.globals.get(k) else null;
        invalidate(&p.globals, f.changes);
        if (saved) |value| try p.globals.put(p.report.a, f.preserved.?, value);
        if (increased) |value| try p.globals.put(p.report.a, f.advance.?.global, value);
        try ctx.applyWrites(p, &s, f.stores);
        for (p.pages, s.outgoing) |*pages, out| pages.* = @max(pages.*, out);
        if (ctx.floors) |floors| floors.returned(j, p.pages);
        // Entry parameter identities survive local.set. Only bounds
        // common to all normal exits flow back to the caller.
        for (s.returned_args, 0..) |v, i| {
            const arg = p.top(s.args.len - 1 - i);
            try p.constrain(arg, v.lo, v.hi);
            if (v.zeros() > arg.zeros()) p.aligned(arg.expr, v.zeros());
            if (v.span) |span| try p.remember(span.memory, arg, span.bytes);
        }
        if (f.expression) |expr| {
            const args = p.stack.items;
            if (args.len >= expr.params) {
                const actual = args[args.len - expr.params ..];
                var v = try expr.eval(p, ctx, actual);
                if (f.finite) |spec| if (v.hi != v.lo) {
                    if (spec.atCall(ctx, p, actual)) |b| v.intersect(b.lo, b.hi);
                };
                return v;
            }
        }
        const size = p.top(0);
        const base = p.top(1);
        switch (f.kind) {
            .aligned => {
                try p.constrain(size, 0, f.bound);
                var input = p.atExit(size);
                input.intersect(0, f.bound);
                var result = try roundUp(p, input, f.padding);
                result.intersect(input.lo, (input.hi +| f.padding) & ~f.padding);
                return result;
            },
            .mark => {
                const cursor_value = try p.readGlobal(f.global, ctx.globals[f.global]);
                try p.constrain(cursor_value, 1, umax);
                return p.atExit(cursor_value);
            },
            .checked_product => {
                if (size.lo != 0) try p.constrain(base, 0, f.bound / size.lo);
                if (base.lo != 0) try p.constrain(size, 0, f.bound / base.lo);
                var product = try p.binary(108, p.atExit(base), p.atExit(size));
                try p.constrain(product, 0, f.bound);
                product.intersect(0, f.bound);
                return product;
            },
            .allocate => {
                if (!p.report.collecting) p.report.allocations += 1;
                // A successful allocation also constrains the request by
                // the cursor's minimum, even for an aligned allocation.
                const remaining = if (cursor) |old| f.bound -| old.lo else f.bound;
                try p.constrain(size, 0, remaining);
                const bytes = @min(size.lo, f.bound);
                var ptr = Value{ .hi = f.bound - bytes, .borrow = .{
                    .memory = f.mem,
                    .bytes = bytes,
                    .epoch = p.version(f.mem),
                    .extent = size.expr,
                    .origin = .{ .function_index = @intCast(ctx.at), .instruction_index = @intCast(pc) },
                } };
                if (cursor) |old| {
                    // The returned address is the pre-call cursor. Preserve
                    // its identity but issue a fresh extent for this request.
                    ptr.expr = old.expr;
                    ptr.alignment = old.zeros();
                    ptr.intersect(old.lo, old.hi);
                    var n = size.summary();
                    n.expr = size.expr;
                    if (!f.align_end) n = try roundUp(p, n, f.padding);
                    var end = try p.binary(106, ptr, n);
                    if (f.align_end) end = try roundUp(p, end, f.padding);
                    // Padding is reserved storage, not payload. Do not
                    // propagate the new borrow to the next allocation.
                    end.borrow = null;
                    end.span = .{ .memory = f.mem, .bytes = 0 };
                    const limit = if (f.align_end) (f.bound + f.padding) & ~f.padding else f.bound;
                    end.intersect(ptr.lo +| bytes, limit);
                    try p.globals.put(p.report.a, f.global, end);
                    try p.range(f.mem, ptr, size);
                }
                p.ensure(f.mem, @as(u64, ptr.lo) + bytes);
                return ptr;
            },
            .reserve => {
                try p.constrain(size, 0, f.bound);
                try p.reserveEnd(f.mem, size);
                try p.range(f.mem, try p.literal(0), size);
            },
            .ensure => {
                const request = if (f.page_test) |t| blk: {
                    const test_value = try p.binary(t.op, size, try p.literal(t.threshold));
                    break :blk try p.binary(106, try p.literal(t.add), test_value);
                } else size;
                try @import("proof_pages.zig").ensured(p, f.mem, request);
            },
            .range, .extend => {
                try p.constrain(base, 0, f.bound -| size.lo);
                try p.constrain(size, 0, f.bound -| base.lo);
                try p.remember(f.mem, base, size.lo);
                try p.range(f.mem, base, size);
                if (f.kind == .extend) {
                    var end = try p.binary(106, base, size);
                    end.intersect(base.lo +| size.lo, f.bound);
                    end.span = .{ .memory = f.mem, .bytes = 0 };
                    return end;
                }
            },
            .unknown => p.expire(f.rewinds),
            else => {},
        }
        const operands = p.stack.items;
        const actual = if (operands.len >= s.args.len) operands[operands.len - s.args.len ..] else &.{};
        try applyGlobals(p, &s.exit_cells, actual, ctx.globals);
        // Bind the caller's exact words before emitting relations that
        // name them. Replacing either endpoint afterwards strands the
        // postconditions on a temporary symbol.
        if (traced) try trace.bindGlobals(p);
        if (f.stores != 0) try s.exit_contents.apply(p, actual, ctx.globals);
        if (actual.len == s.args.len) {
            try s.exit_predicates.apply(p, actual, ctx.globals);
            try s.exit_ranges.apply(p, actual, ctx.globals);
        }
        var ret = if (s.results.len == 1) try ctx.bindResult(p, s, 0, if (traced) trace.result else null) else Value{};
        if (f.finite) |spec| if (spec.atCall(ctx, p, actual)) |b| {
            ret.intersect(b.lo, b.hi);
        };
        if (s.results.len == 1 and actual.len == s.args.len)
            try s.return_ranges.bind(p, actual, ctx.globals, &ret, s.exit_ranges);
        if (f.kind == .unknown and actual.len == s.args.len and (s.updates.rules.len != 0 or s.updates.bounds.len != 0)) {
            if (s.results.len == 1) ret = try p.symbolic(ret);
            try s.updates.apply(p, &previous, actual, ret, ctx.globals);
        }
        if (s.results.len == 1 and s.result_order.active()) {
            var single = [_]Value{try p.symbolic(ret)};
            try s.result_order.apply(p, actual, &single);
            ret = single[0];
        }
        if (traced) try trace.commit(p);
        if (f.window) |w| try bindWindow(p, ctx.globals, w, &ret);
        return ret;
    }
    // Rebind results before the call arguments are popped. An extent can
    // be a sibling value even when it was loaded inside the callee.
    pub fn tuple(ctx: Context, p: *proof.State, j: u32, n: usize) ![]Value {
        const s = ctx.old[j];
        if (s.results.len != n) return error.InvalidBlock;
        const values = try p.report.a.alloc(Value, n);
        for (values, 0..) |*v, i| v.* = try p.symbolic(try ctx.bindResult(p, s, i, null));
        try p.tagTuple(values, s.results, s.tagged.rows.items, 0);
        if (s.result_order.active() and p.stack.items.len >= s.args.len)
            try s.result_order.apply(p, p.stack.items[p.stack.items.len - s.args.len ..], values);
        // Bind only after every slot has its caller-side identity. Only
        // summaries common to every normal return survive the merge.
        for (s.results, values) |slot, v| {
            const r = slot.result_region orelse continue;
            const width = try r.width.bindBoundary(p, values, &.{});
            try p.range(r.mem, v, width);
            try p.remember(r.mem, v, width.lo);
        }
        for (s.results, values) |slot, *v| if (v.borrow) |*b| {
            if (slot.length_slot) |k| {
                b.extent = values[k].expr;
                b.bytes = @max(b.bytes, values[k].lo);
            }
            if (b.extent) |extent| try p.range(b.memory, v.*, .{ .expr = extent });
        };
        return values;
    }
    fn bindResult(ctx: Context, p: *proof.State, s: Summary, i: usize, exact: ?Value) !Value {
        const slot = s.results[i];
        var ret = slot.value;
        if (slot.expr) |expr| {
            const args = p.stack.items;
            const actual = args[args.len - s.args.len ..];
            var buf: [4]Value = undefined;
            const fields = try slot.refs.bind(p, actual, ctx.globals, &buf);
            const value = try expr.evaluate(p, actual, ctx.globals, fields, true);
            ret.intersect(value.lo, value.hi);
            ret.expr = value.expr;
            ret.alignment = @max(ret.alignment, value.zeros());
            if (value.span) |span| if (ret.span == null or (ret.span.?.memory == span.memory and ret.span.?.bytes < span.bytes)) {
                ret.span = span;
            };
            refineBorrow(&ret, value);
            if (ret.nonzero_borrow == null) ret.nonzero_borrow = value.nonzero_borrow;
            if (ret.nonzero_span == null) ret.nonzero_span = value.nonzero_span;
            ret.displacement = value.displacement;
            ret.lower = value.lower;
        }
        if (ret.nonzero_borrow) |*b| b.epoch = p.version(b.memory);
        if (ret.borrow) |*b| {
            b.epoch = p.version(b.memory);
            if (slot.extent) |ext| {
                const args = p.stack.items;
                const len = try ext.bindBoundary(p, args[args.len - s.args.len ..], ctx.globals);
                b.extent = len.expr;
                b.bytes = @max(b.bytes, len.lo);
            }
        }
        if (exact) |v| Trace.bind(&ret, v);
        if (slot.region) |part| {
            const stack = p.stack.items;
            const len = try part.width.bindBoundary(p, stack[stack.len - s.args.len ..], ctx.globals);
            ret = try p.symbolic(ret);
            try p.range(part.mem, ret, len);
            try p.remember(part.mem, ret, len.lo);
        }
        return s.result_cases.bind(i, ret, p);
    }
    pub fn finish(ctx: Context, p: *proof.State, skip: usize) !void {
        if (ctx.floors) |floors| {
            floors.finish(ctx.at, p.pages);
            floors.boundary(ctx.at, .result, ctx.old[ctx.at].result_cases, p, skip);
        }
        const next = ctx.next orelse return;
        const dest = &next[ctx.at];
        if (ctx.entry_values) |inputs| try dest.updates.observe(dest.allocator, p, inputs.*, if (dest.results.len == 1) p.top(skip) else .{}, !dest.has_exit);
        try dest.exit_predicates.observe(dest.allocator, p, p.params, !dest.has_exit);
        try dest.exit_ranges.observe(dest.allocator, p, p.params, !dest.has_exit);
        try mergeGlobals(dest.allocator, &dest.exit_cells, p, !dest.has_exit, p.params);
        if (ctx.effects[ctx.at].stores != 0) try dest.exit_contents.observe(dest.allocator, p, p.params, !dest.has_exit);
        const merge = dest.tagged.rows.items.len == 16;
        const row = try dest.tagged.start(dest.allocator, dest.results.len, p.pages);
        const boundary = if (p.stack.items.len >= dest.results.len + skip) blk: {
            const high = p.stack.items.len - skip;
            break :blk p.stack.items[high - dest.results.len .. high];
        } else &.{};
        try dest.result_order.observe(dest.allocator, p, p.params, boundary, !dest.has_exit);
        for (dest.results, 0..) |*slot, i| {
            const result = p.top(skip + dest.results.len - 1 - i);
            const exit = p.atExit(result);
            if (dest.results.len == 1) try dest.return_ranges.observe(dest.allocator, p, exit);
            try dest.result_cases.observeBoundary(dest.allocator, i, exit, p);
            var v = transferRefined(p, exit);
            const region = Projected.physical(p, p.params, exit);
            const sibling_region = if (row != null) Projected.returned(p, boundary, exit) else null;
            var refs = FieldRefs{};
            const returned = if (result.expr) |e| refs.capture(p, p.params, e) else null;
            if (returned == null) refs = .{};
            const ext = Projected.live(p, p.params, exit, &v);
            var sibling: ?usize = null;
            if (v.borrow != null and exit.borrow != null and exit.borrow.?.extent != null) {
                for (0..dest.results.len) |k| {
                    if (i == k) continue;
                    const length = p.top(skip + dest.results.len - 1 - k);
                    if (proof.State.same(length.expr, exit.borrow.?.extent)) {
                        sibling = k;
                        break;
                    }
                }
            }
            if (row) |tuple_row| try TaggedResults.record(dest.allocator, p, &tuple_row.slots[i], exit, v, sibling, merge, skip, dest.results.len);
            if (!dest.has_exit) {
                slot.* = .{ .result_region = sibling_region, .region = region, .value = v, .refs = refs, .expr = returned, .extent = ext, .length_slot = sibling };
            } else {
                capacityJoin(&slot.value, v, dest.outgoing, p.pages, false);
                if (!std.meta.eql(slot.expr, returned) or !std.meta.eql(slot.refs, refs)) {
                    slot.expr = null;
                    slot.refs = .{};
                }
                if (!std.meta.eql(slot.region, region)) slot.region = null;
                if (!std.meta.eql(slot.result_region, sibling_region)) slot.result_region = null;
                if (!std.meta.eql(slot.extent, ext)) slot.extent = null;
                if (slot.length_slot != sibling) slot.length_slot = null;
            }
        }
        var view = proof.State.Snapshot{ .state = p };
        for (dest.returned_args, p.params) |*d, x| {
            const post = view.atExit(x).summary();
            if (dest.has_exit) capacityJoin(d, post, dest.outgoing, p.pages, false) else d.* = post;
        }
        if (!dest.has_exit) {
            @memcpy(dest.outgoing, p.pages);
            dest.has_exit = true;
        } else {
            for (dest.outgoing, p.pages) |*d, n| d.* = @min(d.*, n);
        }
    }
};

pub const Contract = struct {
    function: S,
    requires: []const struct { param: usize, min: u32 = 0, max: u32 = std.math.maxInt(u32) } = &.{},
    ensures: ?struct { min: u32 = 0, max: u32 = std.math.maxInt(u32) } = null,
    pages: []const struct { memory: usize, min: u32 } = &.{},
};
// Assertions must follow from the inferred summaries. They never supply
// assumptions to the analyzer, including in mutually recursive code.
pub fn checkContracts(funcs: anytype, sums: []Summary, contracts: []const Contract) !void {
    for (contracts) |contract| {
        var match: ?usize = null;
        for (funcs, 0..) |d, i| if (!d.host and std.mem.eql(u8, d.name, contract.function)) {
            if (match != null) return error.AmbiguousContract;
            match = i;
        };
        const i = match orelse return error.UnknownContractFunction;
        const s = sums[i];
        for (contract.requires) |req| {
            if (req.param >= s.args.len or funcs[i].params[req.param] != 0x7f) return error.InvalidContract;
            const v = s.args[req.param];
            if (v.lo < req.min or v.hi > req.max) return error.UnprovenPrecondition;
        }
        if (contract.ensures) |post| {
            if (!std.mem.eql(u8, funcs[i].results, "\x7f")) return error.InvalidContract;
            if (s.results[0].value.lo < post.min or s.results[0].value.hi > post.max) return error.UnprovenPostcondition;
        }
        for (contract.pages) |req| {
            if (req.memory >= s.outgoing.len) return error.InvalidContract;
            if (s.outgoing[req.memory] < req.min) return error.UnprovenPostcondition;
        }
    }
}
