//! Typed byte offsets into dynamically placed storage. Offsets carry no
//! allocation authority. Recover a must-reaching reservation of the current
//! base on every path before accepting any member of a view.
const std = @import("std");
const report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const inference = @import("inference.zig");
const Context = inference.Context;
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;

const Address = struct { anchor: u32, offset: u32, read: usize };

fn readBase(code: []const Inst, id: u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const op = code[id - 1];
    return if (op.op == 35 and op.aux == 0) op.arg else null;
}

// The helper must be a pure projection with exactly one argument and no
// branches. Decode the SSA operands instead of matching a spelling in WAT.
fn address(funcs: anytype, ctx: Context, f: usize, id: u32) ?Address {
    const code = funcs[f].lowered.?.code.items;
    if (id == 0 or id > code.len) return null;
    const op = code[id - 1];
    const u = ctx.effects[f].ssa.?.uses[id - 1];
    if (op.op == 106) {
        for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, offset| {
            if (readBase(code, base)) |anchor| return .{ .anchor = anchor, .offset = offset, .read = base - 1 };
        }
    }
    if (op.op != 16 or u.args.len != 1 or op.give != 1) return null;
    const body = (funcs[op.arg].lowered orelse return null).code.items;
    if (body.len != 3 or body[2].op != 106) return null;
    for ([_]u32{ 1, 2 }, [_]u32{ 2, 1 }) |base, arg| {
        if (body[arg - 1].op != 32 or body[arg - 1].arg != 0) continue;
        if (readBase(body, base)) |anchor| return .{ .anchor = anchor, .offset = u.args[0], .read = id - 1 };
    }
    return null;
}

fn kills(op: Inst, anchor: u32, memory: u32, ctx: Context) bool {
    return switch (op.op) {
        36 => op.arg == anchor or ctx.cursors[op.arg] & inference.bit(memory) != 0,
        16 => ctx.effects[op.arg].changes & inference.globalBit(anchor) != 0 or
            ctx.effects[op.arg].rewinds & inference.bit(memory) != 0,
        else => false,
    };
}

// An unsigned sum is at least its base exactly when that addition
// did not carry. Use the actual edge operand, including stack phis.
// A fresh read of the same global is comparable only if it survives
// to this edge. The backward reservation walk checks the other side
// from the projection to the reservation.
fn orderedSum(code: []const Inst, ctx: Context, f: usize, edge: @import("flow_ir.zig").Edge, value: u32, anchor: u32, memory: u32) bool {
    if (value == 0 or (edge.kind != .yes and edge.kind != .no)) return false;
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const block = fx.graph.?.blocks[edge.from];
    const cond = s.blocks[edge.from].condition;
    if (cond <= block.start or cond > block.end) return false;
    const ascending = switch (code[cond - 1].op) {
        73, 77 => edge.kind == .yes, // lt_u, le_u
        75, 79 => edge.kind == .no, // gt_u, ge_u
        else => return false,
    };
    const pair = s.uses[cond - 1];
    const base = if (ascending) pair.x else pair.y;
    const end = if (ascending) pair.y else pair.x;
    if (value != end or base <= block.start or base >= cond or readBase(code, base) != anchor) return false;
    for (code[base..block.end]) |op| if (kills(op, anchor, memory, ctx)) return false;
    return true;
}

const Range = report.AnchorRange;

fn bounds(code: []const Inst, ctx: Context, f: usize, id: u32) ?Range {
    if (id == 0) return null;
    if (id <= code.len and code[id - 1].op == 65) {
        const n = code[id - 1].arg;
        return .{ .low = n, .high = n };
    }
    const facts = (ctx.relative orelse return null)[f];
    if (id >= facts.len or facts[id].low > facts[id].high) return null;
    return .{ .low = facts[id].low, .high = facts[id].high };
}

const Owner = struct { f: usize, pc: usize };

