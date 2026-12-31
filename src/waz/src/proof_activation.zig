//! Bound the lifetime of a nonescaping typed address by one invocation.
//! The underlying static storage can remain live across many invocations.
const std = @import("std");
const IR = @import("stack_ir.zig");
const SSA = @import("ssa_ir.zig");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;
const Liveness = @import("proof_liveness.zig");
const Borrow = @import("proof_borrow.zig");

pub const Reference = struct {
    function_index: u32,
    instruction_index: u32,
    root_instruction: u32,
    kind: enum { memarg, local, projection, result },
    stack_only: bool = false,
    // The use itself is outside every enclosing Wasm loop. A call can
    // still create another activation of this function.
    once_per_activation: bool = false,
    no_live_backedge: bool = false,
    // Direct calls that may suspend the owner after this reference
    // exists. Null keeps the whole call graph, including on budget loss.
    suspension_calls: ?[]const u32 = null,
    live_ranges: ?[]const Liveness.Range = null,
};

const Graph = @import("flow_ir.zig");
const Tagged = @import("proof_tagged_loan.zig");
const ReturnFlow = @import("proof_return_flow.zig");
const Projection = @import("proof_relative.zig").Projection;
const Marks = struct {
    seen: [][]bool,
    flow: ?ReturnFlow,
    return_only: std.AutoHashMapUnmanaged(Projection, void) = .empty,

    fn returned(m: *const Marks) ?ReturnFlow.Returned {
        return if (m.flow) |flow| flow.returned else null;
    }
};

// A parameter escapes if any of its uses reaches a sink. Move from a
// marked entry parameter to the matching argument of every direct call.
// Each (function, SSA value) is visited at most once, including recursion.
const Escapes = struct {
    allocator: A,
    seen: [][]bool,
    work: std.ArrayList(Value) = .empty,

    const Value = struct { function: u32, block: u32, id: u32 };

    fn mark(e: *Escapes, f: usize, block: u32, id: u32) !void {
        if (id == 0 or e.seen[f][id]) return;
        e.seen[f][id] = true;
        try e.work.append(e.allocator, .{ .function = @intCast(f), .block = block, .id = id });
    }

    fn seed(e: *Escapes, f: usize, code: []const IR.Inst, cfg: Graph, s: SSA, arity: usize, summarize: bool) !bool {
        for (cfg.blocks, 0..) |b, index| {
            if (!b.reachable or b.start == code.len) continue;
            const bi: u32 = @intCast(index);
            // A branch condition is consumed here. If another use of
            // that SSA value escapes it is traced from that use.
            for (b.start..b.end) |pc| {
                const ins = code[pc];
                const u = s.uses[pc];
                for (ReturnFlow.sinks(ins, u) orelse return false) |id| try e.mark(f, bi, id);
            }
            if (summarize) continue;
            for (b.outgoing) |edge| {
                if (cfg.blocks[edge.to].start != code.len) continue;
                for (0..arity) |i| try e.mark(f, bi, s.returnValue(edge, arity, i) orelse return false);
            }
        }
        return true;
    }

    fn trace(a: A, funcs: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), objects: []const Report.StaticObject) !?Marks {
        const effects = ctx.effects;
        if (!layout.complete) return null;
        var e = Escapes{ .allocator = a, .seen = try a.alloc([]bool, funcs.len) };
        defer e.work.deinit(a);
        // If summary construction cannot finish, keep all returns as
        // escape sinks, exactly as for a missing call-site dependency.
        const returns = try ReturnFlow.init(a, funcs, ctx, objects);
        for (funcs, effects, 0..) |d, fx, f| {
            const code = d.lowered.?.code.items;
            const s = fx.ssa orelse {
                if (code.len != 0) return null;
                e.seen[f] = &.{};
                continue;
            };
            e.seen[f] = try a.alloc(bool, s.size);
            @memset(e.seen[f], false);
            if (!try e.seed(f, code, fx.graph.?, s, d.results.len, returns != null)) {
                // An unsupported use must also invalidate every caller
                // that supplied an argument to this function.
                for (0..d.params.len) |k| try e.mark(f, 0, s.phi_start + @as(u32, @intCast(k)));
                @memset(e.seen[f], true);
            }
        }
        while (e.work.pop()) |value| {
            const f = value.function;
            const cfg = effects[f].graph.?;
            const s = effects[f].ssa.?;
            const code = funcs[f].lowered.?.code.items;
            if (value.id >= s.phi_start) {
                const index = value.id - s.phi_start;
                if (index < funcs[f].params.len) {
                    for (layout.callers[f].items) |call| {
                        const caller = effects[call.caller];
                        const args = caller.ssa.?.uses[call.pc].args;
                        if (index >= args.len or args[index] == 0) return null;
                        try e.mark(call.caller, caller.graph.?.block_at[call.pc], args[index]);
                    }
                }
                for (cfg.blocks[value.block].incoming) |k| {
                    const edge = cfg.edges[k];
                    if (!cfg.blocks[edge.from].reachable) continue;
                    try e.mark(f, edge.from, s.edgeValue(cfg, edge, value.id) orelse return null);
                }
            } else {
                const def = s.definition(code, value.id) orelse return null;
                const pc = def.pc;
                if (code[pc].op == 16) {
                    const flow = returns orelse continue;
                    const result = flow.results[code[pc].arg][def.index];
                    const args = s.uses[pc].args;
                    for (result.parameters.items) |slot| {
                        if (slot >= args.len or args[slot] == 0) return null;
                        try e.mark(f, value.block, args[slot]);
                    }
                    continue;
                }
                if (code[pc].op == 107) {
                    if (try @import("proof_distance.zig").inputs(a, funcs, ctx, f, objects, .{ .block = value.block, .id = value.id })) |terms| {
                        defer a.free(terms);
                        for (terms) |term| try e.mark(f, term.block, term.id);
                        continue;
                    }
                }
                const inputs = [_]u32{ s.uses[pc].x, s.uses[pc].y };
                for (inputs[0..ReturnFlow.inputs(code[pc])]) |id| try e.mark(f, value.block, id);
            }
        }
        // A returned relocation is never local to its producer. It is
        // a leaf of the SSA walk, so mark it after all real publication
        // sinks have propagated and retain the distinction for relays.
        var marks = Marks{ .seen = e.seen, .flow = returns };
        if (returns) |flow| {
            for (flow.roots.items) |root| {
                if (e.seen[root.function][root.id]) continue;
                try marks.return_only.put(a, .{ .function = root.function, .id = root.id }, {});
                e.seen[root.function][root.id] = true;
            }
        }
        return marks;
    }
};

