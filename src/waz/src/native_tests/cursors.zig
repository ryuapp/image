const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "closed SSA orbits refine strided cursors only after every reachable step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$arr", "0", 160, "i8", 64);
    ;
    const module =
        \\(module (memory 1)
        \\ (func (export "run") (param $unknown i32) (local $p i32)
        \\  (local.set $p (global.get $arr))
        \\  (loop $next
        \\    (drop (i32.load offset=16 (local.get $p)))
        \\    (local.set $p (i32.add (local.get $p) (select (i32.const 20) (i32.const 4)
        \\      (i32.eq (i32.and (local.get $p) (i32.const 31)) (i32.const 12)))))
        \\    (br_if $next (i32.lt_u (local.get $p) (i32.const 224))))
        \\  (local.set $p (global.get $arr))
        \\  (loop $other
        \\    (drop (i32.load offset=16 (local.get $p)))
        \\    (local.set $p (i32.add (local.get $p) (select (i32.const 20) (i32.const 4) (local.get $unknown))))
        \\    (br_if $other (i32.lt_u (local.get $p) (i32.const 224))))))
    ;
    const r = try checkedStorage(a, layout, module);
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(204, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "overlay indexes require a stable cursor and the complete destination field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$bank", "0", 120, "i8", 96);
        \\wat.view(subject, "$start", "$bank", 0, "i8", 4);
        \\wat.view(subject, "$rows", "$bank", 0, "i32", 4, 3);
        \\wat.global(subject, "$p").setInitializer(wat.global(subject, "$start"));
        \\wat.project(subject, "$put", "$rows", "i32.store", "0", 8, "$start");
    ;
    const start = "(module (memory 1) (global $p (mut i32) (i32.const 0))";
    const body =
        \\ (func (export "run") (param i32)
        \\  (call $put (i32.add (global.get $p) (i32.mul (i32.and (local.get 0) (i32.const 3)) (i32.const 12))) (i32.const 7))
        \\  (call $put (i32.add (global.get $p) (i32.const 37)) (i32.const 7))))
    ;
    const fixed = try checkedStorage(a, layout, start ++ body);
    try std.testing.expect(fixed.sites.items[0].live_allocation);
    try std.testing.expectEqualStrings("$rows", fixed.static_objects[fixed.sites.items[0].static_extent.?].name);
    try std.testing.expect(!fixed.sites.items[1].live_allocation);
    const moved = try checkedStorage(a, layout, start ++
        \\ (func (export "move") (global.set $p (i32.const 120)))
    ++ body);
    try std.testing.expect(!moved.sites.items[0].live_allocation);
}

test "a post-increment cursor recovers only its own step on the exit edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 64, "i8", 32);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (param $m i32) (local $end i32)
        \\   (local.set $n (i32.and (local.get $n) (i32.const 31)))
        \\   (local.set $m (i32.and (local.get $m) (i32.const 31)))
        \\   (block $exit
        \\     (local.set $end (i32.add (global.get $rows) (local.get $n)))
        \\     (br $exit))
        \\   (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (i32.const 32))
        \\   (memory.fill (i32.sub (local.get $end) (local.get $m)) (i32.const 0) (i32.const 32))
        \\   (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (i32.const 33))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "cursor distances across calls require the same translation on all exits" {
    inline for ([_]struct { next: []const u8, valid: bool = false }{
        .{ .next = "(i32.add (local.get $p) (local.get $step))", .valid = true },
        .{ .next = "(i32.add (local.get $p) (i32.and (local.get $p) (i32.const 3)))" },
        .{ .next = "(local.get $q)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$buf", "0", 512, "i8", 16);
        ,
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func $advance (param $p i32) (param $q i32) (param $step i32) (result i32)
            \\  (if (i32.eqz (local.get $step)) (then (return (local.get $p))))
        ++ case.next ++
            \\ )
            \\ (func (export "run") (param $i i32) (local $p i32)
            \\ (local.set $p (global.get $buf))
            \\ (i32.store (local.get $p) (i32.const 0))
            \\ (global.set $saved (i32.sub
            \\  (call $advance (local.get $p) (global.get $buf) (i32.and (local.get $i) (i32.const 3)))
            \\  (global.get $buf)))))
        );
        try std.testing.expectEqual(case.valid, r.sites.items[0].local_reference != null);
    }
}

test "tuple cursor distances preserve only contributing displacement arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$base", "0", 1024, "i8", 256);
        \\wat.array(subject, "$field", "0", 128, "i8", 32);
    ,
        \\(module (memory 1)
        \\ (func $pair (param $x i32) (param $p i32) (param $step i32) (result i32 i32)
        \\   (local.get $x) (i32.add (local.get $p) (local.get $step)))
        \\ (func (export "run") (result i32) (local $p i32) (local $q i32) (local $end i32)
        \\   (local.set $p (global.get $base))
        \\   (local.set $q (global.get $field))
        \\   (i32.store (local.get $p) (i32.const 1))
        \\   (i32.store (local.get $q) (i32.const 2))
        \\   (call $pair (local.get $p) (local.get $p) (local.get $q))
        \\   (local.set $end) drop
        \\   (i32.sub (local.get $end) (global.get $base))))
    );
    try std.testing.expect(r.sites.items[0].local_reference != null);
    try std.testing.expect(r.sites.items[1].local_reference == null);
}

