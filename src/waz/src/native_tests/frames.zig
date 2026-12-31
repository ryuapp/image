const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "ordered residue gaps retain all remaining elements in a partial batch" {
    for ([_]S{
        "(i32.lt_u (local.get $i) (local.get $n))",
        "(i32.ge_u (local.get $n) (local.get $i))",
        "(i32.le_u (i32.add (local.get $i) (i32.const 2)) (local.get $n))",
        "(i32.le_u (local.get $i) (i32.sub (local.get $n) (i32.const 3)))",
    }, 0..) |guard, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $batch (param $n i32) (local $i i32)
            \\   (call $check (global.get $base) (local.get $n))
            \\   (loop $items
            \\     (drop (i32.load16_u offset=5 (i32.add (global.get $base) (local.get $i))))
            \\     (local.set $i (i32.add (local.get $i) (i32.const 8)))
            \\     (br_if $items
            ,
            guard,
            \\ )))
            \\ (func (export "run") (param i32)
            \\   (call $batch (i32.add (i32.and (local.get 0) (i32.const 1016)) (i32.const 7)))))
        });
        const r = try checkedStorage(a, flexLayout, code);
        errdefer std.debug.print("ordered residue case {d}\n", .{index});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expect(r.sites.items[0].flex_extents.len != 0);
        try std.testing.expect(r.sites.items[0].live_allocation);
    }
}

test "ordered residue sets retain adjacent count alternatives through a loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $batch (param $n i32) (local $i i32)
        \\   (call $check (global.get $base) (local.get $n))
        \\   (loop $items
        \\     (drop (i32.load16_u offset=4 (i32.add (global.get $base) (local.get $i))))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 8)))
        \\     (br_if $items (i32.le_u (local.get $i) (local.get $n)))))
        \\ (func (export "run") (param i32)
        \\   (call $batch (i32.or (i32.and (local.get 0) (i32.const 1017)) (i32.const 6)))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].flex_extents.len != 0);
    try std.testing.expect(r.sites.items[0].live_allocation);
}

test "an unsigned minimum leaves room for the whole variable tail" {
    for ([_]struct { count: S = "8", tail: S = "4", cmp: S = "lt_u", fits: bool = false }{
        .{ .fits = true },
        .{ .count = "7", .fits = true },
        .{ .count = "6" },
        .{ .tail = "3" },
        .{ .cmp = "lt_s" },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = try std.mem.concat(a, u8, &.{
            flexModule,
            " (func $clip (param i32 i32) (result i32) (select (local.get 0) (local.get 1) (i32.",
            case.cmp,
            \\ (local.get 0) (local.get 1))))
            \\ (func $use (param $p i32) (param $n i32) (param $i i32) (param $d i32)
            \\   (drop (i32.load (i32.add (local.get $p)
            \\     (call $clip (local.get $i) (i32.sub (local.get $n) (local.get $d)))))))
            \\ (func $batch (param $n i32) (param $i i32) (param $d i32)
            \\   (call $check (global.get $base) (local.get $n))
            \\   (call $use (global.get $base) (local.get $n) (local.get $i) (local.get $d)))
            \\ (func (export "run") (param i32 i32 i32)
            \\   (call $batch (i32.add (i32.and (local.get 0) (i32.const 1023)) (i32.const
            ,
            " ",
            case.count,
            ")) (local.get 1) (i32.add (i32.and (local.get 2) (i32.const 3)) (i32.const ",
            case.tail,
            ")))))",
        });
        const r = try checkedStorage(a, flexLayout, code);
        errdefer std.debug.print("variable tail case {d}\n", .{i});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.fits, r.sites.items[0].flex_extents.len != 0);
        if (case.fits) try std.testing.expect(r.sites.items[0].live_allocation);
    }
}

test "strided rectangles retain both dimensions and the neighbor across a helper call" {
    const cases = [_]struct {
        x: S = "1",
        y: S = "1",
        width: S = "$w",
        field: S = "6",
        extra: S = "",
        fits: bool = false,
    }{
        .{ .fits = true },
        .{ .x = "0" },
        .{ .y = "0" },
        .{ .width = "$h" },
        .{ .field = "7" },
        .{ .extra = "(call $resize (i32.const 1))" },
    };
    for (cases, 0..) |c, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = try std.mem.concat(a, u8, &.{
            flexModule,
            " (func $use (param $p i32) (drop (i32.load16_u offset=",
            c.field,
            " (local.get $p))))",
            \\ (func $sample (param $w i32) (param $h i32)
            \\   (local $x i32) (local $y i32) (local $p i32)
            ,
            " (call $check (global.get $base) (i32.shl (i32.mul (local.get ",
            c.width,
            ") (local.get $h)) (i32.const 2)))",
            \\   (loop $rows
            \\     (local.set $x (i32.const 0))
            \\     (loop $cols
            \\       (local.set $p (i32.add (global.get $base)
            \\         (i32.shl (i32.add (local.get $x) (i32.mul (local.get $w) (local.get $y))) (i32.const 2))))
            ,
            c.extra,
            \\       (call $use (i32.add (local.get $p) (i32.shl (local.get $w) (i32.const 2))))
            \\       (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 3)))
            ,
            " (i32.sub (local.get $w) (i32.const ",
            c.x,
            ")))))",
            " (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const 2)))",
            " (i32.sub (local.get $h) (i32.const ",
            c.y,
            "))))))",
            \\ (func (export "run") (param i32 i32)
            \\   (call $sample (i32.add (i32.and (local.get 0) (i32.const 2047)) (i32.const 2))
            \\                 (i32.add (i32.and (local.get 1) (i32.const 63)) (i32.const 2)))))
        });
        const r = try checkedStorage(a, flexLayout, code);
        errdefer std.debug.print("rectangle case {d}\n", .{i});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(c.fits, r.sites.items[0].flex_extents.len != 0);
        if (c.fits) try std.testing.expect(r.sites.items[0].live_allocation);
    }
}

test "a private state identifies the static payload only across complete publications" {
    const cases = [_]struct { initial: S = "0", gap: S = "", extra: S = "", other: S = "2", mid: S = "", fits: bool = false }{
        .{ .fits = true },
        .{ .initial = "9" },
        .{ .other = "9" },
        .{ .gap = "(call $observe)" },
        .{ .gap = "(drop (i32.div_u (local.get 0) (local.get 1)))" },
        .{ .extra = "(export \"payload\" (global $ptr))" },
        .{ .extra = "(export \"tag\" (global $tag))" },
        .{ .extra = "(export \"publish\" (func $publish))" },
        .{ .extra = "(func (export \"swap\") (global.set $ptr (global.get $short)))" },
        .{ .extra = "(func (export \"swap\") (global.set $tag (i32.const 9)))" },
        .{ .mid = "(global.set $tag (i32.const 2)) (global.set $ptr (global.get $short))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $ptr (mut i32) (i32.const 0))
            \\ (global $tag (mut i32) (i32.const
            ,
            " ",
            case.initial,
            \\ ))
            \\ (func $publish (param i32 i32)
            \\   (global.set $tag (local.get 0))
            ,
            case.gap,
            \\   (global.set $ptr (local.get 1)))
            \\ (func (export "open") (call $publish (i32.const 9) (global.get $wide)))
            \\ (func (export "close") (call $publish (i32.const
            ,
            " ",
            case.other,
            \\ ) (global.get $short)))
            \\ (func $read (param i32) (drop (i32.load offset=4 (local.get 0))))
            \\ (func $observe (export "observe") (local $k i32) (local $p i32)
            \\   (local.set $k (global.get $tag))
            ,
            case.mid,
            \\   (local.set $p (global.get $ptr))
            \\   (if (i32.eq (local.get $k) (i32.const 9)) (then (call $read (local.get $p)))))
            ,
            case.extra,
            ")",
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$wide", "0", 144, "i8", 8);
            \\wat.array(subject, "$short", "0", 192, "i8", 4);
        , wat);
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.fits, site.live_allocation);
        if (case.fits) {
            try std.testing.expectEqualStrings("$wide", r.static_objects[site.static_extent.?].name);
            try std.testing.expectEqual(144, site.address_max);
        }
    }
}

