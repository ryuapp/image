const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "joins preserve capacity correlated with an address at distinct call sites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 3)
        \\ (func $read (param i32)
        \\  (drop (i32.load (local.get 0)))
        \\  (drop (i32.load offset=1 (local.get 0))))
        \\ (func (export "run") (param i32) (local i32)
        \\  (if (local.get 0)
        \\   (then (local.set 1 (i32.const 65532)) (call $read (local.get 1)))
        \\   (else
        \\    (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\    (local.set 1 (i32.const 131068)) (call $read (local.get 1))))
        \\  (drop (i32.load (local.get 1)))
        \\  (drop (i32.load offset=1 (local.get 1)))))
    , &.{});
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i % 2 == 0, site.independent);
}

test "returned interior allocation retains only the common live suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $suffix (param $n i32) (result i32) (local $skip i32)
        \\   (local.set $skip (i32.and (global.get $top) (i32.const 255)))
        \\   (i32.add (call $take (i32.add (local.get $skip) (local.get $n))) (local.get $skip)))
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\   (local.set $n (i32.and (local.get $n) (i32.const 65535)))
        \\   (local.set $p (call $suffix (local.get $n)))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\   (call $reset)
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "typed windows combine deferred growth with the checked capacity on every path" {
    const cases = [_]struct {
        guard: S = "(i32.gt_u (i32.add (local.get $saved) (i32.const 24)) (i32.shl (memory.size) (i32.const 16)))",
        grow: S = "(call $check (local.get $saved) (i32.const 24))",
        initial: S = "(i32.const 32768)",
        valid: bool = false,
    }{
        .{ .valid = true },
        .{ .guard = "(i32.lt_u (i32.shl (memory.size) (i32.const 16)) (i32.add (local.get $saved) (i32.const 24)))", .valid = true },
        .{ .guard = "(i32.gt_u (i32.add (local.get $saved) (i32.const 23)) (i32.shl (memory.size) (i32.const 16)))" },
        .{ .guard = "(i32.gt_u (i32.add (local.get $saved) (i32.const 24)) (i32.shl (memory.size 1) (i32.const 16)))" },
        .{ .guard = "(i32.lt_u (i32.add (local.get $saved) (i32.const 24)) (i32.shl (memory.size) (i32.const 16)))" },
        .{ .grow = "(call $check (local.get $saved) (i32.const 23))" },
        .{ .grow = "(call $check (global.get $other) (i32.const 24))" },
        .{ .grow = "nop" },
        .{ .initial = "(local.get 0)" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (memory 1 4)
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $other (mut i32) (i32.const 32768))
            \\ (func $write (local $saved i32) (local $p i32)
            \\  (local.set $saved (global.get $base))
            ,
            "(if ",
            case.guard,
            " (then ",
            case.grow,
            "))",
            \\  (local.set $p (i32.add (local.get $saved) (i32.const 8)))
            \\  (call $put (local.get $p) (i32.const 0))
            \\  (global.set $base (i32.const 128))
            \\  (call $put (local.get $p) (i32.const 0)))
            \\ (func (export "run") (param i32)
            ,
            "(global.set $base ",
            case.initial,
            ") (call $write) (call $write)))",
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$window", "$base", 0, "i8", 24);
            \\wat.access(subject, "$put", "$window", "i32.store", "0", 12);
        , wat);
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
    }
}