test "meeting affine cursors bound a sibling despite an unknown common origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32) (local i32 i32)
        \\   (local.set 1 (i32.add (local.get 0) (i32.const 48)))
        \\   (local.set 2 (i32.const 65504))
        \\   (loop $again
        \\     (drop (i32.load (local.get 2)))
        \\     (drop (i32.load offset=1 (local.get 2)))
        \\     (local.set 2 (i32.add (local.get 2) (i32.const 4)))
        \\     (local.set 0 (i32.add (local.get 0) (i32.const 4)))
        \\     (local.set 1 (i32.sub (local.get 1) (i32.const 2)))
        \\     (br_if $again (i32.ne (local.get 0) (local.get 1))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "checked alignment and cursor reads retain their argument identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(global $g (mut i32) (i32.const 1))
        \\(func $mark (result i32) (local i32)
        \\  (local.set 0 (global.get $g))
        \\  (if (i32.eqz (local.get 0)) (then unreachable))
        \\  (local.get 0))
        \\(func $align (param i32) (result i32)
        \\  (if (i32.gt_u (local.get 0) (i32.const 1000000)) (then unreachable))
        \\  (i32.and (i32.const -16) (i32.add (i32.const 15) (local.get 0))))
        \\(func $run (export "run") (param $n i32)
        \\  (global.set $g (local.get $n))
        \\  (drop (i32.load (i32.sub (call $mark) (local.get $n))))
        \\  (drop (i32.load (i32.sub (call $align (local.get $n)) (local.get $n))))))
    , &.{});
    try std.testing.expectEqual(0, report.sites.items[0].address_max);
    try std.testing.expectEqual(15, report.sites.items[1].address_max);
}

