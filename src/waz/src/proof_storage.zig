//! Must-reaching definitions of initialized byte ranges. A whole-range
//! initialization establishes a concrete view on normal return. This
//! does not assert ownership of the underlying memory or create a borrow.
const std = @import("std");
const misc = @import("opcode.zig").misc;
const Site = @import("proof_report.zig").Site;
const Graph = @import("flow_ir.zig");
const Table = @import("proof_table.zig");
const Vector = @import("proof_vector_bytes.zig");
const Residues = @import("proof_residues.zig");
const Effect = @import("inference_effects.zig").Effect;
const A = std.mem.Allocator;
const Mask = u64;
const all = std.math.maxInt(Mask);

// A bit denotes one byte range of a particular definition. The two images of
// the empty and full sets determine a distributive gen/kill transformer.
// No path is distinct from a path on which none of the definitions hold.
const State = struct {
    empty: Mask = all,
    full: Mask = all,
    reached: bool = false,

    const identity: State = .{ .empty = 0, .full = all, .reached = true };
    const clear: State = .{ .empty = 0, .full = 0, .reached = true };

    fn meet(dst: *State, src: State) bool {
        if (!src.reached) return false;
        const changed = !dst.reached or (dst.empty & ~src.empty) != 0 or (dst.full & ~src.full) != 0;
        dst.empty &= src.empty;
        dst.full &= src.full;
        dst.reached = true;
        return changed;
    }
    fn then(s: State, t: State) State {
        if (!s.reached or !t.reached) return .{};
        return .{ .empty = t.empty | (s.empty & t.full), .full = t.empty | (s.full & t.full), .reached = true };
    }
};

const Op = struct {
    effect: State = .identity,
    call: ?u32 = null,
    read: ?usize = null,
    covers: Mask = 0,
    zero_suffixes: Mask = 0,
    completed: Mask = 0,
};

const Body = struct {
    graph: ?Graph = null,
    ops: []Op = &.{},
    nonzero_high: []u32 = &.{},
    states: []State = &.{},
    summary: State = .{},
    entry: State = .{},

    fn flow(b: Body, list: []const Body, initial: State) State {
        const graph = b.graph orelse return .clear;
        @memset(b.states, .{});
        b.states[0] = initial;
        var changed = true;
        while (changed) {
            changed = false;
            for (graph.blocks, b.states) |block, start| {
                if (!start.reached) continue;
                var state = start;
                for (b.ops[block.start..block.end]) |op| {
                    state = state.then(if (op.call) |i| list[i].summary else op.effect);
                    if (!state.reached) break;
                }
                for (block.outgoing) |edge| {
                    var out = state;
                    if (edge.to != edge.from and block.start < block.end) {
                        const completed = b.ops[block.end - 1].completed;
                        out.empty |= completed;
                        out.full |= completed;
                    }
                    changed = b.states[edge.to].meet(out) or changed;
                }
            }
        }
        return b.states[b.states.len - 1];
    }

    // Replay only converged block entries. A call can be reached even
    // when the callee never returns to its successor.
    fn visit(b: Body, list: []Body, sites: []Site, publish: ?[]const Definition) bool {
        const graph = b.graph orelse return false;
        var changed = false;
        for (graph.blocks, b.states) |block, start| {
            var state = start;
            for (b.ops[block.start..block.end]) |op| {
                if (!state.reached) break;
                if (publish) |sources| {
                    const matches = op.covers & state.empty;
                    if (matches != 0) sites[op.read.?].initializer = sources[@ctz(matches)].site;
                    // Publish only the implication. The load can still
                    // reach uninitialized bytes preceding the suffix.
                    var tails = op.zero_suffixes & state.empty;
                    while (tails != 0) : (tails &= tails - 1) {
                        const j = op.read.?;
                        const first = sources[@ctz(tails)].low - sites[j].offset;
                        b.nonzero_high[j] = @min(b.nonzero_high[j], first - 1);
                    }
                }
                if (op.call) |i| {
                    if (publish == null) changed = list[i].entry.meet(state) or changed;
                    state = state.then(list[i].summary);
                } else state = state.then(op.effect);
            }
        }
        return changed;
    }
};

fn solve(list: []Body, sites: []Site, sources: []const Definition) void {
    // First compute normal-return summaries for all finite call trees.
    var changed = true;
    while (changed) {
        changed = false;
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const b = &list[i];
            changed = b.summary.meet(b.flow(list, .identity)) or changed;
        }
    }
    // Then intersect the actual incoming definitions across every caller.
    changed = true;
    while (changed) {
        changed = false;
        for (list) |b| {
            if (!b.entry.reached) continue;
            _ = b.flow(list, b.entry);
            changed = b.visit(list, sites, null) or changed;
        }
    }
    for (list) |b| if (b.entry.reached) {
        _ = b.visit(list, sites, sources);
    };
}

// Rotate the possible low bits so bit zero denotes the first byte.
fn permits(bits: u64, first: u32, last: u32) bool {
    return bits == 0 or @ctz(std.math.rotr(u64, bits, first & 63)) <= last - first;
}