const AddressResult = @import("proof_address_result.zig");
const Receiver = struct {
    function: u32,
    constructor: u32,
    returned: ReturnFlow.Returned,

    fn match(results: []const ?AddressResult, marks: Marks, r: *const Report.Report, site: *const Report.Site, f: usize) ?Receiver {
        const returned = marks.returned() orelse return null;
        if (site.provenance.sources.len != 1) return null;
        const src = r.allocation_sources[site.provenance.sources[0]];
        const root = results[src.function_index] orelse return null;
        if (src.memory != site.memory or src.object != root.object or root.object != site.staticOrigin() or src.instruction_index != root.instruction) return null;
        return .{ .function = @intCast(f), .constructor = root.function, .returned = returned };
    }
};

// The object proof has already established the complete byte range.
// Follow only unambiguous forwarding and address arithmetic. Charge
// both branches to one search budget, including shared subexpressions.
const Binding = struct {
    function: u32,
    stable: []const ?u32,
    returned: ?ReturnFlow.Returned,

    // A read is a fresh expression only if all assignments independently
    // reconstruct this symbol. A forwarded address, even at the same
    // numeric position, cannot shorten the original owner's lifetime.
    fn local(b: Binding, op: IR.Inst, id: u32, object: u32) bool {
        if (op.op != 35 or op.aux != 0 or op.arg >= b.stable.len or b.stable[op.arg] != object) return false;
        const returned = b.returned orelse return false;
        return !returned.contains(.{ .function = b.function, .id = id });
    }
};

// A flexible member borrows its address from the frame's stable
// prefix. The prefix is only the origin of the address. The live
// reservation remains the sole witness for bytes beyond the prefix.
fn flexOrigin(r: *const Report.Report, site: *const Report.Site, stable: []const ?u32) ?u32 {
    if (site.flex_extents.len == 0 or site.provenance.sources.len == 0) return null;
    var common: ?u32 = null;
    for (site.flex_extents) |extent| {
        const view = r.relative_views[extent.view];
        if (!view.flexible or view.anchor >= stable.len) return null;
        const prefix = stable[view.anchor] orelse return null;
        const obj = r.static_objects[prefix];
        if (obj.memory != site.memory or obj.bytes != view.offset) return null;
        if (common != null and common.? != prefix) return null;
        common = prefix;
    }
    for (site.provenance.sources) |index| {
        const src = r.allocation_sources[index];
        if (src.object != common or src.memory != site.memory) return null;
    }
    return common;
}

// Extent queries can finish after the SSA graph is released. Preserve
// the identity of a unique storage symbol for the escape walk, independently
// of whether the accessed range is proven. A seed alone never establishes
// ownership: owners() still visits all reaching definitions and rejects
// arbitrary constants, published values and unconstrained entry parameters.
fn storageSymbol(r: *const Report.Report, site: *const Report.Site) ?u32 {
    if (site.static_extent != null or site.static_alternatives.len != 0 or
        site.birth != null or site.pin != null or site.fixed_tail != null or
        site.flex_extents.len != 0 or site.relative_extents.len != 0 or
        site.hasPublication() or site.joined_allocation) return null;
    var symbol: ?u32 = null;
    for (site.provenance.sources) |index| {
        const src = r.allocation_sources[index];
        const object = src.object orelse return null;
        if (src.memory != site.memory or (symbol != null and symbol.? != object)) return null;
        symbol = object;
    }
    return symbol;
}

const Base = union(enum) {
    object: u32,
    allocation: u32,
    tail: @import("proof_suffix.zig").Witness,

    // The outermost allocation call is where the caller receives
    // the pointer. An escaped or republished result cannot be scoped
    // here, even if it still refers to the same live bytes.
    fn fromSite(r: *const Report.Report, site: *const Report.Site, f: usize, marks: Marks) ?Base {
        if (site.staticOrigin()) |obj| return .{ .object = obj };
        // The reservation proves the extent. Start the loan at the
        // subsequent typed expression consumed by this transfer.
        if (site.fixed_tail) |tail| {
            if (tail.function_index != f or tail.root_instruction <= tail.instruction_index) return null;
            const returned = marks.returned() orelse return null;
            if (returned.contains(.{ .function = tail.function_index, .id = tail.root_instruction + 1 })) return null;
            return .{ .tail = tail };
        }
        const birth = site.birth orelse return null;
        if (site.pinned_source != null or site.joined_allocation or birth.path.len == 0) return null;
        const source = r.allocation_sources[birth.path[birth.path.len - 1]];
        if (source.function_index != f or source.memory != site.memory) return null;
        const returned = marks.returned() orelse return null;
        if (returned.contains(.{ .function = source.function_index, .id = source.instruction_index + 1 })) return null;
        return .{ .allocation = source.instruction_index };
    }
};

