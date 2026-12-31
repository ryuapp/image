const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "aligned displacements preserve each array boundary across calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 32);
        \\wat.array(subject, "$b", "0", 1536, "i8", 64);
    ,
        \\(module (memory 1)
        \\ (func $pair (param $p i32)
        \\   (drop (i32.load offset=4 (local.get $p)))
        \\   (drop (i32.load offset=5 (local.get $p))))
        \\ (func (export "run") (param $i i32) (local $x i32)
        \\   (local.set $x (i32.shl (local.get $i) (i32.const 3)))
        \\   (call $pair (i32.add (global.get $a) (i32.and (local.get $x) (i32.const 31))))
        \\   (call $pair (i32.add (global.get $b) (i32.and (local.get $x) (i32.const 63))))
        \\   (drop (i32.load (i32.add (global.get $a) (i32.const 1280))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    var checked: [3]bool = @splat(false);
    for (sites) |site| {
        const index: usize = switch (site.offset) {
            // A numeric match with the second array cannot change the origin.
            0 => 0,
            4 => 1,
            5 => 2,
            else => return error.UnexpectedOffset,
        };
        try std.testing.expect(!checked[index]);
        checked[index] = true;
        try std.testing.expectEqual(index == 1, site.live_allocation);
        if (index == 1) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}

test "literal alternatives cannot claim storage by address or after arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 128, "i8", 4);
        \\wat.array(subject, "$b", "0", 256, "i8", 2);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\   (local.set $p (select (global.get $a) (i32.const 0) (local.get $n)))
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=128 (local.get $p)))
        \\   (drop (i32.load (i32.or (local.get $p) (i32.const 128))))
        \\   (local.set $p (select (local.get $p) (i32.const 128) (local.get $n)))
        \\   (if (local.get $p) (then (drop (i32.load (local.get $p)))))
        \\   (local.set $p (select (global.get $b) (select (global.get $a) (i32.const 0) (local.get $n)) (local.get $n)))
        \\   (if (local.get $p) (then (drop (i32.load (local.get $p)))))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(!site.live_allocation);
}

test "comparison with an SSA value retains holes across a conjunction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (param $kind i32) (param $run i32)
        \\   (local $limit i32)
        \\   (local.set $limit (select (i32.const 64) (i32.const 1536) (local.get $kind)))
        \\   (if (i32.and (i32.eq (local.get $x) (local.get $limit)) (i32.ne (local.get $run) (i32.const 0)))
        \\     (then (drop (i32.load (local.get $x)))))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    const site = r.sites.items[0];
    try std.testing.expectEqual(2, site.address_ranges.len);
    for ([_]u32{ 64, 1536 }, site.address_ranges) |address, part| {
        try std.testing.expectEqual(address, part.low);
        try std.testing.expectEqual(address, part.high);
    }
}

test "a step crossing zero keeps both ends of every translated seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $i i32)
        \\   (local.set $p (select (i32.const 256) (i32.const 1024) (local.get 0)))
        \\   (loop $next
        \\     (drop (i32.load8_u (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (select (i32.const -5) (i32.const 3) (local.get 1))))
        \\     (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 32))))))
    , &.{});
    const site = r.sites.items[0];
    try std.testing.expect(site.status != .unproven);
    try std.testing.expectEqual(2, site.address_ranges.len);
    for ([_]u32{ 256, 1024 }, site.address_ranges) |seed, part| {
        try std.testing.expectEqual(seed - 31 * 5, part.low);
        try std.testing.expectEqual(seed + 31 * 3, part.high);
    }
}

