//! A tuple may carry an address on some returns and ordinary data on
//! others. Restrict publication sinks by a sibling value from the same
//! invocation. This never changes the liveness walk or its call ranges.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Flow = @import("proof_return_flow.zig");
const Context = @import("inference.zig").Context;
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;

const Body = struct {
    code: []const Inst,
    s: SSA,
    cfg: Graph,

    fn get(funcs: anytype, ctx: Context, f: u32) ?Body {
        const fx = ctx.effects[f];
        return .{ .code = funcs[f].lowered.?.code.items, .s = fx.ssa orelse return null, .cfg = fx.graph orelse return null };
    }
};

// Collect dependencies of any number of sinks in one body. By default
// joins keep every incoming value, even on mutually exclusive paths.
const Dependencies = struct {
    work: std.array_hash_map.Auto(SSA.BlockValue, void) = .empty,
    cursor: usize = 0,
    through: ?[]const Reach = null,

    fn independent(q: *Dependencies, a: A, b: Body, flow: Flow, root: u32, block: u32, id: u32, fuel: *usize) !bool {
        try q.work.put(a, .{ .block = block, .id = id }, {});
        while (q.cursor < q.work.count()) : (q.cursor += 1) {
            if (fuel.* == 0) return false;
            fuel.* -= 1;
            const v = q.work.keys()[q.cursor];
            if (v.id == 0 or v.id == root) return false;
            if (v.id >= b.s.phi_start) {
                for (b.cfg.blocks[v.block].incoming) |k| {
                    const edge = b.cfg.edges[k];
                    if (!b.cfg.blocks[edge.from].reachable) continue;
                    if (q.through) |reach| {
                        if (!reach[edge.from].after and !reach[edge.to].before) continue;
                    }
                    const arg = b.s.edgeValue(b.cfg, edge, v.id) orelse return false;
                    try q.work.put(a, .{ .block = edge.from, .id = arg }, {});
                }
                continue;
            }
            const def = b.s.definition(b.code, v.id) orelse return false;
            const ins = b.code[def.pc];
            const use = b.s.uses[def.pc];
            const from = b.cfg.block_at[def.pc];
            if (ins.op == 16) {
                for (flow.results[ins.arg][def.index].parameters.items) |slot| {
                    if (slot >= use.args.len) return false;
                    try q.work.put(a, .{ .block = from, .id = use.args[slot] }, {});
                }
            } else {
                const args = [_]u32{ use.x, use.y };
                for (args[0..Flow.inputs(ins)]) |arg| try q.work.put(a, .{ .block = from, .id = arg }, {});
            }
        }
        return true;
    }
};

const Reach = struct { before: bool = false, after: bool = false };

// A static address can be lent on one path and returned on another.
// This test is only for roots already known not to reach any other
// escape sink. Include every call which can execute the access, even
// through recursion or a different incoming argument.
pub fn separateReturn(a: A, funcs: anytype, ctx: Context, layout: @import("proof_layout.zig"), flow: Flow, root: Flow.Value, target: usize, block: u32) !bool {
    if (!layout.complete) return false;
    const b = Body.get(funcs, ctx, root.function) orelse return false;
    const lanes = flow.returned.get(root) orelse return false;
    if (lanes.items.len == 0 or root.id == 0 or root.id > b.code.len or b.code[root.id - 1].object == null) return false;
    var fuel: usize = 65536;
    var callers: std.array_hash_map.Auto(usize, void) = .empty;
    defer callers.deinit(a);
    try callers.put(a, target, {});
    var i: usize = 0;
    while (i < callers.count()) : (i += 1) {
        for (layout.callers[callers.keys()[i]].items) |call| {
            if (fuel == 0) return false;
            fuel -= 1;
            try callers.put(a, call.caller, {});
        }
    }
    if (!callers.contains(root.function)) return false;
    const reach = try a.alloc(Reach, b.cfg.blocks.len);
    defer a.free(reach);
    @memset(reach, .{});
    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(a);
    for (b.cfg.blocks, 0..) |node, j| {
        if (!node.reachable or node.start == b.code.len) continue;
        var visits = root.function == target and j == block;
        for (b.code[node.start..node.end]) |ins| {
            if (ins.op == 16 and callers.contains(ins.arg)) visits = true;
        }
        if (!visits) continue;
        reach[j] = .{ .before = true, .after = true };
        try pending.append(a, @intCast(j));
    }
    if (pending.items.len == 0) return false;
    // Every edge on a path containing the use either leads towards it
    // or comes after it. Compute both closures through all back edges.
    const seeds = pending.items.len;
    i = 0;
    while (i < pending.items.len) : (i += 1) {
        for (b.cfg.blocks[pending.items[i]].incoming) |k| {
            const from = b.cfg.edges[k].from;
            if (reach[from].before) continue;
            reach[from].before = true;
            try pending.append(a, from);
        }
    }
    pending.shrinkRetainingCapacity(seeds);
    i = 0;
    while (i < pending.items.len) : (i += 1) {
        for (b.cfg.blocks[pending.items[i]].outgoing) |e| {
            if (reach[e.to].after) continue;
            reach[e.to].after = true;
            try pending.append(a, e.to);
        }
    }
    var deps = Dependencies{ .through = reach };
    defer deps.work.deinit(a);
    for (b.cfg.blocks[b.cfg.blocks.len - 1].incoming) |k| {
        const edge = b.cfg.edges[k];
        if (!reach[edge.from].after) continue;
        for (lanes.items) |lane| {
            const value = b.s.returnValue(edge, funcs[root.function].results.len, lane) orelse return false;
            if (!try deps.independent(a, b, flow, root.id, edge.from, value, &fuel)) return false;
        }
    }
    return true;
}