fn localRoot(a: A, code: []const IR.Inst, s: SSA, cfg: Graph, escaped: []const bool, input: SSA.BlockValue, target: Base, receiver: ?Receiver, binding: Binding, fuel: *usize) !?u32 {
    if (fuel.* == 0) return null;
    fuel.* -= 1;
    const value = try s.uniqueSource(a, cfg, input, fuel) orelse return null;
    if (escaped[value.id]) return null;
    if (receiver) |owner| if (s.definition(code, value.id)) |def| {
        const op = code[def.pc];
        if (op.op == 16 and op.arg == owner.constructor and !owner.returned.contains(.{ .function = owner.function, .id = value.id })) return def.pc;
    };
    if (s.returnedBase(code, value.id)) |base| {
        return localRoot(a, code, s, cfg, escaped, .{ .block = value.block, .id = base }, target, receiver, binding, fuel);
    }
    if (value.id > code.len) return null;
    const pc = value.id - 1;
    const op = code[pc];
    switch (target) {
        .allocation => |origin| if (pc == origin and op.op == 16 and op.give == 1) return pc,
        .tail => |w| if (pc == w.root_instruction and op.op == 65 and op.tail_of == w.prefix) return pc,
        .object => |object| if ((op.op == 65 and op.object == object) or binding.local(op, value.id, object)) return pc,
    }
    if (op.op != 106 and op.op != 107) return null;
    const u = s.uses[pc];
    if (try localRoot(a, code, s, cfg, escaped, .{ .block = value.block, .id = u.x }, target, receiver, binding, fuel)) |root| return root;
    if (op.op == 106) return localRoot(a, code, s, cfg, escaped, .{ .block = value.block, .id = u.y }, target, receiver, binding, fuel);
    return null;
}

