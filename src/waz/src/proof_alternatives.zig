//! Prove an access independently for each incoming static object. Absolute
//! address joins lose this relation when a shared kernel takes many buffers.
//! No widening across allocations and no inference from integer addresses.
const std = @import("std");
const Proof = @import("proof.zig");
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Context = @import("inference.zig").Context;

const Phase = @import("proof_residues.zig").Phase;
const Window = @import("proof_record_window.zig");
const Replay = @import("proof_scalar_slice.zig");
const Family = @import("proof_invocations.zig");
const Projection = @import("proof_relative.zig").Projection;

const Demand = struct {
    ctx: Context,
    layout: Layout,
    objects: []const Report.StaticObject,
    stable: []const ?u32,
    memory: u32,
    site: *const Report.Site,
    pc: usize,
    residues: u64,
    // Only the producer of this exact transfer operand can use its
    // length. SSA numbers are local to the guarded activation.
    transfer_address: ?u32,
    found: [64]u32 = undefined,
    // Spatial and lifetime evidence must come from the same complete
    // traversal. An exhausted lender set loses only the second proof.
    size: struct { objects: usize = 0, origins: ?usize = 0 } = .{},
    origins: [64]Projection = undefined,
    fuel: usize = 2048,
    replay: Replay,

    const Call = Replay.Call;

    // A literal null paired with an empty transfer touches no object.
    // Require the actual argument itself, not an interval containing
    // zero or a pointer whose arithmetic happens to produce zero.
    fn nullArgument(d: *const Demand, funcs: anytype, f: usize, id: u32, call: *const Call) bool {
        const s = d.ctx.effects[f].ssa orelse return false;
        const slot = (s.parameter(id) orelse return false) - s.phi_start;
        const outer = d.ctx.effects[call.caller].ssa orelse return false;
        const args = outer.uses[call.pc].args;
        if (slot >= args.len) return false;
        const actual = args[slot];
        const code = funcs[call.caller].lowered.?.code.items;
        if (actual == 0 or actual > code.len) return false;
        const op = code[actual - 1];
        return op.op == 65 and op.arg == 0 and op.object == null;
    }
    const Trace = struct {
        call: ?*const Call = null,
        arm: ?@import("ssa_ir.zig").Condition = null,
        // The access guard belongs only to this activation. Never
        // transfer it across a call or reuse it on an earlier lap.
        guarded_use: ?u32 = null,
        // After crossing one indexed add with an absolute interval proof,
        // allow only exact forwarding of the folded symbolic operand.
        root: bool = false,
        // Displacement relative to this particular alternative. Absolute
        // residues can describe a union with incompatible base alignment.
        phase: Phase = Phase.fixed(0),
        window: Window = .{},
        // Outstanding subtraction. Cancel only against a lower bound
        // proved for every incoming index, never against the memarg.
        debit: u64 = 0,
    };

    // A failed unbound proof can lose the correlation between an object
    // and the size supplied beside it. Demand the same access in every
    // invocation, preserving the union of all of their concrete origins.
    fn perCaller(d: *Demand, funcs: anytype, f: usize, block: usize, id: u32, end: u64, family: ?Family) bool {
        const cfg = d.ctx.effects[f].graph.?;
        if (!d.layout.complete or d.ctx.old[f].external or cfg.blocks[0].incoming.len != 0) return false;
        const callers = d.layout.callers[f].items;
        if (callers.len == 0) return false;
        d.size = .{};
        d.fuel = 2048;
        // The direct caller list is unbounded, so keep one structural
        // budget there. A Family already caps both path count and total
        // SSA size. Give each of its independent solutions its own walk:
        // earlier paths must not exhaust a later binding's search.
        const ctx = d.ctx;
        defer {
            d.ctx = ctx;
            d.replay.ctx = ctx;
        }
        if (family) |rows| {
            var witnessed = false;
            for (rows.paths, 0..) |*call, i| {
                const reaches = rows.reaches(i, block);
                const saved = d.size;
                d.fuel = 2048;
                d.ctx = rows.bind(ctx, i);
                d.replay.ctx = d.ctx;
                d.replay.fuel = 2048;
                // Narrow only this demand. The joined width still governs
                // record boundaries and the absolute-interval shortcut.
                if (end > std.math.maxInt(u32)) return false;
                const limit = Family.transferEnd(funcs, d.ctx, f, d.pc, d.site, @intCast(end));
                // The linear-memory check still applies to both operands.
                // Only a nonempty binding can witness the storage origin.
                if (limit == 0 and Family.isTransfer(funcs[f].lowered.?.code.items[d.pc].op) and
                    d.nullArgument(funcs, f, id, call)) continue;
                // Provenance includes every incoming symbol. Retain the
                // full proof when even unused bindings fit, but never let
                // an unreachable binding supply the only witness.
                const fits = d.walk(funcs, f, block, id, limit, 96, .{ .call = call });
                if (reaches) {
                    if (!fits) return false;
                    witnessed = true;
                } else if (!fits) d.size = saved;
            }
            return witnessed and d.size.objects != 0;
        }
        for (callers) |site| {
            const call = Call{ .caller = site.caller, .pc = site.pc, .parent = null };
            d.replay.fuel = 2048;
            if (!d.walk(funcs, f, block, id, end, 96, .{ .call = &call })) return false;
        }
        return true;
    }

    fn paired(d: *Demand, funcs: anytype, f: usize, block: usize, address: u32) bool {
        const caps = @import("proof_choice.zig").widths(d.ctx, funcs[f].lowered.?.code.items, f, d.pc, address) orelse return false;
        const select = d.ctx.effects[f].ssa.?.uses[address - 1];
        const original = d.site;
        defer d.site = original;
        d.size = .{};
        d.fuel = 2048;
        for ([_]u32{ select.x, select.y }, caps) |id, cap| {
            var arm = original.*;
            arm.width_max = @min(arm.width_max, cap);
            d.site = &arm;
            if (!d.walk(funcs, f, block, id, @as(u64, arm.offset) + arm.width_max, 96, .{})) return false;
        }
        return true;
    }

    // A symbolic path supplies a bound on the displacement from this
    // object. Intersect it with the union of addresses observed at use.
    // Never use that union to select an origin or justify a wrapped sum.
    fn fitsOrigin(d: *const Demand, obj: Report.StaticObject, end: u64) bool {
        if (end <= obj.bytes) return true;
        const site = d.site;
        const tail = @as(u64, site.offset) + site.width_max;
        if (d.transfer_address != null or tail > end or @as(u64, obj.base) + end > 1 << 32) return false;
        const first = @max(obj.base, site.address_min);
        const last: u32 = @intCast(@min(site.address_max, @as(u64, obj.base) + end - tail));
        if (first > last) return false;
        var high: ?u32 = null;
        if (site.address_ranges.len == 0) {
            high = last;
        } else {
            for (site.address_ranges) |part| {
                const hi = @min(last, part.high);
                if (@max(first, part.low) <= hi) high = @max(high orelse 0, hi);
            }
        }
        var ceiling = high orelse return false;
        if (@import("proof_residues.zig").intersect(first, ceiling, d.residues)) |bounds|
            ceiling = bounds[1];
        return @as(u64, ceiling - obj.base) + tail <= obj.bytes;
    }

    fn accept(d: *Demand, id: u32, end: u64, origin: Projection) bool {
        const obj = d.objects[id];
        if (obj.memory != d.memory or !d.fitsOrigin(obj, end)) return false;
        if (d.size.origins) |n| {
            for (d.origins[0..n]) |item| {
                if (std.meta.eql(origin, item)) break;
            } else if (n == d.origins.len) {
                d.size.origins = null;
            } else {
                d.origins[n] = origin;
                d.size.origins = n + 1;
            }
        }
        if (std.mem.indexOfScalar(u32, d.found[0..d.size.objects], id) != null) return true;
        if (d.size.objects == d.found.len) return false;
        d.found[d.size.objects] = id;
        d.size.objects += 1;
        return true;
    }

    // At p we require p >= base + debit and p - debit + end <= limit.
    // Substituting p - [lo, hi] increases the first demand by hi and
    // reduces the second by lo. Keep the difference in end so that even
    // a large backwards step needs no signed endpoint arithmetic.
    const Step = struct { trace: Trace, end: u64 };

    fn displace(d: *Demand, funcs: anytype, f: usize, block: usize, index: u32, end: u64, trace: Trace, subtract: bool) ?Step {
        const fx = d.ctx.effects[f];
        const code = funcs[f].lowered.?.code.items;
        if (index == 0 or index >= d.ctx.relative.?[f].len) return null;
        if (index <= code.len and code[index - 1].returnsRelocation()) return null;
        const s = fx.ssa.?;
        var value = d.replay.scalar(funcs, f, block, index, trace.call, 24);
        if (trace.arm) |arm| {
            const narrowed = d.replay.onArm(code, f, block, arm, index, 12);
            value.lo = @max(value.lo, narrowed.lo);
            value.hi = @min(value.hi, narrowed.hi);
        }
        if (value.lo > value.hi) return null;
        if (index < fx.residues.len) {
            if (@import("proof_residues.zig").intersect(value.lo, value.hi, fx.residues[index])) |bounds| {
                value.lo = bounds[0];
                value.hi = bounds[1];
            }
        }
        var next = trace;
        var phase = if (value.lo == value.hi) Phase.fixed(value.lo) else Phase.of(code, s, fx.residues, index);
        next.window = if (subtract)
            trace.window.add(-@as(i64, value.hi), -@as(i64, value.lo))
        else
            trace.window.add(value.lo, value.hi);
        // A multiple of a row stride stays a multiple after negation.
        if (value.lo != value.hi and index <= code.len and code[index - 1].op == 108) {
            const mul = s.uses[index - 1];
            const x = d.replay.scalar(funcs, f, block, mul.x, trace.call, 16);
            const y = d.replay.scalar(funcs, f, block, mul.y, trace.call, 16);
            for ([_]Proof.Value{ x, y }) |factor| {
                if (factor.lo == factor.hi and @ctz(factor.lo) > phase.bits)
                    phase = .{ .bits = @ctz(factor.lo) };
            }
            if (trace.window.product(x, y)) |rows| next.window = rows;
        }
        if (subtract) phase.residue = 0 -% phase.residue;
        next.phase = trace.phase.add(phase);
        if (subtract) {
            next.debit += value.hi;
            return .{ .trace = next, .end = end + (value.hi - value.lo) };
        }
        const cancelled = @min(value.lo, trace.debit);
        next.debit -= cancelled;
        return .{ .trace = next, .end = end + (value.hi - cancelled) };
    }

    // IDs are local to a single SSA body. At a phi the incoming value
    // belongs to the predecessor, even when it names a different slot.
    fn walk(d: *Demand, funcs: anytype, f: usize, block: usize, id: u32, end: u64, depth: usize, trace: Trace) bool {
        if (depth == 0 or d.fuel == 0 or id == 0 or end > std.math.maxInt(u32)) return false;
        d.fuel -= 1;
        const fx = d.ctx.effects[f];
        const s = fx.ssa orelse return false;
        const cfg = fx.graph.?;
        const facts = d.ctx.relative.?[f];
        if (id >= facts.len) return false;
        if (id >= s.phi_start) {
            if (block != 0) if (s.parameter(id)) |root|
                return d.walk(funcs, f, 0, root, end, depth - 1, trace);
            const first = s.blocks[block].first;
            if (id < first or id - first >= s.locals + cfg.blocks[block].height) return false;
            const slot = id - first;
            var reached = false;
            if (block == 0) {
                if (trace.call) |call| {
                    const outer = d.ctx.effects[call.caller];
                    const args = outer.ssa.?.uses[call.pc].args;
                    if (slot >= args.len) return false;
                    return d.walk(funcs, call.caller, outer.graph.?.block_at[call.pc], args[slot], end, depth - 1, .{ .call = call.parent, .root = trace.root, .phase = trace.phase, .window = trace.window, .debit = trace.debit });
                }
                if (slot >= funcs[f].params.len or d.ctx.old[f].external or !d.layout.complete) return false;
                for (d.layout.callers[f].items) |call| {
                    const outer = d.ctx.effects[call.caller];
                    const args = outer.ssa.?.uses[call.pc].args;
                    var parent = trace;
                    parent.arm = null;
                    parent.guarded_use = null;
                    if (slot >= args.len or !d.walk(funcs, call.caller, outer.graph.?.block_at[call.pc], args[slot], end, depth - 1, parent)) return false;
                    reached = true;
                }
            } else {
                // Travel is emitted only for a closed induction over every
                // reachable back edge. Count it once, on the entry edge.
                const travel = facts[id].boundedTravel();
                for (cfg.blocks[block].incoming) |k| {
                    const e = cfg.edges[k];
                    if (!cfg.blocks[e.from].reachable) continue;
                    if (e.from >= block) {
                        const distance = travel orelse return false;
                        if (trace.root and (distance.ahead != 0 or distance.back != 0)) return false;
                        continue;
                    }
                    const v = s.argument(cfg, e, slot);
                    var incoming = trace;
                    incoming.arm = if (e.kind == .yes or e.kind == .no)
                        .{ .id = s.blocks[e.from].condition, .taken = e.kind == .yes }
                    else
                        null;
                    var upper = end;
                    if (travel) |distance| {
                        incoming.phase = trace.phase.add(.{ .bits = facts[id].travel_bits });
                        incoming.window = trace.window.add(-@as(i64, distance.back), distance.ahead);
                        // end is relative to the outstanding debit. Preserve
                        // the upper endpoint when moving the lower end back.
                        incoming.debit += distance.back;
                        upper += @as(u64, distance.back) + distance.ahead;
                    }
                    if (!d.walk(funcs, f, e.from, v, upper, depth - 1, incoming)) return false;
                    reached = true;
                }
            }
            return reached;
        }
        const code = funcs[f].lowered.?.code.items;
        const producer = s.definition(code, id) orelse return false;
        const op = code[producer.pc];
        const u = s.uses[producer.pc];
        const at_transfer = d.transfer_address == id and trace.guarded_use == cfg.block_at[producer.pc] and
            cfg.block_at[producer.pc] == block;
        switch (op.op) {
            16 => {
                const call = Call{ .caller = f, .pc = producer.pc, .parent = trace.call };
                const callee = d.ctx.effects[op.arg];
                const body = callee.ssa orelse return false;
                const graph = callee.graph orelse return false;
                var reached = false;
                for (graph.blocks[graph.blocks.len - 1].incoming) |k| {
                    const edge = graph.edges[k];
                    if (!graph.blocks[edge.from].reachable) continue;
                    const result = body.returnValue(edge, op.give, producer.index) orelse return false;
                    if (!d.walk(funcs, op.arg, edge.from, result, end, depth - 1, .{ .call = &call, .root = trace.root, .phase = trace.phase, .window = trace.window, .debit = trace.debit })) return false;
                    reached = true;
                }
                return reached;
            },
            35, 65 => {
                // A global denotes the same allocation only when every write
                // restores its original symbolic base. A literal is insufficient.
                const obj = if (op.op == 35) blk: {
                    if (op.aux != 0 or op.arg >= d.stable.len) return false;
                    break :blk d.stable[op.arg] orelse return false;
                } else op.object orelse return false;
                const array = d.objects[obj];
                const start = array.base;
                const origin = Projection{ .function = @intCast(f), .id = id };
                const value = if (op.op == 35) start else op.arg;
                if (trace.root) {
                    // Folding retains a symbol only for non-wrapping
                    // displacements. A negative bias can be cancelled by
                    // the final unsigned index. A carry would put the sum
                    // below the biased operand, hence below the array.
                    // Test the address before adding the memory immediate.
                    if (value > start or d.site.address_min < start or !array.covers(d.site.*, d.residues)) return false;
                    // A final absolute interval can prove the bytes, but
                    // cannot distinguish a scalar displacement from an
                    // address supplied outside this module.
                    if (d.site.provenance.external) d.size.origins = null;
                    return d.accept(obj, d.site.endMax() - start, origin);
                }
                if (value < start or value - start < trace.debit) return false;
                if (!array.withinRecord(d.site.*, d.residues)) {
                    const stride = array.record_bytes;
                    const cell: u64 = std.math.gcd(@as(u64, stride), @as(u64, 1) << trace.phase.bits);
                    const displacement = @as(u64, value - start) + trace.phase.residue + d.site.offset;
                    if (displacement % cell + d.site.width_max > cell and
                        !trace.window.fits(stride, @as(u64, value - start) + d.site.offset, d.site.width_max)) return false;
                }
                return d.accept(obj, end + (value - start) - trace.debit, origin);
            },
            27 => {
                // Both operands are evaluated. The predicate narrows only
                // the address consumed after selection, never a load used
                // to compute either operand.
                for ([_]u32{ u.x, u.y }, [_]bool{ true, false }) |operand, taken| {
                    var selected = trace;
                    if (cfg.block_at[producer.pc] == block)
                        selected.arm = .{ .id = u.z, .taken = taken };
                    if (!d.walk(funcs, f, block, operand, end, depth - 1, selected)) return false;
                }
                return true;
            },
            107 => {
                if (trace.root or u.y == 0) return false;
                if (@import("proof_previous.zig").cancelStep(cfg, s, code, @intCast(block), u.x, u.y)) |base| {
                    var before = trace;
                    before.arm = null;
                    before.guarded_use = null;
                    const old = d.size;
                    if (d.walk(funcs, f, base.block, base.id, end, depth - 1, before)) return true;
                    d.size = old;
                }
                if (trace.guarded_use) |use| {
                    if (u.y <= code.len and code[u.y - 1].op != 65 and
                        @import("proof_previous.zig").recovers(cfg, s, code, @intCast(block), use, id))
                    {
                        var back = trace;
                        back.arm = null;
                        back.guarded_use = null;
                        return d.walk(funcs, f, block, u.x, end, depth - 1, back);
                    }
                }
                var step = d.displace(funcs, f, block, u.y, end, trace, true) orelse return false;
                // (p - n) + n ends at p. The full debit still checks the
                // earliest start. Match the actual length in this block
                // before crossing any calls, joins or other arithmetic.
                if (at_transfer and s.uses[d.pc].z == u.y)
                    step.end = step.trace.debit + d.site.offset;
                return d.walk(funcs, f, block, u.x, step.end, depth - 1, step.trace);
            },
            106 => {
                if (trace.root) return false;
                // A wrapping unsigned add to a base at or below the array ends
                // below it. The observed interval therefore suffices if no
                // displacement or loop travel separates this sum from use.
                // A correlated length can make the endpoint exact while
                // the start still varies. Check the displacement itself.
                if (trace.debit == 0 and end == @as(u64, d.site.offset) + d.site.width_max and
                    trace.window.low == 0 and trace.window.high == 0 and trace.window.period == 0)
                {
                    const saved = d.size;
                    for ([_]u32{ u.x, u.y }) |base| {
                        if (d.walk(funcs, f, block, base, end, depth - 1, .{ .call = trace.call, .root = true })) return true;
                        d.size = saved;
                    }
                }
                // An unsigned byte displacement may not wrap the object.
                // Keep only witnesses from a complete interpretation.
                const old = d.size;
                for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, index| {
                    var step = d.displace(funcs, f, block, index, end, trace, false) orelse continue;
                    // Bound index + length before the base is selected.
                    // Every base must independently satisfy this demand.
                    if (at_transfer) {
                        const off = d.site.offset;
                        step.end = off + @import("proof_choice.zig").guardedEnd(d.ctx, code, f, d.pc, index, facts[index].low, step.end - off);
                    }
                    if (d.walk(funcs, f, block, base, step.end, depth - 1, step.trace)) return true;
                    d.size = old;
                }
                return false;
            },
            else => return false,
        }
    }
};

