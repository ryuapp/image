const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedLoopModule = @import("fixtures.zig").checkedLoopModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "an observed result floor excludes carries across returns but not through arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$owner", "0", 128, "i8", 64);
        \\wat.view(subject, "$row", "$owner", 0, "i8", 16);
        \\wat.view(subject, "$column", "$owner", 32, "i8", 16);
        \\wat.project(subject, "$project", "$column", "i32.load", "0", 0, "$row");
    ;
    const r = try checkedStorage(a, layout,
        \\(module (memory 1)
        \\ (func $index (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1)))
        \\ (func (export "run") (param $i i32) (local $p i32)
        \\  (local.set $p (call $index (global.get $row) (local.get $i)))
        \\  (if (i32.and (i32.ge_u (local.get $p) (i32.const 128)) (i32.le_u (local.get $p) (i32.const 140)))
        \\    (then (drop (call $project (local.get $p)))))
        \\  (local.set $p (i32.add (local.get $p) (i32.const 12)))
        \\  (if (i32.and (i32.ge_u (local.get $p) (i32.const 128)) (i32.le_u (local.get $p) (i32.const 140)))
        \\    (then (drop (call $project (local.get $p)))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "call-specific integer bounds survive nested tuple production and all return edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, "wat.array(subject, \"$table\", \"0\", 384, \"i8\", 8);",
        \\(module (memory 1)
        \\ (func $extract (param $width i32) (param $v i32) (result i32)
        \\   (if (i32.eqz (local.get $v)) (then (return (i32.const 0))))
        \\   (i32.and (local.get $v) (i32.sub (i32.shl (i32.const 1) (local.get $width)) (i32.const 1))))
        \\ (func $pair (param $width i32) (param $v i32) (result i32 i32)
        \\   (local.get $v) (call $extract (local.get $width) (local.get $v)))
        \\ (func (export "run") (param $x i32) (local $i i32)
        \\   (call $pair (i32.const 3) (local.get $x)) (local.set $i) (drop)
        \\   (drop (i32.load8_u (i32.add (global.get $table) (local.get $i))))
        \\   (call $pair (i32.const 6) (local.get $x)) (local.set $i) (drop)
        \\   (drop (i32.load8_u (i32.add (global.get $table) (local.get $i))))
        \\   (call $pair (i32.const 3) (i32.and (local.get $x) (i32.const 31))) (drop) (local.set $i)
        \\   (drop (i32.load8_u (i32.add (global.get $table) (local.get $i))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, [_]u32{ 391, 447, 415 }, 0..) |site, high, i| {
        try std.testing.expectEqual(high, site.address_max);
        try std.testing.expectEqual(i == 0, site.live_allocation);
    }
}

test "returning a same-object distance cancels only the common relocation" {
    inline for ([_]struct { end: []const u8 = "(global.get $buf)", capture: []const u8 = "", next: []const u8 = "(i32.add (local.get $p) (i32.const 4))", valid: bool = false }{
        .{ .valid = true },                                     .{ .end = "(i32.sub (global.get $buf) (i32.const 2))", .valid = true },
        .{ .end = "(i32.const 512)" },                          .{ .end = "(global.get $other)" },
        .{ .next = "(i32.add (local.get $p) (i32.const 17))" }, .{ .next = "(global.get $other)" },
        .{ .capture = "(global.set $saved (local.get $p))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$buf", "0", 512, "i8", 16);
            \\wat.array(subject, "$other", "0", 496, "i8", 16);
        ,
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func (export "run") (param $cond i32) (result i32) (local $p i32)
            \\ (local.set $p (global.get $buf))
            \\ (i32.store (local.get $p) (i32.const 0))
        ++ case.capture ++
            \\ (if (local.get $cond) (then
        ++ " (local.set $p " ++ case.next ++ "))) (i32.sub (local.get $p) " ++ case.end ++ ")))");
        try std.testing.expectEqual(case.valid, r.sites.items[0].local_reference != null);
    }
}

test "a displacement added to a returned distance retains its own dependency" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$base", "0", 1024, "i8", 256);
        \\wat.array(subject, "$field", "0", 128, "i8", 32);
    ,
        \\(module (memory 1) (func (export "run") (result i32) (local $p i32) (local $q i32)
        \\ (local.set $p (global.get $base))
        \\ (local.set $q (global.get $field))
        \\ (i32.store (local.get $p) (i32.const 1))
        \\ (i32.store (local.get $q) (i32.const 2))
        \\ (i32.sub (i32.add (local.get $p) (local.get $q)) (global.get $base))))
    );
    try std.testing.expect(r.sites.items[0].local_reference != null);
    try std.testing.expect(r.sites.items[1].local_reference == null);
}

test "taken branch evidence cannot reach fallthrough" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (func (export "run") (param $p i32) (param $n i32) (param $flag i32)
        \\ (if (local.get $flag) (then
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (drop (i32.load (local.get $p)))))
        \\ (block (br_if 0 (local.get $flag))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (drop (i32.load (local.get $p))))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(site.status == .unproven);
}

test "correlated phi inputs retain the combinations on actual incoming edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix =
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32) (local i32 i32)
        \\   (if (local.get 0)
        \\     (then (local.set 2 (i32.const 63000)) (local.set 3 (i32.const 10)))
        \\     (else (local.set 2 (i32.const 20)) (local.set 3 (i32.const 62000))))
    ;
    const access =
        \\   (drop (i32.load (i32.add (local.get 2) (local.get 3))))))
    ;
    const good = try checkedModule(a, prefix ++ access, &.{});
    try std.testing.expectEqual(63010, good.sites.items[0].address_max);
    const separate = try checkedModule(a, prefix ++
        \\   (if (local.get 1) (then (local.set 2 (i32.const 63000))))
    ++ access, &.{});
    try std.testing.expectEqual(.unproven, separate.sites.items[0].status);
}

test "edge facts on a stack result cannot justify a predecessor or a different memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 1) (memory $b 1)
        \\ (func (export "run") (param i32 i32 i32) (local i32)
        \\   (local.set 3 (block $exit (result i32)
        \\     (if (local.get 2) (then
        \\       (drop (i32.load $a offset=20 (local.get 0)))
        \\       (br $exit (local.get 0))))
        \\     (drop (i32.load $a offset=8 (local.get 1)))
        \\     (local.get 1)))
        \\   (drop (i32.load $a offset=8 (local.get 3)))
        \\   (drop (i32.load $b offset=8 (local.get 3)))
        \\   (drop (i32.load $a offset=12 (local.get 3)))))
    , &.{});
    try std.testing.expectEqual(1, r.flow.closed);
    const sites = r.sites.items;
    for ([_]usize{ 0, 1, 3, 4 }) |i| try std.testing.expectEqual(.unproven, sites[i].status);
    try std.testing.expect(sites[2].status != .unproven and !sites[2].independent);
}

