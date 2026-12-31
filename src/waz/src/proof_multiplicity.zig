//! Bound visits to one basic block during an invocation, including its
//! synchronous descendants. Only a closed solution can certify a use.
const std = @import("std");
const A = std.mem.Allocator;
const Context = @import("inference.zig").Context;
const Layout = @import("proof_layout.zig");
const Borrow = @import("proof_borrow.zig").Borrow;
const Counts = @This();

const Block = struct { function: usize, index: u32 };
const Bound = struct {
    // Local visits and calls execute in sequence. Successors are alternatives.
    local: u2 = 0,
    tail: u2 = 0,

    fn total(b: Bound) u2 {
        return @min(2, b.local +| b.tail);
    }
};
const Change = struct { block: Block, increment: u2, total: u2 };

table: std.AutoHashMapUnmanaged(Block, Bound) = .empty,
work: std.ArrayList(Change) = .empty,
solved: ?Block = null,
budget: usize = 4_000_000,
loan_budget: usize = 4_000_000,
points: std.ArrayList(Point) = .empty,
pending: std.ArrayList(u32) = .empty,

pub fn deinit(c: *Counts, a: A) void {
    c.table.deinit(a);
    c.work.deinit(a);
    c.points.deinit(a);
    c.pending.deinit(a);
}

fn update(c: *Counts, a: A, block: Block, increment: u2, tail: u2) !void {
    const item = try c.table.getOrPut(a, block);
    if (!item.found_existing) item.value_ptr.* = .{};
    const b = item.value_ptr;
    const old = b.total();
    b.local = @min(2, b.local +| increment);
    b.tail = @max(b.tail, tail);
    const total = b.total();
    if (total > old) try c.work.append(a, .{ .block = block, .increment = total - old, .total = total });
}

// Start from one visit. Every finite path and call tree is covered by
// unrolling the equations. Loops and recursion need no special cutoff:
// each block increases at most twice, and 2 means two or more.
fn solve(c: *Counts, a: A, ctx: Context, layout: Layout, target: Block) !bool {
    c.solved = null;
    c.table.clearRetainingCapacity();
    c.work.clearRetainingCapacity();
    try c.update(a, target, 1, 0);
    while (c.work.pop()) |change| {
        const f = change.block.function;
        const cfg = ctx.effects[f].graph orelse return false;
        const b = cfg.blocks[change.block.index];
        if (!b.reachable or c.budget == 0) return false;
        c.budget -= 1;
        if (b.incoming.len > c.budget) return false;
        c.budget -= b.incoming.len;
        for (b.incoming) |k| {
            const pred = cfg.edges[k].from;
            if (!cfg.blocks[pred].reachable) continue;
            try c.update(a, .{ .function = f, .index = pred }, 0, change.total);
        }
        if (change.block.index != 0) continue;
        const calls = layout.callers[f].items;
        if (calls.len > c.budget) return false;
        c.budget -= calls.len;
        // Send each increase to every call instruction, including two
        // calls to the same helper in one straight-line block.
        for (calls) |call| {
            const parent = ctx.effects[call.caller].graph orelse return false;
            try c.update(a, .{ .function = call.caller, .index = parent.block_at[call.pc] }, change.increment, 0);
        }
    }
    c.solved = target;
    return true;
}

const Point = struct {
    live: bool = false,
    continues: bool = false,
    visit: bool = false,
    seen: bool = false,
};

// A positive-length path between visits (including a cycle) keeps
// the possibility of overlap. Check the destination before deduplicating.
fn follow(c: *Counts, a: A, pc: u32) !bool {
    if (pc >= c.points.items.len) return true;
    const point = &c.points.items[pc];
    if (point.visit) return false;
    if (point.live and point.continues and !point.seen) {
        point.seen = true;
        try c.pending.append(a, pc);
    }
    return true;
}

// Work in the lender's instruction space. Every possible loan contributes
// its live edges to a single graph. Overlapping loans can hand off at a
// shared point, but adjacent intervals alone do not keep a loan alive.
fn onceInRanges(c: *Counts, a: A, funcs: anytype, ctx: Context, owner: u32, loans: []const Borrow, target: usize, use: usize) !bool {
    const cfg = ctx.effects[owner].graph orelse return false;
    const code = funcs[owner].lowered.?.code.items;
    if (code.len > c.loan_budget or loans.len > c.loan_budget - code.len) return false;
    c.loan_budget -= code.len + loans.len;
    try c.points.resize(a, code.len);
    @memset(c.points.items, .{});
    c.pending.clearRetainingCapacity();
    for (loans) |loan| {
        if (loan.function_index != owner) continue;
        for (loan.lifetime.ranges) |range| {
            if (range.start >= range.end or range.end > code.len or range.end - range.start > c.loan_budget) return false;
            c.loan_budget -= range.end - range.start;
            for (range.start..range.end) |pc| {
                const point = &c.points.items[pc];
                point.live = true;
                // At a block boundary include every possible successor.
                if (pc + 1 < range.end or pc + 1 == cfg.blocks[cfg.block_at[pc]].end)
                    point.continues = true;
            }
        }
    }
    // Count the entire subtree of each live call, including unrelated
    // arguments and results. The global solution must already be closed.
    var witnessed = false;
    for (c.points.items, code, 0..) |*point, op, pc| {
        if (!point.live) continue;
        if (op.op == 16) {
            const entry = c.table.get(.{ .function = op.arg, .index = 0 }) orelse continue;
            if (entry.total() != 1) return false;
        } else if (owner != target or pc != use) continue;
        point.visit = true;
        witnessed = true;
        if (point.continues) try c.pending.append(a, @intCast(pc));
    }
    while (c.pending.pop()) |pc| {
        const block = cfg.blocks[cfg.block_at[pc]];
        if (pc + 1 < block.end) {
            if (!try c.follow(a, pc + 1)) return false;
        } else {
            if (block.outgoing.len > c.loan_budget) return false;
            c.loan_budget -= block.outgoing.len;
            for (block.outgoing) |edge| {
                if (!try c.follow(a, cfg.blocks[edge.to].start)) return false;
            }
        }
    }
    return witnessed;
}

pub const Separation = enum { unknown, owner, borrow };

pub fn classify(c: *Counts, a: A, funcs: anytype, ctx: Context, layout: Layout, f: usize, pc: usize, owners: []const u32, loans: []const Borrow) !Separation {
    if (!layout.complete or owners.len == 0) return .unknown;
    const cfg = ctx.effects[f].graph orelse return .unknown;
    const target = Block{ .function = f, .index = cfg.block_at[pc] };
    if (c.solved == null or !std.meta.eql(c.solved.?, target)) {
        if (c.budget == 0 or !try c.solve(a, ctx, layout, target)) return .unknown;
    }
    var result: Separation = .owner;
    for (owners) |owner| {
        const bound = c.table.get(.{ .function = owner, .index = 0 }) orelse return .unknown;
        if (bound.total() == 1) continue;
        if (loans.len == 0 or !try c.onceInRanges(a, funcs, ctx, owner, loans, f, pc)) return .unknown;
        result = .borrow;
    }
    return result;
}
