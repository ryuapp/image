//! Recompute loop summaries with the numeric arguments of one invocation.
//! A row can only be consumed with its own caller binding. The global
//! solution remains immutable and supplies all cross-frame facts.
const std = @import("std");
const proof = @import("proof.zig");
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const flow = @import("proof_dataflow.zig");
const Replay = @import("proof_scalar_slice.zig");
const A = std.mem.Allocator;
const Family = @This();

// Visit the possible edges of one closed numeric solution. Both edge
// replay and per-invocation byte demands must agree on reachability.
fn reachableBlocks(a: A, tmp: A, solution: flow) ![]const bool {
    const cfg = solution.graph;
    const blocks = try a.alloc(bool, cfg.blocks.len);
    @memset(blocks, false);
    blocks[0] = true;
    const work = try tmp.alloc(u32, cfg.blocks.len);
    work[0] = 0;
    var len: usize = 1;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        for (cfg.blocks[work[i]].outgoing) |e| {
            if (blocks[e.to] or !solution.mayTake(e)) continue;
            blocks[e.to] = true;
            work[len] = e.to;
            len += 1;
        }
    }
    return blocks;
}

// Both fixed and relocatable storage ask for the same numeric facts.
// Bound memory use to one body at a time, including failed searches.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    pages: []const u32,
    ceilings: []const u32,
    prior: bool,
    // Cache keys identify a direct call, never its caller’s outer binding.
    // Solve every shared observation in the whole-module context.
    global: Context,
    // Only closed bounds and edge masks may outlive the solver scratch.
    a: A,
    edges: std.AutoHashMapUnmanaged(Call, Observation) = .empty,
    interval_budget: usize = 262144,
    current: ?usize = null,
    mode: Mode = .fixed,
    family: Family = .{},

    const Observation = struct {
        mask: ?[]const bool = null,
        activation: ?*const Replay.Activation = null,
    };

    pub fn init(a: A, memories: anytype, prior: bool, global: Context) !Cache {
        const pages = try a.alloc(u32, memories.len);
        const ceilings = try a.alloc(u32, memories.len);
        for (memories, pages, ceilings) |m, *lo, *hi| {
            lo.* = m.lo;
            hi.* = m.hi orelse 65536;
        }
        return .{ .a = a, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator), .pages = pages, .ceilings = ceilings, .prior = prior, .global = global };
    }

    // At a particular call site discard only edges excluded by the
    // closed numeric solution. Unknown effects keep the entire CFG.
    pub fn reachable(cache: *Cache, funcs: anytype, f: usize, caller: usize, pc: usize) !?[]const bool {
        return (try cache.observe(funcs, f, caller, pc)).mask;
    }

    // Query the target in this activation only. A callee's access
    // and the call forwarding its arguments have different targets.
    pub fn canReach(cache: *Cache, funcs: anytype, f: usize, caller: usize, pc: usize, block: u32) !bool {
        if (block == 0) return true;
        const cfg = cache.global.effects[f].graph orelse return true;
        const mask = try cache.reachable(funcs, f, caller, pc) orelse return true;
        return enters(cfg.blocks[block].incoming, mask);
    }

    fn enters(incoming: []const u32, mask: []const bool) bool {
        for (incoming) |k| if (mask[k]) return true;
        return false;
    }

    fn observe(cache: *Cache, funcs: anytype, f: usize, caller: usize, pc: usize) !Observation {
        const ctx = cache.global;
        const call = Call{ .caller = caller, .pc = pc };
        const entry = try cache.edges.getOrPut(cache.a, call);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = .{};
        const fx = ctx.effects[f];
        const cfg = fx.graph orelse return .{};
        const s = fx.ssa orelse return .{};
        if (cfg.blocks[0].incoming.len != 0 or cfg.blocks.len < 3 or s.size > 16384 or ctx.relative == null) return .{};
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const solution = try solveFor(tmp, funcs, cache, ctx, f, .{ .caller = caller, .pc = pc, .parent = null }, null) orelse return .{};
        const blocks = try reachableBlocks(tmp, tmp, solution);
        const mask = try cache.a.alloc(bool, cfg.edges.len);
        for (cfg.edges, mask) |e, *feasible| feasible.* = blocks[e.from] and solution.mayTake(e);
        entry.value_ptr.mask = mask;
        // Scalar replay can evaluate a straight-line producer itself.
        // For loops retain the fixed point already computed for this edge.
        // At the cache limit consumers still have the joined solution.
        if (cfg.cyclic and solution.bounds.len <= cache.interval_budget) {
            const bounds = try cache.a.alloc(Replay.Activation.Interval, solution.bounds.len);
            for (bounds, solution.bounds) |*b, v| b.* = .{ .low = v.lo, .high = v.hi };
            cache.interval_budget -= bounds.len;
            const row = try cache.a.create(Replay.Activation);
            row.* = .{ .function = f, .bounds = bounds };
            entry.value_ptr.activation = row;
        }
        return entry.value_ptr.*;
    }

    // A forwarding call may itself be guarded. A solution for its
    // callee cannot recover a branch in the caller, so query each
    // ancestor with its own incoming binding. An unknown edge mask
    // never removes a path.
    fn forward(cache: *Cache, funcs: anytype, ctx: Context, edge: Call, parent: *Replay.Call) !bool {
        const cfg = ctx.effects[edge.caller].graph orelse return true;
        const block = cfg.block_at[edge.pc];
        if (block == 0) return true;
        const observation = try cache.observe(funcs, edge.caller, parent.caller, parent.pc);
        const edges = observation.mask orelse return true;
        parent.activation = observation.activation;
        return enters(cfg.blocks[block].incoming, edges);
    }

    pub fn get(cache: *Cache, funcs: anytype, ctx: Context, layout: Layout, f: usize, mode: Mode) !Family {
        if (cache.current != f or mode != cache.mode) {
            _ = cache.arena.reset(.retain_capacity);
            cache.family = try infer(cache.arena.allocator(), funcs, cache, ctx, layout, f, mode);
            cache.current = f;
            cache.mode = mode;
        }
        return cache.family;
    }
};

