const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const repeatCalls = @import("fixtures.zig").repeatCalls;

test "a difference of sibling bases is a displacement only on closed, ordered inputs" {
    const layout =
        \\wat.array(subject, "$owner", "0", 128, "i8", 64);
        \\wat.view(subject, "$origin", "$owner", 16, "i8", 16);
        \\wat.view(subject, "$later", "$owner", 32, "i8", 16);
        \\wat.view(subject, "$earlier", "$owner", 0, "i8", 16);
        \\wat.array(subject, "$other", "0", 192, "i8", 16);
        \\wat.array(subject, "$a", "0", 256, "i8", 20);
        \\wat.array(subject, "$b", "0", 512, "i8", 20);
    ;
    for ([_][]const u8{ "$later", "$earlier", "$other" }, 0..) |member, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $read (param $p i32) (param $table i32) (local $addr i32)
            \\   (local.set $addr (i32.add (local.get $table) (i32.sub (local.get $p) (global.get $origin))))
            \\   (drop (i32.load (local.get $addr)))
            \\   (drop (i32.load offset=1 (local.get $addr))))
            \\ (func (export "run") (param i32)
            \\   (call $read (global.get $origin) (global.get $a))
            \\   (call $read (global.get
            ,
            " ",
            member,
            \\) (select (global.get $a) (global.get $b) (local.get 0)))))
        });
        const r = try checkedStorage(a, layout, wat);
        const first = r.sites.items[0];
        try std.testing.expectEqual(i == 0, first.live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
        if (i == 0) try std.testing.expectEqualSlices(u32, &.{ 5, 6 }, first.static_alternatives);
        if (i != 0) try std.testing.expect(first.provenance.sources.len > 3);
    }
}

test "shared kernels pair object, index and stride at each invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$short", "0", 128, "i32", 2);
        \\wat.array(subject, "$long", "0", 4096, "i32", 32);
    ,
        \\(module (memory 1)
        \\ (func $at (param i32 i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.mul (local.get 1) (local.get 2))))
        \\ (func $ok (param i32 i32 i32)
        \\   (drop (i32.load (call $at (local.get 0) (local.get 1) (local.get 2))))
        \\   (drop (i32.load offset=1 (call $at (local.get 0) (local.get 1) (local.get 2)))))
        \\ (func $bad (param i32 i32)
        \\   (drop (i32.load (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))))
        \\ (func (export "run") (param i32)
        \\   (call $ok (global.get $short) (i32.and (local.get 0) (i32.const 1)) (i32.const 4))
        \\   (call $ok (global.get $long) (i32.const 15) (i32.const 8))
        \\   (call $bad (global.get $short) (i32.const 1))
        \\   (call $bad (global.get $long) (i32.const 31))
        \\   (call $bad (global.get $short) (i32.const 2))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        const safe = eq(site.function, "$ok") and site.offset == 0;
        try std.testing.expectEqual(safe, site.live_allocation);
        try std.testing.expectEqual(@as(usize, if (safe) 2 else 0), site.static_alternatives.len);
    }
}

test "static bulk operands keep the size of their own invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$small", "0", 64, "i8", 8);
        \\wat.array(subject, "$large", "0", 192, "i8", 32);
    ,
        \\(module (memory 1)
        \\ (data $seed "0123456789abcdef0123456789abcdef")
        \\ (func $move (param i32 i32 i32)
        \\   (memory.copy (local.get 0) (local.get 1) (local.get 2))
        \\   (memory.init $seed (local.get 0) (i32.const 0) (local.get 2))
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 2))
        \\   (memory.fill (i32.add (local.get 0) (i32.const 1)) (i32.const 0) (local.get 2)))
        \\ (func $other (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "run")
        \\   (call $move (global.get $small) (global.get $small) (i32.const 8))
        \\   (call $move (global.get $large) (global.get $large) (i32.const 31))
        \\   (call $other (global.get $large) (i32.const 8))
        \\   (call $other (global.get $small) (i32.const 31))))
    );
    try std.testing.expectEqual(6, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(31, site.width_max);
        try std.testing.expectEqual(i < 4, site.live_allocation);
        try std.testing.expectEqual(@as(usize, if (i < 4) 2 else 0), site.static_alternatives.len);
    }
}

