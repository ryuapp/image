//! Keep a choice of buffer correlated with a choice of transfer limit.
//! Both choices must use the same SSA predicate. Equal numeric bounds
//! alone do not imply the same choice.
const Context = @import("inference.zig").Context;
const Inst = @import("stack_ir.zig").Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Guard = @import("proof.zig").Guard;

pub const Comparison = struct {
    code: []const Inst,
    ctx: Context,
    s: SSA,
    cfg: Graph,
    edge: Graph.Edge,

    // x belongs to the predecessor, y to its successor. Only compare
    // expressions evaluated on this edge. A backedge cannot supply an
    // instruction from the current iteration.
    pub fn same(c: Comparison, x: u32, y: u32, depth: usize) bool {
        if (depth == 0 or x == 0 or y == 0) return false;
        if (c.s.edgeValue(c.cfg, c.edge, y)) |incoming| return x == incoming;
        const pred = c.cfg.blocks[c.edge.from];
        const next = c.cfg.blocks[c.edge.to];
        if (x <= pred.start or x > pred.end or y <= next.start or y > next.end) return false;
        const a = c.code[x - 1];
        const b = c.code[y - 1];
        if (a.op != b.op) return false;
        const u = c.s.uses[x - 1];
        const v = c.s.uses[y - 1];
        switch (a.op) {
            65 => return a.arg == b.arg,
            35 => {
                if (a.arg != b.arg or a.aux != b.aux) return false;
                if (a.aux != 0) return true;
                const mask = @import("inference.zig").globalBit(a.arg);
                if (mask == 0) return false;
                for ([_][]const Inst{ c.code[x..pred.end], c.code[next.start .. y - 1] }) |span| {
                    for (span) |op| {
                        if (op.op == 36 and c.ctx.aliases[op.arg] & mask != 0) return false;
                        if (op.op == 16 and c.ctx.effects[op.arg].changes & mask != 0) return false;
                    }
                }
                return true;
            },
            69 => return c.same(u.x, v.x, depth - 1),
            70...79, 106...108, 113...118 => return c.same(u.x, v.x, depth - 1) and c.same(u.y, v.y, depth - 1),
            else => return false,
        }
    }
};

const Bound = struct {
    check: Comparison,
    left: u32,
    right: u32,
    step: u32,
    equal: bool,
};

pub fn predecessor(cfg: Graph, dest: u32) ?Graph.Edge {
    const block = cfg.blocks[dest];
    if (dest == 0) return null;
    // A terminated arm still leaves a syntactic predecessor at "end".
    // Accept exactly one reachable edge, never choose between live arms.
    var incoming: ?Graph.Edge = null;
    for (block.incoming) |i| {
        const e = cfg.edges[i];
        if (!cfg.blocks[e.from].reachable) continue;
        if (incoming != null) return null;
        incoming = e;
    }
    return incoming;
}

fn guard(ctx: Context, code: []const Inst, f: usize, pc: usize) ?Bound {
    if (!@import("proof_invocations.zig").isTransfer(code[pc].op)) return null;
    const cfg = ctx.effects[f].graph orelse return null;
    const s = ctx.effects[f].ssa orelse return null;
    const dest = cfg.block_at[pc];
    const edge = predecessor(cfg, dest) orelse return null;
    if (edge.from >= dest or (edge.kind != .yes and edge.kind != .no)) return null;
    const previous = cfg.blocks[edge.from];
    var cond = s.blocks[edge.from].condition;
    var yes = edge.kind == .yes;
    while (cond > previous.start and cond <= previous.end and code[cond - 1].op == 69) {
        cond = s.uses[cond - 1].x;
        yes = !yes;
    }
    if (cond <= previous.start or cond > previous.end) return null;
    const order = Guard.comparison(code[cond - 1].op, yes) orelse return null;
    const args = s.uses[cond - 1];
    const n = if (order.reverse) args.y else args.x;
    const bound = if (order.reverse) args.x else args.y;
    if (n == 0 or bound == 0) return null;
    return .{
        .check = .{ .ctx = ctx, .s = s, .cfg = cfg, .edge = edge, .code = code },
        .left = n,
        .right = bound,
        .step = order.step,
        .equal = order.equal,
    };
}

