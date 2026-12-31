const std = @import("std");
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const checkedPrefixModule = @import("fixtures.zig").checkedPrefixModule;

test "a stable binding reset lends through the actual reader, never the setter" {
    inline for ([_]struct { reset: []const u8 = "(global.get $data)", capture: []const u8 = "", valid: bool = false }{
        .{ .valid = true },
        .{ .reset = "(i32.const 128)" },
        .{ .capture = "(global.set $saved (local.get $copy))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$data", "0", 128, "i8", 64);
            \\wat.global(subject, "$p").setInitializer(wat.global(subject, "$data"));
        ,
            \\(module (memory 1)
            \\ (global $p (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $consume (param $addr i32) (i32.store (local.get $addr) (i32.const 0)))
            \\ (func (export "reset") (global.set $p
        ++ case.reset ++
            \\ ))
            \\ (func (export "run") (local $copy i32)
            \\  (local.set $copy (global.get $p))
            \\  (call $consume (local.get $copy))
        ++ case.capture ++ "))");
        const site = r.sites.items[0];
        try std.testing.expectEqual(@as(usize, @intFromBool(case.valid)), site.reference_owners.len);
        if (case.valid) {
            const reader = site.reference_owners[0];
            // Only the reader calls another function. The linker can
            // change function indices when it lays out the exports.
            try std.testing.expectEqual(1, r.activation_calls[reader].len);
            try std.testing.expectEqual(1, site.borrows.len);
            try std.testing.expectEqual(reader, site.borrows[0].function_index);
        }
    }
}

test "a loop upper guard cannot restore an origin lost to unsigned carry" {
    const module =
        \\(module (memory 1 1)
        \\ (func (export "scan") (param $n i32) (local $p i32)
        \\   (local.set $p (global.get $items))
        \\   (loop $next
        \\     (if (i32.gt_u (local.get $p) (i32.const 252)) (then return))
        \\     (drop (i32.load (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (i32.and (local.get $n) (i32.const 255))))
        \\     (br $next))))
    ;
    for ([_][]const u8{ "255", "-1" }, 0..) |mask, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.array(subject, "$items", "0", 128, "i8", 128);
        , try std.mem.replaceOwned(u8, a, module, "255", mask));
        const site = r.sites.items[0];
        try std.testing.expectEqual(i == 0, site.live_allocation);
        if (i == 0) try std.testing.expect(site.address_min >= 128);
    }
}

test "a second invocation has its own size and reset revokes its publication" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $append (drop (call $take (i32.const 8))))
        \\ (func $store (param $len i32)
        \\   (global.set $slot (call $take (local.get $len)))
        \\   (call $append))
        \\ (func $publish (param $len i32) (call $store (local.get $len)))
        \\ (func (export "run")
        \\   (call $publish (i32.const 16))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $publish (i32.const 8))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $reset)
        \\   (drop (i32.load (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "a callee reset revokes a published address before the caller sees it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $publish (param $n i32)
        \\   (if (i32.eqz (local.get $n)) (then (return)))
        \\   (global.set $slot (call $take (i32.const 16))) (call $reset))
        \\ (func (export "run") (param i32)
        \\  (if (local.get 0) (then
        \\    (call $publish (local.get 0))
        \\    (drop (i32.load offset=12 (global.get $slot)))
        \\    (drop (i32.load offset=13 (global.get $slot)))))
        \\  (call $publish (local.get 0))
        \\  (drop (i32.load (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "relative views expire on direct and transitive cursor resets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$v", "$base", 8, "i32", 2);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $clear (call $reset))
        \\ (func (export "run")
        \\   (drop (call $take (i32.const 16)))
        \\   (global.set $base (i32.const 100))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $v))))
        \\   (call $clear)
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $v))))
        \\   (global.set $base (i32.const 100))
        \\   (call $check (global.get $base) (i32.const 16))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $v))))
        \\   (global.set $top (i32.const 100))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $v))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(1 - i % 2, site.relative_extents.len);
}