// Test the raw address operand, before the non-wrapping instruction
// offset. Intersect the interval and residue domains independently.
fn mayStart(site: *const Site, lo: u32, hi: u32) bool {
    const low = @max(lo, site.address_min);
    const high = @min(hi, site.address_max);
    if (low > high) return false;
    const bits = if (site.address_residues) |r| @as(u64, r[0]) | (@as(u64, r[1]) << 32) else all;
    if (site.address_ranges.len == 0) return permits(bits, low, high);
    for (site.address_ranges) |part| {
        const first = @max(low, part.low);
        const last = @min(high, part.high);
        if (first <= last and permits(bits, first, last)) return true;
    }
    return false;
}

// An intervening write can kill [begin,end) only if some possible
// start reaches begin with its maximum width and lies below end.
pub fn touches(site: *const Site, begin: u32, end: u64) bool {
    if (site.width_max == 0 or site.endMax() <= begin or end <= site.offset) return false;
    const first = @as(u64, begin) + 1 -| (@as(u64, site.offset) + site.width_max);
    return mayStart(site, @intCast(first), @intCast(end - 1 - site.offset));
}

// A reaching write is a fact about the particular bytes consumed.
// Killing an unrelated field of the same initializer cannot change them.
const Definition = struct {
    site: usize,
    low: u32,
    high: u64,
    zero: bool = false,
    loop: bool = false,
};

const Facts = struct {
    high_if_nonzero: []const u32,
    tables: []const ?Table,
};

pub fn analyze(a: A, funcs: anytype, ctx: anytype, starts: []const usize, sites: []Site, pcs: []const usize, addresses: []const u32) !Facts {
    const high_if_nonzero = try a.alloc(u32, sites.len);
    @memset(high_if_nonzero, std.math.maxInt(u32));
    const tables = try a.alloc(?Table, sites.len);
    @memset(tables, null);
    const result = Facts{ .high_if_nonzero = high_if_nonzero, .tables = tables };
    var table_budget: usize = 4_000_000;
    var sources: std.ArrayList(Definition) = .empty;
    const list = try a.alloc(Body, funcs.len);
    @memset(list, .{});
    for (list, funcs, ctx.effects, 0..) |*b, d, fx, i| {
        const code = (d.lowered orelse continue).code.items;
        const g = fx.graph.?;
        b.graph = g;
        b.nonzero_high = high_if_nonzero;
        b.ops = try a.alloc(Op, code.len);
        b.states = try a.alloc(State, g.blocks.len);
        const s = fx.ssa orelse {
            if (code.len != 0) return result;
            continue;
        };
        for (starts[i]..starts[i + 1]) |j| {
            const site = sites[j];
            if (addresses[j] == std.math.maxInt(u32) or !site.write or site.imported_memory) continue;
            if (try Table.collect(a, &d.lowered.?, s, g, pcs[j], &table_budget)) |table| {
                const end = @as(u64, table.low) + table.bytes.len;
                const block = g.blocks[g.block_at[pcs[j]]];
                // Any alias in the initializer itself invalidates the
                // dense sequence, including writes from earlier iterations.
                for (block.start..block.end) |at| {
                    if (at == pcs[j] or !code[at].writesMemory() or code[at].arg != site.memory) continue;
                    const other = for (starts[i]..starts[i + 1]) |other| {
                        if (!sites[other].write or pcs[other] != at) continue;
                        break other;
                    } else break;
                    if (addresses[other] == std.math.maxInt(u32) or touches(&sites[other], table.low, end)) break;
                } else {
                    tables[j] = table;
                    try sources.append(a, .{ .site = j, .low = table.low, .high = end, .loop = true });
                }
                continue;
            }
            if (site.address_min != site.address_max) continue;
            const pc = pcs[j];
            const op = code[pc].op;
            if (Vector.stored(&d.lowered.?, s, pc) != null) {
                const start = @as(u64, site.address_min) + site.offset;
                if (site.width_max == 16 and start + 16 <= 1 << 32)
                    try sources.append(a, .{ .site = j, .low = @intCast(start), .high = start + 16 });
                continue;
            }
            if (op != misc + 8 and op != misc + 10 and op != misc + 11) continue;
            const width = s.uses[pc].z;
            if (width == 0 or width > code.len) continue;
            const value = code[width - 1];
            if (value.op != 65 or value.arg == 0 or value.arg != site.width_max) continue;
            if (@as(u64, site.address_min) + value.arg > 1 << 32) continue;
            const fill = s.uses[pc].y;
            const zero = op == misc + 11 and fill != 0 and fill <= code.len and code[fill - 1].op == 65 and code[fill - 1].arg & 255 == 0;
            try sources.append(a, .{ .site = j, .low = site.address_min, .high = @as(u64, site.address_min) + value.arg, .zero = zero });
        }
    }

    run(list, funcs, ctx, starts, sites, pcs, addresses, sources.items);

    // Reuse the same fixed point on read demands still without a witness.
    // Identical byte ranges share a bit even across different callers.
    // Cap additional work independently of the whole-range analysis.
    var demands: std.array_hash_map.Auto(Definition, void) = .empty;
    defer demands.deinit(a);
    var fuel: usize = 4_000_000;
    reads: for (sites, 0..) |*read, i| {
        if (read.write or read.address_min > read.address_max or read.initializer != null or read.width_max == 0 or read.imported_memory or addresses[i] == std.math.maxInt(u32)) continue;
        const low = @as(u64, read.address_min) + read.offset;
        const high = @as(u64, read.address_max) + read.offset + read.width_max;
        for (sources.items) |def| {
            if (fuel == 0 or demands.count() >= 4096) break :reads;
            fuel -= 1;
            if (sites[def.site].memory != read.memory or low < def.low or high > def.high) continue;
            if (low == def.low and high == def.high) continue;
            try demands.put(a, .{ .site = def.site, .low = @intCast(low), .high = high }, {});
        }
    }
    run(list, funcs, ctx, starts, sites, pcs, addresses, demands.keys());
    return result;
}