test "select reopens both arms when a later caller changes the comparison" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $first (call $pick (i32.const 7)))
        \\ (func $pick (param $x i32)
        \\   (drop (i32.load8_u (select (i32.const 15) (i32.const 4096)
        \\     (i32.eqz (i32.lt_s (local.get $x) (i32.const 0)))))))
        \\ (func $late (call $pick (i32.const -7)))
        \\ (func (export "run") (call $first) (call $late)))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    const site = r.sites.items[0];
    try std.testing.expectEqual(@as(u32, 15), site.address_min);
    try std.testing.expectEqual(@as(u32, 4096), site.address_max);
    try std.testing.expectEqual(2, site.address_ranges.len);
}

test "a stack address spanning a nested call stays live across the callee" {
    const cases = [_]struct { body: []const u8, separate: bool }{
        .{ .body = "(i32.store (global.get $tab) (call $read))", .separate = false },
        .{ .body = "(drop (call $read)) (i32.store (global.get $tab) (i32.const 0))", .separate = true },
        .{ .body = "(i32.store (global.get $tab) (i32.load (global.get $tab)))", .separate = false },
        .{ .body = "(drop (i32.load (global.get $tab))) (i32.store (global.get $tab) (i32.const 0))", .separate = true },
        .{ .body = "(local.set $p (global.get $tab)) (drop (call $read)) (i32.store (local.get $p) (i32.const 0))", .separate = false },
        .{ .body = "(i32.store (local.tee $p (global.get $tab)) (i32.const 0)) (drop (i32.load (local.get $p)))", .separate = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            ,
            if (std.mem.find(u8, case.body, "call") != null) "(func $read (result i32) (i32.load (global.get $tab)))" else "",
            " (func (export \"run\") (local $p i32) ",
            case.body,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(2, c.local_references);
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_stack);
        try std.testing.expectEqual(c.pairs_separated_by_stack, c.additional_pairs_separate_while_live);
    }
}

test "direct call arguments stay local when the caller discards the returned address" {
    const cases = [_]struct { leaf: []const u8, confined: bool = false }{
        .{ .leaf = "(i32.load (local.get $p))", .confined = true },
        .{ .leaf = "(i32.store (i32.add (local.get $p) (i32.const 4)) (local.get $v)) (i32.const 0)", .confined = true },
        .{ .leaf = "(global.set $out (local.get $p)) (i32.const 0)" },
        .{ .leaf = "(i32.store (i32.const 8) (local.get $p)) (i32.const 0)" },
        .{ .leaf = "(i32.add (local.get $p) (i32.const 4))", .confined = true },
        .{ .leaf = "(select (local.get $v) (local.get $p) (local.get $v))", .confined = true },
        .{ .leaf = "(if (local.get $v) (then (return (local.get $p)))) (i32.const 0)", .confined = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $leaf (param $v i32) (param $p i32) (result i32)
            ,
            case.leaf,
            \\ )
            \\ (func $forward (param $p i32) (param $v i32)
            \\   (if (local.get $v)
            \\     (then (call $forward (local.get $p) (i32.sub (local.get $v) (i32.const 1))))
            \\     (else (drop (call $leaf (local.get $v) (local.get $p))))))
            \\ (func (export "read") (drop (i32.load (global.get $tab))))
            \\ (func (export "write") (param $v i32) (local $p i32)
            \\   (local.set $p (global.get $tab))
            \\   (i32.store (local.get $p) (local.get $v))
            \\   (call $forward (select (local.get $p) (i32.const 128) (local.get $v)) (local.get $v))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        var found = false;
        for (r.sites.items) |site| {
            if (!site.write or site.static_extent == null or site.address_min != 128) continue;
            try std.testing.expectEqual(case.confined, site.local_reference != null);
            found = true;
        }
        try std.testing.expect(found);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(@as(u64, @intFromBool(case.confined)), c.pairs_separated_by_activation);
    }
}

test "every selected constructor result must remain in the receiving invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1) (global $save (mut i32) (i32.const 0))
        \\ (func $slot (param i32) (result i32)
        \\   (i32.add (global.get $tab) (i32.and (local.get 0) (i32.const 28))))
        \\ (func $read (param $p i32) (drop (i32.load (local.get $p))))
        \\ (func (export "choose") (param $b i32)
        \\   (call $read (select (call $slot (i32.const 4)) (call $slot (i32.const 8)) (local.get $b))))
        \\ (func (export "escape") (param $b i32) (local $p i32)
        \\   (local.set $p (call $slot (i32.const 12)))
        \\   (drop (i32.load (select (call $slot (i32.const 4)) (local.get $p) (local.get $b))))
        \\   (global.set $save (local.get $p))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        const expected: usize = if (std.mem.eql(u8, site.function, "$read")) 1 else 0;
        try std.testing.expectEqual(expected, site.reference_owners.len);
        try std.testing.expectEqual(null, site.local_reference);
    }
}

