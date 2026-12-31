const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a partial orbit never narrows the whole loop" {
    for ([_]S{
        "(i32.const 768)", // The second choice takes two extra iterations.
        "(local.get 0)", // An untracked choice.
        "(i32.const 1)", // The long execution exceeds the budget.
    }, 0..) |other, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param i32) (param i32) (local $stride i32) (local $i i32) (local $j i32)
            \\  (local.set $stride (select
            ,
            other,
            \\    (i32.const 1024) (local.get 1)))
            \\  (loop $body
            \\    (local.set $i (i32.add (local.get $i) (local.get $stride)))
            \\    (drop (i32.load (i32.add (global.get $buffer) (local.get $j))))
            \\    (local.set $j (i32.add (local.get $j) (i32.const 4)))
            \\    (br_if $body (i32.lt_u (local.get $i) (i32.const 4096))))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$buffer", "0", 128, "i8", 16);
        , wat);
        errdefer std.debug.print("orbit case {d}\n", .{index});
        try std.testing.expect(!r.sites.items[0].live_allocation);
        try std.testing.expect(r.sites.items[0].address_max >= 148);
    }
}

test "shared kernels keep bounds of each selected object across parameter and loop edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 4);
        \\wat.array(subject, "$y", "0", 8192, "i32", 5);
    ,
        \\(module (memory 1)
        \\ (func $read (param $ptr i32) (param $base i32) (local $i i32)
        \\   (loop $next
        \\     (drop (i32.load (local.get $ptr)))
        \\     (drop (i32.load offset=4 (local.get $ptr)))
        \\     (drop (i32.load (i32.add (local.get $base) (local.get $i))))
        \\     (drop (i32.load offset=4 (i32.add (local.get $base) (local.get $i))))
        \\     (local.set $ptr (i32.add (local.get $ptr) (i32.const 4)))
        \\     (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 16)))))
        \\ (func (export "run")
        \\   (call $read (global.get $x) (global.get $y))
        \\   (call $read (global.get $y) (global.get $x))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i % 2 == 0, site.live_allocation);
        try std.testing.expectEqual(if (i % 2 == 0) @as(usize, 2) else 0, site.static_alternatives.len);
        try std.testing.expect(site.static_extent == null);
    }
}

test "guarded alternatives keep typed bases through return values and loop joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 128, "i8", 4);
        \\wat.array(subject, "$b", "0", 256, "i8", 8);
    ,
        \\(module (memory 1)
        \\ (func $pick (param i32) (result i32)
        \\   (select (global.get $a) (select (global.get $b) (i32.const 0) (local.get 0))
        \\     (i32.eq (local.get 0) (i32.const 1))))
        \\ (func $use (param $p i32)
        \\   (if (local.get $p) (then (drop (i32.load16_u offset=2 (local.get $p))))))
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\   (loop $again
        \\     (call $use (local.get $p))
        \\     (local.set $p (call $pick (local.get $n)))
        \\     (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
        \\   (call $use (local.get $p))))
    );
    const site = r.sites.items[0];
    try std.testing.expect(site.provenance.literal);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, site.static_alternatives);
    try std.testing.expect(site.live_allocation);
}

test "loop translation lifts each calling base and retains all last-iteration bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $put (param i32)
        \\   (i32.store offset=12 (local.get 0) (i32.const 0)))
        \\ (func $scan (param $p i32) (local $i i32)
        \\   (loop $next
        \\     (call $put (local.get $p))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 16)))
        \\     (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 24)))))
        \\ (func (export "run")
        \\   (call $scan (i32.const 64))
        \\   (call $scan (i32.const 4096))
        \\   (drop (i32.load8_u (i32.const 447)))
        \\   (drop (i32.load8_u (i32.const 511)))
        \\   (drop (i32.load8_u (i32.const 4479)))))
    , &.{});
    const site = for (r.sites.items) |item| {
        if (item.write) break item;
    } else return error.MissingStore;
    try std.testing.expectEqual(2, site.address_ranges.len);
    for ([_]u32{ 64, 4096 }, site.address_ranges) |seed, part| {
        try std.testing.expectEqual(seed, part.low);
        try std.testing.expectEqual(seed + 23 * 16, part.high);
    }
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(3, counts.distinct_site_pairs_with_write);
    try std.testing.expectEqual(1, counts.disjoint_site_pairs);
    try std.testing.expectEqual(1, counts.pairs_separated_by_interval);
}