// Keep the SSA definition of the complete address, independently of
// the reservation that owns the bytes and the origin of its offset.
pub const Projection = @import("proof_return_flow.zig").Value;
const Projections = std.array_hash_map.Auto(Projection, void);
const Reservation = struct {
    origin: Owner,
    bytes: u32,
    ceiling: u32,

    // Trace the checked endpoint through SSA edges. A reservation of
    // [base + offset, base + offset + n) guarantees memory through the
    // projected endpoint even when n is zero. Do not count the suffix.
    // A direct range check also proves that base + n cannot wrap.
    fn match(a: A, funcs: anytype, ctx: Context, f: usize, pc: usize, anchor: u32, memory: u32) !?Reservation {
        const code = funcs[f].lowered.?.code.items;
        const fx = ctx.effects[f];
        const action = ctx.effects[code[pc].arg];
        const args = fx.ssa.?.uses[pc].args;
        if (action.mem != memory) return null;
        const range = (action.kind == .range or action.kind == .extend) and args.len == 2;
        if (!range and !(action.kind == .reserve and args.len == 1)) return null;
        const cfg = fx.graph.?;
        const s = fx.ssa.?;
        const Trace = struct { block: u32, end: usize, id: u32, ordered: bool = false };
        var paths: std.array_hash_map.Auto(Trace, void) = .empty;
        defer paths.deinit(a);
        try paths.put(a, .{ .block = cfg.block_at[pc], .end = pc, .id = args[0] }, {});
        var min: u32 = std.math.maxInt(u32);
        var max: u32 = 0;
        var found = false;
        var i: usize = 0;
        while (i < paths.count()) : (i += 1) {
            if (paths.count() > 1024) return null;
            const p = paths.keys()[i];
            const block = cfg.blocks[p.block];
            if (p.id == 0 or p.id >= s.size) return null;
            if (p.id >= s.phi_start) {
                const slot = std.math.sub(u32, p.id, s.blocks[p.block].first) catch return null;
                if (p.block == 0 or slot >= s.locals + block.height) return null;
                for (code[block.start..p.end]) |op| if (kills(op, anchor, memory, ctx)) return null;
                var seen = false;
                for (block.incoming) |k| {
                    const edge = cfg.edges[k];
                    const from = cfg.blocks[edge.from];
                    if (!from.reachable) continue;
                    const arg = s.argument(cfg, edge, slot);
                    try paths.put(a, .{
                        .block = edge.from,
                        .end = from.end,
                        .id = arg,
                        .ordered = p.ordered or orderedSum(code, ctx, f, edge, arg, anchor, memory),
                    }, {});
                    seen = true;
                }
                if (!seen) return null;
                continue;
            }
            var read: usize = undefined;
            if (range and readBase(code, p.id) == anchor) {
                read = p.id - 1;
                const size = bounds(code, ctx, f, args[1]) orelse return null;
                min = @min(min, size.low);
            } else {
                const ptr = address(funcs, ctx, f, p.id) orelse return null;
                if (ptr.anchor != anchor) return null;
                read = ptr.read;
                const size = bounds(code, ctx, f, ptr.offset) orelse return null;
                min = @min(min, size.low);
                // Require an upper bound at the publisher only on
                // incoming paths that lack their own no-carry check.
                if (!p.ordered) max = @max(max, size.high);
            }
            if (read < block.start or read >= p.end) return null;
            for (code[read..p.end]) |op| if (kills(op, anchor, memory, ctx)) return null;
            found = true;
        }
        if (!found or min == 0) return null;
        return .{ .origin = .{ .f = f, .pc = pc }, .bytes = min, .ceiling = std.math.maxInt(u32) - max };
    }

    // A deferred reservation has two normal paths. The branch entering the
    // grow helper must check this same anchor in this memory. On its sibling
    // recover the lower bound on available bytes from the SSA comparison.
    // That comparison is over i32, so carry its no-wrap obligation back to
    // the publisher. The capacity test alone does not create an owner.
    fn covered(a: A, funcs: anytype, ctx: Context, f: usize, edge: @import("flow_ir.zig").Edge, anchor: u32, memory: u32) !?Reservation {
        if (edge.kind != .no and edge.kind != .yes) return null;
        const fx = ctx.effects[f];
        const cfg = fx.graph.?;
        const s = fx.ssa.?;
        const code = funcs[f].lowered.?.code.items;
        const branch = cfg.blocks[edge.from];
        const condition = s.blocks[edge.from].condition;
        if (condition == 0 or condition > code.len or branch.outgoing.len != 2) return null;
        const cmp = code[condition - 1].op;
        const operands = s.uses[condition - 1];
        // end > capacity (false), end <= capacity (true), or reversed operands.
        const left = cmp == (if (edge.kind == .no) @as(u16, 75) else 77);
        if (!left and cmp != (if (edge.kind == .no) @as(u16, 73) else 79)) return null;
        const limit = if (left) operands.y else operands.x;
        const end = if (left) operands.x else operands.y;
        if (limit == 0 or limit > code.len or code[limit - 1].op != 116) return null;
        const sh = s.uses[limit - 1];
        if (sh.x == 0 or sh.x > code.len or code[sh.x - 1].op != 63 or code[sh.x - 1].arg != memory) return null;
        const bits = bounds(code, ctx, f, sh.y) orelse return null;
        if (bits.low != bits.high or bits.high != @ctz(@import("proof_ir.zig").page_bytes)) return null;
        const ptr = address(funcs, ctx, f, end) orelse return null;
        if (ptr.anchor != anchor or ptr.read < branch.start or ptr.read >= branch.end) return null;
        for (code[ptr.read..branch.end]) |op| if (kills(op, anchor, memory, ctx)) return null;
        const extent = bounds(code, ctx, f, ptr.offset) orelse return null;
        if (extent.low == 0) return null;
        const other = branch.outgoing[@intFromBool(branch.outgoing[0].kind == edge.kind)];
        if (other.kind == edge.kind or other.to == edge.to) return null;
        const slow = cfg.blocks[other.to];
        if (slow.incoming.len != 1 or slow.outgoing.len != 1 or slow.outgoing[0].to != edge.to) return null;
        for (slow.start..slow.end) |pc| {
            const op = code[pc];
            if (kills(op, anchor, memory, ctx)) return null;
            if (op.op != 16) continue;
            const check = try match(a, funcs, ctx, f, pc, anchor, memory) orelse continue;
            return .{ .origin = check.origin, .bytes = @min(check.bytes, extent.low), .ceiling = std.math.maxInt(u32) - extent.high };
        }
        return null;
    }
};

// First demand a reservation, then demand the publication of its base.
// Pending reservations travel with individual paths, including through
// calls. A reset in either half ends that path without a proof.
const Point = struct { f: usize, block: u32, end: usize, low: u32 = 0, high: u32 = std.math.maxInt(u32), pending: ?Reservation = null, caller: ?@import("proof_scalar_slice.zig").Call = null };

const Placement = struct {
    capacity: u32 = std.math.maxInt(u32),
    bases: Range = .{ .low = std.math.maxInt(u32), .high = 0 },
};