fn run(list: []Body, funcs: anytype, ctx: anytype, starts: []const usize, sites: []Site, pcs: []const usize, addresses: []const u32, sources: []const Definition) void {
    var off: usize = 0;
    while (off < sources.len) : (off += @bitSizeOf(Mask)) {
        const chunk = sources[off..][0..@min(@bitSizeOf(Mask), sources.len - off)];
        for (list, funcs, ctx.old, 0..) |*b, d, old, i| {
            b.summary = .{};
            b.entry = if (old.external) .clear else .{};
            const code = (d.lowered orelse continue).code.items;
            @memset(b.ops, .{});
            // This pass tracks the bytes of linear memory, not the
            // lifetime of the allocation that initialized them. A cursor
            // update changes the latter only. A reuse that writes bytes
            // still kills the definition via the ordinary alias check.
            for (code, b.ops) |ins, *op| {
                if (ins.op == 16) op.call = ins.arg;
            }
            for (starts[i]..starts[i + 1]) |j| {
                if (addresses[j] == std.math.maxInt(u32)) continue;
                const op = &b.ops[pcs[j]];
                const site = sites[j];
                if (site.width_max == 0) continue;
                const lo = @as(u64, site.address_min) + site.offset;
                const hi = @as(u64, site.address_max) + site.offset + site.width_max;
                for (chunk, 0..) |source, k| {
                    const def = sites[source.site];
                    if (site.memory != def.memory) continue;
                    const flag = @as(Mask, 1) << @intCast(k);
                    const end = source.high;
                    if (j == source.site and source.loop) {
                        op.effect.full &= ~flag;
                        const g = b.graph.?;
                        b.ops[g.blocks[g.block_at[pcs[j]]].end - 1].completed |= flag;
                    } else if (j == source.site) {
                        op.effect.empty |= flag;
                    } else if (site.write) {
                        if (lo < end and hi > source.low and touches(&site, source.low, end)) op.effect.full &= ~flag;
                    } else if (lo >= source.low and hi <= end) {
                        op.read = j;
                        op.covers |= flag;
                    } else if (source.zero and lo < source.low and hi <= end and @as(u64, site.address_max) + site.offset >= source.low) {
                        op.read = j;
                        op.zero_suffixes |= flag;
                    }
                }
            }
        }
        solve(list, sites, chunk);
    }
}

fn compareSite(a: usize, b: usize) std.math.Order {
    return std.math.order(a, b);
}

const Interval = struct { lo: u32, hi: u32, residues: u64 = all };

fn decode(bytes: []const u8, op: u16) u32 {
    return switch (op) {
        40 => std.mem.readInt(u32, bytes[0..4], .little),
        44 => @bitCast(@as(i32, @as(i8, @bitCast(bytes[0])))),
        45 => bytes[0],
        46 => @bitCast(@as(i32, std.mem.readInt(i16, bytes[0..2], .little))),
        47 => std.mem.readInt(u16, bytes[0..2], .little),
        else => unreachable,
    };
}

