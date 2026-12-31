//! Cursor bounds inside a slice already proved live for this call.
//! The lower bound follows every incoming SSA definition. The upper
//! bound follows guards on each path to a particular access.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Input = @import("proof_published.zig").Input;
const Bounds = @import("proof_dataflow.zig").Relative;
const A = std.mem.Allocator;
const Walk = @This();

a: A,
code: []const Inst,
s: SSA,
cfg: Graph,
facts: []const Bounds,
ptr: u32,
limit: ?Limit = null,
published: ?Bounds = null,
fuel: usize = 2048,

const Limit = union(enum) { length: u32, end: u32 };

pub const Witness = struct {
    instruction: u32,
    guards: []const u32,
    advances: []const u32,
};

pub const Sum = struct { x: u32, y: u32, instruction: u32 };

// An endpoint must have one producer, even if it crosses several joins.
// Its two summands must still be the unmodified entry parameters.
pub fn sum(a: A, code: []const Inst, s: SSA, cfg: Graph, v: SSA.BlockValue, fuel: *usize) !?Sum {
    const p = try s.uniqueSource(a, cfg, v, fuel) orelse return null;
    if (p.id == 0 or p.id > code.len or code[p.id - 1].op != 106) return null;
    const u = s.uses[p.id - 1];
    const x = s.parameter(u.x) orelse return null;
    const y = s.parameter(u.y) orelse return null;
    return .{ .x = x - s.phi_start, .y = y - s.phi_start, .instruction = p.id - 1 };
}

fn endpoint(w: *Walk, block: u32, id: u32) !bool {
    const limit = w.limit orelse return false;
    if (limit == .end) return w.s.parameter(id) == w.s.phi_start + limit.end;
    const pair = try sum(w.a, w.code, w.s, w.cfg, .{ .block = block, .id = id }, &w.fuel) orelse return false;
    const len = limit.length;
    return (pair.x == w.ptr and pair.y == len) or (pair.x == len and pair.y == w.ptr);
}

// Identify an unsigned comparison that covers the entire access before
// the exact end of the incoming slice. The caller checks the carry of
// the guard addition independently, even if the memory operand is short.
fn covers(w: *Walk, e: Graph.Edge, id: u32, need: u32, high: u32, guards: *std.ArrayList(u32), depth: u8) A.Error!?u32 {
    var buf: [8]SSA.Condition = undefined;
    for (w.s.conditions(w.cfg, w.code, e, &buf) orelse return null) |cond| {
        const op = w.code[cond.id - 1].op;
        const cmp = @import("proof.zig").Guard.comparison(op, cond.taken) orelse continue;
        const u = w.s.uses[cond.id - 1];
        const left = if (cmp.reverse) u.y else u.x;
        const right = if (cmp.reverse) u.x else u.y;
        var gap: u32 = 0;
        if (left != id) {
            if (left == 0 or left > w.code.len or w.code[left - 1].op != 106) continue;
            const pair = w.s.uses[left - 1];
            const other = if (pair.x == id) pair.y else if (pair.y == id) pair.x else continue;
            if (other == 0 or other > w.code.len or w.code[other - 1].op != 65) continue;
            gap = w.code[other - 1].arg;
        }
        if (gap > std.math.maxInt(u32) - high) continue;
        const remaining = need -| gap -| cmp.step;
        if (remaining == 0 and try w.endpoint(e.from, right)) return cond.id - 1;
        // Compose cursor + k <= last and last <= end - padding.
        // Both arithmetic operations must be exact in memory32.
        const bound = w.published orelse continue;
        if (right > 0 and right <= w.code.len and w.code[right - 1].op == 107) {
            const sub = w.s.uses[right - 1];
            if (sub.y == 0 or sub.y > w.code.len or w.code[sub.y - 1].op != 65) continue;
            const n = w.code[sub.y - 1].arg;
            if (remaining <= n and n <= bound.low and try w.endpoint(e.from, sub.x)) return cond.id - 1;
        }
        if (depth != 0 and right >= w.s.phi_start) {
            const mark = guards.items.len;
            if (try w.upper(.{ .block = e.from, .id = right }, remaining, std.math.maxInt(u32), guards, depth - 1)) return cond.id - 1;
            guards.shrinkRetainingCapacity(mark);
        }
    }
    return null;
}