test "correlated run-time steps bound nested cursor travel including the last cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$cells", "$base", 16, "i32", 9);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func (export "run") (param $d i32) (local $x i32) (local $y i32) (local $p i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 52)))
        \\   (local.set $p (global.get $cells))
        \\   (local.set $y (i32.sub (i32.const 0) (local.get $d)))
        \\   (loop $row
        \\     (local.set $x (i32.sub (i32.const 0) (local.get $d)))
        \\     (loop $col
        \\       (drop (i32.load (i32.add (global.get $base) (local.get $p))))
        \\       (drop (i32.load offset=1 (i32.add (global.get $base) (local.get $p))))
        \\       (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\       (if (i32.lt_s (local.get $x) (local.get $d)) (then
        \\         (local.set $x (i32.add (local.get $x) (local.get $d))) (br $col))))
        \\     (if (i32.lt_s (local.get $y) (local.get $d)) (then
        \\       (local.set $y (i32.add (local.get $y) (local.get $d))) (br $row))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(1, r.sites.items[0].relative_extents.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(176, r.sites.items[0].address_max);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a guarded previous cursor uses the exact stride of a completed inner loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$array", "0", 256, "i32", 12);
    , checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32)
        \\   (local $p i32) (local $q i32) (local $x i32) (local $i i32)
        \\   (local.set $n (i32.add (i32.const 1) (i32.and (local.get $n) (i32.const 3))))
        \\   (local.set $p (global.get $array))
        \\   (loop $outer
        \\     (local.set $q (i32.sub (local.get $p) (i32.shl (local.get $n) (i32.const 2))))
        \\     (drop (i32.load (local.get $q)))
        \\     (if (local.get $i) (then
        \\       (drop (i32.load (local.get $q)))
        \\       (drop (i32.load (i32.sub (local.get $p) (i32.mul (local.get $n) (i32.const 5)))))))
        \\     (local.set $x (local.get $n))
        \\     (loop $inner
        \\       (if (local.get $i) (then (drop (i32.load (local.get $q)))))
        \\       (local.set $q (i32.add (local.get $q) (i32.const 4)))
        \\       (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\       (br_if $inner (local.tee $x (i32.sub (local.get $x) (i32.const 1)))))
        \\     (br_if $outer (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 3))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, [_]bool{ false, true, false, true }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "tuple projected views preserve the use point across cursor effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$head", "$base", 4, "i8", 4);
        \\wat.relative(subject, "$tail", "$base", 16, "i8", 8);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $pair (param i32 i32) (result i32 i32 i32)
        \\   (local.get 1) (local.get 0) (i32.const 4))
        \\ (func (export "run") (local $a i32) (local $b i32)
        \\   (global.set $base (i32.const 256))
        \\   (call $check (global.get $base) (i32.const 24))
        \\   (call $pair (i32.add (global.get $base) (global.get $head)) (i32.add (global.get $base) (global.get $tail)))
        \\   drop (local.set $a) (local.set $b)
        \\   (drop (i32.load (local.get $a)))
        \\   (drop (i64.load (local.get $b)))
        \\   (drop (i64.load (local.get $a)))
        \\   (global.set $base (i32.const 384))
        \\   (drop (i32.load (local.get $a)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i < 2, site.live_allocation);
}

test "an unbounded or re-based loop cursor cannot reuse an entry extent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$v", "$b", 8, "i32", 4);
    , checkedAllocatorModule ++
        \\ (global $b (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $b) (local.get 0)))
        \\ (func $walk (param $count i32) (local $p i32) (local $n i32)
        \\   (local.set $p (call $ptr (global.get $v)))
        \\   (loop $x
        \\      (drop (i32.load (local.get $p)))
        \\      (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\      (br_if $x (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))
        \\   (local.set $p (global.get $v))
        \\   (loop $y
        \\      (drop (i32.load (call $ptr (local.get $p))))
        \\      (local.set $p (i32.const 8))
        \\      (br_if $y (i32.lt_u (local.tee $n (i32.add (local.get $n) (i32.const 1))) (i32.const 2)))))
        \\ (func (export "run") (param i32)
        \\   (global.set $b (i32.const 64))
        \\   (call $check (global.get $b) (i32.const 32))
        \\   (call $walk (local.get 0))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(0, site.relative_extents.len);
}

test "compaction cursors stay in the same checked region on every lap" {
    const body = flexModule ++
        \\ (func $pack (param $p i32) (param $n i32) (param $flag i32)
        \\   (local $end i32) (local $dst i32) (local $next i32) (local $step i32)
        \\   (local.set $end (call $extend (local.get $p) (local.get $n)))
        \\   (local.set $dst (local.get $p))
        \\   (local.set $step (select (i32.const 5) (i32.const 9) (local.get $flag)))
        \\   (loop $again
        \\     (local.set $next (i32.add (local.get $p) (i32.const 9)))
        \\     (if (i32.gt_u (local.get $next) (local.get $end)) (then return))
        \\     (i32.store offset=5 (local.get $dst) (i32.const 0))
        \\     (local.set $p (local.get $next))
        \\     (local.set $dst (i32.add (local.get $dst) (local.get $step)))
        \\     (br $again)))
        \\ (func (export "run") (param i32 i32)
        \\   (call $pack (global.get $base) (local.get 0) (local.get 1))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "offset=5", .to = "offset=5", .valid = true },
        .{ .from = "(loop $again", .to = "(if (i32.gt_u (local.get $flag) (local.get $end)) (then return)) (local.set $end (local.get $flag)) (loop $again", .valid = true },
        .{ .from = "(loop $again", .to = "(if (i32.gt_u (local.get $flag) (local.get $end)) (then return)) (loop $again (local.set $end (local.get $n))" },
        .{ .from = "(loop $again", .to = "(if (i32.lt_u (local.get $flag) (local.get $end)) (then return)) (local.set $end (local.get $flag)) (loop $again" },
        .{ .from = "(local.get $step)", .to = "(i32.const 3)", .valid = true },
        .{ .from = "offset=5", .to = "offset=6" },
        .{ .from = "(i32.const 5)", .to = "(i32.const 10)" },
        .{ .from = "(local.get $step)", .to = "(i32.const -1)" },
        .{ .from = "(local.set $dst (local.get $p))", .to = "(local.set $dst (local.get $flag))" },
        .{ .from = "(local.set $p (local.get $next))", .to = "(if (local.get $flag) (then (local.set $p (local.get $next))))" },
        .{ .from = "(local.set $p (local.get $next))", .to = "(local.set $p (local.get $flag))" },
        .{ .from = "(i32.store offset", .to = "(call $resize (i32.const 4)) (i32.store offset" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
        if (case.valid) {
            const site = r.sites.items[0];
            try std.testing.expect(site.live_allocation);
            try std.testing.expect(site.status != .unproven);
            const last = @divFloor(262144 - 160, 9) - 1;
            const stride: u64 = if (std.mem.eql(u8, case.from, "(local.get $step)")) 3 else 9;
            try std.testing.expect(site.endMax() >= 160 + last * stride + 9);
            if (stride == 3) try std.testing.expect(site.endMax() <= 160 + (262144 - 160 - 9) / 3 + 9);
        }
    }
}

test "a consumer bound covers the matched summand only and must leave room for all siblings" {
    const body = flexModule ++
        \\ (func $walk (param $count i32) (local $i i32)
        \\   (block $done (loop $next
        \\     (br_if $done (i32.ge_u (local.get $i) (local.get $count)))
        \\     (drop (i32.load8_u (i32.add (global.get $base) (local.get $i))))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (br $next))))
        \\ (func (export "run") (param $n i32) (param $extra i32)
        \\   (call $resize (i32.add (i32.const 32) (i32.add (local.get $n) (i32.and (local.get $extra) (i32.const 31)))))
        \\   (if (i32.gt_u (local.get $n) (i32.const 1024)) (then return))
        \\   (call $walk (local.get $n))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "32)", .to = "32)", .valid = true },
        .{ .from = "(i32.const 32)", .to = "(i32.const -1055)" },
        .{ .from = "(i32.const 1024)", .to = "(i32.const -1)" },
        .{ .from = "(call $walk (local.get $n))", .to = "(call $walk (local.get $extra))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "a checked append preserves complete records across calls only with a closed cursor chain" {
    const program = checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $limit (mut i32) (i32.const 0))
        \\ (func $begin (param i32)
        \\   (global.set $base (local.get 0))
        \\   (global.set $limit (global.get $base)))
        \\ (func $append (local $p i32)
        \\   (local.set $p (global.get $base))
        \\   (block $found (loop $scan
        \\     (br_if $found (i32.eq (local.get $p) (global.get $limit)))
        \\     (if (i32.gt_u (local.get $p) (i32.const 65000)) (then unreachable))
        \\     (drop (i32.load offset=8 (local.get $p)))
        \\     (drop (i32.load offset=9 (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 12)))
        \\     (br $scan)))
        \\   (call $check (local.get $p) (i32.const 12))
        \\   (i32.store (local.get $p) (i32.const 1))
        \\   (global.set $limit (i32.add (local.get $p) (i32.const 12))))
        \\ (func (export "run") (param i32)
        \\   (call $begin (local.get 0)) (call $append) (call $append)))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false, nested: bool = false }{
        .{ .from = "$scan", .to = "$read", .valid = true },
        .{ .from = "(block $found", .to = "(loop $search (block $found", .valid = true, .nested = true },
        .{ .from = "(block $found", .to = "(block $exit (br_if $exit (local.get $p)) (block $found", .nested = true },
        .{ .from = "i32.eq (local.get $p)", .to = "i32.ne (local.get $p)" },
        .{ .from = "(call $begin (local.get 0))", .to = "" },
        .{ .from = "(call $append) (call $append)", .to = "(call $append) (global.set $limit (i32.const 1)) (call $append)" },
        .{ .from = "$check (local.get $p) (i32.const 12)", .to = "$check (local.get $p) (i32.const 8)" },
        .{ .from = "local.set $p (i32.add (local.get $p) (i32.const 12)", .to = "local.set $p (i32.add (local.get $p) (i32.const 8)" },
        .{ .from = "global.set $limit (i32.add (local.get $p) (i32.const 12)", .to = "global.set $limit (i32.add (local.get $p) (i32.const 16)" },
        .{ .from = "i32.store (local.get $p)", .to = "i32.store offset=9 (local.get $p)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const template = if (case.nested)
            try std.mem.replaceOwned(u8, a, program, "(br $scan)))", "(br $scan))))")
        else
            program;
        const wat = try std.mem.replaceOwned(u8, a, template, case.from, case.to);
        const r = try checkedModule(a, wat, &.{});
        const sites = r.sites.items;
        try std.testing.expectEqual(3, sites.len);
        try std.testing.expectEqual(case.valid, sites[0].appended_record != null);
        try std.testing.expect(sites[1].appended_record == null);
        if (case.valid) {
            try std.testing.expectEqual(12, sites[0].appended_record.?.stride);
            try std.testing.expect(sites[0].live_allocation);
        }
    }
}

test "cursor ceilings follow guarded return values and cannot supply fresh marks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $limit (mut i32) (i32.const 8192))
        \\ (func $checkTop (param $high i32) (param $v i32) (result i32)
        \\  (if (i32.or (i32.lt_u (local.get $high) (local.get $v))
        \\              (i32.lt_u (local.get $v) (i32.const 90))) (then unreachable))
        \\  (local.get $v))
        \\ (func $set (param i32)
        \\   (local.set 0 (call $checkTop (global.get $top) (local.get 0)))
        \\   (if (i32.gt_u (local.get 0) (i32.shl (memory.size) (i32.const 16))) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $other (param i32)
        \\   (local.set 0 (call $checkTop (global.get $limit) (local.get 0)))
        \\   (global.set $top (local.get 0)))
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (global.get $top))
        \\   (drop (call $take (i32.const 8)))
        \\   (call $set (local.get 1))
        \\   (call $set (local.get 0))
        \\   (call $other (local.get 0))))
    , &.{});
    const c = try r.safetyCounts();
    try std.testing.expectEqual(2, c.restore_calls);
    try std.testing.expectEqual(2, c.nonincreasing_restores);
    try std.testing.expectEqual(1, c.fresh_restores);
    try std.testing.expectEqual(1, c.cursor_writes);
}

