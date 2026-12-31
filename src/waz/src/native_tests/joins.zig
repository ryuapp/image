const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;

test "correlated lower bounds require every incoming edge at a join" {
    const head =
        \\(module (memory $m 1)
        \\ (func (export "run") (param $i i32) (param $d i32) (param $k i32) (local $p i32)
        \\  (local.set $p (i32.add (global.get $output) (i32.and (local.get $i) (i32.const 15))))
        \\  (local.set $d (i32.and (local.get $d) (i32.const 31)))
        \\  (if (local.get $k)
        \\    (then (if (i32.gt_u (local.get $d) (i32.sub (local.get $p) (i32.const 96))) (then return)))
        \\    (else
    ;
    const tail =
        \\    ))
        \\  (drop (i32.load8_u (i32.sub (local.get $p) (local.get $d))))))
    ;
    for ([_][]const u8{
        head ++ "(if (i32.lt_u (i32.sub (local.get $p) (i32.const 96)) (local.get $d)) (then return))" ++ tail,
        head ++ "(nop)" ++ tail,
        head ++ "(if (i32.lt_u (i32.sub (local.get $p) (i32.const 95)) (local.get $d)) (then return))" ++ tail,
    }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$window", "$m", 96, "i8", 48);
            \\wat.window(subject, "$output", "$window", 16, "i8", 32);
        , source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
        if (i == 0) try std.testing.expectEqual(0, r.sites.items[0].static_extent.?);
    }
}

