const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "copied address globals follow their view into the target memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$bank", "$original", 64, "i32", 16);
        \\wat.view(subject, "$field", "$bank", 16, "i32", 2);
        \\wat.global(subject, "$base").setInitializer(wat.global(subject, "$field"));
        \\const graph = wat.reachable(.{wat.func(subject, "$read")}, .{});
        \\for (graph) |source| {
        \\    const copy = source.clone();
        \\    copy.rename("$copy_" ++ source.name()[1..]);
        \\    for (copy.refs()) |ref| {
        \\        if (ref.kind() == "memory") {
        \\            ref.bind("$target");
        \\        } else {
        \\            ref.bind("$copy_" ++ ref.name()[1..]);
        \\        }
        \\    }
        \\    wat.add(subject, copy);
        \\}
    ,
        \\(module (memory $original 1) (memory $target 1)
        \\ (global $base i32 (i32.const 0))
        \\ (func $read (drop (i32.load $original (global.get $base))))
        \\ (func (export "run") (call $read) (call $copy_read)))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expect(site.live_allocation);
        const obj = r.static_objects[site.static_extent.?];
        try std.testing.expectEqual(site.memory, obj.memory);
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, site.function, "$read")) "$field" else "$copy_field", obj.name);
    }
}

test "a constructor may guard on global state but may not forward that state as its displacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1)
        \\ (global $bound (mut i32) (i32.const 8))
        \\ (func $guard (param $i i32) (result i32)
        \\   (if (i32.ge_u (local.get $i) (global.get $bound)) (then unreachable))
        \\   (i32.and (local.get $i) (i32.const 7)))
        \\ (func $slot (param $i i32) (result i32)
        \\   (if (i32.eqz (global.get $bound)) (then unreachable))
        \\   (i32.add (global.get $tab) (i32.shl (local.get $i) (i32.const 2))))
        \\ (func $checked (param $i i32) (result i32)
        \\   (i32.add (global.get $tab) (i32.shl (call $guard (local.get $i)) (i32.const 2))))
        \\ (func $mixed (param $i i32) (result i32) (local $x i32)
        \\   (local.set $x (global.get $bound))
        \\   (if (local.get $i) (then (local.set $x (local.get $i))))
        \\   (i32.and (local.get $x) (i32.const 28)))
        \\ (func $indirect (param $i i32) (result i32)
        \\   (i32.add (global.get $tab) (call $mixed (local.get $i))))
        \\ (func $reads (result i32)
        \\   (if (i32.eqz (global.get $bound)) (then unreachable))
        \\   (i32.add (global.get $tab) (i32.and (global.get $bound) (i32.const 28))))
        \\ (func (export "run") (param $i i32)
        \\   (global.set $bound (local.get $i))
        \\   (drop (i32.load (call $slot (i32.const 1))))
        \\   (drop (i32.load (call $checked (local.get $i))))
        \\   (drop (i32.load (call $indirect (local.get $i))))
        \\   (drop (i32.load (call $reads)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    for (sites) |site| try std.testing.expect(site.live_allocation);
    for (sites[0..2]) |site| try std.testing.expectEqual(.result, (site.local_reference orelse return error.MissingReceiver).kind);
    for (sites[2..]) |site| try std.testing.expectEqual(null, site.local_reference);
}

test "global reads join the last assignments on every returning path" {
    inline for ([_]struct { prefill: []const u8 = "(global.set $g (i32.const 12))", other: []const u8 = "", extra: []const u8 = "", upper: u32 = 12 }{
        .{},
        .{ .prefill = "", .upper = 255 },
        .{ .prefill = "", .other = "(global.set $g (i32.const 9))", .upper = 9 },
        .{ .other = "(global.set $g (i32.const 21))", .upper = 21 },
        .{ .extra = "(func (export \"again\") (call $emit))", .upper = 255 },
        .{ .extra = "(func (export \"new\") (global.set $g (i32.const 30)) (call $emit))", .upper = 30 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (global $g (mut i32) (i32.const 255))
            \\ (func $emit (drop (i32.load8_u (global.get $g))))
            \\ (func $choose (param $x i32)
            \\   (if (local.get $x) (then (global.set $g (i32.const 7))) (else
        ++ case.other ++ ")))" ++
            \\ (func (export "run") (param $n i32)
        ++ case.prefill ++
            \\   (call $choose (local.get $n))
            \\   (call $emit)
            \\   (global.set $g (i32.const 200)))
        ++ case.extra ++ ")", &.{});
        try std.testing.expectEqual(case.upper, r.sites.items[0].address_max);
    }
}

test "inductive global bounds reach multi-exit returns after ordinary convergence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\(module (memory 1)
        \\ (global $a (mut i32) (i32.const 8))
        \\ (global $b (mut i32) (i32.const 24))
        \\ (func $choose (param i32) (result i32)
        \\  (if (local.get 0) (then (return (global.get $a))))
        \\  (global.get $b))
        \\ (func $run (export "run") (param i32) (local $old i32)
        \\  (drop (i32.load (call $choose (local.get 0))))
        \\  (local.set $old (global.get $a))
        \\  (global.set $a (global.get $b))
    ;
    const closed = try checkedModule(arena.allocator(), source ++ "(global.set $b (local.get $old))))", &.{});
    try std.testing.expectEqual(24, closed.sites.items[0].address_max);
    try std.testing.expect(closed.sites.items[0].independent);
    const open = try checkedModule(arena.allocator(), source ++ "(global.set $b (local.get 0))))", &.{});
    try std.testing.expect(open.sites.items[0].status == .unproven);
}

test "return partitions carry global page bounds around dispatch cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code =
        \\(module (memory 0 4)
        \\(global $mode (mut i32) (i32.const 0))
        \\(func $poll (param i32) (result i32)
        \\ (if (local.get 0) (then (return (i32.const 0))))
        \\ (global.get $mode))
        \\(func $start (export "start")
        \\ (if (i32.eq (memory.grow (i32.const 2)) (i32.const -1)) (then unreachable))
        \\ (global.set $mode (i32.const 1)))
        \\(func $run (export "run") (param i32)
        \\ (block $two (block $one
        \\  (br_table 2 $one $two 2 (call $poll (local.get 0))))
        \\  (global.set $mode (i32.const 2))
        \\  (return))
        \\ (drop (i32.load (i32.const 131068)))
        \\ (global.set $mode (i32.const 1)))
    ;
    const checked = try checkedModule(arena.allocator(), code ++ ")", &.{});
    try std.testing.expectEqual(1, checked.sites.items.len);
    try std.testing.expect(checked.sites.items[0].independent);
    const bypass = try checkedModule(arena.allocator(), code ++
        \\ (func (export "other") (global.set $mode (i32.const 2))))
    , &.{});
    try std.testing.expectEqual(.unproven, bypass.sites.items[0].status);
}

test "only stable global bases survive array address translation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(call $move (local.get 0))" }) |update| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $move (param i32) (global.set $base (local.get 0)))
            \\ (func (export "run") (param i32)
            \\   (i32.store (i32.add (global.get $base) (i32.mul (local.get 0) (i32.const 8))) (i32.const 9))
        ++ update ++
            \\   (block (drop (i32.load (i32.add (global.get $base) (i32.shl (local.get 0) (i32.const 3))))))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(update.len == 0)), r.memory_ssa.forwarded);
    }
}

