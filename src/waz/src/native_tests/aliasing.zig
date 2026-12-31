const std = @import("std");
const proof = @import("../proof.zig");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "typed views retain local extents and alias their backing storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a,
        \\wat.array(subject, "$buf", "$m", 64, "i8", 48);
        \\wat.view(subject, "$left", "$buf", 8, "i32", 2, 3);
        \\wat.view(subject, "$alias", "$buf", 24, "i64", 2);
        \\wat.view(subject, "$right", "$buf", 32, "i64", 2);
        \\wat.access(subject, "$left.i32.load.20", "$left", "i32.load", "$m", 20);
    ,
        \\(module (memory 1) (memory $m 1)
        \\ (func (export "run")
        \\  (drop (call $left.i32.load.20 (i32.const 0)))
        \\  (drop (i32.load $m offset=24 (global.get $left)))
        \\  (drop (i64.load $m offset=8 (global.get $left)))
        \\  (memory.copy $m $m (global.get $alias) (i32.add (global.get $left) (i32.const 16)) (i32.const 4))
        \\  (memory.copy $m $m (global.get $right) (global.get $left) (i32.const 4))))
    );
    try std.testing.expectEqual(72, r.static_objects[1].base);
    try std.testing.expectEqual(0, r.static_objects[1].backing.?);
    try std.testing.expectEqual(1, r.static_objects[1].memory);
    try std.testing.expectEqual(7, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
    const stats = try r.safetyCounts();
    try std.testing.expectEqual(1, stats.disjoint_copies);
    try std.testing.expectEqual(2, stats.copies);
}

test "control predicates consume an address without hiding saved aliases" {
    const cases = [_]struct { tail: []const u8, confined: bool = false }{
        .{ .tail = "(i32.const 0)", .confined = true },
        .{ .tail = "(drop (select (i32.const 1) (i32.const 2) (local.get $p))) (i32.const 0)", .confined = true },
        .{ .tail = "(local.get $check)" },
        .{ .tail = "(global.set $out (local.get $check)) (i32.const 0)" },
        .{ .tail = "(call $save (call $mask (local.get $p))) (i32.const 0)" },
        .{ .tail = "(i32.store (i32.const 8) (i32.xor (local.get $p) (local.get $v))) (i32.const 0)" },
        .{ .tail = "(i32.rotl (local.get $p) (local.get $v))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $mask (param $x i32) (result i32)
            \\   (i32.and (local.get $x) (i32.const -4)))
            \\ (func $save (param $x i32) (global.set $out (local.get $x)))
            \\ (func $checkRange (param $x i32) (param $limit i32) (result i32)
            \\   (i32.or (i32.gt_u (local.get $x) (local.get $limit))
            \\     (i32.eqz (local.get $x))))
            \\ (func (export "run") (param $v i32) (result i32) (local $p i32) (local $check i32)
            \\   (local.set $p (global.get $tab))
            \\   (if (local.tee $check (call $checkRange (local.get $p) (local.get $v))) (then unreachable))
            \\   (i32.store (local.get $p) (local.get $v))
            ,
            case.tail,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(case.confined, site.local_reference != null);
        try std.testing.expectEqual(0, site.reference_owners.len);
    }
}

test "a single overlapping alternative keeps the entire borrowed pair pending" {
    for ([_]bool{ true, false }) |retain| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $write (param i32) (i32.store (local.get 0) (i32.const 1)))
            \\ (func $read (param i32) (drop (i32.load (local.get 0))))
            \\ (func (export "go") (param i32) (local $p i32)
            \\  (local.set $p (global.get $tab))
            \\  (call $write (select (local.get $p) (global.get $tab) (local.get 0)))
            \\  (call $read (global.get $tab))
            ,
            if (retain) "(drop (local.get $p))" else "",
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        for (r.sites.items) |site| if (site.write) try std.testing.expectEqual(2, site.borrows.len);
        try std.testing.expectEqual(2, c.sites_with_borrow_lifetimes);
        try std.testing.expectEqual(@as(u64, @intFromBool(!retain)), c.additional_pairs_separate_while_live);
    }
}