test "projected returns keep both alternatives and reject reset, wrap and a short member" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$left", "$b", 0, "i32", 4);
        \\wat.relative(subject, "$right", "$b", 16, "i32", 3);
    , checkedAllocatorModule ++
        \\ (global $b (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $b) (local.get 0)))
        \\ (func $pick (param i32) (result i32)
        \\   (if (local.get 0) (then (return (call $ptr (global.get $left)))))
        \\   (call $ptr (global.get $right)))
        \\ (func $use (param i32)
        \\   (drop (i32.load offset=8 (call $pick (local.get 0))))
        \\   (drop (i32.load offset=9 (call $pick (local.get 0))))
        \\   (drop (i32.load (i32.add (call $pick (local.get 0)) (i32.const -4)))))
        \\ (func (export "run") (param i32) (local i32)
        \\   (global.set $b (i32.const 64))
        \\   (call $check (global.get $b) (i32.const 32))
        \\   (call $use (local.get 0))
        \\   (local.set 1 (call $ptr (global.get $left)))
        \\   (if (local.get 0) (then (global.set $b (i32.const 128)) (call $check (global.get $b) (i32.const 32))))
        \\   (drop (i32.load (local.get 1)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        const accepted = eq(site.function, "$use") and site.offset == 8;
        try std.testing.expectEqual(@as(usize, if (accepted) 2 else 0), site.relative_extents.len);
    }
}

test "a wide snapshot preserves a pointer's original allocation and cannot revive it after reset" {
    inline for (.{ "", "(call $reset)" }) |reset| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func (export "run") (local $saved i64)
            \\   (i32.store (i32.const 36) (call $take (i32.const 8)))
            \\   (local.set $saved (i64.load (i32.const 32)))
        ++ reset ++
            \\   (i64.store (i32.const 48) (local.get $saved))
            \\   (drop (i32.load offset=4 (i32.load (i32.const 52))))
            \\   (drop (i32.load offset=5 (i32.load (i32.const 52))))))
        , &.{});
        try std.testing.expectEqual(reset.len == 0, r.sites.items[4].live_allocation);
        try std.testing.expect(!r.sites.items[6].live_allocation);
    }
}

test "a published prefix survives suffix restores until the next reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = checkedPrefixModule ++
        \\ (func $write (param $p i32)
        \\   (i32.store offset=20 (local.get $p) (i32.const 1)))
        \\ (func (export "use") (param $i i32) (local $ptr i32)
        \\   (local.set $ptr (call $record (local.get $i)))
        \\   (call $restore (global.get $floor))
        \\   (call $write (local.get $ptr))
        \\   (i32.store offset=21 (local.get $ptr) (i32.const 0))
        \\   (call $open (i32.const 8))
        \\   (i32.store (local.get $ptr) (i32.const 0))))
    ;
    const r = try checkedModule(a, body, &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    var writes: usize = 0;
    for (sites) |site| {
        const in_record = std.mem.eql(u8, site.function, "$write");
        writes += @intFromBool(in_record);
        try std.testing.expectEqual(in_record, site.live_allocation);
        try std.testing.expectEqual(in_record, site.pinned_source != null);
    }
    try std.testing.expectEqual(1, writes);
    inline for (.{
        .{ "(global.get $floor) (global.get $top)", "(i32.const 0) (global.get $top)" },
        .{ "(global.set $size (i32.const 0))", "" },
        .{ "(global.set $size (local.get $n))", "(global.set $size (i32.const 12))" },
        .{ "(global.set $top (i32.const 0))", "(global.set $top (i32.const 16))" },
        .{ "(i64.const 24)", "(i64.const 4294967320)" },
    }) |mutation| {
        const variant = try std.mem.replaceOwned(u8, a, body, mutation[0], mutation[1]);
        const unknown = try checkedModule(a, variant, &.{});
        for (unknown.sites.items) |site| try std.testing.expect(!site.live_allocation);
    }
}

