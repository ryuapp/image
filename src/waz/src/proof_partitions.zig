//! Recover consecutive equal-width slices preceding a checked reservation.
//! The additions describe placement, not an allocation contract. In
//! particular the named first field does not own the variable-size tail.
const std = @import("std");
const Flow = @import("proof_dataflow.zig");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;

pub const Partition = struct {
    object: u32,
    stride: u32,
    min_bytes: u32,
    max_bytes: u32,
    // SSA values in placement order, including the end sentinel.
    boundaries: []const u32,
    publications: []const Publication = &.{},
};

// Only sums of the very same SSA size can form this progression. Range
// equality alone would admit skewed, independently selected strides.
pub fn infer(a: A, flow: *const Flow, objects: []const Report.StaticObject, mem: u32, end: u32, limit: u32) !?Partition {
    if (end == 0 or end > flow.code.len or flow.code[end - 1].op != 106) return null;
    const operands = flow.ssa.uses[end - 1];
    candidates: for ([_]u32{ operands.x, operands.y }) |stride| {
        if (stride == 0 or stride >= flow.bounds.len) continue;
        const size = flow.bounds[stride];
        if (size.lo == 0 or size.lo > size.hi) continue;
        var steps: std.ArrayList(u32) = .empty;
        defer steps.deinit(a);
        var id = end;
        while (id != 0 and id <= flow.code.len and flow.code[id - 1].op == 106) {
            const u = flow.ssa.uses[id - 1];
            const prev = if (u.x == stride) u.y else if (u.y == stride) u.x else continue :candidates;
            if (prev >= id) continue :candidates;
            try steps.append(a, id);
            id = prev;
        }
        if (steps.items.len < 2 or id == 0 or id > flow.code.len) continue;
        const ins = flow.code[id - 1];
        if (ins.op != 65) continue;
        const index = ins.object orelse continue;
        const obj = objects[index];
        if (obj.memory != mem or obj.base != ins.arg or obj.bytes > size.lo or obj.base > limit) continue;
        // Check the wide sum before using the reservation to tighten the
        // stride. Its wrapped endpoint alone says nothing about the prefix.
        if (size.hi > (std.math.maxInt(u32) - obj.base) / steps.items.len) continue;
        const cap: u32 = @intCast((limit - obj.base) / steps.items.len);
        if (cap < size.lo) continue;
        try steps.append(a, id);
        std.mem.reverse(u32, steps.items);
        return .{
            .object = index,
            .stride = stride,
            .min_bytes = size.lo,
            .max_bytes = @min(size.hi, cap),
            .boundaries = try steps.toOwnedSlice(a),
        };
    }
    return null;
}

// A value history can outlive its reservation. These are exhaustive
// alternatives for the producer of a private word, not a claim that
// a later read belongs to the most recent generation. The last boundary
// is the end sentinel and never denotes another full slice.
pub const Publication = struct {
    slot: u32,
    may_be_zero: bool,
    positions: []const u32,
};

const Origins = struct {
    zero: bool = false,
    unknown: bool = false,
    positions: u64 = 0,
    users: std.ArrayList(u32) = .empty,

    fn publish(o: *Origins, src: Origins) bool {
        const change = (src.zero and !o.zero) or (src.unknown and !o.unknown) or (src.positions & ~o.positions != 0);
        o.zero = o.zero or src.zero;
        o.unknown = o.unknown or src.unknown;
        o.positions |= src.positions;
        return change;
    }
};