test "conditional proofs do not count as independent in a transitive call chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 3)
        \\ (func $last (param i32) (drop (i32.load (local.get 0))))
        \\ (func $middle (param i32) (call $last (local.get 0)))
        \\ (func (export "go") (param i32)
        \\  (drop (i32.load offset=32 (local.get 0)))
        \\  (call $middle (local.get 0))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(!site.independent);
    try std.testing.expect(r.sites.items[1].status == .dominated);
}

test "static paths bind tuple lanes through nested calls and every early return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 128, "i8", 24);
        \\wat.array(subject, "$b", "0", 256, "i8", 24);
    ,
        \\(module (memory 1)
        \\ (func $route (param $flag i32) (param $src i32) (param $dst i32) (result i32 i32 i32)
        \\   (if (local.get $flag) (then (return (local.get $dst) (local.get $src) (i32.const 4))))
        \\   (local.get $dst) (local.get $src) (i32.const 8))
        \\ (func $pair (param i32 i32 i32) (result i32 i32 i32)
        \\   (call $route (local.get 2) (local.get 0) (local.get 1)))
        \\ (func $mixed (param i32) (result i32 i32 i32)
        \\   (if (local.get 0) (then (return (global.get $b) (i32.const 128) (i32.const 4))))
        \\   (global.get $b) (global.get $a) (i32.const 4))
        \\ (func (export "run") (param i32)
        \\   (memory.copy (call $pair (global.get $a) (global.get $b) (local.get 0)))
        \\   (memory.copy (call $mixed (local.get 0)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    for (sites[0..3], [_][]const u8{ "$b", "$a", "$b" }) |site, expected| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqualStrings(expected, r.static_objects[site.static_extent.?].name);
    }
    try std.testing.expect(!sites[3].live_allocation);
}

test "a later observation of the base must hold on every incoming path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$v", "$b", 4, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $b (mut i32) (i32.const -1))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $b) (local.get 0)))
        \\ (func (export "run") (param i32 i32)
        \\   (global.set $b (local.get 0))
        \\   (call $reserve (call $ptr (i32.const 8)))
        \\   (if (local.get 1) (then
        \\     (if (i32.gt_u (local.get 0) (i32.const 4096)) (then return))
        \\     (drop (global.get $b))))
        \\   (drop (i32.load (call $ptr (global.get $v))))))
    );
    try std.testing.expectEqual(0, r.sites.items[0].relative_extents.len);
}

