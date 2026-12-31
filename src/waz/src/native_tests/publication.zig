const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const checkedPrefixModule = @import("fixtures.zig").checkedPrefixModule;

test "bulk counts consume a value but a fill byte or a returned tuple can publish it" {
    const cases = [_]struct { use: []const u8, result: []const u8 = "(i32.const 0)", local: bool }{
        .{ .use = "(memory.copy (i32.const 0) (i32.const 512) (local.get $p))", .local = true },
        .{ .use = "(memory.fill (i32.const 0) (i32.const 0) (local.get $p))", .local = true },
        .{ .use = "(memory.fill (i32.const 0) (local.get $p) (i32.const 1))", .local = false },
        .{ .use = "(memory.copy (i32.const 0) (i32.const 512) (local.get $p))", .result = "(local.get $p)", .local = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "read") (result i32 i32 i32 i32) (local $p i32)
            \\   (local.set $p (global.get $tab))
            \\   (drop (i32.load (local.get $p)))
            ,
            case.use,
            "(return (i32.const 0) (i32.const 1) (i32.const 2) ",
            case.result,
            ")))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        try std.testing.expectEqual(case.local, r.sites.items[0].local_reference != null);
    }
}

test "equal storage cannot merge a published relocation with a private one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$data\", \"0\", 128, \"i32\", 1);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $choose (param i32) (result i32) (local $alias i32)
        \\   (if (local.get 0) (then (return (global.get $data))))
        \\   (global.set $saved (local.tee $alias (global.get $data)))
        \\   (local.get $alias))
        \\ (func (export "run") (param i32)
        \\   (drop (i32.load (call $choose (local.get 0))))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    const site = r.sites.items[0];
    try std.testing.expect(site.live_allocation);
    try std.testing.expect(site.local_reference == null);
    try std.testing.expectEqual(0, site.reference_owners.len);
}

test "receiving a computed static address confines only the unretained call result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $slot (param $n i32) (result i32)
        \\   (i32.add (global.get $tab) (i32.shl (i32.and (local.get $n) (i32.const 7)) (i32.const 2))))
        \\ (func $read (param $n i32) (local $p i32)
        \\   (local.set $p (call $slot (local.get $n)))
        \\   (drop (i32.load (local.get $p))))
        \\ (func $save (param $n i32) (local $p i32)
        \\   (local.set $p (call $slot (local.get $n)))
        \\   (drop (i32.load (local.get $p)))
        \\   (global.set $saved (local.get $p)))
        \\ (func $write (param $n i32)
        \\   (i32.store (call $slot (local.get $n)) (i32.const 1)))
        \\ (func (export "run") (param $n i32)
        \\   (call $read (local.get $n)) (call $save (local.get $n)) (call $write (local.get $n))))
    );
    const c = try r.safetyCounts();
    try std.testing.expectEqual(3, c.within_live_extent);
    try std.testing.expectEqual(2, c.local_references);
    try std.testing.expectEqual(1, c.pairs_separated_by_activation);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$save")) {
            try std.testing.expect(site.local_reference == null);
        } else {
            const owner = site.local_reference orelse return error.MissingOwner;
            try std.testing.expectEqual(.result, owner.kind);
            try std.testing.expectEqual(std.mem.eql(u8, site.function, "$write"), owner.stack_only);
        }
    }
}

test "common fill prefix survives return and branch joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $init (param i32 i32)
        \\ (if (local.get 1)
        \\   (then (memory.fill (local.get 0) (i32.const 0) (i32.const 64)))
        \\   (else (memory.fill (local.get 0) (i32.const 0) (i32.const 16)))))
        \\(func $run (export "run") (param i32)
        \\ (call $init (i32.const 128) (local.get 0))
        \\ (drop (i32.load (i32.load (i32.const 140))))
        \\ (drop (i32.load (i32.load (i32.const 144))))))
    , &.{});
    const sites = report.sites.items;
    var index: usize = 0;
    for (sites) |site| {
        if (!std.mem.eql(u8, site.function, "$run")) continue;
        if (index == 1) try std.testing.expectEqual(0, site.address_max);
        if (index == 3) try std.testing.expect(site.status == .unproven);
        index += 1;
    }
    try std.testing.expectEqual(4, index);
}

