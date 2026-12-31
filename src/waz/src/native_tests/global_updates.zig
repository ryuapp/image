const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "immutable global bindings preserve the selected view at a shared address" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$bank", "0", 64, "i32", 16);
        \\wat.view(subject, "$field", "$bank", 16, "i32", 2);
        \\wat.global(subject, "$base").setInitializer(wat.global(subject, "$field"));
    ;
    const subject =
        \\(module (memory 1)
        \\ (global $base i32 (i32.const 0))
        \\ (global $other i32 (i32.const 80))
        \\ (func (export "run")
        \\   (drop (i32.load offset=4 (global.get $base)))
        \\   (drop (i32.load offset=8 (global.get $base)))
        \\   (drop (i32.load (global.get $other)))))
    ;
    const r = try checkedStorage(a, layout, subject);
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(80, sites[0].address_min);
    try std.testing.expectEqualStrings("$field", r.static_objects[sites[0].static_extent.?].name);
    try std.testing.expect(sites[0].live_allocation);
    for (sites[1..]) |site| try std.testing.expect(!site.live_allocation);
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, layout ++
        \\wat.flex(subject, "$tail", "$base");
    , subject));
}

test "global initializers join reset and replacement definitions by object identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$arena", "0", 120, "i8", 64);
        \\wat.view(subject, "$field", "$arena", 8, "i8", 8);
        \\wat.global(subject, "$cursor").setInitializer(wat.global(subject, "$field"));
    ;
    const start = "(module (memory 1) (global $cursor (mut i32) (i32.const 0))";
    const reads =
        \\ (func (export "read")
        \\   (drop (i32.load offset=4 (global.get $cursor)))
        \\   (drop (i32.load offset=5 (global.get $cursor)))))
    ;
    const r = try checkedStorage(a, layout, start ++
        \\ (func (export "reset") (global.set $cursor (global.get $field)))
    ++ reads);
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(1, r.sites.items[0].static_extent.?);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    const indexed =
        \\ (func (export "index") (param i32) (result i32)
        \\   (i32.load (i32.add (global.get $cursor) (i32.and (local.get 0) (i32.const 3))))))
    ;
    const fixed = try checkedStorage(a, layout, start ++
        \\ (func (export "reset") (global.set $cursor (global.get $field)))
    ++ indexed);
    try std.testing.expect(fixed.sites.items[0].live_allocation);
    try std.testing.expect(fixed.sites.items[0].local_reference.?.stack_only);
    const rebound = try checkedStorage(a, layout, start ++
        \\ (func (export "change") (global.set $cursor (i32.const 128)))
    ++ indexed);
    try std.testing.expect(!rebound.sites.items[0].live_allocation);
    try std.testing.expectEqual(null, rebound.sites.items[0].local_reference);
    const exported = try checkedStorage(a, layout, start ++
        \\ (func (export "returnBase") (result i32) (local $base i32)
        \\   (local.set $base (global.get $cursor))
        \\   (drop (i32.load (local.get $base)))
        \\   (local.get $base))
        \\ (func (export "saveBase") (local $base i32)
        \\   (local.set $base (global.get $cursor))
        \\   (drop (i32.load (local.get $base)))
        \\   (i32.store (i32.const 512) (local.get $base))))
    );
    for ([_]usize{ 0, 1 }) |i| {
        try std.testing.expect(exported.sites.items[i].live_allocation);
        try std.testing.expectEqual(null, exported.sites.items[i].local_reference);
    }
    // The same numeric value from an unrelated writer has no provenance.
    const mixed = try checkedStorage(a, layout, start ++
        \\ (func (export "replace") (global.set $cursor (i32.const 128)))
    ++ reads);
    try std.testing.expect(!mixed.sites.items[0].live_allocation);
    const shared = try checkedStorage(a, layout, start ++
        \\ (export "cursor" (global $cursor))
    ++ reads);
    try std.testing.expect(!shared.sites.items[0].live_allocation);
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, layout, "(module (memory 1) (global $cursor i64 (i64.const 0)))"));
    try std.testing.expectError(error.ImmutableGlobal, checkedStorage(a, layout,
        \\(module (memory 1) (global $cursor i32 (i32.const 0))
        \\ (func (export "write") (global.set $cursor (i32.const 128))))
    ));
}

