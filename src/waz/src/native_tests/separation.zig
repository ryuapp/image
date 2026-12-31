const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a returned table can be lent only on paths disjoint from publication" {
    for ([_][]const u8{
        "(return (i32.const 0))",
        "(return (local.get $p))",
        "(br $again)",
        "(global.set $out (local.get $p)) (return (i32.const 0))",
    }, 0..) |action, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $write (param i32) (i32.store (local.get 0) (i32.const 1)))
            \\ (func $relay (param i32) (call $write (local.get 0)))
            \\ (func (export "run") (param $n i32) (result i32) (local $p i32)
            \\   (local.set $p (global.get $tab))
            \\   (loop $again
            \\     (if (local.get $n) (then
            \\       (local.set $n (i32.sub (local.get $n) (i32.const 1)))
            \\       (call $relay (local.get $p))
            ,
            action,
            \\     )))
            \\   (local.get $p)))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(i == 0, site.reference_owners.len != 0);
        try std.testing.expectEqual(i == 0, site.borrows.len != 0);
    }
}

test "storing a cursor distance keeps separate uses and displacement dependencies" {
    inline for ([_]struct { capture: []const u8 = "", escaped: bool = false }{
        .{},
        .{ .capture = "(global.set $saved (local.get $p))", .escaped = true },
        .{ .capture = "(i32.store (i32.const 4) (local.get $p))", .escaped = true },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$base", "0", 1024, "i8", 256);
            \\wat.array(subject, "$field", "0", 128, "i8", 32);
        ,
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func (export "run") (param $cond i32) (result i32) (local $p i32) (local $q i32) (local $n i32)
            \\ (local.set $p (global.get $base))
            \\ (local.set $q (global.get $field))
            \\ (i32.store (local.get $p) (i32.const 1))
            \\ (i32.store (local.get $q) (i32.const 2))
            \\ (local.set $n (i32.sub (i32.add (local.get $p) (local.get $q)) (global.get $base)))
            \\ (global.set $saved (local.get $n))
        ++ case.capture ++
            \\ (if (local.get $cond) (then (return (local.get $n))))
            \\ (i32.and (local.get $n) (i32.const 255))))
        );
        try std.testing.expectEqual(!case.escaped, r.sites.items[0].local_reference != null);
        try std.testing.expect(r.sites.items[1].local_reference == null);
    }
}

test "static object sets separate copies across holes only if no object is common" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$left", "0", 128, "i8", 8);
        \\wat.array(subject, "$gap", "0", 256, "i8", 8);
        \\wat.array(subject, "$right", "0", 384, "i8", 8);
    ,
        \\(module (memory 1)
        \\ (func (export "copy") (param $a i32) (param $b i32)
        \\   (memory.copy (select (global.get $left) (global.get $right) (local.get $a))
        \\     (global.get $gap) (i32.const 8))
        \\   (memory.copy (select (global.get $left) (global.get $right) (local.get $a))
        \\     (select (global.get $gap) (global.get $right) (local.get $b)) (i32.const 8))))
    );
    const c = try r.safetyCounts();
    try std.testing.expectEqual(2, c.copies);
    try std.testing.expectEqual(1, c.disjoint_copies);
    try std.testing.expectEqual(1, c.copies_separated_by_object);
    try std.testing.expectEqual(2, c.pairs_separated_by_object);
}

