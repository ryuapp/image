//! Source matching for numerical proofs. Read WAT as data only.
const std = @import("std");
const wat = @import("wat_tokens.zig");
pub const Cursor = wat.Cursor;
const S = []const u8;
const io = std.testing.io;

pub fn source(a: std.mem.Allocator, comptime path: S) !Cursor {
    return wat.parse(a, try std.Io.Dir.cwd().readFileAlloc(io, "../wasm/" ++ path ++ ".wat", a, .limited(1024 * 1024)));
}

// Select an instruction by opcode and, where present, its first immediate.
// Do not depend on line numbers, whitespace or comments.
fn search(body: Cursor, op: S, name: S, skip: *usize) !?Cursor {
    var it = body;
    while (it.more()) {
        const node = try it.take();
        if (!node.list()) continue;
        const args = try node.children();
        if (node.is(op) and (name.len == 0 or args.is(name))) {
            if (skip.* == 0) return node;
            skip.* -= 1;
        }
        if (try search(args, op, name, skip)) |hit| return hit;
    }
    return null;
}

pub fn nth(body: Cursor, op: S, name: S, index: usize) !Cursor {
    var skip = index;
    return try search(body, op, name, &skip) orelse {
        std.debug.print("missing {s} {s} #{d}\n", .{ op, name, index });
        return error.MissingExpression;
    };
}

pub fn func(file: Cursor, name: S) !Cursor {
    return (try nth(file, "func", name, 0)).children();
}

pub fn assignment(body: Cursor, local: S, index: usize) !Cursor {
    var args = try (try nth(body, "local.set", local, index)).children();
    _ = try args.word();
    const value = try args.take();
    try args.done();
    return value;
}

// Match a folded instruction tree. Each '?' captures exactly one operand
// for symbolic lowering, even when that operand is itself an expression.
fn matchTree(node: Cursor, spec: Cursor, holes: *[]Cursor) !void {
    if (spec.is("?")) {
        if (holes.len == 0) return error.MissingCapture;
        holes.*[0] = node;
        holes.* = holes.*[1..];
        return;
    }
    if (node.list() != spec.list() or !node.is(spec.text())) return error.UnexpectedExpression;
    if (!spec.list()) return;
    var actual = try node.children();
    var expected = try spec.children();
    while (expected.more()) try matchTree(try actual.take(), try expected.take(), holes);
    try actual.done();
}

pub fn shape(node: Cursor, pattern: S, captures: []Cursor) !void {
    var buf: [8192]u8 = undefined;
    var mem = std.heap.FixedBufferAllocator.init(&buf);
    var spec = try wat.parse(mem.allocator(), pattern);
    var rest = captures;
    matchTree(node, try spec.take(), &rest) catch |err| {
        std.debug.print("expected {s} at {s}\n", .{ pattern, node.text() });
        return err;
    };
    try spec.done();
    if (rest.len != 0) return error.ExtraCaptures;
}

pub fn checkPixelMath(file: Cursor) !void {
    try shape(try nth(try func(file, "$weighted"), "call", "$weightedPixel", 0),
        \\(call $weightedPixel (call $pixelF (local.get $p)) (local.get $w))
    , &.{});
    try shape(try nth(try func(file, "$weightedPixel"), "f32x4.mul", "", 0),
        \\(f32x4.mul (f32x4.replace_lane 3 (local.get $v) (f32.const 1))
        \\  (f32x4.splat (f32.mul (local.get $w) (f32x4.extract_lane 3 (local.get $v)))))
    , &.{});
    const straight = try func(file, "$straight");
    try shape(try assignment(straight, "$a", 0), "(f32x4.extract_lane 3 (local.get $v))", &.{});
    try shape(try nth(straight, "if", "", 0),
        \\(if (f32.le (local.get $a) (f32.const 0)) (then (return (v128.const i32x4 0 0 0 0))))
    , &.{});
    try shape(try nth(straight, "f32x4.replace_lane", "", 0),
        \\(f32x4.replace_lane 3 (f32x4.div (local.get $v) (f32x4.splat (local.get $a))) (local.get $a))
    , &.{});
    try shape(try nth(file, "func", "$packF", 0),
        \\(func $packF (param $v v128) (result i32)
        \\  (local.set $v (i32x4.trunc_sat_f32x4_s (f32x4.add (local.get $v) (f32x4.splat (f32.const 0.5)))))
        \\  (local.set $v (i16x8.narrow_i32x4_s (local.get $v) (local.get $v)))
        \\  (i32x4.extract_lane 0 (i8x16.narrow_i16x8_u (local.get $v) (local.get $v))))
    , &.{});
}