test "a setup call before a static result cannot observe that result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $setup (param $v i32) (global.set $saved (local.get $v)))
        \\ (func $before (param $i i32) (result i32)
        \\   (call $setup (local.get $i))
        \\   (i32.add (global.get $tab) (i32.and (local.get $i) (i32.const 28))))
        \\ (func $after (result i32) (local $p i32)
        \\   (local.set $p (global.get $tab))
        \\   (call $setup (local.get $p)) (local.get $p))
        \\ (func (export "read") (param $i i32)
        \\   (drop (i32.load (call $before (local.get $i))))
        \\   (drop (i32.load (call $after)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expectEqual(.result, sites[0].local_reference.?.kind);
    try std.testing.expectEqual(null, sites[1].local_reference);
}

test "reconverging updates share one lower-bound equation per definition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $p (mut i32) (i32.const 0))
        \\ (func $visit (param $x i32) (local $v i32)
        \\   (if (i32.ge_u (global.get $p) (i32.const 60000)) (then unreachable))
        \\   (local.set $v (global.get $p))
        \\   (drop (i32.load8_u (local.get $v)))
    ++ comptime blk: {
        var steps: []const u8 = "";
        for (0..14) |_| steps = steps ++ "(if (local.get $x) (then (local.set $v (i32.add (local.get $v) (i32.const 1)))))";
        break :blk steps;
    } ++
        \\   (global.set $p (i32.add (local.get $v) (i32.const 3))))
        \\ (func (export "run") (param $n i32)
        \\   (global.set $p (i32.const 3000))
        \\   (loop $l
        \\     (call $visit (local.get $n))
        \\     (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    , &.{});
    try std.testing.expectEqual(3000, r.sites.items[0].address_min);
}

test "a straight-line assignment supersedes the initial value within an iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $x i32) (local $i i32) (local $a i32)
        \\ (local.set $i (local.get $x))
        \\ (loop
        \\  (drop (i32.load (local.get $a)))
        \\  (local.set $i (i32.const 1))
        \\  (local.set $a (i32.mul (local.get $i) (i32.const 16)))
        \\  (br_if 0 (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expectEqual(16, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
}

test "a lookahead cannot wrap on the final test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 16)
        \\(func $run (export "run") (param $base i32) (param $n i32) (local $i i32) (local $p i32)
        \\  (memory.fill (local.get $base) (i32.const 0) (local.get $n))
        \\  (local.set $p (local.get $base))
        \\  (block $tail (loop $next
        \\    (br_if $tail (i32.gt_u (i32.add (local.get $i) (i32.const 4)) (i32.const -1)))
        \\    (drop (i32.load8_u (local.get $p)))
        \\    (drop (i32.load8_u offset=1 (local.get $p)))
        \\    (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\    (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\    (br $next)))))
    , &.{});
    try std.testing.expectEqual(0, r.induction_loops);
}

test "successful address expressions bound their base only without wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "bounded") (param i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 65535)))
        \\   (drop (i32.load8_u offset=15 (i32.add (local.get 0) (i32.const 64))))
        \\   (block (nop))
        \\   (drop (i32.load8_u offset=79 (local.get 0))))
        \\ (func (export "wrapped") (param i32)
        \\   (drop (i32.load8_u offset=15 (i32.add (local.get 0) (i32.const 64))))
        \\   (block (nop))
        \\   (drop (i32.load8_u offset=79 (local.get 0)))))
    , &.{});
    for ([_]usize{ 0, 2, 3 }) |i| try std.testing.expectEqual(.unproven, r.sites.items[i].status);
    try std.testing.expect(!r.sites.items[1].independent and r.sites.items[1].status != .unproven);
}

test "helper parameters retain identity beyond the expression budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chain = comptime blk: {
        var additions: []const u8 = "";
        for (0..13) |_| additions = additions ++ " i32.const 11 i32.add";
        break :blk additions;
    };
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $min (param i32 i32) (result i32)
        \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        \\ (func $apply (param i32) (result i32)
        \\   i32.const 32768 local.get 0
    ++ chain ++
        \\   call $min)
        \\ (func (export "run") (param i32)
        \\   (drop (i32.load (call $apply (local.get 0))))))
    , &.{});
    try std.testing.expectEqual(32768, r.sites.items[0].address_max);
}

test "a decreasing comparison must prevent underflow on the next visit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\(func $run (export "run") (local $n i32) (local $p i32)
        \\ (local.set $n (i32.const 13))
        \\ (local.set $p (i32.const 65524))
        \\ (loop
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if 0 (i32.gt_u (local.tee $n (i32.sub (local.get $n) (i32.const 4)))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ "(i32.const 3))))))", &.{});
    try std.testing.expect(good.sites.items[0].independent);
    try std.testing.expectEqual(65532, good.sites.items[0].address_max);
    const bad = try checkedModule(arena.allocator(), prefix ++ "(i32.const 0))))))", &.{});
    try std.testing.expectEqual(.unproven, bad.sites.items[0].status);
}

test "correlated segment offset and length generate a widened bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (data $s "abcdefgh")
        \\ (func (export "run") (param i32)
        \\  (local.set 0 (i32.and (local.get 0) (i32.const 7)))
        \\  (memory.init $s (i32.const 0) (local.get 0) (i32.sub (i32.const 8) (local.get 0)))))
    , &.{});
    const q = r.sites.items[0].segment_source.?.query.?;
    try std.testing.expect(std.mem.startsWith(u8, r.queries.keys()[q], "(and (bvugt (bvadd ((_ zero_extend 32)"));
}

test "a single short view defeats an otherwise complete family" {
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
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
        \\ (func (export "run")
        \\  (global.set $base (i32.const 128))
        \\  (call $reserve (call $ptr (i32.const 128)))
        \\  (call $read (global.get $left) (i32.const 3))
        \\  (call $read (global.get $right) (i32.const 16))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expect(!site.live_allocation);
        try std.testing.expectEqual(0, site.relative_extents.len);
    }
}