// For a borrowed static address, the caller's invocation bounds its
// lifetime. Require every reaching definition to trace back to a
// nonescaping relocation, including loop latches and every call site.
// The object-range proof is separate and must already be complete.
fn owners(a: A, r: *Report.Report, funcs: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), marks: Marks, results: []const ?AddressResult, stable: []const ?u32, site: *const Report.Site, start: Escapes.Value, roots: *Borrow.Roots, confined: *Borrow.Roots, projection: ?u32) ![]const u32 {
    if (site.static_extent == null and site.static_alternatives.len == 0 and projection == null) return &.{};
    const escaped = marks.seen;
    const receiver = if (projection == null) Receiver.match(results, marks, r, site, start.function) else null;
    var queue: std.array_hash_map.Auto(Escapes.Value, void) = .empty;
    defer queue.deinit(a);
    var origins: std.ArrayList(u32) = .empty;
    defer origins.deinit(a);
    // For parallel arrays and flexible members the address operand
    // has its own independently checked origin. Collect its owners
    // from the exhaustive SSA walk below, checking the source identity
    // and escape state on each path, including every caller.
    if (projection == null) for (site.provenance.sources) |index| {
        const src = r.allocation_sources[index];
        const f = src.function_index;
        if (src.memory != site.memory or src.object == null or f >= funcs.len) return &.{};
        const code = funcs[f].lowered.?.code.items;
        if (src.instruction_index >= code.len) return &.{};
        const op = code[src.instruction_index];
        // A seed names the cell, not a particular read. The whole walk
        // below must recover every actual receiver or reader on all paths.
        if (receiver != null or (op.op == 35 and op.aux == 0 and op.arg < stable.len and stable[op.arg] == src.object)) continue;
        if (op.op != 65 or op.object != src.object) return &.{};
        // A direct reset of an invariant binding is also a definition
        // of the cell. Its relocation is consumed by the setter alone.
        // The owner of a subsequent read must still be found below.
        const next = src.instruction_index + 1;
        if (next < code.len and code[next].op == 36 and code[next].aux == 0) {
            const slot = code[next].arg;
            if (slot < stable.len and stable[slot] == src.object and
                ctx.effects[f].ssa.?.uses[next].x == next) continue;
        }
        if (escaped[f][next]) {
            const source = ReturnFlow.Value{ .function = f, .id = next };
            if (!marks.return_only.contains(source) or
                !try Tagged.separateReturn(a, funcs, ctx, layout, marks.flow.?, source, start.function, start.block)) return &.{};
            try confined.put(a, source, {});
        }
        if (std.mem.indexOfScalar(u32, origins.items, f) == null) try origins.append(a, f);
    };
    if (site.provenance.sources.len == 0) return &.{};
    try queue.put(a, start, {});
    var cursor: usize = 0;
    var budget: usize = 4096;
    while (cursor < queue.count()) : (cursor += 1) {
        if (budget == 0) return &.{};
        budget -= 1;
        const node = queue.keys()[cursor];
        const f = node.function;
        const id = node.id;
        const fx = ctx.effects[f];
        const cfg = fx.graph orelse return &.{};
        const s = fx.ssa orelse return &.{};
        if (id == 0 or id >= s.size) return &.{};
        if (escaped[f][id] and !confined.contains(.{ .function = f, .id = id })) return &.{};
        if (id >= s.phi_start) {
            var incoming = false;
            if (node.block == 0) {
                const slot = id - s.phi_start;
                if (slot >= funcs[f].params.len or ctx.old[f].external or layout.callers[f].items.len == 0) return &.{};
                for (layout.callers[f].items) |call| {
                    if (budget == 0) return &.{};
                    budget -= 1;
                    const caller = ctx.effects[call.caller];
                    const args = caller.ssa.?.uses[call.pc].args;
                    if (slot >= args.len) return &.{};
                    try queue.put(a, .{ .function = @intCast(call.caller), .block = caller.graph.?.block_at[call.pc], .id = args[slot] }, {});
                    incoming = true;
                }
            }
            for (cfg.blocks[node.block].incoming) |index| {
                const edge = cfg.edges[index];
                if (!cfg.blocks[edge.from].reachable) continue;
                if (budget == 0) return &.{};
                budget -= 1;
                const arg = s.edgeValue(cfg, edge, id) orelse return &.{};
                try queue.put(a, .{ .function = f, .block = edge.from, .id = arg }, {});
                incoming = true;
            }
            if (!incoming) return &.{};
            continue;
        }
        const code = funcs[f].lowered.?.code.items;
        // A checked extension returns base + count. Both operands have
        // unit scale, but the inferred range effect distinguishes the
        // storage base from its length. Follow the original loan across
        // the call, including publication of either endpoint.
        if (projection != null and site.flex_extents.len != 0 and id <= code.len and code[id - 1].op == 16) {
            const effect = ctx.effects[code[id - 1].arg];
            if (effect.kind == .extend and effect.mem == site.memory) {
                const args = s.uses[id - 1].args;
                if (args.len != 2) return &.{};
                try queue.put(a, .{ .function = f, .block = node.block, .id = args[0] }, {});
                continue;
            }
        }
        if (s.returnedBase(code, id)) |base| {
            try queue.put(a, .{ .function = f, .block = node.block, .id = base }, {});
            continue;
        }
        if (id > code.len) return &.{};
        const op = code[id - 1];
        const u = s.uses[id - 1];
        switch (op.op) {
            16, 35 => {
                if (op.op == 16) {
                    const root = receiver orelse return &.{};
                    if (op.arg != root.constructor or root.returned.contains(.{ .function = f, .id = id })) return &.{};
                } else {
                    const binding = Binding{ .function = f, .stable = stable, .returned = marks.returned() };
                    if (op.arg >= stable.len) return &.{};
                    const obj = stable[op.arg] orelse return &.{};
                    if (projection) |source| {
                        if (obj != source) return &.{};
                    } else if (!site.hasStaticOrigin(obj)) return &.{};
                    if (!binding.local(op, id, obj)) return &.{};
                }
                try roots.put(a, .{ .function = f, .id = id }, {});
                if (std.mem.indexOfScalar(u32, origins.items, f) == null) try origins.append(a, f);
            },
            65 => {
                if (receiver != null) return &.{};
                const obj = op.object orelse return &.{};
                if (projection) |source| {
                    if (obj != source) return &.{};
                    if (std.mem.indexOfScalar(u32, origins.items, f) == null) try origins.append(a, f);
                    try roots.put(a, .{ .function = f, .id = id }, {});
                    continue;
                }
                if (!site.hasStaticOrigin(obj)) return &.{};
                for (site.provenance.sources) |source| {
                    const record = r.allocation_sources[source];
                    if (record.function_index == f and record.instruction_index == id - 1 and record.object == obj and record.memory == site.memory) break;
                } else return &.{};
                try roots.put(a, .{ .function = f, .id = id }, {});
            },
            27 => {
                try queue.put(a, .{ .function = f, .block = node.block, .id = u.x }, {});
                try queue.put(a, .{ .function = f, .block = node.block, .id = u.y }, {});
            },
            106, 107 => {
                // Only switch sides for an addition with an immediate
                // displacement or a typed constant on the right.
                const swap = op.op == 106 and ((u.x != 0 and u.x <= code.len and code[u.x - 1].op == 65 and code[u.x - 1].object == null) or
                    (u.y != 0 and u.y <= code.len and code[u.y - 1].op == 65 and code[u.y - 1].object != null));
                try queue.put(a, .{ .function = f, .block = node.block, .id = if (swap) u.y else u.x }, {});
            },
            else => return &.{},
        }
    }
    std.mem.sort(u32, origins.items, {}, std.sort.asc(u32));
    return r.a.dupe(u32, origins.items);
}

// A verified constructor creates its result on return. Follow the exact
// stack depth of that address, allowing unrelated computations above it.
// A tee of the address itself can create a second use. Suspending calls
// and block boundaries still need the enclosing activation as an owner.
fn stackOnly(code: []const IR.Inst, cfg: Graph, root: usize, pc: usize) bool {
    if (root >= pc or cfg.block_at[root] != cfg.block_at[pc] or code[root].give != 1) return false;
    // The caller supplies a checked projection, a constructor result,
    // a stable binding read or a relocated constant as the root.
    var above: u32 = 0;
    for (code[root + 1 .. pc]) |ins| {
        if (ins.op == 16) return false;
        if (ins.take <= above) {
            above = above - ins.take + ins.give;
            continue;
        }
        // The address is consumed. Only a derived integer address can
        // continue the unique stack chain to the designated memory op.
        if ((ins.op != 106 and ins.op != 107) or ins.give != 1) return false;
        above = 0;
    }
    return above < code[pc].take;
}