test "zero-offset frame members retain independent bounds on bulk initialization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$packet", "$base", 0, "i8", 8);
        \\wat.relative(subject, "$head", "$base", 0, "i8", 4);
    , checkedAllocatorModule ++
        \\ (data $d "123456789")
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $other (mut i32) (i32.const 128))
        \\ (func (export "run")
        \\  (global.set $base (i32.const 128))
        \\  (call $check (global.get $base) (i32.const 12))
        \\  (memory.init $d (i32.add (global.get $base) (global.get $packet)) (i32.const 0) (i32.const 8))
        \\  (memory.init $d (i32.add (global.get $base) (global.get $head)) (i32.const 0) (i32.const 8))
        \\  (memory.init $d (i32.add (global.get $other) (global.get $packet)) (i32.const 0) (i32.const 8))
        \\  (memory.init $d (i32.add (global.get $base) (global.get $packet)) (i32.const 0) (i32.const 9))
        \\  (global.set $base (i32.const 64))
        \\  (memory.init $d (i32.add (global.get $base) (global.get $packet)) (i32.const 0) (i32.const 8))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i == 0, site.live_allocation);
        try std.testing.expectEqual(i == 0, site.relative_extents.len == 1);
    }
}

test "absolute frame pointers cross only epoch-preserving call chains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$field", "$base", 16, "i32", 4);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $addr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param i32)
        \\   (drop (i32.load offset=12 (local.get 0)))
        \\   (drop (i32.load offset=13 (local.get 0))))
        \\ (func $relay (param i32) (call $read (local.get 0)))
        \\ (func $consume (call $relay (call $addr (global.get $field))))
        \\ (func $stale (param i32) (drop (i32.load (local.get 0))))
        \\ (func $rebase (param i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 32)))
        \\   (call $stale (local.get 0)))
        \\ (func $mixed (param i32) (drop (i32.load (local.get 0))))
        \\ (func $pick (param i32)
        \\   (call $mixed (call $addr (global.get $field)))
        \\   (call $mixed (local.get 0)))
        \\ (func (export "run") (param i32)
        \\   (global.set $base (i32.const 64))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 32)))
        \\   (call $consume)
        \\   (call $pick (local.get 0))
        \\   (call $rebase (call $addr (global.get $field)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(eq(site.function, "$read") and site.offset == 12, site.relative_extents.len != 0);
    }
}

test "a checked pitch selects only current slices and bounds the callee's payload" {
    const header =
        \\wat.array(subject, "$field", "0", 320, "i8", 1);
        \\wat.global(subject, "$next").setInitializer(wat.global(subject, "$field"));
    ;
    const body = checkedAllocatorModule ++
        \\ (global $next (mut i32) (i32.const 0))
        \\ (func (export "make") (param $n i32) (local $second i32)
        \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 127)) (i32.const 1)))
        \\   (local.set $second (i32.add (global.get $field) (local.get $n)))
        \\   (call $check (i32.add (local.get $n) (local.get $second)) (i32.const 50))
        \\   (global.set $next (local.get $second)))
        \\ (func $use (param $p i32) (param $len i32)
        \\   (drop (i32.load8_u (i32.sub (local.get $p) (i32.const 1))))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $len)))
        \\ (func $forward (param i32 i32) (call $use (local.get 1) (local.get 0)))
        \\ (func (export "run") (param $n i32) (param $pick i32) (local $stop i32)
        \\   (local.set $stop (global.get $next))
        \\   (if (i32.ge_u (local.get $n) (i32.sub (local.get $stop) (global.get $field))) (then unreachable))
        \\   (call $forward (local.get $n)
        \\     (i32.add (select (local.get $stop) (global.get $field) (local.get $pick)) (i32.const 1)))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "i32.ge_u", .to = "i32.ge_u", .valid = true },
        .{ .from = "i32.ge_u", .to = "i32.gt_u" },
        .{ .from = "i32.ge_u", .to = "i32.ge_s" },
        .{ .from = "(call $forward (local.get $n)", .to = "(call $forward (local.get $pick)" },
        .{ .from = "(select (local.get $stop)", .to = "(select (local.get $n)" },
        .{ .from = "(local.set $stop", .to = "(global.set $next (local.get $n)) (local.set $stop" },
        .{ .from = "(call $forward", .to = "(global.set $next (global.get $field)) (call $forward" },
        .{ .from = "(local.get $pick)) (i32.const 1)", .to = "(local.get $pick)) (i32.const 2)" },
        .{ .from = "(func $forward (param", .to = "(func $forward (export \"direct\") (param" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, header, try std.mem.replaceOwned(u8, a, body, case.from, case.to));
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| try std.testing.expectEqual(case.valid, site.live_allocation);
    }
}

