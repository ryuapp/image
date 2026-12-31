const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a signed index difference may cross zero inside the original view" {
    const layout =
        \\wat.array(subject, "$bank", "$m", 64, "i8", 128);
        \\wat.view(subject, "$left", "$bank", 16, "i8", 32);
    ;
    const source =
        \\(module (memory $m 1)
        \\ (func (export "run") (param $i i32) (param $j i32)
        \\  (local $p i32) (local $delta i32)
        \\  (local.set $p (i32.add (global.get $left) (i32.const 8)))
        \\  (local.set $delta (i32.sub (i32.and (local.get $i) (i32.const 15)) (i32.and (local.get $j) (i32.const 7))))
        \\  (drop (i32.load (i32.add (local.get $p) (local.get $delta))))
        \\  (drop (i32.load (i32.add (local.get $delta) (local.get $p))))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, layout, source);
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(site.live_allocation);
    inline for (.{
        .{ "(i32.const 8)", "(i32.const 6)" },
        .{ "(i32.const 15)", "(i32.const 31)" },
        .{ "(global.get $left)", "(i32.const 80)" },
        .{ "(i32.const 7)", "(i32.const -1)" },
    }) |edit| {
        const variant = try std.mem.replaceOwned(u8, a, source, edit[0], edit[1]);
        const changed = try checkedStorage(a, layout, variant);
        for (changed.sites.items) |site| try std.testing.expect(!site.live_allocation);
    }
}

test "a raw integer on one path or a distinct object prevents a must-origin proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a,
        \\wat.array(subject, "$x", "0", 32, "i32", 2);
        \\wat.array(subject, "$y", "0", 40, "i32", 1);
    ,
        \\(module (memory 1)
        \\ (func (export "read") (param i32)
        \\   (drop (i32.load (select (global.get $x) (i32.const 32) (local.get 0))))
        \\   (drop (i32.load (select (global.get $x) (global.get $y) (local.get 0))))
        \\   (drop (i32.load (i32.mul (global.get $x) (i32.const 1))))
        \\   (drop (i32.load (i32.sub (i32.add (global.get $x) (global.get $y)) (i32.const 40))))
        \\   (drop (i32.load (select (global.get $x) (i32.add (global.get $x) (i32.const 4)) (local.get 0))))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items[0..4]) |site| try std.testing.expect(site.static_extent == null);
    for ([_]usize{ 0, 2, 3 }) |i| try std.testing.expect(!r.sites.items[i].live_allocation);
    try std.testing.expectEqual(2, r.sites.items[1].static_alternatives.len);
    try std.testing.expect(r.sites.items[1].live_allocation);
    try std.testing.expect(r.sites.items[4].live_allocation);
}

test "returned views bind formals to the originating call and preserve displacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 4);
        \\wat.array(subject, "$y", "0", 8192, "i32", 1);
    ,
        \\(module (memory 1)
        \\ (func $id (param i32) (result i32) (local.get 0))
        \\ (func $at (param i32 i32) (result i32)
        \\   (i32.add (call $id (local.get 0)) (local.get 1)))
        \\ (func (export "run") (param i32)
        \\   (drop (i32.load (call $at (global.get $x) (i32.and (local.get 0) (i32.const 12)))))
        \\   (drop (i32.load (call $at (global.get $y) (i32.const 4))))
        \\   (drop (i32.load (call $at (i32.const 128) (i32.const 0))))
        \\   (drop (i32.load (call $at (select (global.get $x) (i32.const 128) (local.get 0)) (i32.const 0))))
        \\   (drop (i32.load offset=4 (call $at (global.get $x) (i32.const 12))))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    for (r.sites.items[1..]) |site| try std.testing.expect(!site.live_allocation);
}

test "an empty null bulk operand cannot cover another invocation or an unrelated pointer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$src", "0", 64, "i8", 8);
        \\wat.array(subject, "$dst", "0", 192, "i8", 32);
    ,
        \\(module (memory 1)
        \\ (func $move (param i32 i32 i32)
        \\   (memory.copy (local.get 0) (local.get 1) (local.get 2)))
        \\ (func $bad (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func $unknown (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "run") (param i32)
        \\   (call $move (global.get $dst) (global.get $src) (i32.const 8))
        \\   (call $move (i32.const 0) (i32.const 0) (i32.const 0))
        \\   (call $bad (global.get $dst) (i32.const 8))
        \\   (call $bad (i32.const 0) (i32.and (local.get 0) (i32.const 1)))
        \\   (call $unknown (global.get $dst) (i32.const 8))
        \\   (call $unknown (i32.const 42) (i32.const 0))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(8, site.width_max);
        try std.testing.expectEqual(std.mem.eql(u8, site.function, "$move"), site.live_allocation);
    }
}

test "local allocation results require both a live birth and a confined SSA root" {
    for ([_][]const u8{ "(i32.const 0)", "(local.get $p)", "(global.set $saved (local.get $p)) (i32.const 0)" }, 0..) |tail, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func (export "consume") (result i32) (local $p i32)
            \\   (local.set $p (call $take (i32.const 32)))
            \\   (i32.store (i32.add (local.get $p) (i32.const 8)) (i32.const 5))
            ,
            tail,
            "))",
        });
        const r = try checkedModule(a, wat, &.{});
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation and site.birth != null);
        try std.testing.expectEqual(i == 0, site.local_reference != null);
        if (site.local_reference) |ref| try std.testing.expectEqual(.result, ref.kind);
    }
}