// Start immediately after the producer. Re-entering its block through
// any backedge includes the entire block, even calls before the producer.
// Do not stop at the memory operation: a local can still hold a copy.
fn suspensions(a: A, output: A, cfg: Graph, code: []const IR.Inst, root: usize, budget: *usize) !?[]const u32 {
    var work: std.array_hash_map.Auto(u32, void) = .empty;
    defer work.deinit(a);
    var targets: std.array_hash_map.Auto(u32, void) = .empty;
    defer targets.deinit(a);
    var id = cfg.block_at[root];
    var from = root + 1;
    var i: usize = 0;
    while (true) : (i += 1) {
        const block = cfg.blocks[id];
        const cost = 1 + block.outgoing.len + block.end - from;
        if (cost > budget.*) return null;
        budget.* -= cost;
        for (code[from..block.end]) |ins| {
            if (ins.op == 16) try targets.put(a, ins.arg, {});
        }
        for (block.outgoing) |edge| try work.put(a, edge.to, {});
        if (i == work.count()) break;
        id = work.keys()[i];
        from = cfg.blocks[id].start;
    }
    return try output.dupe(u32, targets.keys());
}

// The relative range walk recorded every successful projection on every
// reaching path. An escaped alternative invalidates the whole owner set.
// Never bound a reference by the lifetime of an integer offset alone.
fn scopeProjections(a: A, output: A, site: *Report.Site, roots: []const Projection, marks: Marks, f: usize, pc: usize, code: []const IR.Inst, cfg: Graph, funcs: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), lenders: *Borrow.Roots) !void {
    // A loop guard and a fixed member establish different spatial
    // bounds, but project() traces the same address producers for both.
    // Transfers without a full projection trace have no roots here.
    if (roots.len == 0) return;
    if (site.flex_extents.len == 0 and site.pin == null and !site.hasPublication()) {
        if (site.projection_anchor == null) return;
        if (site.relative_extents.len == 0 and site.checked_views.len == 0) return;
    }
    return scopeRoots(a, output, site, roots, marks, f, pc, code, cfg, funcs, ctx, layout, lenders, true);
}