test "loop-carried values include every normal helper return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $choose (param i32) (result i32)
        \\ (if (local.get 0) (then (return (i32.const 34))))
        \\ (i32.const 53))
        \\(func $run (export "run") (param $x i32) (local $a i32)
        \\ (loop
        \\  (drop (i32.load (local.get $a)))
        \\  (local.set $a (call $choose (local.get $x)))
        \\  (br_if 0 (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expectEqual(53, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
}

test "an enclosing guard bounds a parallel stride only if the update cannot wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const head =
        \\(module (memory 1)
        \\ (func (export "run") (local $i i32) (local $p i32)
        \\  (loop $next
        \\   (if (i32.lt_u (local.get $i)
    ;
    const tail =
        \\    (then
        \\     (drop (i32.load (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 8)))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 2)))
        \\     (br $next))))))
    ;
    const short = try checkedModule(arena.allocator(), head ++ "(i32.const 50))" ++ tail, &.{});
    try std.testing.expect(short.sites.items[0].independent);
    try std.testing.expect(short.sites.items[0].address_max <= 200);
    const wrap = try checkedModule(arena.allocator(), head ++ "(i32.const -1))" ++ tail, &.{});
    try std.testing.expect(wrap.sites.items[0].status == .unproven);
}

test "signed loop exits retain negative indices until excluded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "walk") (param $x i32) (local $i i32) (local $n i32)
        \\  (block $done (loop $next
        \\   (drop (i32.load (local.get $i)))
        \\   (local.set $n (i32.add (local.get $i) (local.get $x)))
        \\   (br_if $done (i32.ge_s (local.get $n) (i32.const 400)))
        \\   (drop (i32.load (local.get $n)))
        \\   (br_if $done (i32.gt_s (i32.const 0) (local.get $n)))
        \\   (local.set $i (local.get $n)) (br $next)))))
    , &.{});
    const s = r.sites.items;
    try std.testing.expect(s[0].independent and s[0].address_max <= 399);
    try std.testing.expect(s[1].status == .unproven);
}

test "loop exits narrow the continuing edge without reviving stale stack reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "walk") (param $x i32) (local $i i32) (local $child i32)
        \\  (block $done (loop $next
        \\   (drop (i32.load (local.get $i)))
        \\   (local.set $child (i32.shl (local.get $i) (i32.const 1)))
        \\   (br_if $done (i32.gt_u (local.get $child) (i32.const 3000)))
        \\   (local.set $child (i32.add (local.get $child) (i32.and (local.get $x) (i32.const 3))))
        \\   (br_if $done (i32.eqz (local.get $x)))
        \\   (local.set $i (local.get $child)) (br $next))))
        \\ (func (export "stale") (param $new i32) (local $i i32) (local $n i32)
        \\  (block $done (loop $next
        \\   (drop (i32.load (local.get $i)))
        \\   (local.get $n)
        \\   (local.set $n (local.get $new))
        \\   (i32.const 64) i32.gt_u br_if $done
        \\   (local.set $i (local.get $n)) (br $next))))
        \\ (func (export "join") (param $n i32) (local $i i32)
        \\  (loop $again
        \\   (drop (i32.load (local.get $i)))
        \\   (if (i32.lt_u (local.get $n) (i32.const 64)) (then nop))
        \\   (local.set $i (local.get $n)) (br $again))))
    , &.{});
    const s = r.sites.items;
    try std.testing.expect(s[0].independent);
    try std.testing.expect(s[0].address_max <= 3003);
    try std.testing.expect(s[1].status == .unproven);
    try std.testing.expect(s[2].status == .unproven);
}

test "page floors flow through acyclic calls and meet early returns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Longer than the general summary iteration budget.
    const chain = comptime blk: {
        var wrappers: []const u8 = "(func $wrap0 (call $need))";
        for (1..30) |i| wrappers = wrappers ++ std.fmt.comptimePrint("(func $wrap{d} (call $wrap{d}))", .{ i, i - 1 });
        break :blk wrappers;
    };
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 2)
        \\(global $b (mut i32) (i32.const 0))
        \\(global $a (mut i32) (i32.const 0))
        \\(func $need (if (i32.eqz (global.get $b)) (then unreachable)))
    ++ chain ++
        \\(func $forward (call $wrap29))
        \\(func $maybe (param $flag i32) (if (local.get $flag) (then return)) (call $need))
        \\(func $run (export "run") (param $flag i32) (param $n i32)
        \\ (if (local.get $n) (then
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (global.set $a (local.get $n)) (return)))
        \\ (global.set $b (i32.add (global.get $b) (global.get $a)))
        \\ (call $maybe (local.get $flag))
        \\ (if (local.get $flag) (then (drop (i32.load (i32.const 400)))))
        \\ (call $forward)
        \\ (drop (i32.load (i32.const 80)))))
    , &.{});
    try std.testing.expectEqual(.unproven, r.sites.items[0].status);
    try std.testing.expect(r.sites.items[1].independent);
}

