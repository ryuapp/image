const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "integer return slices keep per-call masks across effects and all normal returns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$small", "0", 128, "i8", 16);
    ,
        \\(module (memory 1)
        \\ (global $state (mut i32) (i32.const 0))
        \\ (func $masked (param $bits i32) (result i32) (local $x i32)
        \\   (local.set $x (global.get $state))
        \\   (global.set $state (i32.add (local.get $x) (local.get $bits)))
        \\   (if (i32.eqz (local.get $x)) (then unreachable))
        \\   (i32.and (local.get $x) (i32.sub (i32.shl (i32.const 1) (local.get $bits)) (i32.const 1))))
        \\ (func $either (param i32) (result i32)
        \\   (if (global.get $state) (then (return (i32.const 17))))
        \\   (i32.and (global.get $state) (local.get 0)))
        \\ (func (export "read") (param i32)
        \\   (global.set $state (local.get 0))
        \\   (drop (i32.load8_u (i32.add (global.get $small) (call $masked (i32.const 4)))))
        \\   (drop (i32.load8_u (i32.add (global.get $small) (call $masked (i32.const 6)))))
        \\   (drop (i32.load8_u (i32.add (global.get $small) (call $either (i32.const 7)))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(!sites[1].live_allocation);
    try std.testing.expect(!sites[2].live_allocation);
}

test "a published allocator cursor proves a one-past endpoint only in the reserved memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\(module (memory $a 0 64) (memory $b 0 64)
        \\ (global $cursor (mut i32) (i32.const 0))
        \\ (func $fits (param i32 i32 i32) (result i32)
        \\  (i32.and (i32.le_u (local.get 0) (local.get 2))
        \\    (i32.le_u (local.get 1) (i32.sub (local.get 2) (local.get 0)))))
        \\ (func $alloc (export "alloc") (param $n i32) (result i32)
        \\  (local $p i32) (local $end i32) (local $pages i32)
        \\  (local.set $p (global.get $cursor))
        \\  (if (i32.eqz (call $fits (local.get $p) (local.get $n) (i32.const 4194304))) (then unreachable))
        \\  (local.set $end (i32.add (local.get $p) (local.get $n)))
        \\  (local.set $pages (i32.shr_u (i32.add (local.get $end) (i32.const 65535)) (i32.const 16)))
        \\  (if (i32.gt_u (local.get $pages) (memory.size $a)) (then
        \\    (if (i32.eq (memory.grow $a (i32.sub (local.get $pages) (memory.size $a))) (i32.const -1))
        \\      (then unreachable))))
        \\  (global.set $cursor (local.get $end)) (local.get $p))
        \\ (func $read (export "read") (param $i i32)
        \\  (if (i32.ge_u (local.get $i) (global.get $cursor)) (then (return)))
        \\  (drop (i32.load8_u $a (local.get $i)))
        \\  (drop (i32.load8_u $b (local.get $i)))
        \\  (drop (i32.load8_u $a (global.get $cursor))))
    ;
    const valid = try checkedModule(arena.allocator(), source ++ ")", &.{});
    try std.testing.expectEqual(3, valid.sites.items.len);
    try std.testing.expect(valid.sites.items[0].independent);
    try std.testing.expect(!valid.sites.items[0].live_allocation);
    try std.testing.expect(valid.sites.items[1].status == .unproven);
    try std.testing.expect(valid.sites.items[2].status == .unproven);
    const writer =
        \\ (func $move (export "move") (param i32) (global.set $cursor (local.get 0))))
    ;
    const open = try checkedModule(arena.allocator(), source ++ writer, &.{});
    try std.testing.expect(open.sites.items[0].status == .unproven);
}

test "published transfer addresses preserve the reservation and its size snapshot" {
    const body = flexModule ++
        \\ (global $view (mut i32) (i32.const 0))
        \\ (func $replace (param i32) (global.set $view (local.get 0)))
        \\ (func (export "run") (param i32 i32) (local $off i32)
        \\   (local.set $off (i32.and (local.get 0) (i32.const 255)))
        \\   (call $set (i32.and (local.get 1) (i32.const 65535)))
        \\   (call $resize (i32.add (local.get $off) (global.get $size)))
        \\   (global.set $view (i32.add (global.get $base) (local.get $off)))
        \\   (nop)
        \\   (memory.fill (global.get $view) (i32.const 0) (global.get $size))))
    ;
    for ([_]struct { step: S, ok: bool = false }{
        .{ .step = "", .ok = true },
        .{ .step = "(call $replace (local.get 1))" },
        .{ .step = "(call $set (local.get 1))" },
        .{ .step = "(global.set $view (local.get 0))" },
        .{ .step = "(call $resize (global.get $size))" },
        .{ .step = "(global.set $view (i32.add (global.get $base) (i32.add (local.get $off) (i32.const 5))))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.replaceOwned(u8, a, body, "(nop)", case.step);
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.ok, site.flex_extents.len != 0);
        try std.testing.expect(site.local_reference == null);
    }
}

test "unsigned maximum and rounded endpoints cover dynamic slices but wrapping sums do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "wrapped") (param i32 i32)
        \\   (call $reserve (i32.add (local.get 0) (local.get 1)))
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "rounded") (param i32 i32 i32) (local i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 131071)))
        \\   (local.set 1 (i32.and (local.get 1) (i32.const 65535)))
        \\   (local.set 3 (i32.and (i32.add (i32.add (local.get 0) (local.get 1)) (i32.const 7)) (i32.const -8)))
        \\   (call $reserve (select (local.get 3) (local.get 2) (i32.gt_u (local.get 3) (local.get 2))))
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].independent);
}

