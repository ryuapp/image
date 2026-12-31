const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a scaled displacement computed before a guard uses only the forwarding edge" {
    const layout =
        \\wat.array(subject, "$a", "0", 256, "i32", 16);
        \\wat.array(subject, "$b", "0", 512, "i32", 16);
    ;
    for ([_][]const u8{ "(local.get $i)", "(local.get $other)" }, 0..) |operand, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param $i i32) (param $other i32) (local $p i32)
            \\   (local.set $i (i32.and (local.get $i) (i32.const 15)))
            \\   (local.set $p (i32.add (select (global.get $a) (global.get $b) (local.get $other))
            \\                          (i32.shl (local.get $i) (i32.const 2))))
            \\   (drop (i32.load offset=4 (local.get $p)))
            \\   (if (i32.eq
            ,
            operand,
            \\     (i32.const 15)) (then (return)))
            \\   (drop (i32.load offset=4 (local.get $p)))
            \\   (drop (i32.load offset=5 (local.get $p)))))
        });
        const r = try checkedStorage(a, layout, wat);
        const sites = r.sites.items;
        try std.testing.expect(!sites[0].live_allocation);
        try std.testing.expectEqual(i == 0, sites[1].live_allocation);
        try std.testing.expect(!sites[2].live_allocation);
    }
}

test "guarded array kernels retain independently bounded alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$front", "0", 64, "i8", 8);
        \\wat.array(subject, "$back", "0", 192, "i8", 20);
    ,
        \\(module (memory 1)
        \\ (func $write (param $base i32) (param $n i32) (param $run i32)
        \\   (if (local.get $run) (then
        \\     (memory.fill (local.get $base) (i32.const 0) (local.get $n)))))
        \\ (func (export "run")
        \\   (call $write (global.get $front) (i32.const 8) (i32.const 1))
        \\   (call $write (global.get $back) (i32.const 20) (i32.const 0))))
    );
    const site = r.sites.items[0];
    try std.testing.expect(site.live_allocation);
    try std.testing.expectEqual(2, site.static_alternatives.len);
}