test "a fresh snapshot has one consumer only if all its copies are confined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = checkedAllocatorModule ++
        \\ (global $spill (mut i32) (i32.const 0))
        \\ (func $release (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $wrap (param i32) (call $release (local.get 0)))
        \\ (func $identity (param i32) (result i32) (local.get 0))
        \\ (func $use (param i32) (drop (i32.lt_u (local.get 0) (i32.const 64))))
        \\ (func (export "run") (param $cond i32) (local $snap i32) (local $alias i32)
        \\  (local.set $snap (if (result i32) (local.get $cond)
        \\    (then (global.get $top)) (else (global.get $top))))
        \\  (local.set $alias (local.get $snap))
        \\  (drop (call $take (i32.const 8)))
        \\  (call $wrap (local.get $snap))
    ;
    for ([_][]const u8{
        "))",
        "(global.set $spill (local.get $alias))) (func (export \"check\") (call $use (call $identity (global.get $spill)))))",
        "(call $release (local.get $alias))))",
        "(call $release (call $identity (local.get $alias)))))",
        "(i32.store (i32.const 16) (local.get $alias))))",
        "(global.set $spill (local.get $alias))) (func (export \"bad\") (call $release (global.get $spill))))",
        "(global.set $spill (local.get $alias))) (export \"spill\" (global $spill)))",
        "(global.set $spill (local.get $alias))) (func (export \"read\") (result i32) (global.get $spill)))",
        "(loop $l (if (local.get $cond) (then (call $wrap (local.get $alias)))) (br_if $l (local.get $cond)))))",
    }, 0..) |tail, i| {
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{ prefix, tail }), &.{});
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(1, counts.fresh_restores);
        try std.testing.expectEqual(@as(usize, @intFromBool(i < 2)), counts.local_single_use_restores);
        try std.testing.expectEqual(counts.local_single_use_restores, counts.forwarded_single_use_restores);
        try std.testing.expectEqual(2 * counts.local_single_use_restores, counts.single_use_restores);
        for (r.cursor_events.items) |ev| if (ev.local_consumption) |w| {
            try std.testing.expectEqual(2, w.read_instructions.len);
            try std.testing.expectEqual(i, w.private_slots.len);
        };
    }
}

