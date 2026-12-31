//! Re-evaluate stable SSA words in disjoint unsigned intervals. Only
//! facts valid on all paths that reach a use survive the join.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Relative = @import("proof_dataflow.zig").Relative;
const Storage = @import("proof_storage.zig");
const Domain = @import("proof_guard_domain.zig");
const Test = Domain.Test;
const Ranges = @import("proof_ranges.zig");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;

pub const Side = struct {
    alive: []bool,
    branch: []?bool,
    choice: []?bool,

    fn allocate(a: A, g: Graph, n: usize) !Side {
        return .{ .alive = try a.alloc(bool, g.blocks.len), .branch = try a.alloc(?bool, g.blocks.len), .choice = try a.alloc(?bool, n) };
    }
    pub fn permits(side: Side, edge: Graph.Edge) bool {
        if (!side.alive[edge.from]) return false;
        const taken = side.branch[edge.from] orelse return true;
        return switch (edge.kind) {
            .yes => taken,
            .no => !taken,
            else => true,
        };
    }
    fn trace(side: Side, g: Graph, s: SSA, code: []const Inst, part: Domain.Part, queue: []u32) void {
        @memset(side.alive, false);
        @memset(side.choice, null);
        side.alive[0] = true;
        queue[0] = 0;
        var count: usize = 1;
        var cursor: usize = 0;
        while (cursor < count) : (cursor += 1) {
            const b = queue[cursor];
            const block = g.blocks[b];
            side.branch[b] = part.decide(Test.identify(s, g, code, s.blocks[b].condition));
            for (block.start..block.end) |pc| if (code[pc].op == 27) {
                side.choice[pc] = part.decide(Test.identify(s, g, code, s.uses[pc].z));
            };
            for (block.outgoing) |edge| {
                if (side.alive[edge.to] or !side.permits(edge)) continue;
                queue[count] = edge.to;
                count += 1;
                side.alive[edge.to] = true;
            }
        }
    }
};

const Work = std.array_hash_map.Auto(SSA.BlockValue, void);
const Unknown = std.math.maxInt(u32);

const Observation = struct {
    ranges: Ranges.Set = .{},
    // Zero means no feasible use yet. Unknown is absorbing: any
    // ambiguous path prevents substituting a typed address.
    root: u32 = 0,

    fn relocation(a: A, g: Graph, s: SSA, code: []const Inst, side: Side, b: u32, id: u32, work: *Work, fuel: *usize) !?u32 {
        if (s.copyRoot(id)) |src| {
            if (src > code.len or code[src - 1].op != 27) return null;
        }
        work.clearRetainingCapacity();
        try work.put(a, .{ .id = id, .block = b }, {});
        var leaf: ?u32 = null;
        var cursor: usize = 0;
        while (cursor < work.count()) : (cursor += 1) {
            if (fuel.* == 0) return null;
            fuel.* -= 1;
            const node = work.keys()[cursor];
            if (node.id >= s.phi_start) {
                if (node.block == 0) return null;
                var incoming = false;
                for (g.blocks[node.block].incoming) |k| {
                    const edge = g.edges[k];
                    if (!side.permits(edge)) continue;
                    const arg = s.edgeValue(g, edge, node.id) orelse return null;
                    try work.put(a, .{ .id = arg, .block = edge.from }, {});
                    incoming = true;
                }
                if (!incoming) return null;
                continue;
            }
            if (node.id == 0 or node.id > code.len) return null;
            const i = node.id - 1;
            const ins = code[i];
            if (ins.op == 27) {
                const use = s.uses[i];
                const picked = side.choice[i];
                if (picked != false) try work.put(a, .{ .id = use.x, .block = node.block }, {});
                if (picked != true) try work.put(a, .{ .id = use.y, .block = node.block }, {});
                continue;
            }
            if (ins.op != 65 or ins.object == null or (leaf != null and leaf != node.id)) return null;
            leaf = node.id;
        }
        return leaf;
    }
};