test "checked growth and function contracts must follow from every caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wat =
        \\(module (memory 0 4)
        \\ (func $grow (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable)))
        \\ (func $bounded (param i32) (result i32) (i32.and (local.get 0) (i32.const 15)))
        \\ (func $read (param i32) (drop (i32.load (local.get 0))))
        \\ (func (export "run") (param i32) (call $grow) (call $read (call $bounded (local.get 0)))))
    ;
    const r = try checkedModule(a, wat, &.{
        .{ .function = "$read", .requires = &.{.{ .param = 0, .max = 15 }} },
        .{ .function = "$bounded", .ensures = .{ .max = 15 } },
        .{ .function = "$grow", .pages = &.{.{ .memory = 0, .min = 1 }} },
    });
    try std.testing.expect(r.sites.items[0].status != .unproven and r.checked_grows == 1);
    try std.testing.expectError(error.UnprovenPrecondition, checkedModule(a, wat, &.{.{ .function = "$read", .requires = &.{.{ .param = 0, .max = 14 }} }}));
    try std.testing.expectError(error.UnprovenPostcondition, checkedModule(a, wat, &.{.{ .function = "$bounded", .ensures = .{ .max = 14 } }}));
    try std.testing.expectError(error.UnprovenPostcondition, checkedModule(a, wat, &.{.{ .function = "$grow", .pages = &.{.{ .memory = 0, .min = 2 }} }}));
    const unchecked = try checkedModule(a,
        \\(module (memory 0 4) (func (export "run")
        \\ (drop (memory.grow (i32.const 1))) (drop (i32.load (i32.const 0)))))
    , &.{});
    try std.testing.expect(unchecked.sites.items[0].status == .unproven);
    try std.testing.expectError(error.UnprovenPrecondition, checkedModule(a,
        \\(module (func $read (export "read") (param i32)) (func (export "run") (call $read (i32.const 1))))
    , &.{.{ .function = "$read", .requires = &.{.{ .param = 0, .max = 1 }} }}));
}

test "callee translations bound a private loop counter and reject optional progress" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\ (global $left (mut i32) (i32.const 0))
        \\ (func $inc (global.set $left (i32.add (global.get $left) (i32.const 1))))
        \\ (func $dec (global.set $left (i32.sub (global.get $left) (i32.const 1))))
        \\ (func (export "run") (param $flag i32) (local $i i32) (local $p i32)
        \\  (global.set $left (i32.const 0))
        \\  (loop $fill
        \\   (if (local.get $flag) (then (call $inc)))
        \\   (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 256))))
        \\  (if (i32.le_u (global.get $left) (i32.const 1)) (then return))
        \\  (loop $walk
        \\   (drop (i32.load (i32.shl (global.get $left) (i32.const 2))))
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 256)))
    ;
    const tail =
        \\   (br_if $walk (i32.gt_u (global.get $left) (i32.const 1))))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ "(call $dec)(call $dec)(call $inc)" ++ tail, &.{});
    try std.testing.expectEqual(1024, good.sites.items[0].address_max);
    try std.testing.expectEqual(254 * 256, good.sites.items[1].address_max);
    for (good.sites.items) |s| try std.testing.expect(s.independent);
    const skipped = try checkedModule(arena.allocator(), prefix ++ "(if (local.get $flag) (then (call $dec)))" ++ tail, &.{});
    try std.testing.expect(skipped.sites.items[1].status == .unproven);
    const wrapped = try checkedModule(arena.allocator(), prefix ++ "(call $dec)(call $dec)(call $dec)" ++ tail, &.{});
    try std.testing.expect(wrapped.sites.items[1].status == .unproven);
}

test "caller tuples retain sibling spans and discard inconsistent overflow witnesses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (func $use (param $p i32) (param $n i32) (param $i i32)
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (if (i32.lt_u (local.get $i) (local.get $n)) (then
        \\   (drop (i32.load8_u (i32.add (local.get $p) (local.get $i)))))))
        \\ (func $run (export "run") (param $p i32) (param $n i32) (param $i i32)
        \\  (call $check (local.get $p) (local.get $n))
        \\  (call $use (local.get $p) (local.get $n) (local.get $i))
    ;
    const calls = comptime blk: {
        var list: []const u8 = "";
        for (0..16) |_| list = list ++ "(call $use (i32.const 100) (i32.const 13) (local.get $i))";
        break :blk list;
    };
    const r = try checkedModule(arena.allocator(), prefix ++ calls ++ "))", &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    const tail = try checkedModule(arena.allocator(), prefix ++ calls ++
        \\ (call $use (i32.const 65535) (i32.const 13) (local.get $i))))
    , &.{});
    try std.testing.expect(!tail.sites.items[0].independent);
}