test "guarded cursor forwarding checks original and delegated marks independently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (func $publish (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $outer (param i32) (call $inner (local.get 0)))
        \\ (func $inner (param i32) (local i32)
        \\   (local.set 1 (local.get 0))
        \\   (if (i32.and (local.get 1) (i32.const 7)) (then unreachable))
    ;
    const suffix =
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (global.get $top))
        \\   (drop (call $take (i32.const 16)))
        \\   (call $outer (local.get 1))
        \\   (call $outer (local.get 1))
        \\   (call $outer (local.get 0))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ "(call $publish (local.get 1)))" ++ suffix, &.{});
    const c = try good.safetyCounts();
    try std.testing.expectEqual(5, c.restore_calls);
    try std.testing.expectEqual(4, c.forwarded_restores);
    try std.testing.expectEqual(5, c.nonincreasing_restores);
    try std.testing.expectEqual(1, c.fresh_restores);
    for ([_][]const u8{
        "(call $publish (i32.add (local.get 1) (i32.const 1))))",
        "(call $reset) (call $publish (local.get 1)))",
        "(if (local.get 0) (then (call $publish (local.get 1)))))",
        "(global.set $top (i32.const 8)) (call $publish (local.get 1)))",
    }) |body| {
        const wat = try std.mem.concat(arena.allocator(), u8, &.{ prefix, body, suffix });
        const bad = try checkedModule(arena.allocator(), wat, &.{});
        const rejected = try bad.safetyCounts();
        try std.testing.expectEqual(1, rejected.restore_calls);
        try std.testing.expectEqual(0, rejected.forwarded_restores);
        try std.testing.expectEqual(0, rejected.fresh_restores);
    }
}

test "strictly increasing a private cursor preserves earlier borrows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $next i32) (local $p i32)
        \\  (global.set $top (i32.const 100))
        \\  (local.set $p (call $take (i32.const 4)))
        \\  (global.set $top (i32.const 128))
        \\  (drop (i32.load (local.get $p)))
        \\  (global.set $top (local.get $next))
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "loop exits distinguish a cursor match from a second way out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "matched") (param $p i32)
        \\  (block $found (block (loop $again
        \\   (br_if $found (i32.eq (local.get $p) (global.get $top)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 8)))
        \\   (br $again))))
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (i32.store (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 8))))
        \\ (func (export "mixed") (param $p i32) (param $stop i32)
        \\  (block $found (loop $again
        \\   (br_if $found (i32.eq (local.get $p) (global.get $top)))
        \\   (br_if $found (local.get $stop))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 8)))
        \\   (br $again)))
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (i32.store (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 8)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a bounded unsigned distance protects both cursors on every returning lap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "ge_u", "ne" }, 0..) |cmp, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 8)
            \\ (func $scan (param $p i32) (param $q i32) (param $again i32)
            \\  (loop $lap
            \\    (drop (i32.load (local.get $p)))
            \\    (drop (i32.load (local.get $q)))
            \\    (local.set $p (i32.add (local.get $p) (i32.const 8)))
            \\    (local.set $q (i32.add (local.get $q) (i32.const 8)))
            \\    (br_if $lap (local.get $again))))
            \\ (func (export "run") (param $p i32) (param $lo i32) (param $n i32) (param $again i32)
        ++ " (if (i32." ++ cmp ++ " (local.get $p) (local.get $lo)) (then" ++
            \\    (if (i32.le_u (local.get $n) (i32.sub (local.get $p) (local.get $lo))) (then
            \\      (call $scan (local.get $p) (i32.sub (local.get $p) (local.get $n)) (local.get $again))))))))
        , &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(.unproven, r.sites.items[0].status);
        try std.testing.expectEqual(i != 0, r.sites.items[1].status == .unproven);
        try std.testing.expect(!r.sites.items[1].independent);
    }
}

test "coupled byte cursors need positive bounded chunks and enough room for overhead" {
    for ([_]struct { cap: S = "(i32.const 7)", extra: S = "1", room: S = "64", good: bool = false }{
        .{ .good = true },
        .{ .cap = "(local.get 1)" },
        .{ .extra = "2" },
        .{ .room = "63" },
    }) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const layout = try std.mem.concat(a, u8, &.{
            "wat.array(subject, \"$data\", \"0\", 128, \"i8\", 32);wat.array(subject, \"$output\", \"0\", 160, \"i8\", ", c.room, ");",
        });
        const r = try checkedStorage(a, layout, try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $min (param i32 i32) (result i32)
            \\   (select (local.get 1) (local.get 0) (i32.ge_u (local.get 0) (local.get 1))))
            \\ (func (export "run") (param $end i32) (param i32) (local $p i32) (local $q i32) (local $n i32)
            \\   (if (i32.gt_u (local.get $end) (i32.const 160)) (then unreachable))
            \\   (local.set $p (global.get $data))
            \\   (local.set $q (global.get $output))
            \\   (block $done (loop $more
            \\     (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
            \\     (local.set $n (call $min
            ,
            c.cap,
            \\       (i32.sub (local.get $end) (local.get $p))))
            \\     (i32.store8 (local.get $q) (local.get $n))
            \\     (local.set $q (i32.add (local.get $q) (i32.const
            ,
            " ",
            c.extra,
            ")))",
            \\     (memory.copy (local.get $q) (local.get $p) (local.get $n))
            \\     (local.set $p (i32.add (local.get $p) (local.get $n)))
            \\     (local.set $q (i32.add (local.get $q) (local.get $n)))
            \\     (br $more)))))
        }));
        try std.testing.expectEqual(c.good, r.sites.items[1].live_allocation);
        if (c.good) {
            try std.testing.expect(r.sites.items[0].live_allocation);
            try std.testing.expect(r.sites.items[2].live_allocation);
            try std.testing.expect(r.sites.items[2].endMax() <= 160);
            try std.testing.expect(r.sites.items[1].endMax() <= 224);
        }
    }
}