test "a transfer after a guarded call can use a suffix of its exact request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $publish (param $length i32) (param $flag i32)
        \\    (if (i32.eqz (local.get $flag)) (then (return)))
        \\    (global.set $slot (call $take (i32.add (local.get $length) (i32.const 8)))))
        \\ (func (export "run") (param $n i32) (param $flag i32) (local $p i32)
        \\  (if (i32.gt_u (local.get $n) (i32.const 120)) (then (return)))
        \\  (call $publish (i32.const 0) (local.get $flag))
        \\  (if (i32.eqz (local.get $flag)) (then (return)))
        \\  (call $publish (local.get $n) (local.get $flag))
        \\  (local.set $p (global.get $slot))
        \\  (memory.fill (i32.add (local.get $p) (i32.const 8)) (i32.const 0) (local.get $n))
        \\  (memory.fill (i32.add (local.get $p) (i32.const 9)) (i32.const 0) (local.get $n))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a modular difference alone cannot justify a dynamic suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $publish (param $length i32) (param $flag i32)
        \\    (if (i32.eqz (local.get $flag)) (then (return)))
        \\    (global.set $slot (call $take (i32.add (local.get $length) (i32.const 8)))))
        \\ (func (export "run") (param $n i32) (param $flag i32) (local $p i32)
        \\  (call $publish (i32.const 0) (local.get $flag))
        \\  (if (i32.eqz (local.get $flag)) (then (return)))
        \\  (call $publish (local.get $n) (local.get $flag))
        \\  (local.set $p (global.get $slot))
        \\  (memory.fill (i32.add (local.get $p) (i32.const 8)) (i32.const 0) (local.get $n))
        \\  (memory.fill (i32.add (local.get $p) (i32.const 9)) (i32.const 0) (local.get $n))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a fixed load accounts for the memarg and the exact request of its allocation" {
    for ([_]struct { instruction: S, bound: S = "(call $bound (global.get $extra))", valid: bool }{
        .{ .instruction = "i32.load offset=20", .valid = true },
        .{ .instruction = "v128.load offset=8", .valid = true },
        .{ .instruction = "v128.load offset=9", .valid = false },
        .{ .instruction = "i32.load offset=21", .valid = false },
        .{ .instruction = "i32.load offset=20", .bound = "", .valid = false },
        .{ .instruction = "i32.load offset=20", .bound = "(call $bound (local.get 0))", .valid = false },
        .{ .instruction = "i32.load offset=20", .bound = "(call $bound (global.get $extra)) (call $reset)", .valid = false },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $extra (mut i32) (i32.const 0))
            \\ (func (export "replace") (param i32) (global.set $extra (local.get 0)))
            \\ (func $bound (param i32)
            \\   (if (i32.gt_u (local.get 0) (i32.const 128)) (then unreachable)))
            \\ (func (export "run") (param i32) (local $p i32) (local $n i32)
            \\  (local.set $n (i32.and (local.get 0) (i32.const 63)))
            \\  (local.set $p (call $take (i32.add (i32.add (local.get $n) (i32.const 24)) (global.get $extra))))
            \\  (call $check (local.get $p) (i32.const 128))
            ,
            item.bound,
            "(drop (",
            item.instruction,
            " (i32.add (local.get $p) (local.get $n))))))",
        }), &.{});
        try std.testing.expect(r.sites.items[0].status != .unproven);
        try std.testing.expectEqual(item.valid, r.sites.items[0].live_allocation);
    }
}

test "a validated suffix contributes spare capacity only for that snapshot and before the transfer" {
    for ([_]struct { before: S, after: S = "", valid: bool }{
        .{ .before = "(call $bound (global.get $extra))", .valid = true },
        .{ .before = "(call $bound (local.get 1))", .valid = false },
        .{ .before = "(if (local.get 0) (then (call $bound (global.get $extra))))", .valid = false },
        .{ .before = "(call $bound (global.get $extra)) (call $replace (local.get 1))", .valid = false },
        .{ .before = "(call $maybe (global.get $extra) (local.get 0))", .valid = false },
        .{ .before = "", .after = "(call $bound (global.get $extra))", .valid = false },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $extra (mut i32) (i32.const 0))
            \\ (func $replace (export "replace") (param i32) (global.set $extra (local.get 0)))
            \\ (func $bound (param i32)
            \\   (if (i32.gt_u (local.get 0) (i32.const 128)) (then unreachable)))
            \\ (func $maybe (param i32 i32)
            \\   (if (local.get 1) (then return)) (call $bound (local.get 0)))
            \\ (func (export "run") (param i32 i32) (local $p i32) (local $n i32)
            \\  (local.set $n (i32.and (local.get 0) (i32.const 63)))
            ,
            item.before,
            \\  (local.set $p (call $take (i32.add (local.get $n) (global.get $extra))))
            \\  (call $check (local.get $p) (local.get $n))
            \\  (memory.fill (local.get $p) (i32.const 1) (local.get $n))
            ,
            item.after,
            "))",
        }), &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(item.valid, r.sites.items[0].live_allocation);
    }
}

