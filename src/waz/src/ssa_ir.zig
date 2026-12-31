//! Block-argument SSA over the linked CFG. A value is an instruction
//! result or a block parameter. Local writes rename values. Edges pass
//! locals, the surviving stack prefix and branch results to the target.
//! ID zero means an opaque value and never implies equality.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const SSA = @This();
const Id = u32;
pub const Use = struct {
    x: Id = 0,
    y: Id = 0,
    z: Id = 0,
    args: []const Id = &.{},
    results: Id = 0,
    // An affine return value can be expanded in this block's own operand IDs.
    call_address: ?*const @import("ssa_address.zig").Summary = null,
    extremum: ?*const @import("ssa_extremum.zig") = null,
    memory: ?*const @import("memory_ssa.zig").Reaching = null,
    stop: ?@import("memory_ssa.zig").Stop = null,
    unknown: ?@import("memory_ssa.zig").Unknown = null,
    invariant_global: bool = false,
    nonzero_operand: bool = false,
};
// Tuple definitions occupy a separate range before the block arguments.
// A result can acquire an affine summary without rewriting its SSA ID.
pub const Projection = struct {
    pc: u32,
    address: ?*const @import("ssa_address.zig").Summary = null,
    extremum: ?*const @import("ssa_extremum.zig") = null,
};
pub const Definition = struct {
    pc: u32,
    index: u32,
};

// Follow the unscaled base of an affine return only if every normal
// exit agrees. Multiple candidate bases and global roots are ambiguous.
pub fn returnedBase(s: SSA, code: []const Inst, id: Id) ?Id {
    const def = s.definition(code, id) orelse return null;
    const op = code[def.pc];
    if (op.op != 16) return null;
    const u = s.uses[def.pc];
    const form = (if (op.give == 1) u.call_address else s.projections[id - code.len - 1].address) orelse return null;
    var base: ?u32 = null;
    for (form.result.terms[0..form.result.len]) |term| {
        if (term.id >= @import("ssa_address.zig").global_tag) return null;
        if (term.scale != 1) continue;
        const slot = term.id -% form.first;
        if (base != null or slot >= u.args.len) return null;
        base = u.args[slot];
    }
    return base;
}

// Scalar definitions use instruction IDs. Tuple elements live in a
// separate ID range and share a producer, but not a return position.
// A block argument must be resolved along its incoming edges first.
pub fn definition(s: SSA, code: []const Inst, id: Id) ?Definition {
    if (id == 0 or id >= s.phi_start) return null;
    if (id <= code.len) {
        if (code[id - 1].give != 1) return null;
        return .{ .pc = id - 1, .index = 0 };
    }
    const pc = s.projections[id - code.len - 1].pc;
    const first = s.uses[pc].results;
    if (first == 0 or id < first or id - first >= code[pc].give) return null;
    return .{ .pc = pc, .index = id - first };
}

// A branch on one component can restrict the other components of the
// same invocation. Carry the tested value with the demand over the very
// same edge. Once its definition is crossed, forget the fact: the same
// instruction in an earlier loop iteration is a different value.
pub const Tag = struct {
    id: Id,
    value: u32,

    pub fn incomingTag(previous: ?Tag, s: SSA, code: []const Inst, cfg: Graph, edge: Graph.Edge) ?Tag {
        if (previous) |tag| {
            const first = s.blocks[edge.to].first;
            if (tag.id >= first and tag.id - first < s.locals + cfg.blocks[edge.to].height) {
                const id = s.argument(cfg, edge, tag.id - first);
                if (id != 0) return .{ .id = id, .value = tag.value };
            }
        }
        if (edge.kind != .yes and edge.kind != .no) return null;
        var cond = s.blocks[edge.from].condition;
        var taken = edge.kind == .yes;
        while (cond != 0 and cond <= code.len) {
            const op = code[cond - 1].op;
            const use = s.uses[cond - 1];
            if (op == 69) {
                if (use.x == 0) return null;
                const inner = if (use.x < cond) code[use.x - 1].op else 0;
                if (inner < 69 or inner > 71)
                    return if (taken) .{ .id = use.x, .value = 0 } else null;
                cond = use.x;
                taken = !taken;
                continue;
            }
            if (!((op == 70 and taken) or (op == 71 and !taken))) return null;
            for ([_]Id{ use.x, use.y }, [_]Id{ use.y, use.x }) |id, k| {
                if (id != 0 and k != 0 and k <= code.len and code[k - 1].op == 65)
                    return .{ .id = id, .value = code[k - 1].arg };
            }
            return null;
        }
        return null;
    }

    pub fn siblingResult(tag: Tag, caller: SSA, code: []const Inst, pc: u32, callee: SSA, edge: Graph.Edge) ?Id {
        const sibling = caller.definition(code, tag.id) orelse return null;
        if (sibling.pc != pc) return null;
        return callee.returnValue(edge, code[pc].give, sibling.index);
    }
};