// Both a complete projection trace and an exact forwarded relocation
// set may require following several private returns to reach a lender.
fn scopeRoots(a: A, output: A, site: *Report.Site, roots: []const Projection, marks: Marks, f: usize, pc: usize, code: []const IR.Inst, cfg: Graph, funcs: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), lenders: *Borrow.Roots, local: bool) !void {
    const returned = marks.returned() orelse return;
    var origins: std.ArrayList(u32) = .empty;
    defer origins.deinit(a);
    // A projection returned by a private helper may survive its own
    // activation. Bound it by the receiving activation only if every
    // return edge eventually ends at a nonescaping local use. Keep the
    // receiving instructions as lifetime roots. Their ranges include the
    // call itself, so all activity inside the producer is also charged.
    var pending: std.array_hash_map.Auto(Projection, void) = .empty;
    defer pending.deinit(a);
    for (roots) |root| try pending.put(a, root, {});
    var carried = false;
    var budget: usize = 4096;
    var cursor: usize = 0;
    while (cursor < pending.count()) : (cursor += 1) {
        const root = pending.keys()[cursor];
        const owner = root.function;
        if (root.id == 0 or root.id >= marks.seen[owner].len) return;
        if (marks.seen[owner][root.id] and !marks.return_only.contains(root)) return;
        if (returned.get(root)) |lanes| {
            if (!layout.complete or ctx.old[owner].external or lanes.items.len == 0) return;
            const calls = layout.callers[owner].items;
            if (calls.len == 0 or calls.len > budget / lanes.items.len) return;
            budget -= calls.len * lanes.items.len;
            for (calls) |call| {
                const op = funcs[call.caller].lowered.?.code.items[call.pc];
                if (op.op != 16 or op.arg != owner or op.give != funcs[owner].results.len) return;
                const s = ctx.effects[call.caller].ssa orelse return;
                const first: u32 = if (op.give == 1) @intCast(call.pc + 1) else s.uses[call.pc].results;
                if (first == 0) return;
                for (lanes.items) |lane| {
                    if (lane >= op.give) return;
                    const next = Projection{ .function = @intCast(call.caller), .id = first + lane };
                    if (next.id >= marks.seen[next.function].len) return;
                    if (marks.seen[next.function][next.id] and !marks.return_only.contains(next)) {
                        // Check each origin separately before merging receivers.
                        // Only a sibling result from this call can exclude a sink.
                        if (!try Tagged.confined(a, funcs, ctx, marks.seen, marks.flow.?, root, next)) return;
                        try lenders.put(a, next, {});
                        if (std.mem.indexOfScalar(u32, origins.items, next.function) == null)
                            try origins.append(a, next.function);
                    } else try pending.put(a, next, {});
                }
            }
            carried = true;
            continue;
        }
        try lenders.put(a, root, {});
        if (std.mem.indexOfScalar(u32, origins.items, root.function) == null) try origins.append(a, root.function);
    }
    if (origins.items.len == 0) return;
    // Prefix facts cross call edges, including recursive calls to the
    // same function. Always charge the lending activation in that case.
    if (local and site.birth == null and site.pin == null and !carried and roots.len == 1 and roots[0].function == f and roots[0].id <= pc) {
        const origin = roots[0].id - 1;
        site.local_reference = .{
            .function_index = @intCast(f),
            .instruction_index = @intCast(pc),
            .root_instruction = origin,
            .kind = .projection,
            .stack_only = stackOnly(code, cfg, origin, pc),
        };
    } else site.reference_owners = try output.dupe(u32, origins.items);
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype, projections: []const []const Projection, forwarded: []const []const Projection, stable: []const ?u32) !void {
    // Only a closed, synchronous direct-call graph rules out reentry.
    const calls = try r.a.alloc([]const u32, funcs.len);
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(a);
    for (funcs, calls) |d, *row| {
        if (d.host) return;
        const code = (d.lowered orelse return).code.items;
        targets.clearRetainingCapacity();
        for (code) |op| switch (op.op) {
            16 => {
                if (op.arg >= funcs.len) return;
                try targets.append(a, op.arg);
            },
            17...25 => return,
            else => {},
        };
        row.* = try r.a.dupe(u32, targets.items);
    }
    r.activation_calls = calls;

    var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer pool.deinit();
    const escaped = try Escapes.trace(pool.allocator(), funcs, ctx, layout, r.static_objects);
    const results = try AddressResult.infer(pool.allocator(), funcs, ctx.effects, if (escaped) |marks| marks.returned() else null);
    var budget: usize = 4_000_000;
    var live_budget: usize = 4_000_000;
    var borrow_cache = Borrow.Cache{};
    var counts = @import("proof_multiplicity.zig"){};
    defer counts.deinit(a);
    var roots: Borrow.Roots = .empty;
    var confined: Borrow.Roots = .empty;
    defer confined.deinit(a);
    defer roots.deinit(a);
    for (funcs, ctx.effects, frames, 0..) |d, fx, frame, f| {
        if (starts[f] == starts[f + 1]) continue;
        const code = d.lowered.?.code.items;
        const cfg = fx.graph orelse continue;
        const s = fx.ssa orelse continue;
        for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.imported_memory or addresses[i] == std.math.maxInt(u32)) continue;
            const pc = pcs[i];
            const op = code[pc];
            if (op.projection_base) |source| {
                if (op.object == null or op.object != site.static_extent or r.static_objects[source].memory != site.memory) continue;
            }
            // Lifetime and extent are independent. The pair sweep can use
            // these lifetimes only once a live allocation is established.
            const projection = op.projection_base orelse if (projections[i].len == 0)
                flexOrigin(r, site, stable) orelse storageSymbol(r, site)
            else
                null;
            const input = SSA.BlockValue{ .block = cfg.block_at[pc], .id = addresses[i] - frame.base };
            const memarg = projection == null and op.object != null and op.object == site.static_extent;
            var fuel: usize = 128;
            const base = if (escaped) |marks| if (projection) |source| Base{ .object = source } else Base.fromSite(r, site, f, marks) else null;
            const root: ?u32 = if (memarg) @intCast(pc) else if (base) |target|
                try localRoot(a, code, s, cfg, escaped.?.seen[f], input, target, if (projection == null) Receiver.match(results, escaped.?, r, site, f) else null, .{ .function = @intCast(f), .stable = stable, .returned = escaped.?.returned() }, &fuel)
            else
                null;
            if (root) |origin| {
                site.local_reference = .{
                    .function_index = @intCast(f),
                    .instruction_index = @intCast(pc),
                    .root_instruction = @intCast(origin),
                    .kind = if (memarg) .memarg else if (code[origin].op == 16) .result else .local,
                    .stack_only = memarg or stackOnly(code, cfg, origin, pc),
                };
            } else if (escaped) |marks| {
                roots.clearRetainingCapacity();
                confined.clearRetainingCapacity();
                if (site.hasPublication()) {
                    const sources = try @import("proof_slice_origin.zig").trace(a, r, funcs, ctx, layout, f, input, site);
                    defer a.free(sources);
                    try scopeProjections(a, r.a, site, sources, marks, f, pc, code, cfg, funcs, ctx, layout, &roots);
                } else if (site.retained_prefix) |saved| {
                    // The retained proof traces this address back to the exact
                    // earlier member. A numerically equal publication does not
                    // replace that member's original address producers.
                    try scopeRoots(a, r.a, site, projections[saved.owner_site], marks, f, pc, code, cfg, funcs, ctx, layout, &roots, true);
                } else if (projections[i].len != 0) {
                    try scopeProjections(a, r.a, site, projections[i], marks, f, pc, code, cfg, funcs, ctx, layout, &roots);
                } else site.reference_owners = try owners(a, r, funcs, ctx, layout, marks, results, stable, site, .{
                    .function = @intCast(f),
                    .block = input.block,
                    .id = input.id,
                }, &roots, &confined, projection);
                if (site.reference_owners.len == 0 and site.local_reference == null and
                    (site.static_extent != null or site.static_alternatives.len != 0))
                {
                    // Charge all reaching producers to their lending
                    // activations. Even one escaping address invalidates
                    // the complete set, including an alternative returned
                    // via a helper. Never reuse a partial owner walk.
                    if (forwarded[i].len != 0) {
                        roots.clearRetainingCapacity();
                        confined.clearRetainingCapacity();
                        try scopeRoots(a, r.a, site, forwarded[i], marks, f, pc, code, cfg, funcs, ctx, layout, &roots, false);
                    }
                }
                if (site.reference_owners.len == 0 and site.local_reference == null) {
                    if (projection orelse site.staticOrigin()) |object| {
                        const sources = try @import("proof_slice_origin.zig").symbol(a, r, funcs, ctx, layout, f, input, object, stable);
                        defer a.free(sources);
                        roots.clearRetainingCapacity();
                        confined.clearRetainingCapacity();
                        try scopeRoots(a, r.a, site, sources, marks, f, pc, code, cfg, funcs, ctx, layout, &roots, false);
                    }
                }
                // A reservation can lend a derived array to another
                // activation even when its parent escapes separately.
                if (site.reference_owners.len == 0 and site.local_reference == null and
                    site.flex_extents.len != 0 and site.flex_extents[0].stride != null)
                {
                    const sources = try @import("proof_strided.zig").reservationRoots(a, funcs, ctx, f, site.flex_extents);
                    defer a.free(sources);
                    roots.clearRetainingCapacity();
                    confined.clearRetainingCapacity();
                    try scopeProjections(a, r.a, site, sources, marks, f, pc, code, cfg, funcs, ctx, layout, &roots);
                }
                // The address may be passed through several helpers before
                // use. Its lifetime starts in the activation containing the
                // allocation, not in the last callee that received it.
                if (site.reference_owners.len == 0 and site.local_reference == null and
                    site.pinned_source == null and !site.joined_allocation)
                {
                    if (site.birth) |birth| {
                        const src = r.allocation_sources[birth.path[birth.path.len - 1]];
                        const origin = Projection{ .function = src.function_index, .id = src.instruction_index + 1 };
                        roots.clearRetainingCapacity();
                        confined.clearRetainingCapacity();
                        try scopeRoots(a, r.a, site, &.{origin}, marks, f, pc, code, cfg, funcs, ctx, layout, &roots, false);
                    }
                }
                if (site.reference_owners.len != 0) {
                    site.borrows = try borrow_cache.infer(pool.allocator(), r.a, funcs, ctx, site.reference_owners, roots.keys(), &confined, marks.flow, calls, f);
                    if (site.write) {
                        const reason = try counts.classify(a, funcs, ctx, layout, f, pc, site.reference_owners, site.borrows);
                        site.once_per_owner = reason == .owner;
                        site.once_while_borrowed = reason == .borrow;
                    }
                } else if (site.local_reference == null and site.static_extent != null) {
                    if (try @import("proof_subloan.zig").origin(a, r, ctx, site, f, pc, code, input, marks.seen[f], marks.returned())) |start| {
                        site.local_reference = .{
                            .function_index = @intCast(f),
                            .instruction_index = @intCast(pc),
                            .root_instruction = start,
                            .kind = .projection,
                        };
                    }
                }
            }
            if (site.local_reference) |*ref| {
                ref.once_per_activation = !cfg.regions[pc].in_loop;
                if (!ref.stack_only and live_budget != 0) {
                    const flow = if (escaped) |marks| marks.flow else null;
                    if (try Liveness.trace(a, r.a, cfg, s, code, ref.root_instruction, ref.instruction_index, flow, &live_budget)) |lifetime| {
                        ref.live_ranges = lifetime.ranges;
                        ref.suspension_calls = lifetime.calls;
                        ref.no_live_backedge = lifetime.no_live_backedge;
                        continue;
                    }
                }
                if (!ref.stack_only)
                    ref.suspension_calls = if (calls[f].len == 0) &.{} else try suspensions(a, r.a, cfg, code, ref.root_instruction, &budget);
            }
        }
    }
}