fn reaching(a: A, funcs: anytype, ctx: Context, layout: Layout, start: Point, anchor: u32, memory: u32, owners: *std.ArrayList(Owner)) !?Placement {
    var work: std.array_hash_map.Auto(Point, void) = .empty;
    defer work.deinit(a);
    try work.put(a, start, {});
    owners.clearRetainingCapacity();
    var placement = Placement{};
    var i: usize = 0;
    next: while (i < work.count()) : (i += 1) {
        if (work.count() > 4096) return null;
        const p = work.keys()[i];
        const fx = ctx.effects[p.f];
        const cfg = fx.graph.?;
        const block = cfg.blocks[p.block];
        const code = funcs[p.f].lowered.?.code.items;
        var low = p.low;
        var high = p.high;
        var pending = p.pending;
        var j = p.end;
        while (j > block.start) {
            j -= 1;
            const op = code[j];
            // Carry the bounds of the observed value, including constraints
            // on the way to a callee. An initializer need not reach this use.
            if (readBase(code, @intCast(j + 1)) == anchor or (op.op == 36 and op.arg == anchor)) {
                if (ctx.relative) |facts| {
                    const value = facts[p.f][j + 1];
                    low = @max(low, value.global_low);
                    high = @min(high, value.global_high);
                }
            }
            if (op.op == 36 and op.arg == anchor) {
                const reservation = pending orelse return null;
                high = @min(high, ctx.globals[anchor].hi);
                low = @max(low, ctx.globals[anchor].lo);
                if (bounds(code, ctx, p.f, fx.ssa.?.uses[j].x)) |value| {
                    low = @max(low, value.low);
                    high = @min(high, value.high);
                }
                if (high > reservation.ceiling or low > high) return null;
                // Intersect within a path, then union across every publication.
                // One reservation instruction can receive many different bases.
                placement.bases.low = @min(placement.bases.low, low);
                placement.bases.high = @max(placement.bases.high, high);
                placement.capacity = @min(placement.capacity, reservation.bytes);
                for (owners.items) |old| {
                    if (std.meta.eql(old, reservation.origin)) break;
                } else try owners.append(a, reservation.origin);
                continue :next;
            }
            // A callee before the reservation can replace the base. Cover
            // every possible replacement as well as the unmodified path.
            // After the reservation even a possible rebind invalidates it.
            if (pending != null and op.op == 16 and ctx.effects[op.arg].changes & inference.globalBit(anchor) != 0) {
                if (ctx.effects[op.arg].rewinds & inference.bit(memory) != 0) return null;
                const hi = @min(high, ctx.globals[anchor].hi);
                const lo = @max(low, ctx.globals[anchor].lo);
                if (hi > pending.?.ceiling or hi < lo) return null;
                placement.bases.low = @min(placement.bases.low, lo);
                placement.bases.high = @max(placement.bases.high, hi);
                continue;
            }
            if (kills(op, anchor, memory, ctx)) return null;
            if (pending == null and op.op == 16) pending = try Reservation.match(a, funcs, ctx, p.f, j, anchor, memory);
        }
        var seen = false;
        if (p.block == 0) {
            if (ctx.old[p.f].external or !layout.complete) return null;
            for (layout.callers[p.f].items) |call| {
                if (p.caller) |frame| {
                    if (frame.caller != call.caller or frame.pc != call.pc) continue;
                }
                const caller = ctx.effects[call.caller].graph.?;
                const parent = if (p.caller) |frame| frame.parent else null;
                try work.put(a, .{ .f = call.caller, .block = caller.block_at[call.pc], .end = call.pc, .low = low, .high = high, .pending = pending, .caller = if (parent) |up| up.* else null }, {});
                seen = true;
            }
        }
        for (block.incoming) |k| {
            const from = cfg.edges[k].from;
            if (!cfg.blocks[from].reachable) continue;
            const incoming = pending orelse try Reservation.covered(a, funcs, ctx, p.f, cfg.edges[k], anchor, memory);
            try work.put(a, .{ .f = p.f, .block = from, .end = cfg.blocks[from].end, .low = low, .high = high, .pending = incoming, .caller = p.caller }, {});
            seen = true;
        }
        if (!seen) return null;
    }
    return if (owners.items.len > 0) placement else null;
}

// Recover a flexible member followed by one or more dynamically sized
// slots. The request at the projected endpoint owns only the trailing
// span. The preceding slots cannot borrow its capacity.
pub fn suffixView(a: A, funcs: anytype, ctx: Context, layout: Layout, views: []const report.RelativeView, f: usize, pc: usize, use: usize, memory: u32) !?u32 {
    const fx = ctx.effects[f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const code = funcs[f].lowered.?.code.items;
    // Follow the checked pointer through joins, never through an older
    // iteration or by matching its numeric interval.
    const Root = struct { block: u32, id: u32 };
    var work: std.array_hash_map.Auto(Root, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = cfg.block_at[pc], .id = s.uses[pc].x }, {});
    var result: ?u32 = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (work.count() > 128) return null;
        const p = work.keys()[i];
        if (p.id == 0 or p.id >= s.size) return null;
        if (p.id >= s.phi_start) {
            const slot = std.math.sub(u32, p.id, s.blocks[p.block].first) catch return null;
            if (p.block == 0 or slot >= s.locals + cfg.blocks[p.block].height) return null;
            var reached = false;
            for (cfg.blocks[p.block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                if (edge.from >= p.block) return null;
                try work.put(a, .{ .block = edge.from, .id = s.argument(cfg, edge, slot) }, {});
                reached = true;
            }
            if (!reached) return null;
            continue;
        }
        const ptr = address(funcs, ctx, f, p.id) orelse return null;
        var off = ptr.offset;
        var high: u64 = 0;
        // The unsigned upper bound of each term is checked before
        // combining the displacements, independent of i32 wraparound.
        while (off != 0 and off <= code.len and code[off - 1].op == 106) {
            const sum = s.uses[off - 1];
            const size = bounds(code, ctx, f, sum.y) orelse return null;
            high += size.high;
            if (high > std.math.maxInt(u32) or sum.x >= off) return null;
            off = sum.x;
        }
        if (off == 0 or off > code.len or code[off - 1].op != 65) return null;
        const id = code[off - 1].relative orelse return null;
        const v = views[id];
        if (!v.flexible or v.anchor != ptr.anchor or v.offset != code[off - 1].arg or high + v.offset > std.math.maxInt(u32)) return null;
        if (result != null and result.? != id) return null;
        result = id;
    }
    const id = result orelse return null;
    var owners: std.ArrayList(Owner) = .empty;
    defer owners.deinit(a);
    const reached = try reaching(a, funcs, ctx, layout, .{ .f = f, .block = cfg.block_at[use], .end = use }, views[id].anchor, memory, &owners) orelse return null;
    if (reached.capacity < views[id].offset or owners.items.len != 1 or owners.items[0].f != f or owners.items[0].pc != pc) return null;
    return id;
}

