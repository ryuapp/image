//! Bound a monotone SSA induction by a second invariant address. Both
//! endpoints are obligations on the same live view. A comparison cannot
//! manufacture a view or allow an unsigned step to wrap.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Context = @import("inference.zig").Context;
const Cursor = @import("proof_cursor.zig");
const Need = Cursor.Need;
const Facts = @import("proof_dataflow.zig").Relative;

fn increment(code: []const Inst, s: SSA, id: u32, next: u32) ?i32 {
    const op = code[next - 1].op;
    if (op != 106 and op != 107) return null;
    const u = s.uses[next - 1];
    const distance = if (u.x == id) u.y else if (op == 106 and u.y == id) u.x else return null;
    if (distance == 0 or distance >= next or code[distance - 1].op != 65) return null;
    const k = code[distance - 1].arg;
    return @bitCast(if (op == 106) k else 0 -% k);
}

fn ordered(value: Facts, shift: i64) bool {
    return value.low <= value.high and shift >= -@as(i64, value.low) and shift <= std.math.maxInt(u32) - value.high;
}

const Stop = struct { id: u32, adjustment: i64 };

// Normalize the condition on the new value, never on the previous
// iteration's cursor. Strict comparisons constrain the inclusive bound.
fn bound(code: []const Inst, s: SSA, condition: SSA.Condition, next: u32, increasing: bool) ?Stop {
    const u = s.uses[condition.id - 1];
    const op = code[condition.id - 1].op;
    const forward = switch (op) {
        73, 77 => condition.taken,
        75, 79 => !condition.taken,
        else => return null,
    };
    const left = forward == increasing;
    if ((if (left) u.x else u.y) != next) return null;
    const strict = (op == 73 or op == 75) == condition.taken;
    return .{ .id = if (left) u.y else u.x, .adjustment = if (!strict) 0 else if (increasing) -1 else 1 };
}

// Only a single fixed view may use this rule. Its recorded span takes
// the hull of the entry and limit, including every intermediate byte.
pub fn enqueue(q: *Cursor, ctx: Context, code: []const Inst, n: Need) !bool {
    if (n.block == 0 or n.until == null or n.start == null) return false;
    const s = ctx.effects[n.f].ssa.?;
    const g = ctx.effects[n.f].graph.?;
    const b = g.blocks[n.block];
    if (n.id < s.blocks[n.block].first or b.incoming.len != 2) return false;
    var entry: Graph.Edge = undefined;
    var latch: Graph.Edge = undefined;
    var has_entry = false;
    var has_latch = false;
    for (b.incoming) |key| {
        const edge = g.edges[key];
        if (edge.from == n.block) {
            latch = edge;
            has_latch = true;
        } else if (edge.from < n.block and g.blocks[edge.from].reachable) {
            entry = edge;
            has_entry = true;
        }
    }
    if (!has_latch or !has_entry) return false;
    const next = s.edgeValue(g, latch, n.id) orelse return false;
    if (next <= b.start or next > b.end) return false;
    const step = increment(code, s, n.id, next) orelse return false;
    const facts = (ctx.relative orelse return false)[n.f];
    if (step == 0 or !ordered(facts[n.id], step) or !ordered(facts[n.id], n.displacement)) return false;
    var conditions: [8]SSA.Condition = undefined;
    for (s.conditions(g, code, latch, &conditions) orelse return false) |condition| {
        const limit = bound(code, s, condition, next, step > 0) orelse continue;
        const same = s.edgeValue(g, latch, limit.id) orelse continue;
        if (same != limit.id) continue;
        const shift = std.math.add(i64, n.displacement, limit.adjustment) catch continue;
        if (!ordered(facts[same], shift)) continue;
        var initial = n.at(s.edgeValue(g, entry, n.id) orelse continue);
        initial.block = entry.from;
        initial.until = g.blocks[entry.from].end;
        initial.phase = .{};
        var last = initial.at(s.edgeValue(g, entry, limit.id) orelse continue);
        last.displacement = shift;
        // Any call or rebinding on the back edge may invalidate the
        // view. Retain the entire body for the ordinary lifetime check.
        var body = n;
        body.until = b.end;
        if (!try q.segment(ctx, body, b.start)) return false;
        try q.push(initial);
        try q.push(last);
        return true;
    }
    return false;
}
