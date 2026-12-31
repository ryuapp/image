//! Flat proof obligations. Each word operand indexes an earlier node.
//! Word arithmetic wraps at 32 bits. Access ends and capacity constraints
//! widen each operand before addition. No compiler pointers or solver syntax.
const std = @import("std");
const Ir = @This();
pub const page_bytes: u64 = 1 << 16;
pub const Ref = enum(u32) { _ };
pub const Variable = u8;
pub const Op = enum(u16) {
    eq = 70,
    ne,
    lt_s,
    lt_u,
    gt_s,
    gt_u,
    le_s,
    le_u,
    ge_s,
    ge_u,
    add = 106,
    sub,
    mul,
    div_u = 110,
    rem_u = 112,
    bit_and = 113,
    bit_or,
    xor,
    shl,
    shr_s,
    shr_u,
    min_u = 0xfff0,
    max_u,
    pub fn arithmetic(op: u16) bool {
        return (op >= 106 and op <= 108) or op == 110 or (op >= 112 and op <= 118);
    }
    pub fn fromCode(op: u16) ?Op {
        if (arithmetic(op) or (op >= 70 and op <= 79) or op == @backingInt(Op.min_u) or op == @backingInt(Op.max_u)) return @fromBackingInt(@intCast(op));
        return null;
    }
};
pub const Word = union(enum) {
    literal: u32,
    variable: Variable,
    binary: struct { op: Op, lhs: Ref, rhs: Ref },
};
pub const Distance = union(enum) { fixed: u64, word: Ref };
pub const Goal = union(enum) {
    unset,
    /// Every assignment satisfying the clauses must make this word nonzero.
    predicate: Ref,
    memory: struct { base: Ref, offset: u32, width: Ref, capacity: u64 },
    extent: struct { steps: [6]Ref, count: usize, offset: u32, width: Ref, length: Ref },
    segment: struct { start: Ref, width: Ref, available: u32 },
};
// One row describes a possible invocation or return. All fields in a
// row hold together. Different groups of rows are independent.
pub const Field = struct {
    id: Variable,
    lo: u32,
    hi: u32,
    zeros: u5,
    room: ?u64 = null,
    width: ?Variable = null,
};
pub const Row = struct { fields: []const Field, pages: u32 };
pub const Clause = union(enum) {
    alternatives: []const Row,
    guard: struct { condition: Ref, taken: bool },
    choice: struct { id: Variable, condition: Ref, yes: Ref, no: Ref },
    bounds: struct { id: Variable, lo: u32, hi: u32, zeros: u5 },
    pages: Variable,
    conditional: struct { condition: Ref, yes: u32, no: u32 },
    completed: struct { base: Ref, width: Distance, ceiling: u64 },
};
words: std.ArrayList(Word) = .empty,
clauses: std.ArrayList(Clause) = .empty,
goal: Goal = .unset,

pub fn reset(ir: *Ir) void {
    ir.goal = .unset;
    ir.words.clearRetainingCapacity();
    ir.clauses.clearRetainingCapacity();
}
pub fn add(ir: *Ir, a: std.mem.Allocator, word: Word) !Ref {
    const i = ir.words.items.len;
    try ir.words.append(a, word);
    return @fromBackingInt(@intCast(i));
}
pub fn assume(ir: *Ir, a: std.mem.Allocator, clause: Clause) !void {
    try ir.clauses.append(a, clause);
}

// Only checked, backward-indexed expressions may reach a backend.
// Malformed IR is a compiler error, never evidence for a proof.
pub fn validate(ir: *const Ir) error{InvalidProofIr}!void {
    const invalid = error.InvalidProofIr;
    const n = ir.words.items.len;
    var variables: usize = 0;
    for (ir.words.items, 0..) |node, i| switch (node) {
        .literal => {},
        .variable => |k| {
            if (k > variables or k >= 64) return invalid;
            if (k == variables) variables += 1;
        },
        .binary => |b| if (@backingInt(b.lhs) >= i or @backingInt(b.rhs) >= i) return invalid,
    };
    switch (ir.goal) {
        .unset => return invalid,
        .predicate => |p| if (@backingInt(p) >= n) return invalid,
        .memory => |m| if (@backingInt(m.base) >= n or @backingInt(m.width) >= n) return invalid,
        .segment => |s| if (@backingInt(s.start) >= n or @backingInt(s.width) >= n) return invalid,
        .extent => |e| {
            if (e.count > e.steps.len or @backingInt(e.length) >= n or @backingInt(e.width) >= n) return invalid;
            for (e.steps[0..e.count]) |step| if (@backingInt(step) >= n) return invalid;
        },
    }
    for (ir.clauses.items) |c| switch (c) {
        .alternatives => |rows| {
            if (ir.goal != .memory or rows.len == 0) return invalid;
            for (rows) |row| {
                if (row.pages > 65536) return invalid;
                for (row.fields) |field| {
                    if (field.id >= variables or field.lo > field.hi) return invalid;
                    if (field.room) |bytes| if (bytes > 1 << 32) return invalid;
                    if (field.width) |id| if (id >= variables) return invalid;
                }
            }
        },
        .guard => |g| if (@backingInt(g.condition) >= n) return invalid,
        .bounds => |b| if (b.id >= variables) return invalid,
        .choice => |v| if (v.id >= variables or @backingInt(v.condition) >= n or @backingInt(v.yes) >= n or @backingInt(v.no) >= n) return invalid,
        .pages => |id| if (ir.goal != .memory or id >= variables) return invalid,
        .conditional => |v| if (ir.goal != .memory or @backingInt(v.condition) >= n) return invalid,
        .completed => |v| {
            if (ir.goal != .memory or @backingInt(v.base) >= n) return invalid;
            if (v.width == .word and @backingInt(v.width.word) >= n) return invalid;
        },
    };
}

test "a capacity fact cannot justify an allocation or segment length" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var ir = Ir{};
    const x = try ir.add(a, .{ .variable = 0 });
    ir.goal = .{ .memory = .{ .base = x, .offset = 0, .width = x, .capacity = page_bytes } };
    try ir.assume(a, .{ .pages = 0 });
    try ir.validate();
    ir.goal = .{ .segment = .{ .start = x, .width = x, .available = 8 } };
    try std.testing.expectError(error.InvalidProofIr, ir.validate());
    ir.goal = .{ .extent = .{ .count = 0, .steps = undefined, .offset = 0, .width = x, .length = x } };
    try std.testing.expectError(error.InvalidProofIr, ir.validate());
}

test "proof graph requires a root and strictly earlier operands" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var ir = Ir{};
    const x = try ir.add(a, .{ .literal = 1 });
    ir.goal = .{ .predicate = @fromBackingInt(1) };
    try std.testing.expectError(error.InvalidProofIr, ir.validate());
    const y = try ir.add(a, .{ .binary = .{ .op = .add, .lhs = x, .rhs = x } });
    ir.goal = .{ .segment = .{ .start = x, .width = y, .available = 2 } };
    try ir.validate();
    ir.words.items[1].binary.rhs = y;
    try std.testing.expectError(error.InvalidProofIr, ir.validate());
    ir.reset();
    try std.testing.expectError(error.InvalidProofIr, ir.validate());
}
