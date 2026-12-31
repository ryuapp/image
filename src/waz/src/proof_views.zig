//! Must analysis for byte views that expire on a prefix reset.
//! Propagate the least remaining capacity across all callers and backedges.
//! No candidate may be published before every equation stabilizes.
const std = @import("std");
const Prefix = @import("proof_prefix.zig");
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const A = std.mem.Allocator;

// Missing incoming paths are distinct from paths carrying an unknown
// address. The extra bit leaves every possible u32 byte count available.
const Phase = @import("proof_residues.zig").Phase;
const Projection = @import("proof_relative.zig").Projection;
// A checked window creates a reference at its receiving call. Keep
// alternative lenders across joins, independently of the space proof.
// Zero means incomplete, including a projection beyond the bit budget.
const Origins = struct {
    roots: [@bitSizeOf(u64)]Projection = undefined,
    len: usize = 0,

    fn token(o: *Origins, f: usize, pc: usize) u64 {
        const root = Projection{ .function = @intCast(f), .id = @intCast(pc + 1) };
        for (o.roots[0..o.len], 0..) |value, i| {
            if (std.meta.eql(value, root)) return @as(u64, 1) << @intCast(i);
        }
        if (o.len == o.roots.len) return 0;
        o.roots[o.len] = root;
        o.len += 1;
        return @as(u64, 1) << @intCast(o.len - 1);
    }

    fn collect(o: *const Origins, a: A, mask: u64) ![]const Projection {
        if (mask == 0) return &.{};
        const result = try a.alloc(Projection, @popCount(mask));
        var bits = mask;
        for (result) |*root| {
            root.* = o.roots[@ctz(bits)];
            bits &= bits - 1;
        }
        return result;
    }
};

const absent = 1 << 32;
const Fact = struct {
    room: u64 = 0,
    phase: Phase = .{},
    displacement: Phase = .{},
    origins: u64 = 0,

    fn join(x: Fact, y: Fact) Fact {
        if (x.room == absent) return y;
        if (y.room == absent) return x;
        if (x.room == 0 or y.room == 0) return .{};
        return .{
            .room = @min(x.room, y.room),
            .phase = x.phase.join(y.phase),
            .displacement = x.displacement.join(y.displacement),
            .origins = if (x.origins == 0 or y.origins == 0) 0 else x.origins | y.origins,
        };
    }
};
const Frame = struct {
    values: []Fact,
    results: []Fact,
    // Last invalidation within this block, just after the instruction.
    cuts: []u32,

    fn get(f: Frame, id: u32, cut: u32) Fact {
        if (id == 0 or id >= f.values.len) return .{};
        // Phi values predate the cut. Tuple projections are deliberately
        // opaque after a cut, even when they came from a later call.
        if (cut != 0 and (id <= cut or id > f.cuts.len)) return .{};
        return f.values[id];
    }
};

fn meet(dst: *Fact, value: Fact, changed: *bool) void {
    const next = dst.join(value);
    if (std.meta.eql(next, dst.*)) return;
    dst.* = next;
    changed.* = true;
}

fn plus(code: []const Inst, id: u32, base: Fact) ?Fact {
    if (id == 0 or id > code.len) return null;
    const rhs = code[id - 1];
    if (rhs.op != 65 or rhs.object != null) return null;
    if (base.room == absent) return base;
    if (base.room <= rhs.arg) return .{};
    const delta = Phase.fixed(rhs.arg);
    return .{
        .room = base.room - rhs.arg,
        .phase = base.phase.add(delta),
        .displacement = base.displacement.add(delta),
        .origins = base.origins,
    };
}