test "compound and enclosing guards constrain each unchanged local on every loop edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "both") (param $x i32) (param $y i32) (local $i i32) (local $j i32)
        \\  (loop $again
        \\   (drop (i32.load (local.get $i)))
        \\   (drop (i32.load (local.get $j)))
        \\   (local.set $i (local.get $x)) (local.set $j (local.get $y))
        \\   (br_if $again (i32.and (i32.lt_u (local.get $i) (i32.const 65533)) (i32.le_u (local.get $j) (i32.const 65532))))
        \\   (if (i32.or (i32.ge_u (local.get $i) (i32.const 8)) (i32.gt_u (local.get $j) (i32.const 7)))
        \\    (then nop) (else (br $again)))))
        \\ (func (export "overwrite") (param $x i32) (local $i i32)
        \\  (loop $again
        \\   (drop (i32.load (local.get $i)))
        \\   (br_if $again (i32.and (i32.lt_u (local.get $i) (i32.const 8)) (local.tee $i (local.get $x))))))
        \\ (func (export "either") (param $x i32) (param $flag i32) (local $i i32)
        \\  (loop $again
        \\   (drop (i32.load (local.get $i)))
        \\   (local.set $i (local.get $x))
        \\   (br_if $again (i32.or (i32.lt_u (local.get $i) (i32.const 8)) (local.get $flag))))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items[0..2]) |site| {
        try std.testing.expect(site.independent);
        try std.testing.expectEqual(65532, site.address_max);
    }
    for (r.sites.items[2..]) |site| try std.testing.expect(site.status == .unproven);
}

test "address residues instantiate affine helpers at each call including wrapping strides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $at (param i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.mul (local.get 1) (i32.const -16))))
        \\ (func (export "run") (param i32 i32)
        \\   (drop (i32.load (call $at (i32.const 2) (local.get 0))))
        \\   (drop (i32.load (call $at (i32.const 9) (local.get 0))))
        \\   (drop (i32.load (call $at (local.get 1) (local.get 0)))) ))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual([2]u32{ 0x00040004, 0x00040004 }, sites[0].address_residues.?);
    try std.testing.expectEqual([2]u32{ 0x02000200, 0x02000200 }, sites[1].address_residues.?);
    try std.testing.expect(sites[2].address_residues == null);
}

test "each call binds its own view and loop trip count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$left", "$base", 16, "i32", 2);
        \\wat.relative(subject, "$right", "$base", 64, "i32", 16);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param $offset i32) (param $n i32) (local $p i32) (local $i i32)
        \\  (local.set $p (call $ptr (local.get $offset)))
        \\  (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
        \\ (func (export "run")
        \\  (global.set $base (i32.const 128))
        \\  (call $reserve (call $ptr (i32.const 128)))
        \\  (call $read (global.get $left) (i32.const 2))
        \\  (call $read (global.get $right) (i32.const 16))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(2, r.sites.items[0].relative_extents.len);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "loop travel follows the static object supplied at each call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$left", "0", 16, "i32", 2);
        \\wat.array(subject, "$right", "0", 64, "i32", 16);
    , checkedAllocatorModule ++
        \\ (func $read (param $offset i32) (param $n i32) (local $p i32) (local $i i32)
        \\  (local.set $p (local.get $offset))
        \\  (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
        \\ (func (export "run")
        \\  (call $read (global.get $left) (i32.const 2))
        \\  (call $read (global.get $right) (i32.const 16))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(2, r.sites.items[0].static_alternatives.len);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "branch truth propagates through nested comparisons and loop exits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $flag (mut i32) (i32.const -1))
        \\ (func (export "run") (param i32)
        \\   (block $done (loop $again
        \\     (br_if $done (i32.ge_u (global.get $flag) (i32.const 4)))
        \\     (drop (i32.load (i32.const 8)))
        \\     (br_if $again (local.get 0))))
        \\   (if (i32.eqz (global.get $flag))
        \\     (then (drop (i32.load (i32.const 12))))
        \\     (else (drop (i32.load (i32.const 16)))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(site.address_min != 16, site.control_excluded);
}

test "conditional output counts stay below the scan limit only on guarded loop edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "1", "2" }, 0..) |step, index| {
        const body = try std.mem.concat(arena.allocator(), u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $item (param i32) (result i32)
            \\   (i32.add (global.get $base) (i32.add (global.get $v) (i32.shl (local.get 0) (i32.const 2)))))
            \\ (func (export "run") (param $mask i32) (local $i i32) (local $kept i32)
            \\   (global.set $base (i32.const 32))
            \\   (call $check (global.get $base) (i32.const 128))
            \\   (block $done (loop $next
            \\     (br_if $done (i32.ge_u (local.get $i) (i32.const 13)))
            \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
            \\     (br_if $next (i32.and (local.get $i) (local.get $mask)))
            \\     (drop (i32.load (call $item (local.get $kept))))
            \\     (local.set $kept (i32.add (local.get $kept) (i32.const
            ,
            " ",
            step,
            \\     )))
            \\     (br $next)))
            \\   (drop (i32.load (call $item (local.get $kept))))))
        });
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$v", "$base", 16, "i32", 13);
        , body);
        try std.testing.expectEqual(index == 0, r.sites.items[0].relative_extents.len == 1);
        try std.testing.expectEqual(0, r.sites.items[1].relative_extents.len);
    }
}