test "checked append relates the old cursor to the published end without reviving it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32) (local $p i32) (local $end i32)
        \\  (local.set $p (call $take (local.get $n)))
        \\  (local.set $end (global.get $top))
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $n))
        \\  (drop (call $take (i32.const 8)))
        \\  (drop (i32.load (i32.sub (global.get $top) (i32.const 4))))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (call $reset)
        \\  (memory.fill (i32.sub (local.get $end) (local.get $n)) (i32.const 0) (local.get $n))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[1].status != .unproven);
    try std.testing.expect(r.sites.items[2].live_allocation);
    try std.testing.expect(!r.sites.items[3].live_allocation);
}

test "published physical windows require every writer and both current words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head =
        \\(module (memory 1 4)
        \\ (global $p (mut i32) (i32.const 0))
        \\ (global $n (mut i32) (i32.const 0))
        \\ (func (export "publish") (param i32 i32)
        \\   (global.set $p (i32.const 0))
        \\   (global.set $n (i32.and (local.get 1) (i32.const 65535)))
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 65535)))
        \\   (memory.fill (local.get 0) (i32.const 0) (global.get $n))
        \\   (global.set $p (local.get 0)))
        \\ (func (export "clear") (global.set $p (i32.const 0)))
        \\ (func $use (export "use")
        \\   (memory.fill (global.get $p) (i32.const 1) (global.get $n)))
    ;
    for ([_][]const u8{
        ")",
        "(func (export \"changeWidth\") (global.set $n (i32.const 65535))))",
        "(func (export \"changeBase\") (global.set $p (i32.const 65535))))",
        "(export \"size\" (global $n)))",
    }, 0..) |tail, k| {
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{ head, tail }), &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(k == 0)), r.endpoint_relations.published_windows);
        for (r.sites.items) |site| {
            if (k == 0 and std.mem.eql(u8, site.function, "$use")) {
                try std.testing.expectEqual(.dominated, site.status);
                try std.testing.expect(!site.independent);
            } else try std.testing.expectEqual(.unproven, site.status);
        }
    }
}

test "a guarded cursor follows the same published slice through the loop and private callers" {
    const guard = "(br_if $done (i32.gt_u (i32.add (local.get $p) (i32.const 32)) (local.get $end)))";
    const cases = [_]struct {
        check: S = guard,
        step: S = "(i32.const 8)",
        ok: bool = false,
    }{
        .{ .ok = true },
        .{ .check = "(br_if $done (i32.ge_u (i32.add (local.get $p) (i32.const 31)) (local.get $end)))", .ok = true },
        .{ .check = "(br_if $done (i32.gt_u (i32.add (local.get $p) (i32.const 31)) (local.get $end)))" },
        .{ .check = "(br_if $done (i32.gt_u (i32.add (local.get $p) (i32.const -1)) (local.get $end)))" },
        .{ .check = "(br_if $done (i32.gt_u (i32.add (local.get $p) (i32.const 32)) (local.get $n)))" },
        .{ .check = "(if (local.get $flag) (then " ++ guard ++ "))" },
        .{ .step = "(i32.const -1)" },
    };
    for (cases, 0..) |case, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $next (mut i32) (i32.const 0))
            \\ (func (export "setup") (param $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 255)) (i32.const 1)))
            \\   (local.set $p (i32.add (global.get $first) (local.get $n)))
            \\   (call $check (i32.add (local.get $p) (local.get $n)) (i32.const 0))
            \\   (global.set $next (local.get $p)))
            \\ (func $read (param $p i32) (param $n i32) (param $flag i32) (local $end i32)
            \\   (local.set $end (i32.add (local.get $p) (local.get $n)))
            \\   (block $done (loop $more
            \\     (br_if $done (i32.gt_u (local.get $p) (i32.const 4096)))
            ,
            case.check,
            \\     (drop (v128.load offset=16 (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p)
            ,
            case.step,
            \\     ))
            \\     (br $more))))
            \\ (func $forward (param i32 i32 i32) (call $read (local.get 0) (local.get 1) (local.get 2)))
            \\ (func (export "consume") (param i32 i32)
            \\   (if (i32.ge_u (local.get 0) (i32.sub (global.get $next) (global.get $first))) (then return))
            \\   (call $forward (i32.add (global.get $next) (i32.const 1)) (local.get 0) (local.get 1))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$first", "0", 320, "i8", 1);
            \\wat.global(subject, "$next").setInitializer(wat.global(subject, "$first"));
        , wat);
        errdefer std.debug.print("cursor case {d}\n", .{index});
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.ok, site.live_allocation);
        if (case.ok) {
            const w = site.published_slice orelse return error.MissingSlice;
            const c = w.cursor orelse return error.MissingGuard;
            try std.testing.expectEqual(1, c.guards.len);
            try std.testing.expectEqual(1, c.advances.len);
            try std.testing.expectEqual(1, site.borrows.len);
        }
    }
}

