const std = @import("std");
const Bytes = @import("../bytes.zig");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "per-call bit counts survive forwarding and the zero input" {
    inline for ([_]struct { op: []const u8, first: u32, second: u32 }{
        .{ .op = "i32.clz", .first = 32, .second = 26 },
        .{ .op = "i32.ctz", .first = 32, .second = 3 },
        .{ .op = "i32.popcnt", .first = 0, .second = 2 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $count (param i32) (result i32) (
        ++ case.op ++
            \\ (local.get 0)))
            \\ (func $through (param i32) (result i32) (call $count (local.get 0)))
            \\ (func (export "run") (param i32)
            \\   (drop (i32.load8_u (call $through (i32.const 0))))
            \\   (drop (i32.load8_u (call $through (i32.const 40))))
            \\   (drop (i32.load8_u (call $through (local.get 0))))))
        , &.{});
        for (r.sites.items[0..2], [_]u32{ case.first, case.second }) |site, expected| {
            try std.testing.expectEqual(expected, site.address_min);
            try std.testing.expectEqual(expected, site.address_max);
        }
        try std.testing.expectEqual(0, r.sites.items[2].address_min);
        try std.testing.expectEqual(32, r.sites.items[2].address_max);
    }
}

test "recurrent shifts use wasm masked distances and allow wraparound" {
    inline for ([_]struct { update: []const u8, lo: u32, hi: u32 }{
        .{ .update = "(i32.shr_u (global.get $g) (i32.const 33))", .lo = 0, .hi = 1024 },
        .{ .update = "(i32.shl (global.get $g) (i32.const 54))", .lo = 0, .hi = std.math.maxInt(u32) },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (global $g (mut i32) (i32.const 0))
            \\ (func $step (drop (i32.load8_u (global.get $g))) (global.set $g
        ++ case.update ++ "))" ++
            \\ (func (export "run") (param $n i32)
            \\   (global.set $g (i32.const 1024))
            \\   (loop $l (call $step)
            \\     (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
        , &.{});
        try std.testing.expectEqual(case.lo, r.sites.items[0].address_min);
        if (case.hi != std.math.maxInt(u32)) try std.testing.expectEqual(case.hi, r.sites.items[0].address_max);
    }
}

test "unsigned scaled quotients retain the factor bound with a strict fractional bias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (func (export "run") (param $x i32) (param $y i32) (local $d i32)
        \\ (local.set $d (select (local.get $x) (local.get $y) (i32.gt_u (local.get $x) (local.get $y))))
        \\ (drop (i32.load8_u (i32.div_u
        \\  (i32.add (i32.mul (local.get $x) (i32.const 65535))
    ;
    const suffix = ") (local.get $d))))))";
    const fit = try checkedModule(arena.allocator(), prefix ++ "(i32.shr_u (local.get $d) (i32.const 1))" ++ suffix, &.{});
    try std.testing.expectEqual(65535, fit.sites.items[0].address_max);
    const extra = try checkedModule(arena.allocator(), prefix ++ "(i32.shr_u (local.get $d) (i32.const 32))" ++ suffix, &.{});
    try std.testing.expect(extra.sites.items[0].status == .unproven);
}

test "only a completed division makes its divisor nonzero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 2)
        \\ (global $a (mut i32) (i32.const 0))
        \\ (func (export "init") (param $n i32)
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (global.set $a (local.get $n)))
        \\ (func (export "quotient") (param i32)
        \\   (drop (i32.div_u (local.get 0) (global.get $a)))
        \\   (drop (i32.load (i32.const 100))))
        \\ (func (export "remainder") (param i32)
        \\   (drop (i32.rem_u (local.get 0) (global.get $a)))
        \\   (drop (i32.load (i32.const 100))))
        \\ (func (export "bypass") (param i32)
        \\   (if (local.get 0) (then (drop (i32.rem_u (i32.const 0) (global.get $a)))))
        \\   (drop (i32.load (i32.const 100)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items[0..2]) |site| try std.testing.expect(site.independent);
    try std.testing.expectEqual(.unproven, r.sites.items[2].status);
}

test "scaled mixed radix indices require both digit bounds and a nonwrapping extent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const start = checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32) (param $m i32) (param $x i32) (param $y i32) (local $p i32)
        \\  (if (i32.eqz (local.get $m)) (then unreachable))
        \\  (if (i32.eqz (local.get $n)) (then unreachable))
        \\  (if (i32.ge_u (local.get $x) (i32.const 23)) (then unreachable))
        \\  (if (i32.ge_u (local.get $y) (i32.const 23)) (then unreachable))
    ;
    const end =
        \\  (local.set $p (call $take (i32.shl (i32.mul (local.get $n) (local.get $m)) (i32.const 2))))
        \\  (local.set $x (i32.div_u (i32.mul (local.get $x) (local.get $n)) (i32.const 23)))
        \\  (local.set $y (i32.div_u (i32.mul (local.get $y) (local.get $m)) (i32.const 23)))
        \\  (drop (i32.load (i32.add (local.get $p) (i32.shl (i32.add (local.get $x) (i32.mul (local.get $n) (local.get $y))) (i32.const 2)))))
        \\  (drop (i32.load (i32.add (local.get $p) (i32.shl (i32.add (local.get $n) (i32.mul (local.get $n) (local.get $y))) (i32.const 2)))))))
    ;
    const bounded = try checkedModule(arena.allocator(), start ++
        \\  (if (i32.gt_u (local.get $n) (i32.const 256)) (then unreachable))
        \\  (if (i32.gt_u (local.get $m) (i32.const 256)) (then unreachable))
    ++ end, &.{});
    try std.testing.expect(bounded.sites.items[0].live_allocation);
    try std.testing.expect(!bounded.sites.items[1].live_allocation);
    const wrapping = try checkedModule(arena.allocator(), start ++ end, &.{});
    try std.testing.expect(!wrapping.sites.items[0].live_allocation);
}

test "shift intervals respect masked counts and signed bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $i i32) (param $n i32)
        \\  (drop (i32.load (i32.shl (i32.const 1) (i32.and (local.get $n) (i32.const 7)))))
        \\  (drop (i32.load (i32.shl (i32.const 1)
        \\   (select (i32.const 31) (i32.const 32) (local.get $n)))))
        \\  (if (i32.lt_s (local.get $i) (i32.const 0)) (then return))
        \\  (if (i32.gt_s (local.get $i) (i32.const 4096)) (then return))
        \\  (drop (i32.load (i32.shr_s (local.get $i) (i32.const 2))))))
    , &.{});
    try std.testing.expectEqual(128, r.sites.items[0].address_max);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expectEqual(1024, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[2].independent);
}

test "residue clipping at interval extremes does not invent an address" {
    const Site = @import("../proof_report.zig").Site;
    var site = Site{ .function = "", .instruction = "", .memory = 0, .initial_pages = 0, .known_pages = 0, .address_min = 1, .address_max = 0xffffffff, .offset = 0, .width_max = 8, .end_bound = 0x100000000 };
    site.intersectResidues(1);
    try std.testing.expectEqual(64, site.address_min);
    try std.testing.expectEqual(0xffffffc0, site.address_max);
    try std.testing.expectEqual(0xffffffc8, site.endMax());
    site.address_min = 62;
    site.address_max = 64;
    site.intersectResidues(2);
    try std.testing.expectEqual(62, site.address_min);
    try std.testing.expectEqual(64, site.address_max);
    site.intersectResidues(1);
    try std.testing.expectEqual(64, site.address_min);
    try std.testing.expectEqual(64, site.address_max);
}

test "scaled array bounds require a nonwrapping extent and a full element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "bounded") (param $n i32) (param $i i32) (local $p i32)
        \\  (if (i32.gt_u (local.get $n) (i32.const 1000000000)) (then return))
        \\  (local.set $p (call $take (i32.shl (local.get $n) (i32.const 2))))
        \\  (if (i32.lt_u (local.get $i) (local.get $n)) (then
        \\   (drop (i32.load (i32.add (local.get $p) (i32.mul (i32.const 4) (local.get $i)))))
        \\   (drop (i32.load offset=1 (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 2))))))))
        \\ (func (export "unbounded") (param $n i32) (param $i i32) (local $p i32)
        \\  (local.set $p (call $take (i32.shl (local.get $n) (i32.const 2))))
        \\  (if (i32.lt_u (local.get $i) (local.get $n)) (then
        \\   (drop (i32.load (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 2)))))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "unsigned minimum bounds subtraction but signed minimum can wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32)
        \\  (local.set 0 (i32.and (local.get 0) (i32.const 255)))
        \\  (drop (i32.load (i32.sub (local.get 0)
        \\    (select (local.get 1) (local.get 0) (i32.gt_u (local.get 0) (local.get 1))))))
        \\  (drop (i32.load (i32.sub (local.get 0)
        \\    (select (local.get 0) (local.get 1) (i32.lt_s (local.get 0) (local.get 1))))))))
    , &.{});
    try std.testing.expectEqual(255, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "mask corrections use signed coefficients and reject intervals spanning zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1) (func (export "run") (param $x i32)
        \\ (drop (i32.load (i32.sub (i32.or (local.get $x) (i32.const 37)) (local.get $x))))
        \\ (drop (i32.load (i32.sub (local.get $x) (i32.and (local.get $x) (i32.const -16)))))
        \\ (drop (i32.load (i32.sub (i32.and (local.get $x) (i32.const -16)) (local.get $x))))))
    , &.{});
    try std.testing.expectEqual(37, report.sites.items[0].address_max);
    try std.testing.expectEqual(15, report.sites.items[1].address_max);
    try std.testing.expect(report.sites.items[2].status == .unproven);
}