test "interior allocation suffix crosses helpers with a hidden dynamic prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param $p i32) (param $n i32)
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\   (drop (i32.load8_u (i32.add (local.get $p) (local.get $n)))))
        \\ (func $forward (param i32 i32)
        \\   (call $read (local.get 0) (local.get 1)))
        \\ (func (export "run") (param $prefix i32) (param $n i32) (local $p i32)
        \\   (if (i32.gt_u (i32.or (local.get $prefix) (local.get $n)) (i32.const 65535)) (then return))
        \\   (local.set $p (call $take (i32.add (local.get $n) (local.get $prefix))))
        \\   (call $forward (i32.add (local.get $p) (local.get $prefix)) (local.get $n))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "inlined append proves only the live nonwrapping prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $g (mut i32) (i32.const 0))
        \\ (func $resetG (global.set $g (i32.const 0)))
        \\ (func (export "run") (param $x i32) (local $p i32)
        \\  (global.set $g (i32.and (local.get $x) (i32.const 65535)))
        \\  (local.set $p (global.get $g))
        \\  (global.set $g (i32.add (local.get $p) (i32.const 12)))
        \\  (call $reserve (global.get $g))
        \\  (drop (i32.load offset=8 (local.get $p)))
        \\  (drop (i32.load offset=9 (local.get $p)))
        \\  (call $resetG)
        \\  (drop (i32.load (local.get $p)))
        \\  (global.set $g (local.get $x))
        \\  (local.set $p (global.get $g))
        \\  (global.set $g (i32.add (local.get $p) (i32.const 12)))
        \\  (call $reserve (global.get $g))
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "saved prefix requires sufficient publication on every path and monotone nested calls" {
    const cases = [_]struct {
        second: []const u8 = "(i32.const 5)",
        body: []const u8 = "",
        pass: bool = false,
    }{
        .{ .pass = true },
        .{ .second = "(i32.const 4)" },
        .{ .body = "(call $reset)" },
        .{ .second = "(i32.const -1)" },
        .{ .body = "(global.set $base (i32.const 128))" },
        .{ .body = "(global.set $base (i32.add (global.get $base) (i32.const -1)))" },
        .{ .body = "(global.set $base (i32.add (global.get $base) (i32.const 2)))", .pass = true },
        .{ .body = "(global.set $base (i32.add (call $rebind (global.get $base)) (i32.const 4)))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $rebind (param i32) (result i32) (global.set $base (i32.const 0)) (local.get 0))
            \\ (func $inner
            ,
            case.body,
            \\ ) (func $nested (call $inner))
            \\ (func (export "run") (param $which i32) (local $saved i32)
            \\   (drop (call $take (i32.const 8)))
            \\   (global.set $base (i32.const 128))
            \\   (call $check (global.get $base) (i32.const 12))
            \\   (local.set $saved (i32.add (global.get $base) (i32.const 4)))
            \\   (call $head (local.get $saved) (i32.const 1))
            \\   (if (local.get $which)
            \\      (then (global.set $base (i32.add (local.get $saved) (i32.const 6))))
            \\      (else (global.set $base (i32.add (local.get $saved)
            ,
            case.second,
            \\ ))))
            \\   (call $nested)
            \\   (i32.store offset=1 (local.get $saved) (i32.const 5))
            \\   (i32.store offset=5 (local.get $saved) (i32.const 5))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$packet", "$base", 0, "i8", 12);
            \\wat.access(subject, "$head", "$packet", "i32.store8", "0", 0);
        , wat);
        try std.testing.expectEqual(3, r.sites.items.len);
        try std.testing.expect(r.sites.items[0].live_allocation);
        errdefer std.debug.print("second={s} body={s}\n", .{ case.second, case.body });
        try std.testing.expectEqual(case.pass, r.sites.items[1].retained_prefix != null);
        if (r.sites.items[1].retained_prefix) |w| {
            try std.testing.expectEqual(2, w.publications.len);
            try std.testing.expectEqual(5, w.start);
            try std.testing.expectEqual(9, w.end);
            try std.testing.expect(r.sites.items[1].projection_anchor == null);
        }
        try std.testing.expect(r.sites.items[2].retained_prefix == null);
    }
}

test "retained prefix needs the same pointer and fits the original member even after a long advance" {
    const cases = [_][]const u8{
        "(if (local.get 0) (then (local.set $p (i32.const 132))))",
        "(if (local.get 0) (then (local.set $p (i32.const 148))))",
        "",
    };
    for (cases, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func (export "run") (param i32) (local $p i32)
            \\   (global.set $base (i32.const 128))
            \\   (call $check (global.get $base) (i32.const 32))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 4)))
            \\   (call $put (local.get $p) (i32.const 1))
            ,
            change,
            \\   (global.set $base (i32.add (local.get $p) (i32.const 16)))
            \\   (i32.store (local.get $p) (i32.const 2))
            \\   (i32.store offset=1 (local.get $p) (i32.const 2))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$short", "$base", 0, "i8", 8);
            \\wat.access(subject, "$put", "$short", "i32.store8", "0", 0);
        , wat);
        try std.testing.expectEqual(3, r.sites.items.len);
        try std.testing.expectEqual(i == 2, r.sites.items[1].retained_prefix != null);
        try std.testing.expect(r.sites.items[2].retained_prefix == null);
    }
}