test "a caller supplied end keeps each guarded step in the original flexible frame" {
    const cases = [_]struct {
        guard: S = "(i32.lt_u (local.get $p) (local.get $end))",
        step: S = "4",
        extra: S = "",
        width: S = "i32.load",
        size: S = "(local.get $n)",
        origin: S = "(global.get $base)",
        proven: bool = false,
    }{
        .{ .proven = true },
        .{ .guard = "(i32.ge_u (local.get $end) (local.get $p))", .proven = true },
        .{ .step = "8" },
        .{ .width = "i64.load" },
        .{ .guard = "(i32.lt_s (local.get $p) (local.get $end))" },
        .{ .guard = "(i32.lt_u (local.get $old) (local.get $end))" },
        .{ .size = "(local.get $other)" },
        .{ .extra = "(call $resize (local.get $other))" },
        .{ .origin = "(local.get $cached)", .extra = "(local.set $cached (global.get $base)) (call $open (local.get $n))" },
        .{ .extra = "(call $walk (i32.add (global.get $base) (local.get $other)))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $walk (param $end i32) (local $p i32) (local $old i32)
            \\   (local.set $p (global.get $base))
            \\   (loop $next
            \\     (drop (
            ,
            case.width,
            \\       (local.get $p)))
            \\     (local.set $old (local.get $p))
            \\     (local.set $p (i32.add (local.get $p) (i32.const
            ,
            " ",
            case.step,
            "))) (br_if $next ",
            case.guard,
            \\ )))
            \\ (func $open (param i32) (call $resize (local.get 0)))
            \\ (func (export "run") (param $n i32) (param $other i32)
            \\   (local $cached i32)
            \\   (call $open (local.get $n))
            ,
            case.extra,
            " (call $walk (i32.add ",
            case.origin,
            " ",
            case.size,
            "))))",
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.proven, r.sites.items[0].flex_extents.len != 0);
    }
}

test "an interior reservation covers only its own payload under nonwrapping padding" {
    const module = flexModule ++
        \\ (func (export "run") (param $offset i32) (param $n i32) (local $p i32)
        \\   (drop (call $take (i32.const 4)))
        \\   (local.set $p (i32.add (global.get $base) (i32.and (local.get $offset) (i32.const 255))))
        \\   (global.set $size (i32.and (local.get $n) (i32.const 8191)))
        \\   (call $check (local.get $p) (i32.add (global.get $size) (i32.const 16)))
        \\   (memory.fill (local.get $p) (i32.const 0) (global.get $size))))
    ;
    for ([_][2]S{
        .{ "16", "16" },
        .{ "(i32.and (local.get $n) (i32.const 8191))", "(local.get $n)" },
        .{ "(i32.and (local.get $offset) (i32.const 255))", "(local.get $offset)" },
        .{ "(memory.fill", "(call $set (local.get $offset)) (memory.fill" },
        .{ "(memory.fill", "(call $reset) (memory.fill" },
        .{ "(memory.fill", "(call $resize (i32.const 5)) (memory.fill" },
        .{ "(memory.fill (local.get $p)", "(memory.fill (global.get $base)" },
        .{ "(i32.const 16)", "(i32.const -1)" },
        .{ "(global.get $base)", "(i32.const 160)" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, module, change[0], change[1]);
        const r = try checkedStorage(a, flexLayout, body);
        errdefer std.debug.print("padded reservation case {d}\n", .{i});
        try std.testing.expectEqual(i == 0, r.sites.items[0].flex_extents.len != 0);
    }
}

test "backwards frame displacements bind every argument and keep the allocation epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $end (param i32) (result i32) (i32.add (local.get 0) (i32.const 16)))
        \\ (func $publish (param i32) (global.set $saved (call $end (local.get 0))))
        \\ (func (export "run") (param i32)
        \\   (call $resize (i32.const 12))
        \\   (call $publish (global.get $base))
        \\   (drop (i32.load (i32.sub (global.get $saved) (i32.const 4))))
        \\   (drop (i32.load (i32.sub (global.get $saved)
        \\      (i32.add (i32.const 4) (i32.and (local.get 0) (i32.const 12))))))
        \\   (drop (i32.load (i32.sub (global.get $saved) (i32.const 3))))
        \\   (drop (i32.load offset=1 (i32.sub (global.get $saved) (i32.const 17))))
        \\   (drop (i32.load offset=1 (i32.sub (global.get $saved) (i32.const 18))))
        \\   (drop (i32.load (i32.sub (global.get $saved)
        \\      (i32.add (i32.const 4) (i32.and (local.get 0) (i32.const 15))))))
        \\   (call $resize (i32.const 16))
        \\   (drop (i32.load (i32.sub (global.get $saved) (i32.const 4))))))
    );
    try std.testing.expectEqual(7, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        // At index 3 the operand is 159, but the effective address is
        // 160. Only the independent, four-byte static head covers it.
        try std.testing.expectEqual(i < 2, site.flex_extents.len != 0);
        try std.testing.expectEqual(i == 3, site.static_extent != null);
        try std.testing.expectEqual(i < 2 or i == 3, site.live_allocation);
    }
}

test "derived frame demands include offsets, all callers and construction epochs" {
    for ([_][]const u8{ "(call $resize (i32.const 12))", "(call $resize (i32.const 11))", "" }, 0..) |before, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $use (param i32) (drop (i32.load offset=4 (local.get 0))))
            \\ (func (export "a")
            \\   (call $resize (i32.const 12))
            \\   (call $use (i32.add (global.get $base) (i32.const 8))))
            \\ (func (export "b")
            ,
            before,
            \\   (call $use (i32.add (global.get $base) (i32.const 8))))
            \\ (func (export "stale") (local i32)
            \\   (call $resize (i32.const 12))
            \\   (local.set 0 (global.get $base))
            \\   (call $resize (i32.const 12))
            \\   (drop (i32.load offset=12 (local.get 0)))))
        });
        const r = try checkedStorage(a, flexLayout, body);
        const use = for (r.sites.items) |site| {
            if (site.offset == 4) break site;
        } else return error.MissingAccess;
        try std.testing.expectEqual(i == 0, use.flex_extents.len != 0);
        for (r.sites.items) |site| if (site.offset == 12) {
            try std.testing.expectEqual(0, site.flex_extents.len);
        };
    }
}

test "a returned frame retains its invocation's request and current epoch" {
    const cases = [_]struct { body: []const u8, use: []const u8 = "", ok: bool = false }{
        .{ .body = "(call $resize (local.get 1)) (global.get $base)", .ok = true },
        .{ .body = "(if (local.get 0) (then (global.set $base (i32.const 224)))) (call $resize (local.get 1)) (global.get $base)", .ok = true },
        .{ .body = "(call $resize (local.get 1)) (if (result i32) (local.get 0) (then (global.get $base)) (else (global.get $base)))", .ok = true },
        .{ .body = "(call $resize (local.get 0)) (global.get $base)" },
        .{ .body = "(if (local.get 0) (then (call $resize (local.get 1)))) (global.get $base)" },
        .{ .body = "(if (local.get 0) (then (return (i32.const 1) (global.get $base)))) (call $resize (local.get 1)) (global.get $base)" },
        .{ .body = "(call $resize (local.get 1)) (global.get $base) (call $resize (local.get 1))" },
        .{ .body = "(call $resize (local.get 1)) (global.get $base) (if (local.get 0) (then (global.set $base (i32.const 224))))" },
        .{ .body = "(call $resize (local.get 1)) (global.get $base)", .use = "(call $resize (local.get 1))" },
        .{ .body = "(call $resize (local.get 1)) (global.get $base)", .use = "(global.set $base (i32.const 224))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $open (param i32 i32) (result i32 i32)
            \\   (i32.const 0)
            ,
            case.body,
            \\ )
            \\ (func (export "use") (param i32 i32) (local i32)
            \\   (call $open (local.get 0) (local.get 1)) (local.set 2) drop
            ,
            case.use,
            \\   (memory.fill (local.get 2) (i32.const 0) (local.get 1))))
        });
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.ok, r.sites.items[0].flex_extents.len != 0);
    }
}