test "loop call results keep their separate numeric envelopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $choose (param i32) (result i32 i32)
        \\ (local.get 0) (i32.const 80))
        \\(func $run (export "run") (param $x i32) (local $a i32) (local $b i32)
        \\ (loop
        \\  (drop (i32.load (local.get $a)))
        \\  (drop (i32.load (local.get $b)))
        \\  (call $choose (local.get $x))
        \\  (local.set $a)
        \\  (local.set $b)
        \\  (br_if 0 (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(80, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "separated store ranges retain holes across modular multiplication" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wat =
        \\(module (memory 1)
        \\(global $which (mut i32) (i32.const 0))
        \\(func $run (export "run") (param i32)
        \\ (drop (i32.load (i32.mul (global.get $which) (i32.const 65539))))
        \\ (drop (i32.load offset=3 (i32.mul (global.get $which) (i32.const 65539))))
        \\ (if (local.get 0)
        \\   (then (global.set $which (i32.const 65534)))
        \\   (else (global.set $which (i32.const 0))))))
    ;
    const report = try checkedModule(arena.allocator(), wat, &.{});
    try std.testing.expectEqual(2, report.sites.items.len);
    const query = report.queries.keys()[report.sites.items[0].independent_query.?];
    try std.testing.expect(std.mem.indexOf(u8, query, "(or (and (bvugt end ") != null);
    try std.testing.expect(std.mem.indexOf(u8, query, "(= x0 (_ bv0 32))") != null);
    try std.testing.expect(std.mem.indexOf(u8, query, "(= x0 (_ bv65534 32))") != null);
    try std.testing.expect(report.sites.items[1].status == .unproven);
}

test "dynamic memory ranges rebind their address and length to separate fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)(memory 1)
        \\(func $inspect (param i32) (memory.fill 1 (i32.load (local.get 0)) (i32.const 0) (i32.load offset=4 (local.get 0))))
        \\(func $run (export "run") (param i32)
        \\ (call $inspect (local.get 0))
        \\ (memory.fill 1 (i32.load (local.get 0)) (i32.const 0) (i32.load offset=4 (local.get 0)))))
    , &.{});
    var last: ?usize = null;
    for (r.sites.items, 0..) |site, i| {
        if (std.mem.eql(u8, site.function, "$run")) last = i;
    }
    const access = r.sites.items[last orelse return error.MissingAccess];
    try std.testing.expect(access.status == .dominated);
    try std.testing.expect(!access.independent);
}

test "disjoint residues survive a call and only extend completed accesses to the nearest possible boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $visit (param i32)
        \\   (drop (i32.load8_u (local.get 0)))
        \\   (drop (i32.load8_u offset=46 (local.get 0)))
        \\   (drop (i32.load8_u offset=47 (local.get 0))))
        \\ (func (export "run") (param i32 i32)
        \\   (call $visit (i32.add (i32.and (local.get 0) (i32.const -64))
        \\      (select (i32.const 1) (i32.const 17) (local.get 1))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(.unproven, sites[0].status);
    try std.testing.expectEqual(.dominated, sites[1].status);
    try std.testing.expect(!sites[1].independent);
    try std.testing.expectEqual(.unproven, sites[2].status);
}

test "two returned addresses keep separate call chains and displacements through a merge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $id (param i32) (result i32) (local.get 0))
        \\ (func $inner (param i32) (result i32) (call $id (local.get 0)))
        \\ (func $outer (param i32) (result i32) (call $inner (local.get 0)))
        \\ (func (export "run") (param i32) (local i32 i32 i32)
        \\   (local.set 1 (call $outer (call $take (i32.const 8))))
        \\   (local.set 2 (call $outer (call $take (i32.const 48))))
        \\   (local.set 3 (call $outer (local.get 0)))
        \\   (drop (i32.load (select (local.get 1) (i32.add (local.get 2) (i32.const 44)) (local.get 0))))
        \\   (drop (i32.load (select (local.get 1) (local.get 3) (local.get 0))))))
    , &.{});
    const both = r.sites.items[0].provenance;
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, both.sources);
    try std.testing.expectEqual(4, both.guaranteed_bytes.?);
    try std.testing.expect(!both.external);
    const mixed = r.sites.items[1].provenance;
    try std.testing.expect(mixed.external);
    try std.testing.expectEqual(null, mixed.guaranteed_bytes);
}

