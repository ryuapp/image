//! Finite paths through loop phis. A bound here limits consecutive uses
//! of one backedge, never the number of distinct addresses in a loop.
//! All calculations have WebAssembly i32 semantics, including wraparound.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Address = @import("ssa_address.zig");
const Inst = @import("stack_ir.zig").Inst;
const unknown = std.math.maxInt(u32) - 1;
pub const unvisited = std.math.maxInt(u32);

pub const Progress = struct {
    header: u32 = 0,
    laps: u32 = 0,

    // The same demand reached with fewer laps already accounted for
    // subsumes one with a tighter limit, but never the reverse.
    pub fn covers(p: Progress, other: Progress) bool {
        return p.laps == 0 or (p.header == other.header and p.laps <= other.laps);
    }

    pub fn prior(p: Progress, graph: Graph, ssa: SSA, code: []const Inst, limits: []u32, edge: Graph.Edge) ?Progress {
        if (edge.from < edge.to) return if (edge.from < p.header) .{} else p;
        const slot = &limits[edge.to];
        if (slot.* == unvisited) slot.* = limit(graph, ssa, code, edge) orelse unknown;
        if (slot.* == unknown) return .{};
        // Crossing a different backedge can start a fresh invocation
        // of this loop. Forget the enclosing count in that case.
        const n = if (p.header == edge.to) p.laps else 0;
        if (n >= slot.*) return null;
        return .{ .header = edge.to, .laps = n + 1 };
    }
};

pub const max_blocks = 128;

// Express one affine operand at the header on every path to a use.
// At a diamond the forms must agree at their common predecessor. A
// second cycle or an unaccounted entry invalidates the projection.
pub fn project(graph: Graph, ssa: SSA, code: []const Inst, header: u32, block: u32, initial: Address, fuel: *usize) ?Address {
    if (block < header or block - header >= max_blocks) return null;
    if (block == header or initial.len == 0) return initial;
    var pending: [max_blocks]?Address = undefined;
    @memset(pending[0 .. block - header], null);
    pending[block - header] = initial;
    var i = block;
    while (i != header) : (i -= 1) {
        const current = pending[i - header] orelse continue;
        for (graph.blocks[i].incoming) |k| {
            const e = graph.edges[k];
            if (!graph.blocks[e.from].reachable) continue;
            if (e.from < header or e.from >= i or fuel.* == 0) return null;
            fuel.* -= 1;
            const prev = current.incoming(code, ssa, graph, e) catch return null;
            const slot = &pending[e.from - header];
            if (slot.*) |old| {
                if (!old.equal(&prev)) return null;
            } else slot.* = prev;
        }
    }
    return pending[0];
}

pub const Loop = struct {
    graph: Graph,
    ssa: SSA,
    code: []const Inst,
    jump: Graph.Edge,
    entry: Graph.Edge,

    pub fn at(graph: Graph, ssa: SSA, code: []const Inst, header: u32) ?Loop {
        if (header == 0) return null;
        var entry: ?Graph.Edge = null;
        var jump: ?Graph.Edge = null;
        for (graph.blocks[header].incoming) |k| {
            const e = graph.edges[k];
            if (!graph.blocks[e.from].reachable) continue;
            if (e.from < header) {
                if (entry != null) return null;
                entry = e;
            } else {
                if (jump != null or e.kind != .yes) return null;
                jump = e;
            }
        }
        return .{ .graph = graph, .ssa = ssa, .code = code, .jump = jump orelse return null, .entry = entry orelse return null };
    }

    pub const Motion = struct { first: Address, step: u32 };
    pub fn motion(l: Loop, value: Address) ?Motion {
        var fuel: usize = 256;
        const current = project(l.graph, l.ssa, l.code, l.jump.to, l.jump.from, value, &fuel) orelse return null;
        return l.headerMotion(current);
    }

    pub fn headerMotion(l: Loop, current: Address) ?Motion {
        var fuel: usize = 256;
        const back = current.incoming(l.code, l.ssa, l.graph, l.jump) catch return null;
        const next = project(l.graph, l.ssa, l.code, l.jump.to, l.jump.from, back, &fuel) orelse return null;
        if (!current.sameTerms(&next)) return null;
        return .{
            .first = current.incoming(l.code, l.ssa, l.graph, l.entry) catch return null,
            .step = next.bias -% current.bias,
        };
    }
};

// An affine equality is exact even when the common base is unknown.
// For an ordering test we cannot cancel an unknown base across wrap.
pub fn fails(op: u16, a: Address, b: Address) bool {
    if (a.equal(&b)) return switch (op) {
        71...75 => true,
        else => false,
    };
    if (a.len != 0 or b.len != 0) return op == 70 and a.sameTerms(&b);
    const x: i32 = @bitCast(a.bias);
    const y: i32 = @bitCast(b.bias);
    return switch (op) {
        70 => a.bias != b.bias,
        71 => a.bias == b.bias,
        72 => x >= y,
        73 => a.bias >= b.bias,
        74 => x <= y,
        75 => a.bias <= b.bias,
        76 => x > y,
        77 => a.bias > b.bias,
        78 => x < y,
        79 => a.bias < b.bias,
        else => false,
    };
}

pub const Guard = struct { op: u16, lhs: Loop.Motion, rhs: Loop.Motion };

pub fn guard(loop: Loop) ?Guard {
    const code = loop.code;
    const ssa = loop.ssa;
    const cond = ssa.blocks[loop.jump.from].condition;
    if (cond == 0) return null;
    var op: u16 = 71;
    var left = cond;
    var right = Address{};
    if (cond <= code.len) {
        const inst = code[cond - 1];
        const args = ssa.uses[cond - 1];
        if (inst.op == 69) {
            op = 70;
            left = args.x;
        } else if (inst.op >= 70 and inst.op <= 79) {
            op = inst.op;
            left = args.x;
            right = Address.init(code, ssa, args.y, 0) catch return null;
        }
    }
    return .{
        .op = op,
        .lhs = loop.motion(Address.init(code, ssa, left, 0) catch return null) orelse return null,
        .rhs = loop.motion(right) orelse return null,
    };
}

pub fn limit(graph: Graph, ssa: SSA, code: []const Inst, edge: Graph.Edge) ?u32 {
    const loop = Loop.at(graph, ssa, code, edge.to) orelse return null;
    const g = guard(loop) orelse return null;
    var a = g.lhs.first;
    var b = g.rhs.first;
    // If a guard must be false on attempt k, no path can take it
    // k+1 times. Earlier attempts are allowed to terminate too.
    for (0..64) |k| {
        if (fails(g.op, a, b)) return @intCast(k);
        a.bias +%= g.lhs.step;
        b.bias +%= g.rhs.step;
    }
    return null;
}