// If two active frames coexist on the stack, one can reach the other
// through direct calls. Track only owners of certified references as
// roots, but traverse unmarked intermediates and recursive components.
pub fn closure(a: A, calls: []const []const u32, sites: []const Report.Site) ![]const []const u32 {
    if (calls.len == 0) return &.{};
    const result = try a.alloc([]const u32, calls.len);
    @memset(result, &.{});
    const visited = try a.alloc(usize, calls.len);
    @memset(visited, calls.len);
    var queue: std.ArrayList(u32) = .empty;
    var budget: usize = 4_000_000;
    var seeds: std.ArrayList(u32) = .empty;
    defer seeds.deinit(a);
    for (sites) |site| {
        const roots: []const u32 = if (site.local_reference) |local| &.{local.function_index} else site.reference_owners;
        const extra: []const u32 = if (site.local_reference) |ref| ref.suspension_calls orelse &.{} else &.{};
        seeds.clearRetainingCapacity();
        try seeds.appendSlice(a, roots);
        try seeds.appendSlice(a, extra);
        for (site.borrows) |loan| try seeds.appendSlice(a, loan.lifetime.calls);
        for (seeds.items) |root| {
            if (root >= calls.len) return &.{};
            if (result[root].len != 0) continue;
            queue.clearRetainingCapacity();
            try queue.append(a, root);
            visited[root] = root;
            var i: usize = 0;
            while (i < queue.items.len) : (i += 1) {
                for (calls[queue.items[i]]) |child| {
                    if (child >= calls.len or budget == 0) return &.{};
                    budget -= 1;
                    if (visited[child] == root) continue;
                    visited[child] = root;
                    try queue.append(a, child);
                }
            }
            result[root] = try a.dupe(u32, queue.items);
        }
    }
    return result;
}

fn canSuspend(nested: []const []const u32, owner: u32, ref: ?Reference, other: u32) bool {
    const calls: ?[]const u32 = if (ref) |local|
        if (local.function_index != owner) null else if (local.stack_only) &.{} else local.suspension_calls
    else
        null;
    return suspendsDuring(nested, owner, calls, other);
}