const Phase = @import("proof_residues.zig").Phase;
const Spans = struct {
    items: std.ArrayList(report.RelativeSpan) = .empty,

    fn cover(self: *Spans, a: A, view: u32, start: u32, end: u32, phase: Phase) !void {
        for (self.items.items) |*span| {
            if (span.view != view) continue;
            span.start = @min(span.start, start);
            span.end = @max(span.end, end);
            span.phase = span.phase.join(phase);
            return;
        }
        try self.items.append(a, .{ .view = view, .start = start, .end = end, .phase = phase });
    }
};

const Cursor = @import("proof_cursor.zig");
const Need = Cursor.Need;
const Family = @import("proof_invocations.zig");

// A base saved in a local can cross a join before a typed offset is
// added. Follow only copies. Require every reaching read to agree, and
// keep the entire interval from each read to the use for the kill check.
fn copiedBase(q: *Cursor, funcs: anytype, ctx: Context, n: Need, base: u32, anchors: []const bool) !?u32 {
    const fx = ctx.effects[n.f];
    const s = fx.ssa orelse return null;
    const cfg = fx.graph.?;
    const code = funcs[n.f].lowered.?.code.items;
    if (base < s.phi_start and (base == 0 or base > code.len or code[base - 1].op != 27)) return null;
    const saved = q.spans.items.len;
    var complete = false;
    defer if (!complete) q.spans.shrinkRetainingCapacity(saved);
    var work: std.array_hash_map.Auto(Need, void) = .empty;
    defer work.deinit(q.a);
    try work.put(q.a, n.at(base), {});
    var result: ?u32 = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (work.count() > 256) return null;
        const p = work.keys()[i];
        if (p.id == 0 or p.id >= s.size) return null;
        if (p.id < s.phi_start) {
            if (p.id > code.len) return null;
            if (code[p.id - 1].op == 27) {
                const u = s.uses[p.id - 1];
                try work.put(q.a, p.at(u.x), {});
                try work.put(q.a, p.at(u.y), {});
                continue;
            }
            const g = readBase(code, p.id) orelse return null;
            if (!anchors[g] or (result != null and result.? != g)) return null;
            if (!try q.segment(ctx, p, p.id - 1)) return null;
            result = g;
            continue;
        }
        const block = cfg.blocks[p.block];
        if (p.block == 0 or !try q.segment(ctx, p, block.start)) return null;
        const slot = std.math.sub(u32, p.id, s.blocks[p.block].first) catch return null;
        if (slot >= s.locals + block.height) return null;
        var reached = false;
        for (block.incoming) |k| {
            const edge = cfg.edges[k];
            const pred = cfg.blocks[edge.from];
            if (!pred.reachable) continue;
            var next = p.at(s.argument(cfg, edge, slot));
            next.block = edge.from;
            next.until = pred.end;
            try work.put(q.a, next, {});
            reached = true;
        }
        if (!reached) return null;
    }
    complete = result != null;
    return result;
}