test "narrowing a wide product requires an unsigned bound on the exact product" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\(func $mul (param i32 i32) (result i32) (local $p i64)
        \\  (local.set $p (i64.mul (i64.extend_i32_u (local.get 1)) (i64.extend_i32_u (local.get 0))))
        \\  (if (
    ;
    const suffix =
        \\ (i64.extend_i32_u (i32.const 65532))) (then unreachable))
        \\  (i32.wrap_i64 (local.get $p)))
        \\(func $run (export "run") (param i32)
        \\  (drop (i32.load (call $mul (local.get 0) (i32.const 4))))
        \\  (drop (i32.load (local.get 0)))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ "i64.gt_u (local.get $p)" ++ suffix, &.{});
    try std.testing.expectEqual(65532, good.sites.items[0].address_max);
    try std.testing.expectEqual(16383, good.sites.items[1].address_max);
    inline for (.{ "i64.gt_s (local.get $p)", "i64.gt_u (i64.extend_i32_u (local.get 1))" }) |test_expr| {
        const unrelated = try checkedModule(arena.allocator(), prefix ++ test_expr ++ suffix, &.{});
        for (unrelated.sites.items) |site| try std.testing.expect(site.status == .unproven);
    }
}

test "biased address formation needs an unwrapped symbol and a complete in-array access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$table", "0", 256, "i32", 16);
    ,
        \\(module (memory 1)
        \\ (func $index (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1)))
        \\ (func (export "run") (param $x i32) (local $n i32)
        \\  (local.set $n (i32.and (local.get $x) (i32.const 60)))
        \\  (drop (i32.load (call $index (i32.sub (global.get $table) (i32.const 16))
        \\    (i32.add (local.get $n) (i32.const 16)))))
        \\  (drop (i32.load (i32.add (i32.sub (global.get $table) (i32.const 16)) (local.get $n))))
        \\  (drop (i32.load offset=1 (i32.add (i32.sub (global.get $table) (i32.const 16))
        \\    (i32.add (local.get $n) (i32.const 16)))))
        \\  (drop (i32.load (i32.add (i32.sub (global.get $table) (i32.const 257))
        \\    (i32.add (local.get $n) (i32.const 257)))))))
    );
    const valid = [_]bool{ true, false, false, false };
    try std.testing.expectEqual(valid.len, r.sites.items.len);
    for (valid, r.sites.items) |ok, site| {
        try std.testing.expectEqual(ok, site.live_allocation);
        try std.testing.expectEqual(ok, site.static_extent != null);
    }
}