test "indexed frame size uses the successful call, stable dimensions and an exact consumer scale" {
    const cases = [_]struct {
        valid: bool = false,
        alternate: S = "0",
        mutate: S = "",
        between: S = "",
        guard: S = "(if (i32.gt_u (local.get 0) (i32.const 1073741823)) (then unreachable))",
        factor: S = "$height",
        select: S = "(br_if $done (i32.eqz (local.get 2)))",
    }{
        .{ .valid = true },
        .{ .valid = true, .guard = "(call $limit (local.get 0))" },
        .{ .alternate = "1" },
        .{ .mutate = "(if (local.get 0) (then (local.set 2 (local.get 0))))" },
        .{ .select = "" },
        .{ .select = "(br_if $done (i32.eqz (local.get 1)))" },
        .{ .factor = "$width" },
        .{ .guard = "" },
        .{ .between = "(global.set $height (local.get 0))" },
        .{ .between = "(call $resize (i32.const 0))" },
        .{ .between = "(global.set $base (i32.const 192))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (global $width (mut i32) (i32.const 0))
            \\ (global $height (mut i32) (i32.const 0))
            \\ (func $bytes (param i32 i32) (result i32)
            \\   (i32.shl (i32.mul (local.get 0) (local.get 1)) (i32.const 2)))
            \\ (func $open (param i32) (result i32 i32)
            ,
            "   (if (local.get 0) (then (return (i32.const 1) (i32.const ",
            case.alternate,
            \\   ))))
            \\   (call $resize (call $bytes (global.get $width) (global.get $height)))
            \\   (i32.const 1) (i32.const 1))
            \\ (func $at (param i32 i32) (result i32)
            \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
            \\ (func $limit (param i32)
            \\   (if (i32.gt_u (local.get 0) (i32.const 1073741823)) (then unreachable)))
            \\ (func $walk (param i32) (local i32)
            ,
            case.guard,
            \\   (block $exit (loop $loop
            \\     (br_if $exit (i32.ge_u (local.get 1) (local.get 0)))
            \\     (i32.store8 offset=3 (call $at (global.get $base) (local.get 1)) (i32.const 42))
            \\     (local.set 1 (i32.add (local.get 1) (i32.const 1))) (br $loop))))
            \\ (func $dispatch (param i32 i32) (local i32)
            \\   (local.set 2 (i32.mul (local.get 1) (local.get 0)))
            ,
            case.mutate,
            \\   (if (local.get 1) (then (call $walk (local.get 2)))))
            \\ (func (export "run") (param i32) (local i32 i32)
            \\  (global.set $height (i32.add (local.get 0) (i32.const 1)))
            \\  (global.set $width (i32.add (local.get 0) (i32.const 7)))
            \\  (block $done
            \\   (call $open (local.get 0)) (local.set 2) (local.set 1)
            ,
            case.select,
            case.between,
            "   (call $dispatch (global.get $width) (global.get ",
            case.factor,
            ")))))",
        });
        const r = try checkedStorage(a, flexLayout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "flexible frames require the same request or a proven smaller demand" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $forward (param i32 i32 i32) (result i32 i32 i32)
        \\   (local.get 0) (local.get 1) (local.get 2))
        \\ (func (export "run") (param i32 i32)
        \\   (call $resize (local.get 0))
        \\   (memory.fill (call $forward (global.get $base) (i32.const 0) (local.get 0)))
        \\   (memory.fill (global.get $base) (i32.const 0) (local.get 1))
        \\   (call $resize (i32.const 17))
        \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 21))
        \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 22))
        \\   (call $resize (i32.const 0))
        \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 5))))
    );
    const expected = [_]bool{ true, false, true, false, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected) |site, ok| {
        try std.testing.expectEqual(ok, site.flex_extents.len != 0);
        try std.testing.expectEqual(ok, site.live_allocation);
    }
}

test "a tail request covers the fixed prefix exactly once for every instruction width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func (export "run") (param i32) (local $n i32)
        \\   (local.set $n (i32.and (local.get 0) (i32.const 255)))
        \\   (call $resize (local.get $n))
        \\   (drop (i32.load (i32.add (global.get $base) (local.get $n))))
        \\   (drop (i32.load offset=1 (i32.add (global.get $base) (local.get $n))))
        \\   (memory.fill (i32.add (global.get $base) (local.get $n)) (i32.const 0) (i32.const 4))
        \\   (memory.fill (i32.add (global.get $base) (local.get $n)) (i32.const 0) (i32.const 5))
        \\   (call $resize (i32.add (local.get $n) (i32.const 16)))
        \\   (drop (v128.load offset=4 (i32.add (global.get $base) (local.get $n))))
        \\   (drop (v128.load offset=5 (i32.add (global.get $base) (local.get $n))))
        \\   (call $check (global.get $base) (local.get $n))
        \\   (drop (i32.load (i32.add (global.get $base) (local.get $n))))))
    );
    for (r.sites.items, [_]bool{ true, false, true, false, true, false, false }) |site, ok| {
        try std.testing.expectEqual(ok, site.flex_extents.len != 0);
        try std.testing.expectEqual(ok, site.live_allocation);
    }
}

test "a private load must fit the tail on both incoming allocation paths" {
    for ([_]bool{ true, false }) |both| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, flexLayout, try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $use (param i32)
            \\   (drop (v128.load offset=4 (i32.add (global.get $base) (local.get 0)))))
            \\ (func (export "run") (param i32 i32) (local $n i32)
            \\   (local.set $n (i32.and (local.get 0) (i32.const 255)))
            \\   (if (local.get 1)
            \\     (then (call $resize (i32.add (local.get $n) (i32.const 16))))
            \\     (else (call $resize (i32.add (i32.const
            ,
            if (both) " 16" else " 15",
            ") (local.get $n))))) (call $use (local.get $n))))",
        }));
        try std.testing.expectEqual(both, r.sites.items[0].live_allocation);
    }
}

test "transfer ends stay correlated across calls, predecessors and frame replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $pair (param $n i32) (param $m i32)
        \\   (memory.fill (global.get $base) (i32.const 0) (local.get $n))
        \\   (memory.fill (i32.add (global.get $base) (local.get $n)) (i32.const 0) (local.get $m))
        \\   (memory.fill (i32.add (global.get $base) (local.get $n)) (i32.const 0) (local.get $n)))
        \\ (func (export "run") (param i32 i32 i32) (local $n i32) (local $m i32)
        \\   (local.set $n (i32.and (local.get 0) (i32.const 255)))
        \\   (local.set $m (i32.and (local.get 1) (i32.const 255)))
        \\   (if (local.get 2)
        \\      (then (call $resize (i32.add (local.get $n) (local.get $m))))
        \\      (else (call $resize (i32.add (local.get $m) (local.get $n)))))
        \\   (call $pair (local.get $n) (local.get $m))
        \\   (if (local.get 2) (then (call $resize (i32.const 1))))
        \\   (memory.fill (i32.add (global.get $base) (local.get $n)) (i32.const 0) (local.get $m))
        \\   (call $resize (i32.add (local.get 0) (local.get 1)))
        \\   (memory.fill (i32.add (global.get $base) (local.get 0)) (i32.const 0) (local.get 1))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    var pairs: usize = 0;
    for (r.sites.items) |site| {
        const pair = std.mem.eql(u8, site.function, "$pair");
        try std.testing.expectEqual(pair and pairs < 2, site.flex_extents.len != 0);
        pairs += @intFromBool(pair);
    }
    try std.testing.expectEqual(3, pairs);
}

test "conditional frame constructors use only their matching call's reachable paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $choose (param i32)
        \\  (if (local.get 0) (then (call $resize (i32.const 32)))
        \\                      (else (call $resize (i32.const 1)))))
        \\ (func (export "run") (param i32)
        \\  (call $choose (i32.const 1))
        \\  (i32.store offset=32 (global.get $base) (i32.const 0))
        \\  (call $choose (i32.const 0))
        \\  (i32.store offset=32 (global.get $base) (i32.const 0))
        \\  (call $choose (local.get 0))
        \\  (i32.store offset=32 (global.get $base) (i32.const 0))))
    );
    try std.testing.expectEqual(@as(usize, 3), r.sites.items.len);
    for (r.sites.items, 0..) |site, i|
        try std.testing.expectEqual(i == 0, site.flex_extents.len != 0);
}

test "flexible frame lengths across calls need stable inputs on all paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "(call $resize (call $count))",
        "(call $resize (call $count)) (call $set (i32.const 77))",
        "(if (local.get 0) (then (call $resize (call $count))))",
        "(call $resize (call $count)) (global.set $base (i32.const 320))",
        "(call $resize (call $count)) (call $replace)",
        "(call $check (i32.add (global.get $base) (i32.const 4)) (call $count))",
    }, 0..) |setup, i| {
        const body = try std.mem.concat(arena.allocator(), u8, &.{
            flexModule,
            \\ (func $replace (call $resize (i32.const 1)))
            \\ (func $write (memory.fill (global.get $base) (i32.const 1) (call $count)))
            \\ (func (export "run") (param i32)
            \\  (call $set (local.get 0))
            ,
            setup,
            " (call $write)))",
        });
        const r = try checkedStorage(arena.allocator(), flexLayout, body);
        try std.testing.expectEqual(i == 0, r.sites.items[0].flex_extents.len != 0);
    }
}