test "an advancing slice and its exclusive end stay paired through every private call" {
    const cases = [_]struct {
        second: S = "(local.get $end)",
        step: S = "(i32.const 8)",
        read: S = "(i32.load8_u (local.get $p))",
        before: S = "",
        good: bool = false,
    }{
        .{ .good = true },
        .{ .second = "(i32.add (local.get $n) (local.get $p))" },
        .{ .second = "(local.get $flag)" },
        .{ .second = "(i32.add (local.get $end) (i32.const 1))" },
        .{ .step = "(i32.const -1)" },
        .{ .read = "(i32.load16_u (local.get $p))" },
        .{ .before = "(local.set $end (i32.add (local.get $end) (i32.const 1)))" },
    };
    for (cases, 0..) |case, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $next (mut i32) (i32.const 0))
            \\ (func (export "setup") (param $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 255)) (i32.const 1)))
            \\   (local.set $p (i32.add (global.get $first) (local.get $n)))
            \\   (call $check (i32.add (local.get $p) (local.get $n)) (i32.const 0))
            \\   (global.set $next (local.get $p)))
            \\ (func $read (param $p i32) (param $end i32) (param $i i32)
            \\   (local.set $p (i32.add (local.get $p) (i32.shr_u (local.get $i) (i32.const 3))))
            ,
            case.before,
            \\   (if (i32.ge_u (local.get $p) (local.get $end)) (then return))
            \\   (if (i32.gt_u (local.get $p) (i32.const 4096)) (then return))
            \\   (drop
            ,
            case.read,
            \\   ))
            \\ (func $forward (param $p i32) (param $n i32) (param $flag i32) (local $end i32)
            \\   (local.set $end (i32.add (local.get $p) (local.get $n)))
            \\   (call $read (local.get $p) (local.get $end) (local.get $flag))
            \\   (local.set $p (i32.add (local.get $p)
            ,
            case.step,
            \\   ))
            \\   (call $read (local.get $p)
            ,
            case.second,
            \\     (local.get $flag)))
            \\ (func (export "consume") (param i32 i32)
            \\   (if (i32.ge_u (local.get 0) (i32.sub (global.get $next) (global.get $first))) (then return))
            \\   (call $forward (i32.add (global.get $next) (i32.const 1)) (local.get 0) (local.get 1))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$first", "0", 320, "i8", 1);
            \\wat.global(subject, "$next").setInitializer(wat.global(subject, "$first"));
        , wat);
        errdefer std.debug.print("endpoint case {d}\n", .{index});
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.good, site.published_endpoint != null);
        if (site.published_endpoint) |w| {
            try std.testing.expect(site.live_allocation);
            try std.testing.expectEqual(2, w.calls.len);
            try std.testing.expectEqual(1, w.calls[0].advances.len + w.calls[1].advances.len);
            try std.testing.expectEqual(1, w.cursor.guards.len);
            try std.testing.expectEqual(1, w.cursor.advances.len);
        }
    }
}