test "a relocated load supplies an index, not a second address origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$indices", "0", 512, "i8", 32);
        \\wat.array(subject, "$bytes", "0", 1024, "i8", 257);
        \\wat.access(subject, "$index", "$indices", "i32.load8_u", "0", 0);
    ,
        \\(module (memory 1)
        \\  (func (export "run") (param $i i32) (local $base i32)
        \\   (local.set $base (i32.add (global.get $bytes) (i32.and (local.get $i) (i32.const 1))))
        \\   (drop (i32.load8_u (i32.add (local.get $base) (call $index (i32.and (local.get $i) (i32.const 31))))))
        \\   (drop (i32.load8_u (i32.add (call $index (i32.const 0)) (local.get $base))))
        \\   (drop (i32.load16_u (i32.add (local.get $base) (call $index (i32.const 0)))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (global.get $indices))))
        \\   (drop (i32.load8_u (call $index (i32.const 0))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(9, sites.len);
    for ([_]usize{ 1, 3 }) |i| {
        const origin = sites[i].static_extent orelse return error.MissingIndex;
        try std.testing.expectEqual(1024, r.static_objects[origin].base);
        try std.testing.expect(sites[i].live_allocation);
    }
    for ([_]usize{ 5, 6, 8 }) |i| try std.testing.expect(!sites[i].live_allocation);
}

test "record positions survive callers, joins and loop-carried pointers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 508, "i32", 16, 5);
    ,
        \\(module (memory 1)
        \\ (func $read (param $p i32)
        \\   (drop (i64.load offset=12 (local.get $p)))
        \\   (drop (i64.load offset=13 (local.get $p))))
        \\ (func (export "visit") (param $n i32) (local $at i32)
        \\   (local.set $at (global.get $rows))
        \\   (loop $more
        \\     (call $read (local.get $at))
        \\     (local.set $at (i32.add (local.get $at) (i32.const 20)))
        \\     (br_if $more (i32.lt_u (local.get $at) (i32.const 788))))
        \\   (call $read (select (global.get $rows)
        \\     (i32.add (global.get $rows) (i32.mul (i32.and (local.get $n) (i32.const 7)) (i32.const 20)))
        \\     (local.get $n)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(!sites[1].live_allocation);
}

test "an unchanged choice remains the operand of its original maximum at joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $flag i32) (param $x i32) (param $y i32) (param $z i32) (local $m i32)
        \\  (if (local.get $flag) (then (local.set $x (local.get $z))))
        \\  (local.set $m (select (local.get $x) (local.get $y) (i32.gt_u (local.get $x) (local.get $y))))
        \\  (if (local.get $flag) (then nop))
        \\  (drop (i32.load (i32.div_u (i32.mul (local.get $x) (i32.const 300)) (local.get $m))))
        \\  (if (local.get $flag) (then (local.set $x (local.get $y))) (else (local.set $x (local.get $z))))
        \\  (drop (i32.load (i32.div_u (i32.mul (local.get $x) (i32.const 300)) (local.get $m))))))
    , &.{});
    try std.testing.expectEqual(300, r.sites.items[0].address_max);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "provenance traces distinct allocator calls through select, tuple and constant offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $pair (result i32 i32)
        \\  (call $take (i32.const 16)) (call $take (i32.const 32)))
        \\ (func $consume (param i32)
        \\  (drop (i32.load (i32.add (local.get 0) (i32.const 12)))))
        \\ (func (export "main") (param i32) (local i32 i32)
        \\  (call $pair) (local.set 2) (local.set 1)
        \\  (call $consume (select (local.get 1) (local.get 2) (local.get 0)))
        \\  (drop (i32.load (local.get 2)))))
    , &.{});
    try std.testing.expectEqual(2, r.allocation_sources.len);
    const a = r.sites.items[1].provenance;
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, a.sources);
    try std.testing.expectEqual(4, a.guaranteed_bytes.?);
    const b = r.sites.items[0].provenance;
    try std.testing.expectEqualSlices(u32, &.{1}, b.sources);
    try std.testing.expectEqual(32, b.guaranteed_bytes.?);
}