test "linked zero displacements disappear only from addition at emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body = @import("../stack_ir.zig"){ .extra = .{ .a = a } };
    try body.add(32, 0, 1);
    try body.extra.uint(0);
    try body.add(65, 0, 1);
    body.last().relative = 0;
    try body.add(106, 2, 1);
    try body.add(33, 1, 0);
    try body.extra.uint(1);
    var out = Bytes{ .a = a };
    try body.emit(&out);
    try std.testing.expectEqualSlices(u8, "\x20\x00\x21\x01\x0b", out.b.items);
    try std.testing.expectEqual(4, body.code.items.len);
    try std.testing.expectEqual(0, body.code.items[1].relative.?);
    body.code.items[1].relative = null;
    body.code.items[1].object = 1;
    out.b.clearRetainingCapacity();
    try body.emit(&out);
    try std.testing.expectEqualSlices(u8, "\x20\x00\x21\x01\x0b", out.b.items);
    try std.testing.expectEqual(1, body.code.items[1].object.?);
    body.code.items[1].arg = 8;
    out.b.clearRetainingCapacity();
    try body.emit(&out);
    try std.testing.expectEqualSlices(u8, "\x20\x00\x41\x08\x6a\x21\x01\x0b", out.b.items);
    body.code.items[1].arg = 0;
    body.code.items[2].op = 108;
    out.b.clearRetainingCapacity();
    try body.emit(&out);
    try std.testing.expectEqualSlices(u8, "\x20\x00\x41\x00\x6c\x21\x01\x0b", out.b.items);
}