// A must-reaching write identifies the bytes, independently of whether
// the address used to fetch them has a known allocation. Decode every
// possible start, including unaligned and overlapping little-endian reads.
fn readRange(site: Site, op: u16, def: Site, body: *const @import("stack_ir.zig"), fx: anytype, pc: usize, segments: []const []const u8, table: ?Table, fuel: *usize) ?Interval {
    const code = body.code.items;
    const width: u32 = switch (op) {
        40 => 4,
        44, 45 => 1,
        46, 47 => 2,
        else => return null,
    };
    if (site.memory != def.memory or site.width_max != width or site.address_min > site.address_max) return null;
    const low = @as(u64, site.address_min) + site.offset;
    const high = @as(u64, site.address_max) + site.offset;
    if (table) |t| {
        if (low < t.low) return null;
        return scanBytes(site, op, t.bytes, low - t.low, high - t.low, width, fuel);
    }
    const base = @as(u64, def.address_min) + def.offset;
    if (low < base or high + width > base + def.width_max) return null;
    const s = fx.ssa orelse return null;
    if (Vector.stored(body, s, pc)) |bytes| {
        var result = Interval{ .lo = std.math.maxInt(u32), .hi = 0 };
        for (@as(usize, @intCast(low - base))..@as(usize, @intCast(high - base + 1))) |start| {
            var min: [4]u8 = undefined;
            var max: [4]u8 = undefined;
            for (bytes[start..][0..width], 0..) |lane, i| {
                min[i] = lane.lo;
                max[i] = lane.hi;
            }
            // Sign extension is monotone in the unsigned order only
            // within one half of the high byte's domain.
            if ((op == 44 or op == 46) and min[width - 1] < 128 and max[width - 1] >= 128) return null;
            result.lo = @min(result.lo, decode(&min, op));
            result.hi = @max(result.hi, decode(&max, op));
        }
        return result;
    }
    const id = s.uses[pc].y;
    if (id == 0 or id > code.len or code[id - 1].op != 65) return null;
    const arg = code[id - 1].arg;
    const ins = code[pc];
    if (ins.op == misc + 11) {
        const value = decode(&@as([4]u8, @splat(@truncate(arg))), op);
        return .{ .lo = value, .hi = value, .residues = @as(u64, 1) << @truncate(value) };
    }
    if (ins.op != misc + 8 or ins.aux >= segments.len) return null;
    const bytes = segments[ins.aux];
    const start = low - def.address_min + arg;
    const end = high - def.address_min + arg;
    return scanBytes(site, op, bytes, start, end, width, fuel);
}

fn scanBytes(site: Site, op: u16, bytes: []const u8, start: u64, end: u64, width: u32, fuel: *usize) ?Interval {
    if (end + width > bytes.len or end - start + 1 > fuel.*) return null;
    const values = bytes[@intCast(start)..@intCast(end + width)];
    const count = values.len - width + 1;
    fuel.* -= count;
    var result = Interval{ .lo = std.math.maxInt(u32), .hi = 0, .residues = 0 };
    for (0..count) |at| {
        const address = site.address_min + @as(u32, @intCast(at));
        if (!mayStart(&site, address, address)) continue;
        const v = decode(values[at..], op);
        result.residues |= @as(u64, 1) << @truncate(v);
        result.lo = @min(result.lo, v);
        result.hi = @max(result.hi, v);
    }
    return if (result.lo <= result.hi) result else null;
}

const Proof = @import("proof.zig");
const Relative = @import("proof_dataflow.zig").Relative;

fn intervalValue(f: Relative) Proof.Value {
    return if (f.low <= f.high) .{ .lo = f.low, .hi = f.high } else .{};
}

fn narrow(f: *Relative, v: Proof.Value) bool {
    const lo = @max(f.low, v.lo);
    const hi = @min(f.high, v.hi);
    if (lo > hi or (lo == f.low and hi == f.high)) return false;
    f.low = lo;
    f.high = hi;
    return true;
}

fn join(x: Proof.Value, y: Proof.Value) Proof.Value {
    return .{ .lo = @min(x.lo, y.lo), .hi = @max(x.hi, y.hi) };
}

// Intersect before arithmetic too. An aligned operand can leave room
// for a variable field even when their sum has no common alignment.
fn constrain(facts: []Relative, residues: []const u64) bool {
    var changed = false;
    for (residues, 0..) |bits, i| {
        if (i >= facts.len) break;
        const fact = &facts[i];
        const lo, const hi = @import("proof_residues.zig").intersect(fact.low, fact.high, bits) orelse continue;
        fact.low = lo;
        fact.high = hi;
        changed = true;
    }
    return changed;
}

// A late caller or load refinement cannot enter a copy cycle by an
// ordinary descending join: the back edge would retain its old bound.
// Reuse the SSA cycle inputs, retaining only a scalar interval. An
// earlier iteration of a definition need not name the same allocation.
const CopyReads = struct {
    code: []const @import("stack_ir.zig").Inst,
    s: @import("ssa_ir.zig"),
    graph: Graph,
    facts: []const Relative,

    fn input(c: CopyReads, id: u32, edge: ?u32) Proof.Value {
        const k = edge orelse return intervalValue(c.facts[id]);
        const v = @import("proof_ranges.zig").edgeInterval(c.code, c.s, c.graph, c.graph.edges[k], id, c.facts);
        return .{ .lo = v.low, .hi = v.high };
    }
};