test "page feedback retains overlaps and leaves uncovered values alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prior = try proof.PageCases.empty(a, 1);
    const fresh = try proof.PageCases.empty(a, 1);
    try prior.record(a, 0, .{ .lo = 1, .hi = 3 }, &.{ 5, 2 });
    try prior.record(a, 0, .{ .lo = 3, .hi = 4 }, &.{ 2, 5 });
    try fresh.record(a, 0, .{}, &.{ 1, 3 });
    try fresh.retainFloors(a, prior);
    const parts = fresh.rows[0].items;
    try std.testing.expectEqual(5, parts.len);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, parts[0].pages);
    try std.testing.expectEqualSlices(u32, &.{ 5, 3 }, parts[1].pages);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, parts[2].pages);
    try std.testing.expectEqualSlices(u32, &.{ 2, 5 }, parts[3].pages);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, parts[4].pages);
    try std.testing.expectEqual(std.math.maxInt(u32), parts[4].hi);
}

test "bulk writes in loops include all iterations when ruling out overlap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\(func $run (export "run") (param $base i32) (param $n i32) (local $p i32)
        \\  (i32.store (local.get $base) (i32.const 24))
        \\  (loop
        \\    (drop (i32.load (local.get $p)))
        \\    (local.set $p (i32.load (local.get $base)))
    ;
    const suffix =
        \\
        \\    (br_if 0 (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    ;
    const safe = try checkedModule(arena.allocator(), prefix ++
        \\(memory.fill (i32.add (local.get $base) (i32.const 4)) (i32.const 0) (i32.const 1))
    ++ suffix, &.{});
    const alias = try checkedModule(arena.allocator(), prefix ++
        \\(memory.fill (local.get $base) (i32.const 0) (local.get $p))
    ++ suffix, &.{});
    try std.testing.expectEqual(24, safe.sites.items[1].address_max);
    try std.testing.expect(alias.sites.items[1].status == .unproven);
}

test "a scalar span follows a field until a potentially aliasing write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $check (param i32) (drop (i32.load (i32.load (local.get 0)))))
        \\ (func $run (export "run") (param i32 i32)
        \\  (call $check (local.get 0))
        \\  (drop (i32.load (i32.load (local.get 0))))
        \\  (i32.store (local.get 1) (i32.const -1))
        \\  (drop (i32.load (i32.load (local.get 0))))))
    , &.{});
    var n: usize = 0;
    for (r.sites.items) |site| {
        if (!std.mem.eql(u8, site.function, "$run")) continue;
        if (n == 1) try std.testing.expect(site.status == .dominated);
        if (n == 4) try std.testing.expect(site.status == .unproven);
        n += 1;
    }
    try std.testing.expectEqual(5, n);
}

test "typed loads preserve a stored value across disjoint writes and forget overlapping ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32)
        \\  (i32.store (i32.const 32) (i32.const 7))
        \\  (i32.store (i32.const 36) (local.get 0))
        \\  (drop (i32.load (i32.load (i32.const 32))))
        \\  (i32.store8 (i32.const 35) (local.get 0))
        \\  (drop (i32.load (i32.load (i32.const 32))))))
    , &.{});
    try std.testing.expectEqual(7, r.sites.items[3].address_max);
    try std.testing.expect(r.sites.items[3].independent);
    try std.testing.expect(!r.sites.items[6].independent);
}

test "wide register copies transport subwords from the load version, including overlapping stores" {
    inline for (.{ "i64", "f64", "v128" }) |ty| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "run")
        ++ "(local $v " ++ ty ++ ")" ++
            \\   (i32.store (i32.const 101) (i32.const 7))
            \\   (i32.store (i32.const 105) (i32.const 29))
        ++ "(local.set $v (" ++ ty ++ ".load offset=1 (i32.const 100)))" ++
            \\   (i32.store (i32.const 105) (i32.const 59))
        ++ "(" ++ ty ++ ".store offset=3 (i32.const 100) (local.get $v))" ++
            \\   (drop (i32.load8_u (i32.load (i32.const 103))))
            \\   (drop (i32.load8_u (i32.load (i32.const 107))))))
        , &.{});
        try std.testing.expectEqual(2, r.memory_ssa.forwarded);
        try std.testing.expectEqual(7, r.sites.items[6].address_max);
        try std.testing.expectEqual(29, r.sites.items[8].address_max);
    }
}