test "only an unsigned order on the same address and anchor discharges carry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "(i32.lt_u (local.get $p) (global.get $base))",
        "(i32.gt_u (global.get $base) (local.get $p))",
        "(i32.lt_s (local.get $p) (global.get $base))",
        "(i32.lt_u (local.get $p) (global.get $other))",
        "(i32.lt_u (local.get $different) (global.get $base))",
        "(i32.gt_u (local.get $p) (global.get $base))",
    }, 0..) |guard, i| {
        const module = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $other (mut i32) (i32.const 0))
            \\ (global $size (mut i32) (i32.const 32))
            \\ (func (export "start") (param $addr i32) (param $different i32) (local $p i32)
            \\   (global.set $base (local.get $addr))
            \\   (local.set $p (i32.add (global.get $base) (global.get $tail)))
            \\   (if
            ,
            guard,
            \\    (then unreachable))
            \\   (call $check (local.get $p) (global.get $size))
            \\   (memory.fill (local.get $p) (i32.const 0) (global.get $size))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$prefix", "$base", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$prefix");
        , module);
        try std.testing.expectEqual(i < 2, r.sites.items[0].flex_extents.len != 0);
    }
}

test "the divisor bounds products of clamped unsigned quotients" {
    const module =
        \\(module (memory 1)
        \\ (func $min (param $a i32) (param $b i32) (result i32)
        \\   (select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b))))
        \\ (func (export "run") (param $d i32) (param $rows i32) (local $q i32)
        \\   (local.set $q (i32.div_u (i32.const 1200) (local.get $d)))
        \\   (drop (i32.load8_u (i32.mul (call $min (local.get $rows) (local.get $q)) (local.get $d))))))
    ;
    for ([_][2]S{
        .{ "1200", "1200" },
        .{ "(local.get $q)) (local.get $d)", "(local.get $q)) (i32.and (local.get $d) (i32.const 255))" },
        .{ "(call $min", "(i32.and" },
        .{ "i32.lt_u", "i32.gt_u" },
        .{ "i32.div_u", "i32.div_s" },
        .{ "(local.get $q)) (local.get $d)", "(local.get $q)) (local.get $rows)" },
        .{ "(call $min", "(i32.or" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, module, change[0], change[1]);
        const r = try checkedModule(a, body, &.{});
        errdefer std.debug.print("clamped product case {d}\n", .{i});
        try std.testing.expectEqual(i < 3, r.sites.items[0].address_max <= 1200);
    }
}

test "unsigned quotient bounds include the last remainder and never wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $quotient (param i32) (result i32) (i32.div_u (local.get 0) (i32.const 10)))
        \\ (func (export "run") (param $i i32)
        \\   (if (i32.ge_u (call $quotient (local.get $i)) (i32.const 100)) (then (return)))
        \\   (drop (i32.load8_u offset=64536 (local.get $i)))
        \\   (drop (i32.load8_u offset=64537 (local.get $i))))
        \\ (func (export "large") (param $x i32)
        \\   (if (i32.gt_u (i32.div_u (local.get $x) (i32.const 65537)) (i32.const 65535)) (then (return)))
        \\   (drop (i32.load8_u (local.get $x))))
        \\ (func (export "zero") (result i32)
        \\   (i32.rem_u (i32.const 1) (i32.const 0))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, ok| try std.testing.expectEqual(ok, site.independent);
}

test "count instructions bound indices without assuming the high word is zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "bits") (param i32 i64)
        \\   (drop (i32.load8_u offset=65503 (i32.clz (local.get 0))))
        \\   (drop (i32.load8_u offset=65504 (i32.clz (local.get 0))))
        \\   (drop (i32.load8_u offset=65504 (i32.ctz (i32.or (local.get 0) (i32.const 1)))))
        \\   (drop (i32.load8_u offset=65527 (i32.popcnt (i32.and (local.get 0) (i32.const 255)))))
        \\   (drop (i32.load8_u offset=65472 (i32.wrap_i64 (i64.clz (i64.or (local.get 1) (i64.const 1))))))
        \\   (drop (i32.load8_u offset=65503 (i32.wrap_i64 (i64.ctz (local.get 1)))))
        \\   (drop (i32.load8_u offset=65503 (i32.wrap_i64 (i64.popcnt (local.get 1)))))
        \\   (drop (i32.load8_u offset=65471 (i32.wrap_i64 (i64.popcnt (local.get 1)))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, true, true, true, false, false, true }) |site, ok|
        try std.testing.expectEqual(ok, site.independent);
}