test "published boundary alternatives include cyclic copies and reject opaque writers" {
    inline for ([_]bool{ false, true }) |untracked| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, "wat.array(subject, \"$first\", \"0\", 320, \"i8\", 1);", checkedAllocatorModule ++
            \\ (global $one (mut i32) (i32.const 0))
            \\ (global $two (mut i32) (i32.const 0))
            \\ (func (export "update") (param i32)
            \\   (global.set $one (select (global.get $two) (global.get $first) (local.get 0)))
            \\   (global.set $two (global.get $one)))
            \\ (func (export "setup") (param $n i32) (local $next i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 31)) (i32.const 1)))
            \\   (local.set $next (i32.add (global.get $first) (local.get $n)))
            \\   (call $check (i32.add (local.get $next) (local.get $n)) (i32.const 0))
            \\   (global.set $one (local.get $next)))
        ++ (if (untracked) " (func (export \"replace\") (param i32) (global.set $two (local.get 0)))" else "") ++
            \\ (func (export "read") (result i32) (i32.load8_u (global.get $two))))
        );
        const site = r.sites.items[0];
        try std.testing.expect(!site.live_allocation);
        const prefix = for (r.reservation_sources) |res| {
            if (res.prefix) |value| break value;
        } else return error.MissingBoundary;
        try std.testing.expectEqual(if (untracked) 0 else 2, prefix.publications.len);
        for (prefix.publications) |entry| {
            try std.testing.expect(entry.may_be_zero);
            try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, entry.positions);
        }
    }
}

test "published tail ties a nullable cursor and bulk width to one checked reservation" {
    const cases = [_]struct {
        protect: S = "(if (i32.eqz (local.get $p)) (then return))",
        size: S = "(i32.add (local.get $n) (i32.const 2))",
        pause: S = "",
        publish: S = "(global.get $limit)",
        writer: S = "",
        guard: S = "(i32.const 4)",
        width: S = "(local.get $n)",
        bulk: bool = false,
        scalar: bool = false,
    }{
        .{ .bulk = true, .scalar = true },
        .{ .size = "(local.get $n)", .bulk = true, .scalar = true },
        .{ .protect = "" },
        .{ .size = "(i32.add (local.get $n) (i32.const -1))" },
        .{ .pause = "(drop (i32.div_u (i32.const 1) (local.get $n)))" },
        .{ .publish = "(global.get $start)" },
        .{ .writer = "(func (export \"reset\") (global.set $limit (i32.const 0)))" },
        .{ .guard = "(i32.const 3)", .bulk = true },
        .{ .width = "(local.get $last)", .scalar = true },
    };
    for (cases, 0..) |case, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $start (mut i32) (i32.const 0))
            \\ (global $limit (mut i32) (i32.const 0))
            \\ (func (export "setup") (param $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 127)) (i32.const 1)))
            \\   (local.set $p (i32.add (i32.add (global.get $first) (local.get $n)) (local.get $n)))
            \\   (call $check (local.get $p)
            ,
            case.size,
            \\   )
            \\   (global.set $start (local.get $p))
            ,
            case.pause,
            \\   (global.set $limit (i32.add (local.get $p) (local.get $n))))
            ,
            case.writer,
            \\ (func $consume (param $p i32) (param $end i32) (param $n i32) (param $last i32)
            ,
            case.protect,
            \\   (if (i32.gt_u (i32.add (local.get $p) (local.get $n)) (local.get $end)) (then return))
            \\   (memory.fill (local.get $p) (i32.const 0)
            ,
            case.width,
            \\   )
            \\   (if (i32.gt_u (local.get $last) (i32.sub (local.get $end)
            ,
            case.guard,
            \\    )) (then return))
            \\   (loop $walk
            \\     (if (i32.gt_u (local.get $p) (local.get $last)) (then return))
            \\     (if (i32.gt_u (local.get $p) (i32.const 4096)) (then return))
            \\     (i32.store (local.get $p) (i32.const 0))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
            \\     (br $walk)))
            \\ (func (export "run") (param i32 i32 i32)
            \\   (call $consume (select (i32.const 0) (global.get $start) (local.get 0))
            ,
            case.publish,
            \\     (i32.and (local.get 1) (i32.const 255)) (i32.and (local.get 2) (i32.const 1023)))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$first\", \"0\", 320, \"i8\", 1);", wat);
        errdefer std.debug.print("published tail case {d}\n", .{index});
        const sites = r.sites.items;
        try std.testing.expectEqual(2, sites.len);
        try std.testing.expectEqual(case.bulk, sites[0].published_tail != null);
        try std.testing.expectEqual(case.scalar, sites[1].published_tail != null);
        if (sites[1].published_tail) |tail| {
            try std.testing.expectEqual(1, sites[1].reference_owners.len);
            try std.testing.expectEqual(2, tail.cursor.guards.len);
            try std.testing.expectEqual(1, tail.cursor.advances.len);
        }
    }
}
