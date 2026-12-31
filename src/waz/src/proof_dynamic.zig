//! Demand analysis for the results of checked bump allocations. The
//! incoming SSA value selects the allocation. Its length and lifetime
//! must both hold, including when different paths use different sizes.
const std = @import("std");
const Cursor = @import("proof_cursor.zig");
const Layout = @import("proof_layout.zig");
const report = @import("proof_report.zig");
const inference = @import("inference.zig");

const Family = @import("proof_invocations.zig");

const Witness = struct {
    first: ?u32 = null,
    joined: bool = false,

    fn include(w: *Witness, id: u32) void {
        if (w.first) |i| {
            if (i != id) w.joined = true;
        } else w.first = id;
    }
};

// Collapse only literal argument returns. In particular, a tuple's
// result index is not necessarily the index of its input parameter.
// Keep the call in the lifetime interval even when its results alias
// its inputs. A forwarding helper can still rewind the arena.
pub fn original(ctx: inference.Context, code: []const @import("stack_ir.zig").Inst, use: Cursor.Need, id: u32) u32 {
    const fx = ctx.effects[use.f];
    const s = fx.ssa.?;
    var value = id;
    for (0..16) |_| {
        const def = s.definition(code, value) orelse break;
        const call = code[def.pc];
        if (call.op != 16 or fx.graph.?.block_at[def.pc] != use.block) break;
        const target = ctx.effects[call.arg];
        if (target.kind == .allocate) break;
        const cfg = target.graph orelse break;
        const body = target.ssa orelse break;
        if (cfg.blocks[0].incoming.len != 0) break;
        const args = s.uses[def.pc].args;
        var argument: u32 = 0;
        for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            const result = body.returnValue(edge, call.give, def.index) orelse return value;
            const param = body.parameter(result) orelse return value;
            const slot = param - body.phi_start;
            if (slot >= args.len or args[slot] == 0) return value;
            if (argument != 0 and argument != args[slot]) return value;
            argument = args[slot];
        }
        if (argument == 0) break;
        value = argument;
    }
    return value;
}

// Compare an access with its allocation in the same activation.
// Compute request - (address - allocation) - offset - width modulo 2^32.
// A bounded unsigned residue is spare capacity only if adding it back
// to the largest possible demand cannot carry into the next word.
fn coversRequest(ctx: inference.Context, code: []const @import("stack_ir.zig").Inst, start: Cursor.Need, n: Cursor.Need, offset: u32) bool {
    if (n.f != start.f or n.block != start.block or n.until != start.until) return false;
    const pc = start.until orelse return false;
    const transfer = Family.isTransfer(code[pc].op);
    const fx = ctx.effects[n.f];
    if (n.id > pc or fx.graph.?.block_at[n.id - 1] != start.block) return false;
    const s = fx.ssa.?;
    const args = s.uses[n.id - 1].args;
    if (args.len == 0) return false;
    const request = original(ctx, code, start, args[args.len - 1]);
    if (request == 0) return false;

    // For scalar and SIMD instructions the initial demand already
    // includes the memarg. Only transfers have an SSA length operand.
    const Address = @import("ssa_address.zig");
    const minus_one = std.math.maxInt(u32);
    const fixed = if (transfer) offset else start.end;
    var diff = Address.init(code, s, request, 0 -% fixed) catch return false;
    if (transfer) {
        const width = original(ctx, code, start, s.uses[pc].z);
        if (width == 0) return false;
        if (fixed == 0 and n.id == start.id and request == width) return true;
        diff.add(code, s, width, minus_one) catch return false;
    }
    if (n.id != start.id) {
        diff.add(code, s, n.id, 1) catch return false;
        diff.add(code, s, start.id, minus_one) catch return false;
    }
    // A mutable global may have several reads in one basic block. Only
    // fold snapshots unchanged up to this use, including through calls.
    const block = fx.graph.?.blocks[start.block];
    const use = Use{ .code = code, .start = block.start, .pc = pc };
    const rest = use.snapshots(ctx, diff) orelse return false;
    return boundedSpare(ctx, n.f, rest, n.end, use);
}