test "a checked field bounds the caller after a normal return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $inspect (param $record i32)
        \\  (if (i32.gt_u (i32.load (local.get $record)) (i32.const 64)) (then unreachable)))
        \\(func $run (export "run") (param $p i32)
        \\  (call $inspect (local.get $p))
        \\  (drop (i32.load (i32.load (local.get $p))))))
    , &.{});
    var last: ?usize = null;
    for (r.sites.items, 0..) |site, i| {
        if (std.mem.eql(u8, site.function, "$run")) last = i;
    }
    const access = r.sites.items[last orelse return error.MissingAccess];
    try std.testing.expectEqual(64, access.address_max);
    try std.testing.expect(access.independent);
}

test "a sampled memory byte count survives a private argument summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 4)
        \\ (func $fill (param i32)
        \\  (memory.fill (i32.const 0) (i32.const 0) (local.get 0)))
        \\ (func (export "run")
        \\  (call $fill (i32.shl (memory.size) (i32.const 16)))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(0, r.sites.items[0].call_contexts);
}

test "checked wide result and caller argument ranges follow only normal exits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $size (param i32 i32) (result i32) (local i64)
        \\  (local.set 2 (i64.mul (i64.extend_i32_u (local.get 0)) (i64.extend_i32_u (local.get 1))))
        \\  (if (i64.gt_u (local.get 2) (i64.extend_i32_u (i32.const 60000))) (then unreachable))
        \\  (i32.wrap_i64 (local.get 2)))
        \\ (func $check (param i32)
        \\  (if (i32.gt_u (local.get 0) (i32.const 4095)) (then unreachable)))
        \\ (func $replace (param i32)
        \\  (local.set 0 (i32.const 1))
        \\  (call $check (local.get 0)))
        \\ (func (export "run") (param i32 i32 i32)
        \\  (drop (i32.load (call $size (local.get 0) (local.get 1))))
        \\  (call $check (local.get 1))
        \\  (drop (i32.load (local.get 1)))
        \\  (call $replace (local.get 2))
        \\  (drop (i32.load (local.get 2)))))
    , &.{});
    try std.testing.expectEqual(60000, r.sites.items[0].address_max);
    try std.testing.expectEqual(4095, r.sites.items[1].address_max);
    try std.testing.expect(r.sites.items[0].independent and r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "integer fields intersect callers and do not assume contents on loop reentry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $read (drop (i32.load (i32.load (i32.const 12)))))
        \\ (func (export "run") (param i32)
        \\  (i32.store offset=4 (i32.const 8) (i32.const 64))
        \\  (call $read)
        \\  (loop $again
        \\   (drop (i32.load (i32.load (i32.const 12))))
        \\   (i32.store (i32.const 12) (local.get 0))
        \\   (br_if $again (local.get 0)))
        \\  (call $read)))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expect(!sites[2].independent);
    // On exit the stored condition is zero. The earlier caller stored 64.
    try std.testing.expect(sites[sites.len - 1].independent);
    try std.testing.expectEqual(64, sites[sites.len - 1].address_max);

    const separate = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $read (drop (i32.load (i32.load (i32.const 12)))))
        \\ (func (export "run") (param i32 i32)
        \\  (i32.store offset=4 (i32.const 8) (i32.const 64))
        \\  (call $read)
        \\  (loop $again
        \\   (drop (i32.load (i32.load (i32.const 12))))
        \\   (i32.store (i32.const 12) (local.get 0))
        \\   (br_if $again (local.get 1)))
        \\  (call $read)))
    , &.{});
    const other = separate.sites.items;
    try std.testing.expect(!other[2].independent and !other[other.len - 1].independent);
}