test "an inclusive subscript can spend fixed headroom but not an extra stride" {
    const body = flexModule ++
        \\ (func $read (param $p i32)
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p))))
        \\ (func $use (param $n i32) (param $i i32)
        \\   (if (i32.gt_u (local.get $i) (local.get $n)) (then return))
        \\   (call $read (i32.add (global.get $base) (i32.shl (local.get $i) (i32.const 2)))))
        \\ (func (export "run") (param $n i32) (param $i i32)
        \\   (if (i32.gt_u (local.get $n) (i32.const 1024)) (then unreachable))
        \\   (call $resize (i32.shl (local.get $n) (i32.const 2)))
        \\   (call $use (local.get $n) (local.get $i))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "gt_u", .to = "gt_u", .valid = true },
        .{ .from = "(i32.shl (local.get $i)", .to = "(i32.shl (local.get $n)", .valid = true },
        .{ .from = "(i32.gt_u (local.get $i)", .to = "(i32.lt_u (local.get $i)" },
        .{ .from = "(i32.gt_u (local.get $i)", .to = "(i32.gt_s (local.get $i)" },
        // The guard also bounds i * 4, even if the reservation was
        // made before that guard. Here i itself is the matched count.
        .{ .from = "(call $resize (i32.shl (local.get $n)", .to = "(call $resize (i32.shl (local.get $i)", .valid = true },
        .{ .from = "(call $resize (i32.shl (local.get $n) (i32.const 2)", .to = "(call $resize (i32.shl (local.get $n) (i32.const 1)" },
    }) |case| {
        errdefer std.debug.print("replacement: {s}\n", .{case.to});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
        try std.testing.expectEqual(0, r.sites.items[1].flex_extents.len);
    }
}

test "a rounded quotient reduces only its own dividend across loop updates" {
    for ([_][]const u8{
        "(local.get $x) (i32.sub (local.get $d) (i32.const 1))",
        "(local.get $x) (local.get $d)",
        "(local.get $d) (i32.sub (local.get $d) (i32.const 1))",
    }, 0..) |sum, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $step (param $x i32) (param $d i32) (result i32)
            \\  (i32.div_u (i32.add
            ,
            " ",
            sum,
            ") (local.get $d)))",
            \\ (func (export "run") (param $v i32) (param $d i32) (local $n i32) (local $k i32)
            \\  (local.set $n (i32.and (local.get $v) (i32.const 127)))
            \\  (loop $more
            \\   (local.set $k (call $step (local.get $n) (local.get $d)))
            \\   (if (i32.eqz (local.get $d)) (then return))
            \\   (local.set $n (i32.sub (local.get $n) (local.get $k)))
            \\   (drop (i32.load8_u (local.get $n)))
            \\   (br_if $more (local.get $n)))))
        });
        const r = try checkedModule(a, body, &.{});
        try std.testing.expectEqual(i == 0, r.sites.items[0].address_max <= 127);
    }
}