test "result-only stack prefixes keep their SSA inputs across branches and loop exits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$left", "0", 128, "i8", 16);
        \\wat.array(subject, "$right", "0", 256, "i8", 16);
    ,
        \\(module (memory 1)
        \\ (func $pair (param i32) (result i32 i32 i32)
        \\   (global.get $left) (global.get $right)
        \\   (if (local.get 0) (then (nop)))
        \\   (loop $again (br_if $again (local.get 0)))
        \\   (i32.const 8))
        \\ (func $early (param i32) (result i32 i32 i32)
        \\   (global.get $right) (global.get $left) (i32.const 4)
        \\   (if (local.get 0) (then (nop))) return)
        \\ (func (export "run") (param i32)
        \\   (memory.copy (call $pair (local.get 0)))
        \\   (memory.copy (call $early (local.get 0)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, [_]S{ "$left", "$right", "$right", "$left" }) |site, name| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expect(!site.provenance.unresolved);
        try std.testing.expectEqual(1, site.provenance.sources.len);
        const source = r.allocation_sources[site.provenance.sources[0]];
        try std.testing.expectEqualStrings(name, r.static_objects[source.object.?].name);
    }
}

test "a guarded publication carries its lower bound into a callee without losing other paths" {
    inline for ([_]struct { code: []const u8, low: u32 }{
        .{ .code = "", .low = 128 },
        .{ .code = "(if (local.get 1) (then (global.set $base (i32.const 16))))", .low = 16 },
        .{ .code = "(call $replace (local.get 1))", .low = 0 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$field", "$base", 12, "i32", 1);
        , checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $replace (param i32)
            \\   (if (local.get 0) (then (global.set $base (i32.const 0)))))
            \\ (func $consume
            \\   (call $check (global.get $base) (i32.const 16))
            \\   (drop (i32.load (i32.add (global.get $base) (global.get $field)))))
            \\ (func $forward (call $consume))
            \\ (func (export "run") (param i32 i32)
            \\   (if (i32.lt_u (local.get 0) (i32.const 128)) (then return))
            \\   (global.set $base (local.get 0))
        ++ case.code ++ " (call $forward)))");
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.low, site.relative_anchor.?.low);
    }
}

test "endpoints carried over branches require a continuous published base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$field", "$base", 4, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $addr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $consumer (param i32) (local i32)
        \\   (local.set 1 (call $addr (i32.const 8)))
        \\   (call $check (local.get 1) (if (result i32) (local.get 0) (then (i32.const 1)) (else (i32.const 0))))
        \\   (drop (i32.load (call $addr (global.get $field)))))
        \\ (func (export "run") (param i32) (local i32)
        \\   (global.set $base (i32.const 64))
        \\   (call $consumer (local.get 0))
        \\   (local.set 1 (call $addr (i32.const 8)))
        \\   (if (local.get 0) (then (global.set $base (i32.const 32))))
        \\   (call $reserve (local.get 1))
        \\   (drop (i32.load (call $addr (global.get $field)))))
        \\ (func (export "inherited")
        \\   (call $check (global.get $base) (i32.const 8))
        \\   (drop (i32.load (call $addr (global.get $field)))))
        \\ (func (export "wrapped") (param i32)
        \\   (global.set $base (i32.const -4))
        \\   (call $check (call $addr (i32.const 8)) (local.get 0))
        \\   (drop (i32.load (call $addr (global.get $field))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(eq(site.function, "$consumer"), site.relative_extents.len != 0);
    }
}

test "a guard refines only the publication it dominates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$v", "$b", 4, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $b (mut i32) (i32.const -1))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $b) (local.get 0)))
        \\ (func (export "run") (param i32)
        \\   (global.set $b (local.get 0))
        \\   (call $reserve (call $ptr (i32.const 8)))
        \\   (drop (i32.load (call $ptr (global.get $v))))
        \\   (if (i32.gt_u (local.get 0) (i32.const 4096)) (then return))
        \\   (global.set $b (local.get 0))
        \\   (call $reserve (call $ptr (i32.const 8)))
        \\   (drop (i32.load (call $ptr (global.get $v))))))
    );
    try std.testing.expectEqual(0, r.sites.items[0].relative_extents.len);
    try std.testing.expectEqual(1, r.sites.items[1].relative_extents.len);
}

test "a published reservation base needs a typed source and zero displacement" {
    const cases = [_]struct { source: S = "(global.get $base)", delta: S = "(i32.const 0)", between: S = "", valid: bool = false }{
        .{ .valid = true },
        .{ .source = "(i32.const 160)" },
        .{ .delta = "(i32.const 1)" },
        .{ .delta = "(local.get 0)" },
        .{ .between = "(global.set $copy (i32.const 160))" },
        .{ .between = "(call $resize (i32.const 1))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, flexLayout, try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (global $copy (mut i32) (i32.const 0))
            \\ (func $at (param i32 i32) (result i32)
            \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
            \\ (func (export "run") (param i32)
            \\   (global.set $copy (call $at
            ,
            case.source,
            case.delta,
            "))",
            case.between,
            \\   (call $check (global.get $copy) (i32.const 16))
            \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 16))))
        }));
        try std.testing.expectEqual(case.valid, r.sites.items[0].live_allocation);
    }
}

test "a typed transfer length identifies its checked prefix, not equal integers or stale pointers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$header", "$base", 0, "i32", 4);
        \\wat.flex(subject, "$tail", "$header");
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func (export "start") (param i32) (local $p i32)
        \\   (global.set $base (i32.and (local.get 0) (i32.const 255)))
        \\   (call $check (global.get $base) (i32.const 15))
        \\   (local.set $p (global.get $base))
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $tail))
        \\   (call $check (global.get $base) (global.get $tail))
        \\   (local.set $p (global.get $base))
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $tail))
        \\   (memory.fill (local.get $p) (i32.const 0) (i32.const 16))
        \\   (memory.fill (i32.add (local.get $p) (i32.const 1)) (i32.const 0) (global.get $tail))
        \\   (global.set $base (i32.const 512))
        \\   (call $check (global.get $base) (global.get $tail))
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $tail))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 1, site.relative_extents.len != 0);
    const site = r.sites.items[1];
    try std.testing.expect(site.live_allocation);
    try std.testing.expectEqualStrings("$header", r.relative_views[site.relative_extents[0]].name);
}