test "checked conditional page counts carry only common slack through calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 0 5)
        \\ (func $need (param $pages i32)
        \\  (if (i32.lt_u (memory.size) (local.get $pages))
        \\   (then (if (i32.eq (memory.grow (i32.sub (local.get $pages) (memory.size))) (i32.const -1))
        \\    (then unreachable)))))
        \\ (func $wrapper (param $n i32)
        \\  (call $need (i32.add (i32.const 2) (i32.gt_u (local.get $n) (i32.const 131060)))))
        \\ (func (export "two") (param $n i32)
        \\  (if (i32.gt_u (local.get $n) (i32.const 180000)) (then return))
        \\  (call $wrapper (local.get $n))
        \\  (drop (i32.load offset=8 (local.get $n)))
        \\  (drop (i32.load offset=9 (local.get $n))))
        \\ (func (export "choice") (param $n i32)
        \\  (if (i32.gt_u (local.get $n) (i32.const 262140)) (then return))
        \\  (call $need (select (i32.const 1) (i32.const 4) (i32.lt_u (local.get $n) (i32.const 65533))))
        \\  (drop (i32.load (local.get $n)))
        \\  (drop (i32.load offset=1 (local.get $n))))
        \\ (func (export "unknown") (param $n i32)
        \\  (call $need (i32.add (i32.const 2) (i32.gt_u (local.get $n) (i32.const 131060))))
        \\  (drop (i32.load (local.get $n)))))
    , &.{});
    const s = report.sites.items;
    try std.testing.expect(s[0].status != .unproven);
    try std.testing.expect(s[1].status == .unproven);
    try std.testing.expect(s[2].status != .unproven);
    try std.testing.expect(s[3].status == .unproven);
    try std.testing.expect(s[4].status == .unproven);
}

test "caller lookup after copies distinguishes equal offsets in different memories" {
    inline for (.{ "", "(export \"reader\")" }) |visibility| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory $dst 1) (memory $src 1)
            \\ (func $read
        ++ visibility ++
            \\ (param i32)
            \\   (if (local.get 0)
            \\     (then (i64.store (i32.const 64) (i64.load $src (i32.const 12))))
            \\     (else (memory.copy $dst $dst (i32.const 64) (i32.const 12) (i32.const 8))))
            \\   (drop (i32.load8_u (i32.load (i32.const 68)))))
            \\ (func (export "run") (param i32)
            \\   (i32.store (i32.const 16) (i32.const 6))
            \\   (i32.store $src (i32.const 16) (i32.const 31))
            \\   (call $read (local.get 0))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(visibility.len == 0)), r.memory_ssa.caller_forwarded);
        if (visibility.len == 0) {
            const byte = for (r.sites.items) |site| {
                if (std.mem.eql(u8, site.instruction, "i32.load8_u")) break site;
            } else return error.MissingByteLoad;
            try std.testing.expectEqual(6, byte.address_min);
            try std.testing.expectEqual(31, byte.address_max);
        }
    }
}

test "memory SSA consults all internal callers and refuses an externally callable reader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(export \"read\")" }) |visibility| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            " (func $read " ++ visibility ++
            \\ (param i32) (drop (i32.load offset=8 (i32.load offset=4 (local.get 0)))))
            \\ (func (export "a") (param i32)
            \\   (i32.store offset=4 (local.get 0) (call $take (i32.const 24)))
            \\   (call $read (local.get 0)))
            \\ (func (export "b")
            \\   (i32.store (i32.const 20) (call $take (i32.const 12)))
            \\   (call $read (i32.const 16))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(visibility.len == 0)), r.memory_ssa.caller_forwarded);
        var found = false;
        for (r.sites.items) |site| if (site.offset == 8) {
            found = true;
            try std.testing.expectEqual(visibility.len != 0, site.provenance.loaded);
            if (visibility.len == 0) try std.testing.expectEqual(12, site.provenance.guaranteed_bytes.?);
        };
        try std.testing.expect(found);
    }
}

test "segment bounds require every caller and do not prove the destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 4) (data $s "abcdefgh")
        \\ (func $leaf (param i32 i32)
        \\  (memory.init $s (i32.const 0) (local.get 0) (local.get 1))
        \\  (memory.init $s (i32.const 0) (local.get 0) (i32.const 2)))
        \\ (func (export "run")
        \\  (call $leaf (i32.const 0) (i32.const 8))
        \\  (call $leaf (i32.const 7) (i32.const 1))))
    , &.{});
    const first = r.sites.items[0];
    try std.testing.expect(first.segment_source.?.proven);
    try std.testing.expectEqual(2, first.segment_source.?.call_contexts);
    try std.testing.expect(first.status == .unproven);
    try std.testing.expect(!r.sites.items[1].segment_source.?.proven);
}

