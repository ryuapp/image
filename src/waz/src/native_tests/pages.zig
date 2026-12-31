const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a physical ceiling constrains the correlated end only after a proof" {
    var site = @import("../proof_report.zig").Site{
        .function = "",
        .instruction = "",
        .memory = 0,
        .initial_pages = 1,
        .known_pages = 1,
        .address_min = 32,
        .address_max = 65520,
        .width_max = 1024,
        .offset = 8,
        .status = .unproven,
    };
    site.intersectCapacity(1);
    try std.testing.expect(site.end_bound == null);
    site.status = .dominated;
    site.intersectCapacity(1);
    try std.testing.expectEqual(65536, site.endMax());
    try std.testing.expectEqual(65520, site.address_max);
    try std.testing.expectEqual(1024, site.width_max);
    site.end_bound = 65500;
    site.intersectCapacity(1);
    try std.testing.expectEqual(65508, site.endMax());
    site.end_bound = null;
    site.address_max = std.math.maxInt(u32);
    site.intersectCapacity(65536);
    try std.testing.expectEqual(@as(u64, 1) << 32, site.endMax());
}

test "a masked branch result carries pages only when every matching arm grows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 0 4)
        \\(global $state (mut i32) (i32.const 0))
        \\(func $run (export "run") (param i32 i32)
        \\ (if (local.get 0)
        \\   (then
        \\     (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\     (global.set $state (i32.or (i32.const -2147483648) (local.get 1))))
        \\   (else (global.set $state (i32.and (local.get 1) (i32.const
    ;
    const suffix =
        \\)))))
        \\ (if (i32.and (global.get $state) (i32.const -2147483648))
        \\   (then (drop (i32.load (i32.const 65532)))))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ " 2147483647" ++ suffix, &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    const bypass = try checkedModule(arena.allocator(), prefix ++ " -1" ++ suffix, &.{});
    try std.testing.expectEqual(.unproven, bypass.sites.items[0].status);
}

test "guards on computed words recover page alternatives without selecting a disjunct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 2)
        \\ (global $a (mut i32) (i32.const 0))
        \\ (func (export "init") (param $n i32)
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (global.set $a (local.get $n)))
        \\ (func (export "run") (param $x i32)
        \\   (if (i32.mul (global.get $a) (local.get $x))
        \\     (then (drop (i32.load (i32.const 100)))))
        \\   (if (i32.gt_u (i32.shr_u (global.get $a) (i32.const 5)) (i32.const 7))
        \\     (then (drop (i32.load (i32.const 100)))))
        \\   (if (i32.lt_s (global.get $a) (i32.const 0))
        \\     (then (drop (i32.load (i32.const 100)))))
        \\   (if (i32.or (global.get $a) (local.get $x))
        \\     (then (drop (i32.load (i32.const 100)))))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items[0..3]) |site| try std.testing.expect(site.independent);
    try std.testing.expectEqual(.unproven, r.sites.items[3].status);
}

test "page propagation follows changed inputs through long call chains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chain = comptime blk: {
        @setEvalBranchQuota(60000);
        var wrappers: []const u8 = "(func $step0 (drop (i32.load (i32.const 128))) (drop (i32.load (i32.const 65536))))";
        for (1..64) |i| wrappers = wrappers ++ std.fmt.comptimePrint("(func $step{d} (call $step{d}))", .{ i, i - 1 });
        break :blk wrappers;
    };
    const m = "(module (memory 0 2)" ++ chain ++
        \\(func (export "reserve")
        \\ (if (i32.eq (memory.grow (i32.const 2)) (i32.const -1)) (then unreachable)))
        \\(func (export "run")
        \\ (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\ (call $step63))
    ;
    const result = try checkedModule(arena.allocator(), m ++ ")", &.{});
    try std.testing.expect(result.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, result.sites.items[1].status);
    const bypass = try checkedModule(arena.allocator(), m ++ "(func (export \"bypass\") (call $step60)))", &.{});
    try std.testing.expectEqual(.unproven, bypass.sites.items[0].status);
    try std.testing.expectEqual(.unproven, bypass.sites.items[1].status);
}