test "private globals retain the initializer and stores preceding a trap across entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $g (mut i32) (i32.const 2048))
        \\ (func (export "read") (drop (i32.load8_u (global.get $g))))
        \\ (func (export "set") (global.set $g (i32.const 4096)))
        \\ (func (export "other") (global.set $g (i32.const 8192)) unreachable))
    , &.{});
    try std.testing.expectEqual(2048, r.sites.items[0].address_min);
    try std.testing.expectEqual(8192, r.sites.items[0].address_max);
    const open = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $g (export "g") (mut i32) (i32.const 2048))
        \\ (func (export "read") (drop (i32.load8_u (global.get $g))))
        \\ (func (export "set") (global.set $g (i32.const 4096))))
    , &.{});
    try std.testing.expectEqual(0, open.sites.items[0].address_min);
    try std.testing.expect(open.sites.items[0].address_max > 4096);
}

test "recurrent global floors need every seed and nonwrapping updates" {
    inline for ([_]struct { guard: []const u8 = "(if (i32.gt_u (global.get $g) (i32.const 4094)) (then unreachable))", reset: []const u8 = "", extra: []const u8 = "", lo: u32 = 1024 }{
        .{},
        .{ .guard = "", .lo = 0 },
        .{ .reset = "(if (local.get $n) (then (global.set $g (i32.const 3))))", .lo = 3 },
        .{ .extra = "(func (export \"observe\") (call $read))", .lo = 0 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (global $g (mut i32) (i32.const 0))
            \\ (func $read (drop (i32.load8_u (global.get $g))))
            \\ (func $advance
        ++ case.guard ++
            \\   (global.set $g (i32.add (global.get $g) (i32.const 1))))
            \\ (func (export "run") (param $n i32)
            \\   (global.set $g (i32.const 1024))
            \\   (loop $again (call $read) (call $advance)
        ++ case.reset ++
            \\     (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))
        ++ case.extra ++ ")", &.{});
        try std.testing.expectEqual(case.lo, r.sites.items[0].address_min);
    }
}

test "private global cycles join every writer and widen an unbounded counter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\(module (memory 1)
        \\(global $a (mut i32) (i32.const 8))
        \\(global $b (mut i32) (i32.const 24))
        \\(global $c (mut i32) (i32.const 0))
        \\(func $assign (param i32) (global.set $a (local.get 0)))
        \\(func (export "advance") (local $old i32)
        \\  (local.set $old (global.get $a))
        \\  (call $assign (global.get $b))
        \\  (global.set $b (local.get $old))
        \\  (global.set $c (i32.add (global.get $c) (i32.const 8))))
        \\(func $run (export "run")
        \\  (drop (i32.load (global.get $a)))
        \\  (drop (i32.load (global.get $b)))
        \\  (drop (i32.load (global.get $c))))
    ;
    const safe = try checkedModule(arena.allocator(), source ++ ")", &.{});
    try std.testing.expectEqual(24, safe.sites.items[0].address_max);
    try std.testing.expectEqual(24, safe.sites.items[1].address_max);
    try std.testing.expect(safe.sites.items[2].status == .unproven);
    const open = try checkedModule(arena.allocator(), source ++
        \\ (func (export "input") (param i32) (call $assign (local.get 0))))
    , &.{});
    for (open.sites.items) |site| try std.testing.expect(site.status == .unproven);
}

test "global setter effects are visible only on every call path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1) (global $value (mut i32) (i32.const 1))
        \\ (func $small (global.set $value (i32.const 256)))
        \\ (func $set (param i32) (global.set $value (local.get 0)))
        \\ (func $forward (param i32) (call $set (local.get 0)))
        \\ (func (export "caller") (param i32)
        \\  (call $small) (drop (i32.load (global.get $value)))
        \\  (call $forward (local.get 0)) (drop (i32.load (global.get $value)))))
    , &.{});
    try std.testing.expect(report.sites.items[0].independent);
    try std.testing.expect(report.sites.items[1].status == .unproven);
}

test "forwarded page cases survive a global store and a bit test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $state (mut i32) (i32.const 2))
        \\ (func $set (param i32) (global.set $state (local.get 0)))
        \\ (func (export "small") (call $set (i32.const 2)))
        \\ (func (export "large")
        \\  (call $reserve (i32.const 131072))
        \\  (call $set (i32.const 3)))
        \\ (func (export "run")
        \\  (if (i32.and (global.get $state) (i32.const 1))
        \\   (then (drop (i32.load (i32.const 70000)))))
        \\  (if (i32.ne (global.get $state) (i32.const 2))
        \\   (then (drop (i32.load (i32.const 80000)))))
        \\  (drop (i32.load (i32.const 90000)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, true, false }) |site, expected|
        try std.testing.expectEqual(expected, site.independent);
}