test "a published interior pointer shares its suffix through a global" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $publish (param $n i32) (local $prefix i32)
        \\   (local.set $prefix (i32.and (global.get $top) (i32.const 255)))
        \\   (global.set $ptr (i32.add (call $take (i32.add (local.get $n) (local.get $prefix))) (local.get $prefix))))
        \\ (func (export "run") (param i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 65535)))
        \\   (call $publish (local.get 0))
        \\   (memory.fill (global.get $ptr) (i32.const 0) (local.get 0))
        \\   (drop (i32.load8_u (i32.add (global.get $ptr) (local.get 0))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "guarded global reads retain bounds only on the matching immutable edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32) (global.set $g (local.get 0)))
        \\ (func (export "use") (param i32)
        \\  (block $out
        \\   (br_if $out (i32.ge_u (global.get $g) (i32.const 65533)))
        \\   (drop (i32.load (global.get $g))))
        \\  (drop (i32.load (global.get $g)))
        \\  (if (i32.gt_u (i32.const 65529) (global.get $g))
        \\   (then
        \\    (drop (i32.load offset=4 (global.get $g)))
        \\    (global.set $g (local.get 0))
        \\    (drop (i32.load (global.get $g)))))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    try std.testing.expectEqual(65532, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expectEqual(65528, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[3].status == .unproven);
}

test "global reads meet the last producers on every incoming edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 2);
        \\wat.array(subject, "$y", "0", 512, "i32", 1);
    ,
        \\(module (memory 1) (global $slot (mut i32) (i32.const 0))
        \\ (func $leaf (drop (i32.load (global.get $slot))))
        \\ (func $relay (call $leaf))
        \\ (func $other (export "other") (param i32) (global.set $slot (local.get 0)))
        \\ (func (export "run") (param i32)
        \\   (global.set $slot (global.get $x))
        \\   (drop (i32.load offset=4 (global.get $slot)))
        \\   (call $relay)
        \\   (if (local.get 0) (then (global.set $slot (global.get $y))))
        \\   (drop (i32.load (global.get $slot)))
        \\   (call $other (local.get 0))
        \\   (drop (i32.load (global.get $slot)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    var seen: usize = 0;
    for (r.sites.items) |site| {
        const p = site.provenance;
        if (eq(site.function, "$leaf") or site.offset == 4) {
            try std.testing.expectEqual(1, p.sources.len);
            try std.testing.expectEqual(0, r.allocation_sources[p.sources[0]].object.?);
            try std.testing.expect(!p.external and !p.literal);
        } else {
            // The unconditional call to other replaces both earlier stores.
            try std.testing.expectEqual(@as(usize, if (seen == 0) 2 else 0), p.sources.len);
            try std.testing.expectEqual(seen != 0, p.external);
            seen += 1;
        }
    }
    try std.testing.expectEqual(2, seen);
}

test "global definitions before and inside a loop both reach the next read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 2);
        \\wat.array(subject, "$y", "0", 256, "i32", 1);
    ,
        \\(module (memory 1) (global $slot (mut i32) (i32.const 0))
        \\ (func (export "run") (param i32)
        \\   (global.set $slot (global.get $x))
        \\   (loop $loop
        \\     (drop (i32.load offset=4 (global.get $slot)))
        \\     (global.set $slot (global.get $y))
        \\     (br_if $loop (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))))
    );
    const site = r.sites.items[0];
    try std.testing.expectEqual(2, site.provenance.sources.len);
    try std.testing.expect(!site.provenance.literal);
    try std.testing.expect(!site.live_allocation);
}

test "object demand follows a global snapshot through loops and respects reassignments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $read (param i32)
        \\  (loop $l
        \\   (drop (i32.load offset=4 (global.get $slot)))
        \\   (drop (i32.load offset=5 (global.get $slot)))
        \\   (br_if $l (local.tee 0 (i32.shr_u (local.get 0) (i32.const 1))))))
        \\ (func (export "run") (param i32) (local $snapshot i32)
        \\  (global.set $slot (call $take (i32.const 8)))
        \\  (call $read (local.get 0))
        \\  (local.set $snapshot (global.get $slot))
        \\  (global.set $slot (i32.const 0))
        \\  (drop (i32.load (local.get $snapshot)))
        \\  (drop (i32.load (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0 or i == 2, site.live_allocation);
}

test "a guard follows a repeated global read until a possible redefinition" {
    for ([_][]const u8{ "", "(call $change)" }, 0..) |body, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $idx (mut i32) (i32.const 0))
            \\ (func $change (global.set $idx (i32.const 8)))
            \\ (func (export "get") (param i32)
            \\  (global.set $idx (local.get 0))
            \\  (if (i32.lt_u (global.get $idx) (i32.const 4)) (then
            ,
            body,
            \\   (drop (i32.load8_u (i32.add (global.get $array) (global.get $idx))))))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$array", "0", 160, "i8", 4);
        , module);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "a reread inherits a signed branch only while the global is unchanged" {
    const layout =
        \\wat.array(subject, "$bytes", "0", 32, "i8", 16);
    ;
    const module =
        \\(module (memory 1)
        \\ (global $len (mut i32) (i32.const 0))
        \\ (func $change (global.set $len (i32.const -1)))
        \\ (func $pair (param i32 i32) (result i32 i32)
        \\   (if (local.get 0) (then (return (i32.const 16) (global.get $bytes))))
        \\   (global.set $len (local.get 1))
        \\   (if (i32.lt_s (global.get $len) (i32.const 0)) (then unreachable))
        \\   (nop)
        \\   (i32.sub (i32.const 0) (global.get $len)) (i32.const 128))
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $n i32)
        \\   (call $pair (local.get 0) (local.get 1)) (local.set $p) (local.set $n)
        \\   (if (i32.and (i32.gt_s (local.get $n) (i32.const 0)) (i32.le_u (local.get $n) (i32.const 16)))
        \\     (then (memory.fill (local.get $p) (i32.const 1) (local.get $n))))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, layout, module);
    try std.testing.expectEqual(0, r.sites.items[0].static_extent.?);
    for ([_]S{ "(call $change)", "(global.set $len (i32.const -1))" }) |change| {
        const other = try std.mem.replaceOwned(u8, a, module, "(nop)", change);
        const rejected = try checkedStorage(a, layout, other);
        try std.testing.expect(rejected.sites.items[0].static_extent == null);
    }
}

test "a traced result and global have the same identities as their deferred postconditions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $end (mut i32) (i32.const 0))
        \\ (func $claim (param $n i32) (result i32)
        \\   (if (i32.gt_u (local.get $n) (i32.const 4096)) (then unreachable))
        \\   (global.set $end (i32.add (i32.const 65536)
        \\     (i32.and (i32.add (local.get $n) (i32.const 7)) (i32.const -8))))
        \\   (i32.const 65536))
        \\ (func $publish (call $reserve (global.get $end)))
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (call $claim (local.get 0)))
        \\   (call $publish)
        \\   (memory.fill (local.get 1) (i32.const 0) (local.get 0))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
}

test "conditional global capacity respects a zero-page initial memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 2) (global $p (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32)
        \\  (i32.store (local.get 0) (i32.const 1))
        \\  (global.set $p (local.get 0)))
        \\ (func (export "read") (local $q i32)
        \\  (local.set $q (global.get $p))
        \\  (if (local.get $q) (then (drop (i32.load (local.get $q))))))
        \\ (func (export "other") (drop (i32.load (global.get $p)))))
    , &.{});
    try std.testing.expect(r.sites.items[1].status != .unproven);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "global identity returns through wrappers but requires every normal exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1) (global $p (mut i32) (i32.const -1))
        \\ (func $restore (local i32)
        \\   (local.set 0 (global.get $p))
        \\   (global.set $p (i32.const -1))
        \\   (global.set $p (local.get 0)))
        \\ (func $wrap (call $restore))
        \\ (func $early (param i32) (local i32)
        \\   (local.set 1 (global.get $p))
        \\   (global.set $p (i32.const -1))
        \\   (br_if 0 (local.get 0))
        \\   (global.set $p (local.get 1)))
        \\ (func $reassign (local i32)
        \\   (local.set 0 (global.get $p))
        \\   (local.set 0 (i32.const -1))
        \\   (global.set $p (local.get 0)))
        \\ (func (export "outside") (call $wrap))
        \\ (func (export "run") (param i32)
        \\   (global.set $p (i32.const 8))
        \\   (call $wrap) (drop (i32.load (global.get $p)))
        \\   (call $early (local.get 0)) (drop (i32.load (global.get $p)))
        \\   (global.set $p (i32.const 8))
        \\   (call $reassign) (drop (i32.load (global.get $p)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.independent);
}

test "checked global increments preserve lower bounds across arbitrary repetition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func $bump
        \\  (global.set $g (i32.add (global.get $g) (i32.const 16)))
        \\  (call $reserve (global.get $g)))
        \\ (func $wrapped (param i32)
        \\  (if (local.get 0) (then (call $bump))))
        \\ (func (export "run") (param $x i32)
        \\  (global.set $g (i32.const 32))
        \\  (call $bump)
        \\  (loop $more (call $wrapped (local.get $x)) (br_if $more (local.get $x)))
        \\  (drop (i32.load (i32.sub (global.get $g) (i32.const 48))))
        \\  (global.set $g (i32.const -16))
        \\  (call $bump)
        \\  (drop (i32.load (i32.sub (global.get $g) (i32.const 16))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].address_max <= 262144 - 48);
    try std.testing.expect(r.sites.items[1].address_max >= 0xfffffff0);
}