// Descend from closed intervals. Each transfer intersects an existing
// fact with a consequence of facts already true on every execution.
// A sweep visits shared subexpressions once, including across joins.
// Cutoff only loses precision, even for loop-carried dependencies.
// Use both the join over all predecessors and the independent closure
// from the entering edges. The latter preserves precision after a
// nested loop has widened its own back edge. Dropping a wrapping
// closure here retains the ordinary join.
fn closeLoops(facts: []Relative, g: Graph, s: @import("ssa_ir.zig")) bool {
    if (!g.cyclic) return false;
    var changed = false;
    for (g.blocks, s.blocks, 0..) |b, block, index| {
        if (!b.reachable or index == 0) continue;
        for (block.live) |slot| {
            const header = &facts[block.first + slot];
            const travel = header.boundedTravel() orelse continue;
            var entry: ?Proof.Value = null;
            for (b.incoming) |k| {
                const edge = g.edges[k];
                if (edge.from >= index or !g.blocks[edge.from].reachable) continue;
                const arg = s.argument(g, edge, slot);
                if (arg == 0) {
                    entry = null;
                    break;
                }
                const value = intervalValue(facts[arg]);
                entry = if (entry) |old| join(old, value) else value;
            }
            var v = entry orelse continue;
            const range = travel.expand(v.lo, v.hi) orelse continue;
            v.lo = range.lo;
            v.hi = range.hi;
            changed = narrow(header, v) or changed;
        }
    }
    return changed;
}

pub fn propagate(p: *Proof.State, facts: []Relative, residues: []const u64, code: []const @import("stack_ir.zig").Inst, g: Graph, s: @import("ssa_ir.zig"), side: ?@import("proof_guard_split.zig").Side) void {
    const Affine = @import("proof_affine_interval.zig");
    var fuel: usize = 32768;
    for (0..32) |_| {
        var changed = constrain(facts, residues);
        changed = closeLoops(facts, g, s) or changed;
        const copies = CopyReads{ .code = code, .s = s, .graph = g, .facts = facts };
        for (s.copy_cycles) |cycle| {
            const v = cycle.hull(copies, CopyReads.input) orelse continue;
            for (cycle.targets) |id| changed = narrow(&facts[id], .{ .lo = v.lo, .hi = v.hi }) or changed;
        }
        for (g.blocks, s.blocks, 0..) |b, block, index| {
            if (!b.reachable or b.start == code.len) continue;
            if (side) |branch| if (!branch.alive[index]) continue;
            if (index != 0) for (block.live) |slot| {
                var merged: ?Proof.Value = null;
                for (b.incoming) |k| {
                    const edge = g.edges[k];
                    if (!g.blocks[edge.from].reachable) continue;
                    if (side) |branch| if (!branch.permits(edge)) continue;
                    const arg = s.argument(g, edge, slot);
                    var v = intervalValue(facts[arg]);
                    if (v.lo < v.hi and (edge.kind == .yes or edge.kind == .no)) {
                        const constraint = @import("proof_ranges.zig").edgeInterval(code, s, g, edge, arg, facts);
                        v.intersect(constraint.low, constraint.high);
                    }
                    merged = if (merged) |old| join(old, v) else v;
                }
                const id = block.first + slot;
                if (merged) |v| changed = narrow(&facts[id], v) or changed;
                if (g.cyclic) if (s.copyRoot(id)) |root| {
                    changed = narrow(&facts[id], intervalValue(facts[root])) or changed;
                };
            };
            for (b.start..b.end) |pc| {
                const ins = code[pc];
                const u = s.uses[pc];
                var out: Proof.Value = .{};
                switch (ins.op) {
                    65 => out = .{ .lo = ins.arg, .hi = ins.arg },
                    16 => {
                        for (0..ins.give) |j| {
                            const id: u32 = if (ins.give == 1) @intCast(pc + 1) else @intCast(u.results + j);
                            const result = if (ins.give > 1) s.projections[id - code.len - 1] else null;
                            const order = if (result) |r| r.extremum else u.extremum;
                            const address = if (result) |r| r.address else u.call_address;
                            var v = if (order) |pair|
                                @import("proof_ranges.zig").extremumValue(pair.kind, intervalValue(facts[pair.x]), intervalValue(facts[pair.y]))
                            else if (address) |summary|
                                Affine.call(summary, u.args, facts)
                            else
                                continue;
                            if (address != null) Affine.refine(code, s, g, facts, index, id, &v, &fuel);
                            changed = narrow(&facts[id], v) or changed;
                        }
                        continue;
                    },
                    27 => {
                        const choice = if (side) |branch| branch.choice[pc] else null;
                        if (choice) |taken| {
                            out = intervalValue(facts[if (taken) u.x else u.y]);
                        } else {
                            const cond = intervalValue(facts[u.z]);
                            const left = intervalValue(facts[u.x]);
                            const right = intervalValue(facts[u.y]);
                            out = if (cond.lo != 0) left else if (cond.hi == 0) right else if (@import("ssa_extremum.zig").selection(code, s, @intCast(pc + 1))) |kind|
                                @import("proof_ranges.zig").extremumValue(kind, left, right)
                            else
                                join(left, right);
                        }
                    },
                    103...105 => out = intervalValue(facts[u.x]).bitCount(ins.op),
                    106...118 => {
                        const x = intervalValue(facts[u.x]);
                        const y = intervalValue(facts[u.y]);
                        p.transferInteger(&out, ins.op, x, y, x.lo >= y.hi);
                        if (ins.op == 106 or ins.op == 107 or ins.op == 108 or ins.op == 116)
                            Affine.refine(code, s, g, facts, index, @intCast(pc + 1), &out, &fuel);
                        if (ins.op == 106) {
                            const advance = @import("proof_advance.zig");
                            const block_id: u32 = @intCast(index);
                            const end = advance.limit(code, s, g, facts, block_id, u.x, u.y) orelse
                                advance.limit(code, s, g, facts, block_id, u.y, u.x);
                            if (end) |cap| out.intersect(0, cap);
                        }
                    },
                    else => continue,
                }
                changed = narrow(&facts[pc + 1], out) or changed;
            }
        }
        if (!changed) break;
    }
}