fn suspendsDuring(nested: []const []const u32, owner: u32, calls: ?[]const u32, other: u32) bool {
    if (owner >= nested.len or nested[owner].len == 0) return true;
    if (std.mem.indexOfScalar(u32, nested[owner], other) == null) return false;
    const targets = calls orelse return true;
    for (targets) |child| {
        if (child >= nested.len or nested[child].len == 0 or
            std.mem.indexOfScalar(u32, nested[child], other) != null) return true;
    }
    return false;
}

// The same static return instruction denotes the same value during
// overlapping borrows only if neither can re-enter its own owner.
// The caller additionally checks that this instruction runs at most once.
pub fn sameReceiver(nested: []const []const u32, x: Borrow.Borrow, y: Borrow.Borrow, owner: u32, pc: u32) bool {
    for ([_]Borrow.Borrow{ x, y }) |loan| {
        if (loan.function_index != owner or loan.root_instruction != pc or loan.root_result != 0) return false;
        if (suspendsDuring(nested, owner, loan.lifetime.calls, owner)) return false;
    }
    return true;
}

// Instruction ranges are comparable only inside a shared activation.
// Recursion can put a second instance of the owner on the stack.
pub fn separateBorrows(nested: []const []const u32, x: Borrow.Borrow, y: Borrow.Borrow) bool {
    const f = x.function_index;
    const g = y.function_index;
    if (suspendsDuring(nested, f, x.lifetime.calls, g) or suspendsDuring(nested, g, y.lifetime.calls, f)) return false;
    return f != g or Liveness.apart(x.lifetime.ranges, y.lifetime.ranges);
}

pub fn separateLocalBorrow(nested: []const []const u32, x: Reference, y: Borrow.Borrow) bool {
    const f = x.function_index;
    const g = y.function_index;
    if (canSuspend(nested, f, x, g) or suspendsDuring(nested, g, y.lifetime.calls, f)) return false;
    if (f != g) return true;
    const stack = [_]Liveness.Range{.{ .start = x.root_instruction, .end = x.instruction_index + 1 }};
    return Liveness.apart(if (x.stack_only) &stack else x.live_ranges orelse return false, y.lifetime.ranges);
}

pub fn separateSuspensions(nested: []const []const u32, x: u32, left: ?Reference, y: u32, right: ?Reference) bool {
    return x != y and !canSuspend(nested, x, left, y) and !canSuspend(nested, y, right, x);
}

// Two executions of the same use have identical instruction numbers.
// A unique operand stack chain ends before a backedge can recreate it.
// Otherwise exclude a second use during this lifetime in the same
// frame, then exclude reentry while the reference can be suspended.
pub fn separateExecutions(nested: []const []const u32, ref: Reference) bool {
    const f = ref.function_index;
    const iteration = ref.no_live_backedge and ref.live_ranges != null;
    return (ref.stack_only or ref.once_per_activation or iteration) and !canSuspend(nested, f, ref, f);
}

// Instruction order is comparable only within one activation. A recursive
// call can recreate the same instruction numbers in a suspended lifetime.
pub fn separateLifetimes(nested: []const []const u32, left: ?Reference, right: ?Reference) bool {
    const x = left orelse return false;
    const y = right orelse return false;
    const f = x.function_index;
    if (f != y.function_index or canSuspend(nested, f, x, f) or canSuspend(nested, f, y, f)) return false;
    const xs = [_]Liveness.Range{.{ .start = x.root_instruction, .end = x.instruction_index + 1 }};
    const ys = [_]Liveness.Range{.{ .start = y.root_instruction, .end = y.instruction_index + 1 }};
    return Liveness.apart(if (x.stack_only) &xs else x.live_ranges orelse return false, if (y.stack_only) &ys else y.live_ranges orelse return false);
}

// This is a temporal property of two particular references, not a
// claim about other pointers into the same storage. A stack-only
// reference cannot be live in a suspended caller. If the other
// reference can span calls, that direction must still be checked.
pub fn separateStack(nested: []const []const u32, left: ?Reference, right: ?Reference) bool {
    const x = left orelse return false;
    const y = right orelse return false;
    const f = x.function_index;
    const g = y.function_index;
    if (f >= nested.len or g >= nested.len or nested[f].len == 0 or nested[g].len == 0) return false;
    if (!x.stack_only and !y.stack_only) return false;
    if (f == g) return x.stack_only and y.stack_only and
        (x.instruction_index < y.root_instruction or y.instruction_index < x.root_instruction);
    return apart(nested, f, x.stack_only, g, y.stack_only);
}

pub fn separate(nested: []const []const u32, left: ?u32, right: ?u32) bool {
    const x = left orelse return false;
    const y = right orelse return false;
    return apart(nested, x, false, y, false);
}

// Compare one alternative from each owner set. Only an actual stack
// witness rules out suspension. Borrowing from an enclosing owner never
// transfers this property to a callee. Equal owners need explicit order.
pub fn apart(nested: []const []const u32, x: u32, x_stack: bool, y: u32, y_stack: bool) bool {
    if (x == y or x >= nested.len or y >= nested.len or nested[x].len == 0 or nested[y].len == 0) return false;
    return (x_stack or std.mem.indexOfScalar(u32, nested[x], y) == null) and
        (y_stack or std.mem.indexOfScalar(u32, nested[y], x) == null);
}