test "one iteration keeps a selected base paired with the bound returned by a helper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, "wat.array(subject, \"$buf\", \"0\", 384, \"i8\", 8);",
        \\(module (memory 1)
        \\ (func $count (param $stride i32) (result i32)
        \\  (select (i32.const 4) (i32.const 2) (i32.eq (local.get $stride) (i32.const 48))))
        \\ (func (export "run") (local $pass i32) (local $base i32) (local $n i32) (local $i i32)
        \\  (loop $passes
        \\   (local.set $n (call $count (i32.add (i32.const 48) (i32.mul (i32.const 8) (local.get $pass)))))
        \\   (local.set $base (select (i32.add (i32.const 2) (i32.mul (local.get $pass) (i32.const 2))) (i32.const 0) (local.get $pass)))
        \\   (local.set $i (i32.const 0))
        \\   (loop $inner
        \\     (drop (i32.load8_u (i32.add (global.get $buf) (i32.add (local.get $base) (local.get $i)))))
        \\     (br_if $inner (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        \\   (br_if $passes (i32.lt_u (local.tee $pass (i32.add (local.get $pass) (i32.const 1))) (i32.const 3))))
        \\  (drop (i32.load8_u (i32.add (global.get $buf) (i32.add (local.get $base) (local.get $i)))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(391, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a returned choice needs every relocation and every receiver to stay confined" {
    for ([_][]const u8{
        "(drop (call $relay (i32.const 1)))",
        "(global.set $saved (call $relay (i32.const 1)))",
        "(global.set $saved (call $pick (i32.const 0)))",
    }, 0..) |other, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func $pick (param i32) (result i32)
            \\   (select (global.get $left) (global.get $right) (local.get 0)))
            \\ (func $relay (param i32) (result i32) (local $p i32)
            \\   (local.set $p (call $pick (local.get 0)))
            \\   (i32.store (local.get $p) (i32.const 3))
            \\   (local.get $p))
            \\ (func $use (param i32) (drop (i32.load (local.get 0))))
            \\ (func (export "run") (param i32)
            \\   (call $use (call $relay (local.get 0)))
            ,
            other,
            "))",
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$left", "0", 128, "i32", 1);
            \\wat.array(subject, "$right", "0", 256, "i32", 2);
        , body);
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| {
            try std.testing.expect(site.live_allocation);
            try std.testing.expect(site.local_reference == null);
            try std.testing.expectEqual(i == 0, site.reference_owners.len != 0);
        }
    }
}

test "branch joins intersect reordered spans without extending the shorter arm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (func (export "run") (param $p i32) (param $q i32) (param $flag i32)
        \\ (if (local.get $flag)
        \\   (then (drop (i32.load (local.get $q))) (drop (i32.load offset=8 (local.get $p))))
        \\   (else (drop (i32.load (local.get $p))) (drop (i32.load (local.get $q)))))
        \\ (drop (i32.load (local.get $p)))
        \\ (drop (i32.load (local.get $q)))
        \\ (drop (i32.load offset=8 (local.get $p)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(7, sites.len);
    try std.testing.expect(sites[4].status != .unproven and sites[5].status != .unproven);
    try std.testing.expect(sites[6].status == .unproven);
}

test "SSA preserves signed displacement bounds across selects and scaled array accesses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "lookup") (param $x i32) (local $i i32)
        \\   (local.set $i (select (local.get $x) (i32.const -8) (i32.gt_s (local.get $x) (i32.const -8))))
        \\   (local.set $i (select (local.get $i) (i32.const 7) (i32.lt_s (local.get $i) (i32.const 7))))
        \\   (local.set $i (i32.add (i32.const 32768) (i32.shl (local.get $i) (i32.const 12))))
        \\   (drop (i32.load offset=4092 (local.get $i)))
        \\   (drop (i32.load offset=4093 (local.get $i))))
        \\ (func (export "wrap") (param $x i32)
        \\   (drop (i32.load8_u (i32.add (i32.const 32767) (i32.shr_s (local.get $x) (i32.const 16))))))
        \\ (func (export "shift") (param $x i32)
        \\   (drop (i32.load8_u (i32.add (i32.const 32768) (i32.shr_s (local.get $x) (i32.const 48)))))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
    try std.testing.expectEqual(.unproven, r.sites.items[2].status);
    try std.testing.expect(r.sites.items[3].independent);
}

test "masked coordinates narrow only on the edge excluding every selected bit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32)
        \\   (if (i32.or (i32.and (local.get 0) (i32.const -249))
        \\               (i32.and (i32.const -253) (local.get 1)))
        \\     (then (drop (i32.load (local.get 0))) return))
        \\   (drop (i32.load (local.get 0)))
        \\   (drop (i32.load (local.get 1)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expect(sites[0].address_residues == null);
    try std.testing.expectEqual(0xf8, sites[1].address_max);
    try std.testing.expectEqual(0xfc, sites[2].address_max);
    try std.testing.expectEqual([2]u32{ 0x01010101, 0x01010101 }, sites[1].address_residues.?);
    try std.testing.expectEqual([2]u32{ 0x11111111, 0x11111111 }, sites[2].address_residues.?);
}

test "repeated SSA tests distinguish exclusive offsets through joins and selects" {
    for ([_]bool{ false, true }) |replace| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param $flag i32) (param $other i32) (local $v i32) (local $n i32)
            \\   (if (local.get $flag) (then (local.set $v (i32.const 16))))
            \\   (local.set $n (select (i32.const 16) (i32.const 0) (i32.eq (local.get $flag) (i32.const 9))))
            ,
            if (replace) "(local.set $flag (local.get $other))" else "",
            \\   (if (i32.eqz (local.get $flag)) (then
            \\     (drop (i32.load (i32.add (global.get $items) (local.get $v))))))
            \\   (if (i32.ne (i32.const 9) (local.get $flag)) (then
            \\     (drop (i32.load (i32.add (global.get $items) (local.get $n))))))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 256, \"i32\", 4);", module);
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| {
            try std.testing.expectEqual(!replace, site.live_allocation);
            try std.testing.expectEqual(@as(u32, if (replace) 272 else 256), site.address_max);
        }
    }
}

test "select preserves only the branch facts about its own SSA operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (param $y i32)
        \\   (local.set $x (i32.and (local.get $x) (i32.const 255)))
        \\   (local.set $y (i32.and (local.get $y) (i32.const 255)))
        \\   (memory.fill (i32.const 64) (i32.const 0)
        \\     (select (local.get $x) (i32.const 4) (i32.and
        \\       (i32.lt_u (local.get $x) (i32.const 51))
        \\       (i32.ne (local.get $y) (i32.const 0)))))
        \\   (memory.fill (i32.const 64) (i32.const 0)
        \\     (select (i32.const 12) (local.get $x)
        \\       (i32.eqz (i32.ge_u (i32.const 42) (local.get $x)))))
        \\   (memory.fill (i32.const 64) (i32.const 0)
        \\     (select (local.get $y) (i32.const 4) (i32.lt_u (local.get $x) (i32.const 51))))
        \\   (memory.fill (i32.const 64) (i32.const 0) (local.get $x))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, [_]u32{ 50, 42, 255, 255 }) |site, expected|
        try std.testing.expectEqual(expected, site.width_max);
}

test "returned choices bind to actual arguments through two calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\  (func $pick (param i32 i32) (result i32)
        \\    (select (local.get 1) (i32.const -1) (local.get 0)))
        \\  (func $wrap (param i32 i32) (result i32)
        \\    (call $pick (local.get 1) (local.get 0)))
        \\  (func $min (param i32 i32) (result i32)
        \\    (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        \\  (func (export "run") (param $flag i32) (param $other i32) (local $ptr i32)
        \\    (local.set $ptr (call $wrap (i32.const 8) (local.get $flag)))
        \\    (if (local.get $flag) (then (drop (i32.load (local.get $ptr)))))
        \\    (if (local.get $other) (then (drop (i32.load (local.get $ptr)))))
        \\    (drop (i32.load (call $min (local.get $flag) (i32.const 65532))))
        \\    (drop (i32.load (call $min (local.get $flag) (local.get $other))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, true, false }) |site, expected|
        try std.testing.expectEqual(expected, site.independent);
}

test "multi-value conditional retains the relation to a shared selector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\  (func (export "run") (param $flag i32) (local $a i32) (local $b i32)
        \\   (if (result i32 i32) (local.get $flag)
        \\    (then (i32.const 12) (i32.const -1))
        \\    (else (i32.const -1) (i32.const 20)))
        \\   (local.set $b) (local.set $a)
        \\   (if (local.get $flag)
        \\    (then (drop (i32.load (local.get $a))))
        \\    (else (drop (i32.load (local.get $b)))))
        \\   (drop (i32.load (local.get $a)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, true, false }) |site, expected|
        try std.testing.expectEqual(expected, site.independent);
}

test "signed select gaps survive forwarding through a tuple discriminator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $tag (param i32) (result i32)
        \\  (select (i32.const 1) (local.get 0) (i32.gt_s (local.get 0) (i32.const 0))))
        \\ (func $choose (param i32 i32) (result i32 i32)
        \\  (if (local.get 0) (then (return (i32.const 2) (i32.const 4))))
        \\  (call $tag (local.get 1)) (i32.const -1))
        \\ (func (export "run") (param i32 i32) (local $tag i32) (local $value i32)
        \\  (call $choose (local.get 0) (local.get 1)) (local.set $value) (local.set $tag)
        \\  (if (i32.eq (local.get $tag) (i32.const 2)) (then (drop (i32.load (local.get $value)))))
        \\  (if (i32.eq (local.get $tag) (i32.const -1)) (then (drop (i32.load (local.get $value)))))
        \\  (if (i32.eq (local.get $tag) (i32.const 0)) (then (drop (i32.load (local.get $value)))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}