test "remainders bound live offsets only for the matching divisor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $len i32) (param $i i32) (param $other i32)
        \\   (local $p i32)
        \\   (local.set $p (call $take (local.get $len)))
        \\   (drop (i32.load8_u (i32.add (local.get $p) (i32.rem_u (local.get $i) (local.get $len)))))
        \\   (drop (i32.load8_u (i32.add (local.get $p) (i32.rem_u (local.get $i) (local.get $other)))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "prior access covers a masked base plus only a bounded displacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1 32)
        \\  (func (export "run") (param i32 i32 i32) (local $base i32)
        \\   (drop (i32.load offset=15 (local.get 0)))
        \\   (local.set $base (i32.and (local.get 0) (local.get 1)))
        \\   (drop (i32.load (i32.add (local.get $base) (i32.and (local.get 2) (i32.const 15)))))
        \\   (drop (i32.load (i32.add (local.get $base) (local.get 2))))))
    , &.{});
    try std.testing.expectEqual(.dominated, r.sites.items[1].status);
    try std.testing.expectEqual(.unproven, r.sites.items[2].status);
}

test "inverse bounds distinguish translated intervals from wrapping end addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "known") (param $x i32)
        \\  (if (i32.ge_u (i32.sub (local.get $x) (i32.const 1)) (i32.const 120000)) (then unreachable))
        \\  (call $reserve (i32.add (local.get $x) (i32.const 32)))
        \\  (drop (v128.load offset=16 (local.get $x))))
        \\ (func (export "wrap") (param $x i32)
        \\  (call $reserve (i32.add (local.get $x) (i32.const 32)))
        \\  (drop (v128.load offset=16 (local.get $x)))))
    , &.{});
    const a = r.sites.items[0];
    try std.testing.expectEqual(120000, a.address_max);
    try std.testing.expect(a.independent and !a.live_allocation);
    const b = r.sites.items[1];
    try std.testing.expectEqual(std.math.maxInt(u32), b.address_max);
    try std.testing.expect(!b.independent and !b.live_allocation);
}

test "expanded remainders and unsigned clipped differences retain operand identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "expanded") (param $n i32) (param $d i32) (param $other i32) (local $q i32)
        \\  (if (i32.gt_u (local.get $d) (i32.const 65535)) (then return))
        \\  (local.set $q (i32.div_u (local.get $n) (local.get $d)))
        \\  (drop (i32.load8_u offset=1 (i32.sub (local.get $n) (i32.mul (local.get $q) (local.get $d)))))
        \\  (drop (i32.load8_u offset=1 (i32.sub (local.get $n) (i32.mul (local.get $d) (local.get $q)))))
        \\  (drop (i32.load8_u offset=2 (i32.sub (local.get $n) (i32.mul (local.get $q) (local.get $d)))))
        \\  (drop (i32.load8_u (i32.sub (local.get $n) (i32.mul (local.get $q) (local.get $other)))))
        \\  (drop (i32.load8_u (i32.sub (local.get $other) (i32.mul (local.get $q) (local.get $d))))))
        \\ (func (export "maximum") (param $n i32) (local $v i32)
        \\  (local.set $v (select (local.get $n) (i32.const 65535) (i32.gt_u (local.get $n) (i32.const 65535))))
        \\  (drop (i32.load8_u (i32.sub (local.get $v) (local.get $n))))
        \\  (drop (i32.load8_u offset=1 (i32.sub (local.get $v) (local.get $n)))))
        \\ (func (export "minimum") (param $d i32) (local $v i32)
        \\  (local.set $d (i32.or (local.get $d) (i32.const 16)))
        \\  (local.set $v (select (i32.const 65551) (local.get $d) (i32.lt_u (i32.const 65551) (local.get $d))))
        \\  (drop (i32.load8_u (i32.sub (i32.const 65551) (local.get $v))))
        \\  (drop (i32.load8_u offset=1 (i32.sub (i32.const 65551) (local.get $v)))))
        \\ (func (export "signed") (param $n i32) (local $v i32)
        \\  (local.set $v (select (local.get $n) (i32.const 65535) (i32.gt_s (local.get $n) (i32.const 65535))))
        \\  (drop (i32.load8_u (i32.sub (local.get $v) (local.get $n))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, true, false, false, false, true, false, true, false, false }) |site, ok|
        try std.testing.expectEqual(ok, site.independent);
}

test "signed SIMD lanes span zero and require a bias before indexing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "signed8") (param v128) (local $x i32)
        \\  (local.set $x (i8x16.extract_lane_s 0 (local.get 0)))
        \\  (drop (i32.load8_u offset=65280 (i32.add (local.get $x) (i32.const 128))))
        \\  (drop (i32.load8_u (local.get $x))))
        \\ (func (export "signed16") (param v128) (local $x i32)
        \\  (local.set $x (i16x8.extract_lane_s 3 (local.get 0)))
        \\  (drop (i32.load8_u (i32.add (local.get $x) (i32.const 32768))))
        \\  (drop (i32.load8_u (local.get $x))))
        \\ (func (export "word") (param v128)
        \\  (drop (i32.load8_u (i32x4.extract_lane 2 (local.get 0))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, true, false, false }) |site, ok|
        try std.testing.expectEqual(ok, site.independent);
}