test "a checked scalar index may be computed with a live relocated base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $check (param $i i32) (result i32)
        \\   (if (i32.eqz (memory.size)) (then unreachable))
        \\   (if (i32.ge_u (local.get $i) (i32.const 8)) (then unreachable))
        \\   (local.get $i))
        \\ (func $save (param $i i32) (result i32)
        \\   (global.set $saved (local.get $i)) (i32.const 0))
        \\ (func $valid (param $i i32) (result i32)
        \\   (i32.add (global.get $tab) (i32.mul (call $check (local.get $i)) (i32.const 4))))
        \\ (func $impure (param $i i32) (result i32)
        \\   (i32.add (global.get $tab) (call $save (local.get $i))))
        \\ (func $copy (result i32) (local $p i32)
        \\   (local.set $p (global.get $tab))
        \\   (i32.add (local.get $p) (call $save (local.get $p))))
        \\ (func (export "read") (param $i i32)
        \\   (drop (i32.load (call $valid (local.get $i))))
        \\   (drop (i32.load (call $impure (local.get $i))))
        \\   (drop (i32.load (call $copy)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(.result, (sites[0].local_reference orelse return error.MissingReceiver).kind);
    for (sites[1..]) |site| try std.testing.expectEqual(null, site.local_reference);
}

test "recurrent upper bounds cover guarded decrements and possible underflow" {
    inline for ([_]struct { guard: []const u8, high: u32 }{
        .{ .guard = "(if (i32.eqz (global.get $g)) (then (return)))", .high = 6000 },
        .{ .guard = "", .high = std.math.maxInt(u32) },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (global $g (mut i32) (i32.const 0))
            \\ (func $step
            \\   (drop (i32.load8_u (global.get $g)))
        ++ case.guard ++
            \\   (global.set $g (i32.sub (global.get $g) (i32.const 1))))
            \\ (func (export "run") (param $n i32)
            \\   (global.set $g (i32.const 6000))
            \\   (loop $l (call $step)
            \\     (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
        , &.{});
        try std.testing.expectEqual(case.high, r.sites.items[0].address_max);
    }
}

test "guard slack bounds the sum of wrapped operands without assuming subtraction order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$buf", "0", 37, "i8", 101);
    ,
        \\(module (memory 1)
        \\ (func $guard (param $i i32) (param $n i32) (param $limit i32)
        \\   (if (i32.gt_u (local.get $i) (local.get $limit)) (then unreachable))
        \\   (if (i32.gt_u (local.get $n) (i32.sub (local.get $limit) (local.get $i))) (then unreachable)))
        \\ (func (export "put") (param $a i32) (param $b i32) (param $n i32) (local $i i32)
        \\   (local.set $i (i32.sub (local.get $a) (local.get $b)))
        \\   (call $guard (local.get $i) (local.get $n) (i32.const 101))
        \\   (memory.fill (i32.add (global.get $buf) (local.get $i)) (i32.const 1) (local.get $n))
        \\   (memory.fill (i32.add (global.get $buf) (local.get $i)) (i32.const 1)
        \\     (i32.add (local.get $n) (i32.const 1))))
        \\ (func (export "wrapped") (param $i i32) (param $n i32)
        \\   (if (i32.gt_u (local.get $n) (i32.sub (i32.const 101) (local.get $i))) (then unreachable))
        \\   (memory.fill (i32.add (global.get $buf) (local.get $i)) (i32.const 1) (local.get $n))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(138, sites[0].endMax());
    try std.testing.expectEqual(139, sites[1].endMax());
    try std.testing.expect(sites[0].live_allocation and !sites[1].live_allocation);
    try std.testing.expect(sites[2].endMax() > 1 << 32);
    try std.testing.expect(!sites[2].live_allocation);
}

test "SSA pulls unsigned constraints through compound guards without losing wraparound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32)
        \\   (if (i32.or
        \\       (i32.gt_u (i32.sub (local.get 0) (i32.const 1)) (i32.const 127))
        \\       (i32.gt_u (i32.add (local.get 1) (i32.const 1)) (i32.const 127)))
        \\       (then return))
        \\   (drop (i32.load8_u (local.get 0)))
        \\   (drop (i32.load8_u (local.get 1)))))
    , &.{});
    try std.testing.expectEqual(128, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "congruence holes narrow guard edges without a prior memory operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $visit (param i32)
        \\   (if (i32.gt_u (local.get 0) (i32.const 65538)) (then return))
        \\   (drop (i32.load8_u (local.get 0))))
        \\ (func (export "run") (param i32 i32)
        \\   (call $visit (i32.add (i32.and (local.get 0) (i32.const -64))
        \\      (select (i32.const 3) (i32.const 17) (local.get 1))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[0].address_max < 65536);
}

test "alignment through a combined low-bit check follows formal identities on every normal return" {
    const layout =
        \\wat.array(subject, "$cells", "0", 96, "i16", 16);
        \\wat.access(subject, "$fetch", "$cells", "i32.load16_u", "0", -96);
    ;
    const start =
        \\(module (memory 1)
        \\ (func $guard (param $x i32) (param $y i32) (param $early i32)
    ;
    const tail =
        \\ (func (export "run") (param i32 i32 i32)
        \\   (if (i32.lt_u (local.get 0) (i32.const 96)) (then unreachable))
        \\   (if (i32.ge_u (local.get 0) (i32.const 128)) (then unreachable))
        \\   (call $guard (local.get 1) (local.get 0) (local.get 2))
        \\   (drop (call $fetch (local.get 0)))))
    ;
    const both = "(if (i32.and (i32.or (local.get $x) (local.get $y)) (i32.const 1)) (then unreachable))";
    for ([_][]const u8{
        both,
        "(if (local.get $early) (then (return)))" ++ both,
        "(local.set $y (i32.const 0))" ++ both,
        "(if (i32.and (i32.xor (local.get $x) (local.get $y)) (i32.const 1)) (then unreachable))",
        "(if (i32.and (i32.or (local.get $x) (local.get $y)) (i32.const 2)) (then unreachable))",
    }, 0..) |guard, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, layout, try std.mem.concat(a, u8, &.{ start, guard, ")", tail }));
        const site = r.sites.items[0];
        try std.testing.expectEqual(i == 0, site.live_allocation);
        try std.testing.expectEqual(if (i == 0) @as(u32, 126) else 127, site.address_max);
    }
}

test "guarded decreasing dividend bounds a rounded step passed to another function" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $part (param $x i32) (param $d i32) (result i32)
        \\   (i32.div_u (i32.add (local.get $x) (i32.sub (local.get $d) (i32.const 1))) (local.get $d)))
        \\ (func $observe (param $k i32)
        \\   (drop (i32.load8_u (local.get $k))))
        \\ (func (export "run") (param $n i32) (param $stop i32)
        \\   (local $d i32) (local $k i32)
        \\   (if (i32.or (i32.gt_u (local.get $n) (i32.const 197)) (i32.eqz (local.get $stop))) (then unreachable))
        \\   (if (i32.eqz (local.get $n)) (then return))
        \\   (local.set $d (i32.const 5))
        \\   (loop $again
        \\     (local.set $k (call $part (local.get $n) (local.get $d)))
        \\     (call $observe (local.get $k))
        \\     (if (i32.eq (local.get $stop) (i32.const 7)) (then return))
        \\     (local.set $n (i32.sub (local.get $n) (local.get $k)))
        \\     (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        \\     (br_if $again (local.get $n)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].address_max <= 197);
}

test "unsigned choice guards constrain only the operands forced by the branch" {
    const cases = [_]struct {
        op: S,
        other: S = "(local.get $b)",
        below: bool = true,
        bounded: bool,
    }{
        .{ .op = "call $max", .bounded = true },
        .{ .op = "call $min", .bounded = false },
        .{ .op = "call $min", .below = false, .bounded = true },
        .{ .op = "call $max", .below = false, .bounded = false },
        .{ .op = "i32.or", .bounded = true },
        .{ .op = "i32.and", .bounded = false },
        .{ .op = "i32.and", .below = false, .bounded = true },
        .{ .op = "i32.or", .below = false, .bounded = false },
        .{ .op = "call $min", .other = "(i32.const 501)", .bounded = true },
        .{ .op = "call $min", .other = "(i32.const 500)", .bounded = false },
        .{ .op = "call $max", .other = "(i32.const 499)", .below = false, .bounded = true },
        .{ .op = "call $max", .other = "(i32.const 500)", .below = false, .bounded = false },
    };
    for (cases, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $min (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func $max (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.gt_u (local.get 0) (local.get 1))))
            \\ (func (export "run") (param $a i32) (param $b i32)
            \\   (if (
            ,
            if (case.below) "i32.gt_u" else "i32.lt_u",
            " (",
            case.op,
            " (local.get $a) ",
            case.other,
            ") (i32.const 500)) (then return))",
            "(drop (i32.load8_u (local.get $a)))))",
        });
        const r = try checkedModule(a, module, &.{});
        const site = r.sites.items[0];
        errdefer std.debug.print("choice guard {d}\n", .{i});
        try std.testing.expectEqual(case.bounded, if (case.below) site.address_max <= 500 else site.address_min >= 500);
    }
}

test "an unchecked subtraction cannot certify staged bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $p (mut i32) (i32.const 4))
        \\ (func $put (param i32) (result i32) (local i32)
        \\   (local.set 1 (global.get $p))
        \\   (if (i32.gt_u (local.get 1) (i32.sub (i32.const 500) (local.get 0))) (then unreachable))
        \\   (global.set $p (i32.add (local.get 1) (local.get 0)))
        \\   (local.get 1))
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (call $put (local.get 0)))
        \\   (call $reserve (global.get $p))
        \\   (drop (i32.load (local.get 1)))))
    , &.{});
    try std.testing.expectEqual(0, r.allocation_sources.len);
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "nested dynamic subregions need both unsigned guards and the current epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "use") (param $size i32) (param $delta i32) (param $len i32) (local $p i32)
        \\  (local.set $p (call $take (local.get $size)))
        \\  (if (i32.gt_u (local.get $len) (i32.sub (local.get $size) (local.get $delta))) (then return))
        \\  (memory.fill (i32.add (local.get $p) (local.get $delta)) (i32.const 0) (local.get $len))
        \\  (if (i32.gt_u (local.get $delta) (local.get $size)) (then return))
        \\  (memory.fill (i32.add (local.get $p) (local.get $delta)) (i32.const 0) (local.get $len))
        \\  (call $reset)
        \\  (memory.fill (i32.add (local.get $p) (local.get $delta)) (i32.const 0) (local.get $len))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[1].live_allocation and r.sites.items[1].independent);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "whole checked intervals follow reordered arguments on every normal return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $reservePair (param i32 i32)
        \\  (call $check (local.get 1) (i32.shl (local.get 0) (i32.const 2))))
        \\ (func $forward (param i32 i32)
        \\  (call $reservePair (local.get 1) (local.get 0)))
        \\ (func $write (param i32 i32)
        \\  (memory.fill (local.get 0) (i32.const 0) (i32.shl (local.get 1) (i32.const 2))))
        \\ (func (export "run") (param i32 i32 i32)
        \\  (call $forward (local.get 0) (local.get 1))
        \\  (call $write (local.get 0) (local.get 1))
        \\  (memory.fill (local.get 0) (i32.const 0) (i32.shl (local.get 1) (i32.const 2)))
        \\  (memory.fill (local.get 0) (i32.const 0) (local.get 2))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expect(!site.live_allocation);
        if (std.mem.eql(u8, site.function, "$write")) {
            try std.testing.expect(site.independent);
            try std.testing.expectEqual(0, site.call_contexts);
        }
    }
    const sites = r.sites.items;
    const index: usize = if (std.mem.eql(u8, sites[0].function, "$write")) 1 else 0;
    try std.testing.expect(sites[index].independent);
    try std.testing.expect(!sites[index + 1].independent);
}