test "correlated result spans use the matching count lane and a stable capacity" {
    const layout =
        \\wat.array(subject, "$bytes", "0", 32, "i8", 16);
    ;
    const module =
        \\(module (memory 1)
        \\ (global $cursor (mut i32) (i32.const 0))
        \\ (func $min (param i32 i32) (result i32)
        \\   (select (local.get 1) (local.get 0) (i32.gt_u (local.get 0) (local.get 1))))
        \\ (func $reserve (param $x i32) (param $len i32) (result i32 i32) (local $n i32)
        \\   (if (i32.eqz (local.get $x)) (then (return (i32.const 0) (i32.const 0))))
        \\   (if (i32.eqz (local.get $len)) (then (return (i32.const -1) (i32.const 100))))
        \\   (global.set $cursor (i32.and (local.get $x) (i32.const 15)))
        \\   (local.set $n (call $min (local.get $len) (i32.sub (i32.const 16) (global.get $cursor))))
        \\   (if (i32.eqz (local.get $n)) (then unreachable))
        \\   (local.get $n) (i32.add (global.get $bytes) (global.get $cursor)))
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $n i32)
        \\   (call $reserve (local.get 0) (local.get 1)) (local.set $p) (local.set $n)
        \\   (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return)))
        \\   (if (local.get $n) (then (memory.fill (local.get $p) (i32.const 1) (local.get $n))))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, layout, module);
    const site = r.sites.items[0];
    try std.testing.expect(site.live_allocation);
    try std.testing.expectEqual(0, site.static_extent.?);
    try std.testing.expectEqual(48, site.endMax());
    try std.testing.expectEqual(16, site.width_max);
    const changes = [_][2]S{
        .{ "(local.get $n) (i32.add", "(global.set $cursor (i32.const 15)) (local.get $n) (i32.add" },
        .{ "(i32.const 16)", "(i32.const 17)" },
        .{ "i32.gt_u", "i32.lt_u" },
        .{ "(i32.const -1)", "(i32.const 1)" },
        .{ "(local.set $p) (local.set $n)", "(local.set $p) (drop) (call $reserve (local.get 1) (local.get 0)) (drop) (local.set $n)" },
    };
    for (changes) |change| {
        const other = try std.mem.replaceOwned(u8, a, module, change[0], change[1]);
        const rejected = try checkedStorage(a, layout, other);
        try std.testing.expect(!rejected.sites.items[0].live_allocation);
    }
}

test "remaining capacity bounds a nonwrapping sum only when subtraction cannot borrow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "65535", "16383" }, .{ true, false }) |limit, valid| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1) (func (export "run") (param i32 i32)
            \\ (local.set 0 (i32.and (local.get 0) (i32.const 65535)))
            \\ (local.set 1 (i32.and (local.get 1) (i32.const 32767)))
            \\ (if (i32.gt_u (local.get 0) (i32.sub (i32.const
        ++ " " ++ limit ++
            \\ ) (local.get 1))) (then unreachable))
            \\ (drop (i32.load8_u (i32.add (local.get 0) (local.get 1))))))
        , &.{});
        try std.testing.expectEqual(valid, r.sites.items[0].independent);
        if (valid) try std.testing.expectEqual(65535, r.sites.items[0].address_max);
    }
}

test "deferred capacity survives hidden padding and multiple calls only after commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $high (mut i32) (i32.const 0))
        \\ (func $plan (param $n i32) (result i32) (local $at i32) (local $end i32)
        \\   (local.set $at (i32.and (i32.load (i32.const 0)) (i32.const 131071)))
        \\   (local.set $end (i32.add (local.get $at)
        \\     (i32.add (local.get $n) (i32.and (i32.load (i32.const 8)) (i32.const 63)))))
        \\   (global.set $high (select (local.get $end) (global.get $high)
        \\     (i32.gt_u (local.get $end) (global.get $high))))
        \\   (local.get $at))
        \\ (func $publish (call $reserve (global.get $high)))
        \\ (func $run (export "run") (param i32) (local $x i32) (local $y i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 1023)))
        \\   (local.set $x (call $plan (local.get 0)))
        \\   (local.set $y (call $plan (i32.const 12)))
        \\   (drop (i32.load offset=8 (local.get $y)))
        \\   (call $publish)
        \\   (memory.fill (local.get $x) (i32.const 0) (local.get 0))
        \\   (drop (i32.load offset=8 (local.get $y)))
        \\   (drop (i32.load offset=9 (local.get $y)))))
    , &.{});
    var i: usize = 0;
    for (r.sites.items) |site| {
        if (!std.mem.eql(u8, site.function, "$run")) continue;
        try std.testing.expectEqual(i == 1 or i == 2, site.independent);
        try std.testing.expect(!site.live_allocation);
        i += 1;
    }
    try std.testing.expectEqual(4, i);
}