test "relative views must use the origin established by the cursor reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = checkedPrefixModule ++
        \\ (func (export "use") (param $i i32)
        \\   (drop (i32.load offset=20 (call $record (local.get $i))))))
    ;
    const shifted = try std.mem.replaceOwned(u8, a, body, "(global.set $top (i32.const 0))", "(global.set $top (i32.const 320))");
    const valid = try std.mem.replaceOwned(u8, a, shifted, "(i32.wrap_i64 (local.get $p))", "(i32.add (i32.const 320) (i32.wrap_i64 (local.get $p)))");
    const r = try checkedModule(a, valid, &.{});
    try std.testing.expectEqual(0, r.sites.items[0].pinned_source.?);
    try std.testing.expectEqual(320, r.sites.items[0].address_min);
    const reserved = try std.mem.replaceOwned(u8, a, valid, "(global.set $top (i32.const 320))", "(global.set $top (i32.const 0)) (drop (call $take (i32.const 64))) (drop (call $take (i32.const 256)))");
    const with_prefix = try checkedModule(a, reserved, &.{});
    try std.testing.expectEqual(2, with_prefix.sites.items[0].pinned_source.?);
    try std.testing.expectEqual(320, with_prefix.sites.items[0].address_min);
    const dynamic = try std.mem.replaceOwned(u8, a, reserved, "(call $take (i32.const 64))", "(call $take (local.get $n))");
    const variable = try checkedModule(a, dynamic, &.{});
    try std.testing.expect(!variable.sites.items[0].live_allocation);
    const missing = try checkedModule(a, shifted, &.{});
    try std.testing.expect(!missing.sites.items[0].live_allocation);
    inline for (.{
        .{ "(i32.add (i32.const 320)", "(i32.add (i32.const 319)" },
        .{ "(i32.add (i32.const 320)", "(i32.add (i32.const 321)" },
        .{ "(i32.add (i32.const 320)", "(i32.add (local.get $i)" },
        .{ "(global.set $top (i32.const 320))", "(global.set $top (i32.const 320)) (drop (call $take (i32.const 32)))" },
        .{ "offset=20", "offset=21" },
    }) |mutation| {
        const variant = try std.mem.replaceOwned(u8, a, valid, mutation[0], mutation[1]);
        try std.testing.expect(!std.mem.eql(u8, valid, variant));
        const result = try checkedModule(a, variant, &.{});
        try std.testing.expect(!result.sites.items[0].live_allocation);
    }
}

test "object proofs keep live origins, expired marks and fresh restores separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $restore (param i32) (global.set $top (local.get 0)))
        \\ (func (export "run") (local $mark i32) (local $ptr i32)
        \\  (local.set $mark (global.get $top))
        \\  (local.set $ptr (call $take (i32.const 8)))
        \\  (i32.store (local.get $ptr) (i32.const 9))
        \\  (call $restore (local.get $mark))
        \\  (drop (i32.load (local.get $ptr)))
        \\  (call $restore (local.get $mark))))
    , &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(1, counts.reads);
    try std.testing.expectEqual(1, counts.writes);
    try std.testing.expectEqual(1, counts.within_live_extent);
    try std.testing.expectEqual(1, counts.current_epoch);
    try std.testing.expectEqual(2, counts.restore_calls);
    try std.testing.expectEqual(1, counts.fresh_restores);
}

test "a single predecessor without a fresh cursor blocks the restore proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $restore (param i32) (global.set $top (local.get 0)))
        \\ (func (export "run") (param i32) (local $mark i32)
        \\  (local.set $mark (global.get $top))
        \\  (drop (call $take (i32.const 8)))
        \\  (if (local.get 0) (then (call $reset)))
        \\  (call $restore (local.get $mark))))
    , &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(1, counts.restore_calls);
    try std.testing.expectEqual(0, counts.fresh_restores);
    try std.testing.expectEqual(1, counts.cursor_writes);
}

test "a loop must capture again before the same restore can consume another snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = "(local.set $pos (global.get $top))";
    for ([_]bool{ true, false }) |inside| {
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $release (param i32)
            \\  (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
            \\  (global.set $top (local.get 0)))
            \\ (func (export "run") (param i32) (local $pos i32)
            ,
            if (inside) "" else save,
            "(loop $loop",
            if (inside) save else "",
            \\ (drop (call $take (i32.const 4)))
            \\ (call $release (local.get $pos))
            \\ (br_if $loop (local.get 0)))))
        }), &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(inside)), (try r.safetyCounts()).local_single_use_restores);
    }
}