test "a descending index stays below its entry only if all translations preserve unsigned order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        .{ "16", "" },
        .{ "15", "" },
        .{ "16", "(if (local.get $flag) (then (local.set $left (i32.add (local.get $left) (i32.const 17)))))" },
    }, 0..) |variant, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 0 960)
            \\ (func $run (export "run") (param $p i32) (param $len i32) (param $flag i32)
            \\   (local $left i32) (local $cap i32)
            \\   (local.set $cap (i32.shl (memory.size) (i32.const 16)))
            \\   (if (i32.gt_u (local.get $p) (local.get $cap)) (then unreachable))
            \\   (if (i32.gt_u (local.get $len) (i32.sub (local.get $cap) (local.get $p))) (then unreachable))
            \\   (local.set $left (local.get $len))
            \\   (block $done (loop $back
            \\     (br_if $done (i32.lt_u (local.get $left) (i32.const
        ++ " " ++ variant[0] ++
            \\     )))
            \\     (local.set $left (i32.sub (local.get $left) (i32.const 16)))
        ++ variant[1] ++
            \\     (drop (v128.load (i32.add (local.get $p) (local.get $left))))
            \\     (br $back)))))
        , &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[0].status == .unproven);
    }
}

test "only a complete nonwrapping traversal bounds its input length from above" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "offset=60084 (local.get $n)",
        "offset=60085 (local.get $n)",
        "(i32.sub (local.get $n) (i32.const 1))",
        "offset=60084 (local.get $n)",
    }, 0..) |address, k| {
        // The last legal record occupies bytes [65532, 65536) at n=5451.
        // At n=0 the loop runs once and n-1 wraps to the largest i32.
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func (export "run") (param $n i32) (param $skip i32)
            \\   (local $i i32)
            \\   (block $done
            \\     (loop $fill
        ++ (if (k == 3) " (br_if $done (local.get $skip))" else "") ++
            \\       (i32.store offset=4 (i32.add (i32.const 128) (i32.mul (local.get $i) (i32.const 12))) (local.get $n))
            \\       (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
        ++ "   (drop (i32.load8_u " ++ address ++ "))))", &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        const load = r.sites.items[1];
        try std.testing.expectEqual(k == 0, load.status != .unproven);
        try std.testing.expect(!load.independent and !load.live_allocation);
    }
}

test "leading-zero shifts depend on the original SSA value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "project") (param $x i32) (param $y i32) (local $k i32)
        \\   (local.set $k (i32.sub (i32.const 29) (i32.clz (local.get $x))))
        \\   (drop (i32.load8_u (i32.shr_u (local.get $x) (local.get $k))))
        \\   (local.set $x (local.get $y))
        \\   (drop (i32.load8_u (i32.shr_u (local.get $x) (local.get $k))))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(7, r.sites.items[0].address_max);
    try std.testing.expectEqual(std.math.maxInt(u32), r.sites.items[1].address_max);
}

test "a branch bounds derived loop arguments on its own edge including tuple results" {
    const module =
        \\(module (memory 1)
        \\ (func $step (param $p i32) (param $d i32) (result i32 i32)
        \\   (i32.const 777)
        \\   (i32.add (local.get $p) (i32.shl (local.get $d) (i32.const 2))))
        \\ (func $run (export "run") (param $arg i32)
        \\   (local $p i32) (local $q i32)
        \\   (local.set $p (i32.const 256)) (local.set $q (i32.const 384))
        \\   (loop $walk
        \\     (drop (i32.load (local.get $p)))
        \\     (call $step (local.get $q) (i32.and (local.get $arg) (i32.const 7))) local.set $p drop
        \\     (call $step (local.get $p) (i32.const 2)) local.set $q drop
        \\     (br_if $walk (i32.lt_u (local.get $p) (i32.const 1024))))
        \\   (call $step (local.get $arg) (local.get $arg)) drop drop))
    ;
    // With a negative step the first trip gives the maximum 384 + 28.
    for ([_]S{ "2", "-96" }, [_]u32{ 256, 0 }, [_]u32{ 1020, 412 }) |delta, lower, upper| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const step = try std.mem.concat(a, u8, &.{ "(local.get $p) (i32.const ", delta, ")" });
        const wat = try std.mem.replaceOwned(u8, a, module, "(local.get $p) (i32.const 2)", step);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(lower, r.sites.items[0].address_min);
        try std.testing.expectEqual(upper, r.sites.items[0].address_max);
    }
}