// A call that returned before the access may have bounded the spare
// capacity. Apply its exit facts to the actual SSA value, or to an
// unchanged snapshot of the same global. No fact crosses a sibling
// branch, a redefinition of the slot or an earlier use.
pub const Use = struct {
    code: []const @import("stack_ir.zig").Inst,
    start: usize,
    pc: usize,

    // Canonicalize only at the comparison point. A mutable read
    // cannot become a global atom carried to an earlier CFG block.
    pub fn snapshots(use: Use, ctx: inference.Context, diff: @import("ssa_address.zig")) ?@import("ssa_address.zig") {
        const Address = @import("ssa_address.zig");
        var rest = Address{ .bias = diff.bias };
        for (diff.terms[0..diff.len]) |t| {
            var id = t.id;
            if (id > use.start and id <= use.pc) {
                const read = use.code[id - 1];
                if (read.op == 35 and use.matches(ctx, Address.global_tag | read.arg, id))
                    id = Address.global_tag | read.arg;
            }
            rest.insert(id, t.scale) catch return null;
        }
        return rest;
    }

    fn matches(use: Use, ctx: inference.Context, id: u32, actual: u32) bool {
        const tag = @import("ssa_address.zig").global_tag;
        if (actual == 0) return false;
        if (id < tag) return actual == id;
        if (actual <= use.start or actual > use.pc) return false;
        const op = use.code[actual - 1];
        if (op.op != 35 or op.aux != 0 or op.arg != id - tag) return false;
        const mask = inference.globalBit(op.arg);
        for (use.code[actual..use.pc]) |step| {
            if (step.op == 36 and ctx.aliases[step.arg] & mask != 0) return false;
            if (step.op == 16 and ctx.effects[step.arg].changes & mask != 0) return false;
        }
        return true;
    }

    pub fn upper(use: Use, ctx: inference.Context, f: usize, id: u32, limit: u32) u32 {
        const s = ctx.effects[f].ssa.?;
        var bound = limit;
        for (use.start..use.pc) |index| {
            const op = use.code[index];
            if (op.op != 16) continue;
            const target = ctx.old[op.arg];
            if (!target.has_exit) continue;
            for (s.uses[index].args, target.returned_args) |arg, post| {
                if (post.lo <= post.hi and post.hi < bound and use.matches(ctx, id, arg)) bound = post.hi;
            }
        }
        return bound;
    }
};

// Residue arithmetic only orders the end and the request if their
// difference can be added back without wrapping the unsigned word.
pub fn fitsSpare(ctx: inference.Context, f: usize, rest: @import("ssa_address.zig"), end: u64) bool {
    return boundedSpare(ctx, f, rest, end, null);
}

pub fn boundedSpare(ctx: inference.Context, f: usize, rest: @import("ssa_address.zig"), end: u64, use: ?Use) bool {
    if (capacityBound(.residue, ctx, f, rest, use)) |high| {
        if (high +| end <= std.math.maxInt(u32)) return true;
    }
    return orderedSpare(ctx, f, rest, end, use orelse return false);
}

// A reservation may cover the larger of two overlapping ranges, or
// the operation may clip its length at the smaller of two endpoints.
// Replace one extremum by either operand, charging the nonnegative
// difference separately. The chosen operand still shares its SSA
// identity with the other terms, so a variable prefix can cancel.
fn orderedSpare(ctx: inference.Context, f: usize, rest: @import("ssa_address.zig"), end: u64, use: Use) bool {
    const max = std.math.maxInt(u32);
    const s = ctx.effects[f].ssa orelse return false;
    const facts = ctx.relative.?[f];
    for (rest.terms[0..rest.len]) |term| {
        if (term.id <= use.start or term.id > use.pc) continue;
        const order = @import("ssa_extremum.zig").get(use.code, s, term.id) orelse continue;
        const larger = order.kind == .max_u and term.scale == 1;
        if (!larger and !(order.kind == .min_u and term.scale == max)) continue;
        const pair = [_]u32{ order.x, order.y };
        for (pair, 0..) |id, k| {
            const other = pair[1 - k];
            if (id == 0 or other == 0 or id >= facts.len or other >= facts.len) continue;
            const x = facts[id];
            const y = facts[other];
            if (x.low > x.high or y.low > y.high) continue;
            const gap = if (larger) y.high -| x.low else x.high -| y.low;
            if (end +| gap > max) continue;
            var base = rest;
            base.insert(term.id, 0 -% term.scale) catch continue;
            base.add(use.code, s, id, term.scale) catch continue;
            const reduced = use.snapshots(ctx, base) orelse continue;
            const high = capacityBound(.residue, ctx, f, reduced, use) orelse continue;
            if (end +| gap +| high <= max) return true;
        }
    }
    return false;
}