test "a guard on a wrapped word does not bound the sum of the scaled parts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix =
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (param $n i32)
    ;
    const body =
        \\  (if (i32.gt_u (i32.add (local.get $x) (local.get $n)) (i32.const 65)) (then (return)))
        \\  (memory.fill (i32.shr_u (local.get $x) (i32.const 2)) (i32.const 0)
        \\   (i32.shr_u (local.get $n) (i32.const 2)))))
    ;
    const safe = try checkedModule(a, prefix ++
        \\  (if (i32.gt_u (local.get $x) (i32.const 120)) (then (return)))
        \\  (if (i32.gt_u (local.get $n) (i32.const 180)) (then (return)))
    ++ body, &.{});
    try std.testing.expectEqual(16, safe.sites.items[0].endMax());
    const wide = try checkedModule(a, prefix ++ body, &.{});
    try std.testing.expect(wide.sites.items[0].endMax() >= 1 << 30);
}

test "polymorphic window guards bind the actual memory of each stack operand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module
        \\ (memory $a 0 16) (memory $b 0 16)
        \\ (func $aEnd (result i32) (i32.shl (memory.size $a) (i32.const 16)))
        \\ (func $bEnd (result i32) (i32.shl (memory.size $b) (i32.const 16)))
        \\ (func $fits (param $p i32) (param $n i32) (param $end i32)
        \\   (if (i32.gt_u (local.get $p) (local.get $end)) (then unreachable))
        \\   (if (i32.gt_u (local.get $n) (i32.sub (local.get $end) (local.get $p))) (then unreachable)))
        \\ (func $checked (param $d i32) (param $s i32) (param $n i32)
        \\                (param $dstEnd i32) (param $srcEnd i32) (result i32 i32 i32)
        \\   (call $fits (local.get $d) (local.get $n) (local.get $dstEnd))
        \\   (call $fits (local.get $s) (local.get $n) (local.get $srcEnd))
        \\   (local.get $d) (local.get $s) (local.get $n))
        \\ (func (export "forward") (param i32 i32 i32)
        \\   (memory.copy $b $a (call $checked (local.get 0) (local.get 1) (local.get 2) (call $bEnd) (call $aEnd))))
        \\ (func (export "reverse") (param i32 i32 i32)
        \\   (memory.copy $a $b (call $checked (local.get 0) (local.get 1) (local.get 2) (call $aEnd) (call $bEnd))))
        \\ (func (export "swapped") (param i32 i32 i32)
        \\   (memory.copy $a $b (call $checked (local.get 0) (local.get 1) (local.get 2) (call $bEnd) (call $aEnd)))))
    , &.{});
    try std.testing.expectEqual(6, report.sites.items.len);
    for (report.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i >= 4, site.status == .unproven);
        try std.testing.expect(!site.live_allocation);
    }
}