const Queue = std.array_hash_map.Auto(SSA.BlockValue, void);

fn upper(w: *Walk, start: SSA.BlockValue, need: u32, high: u32, guards: *std.ArrayList(u32), depth: u8) A.Error!bool {
    var todo: Queue = .empty;
    defer todo.deinit(w.a);
    try todo.put(w.a, start, {});
    var i: usize = 0;
    while (i < todo.count()) : (i += 1) {
        const p = todo.keys()[i];
        if (p.block == 0 or p.id < w.s.phi_start) return false;
        var any = false;
        for (w.cfg.blocks[p.block].incoming) |k| {
            const edge = w.cfg.edges[k];
            if (!w.cfg.blocks[edge.from].reachable) continue;
            if (w.fuel == 0) return false;
            w.fuel -= 1;
            any = true;
            const id = w.s.edgeValue(w.cfg, edge, p.id) orelse return false;
            if (try w.covers(edge, id, need, high, guards, depth)) |pc| {
                if (std.mem.indexOfScalar(u32, guards.items, pc) == null) try guards.append(w.a, pc);
            } else try todo.put(w.a, .{ .block = edge.from, .id = id }, {});
        }
        if (!any) return false;
    }
    return guards.items.len != 0;
}

fn lower(w: *Walk, start: SSA.BlockValue, advances: *std.ArrayList(u32)) !bool {
    var todo: Queue = .empty;
    defer todo.deinit(w.a);
    try todo.put(w.a, start, {});
    var i: usize = 0;
    var seeded = false;
    while (i < todo.count()) : (i += 1) {
        if (w.fuel == 0) return false;
        w.fuel -= 1;
        const p = todo.keys()[i];
        if (w.s.parameter(p.id) == w.s.phi_start + w.ptr) {
            // A nullable publication is usable only after excluding the
            // zero alternative on every entry path, before advancing it.
            if (w.published != null and !@import("proof_nonzero.zig").proven(w.code, w.s, w.cfg, p.block, p.id)) return false;
            seeded = true;
            continue;
        }
        if (p.id >= w.s.phi_start) {
            if (p.block == 0) return false;
            var any = false;
            for (w.cfg.blocks[p.block].incoming) |k| {
                const edge = w.cfg.edges[k];
                if (!w.cfg.blocks[edge.from].reachable) continue;
                const id = w.s.edgeValue(w.cfg, edge, p.id) orelse return false;
                try todo.put(w.a, .{ .block = edge.from, .id = id }, {});
                any = true;
            }
            if (!any) return false;
            continue;
        }
        if (p.id == 0 or p.id > w.code.len or w.code[p.id - 1].op != 106) return false;
        const u = w.s.uses[p.id - 1];
        if (u.x == 0 or u.y == 0 or u.x >= w.facts.len or u.y >= w.facts.len) return false;
        const x = w.facts[u.x];
        const y = w.facts[u.y];
        if (x.low > x.high or y.low > y.high or x.high > std.math.maxInt(u32) - y.high) return false;
        try advances.append(w.a, p.id - 1);
        const swap = w.s.parameter(u.y) == w.s.phi_start + w.ptr or
            (u.x <= w.code.len and w.code[u.x - 1].op == 65);
        try todo.put(w.a, .{ .block = p.block, .id = if (swap) u.y else u.x }, {});
    }
    return seeded;
}

pub fn prove(a: A, output: A, code: []const Inst, ctx: @import("inference.zig").Context, f: usize, pc: usize, input: Input, site: @import("proof_report.zig").Site) !?Witness {
    if (input.nullable) return null;
    return proveRange(a, output, code, ctx, f, pc, input.ptr, .{ .length = input.len }, site);
}

pub fn fromBase(a: A, code: []const Inst, ctx: @import("inference.zig").Context, f: usize, start: SSA.BlockValue, ptr: u32, advances: *std.ArrayList(u32)) !bool {
    const fx = ctx.effects[f];
    var w = Walk{ .a = a, .code = code, .s = fx.ssa orelse return false, .cfg = fx.graph orelse return false, .facts = (ctx.relative orelse return false)[f], .ptr = ptr };
    return w.lower(start, advances);
}

