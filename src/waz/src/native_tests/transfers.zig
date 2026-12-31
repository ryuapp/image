const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a backward transfer can start from the folded end but cannot cross either boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$buf", "$m", 64, "i8", 96);
        \\wat.view(subject, "$left", "$buf", 16, "i8", 32);
    ,
        \\(module (memory $m 1)
        \\ (func (export "run") (param $n i32) (local $end i32)
        \\  (local.set $end (i32.add (global.get $left) (i32.const 32)))
        \\  (if (i32.gt_u (local.get $n) (i32.const 32)) (then return))
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $n))
        \\  (drop (i32.load8_u (local.get $end)))
        \\  (drop (i32.load8_u (i32.sub (local.get $end) (i32.const 33))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "only the consumed length cancels a retreat from alternative endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 32);
        \\wat.array(subject, "$b", "0", 1024, "i8", 32);
    ,
        \\(module (memory 1)
        \\ (func (export "fill") (param $n i32) (param $m i32) (param $pick i32) (local $end i32)
        \\  (local.set $end (i32.add (select (global.get $a) (global.get $b) (local.get $pick)) (i32.const 32)))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 31)))
        \\  (local.set $m (i32.and (local.get $m) (i32.const 31)))
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $n))
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $m))
        \\  (local.set $n (i32.add (local.get $n) (i32.const 2)))
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $n))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expectEqual(2, sites[0].static_alternatives.len);
    try std.testing.expectEqual(31, sites[0].width_max);
    try std.testing.expect(!sites[1].live_allocation);
    try std.testing.expect(!sites[2].live_allocation);
}

test "a checked transfer sum is relative to every alternative base" {
    for ([_]S{ "80", "79" }, 0..) |size, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const layout = try std.mem.concat(a, u8, &.{
            "wat.array(subject, \"$a\", \"0\", 256, \"i8\", ",
            size,
            ");",
            "wat.array(subject, \"$b\", \"0\", 1024, \"i8\", 80);",
        });
        const r = try checkedStorage(a, layout,
            \\(module (memory 1)
            \\ (func (export "fill") (param $i i32) (param $n i32) (param $m i32) (param $pick i32) (local $p i32)
            \\  (local.set $p (select (global.get $a) (global.get $b) (local.get $pick)))
            \\  (local.set $i (i32.and (local.get $i) (i32.const 63)))
            \\  (local.set $n (i32.and (local.get $n) (i32.const 63)))
            \\  (local.set $m (i32.and (local.get $m) (i32.const 63)))
            \\  (if (i32.gt_u (i32.add (local.get $n) (local.get $i)) (i32.const 80)) (then unreachable))
            \\  (memory.fill (i32.add (local.get $p) (local.get $i)) (i32.const 0) (local.get $n))
            \\  (memory.fill (i32.add (local.get $p) (local.get $i)) (i32.const 0) (local.get $m))))
        );
        const sites = r.sites.items;
        try std.testing.expectEqual(2, sites.len);
        try std.testing.expectEqual(i == 0, sites[0].live_allocation);
        if (i == 0) try std.testing.expectEqual(2, sites[0].static_alternatives.len);
        try std.testing.expect(!sites[1].live_allocation);
    }
}

test "interval holes account for the entire copy width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "copy") (param i32)
        \\   (memory.copy (select (i32.const 64) (i32.const 1024) (local.get 0)) (i32.const 128) (i32.const 64))
        \\   (memory.copy (select (i32.const 64) (i32.const 1024) (local.get 0)) (i32.const 128) (i32.const 65))))
    , &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(1, counts.copies_separated_by_interval);
    try std.testing.expectEqual(1, counts.disjoint_copies);
}