test "partial partition transfers use exactly the checked debit and remaining capacity" {
    const cases = [_]struct {
        before: S = "",
        between: S = "",
        limit: S = "$min",
        header: S = "1",
        ok: bool = false,
    }{
        .{ .ok = true },
        .{ .before = "(global.set $used (i32.const 3))" },
        .{ .between = "(call $update)" },
        .{ .limit = "$max" },
        .{ .header = "2" },
    };
    for (cases, 0..) |case, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $next (mut i32) (i32.const 0))
            \\ (global $used (mut i32) (i32.const 0))
            \\ (func $update (global.set $used (i32.const 42)))
            \\ (func $min (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func $max (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.gt_u (local.get 0) (local.get 1))))
            \\ (func (export "setup") (param $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 255)) (i32.const 1)))
            \\   (local.set $p (i32.add (global.get $first) (local.get $n)))
            \\   (call $check (i32.add (local.get $p) (local.get $n)) (i32.const 0))
            \\   (global.set $next (local.get $p)))
            \\ (func (export "fill") (param $size i32) (param $left i32)
            \\   (local $cap i32) (local $slot i32) (local $ptr i32)
            \\   (if (i32.ge_u (local.get $size) (i32.sub (global.get $next) (global.get $first))) (then return))
            \\   (local.set $slot (select (global.get $first) (global.get $next) (local.get $left)))
            \\   (local.set $cap (i32.add (local.get $size) (i32.const
            ,
            " ",
            case.header,
            \\ )))
            \\   (if (i32.gt_u (global.get $used) (local.get $cap)) (then return))
            ,
            case.before,
            \\   (local.set $ptr (i32.add (local.get $slot) (global.get $used)))
            ,
            case.between,
            " (memory.fill (local.get $ptr) (i32.const 1) (call ",
            case.limit,
            \\     (i32.sub (local.get $cap) (global.get $used)) (local.get $left)))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$first", "0", 320, "i8", 1);
            \\wat.global(subject, "$next").setInitializer(wat.global(subject, "$first"));
        , wat);
        errdefer std.debug.print("chunk case {d}\n", .{index});
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.ok, site.published_chunk != null);
        try std.testing.expectEqual(case.ok, site.live_allocation);
    }
}

test "a private moving window keeps its identity and remaining length across calls" {
    const rewind =
        \\ (global.set $p (global.get $data))
        \\ (global.set $left (local.get 0))
    ;
    const debit = "(global.set $left (i32.sub (global.get $left) (local.get $n)))";
    for ([_]struct { reset: S = rewind, after: S = debit, pre: S = "", ok: bool = false }{
        .{ .ok = true },
        .{ .reset = "(global.set $left (local.get 0))" },
        .{ .reset = "(global.set $p (global.get $data)) (global.set $left (i32.const 65))" },
        .{ .reset = "(global.set $p (i32.const 128)) (global.set $left (local.get 0))" },
        .{ .after = "(global.set $left (i32.sub (global.get $left) (i32.const 1)))" },
        .{ .after = "(call $observe)" ++ debit },
        .{ .after = "(drop (i32.div_u (i32.const 1) (local.get 0)))" ++ debit },
        .{ .pre = "(global.set $left (i32.const 0))" },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.array(subject, "$data", "0", 128, "i8", 64);
            \\wat.global(subject, "$p").setInitializer(wat.global(subject, "$data"));
        , try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $p (mut i32) (i32.const 0))
            \\ (global $left (mut i32) (i32.const 0))
            \\ (func $observe (drop (global.get $p)))
            \\ (func (export "start") (param i32)
            \\   (if (i32.gt_u (local.get 0) (i32.const 64)) (then unreachable))
            ,
            item.reset,
            ")",
            \\ (func $min (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func (export "take") (param i32) (local $n i32)
            \\   (local.set $n (call $min (local.get 0) (global.get $left)))
            ,
            item.pre,
            \\   (memory.copy (i32.const 16) (global.get $p) (local.get $n))
            \\   (global.set $p (i32.add (global.get $p) (local.get $n)))
            ,
            item.after,
            "))",
        }));
        const source = r.sites.items[1];
        try std.testing.expectEqual(item.ok, source.live_allocation);
        if (item.ok) {
            try std.testing.expectEqual(128, source.address_min);
            try std.testing.expect(source.endMax() <= 192);
        }
    }
}

test "a checked cursor borrows from all initiating reads or from none" {
    for ([_]S{ "", "(global.set $held (local.get $p))" }, 0..) |keep, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (global $held (mut i32) (i32.const 0))
            \\ (func $walk (param $n i32) (param $p i32)
            \\   (local $end i32) (local $next i32)
            \\   (local.set $end (call $extend (local.get $p) (local.get $n)))
            \\   (loop $again
            \\     (local.set $next (i32.add (local.get $p) (i32.const 9)))
            \\     (if (i32.gt_u (local.get $next) (local.get $end)) (then return))
            \\     (i32.store offset=5 (local.get $p) (i32.const 0))
            \\     (local.set $p (local.get $next))
            \\     (br $again)))
            \\ (func (export "run") (param i32) (local $p i32)
            \\   (call $walk (local.get 0) (global.get $base))
            \\   (local.set $p (call $extend (global.get $base) (local.get 0)))
            ,
            keep,
            " (call $walk (local.get 0) (local.get $p))))",
        });
        const r = try checkedStorage(a, flexLayout, wat);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation and site.flex_extents.len != 0);
        try std.testing.expectEqual(i == 0, site.reference_owners.len != 0);
        try std.testing.expectEqual(@as(usize, if (i == 0) 2 else 0), site.borrows.len);
    }
}