test "object demands keep parent bindings through nested returns and publications" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $pass (param i32) (result i32) (local.get 0))
        \\ (func $route (param i32) (result i32) (call $pass (local.get 0)))
        \\ (func $set (param i32) (global.set $slot (local.get 0)))
        \\ (func $publish (param i32) (call $set (call $route (local.get 0))))
        \\ (func (export "run") (local $a i32) (local $b i32)
        \\   (local.set $a (call $take (i32.const 16)))
        \\   (local.set $b (call $take (i32.const 4)))
        \\   (drop (i32.load offset=12 (call $route (local.get $a))))
        \\   (drop (i32.load offset=12 (call $route (local.get $b))))
        \\   (call $publish (local.get $a))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $publish (local.get $b))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $reset)
        \\   (call $publish (local.get $a))
        \\   (drop (i32.load offset=12 (global.get $slot)))))
    , &.{});
    const expected = [_]bool{ true, false, true, false, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected) |site, ok| try std.testing.expectEqual(ok, site.birth != null);
}

test "a record loop binds its own checked product, count, first visit and publication" {
    inline for ([_]struct { optional: bool = false, guard: bool = true, publish: bool = true, product: bool = true, distinct: bool = false, rewind: bool = false, stride: u32 = 20, start: u32 = 0, accepted: bool = false }{
        .{ .accepted = true },
        .{ .optional = true, .accepted = true },
        .{ .guard = false },
        .{ .publish = false },
        .{ .product = false },
        .{ .distinct = true },
        .{ .rewind = true },
        .{ .stride = 24 },
        .{ .start = 1 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const wat = checkedAllocatorModule ++
            \\ (global $cursor (mut i32) (i32.const 200))
            \\ (func $multiply (param i32 i32) (result i32) (local i64)
            \\   (local.set 2 (i64.mul (i64.extend_i32_u (local.get 0)) (i64.extend_i32_u (local.get 1))))
            \\   (if (i64.gt_u (local.get 2) (i64.extend_i32_u (i32.const 500))) (then unreachable))
            \\   (i32.wrap_i64 (local.get 2)))
            \\ (func $place (param i32) (result i32) (local i32)
            \\   (local.set 1 (global.get $cursor))
        ++ (if (case.guard) " (if (i32.eqz (local.get 0)) (then unreachable)) " else " ") ++
            \\   (if (i32.gt_u (local.get 0) (i32.const 500)) (then unreachable))
            \\   (if (i32.gt_u (local.get 1) (i32.sub (i32.const 500) (local.get 0))) (then unreachable))
            \\   (global.set $cursor (i32.add (local.get 1) (local.get 0)))
            \\   (local.get 1))
            \\ (func $consume (param $p i32) (param $n i32) (local $i i32) (local $slot i32)
        ++ std.fmt.comptimePrint(" (local.set $i (i32.const {d})) (loop $fill (local.set $slot (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const {d})))) ", .{ case.start, case.stride }) ++
            \\   (if (i32.eqz (local.get $i)) (then (drop (local.get $n))))
            \\   (i32.store offset=16 (local.get $slot) (i32.const 1))
            \\   (drop (i32.load offset=17 (local.get $slot)))
        ++ (if (case.rewind) " (global.set $cursor (i32.const 200)) " else " ") ++
            \\   (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param i32 i32) (local $base i32)
            \\   (if (local.get 1) (then (global.set $cursor (i32.const 200))))
        ++ (if (case.optional) " (if (local.get 1) (then " else " ") ++
            " (local.set $base (call $place (" ++ (if (case.product) "call $multiply" else "i32.mul") ++ " (local.get 0) (i32.const 20)))) " ++
            (if (case.optional) ")) " else "") ++
            (if (case.publish) " (call $reserve (global.get $cursor)) " else "") ++
            " (if (local.get $base) (then (call $consume (local.get $base) (local.get " ++ (if (case.distinct) "1" else "0") ++ "))))) )";
        const r = try checkedModule(arena.allocator(), wat, &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(case.accepted, r.sites.items[0].live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
    }
}

test "object demand distinguishes call-specific returns and published pointers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $get (param i32) (result i32)
        \\  (if (local.get 0) (then (return (call $take (i32.const 8)))))
        \\  (call $take (i32.const 4)))
        \\ (func $set (param i32)
        \\  (global.set $slot (if (result i32) (local.get 0)
        \\    (then (call $take (i32.const 8)))
        \\    (else (call $take (i32.const 4))))))
        \\ (func (export "run") (param i32)
        \\  (drop (i32.load offset=4 (call $get (i32.const 1))))
        \\  (drop (i32.load offset=4 (call $get (i32.const 0))))
        \\  (drop (i32.load offset=4 (call $get (local.get 0))))
        \\  (call $set (i32.const 1))
        \\  (drop (i32.load offset=4 (global.get $slot)))
        \\  (call $set (i32.const 0))
        \\  (drop (i32.load offset=4 (global.get $slot)))
        \\  (call $set (local.get 0))
        \\  (drop (i32.load offset=4 (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(6, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0 or i == 3, site.live_allocation);
}

test "closed table loops publish the computed bytes only after the last iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$table", "0", 240, "i16", 4);
        \\wat.array(subject, "$dest", "0", 64, "i8", 4);
    ,
        \\(module (memory 1)
        \\ (func $get (param i32)
        \\    (drop (i32.load8_u (i32.add (global.get $dest)
        \\      (i32.load16_u (i32.add (global.get $table) (i32.and (local.get 0) (i32.const 6))))))))
        \\ (func (export "run") (param i32) (local $i i32)
        \\    (loop $fill
        \\      (drop (i32.load16_u (global.get $table)))
        \\      (i32.store16 (i32.add (global.get $table) (i32.shl (local.get $i) (i32.const 1)))
        \\        (i32.trunc_f64_u (f64.nearest (f64.sqrt (f64.convert_i32_u (i32.mul (local.get $i) (local.get $i)))))))
        \\      (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4))))
        \\    (call $get (local.get 0))
        \\    (i32.store8 offset=1 (global.get $table) (local.get 0))
        \\    (drop (i32.load16_u (global.get $table)))))
    );
    var observed = false;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$get")) {
            if (site.width_max == 2) {
                try std.testing.expect(site.initializer != null);
            } else {
                try std.testing.expectEqual(@as(?u32, 1), site.static_extent);
                observed = true;
            }
        } else try std.testing.expect(site.initializer == null);
    }
    try std.testing.expect(observed);
}

