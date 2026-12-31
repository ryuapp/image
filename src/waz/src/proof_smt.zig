//! SMT-LIB backend for the flat proof IR.
const std = @import("std");
const Ir = @import("proof_ir.zig");
const Writer = @This();
const S = []const u8;
a: std.mem.Allocator,
ir: *const Ir,
text: std.ArrayList(u8) = .empty,

fn put(w: *Writer, s: S) !void {
    try w.text.appendSlice(w.a, s);
}
fn print(w: *Writer, comptime fmt: S, args: anytype) !void {
    try w.text.print(w.a, fmt, args);
}
fn word(w: *Writer, id: Ir.Ref) error{OutOfMemory}!void {
    switch (w.ir.words.items[@backingInt(id)]) {
        .literal => |v| try w.print("(_ bv{d} 32)", .{v}),
        .variable => |v| try w.print("x{d}", .{v}),
        .binary => |b| {
            const name: S = switch (b.op) {
                .min_u, .max_u => {
                    try w.put("(let ((a ");
                    try w.word(b.lhs);
                    try w.put(") (b ");
                    try w.word(b.rhs);
                    return w.put(if (b.op == .min_u) ")) (ite (bvult a b) a b))" else ")) (ite (bvugt a b) a b))");
                },
                .eq => "=",
                .ne => "distinct",
                .lt_s => "bvslt",
                .lt_u => "bvult",
                .gt_s => "bvsgt",
                .gt_u => "bvugt",
                .le_s => "bvsle",
                .le_u => "bvule",
                .ge_s => "bvsge",
                .ge_u => "bvuge",
                .add => "bvadd",
                .sub => "bvsub",
                .mul => "bvmul",
                .div_u => "bvudiv",
                .rem_u => "bvurem",
                .bit_and => "bvand",
                .bit_or => "bvor",
                .xor => "bvxor",
                .shl => "bvshl",
                .shr_s => "bvashr",
                .shr_u => "bvlshr",
            };
            const compare = !Ir.Op.arithmetic(@backingInt(b.op));
            const shift = b.op == .shl or b.op == .shr_s or b.op == .shr_u;
            if (compare) try w.put("(ite ");
            try w.print("({s} ", .{name});
            try w.word(b.lhs);
            try w.put(if (shift) " (bvand " else " ");
            try w.word(b.rhs);
            try w.put(if (shift) " (_ bv31 32)))" else ")");
            if (compare) try w.put(" #x00000001 #x00000000)");
        },
    }
}
fn widen(w: *Writer, ref: Ir.Ref) !void {
    try w.put("((_ zero_extend 32) ");
    try w.word(ref);
    try w.put(")");
}
fn fixed(w: *Writer, bytes: u64) !void {
    try w.print("(_ bv{d} 64)", .{bytes});
}
fn addWidth(w: *Writer, offset: u32, width: Ir.Ref) !void {
    try w.put("(bvadd ");
    try w.fixed(offset);
    try w.put(" ");
    try w.widen(width);
    try w.put(")");
}
// The memory that held [base, stop) contains at least ceil(stop / page)
// pages. Only an end beyond that lower bound can be a counterexample.
fn completed(w: *Writer, base: Ir.Ref, width: Ir.Distance, ceiling: u64) !void {
    try w.put(" (let ((stop (bvadd ");
    try w.widen(base);
    try w.put(" ");
    switch (width) {
        .fixed => |v| try w.fixed(v),
        .word => |v| try w.widen(v),
    }
    try w.stopBound(ceiling);
}
fn stopBound(w: *Writer, ceiling: u64) !void {
    try w.put("))) (and (bvule stop ");
    try w.fixed(ceiling);
    try w.put(") (bvugt end ");
    try w.pageCeiling("stop");
    try w.put(")))");
}
fn pageCeiling(w: *Writer, comptime value: S) !void {
    const low = Ir.page_bytes - 1;
    try w.print("(bvand (bvadd #x{x:0>16} {s}) #x{x:0>16})", .{ low, value, ~low });
}
fn constraint(w: *Writer, clause: Ir.Clause) error{OutOfMemory}!void {
    switch (clause) {
        .alternatives => |rows| {
            try w.put(" (or");
            for (rows) |row| {
                try w.put(" (and (bvugt end ");
                try w.fixed(Ir.page_bytes * row.pages);
                try w.put(")");
                for (row.fields) |b| {
                    if (b.lo == b.hi) {
                        try w.print(" (= x{d} (_ bv{d} 32))", .{ b.id, b.lo });
                    } else {
                        try w.constraint(.{ .bounds = .{ .id = b.id, .lo = b.lo, .hi = b.hi, .zeros = b.zeros } });
                    }
                    if (b.room) |bytes| {
                        try w.print(" (let ((stop (bvadd (concat #x00000000 x{d}) ", .{b.id});
                        try w.fixed(bytes);
                        try w.stopBound(1 << 32);
                    }
                    if (b.width) |id| {
                        try w.print(" (let ((stop (bvadd (concat #x00000000 x{d}) (concat #x00000000 x{d})", .{ b.id, id });
                        try w.stopBound(1 << 32);
                    }
                }
                try w.put(")");
            }
            try w.put(")");
        },
        .completed => |c| try w.completed(c.base, c.width, c.ceiling),
        .pages => |k| try w.print(" (bvugt end (concat #x0000 (concat x{d} #x0000)))", .{k}),
        .conditional => |c| {
            try w.put(" (bvugt end (ite (distinct ");
            try w.word(c.condition);
            try w.put(" #x00000000) ");
            try w.fixed(Ir.page_bytes * c.yes);
            try w.put(" ");
            try w.fixed(Ir.page_bytes * c.no);
            try w.put("))");
        },
        .choice => |c| {
            try w.print(" (= x{d} (ite (distinct ", .{c.id});
            try w.word(c.condition);
            try w.put(" #x00000000) ");
            try w.word(c.yes);
            try w.put(" ");
            try w.word(c.no);
            try w.put("))");
        },
        .guard => |g| {
            try w.put(if (g.taken) " (distinct " else " (= ");
            try w.word(g.condition);
            try w.put(" #x00000000)");
        },
        .bounds => |b| {
            if (b.lo != 0) try w.print(" (bvuge x{d} (_ bv{d} 32))", .{ b.id, b.lo });
            if (b.hi != std.math.maxInt(u32)) try w.print(" (bvule x{d} (_ bv{d} 32))", .{ b.id, b.hi });
            if (b.zeros != 0) try w.print(" (= (bvand x{d} (_ bv{d} 32)) #x00000000)", .{ b.id, (@as(u32, 1) << b.zeros) - 1 });
        },
    }
}
pub fn render(a: std.mem.Allocator, ir: *const Ir) !S {
    try ir.validate();
    var w = Writer{ .a = a, .ir = ir };
    switch (ir.goal) {
        .unset => unreachable,
        .predicate => |p| {
            try w.put("(and (= ");
            try w.word(p);
            try w.put(" #x00000000)");
        },
        .memory => |m| {
            try w.put("(let ((end (bvadd ");
            try w.widen(m.base);
            try w.put(" ");
            try w.addWidth(m.offset, m.width);
            try w.put("))) (and (bvugt end ");
            try w.fixed(m.capacity);
            try w.put(")");
        },
        .extent => |e| {
            try w.put("(and (bvugt ");
            for (e.steps[0..e.count]) |step| {
                try w.put("(bvadd ");
                try w.widen(step);
                try w.put(" ");
            }
            try w.addWidth(e.offset, e.width);
            for (0..e.count) |_| try w.put(")");
            try w.put(" ");
            try w.widen(e.length);
            try w.put(")");
        },
        .segment => |s| {
            try w.put("(and (bvugt (bvadd ");
            try w.widen(s.start);
            try w.put(" ");
            try w.widen(s.width);
            try w.put(") ");
            try w.fixed(s.available);
            try w.put(")");
        },
    }
    for (ir.clauses.items) |clause| try w.constraint(clause);
    try w.put(if (ir.goal == .memory) "))" else ")");
    return w.text.items;
}

// A single counterexample in any caller invalidates a universal proof.
// Each term is a complete query with local let bindings.
pub fn anyCaller(a: std.mem.Allocator, terms: []const S) !S {
    if (terms.len == 0) return error.InvalidProofIr;
    if (terms.len == 1) return a.dupe(u8, terms[0]);
    var result: std.ArrayList(u8) = .empty;
    try result.appendSlice(a, "(or");
    for (terms) |term| {
        try result.append(a, ' ');
        try result.appendSlice(a, term);
    }
    try result.append(a, ')');
    return result.items;
}

test "empty caller sets do not produce a vacuous proof" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidProofIr, anyCaller(a, &.{}));
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    try std.testing.expectEqualStrings("(or false true)", try anyCaller(pool.allocator(), &.{ "false", "true" }));
}