// A forwarded discriminator can itself come from a helper. Check all
// normal returns, without equating call sites across loop iterations.
fn excludes(a: A, funcs: anytype, ctx: Context, b: Body, v: SSA.BlockValue, value: u32, depth: u8, fuel: *usize) !bool {
    if (depth == 0 or fuel.* == 0) return false;
    fuel.* -= 1;
    const src = try b.s.uniqueSource(a, b.cfg, v, fuel) orelse return false;
    const def = b.s.definition(b.code, src.id) orelse return false;
    const ins = b.code[def.pc];
    if (ins.op == 65) return ins.arg != value;
    if (ins.op != 16) return false;
    const callee = Body.get(funcs, ctx, ins.arg) orelse return false;
    var found = false;
    for (callee.cfg.blocks[callee.cfg.blocks.len - 1].incoming) |k| {
        const edge = callee.cfg.edges[k];
        if (!callee.cfg.blocks[edge.from].reachable) continue;
        const id = callee.s.returnValue(edge, ins.give, def.index) orelse return false;
        if (!try excludes(a, funcs, ctx, callee, .{ .block = edge.from, .id = id }, value, depth - 1, fuel)) return false;
        found = true;
    }
    return found;
}

fn impossible(a: A, funcs: anytype, ctx: Context, flow: Flow, producer: Body, origin: u32, receiver: Body, payload: SSA.Definition, branch: Graph.Edge, fuel: *usize) !bool {
    const tag = SSA.Tag.incomingTag(null, receiver.s, receiver.code, receiver.cfg, branch) orelse return false;
    const src = try receiver.s.uniqueSource(a, receiver.cfg, .{ .block = branch.from, .id = tag.id }, fuel) orelse return false;
    const sibling = receiver.s.definition(receiver.code, src.id) orelse return false;
    if (sibling.pc != payload.pc or sibling.index == payload.index) return false;
    const arity = receiver.code[payload.pc].give;
    var deps = Dependencies{};
    defer deps.work.deinit(a);
    var found = false;
    for (producer.cfg.blocks[producer.cfg.blocks.len - 1].incoming) |k| {
        const edge = producer.cfg.edges[k];
        if (!producer.cfg.blocks[edge.from].reachable) continue;
        found = true;
        const other = producer.s.returnValue(edge, arity, sibling.index) orelse return false;
        if (try excludes(a, funcs, ctx, producer, .{ .block = edge.from, .id = other }, tag.value, 8, fuel)) continue;
        const id = producer.s.returnValue(edge, arity, payload.index) orelse return false;
        if (!try deps.independent(a, producer, flow, origin, edge.from, id, fuel)) return false;
    }
    return found;
}

pub fn confined(a: A, funcs: anytype, ctx: Context, seen: [][]bool, flow: Flow, root: Flow.Value, next: Flow.Value) !bool {
    if (flow.returned.contains(next)) return false;
    const b = Body.get(funcs, ctx, next.function) orelse return false;
    const def = b.s.definition(b.code, next.id) orelse return false;
    const call = b.code[def.pc];
    if (call.op != 16 or call.give < 2 or call.arg != root.function) return false;
    const producer = Body.get(funcs, ctx, root.function) orelse return false;
    // Check this before pruning any edges. One SSA instruction must
    // denote at most one invocation on every path through the receiver.
    for (b.cfg.edges) |edge| if (edge.to <= edge.from and b.cfg.blocks[edge.from].reachable) return false;
    const active = try a.alloc(bool, b.cfg.blocks.len);
    defer a.free(active);
    @memset(active, false);
    active[0] = true;
    var deps = Dependencies{};
    defer deps.work.deinit(a);
    var fuel: usize = 16384;
    var excluded = false;
    for (b.cfg.blocks, 0..) |block, i| {
        if (!active[i] or block.start == b.code.len) continue;
        if (block.end - block.start > fuel) return false;
        fuel -= block.end - block.start;
        for (block.start..block.end) |pc| {
            const ins = b.code[pc];
            const use = b.s.uses[pc];
            if (ins.op == 16) {
                const callee = ctx.effects[ins.arg].ssa orelse return false;
                if (use.args.len != ins.take) return false;
                for (use.args, 0..) |arg, slot| {
                    if (!seen[ins.arg][callee.phi_start + slot]) continue;
                    if (!try deps.independent(a, b, flow, next.id, @intCast(i), arg, &fuel)) return false;
                }
            } else {
                for (Flow.sinks(ins, use) orelse return false) |id| {
                    if (id != 0 and !try deps.independent(a, b, flow, next.id, @intCast(i), id, &fuel)) return false;
                }
            }
        }
        for (block.outgoing) |edge| {
            if (try impossible(a, funcs, ctx, flow, producer, root.id, b, def, edge, &fuel)) {
                excluded = true;
            } else active[edge.to] = true;
        }
    }
    return excluded;
}