pub const Block = struct {
    first: Id = 0,
    // Local and operand versions immediately before control transfer.
    exit: []const Id = &.{},
    live: []const u32 = &.{},
    condition: Id = 0,
};
blocks: []Block,
uses: []Use,
locals: u32,
params: u32 = std.math.maxInt(u32),
size: u32,
projections: []Projection = &.{},
phi_start: u32,
copy_roots: []const Id = &.{},
copy_cycles: []const @import("ssa_copies.zig").Cycle = &.{},
// Numeric bindings on a temporary copy used to summarize one call.
// Never installed on the shared callee graph.
literal_parameters: []const ?u32 = &.{},

pub fn literalParameter(s: SSA, id: Id) ?u32 {
    if (s.literal_parameters.len == 0) return null;
    const slot = (s.parameter(id) orelse return null) - s.phi_start;
    return if (slot < s.literal_parameters.len) s.literal_parameters[slot] else null;
}

// Block arguments can forward the same formal through a diamond or a
// loop with multiple latches. Zero is pending, conflicting inputs give
// top. The root of a copy can be an instruction or an entry parameter.
// A loop instruction can denote a different value on each execution.
pub fn indexCopies(s: *SSA, a: A, g: Graph) !void {
    if (s.params > s.locals or g.blocks[0].incoming.len != 0) return;
    const top = std.math.maxInt(Id);
    const values = try a.alloc(Id, s.size - s.phi_start);
    @memset(values, 0);
    for (values[0..s.locals], 0..) |*v, slot| {
        v.* = if (slot < s.params) s.phi_start + @as(Id, @intCast(slot)) else top;
    }
    // A budget cut discards the entire table, including provisional
    // singleton roots of cycles whose other predecessors are still open.
    for (0..64) |_| {
        var changed = false;
        for (g.blocks[1..], s.blocks[1..]) |b, block| {
            if (!b.reachable) continue;
            for (block.live) |slot| {
                const dst = &values[block.first + slot - s.phi_start];
                if (dst.* == top) continue;
                var joined = dst.*;
                for (b.incoming) |k| {
                    const edge = g.edges[k];
                    if (!g.blocks[edge.from].reachable) continue;
                    const arg = s.argument(g, edge, slot);
                    const src = if (arg >= s.phi_start) values[arg - s.phi_start] else if (arg != 0) arg else top;
                    if (src == 0 or src == joined) continue;
                    joined = if (joined == 0) src else top;
                    if (joined == top) break;
                }
                if (joined == dst.*) continue;
                dst.* = joined;
                changed = true;
            }
        }
        if (changed) continue;
        for (s.blocks) |block| for (block.live) |slot| {
            if (values[block.first + slot - s.phi_start] == 0) return;
        };
        s.copy_roots = values;
        return;
    }
}

pub fn copyRoot(s: SSA, id: Id) ?Id {
    if (id == 0) return null;
    if (id < s.phi_start) return id;
    if (id - s.phi_start < s.params) return id;
    if (id - s.phi_start >= s.copy_roots.len) return null;
    const root = s.copy_roots[id - s.phi_start];
    return if (root != 0 and root != std.math.maxInt(Id)) root else null;
}

pub fn parameter(s: SSA, id: Id) ?Id {
    if (s.params > s.locals) return null;
    const root = s.copyRoot(id) orelse return null;
    return if (root -% s.phi_start < s.params) root else null;
}

fn incoming(src: []const Id, width: usize, results: usize, slot: usize) Id {
    if (slot >= width - results) return src[src.len - (width - slot)];
    return src[slot];
}

pub fn argument(s: SSA, g: Graph, e: Graph.Edge, slot: u32) Id {
    return incoming(s.blocks[e.from].exit, s.locals + g.blocks[e.to].height, e.results, slot);
}

