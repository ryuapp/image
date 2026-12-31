//! Bounded call-string alternative based on tuples of argument ranges.
//! A finite worklist covers every invocation, including recursive edges.
//! Outside the selected caller region each incoming edge supplies its
//! unconditional argument bounds. No provisional result is published.
const std = @import("std");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Layout = @import("proof_layout.zig");
const Proof = @import("proof.zig");
const Window = @import("proof_loop_partition.zig");
const Ranges = @import("proof_ranges.zig");
const Set = Ranges.Set;
const Report = @import("proof_report.zig");
const Interval = Report.AnchorRange;
const Residues = @import("proof_residues.zig");
const any_bits = std.math.maxInt(u64);
const Uses = struct {
    a: A,
    sites: []Report.Site,
    pointers: []const u32,
    pcs: []const usize,
    base: u32,

    // Join the endpoint, not the operands: the longest transfer and the
    // highest start can belong to different invocations. The two operands
    // of memory.copy share a length but have independent address demands.
    fn endpoints(u: Uses, w: Window, ends: []?u64) void {
        for (u.sites, u.pointers, u.pcs, ends) |site, address, pc, *bound| {
            if (!@import("proof_invocations.zig").isTransfer(w.code[pc].op)) continue;
            if (!w.alive[w.g.block_at[pc]]) continue;
            const id = address -% u.base;
            const width = w.ssa.uses[pc].z;
            const end = if (address == std.math.maxInt(u32) or id == 0 or id >= w.values.len or
                width == 0 or width >= w.values.len or w.values[id].len == 0 or w.values[width].len == 0)
                site.endMax() - site.offset
            else blk: {
                const x = w.values[id];
                const y = w.values[width];
                const start = @min(site.address_max, x.parts[x.len - 1].high);
                const size = @min(site.width_max, y.parts[y.len - 1].high);
                break :blk @as(u64, start) + size;
            };
            bound.* = @max(bound.* orelse 0, end);
        }
    }

    fn record(u: Uses, values: []const Set, masks: []const u64) !void {
        for (u.sites, u.pointers) |*site, address| {
            const id = address -% u.base;
            if (id == 0 or id >= values.len or address == std.math.maxInt(u32)) continue;
            if (values[id].len > 1) try Ranges.publish(u.a, site, values[id]);
            const mask = masks[id];
            if (mask != 0 and mask != any_bits) {
                const both = if (site.address_residues) |prev| mask & (@as(u64, prev[0]) | (@as(u64, prev[1]) << 32)) else mask;
                if (both == 0) continue;
                site.address_residues = .{ @truncate(both), @truncate(both >> 32) };
                site.intersectResidues(both);
            }
        }
    }
};
const A = std.mem.Allocator;