test "return provenance pairs wrappers with actual callers and rejects overwritten fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $id (param i32) (result i32) (local.get 0))
        \\ (func $pass (param i32) (result i32) (call $id (local.get 0)))
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (call $pass (call $take (i32.const 24))))
        \\   (drop (call $pass (local.get 0)))
        \\   (i32.store (i32.const 32) (local.get 1))
        \\   (drop (i32.load (i32.load (i32.const 32))))
        \\   (i32.store8 (i32.const 33) (i32.const 0))
        \\   (drop (i32.load (i32.load (i32.const 32))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(24, sites[2].provenance.guaranteed_bytes.?);
    try std.testing.expect(!sites[2].provenance.external);
    try std.testing.expect(sites[5].provenance.loaded and sites[5].provenance.sources.len == 0);
}

test "provenance keeps competing callers and stops at loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $consume (param i32) (drop (i32.load (local.get 0))))
        \\ (func (export "main") (param i32)
        \\  (call $consume (call $take (i32.const 16)))
        \\  (call $consume (local.get 0))
        \\  (call $consume (i32.load (i32.const 0)))))
    , &.{});
    const info = r.sites.items[1].provenance;
    try std.testing.expect(info.external and info.loaded and info.sources.len == 1);
    try std.testing.expectEqual(2, info.frontier.len);
    for (info.frontier) |leaf| switch (leaf.kind) {
        .external => try std.testing.expectEqual(.parameter, leaf.location),
        .load => try std.testing.expectEqual(.instruction, leaf.location),
        else => return error.UnexpectedLeaf,
    };
    try std.testing.expect(info.guaranteed_bytes == null);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "provenance widens cyclic pointer travel and cannot revive an expired allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "main") (param i32) (local i32)
        \\  (local.set 1 (call $take (i32.const 32)))
        \\  (call $reset)
        \\  (drop (i32.load (local.get 1)))
        \\  (loop $l (drop (i32.load (local.get 1)))
        \\    (local.set 1 (i32.add (local.get 1) (i32.const 4)))
        \\    (br_if $l (local.get 0)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expect(!sites[0].live_allocation);
    try std.testing.expectEqual(32, sites[0].provenance.guaranteed_bytes.?);
    try std.testing.expect(sites[1].provenance.uncertain_offset);
    try std.testing.expect(sites[1].provenance.guaranteed_bytes == null);
}

test "postconditions of checked arguments apply to the original wrapping expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $check (param i32)
        \\  (if (i32.ge_u (local.get 0) (i32.const 65536)) (then unreachable)))
        \\ (func (export "run") (param i32 i32)
        \\  (call $check (i32.add (local.get 0) (local.get 1)))
        \\  (drop (i32.load8_u (i32.add (local.get 0) (local.get 1))))
        \\  (drop (i32.load8_u offset=1 (i32.add (local.get 0) (local.get 1))))
        \\  (drop (i32.load8_u (local.get 0)))))
    , &.{});
    const first = r.sites.items[0];
    // The wrapped sum itself is now projected before the solver.
    // The adjacent byte still requires the original guarded SMT term.
    try std.testing.expect(first.independent);
    try std.testing.expectEqual(65535, first.address_max);
    const adjacent = r.sites.items[1];
    try std.testing.expect(adjacent.independent_query != null);
    const formula = r.queries.keys()[adjacent.independent_query.?];
    try std.testing.expect(std.mem.indexOf(u8, formula, "bvule (bvadd x0 x1) (_ bv65535 32)") != null);
    for (r.sites.items[1..]) |site| try std.testing.expect(!site.independent);
}