test "object demand checks loop carried redefinitions before closing a cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func (export "run") (param i32)
        \\  (global.set $slot (call $take (i32.const 8)))
        \\  (loop $l
        \\   (drop (i32.load (global.get $slot)))
        \\   (global.set $slot (i32.const 0))
        \\   (br_if $l (local.get 0)))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "one computed value keeps its unsigned cut across a loop and a reversed comparison" {
    for ([_]bool{ false, true }) |recompute| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param $x i32) (param $y i32) (local $flag i32) (local $v i32)
            \\   (local.set $flag (i32.xor (local.get $x) (local.get $y)))
            \\   (if (i32.ge_u (i32.const 42) (local.get $flag)) (then (local.set $v (i32.const 16))))
            ,
            if (recompute) "(local.set $flag (i32.add (local.get $flag) (i32.const 1)))" else "",
            \\   (loop $again
            \\     (if (i32.ge_u (local.get $flag) (i32.const 43)) (then
            \\       (drop (i32.load (i32.add (global.get $items) (local.get $v))))))
            \\     (br_if $again (local.tee $x (i32.shr_u (local.get $x) (i32.const 1)))))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 256, \"i32\", 4);", module);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(!recompute, r.sites.items[0].live_allocation);
        try std.testing.expectEqual(@as(u32, if (recompute) 272 else 256), r.sites.items[0].address_max);
    }
}

test "a single loop instruction can produce different predicates on successive trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 256, \"i32\", 4);",
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (local $flag i32) (local $v i32)
        \\   (loop $again
        \\     (local.set $flag (i32.and (local.get $x) (i32.const 1)))
        \\     (if (local.get $flag) (then (local.set $v (i32.const 16))))
        \\     (if (i32.eqz (local.get $flag)) (then
        \\       (drop (i32.load (i32.add (global.get $items) (local.get $v))))))
        \\     (br_if $again (local.tee $x (i32.shr_u (local.get $x) (i32.const 1)))))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expectEqual(@as(u32, 272), r.sites.items[0].address_max);
}

test "runtime strides require a nonwrapping initial extent and the same step on every edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(if (i32.gt_u (local.get $s) (i32.const 128)) (then return))",
        "(if (i32.gt_u (local.get $n) (i32.div_u (i32.const -1) (local.get $s))) (then return))",
        "",
        "(if (i32.gt_u (local.get $s) (i32.const 128)) (then return))",
        "(if (i32.gt_u (local.get $s) (i32.const 128)) (then return))",
    }, 0..) |guard, i| {
        const change = if (i == 3) "(local.set $s (i32.add (local.get $s) (i32.const 1)))" else "";
        const other = if (i == 4) "(local.get $other)" else "(local.get $s)";
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 64)
            \\ (func (export "run") (param $p i32) (param $n i32) (param $s i32) (param $other i32)
            \\  (if (i32.eqz (local.get $n)) (then return))
            \\  (if (i32.gt_u (local.get $n) (i32.const 256)) (then return))
        ++ guard ++
            \\  (memory.fill (local.get $p) (i32.const 0) (i32.mul (local.get $s) (local.get $n)))
            \\  (loop $rows
            \\   (memory.fill (local.get $p) (i32.const 0) (local.get $s))
            \\   (if (local.get $other) (then
            \\    (local.set $p (i32.add (local.get $p)
        ++ other ++ "))" ++ change ++
            \\    (br_if $rows (local.tee $n (i32.sub (local.get $n) (i32.const 1))))
            \\    return))
            \\   (local.set $p (i32.add (local.get $s) (local.get $p)))
            \\   (br_if $rows (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
        , &.{});
        const site = r.sites.items[1];
        try std.testing.expectEqual(i >= 2, site.status == .unproven);
        try std.testing.expect(!site.independent and !site.live_allocation);
    }
}

test "the full groups of an unrolled loop do not imply space for the remainder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // At most three groups of twelve bytes, plus two bytes of padding.
    inline for (.{ "38", "37" }, 0..) |length, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 32)
            \\ (func (export "walk") (param $p i32) (param $n i32)
            \\  (local.set $n (i32.and (local.get $n) (i32.const 15)))
        ++ " (memory.fill (local.get $p) (i32.const 0) (i32.const " ++ length ++ "))" ++
            \\  (block $tail (loop $batch
            \\   (br_if $tail (i32.lt_u (local.get $n) (i32.const 4)))
            \\   (drop (i32.load offset=10 (local.get $p)))
            \\   (local.set $p (i32.add (local.get $p) (i32.const 12)))
            \\   (local.set $n (i32.sub (local.get $n) (i32.const 4)))
            \\   (br $batch)))
            \\  (if (local.get $n) (then (drop (i32.load16_u offset=2 (local.get $p)))))))
        , &.{});
        try std.testing.expectEqual(3, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[1].status == .unproven);
        try std.testing.expectEqual(.unproven, r.sites.items[2].status);
    }
}