test "guarded reads intersect separate writer ranges without leaking across arms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32)
        \\  (if (local.get 0)
        \\   (then (global.set $slot (i32.const 8)))
        \\   (else (global.set $slot (i32.const 131072)))))
        \\ (func (export "run")
        \\  (if (i32.ne (global.get $slot) (i32.const 131072))
        \\   (then (drop (i32.load offset=32 (global.get $slot))))
        \\   (else (drop (i32.load offset=32 (global.get $slot)))))
        \\  (drop (i32.load offset=64 (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(8, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(!r.sites.items[2].independent);
}

test "a reverse index pays its bias separately for every destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 128, "i32", 4);
        \\wat.array(subject, "$b", "0", 256, "i32", 8);
    , checkedAllocatorModule ++
        \\ (func $read (param $p i32) (param $n i32)
        \\   (drop (i32.load (i32.sub (i32.add (local.get $p) (local.get $n)) (i32.const 4))))
        \\   (drop (i32.load (i32.sub (i32.add (local.get $p) (local.get $n)) (i32.const 5))))
        \\   (drop (i32.load offset=1 (i32.sub (i32.add (local.get $p) (local.get $n)) (i32.const 4)))))
        \\ (func (export "run") (param i32)
        \\   (call $read (select (global.get $a) (global.get $b) (local.get 0))
        \\     (i32.add (i32.and (local.get 0) (i32.const 12)) (i32.const 4)))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expectEqual(2, r.sites.items[0].static_alternatives.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "address hypotheses separate offset dependencies from alternative pointer roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "$m", 128, "i8", 128);
        \\wat.array(subject, "$bias", "$n", 16, "i8", 8);
        \\wat.array(subject, "$foreign", "$n", 128, "i8", 128);
    ,
        \\(module (memory $m 1) (memory $n 1)
        \\ (func $pos (param i32) (result i32)
        \\   (i32.add (local.get 0) (global.get $rows)))
        \\ (func (export "run") (param i32) (local $i i32)
        \\   (local.set $i (select (global.get $bias) (i32.const 24) (local.get 0)))
        \\   (drop (i32.load $m (call $pos (local.get $i))))
        \\   (drop (i32.load $m (select (global.get $rows) (global.get $foreign) (local.get 0))))
        \\   (drop (i32.load $m (i32.add (select (global.get $rows) (global.get $foreign) (local.get 0)) (local.get $i))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    const site = r.sites.items[0];
    try std.testing.expect(site.live_allocation);
    try std.testing.expectEqualStrings("$rows", r.static_objects[site.static_extent.?].name);
    for (r.sites.items[1..]) |s| try std.testing.expect(!s.live_allocation);
}

test "byte demands separate only disjoint accesses to one moving array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$items", "$base", 8, "i8", 64);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $addr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $put (param i32) (i32.store offset=4 (call $addr (local.get 0)) (i32.const 1)))
        \\ (func (export "run") (param i32 i32)
        \\   (global.set $base (i32.and (local.get 0) (i32.const 255)))
        \\   (call $check (global.get $base) (i32.const 72))
        \\   (call $put (i32.add (global.get $items) (select (i32.const 0) (i32.const 4) (local.get 1))))
        \\   (drop (i32.load offset=12 (call $addr (global.get $items))))
        \\   (drop (i32.load offset=11 (call $addr (global.get $items))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(1, site.relative_spans.len);
        const span = site.relative_spans[0];
        if (site.write) {
            try std.testing.expectEqual(12, span.start);
            try std.testing.expectEqual(20, span.end);
        } else {
            try std.testing.expectEqual(8 + site.offset, span.start);
            try std.testing.expectEqual(12 + site.offset, span.end);
        }
    }
    const c = try r.safetyCounts();
    try std.testing.expectEqual(2, c.distinct_site_pairs_with_write);
    try std.testing.expectEqual(1, c.pairs_separated_by_subrange_while_live);
    // The second pair overlaps spatially, but its two address expressions
    // cannot be active together.
    try std.testing.expectEqual(1, c.pairs_separated_by_stack);
    try std.testing.expectEqual(2, c.additional_pairs_separate_while_live);
}

test "a movable array separates repeated fields even when absolute addresses are unaligned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$items", "$base", 7, "i8", 1024);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $addr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func (export "run") (param i32 i32 i32) (local $p i32)
        \\   (global.set $base (i32.and (local.get 0) (i32.const 4095)))
        \\   (call $check (global.get $base) (i32.const 1031))
        \\   (i32.store offset=4 (call $addr (i32.add (global.get $items)
        \\     (i32.shl (i32.and (local.get 1) (i32.const 7)) (i32.const 7)))) (i32.const 1))
        \\   (local.set $p (call $addr (i32.add (global.get $items)
        \\     (i32.mul (i32.and (local.get 2) (i32.const 7)) (i32.const 128)))))
        \\   (drop (i32.load offset=68 (local.get $p)))
        \\   (drop (i32.load offset=7 (local.get $p)))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(1, site.relative_spans.len);
        const phase = site.relative_spans[0].phase;
        try std.testing.expectEqual(7, phase.bits);
        try std.testing.expectEqual(7 + site.offset, phase.residue);
    }
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(2, counts.distinct_site_pairs_with_write);
    try std.testing.expectEqual(0, counts.disjoint_site_pairs);
    try std.testing.expectEqual(1, counts.pairs_separated_by_phase_while_live);
    // Bytes 4..8 and 7..11 overlap spatially. The first reference is
    // consumed by the store before the second call creates p.
    try std.testing.expectEqual(1, counts.pairs_separated_by_last_use);
    try std.testing.expectEqual(2, counts.additional_pairs_separate_while_live);
}

test "one copy requires disjoint alternatives from the same frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$low", "$base", 0, "i8", 16);
        \\wat.relative(subject, "$mid", "$base", 8, "i8", 16);
        \\wat.relative(subject, "$high", "$base", 16, "i8", 16);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func (export "run") (param i32 i32) (local i32)
        \\   (global.set $base (i32.and (local.get 0) (i32.const 4095)))
        \\   (call $check (global.get $base) (i32.const 32))
        \\   (local.set 2 (i32.and (local.get 1) (i32.const 8)))
        \\   (memory.copy (call $ptr (i32.add (global.get $low) (local.get 2))) (call $ptr (global.get $high)) (i32.const 8))
        \\   (memory.copy (call $ptr (i32.add (global.get $low) (local.get 2))) (call $ptr (select (global.get $mid) (global.get $high) (local.get 0))) (i32.const 8))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    try std.testing.expectEqual(.relative, r.sites.items[0].copy_separation.?);
    try std.testing.expectEqual(.unknown, r.sites.items[2].copy_separation.?);
    try std.testing.expectEqual(2, r.sites.items[3].relative_extents.len);
    const c = try r.safetyCounts();
    try std.testing.expectEqual(1, c.disjoint_copies);
    try std.testing.expectEqual(1, c.moves_in_live_frame);
    r.sites.items[3].live_allocation = false;
    try std.testing.expectEqual(0, (try r.safetyCounts()).moves_in_live_frame);
}

test "absolute write bounds recover a stored pointer only past disjoint nested effects" {
    inline for (.{ "44", "43", "34" }, 0..) |base, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $write (param i32)
            \\   (i32.store8 (i32.add (i32.and (local.get 0) (i32.const 7))
        ++ " (i32.const " ++ base ++ ")) (i32.const 9)))" ++
            \\ (func $outer (param i32) (call $write (local.get 0)))
            \\ (func (export "run") (param i32)
            \\   (i32.store (i32.const 40) (call $take (i32.const 8)))
            \\   (call $outer (local.get 0))
            \\   (drop (i32.load offset=4 (i32.load (i32.const 40))))))
        , &.{});
        const field = for (r.sites.items) |site| {
            if (site.offset == 4) break site;
        } else return error.MissingField;
        try std.testing.expectEqual(i == 0, field.live_allocation);
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.refined_words);
    }
}

test "frame construction in a helper meets returning and pass-through paths separately" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $inner (param i32) (call $resize (i32.mul (local.get 0) (i32.const 3))))
        \\ (func $makeFrame (call $inner (i32.const 4)))
        \\ (func $maybe (param i32)
        \\   (if (local.get 0) (then (return)))
        \\   (call $makeFrame))
        \\ (func $other (call $inner (i32.const 3)))
        \\ (func (export "run") (param i32) (local $old i32)
        \\   (call $maybe (local.get 0))
        \\   (drop (i32.load offset=12 (global.get $base)))
        \\   (call $makeFrame)
        \\   (call $maybe (local.get 0))
        \\   (drop (i32.load offset=12 (global.get $base)))
        \\   (local.set $old (global.get $base))
        \\   (call $makeFrame)
        \\   (drop (i32.load offset=12 (local.get $old)))
        \\   (call $other)
        \\   (call $maybe (local.get 0))
        \\   (drop (i32.load offset=12 (global.get $base)))
        \\   (call $makeFrame)
        \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 16))
        \\   (call $check (global.get $base) (i32.const 7))
        \\   (drop (i32.load offset=12 (global.get $base)))))
    );
    const expected = [_]bool{ false, true, false, false, true, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected) |site, ok| {
        try std.testing.expectEqual(ok, site.flex_extents.len != 0);
        try std.testing.expectEqual(ok, site.live_allocation);
    }
}