rows: []const []flow.Relative = &.{},
paths: []const Replay.Call = &.{},
forwarded: []const bool = &.{},
blocks: []const []const bool = &.{},
// Private shallow copy of the function table. The bound context is
// borrowed until the next bind, never written back to the global facts.
table: [][]flow.Relative = &.{},
function: usize = 0,

// Unsolved bindings retain every obligation. An excluded call supplies
// no witness, so an empty set of calls cannot establish an allocation.
pub fn reaches(family: Family, index: usize, block: usize) bool {
    if (family.forwarded.len != 0 and !family.forwarded[index]) return false;
    return family.blocks.len == 0 or family.blocks[index][block];
}

pub fn bind(family: Family, ctx: Context, index: usize) Context {
    if (family.rows.len == 0) return ctx;
    var scoped = ctx;
    family.table[family.function] = family.rows[index];
    scoped.relative = family.table;
    return scoped;
}

// A backtrace could reach another activation of the specialized function.
// In that case a single scoped row cannot represent both activations.
fn recursive(a: A, layout: Layout, f: usize) !bool {
    var seen: std.array_hash_map.Auto(usize, void) = .empty;
    defer seen.deinit(a);
    try seen.put(a, f, {});
    var i: usize = 0;
    while (i < seen.count()) : (i += 1) {
        for (layout.callers[seen.keys()[i]].items) |call| {
            if (call.caller == f) return true;
            try seen.put(a, call.caller, {});
        }
    }
    return false;
}

const Call = struct { caller: usize, pc: usize };
pub fn isTransfer(op: anytype) bool {
    const misc = @import("opcode.zig").misc;
    return op == misc + 8 or op == misc + 10 or op == misc + 11;
}

// A transfer takes its length from the same invocation as its address.
// Leave the public width unchanged and narrow only this operand demand.
// The caller has checked the full offset + width for overflow.
pub fn transferEnd(funcs: anytype, scoped: Context, f: usize, pc: usize, site: *const @import("proof_report.zig").Site, end: u32) u32 {
    if (!isTransfer(funcs[f].lowered.?.code.items[pc].op)) return end;
    const length = scoped.effects[f].ssa.?.uses[pc].z;
    const row = (scoped.relative orelse return end)[f];
    if (length == 0 or length >= row.len) return end;
    const bound = row[length];
    if (bound.low > bound.high) return end;
    return site.offset + @min(bound.high, site.width_max);
}

const Mode = enum { fixed, relative, sized };

// Split a forwarding edge only as a whole. A budget cut leaves the
// unsplit caller in the family, so no possible origin is dropped.
const Partition = struct {
    a: A,
    paths: std.ArrayList(Replay.Call) = .empty,
    forwarded: std.ArrayList(bool) = .empty,
    spare: usize,

    fn expand(p: *Partition, funcs: anytype, cache: *Cache, ctx: Context, layout: Layout, chain: []const Call) !void {
        const edge = chain[chain.len - 1];
        const fx = ctx.effects[edge.caller];
        const inputs = layout.callers[edge.caller].items;
        if (chain.len < 8 and inputs.len != 0 and inputs.len - 1 <= p.spare and
            !ctx.old[edge.caller].external and fx.graph.?.blocks[0].incoming.len == 0)
        {
            const s = fx.ssa.?;
            // An unchanged parameter is sufficient to justify trying
            // another split. Proofs still replay the full argument list.
            for (s.uses[edge.pc].args) |id| {
                if (s.parameter(id) == null) continue;
                p.spare -= inputs.len - 1;
                var nested: [8]Call = undefined;
                @memcpy(nested[0..chain.len], chain);
                for (inputs) |input| {
                    nested[chain.len] = .{ .caller = input.caller, .pc = input.pc };
                    try p.expand(funcs, cache, ctx, layout, nested[0 .. chain.len + 1]);
                }
                return;
            }
        }
        var parent: ?*const Replay.Call = null;
        var feasible = true;
        var i = chain.len;
        while (i > 1) {
            i -= 1;
            const frame = try p.a.create(Replay.Call);
            frame.* = .{ .caller = chain[i].caller, .pc = chain[i].pc, .parent = parent };
            if (!try cache.forward(funcs, ctx, chain[i - 1], frame)) feasible = false;
            parent = frame;
        }
        try p.forwarded.append(p.a, feasible);
        try p.paths.append(p.a, .{ .caller = chain[0].caller, .pc = chain[0].pc, .parent = parent });
    }

    fn carriesView(p: Partition, funcs: anytype, ctx: Context) bool {
        for (p.paths.items) |*head| {
            var frame: ?*const Replay.Call = head;
            while (frame) |call| : (frame = call.parent) {
                const body = funcs[call.caller].lowered.?.code.items;
                for (ctx.effects[call.caller].ssa.?.uses[call.pc].args) |id| {
                    if (id != 0 and id <= body.len and body[id - 1].relative != null) return true;
                }
            }
        }
        return false;
    }
};