test "private argument cases carry guaranteed pages through forwarding, excluding public roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $leaf (param i32)
        \\  (if (local.get 0) (then (drop (i32.load (i32.const 70000)))))
        \\  (drop (i32.load (i32.const 80000))))
        \\ (func $forward (param i32) (call $leaf (local.get 0)))
        \\ (func $open (export "open") (param i32)
        \\  (if (local.get 0) (then (drop (i32.load (i32.const 70000))))))
        \\ (func (export "small") (call $forward (i32.const 0)))
        \\ (func (export "large")
        \\  (call $reserve (i32.const 131072))
        \\  (call $forward (i32.const 1))
        \\  (call $open (i32.const 1))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        const guarded = std.mem.eql(u8, site.function, "$leaf") and site.address_max == 70000;
        try std.testing.expectEqual(guarded, site.independent);
        try std.testing.expectEqual(@as(u32, if (guarded) 2 else 1), site.known_pages);
    }
}

test "page residue preserves nonzero offsets and wrapping products" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32) (local i32)
        \\  (local.set 1 (i32.add (i32.mul (local.get 0) (i32.const 16)) (i32.const 4)))
        \\  (drop (i32.load (local.get 1)))
        \\  (drop (i32.load offset=8 (local.get 1)))
        \\  (drop (i32.load offset=9 (local.get 1)))))
    , &.{});
    try std.testing.expectEqual(0xfffffff4, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[1].status == .dominated);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "coalescing the last page case can duplicate an earlier interval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const writes = comptime blk: {
        var text: []const u8 = "";
        for (1..14) |i| text = text ++ std.fmt.comptimePrint("(global.set $g (i32.const {d}))", .{i});
        break :blk text;
    };
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32)
        \\   (global.set $g (i32.add (i32.const 15) (i32.and (local.get 0) (i32.const 1))))
    ++ writes ++
        \\   (call $reserve (i32.const 131072))
        \\   (global.set $g (i32.const 15))
        \\   (global.set $g (i32.const 16)))
        \\ (func (export "read")
        \\   (if (i32.eq (global.get $g) (i32.const 15))
        \\     (then (drop (i32.load (i32.const 131068)))))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].independent);
}

test "page index guard includes the last byte but not the following byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\  (func (export "run") (param i32)
        \\   (if (i32.eqz (i32.shr_u (local.get 0) (i32.const 48))) (then
        \\    (drop (i32.load8_u (local.get 0)))
        \\    (drop (i32.load8_u offset=1 (local.get 0)))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[1].independent);
}

test "declared memory ceilings bound a checked address without granting more pages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $small 0 2) (memory $other 0 3)
        \\ (func (export "run") (param $p i32)
        \\  (drop (i32.load $small (local.get $p)))
        \\  (drop (i32.load $small offset=64 (local.get $p)))
        \\  (drop (i32.load $small offset=32 (local.get $p)))
        \\  (drop (i32.load $other (local.get $p)))))
    , &.{});
    try std.testing.expectEqual(131068, r.sites.items[1].address_max);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .dominated);
    try std.testing.expect(r.sites.items[3].status == .unproven);
    for (r.sites.items) |site| try std.testing.expect(!site.independent);
}

test "two trailing return conditions select one extent and its committed pages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $create (param i32 i32 i32) (result i32 i32 i32 i32)
        \\  (if (local.get 0) (then (return (i32.const -1) (i32.const 9) (i32.const 0) (i32.const 1))))
        \\  (if (local.get 1) (then (return (i32.const -1) (i32.const 8) (i32.const 1) (i32.const 0))))
        \\  (call $reserve (i32.const 131072))
        \\  (call $take (local.get 2)) (local.get 2) (i32.const 1) (i32.const 1))
        \\ (func (export "run") (param i32 i32 i32) (local $p i32) (local $n i32) (local $x i32) (local $y i32)
        \\  (call $create (local.get 0) (local.get 1) (local.get 2))
        \\  (local.set $y) (local.set $x) (local.set $n) (local.set $p)
        \\  (if (local.get $x) (then
        \\   (if (local.get $y) (then
        \\    (drop (i32.load (i32.const 131068)))
        \\    (memory.fill (local.get $p) (i32.const 0) (local.get $n))))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))))
        \\  (drop (i32.load (i32.const 131068)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
    try std.testing.expect(!r.sites.items[3].independent);
}

test "compound physical extents cross a tuple boundary only on every return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(if (local.get 0) (then (return (local.get $p) (local.get $n) (local.get $stride))))" }, 0..) |early, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 32)
            \\ (func $get (param i32) (result i32 i32 i32)
            \\   (local $p i32) (local $n i32) (local $stride i32)
            \\   (local.set $p (i32.load (i32.const 8)))
            \\   (local.set $n (i32.load16_u (i32.const 12)))
            \\   (local.set $stride (i32.load8_u (i32.const 14)))
        ++ early ++
            \\   (memory.fill (local.get $p) (i32.const 1) (i32.mul (local.get $n) (local.get $stride)))
            \\   (local.get $p) (local.get $n) (local.get $stride))
            \\ (func $read (export "read") (param i32)
            \\   (call $get (local.get 0))
            \\   i32.mul
            \\   local.set 0
            \\   i32.const 0 local.get 0 memory.fill))
        , &.{});
        const site = for (r.sites.items) |item| {
            if (std.mem.endsWith(u8, item.function, "read")) break item;
        } else return error.MissingSite;
        try std.testing.expectEqual(k != 0, site.status == .unproven);
        try std.testing.expect(!site.live_allocation);
    }
}