test "a derived trim requires a stable frontier, both mathematical sums and one consumer" {
    const prefix = checkedAllocatorModule ++
        \\ (func $publish (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $part (param i32) (result i32)
        \\   (i32.sub (local.get 0) (i32.shr_u (local.get 0) (i32.const 3))))
        \\ (func (export "shrink") (param $n i32)
        \\   (local $base i32) (local $end i32) (local $len i32)
        \\   (drop (call $take (i32.const 16)))
        \\   (local.set $base (i32.const 80))
        \\   (local.set $len (i32.and (local.get $n) (i32.const 255)))
        \\   (if (i32.ne (global.get $top) (i32.add (local.get $base) (local.get $len))) (then return))
    ;
    const end =
        \\   (call $publish (local.tee $end (i32.add (local.get $base)
        \\     (i32.add (call $part (local.get $len)) (i32.const 2)))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = prefix ++ end ++ "))";
    const full = try std.mem.replaceOwned(u8, a, good, "(i32.const 255)", "(i32.const -1)");
    for ([_][]const u8{
        good,
        // With a base below the cursor floor, a wrapped sum cannot
        // equal the cursor. Moving the base above it reopens that case.
        full,
        prefix ++ "(loop $l (if (local.get $n) (then (local.set $n (i32.sub (local.get $n) (i32.const 1))) (br $l))))" ++ end ++ "))",
        try std.mem.replaceOwned(u8, a, prefix ++ "(if (i32.gt_u (local.get $len) (i32.const 255)) (then return))" ++ end ++ "))", "(i32.and (local.get $n) (i32.const 255))", "(local.get $n)"),
        try std.mem.replaceOwned(u8, a, good, "(i32.ne", "(i32.eq"),
        prefix ++ "(call $reset)" ++ end ++ "))",
        prefix ++ "(local.set $len (local.get $n))" ++ end ++ "))",
        prefix ++ "(local.set $base (i32.const 20))" ++ end ++ "))",
        prefix ++ end ++ "(global.set $top (local.get $end))))",
        try std.mem.replaceOwned(u8, a, full, "(i32.const 80)", "(i32.const 200)"),
        try std.mem.replaceOwned(u8, a, good, "(i32.const 2)", "(i32.const -30)"),
        try std.mem.replaceOwned(u8, a, good, "(call $part (local.get $len))", "(local.get $n)"),
    }, 0..) |source, i| {
        const r = try checkedModule(a, source, &.{});
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.restore_calls);
        try std.testing.expectEqual(0, c.fresh_restores);
        try std.testing.expectEqual(@as(usize, @intFromBool(i < 4)), c.trim_single_use_restores);
        try std.testing.expectEqual(c.trim_single_use_restores, c.single_use_restores);
    }
}

test "zero alternative needs a guard and cannot resurrect a released allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $flag i32) (param $x i32) (local $p i32)
        \\  (local.set $p (select (call $take (i32.const 4)) (i32.const 0) (local.get $flag)))
        \\  (drop (i32.load (local.get $p)))
        \\  (if (local.get $p) (then (drop (i32.load (local.get $p)))))
        \\  (call $reset)
        \\  (if (local.get $p) (then (drop (i32.load (local.get $p)))))
        \\  (if (local.get $flag)
        \\   (then (local.set $p (call $take (i32.const 4))))
        \\   (else (local.set $p (local.get $x))))
        \\  (if (local.get $p) (then (drop (i32.load (local.get $p)))))))
    , &.{});
    for (r.sites.items, [_]bool{ false, true, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "allocation size follows reordered arithmetic without surviving a reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32) (param $pad i32) (local $p i32) (local $size i32)
        \\ (local.set $p (call $take (i32.add (i32.mul (local.get $n) (i32.const 4)) (local.get $pad))))
        \\ (local.set $size (i32.add (local.get $pad) (i32.shl (local.get $n) (i32.const 34))))
        \\ (memory.fill (local.get $p) (i32.const 0) (local.get $size))
        \\ (call $reset)
        \\ (memory.fill (local.get $p) (i32.const 0) (local.get $size))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}