// Check only the paths from each projection to the actual use. Writes
// before the projection cannot invalidate it. All paths must still reach
// a reservation of that same base, independently checked by reaching().
fn project(abs: *Cursor, offsets: *Cursor, funcs: anytype, ctx: Context, layout: Layout, start: Need, pc: usize, memory: u32, anchors: []const bool, member: ?report.RelativeView, index: ?u32, spans: *Spans, roots: *Projections) !?u32 {
    abs.reset();
    offsets.reset();
    var use = start;
    use.until = pc;
    try abs.push(use);
    var anchor: ?u32 = null;
    while (abs.next()) |n| {
        if (abs.seen.count() > 1024 or n.id == 0) return null;
        const s = ctx.effects[n.f].ssa orelse return null;
        if (n.id >= s.size) return null;
        const code = funcs[n.f].lowered.?.code.items;
        // A typed memarg supplies the array displacement itself. Prove
        // the operand relative to its actual anchor, never by comparing
        // absolute addresses. The end includes the non-wrapping memarg.
        if (member) |v| {
            if (!v.flexible and try @import("proof_bracket.zig").enqueue(abs, ctx, code, n)) continue;
            if (readBase(code, n.id) == v.anchor) {
                try roots.put(abs.a, .{ .function = @intCast(n.f), .id = n.id }, {});
                const demand = n.resolved() orelse return null;
                if (demand.end > @as(u64, v.offset) + v.bytes) return null;
                if (!try abs.segment(ctx, n, n.id - 1)) return null;
                if (demand.start) |begin| try spans.cover(abs.a, index.?, begin, demand.end, demand.phase);
                anchor = v.anchor;
                continue;
            }
        }
        const projection = address(funcs, ctx, n.f, n.id) orelse blk: {
            if (n.id > code.len or code[n.id - 1].op != 106) break :blk null;
            const u = s.uses[n.id - 1];
            for ([_]u32{ u.x, u.y }, [_]u32{ u.y, u.x }) |base, offset| {
                const g = try copiedBase(abs, funcs, ctx, n, base, anchors) orelse continue;
                break :blk Address{ .anchor = g, .offset = offset, .read = n.id - 1 };
            }
            break :blk null;
        };
        if (projection) |ptr| {
            try roots.put(abs.a, .{ .function = @intCast(n.f), .id = n.id }, {});
            if (!anchors[ptr.anchor]) return null;
            if (anchor != null and ptr.anchor != anchor.?) return null;
            anchor = ptr.anchor;
            if (!try abs.segment(ctx, n, ptr.read)) return null;
            if (member) |v| {
                if (ptr.anchor != v.anchor) return null;
                const delta = bounds(code, ctx, n.f, ptr.offset) orelse return null;
                const phase = if (delta.low == delta.high)
                    Phase.fixed(delta.low)
                else
                    Phase.of(code, s, ctx.effects[n.f].residues, ptr.offset);
                const indexed = n.shifted(delta.low, delta.high, phase, false) orelse return null;
                const demand = indexed.resolved() orelse return null;
                if (demand.end > @as(u64, v.offset) + v.bytes) return null;
                if (demand.start) |begin| try spans.cover(abs.a, index.?, begin, demand.end, demand.phase);
                continue;
            }
            var offset = n.at(ptr.offset);
            offset.until = null;
            try offsets.push(offset);
            continue;
        }
        if (s.definition(code, n.id)) |producer| {
            const call = code[producer.pc];
            if (call.op == 16) {
                const callee = ctx.effects[call.arg];
                if (callee.changes != 0 or callee.rewinds != 0) return null;
            }
        }
        if (!try abs.forward(funcs, ctx, layout, n)) return null;
    }
    const base = anchor orelse return null;
    for (abs.spans.items) |interval| {
        const code = funcs[interval.f].lowered.?.code.items;
        for (code[interval.start..interval.end]) |op| if (kills(op, base, memory, ctx)) return null;
    }
    return base;
}

// Offsets are integers until projected. Follow arguments and joins, and
// require the full remaining demand to fit each incoming view.
fn resolve(q: *Cursor, funcs: anytype, ctx: Context, layout: Layout, views: []const report.RelativeView, anchor: u32, placement: Placement, found: *std.ArrayList(u32), spans: *Spans) !bool {
    var anchored = false;
    while (q.next()) |n| {
        if (q.seen.count() > 1024 or n.id == 0) return false;
        const s = ctx.effects[n.f].ssa orelse return false;
        if (n.id >= s.size) return false;
        const code = funcs[n.f].lowered.?.code.items;
        if (n.id <= code.len and code[n.id - 1].op == 65) {
            const op = code[n.id - 1];
            const index = op.relative orelse return false;
            const demand = n.resolved() orelse return false;
            const view = views[index];
            if (view.anchor != anchor or op.arg < view.offset or @as(u64, view.offset) + view.bytes > placement.capacity) return false;
            if (view.flexible) {
                // The unsigned displacement must stay above the typed
                // prefix. A separate proof must bind its upper limit.
                if (@as(u64, placement.bases.high) + op.arg + demand.end > std.math.maxInt(u32)) return false;
            } else if (@as(u64, op.arg - view.offset) + demand.end > view.bytes) return false;
            if (std.mem.indexOfScalar(u32, found.items, index) == null) try found.append(q.a, index);
            if (demand.start) |begin| try spans.cover(q.a, index, op.arg + begin, op.arg + demand.end, demand.phase.add(Phase.fixed(op.arg)));
            anchored = true;
            continue;
        }
        if (!try q.forward(funcs, ctx, layout, n)) return false;
    }
    return anchored;
}

// A flexible member's displacement is also the size of its fixed
// prefix. Only the original SSA length operand carries that identity.
// This identifies a candidate type, never a placement or a lifetime.
fn transferPrefix(code: []const Inst, ctx: Context, f: usize, pc: usize, views: []const report.RelativeView) ?u32 {
    if (!Family.isTransfer(code[pc].op)) return null;
    const s = ctx.effects[f].ssa orelse return null;
    const length = s.uses[pc].z;
    if (length == 0 or length > code.len) return null;
    const op = code[length - 1];
    if (op.op != 65) return null;
    const tail = views[op.relative orelse return null];
    if (!tail.flexible or op.arg != tail.offset) return null;
    return tail.prefix;
}

// Substitute both endpoints on the same edge, retaining the pointer
// lifetime up to the original instruction. Never combine facts from
// separately selected layouts or from different publications of a base.
fn transferViews(q: *Cursor, funcs: anytype, ctx: Context, n: Need, pc: usize, memory: u32, anchors: []const bool, views: []const report.RelativeView, found: *std.ArrayList(u32), spans: *Spans) !?u32 {
    const Interval = @import("proof_endpoint.zig").Interval;
    const fx = ctx.effects[n.f];
    const cfg = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const code = funcs[n.f].lowered.?.code.items;
    var work: std.array_hash_map.Auto(Interval, void) = .empty;
    defer work.deinit(q.a);
    try work.put(q.a, Interval.init(code, s, n.block, pc, n.id) orelse return null, {});
    q.reset();
    var anchor: ?u32 = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (work.count() > 256) return null;
        const span = work.keys()[i];
        var arms: [2]Interval = undefined;
        const count = span.split(code, s, &arms) orelse return null;
        if (count != 0) {
            for (arms[0..count]) |arm| try work.put(q.a, arm, {});
            continue;
        }
        var point = n;
        point.block = span.block;
        point.until = span.until;
        if (span.views[0] != null and span.views[1] != null) {
            const id = span.prefix(views) orelse return null;
            const base = views[id].anchor;
            if (anchor != null and anchor.? != base) return null;
            for (span.forms) |form| {
                if (form.len != 1 or form.terms[0].scale != 1) return null;
                const root = form.terms[0].id;
                if (readBase(code, root)) |g| {
                    if (g != base or !try q.segment(ctx, point, root - 1)) return null;
                } else if (try copiedBase(q, funcs, ctx, point, root, anchors) != base) return null;
            }
            try spans.cover(q.a, id, span.forms[0].bias, span.forms[1].bias, Phase.fixed(span.forms[0].bias));
            anchor = base;
            if (std.mem.indexOfScalar(u32, found.items, id) == null) try found.append(q.a, id);
            continue;
        }
        const block = cfg.blocks[point.block];
        if (point.block == 0 or !try q.segment(ctx, point, block.start)) return null;
        var reached = false;
        for (block.incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            if (edge.from >= point.block) return null;
            try work.put(q.a, span.incoming(code, s, cfg, edge) orelse return null, {});
            reached = true;
        }
        if (!reached) return null;
    }
    const base = anchor orelse return null;
    for (q.spans.items) |interval| {
        for (code[interval.start..interval.end]) |op| if (kills(op, base, memory, ctx)) return null;
    }
    return base;
}