test "recursive arguments and globals need stable addresses and unbroken epochs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $keep (param $p i32) (param $n i32)
        \\  (drop (v128.load (local.get $p)))
        \\  (drop (v128.load (global.get $ptr)))
        \\  (if (local.get $n) (then
        \\   (call $keep (local.get $p) (i32.shr_u (local.get $n) (i32.const 1))))))
        \\ (func $release (param $p i32) (param $n i32)
        \\  (drop (v128.load (local.get $p)))
        \\  (drop (v128.load (global.get $ptr)))
        \\  (if (local.get $n) (then
        \\   (call $reset)
        \\   (call $release (local.get $p) (i32.const 0)))))
        \\ (func $advance (param $p i32) (param $n i32)
        \\  (drop (v128.load (local.get $p)))
        \\  (if (local.get $n) (then
        \\   (call $advance (i32.add (local.get $p) (i32.const 1)) (i32.const 0)))))
        \\ (func (export "run") (param i32)
        \\  (global.set $ptr (call $take (i32.const 16)))
        \\  (call $keep (global.get $ptr) (local.get 0))
        \\  (call $advance (global.get $ptr) (local.get 0))
        \\  (call $release (global.get $ptr) (local.get 0))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(std.mem.eql(u8, site.function, "$keep"), site.live_allocation);
}

