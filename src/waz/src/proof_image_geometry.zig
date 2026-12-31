//! Coordinate arithmetic and byte lanes, independent of pixel values.
const std = @import("std");
const m = @import("proof_wat_math.zig");
const Query = @import("proof_numeric.zig");
const Word = Query.Word;
const io = std.testing.io;

fn literal(node: m.Cursor) !u32 {
    var c = try node.children();
    if (!node.is("i32.const")) return error.ExpectedConstant;
    const v = try std.fmt.parseInt(u32, try c.word(), 0);
    try c.done();
    return v;
}

fn reversals(body: m.Cursor) ![4]u32 {
    var mask = [4]u32{ 0, 0, 0, 0 };
    inline for (1..4) |turn| {
        var k: [1]m.Cursor = undefined;
        try m.shape(try m.nth(body, "if", "", turn + 1), std.fmt.comptimePrint("(if (i32.eq (local.get $rotation) (i32.const {d})) (then (local.set $flip (i32.xor (local.get $flip) ?))))", .{turn}), &k);
        mask[turn] = try literal(k[0]);
        if (mask[turn] > 3) return error.InvalidFlip;
    }
    return mask;
}

test "image math orientation scan agrees with flips followed by clockwise rotation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try m.func(try m.source(a, "transform"), "$orient");
    const mask = try reversals(body);
    try m.shape(try m.assignment(body, "$swapped", 0), "(i32.and (local.get $rotation) (i32.const 1))", &.{});
    try m.shape(try m.assignment(body, "$dx", 0), "(select (local.get $h) (i32.const 1) (local.get $swapped))", &.{});
    try m.shape(try m.assignment(body, "$dy", 0), "(select (i32.const 1) (local.get $w) (local.get $swapped))", &.{});
    var horizontal: [2]m.Cursor = undefined;
    var vertical: [2]m.Cursor = undefined;
    try m.shape(try m.nth(body, "if", "", 5),
        \\(if (i32.and (local.get $flip) (i32.const 1)) (then (local.set $row ?) (local.set $dx ?)))
    , &horizontal);
    try m.shape(try m.nth(body, "if", "", 6),
        \\(if (i32.and (local.get $flip) (i32.const 2)) (then (local.set $row ?) (local.set $dy ?)))
    , &vertical);
    try m.shape(try m.assignment(body, "$i", 0), "(local.get $row)", &.{});
    try m.shape(try m.assignment(body, "$i", 1), "(i32.add (local.get $i) (local.get $dx))", &.{});
    try m.shape(try m.assignment(body, "$row", 2), "(i32.add (local.get $row) (local.get $dy))", &.{});

    var q = Query{ .a = a };
    const w = try q.input(1, 16384);
    const h = try q.input(1, 16384);
    const x = try q.input(0, 16383);
    const y = try q.input(0, 16383);
    try q.assume(try q.op(.lt_u, x, w));
    try q.assume(try q.op(.lt_u, y, h));
    const one = try q.literal(1);
    const xmax = try q.op(.sub, w, one);
    const ymax = try q.op(.sub, h, one);
    const rx = try q.op(.sub, xmax, x);
    const ry = try q.op(.sub, ymax, y);
    // Each mirror is its own inverse on the corresponding full axis.
    var ok = try q.op(.bit_and, try q.op(.eq, x, try q.op(.sub, xmax, rx)), try q.op(.eq, y, try q.op(.sub, ymax, ry)));
    ok = try q.op(.bit_and, ok, try q.op(.bit_and, try q.op(.lt_u, rx, w), try q.op(.lt_u, ry, h)));
    for (mask, 0..) |toggle, turn| {
        const swapped = turn % 2 == 1;
        for (0..4) |flip| {
            const actual = flip ^ toggle;
            var dx = if (swapped) h else one;
            var dy = if (swapped) one else w;
            var origin = try q.literal(0);
            if (actual & 1 != 0) {
                origin = try q.lower(horizontal[0], &.{ .{ "$w", w }, .{ "$dx", dx } });
                dx = try q.lower(horizontal[1], &.{.{ "$dx", dx }});
            }
            if (actual & 2 != 0) {
                origin = try q.lower(vertical[0], &.{ .{ "$h", h }, .{ "$dy", dy }, .{ "$row", origin } });
                dy = try q.lower(vertical[1], &.{.{ "$dy", dy }});
            }
            // Closed form of the two checked constant-step recurrences.
            const scan = try q.op(.add, origin, try q.op(.add, try q.op(.mul, x, dx), try q.op(.mul, y, dy)));
            const u = if (flip & 1 == 0) x else rx;
            const v = if (flip & 2 == 0) y else ry;
            const nu = try q.op(.sub, xmax, u);
            const nv = try q.op(.sub, ymax, v);
            const point: [2]Word = switch (turn) {
                0 => .{ u, v },
                1 => .{ nv, u },
                2 => .{ nu, nv },
                3 => .{ v, nu },
                else => unreachable,
            };
            const ref = try q.op(.add, point[0], try q.op(.mul, point[1], if (swapped) h else w));
            ok = try q.op(.bit_and, ok, try q.op(.eq, scan, ref));
        }
    }
    try q.prove(io, "16 orientation maps", ok);
}