const Evidence = struct {
    roots: Projections = .empty,
    owners: std.ArrayList(Owner) = .empty,
    views: std.ArrayList(u32) = .empty,
    anchor: ?u32 = null,
    bases: Range = .{ .low = std.math.maxInt(u32), .high = 0 },
    local_views: std.ArrayList(u32) = .empty,
    witnesses: std.ArrayList(Witness) = .empty,
    spans: Spans = .{},

    replacements: []const u64 = &.{},
    guard: ?u32 = null,
    const Witness = struct { owner: Owner, view: u32 };

    fn reset(ev: *Evidence) void {
        ev.guard = null;
        ev.anchor = null;
        ev.bases = .{ .low = std.math.maxInt(u32), .high = 0 };
        ev.witnesses.clearRetainingCapacity();
        ev.roots.clearRetainingCapacity();
        ev.spans.items.clearRetainingCapacity();
        ev.views.clearRetainingCapacity();
    }

    fn trace(ev: *Evidence, abs: *Cursor, offsets: *Cursor, funcs: anytype, layout: Layout, views: []const report.RelativeView, n: Need, pc: usize, memory: u32, anchors: []const bool, ctx: Context, scoped: Context) !bool {
        abs.replay.ctx = scoped;
        offsets.replay.ctx = scoped;
        const code = funcs[n.f].lowered.?.code.items;
        const ins = code[pc];
        const index = ins.relative orelse transferPrefix(code, scoped, n.f, pc, views);
        const member = if (index) |id| views[id] else null;
        if (member) |v| if (ins.aux < v.offset) return false;
        const base = try project(abs, offsets, funcs, scoped, layout, n, pc, memory, anchors, member, index, &ev.spans, &ev.roots) orelse return false;
        if (ev.anchor) |previous| if (base != previous) return false;
        // Follow the exact call chain which supplied the offset. When the
        // binding ends, all earlier incoming calls must again be covered.
        // Use the global facts for placement, including all lifetime kills.
        const point = Point{ .f = n.f, .block = n.block, .end = pc, .caller = n.caller };
        const placement = try reaching(abs.a, funcs, ctx, layout, point, base, memory, &ev.owners) orelse return false;
        ev.local_views.clearRetainingCapacity();
        if (member) |v| {
            if (base != v.anchor or @as(u64, v.offset) + v.bytes > placement.capacity) return false;
            try ev.local_views.append(abs.a, index.?);
        } else {
            if (!try resolve(offsets, funcs, scoped, layout, views, base, placement, &ev.local_views, &ev.spans)) return false;
            for (ev.local_views.items) |id| if (views[id].flexible) {
                // A guard only covers the current binding. A failed
                // dynamic alternative invalidates the entire family.
                if (n.end == 0 or ev.owners.items.len != 1 or Family.isTransfer(ins.op)) return false;
                const owner = ev.owners.items[0];
                const witness = try @import("proof_checked_loop.zig").prove(abs.a, funcs, scoped, layout, ev.replacements, n, pc, memory, owner.f, owner.pc) orelse return false;
                if (ev.guard != null and ev.guard.? != witness) return false;
                ev.guard = witness;
                break;
            };
        }

        return ev.record(abs.a, base, placement);
    }

    fn transfer(ev: *Evidence, abs: *Cursor, funcs: anytype, ctx: Context, layout: Layout, views: []const report.RelativeView, n: Need, pc: usize, memory: u32, anchors: []const bool) !bool {
        ev.local_views.clearRetainingCapacity();
        const base = try transferViews(abs, funcs, ctx, n, pc, memory, anchors, views, &ev.local_views, &ev.spans) orelse return false;
        const point = Point{ .f = n.f, .block = n.block, .end = pc };
        const placement = try reaching(abs.a, funcs, ctx, layout, point, base, memory, &ev.owners) orelse return false;
        for (ev.local_views.items) |id| {
            const bytes = views[id].bytes;
            if (bytes > placement.capacity or bytes > std.math.maxInt(u32) - placement.bases.high) return false;
        }
        return ev.record(abs.a, base, placement);
    }

    fn record(ev: *Evidence, a: A, base: u32, placement: Placement) !bool {
        // Record only pairs witnessed together. Crossing a union of all
        // owners with all views would assign long arrays to short frames.
        ev.anchor = base;
        ev.bases.low = @min(ev.bases.low, placement.bases.low);
        ev.bases.high = @max(ev.bases.high, placement.bases.high);
        for (ev.local_views.items) |view| {
            if (std.mem.indexOfScalar(u32, ev.views.items, view) == null) try ev.views.append(a, view);
            for (ev.owners.items) |owner| {
                const pair = Witness{ .owner = owner, .view = view };
                for (ev.witnesses.items) |old| {
                    if (std.meta.eql(old, pair)) break;
                } else try ev.witnesses.append(a, pair);
            }
        }
        return true;
    }
};