test "remainder guards constrain the dividend and divisor on the surviving edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "lower") (param $n i32) (param $d i32)
        \\  (local.set $n (i32.and (local.get $n) (i32.const 65535)))
        \\  (local.set $d (i32.and (local.get $d) (i32.const 65535)))
        \\  (if (i32.lt_u (i32.rem_u (local.get $n) (local.get $d)) (i32.const 6)) (then return))
        \\  (drop (i32.load8_u (i32.sub (local.get $n) (i32.const 6))))
        \\  (drop (i32.load8_u (i32.sub (local.get $d) (i32.const 7))))
        \\  (drop (i32.load8_u (i32.sub (local.get $n) (i32.const 7)))))
        \\ (func (export "upper") (param $n i32)
        \\  (if (i32.gt_u (local.get $n) (i32.const 65539)) (then return))
        \\  (if (i32.lt_u (i32.rem_u (local.get $n) (i32.const 65535)) (i32.const 5)) (then return))
        \\  (drop (i32.load8_u offset=1 (local.get $n)))
        \\  (drop (i32.load8_u offset=2 (local.get $n))))
        \\ (func (export "divisor") (param $d i32)
        \\  (if (i32.ge_u (i32.rem_u (i32.const 65535) (local.get $d)) (i32.const 65535)) (then return))
        \\  (drop (i32.load8_u (local.get $d)))
        \\  (drop (i32.load8_u offset=1 (local.get $d))))
        \\ (func (export "zeroQuotient") (param $d i32)
        \\  (if (i32.lt_u (i32.rem_u (i32.const 65535) (local.get $d)) (i32.const 65535)) (then return))
        \\  (drop (i32.load8_u (local.get $d))))
        \\ (func (export "truth") (param $n i32) (param $d i32)
        \\  (local.set $d (i32.and (local.get $d) (i32.const 65535)))
        \\  (if (i32.eqz (i32.rem_u (local.get $n) (local.get $d))) (then return))
        \\  (drop (i32.load8_u (i32.sub (local.get $d) (i32.const 2))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, true, false, true, false, true, false, false, true }) |site, ok|
        try std.testing.expectEqual(ok, site.independent);
}