pub fn edgeValue(s: SSA, cfg: Graph, edge: Graph.Edge, id: u32) ?u32 {
    const slot = std.math.sub(u32, id, s.blocks[edge.to].first) catch return null;
    if (slot >= s.locals + cfg.blocks[edge.to].height) return null;
    const value = s.argument(cfg, edge, slot);
    return if (value == 0) null else value;
}

pub const BlockValue = struct { block: u32, id: Id };

// Forwarded block arguments can form cycles. Require a unique producer
// among all incoming definitions. Only an entry value can be compared
// by identity. A producer in a loop describes a shape on each iteration.
pub fn uniqueSource(s: SSA, a: A, cfg: Graph, v: BlockValue, fuel: *usize) !?BlockValue {
    return s.forwardedSource(a, cfg, v, fuel, false);
}

// Stop at the first loop header on each path when tracing a value
// used inside a cycle. All paths must agree on the same header slot.
pub fn loopSource(s: SSA, a: A, cfg: Graph, v: BlockValue, fuel: *usize) !?BlockValue {
    return s.forwardedSource(a, cfg, v, fuel, true);
}

fn hasLatch(cfg: Graph, block: u32) bool {
    for (cfg.blocks[block].incoming) |k| {
        const from = cfg.edges[k].from;
        if (from >= block and cfg.blocks[from].reachable) return true;
    }
    return false;
}

fn forwardedSource(s: SSA, a: A, cfg: Graph, v: BlockValue, fuel: *usize, comptime stop_at_loop: bool) !?BlockValue {
    if (v.id == 0 or v.id >= s.size) return null;
    if (v.block == 0 or v.id < s.phi_start) return v;
    var work: std.array_hash_map.Auto(BlockValue, void) = .empty;
    defer work.deinit(a);
    try work.put(a, v, {});
    var leaf: ?BlockValue = null;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (fuel.* == 0) return null;
        fuel.* -= 1;
        const item = work.keys()[i];
        if (item.block == 0 or item.id < s.phi_start or (stop_at_loop and hasLatch(cfg, item.block))) {
            if (leaf) |old| if (old.id != item.id or old.block != item.block) return null;
            leaf = item;
            continue;
        }
        var any = false;
        for (cfg.blocks[item.block].incoming) |k| {
            const e = cfg.edges[k];
            if (!cfg.blocks[e.from].reachable) continue;
            const id = s.edgeValue(cfg, e, item.id) orelse return null;
            try work.put(a, .{ .block = e.from, .id = id }, {});
            any = true;
        }
        if (!any) return null;
    }
    return leaf;
}

pub const Condition = struct { id: Id, taken: bool };

// Project a control edge onto predicates that necessarily hold. A
// nonzero bitwise AND implies both inputs are nonzero. A zero OR
// implies both inputs are zero. The other two edge polarities do not
// determine which operand was nonzero.
// Restrict to producers in the predecessor, never a previous iteration.
pub fn conditions(s: SSA, g: Graph, code: []const Inst, edge: Graph.Edge, buf: []Condition) ?[]const Condition {
    if (edge.kind != .yes and edge.kind != .no) return null;
    return s.splitCondition(g.blocks[edge.from], code, .{ .id = s.blocks[edge.from].condition, .taken = edge.kind == .yes }, buf);
}

// Both control-flow edges and select arms can require a predicate.
// Only decompose definitions in the same dynamic block invocation.
pub fn splitCondition(s: SSA, pred: Graph.Block, code: []const Inst, condition: Condition, buf: []Condition) ?[]const Condition {
    if (buf.len == 0) return null;
    buf[0] = condition;
    var count: usize = 1;
    var i: usize = 0;
    while (i < count) {
        const p = buf[i];
        if (p.id <= pred.start or p.id > pred.end) return null;
        const op = code[p.id - 1].op;
        const use = s.uses[p.id - 1];
        if (op == 69) {
            buf[i] = .{ .id = use.x, .taken = !p.taken };
        } else if ((op == 113 and p.taken) or (op == 114 and !p.taken)) {
            if (count >= buf.len) return null;
            buf[i] = .{ .id = use.x, .taken = p.taken };
            buf[count] = .{ .id = use.y, .taken = p.taken };
            count += 1;
        } else i += 1;
    }
    return buf[0..count];
}