// While constructing a frame the local can precede its publication.
// The later store identifies the type only. All size and lifetime facts
// must already hold at the initializer, even if the store never executes.
fn initializingPrefix(a: A, ev: *Evidence, code: []const Inst, ctx: Context, views: []const report.RelativeView, n: Need, pc: usize, memory: u32) !bool {
    const misc = @import("opcode.zig").misc;
    if (code[pc].op != misc + 11 and code[pc].op != misc + 8) return false;
    const id = transferPrefix(code, ctx, n.f, pc, views) orelse return false;
    const prefix = views[id];
    if (prefix.offset != 0 or prefix.bytes == 0 or prefix.bytes != n.end) return false;
    const fx = ctx.effects[n.f];
    const s = fx.ssa.?;
    const block = fx.graph.?.blocks[n.block];
    const init = s.uses[pc];
    if (init.x != n.id) return false;
    const bases = bounds(code, ctx, n.f, init.x) orelse return false;
    if (bases.high > std.math.maxInt(u32) - prefix.bytes) return false;
    const mask = inference.bit(memory);
    for (pc + 1..block.end) |j| {
        const op = code[j];
        if (op.op == 36 and op.arg == prefix.anchor) {
            if (s.uses[j].x != init.x) return false;
            break;
        }
        if (kills(op, prefix.anchor, memory, ctx) or (op.op == 16 and ev.replacements[op.arg] & mask != 0)) return false;
    } else return false;
    var j = pc;
    while (j > block.start) {
        j -= 1;
        const op = code[j];
        if (kills(op, prefix.anchor, memory, ctx)) return false;
        if (op.op != 16) continue;
        const effect = ctx.effects[op.arg];
        if (effect.mem != memory or (effect.kind != .range and effect.kind != .extend)) {
            if (ev.replacements[op.arg] & mask != 0) return false;
            continue;
        }
        if (effect.changes != 0 or effect.rewinds != 0) return false;
        const end = s.uses[j].x;
        if (end <= block.start or end > j or code[end - 1].op != 106) return false;
        const sum = s.uses[end - 1];
        const delta = if (sum.x == init.x) sum.y else if (sum.y == init.x) sum.x else return false;
        if (delta == 0 or delta > end - 1) return false;
        const k = code[delta - 1];
        if (k.op != 65 or k.relative != code[init.z - 1].relative or k.arg != prefix.bytes) return false;
        ev.reset();
        try ev.views.append(a, id);
        try ev.witnesses.append(a, .{ .owner = .{ .f = n.f, .pc = j }, .view = id });
        ev.anchor = prefix.anchor;
        ev.bases = bases;
        return true;
    }
    return false;
}

// Both operands are consumed by one instruction. The base reaches each
// operand unchanged through to that instruction. Separate sites could
// refer to different generations of the same global, so never reuse this
// argument to classify them.
fn separateCopy(views: []const report.RelativeView, dst: report.Site, src: report.Site) bool {
    if (dst.relative_extents.len == 0 or src.relative_extents.len == 0 or dst.memory != src.memory) return false;
    for (dst.relative_extents) |i| for (src.relative_extents) |j| {
        const x = views[i];
        const y = views[j];
        const left = report.RelativeSpan.extent(i, x, dst.relative_spans);
        const right = report.RelativeSpan.extent(j, y, src.relative_spans);
        if (x.anchor != y.anchor) return false;
        if (!@import("proof_safety.zig").separateSpans(left, right, dst.width_max, src.width_max)) return false;
    };
    return true;
}