const max_frames = 16;
const arity = 12;
const Frame = struct { f: usize, depth: usize };
const Tuple = struct {
    frame: usize,
    args: [arity]Interval = undefined,
    masks: [arity]u64 = undefined,
    size: usize,
    dirty: bool = true,

    fn sameKey(left: Tuple, right: Tuple) bool {
        if (left.frame != right.frame or left.size != right.size) return false;
        for (left.args[0..left.size], right.args[0..right.size]) |x, y| {
            // Two ranges that only touch can correspond to adjacent
            // recursion levels. Keep each level's companion arguments.
            if (x.low != x.high and y.low != y.high) {
                if (x.low >= y.high or y.low >= x.high) return false;
                continue;
            }
            if (x.low != y.low or x.high != y.high) return false;
        }
        return true;
    }
};
const Region = struct {
    frames: [max_frames]Frame = undefined,
    count: usize = 0,
    calls: std.ArrayList(Tuple) = .empty,
    a: A,
    ctx: Context,
    layout: Layout,

    fn position(p: *const Region, f: usize) ?usize {
        for (p.frames[0..p.count], 0..) |b, i| if (b.f == f) return i;
        return null;
    }
    fn add(p: *Region, a: Tuple) !bool {
        for (p.calls.items) |*old| {
            if (!old.sameKey(a)) continue;
            for (old.masks[0..a.size], a.masks[0..a.size]) |*mask, other| Residues.merge(mask, other, &old.dirty);
            for (old.args[0..a.size], a.args[0..a.size]) |*x, y| {
                if (y.low >= x.low and y.high <= x.high) continue;
                x.low = @min(x.low, y.low);
                x.high = @max(x.high, y.high);
                old.dirty = true;
            }
            return true;
        }
        if (p.calls.items.len >= 160) return false;
        try p.calls.append(p.a, a);
        return true;
    }
    fn eligible(p: *Region, f: usize) bool {
        const fx = p.ctx.effects[f];
        const s = fx.ssa orelse return false;
        const g = fx.graph orelse return false;
        return !p.ctx.old[f].external and g.blocks[0].incoming.len == 0 and
            s.params <= arity and s.size == p.ctx.relative.?[f].len and s.size <= 16384 and
            p.layout.callers[f].items.len > 0 and p.layout.callers[f].items.len <= 16;
    }
    fn select(p: *Region, target: usize) bool {
        if (!p.eligible(target)) return false;
        p.frames[0] = .{ .f = target, .depth = 0 };
        p.count = 1;
        var i: usize = 0;
        var split = false;
        while (i < p.count) : (i += 1) {
            const entry = p.frames[i];
            const incoming = p.layout.callers[entry.f].items;
            if (incoming.len >= 2) split = true;
            if (entry.depth >= 3) continue;
            for (incoming) |edge| {
                if (p.count == max_frames) break;
                if (!p.eligible(edge.caller) or p.position(edge.caller) != null) continue;
                p.frames[p.count] = .{ .f = edge.caller, .depth = entry.depth + 1 };
                p.count += 1;
            }
        }
        return split;
    }
    fn supply(p: *Region, caller: usize, pc: usize, frame: usize, values: ?[]const Set, masks: ?[]const u64) !bool {
        const fx = p.ctx.effects[caller];
        const s = fx.ssa orelse return false;
        const params = s.uses[pc].args;
        const f = p.frames[frame].f;
        if (params.len != p.ctx.effects[f].ssa.?.params) return false;
        var item = Tuple{ .frame = frame, .size = params.len };
        for (params, 0..) |id, j| {
            if (id == 0) return false;
            var bound = Ranges.limits(p.ctx, caller, id);
            if (values) |v| {
                const arg = v[id];
                if (arg.len == 0) return false;
                bound.low = arg.parts[0].low;
                bound.high = arg.parts[arg.len - 1].high;
            }
            const old = if (id < fx.residues.len and fx.residues[id] != 0) fx.residues[id] else any_bits;
            const incoming = if (masks) |mask| mask[id] & old else old;
            item.masks[j] = if (incoming == 0) any_bits else incoming;
            if (Residues.intersect(bound.low, bound.high, item.masks[j])) |result| {
                bound.low = result[0];
                bound.high = result[1];
            }
            item.args[j] = bound;
        }
        return p.add(item);
    }
    fn close(p: *Region, numeric: *Proof.State, funcs: anytype, work: *usize, uses: Uses) !bool {
        var size: usize = 0;
        var blocks: usize = 0;
        for (p.frames[0..p.count], 0..) |frame, i| {
            const fx = p.ctx.effects[frame.f];
            size = @max(size, fx.ssa.?.size);
            blocks = @max(blocks, fx.graph.?.blocks.len);
            for (p.layout.callers[frame.f].items) |edge| {
                if (p.position(edge.caller) != null) continue;
                if (!try p.supply(edge.caller, edge.pc, i, null, null)) return false;
            }
        }
        if (p.calls.items.len == 0) return false;
        const target = p.frames[0].f;
        const values = try p.a.alloc(Set, size);
        const alive = try p.a.alloc(bool, blocks);
        const merged = try p.a.alloc(Set, p.ctx.effects[target].ssa.?.size);
        @memset(merged, .{});
        const masks = try p.a.alloc(u64, size);
        const combined = try p.a.alloc(u64, merged.len);
        @memset(combined, 0);
        const ends = try p.a.alloc(?u64, uses.sites.len);
        @memset(ends, null);
        var last: ?Window = null;
        while (true) {
            // Copy the tuple. A recursive call can grow the list or
            // widen this very row and put it back on the worklist.
            const item = for (p.calls.items) |*entry| {
                if (!entry.dirty) continue;
                entry.dirty = false;
                break entry.*;
            } else break;
            const f = p.frames[item.frame].f;
            const fx = p.ctx.effects[f];
            const s = fx.ssa.?;
            const g = fx.graph.?;
            const code = funcs[f].lowered.?.code.items;
            if (work.* < s.size) return false;
            work.* -= s.size;
            const w = Window{ .numeric = numeric, .ctx = p.ctx, .f = f, .g = g, .ssa = s, .code = code, .first = 0, .end = g.blocks.len - 1, .values = values[0..s.size], .merged = merged, .alive = alive[0..g.blocks.len] };
            w.initialize();
            for (item.args[0..item.size], 0..) |arg, i| values[s.phi_start + i] = Set.single(arg.low, arg.high);
            for (item.size..s.locals) |i| values[s.phi_start + i] = Set.single(0, 0);
            if (!w.solve(funcs, work)) return false;
            residues(w, item.masks[0..item.size], masks[0..s.size]);
            for (g.blocks[0..w.end], 0..) |block, i| {
                if (!alive[i]) continue;
                if (f == target) for (s.blocks[i].live) |slot| {
                    const id = s.blocks[i].first + slot;
                    w.collect(id);
                    combined[id] |= masks[id];
                };
                for (block.start..block.end) |pc| {
                    if (f == target and code[pc].give == 1) {
                        w.collect(pc + 1);
                        combined[pc + 1] |= masks[pc + 1];
                    }
                    if (code[pc].op != 16) continue;
                    const to = p.position(code[pc].arg) orelse continue;
                    if (!try p.supply(f, pc, to, w.values, masks)) return false;
                }
            }
            if (f == target) {
                uses.endpoints(w, ends);
                last = w;
            }
        }
        const complete = last orelse return false;
        try uses.record(merged, combined);
        for (uses.sites, ends) |*site, candidate| {
            const end = candidate orelse continue;
            if (end >= site.address_min and end < site.endMax() - site.offset) site.end_bound = end;
        }
        return complete.publish();
    }
};