// Compare both block arguments on each *same* predecessor. Matching
// sets of possible values would incorrectly accept swapped branches.
pub fn sameValue(s: SSA, cfg: Graph, block: u32, x: u32, y: u32, fuel: *usize) bool {
    if (x == 0 or y == 0 or fuel.* == 0) return false;
    fuel.* -= 1;
    if (x == y) return true;
    if (block == 0) return false;
    var any = false;
    for (cfg.blocks[block].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        if (e.from >= block) return false;
        const a = edgeValue(s, cfg, e, x) orelse return false;
        const b = edgeValue(s, cfg, e, y) orelse return false;
        if (!sameValue(s, cfg, e.from, a, b, fuel)) return false;
        any = true;
    }
    return any;
}

// A branch to the last structured block and a return can share the exit
// node. Only the latter takes the entire result tuple from the stack top.
// The former preserves the prefix below the label and drops any surplus.
pub fn returnValue(s: SSA, e: Graph.Edge, arity: usize, index: usize) ?Id {
    const src = s.blocks[e.from].exit;
    const tail = if (e.kind == .exit or e.function_label) arity else e.results;
    if (index >= arity or tail > arity or src.len < s.locals + arity) return null;
    return incoming(src, s.locals + arity, tail, s.locals + index);
}

pub fn init(a: A, g: Graph, code: []const Inst, n: usize, arity: usize) !?SSA {
    if (code.len == 0) return null;
    var size: usize = code.len + 1;
    for (code) |ins| if (ins.op == 16 and ins.give > 1) {
        size += ins.give;
    };
    const phi_start = size;
    for (g.blocks) |b| size += n + b.height;
    // Avoid quadratic storage for functions with many locals and labels.
    // No incomplete graph is ever used to infer a bound.
    if (size > 2_000_000) return null;
    const s = SSA{ .size = @intCast(size), .locals = @intCast(n), .blocks = try a.alloc(Block, g.blocks.len), .uses = try a.alloc(Use, code.len), .phi_start = @intCast(phi_start), .projections = try a.alloc(Projection, phi_start - code.len - 1) };

    @memset(s.uses, .{});
    @memset(s.blocks, .{});
    var tuple: u32 = @intCast(code.len + 1);
    var next: u32 = s.phi_start;
    var values: std.ArrayList(Id) = .empty;
    defer values.deinit(a);
    for (g.blocks, s.blocks) |b, *block| {
        block.first = next;
        next += s.locals + b.height;
        if (!b.reachable or b.start == code.len) continue;
        try values.resize(a, n + b.height);
        for (values.items, 0..) |*v, k| v.* = block.first + @as(u32, @intCast(k));
        for (b.start..b.end) |pc| {
            const i = code[pc];
            const op = i.op;
            const index = i.arg;
            if (op == 0 or op == 12 or op == 15 or op == 11 or op == 5 or op == 2 or op == 3) continue;
            if (op == 4 or op == 13 or op == 14) {
                if (values.items.len <= n) return null;
                block.condition = values.pop().?;
                continue;
            }
            if (values.items.len < n + i.take) return null;
            const args = values.items[values.items.len - i.take ..];
            const use = &s.uses[pc];
            if (args.len > 0) use.x = args[0];
            if (args.len > 1) use.y = args[1];
            if (args.len > 2) use.z = args[2];
            var id: Id = @intCast(pc + 1);
            if (op == 16) use.args = try a.dupe(Id, args);
            if (op == 32) {
                use.x = values.items[index];
                id = use.x;
            } else if (op == 33 or op == 34) {
                values.items[index] = use.x;
                id = use.x;
            }
            values.items.len -= i.take;
            if (i.give == 1) try values.append(a, id) else if (op == 16 and i.give > 1) {
                use.results = tuple;
                for (0..i.give) |_| {
                    s.projections[tuple - code.len - 1] = .{ .pc = @intCast(pc) };
                    try values.append(a, tuple);
                    tuple += 1;
                }
            } else try values.appendNTimes(a, 0, i.give);
        }
        block.exit = try a.dupe(Id, values.items);
        for (b.outgoing) |edge| {
            if (g.blocks[edge.to].start == code.len) continue;
            const h = g.blocks[edge.to].height;
            if (h < edge.results or values.items.len < n + h) return null;
        }
    }
    // Propagate demand backwards through phi arguments. Loop-carried
    // dependencies are traversed once per live slot, including cycles.
    const Demand = struct { block: u32, id: Id };
    const live = try a.alloc(bool, size);
    defer a.free(live);
    @memset(live, false);
    var work: std.ArrayList(Demand) = .empty;
    defer work.deinit(a);
    for (g.blocks, s.blocks, 0..) |b, block, index| {
        if (!b.reachable or b.start == code.len) continue;
        for (s.uses[b.start..b.end]) |u| for (if (u.args.len != 0) u.args else &[_]Id{ u.x, u.y, u.z }) |id| {
            if (id >= s.phi_start and !live[id]) {
                live[id] = true;
                try work.append(a, .{ .block = @intCast(index), .id = id });
            }
        };
        if (block.condition >= s.phi_start and !live[block.condition]) {
            live[block.condition] = true;
            try work.append(a, .{ .block = @intCast(index), .id = block.condition });
        }
    }
    // The exit block has no instruction uses. A returned stack element
    // may nevertheless depend on a whole chain of live block parameters.
    // Use the same edge mapping as the call graph, including stack prefixes
    // retained by branches to the last structured label.
    const exit = g.blocks[g.blocks.len - 1];
    for (exit.incoming) |k| {
        const edge = g.edges[k];
        if (!g.blocks[edge.from].reachable) continue;
        for (0..arity) |i| {
            const id = s.returnValue(edge, arity, i) orelse return null;
            if (id < s.phi_start or live[id]) continue;
            live[id] = true;
            try work.append(a, .{ .block = edge.from, .id = id });
        }
    }
    while (work.pop()) |d| {
        const slot = d.id - s.blocks[d.block].first;
        for (g.blocks[d.block].incoming) |k| {
            const e = g.edges[k];
            if (!g.blocks[e.from].reachable) continue;
            const id = s.argument(g, e, slot);
            if (id >= s.phi_start and !live[id]) {
                live[id] = true;
                try work.append(a, .{ .block = e.from, .id = id });
            }
        }
    }
    var slots: std.ArrayList(u32) = .empty;
    defer slots.deinit(a);
    for (g.blocks, s.blocks) |b, *block| {
        slots.clearRetainingCapacity();
        for (0..n + b.height) |k| if (live[block.first + k]) {
            try slots.append(a, @intCast(k));
        };
        block.live = try a.dupe(u32, slots.items);
    }
    return s;
}