test "image math EXIF orientations match the eight row and column directions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mask = try reversals(try m.func(try m.source(a, "transform"), "$orient"));
    var k: [2]m.Cursor = undefined;
    try m.shape(try m.nth(try m.source(a, "metadata"), "func", "$exifAxes", 0),
        \\(func $exifAxes (param $orientation i32) (result i32 i32) (local $shift i32)
        \\ (local.set $shift (i32.shl (i32.sub (local.get $orientation) (i32.const 1)) (i32.const 1)))
        \\ (i32.and (i32.shr_u ? (local.get $shift)) (i32.const 3))
        \\ (i32.and (i32.shr_u ? (local.get $shift)) (i32.const 3)))
    , &k);
    const turns = try literal(k[0]);
    const flips = try literal(k[1]);
    // Bits 0 and 1 reverse input columns and rows. Bit 2 swaps the axes.
    for ([_]u32{ 0, 1, 3, 2, 4, 6, 7, 5 }, 0..) |expected, i| {
        const shift: u5 = @intCast(i * 2);
        const turn = (turns >> shift) & 3;
        const flip = (flips >> shift) & 3;
        try std.testing.expectEqual(expected, ((turn & 1) << 2) | (flip ^ mask[turn]));
    }
}

const Labels = [16]u8;

fn shuffle(node: m.Cursor, vectors: *const [8]Labels, defined: usize) !Labels {
    if (!node.is("i8x16.shuffle")) return error.ExpectedShuffle;
    var args = try node.children();
    var lanes: Labels = undefined;
    for (&lanes) |*index| index.* = try std.fmt.parseInt(u5, try args.word(), 10);
    var sources: [2]Labels = undefined;
    for (&sources) |*source| {
        const input = try args.take();
        if (!input.is("local.get")) return error.ExpectedVector;
        var op = try input.children();
        const name = try op.word();
        try op.done();
        const names = [_][]const u8{ "$a", "$b", "$c", "$d", "$p", "$q", "$r", "$s" };
        for (names[0..defined], 0..) |candidate, i| {
            if (!std.mem.eql(u8, candidate, name)) continue;
            source.* = vectors[i];
            break;
        } else return error.ExpectedVector;
    }
    try args.done();
    for (&lanes) |*j| j.* = sources[j.* / 16][j.* % 16];
    return lanes;
}

test "image math transpose4x4 routes every byte to its transposed 32-bit lane" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try m.func(try m.source(arena.allocator(), "transform"), "$transpose4x4");
    var vectors: [8]Labels = undefined;
    for (0..4) |row| {
        for (0..16) |i| vectors[row][i] = @intCast(16 * row + i);
    }
    var args = body;
    _ = try args.word();
    while (args.is("param") or args.is("result") or args.is("local")) _ = try args.take();
    for ([_][]const u8{ "$p", "$q", "$r", "$s" }, 4..) |name, i| {
        const set = try args.take();
        if (!set.is("local.set")) return error.UnexpectedInstruction;
        var assign = try set.children();
        try std.testing.expectEqualStrings(name, try assign.word());
        vectors[i] = try shuffle(try assign.take(), &vectors, i);
        try assign.done();
    }
    for (0..4) |column| {
        const out = try shuffle(try args.take(), &vectors, 8);
        for (out, 0..) |source, j| try std.testing.expectEqual(16 * (j / 4) + 4 * column + j % 4, source);
    }
    try args.done();
}