test "nonzero products exclude zero factors without inverting a wrapping multiplication" {
    const module =
        \\(module (memory 1)
        \\ (func $run (export "run") (param $x i32) (param $y i32)
        \\    (local $p i32) (local $q i32)
        \\    (local.set $p (i32.and (local.get $x) (i32.const 127)))
        \\    (local.set $q (i32.and (local.get $y) (i32.const 63)))
        \\    (if (i32.gt_u (i32.sub (i32.mul (local.get $p) (local.get $q)) (i32.const 1)) (i32.const 150))
        \\      (then (return)))
        \\    (drop (i32.load8_u (local.get $p)))
        \\    (drop (i32.load8_u (local.get $q)))))
    ;
    for ([_]S{ "1", "0" }, [_]u32{ 1, 0 }) |delta, lower| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const term = try std.mem.concat(a, u8, &.{ "(i32.const ", delta, ")" });
        const wat = try std.mem.replaceOwned(u8, a, module, "(i32.const 1)", term);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items, [_]u32{ 127, 63 }) |site, upper| {
            try std.testing.expectEqual(lower, site.address_min);
            try std.testing.expectEqual(upper, site.address_max);
        }
    }
}

test "a completed reservation limits earlier arithmetic only at subsequent calls" {
    const module = checkedAllocatorModule ++
        \\ (func $before (param $addr i32)
        \\   (if (i32.lt_u (local.get $addr) (i32.const 4096))
        \\     (then (drop (i32.load8_u (local.get $addr))))))
        \\ (func $after (param $addr i32)
        \\   (if (i32.lt_u (local.get $addr) (i32.const 4096))
        \\     (then (drop (i32.load8_u (local.get $addr))))))
        \\ (func $run (export "run") (param $n i32) (local $p i32)
        \\   (local.set $p (i32.add (i32.const 128) (i32.mul (local.get $n) (i32.const 3))))
        \\   (call $before (local.get $p))
        \\   (call $check (local.get $p) (i32.add (i32.const 8) (i32.shr_u (local.get $n) (i32.const 1))))
        \\   (call $after (local.get $p))))
    ;
    // Masking the count to five bits makes 33 equivalent to 1.
    // A shift by 31 leaves enough freedom to wrap back to zero.
    for ([_]S{ "1", "33", "31" }, [_]u32{ 128, 128, 0 }) |shift, lower| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const term = try std.mem.concat(a, u8, &.{ "(local.get $n) (i32.const ", shift, ")" });
        const wat = try std.mem.replaceOwned(u8, a, module, "(local.get $n) (i32.const 1)", term);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(0, r.sites.items[0].address_min);
        try std.testing.expectEqual(lower, r.sites.items[1].address_min);
    }
}

test "constant control selects call inputs but keeps every access in the report" {
    const module =
        \\(module (memory 1)
        \\ (global $switch (mut i32) (i32.const 0))
        \\ (func $read (param $p i32) (drop (i32.load8_u (local.get $p))))
        \\ (func $forward (drop (i32.load8_u (i32.const 20))) (call $read (i32.const 4)))
        \\ (func $run (export "run") (param $x i32)
        \\   (global.set $switch (i32.const 0))
        \\   (if (global.get $switch) (then (call $forward)))
        \\   (call $read (i32.const 100))))
    ;
    for ([_]S{ "(i32.const 0)", "(local.get $x)" }, [_]u32{ 100, 4 }) |replacement, lower| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const setter = try std.mem.concat(a, u8, &.{ "global.set $switch ", replacement });
        const wat = try std.mem.replaceOwned(u8, a, module, "global.set $switch (i32.const 0)", setter);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        var checked = false;
        for (r.sites.items) |site| {
            if (site.address_max == 20) {
                try std.testing.expectEqual(lower == 100, site.control_excluded);
            } else {
                try std.testing.expectEqual(lower, site.address_min);
                try std.testing.expectEqual(100, site.address_max);
                try std.testing.expect(!site.control_excluded);
                checked = true;
            }
        }
        try std.testing.expect(checked);
    }
}