test "growth summaries follow SSA operands through copies and require the right memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1 4) (memory 1 4)
        \\(global $cursor (mut i32) (i32.const 24))
        \\(func $fits (param i32 i32 i32) (result i32)
        \\  (i32.and (i32.ge_u (i32.sub (local.get 2) (local.get 0)) (local.get 1))
        \\    (i32.ge_u (local.get 2) (local.get 0))))
        \\(func $alloc (param $n i32) (result i32)
        \\  (local $p i32) (local $end i32) (local $need i32) (local $have i32)
        \\  (local.set $p (global.get $cursor))
        \\  (if (i32.eqz (call $fits (local.get $p) (local.get $n) (i32.const 262144))) (then unreachable))
        \\  (local.set $end (i32.add (local.get $n) (local.get $p)))
        \\  (local.set $have (memory.size 0))
        \\  (local.set $need (i32.shr_u (i32.add (i32.const 65535) (local.get $end)) (i32.const 16)))
        \\  (if (i32.lt_u (local.get $have) (local.get $need))
        \\    (then (if (i32.eq (i32.const -1) (
    ;
    const suffix =
        \\ (i32.sub (local.get $need) (local.get $have)))) (then unreachable))))
        \\  (global.set $cursor (local.get $end))
        \\  (local.get $p))
        \\(func $run (export "run") (param $size i32) (local $dst i32)
        \\  (local.set $dst (call $alloc (local.get $size)))
        \\  (memory.fill (local.get $dst) (i32.const 0) (local.get $size))))
    ;
    const right = try checkedModule(arena.allocator(), prefix ++ "memory.grow 0" ++ suffix, &.{});
    try std.testing.expectEqual(1, right.allocations);
    try std.testing.expect(right.sites.items[0].live_allocation);
    const wrong = try checkedModule(arena.allocator(), prefix ++ "memory.grow 1" ++ suffix, &.{});
    try std.testing.expectEqual(0, wrong.allocations);
    try std.testing.expect(!wrong.sites.items[0].live_allocation);
    try std.testing.expect(wrong.sites.items[0].status == .unproven);
}

test "nested scalar helpers keep each caller's index paired with its table across a loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$small", "0", 128, "i32", 2);
        \\wat.array(subject, "$large", "0", 256, "i32", 16);
    , checkedAllocatorModule ++
        \\ (func $choose (param i32 i32) (result i32)
        \\  (if (local.get 1) (then (return (local.get 0))))
        \\  (i32.const 0))
        \\ (func $scale (param i32 i32) (result i32)
        \\  (i32.shl (call $choose (local.get 0) (local.get 1)) (i32.const 2)))
        \\ (func $walk (param $p i32) (param $index i32) (param $repeat i32)
        \\  (local $addr i32)
        \\  (loop $next
        \\   (local.set $addr (i32.add (local.get $p) (call $scale (local.get $index) (local.get $repeat))))
        \\   (drop (i32.load (local.get $addr)))
        \\   (drop (i32.load offset=1 (local.get $addr)))
        \\   (br_if $next (local.tee $repeat (i32.shr_u (local.get $repeat) (i32.const 1))))))
        \\ (func (export "run") (param i32)
        \\  (call $walk (global.get $small) (i32.const 1) (local.get 0))
        \\  (call $walk (global.get $large) (i32.const 15) (local.get 0))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "every possible caller must keep the projected address private" {
    for ([_]bool{ false, true }) |save| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $read (param i32) (drop (i32.load (local.get 0))))
            \\ (func $left (call $read (i32.add (global.get $base) (global.get $item))))
            \\ (func $right (local i32)
            \\   (local.set 0 (i32.add (global.get $base) (global.get $item)))
            \\   (call $read (local.get 0))
            ,
            if (save) "(global.set $saved (local.get 0))" else "",
            \\ )
            \\ (func (export "run")
            \\   (global.set $base (i32.const 32))
            \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
            \\   (call $left) (call $right)))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$item", "$base", 12, "i32", 1);
        , module);
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expectEqual(1, site.relative_extents.len);
        try std.testing.expect(site.local_reference == null);
        try std.testing.expectEqual(@as(usize, if (save) 0 else 2), site.reference_owners.len);
    }
}