pub fn upperBound(ctx: inference.Context, f: usize, rest: @import("ssa_address.zig"), use: ?Use) ?u32 {
    return capacityBound(.displacement, ctx, f, rest, use);
}

// A displacement must fit as a mathematical sum. Spare capacity is a
// difference of two word expressions, so negative coefficients and
// constants can cancel modulo the word size. Accept a residue only
// when the final interval stays on one side of the wrap point.
const Quantity = enum { displacement, residue };

fn capacityBound(comptime kind: Quantity, ctx: inference.Context, f: usize, rest: @import("ssa_address.zig"), use: ?Use) ?u32 {
    const Address = @import("ssa_address.zig");
    const facts = ctx.relative.?[f];
    var high: u64 = rest.bias;
    var arc = @import("proof_affine_interval.zig").Arc{ .first = rest.bias };
    for (rest.terms[0..rest.len]) |t| {
        const lower, const upper = if (t.id >= Address.global_tag) blk: {
            const id = t.id - Address.global_tag;
            if (id >= ctx.globals.len) return null;
            const global = ctx.globals[id];
            break :blk .{ global.lo, global.hi };
        } else blk: {
            if (t.id >= facts.len) return null;
            break :blk .{ facts[t.id].low, facts[t.id].high };
        };
        if (lower > upper) return null;
        const limit = if (use) |at| at.upper(ctx, f, t.id, upper) else upper;
        if (kind == .displacement) {
            high +|= @as(u64, limit) * t.scale;
        } else if (!arc.add(t.scale, lower, limit)) return null;
    }
    if (kind == .displacement) return std.math.cast(u32, high);
    return arc.ceiling();
}

fn prove(q: *Cursor, funcs: anytype, ctx: inference.Context, layout: Layout, access: Cursor.Need, site: *const report.Site, sources: []const report.Source, witness: *Witness) !bool {
    q.replay.ctx = ctx;
    q.reset();
    var start = access;
    if (start.until != null) {
        const body = funcs[start.f].lowered.?.code.items;
        const base = original(ctx, body, start, start.id);
        if (base != 0 and base <= body.len and body[base - 1].op == 16 and ctx.effects[body[base - 1].arg].kind == .allocate)
            start.id = base;
    }
    try q.push(start);
    var found = false;
    while (q.next()) |n| {
        if (n.id == 0 or q.seen.count() > 1024) return false;
        const s = ctx.effects[n.f].ssa orelse return false;
        if (n.id >= s.size) return false;

        const code = funcs[n.f].lowered.?.code.items;
        if (n.id <= code.len and code[n.id - 1].op == 16 and ctx.effects[code[n.id - 1].arg].kind == .allocate) {
            const demand = n.resolved() orelse return false;
            const call = code[n.id - 1];
            const effect = ctx.effects[call.arg];
            // Never infer storage from a capacity check or a planned
            // placement. Only a real allocation can end this demand.
            if (call.give != 1 or effect.mem != site.memory or
                ctx.initial[effect.global].lo != ctx.initial[effect.global].hi) return false;
            const id = for (site.provenance.sources) |id| {
                const source = sources[id];
                if (source.function_index != n.f or source.instruction_index != n.id - 1) continue;
                if (source.layout_cursor != null or source.object != null or source.relative_view != null or
                    source.memory != site.memory) return false;
                if (demand.end > source.guaranteed_bytes and !coversRequest(ctx, code, start, demand, site.offset)) {
                    // Recover the request in the activation that performed
                    // the allocation. A returned pointer or a publication
                    // can cross several helpers before it reaches this use.
                    const caller = n.caller orelse return false;
                    if (demand.end > effect.bound) return false;
                    const args = s.uses[n.id - 1].args;
                    if (args.len == 0) return false;
                    const request = args[args.len - 1];
                    const row = ctx.relative.?[n.f];
                    if (request == 0 or request >= row.len) return false;
                    const size = q.replay.scalar(funcs, n.f, n.block, request, &caller, 24);
                    if (size.lo > size.hi or demand.end > size.lo) return false;
                }
                break id;
            } else return false;
            if (!try q.segment(ctx, n, n.id)) return false;
            found = true;
            witness.include(id);
            continue;
        }
        if (site.provenance.sources.len == 1 and
            (n.id >= s.phi_start or (n.id <= code.len and code[n.id - 1].op == 106)))
        {
            const id = site.provenance.sources[0];
            if (sources[id].memory == site.memory and try @import("proof_record_suffix.zig").prove(q.a, funcs, ctx, layout, n, sources[id])) {
                found = true;
                witness.include(id);
                continue;
            }
        }
        if (!try q.forward(funcs, ctx, layout, n)) return false;
    }
    if (!found) return false;
    const mask = inference.bit(site.memory);
    for (q.spans.items) |interval| {
        const code = funcs[interval.f].lowered.?.code.items;
        for (code[interval.start..interval.end]) |op| switch (op.op) {
            36 => if (ctx.cursors[op.arg] & mask != 0) return false,
            16 => if (ctx.effects[op.arg].rewinds & mask != 0) return false,
            else => {},
        };
    }
    return true;
}