test "a prefix view needs every incoming caller and every loop iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = checkedPrefixModule ++
        \\ (func $field (param $p i32)
        \\   (i32.store offset=8 (local.get $p) (i32.const 1)))
        \\ (func $handoff (param $p i32) (result i32)
        \\   (i32.add (local.get $p) (i32.const 4)))
        \\ (func (export "use") (param $n i32) (local $ptr i32)
        \\   (local.set $ptr (call $record (local.get $n)))
        \\   (loop $again
        \\     (call $field (call $handoff (local.get $ptr)))
        \\     (if (local.get $n) (then
        \\       (local.set $ptr (i32.add (call $record (i32.const 0)) (i32.const 8)))))
        \\     (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    ;
    const r = try checkedModule(a, body, &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].pinned_source != null);
    inline for (.{
        .{ "(i32.const 8)))))", "(i32.const 9)))))" },
        .{ "(br_if $again", "(call $open (i32.const 24)) (br_if $again" },
        .{ "(loop $again", "(call $field (local.get $n)) (loop $again" },
        .{ "(global $size (mut", "(global $size (export \"public\") (mut" },
    }) |mutation| {
        const variant = try std.mem.replaceOwned(u8, a, body, mutation[0], mutation[1]);
        try std.testing.expect(!std.mem.eql(u8, body, variant));
        const unproved = try checkedModule(a, variant, &.{});
        try std.testing.expect(!unproved.sites.items[0].live_allocation);
    }
}

test "a conditional endpoint guarantees only the common nonwrapping prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (func (export "run") (param $p i32) (param $flag i32) (local $end i32)
    ;
    const body =
        \\ (if (local.get $flag)
        \\    (then (local.set $end (i32.add (local.get $p) (i32.const 16))))
        \\    (else (local.set $end (i32.add (i32.const 8) (local.get $p)))))
        \\ (call $reserve (local.get $end))
        \\ (drop (i32.load8_u offset=7 (local.get $p)))
        \\ (drop (i32.load8_u offset=8 (local.get $p)))))
    ;
    const bounded = try checkedModule(arena.allocator(), prefix ++ "(local.set $p (i32.and (local.get $p) (i32.const 131071)))" ++ body, &.{});
    try std.testing.expect(bounded.sites.items[0].independent);
    try std.testing.expect(!bounded.sites.items[0].live_allocation);
    try std.testing.expect(bounded.sites.items[1].status == .unproven);
    const wrapping = try checkedModule(arena.allocator(), prefix ++ body, &.{});
    try std.testing.expect(wrapping.sites.items[0].status == .unproven);
}

test "extending a checked endpoint keeps the original dynamic prefix without double counting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $p i32) (param $n i32) (param $flag i32) (local $end i32)
        \\ (local.set $p (i32.and (local.get $p) (i32.const 131071)))
        \\ (local.set $n (i32.or (i32.and (local.get $n) (i32.const 65535)) (i32.const 1)))
        \\ (local.set $end (i32.add (local.get $p) (local.get $n)))
        \\ (if (local.get $flag) (then (local.set $end (i32.add (local.get $end) (i32.const 16)))))
        \\ (call $reserve (local.get $end))
        \\ (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\ (memory.fill (local.get $p) (i32.const 0) (i32.add (local.get $n) (i32.const 1)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "compound addresses carry the shortest common scalar prefix across calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $touch (param i32 i32 i32)
        \\  (if (local.get 2)
        \\   (then (drop (i32.load offset=8 (i32.add (local.get 0) (local.get 1)))) (return)))
        \\  (drop (i32.load offset=12 (i32.add (local.get 0) (local.get 1)))))
        \\ (func $run (export "run") (param i32 i32 i32)
        \\  (call $touch (local.get 1) (local.get 0) (local.get 2))
        \\  (drop (i32.load offset=8 (i32.add (local.get 1) (local.get 0))))
        \\  (drop (i32.load offset=9 (i32.add (local.get 1) (local.get 0))))))
    , &.{});
    var seen: usize = 0;
    for (r.sites.items) |site| {
        if (!std.mem.eql(u8, site.function, "$run")) continue;
        try std.testing.expect(!site.independent and !site.live_allocation);
        try std.testing.expectEqual(seen == 0, site.status == .dominated);
        seen += 1;
    }
    try std.testing.expectEqual(2, seen);
}