fn solve(prefix: Prefix, funcs: anytype, ctx: anytype, frames: []Frame, origins: *Origins) bool {
    for (0..128) |_| {
        var changed = false;
        for (frames, funcs, ctx.effects, 0..) |frame, d, fx, f| {
            const s = fx.ssa orelse continue;
            const cfg = fx.graph.?;
            const code = d.lowered.?.code.items;
            for (cfg.blocks, s.blocks) |b, block| {
                if (!b.reachable or b.start == code.len) continue;
                for (b.incoming) |k| {
                    const edge = cfg.edges[k];
                    const pred = cfg.blocks[edge.from];
                    if (!pred.reachable) continue;
                    const cut = if (pred.end > pred.start) frame.cuts[pred.end - 1] else 0;
                    for (block.live) |slot| {
                        const id = s.argument(cfg, edge, slot);
                        meet(&frame.values[block.first + slot], frame.get(id, cut), &changed);
                    }
                }
                var cut: u32 = 0;
                for (b.start..b.end) |pc| {
                    const op = code[pc];
                    const u = s.uses[pc];
                    if (op.op == 36 and op.arg == prefix.window.limit) cut = @intCast(pc + 1);
                    if (op.op == 16) {
                        const target = frames[op.arg];
                        const callee = ctx.effects[op.arg].ssa orelse return false;
                        for (u.args, 0..) |arg, k| {
                            meet(&target.values[callee.blocks[0].first + k], frame.get(arg, cut), &changed);
                        }
                        if (prefix.clobbers[op.arg]) cut = @intCast(pc + 1);
                        if (op.give > 1) for (target.results, 0..) |room, k| {
                            meet(&frame.values[u.results + k], room, &changed);
                        };
                    }
                    frame.cuts[pc] = cut;
                    if (op.give != 1) continue;
                    const x = frame.get(u.x, cut);
                    const y = frame.get(u.y, cut);
                    const room: Fact = switch (op.op) {
                        16 => if (prefix.windows[op.arg]) |w|
                            if (w.sameAllocation(prefix.window)) .{
                                .room = w.bytes,
                                .phase = .{ .bits = w.index_shift },
                                .displacement = Phase.fixed(0),
                                .origins = origins.token(f, pc),
                            } else .{}
                        else
                            frames[op.arg].results[0],
                        27 => x.join(y),
                        32, 34 => x,
                        106 => plus(code, u.x, y) orelse plus(code, u.y, x) orelse .{},
                        else => .{},
                    };
                    meet(&frame.values[pc + 1], room, &changed);
                }
            }
            for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
                const edge = cfg.edges[k];
                const pred = cfg.blocks[edge.from];
                if (!pred.reachable) continue;
                const cut = if (pred.end > pred.start) frame.cuts[pred.end - 1] else 0;
                for (frame.results, 0..) |*dst, j| {
                    const id = s.returnValue(edge, frame.results.len, j) orelse return false;
                    meet(dst, frame.get(id, cut), &changed);
                }
            }
        }
        if (!changed) return true;
    }
    return false;
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: anytype, layout: Layout, starts: []const usize, pcs: []const usize, addresses: []const u32, bases: anytype, projections: [][]const Projection) !void {
    const prefixes = try Prefix.infer(a, funcs, ctx, layout, r.allocation_sources);
    if (prefixes.len == 0) return;
    // closed() checked every publication of this cursor, including the
    // lower bound on the concrete restore definition. Carry this evidence
    // through forwarding calls without treating a floor as a fresh mark.
    for (r.cursor_events.items) |*ev| {
        if (!ev.nonincreasing) continue;
        var protected: std.ArrayList(u32) = .empty;
        for (prefixes) |prefix| {
            if (prefix.pin.cursor != ev.cursor) continue;
            if (std.mem.indexOfScalar(u32, protected.items, prefix.source) == null)
                try protected.append(r.a, prefix.source);
        }
        ev.protected_sources = protected.items;
    }
    const frames = try a.alloc(Frame, funcs.len);
    for (frames, funcs, ctx.effects) |*frame, d, fx| {
        const s = fx.ssa orelse return;
        const code = d.lowered.?.code.items;
        frame.* = .{
            .values = try a.alloc(Fact, s.size),
            .results = try a.alloc(Fact, d.results.len),
            .cuts = try a.alloc(u32, code.len),
        };
    }
    for (prefixes) |prefix| {
        const source = r.allocation_sources[prefix.source];
        for (frames, funcs, ctx.effects, 0..) |frame, d, fx, f| {
            @memset(frame.values, .{ .room = absent });
            @memset(frame.cuts, 0);
            @memset(frame.results, .{ .room = absent });
            const s = fx.ssa.?;
            const first = s.blocks[0].first;
            const params = if (ctx.old[f].external or layout.callers[f].items.len == 0) 0 else d.params.len;
            @memset(frame.values[first + params .. first + s.locals], .{});
        }
        var origins = Origins{};
        if (!solve(prefix, funcs, ctx, frames, &origins)) continue;
        // No unvisited value may silently drop a predecessor from a
        // join. Close them as unknown and converge once more.
        for (frames) |frame| {
            for (frame.values) |*v| {
                if (v.room == absent) v.* = .{};
            }
            for (frame.results) |*v| {
                if (v.room == absent) v.* = .{};
            }
        }
        if (!solve(prefix, funcs, ctx, frames, &origins)) continue;
        for (frames, bases, 0..) |frame, base, f| {
            for (starts[f]..starts[f + 1]) |i| {
                const site = &r.sites.items[i];
                if (site.memory != source.memory or site.imported_memory or site.live_allocation or
                    addresses[i] == std.math.maxInt(u32) or site.width_max == 0) continue;
                const fact = frame.get(addresses[i] - base.base, frame.cuts[pcs[i]]);
                if (fact.room == absent or fact.room < @as(u64, site.offset) + site.width_max) continue;
                if (std.mem.indexOfScalar(u32, site.provenance.sources, prefix.source) == null) {
                    const ids = try r.a.alloc(u32, site.provenance.sources.len + 1);
                    @memcpy(ids[0 .. ids.len - 1], site.provenance.sources);
                    ids[ids.len - 1] = prefix.source;
                    std.mem.sort(u32, ids, {}, std.sort.asc(u32));
                    site.provenance.sources = ids;
                }
                // The allocator returns its entry cursor and can only
                // advance it. Even a later allocation in this transaction
                // starts beyond the static prefix. A view only adds
                // nonnegative offsets within that allocation.
                if (prefix.minimum <= site.address_max and
                    @as(u64, prefix.minimum) + site.offset < site.endMax())
                    site.address_min = @max(site.address_min, prefix.minimum);
                site.pinned_source = prefix.source;
                site.pin = prefix.pin;
                site.pin.?.phase = fact.phase.add(Phase.fixed(site.offset));
                projections[i] = try origins.collect(a, fact.origins);
                // A call in a loop may return a different base on every
                // visit. Entry without a backedge gives exactly one
                // value per invocation, even for an unaligned window.
                if (projections[i].len == 1 and fact.displacement.bits > fact.phase.bits) {
                    const root = projections[i][0];
                    const graph = ctx.effects[root.function].graph.?;
                    if (graph.blocks[0].incoming.len == 0 and root.id <= graph.blocks[0].end) {
                        site.pin.?.receiver = .{
                            .function = root.function,
                            .instruction = root.id - 1,
                            .phase = fact.displacement.add(Phase.fixed(site.offset)),
                        };
                    }
                }
                site.live_allocation = true;
                if (site.status == .unproven) site.status = .dominated;
            }
        }
    }

    // Both sides of a copy have now received their independent bounds.
    for (r.sites.items, 0..) |*dst, i| {
        if (dst.copy_separation != .unknown or i + 1 >= r.sites.items.len) continue;
        const src = &r.sites.items[i + 1];
        if (dst.pinned_source == null and src.pinned_source == null) continue;
        if (dst.endMax() <= src.address_min or src.endMax() <= dst.address_min) {
            dst.copy_separation = .interval;
        } else if (dst.pin != null and src.pin != null and dst.memory == src.memory and
            dst.pin.?.separateWhileLive(src.pin.?, dst.width_max, src.width_max))
        {
            // Both operands of a copy are live in the same state.
            dst.copy_separation = .pinned;
        }
    }
}