test "array walks require checked advances, a common origin and disjoint later ranges" {
    const body = flexModule ++
        \\ (func $use (param i32) (drop (i32.load8_u offset=11 (local.get 0))))
        \\ (func $walk (param $start i32) (param $n i32) (param $other i32)
        \\   (local $end i32) (local $p i32) (local $next i32)
        \\   (local.set $end (call $extend (local.get $start) (local.get $n)))
        \\   (local.set $p (local.get $start))
        \\   (loop $again
        \\     (local.set $next (i32.add (local.get $p) (i32.const 12)))
        \\     (if (i32.or (i32.gt_u (local.get $next) (local.get $end))
        \\                 (i32.lt_u (local.get $other) (local.get $end))) (then unreachable))
        \\     (call $check (local.get $other) (i32.const 4))
        \\     (call $use (local.get $p))
        \\     (local.set $p (local.get $next))
        \\     (br_if $again (i32.lt_u (local.get $next) (local.get $end)))))
        \\ (func (export "run") (param i32 i32)
        \\   (call $walk (i32.add (global.get $base) (i32.const 64)) (local.get 0) (local.get 1))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "offset=11", .to = "offset=11", .valid = true },
        .{ .from = "(i32.add (global.get $base) (i32.const 64))", .to = "(call $extend (global.get $base) (local.get 1))", .valid = true },
        .{ .from = "(i32.add (global.get $base) (i32.const 64))", .to = "(call $extend (local.get 1) (global.get $base))" },
        .{ .from = "(i32.add (global.get $base) (i32.const 64))", .to = "(i32.add (global.get $base) (local.get 1))" },
        .{ .from = "offset=11", .to = "offset=12" },
        .{ .from = "(i32.const 12)", .to = "(i32.const -12)" },
        .{ .from = "(i32.gt_u (local.get $next) (local.get $end))", .to = "(i32.const 0)" },
        .{ .from = "(i32.lt_u (local.get $other) (local.get $end))", .to = "(i32.const 0)" },
        .{ .from = "(call $check (local.get $other)", .to = "(call $check (local.get $p)" },
        .{ .from = "(local.set $p (local.get $next))", .to = "(local.set $p (local.get $other))" },
        .{ .from = "(i32.add (global.get $base) (i32.const 64))", .to = "(local.get 0)" },
        .{ .from = "(call $walk (i32.add", .to = "(call $walk (local.get 0) (local.get 0) (local.get 1)) (call $walk (i32.add" },
        .{ .from = "(i32.lt_u (local.get $other) (local.get $end))", .to = "(i32.lt_u (local.get $other) (local.get $start))" },
        .{ .from = "(call $use (local.get $p))", .to = "(call $resize (local.get $n)) (call $use (local.get $p))" },
        .{ .from = "(i32.or (i32.gt_u", .to = "(i32.and (i32.gt_u" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "only ranges disjoint from the entire live frame can interpose" {
    const cases = [_]struct { other: S, valid: bool = false }{
        .{ .other = "(call $check (i32.const 172) (i32.const 8))", .valid = true },
        .{ .other = "(drop (call $extend (i32.const 152) (i32.const 8)))", .valid = true },
        .{ .other = "(call $check (i32.const 171) (i32.const 8))" },
        .{ .other = "(call $check (i32.const 153) (i32.const 8))" },
        .{ .other = "(call $check (local.get 0) (i32.const 8))" },
        .{ .other = "(if (local.get 0) (then (call $check (i32.const 170) (i32.const 2))))" },
        .{ .other = "(if (local.get 0) (then (call $check (i32.const 172) (i32.const 2))))", .valid = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, flexLayout, try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $other (param i32)
            ,
            case.other,
            \\ )
            \\ (func (export "run") (param i32)
            \\   (call $resize (i32.const 8))
            \\   (call $other (local.get 0))
            \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 8))))
        }));
        try std.testing.expectEqual(case.valid, r.sites.items[0].live_allocation);
    }
}