test "a flexible suffix follows guarded reservations on a moving frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "(global.set $flag (i32.const 1))",
        "(global.set $len (i32.const 10))",
        "(global.set $origin (i32.const 8))",
        "(call $check (global.get $origin) (i32.const 8))",
        "(local.set $p (i32.add (local.get $p) (i32.const 1)))",
        "(local.set $p (call $ptr (global.get $tail)))",
    }, 0..) |step, i| {
        const body = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $origin (mut i32) (i32.const 0))
            \\ (global $len (mut i32) (i32.const 0))
            \\ (global $flag (mut i32) (i32.const 0))
            \\ (func $ptr (param i32) (result i32) (i32.add (global.get $origin) (local.get 0)))
            \\ (func $size (result i32) (i32.shl (global.get $len) (i32.const 1)))
            \\ (func $run (param $stride i32) (local $p i32)
            \\   (local.set $p (call $ptr (i32.add (i32.add (global.get $tail) (local.get $stride)) (local.get $stride))))
            \\   (call $check (local.get $p) (if (result i32) (global.get $flag) (then (call $size)) (else (i32.const 0))))
            ,
            step,
            \\   (if (global.get $flag) (then (memory.fill (local.get $p) (i32.const 1) (call $size)))))
            \\ (func (export "start") (param i32 i32 i32)
            \\   (global.set $origin (i32.const 200))
            \\   (global.set $len (i32.and (local.get 1) (i32.const 127)))
            \\   (global.set $flag (local.get 2))
            \\   (call $run (i32.and (local.get 0) (i32.const 15)))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$prefix", "$origin", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$prefix");
        , body);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].flex_extents.len != 0);
    }
}

test "moving flexible members need a complete fixed prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        \\wat.relative(subject, "$prefix", "$base", 4, "i32", 5);
        \\wat.flex(subject, "$tail", "$prefix");
        ,
        \\wat.relative(subject, "$prefix", "$base", 0, "i32", 5);
        \\wat.flex(subject, "$tail", "$prefix");
        \\wat.flex(subject, "$second", "$tail");
    }) |decl| try std.testing.expectError(error.BadStaticSlot, checkedStorage(arena.allocator(), decl, "(module (memory 1) (global $base (mut i32) (i32.const 160)))"));
}

test "flexible storage requires an initialized typed anchor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(arena.allocator(),
        \\wat.flex(subject, "$tail", "$base");
    , "(module (memory 1) (global $base (mut i32) (i32.const 160)))"));
}

test "a strided flexible member borrows the prefix expression only while it stays local" {
    for ([_][]const u8{ "", "(global.set $saved (local.get $p))" }, 0..) |save, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32)
            \\   (loop $rows (drop (i64.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 8)))
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            ,
            save,
            " (call $visit (local.get $p) (local.get $n))))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        const site = r.sites.items[0];
        try std.testing.expect(site.flex_extents.len != 0);
        try std.testing.expect(site.static_extent == null and site.local_reference == null);
        try std.testing.expectEqual(i == 0, site.reference_owners.len != 0);
        try std.testing.expectEqual(i == 0, site.borrows.len != 0);
    }
}

test "frame placement through a predicate keeps the guarded product at its definition" {
    for ([_][]const u8{ "(if (i32.eqz (call $valid (local.get $w) (local.get $h))) (then unreachable))", "" }, 0..) |guard, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $valid (param i32 i32) (result i32)
            \\   (i32.and (i32.lt_u (local.get 0) (i32.const 8192)) (i32.lt_u (local.get 1) (i32.const 8192))))
            \\ (func $visit (param $dummy i32) (param $p i32) (param $n i32) (local $i i32)
            \\   (loop $rows (drop (i64.load (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))))
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (param $w i32) (param $h i32)
            \\   (local $n i32) (local $p i32)
            \\   (local.set $p (global.get $base))
            ,
            guard,
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $p (i32.add (local.get $p) (i32.shl (i32.mul (local.get $w) (local.get $h)) (i32.const 2))))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $visit (i32.const 100) (local.get $p) (local.get $n))))
        });
        const r = try checkedStorage(a, flexLayout, body);
        const extents = r.sites.items[0].flex_extents;
        try std.testing.expectEqual(i == 0, extents.len != 0);
        if (i == 0) try std.testing.expectEqual(@as(?u32, 8), extents[0].stride);
    }
}

test "indexed strided views require a mathematical product and the complete final payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(i32.div_u (i32.sub (i32.const -1) (local.get $width)) (local.get $step))",
        "(i32.div_u (i32.const -1) (local.get $step))",
        "(i32.const -1)",
        "(i32.div_u (i32.sub (i32.const -1) (local.get $width)) (local.get $step))",
        "(i32.div_u (i32.sub (i32.const -1) (local.get $width)) (local.get $step))",
    }, 0..) |limit, i| {
        const compare = if (i == 3) "i32.gt_u" else "i32.ge_u";
        const bytes = if (i == 4) "(local.get $step)" else "(local.get $width)";
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 80)
            \\ (func (export "run") (param $p i32) (param $len i32) (param $step i32) (param $width i32) (param $i i32)
            \\  (if (i32.gt_u (i32.sub (local.get $len) (i32.const 1))
        ++ limit ++
            \\  ) (then return))
            \\  (memory.fill (local.get $p) (i32.const 0)
            \\    (i32.add (local.get $width) (i32.mul (i32.sub (local.get $len) (i32.const 1)) (local.get $step))))
            \\  (if (
        ++ compare ++
            \\    (local.get $i) (local.get $len)) (then return))
            \\  (memory.fill (i32.add (local.get $p) (i32.mul (local.get $i) (local.get $step))) (i32.const 0)
        ++ bytes ++ ")))", &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        const access = r.sites.items[1];
        try std.testing.expectEqual(i != 0, access.status == .unproven);
        try std.testing.expect(!access.live_allocation);
    }
}