test "guarded transfer totals preserve both operands without modular carry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 192, "i8", 80);
    ,
        \\(module (memory 1)
        \\ (func (export "fill") (param $i i32) (param $n i32) (param $other i32)
        \\   (local.set $i (i32.and (local.get $i) (i32.const 63)))
        \\   (local.set $n (i32.and (local.get $n) (i32.const 63)))
        \\   (local.set $other (i32.and (local.get $other) (i32.const 63)))
        \\   (if (i32.gt_u (i32.add (local.get $n) (local.get $i)) (i32.const 80)) (then unreachable))
        \\   (memory.fill (i32.add (global.get $a) (local.get $i)) (i32.const 0) (local.get $n))
        \\   (memory.fill (i32.add (global.get $a) (local.get $i)) (i32.const 0) (local.get $other)))
        \\ (func (export "wrap") (param i32 i32)
        \\   (if (i32.gt_u (i32.add (local.get 0) (local.get 1)) (i32.const 80)) (then unreachable))
        \\   (memory.fill (i32.add (global.get $a) (local.get 0)) (i32.const 0) (local.get 1))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(272, sites[0].endMax());
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(!sites[1].live_allocation);
    try std.testing.expect(!sites[2].live_allocation);
}

test "transfer bounds follow the same selection across a guard" {
    for ([_][]const u8{
        "(i32.eq (local.get 0) (i32.const 17))",
        "(i32.eq (local.get 1) (i32.const 17))",
        "(i32.eq (local.get 0) (i32.const 18))",
        "(i32.ne (local.get 0) (i32.const 17))",
    }, 0..) |predicate, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $length (mut i32) (i32.const 0))
            \\ (func $change (global.set $length (i32.const 30)))
            \\ (func (export "fill") (param i32 i32 i32)
            \\   (global.set $length (local.get 2))
            \\   (if (i32.gt_u (global.get $length)
            \\     (select (i32.const 30) (i32.const 12) (i32.eq (local.get 0) (i32.const 17)))) (then unreachable))
            \\   (memory.fill (select (global.get $long) (global.get $short)
            ,
            predicate,
            \\   ) (i32.const 1) (global.get $length))
            \\   (call $change)
            \\   (memory.fill (select (global.get $long) (global.get $short) (i32.eq (local.get 0) (i32.const 17)))
            \\     (i32.const 1) (global.get $length))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$long", "0", 128, "i8", 30);
            \\wat.array(subject, "$short", "0", 256, "i8", 12);
        , body);
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
    }
}

