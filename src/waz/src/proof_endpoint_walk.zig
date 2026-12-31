//! A forward cursor can be bounded by an exclusive end passed separately
//! from its storage. Recover the invariant at the use, then bind the end
//! to the reservation in each caller. A guard alone never grants a lease.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Need = @import("proof_cursor.zig").Need;
const Walk = @This();

anchor: u32,
limit_slot: u32,
slack: u32,
roots: []const u32,

const Point = struct { block: u32, id: u32, bounded: bool = false };

// Normalize the unsigned order on the taken edge. Strict order also
// suffices. The guard must constrain this very version of the cursor.
fn bound(code: []const Inst, s: SSA, c: SSA.Condition, id: u32) ?u32 {
    if (c.id == 0 or c.id > code.len) return null;
    const forward = switch (code[c.id - 1].op) {
        73, 77 => c.taken,
        75, 79 => !c.taken,
        else => return null,
    };
    const args = s.uses[c.id - 1];
    if ((if (forward) args.x else args.y) != id) return null;
    const upper = s.parameter(if (forward) args.y else args.x) orelse return null;
    return upper - s.phi_start;
}

// Prove base <= cursor <= limit by induction. Each positive step needs
// a new comparison before that version can reach the use. The reservation
// must also cover a complete step at the limit, ruling out i32 wrap.
pub fn infer(a: std.mem.Allocator, code: []const Inst, s: SSA, cfg: Graph, n: Need, anchors: []const bool) !?Walk {
    if (n.block == 0 or n.id < s.phi_start or !cfg.cyclic or cfg.blocks[0].incoming.len != 0) return null;
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    var origins: std.array_hash_map.Auto(u32, void) = .empty;
    defer origins.deinit(a);
    var anchor: ?u32 = null;
    var limit: ?u32 = null;
    var slack = n.end;
    var advanced = false;
    try work.put(a, .{ .block = n.block, .id = n.id }, {});
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (work.count() > 256) return null;
        const p = work.keys()[i];
        if (p.id == 0 or p.id >= s.size) return null;
        if (p.id < s.phi_start) {
            if (p.id > code.len) return null;
            const ins = code[p.id - 1];
            if (ins.op == 35 and ins.aux == 0 and anchors[ins.arg]) {
                if (anchor != null and anchor.? != ins.arg) return null;
                anchor = ins.arg;
                try origins.put(a, p.id, {});
                continue;
            }
            if (!p.bounded or ins.op != 106) return null;
            const u = s.uses[p.id - 1];
            for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, delta| {
                if (delta == 0 or delta >= p.id or code[delta - 1].op != 65) continue;
                slack = @max(slack, code[delta - 1].arg);
                try work.put(a, .{ .block = p.block, .id = base }, {});
                advanced = true;
                break;
            } else return null;
            continue;
        }
        if (p.block == 0) return null;
        var any = false;
        for (cfg.blocks[p.block].incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            const id = s.edgeValue(cfg, edge, p.id) orelse return null;
            var next = Point{ .block = edge.from, .id = id, .bounded = p.bounded };
            var buf: [8]SSA.Condition = undefined;
            if (!p.bounded) for (s.conditions(cfg, code, edge, &buf) orelse &.{}) |c| {
                const slot = bound(code, s, c, id) orelse continue;
                if (limit != null and limit.? != slot) continue;
                limit = slot;
                next.bounded = true;
                break;
            };
            any = true;
            try work.put(a, next, {});
        }
        if (!any) return null;
    }
    if (!advanced or anchor == null or limit == null) return null;
    return .{ .anchor = anchor.?, .limit_slot = limit.?, .slack = slack, .roots = try a.dupe(u32, origins.keys()) };
}

const Endpoint = struct { read: usize, length: u32 };

pub fn endpoint(w: Walk, code: []const Inst, s: SSA, start: usize, pc: usize) ?Endpoint {
    const args = s.uses[pc].args;
    if (w.limit_slot >= args.len) return null;
    const end = args[w.limit_slot];
    if (end <= start or end > pc or code[end - 1].op != 106) return null;
    const sum = s.uses[end - 1];
    for ([_]u32{ sum.x, sum.y }, [_]u32{ sum.y, sum.x }) |base, size| {
        if (base <= start or base >= end or size == 0) continue;
        const op = code[base - 1];
        if (op.op == 35 and op.aux == 0 and op.arg == w.anchor) return .{ .read = base - 1, .length = size };
    }
    return null;
}