test "memory SSA rejects gaps, overlaps and changes to the reverse traversal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const word = "(i32.store offset=64 (local.get $i) (i32.const 17))";
    inline for (.{
        .{ "(if (local.get $x) (then " ++ word ++ "))", "4", "", "4", "", "(local.get $base)" },
        .{ word, "2", "", "2", "", "(local.get $base)" },
        .{ word, "4", "(i32.store8 offset=64 (local.get $base) (i32.const 0))", "4", "", "(local.get $base)" },
        .{ word, "4", "", "8", "", "(local.get $base)" },
        .{ word, "4", "", "4", "(i32.store16 offset=60 (local.get $i) (i32.const 0))", "(local.get $base)" },
        .{ word, "4", "", "4", "", "(i32.sub (local.get $base) (i32.const 4))" },
    }) |c| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "run") (param $base i32) (param $x i32)
            \\   (local $i i32) (local $end i32)
            \\   (local.set $i (local.get $base))
            \\   (local.set $end (i32.add (local.get $base) (i32.const 24)))
            \\   (loop $write
        ++ c[0] ++ " (local.set $i (i32.add (local.get $i) (i32.const " ++ c[1] ++ ")))" ++
            \\     (br_if $write (i32.lt_u (local.get $i) (local.get $end))))
        ++ c[2] ++ " (loop $read (local.set $i (i32.sub (local.get $i) (i32.const " ++ c[3] ++ ")))" ++
            \\     (drop (i32.load offset=64 (local.get $i)))
        ++ c[4] ++ " (br_if $read (i32.gt_u (local.get $i) " ++ c[5] ++ ")))))", &.{});
        try std.testing.expectEqual(0, r.memory_ssa.forwarded);
    }
}

test "memory SSA merges possible whole-word overwrites but rejects partial overlaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "0", "3", "15" }) |offset| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (i32.shl (local.get 0) (i32.const 4)) (i32.const 1))
            \\   (i32.store offset=
        ++ offset ++
            \\ (i32.shl (local.get 1) (i32.const 4)) (i32.const 2))
            \\   (drop (i32.load (i32.shl (local.get 0) (i32.const 4))))))
        , &.{});
        if (std.mem.eql(u8, offset, "0")) {
            try std.testing.expectEqual(1, r.memory_ssa.multiple_definitions);
        } else try std.testing.expectEqual(1, r.memory_ssa.may_alias);
    }
}

test "tuple return ranges exclude disjoint tags but preserve overlapping variable tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "$m", 128, "i8", 8);
        \\wat.array(subject, "$b", "$n", 128, "i8", 8);
    ,
        \\(module (memory $m 1) (memory $n 1)
        \\ (func $choose (param i32 i32) (result i32 i32)
        \\   (if (local.get 0) (then (return (i32.and (local.get 1) (i32.const 15)) (global.get $a))))
        \\   (i32.add (i32.const 8) (i32.and (local.get 1) (i32.const 15))) (global.get $b))
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $tag i32)
        \\   (call $choose (local.get 0) (local.get 1)) (local.set $p) (local.set $tag)
        \\   (if (i32.eq (local.get $tag) (i32.const 7)) (then (drop (i32.load $m (local.get $p)))))
        \\   (if (i32.eq (local.get $tag) (i32.const 8)) (then (drop (i32.load $m (local.get $p)))))
        \\   (if (i32.eq (local.get $tag) (i32.const 15)) (then (drop (i32.load $n (local.get $p)))))
        \\   (if (i32.eq (local.get $tag) (i32.const 16)) (then (drop (i32.load $n (local.get $p)))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, [_]bool{ true, false, false, true }) |site, live| try std.testing.expectEqual(live, site.live_allocation);
}