test "a product bound must cover every index on every incoming edge" {
    const grid = checkedLoopModule ++
        \\ (func $lesser (param i32 i32) (result i32)
        \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        \\ (func $walk (param $limit i32) (param $w i32) (param $h i32) (param $cell i32)
        \\   (local $base i32) (local $pitch i32) (local $row i32)
        \\   (local $i i32) (local $j i32) (local $k i32)
        \\   (local.set $base (call $ptr (global.get $tail)))
        \\   (local.set $pitch (i32.mul (local.get $cell) (local.get $w)))
        \\   (drop (call $span (local.get $base) (i32.mul (local.get $pitch) (local.get $h)) (local.get $limit)))
        \\   (loop $rows
        \\     (local.set $row (i32.add (local.get $base) (i32.mul (local.get $i) (local.get $pitch))))
        \\     (local.set $j (i32.const 0))
        \\     (loop $cols
        \\       (local.set $k (i32.const 0))
        \\       (loop $bytes
        \\         (i32.store offset=12 (i32.add (local.get $row)
        \\           (i32.add (i32.mul (local.get $cell) (local.get $j)) (local.get $k))) (i32.const 0))
        \\         (br_if $bytes (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 16))) (local.get $cell))))
        \\       (br_if $cols (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (local.get $w))))
        \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $h)))))
        \\ (func (export "run") (param $x i32) (param $y i32) (local $limit i32)
        \\   (global.set $origin (i32.const 200))
        \\   (local.set $limit (call $ptr (i32.add (global.get $tail) (i32.and (local.get $x) (i32.const 8191)))))
        \\   (call $check (local.get $limit) (i32.const 0))
        \\   (call $walk (local.get $limit)
        \\      (i32.add (i32.const 1) (i32.and (local.get $x) (i32.const 31)))
        \\      (i32.add (i32.const 1) (i32.and (local.get $y) (i32.const 15)))
        \\      (select (i32.const 32) (i32.const 64) (local.get $x)))))
    ;
    for ([_][2][]const u8{
        .{ "offset=12", "offset=12" },
        .{ "(local.get $cell) (local.get $j)", "(local.get $cell) (i32.sub (local.get $w) (i32.const 1))" },
        .{ "(local.get $cell) (local.get $j)", "(local.get $cell) (call $lesser (local.get $i) (i32.sub (local.get $w) (i32.const 1)))" },
        .{ "(local.get $cell) (local.get $j)", "(local.get $cell) (call $lesser (local.get $i) (local.get $w))" },
        .{ "(i32.const 31)", "(i32.const 16777215)" },
        .{ "offset=12", "offset=13" },
        .{ "(i32.const 64)", "(i32.const 63)" },
        .{ "(local.get $k) (i32.const 16)", "(local.get $k) (i32.const 15)" },
        .{ "br_if $cols (i32.lt_u", "br_if $cols (i32.le_u" },
        .{ "(local.get $i) (local.get $pitch)", "(local.get $j) (local.get $pitch)" },
        .{ "(local.get $pitch) (local.get $h)", "(local.get $pitch) (local.get $w)" },
        .{ "(local.get $cell) (local.get $j)", "(local.get $cell) (local.get $w)" },
        .{ "(loop $rows", "(loop $rows (local.set $w (i32.const 64))" },
        .{ "(loop $bytes", "(loop $bytes (call $check (local.get $limit) (i32.const 12))" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, grid, change[0], change[1]);
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$prefix", "$origin", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$prefix");
        , body);
        try std.testing.expectEqual(1, r.sites.items.len);
        errdefer std.debug.print("change {d}\n", .{i});
        try std.testing.expectEqual(i < 3, r.sites.items[0].checked_views.len != 0);
    }
}