test "a global allocation can take its extent from an expression over arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $buf (mut i32) (i32.const 0))
        \\ (func $create (param i32)
        \\  (global.set $buf (call $take (i32.shl (local.get 0) (i32.const 3)))))
        \\ (func (export "run") (param i32)
        \\  (call $create (local.get 0))
        \\  (memory.fill (global.get $buf) (i32.const 0) (i32.shl (local.get 0) (i32.const 3)))
        \\  (call $reset)
        \\  (memory.fill (global.get $buf) (i32.const 0) (i32.shl (local.get 0) (i32.const 3)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "global windows exclude inactive pairs and belong only to witnessed memories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 1 4) (memory $b 1 4) (memory $c 1 4)
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $width (mut i32) (i32.const 0))
        \\ (func (export "save") (param i32 i32)
        \\   (global.set $base (i32.const 0))
        \\   (global.set $width (i32.and (local.get 1) (i32.const 65535)))
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 65535)))
        \\   (memory.fill $a (local.get 0) (i32.const 0) (global.get $width))
        \\   (memory.fill $b (local.get 0) (i32.const 0) (global.get $width))
        \\   (global.set $base (local.get 0)))
        \\ (func $aOnly (export "a")
        \\   (memory.fill $a (global.get $base) (i32.const 0) (global.get $width)))
        \\ (func $bOnly (export "b")
        \\   (memory.fill $b (global.get $base) (i32.const 0) (global.get $width)))
        \\ (func $cOnly (export "c")
        \\   (memory.fill $c (global.get $base) (i32.const 0) (global.get $width))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    try std.testing.expectEqual(2, r.endpoint_relations.published_windows);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$aOnly") or std.mem.eql(u8, site.function, "$bOnly")) {
            try std.testing.expectEqual(.dominated, site.status);
        } else try std.testing.expectEqual(.unproven, site.status);
    }
}