test "a shared address helper preserves cells within a non power of two row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$table", "0", 1024, "i32", 3, 12);
    ,
        \\(module (memory 1)
        \\ (func $addr (param i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
        \\ (func $offset (param i32) (result i32) (select (i32.const 48) (i32.const 0) (local.get 0)))
        \\ (func (export "run") (param $p i32) (local $row i32)
        \\   (if (local.get $p) (then (local.set $row (call $offset (local.get $p)))))
        \\   (loop $again
        \\     (drop (i32.load (call $addr (i32.add (local.get $row) (global.get $table))
        \\       (i32.and (local.get $p) (i32.const 11)))))
        \\     (drop (i32.load offset=1 (call $addr (i32.add (local.get $row) (i32.add (global.get $table) (i32.const 32)))
        \\       (i32.and (local.get $p) (i32.const 3)))))
        \\     (br_if $again (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (i32.const 100))))
        \\   (drop (call $addr (local.get $p) (local.get $p)))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a variable retreat uses both endpoints in every incoming object" {
    for ([_]S{ "11", "10", "12" }, 0..) |bias, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $read (param $p i32) (param $distance i32)
            \\  (drop (i32.load (i32.sub (i32.add (local.get $p) (i32.const
            ,
            " ",
            bias,
            \\)) (local.get $distance)))))
            \\ (func (export "run") (param i32 i32)
            \\  (call $read (select (global.get $a) (global.get $b) (local.get 0))
            \\   (i32.add (i32.const 4) (i32.and (local.get 1) (i32.const 7))))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$a", "0", 256, "i8", 16);
            \\wat.array(subject, "$b", "0", 1024, "i8", 11);
        , body);
        // A distance in [4,11] gives exactly [0,7] at bias 11.
        const site = r.sites.items[0];
        try std.testing.expectEqual(i == 0, site.live_allocation);
        if (i == 0) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}

test "retreating by whole rows preserves record fields across different alignments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 5, 30);
        \\wat.array(subject, "$b", "0", 1024, "i8", 5, 30);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32) (local $p i32)
        \\  (local.set $p (i32.sub
        \\   (i32.add (select (global.get $a) (global.get $b) (local.get 0)) (i32.const 90))
        \\   (i32.mul (i32.and (local.get 1) (i32.const 3)) (i32.const 30))))
        \\  (drop (i32.load offset=26 (local.get $p)))
        \\  (drop (i32.load offset=27 (local.get $p)))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(site.offset == 26, site.live_allocation);
        if (site.offset == 26) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}

test "every array alternative covers both directions of a translating index" {
    for ([_]S{ "94", "93" }, 0..) |size, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const declarations = try std.mem.concat(a, u8, &.{
            "wat.array(subject, \"$left\", \"0\", 256, \"i8\", 94);",
            "wat.array(subject, \"$right\", \"0\", 1024, \"i8\", ",
            size,
            ");",
        });
        const r = try checkedStorage(a, declarations,
            \\(module (memory 1)
            \\ (func (export "run") (param i32 i32) (local $p i32) (local $i i32)
            \\  (local.set $p (i32.add (select (global.get $left) (global.get $right) (local.get 0)) (i32.const 60)))
            \\  (loop $body
            \\    (drop (i32.load (local.get $p)))
            \\    (local.set $p (i32.add (local.get $p) (select (i32.const -4) (i32.const 2) (local.get 1))))
            \\    (br_if $body (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))))
        );
        const site = r.sites.items[0];
        try std.testing.expectEqual(i == 0, site.live_allocation);
        try std.testing.expectEqual(@as(usize, if (i == 0) 2 else 0), site.static_alternatives.len);
    }
}

test "SIMD scalar results permit the last byte but not one byte past it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { S, u32 }{
        .{ "i8x16.extract_lane_u 15", 255 },
        .{ "i16x8.extract_lane_u 7", 65535 },
        .{ "i8x16.bitmask", 65535 },
        .{ "i16x8.bitmask", 255 },
        .{ "i32x4.bitmask", 15 },
        .{ "i64x2.bitmask", 3 },
        .{ "v128.any_true", 1 },
        .{ "i8x16.all_true", 1 },
        .{ "i16x8.all_true", 1 },
        .{ "i32x4.all_true", 1 },
        .{ "i64x2.all_true", 1 },
    };
    for (cases) |case| {
        const op, const limit = case;
        const a = arena.allocator();
        const wat = try std.fmt.allocPrint(a,
            \\(module (memory 1)
            \\ (func (export "read") (param v128) (local $i i32)
            \\  (local.set $i ({s} (local.get 0)))
            \\  (drop (i32.load8_u offset={d} (local.get $i)))
            \\  (drop (i32.load8_u offset={d} (local.get $i)))))
        , .{ op, 65535 - limit, 65536 - limit });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(limit, r.sites.items[0].address_max);
        try std.testing.expect(r.sites.items[0].independent);
        try std.testing.expectEqual(.unproven, r.sites.items[1].status);
    }
}