test "fresh page bounds admit a whole cell of a dynamic tensor in its own memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module
        \\ (memory $mem 0 1024)
        \\ (memory $other 0 1024)
        \\ (func $run (export "run") (param $base i32) (param $count i32) (param $rows i32) (param $cols i32) (param $stride i32) (param $x i32) (param $y i32) (param $z i32)
        \\   (local $len i32) (local $p i32)
        \\   (local.set $len (i32.mul (i32.mul (i32.mul (local.get $count) (local.get $rows)) (local.get $cols)) (local.get $stride)))
        \\   (if (i32.gt_u (local.get $count) (i32.const 32)) (then unreachable))
        \\   (if (i32.gt_u (local.get $rows) (i32.const 256)) (then unreachable))
        \\   (if (i32.gt_u (local.get $cols) (i32.const 256)) (then unreachable))
        \\   (if (i32.gt_u (local.get $stride) (i32.const 31)) (then unreachable))
        \\   (if (i32.gt_u (local.get $base) (i32.shl (memory.size $mem) (i32.const 16))) (then unreachable))
        \\   (if (i32.gt_u (local.get $len) (i32.sub (i32.shl (memory.size $mem) (i32.const 16)) (local.get $base))) (then unreachable))
        \\   (if (i32.ge_u (local.get $x) (local.get $cols)) (then return))
        \\   (if (i32.ge_u (local.get $y) (local.get $rows)) (then return))
        \\   (if (i32.ge_u (local.get $z) (local.get $count)) (then return))
        \\   (local.set $p (i32.add (local.get $base)
        \\    (i32.mul (i32.add (local.get $x)
        \\     (i32.mul (local.get $cols) (i32.add (local.get $y) (i32.mul (local.get $rows) (local.get $z)))))
        \\     (local.get $stride))))
        \\   (memory.fill $mem (local.get $p) (i32.const 0) (local.get $stride))
        \\   (memory.fill $other (local.get $p) (i32.const 0) (local.get $stride))
        \\   (memory.fill $mem (local.get $p) (i32.const 0) (i32.add (local.get $stride) (i32.const 1))))
        \\)
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i == 0, site.status != .unproven);
        try std.testing.expectEqual(i == 0, site.independent);
        try std.testing.expect(!site.live_allocation);
    }
}

test "a growing index retains its initial SSA floor only across nonwrapping laps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Both branches guard the load. Only returning from the loop
    // guards the increment as well and prevents a wrap on a later lap.
    inline for (.{ "return", "nop" }, 0..) |exit, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 8)
            \\ (func (export "run") (param $start i32) (local $i i32)
            \\   (local.set $i (local.get $start))
            \\   (loop $next
            \\     (if (i32.ge_u (local.get $i) (i32.const 65536))
        ++ " (then " ++ exit ++ ")" ++
            \\       (else (drop (i32.load8_u (i32.sub (local.get $i) (local.get $start))))))
            \\     (local.set $i (i32.add (local.get $i) (i32.const 96)))
            \\     (br_if $next (local.get $i)))))
        , &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[0].status == .unproven);
    }
}
