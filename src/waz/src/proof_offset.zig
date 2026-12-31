//! Check an affine address at its use and, when necessary, on each
//! incoming SSA edge. Substituting all block arguments together preserves
//! correlations lost by joining the intervals of individual arguments.
const std = @import("std");
const misc = @import("opcode.zig").misc;
const Address = @import("ssa_address.zig");
const Flow = @import("proof_dataflow.zig");
const Graph = @import("flow_ir.zig");
const Site = @import("proof_report.zig").Site;
const Value = @import("proof.zig").Value;
const word: i128 = 1 << 32;

// A signed representative of each coefficient gives the same low word.
// Six products and a bias fit in i128. The instruction's offset and width
// are deliberately kept outside this modular arithmetic.
const Interval = struct {
    lo: i128,
    hi: i128,

    fn add(x: *Interval, scale: u32, lo: u32, hi: u32) void {
        const k: i128 = @as(i32, @bitCast(scale));
        x.lo += k * if (k < 0) @as(i128, hi) else lo;
        x.hi += k * if (k < 0) @as(i128, lo) else hi;
    }

    fn upper(x: Interval) u32 {
        if (@divFloor(x.lo, word) != @divFloor(x.hi, word)) return std.math.maxInt(u32);
        return @intCast(@mod(x.hi, word));
    }
};

const Check = struct {
    s: Flow,
    globals: []const Value,
    memory: u32,
    capacity: u64,
    required: u64 = 0,
    finish: u64,
    budget: u8 = 48,

    fn bounds(c: *const Check, id: u32, edge: ?Graph.Edge) Flow.Bounds {
        if (id >= Address.global_tag) {
            const v = c.globals[id - Address.global_tag];
            var b = Flow.Bounds{ .lo = v.lo, .hi = v.hi };
            if (v.span) |span| b.include(span.memory, span.bytes);
            return b;
        }
        // On the access itself only definition-time facts are valid.
        // All instructions in a predecessor have already completed.
        return if (edge) |e| c.s.edgeValue(e, id) else c.s.bounds[id];
    }

    fn covers(c: *Check, a: Address, edge: ?Graph.Edge) bool {
        var x = Interval{ .lo = a.bias, .hi = a.bias };
        var values: [a.terms.len]Flow.Bounds = undefined;
        for (a.terms[0..a.len], 0..) |term, i| {
            const b = c.bounds(term.id, edge);
            values[i] = b;
            x.add(term.scale, b.lo, b.hi);
        }
        const end = x.upper() + c.finish;
        if (end <= c.capacity) {
            c.required = @max(c.required, end);
            return true;
        }
        // Each unit coefficient can serve as a physical base. A wrap
        // when adding an unsigned offset can only lower the address.
        for (a.terms[0..a.len], 0..) |term, i| {
            const b = values[i];
            if (term.scale != 1 or b.memory != c.memory or b.room < c.finish) continue;
            const delta = Interval{ .lo = x.lo - b.lo, .hi = x.hi - b.hi };
            if (delta.upper() + c.finish <= b.room) return true;
        }
        return false;
    }

    fn visit(c: *Check, block: usize, a: Address, edge: ?Graph.Edge, depth: u8) bool {
        if (c.budget == 0) return false;
        c.budget -= 1;
        if (c.covers(a, edge)) return true;
        if (block == 0 or depth == 0 or a.len == 0) return false;
        const s = c.s;
        var seen = false;
        for (s.graph.blocks[block].incoming) |i| {
            const e = s.graph.edges[i];
            if (!s.graph.blocks[e.from].reachable) continue;
            const prev = a.incoming(s.code, s.ssa, s.graph, e) catch return false;
            if (!c.visit(e.from, prev, e, depth - 1)) return false;
            seen = true;
        }
        return seen;
    }
};

pub fn discharge(s: Flow, globals: []const Value, pc: usize, sites: []Site) void {
    const ins = s.code[pc];
    const use = s.ssa.uses[pc];
    const copy = ins.op == misc + 10;
    if (sites.len != @as(usize, if (copy) 2 else 1) or sites[0].memory != ins.arg) return;
    if (copy and sites[1].memory != ins.aux) return;
    if ((copy or ins.op == misc + 8 or ins.op == misc + 11) and use.z == 0) return;
    for (sites, 0..) |*site, i| {
        if (site.status != .unproven) continue;
        const id = if (i == 0) use.x else use.y;
        const a = Address.init(s.code, s.ssa, id, 0) catch continue;
        var check = Check{
            .s = s,
            .globals = globals,
            .memory = site.memory,
            .capacity = @as(u64, site.known_pages) << 16,
            .finish = @as(u64, site.offset) + site.width_max,
        };
        if (check.visit(s.graph.block_at[pc], a, null, 8)) {
            site.status = .dominated;
            site.query = null;
            site.query_skip = null;
            if (check.required > @as(u64, site.initial_pages) << 16)
                site.established_pages = site.known_pages;
        }
    }
}

test "affine hull reduces only after excluding a word boundary" {
    const expect = std.testing.expectEqual;
    var x = Interval{ .lo = 20, .hi = 20 };
    x.add(0xffff_fffc, 1, 5);
    try expect(16, x.upper());
    x.add(0xffff_ffff, 0, 1);
    try expect(std.math.maxInt(u32), x.upper());
    var y = Interval{ .lo = word - 4, .hi = word - 4 };
    y.add(4, 1, 7);
    try expect(24, y.upper());
    const z = Interval{ .lo = -word, .hi = 3 - word };
    try expect(3, z.upper());
}