test "exclusive branch uses a unique view even when two views have the same address" {
    const layout =
        \\wat.array(subject, "$owner", "0", 128, "i8", 64);
        \\wat.view(subject, "$row", "$owner", 0, "i8", 16);
        \\wat.view(subject, "$short", "$owner", 0, "i8", 2);
    ;
    for ([_]bool{ false, true }) |merge| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param $x i32) (param $y i32) (local $p i32)
            ,
            if (merge)
                \\ (local.set $p (global.get $short))
                \\ (if (i32.lt_u (local.get $x) (i32.const 5)) (then (local.set $p (global.get $row))))
            else
                \\ (local.set $p (select (global.get $short) (global.get $row) (i32.gt_u (local.get $x) (i32.const 4))))
            ,
            \\ (if (i32.ge_u (i32.const 4) (local.get $x)) (then
            \\   (drop (i32.load (local.get $p)))))
            \\ (if (i32.lt_u (local.get $y) (i32.const 5)) (then
            \\   (drop (i32.load (local.get $p)))))
            \\ (if (i32.ge_u (local.get $x) (i32.const 5)) (then
            \\   (drop (i32.load (local.get $p)))))))
        });
        const r = try checkedStorage(a, layout, module);
        try std.testing.expectEqual(3, r.sites.items.len);
        for (r.sites.items, 0..) |site, i| {
            try std.testing.expectEqual(@as(u32, 128), site.address_min);
            try std.testing.expectEqual(@as(u32, 128), site.address_max);
            try std.testing.expectEqual(i == 0, site.live_allocation);
            try std.testing.expectEqual(@as(usize, if (i == 1) 2 else 1), site.provenance.sources.len);
        }
    }
}

test "full-word nonzero must hold on entry and every edge of a bit scan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "walk") (param i64)
        \\   (if (i64.eqz (local.get 0)) (then return))
        \\   (loop $scan
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.ctz (local.get 0)))))
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.clz (local.get 0)))))
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.popcnt (local.get 0)))))
        \\     (local.set 0 (i64.and (local.get 0) (i64.sub (local.get 0) (i64.const 1))))
        \\     (br_if $scan (i64.ne (i64.const 0) (local.get 0)))))
        \\ (func (export "unconditional-entry") (param i64)
        \\   (loop $scan
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.ctz (local.get 0)))))
        \\     (br_if $scan (i64.ne (local.get 0) (i64.const 0)))))
        \\ (func (export "reassigned") (param i64 i64 i32)
        \\   (if (i64.eqz (local.get 0)) (then return))
        \\   (loop $scan
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.ctz (local.get 0)))))
        \\     (local.set 0 (local.get 1))
        \\     (br_if $scan (local.get 2))))
        \\ (func (export "high-word-only") (param i64)
        \\   (if (i64.eq (local.get 0) (i64.const 4294967296)) (then
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.ctz (local.get 0)))))
        \\     (drop (i32.load8_u (i32.ctz (i32.wrap_i64 (local.get 0)))))))
        \\   (if (i64.ne (local.get 0) (i64.const 4294967296)) (then
        \\     (drop (i32.load8_u (i32.wrap_i64 (i64.clz (local.get 0)))))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(8, sites.len);
    for (sites, [_]u32{ 63, 63, 64, 64, 64, 63, 32, 64 }) |site, high|
        try std.testing.expectEqual(high, site.address_max);
    try std.testing.expectEqual(1, sites[2].address_min);
}

test "only reachable branches contribute to normal return and local ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $choose (param $x i32) (result i32)
        \\  (if (local.get $x)
        \\   (then (return (i32.const 64)))
        \\   (else (block (return (i32.const 128)))))
        \\  (local.get $x))
        \\ (func (export "run") (param $x i32) (local $p i32)
        \\  (drop (i32.load (call $choose (local.get $x))))
        \\  (if (i32.const 1) (then (local.set $p (i32.const 8)))
        \\   (else (local.set $p (local.get $x))))
        \\  (drop (i32.load (local.get $p)))
        \\  (block $end
        \\   (br_if $end (i32.const 1))
        \\   (drop (i32.load (local.get $x)))
        \\   (local.set $p (local.get $x)))
        \\  (drop (i32.load (local.get $p)))
        \\  (if (local.get $x) (then (local.set $p (local.get $x))))
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    try std.testing.expectEqual(128, r.sites.items[0].address_max);
    try std.testing.expectEqual(8, r.sites.items[1].address_max);
    try std.testing.expectEqual(8, r.sites.items[3].address_max);
    try std.testing.expect(r.sites.items[4].status == .unproven);
}