test "bulk ranges track three private terms across uninterrupted transfers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wat =
        \\(module (memory 1 4)
        \\ (global $pos (mut i32) (i32.const 0))
        \\ (global $n (mut i32) (i32.const 0))
        \\ (global $extra (mut i32) (i32.const 0))
        \\ (func $grow (param $pages i32)
        \\  (if (i32.lt_u (memory.size) (local.get $pages))
        \\   (then (if (i32.eq (memory.grow (i32.sub (local.get $pages) (memory.size))) (i32.const -1))
        \\    (then unreachable)))))
        \\ (func (export "set") (param $new i32)
        \\  (if (i32.gt_u (local.get $new) (i32.const 99000)) (then unreachable))
        \\  (if (i32.lt_u (local.get $new) (global.get $n)) (then unreachable))
        \\  (if (i32.gt_u (i32.add (global.get $pos) (local.get $new)) (i32.const 99000))
        \\   (then (global.set $pos (i32.const 0))))
        \\  (call $grow (i32.add (i32.const 1) (i32.gt_u (i32.add (global.get $pos) (local.get $new)) (i32.const 65520))))
        \\  (global.set $extra (i32.sub (local.get $new) (global.get $n))))
        \\ (func (export "move") (param $a i32)
        \\  (if (i32.gt_u (local.get $a) (global.get $extra)) (then unreachable))
        \\  (global.set $extra (i32.const 0))
        \\  (global.set $n (i32.add (global.get $n) (local.get $a))))
        \\ (func (export "use")
        \\  (memory.fill (i32.add (global.get $pos) (i32.const 16)) (i32.const 0) (global.get $n))
        \\  (memory.fill (i32.add (global.get $pos) (i32.const 17)) (i32.const 0) (global.get $n))
        \\  (memory.fill (global.get $n) (i32.const 0) (global.get $n)))
        \\ (func (export "bounded") (param $len i32)
        \\  (if (i32.gt_u (local.get $len) (global.get $n)) (then unreachable))
        \\  (memory.fill (i32.add (global.get $pos) (i32.const 16)) (i32.const 0) (local.get $len)))
        \\ (func (export "stale") (local $saved i32)
        \\  (local.set $saved (global.get $n))
        \\  (global.set $n (i32.const 0))
        \\  (call $observe)
        \\  (memory.fill (i32.add (global.get $pos) (i32.const 16)) (i32.const 0) (local.get $saved)))
        \\ (func $observe)
        \\ (func (export "advance") (param $a i32)
        \\  (if (i32.gt_u (local.get $a) (global.get $n)) (then unreachable))
        \\  (global.set $pos (i32.and (i32.add (global.get $pos) (local.get $a)) (i32.const 65535)))
    ;
    const finish =
        \\  (global.set $n (i32.sub (global.get $n) (local.get $a)))))
    ;
    const good = try checkedModule(arena.allocator(), wat ++ finish, &.{});
    try std.testing.expect(good.sites.items[0].independent);
    try std.testing.expectEqual(99016, good.sites.items[0].endMax());
    try std.testing.expect(good.sites.items[1].status == .unproven);
    try std.testing.expectEqual(99017, good.sites.items[1].endMax());
    try std.testing.expect(good.sites.items[2].status == .unproven);
    try std.testing.expect(good.sites.items[2].endMax() > 99000);
    try std.testing.expect(good.sites.items[3].independent);
    try std.testing.expectEqual(99016, good.sites.items[3].endMax());
    try std.testing.expect(good.sites.items[4].status == .unproven);
    try std.testing.expect(good.sites.items[4].endMax() > 99016);
    const interrupted = try checkedModule(arena.allocator(), wat ++ "(call $observe)" ++ finish, &.{});
    try std.testing.expect(interrupted.sites.items[0].status == .unproven);
    try std.testing.expect(interrupted.sites.items[0].endMax() > 99016);
    const trapping = try checkedModule(arena.allocator(), wat ++ "(drop (i32.div_u (i32.const 1) (local.get $a)))" ++ finish, &.{});
    try std.testing.expect(trapping.sites.items[0].status == .unproven);
    try std.testing.expect(trapping.sites.items[0].endMax() > 99016);
}

test "address residues transfer cell contents but do not establish physical bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $save (param i32)
        \\  (i32.store (i32.add (local.get 0) (i32.const 8)) (i32.const 24)))
        \\ (func (export "run") (param i32)
        \\  (call $save (local.get 0))
        \\  (drop (i32.load (i32.load offset=8 (local.get 0))))
        \\  (i32.store (local.get 0) (i32.const 48))
        \\  (i32.store (i32.sub (local.get 0) (i32.const 2)) (i32.const 1))
        \\  (drop (i32.load (i32.load (local.get 0))))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].independent);
    try std.testing.expectEqual(24, r.sites.items[1].address_max);
    try std.testing.expect(r.sites.items[1].independent);
    try std.testing.expect(!r.sites.items[5].independent);
}

test "physical spans transfer through monotone addresses but not wrapping sums" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\ (func (export "run") (param i32 i32 i32 i32 i32)
        \\  (drop (i32.load offset=8 (i32.or (local.get 0) (local.get 4))))
        \\  (drop (i32.load offset=8 (local.get 0)))
        \\  (drop (i32.load offset=16 (i32.sub (local.get 1) (i32.const 8))))
        \\  (drop (i32.load offset=8 (local.get 1)))
        \\  (local.set 2 (i32.and (local.get 2) (i32.const 131071)))
        \\  (drop (i32.load (i32.add (local.get 2) (i32.and (local.get 4) (i32.const 31)))))
        \\  (drop (i32.load (local.get 2)))
        \\  (drop (i32.load (i32.add (local.get 3) (local.get 4))))
        \\  (drop (i32.load (local.get 3)))))
    , &.{});
    for ([_]usize{ 1, 3, 5 }) |i| {
        try std.testing.expect(r.sites.items[i].status == .dominated);
        try std.testing.expect(!r.sites.items[i].independent);
    }
    try std.testing.expect(r.sites.items[7].status == .unproven);
}