test "partial, uncertain and subsequently overwritten copies lose pointer identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32)
        \\  (i32.store (i32.const 0) (call $take (i32.const 12)))
        \\  (memory.copy (i32.const 16) (i32.const 0) (i32.const 3))
        \\  (drop (i32.load (i32.load (i32.const 16))))
        \\  (memory.copy (i32.const 32) (i32.const 0) (local.get $n))
        \\  (drop (i32.load (i32.load (i32.const 32))))
        \\  (memory.copy (i32.const 48) (i32.const 0) (i32.const 4))
        \\  (i32.store8 (i32.const 49) (i32.const 0))
        \\  (drop (i32.load (i32.load (i32.const 48))))))
    , &.{});
    for (r.sites.items) |site| try std.testing.expect(!site.live_allocation);
}

test "returning through a relay preserves old and newly assigned origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $publish (param $p i32) (param $flag i32)
        \\   (if (local.get $flag) (then (global.set $slot (local.get $p)))))
        \\ (func $pass (param i32) (result i32) (local.get 0))
        \\ (func $relay (param i32 i32) (call $publish (call $pass (local.get 0)) (local.get 1)))
        \\ (func (export "run") (param i32)
        \\  (global.set $slot (call $take (i32.const 12)))
        \\  (call $relay (call $take (i32.const 16)) (local.get 0))
        \\  (drop (i32.load offset=8 (global.get $slot)))
        \\  (drop (i32.load offset=12 (global.get $slot)))
        \\  (call $reset)
        \\  (drop (i32.load (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "a nonzero disjunction needs all terms to vanish on the excluded pointer edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "$m", 128, "i8", 8);
        \\wat.array(subject, "$b", "$n", 128, "i8", 8);
    ,
        \\(module (memory $m 1) (memory $n 1)
        \\ (func (export "run") (param i32 i32 i32) (local $p i32) (local $x i32) (local $y i32)
        \\   (local.set $p (global.get $b))
        \\   (if (local.get 0) (then
        \\     (local.set $p (global.get $a))
        \\     (local.set $x (local.get 1))
        \\     (local.set $y (local.get 2))))
        \\   (if (i32.and (local.get 1) (i32.ne (i32.or (local.get $x) (local.get $y)) (i32.const 0)))
        \\     (then (drop (i32.load $m (local.get $p)))))
        \\   (if (i32.or (local.get $x) (local.get 2))
        \\     (then (drop (i32.load $m (local.get $p)))))
        \\   (local.set $y (i32.const 1))
        \\   (if (i32.or (local.get $x) (local.get $y))
        \\     (then (drop (i32.load $m (local.get $p)))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, [_]bool{ true, false, false }) |site, live| try std.testing.expectEqual(live, site.live_allocation);
}

test "record position survives a returned pointer with multiple possible rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$table", "0", 1024, "i8", 3, 15);
    ,
        \\(module (memory 1)
        \\ (func $field (param i32) (result i32)
        \\   (i32.add (local.get 0) (i32.const 4)))
        \\ (func (export "run") (param i32) (local $row i32)
        \\   (local.set $row (select (i32.const 15) (i32.const 0) (local.get 0)))
        \\   (drop (i32.load (call $field (i32.add (local.get $row) (global.get $table)))))
        \\   (drop (i32.load offset=8 (call $field (i32.add (local.get $row) (global.get $table)))))
        \\   (drop (call $field (local.get 0)))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    // Both reads fit the table, but the second crosses a record boundary.
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "distinct stored origins must all survive the transfer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (0..3) |variant| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func (export "run") (param i32)
            \\   (if (local.get 0)
            \\     (then (i32.store (i32.const 32) (call $take (i32.const 24))))
            \\     (else (i32.store (i32.const 32)
        ++ (if (variant == 1) " (local.get 0)" else " (call $take (i32.const 4))") ++
            \\      )
        ++ (if (variant == 2) " (call $reset)" else "") ++
            \\      ))
            \\   (drop (i32.load (i32.load (i32.const 32))))))
        , &.{});
        try std.testing.expectEqual(variant == 0, r.sites.items[3].live_allocation);
    }
}

test "a terminal pointer may retreat inside its own live allocation only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $end (param i32) (result i32) (i32.add (local.get 0) (i32.const 16)))
        \\ (func (export "run") (param i32) (local $p i32)
        \\   (local.set $p (call $end (call $take (i32.const 16))))
        \\   (drop (i32.load (i32.sub (local.get $p) (i32.const 4))))
        \\   (drop (i32.load (i32.sub (local.get $p) (i32.const 3))))
        \\   (drop (i32.load offset=1 (i32.sub (local.get $p) (i32.const 17))))
        \\   (drop (i32.load (i32.sub (local.get $p) (select (i32.const 4) (i32.const 17) (local.get 0)))))
        \\   (call $reset)
        \\   (drop (i32.load (i32.sub (local.get $p) (i32.const 4))))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0, site.live_allocation);
}

test "strided reservations bind caller count, origin and epoch across repeated calls" {
    const cases = [_]struct { length: []const u8 = "(local.get $n)", setup: []const u8 = "", after: []const u8 = "", extra: []const u8 = "", offset: []const u8 = "4", ok: bool = false }{
        .{ .ok = true },
        .{ .length = "(local.get $other)" },
        .{ .length = "(i32.sub (local.get $n) (i32.const 1))" },
        .{ .after = "(call $resize (i32.const 8))" },
        .{ .after = "(global.set $base (i32.const 160))" },
        .{ .setup = "(local.set $p (i32.add (local.get $p) (i32.const 1)))" },
        .{ .extra = "(func (export \"other\") (call $visit (i32.const 8) (i32.const 1)))" },
        .{ .offset = "5" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32)
            \\   (loop $row (drop (i32.load offset=
            ,
            case.offset,
            \\ (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))))
            \\     (br_if $row (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (param $other i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 7)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.shl (local.get $n) (i32.const 2))))
            \\   (call $check (local.get $p) (i32.shl
            ,
            case.length,
            " (i32.const 3)))",
            case.setup,
            \\   (loop $again (call $visit (local.get $p) (local.get $n))
            ,
            case.after,
            \\     (br_if $again (local.tee $x (i32.shr_u (local.get $x) (i32.const 1))))))
            ,
            case.extra,
            ")",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(case.ok, r.sites.items[0].flex_extents.len != 0);
    }
}

test "record walks keep pointer and count paired across forwarding calls and empty arrays" {
    const cases = [_]struct {
        guard: []const u8 = "(br_if $end (i32.ge_u (local.get $i) (local.get $n)))",
        before: []const u8 = "",
        extra: []const u8 = "",
        valid: bool = false,
    }{
        .{ .valid = true },
        .{ .guard = "" },
        .{ .guard = "(br_if $end (i32.gt_u (local.get $i) (local.get $n)))" },
        .{ .before = "(call $resize (i32.const 8))" },
        .{ .before = "(local.set $p (i32.add (local.get $p) (i32.const 1)))" },
        .{ .extra = "(call $relay (local.get $other) (local.get $p))" },
        .{ .extra = "(call $relay (local.get $n) (i32.const 8))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32)
            \\   (block $end (loop $row
            ,
            case.guard,
            \\     (drop (i32.load offset=4 (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))))
            \\     (br_if $row (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))))
            \\ (func $inner (param i32 i32) (call $visit (local.get 1) (local.get 0)))
            \\ (func $relay (param $n i32) (param $p i32)
            ,
            case.before,
            \\   (call $inner (local.get $n) (local.get $p)))
            \\ (func (export "run") (param $x i32) (local $other i32) (local $n i32) (local $p i32)
            \\   (local.set $other (i32.and (local.get $x) (i32.const 63)))
            \\   (local.set $n (i32.and (local.get $x) (i32.const 7)))
            \\   (local.set $p (i32.add (global.get $base) (i32.shl (local.get $n) (i32.const 2))))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $relay (local.get $n) (local.get $p))
            ,
            case.extra,
            "))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "a clamped pointer needs both the array floor and a common last element" {
    const Case = struct { first: []const u8 = "(i32.add (local.get $p) (i32.and (local.get $x) (i32.const 127)))", tail: []const u8 = "1", cmp: []const u8 = "i32.gt_u", valid: bool = false };
    for ([_]Case{
        .{ .valid = true },
        .{ .tail = "0" },
        .{ .first = "(i32.const 0)" },
        .{ .first = "(i32.add (local.get $p) (local.get $x))" },
        .{ .cmp = "i32.gt_s" },
        .{ .cmp = "i32.lt_u" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $visit (param $p i32) (param $n i32) (param $x i32)
            \\   (local $last i32) (local $cursor i32) (local $i i32)
            \\   (local.set $last (i32.add (local.get $p) (i32.shl (i32.sub (local.get $n) (i32.const
            ,
            " ",
            case.tail,
            ")) (i32.const 3)))) (local.set $cursor ",
            case.first,
            ")",
            " (loop $rows (if (",
            case.cmp,
            \\ (local.get $cursor) (local.get $last)) (then (local.set $cursor (local.get $last))))
            \\     (drop (i64.load (local.get $cursor)))
            \\     (local.set $cursor (i32.add (local.get $cursor) (i32.const 8)))
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $visit (local.get $p) (local.get $n) (local.get $x))))
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "conditional pointer steps fit only within the reserved stride and a bounded iteration count" {
    const Case = struct { step: []const u8 = "8", advance: []const u8 = "1", extra: []const u8 = "", shift: []const u8 = "3", valid: bool = false };
    for ([_]Case{
        .{ .valid = true },
        .{ .step = "9" },
        .{ .advance = "0" },
        .{ .shift = "2" },
        .{ .extra = "(local.set $p (i32.add (local.get $p) (i32.const 1)))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32) (local $flag i32)
            \\   (loop $rows
            \\     (if (local.get $i) (then (local.set $flag (i32.const 1))
            ,
            case.extra,
            "))",
            \\     (drop (i64.load (local.get $p)))
            \\     (if (local.get $flag) (then (local.set $p (i32.add (local.get $p) (i32.const
            ,
            " ",
            case.step,
            ")))))",
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const
            ,
            " ",
            case.advance,
            "))) (local.get $n)))))",
            \\ (func (export "run") (param $x i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const
            ,
            " ",
            case.shift,
            "))) (call $visit (local.get $p) (local.get $n))))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "an arena identity requires a live epoch and the original request length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $run (export "run") (param $n i32) (param $m i32) (local $p i32)
        \\   (local.set $p (call $take (local.get $n)))
        \\   (memory.fill (local.get $p) (i32.const 1) (local.get $n))
        \\   (call $check (local.get $p) (local.get $m))
        \\   (memory.fill (local.get $p) (i32.const 1) (local.get $m))
        \\   (call $reset)
        \\   (call $check (local.get $p) (local.get $n))
        \\   (memory.fill (local.get $p) (i32.const 1) (local.get $n))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].birth != null);
    try std.testing.expect(r.sites.items[1].birth == null);
    try std.testing.expect(r.sites.items[2].birth == null);
}

test "span candidates use the checked memory and do not invent an allocator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $one 1) (memory $two 1)
        \\ (func $check (param i32 i32 i32)
        \\  (if (i32.gt_u (local.get 0) (local.get 2)) (then unreachable))
        \\  (if (i32.gt_u (local.get 1) (i32.sub (local.get 2) (local.get 0))) (then unreachable)))
        \\ (func $limit (result i32) (i32.shl (memory.size $one) (i32.const 16)))
        \\ (func $view (param i32 i32)
        \\   (call $check (local.get 0) (local.get 1) (call $limit)))
        \\ (func (export "run") (param i32 i32)
        \\  (call $view (local.get 0) (local.get 1))
        \\  (drop (i32.load $one (local.get 0)))
        \\  (drop (i32.load $two (local.get 0)))
        \\  (drop (i32.load $one (i32.const 80)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(1, sites[0].provenance.reservations.len);
    try std.testing.expect(r.reservation_sources[sites[0].provenance.reservations[0]].kind == .check);
    try std.testing.expectEqual(0, sites[1].provenance.reservations.len);
    const c = try r.safetyCounts();
    try std.testing.expectEqual(1, c.without_candidate.range_reference);
    try std.testing.expectEqual(1, c.without_candidate.fixed_address);
    try std.testing.expectEqual(1, c.without_candidate.other);
    try std.testing.expectEqual(0, c.with_candidate_source);
    try std.testing.expectEqual(0, c.within_live_extent);
}

test "alternative record origins preserve per-call stride but reject crossing a row" {
    for ([_][]const u8{ "16", "15" }, 0..) |stride, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $addr (param i32 i32 i32) (result i32)
            \\  (i32.add (local.get 0) (i32.mul (local.get 1) (local.get 2))))
            \\ (func $select (param i32) (result i32)
            \\  (if (i32.lt_u (local.get 0) (i32.const 3))
            \\   (then (return (call $addr (global.get $records) (i32.const
            ,
            " ",
            stride,
            \\) (local.get 0)))))
            \\  (global.get $fallback))
            \\ (func (export "get") (param i32)
            \\  (drop (v128.load (call $select (local.get 0))))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$records", "0", 160, "i8", 3, 16);
            \\wat.array(subject, "$fallback", "0", 258, "i8", 16);
        , body);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "widened byte offsets retain allocation candidates without proving a span" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "i64.add", "i64.sub" }) |op| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func (export "read") (param i32) (result i32)
            \\  (i32.load (i32.wrap_i64 (
        ++ op ++
            \\   (i64.extend_i32_u (call $take (i32.const 16)))
            \\   (i64.extend_i32_u (local.get 0)))))))
        , &.{});
        const site = r.sites.items[0];
        try std.testing.expectEqual(1, site.provenance.sources.len);
        try std.testing.expect(site.provenance.uncertain_offset);
        try std.testing.expect(!site.live_allocation);
    }
}

test "a checked cyclic pointer implies a physical floor on its nonzero arm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $a (mut i32) (i32.const 0))
        \\ (global $b (mut i32) (i32.const 0))
        \\ (func (export "seed") (param i32)
        \\   (call $check (local.get 0) (i32.const 16))
        \\   (global.set $a (local.get 0)))
        \\ (func (export "forward") (global.set $b (global.get $a)))
        \\ (func (export "back") (global.set $a (global.get $b)))
        \\ (func (export "read") (local $p i32)
        \\   (local.set $p (global.get $b))
        \\   (if (i32.ge_u (local.get $p) (i32.const 65532)) (then
        \\     (drop (i32.load (i32.const 131068)))))
        \\   (drop (i32.load (i32.const 131068)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(2, r.sites.items[0].known_pages);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "completed ranges cover counted walks only in the original memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const start =
        \\(module (memory 1) (memory $other 1)
        \\ (func (export "run") (param $p i32) (param $n i32)
        \\  (if (i32.eqz (local.get $n)) (then return))
    ;
    const end =
        \\  (memory.fill (local.get $p) (i32.const 0) (i32.shl (local.get $n) (i32.const 2)))
        \\  (loop
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load $other (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if 0 (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    ;
    const r = try checkedModule(arena.allocator(), start ++
        \\  (if (i32.gt_u (local.get $n) (i32.const 8192)) (then return))
    ++ end, &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i == 1, site.status == .dominated);
        try std.testing.expect(!site.live_allocation and !site.independent);
    }
    const wrapping = try checkedModule(arena.allocator(), start ++ end, &.{});
    try std.testing.expect(wrapping.sites.items[1].status == .unproven);
}

test "conditional growth follows the original selector across a call and every exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param i32)
        \\  (if (local.get 0) (then (drop (i32.load (i32.const 131068))))))
        \\ (func $run (export "run") (param $flag i32) (param $other i32)
        \\  (if (local.get $flag) (then (call $reserve (i32.const 131072))))
        \\  (call $read (local.get $flag))
        \\  (if (local.get $flag)
        \\   (then (drop (i32.load (i32.const 131068))))
        \\   (else (drop (i32.load (i32.const 131068)))))
        \\  (local.set $flag (local.get $other))
        \\  (if (local.get $flag) (then (drop (i32.load (i32.const 131068))))))
        \\ (func (export "skip") (param i32 i32)
        \\  (if (local.get 0) (then nop)
        \\   (else (br_if 0 (local.get 1)) (call $reserve (i32.const 131072))))
        \\  (if (i32.eqz (local.get 0)) (then (drop (i32.load (i32.const 131068)))))))
    , &.{});
    var run: usize = 0;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) {
            try std.testing.expect(site.independent);
        } else if (std.mem.eql(u8, site.function, "$run")) {
            try std.testing.expectEqual(run == 0, site.independent);
            run += 1;
        } else try std.testing.expect(!site.independent);
    }
    try std.testing.expectEqual(3, run);
}

test "branch joins recover the chosen value only under the original condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1) (global $ptr (mut i32) (i32.const 0))
        \\  (func (export "run") (param $flag i32) (param $other i32) (local $p i32) (local $q i32)
        \\   (if (local.get $flag)
        \\    (then (local.set $p (i32.const 8)) (global.set $ptr (i32.const -1)))
        \\    (else (local.set $p (i32.const -1)) (global.set $ptr (i32.const 16))))
        \\   (local.set $q (select (i32.const 12) (i32.const -1) (local.get $flag)))
        \\   (if (local.get $flag)
        \\    (then (drop (i32.load (local.get $p))) (drop (i32.load (local.get $q))))
        \\    (else (drop (i32.load (global.get $ptr)))))
        \\   (local.set $flag (local.get $other))
        \\   (if (local.get $flag) (then (drop (i32.load (local.get $p)))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, true, true, false }) |site, expected|
        try std.testing.expectEqual(expected, site.independent);
}

test "invocation masks filter only the formal inputs that cannot reach a use" {
    const layout =
        \\wat.array(subject, "$large", "0", 1024, "i32", 8);
        \\wat.array(subject, "$other", "0", 2048, "i32", 4);
        \\wat.array(subject, "$small", "0", 128, "i32", 1);
    ;
    for ([_][]const u8{ "(i32.const 0)", "(local.get $run)" }, 0..) |run, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $forward (param $q i32) (result i32) (local.get $q))
            \\ (func $maybe (param $p i32) (param $active i32)
            \\   (if (local.get $active) (then (drop (i32.load offset=12 (call $forward (local.get $p))))))
            \\   (drop (i32.load offset=12 (local.get $p))))
            \\ (func (export "dispatch") (param $run i32)
            \\   (call $maybe (global.get $large) (i32.const 1))
            \\   (call $maybe (global.get $other) (i32.const 1))
            \\   (call $maybe (global.get $small)
            ,
            run,
            \\  )))
        });
        const r = try checkedStorage(a, layout, wat);
        const sites = r.sites.items;
        try std.testing.expectEqual(2, sites.len);
        for (sites) |site| try std.testing.expectEqual(3, site.provenance.sources.len);
        try std.testing.expectEqual(i == 0, sites[0].live_allocation);
        if (i == 0) try std.testing.expectEqual(2, sites[0].static_alternatives.len);
        try std.testing.expect(!sites[1].live_allocation);
    }
}