test "a loop distance cancels a shared parameter but retains other origins and increments" {
    inline for ([_]struct { step: []const u8, valid: bool = false }{
        .{ .step = "(i32.add (local.get $p) (i32.const 4))", .valid = true },
        .{ .step = "(i32.add (local.get $p) (local.get $start))" },
        .{ .step = "(local.get $other)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$buf", "0", 512, "i8", 16);
        ,
            \\(module (memory 1)
            \\ (func $distance (param $start i32) (param $other i32) (param $n i32) (result i32) (local $p i32)
            \\   (local.set $p (local.get $start))
            \\   (block $done (loop $walk
            \\     (br_if $done (i32.eqz (local.get $n)))
            \\     (local.set $p
        ++ case.step ++
            \\     )
            \\     (local.set $n (i32.sub (local.get $n) (i32.const 1)))
            \\     (br $walk)))
            \\   (i32.sub (local.get $p) (local.get $start)))
            \\ (func (export "run") (param $n i32) (result i32) (local $p i32)
            \\   (local.set $p (global.get $buf))
            \\   (i32.store (local.get $p) (i32.const 1))
            \\   (call $distance (local.get $p) (i32.const 512) (local.get $n))))
        );
        try std.testing.expectEqual(case.valid, r.sites.items[0].local_reference != null);
    }
}

test "a partial debit transfers capacity only to a matching credit" {
    for ([_]struct { credit: S = "(local.get $n)", guard: bool = true, valid: bool = false }{
        .{ .valid = true },
        .{ .credit = "(i32.add (local.get $n) (i32.const 1))" },
        .{ .guard = false },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $used (mut i32) (i32.const 0))
            \\ (global $left (mut i32) (i32.const 0))
            \\ (func (export "open") (param $cap i32)
            \\   (if (i32.gt_u (local.get $cap) (i32.const 128)) (then return))
            \\   (if (i32.lt_u (local.get $cap) (global.get $used)) (then return))
            \\   (global.set $left (i32.sub (local.get $cap) (global.get $used))))
            \\ (func (export "push") (param $n i32)
            ,
            if (case.guard) "(if (i32.gt_u (local.get $n) (global.get $left)) (then return))" else "",
            "(global.set $left (i32.sub (global.get $left) (local.get $n)))",
            "(global.set $used (i32.add (global.get $used) ",
            case.credit,
            \\ )))
            \\ (func (export "read") (memory.fill (i32.const 65408) (i32.const 0) (global.get $used))))
        });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].width_max <= 128);
    }
}

test "a checked slice forwarded through two callers consumes its own part of the request" {
    const body = flexModule ++
        \\ (func $use (param $ptr i32) (param $len i32) (param $at i32)
        \\   (if (i32.lt_u (local.get $len) (i32.const 12)) (then return))
        \\   (if (i32.gt_u (local.get $at) (i32.sub (local.get $len) (i32.const 12))) (then return))
        \\   (drop (i32.load offset=8 (i32.add (local.get $ptr) (local.get $at)))))
        \\ (func $pass (param $index i32) (param $p i32) (param $n i32)
        \\   (call $use (local.get $p) (local.get $n) (local.get $index)))
        \\ (func $slice (param $skip i32) (param $n i32) (param $i i32)
        \\   (call $pass (local.get $i) (i32.add (global.get $base) (local.get $skip)) (local.get $n)))
        \\ (func (export "run") (param $x i32) (param $y i32) (param $i i32)
        \\   (local.set $x (i32.and (local.get $x) (i32.const 1023)))
        \\   (local.set $y (i32.and (local.get $y) (i32.const 4095)))
        \\   (call $resize (i32.add (local.get $x) (local.get $y)))
        \\   (call $slice (local.get $x) (local.get $y) (local.get $i))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "offset=8", .to = "offset=8", .valid = true },
        .{ .from = "offset=8", .to = "offset=9" },
        .{ .from = "(i32.lt_u (local.get $len) (i32.const 12))", .to = "(i32.const 0)" },
        .{ .from = "(call $use", .to = "(call $resize (i32.const 0)) (call $use" },
        .{ .from = "(local.get $x) (local.get $y) (local.get $i)", .to = "(local.get $x) (local.get $x) (local.get $i)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "transitive slice bounds must hold on every incoming and loop edge" {
    const body = flexModule ++
        \\ (func $consume (param $p i32) (param $len i32) (param $total i32) (param $cap i32)
        \\   (local $at i32)
        \\   (if (i32.gt_u (local.get $total) (local.get $len)) (then return))
        \\   (if (i32.lt_u (local.get $total) (local.get $cap)) (then return))
        \\   (block $done (loop $next
        \\     (br_if $done (i32.gt_u (i32.add (local.get $at) (i32.const 8)) (local.get $cap)))
        \\     (drop (i32.load offset=4 (i32.add (local.get $p) (local.get $at))))
        \\     (local.set $at (i32.add (local.get $at) (i32.const 8)))
        \\     (br $next))))
        \\ (func (export "run") (param $n i32) (param $a i32) (param $b i32)
        \\   (local.set $n (i32.and (local.get $n) (i32.const 2047)))
        \\   (call $resize (i32.add (local.get $n) (i32.const 128)))
        \\   (call $consume (i32.add (global.get $base) (i32.const 128)) (local.get $n)
        \\      (local.get $a) (i32.and (local.get $b) (i32.const 4095)))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "offset=4", .to = "offset=4", .valid = true },
        .{ .from = "offset=4", .to = "offset=5" },
        .{ .from = "i32.lt_u", .to = "i32.gt_u" },
        .{ .from = "(br $next)", .to = "(local.set $cap (i32.const 4095)) (br $next)" },
        .{ .from = "(i32.gt_u (local.get $total) (local.get $len))", .to = "(i32.const 0)" },
        .{ .from = "(block $done", .to = "(if (local.get $len) (then (local.set $cap (i32.const 4095)))) (block $done" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "preserve caller-specific cursor floors through guarded returns and checked additions" {
    for ([_]struct { early: S = "", guard: S = "i32.lt_u", step: S = "call $extend", seed: S = "100", ok: bool = false }{
        .{ .ok = true },
        .{ .early = "(if (local.get 2) (then (return (i32.const 3))))" },
        .{ .guard = "i32.gt_u" },
        .{ .step = "i32.add" },
        .{ .seed = "4" },
    }) |t| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $choose (param i32 i32 i32) (result i32)
            ,
            t.early,
            " (if (i32.or (",
            t.guard,
            " (local.get 0) (local.get 1))",
            \\    (i32.gt_u (local.get 0) (local.get 2))) (then unreachable))
            \\   (local.get 0))
            \\ (func (export "unrelated") (param i32) (result i32)
            \\   (call $choose (local.get 0) (i32.const 0) (i32.const 10)))
            \\ (func (export "rewind") (param i32)
            \\   (global.set $top (call $choose (local.get 0)
            ,
            "(i32.const ",
            t.seed,
            ") (global.get $top))))",
            " (func (export \"step\") (param i32) (global.set $top (",
            t.step,
            \\    (global.get $top) (local.get 0))))
            \\ (func (export "read") (drop (i32.load8_u (global.get $top)))))
        }), &.{});
        try std.testing.expectEqual(t.ok, r.sites.items[0].address_min >= 100);
    }
}