test "values saved across nested retries retain every input to the copy cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i32", 6);
        \\wat.array(subject, "$b", "0", 512, "i32", 26);
    , checkedAllocatorModule ++
        \\ (func $walk (param $a i32) (param $n i32) (param $take i32) (param $retry i32)
        \\   (local $i i32) (local $first i32) (local $last i32) (local $other i32)
        \\   (loop $again
        \\     (local.set $i (i32.const 0))
        \\     (loop $loop
        \\       (if (i32.eq (local.get $i) (local.get $take)) (then
        \\         (local.set $first (local.get $i))
        \\         (local.set $other (i32.add (local.get $i) (i32.const 1)))))
        \\       (local.set $last (select (local.get $i) (local.get $last) (local.get $take)))
        \\       (br_if $loop (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        \\     (br_if $again (local.tee $retry (i32.sub (local.get $retry) (i32.const 1)))))
        \\   (drop (i32.load (i32.add (local.get $a) (i32.shl (local.get $first) (i32.const 2)))))
        \\   (drop (i32.load (i32.add (local.get $a) (i32.shl (local.get $last) (i32.const 2)))))
        \\   (drop (i32.load (i32.add (local.get $a) (i32.shl (local.get $other) (i32.const 2))))))
        \\ (func (export "run") (param i32)
        \\   (call $walk (global.get $a) (i32.const 6) (local.get 0) (i32.const 2))
        \\   (call $walk (global.get $b) (i32.const 26) (local.get 0) (i32.const 3))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    for (sites[0..2]) |site| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(2, site.static_alternatives.len);
    }
    try std.testing.expect(!sites[2].live_allocation);
}

test "bulk operands charge their own maximum byte demand to a checked walk" {
    const body = flexModule ++
        \\ (func $walk (param $p i32) (param $bytes i32) (param $n i32)
        \\   (local $end i32) (local $next i32)
        \\   (local.set $end (call $extend (local.get $p) (local.get $bytes)))
        \\   (loop $again
        \\     (local.set $next (i32.add (local.get $p) (i32.const 12)))
        \\     (if (i32.gt_u (local.get $next) (local.get $end)) (then unreachable))
        \\     (memory.fill (i32.add (local.get $p) (i32.const 8)) (i32.const 0) (i32.and (local.get $n) (i32.const 3)))
        \\     (memory.fill (i32.add (local.get $p) (i32.const 8)) (i32.const 0) (i32.and (local.get $n) (i32.const 7)))
        \\     (memory.copy (i32.add (local.get $p) (i32.const 8)) (i32.add (local.get $p) (i32.const 9)) (i32.const 4))
        \\     (memory.copy (i32.add (local.get $p) (i32.const 9)) (i32.add (local.get $p) (i32.const 8)) (i32.const 4))
        \\     (local.set $p (local.get $next))
        \\     (br_if $again (i32.lt_u (local.get $p) (local.get $end)))))
        \\ (func (export "run") (param i32 i32)
        \\   (call $walk (i32.add (global.get $base) (i32.const 64)) (local.get 0) (local.get 1))))
    ;
    for ([_]bool{ false, true }) |replaced| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = if (replaced) try std.mem.replaceOwned(u8, a, body, "(local.set $next", "(call $resize (local.get $n)) (local.set $next") else body;
        const r = try checkedStorage(a, flexLayout, source);
        const fits = [_]bool{ true, false, true, false, false, true };
        try std.testing.expectEqual(fits.len, r.sites.items.len);
        for (r.sites.items, fits) |site, fit|
            try std.testing.expectEqual(!replaced and fit, site.flex_extents.len != 0);
    }
}