test "global upper invariants pair guarded subtraction across joins" {
    for ([_]struct { change: S = "", amount: S = "(call $min (local.get 2) (local.get $x))", ok: bool = false }{
        .{ .ok = true },
        .{ .amount = "(i32.and (local.get $x) (local.get 2))", .ok = true },
        .{ .amount = "(local.get 2)" },
        .{ .amount = "(call $min (local.get 2) (local.get 1))" },
        .{ .change = "(call $flip)" },
        .{ .change = "(global.set $mode (i32.const 0))" },
    }) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 128, \"i8\", 8);", try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $pending (mut i32) (i32.const 7))
            \\ (global $mode (mut i32) (i32.const 0))
            \\ (func $flip (global.set $mode (i32.eqz (global.get $mode))))
            \\ (func $min (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func (export "step") (param i32 i32 i32) (local $x i32) (local $n i32)
            \\   (global.set $mode (local.get 0))
            \\   (if (global.get $mode) (then (local.set $x (local.get 1)))
            \\      (else (local.set $x (global.get $pending))))
            \\   (local.set $n
            ,
            c.amount,
            ")",
            c.change,
            \\   (if (global.get $mode) (then (return)))
            \\   (global.set $pending (i32.sub (local.get $x) (local.get $n))))
            \\ (func (export "read") (drop (i32.load8_u (i32.add (global.get $items) (global.get $pending))))))
        }));
        try std.testing.expectEqual(c.ok, r.sites.items[0].live_allocation);
    }
}

test "recursive calls resume only at the invoking global read paths" {
    inline for ([_]struct { prefix: S, lo: u32, hi: u32 }{
        .{ .prefix = "(global.set $g (i32.const 160))", .lo = 160, .hi = 168 },
        .{ .prefix = "", .lo = 0, .hi = 4096 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (global $g (mut i32) (i32.const 0))
            \\ (func $maybe (param $n i32)
            \\   (if (i32.gt_u (local.get $n) (i32.const 1))
            \\     (then (call $maybe (i32.sub (local.get $n) (i32.const 1))))
            \\     (else (if (local.get $n) (then (global.set $g (i32.const 168)))))))
            \\ (func $read (drop (i32.load (global.get $g))))
            \\ (func (export "run") (param $n i32)
        ++ case.prefix ++
            \\   (call $maybe (local.get $n))
            \\   (call $read)
            \\   (global.set $g (i32.const 4096))
            \\   (call $maybe (local.get $n))))
        , &.{});
        try std.testing.expectEqual(case.lo, r.sites.items[0].address_min);
        try std.testing.expectEqual(case.hi, r.sites.items[0].address_max);
    }
}