test "SSA return edges keep the prefix on a block exit and the suffix on a function exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 64)
        \\ (func $keep (param i32) (result i32)
        \\   (select (i32.const 65536) (i32.const 0) (local.get 0)) (block (i32.const 0) (br 0)))
        \\ (func $exit (result i32)
        \\   (i32.const 0) (block (i32.const 65536) (br 1)))
        \\ (func $conditional (param i32) (result i32)
        \\   (i32.const 65536)
        \\   (block (i32.const 0) (br_if 0 (local.get 0)) (drop)))
        \\ (func (export "read") (param i32)
        \\   (drop (i32.load8_u (call $keep (i32.and (local.get 0) (i32.const 1))))))
        \\(func (export "exit")
        \\   (drop (i32.load8_u (call $exit))))
        \\(func (export "conditional") (param i32)
        \\   (drop (i32.load8_u (call $conditional (i32.and (local.get 0) (i32.const 1)))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(.unproven, site.status);
}

test "publish scaled array windows through either field without confusing units" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const template =
        \\(module (memory 1 16)
        \\ (global $p (mut i32) (i32.const 0))
        \\ (global $n (mut i32) (i32.const 0))
        \\ (func (export "set") (param $base i32) (param $count i32)
        \\   (local.set $base (i32.and (local.get $base) (i32.const 65535)))
        \\   (local.set $count (i32.and (local.get $count) (i32.const {d})))
        \\   (global.set $p (i32.const 0))
        \\   (global.set $n (local.get $count))
        \\   (memory.fill (local.get $base) (i32.const 0)
        \\     (i32.mul (local.get $count) (i32.const 12)))
        \\   (global.set $p (local.get $base)))
        \\ (func $consume (export "use")
        \\   (memory.fill (global.get $p) (i32.const 0)
        \\     (i32.mul (global.get $n) (i32.const 12))))
        \\ (func $reversed (export "reverse")
        \\   (memory.fill (global.get $n) (i32.const 0)
        \\     (i32.mul (global.get $p) (i32.const 12)))))
    ;
    for ([_]u32{ 4095, 65535, std.math.maxInt(u32) }, 0..) |mask, k| {
        const r = try checkedModule(a, try std.fmt.allocPrint(a, template, .{mask}), &.{});
        try std.testing.expectEqual(3, r.sites.items.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(k < 2)), r.endpoint_relations.published_windows);
        for (r.sites.items) |site| {
            if (k == 0 and std.mem.eql(u8, site.function, "$consume")) {
                try std.testing.expectEqual(.dominated, site.status);
                try std.testing.expect(!site.independent);
            } else try std.testing.expectEqual(.unproven, site.status);
        }
    }
}

test "counted stores establish a physical prefix only at regular loop completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "", "(br_if $done (local.get $skip))" }, .{ "40", "41", "40" }, 0..) |branch, offset, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 2)
            \\ (func (export "run") (param $base i32) (param $skip i32)
            \\   (local $i i32)
            \\   (block $done
            \\     (loop $fill
        ++ branch ++
            \\       (i32.store offset=4 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 12))) (i32.const 17))
            \\       (i32.store8 offset=5 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 12))) (local.get $skip))
            \\       (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4)))))
        ++ "   (drop (i32.load offset=" ++ offset ++ " (local.get $base)))))", &.{});
        try std.testing.expectEqual(3, r.sites.items.len);
        const load = r.sites.items[2];
        try std.testing.expectEqual(k == 0, load.status != .unproven);
        try std.testing.expect(!load.independent and !load.live_allocation);
    }
}