test "a disjoint base survives a join with a full set of shifted alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (param $flag i32)
        \\   (i32.store8 (select (i32.const 128)
        \\     (i32.add (i32.const 129) (i32.shl (i32.const 5) (i32.and (local.get $n) (i32.const 7))))
        \\     (local.get $flag)) (i32.const 0))))
    , &.{});
    const parts = r.sites.items[0].address_ranges;
    try std.testing.expect(parts.len > 1);
    try std.testing.expectEqual(128, parts[0].low);
    try std.testing.expectEqual(128, parts[0].high);
    try std.testing.expectEqual(134, parts[1].low);
    try std.testing.expectEqual(769, parts[parts.len - 1].high);
}

test "masked branches compact disjoint index bands before a shared table access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "compact") (param $x i32)
        \\  (if (i32.and (i32.const -68) (local.get $x)) (then unreachable))
        \\  (if (i32.and (local.get $x) (i32.const 64))
        \\    (then (local.set $x (i32.sub (local.get $x) (i32.const 60)))))
        \\  (drop (i32.load8_u (local.get $x))))
        \\ (func (export "partial") (param $x i32)
        \\  (if (i32.and (local.get $x) (i32.const -68)) (then unreachable))
        \\  (drop (i32.load8_u (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(7, r.sites.items[0].address_max);
    try std.testing.expectEqual(67, r.sites.items[1].address_max);
}

test "counted record initialization survives only disjoint callee writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "5", "3", "4", "3" }, .{ "$put", "$put", "$put", "$relay", "$relay" }) |offset, target| {
        // The helper writes one of two words after the header. An extra
        // byte on either side can damage this header or the next one.
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $put (param $record i32) (param $choice i32)
            \\   (i32.store
        ++ " offset=" ++ offset ++
            \\     (i32.add (local.get $record) (i32.shl (i32.and (local.get $choice) (i32.const 1)) (i32.const 2)))
            \\     (i32.const -1)))
            \\ (func $relay (param i32 i32) (call $put (local.get 0) (local.get 1)))
            \\ (func (export "init") (param $base i32) (param $key i32) (local $i i32) (local $p i32)
            \\   (local.set $base (i32.and (local.get $base) (i32.const 1020)))
            \\   (loop $fill
            \\     (local.set $p (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 12))))
            \\     (i32.store (local.get $p) (i32.const 5))
        ++ " (call " ++ target ++ " (local.get $p) (local.get $key))" ++
            \\     (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))
            \\   (drop (i32.load offset=28 (i32.load (i32.add (local.get $base)
            \\     (i32.mul (i32.and (local.get $key) (i32.const 15)) (i32.const 12))))))))
        , &.{});
        const lookup = for (r.sites.items) |site| {
            if (site.offset == 28) break site;
        } else return error.MissingLookup;
        const disjoint = offset[0] == '4';
        try std.testing.expectEqual(disjoint, lookup.independent);
        if (!disjoint) try std.testing.expectEqual(.unproven, lookup.status);
    }
}