pub fn analyze(a: std.mem.Allocator, r: *report.Report, funcs: anytype, cache: *Family.Cache, ctx: inference.Context, layout: Layout, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype) !void {
    if (!layout.complete or ctx.relative == null) return;
    var numeric = try @import("proof.zig").State.init(r, "", 0, 0);
    var q = Cursor{ .a = a, .invocations = cache, .replay = .{ .ctx = ctx, .numeric = &numeric } };
    for (frames, ctx.effects, 0..) |frame, fx, f| {
        const cfg = fx.graph orelse continue;
        var family: ?Family = null;
        sites: for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.static_extent != null or site.static_alternatives.len != 0 or site.status == .unproven or site.imported_memory or
                site.width_max == 0 or addresses[i] == std.math.maxInt(u32)) continue;
            for (site.provenance.sources) |id| {
                const src = r.allocation_sources[id];
                if (src.object == null and src.relative_view == null and src.layout_cursor == null and src.memory == site.memory) break;
            } else continue;
            const end = std.math.add(u32, site.offset, site.width_max) catch continue;
            const start = Cursor.Need{
                .f = f,
                .block = cfg.block_at[pcs[i]],
                .id = addresses[i] - frame.base,
                .end = end,
                .until = pcs[i],
            };
            var witness = Witness{};
            if (!try prove(&q, funcs, ctx, layout, start, site, r.allocation_sources, &witness)) {
                // Discard partial evidence. Every invocation, including
                // the smallest allocation, must discharge its own demand.
                witness = .{};
                if (family == null) family = try cache.get(funcs, ctx, layout, f, .sized);
                if (family.?.rows.len == 0) continue;
                for (family.?.paths, 0..) |call, index| {
                    if (!family.?.reaches(index, start.block)) continue;
                    const scoped = family.?.bind(ctx, index);
                    var bound = start;
                    bound.caller = call;
                    bound.end = Family.transferEnd(funcs, scoped, f, pcs[i], site, end);
                    if (!try prove(&q, funcs, scoped, layout, bound, site, r.allocation_sources, &witness)) continue :sites;
                }
            }
            if (witness.first == null) continue;
            if (!witness.joined)
                site.birth = try @import("proof_birth.zig").trace(r, funcs, ctx, witness.first.?, site.memory);
            site.joined_allocation = witness.joined;
            site.live_allocation = true;
        }
    }
}
