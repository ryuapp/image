//! Exact numeric projections for ordered selects. Only the two operand
//! IDs change across a call. The selection transfers no pointer identity.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Extremum = @This();

pub const Kind = enum { min_u, max_u, min_s, max_s };
kind: Kind,
x: u32,
y: u32,

pub fn selection(code: []const Inst, s: SSA, id: u32) ?Kind {
    if (id == 0 or id > code.len or code[id - 1].op != 27) return null;
    const u = s.uses[id - 1];
    if (u.x == 0 or u.y == 0 or u.z == 0 or u.z > code.len) return null;
    const op = code[u.z - 1].op;
    if (op < 72 or op > 79) return null;
    const cmp = s.uses[u.z - 1];
    const direct = u.x == cmp.x and u.y == cmp.y;
    if (!direct and !(u.x == cmp.y and u.y == cmp.x)) return null;
    const low = direct == (op == 72 or op == 73 or op == 76 or op == 77);
    if (op & 1 == 0) return if (low) .min_s else .max_s;
    return if (low) .min_u else .max_u;
}

pub fn get(code: []const Inst, s: SSA, id: u32) ?Extremum {
    const def = s.definition(code, id) orelse return null;
    const ins = code[def.pc];
    const use = s.uses[def.pc];
    if (ins.op == 27) return .{ .kind = selection(code, s, id) orelse return null, .x = use.x, .y = use.y };
    if (ins.op != 16) return null;
    const pair = if (ins.give == 1) use.extremum else s.projections[id - code.len - 1].extremum;
    return (pair orelse return null).*;
}

// Require agreement on both slots and signedness at all normal exits.
// The two input slots commute even if the comparisons use opposite orders.
pub fn fromBody(code: []const Inst, s: SSA, cfg: Graph, arity: usize, index: usize) ?Extremum {
    if (cfg.blocks[0].incoming.len != 0) return null;
    var result: ?Extremum = null;
    for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        const id = s.returnValue(e, arity, index) orelse return null;
        const order = get(code, s, s.copyRoot(id) orelse return null) orelse return null;
        const x = (s.parameter(order.x) orelse return null) - s.phi_start;
        const y = (s.parameter(order.y) orelse return null) - s.phi_start;
        const pair = Extremum{ .kind = order.kind, .x = @min(x, y), .y = @max(x, y) };
        if (result) |old| if (!std.meta.eql(pair, old)) return null;
        result = pair;
    }
    return result;
}

pub fn bind(pair: Extremum, args: []const u32) ?Extremum {
    if (pair.x >= args.len or pair.y >= args.len or args[pair.x] == 0 or args[pair.y] == 0) return null;
    return .{ .kind = pair.kind, .x = args[pair.x], .y = args[pair.y] };
}

// Known leaves seed the worklist. A cycle without a proved return cannot
// establish its own summary. Exhausting the budget only loses precision.
pub fn link(a: std.mem.Allocator, temp: std.mem.Allocator, bodies: anytype, incoming: anytype, funcs: anytype) !void {
    const pending = try temp.alloc(bool, bodies.len);
    var queue: std.ArrayList(usize) = .empty;
    try queue.ensureTotalCapacity(temp, bodies.len);
    for (bodies, incoming, funcs, pending, 0..) |body, callers, f, *queued, i| {
        queued.* = body != null and callers.items.len != 0 and std.mem.indexOfScalar(u8, f.results, 0x7f) != null;
        if (queued.*) queue.appendAssumeCapacity(i);
    }
    var fuel: usize = 4_000_000;
    while (queue.pop()) |i| {
        pending[i] = false;
        const v = bodies[i].?;
        const arity = funcs[i].results.len;
        for (funcs[i].results, 0..) |ty, index| {
            if (ty != 0x7f) continue;
            const cost = v.cfg.blocks[v.cfg.blocks.len - 1].incoming.len + incoming[i].items.len + 1;
            if (fuel < cost) return;
            fuel -= cost;
            const pair = fromBody(v.code, v.ssa, v.cfg, arity, index) orelse continue;
            for (incoming[i].items) |call| {
                const caller = bodies[call.function] orelse continue;
                const use = &caller.ssa.uses[call.pc];
                const slot = if (arity == 1) &use.extremum else &caller.ssa.projections[use.results - caller.code.len - 1 + index].extremum;
                if (slot.* != null) continue;
                const bound = pair.bind(use.args) orelse continue;
                const stored = try a.create(Extremum);
                stored.* = bound;
                slot.* = stored;
                if (!pending[call.function] and incoming[call.function].items.len != 0) {
                    pending[call.function] = true;
                    queue.appendAssumeCapacity(call.function);
                }
            }
        }
    }
}