pub fn prove(r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, site: *Report.Site, f: usize, pc: usize, id: u32, residues: u64, stable: []const ?u32, cache: *Family.Cache, sources: @import("proof_provenance.zig").CallSources) !void {
    if (ctx.relative == null or site.live_allocation or site.static_extent != null) return;
    for (site.provenance.sources) |src| {
        if (r.allocation_sources[src].object != null) break;
    } else return;
    var numeric = try Proof.State.init(r, funcs[f].name, 0, 0);
    const bulk = Family.isTransfer(funcs[f].lowered.?.code.items[pc].op);
    var demand = Demand{ .transfer_address = if (bulk) id else null, .ctx = ctx, .layout = layout, .objects = r.static_objects, .stable = stable, .memory = site.memory, .site = site, .pc = pc, .residues = residues, .replay = .{ .ctx = ctx, .numeric = &numeric } };
    const end = @as(u64, site.offset) + site.width_max;
    const block = ctx.effects[f].graph.?.block_at[pc];
    var bindings: ?Family = null;
    if (!demand.walk(funcs, f, block, id, end, 96, .{ .guarded_use = block }) and !demand.paired(funcs, f, block, id) and !demand.perCaller(funcs, f, block, id, end, null)) {
        if (@import("proof_return_choice.zig").infer(funcs, ctx, r.static_objects, site, f, pc, id)) |choice| {
            demand.size = .{ .objects = choice.len, .origins = null };
            @memcpy(demand.found[0..choice.len], choice.objects[0..choice.len]);
            site.width_max = choice.max;
            site.end_bound = @min(site.end_bound orelse choice.end, choice.end);
        } else {
            const family = try cache.get(funcs, ctx, layout, f, if (bulk) .sized else .fixed);
            if (!demand.perCaller(funcs, f, block, id, end, family)) return;
            bindings = family;
        }
    }
    if (demand.size.objects == 0) return;
    const objects = demand.found[0..demand.size.objects];
    // If the index itself might carry an unrelated pointer, folding it
    // into a displacement would erase that origin.
    var all_sources = true;
    for (site.provenance.sources) |src| {
        const obj = r.allocation_sources[src].object orelse return;
        if (std.mem.indexOfScalar(u32, objects, obj) == null) all_sources = false;
    }
    if (!all_sources and !try sources.covered(bindings orelse return, block, objects)) return;
    // Each successful leaf has already checked its own record width.
    std.mem.sort(u32, objects, {}, std.sort.asc(u32));
    if (demand.size.origins) |len| {
        // A public scalar index may influence the displacement. The
        // walk must terminate at a symbolic definition on every path:
        // a public pointer parameter cannot itself supply such a leaf.
        if (all_sources and !site.provenance.loaded and !site.provenance.other_memory)
            try sources.retainOrigins(demand.origins[0..len]);
    }
    if (objects.len == 1) site.static_extent = objects[0] else site.static_alternatives = try r.a.dupe(u32, objects);
    if (site.status != .unproven) site.live_allocation = true;
}