test "an argument on the upper side of an unsigned guard bounds all cursor updates" {
    for ([_]struct { guard: S = "i32.gt_u", bypass: S = "", ok: bool = false }{
        .{ .ok = true },
        .{ .guard = "i32.lt_u" },
        .{ .guard = "i32.gt_s" },
        .{ .bypass = "(if (local.get 0) (then (return (local.get 0))))" },
    }) |t| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $cursor (mut i32) (i32.const 420))
            \\ (func $cap (param i32 i32) (result i32)
            ,
            t.bypass,
            " (if (",
            t.guard,
            \\    (local.get 0) (local.get 1)) (then unreachable))
            \\   (local.get 0))
            \\ (func (export "bigger") (param i32) (result i32)
            \\   (call $cap (local.get 0) (i32.const 5000)))
            \\ (func (export "change") (param i32)
            \\   (global.set $cursor (call $cap (local.get 0) (global.get $cursor))))
            \\ (func (export "load") (drop (i32.load (global.get $cursor)))))
        }), &.{});
        try std.testing.expectEqual(t.ok, r.sites.items[0].address_max <= 420);
    }
}

test "the complement of a dynamic mask limits how far a cursor can move back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $cursor (mut i32) (i32.const 500))
        \\ (func (export "set") (param i32 i32)
        \\   (if (i32.lt_u (local.get 0) (i32.const 400)) (then unreachable))
        \\   (if (i32.lt_u (local.get 1) (i32.const -16)) (then unreachable))
        \\   (global.set $cursor (i32.and (local.get 0) (local.get 1))))
        \\ (func (export "read") (drop (i32.load (global.get $cursor)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].address_min >= 385);
    try std.testing.expect(r.sites.items[0].address_min <= 400);
}

test "a gap after zero survives a cursor join only on its nonzero edge" {
    for ([_]struct { other: S = "0", guard: S = "local.get $p", ok: bool = false }{
        .{ .ok = true },
        .{ .other = "4" },
        .{ .guard = "local.get $flag" },
        .{ .guard = "i32.eqz (local.get $p)" },
    }) |t| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $pending (mut i32) (i32.const 0))
            \\ (global $active (mut i32) (i32.const 300))
            \\ (func (export "send") (param i32)
            \\   (global.set $pending (select (i32.const 301)
            ,
            "(i32.const ",
            t.other,
            ") (local.get 0))))",
            \\ (func (export "take") (param $flag i32) (local $p i32)
            \\   (local.set $p (global.get $pending))
            ,
            "(if (",
            t.guard,
            ") (then (global.set $active (local.get $p)))))",
            \\ (func (export "load") (drop (i32.load (global.get $active)))))
        }), &.{});
        try std.testing.expectEqual(t.ok, r.sites.items[0].address_min >= 300);
    }
}

test "a repeated read inherits a nonzero guard unless a write intervened" {
    for ([_]struct { change: S = "", ok: bool = false }{
        .{ .ok = true },
        .{ .change = "(global.set $pending (i32.const 0))" },
        .{ .change = "(call $clear)" },
    }) |t| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $pending (mut i32) (i32.const 0))
            \\ (func $clear (global.set $pending (i32.const 0)))
            \\ (func (export "send") (global.set $pending (i32.const 400)))
            \\ (func (export "load")
            \\   (if (i32.eqz (global.get $pending)) (then return))
            ,
            t.change,
            \\   (drop (i32.load (global.get $pending)))))
        }), &.{});
        try std.testing.expectEqual(t.ok, r.sites.items[0].address_min >= 400);
    }
}
