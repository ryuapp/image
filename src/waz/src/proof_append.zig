//! A private pair of cursors describes a sequence of equal reservations.
//! Establish the empty state in the caller, check the append transition,
//! then induct over the reader independently of the number of appends.
const std = @import("std");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const iterations = @import("ssa_iterations.zig");
const Layout = @import("proof_layout.zig");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;

pub const Witness = struct {
    base: u32,
    limit: u32,
    stride: u32,
    reservation: u32,
};

const Body = struct {
    code: []const Inst,
    s: SSA,
    g: Graph,

    fn get(funcs: anytype, ctx: Context, f: usize) ?Body {
        if (funcs[f].host) return null;
        const g = ctx.effects[f].graph orelse return null;
        if (!g.summarize or g.blocks[0].incoming.len != 0) return null;
        return .{ .code = funcs[f].lowered.?.code.items, .s = ctx.effects[f].ssa orelse return null, .g = g };
    }

    fn predecessor(b: Body, block: u32) ?Graph.Edge {
        var only: ?Graph.Edge = null;
        for (b.g.blocks[block].incoming) |k| {
            const edge = b.g.edges[k];
            if (!b.g.blocks[edge.from].reachable) continue;
            if (only != null) return null;
            only = edge;
        }
        return only;
    }

    fn read(b: Body, block: u32, id: u32) ?u32 {
        if (id == 0 or id > b.code.len or b.g.block_at[id - 1] != block) return null;
        const op = b.code[id - 1];
        return if (op.op == 35 and op.aux == 0) op.arg else null;
    }
};

// An initializer must assign the current base to the limit on every
// normal return. A trap never continues into the caller's scan.
fn initializes(b: Body, w: Witness) bool {
    const exit = b.predecessor(@intCast(b.g.blocks.len - 1)) orelse return false;
    const block = b.g.blocks[exit.from];
    var i = block.end;
    while (i > block.start) {
        i -= 1;
        const op = b.code[i];
        if (op.op == 16) return false;
        if (op.op != 36) continue;
        if (op.arg == w.base) return false;
        if (op.arg == w.limit) {
            const id = b.s.uses[i].x;
            if (b.read(exit.from, id) != w.base) return false;
            for (b.code[id..i]) |next| if (next.op == 16 or next.op == 36) return false;
            return true;
        }
    }
    return false;
}

// Other calls, stores, cursor changes and unknown entry states break
// the chain. Earlier invocations of the same transition preserve it.
fn seeded(funcs: anytype, ctx: Context, layout: Layout, f: usize, w: Witness) bool {
    if (ctx.old[f].external or layout.callers[f].items.len == 0) return false;
    var fuel: usize = 4096;
    for (layout.callers[f].items) |call| {
        if (call.caller == f) return false;
        const b = Body.get(funcs, ctx, call.caller) orelse return false;
        const block = b.g.blocks[b.g.block_at[call.pc]];
        var pc = call.pc;
        while (pc > block.start) {
            if (fuel == 0) return false;
            fuel -= 1;
            pc -= 1;
            const op = b.code[pc];
            switch (op.op) {
                16 => {
                    if (op.arg == f) continue;
                    if (!initializes(Body.get(funcs, ctx, op.arg) orelse return false, w)) return false;
                    break;
                },
                26, 27, 32...35, 65...196 => {},
                else => return false,
            }
        } else return false;
    }
    return true;
}

const Scan = struct {
    body: Body,
    header: u32,
    cursor: u32,
    record: Witness,

    // Transport the exact cursor along the non-equal arm. Its first
    // block must have no alternate entry. The same proof guards a
    // load and the step returning to the scan header.
    fn carried(scan: Scan, block: u32, expr: Address, advance: u32) bool {
        const b = scan.body;
        const next = scan.header + 1;
        const edge = b.predecessor(next) orelse return false;
        if (edge.from != scan.header or edge.kind != .no) return false;
        var fuel: usize = 512;
        const projected = iterations.project(b.g, b.s, b.code, next, block, expr, &fuel) orelse return false;
        const at = projected.incoming(b.code, b.s, b.g, edge) catch return false;
        return at.bias == advance and at.len == 1 and at.terms[0].id == scan.cursor and at.terms[0].scale == 1;
    }

    fn induction(scan: *Scan, a: A) !bool {
        const b = scan.body;
        var seed: ?u32 = null;
        var repeats = false;
        var fuel: usize = 512;
        for (b.g.blocks[scan.header].incoming) |k| {
            const e = b.g.edges[k];
            if (!b.g.blocks[e.from].reachable) continue;
            const arg = b.s.edgeValue(b.g, e, scan.cursor) orelse return false;
            if (e.from >= scan.header) {
                const expr = Address.init(b.code, b.s, arg, 0) catch return false;
                if (!scan.carried(e.from, expr, scan.record.stride)) return false;
                repeats = true;
            } else {
                const start = try b.s.uniqueSource(a, b.g, .{ .block = e.from, .id = arg }, &fuel) orelse return false;
                const base = b.read(start.block, start.id) orelse return false;
                if (base == scan.record.limit or (seed != null and seed.? != base)) return false;
                seed = base;
            }
        }
        scan.record.base = seed orelse return false;
        return repeats;
    }
};