// Derive a sum limit without assuming that the arithmetic in the
// comparison is mathematical integer arithmetic. For equality a+b=c
// and a=c-b are equivalent in Z/(2^32). For an unsigned inequality
// the subtraction form additionally needs proof it cannot borrow.
const Sum = struct {
    index: u32,
    length: u32,
    cap: u32,
    fn onEdge(b: Bound, left: u32, right: u32, facts: anytype) ?Sum {
        const c = b.check;
        const pred = c.cfg.blocks[c.edge.from];
        if (left > pred.start and left <= pred.end and c.code[left - 1].op == 106) {
            const add = c.s.uses[left - 1];
            return .{ .index = add.x, .length = add.y, .cap = right };
        }
        if (right <= pred.start or right > pred.end or c.code[right - 1].op != 107) return null;
        const sub = c.s.uses[right - 1];
        if (sub.x == 0 or sub.y == 0) return null;
        if (!b.equal) {
            const cap = facts[sub.x];
            const minus = facts[sub.y];
            if (minus.low > minus.high or cap.low > cap.high or minus.high > cap.low) return null;
        }
        return .{ .index = left, .length = sub.y, .cap = sub.x };
    }

    fn limit(sum: Sum, b: Bound, facts: anytype, address: u32, pc: usize) ?u64 {
        const c = b.check;
        const width = c.s.uses[pc].z;
        const cap = facts[sum.cap];
        if (cap.low > cap.high) return null;
        for ([_]u32{ sum.index, sum.length }, [_]u32{ sum.length, sum.index }) |index, length| {
            if (!c.same(length, width, 8)) continue;
            const end: u64 = cap.high -| b.step;
            if (c.same(index, address, 8)) return end;
            if (address <= c.cfg.blocks[c.edge.to].start or address > pc or c.code[address - 1].op != 106) continue;
            const add = c.s.uses[address - 1];
            const base = if (c.same(index, add.x, 8)) add.y else if (c.same(index, add.y, 8)) add.x else continue;
            if (base == 0 or facts[base].low > facts[base].high) continue;
            return end + facts[base].high;
        }
        return null;
    }
};

pub fn refineEnd(ctx: Context, code: []const Inst, f: usize, pc: usize, address: u32, site: *@import("proof_report.zig").Site) void {
    const facts = (ctx.relative orelse return)[f];
    if (!@import("proof_invocations.zig").isTransfer(code[pc].op)) return;
    const s = ctx.effects[f].ssa orelse return;
    const cfg = ctx.effects[f].graph orelse return;
    const n = s.uses[pc].z;
    if (@import("proof_advance.zig").limit(code, s, cfg, facts, cfg.block_at[pc], address, n)) |cap| {
        if (site.address_min <= cap and cap < site.endMax() - site.offset) site.end_bound = cap;
    }
    const current = site.endMax() - site.offset;
    const bound = guardedEnd(ctx, code, f, pc, address, site.address_min, current);
    if (bound < current) site.end_bound = bound;
}

// The endpoint is congruent to bias + ((index + n) mod 2^32).
// Only its least unsigned representative is bounded by bias + cap.
// The caller supplies a separate non-wrapping bound in the same
// coordinates as the operand (absolute address or relative index).
pub fn guardedEnd(ctx: Context, code: []const Inst, f: usize, pc: usize, operand: u32, minimum: u32, current: u64) u64 {
    if (current >= (@as(u64, 1) << 32)) return current;
    const facts = (ctx.relative orelse return current)[f];
    const b = guard(ctx, code, f, pc) orelse return current;
    var bound = current;
    for ([_]u32{ b.left, b.right }, [_]u32{ b.right, b.left }, 0..) |left, right, i| {
        if (i != 0 and !b.equal) break;
        const sum = Sum.onEdge(b, left, right, facts) orelse continue;
        const limit = sum.limit(b, facts, operand, pc) orelse continue;
        if (minimum <= limit) bound = @min(bound, limit);
    }
    return bound;
}

pub fn widths(ctx: Context, code: []const Inst, f: usize, pc: usize, address: u32) ?[2]u32 {
    const order = guard(ctx, code, f, pc) orelse return null;
    const check = order.check;
    const s = check.s;
    const previous = check.cfg.blocks[check.edge.from];
    const n = order.left;
    const bound = order.right;
    if (address <= check.cfg.blocks[check.edge.to].start or address > pc or code[address - 1].op != 27) return null;
    if (bound <= previous.start or bound > previous.end or code[bound - 1].op != 27) return null;
    const limit = s.uses[bound - 1];
    if (!check.same(n, s.uses[pc].z, 8) or !check.same(limit.z, s.uses[address - 1].z, 8)) return null;
    const facts = ctx.relative.?[f];
    if (limit.x == 0 or limit.y == 0) return null;
    for ([_]u32{ limit.x, limit.y }) |id| if (facts[id].low > facts[id].high) return null;
    return .{ facts[limit.x].high -| order.step, facts[limit.y].high -| order.step };
}