test "constant branches exclude callees without deleting their accesses or certifying storage" {
    const cases = [_]struct { extra: S, excluded: bool }{
        .{ .extra = "", .excluded = true },
        .{ .extra = "(func (export \"again\") (global.set $mode (i32.const 0)))", .excluded = true },
        .{ .extra = "(func (export \"set\") (param i32) (global.set $mode (local.get 0)))", .excluded = false },
        .{ .extra = "(func (export \"set\") (global.set $mode (i32.const 1)))", .excluded = false },
        .{ .extra = "(export \"mode\" (global $mode))", .excluded = false },
        .{ .extra = "(func (export \"other\") (call $relay))", .excluded = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $mode (mut i32) (i32.const 0))
            \\ (func $leaf (i32.store (i32.const 4) (i32.const 7)))
            \\ (func $relay (call $leaf))
            \\ (func (export "run") (param i32)
            \\   (if (global.get $mode) (then (call $relay)))
            \\   (if (local.get 0) (then (drop (i32.load (i32.const 4))))))
            ,
            case.extra,
            ")",
        });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| try std.testing.expectEqual(case.excluded and site.write, site.control_excluded);
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(1, counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, counts.within_live_extent);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.excluded)), counts.control_excluded_without_live_extent);
    }
}

test "caller field reload checks the epoch on both sides of the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (0..3) |reset| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $read (param i32)
        ++ (if (reset == 1) " (call $reset)" else "") ++
            \\   (drop (i32.load offset=4 (i32.load offset=8 (local.get 0)))))
            \\ (func (export "run")
            \\   (i32.store (i32.const 40) (call $take (i32.const 8)))
        ++ (if (reset == 2) " (call $reset)" else "") ++
            \\   (call $read (i32.const 32))))
        , &.{});
        for (r.sites.items) |site| {
            if (site.offset != 4) continue;
            try std.testing.expectEqual(reset == 0, site.live_allocation);
            break;
        } else return error.MissingReload;
    }
}

test "only reachable callers refine private arguments and no proof is vacuous" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $read (param i32) (drop (i32.load (local.get 0))))
        \\ (func $never (param i32) (drop (i32.load (local.get 0))))
        \\ (func $mixed (param i32) (drop (i32.load (local.get 0))))
        \\ (func (export "run") (param $x i32) (param $other i32)
        \\  (call $read (i32.const 4))
        \\  (if (i32.gt_u (i32.and (local.get $x) (i32.const 7)) (i32.const 7))
        \\   (then (call $read (local.get $x)) (call $never (local.get $other))))
        \\  (call $mixed (i32.const 4))
        \\  (if (i32.ge_u (i32.and (local.get $x) (i32.const 7)) (i32.const 7))
        \\   (then (call $mixed (local.get $x))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) {
            try std.testing.expect(site.status != .unproven);
        } else try std.testing.expect(site.status == .unproven);
    }
}

test "caller-specific bounds must hold for every incoming argument pair" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $mixed (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $public (export "public") (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func (export "run") (local $p i32)
        \\  (call $read (call $take (i32.const 4)) (i32.const 0))
        \\  (call $read (call $take (i32.const 36)) (i32.const 32))
        \\  (call $mixed (call $take (i32.const 36)) (i32.const 32))
        \\  (call $public (call $take (i32.const 36)) (i32.const 32))
        \\  (local.set $p (call $take (i32.const 4)))
        \\  (call $reset)
        \\  (call $mixed (local.get $p) (i32.const 0))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) {
            try std.testing.expect(site.live_allocation);
            try std.testing.expectEqual(2, site.call_contexts);
        } else try std.testing.expect(!site.live_allocation);
    }
    try std.testing.expectEqual(1, @as(usize, @intFromBool(r.sites.items[0].live_allocation)) +
        @intFromBool(r.sites.items[1].live_allocation) + @intFromBool(r.sites.items[2].live_allocation));
}

test "overflow argument tuples cannot discard the final caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const calls = " (call $read (i32.const 0) (i32.const 8))";
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\ (func $read (param i32 i32)
        \\   (if (local.get 0) (then (drop (i32.load (local.get 1))))))
        \\ (func (export "run")
        \\   (call $read (i32.const 1) (i32.const 8))
    ++ (comptime repeatCalls(calls)) ++ "(call $read (i32.const 1) (i32.const -1))))", &.{});
    try std.testing.expectEqual(.unproven, r.sites.items[0].status);
}