fn solveFor(tmp: A, funcs: anytype, cache: *const Cache, ctx: Context, f: usize, call: Replay.Call, table: ?[][]flow.Relative) !?flow {
    const facts = ctx.relative orelse return null;
    const outer = ctx.effects[call.caller].ssa orelse return null;
    const args = outer.uses[call.pc].args;
    const d = funcs[f];
    if (args.len != d.params.len) return null;
    var report = proof.Report{ .a = tmp, .use_prior = cache.prior, .collecting = true };
    var state = try proof.State.init(&report, d.name, d.locals.len, d.params.len);
    state.pages = try tmp.dupe(u32, cache.pages);
    state.ceilings = try tmp.dupe(u32, cache.ceilings);
    var scoped = ctx;
    scoped.at = f;
    scoped.relative = table;
    try scoped.enter(&state);
    var replay = Replay{ .ctx = ctx, .numeric = &state };
    const block = ctx.effects[call.caller].graph.?.block_at[call.pc];
    for (args, 0..) |id, i| {
        if (id == 0 or id >= facts[call.caller].len) continue;
        const arg = facts[call.caller][id];
        if (arg.low > arg.high) return null;
        const actual = if (call.parent != null)
            replay.scalar(funcs, call.caller, block, id, call.parent, 24)
        else
            proof.Value{ .lo = arg.low, .hi = arg.high };
        state.locals[i].intersect(actual.lo, actual.hi);
        state.params[i].intersect(actual.lo, actual.hi);
    }
    return flow.solve(&state, scoped, d.lowered.?.code.items);
}

fn infer(a: A, funcs: anytype, cache: *Cache, ctx: Context, layout: Layout, f: usize, mode: Mode) !Family {
    const facts = ctx.relative orelse return .{};
    const calls = layout.callers[f].items;
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return .{};
    const s = fx.ssa orelse return .{};
    if (!layout.complete or ctx.old[f].external or cfg.blocks[0].incoming.len != 0 or
        calls.len == 0 or calls.len > 128 or s.size > 262144 / calls.len) return .{};
    if (try recursive(a, layout, f)) return .{};
    var partition = Partition{ .a = a, .spare = @min(128, 262144 / s.size) - calls.len };
    for (calls) |call| {
        try partition.expand(funcs, cache, ctx, layout, &.{.{ .caller = call.caller, .pc = call.pc }});
    }
    const paths = partition.paths.items;
    if (paths.len < 2) return .{};
    if (mode == .relative and !partition.carriesView(funcs, ctx)) return .{};
    const forwarded = partition.forwarded.items;
    // Even a straight-line transfer can receive both the array and
    // the byte count as parameters. Sized storage needs both bindings.
    if (!cfg.cyclic and mode == .fixed and cfg.blocks.len <= 2) return if (paths.len > calls.len) .{ .paths = paths, .forwarded = forwarded } else .{};
    const rows = try a.alloc([]flow.Relative, paths.len);
    const blocks = try a.alloc([]const bool, paths.len);
    const table = try a.dupe([]flow.Relative, facts);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (paths, rows, blocks) |call, *row, *mask| {
        _ = scratch.reset(.retain_capacity);
        row.* = try a.alloc(flow.Relative, s.size);
        @memset(row.*, .{});
        table[f] = row.*;
        const solution = try solveFor(scratch.allocator(), funcs, cache, ctx, f, call, table) orelse return .{};
        mask.* = try reachableBlocks(a, scratch.allocator(), solution);
        for (row.*, solution.bounds) |*v, bound| {
            v.low = bound.lo;
            v.high = bound.hi;
        }
    }
    return .{ .rows = rows, .paths = paths, .forwarded = forwarded, .blocks = blocks, .table = table, .function = f };
}