test "overlapping copy views must share a proven immediate container" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$owner", "0", 128, "i8", 64);
        \\wat.view(subject, "$from", "$owner", 0, "i8", 16);
        \\wat.view(subject, "$to", "$owner", 4, "i8", 16);
        \\wat.view(subject, "$nested", "$from", 0, "i8", 16);
    ,
        \\(module (memory 1)
        \\ (func (export "run")
        \\   (memory.copy (global.get $to) (global.get $from) (i32.const 16))
        \\   (memory.copy (global.get $to) (global.get $nested) (i32.const 16))))
    );
    const c = try r.safetyCounts();
    try std.testing.expectEqual(2, c.copies);
    try std.testing.expectEqual(0, c.disjoint_copies);
    try std.testing.expectEqual(1, c.moves_in_static_object);
}

test "table inference rejects opaque bounds, skipped bytes, alias writes and skipped loops" {
    for ([_]S{
        "(local.set $i (local.get 0))",
        "(local.set $i (i32.const 1))",
        "(if (local.get 0) (then (return)))",
        "(i32.store8 (i32.const 40) (i32.const 5))",
        "(local.set $i (i32.add (local.get $i) (i32.const 1)))",
        "(local.set $i (i32.add (local.get $i) (local.get 0)))",
    }, 0..) |change, variant| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $fill (param i32) (local $i i32)
            ,
            if (variant < 3) change else "",
            \\ (loop $next
            \\   (i32.store8 offset=40 (local.get $i) (local.get $i))
            ,
            if (variant >= 3) change else "",
            \\   (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4)))))
            \\ (func (export "run") (param i32) (call $fill (local.get 0)) (drop (i32.load (i32.const 40)))))
        });
        const r = try checkedModule(a, module, &.{});
        try std.testing.expect(r.sites.items[r.sites.items.len - 1].initializer == null);
    }
}

test "a table initializer survives gaps between writes but not a single overlapping byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32)
        \\   (memory.fill (i32.const 80) (i32.const 42) (i32.const 4))
        \\   (i32.store offset=8 (select (i32.const 8) (i32.const 136) (local.get 0)) (i32.const 0))
        \\   (drop (i32.load (i32.const 80)))
        \\   (i32.store offset=8 (select (i32.const 68) (i32.const 76) (local.get 0)) (i32.const 1))
        \\   (drop (i32.load (i32.const 80)))
        \\   (i32.store offset=8 (select (i32.const 69) (i32.const 76) (local.get 0)) (i32.const 2))
        \\   (drop (i32.load (i32.const 80)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(7, sites.len);
    try std.testing.expectEqual(0, sites[2].initializer.?);
    try std.testing.expectEqual(0, sites[4].initializer.?);
    try std.testing.expect(sites[6].initializer == null);
}

test "variable copy length stays correlated across callers and rejects partial overlap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $move (param i32 i32 i32) (memory.copy (local.get 0) (local.get 1) (local.get 2)))
        \\ (func $mixed (param i32 i32 i32) (memory.copy (local.get 0) (local.get 1) (local.get 2)))
        \\ (func (export "run") (param $p i32) (param $n i32)
        \\  (local.set $n (i32.and (local.get $n) (i32.const 127)))
        \\  (call $move (local.get $p) (i32.add (local.get $p) (local.get $n)) (local.get $n))
        \\  (call $move (i32.add (local.get $p) (local.get $n)) (local.get $p) (local.get $n))
        \\  (call $mixed (local.get $p) (i32.add (local.get $p) (local.get $n)) (local.get $n))
        \\  (call $mixed (local.get $p) (i32.add (local.get $p) (i32.const 2)) (local.get $n))))
    , &.{});
    const c = try r.safetyCounts();
    try std.testing.expectEqual(2, c.copies);
    try std.testing.expectEqual(1, c.disjoint_copies);
    for (r.sites.items) |site| if (site.copy_separation) |sep|
        try std.testing.expectEqual(std.mem.eql(u8, site.function, "$move"), sep != .unknown);
}