test "a callee can bound an interior address only after checking its construction operands" {
    for ([_]struct { caller: S = "", callee: S = "", offset: S = "4", other: S = "", valid: bool = false }{
        .{ .valid = true },
        .{ .offset = "5" },
        .{ .caller = "(call $reset)" },
        .{ .callee = "(call $reset)" },
        .{ .callee = "(local.set 1 (i32.const 0))" },
        .{ .other = "(call $read (i32.const 32) (local.get 0) (local.get 1))" },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $read (param $addr i32) (param $n i32) (param $m i32)
            ,
            item.callee,
            \\   (if (i32.gt_u (local.get $n) (i32.const 200)) (then return))
            \\   (if (i32.gt_u (local.get $m) (i32.const 200)) (then return))
            \\   (drop (i32.load offset=
            ,
            item.offset,
            \\ (local.get $addr))))
            \\ (func (export "run") (param i32 i32) (local $p i32)
            \\   (local.set $p (call $take (i32.add (i32.add (local.get 0) (local.get 1)) (i32.const 8))))
            ,
            item.caller,
            \\   (call $read (i32.add (i32.add (local.get $p) (local.get 0)) (local.get 1)) (local.get 0) (local.get 1))
            ,
            item.other,
            "))",
        }), &.{});
        try std.testing.expectEqual(@as(usize, 1), r.sites.items.len);
        try std.testing.expectEqual(item.valid, r.sites.items[0].live_allocation);
    }
}

test "deep caller propagation includes an unchanged direct edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $a (param i32 i32) (call $read (local.get 0) (local.get 1)))
        \\ (func $b (param i32 i32) (call $a (local.get 0) (local.get 1)))
        \\ (func $c (param i32 i32) (call $b (local.get 0) (local.get 1)))
        \\ (func $d (param i32 i32) (call $c (local.get 0) (local.get 1)))
        \\ (func $e (param i32 i32) (call $d (local.get 0) (local.get 1)))
        \\ (func (export "run")
        \\  (call $read (call $take (i32.const 12)) (i32.const 8))
        \\  (call $e (call $take (i32.const 4)) (i32.const 0))
        \\  (call $e (call $take (i32.const 36)) (i32.const 32))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(3, r.sites.items[0].call_contexts);
}

test "a partial return or an unchecked caller cannot guarantee a range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $optional (param i32 i32 i32)
        \\  (if (local.get 2) (then return))
        \\  (call $check (local.get 0) (local.get 1)))
        \\ (func $write (param i32 i32)
        \\  (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "first") (param i32 i32)
        \\  (call $check (local.get 0) (local.get 1))
        \\  (call $write (local.get 0) (local.get 1)))
        \\ (func (export "second") (param i32 i32 i32)
        \\  (call $optional (local.get 0) (local.get 1) (local.get 2))
        \\  (call $write (local.get 0) (local.get 1))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].independent);
}

test "memory SSA composes nested affine calls in caller operand order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $field (param $i i32) (param $base i32) (result i32)
        \\   (i32.sub (call $slot (local.get $base) (local.get $i)) (i32.const 3)))
        \\ (func $slot (param i32 i32) (result i32) (local $offset i32)
        \\   (local.set $offset (i32.shl (local.get 1) (i32.const 35)))
        \\   (i32.add (local.get 0) (local.get $offset)))
        \\ (func (export "run") (param $base i32) (param $i i32) (param $j i32)
        \\   (i32.store offset=3 (call $field (local.get $i) (local.get $base)) (call $take (i32.const 20)))
        \\   (i32.store offset=4 (call $slot (local.get $base) (local.get $j)) (i32.const 0))
        \\   (block (drop (i32.load offset=12 (i32.load (i32.add
        \\     (i32.mul (i32.const 8) (local.get $i)) (local.get $base))))))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.forwarded);
    try std.testing.expectEqual(1, r.memory_ssa.cross_block);
    const field = r.sites.items[r.sites.items.len - 1];
    try std.testing.expectEqual(20, field.provenance.guaranteed_bytes.?);
}

test "memory SSA translates addresses in both callee and caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $slot (param i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.mul (local.get 1) (i32.const 20))))
        \\ (func $read (param i32 i32)
        \\   (drop (i32.load (call $slot (local.get 0) (local.get 1)))))
        \\ (func (export "run") (param i32 i32 i32)
        \\   (i32.store (i32.add (local.get 0)
        \\     (i32.mul (i32.add (local.get 1) (local.get 2)) (i32.const 20))) (i32.const 19))
        \\   (call $read (call $slot (local.get 0) (local.get 1)) (local.get 2))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.caller_forwarded);
}