test "a pair of returned words recovers the checked end independently of its start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "65536", "65537" }, 0..) |limit, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 8)
            \\ (func $parts (param $limit i32) (param $x i32) (param $e i32) (result i32 i32)
            \\   (if (i32.ge_u (local.get $e) (local.get $limit)) (then unreachable))
            \\   (local.get $x) (i32.sub (local.get $e) (local.get $x)))
            \\ (func (export "read") (param $x i32) (param $e i32)
            \\   (local $base i32) (local $n i32)
        ++ "   (call $parts (i32.const " ++ limit ++ ") (local.get $x) (local.get $e))" ++
            \\   (local.set $n) (local.set $base)
            \\   (drop (i32.load8_u (i32.add (local.get $base) (local.get $n))))
            \\   (drop (i32.load8_u (local.get $base)))))
        , &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[0].status == .unproven);
        try std.testing.expectEqual(.unproven, r.sites.items[1].status);
    }
}

test "correlated tests retain a checked argument across independent joins only for the original selector" {
    for ([_]bool{ false, true }) |replace| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $valid (param i32) (result i32)
            \\   (i32.le_u (local.get 0) (i32.const 31)))
            \\ (func (export "read") (param $tag i32) (param $x i32) (param $other i32)
            \\   (if (i32.eq (local.get $tag) (i32.const 13)) (then
            \\     (if (i32.eqz (call $valid (local.get $x))) (then (return)))))
            \\   (if (i32.eq (i32.const 17) (local.get $tag)) (then (local.set $x (local.get $other))))
            ,
            if (replace) "(local.set $tag (local.get $other))" else "",
            \\   (if (i32.eq (i32.const 13) (local.get $tag)) (then
            \\     (drop (i32.load8_u (local.get $x)))))))
        });
        const r = try checkedModule(a, module, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(@as(u32, if (replace) std.math.maxInt(u32) else 31), r.sites.items[0].address_max);
    }
}

