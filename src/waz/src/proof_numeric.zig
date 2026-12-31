//! Numeric obligations for folded WAT expressions. Keep inputs explicit:
//! unknown operators and unbound locals invalidate the proof.
const std = @import("std");
const Ir = @import("proof_ir.zig");
const smt = @import("proof_smt.zig");
const Report = @import("proof_report.zig").Report;
const Cursor = @import("wat_tokens.zig").Cursor;
const Query = @This();
const S = []const u8;
pub const Word = Ir.Ref;
pub const Binding = struct { S, Word };

a: std.mem.Allocator,
ir: Ir = .{},
variables: u8 = 0,

pub fn literal(q: *Query, n: u32) !Word {
    return q.ir.add(q.a, .{ .literal = n });
}

pub fn input(q: *Query, lo: u32, hi: u32) !Word {
    const id = q.variables;
    q.variables += 1;
    const v = try q.ir.add(q.a, .{ .variable = id });
    try q.ir.assume(q.a, .{ .bounds = .{ .id = id, .lo = lo, .hi = hi, .zeros = 0 } });
    return v;
}

pub fn op(q: *Query, kind: Ir.Op, x: Word, y: Word) !Word {
    return q.ir.add(q.a, .{ .binary = .{ .op = kind, .lhs = x, .rhs = y } });
}

pub fn assume(q: *Query, condition: Word) !void {
    try q.ir.assume(q.a, .{ .guard = .{ .condition = condition, .taken = true } });
}

pub fn lower(q: *Query, node: Cursor, bindings: []const Binding) error{ OutOfMemory, UnsupportedExpression, ExpectedList, ExpectedAtom, ExpectedToken, ExtraTokens }!Word {
    var args = try node.children();
    if (node.is("i32.const")) {
        const n = std.fmt.parseInt(u32, try args.word(), 0) catch return error.UnsupportedExpression;
        try args.done();
        return q.literal(n);
    }
    if (node.is("local.get")) {
        const name = try args.word();
        try args.done();
        for (bindings) |binding| if (std.mem.eql(u8, binding[0], name)) return binding[1];
        return error.UnsupportedExpression;
    }
    if (node.is("select")) {
        const yes = try q.lower(try args.take(), bindings);
        const no = try q.lower(try args.take(), bindings);
        const condition = try q.lower(try args.take(), bindings);
        try args.done();
        const id = q.variables;
        const result = try q.input(0, std.math.maxInt(u32));
        try q.ir.assume(q.a, .{ .choice = .{ .id = id, .condition = condition, .yes = yes, .no = no } });
        return result;
    }
    const kind = std.StaticStringMap(Ir.Op).initComptime(.{
        .{ "i32.add", .add },     .{ "i32.sub", .sub },   .{ "i32.mul", .mul },
        .{ "i32.shl", .shl },     .{ "i32.lt_u", .lt_u }, .{ "i32.gt_u", .gt_u },
        .{ "i32.and", .bit_and }, .{ "i32.xor", .xor },   .{ "i32.shr_u", .shr_u },
    }).get(node.text()) orelse return error.UnsupportedExpression;
    const lhs = try q.lower(try args.take(), bindings);
    const rhs = try q.lower(try args.take(), bindings);
    try args.done();
    // A fixed left shift is multiplication in the word ring. Use a common
    // representation so the solver can normalize products before bit-blasting.
    if (kind == .shl) switch (q.ir.words.items[@backingInt(rhs)]) {
        .literal => |n| return q.op(.mul, lhs, try q.literal(@as(u32, 1) << @truncate(n))),
        else => {},
    };
    return q.op(kind, lhs, rhs);
}

// A zero predicate asks whether the domain itself has a witness. Never
// accept an inconsistent set of hypotheses as a successful proof.
pub fn prove(q: *Query, io: std.Io, name: S, predicate: Word) !void {
    q.ir.goal = .{ .predicate = try q.literal(0) };
    const domain = try smt.render(q.a, &q.ir);
    q.ir.goal = .{ .predicate = predicate };
    const bad = try smt.render(q.a, &q.ir);
    var script: std.ArrayList(u8) = .empty;
    try script.appendSlice(q.a, "(set-logic QF_BV)\n(set-option :timeout 5000)\n");
    for (0..q.variables) |i| try script.print(q.a, "(declare-const x{d} (_ BitVec 32))\n", .{i});
    try script.print(q.a, "(assert {s})\n(check-sat)\n(assert {s})\n(check-sat-using (then (using-params simplify :som true :mul2concat false) qfbv))\n", .{ domain, bad });
    try check(io, name, script.items);
}

pub fn check(io: std.Io, name: S, script: S) !void {
    var answers: [2]Report.Answer = undefined;
    try Report.checkScript(io, script, &answers);
    if (answers[0] != .sat or answers[1] != .proved) {
        std.log.info("{s}: domain {s}, counterexample query {s}", .{ name, @tagName(answers[0]), @tagName(answers[1]) });
        if (answers[0] == .proved) return error.EmptyDomain;
        if (answers[0] == .unknown or answers[1] == .unknown) return error.Inconclusive;
        return error.Counterexample;
    }
}

test "resample predicate rejects a shifted origin and an empty domain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var q = Query{ .a = arena.allocator() };
    const y = try q.input(0, 16_383);
    const half_pixels = try q.op(.mul, y, try q.literal(2));
    try std.testing.expectError(error.Counterexample, q.prove(std.testing.io, "wrong units", try q.op(.eq, y, half_pixels)));
    try q.assume(try q.op(.gt_u, y, try q.literal(16_383)));
    try std.testing.expectError(error.EmptyDomain, q.prove(std.testing.io, "impossible row", try q.op(.eq, y, y)));
}