test "affine address helpers preserve the entire byte demand through a reservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $at (param $i i32) (param $base i32) (result i32)
        \\   (i32.add (i32.add (local.get $base) (i32.const 3)) (i32.mul (local.get $i) (i32.const 5))))
        \\ (func $next (param $p i32) (param $index i32) (result i32)
        \\   (i32.add (local.get $p) (i32.shl (local.get $index) (i32.const 1))))
        \\ (func (export "run") (param $i i32) (local $n i32)
        \\   (local.set $n (i32.and (local.get $i) (i32.const 63)))
        \\   (call $resize (i32.add (i32.mul (local.get $n) (i32.const 7)) (i32.const 16)))
        \\   (drop (v128.load offset=1 (call $next (call $at (local.get $n) (global.get $base)) (local.get $n))))
        \\   (drop (v128.load offset=2 (call $next (call $at (local.get $n) (global.get $base)) (local.get $n))))
        \\   (call $resize (i32.add (i32.mul (local.get $i) (i32.const 5)) (i32.const 3)))
        \\   (drop (i32.load (call $at (local.get $i) (global.get $base))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, [_]bool{ true, false, false }) |site, ok| {
        try std.testing.expectEqual(ok, site.flex_extents.len != 0);
        try std.testing.expectEqual(ok, site.live_allocation);
    }
}

test "a clipped parameter walk keeps the exact frame through intervening reservations" {
    const cases = [_]struct { gap: S, allocation: S, proven: bool }{
        .{ .gap = " 4", .allocation = "(local.get $size)", .proven = true },
        .{ .gap = " 0", .allocation = "(local.get $size)", .proven = false },
        .{ .gap = " 4", .allocation = "(i32.add (local.get $size) (i32.const 32))", .proven = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $next (param $p i32) (param $n i32) (result i32)
            \\    (i32.add (local.get $p) (i32.shl (local.get $n) (i32.const 2))))
            \\ (func $consume (param $p i32) (param $end i32) (param $stop i32)
            \\    (if (i32.gt_u (local.get $stop) (local.get $end)) (then (local.set $stop (local.get $end))))
            \\    (if (i32.lt_u (local.get $p) (local.get $stop)) (then
            \\      (loop $each
            \\        (drop (i32.load8_u offset=3 (local.get $p)))
            \\        (br_if $each (i32.lt_u (local.tee $p (call $next (local.get $p) (i32.const 1))) (local.get $stop)))))))
            \\ (func $stage (param $len i32) (param $cap i32) (local $end i32)
            \\    (local.set $end (i32.add (global.get $base) (local.get $len)))
            \\    (call $check (i32.add (local.get $end) (i32.add (i32.mul (local.get $len) (i32.const 2)) (i32.const
            ,
            case.gap,
            \\))) (i32.const 8))
            \\    (call $consume (global.get $base) (local.get $end) (local.get $cap)))
            \\ (func $run (export "run") (param $size i32) (param $cap i32)
            \\    (if (i32.gt_u (local.get $size) (i32.const 1023)) (then return))
            \\    (call $resize
            ,
            " ",
            case.allocation,
            \\)
            \\    (call $stage (local.get $size) (local.get $cap))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expectEqual(case.proven, site.live_allocation);
        try std.testing.expectEqual(case.proven, site.flex_extents.len > 0);
    }
}

test "a latch bound covers later trips but only an origin seed needs no initial guard" {
    for ([_]S{ "(global.get $base)", "(local.get $other)" }, 0..) |seed, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $consume (param $p i32) (param $end i32)
            \\   (loop $step
            \\     (drop (i32.load (local.get $p)))
            \\     (br_if $step (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $end)))))
            \\ (func $stage (param $len i32) (param $other i32)
            \\   (call $consume
            ,
            " ",
            seed,
            \\     (i32.add (global.get $base) (local.get $len))))
            \\ (func $run (export "run") (param $size i32) (param $other i32)
            \\   (if (i32.or (i32.gt_u (local.get $size) (i32.const 4096)) (i32.gt_u (local.get $other) (i32.const 4096))) (then return))
            \\   (call $resize (local.get $size))
            \\   (call $stage (local.get $size) (local.get $other))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "a cursor can look back by a step guarded by its exact consumed distance" {
    for ([_]S{ "(i32.ge_u (i32.sub (local.get $p) (local.get $head)) (local.get $step))", "(i32.ge_u (local.get $p) (local.get $head))" }, 0..) |expr, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $consume (param $head i32) (param $end i32) (param $step i32)
            \\    (local $p i32) (local.set $p (local.get $head))
            \\    (loop $each
            \\      (if
            ,
            " ",
            expr,
            \\ (then
            \\        (drop (i32.load (i32.sub (local.get $p) (local.get $step))))))
            \\      (br_if $each (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $end)))))
            \\ (func $stage (param $len i32) (param $step i32)
            \\    (call $consume (global.get $base) (i32.add (global.get $base) (local.get $len)) (local.get $step)))
            \\ (func $run (export "run") (param $size i32) (param $step i32)
            \\    (if (i32.gt_u (local.get $size) (i32.const 1023)) (then return))
            \\    (if (i32.gt_u (local.get $step) (i32.const 8)) (then return))
            \\    (call $resize (local.get $size))
            \\    (call $stage (local.get $size) (local.get $step))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "a cursor can only bound a remaining distance when all entries are ordered" {
    for ([_]S{ "(if (i32.gt_u (local.get $init) (local.get $stop)) (then return))", "" }, 0..) |expr, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $walk (param $origin i32) (param $limit i32) (result i32)
            \\    (local $p i32) (local $next i32)
            \\    (local.set $p (local.get $origin))
            \\    (block $exit (loop $again
            \\      (br_if $exit (i32.ge_u (local.tee $next (i32.add (local.get $p) (i32.const 4))) (local.get $limit)))
            \\      (local.set $p (local.get $next)) (br $again)))
            \\    (i32.shr_u (i32.sub (local.get $limit) (local.get $p)) (i32.const 2)))
            \\ (func $run (export "run") (param $init i32) (param $stop i32)
            \\    (if (i32.or (i32.gt_u (local.get $init) (i32.const 2048)) (i32.gt_u (local.get $stop) (i32.const 8192))) (then return))
            ,
            " ",
            expr,
            \\
            \\    (drop (i32.load8_u (call $walk (local.get $init) (local.get $stop))))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].address_max <= 2048);
    }
}

test "an early loop exit preserves one direction of the distance through a shifted return" {
    for ([_]S{ "(i32.sub (local.get $p) (local.get $origin))", "(i32.sub (local.get $origin) (local.get $p))" }, 0..) |expr, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $walk (param $origin i32) (param $limit i32) (result i32)
            \\    (local $p i32)
            \\    (local.set $p (local.get $origin))
            \\    (block $done (loop $again
            \\      (br_if $done (i32.eq (local.get $p) (local.get $limit)))
            \\      (local.set $p (i32.add (local.get $p) (i32.const 4)))
            \\      (br_if $again (i32.lt_u (local.get $p) (local.get $limit)))))
            \\    (i32.shr_u
            ,
            " ",
            expr,
            \\ (i32.const 2)))
            \\ (func $run (export "run") (param $init i32) (param $stop i32)
            \\    (if (i32.or (i32.gt_u (local.get $init) (i32.const 2048)) (i32.gt_u (local.get $stop) (i32.const 8192))) (then return))
            \\    (drop (i32.load8_u (call $walk (local.get $init) (local.get $stop))))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].address_max <= 2049);
    }
}