test "affine strides are instantiated only for the call that supplies the constant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$table", "0", 256, "i32", 8);
    ,
        \\(module (memory 1)
        \\ (func $slot (param $base i32) (param $i i32) (param $shift i32) (result i32)
        \\  (if (i32.ge_u (local.get $i) (i32.const 8)) (then unreachable))
        \\  (i32.add (local.get $base) (i32.shl (local.get $i) (local.get $shift))))
        \\ (func $scaled (param $base i32) (param $i i32) (param $scale i32) (result i32)
        \\  (i32.add (i32.mul (local.get $scale) (local.get $i)) (local.get $base)))
        \\ (func (export "run") (param $i i32) (param $s i32)
        \\  (local.set $i (i32.and (local.get $i) (i32.const 7)))
        \\  (drop (i32.load (call $slot (global.get $table) (local.get $i) (i32.const 34))))
        \\  (drop (i32.load (call $slot (global.get $table) (local.get $i) (i32.const 3))))
        \\  (drop (i32.load (call $slot (global.get $table) (local.get $i) (local.get $s))))
        \\  (drop (i32.load (call $scaled (global.get $table) (local.get $i) (i32.const 4))))
        \\  (drop (i32.load (call $scaled (global.get $table) (local.get $i) (i32.const 5))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    for ([_]usize{ 0, 3 }) |i| {
        try std.testing.expectEqual(284, sites[i].address_max);
        try std.testing.expect(sites[i].live_allocation);
        try std.testing.expect(sites[i].local_reference != null);
    }
    for ([_]usize{ 1, 2, 4 }) |i| {
        try std.testing.expect(sites[i].address_max > 284);
        try std.testing.expect(!sites[i].live_allocation);
    }
}

test "caller-specific ordered bounds retain each tuple result through wrappers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $pair (param $a i32) (param $b i32) (result i32 i32)
        \\  (select (local.get $a) (local.get $b) (i32.gt_u (local.get $b) (local.get $a)))
        \\  (select (local.get $b) (local.get $a) (i32.le_u (local.get $a) (local.get $b))))
        \\(func $relay (param i32 i32) (result i32 i32) (call $pair (local.get 1) (local.get 0)))
        \\(func $ambiguous (param $a i32) (param $b i32) (param $test i32) (result i32)
        \\  (if (local.get $test) (then
        \\    (return (select (local.get $a) (local.get $b) (i32.lt_u (local.get $a) (local.get $b))))))
        \\  (select (local.get $a) (local.get $b) (i32.gt_u (local.get $a) (local.get $b))))
        \\(func $signed (param $a i32) (param $b i32) (result i32)
        \\  (select (local.get $a) (local.get $b) (i32.lt_s (local.get $a) (local.get $b))))
        \\(func $run (export "run") (param $v i32) (param $test i32)
        \\  (local $lo i32) (local $hi i32)
        \\  (call $relay (local.get $v) (i32.const 31)) (local.set $hi) (local.set $lo)
        \\  (drop (i32.load8_u (local.get $lo)))
        \\  (drop (i32.load8_u (local.get $hi)))
        \\  (call $relay (i32.const 2047) (local.get $v)) (local.set $hi) (local.set $lo)
        \\  (drop (i32.load8_u (local.get $lo)))
        \\  (drop (i32.load8_u (local.get $hi)))
        \\  (drop (i32.load8_u (call $ambiguous (local.get $v) (i32.const 15) (local.get $test))))
        \\  (drop (i32.load8_u (call $signed (local.get $v) (i32.const 15))))
        \\  (local.set $v (select (i32.const 7) (i32.const 1007) (local.get $test)))
        \\  (call $relay (local.get $v) (i32.const 399)) (local.set $hi) (local.set $lo)
        \\  (drop (i32.load8_u (local.get $lo)))
        \\  (drop (i32.load8_u (local.get $hi)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(8, sites.len);
    try std.testing.expectEqual(31, sites[0].address_max);
    try std.testing.expectEqual(31, sites[1].address_min);
    try std.testing.expectEqual(2047, sites[2].address_max);
    try std.testing.expectEqual(2047, sites[3].address_min);
    for (sites[4..6]) |site| try std.testing.expect(site.address_max > 2047);
    for (sites[6..], [_][2]u32{ .{ 7, 399 }, .{ 399, 1007 } }) |site, expected| {
        try std.testing.expectEqual(2, site.address_ranges.len);
        for (site.address_ranges, expected) |range, value| {
            try std.testing.expectEqual(value, range.low);
            try std.testing.expectEqual(value, range.high);
        }
    }
}

test "clipped increments follow the same remaining length on every loop edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $small (param i32 i32) (result i32)
        \\  (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        \\(func $consume (param $stop i32) (param $count i32) (param $v i32)
        \\  (local $k i32)
        \\  (loop $repeat
        \\    (drop (i32.load8_u (local.get $stop)))
        \\    (drop (i32.load8_u (local.get $k)))
        \\    (local.set $k (select (local.get $stop) (local.get $k) (local.get $v)))
        \\    (local.set $count (i32.sub (local.get $count) (i32.const 1)))
        \\    (br_if $repeat (local.get $count))))
        \\(func $run (export "run") (param $p i32) (param $end i32) (param $size i32)
        \\  (local $n i32)
        \\  (local.set $p (i32.and (local.get $p) (i32.const 255)))
        \\  (local.set $end (i32.and (local.get $end) (i32.const 255)))
        \\  (local.set $size (i32.and (local.get $size) (i32.const 31)))
        \\  (local.set $n (call $small (local.get $size) (i32.sub (local.get $end) (local.get $p))))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (drop (i32.load8_u (i32.add (local.get $p) (local.get $n))))
        \\  (if (i32.gt_u (local.get $p) (local.get $end)) (then return))
        \\  (local.set $n (call $small (local.get $size) (i32.sub (local.get $end) (i32.add (local.get $p) (i32.const 1)))))
        \\  (drop (i32.load8_u (i32.add (local.get $p) (local.get $n))))
        \\  (local.set $n (call $small (local.get $size) (i32.sub (local.get $end) (local.get $p))))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (drop (i32.load8_u (i32.add (local.get $p) (local.get $n)))))
        \\(func $loop (export "loop") (param $end i32) (param $v i32)
        \\  (local $p i32) (local $n i32)
        \\  (local.set $end (i32.and (local.get $end) (i32.const 255)))
        \\  (if (i32.eqz (local.get $end)) (then return))
        \\  (loop $next
        \\    (if (local.get $v) (then (local.set $p (i32.add (local.get $p) (i32.const 1)))))
        \\    (local.set $n (call $small (i32.const 31) (i32.sub (local.get $end) (local.get $p))))
        \\    (local.set $p (i32.add (local.get $p) (local.get $n)))
        \\    (call $consume (local.get $p) (i32.const 2) (local.get $v))
        \\    (drop (i32.load8_u (local.get $p)))
        \\    (br_if $next (i32.lt_u (local.get $p) (local.get $end))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(8, sites.len);
    var index: usize = 0;
    for (sites) |site| {
        if (eq(site.function, "$run")) {
            // At p = 255 the unguarded subtraction can wrap. The guard
            // on p does not establish end >= p + 1 in the third expression.
            const want: u32 = if (index < 3) 286 else 255;
            if (index == 0 or index == 3) {
                try std.testing.expectEqual(want, site.endMax());
            } else try std.testing.expectEqual(want, site.address_max);
            index += 1;
        } else {
            // The callee forwards stop unchanged and saves a selected
            // copy. Both depend on a later refinement at the call.
            try std.testing.expectEqual(255, site.address_max);
        }
    }
    try std.testing.expectEqual(5, index);
}

test "correlated address terms keep all alternatives through nested joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\  (func $reverse (param $start i32) (param $value i32) (result i32)
        \\    (i32.sub (local.get $start) (i32.mul (i32.const 3) (local.get $value))))
        \\  (func $run (export "run") (param $arg i32) (param $which i32)
        \\    (local $base i32) (local $i i32) (local $save i32)
        \\    (local.set $i (i32.and (local.get $arg) (i32.const 31)))
        \\    (local.set $base (i32.add (i32.mul (local.get $i) (i32.const 3)) (i32.const 127)))
        \\    (drop (i32.load8_u (call $reverse (local.get $base) (local.get $i))))
        \\    (if (local.get $which)
        \\      (then (local.set $base (i32.const 383)) (local.set $i (i32.const 100)))
        \\      (else (local.set $base (i32.const 107)) (local.set $i (i32.const 7))))
        \\    (drop (i32.load8_u (call $reverse (local.get $base) (local.get $i))))
        \\    (local.set $save (i32.sub (local.get $base) (i32.mul (local.get $i) (i32.const 3))))
        \\    (drop (i32.load8_u (local.get $save)))
        \\    (if (i32.and (local.get $arg) (i32.const 32)) (then (local.set $i (i32.const 0))))
        \\    (drop (i32.load8_u (call $reverse (local.get $base) (local.get $i))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    try std.testing.expectEqual(127, sites[0].address_min);
    try std.testing.expectEqual(127, sites[0].address_max);
    const expected = [_]u32{ 83, 86, 107, 383 };
    for (sites[1..], [_]usize{ 2, 2, 4 }) |site, count| {
        try std.testing.expectEqual(count, site.address_ranges.len);
        for (site.address_ranges, expected[0..count]) |part, value| {
            try std.testing.expectEqual(value, part.low);
            try std.testing.expectEqual(value, part.high);
        }
    }
}

test "equivalent cursor snapshots preserve the header loan only on matching paths" {
    for ([_]struct {
        between: []const u8 = "",
        second: []const u8 = "(local.get $delta)",
        update: []const u8 = "",
        pass: bool = false,
    }{
        .{ .pass = true },
        .{ .between = "(global.set $other (i32.const 20))", .pass = true },
        .{ .between = "(global.set $base (i32.const 120))" },
        .{ .between = "(call $change)" },
        .{ .second = "(i32.const 5)" },
        .{ .update = "(if (local.get $flag) (then (local.set $next (i32.const 130))))" },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $other (mut i32) (i32.const 0))
            \\ (func $change (global.set $base (i32.const 120)))
            \\ (func (export "run") (param $flag i32) (local $first i32) (local $cursor i32)
            \\   (local $delta i32) (local $saved i32) (local $next i32)
            \\   (drop (call $take (i32.const 8)))
            \\   (global.set $base (i32.const 128))
            \\   (local.set $cursor (global.get $base))
            ,
            case.between,
            \\   (local.set $first (global.get $base))
            \\   (call $check (local.get $first) (i32.const 12))
            \\   (local.set $delta (select (i32.const 4) (i32.const 5) (local.get $flag)))
            \\   (local.set $saved (i32.add (local.get $first) (local.get $delta)))
            \\   (local.set $next (i32.add (local.get $cursor)
            ,
            case.second,
            \\   ))
            \\   (call $head (local.get $saved) (i32.const 1))
            ,
            case.update,
            \\   (global.set $base (i32.add (local.get $next) (i32.const 5)))
            \\   (i32.store offset=1 (local.get $saved) (i32.const 2))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$packet", "$base", 0, "i8", 12);
            \\wat.access(subject, "$head", "$packet", "i32.store8", "0", 0);
        , wat);
        errdefer std.debug.print("cursor snapshot case {d}\n", .{i});
        const sites = r.sites.items;
        try std.testing.expectEqual(case.pass, sites[1].retained_prefix != null);
        if (case.pass) {
            const first = sites[0].local_reference orelse return error.MissingOwner;
            const patch = sites[1].local_reference orelse return error.MissingOwner;
            try std.testing.expectEqual(first.root_instruction, patch.root_instruction);
        }
    }
}