test "only reachable global writes reopen suspended branches across invocations" {
    const cases = [_]struct { extra: S, reachable: bool }{
        .{ .extra = "", .reachable = false },
        .{ .extra = "(func (export \"reset\") (global.set $start (i32.const 0)))", .reachable = false },
        .{ .extra = "(func (export \"late\") (call $enable))", .reachable = true },
        .{ .extra = "(export \"start\" (global $start))", .reachable = true },
        .{ .extra = "(func (export \"late\") (global.set $second (i32.const 1)) unreachable)", .reachable = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $start (mut i32) (i32.const 0))
            \\ (global $second (mut i32) (i32.const 0))
            \\ (global $end (mut i32) (i32.const 0))
            \\ (func $read (param $p i32) (drop (i32.load8_u (local.get $p))))
            \\ (func $enable (global.set $start (i32.const 1)))
            \\ (func $run (export "run")
            \\   (if (i32.ne (global.get $end) (i32.const 0)) (then
            \\     (call $enable)
            \\     (drop (i32.load8_u (i32.const 33)))
            \\     (call $read (i32.const 4))))
            \\   (if (global.get $second) (then (global.set $end (i32.const 1))))
            \\   (if (global.get $start) (then (global.set $second (i32.const 1))))
            \\   (call $read (i32.const 100)))
            ,
            case.extra,
            ")",
        });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| {
            if (site.address_max == 33) {
                try std.testing.expectEqual(!case.reachable, site.control_excluded);
            } else {
                try std.testing.expectEqual(100, site.address_max);
                try std.testing.expectEqual(@as(u32, if (case.reachable) 4 else 100), site.address_min);
                try std.testing.expect(!site.control_excluded);
            }
        }
    }
}

test "cross-entry global joins retain structural bounds on dormant reads" {
    const cases = [_]struct { entry: S, lo: u32 }{
        .{ .entry = "", .lo = 160 },
        .{ .entry = "(export \"set\" (func $set))", .lo = 40 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $ptr (mut i32) (i32.const 160))
            \\ (global $enabled (mut i32) (i32.const 0))
            \\ (func $sink (param $p i32) (drop (i32.load8_u (local.get $p))))
            \\ (func $set
            \\   (global.set $ptr (i32.const 40))
            \\   (call $sink (i32.const 80)))
            \\ (func $run (export "run")
            \\   (drop (i32.load8_u (global.get $ptr)))
            \\   (if (global.get $enabled) (then (call $set))))
            ,
            case.entry,
            ")",
        });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| {
            if (std.mem.eql(u8, site.function, "$sink")) {
                try std.testing.expectEqual(80, site.address_min);
                try std.testing.expectEqual(80, site.address_max);
                try std.testing.expectEqual(case.entry.len == 0, site.control_excluded);
            } else {
                try std.testing.expectEqual(case.lo, site.address_min);
                try std.testing.expectEqual(160, site.address_max);
                try std.testing.expect(!site.control_excluded);
            }
        }
    }
}

test "completed ranges follow block arguments only when every predecessor supplies the bound" {
    const module = checkedAllocatorModule ++
        \\ (func $read (param $v i32)
        \\   (if (i32.lt_u (local.get $v) (i32.const 4096)) (then (drop (i32.load8_u (local.get $v))))))
        \\ (func $run (export "run") (param $n i32) (param $flag i32) (local $p i32)
        \\   (if (local.get $flag)
        \\     (then
        \\       (local.set $p (i32.add (i32.const 128) (i32.mul (local.get $n) (i32.const 3))))
        \\       (call $check (local.get $p) (i32.add (i32.const 8) (i32.shr_u (local.get $n) (i32.const 1)))))
        \\     (else
        \\       (local.set $p (i32.add (i32.const 128) (i32.mul (local.get $n) (i32.const 3))))
        \\       (call $check (local.get $p) (i32.shr_u (local.get $n) (i32.const 2)))))
        \\   (call $read (local.get $p))))
    ;
    for ([_]S{ "(i32.const 2)", "(i32.const 31)" }, [_]u32{ 128, 0 }) |shift, lower| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, module, "(i32.const 2)", shift);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(lower, r.sites.items[0].address_min);
        try std.testing.expectEqual(4095, r.sites.items[0].address_max);
    }
}

test "a lower bound on a logical shift propagates to its dividend with a variable shift count" {
    const module = checkedAllocatorModule ++
        \\ (func $run (export "run") (param $x i32) (param $y i32) (local $p i32) (local $q i32)
        \\   (local.set $p (i32.and (local.get $x) (i32.const 255)))
        \\   (local.set $q (i32.and (local.get $y) (i32.const 255)))
        \\   (if (i32.lt_u (i32.shr_u (local.get $p) (local.get $q)) (i32.const 45)) (then return))
        \\   (drop (i32.load8_u (local.get $p)))
        \\   (drop (i32.load8_u (local.get $q)))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), module, &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(45, r.sites.items[0].address_min);
    try std.testing.expectEqual(0, r.sites.items[1].address_min);
    try std.testing.expectEqual(255, r.sites.items[1].address_max);
}