test "a transfer displacement can use only a preceding check of that same argument" {
    const body = flexModule ++
        \\ (func $bound (param i32)
        \\   (if (i32.gt_u (local.get 0) (i32.const 1024)) (then unreachable)))
        \\ (func (export "run") (param i32 i32)
        \\   (nop)
        \\   (call $resize (i32.add (local.get 0) (i32.const 128)))
        \\   (memory.fill (i32.add (global.get $base) (local.get 0)) (i32.const 0) (i32.const 128))
        \\   (call $bound (local.get 0))))
    ;
    for ([_]S{ "(call $bound (local.get 0))", "(call $bound (local.get 1))", "" }, 0..) |check, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.replaceOwned(u8, a, body, "(nop)", check);
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].flex_extents.len != 0);
    }
}

test "live transfer extents compare a residual size without relying on modular wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $first (mut i32) (i32.const 0))
        \\ (func $triple (param i32 i32 i32) (result i32 i32 i32)
        \\   (local.get 0) (local.get 1) (local.get 2))
        \\ (func (export "run") (param $n i32) (param $m i32) (param $raw i32)
        \\   (local $p i32) (local $q i32)
        \\   (global.set $first (i32.and (local.get $n) (i32.const 255)))
        \\   (local.set $m (i32.and (local.get $m) (i32.const 511)))
        \\   (local.set $p (call $take (i32.add (global.get $first) (local.get $m))))
        \\   (memory.fill (call $triple (local.get $p) (i32.const 0) (global.get $first)))
        \\   (memory.fill (i32.add (local.get $p) (global.get $first)) (i32.const 0) (local.get $m))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $m))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\   (global.set $first (i32.const 128))
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $first))
        \\   (local.set $q (call $take (i32.add (local.get $m) (local.get $raw))))
        \\   (memory.fill (local.get $q) (i32.const 0) (local.get $m))
        \\   (call $reset)
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $m))))
    , &.{});
    const expected = [_]bool{ true, true, true, false, false, false, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected, 0..) |site, ok, i| {
        errdefer std.debug.print("transfer {d}\n", .{i});
        try std.testing.expectEqual(ok, site.birth != null);
    }
}

test "bulk demands use the actual argument permutation and keep the forwarding call in the epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $args (param i32 i32 i32) (result i32 i32 i32)
        \\   (call $check (local.get 1) (local.get 0))
        \\   (local.get 1) (local.get 2) (local.get 0))
        \\ (func $discard (param i32 i32) (result i32 i32 i32)
        \\   (call $reset) (call $check (local.get 0) (local.get 1))
        \\   (local.get 0) (i32.const 0) (local.get 1))
        \\ (func $run (export "run") (param $n i32) (param $m i32) (local $x i32)
        \\   (local.set $x (call $take (local.get $n)))
        \\   (memory.fill (call $args (local.get $n) (local.get $x) (i32.const 42)))
        \\   (memory.fill (call $args (local.get $m) (local.get $x) (i32.const 42)))
        \\   (memory.fill (call $discard (local.get $x) (local.get $n)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expect(site.status != .unproven);
        try std.testing.expectEqual(i == 0, site.birth != null);
    }
}

test "choice of returned object keeps the tested transfer length across a tuple" {
    const layout =
        \\wat.array(subject, "$a", "0", 48, "i8", 3);
        \\wat.array(subject, "$b", "0", 80, "i8", 12);
    ;
    const module =
        \\(module (memory 1)
        \\ (func $pick (param $kind i32) (param $len i32) (result i32)
        \\   (if (local.get $kind) (then
        \\     (return (select (global.get $a) (i32.const 0) (i32.eq (local.get $len) (i32.const 3))))))
        \\   (select (global.get $b) (i32.const -1)
        \\     (i32.and (i32.eqz (local.get $kind)) (i32.le_u (local.get $len) (i32.const 12)))))
        \\ (func $pass (param i32 i32) (result i32 i32 i32)
        \\   (local.get 1) (i32.const 7) (local.get 0))
        \\ (func (export "run") (param $kind i32) (param $n i32) (param $m i32) (local $p i32)
        \\   (local.set $p (call $pick (local.get $kind) (local.get $n)))
        \\   (if (i32.gt_s (local.get $p) (i32.const 0)) (then
        \\     (memory.fill (call $pass (local.get $n) (local.get $p)))
        \\     (memory.fill (call $pass (local.get $m) (local.get $p)))
        \\     (memory.fill (local.get $p) (i32.const 0) (i32.add (local.get $n) (i32.const 1)))))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), layout, module);
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, sites[0].static_alternatives);
    try std.testing.expectEqual(12, sites[0].width_max);
    try std.testing.expectEqual(92, sites[0].endMax());
    for (sites[1..]) |site| try std.testing.expect(!site.live_allocation);
}