test "a select refines the index only on the arm that supplies the address" {
    const layout =
        \\wat.array(subject, "$tail", "0", 256, "i32", 3);
        \\wat.array(subject, "$head", "0", 64, "i32", 1);
    ;
    for ([_][]const u8{ "(local.get $i)", "(local.get $unrelated)" }, 0..) |condition, n| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $get (param $p i32) (drop (i32.load (local.get $p))))
            \\ (func (export "run") (param $i i32) (param $unrelated i32) (local $p i32)
            \\   (local.set $i (i32.and (local.get $i) (i32.const 3)))
            \\   (local.set $p (i32.sub (i32.add (global.get $tail) (i32.shl (local.get $i) (i32.const 2))) (i32.const 4)))
            \\   (drop (i32.load8_u (local.get $p)))
            \\   (call $get (select (local.get $p) (global.get $head)
            ,
            condition,
            \\   ))
            \\   (drop (i32.load (select (global.get $head) (local.get $p) (i32.eqz
            ,
            condition,
            \\   ))))))
        });
        const r = try checkedStorage(a, layout, wat);
        const sites = r.sites.items;
        try std.testing.expectEqual(3, sites.len);
        for (sites) |site| {
            const selected = std.mem.eql(u8, site.instruction, "i32.load");
            try std.testing.expectEqual(selected and n == 0, site.live_allocation);
        }
    }
}

test "shared buffer readers preserve symbolic global aliases across exact resets" {
    const layout =
        \\wat.array(subject, "$a", "0", 128, "i32", 4);
        \\wat.array(subject, "$b", "0", 512, "i32", 8);
        \\wat.global(subject, "$first").setInitializer(wat.global(subject, "$a"));
        \\wat.global(subject, "$second").setInitializer(wat.global(subject, "$b"));
    ;
    for ([_][]const u8{ "(global.get $a)", "(i32.const 128)", "(local.get $x)" }, 0..) |reset, n| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $first (mut i32) (i32.const 0))
            \\ (global $second i32 (i32.const 0))
            \\ (func $read (param $p i32) (drop (i32.load (local.get $p))))
            \\ (func (export "update") (param $x i32)
            \\   (global.set $first
            ,
            reset,
            \\   ))
            \\ (func (export "run")
            \\   (call $read (i32.add (global.get $first) (i32.const 12)))
            \\   (call $read (i32.add (global.get $second) (i32.const 28)))))
        });
        const r = try checkedStorage(a, layout, wat);
        const site = r.sites.items[0];
        try std.testing.expectEqual(n == 0, site.live_allocation);
        if (n == 0) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}
