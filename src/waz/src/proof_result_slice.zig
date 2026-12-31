//! A call can have effects and still return an integer whose range
//! depends on this invocation's arguments. Slice backwards from every
//! normal return. Opaque loads, changed locals and calls remain unknown.
//! The resulting numeric summary carries no object or lifetime facts.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Proof = @import("proof.zig");
const Bounds = @import("proof_dataflow.zig").Bounds;
const Slice = @This();
const capacity = 48;
const Node = struct { op: u16, x: u8 = 0, y: u8 = 0, value: u32 = 0 };
nodes: []const Node,
root: u8,

const Builder = struct {
    s: SSA,
    code: []const Inst,
    nodes: [capacity]Node = undefined,
    len: u8 = 0,
    fuel: usize = capacity * 2,
    parameter: bool = false,

    fn add(b: *Builder, node: Node) u8 {
        if (b.len == capacity) return 0;
        b.nodes[b.len] = node;
        b.len += 1;
        return b.len - 1;
    }

    fn visit(b: *Builder, id: u32, depth: usize) u8 {
        if (id == 0 or depth == 0 or b.fuel == 0) return 0;
        b.fuel -= 1;
        if (b.s.parameter(id)) |formal| {
            b.parameter = true;
            return b.add(.{ .op = 32, .value = formal - b.s.phi_start });
        }
        if (id > b.code.len) return 0;
        const op = b.code[id - 1];
        const u = b.s.uses[id - 1];
        switch (op.op) {
            65 => return b.add(.{ .op = 65, .value = op.arg }),
            27, 106...108, 110, 112...118 => {
                const x = b.visit(u.x, depth - 1);
                const y = b.visit(u.y, depth - 1);
                if (x == 0 and y == 0) return 0;
                return b.add(.{ .op = op.op, .x = x, .y = y });
            },
            else => return 0,
        }
    }
};

pub fn init(a: std.mem.Allocator, code: []const Inst, s: SSA, cfg: Graph) !?Slice {
    if (s.params == 0 or cfg.blocks[0].incoming.len != 0) return null;
    var b = Builder{ .s = s, .code = code };
    _ = b.add(.{ .op = 0 });
    var root: u8 = 0;
    for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
        const edge = cfg.edges[k];
        if (!cfg.blocks[edge.from].reachable) continue;
        const value = s.returnValue(edge, 1, 0) orelse return null;
        const arm = b.visit(value, 16);
        if (arm == 0) return null;
        root = if (root == 0) arm else b.add(.{ .op = 27, .x = root, .y = arm });
        if (root == 0) return null;
    }
    if (!b.parameter or root == 0) return null;
    return .{ .nodes = try a.dupe(Node, b.nodes[0..b.len]), .root = root };
}

const Interval = struct {
    lo: u32 = 0,
    hi: u32 = std.math.maxInt(u32),

    fn value(i: Interval) Proof.Value {
        return .{ .lo = i.lo, .hi = i.hi };
    }
};

pub fn bounds(slice: Slice, p: *Proof.State, args: []const u32, facts: []const Bounds) Interval {
    var ranges: [capacity]Interval = undefined;
    for (slice.nodes, 0..) |node, i| {
        ranges[i] = switch (node.op) {
            0 => .{},
            32 => blk: {
                if (node.value >= args.len or args[node.value] == 0) return .{};
                const arg = facts[args[node.value]];
                break :blk .{ .lo = arg.lo, .hi = arg.hi };
            },
            65 => .{ .lo = node.value, .hi = node.value },
            27 => .{ .lo = @min(ranges[node.x].lo, ranges[node.y].lo), .hi = @max(ranges[node.x].hi, ranges[node.y].hi) },
            else => blk: {
                const x = ranges[node.x].value();
                const y = ranges[node.y].value();
                var result = Proof.Value{};
                p.transferInteger(&result, node.op, x, y, x.lo >= y.hi);
                break :blk .{ .lo = result.lo, .hi = result.hi };
            },
        };
    }
    return ranges[slice.root];
}