test "a look-behind requires the minimum advance of every incoming path" {
    for ([_]S{ "(i32.const 4)", "(i32.const 5)" }, 0..) |expr, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $advance (param $p i32) (param $count i32) (result i32)
            \\    (i32.add (local.get $p) (i32.shl (local.get $count) (i32.const 2))))
            \\ (func $consume (param $origin i32) (param $end i32) (param $count i32)
            \\    (local $p i32) (local $old i32)
            \\    (local.set $p (local.get $origin))
            \\    (loop $next
            \\       (if (i32.gt_u (local.get $p) (local.get $origin)) (then
            \\         (drop (i32.load (i32.sub (local.get $p)
            ,
            " ",
            expr,
            \\)))))
            \\       (local.set $old (local.get $p))
            \\       (if (i32.and (local.get $count) (i32.const 1))
            \\         (then (local.set $p (call $advance (local.get $old) (local.get $count))))
            \\         (else (local.set $p (i32.add (local.get $old) (i32.const 6)))))
            \\       (br_if $next (i32.lt_u (local.get $p) (local.get $end)))))
            \\ (func $stage (param $len i32) (param $count i32)
            \\    (call $consume (global.get $base) (i32.add (global.get $base) (local.get $len)) (local.get $count)))
            \\ (func $run (export "run") (param $size i32) (param $count i32)
            \\    (if (i32.gt_u (local.get $size) (i32.const 4096)) (then return))
            \\    (if (i32.or (i32.eqz (local.get $count)) (i32.gt_u (local.get $count) (i32.const 64))) (then return))
            \\    (call $resize (local.get $size))
            \\    (call $stage (local.get $size) (local.get $count))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "a comparison against the next cursor needs nonwrapping addition" {
    for ([_]S{ "(i32.const 16)", "(i32.const -16)" }, 0..) |expr, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $consume (param $origin i32) (param $end i32)
            \\    (local $p i32)
            \\    (local.set $p (local.get $origin))
            \\    (block $done (loop $next
            \\       (br_if $done (i32.gt_u (i32.add (local.get $p)
            ,
            " ",
            expr,
            \\) (local.get $end)))
            \\       (drop (i32.load (local.get $p)))
            \\       (local.set $p (i32.add (local.get $p) (i32.const 16)))
            \\       (br $next))))
            \\ (func $stage (param $len i32)
            \\    (call $consume (global.get $base) (i32.add (global.get $base) (local.get $len))))
            \\ (func $run (export "run") (param $size i32)
            \\    (if (i32.gt_u (local.get $size) (i32.const 4096)) (then return))
            \\    (call $resize (local.get $size))
            \\    (call $stage (local.get $size))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "a clipped inner walk needs its cursor and its stop bound at every outer call" {
    const cases = [_]struct { selector: S = "(i32.const 0)", extra: S = "", proven: bool = false }{
        .{ .proven = true },
        .{ .extra = "(call $inner (local.get $p) (local.get $limit))", .proven = true },
        .{ .selector = "(local.get $flag)" },
        .{ .extra = "(call $inner (local.get $p) (local.get $other))" },
        .{ .extra = "(call $resize (i32.const 0))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $inner (param $pos i32) (param $cap i32)
            \\    (block $done (loop $next
            \\       (br_if $done (i32.gt_u (i32.add (local.get $pos) (i32.const 8)) (local.get $cap)))
            \\       (drop (i32.load (local.get $pos)))
            \\       (local.set $pos (i32.add (local.get $pos) (i32.const 8)))
            \\       (br $next))))
            \\ (func $parent (param $base i32) (param $limit i32) (param $other i32) (param $flag i32)
            \\    (local $p i32) (local $stop i32) (local $window i32)
            \\    (local.set $p (local.get $base))
            \\    (local.set $stop (local.get $limit))
            \\    (if (local.get $flag) (then (local.set $stop (local.get $other))))
            \\    (loop $scan
            \\       (local.set $window (i32.add (local.get $p) (i32.const 64)))
            \\       (if (i32.gt_u (local.get $window) (local.get $stop)) (then (local.set $window (local.get $stop))))
            \\       (call $inner (local.get $p) (local.get $window))
            ,
            case.extra,
            \\       (br_if $scan (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $limit)))))
            \\ (func $stage (param $size i32) (param $other i32) (param $flag i32)
            \\    (call $parent (global.get $base) (i32.add (global.get $base) (local.get $size)) (local.get $other)
            ,
            " ",
            case.selector,
            \\))
            \\ (func $run (export "run") (param $size i32) (param $other i32) (param $flag i32)
            \\    (if (i32.or (i32.gt_u (local.get $size) (i32.const 4096)) (i32.gt_u (local.get $other) (i32.const 8192))) (then return))
            \\    (call $resize (local.get $size))
            \\    (call $stage (local.get $size) (local.get $other) (local.get $flag))))
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.proven, r.sites.items[0].live_allocation);
    }
}

test "indexed cursor slots preserve a shared origin only across complete lane updates" {
    const module = flexModule ++
        \\ (func $inner (param $head i32) (param $tail i32) (param $end i32)
        \\   (block $done (loop $walk
        \\     (br_if $done (i32.ge_u (local.get $head) (local.get $end)))
        \\     (drop (i32.load (local.get $tail)))
        \\     (local.set $tail (i32.add (local.get $tail) (i32.const 4)))
        \\     (local.set $head (i32.add (local.get $head) (i32.const 4)))
        \\     (br $walk))))
        \\ (func $scan (param $start i32) (param $end i32) (param $index i32)
        \\   (local $p i32) (local $slot i32) (local $q i32)
        \\   (local.set $p (local.get $start))
        \\   (loop $next
        \\     (local.set $slot (i32.shl (i32.and (local.get $index) (i32.const 15)) (i32.const 2)))
        \\     (local.set $q (i32.load (local.get $slot)))
        \\     (i32.store (local.get $slot) (local.get $p))
        \\     (if (i32.lt_u (local.get $q) (local.get $p)) (then
        \\       (drop (i32.load (local.get $q)))
        \\       (call $inner (local.get $p) (local.get $q) (local.get $end))))
        \\     (local.set $index (i32.add (local.get $index) (i32.const 1)))
        \\     (br_if $next (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 4))) (local.get $end)))))
        \\ (func $stage (param $n i32) (param $index i32)
        \\   (memory.fill (i32.const 0) (i32.const 255) (i32.const 64))
        \\   (call $scan (global.get $base) (i32.add (global.get $base) (local.get $n)) (local.get $index)))
        \\ (func $run (export "run") (param $n i32) (param $index i32)
        \\    (if (i32.gt_u (local.get $n) (i32.const 4096)) (then return))
        \\    (call $resize (local.get $n))
        \\    (call $stage (local.get $n) (local.get $index))))
    ;
    const cases = [_]struct { from: S, to: S, direct: bool = false, follower: bool = false, zero: bool = false, floor: bool = false }{
        // The cursor still starts at the anchor when the reservation
        // cannot be shown to extend to the supplied end.
        .{ .from = "(call $resize (local.get $n))", .to = "(call $resize (i32.const 0))", .floor = true },
        .{ .from = "(i32.lt_u (local.get $q) (local.get $p))", .to = "(i32.and (i32.ne (local.get $q) (i32.const 0)) (i32.lt_u (local.get $q) (local.get $p)))", .direct = true, .follower = true, .zero = true },
        .{ .from = "(i32.const 255)", .to = "(i32.const -1)", .direct = true, .follower = true },
        .{ .from = "(i32.store (local.get $slot) (local.get $p))", .to = "(i32.store8 (local.get $slot) (local.get $p))" },
        .{ .from = "(i32.store (local.get $slot) (local.get $p))", .to = "(i32.store (local.get $slot) (local.get $index))" },
        .{ .from = "(i32.store (local.get $slot) (local.get $p))", .to = "(i32.store offset=1 (local.get $slot) (local.get $p))" },
        .{ .from = "(i32.const 255)", .to = "(i32.const 0)" },
        .{ .from = "(i32.const 64)", .to = "(i32.const 60)" },
        .{ .from = "(i32.lt_u (local.get $q)", .to = "(i32.gt_u (local.get $q)" },
        .{ .from = "(i32.add (local.get $tail) (i32.const 4))", .to = "(i32.add (local.get $tail) (i32.const 8))", .direct = true },
        .{ .from = "(local.get $p) (local.get $q) (local.get $end)", .to = "(local.get $p) (local.get $index) (local.get $end)", .direct = true },
        .{ .from = "(call $stage (local.get $n) (local.get $index))", .to = "(call $stage (local.get $n) (local.get $index)) (call $scan (global.get $base) (global.get $base) (local.get $index))" },
        .{ .from = "(i32.load (local.get $slot))", .to = "(i32.load offset=1 (local.get $slot))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = if (case.zero) try std.mem.replaceOwned(u8, a, module, "(i32.const 255)", "(i32.const 0)") else module;
        const wat = try std.mem.replaceOwned(u8, a, source, case.from, case.to);
        try std.testing.expect(!std.mem.eql(u8, source, wat));
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(5, r.sites.items.len);
        var checked: usize = 0;
        for (r.sites.items) |site| {
            if (site.write or site.address_max <= 64) continue;
            const expected = if (eq(site.function, "$inner")) case.follower else case.direct;
            try std.testing.expectEqual(expected, site.live_allocation);
            if (expected or case.floor) try std.testing.expect(site.address_min >= 160);
            checked += 1;
        }
        try std.testing.expectEqual(2, checked);
    }
}