// A guard on a global also constrains a later read of that same
// definition. Follow only mandatory edges, stopping at any possible
// change, including a write between evaluation and the branch.
fn repeatedRead(ctx: anytype, f: usize, code: []const @import("stack_ir.zig").Inst, pc: usize) bool {
    const read = code[pc];
    const fx = ctx.effects[f];
    const g = fx.graph.?;
    const s = fx.ssa.?;
    const row = ctx.relative.?[f];
    const mask = @import("inference.zig").globalBit(read.arg);
    var block = g.block_at[pc];
    var end = pc;
    var bound = Proof.Value{ .hi = row[pc + 1].global_high };
    var incoming: ?Graph.Edge = null;
    for (0..32) |_| {
        const b = g.blocks[block];
        // Use the same edge preimage as a block parameter. A later
        // read sees that value only if the entire interval back to
        // the earlier read is free of writes to the cell.
        while (end > b.start) {
            end -= 1;
            const op = code[end];
            if (op.op == 36 and ctx.aliases[op.arg] & mask != 0 or
                op.op == 16 and ctx.effects[op.arg].changes & mask != 0)
                return narrow(&row[pc + 1], bound);
            if (op.op != 35 or op.aux != 0 or op.arg != read.arg) continue;
            const edge = incoming orelse continue;
            if (edge.kind != .yes and edge.kind != .no) continue;
            const id: u32 = @intCast(end + 1);
            const limit = @import("proof_ranges.zig").edgeInterval(code, s, g, edge, id, row);
            bound.lo = @max(bound.lo, limit.low);
            bound.hi = @min(bound.hi, limit.high);
            // An empty preimage has no interval hull. Retain the separate
            // one-sided implications of unsigned comparisons even then.
            var conditions: [8]@import("ssa_ir.zig").Condition = undefined;
            const rules = s.conditions(g, code, edge, &conditions) orelse continue;
            for (rules) |rule| {
                const order = @import("ssa_order.zig").Comparison.fromCondition(code, s, rule) orelse continue;
                const delta = @as(u32, @intFromBool(order.strict));
                if (id == order.low) bound.hi = @min(bound.hi, row[order.high].high -| delta);
                if (id == order.high) bound.lo = @max(bound.lo, row[order.low].low +| delta);
            }
        }
        if (block == 0 or b.incoming.len != 1) break;
        incoming = g.edges[b.incoming[0]];
        block = incoming.?.from;
        end = g.blocks[block].end;
    }
    return narrow(&row[pc + 1], bound);
}

// A private parameter joins every reachable incoming argument. Return
// slots are independent and must cover every reachable normal exit.
// These are descending refinements of closed facts, never optimistic
// summaries. A recursion cycle or a work limit cannot manufacture a bound.
fn transport(funcs: anytype, ctx: anytype, layout: @import("proof_layout.zig"), dirty: []bool, numeric: *Proof.State) bool {
    const Replay = @import("proof_scalar_slice.zig");
    const rows = ctx.relative.?;
    var changed = false;
    for (funcs, ctx.effects, layout.callers, 0..) |func, fx, callers, f| {
        if (callers.items.len == 0) continue;
        const s = fx.ssa orelse continue;
        const g = fx.graph orelse continue;
        if (!ctx.old[f].external and g.blocks[0].incoming.len == 0) {
            params: for (func.params, 0..) |ty, slot| {
                if (ty != 0x7f) continue;
                var merged: ?Proof.Value = null;
                for (callers.items) |call| {
                    const caller = ctx.effects[call.caller].ssa orelse continue :params;
                    const args = caller.uses[call.pc].args;
                    if (slot >= args.len or args[slot] == 0) continue :params;
                    const v = intervalValue(rows[call.caller][args[slot]]);
                    merged = if (merged) |old| join(old, v) else v;
                }
                if (narrow(&rows[f][s.phi_start + slot], merged orelse continue)) {
                    dirty[f] = true;
                    changed = true;
                }
            }
        }
        results: for (func.results, 0..) |ty, slot| {
            if (ty != 0x7f) continue;
            var merged: ?Proof.Value = null;
            for (g.blocks[g.blocks.len - 1].incoming) |k| {
                const edge = g.edges[k];
                if (!g.blocks[edge.from].reachable) continue;
                const id = s.returnValue(edge, func.results.len, slot) orelse continue :results;
                if (id == 0) continue :results;
                const v = intervalValue(rows[f][id]);
                merged = if (merged) |old| join(old, v) else v;
            }
            const value = merged orelse continue;
            for (callers.items) |call| {
                const caller = ctx.effects[call.caller].ssa orelse continue;
                const id = if (func.results.len == 1) call.pc + 1 else caller.uses[call.pc].results + slot;
                var precise = value;
                const dest = &rows[call.caller][id];
                if (dest.low < dest.high and value.lo < value.hi) {
                    const frame = Replay.Call{ .caller = call.caller, .pc = call.pc, .parent = null };
                    var replay = Replay{ .ctx = ctx, .numeric = numeric, .fuel = 128 };
                    if (replay.resultAtCall(funcs, f, slot, frame, 16)) |v| {
                        const lo = @max(value.lo, v.lo);
                        const hi = @min(value.hi, v.hi);
                        if (lo <= hi) precise = .{ .lo = lo, .hi = hi };
                    }
                }
                if (narrow(dest, precise)) {
                    dirty[call.caller] = true;
                    changed = true;
                }
            }
        }
    }
    return changed;
}