// Evaluate the existing residue lattice in a closed tuple context.
// Inactive blocks cannot send values, but all incoming edges in an
// active cycle must reach a fixed point before the masks are exported.
fn alternatives(values: Set) u64 {
    if (values.len == 0) return any_bits;
    var bits: u64 = 0;
    for (values.parts[0..values.len]) |part| {
        const delta = part.high - part.low;
        if (delta >= 63) return any_bits;
        const mask = (@as(u64, 1) << @intCast(delta + 1)) - 1;
        bits |= std.math.rotl(u64, mask, part.low & 63);
    }
    return bits;
}

fn residues(w: Window, params: []const u64, v: []u64) void {
    const s = w.ssa;
    const original = w.ctx.effects[w.f].residues;
    @memset(v, 0);
    v[0] = any_bits;
    // Every local other than a formal has the Wasm zero initializer.
    @memcpy(v[s.phi_start..][0..s.params], params);
    @memset(v[s.phi_start + s.params ..][0 .. s.locals - s.params], 1);
    // Multiple results are not computed by the scalar transfer.
    @memset(v[w.code.len + 1 .. s.phi_start], any_bits);
    for (0..48) |pass| {
        var changed = false;
        for (w.g.blocks[0..w.end], 0..) |block, i| {
            if (!w.alive[i]) continue;
            if (i != 0) for (s.blocks[i].live) |slot| {
                const dest = s.blocks[i].first + slot;
                var bits: u64 = 0;
                for (block.incoming) |k| {
                    const e = w.g.edges[k];
                    if (!w.permits(e)) continue;
                    bits |= v[s.argument(w.g, e, slot)];
                }
                const allowed = alternatives(w.values[dest]);
                bits &= allowed;
                // A slow induction variable must not erase unrelated
                // alignment facts. Widen only a growing loop input,
                // then close all dependent values before publication.
                if (pass >= 32 and bits & ~v[dest] != 0) {
                    for (block.incoming) |k| {
                        const edge = w.g.edges[k];
                        if (edge.from < i or !w.permits(edge)) continue;
                        bits = allowed;
                        break;
                    }
                }
                Residues.merge(&v[dest], bits, &changed);
            };
            for (block.start..block.end) |pc| {
                const op = w.code[pc];
                if (op.give != 1) continue;
                var bits = Residues.scalar(op, s.uses[pc], v);
                if (pc + 1 < original.len and original[pc + 1] != 0) bits &= original[pc + 1];
                Residues.merge(&v[pc + 1], bits & alternatives(w.values[pc + 1]), &changed);
            }
        }
        if (changed) continue;
        for (v) |*mask| if (mask.* == 0) {
            mask.* = any_bits;
        };
        return;
    }
    @memset(v, any_bits);
}

pub fn refine(a: A, numeric: *Proof.State, funcs: anytype, ctx: Context, layout: Layout, starts: []const usize, dirty: []bool, r: *Report.Report, pcs: []const usize, addresses: []const u32, frames: anytype) !void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var budget: usize = 60000000;
    for (dirty, 0..) |*pending, f| {
        if (budget == 0) break;
        if (starts[f] == starts[f + 1]) continue;
        _ = scratch.reset(.retain_capacity);
        var region = Region{ .a = scratch.allocator(), .ctx = ctx, .layout = layout };
        if (!region.select(f)) continue;
        const uses = Uses{ .a = r.a, .sites = r.sites.items[starts[f]..starts[f + 1]], .pointers = addresses[starts[f]..starts[f + 1]], .pcs = pcs[starts[f]..starts[f + 1]], .base = frames[f].base };
        // A more distant ancestor can force unrelated calls into one
        // tuple. Intersect complete solutions at each caller boundary.
        // Rebuild from every outside edge when changing the region.
        while (region.count > 0 and budget > 0) {
            const cap = @min(budget, 500000);
            var left: usize = cap;
            pending.* = try region.close(numeric, funcs, &left, uses) or pending.*;
            budget -= cap - left;
            const depth = region.frames[region.count - 1].depth;
            if (depth == 0) break;
            while (region.frames[region.count - 1].depth == depth) region.count -= 1;
            if (region.count == 1 and layout.callers[f].items.len < 2) break;
            region.calls = .empty;
            _ = scratch.reset(.retain_capacity);
        }
    }
}