pub fn proveRange(a: A, output: A, code: []const Inst, ctx: @import("inference.zig").Context, f: usize, pc: usize, ptr: u32, limit: Limit, site: @import("proof_report.zig").Site) !?Witness {
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    if (site.width_max == 0 or site.status == .unproven or
        @import("opcode.zig").memoryAlignment(code[pc].op) == null) return null;
    const start = SSA.BlockValue{ .block = cfg.block_at[pc], .id = s.uses[pc].x };
    const end = std.math.add(u32, site.offset, site.width_max) catch return null;
    var w = Walk{ .a = a, .code = code, .s = s, .cfg = cfg, .facts = (ctx.relative orelse return null)[f], .ptr = ptr, .limit = limit };
    var guards: std.ArrayList(u32) = .empty;
    defer guards.deinit(a);
    var advances: std.ArrayList(u32) = .empty;
    defer advances.deinit(a);
    if (!try w.upper(start, end, site.address_max, &guards, 0) or !try w.lower(start, &advances)) return null;
    return .{ .instruction = @intCast(pc), .guards = try output.dupe(u32, guards.items), .advances = try output.dupe(u32, advances.items) };
}

// Bulk transfers consume a dynamic width. Both summands must be the
// same entry values at the guard and at the transfer, on every path.
fn bulk(w: *Walk, start: SSA.BlockValue, width: u32, guards: *std.ArrayList(u32)) !bool {
    const len = w.s.parameter(width) orelse return false;
    if (w.s.parameter(start.id) != w.s.phi_start + w.ptr) return false;
    var work: std.array_hash_map.Auto(u32, void) = .empty;
    defer work.deinit(w.a);
    try work.put(w.a, start.block, {});
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        const block = work.keys()[i];
        if (block == 0) return false;
        edges: for (w.cfg.blocks[block].incoming) |k| {
            const e = w.cfg.edges[k];
            if (!w.cfg.blocks[e.from].reachable) continue;
            if (w.fuel == 0) return false;
            w.fuel -= 1;
            var buf: [8]SSA.Condition = undefined;
            for (w.s.conditions(w.cfg, w.code, e, &buf) orelse &.{}) |cond| {
                const cmp = @import("proof.zig").Guard.comparison(w.code[cond.id - 1].op, cond.taken) orelse continue;
                const u = w.s.uses[cond.id - 1];
                if (!try w.endpoint(e.from, if (cmp.reverse) u.x else u.y)) continue;
                const pair = try sum(w.a, w.code, w.s, w.cfg, .{ .block = e.from, .id = if (cmp.reverse) u.y else u.x }, &w.fuel) orelse continue;
                const n = len - w.s.phi_start;
                if ((pair.x == w.ptr and pair.y == n) or (pair.x == n and pair.y == w.ptr)) {
                    try guards.append(w.a, cond.id - 1);
                    continue :edges;
                }
            }
            try work.put(w.a, e.from, {});
        }
    }
    return guards.items.len != 0;
}

pub fn publishedRange(a: A, output: A, code: []const Inst, ctx: @import("inference.zig").Context, f: usize, pc: usize, ptr: u32, end: u32, minimum: u32, site: @import("proof_report.zig").Site) !?Witness {
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const start = SSA.BlockValue{ .block = cfg.block_at[pc], .id = s.uses[pc].x };
    var w = Walk{ .a = a, .code = code, .s = s, .cfg = cfg, .facts = (ctx.relative orelse return null)[f], .ptr = ptr, .limit = .{ .end = end }, .published = .{ .low = minimum } };
    var guards: std.ArrayList(u32) = .empty;
    defer guards.deinit(a);
    var advances: std.ArrayList(u32) = .empty;
    defer advances.deinit(a);
    if (!try w.lower(start, &advances)) return null;
    if (@import("proof_invocations.zig").isTransfer(code[pc].op)) {
        if (!site.write or site.offset != 0 or site.address_max > std.math.maxInt(u32) - site.width_max) return null;
        if (!try w.bulk(start, s.uses[pc].z, &guards)) return null;
    } else {
        if (@import("opcode.zig").memoryAlignment(code[pc].op) == null or site.width_max == 0) return null;
        const need = std.math.add(u32, site.offset, site.width_max) catch return null;
        if (!try w.upper(start, need, site.address_max, &guards, 1)) return null;
    }
    return .{ .instruction = @intCast(pc), .guards = try output.dupe(u32, guards.items), .advances = try output.dupe(u32, advances.items) };
}