fn recognize(a: A, funcs: anytype, ctx: Context, layout: Layout, replaces: []const u64, res: Report.Reservation, index: u32) !?Scan {
    const f = res.function_index;
    const b = Body.get(funcs, ctx, f) orelse return null;
    const pc = res.instruction_index;
    const check = ctx.effects[b.code[pc].arg];
    if (check.kind != .range or check.mem != res.memory or check.changes != 0 or check.rewinds != 0 or check.stores != 0) return null;
    const append = b.g.block_at[pc];
    const block = b.g.blocks[append];
    if (block.end != b.code.len) return null;
    for (block.outgoing) |e| if (e.to != b.g.blocks.len - 1) return null;
    const args = b.s.uses[pc];
    if (args.y <= block.start or args.y > pc or b.code[args.y - 1].op != 65) return null;
    const stride = b.code[args.y - 1].arg;
    if (stride == 0) return null;
    // Exiting a nested search can pass through the ends of enclosing
    // loops before reaching the reservation. Follow the actual block
    // argument across each such edge, rejecting joins and other code.
    var edge = b.predecessor(append) orelse return null;
    var cursor = b.s.edgeValue(b.g, edge, args.x) orelse return null;
    while (edge.kind == .next and edge.from < edge.to) {
        const through = b.g.blocks[edge.from];
        if (through.end != through.start + 1 or b.code[through.start].op != 11) return null;
        edge = b.predecessor(edge.from) orelse return null;
        cursor = b.s.edgeValue(b.g, edge, cursor) orelse return null;
    }
    if (edge.kind != .yes or edge.from >= edge.to) return null;
    const cond = b.s.blocks[edge.from].condition;
    if (cond == 0 or cond > b.code.len or b.code[cond - 1].op != 70 or b.g.block_at[cond - 1] != edge.from) return null;
    const compare = b.s.uses[cond - 1];
    const other = if (compare.x == cursor) compare.y else if (compare.y == cursor) compare.x else return null;
    const limit = b.read(edge.from, other) orelse return null;
    var scan = Scan{ .body = b, .header = edge.from, .cursor = cursor, .record = .{ .base = undefined, .limit = limit, .stride = stride, .reservation = index } };
    if (!try scan.induction(a)) return null;
    const w = scan.record;
    if (ctx.initial[w.base].lo != ctx.initial[w.base].hi or ctx.initial[limit].lo != ctx.initial[limit].hi) return null;
    const fields = Inference.globalBit(w.base) | Inference.globalBit(limit);
    const mask = Inference.bit(res.memory);
    var published = false;
    for (b.code, 0..) |op, i| {
        if (i == pc) continue;
        switch (op.op) {
            16 => {
                const fx = ctx.effects[op.arg];
                if ((replaces[op.arg] | fx.rewinds | fx.stores) & mask != 0 or fx.changes & fields != 0) return null;
            },
            36 => {
                if (op.arg == w.base or ctx.cursors[op.arg] & mask != 0) return null;
                if (op.arg != limit) continue;
                if (i <= pc or published) return null;
                const next = Address.init(b.code, b.s, b.s.uses[i].x, 0) catch return null;
                const expected = Address.init(b.code, b.s, args.x, stride) catch return null;
                if (!next.equal(&expected)) return null;
                published = true;
            },
            0...5, 11...15, 26, 27, 32...35, 40...53, 63, 65...196 => {},
            54...62 => if (i <= pc or b.s.uses[i].x != args.x) return null,
            else => return null,
        }
    }
    if (!published or !seeded(funcs, ctx, layout, f, w)) return null;
    return scan;
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, replaces: []const u64, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype) !void {
    if (!layout.complete) return;
    for (funcs) |d| if (d.host) return;
    candidates: for (r.reservation_sources, 0..) |res, index| {
        if (res.kind != .reserve) continue;
        const scan = try recognize(a, funcs, ctx, layout, replaces, res, @intCast(index)) orelse continue;
        const f = res.function_index;
        const b = scan.body;
        for (r.sites.items[starts[f]..starts[f + 1]]) |site| {
            if (site.write and (site.memory != res.memory or @as(u64, site.offset) + site.width_max > scan.record.stride))
                continue :candidates;
        }
        for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.write or site.live_allocation or site.imported_memory or site.memory != res.memory or site.status == .unproven) continue;
            if (addresses[i] == std.math.maxInt(u32) or @as(u64, site.offset) + site.width_max > scan.record.stride) continue;
            const expr = Address.init(b.code, b.s, addresses[i] - frames[f].base, 0) catch continue;
            if (!scan.carried(b.g.block_at[pcs[i]], expr, 0)) continue;
            site.appended_record = scan.record;
            site.live_allocation = true;
        }
    }
}