test "a length checked for a returned source also bounds the copy destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$slot", "0", 60, "i8", 5);
    ,
        \\(module (memory 1)
        \\ (func $pick (param i32) (result i32)
        \\   (select (i32.const 0) (global.get $slot) (i32.lt_u (i32.const 5) (local.get 0))))
        \\ (func (export "run") (param i32) (local $p i32)
        \\   (if (local.tee $p (call $pick (local.get 0))) (then
        \\     (memory.copy (i32.const 512) (local.get $p) (local.get 0))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(5, site.width_max);
    try std.testing.expectEqual(@as(?u32, 0), r.sites.items[1].static_extent);
}

test "a rejected return value must be excluded at the transfer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$slot", "0", 60, "i8", 5);
    ,
        \\(module (memory 1)
        \\ (func $pick (param i32) (result i32)
        \\   (select (i32.const 24) (global.get $slot) (i32.lt_u (i32.const 5) (local.get 0))))
        \\ (func (export "run") (param i32)
        \\   (memory.fill (call $pick (local.get 0)) (i32.const 0) (local.get 0))))
    );
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "tuple object results and dynamic bulk lengths stay correlated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $pair (result i32 i32) (call $take (i32.const 1)) (call $take (i32.const 12)))
        \\ (func $write (param $p i32) (param $len i32)
        \\    (memory.fill (local.get $p) (i32.const 0) (local.get $len))
        \\    (memory.fill (i32.add (local.get $p) (i32.const 1)) (i32.const 0) (local.get $len)))
        \\ (func (export "run") (param i32) (local $a i32) (local $b i32)
        \\    (call $pair) (local.set $b) (local.set $a)
        \\    (drop (i32.load (local.get $a)))
        \\    (drop (i32.load offset=8 (local.get $b)))
        \\    (drop (i32.load offset=9 (local.get $b)))
        \\    (call $write (call $take (local.get 0)) (local.get 0))))
    , &.{});
    var seen: usize = 0;
    for (r.sites.items) |site| if (site.live_allocation) {
        seen += 1;
        try std.testing.expect(site.offset == 8 or (site.write and !site.provenance.derived));
    };
    try std.testing.expectEqual(2, seen);
}

test "both operands of a copy use the guarded length until a clobber" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $dst 1) (memory $src 1)
        \\ (global $len (mut i32) (i32.const 0))
        \\ (func $change (param i32) (global.set $len (i32.and (local.get 0) (i32.const 255))))
        \\ (func (export "run") (param i32)
        \\   (call $change (local.get 0))
        \\   (if (i32.gt_u (global.get $len) (i32.const 18)) (then (return)))
        \\   (memory.copy $dst $src (i32.const 24) (i32.const 80) (global.get $len))
        \\   (call $change (i32.const 192))
        \\   (memory.copy $src $dst (i32.const 80) (i32.const 24) (global.get $len))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items[0..2]) |site| try std.testing.expectEqual(18, site.width_max);
    for (r.sites.items[2..]) |site| try std.testing.expect(site.width_max >= 192);
}

test "copy distances retain a shared dynamic length through alignment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $p i32) (param $n i32) (local $q i32)
        \\  (local.set $p (i32.and (local.get $p) (i32.const 8191)))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 255)))
        \\  (local.set $q (i32.add (local.get $p)
        \\   (i32.and (i32.add (local.get $n) (i32.const 15)) (i32.const -16))))
        \\  (memory.copy (local.get $p) (local.get $q) (local.get $n))
        \\  (memory.copy (local.get $q) (local.get $p) (local.get $n))
        \\  (memory.copy (local.get $q) (local.get $p) (i32.add (local.get $n) (i32.const 1)))))
    , &.{});
    try std.testing.expectEqual(.affine, r.sites.items[0].copy_separation.?);
    try std.testing.expectEqual(.affine, r.sites.items[2].copy_separation.?);
    try std.testing.expectEqual(.unknown, r.sites.items[4].copy_separation.?);
}

