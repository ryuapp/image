//! Evaluate canonical i32 sums only after binding all terms on the
//! same edge. A result is a numeric interval, never an object identity.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const Relative = @import("proof_dataflow.zig").Relative;
const Value = @import("proof.zig").Value;

pub const Arc = struct {
    first: u32,
    width: u32 = 0,

    // Pick the shorter of the two signed representatives. The origin
    // wraps modulo 2^32, but the total distance must not wrap.
    pub fn add(a: *Arc, scale: u32, low: u32, high: u32) bool {
        if (low > high) return false;
        const negative = scale > std.math.maxInt(i32);
        const step = if (negative) 0 -% scale else scale;
        const length = std.math.mul(u32, step, high - low) catch return false;
        a.width = std.math.add(u32, a.width, length) catch return false;
        a.first +%= scale *% if (negative) high else low;
        return true;
    }

    pub fn ceiling(a: Arc) ?u32 {
        return std.math.add(u32, a.first, a.width) catch null;
    }

    fn hull(a: Arc) Value {
        // A wrapped arc includes both unsigned extrema.
        return .{ .lo = a.first, .hi = a.ceiling() orelse return .{} };
    }
};

fn evaluate(form: Address, facts: []const Relative, globals: []const Value) ?Arc {
    var a = Arc{ .first = form.bias };
    for (form.terms[0..form.len]) |t| {
        if (t.id >= Address.global_tag) {
            const index = t.id - Address.global_tag;
            if (index >= globals.len) return null;
            const b = globals[index];
            if (!a.add(t.scale, b.lo, b.hi)) return null;
        } else {
            if (t.id == 0 or t.id >= facts.len) return null;
            const b = facts[t.id];
            if (!a.add(t.scale, b.low, b.high)) return null;
        }
    }
    return a;
}

fn interval(form: Address, facts: []const Relative) Value {
    return (evaluate(form, facts, &.{}) orelse return .{}).hull();
}

// A late caller bound may be stronger than the union over calls. Keep
// the actual values as atoms here, even if later expansion would take
// them through an invariant global with no local interval.
pub fn call(summary: *const Address.Summary, args: []const u32, facts: []const Relative) Value {
    var a = Arc{ .first = summary.result.bias };
    for (summary.result.terms[0..summary.result.len]) |t| {
        const slot = t.id -% summary.first;
        if (t.id >= Address.global_tag or slot >= args.len or args[slot] == 0) return .{};
        const b = facts[args[slot]];
        if (!a.add(t.scale, b.low, b.high)) return .{};
    }
    return a.hull();
}

pub fn refine(code: []const Inst, s: SSA, g: Graph, facts: []const Relative, block: usize, id: u32, out: *Value, fuel: *usize) void {
    if (fuel.* == 0 or out.lo == out.hi) return;
    fuel.* -= 1;
    const form = Address.init(code, s, id, 0) catch return;
    const local = interval(form, facts);
    out.intersect(local.lo, local.hi);
    if (form.len < 2 or block == 0 or out.lo == out.hi) return;
    // Even unrelated block arguments can have correlated predecessors.
    // Rewrite the complete sum before projecting any operand to a range.
    var joined: ?Value = null;
    for (g.blocks[block].incoming) |k| {
        const e = g.edges[k];
        if (!g.blocks[e.from].reachable) continue;
        if (fuel.* < form.len) return;
        fuel.* -= form.len;
        const before = form.incoming(code, s, g, e) catch return;
        const value = interval(before, facts);
        if (joined) |*both| {
            both.lo = @min(both.lo, value.lo);
            both.hi = @max(both.hi, value.hi);
        } else joined = value;
        if (joined.?.lo <= out.lo and joined.?.hi >= out.hi) return;
    }
    if (joined) |v| out.intersect(v.lo, v.hi);
}

const Ranges = @import("proof_ranges.zig");

const Paths = struct {
    s: SSA,
    graph: Graph,
    code: []const Inst,
    facts: []const Relative,
    globals: []const Value,
    fuel: usize = 256,
    result: Ranges.Set = .{},

    // Give up at a whole frontier, never at one forgotten predecessor.
    // A stopped walk always includes the range at the point where we
    // stopped, including a loop header's previously closed interval.
    fn visit(paths: *Paths, block: usize, form: Address, remaining: usize) void {
        const arc = evaluate(form, paths.facts, paths.globals);
        if (block != 0 and remaining != 0 and form.len != 0 and (arc == null or arc.?.width != 0)) {
            var any = false;
            for (paths.graph.blocks[block].incoming) |k| {
                const e = paths.graph.edges[k];
                if (!paths.graph.blocks[e.from].reachable) continue;
                if (paths.fuel < form.len) break;
                paths.fuel -= form.len;
                const before = form.incoming(paths.code, paths.s, paths.graph, e) catch break;
                paths.visit(e.from, before, remaining - 1);
                any = true;
            } else {
                if (any) return;
            }
        }
        if (arc) |a| {
            paths.result.wrap(a.first, @as(u64, a.first) + a.width);
        } else paths.result = Ranges.Set.single(0, std.math.maxInt(u32));
    }
};

pub fn publish(a: std.mem.Allocator, ctx: @import("inference.zig").Context, code: []const Inst, f: usize, pc: usize, id: u32, site: *@import("proof_report.zig").Site) !void {
    if (site.address_min == site.address_max) return;
    const s = ctx.effects[f].ssa orelse return;
    const g = ctx.effects[f].graph orelse return;
    const facts = (ctx.relative orelse return)[f];
    const form = Address.init(code, s, id, 0) catch return;
    var paths = Paths{ .s = s, .graph = g, .code = code, .facts = facts, .globals = ctx.globals };
    paths.visit(g.block_at[pc], form, 12);
    try Ranges.publish(a, site, paths.result);
}

test "affine interval widths never wrap and negative coefficients reverse extrema" {
    const max = std.math.maxInt(u32);
    var a = Arc{ .first = 2 };
    try std.testing.expect(a.add(max, 1, 5));
    try std.testing.expectEqual(max - 2, a.first);
    try std.testing.expectEqual(4, a.width);
    try std.testing.expectEqual(0, a.hull().lo);
    try std.testing.expectEqual(max, a.hull().hi);
    try std.testing.expect(!a.add(1, 0, max));
    try std.testing.expect(!a.add(0x80000000, 0, 2));
    var b = Arc{ .first = 100 };
    try std.testing.expect(b.add(0 -% @as(u32, 3), 7, 10));
    try std.testing.expect(b.add(0, 0, max));
    try std.testing.expectEqual(70, b.hull().lo);
    try std.testing.expectEqual(79, b.hull().hi);
}