test "conditional block exits keep complementary locals and include the taken edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param i32) (local $x i32) (local $y i32)
        \\ (local.set $x (i32.const 65532))
        \\ (block $join
        \\   (br_if $join (local.get 0))
        \\   (local.set $x (i32.const 0))
        \\   (local.set $y (i32.const 65531)))
        \\ (drop (i32.load (i32.add (local.get $x) (local.get $y))))
        \\ (drop (i32.load offset=1 (i32.add (local.get $x) (local.get $y))))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "conditional return ranges survive forwarding but require every possible return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 0)
        \\ (func $check (param $p i32) (param $n i32) (param $mode i32) (result i32)
        \\  (if (local.get $mode) (then (return
    ;
    const suffix =
        \\  )))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (i32.const 1))
        \\ (func $forward (param i32 i32 i32) (result i32)
        \\  (call $check (local.get 0) (local.get 1) (local.get 2)))
        \\ (func $run (export "run") (param $p i32) (param $n i32) (param $flag i32)
        \\  (if (i32.eqz (call $forward (local.get $p) (local.get $n) (local.get $flag)))
        \\   (then (memory.fill (local.get $p) (i32.const 0) (local.get $n)))
        \\   (else (memory.fill (local.get $p) (i32.const 0) (local.get $n))))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ "(i32.const 0)" ++ suffix, &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    var proven: usize = 0;
    var run_sites: usize = 0;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$run")) run_sites += 1;
        if (site.status == .unproven) continue;
        try std.testing.expectEqual(2, run_sites);
        try std.testing.expect(std.mem.eql(u8, site.function, "$run"));
        try std.testing.expect(!site.independent and !site.live_allocation);
        proven += 1;
    }
    try std.testing.expectEqual(1, proven);
    const mixed = try checkedModule(arena.allocator(), prefix ++ "(local.get $mode)" ++ suffix, &.{});
    for (mixed.sites.items) |site| try std.testing.expect(site.status == .unproven);
}

test "relational postconditions must survive all normal returns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $check (param i32 i32)
        \\  (if (i32.gt_u (i32.add (local.get 0) (local.get 1)) (i32.const 65532)) (then unreachable)))
        \\ (func $maybe (param i32 i32 i32)
        \\  (if (local.get 2) (then return))
        \\  (call $check (local.get 0) (local.get 1)))
        \\ (func $run (export "run") (param i32 i32 i32) (local $sum i32)
        \\  (local.set $sum (i32.add (local.get 0) (local.get 1)))
        \\  (call $maybe (local.get 0) (local.get 1) (local.get 2))
        \\  (drop (i32.load (local.get $sum)))
        \\  (call $check (local.get 0) (local.get 1))
        \\  (drop (i32.load (local.get $sum)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].independent);
}

test "array walk rejects zero, wrapping lengths and conditional counter updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "unchecked") (param $n i32) (local $p i32)
        \\  (local.set $p (call $take (i32.mul (local.get $n) (i32.const 16))))
        \\  (loop $again
        \\   (drop (v128.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 16)))
        \\   (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))
        \\ (func (export "conditional") (param $x i32) (local $n i32) (local $p i32)
        \\  (local.set $n (i32.const 4))
        \\  (local.set $p (call $take (i32.const 64)))
        \\  (loop $again
        \\   (drop (v128.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 16)))
        \\   (if (local.get $x) (then (local.set $n (i32.sub (local.get $n) (i32.const 1)))))
        \\   (br_if $again (local.get $n)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(!site.live_allocation);
}

test "multi-value blocks preserve result order across branch and fallthrough edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\  (func (export "run") (param $flag i32) (local $a i32) (local $b i32)
        \\   (block $pair (result i32 i32)
        \\    (i32.const 16) (i32.const -1)
        \\    (br_if $pair (local.get $flag)) drop drop
        \\    (i32.const 8) (i32.const 0))
        \\   (local.set $b) (local.set $a)
        \\   (drop (i32.load (local.get $a)))
        \\   (drop (i32.load (local.get $b)))))
    , &.{});
    try std.testing.expectEqual(16, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[1].independent);
}

test "all returns sharing a discriminator must fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $choose (param i32) (result i32 i32)
        \\  (if (local.get 0) (then (return (i32.const 1) (i32.const 65534))))
        \\  (i32.const 1) (i32.const 4))
        \\ (func (export "run") (param i32) (local i32)
        \\  (call $choose (local.get 0)) (local.set 1)
        \\  (if (then (drop (i32.load (local.get 1)))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status == .unproven);
}

test "affine byte offsets retain correlated operands on every predecessor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "65532", "65533" }, 0..) |limit, n| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 2)
            \\ (func (export "read") (param $branch i32) (param $x i32) (param $y i32) (result i32)
            \\   (local $base i32) (local $end i32)
            \\   (if (local.get $branch)
            \\     (then
            \\       (local.set $base (local.get $x))
            \\       (local.set $end (i32.add (local.get $x) (i32.const 8))))
            \\     (else
            \\       (local.set $base (local.get $y))
            \\       (local.set $end (i32.add (local.get $y) (i32.const
        ++ " " ++ limit ++ ")))))" ++
            \\   (i32.load (i32.sub (local.get $end) (local.get $base)))))
        , &.{});
        try std.testing.expectEqual(n == 0, r.sites.items[0].independent);
        try std.testing.expectEqual(n != 0, r.sites.items[0].status == .unproven);
    }
}