pub fn analyze(a: A, r: *report.Report, funcs: anytype, cache: *Family.Cache, ctx: Context, layout: Layout, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype, projections: [][]const Projection) !void {
    if (r.relative_views.len == 0 or !layout.complete) return;
    var sources: std.ArrayList(report.Source) = .empty;
    try sources.appendSlice(a, r.allocation_sources);
    const replacements = try a.alloc(u64, funcs.len);
    @memset(replacements, 0);
    try @import("proof_flex.zig").propagateReplacements(a, ctx, layout, replacements);
    var evidence = Evidence{ .replacements = replacements };
    var origins: std.ArrayList(u32) = .empty;
    const anchors = try a.alloc(bool, ctx.globals.len);
    @memset(anchors, false);
    for (r.relative_views) |v| if (!v.flexible) {
        anchors[v.anchor] = true;
    };
    var numeric = try @import("proof.zig").State.init(r, "", 0, 0);
    var absolute = Cursor{ .a = a, .invocations = cache, .replay = .{ .ctx = ctx, .numeric = &numeric } };
    var offsets = Cursor{ .a = a, .invocations = cache, .replay = .{ .ctx = ctx, .numeric = &numeric } };
    if (ctx.relative == null) return;
    for (frames, ctx.effects, 0..) |frame, fx, f| {
        const cfg = fx.graph orelse continue;
        var family: ?Family = null;
        sites: for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.live_allocation or site.imported_memory or site.width_max == 0 or addresses[i] == std.math.maxInt(u32)) continue;
            const pc = pcs[i];
            const end = std.math.add(u32, site.offset, site.width_max) catch continue;
            const block = cfg.block_at[pc];
            const start = Need{ .f = f, .block = block, .id = addresses[i] - frame.base, .end = end, .start = site.offset, .phase = Phase.fixed(site.offset) };
            evidence.reset();
            var joint = false;
            const whole = try evidence.trace(&absolute, &offsets, funcs, layout, r.relative_views, start, pc, site.memory, anchors, ctx, ctx);
            const code = funcs[f].lowered.?.code.items;
            if (!whole and site.offset == 0 and Family.isTransfer(code[pc].op)) {
                // Trace the start independently, including a one-past
                // pointer for an empty transfer. Keep the entire original
                // width in the physical bounds obligation.
                evidence.reset();
                var point = start;
                point.end = 0;
                // Tracing the start alone cannot narrow the touched bytes.
                point.start = null;
                if (try evidence.trace(&absolute, &offsets, funcs, layout, r.relative_views, point, pc, site.memory, anchors, ctx, ctx)) {
                    for (evidence.views.items) |id| {
                        if (!@import("proof_endpoint.zig").within(code, ctx, f, pc, point.id, r.relative_views[id], evidence.bases.low, cache.ceilings[site.memory])) break;
                    } else joint = evidence.views.items.len != 0;
                }
                if (!joint) {
                    evidence.reset();
                    joint = try evidence.transfer(&absolute, funcs, ctx, layout, r.relative_views, start, pc, site.memory, anchors);
                }
            }
            const initializing = !whole and !joint and site.offset == 0 and
                try initializingPrefix(a, &evidence, code, ctx, r.relative_views, start, pc, site.memory);
            if (!whole and !joint and !initializing) {
                if (family == null) family = try cache.get(funcs, ctx, layout, f, .relative);
                if (family.?.paths.len == 0) continue;
                evidence.reset();
                for (family.?.paths, 0..) |call, index| {
                    if (!family.?.reaches(index, block)) continue;
                    const scoped = family.?.bind(ctx, index);
                    var bound = start;
                    bound.caller = call;
                    bound.end = Family.transferEnd(funcs, scoped, f, pc, site, end);
                    if (!try evidence.trace(&absolute, &offsets, funcs, layout, r.relative_views, bound, pc, site.memory, anchors, ctx, scoped)) continue :sites;
                }
            }
            if (evidence.views.items.len == 0) continue;
            // The transfer-only proof does not necessarily reconstruct
            // every address. Its reset leaves the set empty.
            projections[i] = try a.dupe(Projection, evidence.roots.keys());
            if (evidence.guard) |guard| {
                // Fixed and flexible alternatives may reach the same
                // instruction. Never use a partial set of fixed views
                // (or an empty flexible tail) for alias elimination.
                const checked = try r.a.alloc(report.CheckedView, evidence.witnesses.items.len);
                for (evidence.witnesses.items, checked) |w, *out| out.* = .{
                    .view = w.view,
                    .function_index = @intCast(w.owner.f),
                    .instruction_index = @intCast(w.owner.pc),
                    .guard = if (r.relative_views[w.view].flexible) guard else null,
                };
                const anchor = evidence.anchor orelse continue;
                site.checked_views = checked;
                site.relative_anchor = evidence.bases;
                if (ctx.initial[anchor].lo == ctx.initial[anchor].hi) site.projection_anchor = anchor;
                if (site.status != .unproven) site.live_allocation = true;
                continue;
            }
            origins.clearRetainingCapacity();
            try origins.appendSlice(a, site.provenance.sources);
            for (evidence.witnesses.items) |w| {
                const owner = w.owner;
                const view = w.view;
                const id = for (sources.items[r.allocation_sources.len..], r.allocation_sources.len..) |src, k| {
                    if (src.relative_view == view and src.function_index == owner.f and src.instruction_index == owner.pc) break k;
                } else blk: {
                    const k = sources.items.len;
                    try sources.append(a, .{ .relative_view = view, .function = funcs[owner.f].name, .function_index = @intCast(owner.f), .instruction_index = @intCast(owner.pc), .memory = site.memory, .guaranteed_bytes = r.relative_views[view].bytes });
                    break :blk k;
                };
                try origins.append(a, @intCast(id));
            }
            std.mem.sort(u32, origins.items, {}, std.sort.asc(u32));
            // project() checked every path between acquiring the
            // address and consuming it for writes to this base. Only a
            // private global identifies the same cell during that span.
            const anchor = evidence.anchor orelse continue;
            const private = !initializing and ctx.initial[anchor].lo == ctx.initial[anchor].hi;
            const window = report.Report.Window{
                .projection_anchor = if (private) anchor else null,
                .index = i,
                .sources = try r.a.dupe(u32, origins.items),
                .views = try r.a.dupe(u32, evidence.views.items),
                .spans = try r.a.dupe(report.RelativeSpan, evidence.spans.items.items),
                .bases = evidence.bases,
            };
            if (joint and site.status == .unproven) {
                try r.deferred_windows.append(r.a, window);
            } else {
                site.provenance.sources = window.sources;
                site.relative_extents = window.views;
                site.relative_spans = window.spans;
                site.relative_anchor = window.bases;
                site.projection_anchor = window.projection_anchor;
                if (site.status != .unproven) site.live_allocation = true;
            }
        }
    }
    for (r.sites.items, 0..) |*dst, i| {
        if ((dst.copy_separation != .unknown and dst.copy_separation != .affine) or i + 1 >= r.sites.items.len) continue;
        if (separateCopy(r.relative_views, dst.*, r.sites.items[i + 1])) {
            std.debug.assert(pcs[i] == pcs[i + 1]);
            dst.copy_separation = .relative;
        }
    }
    if (sources.items.len != r.allocation_sources.len) r.allocation_sources = try r.a.dupe(report.Source, sources.items);
    try @import("proof_retained.zig").analyze(a, r, funcs, ctx, starts, pcs);
}