// Accumulate all alternatives of a store. A block argument transports
// the stored value but does not move the reservation to a predecessor.
fn store(a: A, history: []Origins, prefix: Partition, base: u32, code: []const @import("stack_ir.zig").Inst, fx: anytype, pc: usize, reservation: ?usize) !void {
    const s = fx.ssa.?;
    const cfg = fx.graph.?;
    const slot = code[pc].arg;
    const out = &history[slot];
    const block = cfg.block_at[pc];
    const Point = struct { block: u32, id: u32 };
    var pending: std.array_hash_map.Auto(Point, void) = .empty;
    defer pending.deinit(a);
    try pending.put(a, .{ .block = block, .id = s.uses[pc].x }, {});
    var i: usize = 0;
    while (i < pending.count()) : (i += 1) {
        const p = pending.keys()[i];
        if (p.id == 0 or pending.count() > 256) {
            out.unknown = true;
            return;
        }
        if (reservation) |at| {
            if (pc > at and cfg.block_at[at] == block and p.block == block) {
                if (std.mem.indexOfScalar(u32, prefix.boundaries, p.id)) |pos| {
                    out.positions |= @as(u64, 1) << @intCast(pos);
                    continue;
                }
            }
        }
        if (p.id >= s.phi_start) {
            const param = p.id -% s.blocks[p.block].first;
            if (p.block == 0 or param >= s.locals + cfg.blocks[p.block].height) {
                out.unknown = true;
                return;
            }
            for (cfg.blocks[p.block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                try pending.put(a, .{ .block = edge.from, .id = s.argument(cfg, edge, param) }, {});
            }
            continue;
        }
        if (p.id > code.len) {
            out.unknown = true;
            return;
        }
        const ins = code[p.id - 1];
        switch (ins.op) {
            65 => {
                if (ins.object == prefix.object and ins.arg == base) {
                    out.positions |= 1;
                } else if (ins.arg == 0 and ins.object == null and ins.relative == null) {
                    out.zero = true;
                } else out.unknown = true;
            },
            35 => if (ins.aux == 0) {
                try history[ins.arg].users.append(a, slot);
            } else {
                out.unknown = true;
            },
            27 => {
                const use = s.uses[p.id - 1];
                for ([_]u32{ use.x, use.y }) |arm| try pending.put(a, .{ .block = p.block, .id = arm }, {});
            },
            else => out.unknown = true,
        }
        if (out.unknown) return;
    }
}

// Solve the module-wide may-flow graph to a fixed point, including
// cyclic copies and assignments in different exported calls. An opaque
// writer invalidates every dependent summary, regardless of scan order.
pub fn publications(a: A, r: *Report.Report, funcs: anytype, ctx: anytype, res: Report.Reservation) ![]const Publication {
    const prefix = res.prefix orelse return &.{};
    if (prefix.boundaries.len > 64) return &.{};
    const base = r.static_objects[prefix.object].base;
    const history = try a.alloc(Origins, ctx.initial.len);
    var work: std.ArrayList(u32) = .empty;
    for (history, ctx.initial, 0..) |*out, v, j| {
        out.* = .{};
        if (j < r.initial_objects.len and r.initial_objects[j] == prefix.object and v.lo == base and v.hi == base) {
            out.positions = 1;
        } else if (v.lo == 0 and v.hi == 0 and (j >= r.initial_objects.len or r.initial_objects[j] == null)) {
            out.zero = true;
        } else out.unknown = true;
        try work.append(a, @intCast(j));
    }
    for (funcs, ctx.effects, 0..) |d, fx, f| {
        const code = (d.lowered orelse return &.{}).code.items;
        if (code.len == 0) continue;
        const cfg = fx.graph orelse return &.{};
        if (fx.ssa == null) return &.{};
        for (code, 0..) |ins, pc| {
            if (ins.op != 36 or !cfg.blocks[cfg.block_at[pc]].reachable or history[ins.arg].unknown) continue;
            try store(a, history, prefix, base, code, fx, pc, if (res.function_index == f) res.instruction_index else null);
        }
    }
    while (work.pop()) |source| {
        for (history[source].users.items) |target| {
            if (history[target].publish(history[source])) try work.append(a, target);
        }
    }
    var result: std.ArrayList(Publication) = .empty;
    for (history, 0..) |out, j| {
        if (out.unknown or out.positions == 0) continue;
        const positions = try r.a.alloc(u32, @popCount(out.positions));
        var bits = out.positions;
        for (positions) |*pos| {
            pos.* = @ctz(bits);
            bits &= bits - 1;
        }
        try result.append(r.a, .{ .slot = @intCast(j), .may_be_zero = out.zero, .positions = positions });
    }
    return result.toOwnedSlice(r.a);
}