test "guarded bulk lengths strengthen pages only for the same completed operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 3)
        \\ (func (export "run") (param $p i32) (param $n i32) (param $new i32)
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (if (i32.gt_u (local.get $n) (i32.const 65536)) (then
        \\    (drop (i32.load (i32.const 131068)))))
        \\  (local.set $n (local.get $new))
        \\  (if (i32.gt_u (local.get $n) (i32.const 131072)) (then
        \\    (drop (i32.load (i32.const 196604)))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].status == .unproven);
    try std.testing.expectEqual(2, r.sites.items[1].known_pages);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "affine copy uses independent addresses and the unsigned byte count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 2) (memory 0 2)
        \\ (func $step (param i32) (result i32)
        \\   (i32.add (i32.mul (local.get 0) (i32.const 7)) (i32.const 65532)))
        \\ (func (export "copy") (param $i i32) (param $count i32) (local $p i32)
        \\   (local.set $p (i32.sub (call $step (local.get $i)) (i32.mul (i32.const 7) (local.get $i))))
        \\   (memory.copy 0 1 (local.get $p) (local.get $p) (i32.const 4)))
        \\ (func (export "variable") (param $i i32) (param $count i32)
        \\   (memory.copy 0 0
        \\     (i32.sub (call $step (local.get $i)) (i32.mul (i32.const 7) (local.get $i)))
        \\     (i32.const 0) (local.get $count))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i == 0, site.independent);
        if (i != 0) try std.testing.expectEqual(.unproven, site.status);
    }
}

test "transfer endpoint equations bind both operands and either side of equality" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$buffer", "0", 512, "i8", 64);
    ,
        \\(module (memory 1)
        \\ (func (export "tail") (param $p i32) (param $n i32)
        \\  (local.set $p (i32.add (global.get $buffer) (i32.and (local.get $p) (i32.const 63))))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 63)))
        \\  (if (i32.ne (local.get $p) (i32.sub (i32.const 576) (local.get $n))) (then return))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n)))
        \\ (func (export "reversed") (param $p i32) (param $n i32)
        \\  (local.set $p (i32.and (local.get $p) (i32.const 63)))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 63)))
        \\  (if (i32.eq (i32.sub (i32.const 64) (local.get $p)) (local.get $n)) (then
        \\   (memory.copy (i32.const 1024) (i32.add (global.get $buffer) (local.get $p)) (local.get $n)))))
        \\ (func (export "changed") (param $p i32) (param $n i32)
        \\  (local.set $p (i32.add (global.get $buffer) (i32.and (local.get $p) (i32.const 63))))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 63)))
        \\  (if (i32.ne (local.get $p) (i32.sub (i32.const 576) (local.get $n))) (then return))
        \\  (memory.fill (local.get $p) (i32.const 0) (i32.add (local.get $n) (i32.const 1))))
        \\ (func (export "underflow") (param $p i32) (param $n i32)
        \\  (local.set $p (i32.and (local.get $p) (i32.const 63)))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 127)))
        \\  (if (i32.gt_u (local.get $p) (i32.sub (i32.const 64) (local.get $n))) (then return))
        \\  (memory.fill (i32.add (global.get $buffer) (local.get $p)) (i32.const 0) (local.get $n))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    for ([_]usize{ 0, 2 }) |i| {
        try std.testing.expectEqual(576, sites[i].endMax());
        try std.testing.expect(sites[i].live_allocation);
    }
    for ([_]usize{ 1, 3, 4 }) |i| {
        try std.testing.expect(sites[i].endMax() > 576);
        try std.testing.expect(!sites[i].live_allocation);
    }
}