fn refineReads(a: A, seeds: *Residues.Constraints, effects: []Effect, funcs: anytype, ctx: anytype, starts: []const usize, sites: []const Site, pcs: []const usize, facts: Facts, dirty: []bool) !bool {
    const relative = ctx.relative orelse return false;
    var changed = false;

    var fuel: usize = 1 << 20;
    for (funcs, 0..) |func, f| {
        const code = (func.lowered orelse continue).code.items;
        const fx = ctx.effects[f];
        if (fx.graph == null or fx.ssa == null) continue;
        for (starts[f]..starts[f + 1]) |j| {
            const site = sites[j];
            const init = site.initializer orelse continue;
            const pc = pcs[j];
            const owner = std.sort.upperBound(usize, starts, init, compareSite) - 1;
            const body = funcs[owner].lowered orelse continue;
            const range = readRange(site, code[pc].op, sites[init], &body, ctx.effects[owner], pcs[init], ctx.segments, facts.tables[init], &fuel) orelse continue;
            if (pc + 1 >= relative[f].len) continue;
            const fact = &relative[f][pc + 1];
            if (range.lo > fact.high or range.hi < fact.low) continue;
            try seeds.restrict(f, fx.residues, pc + 1, range.residues);
            if (range.lo <= fact.low and range.hi >= fact.high) continue;
            fact.low = @max(fact.low, range.lo);
            fact.high = @min(fact.high, range.hi);
            dirty[f] = true;
            changed = true;
        }
    }
    for (relative, ctx.effects, 0..) |row, fx, f| {
        for (row, 0..) |value, id| {
            try seeds.restrict(f, fx.residues, id, Residues.Constraints.interval(value.low, value.high));
        }
    }
    if (seeds.pending) {
        seeds.pending = false;
        const roots = try a.alloc(bool, funcs.len);
        for (roots, ctx.old) |*root, summary| root.* = summary.external;
        try Residues.inferConstrained(a, funcs, effects, roots, ctx.initial, seeds.rows);
        for (relative, effects, dirty) |row, fx, *pending| {
            if (constrain(row, fx.residues)) {
                pending.* = true;
                changed = true;
            }
        }
    }
    return changed;
}