test "a local frame must cover the full cursor access at every call" {
    const cases = [_]struct { pad: S = "7", bound: S = "4096", mid: S = "", proven: bool = false }{
        .{ .proven = true },
        .{ .mid = "(if (local.get $n) (then (call $set (i32.const 12))) (else (call $set (i32.const 7))))", .proven = true },
        .{ .mid = "(if (local.get $n) (then (call $resize (i32.const 0))))" },
        .{ .pad = "6" },
        .{ .bound = "-1" },
        .{ .mid = "(call $resize (i32.const 0))" },
        .{ .mid = "(call $consume (global.get $base) (i32.add (global.get $base) (local.get $n))) (call $check (global.get $base) (i32.const 2))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $consume (param $p i32) (param $end i32)
            \\   (block $done (loop $walk
            \\     (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
            \\     (drop (i32.load offset=3 (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 1)))
            \\     (br $walk))))
            \\ (func $run (export "run") (param $n i32) (local $stop i32)
            \\   (if (i32.gt_u (local.get $n) (i32.const
            ,
            " ",
            case.bound,
            \\)) (then return))
            \\   (call $check (global.get $base)
            \\     (i32.add (local.get $n) (i32.add (i32.const
            ,
            " ",
            case.pad,
            \\) (i32.shr_u (local.get $n) (i32.const 2)))))
            \\   (local.set $stop (i32.add (global.get $base) (local.get $n)))
            ,
            case.mid,
            \\   (call $consume (global.get $base) (local.get $stop))))
            ,
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.proven, r.sites.items[0].live_allocation);
    }
}

test "a caller needs a reservation precisely when its argument reaches a frame read" {
    for ([_]struct { other: S, live: bool }{
        .{ .other = "(i32.const 0)", .live = true },
        .{ .other = "(i32.const 7)", .live = true },
        .{ .other = "(i32.const 8)", .live = false },
        .{ .other = "(i32.and (local.get 0) (i32.const 31))", .live = false },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $read (param $n i32)
            \\   (if (i32.lt_u (local.get $n) (i32.const 8)) (then return))
            \\   (drop (i32.load offset=4 (i32.add (global.get $base) (i32.sub (local.get $n) (i32.const 8))))))
            \\ (func (export "full") (param i32) (local $size i32)
            \\   (local.set $size (i32.and (local.get 0) (i32.const 255)))
            \\   (call $resize (local.get $size))
            \\   (call $read (local.get $size)))
            \\ (func (export "other") (param i32) (call $read
            ,
            case.other,
            ")))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.live, r.sites.items[0].live_allocation);
    }
}

test "the feasible target changes at each level of a forwarded frame demand" {
    for ([_]S{ "(i32.const 0)", "(i32.const 1)", "(local.get 0)" }, 0..) |enable, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $read (param $n i32)
            \\   (drop (i32.load (i32.add (global.get $base) (local.get $n)))))
            \\ (func $forward (param $n i32) (param $enabled i32)
            \\   (if (local.get $enabled) (then (call $read (local.get $n)))))
            \\ (func (export "bound") (param i32) (local $size i32)
            \\   (local.set $size (i32.and (local.get 0) (i32.const 255)))
            \\   (call $resize (local.get $size))
            \\   (call $forward (local.get $size) (i32.const 1)))
            \\ (func (export "bare") (param i32)
            \\   (call $forward (i32.const 24)
            ,
            enable,
            ")))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "nested post-tested walks preserve both factors of one live reservation" {
    const cases = [_]struct {
        fits: bool = false,
        width: S = "$w",
        pitch: S = "$w",
        col_guard: S = "(drop (call $ratio (local.get $w)))",
        row_guard: S = "(drop (call $ratio (local.get $h)))",
        extra: S = "",
        offset: S = "0",
        advance: S = "1",
        mask: S = "255",
    }{
        .{ .fits = true },
        .{ .width = "$h" },
        .{ .pitch = "$h" },
        .{ .col_guard = "" },
        .{ .row_guard = "(drop (call $ratio (local.get $w)))" },
        .{ .col_guard = "(if (local.get 0) (then (drop (call $ratio (local.get $w)))))" },
        .{ .extra = "(call $resize (i32.const 1))" },
        .{ .extra = "(local.set $p (i32.add (local.get $p) (i32.const 1)))" },
        .{ .extra = "(local.set $w (i32.add (local.get $w) (i32.const 1)))" },
        .{ .offset = "1" },
        .{ .advance = "2" },
        .{ .mask = "65535" },
    };
    for (cases, 0..) |c, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            " (func $dims (param i32 i32) (result i32 i32) (i32.and (local.get 0) (i32.const ",
            c.mask,
            ")) (i32.and (local.get 1) (i32.const ",
            c.mask,
            ")))",
            \\ (func $ratio (param i32) (result i32) (i32.div_u (i32.const 7) (i32.shl (local.get 0) (i32.const 1))))
            \\ (func $size (param i32 i32) (result i32) (i32.shl (i32.mul (local.get 0) (local.get 1)) (i32.const 2)))
            \\ (func $ptr (param i32 i32) (result i32) (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
            \\ (func (export "draw") (param i32 i32) (local $p i32) (local $w i32) (local $h i32)
            \\   (local $x i32) (local $y i32) (local $stride i32)
            \\   (call $dims (local.get 0) (local.get 1)) (local.set $h) (local.set $w)
            ,
            " (call $resize (call $size (local.get ",
            c.width,
            ") (local.get $h)))",
            " (local.set $stride (i32.shl (local.get ",
            c.pitch,
            ") (i32.const 2)))",
            " (local.set $p (global.get $base)) (loop $rows ",
            c.row_guard,
            " (local.set $x (i32.const 0)) (loop $cols ",
            c.col_guard,
            c.extra,
            " (i32.store offset=",
            c.offset,
            " (call $ptr (local.get $p) (local.get $x)) (i32.const 7))",
            \\ (br_if $cols (i32.lt_u (local.tee $x (i32.add (local.get $x) (i32.const 1))) (local.get $w))))
            \\ (local.set $p (i32.add (local.get $p) (local.get $stride)))
            ,
            " (br_if $rows (i32.lt_u (local.tee $y (i32.add (local.get $y) (i32.const ",
            c.advance,
            "))) (local.get $h))))))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        errdefer std.debug.print("matrix case {d}\n", .{i});
        try std.testing.expectEqual(c.fits, r.sites.items[0].flex_extents.len != 0);
    }
}