test "allocation arithmetic distinguishes a checked suffix from a wrapping size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param i32) (param i32) (local $p i32) (local $n i32)
        \\   (local.set $n (i32.and (local.get 0) (i32.const 65535)))
        \\   (local.set $p (call $take (i32.add (local.get $n) (i32.const 12))))
        \\   (drop (i32.load offset=8 (i32.add (local.get $p) (local.get $n))))
        \\   (drop (i32.load offset=9 (i32.add (local.get $p) (local.get $n))))
        \\   (local.set $p (call $take (i32.add (local.get 1) (i32.const 12))))
        \\   (drop (i32.load offset=8 (i32.add (local.get $p) (local.get 1))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "two independent capacity decisions cover all four outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 3)
        \\(func $run (export "run") (param i32 i32) (local $x i32) (local $y i32)
        \\ (if (local.get 0) (then
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (local.set $x (i32.const 65536))))
        \\ (if (local.get 1) (then
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (local.set $y (i32.const 65536))))
        \\ (drop (i32.load (i32.add (local.get $x) (local.get $y))))
        \\ (drop (i32.load offset=65533 (i32.add (local.get $x) (local.get $y))))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "interior array descriptors retain the common checked suffix across writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\ (global $p (mut i32) (i32.const 0))
        \\ (global $n (mut i32) (i32.const 0))
        \\ (func (export "publish") (param $x i32) (param $n i32)
        \\   (global.set $p (i32.const 0))
        \\   (global.set $n (i32.and (local.get $n) (i32.const 1023)))
        \\   (memory.fill (local.get $x) (i32.const 0)
        \\     (i32.add (i32.shl (global.get $n) (i32.const 3)) (i32.const 16)))
        \\   (global.set $p (i32.add (local.get $x) (i32.shl (global.get $n) (i32.const 2)))))
        \\ (func (export "replace") (param $x i32)
        \\   (global.set $n (i32.const 0))
        \\   (global.set $p (local.get $x))
        \\   (local.set $x (i32.and (local.get $x) (i32.const 1023)))
        \\   (memory.fill (global.get $p) (i32.const 0)
        \\     (i32.add (i32.shl (local.get $x) (i32.const 2)) (i32.const 8)))
        \\   (global.set $n (local.get $x)))
        \\ (func $read (export "read")
        \\   (if (i32.eqz (global.get $p)) (then return))
        \\   (if (i32.eqz (global.get $n)) (then return))
        \\   (memory.fill (global.get $p) (i32.const 0)
        \\     (i32.add (i32.shl (global.get $n) (i32.const 2)) (i32.const 8))))
        \\ (func $large (export "large")
        \\   (memory.fill (global.get $p) (i32.const 0)
        \\     (i32.add (i32.shl (global.get $n) (i32.const 2)) (i32.const 16)))))
    , &.{});
    try std.testing.expectEqual(1, r.endpoint_relations.published_windows);
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) try std.testing.expectEqual(.dominated, site.status);
        if (std.mem.eql(u8, site.function, "$large")) try std.testing.expectEqual(.unproven, site.status);
    }
}

test "bound correlated spare bytes with negative coefficients and shifted origins" {
    for ([_]struct { spare: S, fits: bool }{
        .{ .spare = "(i32.sub (i32.const 126) (local.get $twice))", .fits = true },
        .{ .spare = "(i32.sub (i32.const 125) (local.get $twice))", .fits = false },
        .{ .spare = "(i32.sub (local.get $twice) (i32.const 4))", .fits = true },
        .{ .spare = "(i32.sub (local.get $twice) (i32.const 5))", .fits = false },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func (export "copy") (param i32 i32) (local $n i32) (local $twice i32) (local $dst i32)
            \\   (local.set $n (i32.and (local.get 0) (i32.const 4095)))
            \\   (local.set $twice (i32.shl (i32.or (i32.and (local.get 1) (i32.const 63)) (i32.const 2)) (i32.const 1)))
            \\   (local.set $dst (call $take (i32.add (local.get $n)
            ,
            item.spare,
            \\   )))
            \\   (call $check (local.get $dst) (local.get $n))
            \\   (memory.fill (local.get $dst) (i32.const 0) (local.get $n))))
        }), &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(item.fits, r.sites.items[0].live_allocation);
    }
}

test "compare clipped demands and merged reservations without assuming signed order" {
    for ([_]struct { op: S, clip: bool, fits: bool }{
        .{ .op = "gt_u", .clip = false, .fits = true },
        .{ .op = "lt_u", .clip = false, .fits = false },
        .{ .op = "gt_s", .clip = false, .fits = false },
        .{ .op = "lt_u", .clip = true, .fits = true },
        .{ .op = "gt_u", .clip = true, .fits = false },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const order = "(call $order (local.get $x) (local.get $y))";
        const plain = "(local.get $x)";
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            " (func $order (param i32 i32) (result i32) (select (local.get 0) (local.get 1) (i32.",
            item.op,
            " (local.get 0) (local.get 1))))",
            \\ (func (export "move") (param i32 i32 i32) (local $x i32) (local $y i32) (local $n i32)
            \\   (local $dst i32) (local $len i32)
            \\   (local.set $x (i32.and (local.get 0) (i32.const 4095)))
            \\   (local.set $y (i32.and (local.get 1) (i32.const 4095)))
            \\   (local.set $n (i32.and (local.get 2) (i32.const 255)))
            \\   (local.set $dst (call $take (i32.add (local.get $n)
            ,
            if (item.clip) plain else order,
            "))) (local.set $len (i32.add (local.get $n) ",
            if (item.clip) order else plain,
            \\   ))
            \\   (call $check (local.get $dst) (local.get $len))
            \\   (memory.fill (local.get $dst) (i32.const 0) (local.get $len))))
        }), &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(item.fits, r.sites.items[0].live_allocation);
    }
}