test "private global capacity includes the initializer and every writer across exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\ (global $good (mut i32) (i32.const 0))
        \\ (global $other (mut i32) (i32.const 0))
        \\ (global $init (mut i32) (i32.const 65535))
        \\ (func (export "store")
        \\  (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\  (global.set $good (i32.const 131068))
        \\  (global.set $other (i32.const 131068))
        \\  (global.set $init (i32.const 131068)))
        \\ (func (export "replace") (param i32) (global.set $other (local.get 0)))
        \\ (func (export "run")
        \\  (drop (i32.load (global.get $good)))
        \\  (drop (i32.load offset=1 (global.get $good)))
        \\  (drop (i32.load (global.get $other)))
        \\  (drop (i32.load (global.get $init)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    for (r.sites.items[1..]) |site| try std.testing.expect(!site.independent);
}

test "guarded pages intersect all possible global writers across exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 0 4) (memory $b 0 4)
        \\ (global $state (mut i32) (i32.const 0))
        \\ (global $public (export "public") (mut i32) (i32.const 0))
        \\ (func (export "init")
        \\  (if (i32.eq (memory.grow $a (i32.const 2)) (i32.const -1)) (then unreachable))
        \\  (global.set $state (i32.const 1))
        \\  (global.set $public (i32.const 1)))
        \\ (func (export "other") (global.set $state (i32.const 2)))
        \\ (func (export "run")
        \\  (if (i32.eq (global.get $state) (i32.const 1)) (then
        \\   (drop (i32.load $a (i32.const 131068)))
        \\   (drop (i32.load $b (i32.const 0)))))
        \\  (if (global.get $state) (then (drop (i32.load $a (i32.const 0)))))
        \\  (if (global.get $public) (then (drop (i32.load $a (i32.const 0)))))
        \\  (drop (i32.load $a (i32.const 0)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    for (r.sites.items[1..]) |site| try std.testing.expect(!site.independent);
}

test "a guarded call publishes a global only on its matching normal returns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $publish (param $n i32)
        \\   (if (i32.eqz (local.get $n)) (then (return)))
        \\   (global.set $slot (call $take (i32.const 16))))
        \\ (func (export "run") (param i32)
        \\  (if (local.get 0) (then
        \\    (call $publish (local.get 0))
        \\    (drop (i32.load offset=12 (global.get $slot)))
        \\    (drop (i32.load offset=13 (global.get $slot)))))
        \\  (call $publish (local.get 0))
        \\  (drop (i32.load (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "nested global writes bind actuals and rejoin only paths that preserve the cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 2);
        \\wat.array(subject, "$y", "0", 512, "i32", 1);
    ,
        \\(module (memory 1) (global $slot (mut i32) (i32.const 0))
        \\ (func $put (param i32) (global.set $slot (local.get 0)))
        \\ (func $relay (param i32) (call $put (local.get 0)))
        \\ (func $maybe (param i32 i32)
        \\   (if (local.get 0) (then (return)))
        \\   (call $relay (local.get 1)))
        \\ (func (export "other") (param i32) (call $relay (local.get 0)))
        \\ (func (export "run") (param i32)
        \\   (call $relay (global.get $x))
        \\   (drop (i32.load offset=4 (global.get $slot)))
        \\   (call $maybe (local.get 0) (global.get $y))
        \\   (drop (i32.load offset=4 (global.get $slot)))
        \\   (call $relay (global.get $y))
        \\   (drop (i32.load (global.get $slot)))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, 0..) |site, index| {
        try std.testing.expect(!site.provenance.external);
        try std.testing.expectEqual(@as(usize, if (index == 1) 2 else 1), site.provenance.sources.len);
        try std.testing.expectEqual(@as(u32, if (index == 2) 512 else 128), site.address_min);
        try std.testing.expectEqual(@as(u32, if (index == 0) 128 else 512), site.address_max);
        try std.testing.expectEqual(index != 1, site.live_allocation);
    }
}

test "a global publication after a reset starts a new allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $publish (call $reset) (global.set $ptr (call $take (i32.const 12))))
        \\ (func $run (export "run") (param $n i32) (local $snapshot i32)
        \\   (global.set $ptr (call $take (i32.const 4)))
        \\   (local.set $snapshot (global.get $ptr))
        \\   (call $publish)
        \\   (drop (i32.load offset=8 (global.get $ptr)))
        \\   (drop (i32.load (local.get $snapshot)))
        \\   (loop $again
        \\     (drop (i32.load (global.get $ptr)))
        \\     (call $reset)
        \\     (br_if $again (local.get $n)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0, site.birth != null);
}

test "a scaled global keeps the page minima associated with each stored index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\(global $g (mut i32) (i32.const 0))
        \\(func $run (export "run") (param $x i32)
        \\  (local $p i32)
        \\  (local.set $p (i32.add (i32.shl (global.get $g) (i32.const 3)) (i32.and (local.get $x) (i32.const 7))))
        \\  (drop (i32.load8_u (local.get $p)))
        \\  (drop (i32.load8_u offset=1 (local.get $p)))
        \\  (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\  (global.set $g (i32.const 16383))))
    , &.{});
    const i = r.sites.items[0].independent_query orelse return error.MissingQuery;
    const formula = r.queries.keys()[i];
    try std.testing.expect(std.mem.indexOf(u8, formula, "(bvugt end (_ bv131072 64))") != null);
    try std.testing.expect(std.mem.indexOf(u8, formula, "(= x0 (_ bv16383 32))") != null);
}

test "only an unchanged global can carry a conditional allocation length through a join" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $n (mut i32) (i32.const 1))
        \\ (func $mutate (global.set $n (i32.add (global.get $n) (i32.const 1))))
        \\ (func (export "set") (param i32) (global.set $n (local.get 0)))
        \\ (func (export "run") (param $flag i32) (local $p i32)
        \\  (if (local.get $flag) (then (local.set $p (call $take (global.get $n)))))
        \\  (if (local.get $p) (then
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $n))
        \\   (call $mutate)
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $n))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "cyclic global copies preserve a conditional span only across checked writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory $a 0 4) (memory $b 0 4)
        \\ (global $x (mut i32) (i32.const 0))
        \\ (global $y (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32)
        \\   (i32.store $b (local.get 0) (i32.const 0))
        \\   (global.set $x (local.get 0)))
        \\ (func (export "forward") (global.set $y (global.get $x)))
        \\ (func (export "back") (global.set $x (global.get $y)))
        \\ (func $read (export "read")
        \\   (if (global.get $y) (then
        \\     (drop (i32.load $b (global.get $y)))
        \\     (drop (i32.load $a (global.get $y))))))
        \\ (func (export "without") (drop (i32.load $b (global.get $x))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ ")", &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read") and site.memory == 1) {
            try std.testing.expect(site.status == .dominated);
            try std.testing.expect(!site.independent and !site.live_allocation);
        } else try std.testing.expect(site.status == .unproven);
    }
    const open = try checkedModule(arena.allocator(), prefix ++
        \\ (func (export "replace") (param i32) (global.set $x (local.get 0))))
    , &.{});
    for (open.sites.items) |site| try std.testing.expect(site.status == .unproven);
}

test "writing an unrelated defined global preserves a pointer across a call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (global $scale (mut f32) (f32.const 0))
        \\ (func $set (param f32) (global.set $scale (local.get 0)))
        \\ (func (export "run") (param f32)
        \\  (global.set $slot (call $take (i32.const 16)))
        \\  (call $set (local.get 0))
        \\  (drop (v128.load (global.get $slot)))
        \\  (global.set $slot (i32.const 0))
        \\  (drop (v128.load (global.get $slot)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "return extents bind to the current global, never to a replaced length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $len (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32) (global.set $len (local.get 0)))
        \\ (func $make (result i32) (call $take (global.get $len)))
        \\ (func $stale (param i32) (result i32) (local $p i32)
        \\  (local.set $p (call $make))
        \\  (global.set $len (local.get 0))
        \\  (local.get $p))
        \\ (func (export "run") (param i32)
        \\  (memory.fill (call $make) (i32.const 0) (global.get $len))
        \\  (memory.fill (call $stale (local.get 0)) (i32.const 0) (global.get $len))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "intervals follow live globals across zero-argument calls but not replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $count (mut i32) (i32.const 0))
        \\ (func (export "configure") (param i32 i32)
        \\  (global.set $base (local.get 0))
        \\  (global.set $count (local.get 1)))
        \\ (func $checkPair
        \\  (call $check (global.get $base) (i32.shl (global.get $count) (i32.const 2))))
        \\ (func $forward (call $checkPair))
        \\ (func $write
        \\  (memory.fill (global.get $base) (i32.const 0) (i32.shl (global.get $count) (i32.const 2))))
        \\ (func $run (export "run") (param i32)
        \\  (call $forward)
        \\  (call $write)
        \\  (global.set $count (local.get 0))
        \\  (memory.fill (global.get $base) (i32.const 0) (i32.shl (global.get $count) (i32.const 2))))
        \\ (func $replace (param i32)
        \\  (call $checkPair)
        \\  (global.set $base (local.get 0)))
        \\ (func $after (export "after") (param i32)
        \\  (call $replace (local.get 0))
        \\  (memory.fill (global.get $base) (i32.const 0) (i32.shl (global.get $count) (i32.const 2)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(std.mem.eql(u8, site.function, "$write"), site.independent);
        try std.testing.expect(!site.live_allocation);
    }
}

test "restore alternate globals and cancel pointer steps without reviving expired extents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func (export "f") (param $delta i32) (param $other i32) (local $q i32)
        \\  (global.set $g (call $take (i32.const 16)))
        \\  (if (local.get $other)
        \\   (then (global.set $g (i32.const 0)))
        \\   (else
        \\    (local.set $q (i32.add (global.get $g) (local.get $delta)))
        \\    (drop (v128.load (i32.sub (local.get $q) (local.get $delta))))
        \\    (drop (v128.load (i32.sub (local.get $q) (local.get $other))))
        \\    (call $reset)
        \\    (drop (v128.load (i32.sub (local.get $q) (local.get $delta))))))
        \\  (drop (i32.load (global.get $g)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "global loop limits include other writers and the initial edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (global $last (mut i32) (i32.const 1024))
        \\ (func (export "run") (local $i i32)
        \\  (loop (drop (i32.load (local.get $i)))
        \\    (local.set $i (i32.add (local.get $i) (i32.const 4)))
        \\    (br_if 0 (i32.lt_u (local.get $i) (global.get $last)))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ ")", &.{});
    try std.testing.expect(good.sites.items[0].independent);
    const other = try checkedModule(arena.allocator(), prefix ++ "(func (export \"set\") (param i32) (global.set $last (local.get 0))))", &.{});
    try std.testing.expect(!other.sites.items[0].independent);
}

test "direct recursion inducts on nonincreasing arguments and immutable global capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $walk (param $n i32)
        \\  (drop (i32.load (global.get $ptr)))
        \\  (drop (i32.load (local.get $n)))
        \\  (drop (i32.load (i32.const 131068)))
        \\  (if (local.get $n) (then
        \\   (call $walk (i32.shr_u (local.get $n) (i32.const 1))))))
        \\ (func (export "run") (param i32)
        \\  (call $reserve (i32.const 131072))
        \\  (global.set $ptr (call $take (i32.const 4)))
        \\  (call $walk (i32.const 128))))
    , &.{});
    try std.testing.expectEqual(128, r.sites.items[1].address_max);
    for (r.sites.items) |site| try std.testing.expect(site.independent);
}

test "memory SSA never substitutes a changed global or reuses a nonlinear result across calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(global.set $base (local.get 1))" }) |update| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $field (param i32) (result i32)
            \\   (i32.add (global.get $base) (i32.mul (local.get 0) (i32.const 7))))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (call $field (local.get 0)) (i32.const 2))
        ++ update ++
            \\   (drop (i32.load (call $field (local.get 0))))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(update.len == 0)), r.memory_ssa.forwarded);
    }
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $product (param i32 i32) (result i32) (i32.mul (local.get 0) (local.get 1)))
        \\ (func (export "run") (param i32 i32 i32)
        \\   (i32.store (call $product (local.get 0) (local.get 1)) (i32.const 2))
        \\   (drop (i32.load (call $product (local.get 0) (local.get 2))))))
    , &.{});
    try std.testing.expectEqual(0, r.memory_ssa.forwarded);
}

test "finite replay never samples a large domain or treats a mutable global as a constant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 64)
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func (export "update") (param i32) (global.set $g (local.get 0)))
        \\ (func $choice (param i32) (result i32)
        \\   (if (result i32) (local.get 0) (then (global.get $g)) (else (i32.const 1))))
        \\ (func $index (param i32) (result i32)
        \\   (if (i32.eq (local.get 0) (i32.const 9000)) (then (return (i32.const -1))))
        \\   (i32.const 1))
        \\ (func (export "read") (param i32)
        \\   (drop (i32.load8_u (call $choice (i32.and (local.get 0) (i32.const 1)))))
        \\   (drop (i32.load8_u (call $index (i32.and (local.get 0) (i32.const 65535)))))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(.unproven, site.status);
}