// Reuse the ordinary scalar transfer functions for arithmetic and joins.
// Keep pointer identity, record boundaries, lifetime and alias checks
// independent of these numeric facts. Never use the refined access to
// prove that the initializing write reaches its own input.
pub fn refine(a: A, r: anytype, funcs: anytype, memories: anytype, ctx: anytype, layout: @import("proof_layout.zig"), live: *const @import("proof_reachability.zig"), starts: []const usize, pcs: []const usize, addresses: []const u32, resolved: []u32, frames: anytype, facts: Facts, seeds: *Residues.Constraints, effects: []Effect) !void {
    const high_if_nonzero = facts.high_if_nonzero;
    const relative = ctx.relative orelse return;
    const sites = r.sites.items;
    const dirty = try a.alloc(bool, funcs.len);
    @memset(dirty, false);
    for (funcs, 0..) |func, f| {
        const code = (func.lowered orelse continue).code.items;
        const fx = ctx.effects[f];
        if (fx.graph == null or fx.ssa == null) continue;
        dirty[f] = constrain(relative[f], fx.residues);
        if (layout.complete) {
            const head = starts[f];
            const stop = starts[f + 1];
            dirty[f] = @import("proof_zero_tail.zig").refine(fx.graph.?, fx.ssa.?, code, pcs[head..stop], high_if_nonzero[head..stop], relative[f], fx.residues) or dirty[f];
        }
        dirty[f] = closeLoops(relative[f], fx.graph.?, fx.ssa.?) or dirty[f];
        for (code, 0..) |ins, pc| {
            // Ordered projections can close a clipped increment even if
            // no residue or memory fact changed in this function.
            if (ins.op == 27 or ins.op == 106 or ins.op == 107 or (ins.op == 16 and ins.give > 0)) dirty[f] = true;
            if (ins.op == 35 and ins.aux == 0 and fx.graph.?.blocks[fx.graph.?.block_at[pc]].reachable)
                dirty[f] = repeatedRead(ctx, f, code, pc) or dirty[f];
        }
    }
    _ = try refineReads(a, seeds, effects, funcs, ctx, starts, sites, pcs, facts, dirty);
    var numeric = try Proof.State.init(r, "", 0, 0);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (funcs, ctx.effects, 0..) |d, fx, f| {
        const s = fx.ssa orelse continue;
        const graph = fx.graph orelse continue;
        _ = scratch.reset(.retain_capacity);
        const start = starts[f];
        const end = starts[f + 1];
        if (graph.cyclic) dirty[f] = try @import("proof_loop_partition.zig").refine(scratch.allocator(), &numeric, funcs, ctx, f) or dirty[f];
        dirty[f] = try @import("proof_guard_split.zig").refine(scratch.allocator(), &numeric, relative[f], fx.residues, d.lowered.?.code.items, graph, s, .{
            .pcs = pcs[start..end],
            .addresses = addresses[start..end],
            .resolved = resolved[start..end],
            .sites = sites[start..end],
            .output = r.a,
            .base = frames[f].base,
        }) or dirty[f];
    }
    if (layout.complete) try @import("proof_point_values.zig").refine(a, r, funcs, memories, ctx, layout, live, dirty, starts, pcs, addresses, frames);
    const globals = try @import("proof_global_reaching.zig").init(a, funcs, ctx, layout, live);
    _ = globals.refine(ctx, dirty);
    try @import("proof_recurrence.zig").refine(a, funcs, ctx, layout, globals, dirty);
    if (layout.complete) try @import("proof_call_partition.zig").refine(scratch.allocator(), &numeric, funcs, ctx, layout, starts, dirty, r, pcs, addresses, frames);
    // Numeric propagation can separate a store previously thought to
    // clobber an initializer. Recompute reaching definitions only from
    // completed rounds. A read cannot contribute its own candidate bound.
    for (0..3) |round| {
        if (round != 0) {
            _ = scratch.reset(.retain_capacity);
            const next = try analyze(scratch.allocator(), funcs, ctx, starts, sites, pcs, addresses);
            if (!try refineReads(a, seeds, effects, funcs, ctx, starts, sites, pcs, next, dirty)) break;
        }
        for (0..32) |_| {
            for (dirty, ctx.effects, 0..) |*pending, fx, f| {
                if (!pending.*) continue;
                pending.* = false;
                const s = fx.ssa orelse continue;
                if (layout.complete and fx.graph.?.cyclic) {
                    _ = scratch.reset(.retain_capacity);
                    try @import("proof_walk_window.zig").refineDistances(scratch.allocator(), ctx, f, funcs[f].lowered.?.code.items);
                }
                propagate(&numeric, relative[f], fx.residues, funcs[f].lowered.?.code.items, fx.graph.?, s, null);
            }
            if (!layout.complete) break;
            const changed = transport(funcs, ctx, layout, dirty, &numeric);
            if (!globals.refine(ctx, dirty) and !changed) break;
        }
        var narrowed = false;
        for (ctx.effects, 0..) |fx, f| {
            if (fx.ssa == null) continue;
            // Prefix proofs may use bounds from an earlier byte read. Recheck
            // in temporal order, never using an unproved candidate as input.
            if (round == 0 and layout.complete and fx.graph.?.cyclic) {
                for (0..4) |_| {
                    _ = scratch.reset(.retain_capacity);
                    if (!try @import("proof_byte_prefix.zig").refine(scratch.allocator(), r, funcs, ctx, starts, pcs, f)) break;
                    propagate(&numeric, relative[f], fx.residues, funcs[f].lowered.?.code.items, fx.graph.?, fx.ssa.?, null);
                }
            }
            for (starts[f]..starts[f + 1]) |j| {
                const site = &sites[j];
                if (addresses[j] == std.math.maxInt(u32) or site.address_min >= site.address_max) continue;
                const id = addresses[j] - frames[f].base;
                const result = intervalValue(relative[f][id]);
                if (result.lo > site.address_max or result.hi < site.address_min) continue;
                const hi = @min(site.address_max, result.hi);
                const lo = @max(site.address_min, result.lo);
                if (site.end_bound) |limit| {
                    if (lo > limit) continue;
                    site.end_bound = @min(limit, @as(u64, hi) + site.width_max);
                }
                narrowed = narrowed or lo > site.address_min or hi < site.address_max;
                site.address_min = lo;
                site.address_max = hi;
            }
        }
        if (!narrowed) break;
    }
}