test "entry identities require agreement from every latch, including late conflicts" {
    const slots = &[_]u32{ 0, 1, 2, 3 };
    var blocks = [_]Block{
        .{ .first = 2, .exit = &.{ 2, 3, 4, 2 }, .live = slots },
        .{ .first = 6, .exit = &.{ 6, 7, 8, 9 }, .live = slots },
        .{ .first = 10, .exit = &.{ 10, 10, 1, 10 }, .live = slots },
    };
    var cfg = [_]Graph.Block{
        .{ .start = 0, .end = 1, .height = 0, .reachable = true },
        .{ .start = 1, .end = 2, .height = 0, .reachable = true, .incoming = &.{ 0, 1, 3 } },
        .{ .start = 2, .end = 3, .height = 0, .reachable = true, .incoming = &.{2} },
    };
    const g = Graph{ .blocks = &cfg, .edges = &.{
        .{ .from = 0, .to = 1, .kind = .next },
        .{ .from = 1, .to = 1, .kind = .jump },
        .{ .from = 1, .to = 2, .kind = .next },
        .{ .from = 2, .to = 1, .kind = .jump },
    }, .regions = &.{}, .block_at = &.{ 0, 1, 2 }, .cyclic = true };
    var s = SSA{ .blocks = &blocks, .uses = &.{}, .locals = 4, .params = 3, .size = 14, .phi_start = 2 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try s.indexCopies(arena.allocator(), g);
    // The fourth local copies the first argument. The second switches
    // to another argument, while the third acquires a new definition.
    for ([_]Id{ 6, 10 }) |first| {
        try std.testing.expectEqual(@as(?Id, 2), s.parameter(first));
        try std.testing.expectEqual(null, s.parameter(first + 1));
        try std.testing.expectEqual(null, s.parameter(first + 2));
        try std.testing.expectEqual(@as(?Id, 2), s.parameter(first + 3));
    }
    try std.testing.expectEqual(null, s.parameter(0));
    try std.testing.expectEqual(null, s.parameter(1));
    try std.testing.expectEqual(null, s.parameter(5));
}