test "memory SSA closes invariant loop writes and separates opaque effects by memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(local.set 0 (i32.sub (local.get 0) (i32.const 4)))" }, 0..) |step, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1) (memory $b 1)
            \\ (func $put (param i32 i32)
            \\   (loop
            \\     (i32.store $b (i32.mul (local.get 0) (local.get 1)) (i32.const 99))
            \\     (i32.store offset=4 (local.get 0) (i32.const 31))
        ++ step ++
            \\     (br_if 0 (local.tee 1 (i32.sub (local.get 1) (i32.const 1))))))
            \\ (func $wrap (param i32 i32) (call $put (local.get 0) (local.get 1)))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (local.get 0) (i32.const 23))
            \\   (i32.store $b (local.get 0) (i32.const 53))
            \\   (call $wrap (local.get 0) (local.get 1))
            \\   (drop (i32.load (local.get 0)))
            \\   (drop (i32.load $b (local.get 0)))))
        , &.{});
        try std.testing.expectEqual(@as(usize, 1 - i), r.memory_ssa.forwarded);
        try std.testing.expectEqual(@as(usize, 1 + i), r.memory_ssa.call);
    }
}

test "a variable prefix and a strided table survive only disjoint calls in a loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A write that misses the table on the first lap can hit it after
    // the base moves. The reader retains the original table pointer.
    inline for (.{ "28", "32", "28", "28" }, 0..) |mask, k| {
        const count = if (k == 2) "(i32.add (local.get $n) (i32.const 1))" else "(local.get $n)";
        const advance = if (k == 3) "(local.set $base (i32.add (local.get $base) (i32.const 32)))" else "";
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func $build (param $p i32) (param $gap i32) (param $n i32) (result i32)
            \\   (local $t i32) (local $i i32)
            \\   (local.set $t (i32.add (i32.add (local.get $p) (i32.const 32)) (i32.shl (local.get $gap) (i32.const 4))))
            \\   (loop $fill
            \\     (i32.store (i32.add (local.get $t) (i32.mul (local.get $i) (i32.const 12)))
            \\       (i32.add (i32.and (local.get $i) (i32.const 127)) (i32.const 1024)))
            \\     (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
            \\   (local.get $t))
            \\ (func $scratch (param i32 i32)
            \\   (i32.store (i32.add (local.get 0) (i32.and (local.get 1)
        ++ " (i32.const " ++ mask ++ "))) (i32.const -1)))" ++
            \\ (func $read (param $table i32) (param $index i32) (param $n i32)
            \\   (if (i32.ge_u (local.get $index) (local.get $n)) (then return))
            \\   (drop (i32.load offset=24 (i32.load (i32.add (local.get $table)
            \\     (i32.mul (local.get $index) (i32.const 12)))))))
            \\ (func (export "run") (param $base i32) (param $gap i32) (param $n i32) (param $key i32)
            \\   (local $table i32)
            \\   (local.set $base (i32.and (local.get $base) (i32.const 2047)))
            \\   (local.set $n (i32.and (local.get $n) (i32.const 255)))
            \\   (local.set $table (call $build (local.get $base) (i32.and (local.get $gap) (i32.const 63)) (local.get $n)))
            \\   (loop $readers
            \\     (call $scratch (local.get $base) (local.get $key))
        ++ "     (call $read (local.get $table) (local.get $key) " ++ count ++ ")" ++ advance ++
            \\     (br_if $readers (local.tee $key (i32.shr_u (local.get $key) (i32.const 1)))))))
        , &.{});
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 24) {
            checked = true;
            try std.testing.expectEqual(k == 0, site.independent);
            if (k != 0) try std.testing.expectEqual(.unproven, site.status);
        };
        try std.testing.expect(checked);
    }
}