pub const Operands = struct {
    pcs: []const usize,
    addresses: []const u32,
    resolved: []u32,
    sites: []Report.Site,
    output: A,
    base: u32,

    fn observe(ops: Operands, a: A, g: Graph, s: SSA, code: []const Inst, side: Side, facts: []const Relative, results: []Observation, work: *Work, fuel: *usize) !void {
        for (ops.addresses, ops.pcs, ops.resolved, results) |addr, pc, resolved, *out| {
            if (addr == Unknown) continue;
            const id = addr - ops.base;
            if (id == 0 or id >= s.size) continue;
            const b = g.block_at[pc];
            if (!side.alive[b]) continue;
            const fact = facts[id];
            const range = if (fact.low <= fact.high) Ranges.Set.single(fact.low, fact.high) else Ranges.top;
            var ignored = false;
            out.ranges.merge(range, .{ .low = 0, .high = std.math.maxInt(u32) }, &ignored);
            if (addr != resolved or out.root == Unknown) continue;
            const root = try Observation.relocation(a, g, s, code, side, b, id, work, fuel) orelse Unknown;
            out.root = if (out.root == 0 or out.root == root) root else Unknown;
        }
    }

    fn publish(ops: Operands, results: []const Observation) !void {
        for (ops.addresses, ops.resolved, ops.sites, results) |addr, *resolved, *site, out| {
            if (out.ranges.len > 1) try Ranges.publish(ops.output, site, out.ranges);
            if (resolved.* == addr and out.root != 0 and out.root != Unknown) resolved.* = ops.base + out.root;
        }
    }
};

const Hull = struct {
    low: u32 = std.math.maxInt(u32),
    high: u32 = 0,

    fn include(h: *Hull, fact: Relative) void {
        if (fact.low > fact.high) {
            h.* = .{ .low = 0, .high = std.math.maxInt(u32) };
            return;
        }
        h.low = @min(h.low, fact.low);
        h.high = @max(h.high, fact.high);
    }
};

pub fn refine(a: A, p: *@import("proof.zig").State, facts: []Relative, residues: []const u64, code: []const Inst, g: Graph, s: SSA, operands: Operands) !bool {
    if (facts.len == 0 or g.blocks[0].incoming.len != 0) return false;
    var d = Domain{};
    for (code, 0..) |ins, pc| {
        const cond = switch (ins.op) {
            4, 13 => s.blocks[g.block_at[pc]].condition,
            27 => s.uses[pc].z,
            else => continue,
        };
        d.record(Test.identify(s, g, code, cond) orelse continue);
    }
    if (d.len == 0) return false;
    const side = try Side.allocate(a, g, code.len);
    const queue = try a.alloc(u32, g.blocks.len);
    const local = try a.alloc(Relative, facts.len);
    const hulls = try a.alloc(Hull, facts.len);
    const results = try a.alloc(Observation, operands.pcs.len);
    var work: Work = .empty;
    defer work.deinit(a);
    var changed = false;
    // Reuse a single scratch state regardless of the number of cuts.
    // A split narrows one immutable word. Other words retain their
    // unconditional bounds until a complete partition has been joined.
    for (d.tests[0..d.len], 0..) |key, i| {
        const arg = facts[key.arg];
        var cuts = d.split(i, arg.low, arg.high) orelse continue;
        @memset(hulls, .{});
        @memset(results, .{});
        var fuel: usize = 4096;
        while (cuts.next()) |part| {
            side.trace(g, s, code, part, queue);
            @memcpy(local, facts);
            local[part.arg].low = part.low;
            local[part.arg].high = part.high;
            Storage.propagate(p, local, residues, code, g, s, side);
            try operands.observe(a, g, s, code, side, local, results, &work, &fuel);
            for (g.blocks, s.blocks, side.alive) |b, block, alive| {
                if (!alive or b.start == code.len) continue;
                for (block.live) |slot| hulls[block.first + slot].include(local[block.first + slot]);
                for (b.start..b.end) |pc| if (code[pc].give == 1) {
                    hulls[pc + 1].include(local[pc + 1]);
                };
            }
        }
        try operands.publish(results);
        for (facts, hulls) |*fact, h| {
            const lo = @max(h.low, fact.low);
            const hi = @min(h.high, fact.high);
            if (lo > hi or (lo == fact.low and hi == fact.high)) continue;
            fact.low = lo;
            fact.high = hi;
            changed = true;
        }
    }
    return changed;
}
