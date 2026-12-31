const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "an unsigned distance guard relates a moving cursor to its lower endpoint" {
    const layout =
        \\wat.array(subject, "$bank", "$m", 64, "i8", 96);
        \\wat.view(subject, "$window", "$bank", 32, "i8", 48);
        \\wat.window(subject, "$output", "$window", 16, "i8", 32);
    ;
    const prefix =
        \\(module (memory $m 1)
        \\ (func (export "run") (param $i i32) (param $d i32) (local $p i32)
        \\  (local.set $p (i32.add (global.get $output) (i32.and (local.get $i) (i32.const 15))))
        \\  (local.set $d (i32.and (local.get $d) (i32.const 31)))
        \\  (if (i32.or (i32.gt_u (local.get $d) (i32.sub (local.get $p)
    ;
    const suffix =
        \\  )) (i32.eqz (local.get $d))) (then return))
        \\  (drop (i32.load8_u (i32.sub (local.get $p) (local.get $d))))))
    ;
    for ([_][]const u8{
        prefix ++ "(i32.const 96)" ++ suffix,
        prefix ++ "(i32.const 95)" ++ suffix,
        prefix ++ "(i32.const 128)" ++ suffix,
    }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(), layout, source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "an advancing record cursor preserves the bounds of every incoming suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$bank", "0", 64, "i8", 60);
        \\wat.view(subject, "$rows", "$bank", 0, "i32", 5, 3);
        \\wat.view(subject, "$tail", "$bank", 12, "i32", 4, 3);
    ,
        \\(module (memory 1)
        \\ (func $read (param $p i32)
        \\   (drop (i32.load offset=8 (local.get $p)))
        \\   (drop (i32.load offset=9 (local.get $p))))
        \\ (func (export "run") (param $flag i32) (local $p i32)
        \\   (local.set $p (select (global.get $rows) (global.get $tail) (local.get $flag)))
        \\   (loop $walk
        \\     (call $read (local.get $p))
        \\     (br_if $walk (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 12))) (i32.const 112))))
        \\   (drop (i32.load (select (global.get $rows) (i32.sub (global.get $tail) (i32.const 4)) (local.get $flag))))
        \\   (drop (i32.load (select (global.get $tail) (i32.const 76) (local.get $flag))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    var proved: usize = 0;
    for (r.sites.items) |site| {
        const valid = eq(site.function, "$read") and site.offset == 8;
        try std.testing.expectEqual(valid, site.live_allocation);
        if (valid) {
            try std.testing.expectEqual(2, site.static_alternatives.len);
            proved += 1;
        }
    }
    try std.testing.expectEqual(1, proved);
}

test "bulk lengths share the unsigned endpoint with a linked subscript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$buf", "0", 400, "i8", 64);
    ,
        \\(module (memory 1)
        \\ (func (export "fill") (param $i i32)
        \\   (if (i32.gt_u (local.get $i) (i32.const 64)) (then unreachable))
        \\   (memory.fill (i32.add (global.get $buf) (local.get $i)) (i32.const 9)
        \\     (i32.sub (i32.const 64) (local.get $i)))
        \\   (memory.fill (i32.add (local.get $i) (global.get $buf)) (i32.const 9)
        \\     (i32.sub (i32.const 65) (local.get $i)))
        \\   (memory.copy (i32.const 464) (i32.add (local.get $i) (global.get $buf))
        \\     (i32.sub (i32.const 64) (local.get $i))))
        \\ (func (export "carry") (param $x i32)
        \\   (memory.fill (local.get $x) (i32.const 9) (i32.sub (i32.const 0) (local.get $x)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    try std.testing.expectEqual(464, sites[0].endMax());
    try std.testing.expectEqual(465, sites[1].endMax());
    try std.testing.expect(sites[0].live_allocation and !sites[1].live_allocation);
    try std.testing.expect(sites[3].live_allocation and sites[3].static_extent == 0);
    try std.testing.expect(sites[2].copy_separation == .interval);
    try std.testing.expect(sites[4].endMax() >= 1 << 32);
    try std.testing.expect(!sites[4].live_allocation);
}

test "bounded per-iteration results advance cursors but skipped definitions do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $size (param i32) (result i32)
        \\   (i32.and (local.get 0) (i32.const 127)))
        \\ (func (export "advance") (param $x i32) (local $i i32) (local $p i32) (local $q i32) (local $n i32)
        \\   (loop $again
        \\    (local.set $n (call $size (i32.add (local.get $x) (local.get $i))))
        \\    (local.set $p (i32.add (local.get $p) (i32.add (local.get $n) (i32.const 1))))
        \\    (local.set $q (i32.add (local.get $q) (call $size (i32.xor (local.get $i) (local.get $x)))))
        \\    (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 512))))
        \\   (drop (i32.load8_u (local.get $q)))
        \\   (drop (i32.load8_u (local.get $p))))
        \\ (func (export "maybe") (param $flag i32) (param $n i32) (local $p i32) (local $i i32)
        \\  (loop $again
        \\   (if (local.get $flag) (then (local.set $n (call $size (local.get $i)))))
        \\   (local.set $p (i32.add (local.get $p) (local.get $n)))
        \\   (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 12))))
        \\  (drop (i32.load8_u (local.get $p)))))
    , &.{});
    const sites = report.sites.items;
    try std.testing.expect(sites[0].independent);
    try std.testing.expectEqual(512 * 127, sites[0].address_max);
    try std.testing.expectEqual(512 * 128, sites[1].address_max);
    try std.testing.expect(sites[1].status == .unproven);
    try std.testing.expect(sites[2].status == .unproven);
}

test "nested endpoint walks compose only with a reachable fixed endpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (func (export "run") (param $base i32)
        \\ (local $i i32) (local $cursor i32) (local $stop i32) (local $dst i32)
        \\ (local.set $dst (i32.const 65504))
        \\ (loop $outer
        \\   (local.set $cursor (local.get $base))
        \\   (local.set $stop (i32.add (local.get $cursor)
    ;
    const mid =
        \\   ))
        \\   (loop $inner
        \\     (drop (i32.load (local.get $dst)))
        \\     (local.set $dst (i32.add (local.get $dst) (i32.const 4)))
    ;
    const suffix =
        \\     (br_if $inner (i32.ne (local.tee $cursor (i32.add (local.get $cursor) (i32.const 4))) (local.get $stop))))
        \\   (br_if $outer (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 2))))))
    ;
    const ok = try checkedModule(arena.allocator(), prefix ++ "(i32.const 16)" ++ mid ++ suffix, &.{});
    try std.testing.expect(ok.sites.items[0].independent);
    inline for (.{ "(i32.const 0)", "(i32.const 15)", "(i32.const 20)" }) |distance| {
        const bad = try checkedModule(arena.allocator(), prefix ++ distance ++ mid ++ suffix, &.{});
        try std.testing.expect(!bad.sites.items[0].independent);
    }
    const changed = try checkedModule(arena.allocator(), prefix ++ "(i32.const 16)" ++ mid ++ "(local.set $stop (local.get $i))" ++ suffix, &.{});
    try std.testing.expect(!changed.sites.items[0].independent);
}

test "a checked transfer tuple carries only the bounded endpoint across memories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory $a 0 20) (memory $b 0 20)
        \\ (global $top (mut i32) (i32.const 0))
        \\ (func $publish (export "publish") (param $end i32)
        \\  (if (i32.gt_u (local.get $end) (i32.shl (memory.size $a) (i32.const 16))) (then unreachable))
        \\  (global.set $top (local.get $end)))
        \\ (func $check (param $p i32) (param $n i32)
        \\  (if (i32.gt_u (local.get $p) (global.get $top)) (then unreachable))
        \\  (if (i32.gt_u (local.get $n) (i32.sub (global.get $top) (local.get $p))) (then unreachable)))
        \\ (func $view (param $to i32) (param $from i32) (param $n i32) (result i32 i32 i32)
        \\  (call $check (local.get $from) (local.get $n))
        \\  (local.get $to) (local.get $from) (local.get $n))
        \\ (func $copy (export "copy") (param i32 i32 i32)
        \\  (memory.copy $b $a (call $view (local.get 0) (local.get 1) (local.get 2))))
    ;
    const valid = try checkedModule(arena.allocator(), prefix ++ ")", &.{});
    try std.testing.expectEqual(2, valid.sites.items.len);
    try std.testing.expect(valid.sites.items[0].status == .unproven);
    try std.testing.expect(valid.sites.items[1].independent);
    const other_writer =
        \\ (func $other (export "other") (param i32) (global.set $top (local.get 0))))
    ;
    const open = try checkedModule(arena.allocator(), prefix ++ other_writer, &.{});
    try std.testing.expect(open.sites.items[1].status == .unproven);
}

test "conditionally advanced pointers do not share an iteration offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $base i32) (param $flag i32)
        \\  (local $a i32) (local $b i32) (local $i i32)
        \\  (local.set $a (local.get $base))
        \\  (local.set $b (local.get $base))
        \\  (loop
        \\   (drop (i32.load (i32.sub (local.get $a) (local.get $b))))
        \\   (if (local.get $flag) (then (local.set $a (i32.add (local.get $a) (i32.const 4)))))
        \\   (local.set $b (i32.add (local.get $b) (i32.const 4)))
        \\   (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status == .unproven);
    try std.testing.expect(r.sites.items[0].query != null);
}

test "one-based lookup keeps the real first byte and the exclusive end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$pages", "0", 256, "i16", 4, 8);
        \\wat.access(subject, "$get", "$pages", "i32.load16_u", "0", -16);
        \\wat.access(subject, "$put", "$pages", "i32.store16", "0", -16);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32)
        \\  (drop (call $get (i32.const 14)))
        \\  (drop (call $get (i32.const 16)))
        \\  (call $put (i32.const 78) (i32.const 0))
        \\  (call $put (i32.const 80) (i32.const 0))
        \\  (drop (call $get (i32.const 31)))
        \\  (drop (call $get (i32.add (i32.const 16) (i32.and (local.get $n) (i32.const 62)))))))
    );
    const valid = [_]bool{ false, true, true, false, false, true };
    try std.testing.expectEqual(valid.len, r.sites.items.len);
    try std.testing.expectEqual(256, r.static_objects[0].base);
    for (valid, r.sites.items) |ok, site| {
        try std.testing.expectEqual(240, site.offset);
        try std.testing.expectEqual(ok, site.live_allocation);
    }
}

test "a checked split retains scalar and bulk endpoints in the callee" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 64);
    , checkedAllocatorModule ++
        \\ (func $part (param $base i32) (param $size i32) (param $index i32)
        \\   (if (i32.lt_u (local.get $size) (i32.const 8)) (then unreachable))
        \\   (drop (i32.load offset=4 (local.get $base)))
        \\   (local.set $base (i32.add (local.get $base) (i32.const 8)))
        \\   (local.set $size (i32.sub (local.get $size) (i32.const 8)))
        \\   (if (i32.ge_u (local.get $index) (local.get $size)) (then unreachable))
        \\   (drop (i32.load8_u (i32.add (local.get $base) (local.get $index))))
        \\   (drop (i32.load8_u offset=1 (i32.add (local.get $base) (local.get $index))))
        \\   (memory.fill (local.get $base) (i32.const 0) (local.get $size)))
        \\ (func (export "run") (param $offset i32) (param $index i32)
        \\   (local $cursor i32)
        \\   (local.set $cursor (i32.add (global.get $a) (i32.and (local.get $offset) (i32.const 63))))
        \\   (call $part (local.get $cursor) (i32.sub (i32.const 320) (local.get $cursor)) (local.get $index))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(sites[1].live_allocation);
    try std.testing.expect(!sites[2].live_allocation);
    try std.testing.expect(sites[3].live_allocation);
    try std.testing.expectEqual(320, sites[3].end_bound.?);
}

test "a later independent size or a borrowing subtraction invalidates a split endpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 64);
    , checkedAllocatorModule ++
        \\ (func $part (param $base i32) (param $size i32) (param $index i32)
        \\   (if (i32.ge_u (local.get $index) (local.get $size)) (then unreachable))
        \\   (drop (i32.load8_u (i32.add (local.get $base) (local.get $index)))))
        \\ (func $borrow (param $base i32) (param $size i32) (param $index i32)
        \\   (if (i32.ge_u (local.get $index) (local.get $size)) (then unreachable))
        \\   (drop (i32.load8_u (i32.add (local.get $base) (local.get $index)))))
        \\ (func (export "run") (param $offset i32) (param $index i32) (param $other i32)
        \\   (local $cursor i32)
        \\   (if (i32.gt_u (local.get $index) (i32.const 64)) (then unreachable))
        \\   (local.set $cursor (i32.add (global.get $a) (i32.and (local.get $offset) (i32.const 63))))
        \\   (call $part (local.get $cursor) (i32.sub (i32.const 320) (local.get $cursor)) (local.get $index))
        \\   (call $part (local.get $cursor) (i32.const 2) (local.get $index))
        \\   (call $borrow (local.get $cursor) (i32.sub (i32.const 288) (local.get $cursor)) (i32.and (local.get $other) (i32.const 63)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    for (sites) |site| try std.testing.expect(!site.live_allocation);
}

test "both endpoints of a bulk copy count as uses of a returned address" {
    const cases = [_]struct { use: S, address: bool }{
        .{ .use = "(memory.copy (call $make) (i32.const 0) (i32.const 4))", .address = true },
        .{ .use = "(memory.copy (i32.const 0) (call $make) (i32.const 4))", .address = true },
        .{ .use = "(memory.fill (call $make) (i32.const 0) (i32.const 4))", .address = true },
        .{ .use = "(memory.copy (i32.const 0) (i32.const 0) (call $make))", .address = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $make (result i32) (i32.add (global.get $base) (global.get $item)))
            \\ (func (export "run")
            \\   (global.set $base (i32.const 64))
            \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
            \\   (drop (i32.load (call $make)))
            ,
            case.use,
            "))",
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$item", "$base", 12, "i32", 1);
        , wat);
        const read = r.sites.items[0];
        try std.testing.expectEqual(1, read.reference_owners.len);
        try std.testing.expectEqual(@as(usize, if (case.address) 2 else 0), read.borrows.len);
    }
}

test "checked endpoints do not imply equal strides or rule out address wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(local.get 1)", "(local.get 2)" }, .{ 1, 0 }) |step, expected| {
        const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$field\", \"0\", 320, \"i8\", 1);", checkedAllocatorModule ++
            \\ (func (export "init") (param i32 i32 i32)
            \\   (local.set 0 (i32.or (local.get 0) (i32.const 1)))
            \\   (local.set 1 (i32.add (i32.and (local.get 1) (i32.const 127)) (i32.const 1)))
            \\   (local.set 2 (i32.add (i32.and (local.get 2) (i32.const 127)) (i32.const 1)))
            \\   (call $check (i32.add (i32.add (global.get $field) (local.get 0)) (local.get 0)) (i32.const 8))
            \\   (call $check (i32.add (i32.add (global.get $field) (local.get 1))
        ++ step ++ ") (i32.const 8))))");
        var plans: usize = 0;
        for (r.reservation_sources) |res| if (res.prefix != null) {
            plans += 1;
        };
        try std.testing.expectEqual(@as(usize, expected), plans);
    }
}

test "adjacent reservations bind the final span to an unbroken chain of checked endpoints" {
    const module = flexModule ++
        \\ (func (export "run") (param $n i32) (param $m i32) (local $p i32)
        \\   (drop (call $take (i32.const 4)))
        \\   (local.set $p (call $extend (global.get $base) (local.get $m)))
        \\   (if (local.get $m) (then
        \\     (local.set $p (call $extend (local.get $p) (i32.const 13)))))
        \\   (call $check (local.get $p) (local.get $n))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))))
    ;
    for ([_][2]S{
        .{ "13", "13" },
        .{ "(call $check (local.get $p) (local.get $n))", "(drop (call $extend (local.get $p) (local.get $n)))" },
        .{ "(global.get $base) (local.get $m)", "(i32.const 4096) (local.get $m)" },
        .{ "(call $extend (local.get $p) (i32.const 13))", "(i32.add (local.get $p) (i32.const 13))" },
        .{ "(call $check (local.get $p) (local.get $n))", "" },
        .{ "(call $check (local.get $p) (local.get $n))", "(call $check (local.get $p) (local.get $m))" },
        .{ "(memory.fill", "(call $resize (i32.const 16)) (memory.fill" },
        .{ "(memory.fill", "(global.set $base (i32.const 288)) (memory.fill" },
        .{ "(memory.fill", "(call $reset) (memory.fill" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, module, change[0], change[1]);
        const r = try checkedStorage(a, flexLayout, body);
        errdefer std.debug.print("adjacent case {d}\n", .{i});
        try std.testing.expectEqual(i < 2, r.sites.items[0].flex_extents.len != 0);
    }
}

test "checked endpoints borrow the original base only while both remain private" {
    const body = flexModule ++
        \\ (func $walk (param $p i32) (param $bytes i32)
        \\   (local $end i32) (local $next i32)
        \\   (local.set $end (call $extend (local.get $p) (local.get $bytes)))
        \\   (loop $again
        \\     (local.set $next (i32.add (local.get $p) (i32.const 8)))
        \\     (if (i32.gt_u (local.get $next) (local.get $end)) (then unreachable))
        \\     (drop (i32.load offset=4 (local.get $p)))
        \\     (local.set $p (local.get $next))
        \\     (br_if $again (i32.lt_u (local.get $p) (local.get $end)))))
        \\ (func (export "run") (param i32 i32) (local $head i32) (local $tail i32)
        \\   (local.set $head (global.get $base))
        \\   (local.set $tail (call $extend (local.get $head) (local.get 0)))
        \\   (call $walk (local.get $tail) (local.get 1))
    ;
    for ([_]S{ "", "$head", "$tail" }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const suffix = if (publish.len == 0) "))" else try std.mem.concat(a, u8, &.{ "(global.set $size (local.get ", publish, "))))" });
        const r = try checkedStorage(a, flexLayout, try std.mem.concat(a, u8, &.{ body, suffix }));
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(publish.len == 0, site.reference_owners.len != 0);
    }
}

test "selected endpoints retain their common condition through block arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "(local.set $flag (local.get $other))",
        "(global.set $base (i32.const 512)) (call $check (global.get $base) (i32.const 96))",
        "(local.set $p (i32.add (local.get $p) (i32.const 1)))",
    }, 0..) |step, i| {
        const body = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func (export "run") (param $flag i32) (param $other i32)
            \\   (local $p i32) (local $begin i32) (local $end i32)
            \\   (global.set $base (i32.const 256))
            \\   (call $check (global.get $base) (global.get $longEnd))
            \\   (local.set $p (global.get $base))
            \\   (local.set $begin (i32.add (local.get $p) (select (global.get $a) (global.get $b) (local.get $flag))))
            \\   (if (local.get $other) (then (nop)))
            ,
            step,
            \\   (local.set $end (i32.add (local.get $p) (select (global.get $shortEnd) (global.get $longEnd) (local.get $flag))))
            \\   (if (local.get $other) (then
            \\     (memory.fill (i32.add (local.get $begin) (i32.const 1)) (i32.const 0)
            \\       (i32.sub (i32.sub (local.get $end) (local.get $begin)) (i32.const 1)))))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$short", "$base", 0, "i8", 24);
            \\wat.flex(subject, "$shortEnd", "$short");
            \\wat.relative(subject, "$long", "$base", 0, "i8", 96);
            \\wat.flex(subject, "$longEnd", "$long");
            \\wat.relative(subject, "$a", "$base", 8, "i8", 8);
            \\wat.relative(subject, "$b", "$base", 48, "i8", 8);
        , body);
        try std.testing.expectEqual(1, r.sites.items.len);
        // Match Report.save: publish pending windows only after the
        // independent linear bound has been established.
        for (r.deferred_windows.items) |w| w.publish(&r.sites.items[w.index]);
        const site = r.sites.items[0];
        if (i == 0) {
            try std.testing.expect(site.status != .unproven);
            try std.testing.expectEqual(2, site.relative_extents.len);
            try std.testing.expect(site.live_allocation);
        } else {
            try std.testing.expectEqual(0, site.relative_extents.len);
            try std.testing.expectEqual(0, r.deferred_windows.items.len);
        }
    }
}

test "absolute record endpoints bound the remaining length in callers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\(module (memory 1)
        \\ (global $length (mut i32) (i32.const 0))
        \\ (func $position (param $index i32) (result i32) (local $at i64)
        \\   (local.set $at (i64.mul (i64.extend_i32_u (local.get $index)) (i64.const 12)))
        \\   (if (i64.gt_u (i64.add (local.get $at) (i64.const 12))
        \\           (i64.extend_i32_u (global.get $length))) (then unreachable))
        \\   (i32.add (i32.const 448) (i32.wrap_i64 (local.get $at))))
        \\ (func (export "use") (param $index i32) (param $n i32) (local $p i32)
        \\   (global.set $length (i32.and (local.get $n) (i32.const 4095)))
        \\   (local.set $p (call $position (local.get $index)))
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load (i32.sub (i32.add (i32.const 448) (global.get $length))
        \\                        (i32.add (local.get $p) (i32.const 12)))))))
    ;
    const r = try checkedModule(a, body, &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    const first = r.sites.items[0];
    try std.testing.expect(first.address_min >= 448);
    try std.testing.expect(first.address_max <= 448 + 4095 - 12);
    try std.testing.expect(r.sites.items[1].address_max <= 4095);
    try std.testing.expect(!first.live_allocation);
    // The caller's length must be the one checked, and the rebased
    // endpoint must be representable without wraparound.
    inline for (.{
        .{ "(drop (i32.load (local.get $p)))", "(drop (i32.load (local.get $p))) (global.set $length (i32.const 0))" },
        .{ "(i32.and (local.get $n) (i32.const 4095))", "(local.get $n)" },
        .{ "(i64.const 12))\n           (i64.extend", "(i64.const 8))\n           (i64.extend" },
    }) |mutation| {
        const variant = try std.mem.replaceOwned(u8, a, body, mutation[0], mutation[1]);
        try std.testing.expect(!std.mem.eql(u8, body, variant));
        const bad = try checkedModule(a, variant, &.{});
        try std.testing.expect(bad.sites.items[1].address_max > 4095);
    }
}

test "suffix moves prove both byte endpoints through tuples and cyclic joins" {
    const prefix = checkedAllocatorModule ++
        \\ (func $publish (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $args (param i32 i32 i32) (result i32 i32 i32)
        \\   (local.get 0) (local.get 1) (local.get 2))
        \\ (func $touch (i32.store (i32.const 16) (i32.const 5)))
        \\ (func (export "move") (param $to i32) (param $from i32) (param $n i32)
        \\   (local $delta i32)
        \\   (drop (call $take (i32.const 16)))
        \\   (local.set $delta (i32.sub (local.get $from) (local.get $to)))
        \\   (loop $again
        \\     (if (local.get $n) (then
        \\       (local.set $n (i32.sub (local.get $n) (i32.const 1)))
    ;
    const move =
        \\       (br $again))))
        \\   (memory.copy (call $args (local.get $to) (local.get $from)
        \\     (i32.sub (global.get $top) (local.get $from))))
    ;
    const end =
        \\   (call $publish (i32.sub (global.get $top) (local.get $delta)))))
    ;
    for ([_][]const u8{
        prefix ++ move ++ end,
        prefix ++ "(local.set $delta (local.get $from))" ++ move ++ end,
        prefix ++ move ++ "(call $touch)" ++ end,
        prefix ++ move ++ "(drop (call $take (i32.const 1)))" ++ end,
        prefix ++ move ++ "(local.set $delta (i32.add (local.get $delta) (i32.const 1)))" ++ end,
        prefix ++ move ++ "(global.set $top (local.get $n))" ++ end,
    }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), source, &.{});
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.nonincreasing_restores);
        try std.testing.expectEqual(0, c.fresh_restores);
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), c.relocated_tails);
        try std.testing.expectEqual(c.relocated_tails, c.relocation_single_use_restores);
        try std.testing.expectEqual(c.relocation_single_use_restores, c.single_use_restores);
    }
    // Geometry alone is insufficient. Republishing the computed endpoint
    // leaks a copy; the second case computes the displacement
    // after the read and does not meet the snapshot ordering requirement.
    for ([_][]const u8{
        prefix ++ move ++ "(call $publish (local.tee $n (i32.sub (global.get $top) (local.get $delta)))) (global.set $top (local.get $n))))",
        prefix ++ move ++ "(call $publish (i32.sub (global.get $top) (i32.sub (local.get $from) (local.get $to))))))",
    }) |source| {
        var buf = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer buf.deinit();
        const report = try checkedModule(buf.allocator(), source, &.{});
        const got = try report.safetyCounts();
        try std.testing.expectEqual(1, got.relocated_tails);
        try std.testing.expectEqual(0, got.single_use_restores);
    }
    // Both endpoints must fit in the address type. The same affine
    // equality also holds modulo 2^32 for an unbounded memory.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = prefix ++ move ++ end;
    const other = try std.mem.replaceOwned(u8, a, body, "(memory 1 4)", "(memory 1 4) (memory 1 4)");
    for ([_][]const u8{
        try std.mem.replaceOwned(u8, a, body, "(memory 1 4)", "(memory 1)"),
        try std.mem.replaceOwned(u8, a, other, "(memory.copy ", "(memory.copy 0 1 "),
        try std.mem.replaceOwned(u8, a, other, "(memory.copy ", "(memory.copy 1 1 "),
        try std.mem.replaceOwned(u8, a, body, "(i32.sub (global.get $top) (local.get $from))", "(local.get $n)"),
    }) |variant| {
        const r = try checkedModule(a, variant, &.{});
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.nonincreasing_restores);
        try std.testing.expectEqual(0, c.relocated_tails);
    }
}

test "an endpoint shared by every writer is distinct from an unknown capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $end (mut i32) (i32.const 65536))
        \\ (global $other (mut i32) (i32.const 65537))
        \\ (func (export "publish") (param $n i32)
        \\  (call $reserve (local.get $n))
        \\  (global.set $end (local.get $n))
        \\  (global.set $other (local.get $n)))
        \\ (func (export "read") (local $q i32)
        \\  (local.set $q (global.get $end))
        \\  (if (i32.lt_u (local.get $q) (i32.const 4)) (then unreachable))
        \\  (drop (i32.load (i32.sub (local.get $q) (i32.const 4))))
        \\  (drop (i32.load8_u (local.get $q))))
        \\ (func (export "readOther") (local $q i32)
        \\  (local.set $q (global.get $other))
        \\  (if (i32.lt_u (local.get $q) (i32.const 4)) (then unreachable))
        \\  (drop (i32.load (i32.sub (local.get $q) (i32.const 4))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status != .unproven);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "reserved endpoints permit backward reads only with proven headroom" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32)
        \\  (call $reserve (local.get $n))
        \\  (drop (i32.load (i32.sub (local.get $n) (i32.const 4))))
        \\  (if (i32.lt_u (local.get $n) (i32.const 4)) (then unreachable))
        \\  (drop (i32.load (i32.sub (local.get $n) (i32.const 4))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status == .unproven);
    try std.testing.expect(r.sites.items[1].status != .unproven);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "bulk endpoints join complete invocations independently on both sides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $xfer (param $dst i32) (param $src i32) (param $size i32)
        \\  (memory.copy (local.get $dst) (local.get $src) (local.get $size))
        \\  (memory.fill (local.get $dst) (i32.const 0) (local.get $size)))
        \\ (func (export "run")
        \\  (call $xfer (i32.const 32) (i32.const 192) (i32.const 64))
        \\  (call $xfer (i32.const 88) (i32.const 240) (i32.const 8))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(@as(u64, if (site.write) 96 else 256), site.endMax());
        try std.testing.expectEqual(64, site.width_max);
    }
}

test "a late caller can extend an endpoint beyond earlier alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $fill (param $p i32) (param $size i32)
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $size)))
        \\ (func (export "run")
        \\   (call $fill (i32.const 0) (i32.const 64))
        \\   (call $fill (i32.const 60) (i32.const 4))
        \\   (call $fill (i32.const 56) (i32.const 12))))
    , &.{});
    try std.testing.expectEqual(68, r.sites.items[0].endMax());
}

test "packed interval endpoints retain their guard across a shared minimum and a call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "5" }, 0..) |offset, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 256)
            \\ (func $earlier (param i32 i32) (result i32)
            \\  (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        ++ " (func $take (param i32) (drop (i32.load offset=" ++ offset ++ " (local.get 0))))" ++
            \\ (func (export "run") (param $base i32) (param $pair i32)
            \\  (local $p i32) (local $stop i32)
            \\  (drop (call $earlier (local.get $base) (local.get $pair)))
            \\  (local.set $base (i32.and (local.get $base) (i32.const 65535)))
            \\  (local.set $p (i32.add (local.get $base)
            \\    (i32.shl (i32.and (local.get $pair) (i32.const 65535)) (i32.const 3))))
            \\  (local.set $stop (call $earlier
            \\    (i32.shl (memory.size) (i32.const 16))
            \\    (i32.add (local.get $base) (i32.add (i32.const 8)
            \\      (i32.shl (i32.shr_u (local.get $pair) (i32.const 16)) (i32.const 3))))))
            \\  (if (i32.le_u (local.get $p) (i32.sub (local.get $stop) (i32.const 8)))
            \\    (then (call $take (local.get $p))))))
        , &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(k == 0, r.sites.items[0].independent);
        try std.testing.expectEqual(k != 0, r.sites.items[0].status == .unproven);
    }
}

test "equal copy endpoints transport a nonwrapping dynamic extent to callees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 8)
        \\ (func $bounded (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func $wrapping (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "copy") (param $dst i32) (param $n i32) (param $p i32) (param $size i32)
        \\   (memory.fill (local.get $dst) (i32.const 17) (local.get $n))
        \\   (if (i32.eq (i32.add (local.get $n) (local.get $dst)) (i32.add (local.get $p) (local.get $size)))
        \\     (then (call $wrapping (local.get $p) (local.get $size))))
        \\   (if (i32.gt_u (local.get $p) (i32.const 1048575)) (then return))
        \\   (if (i32.gt_u (local.get $size) (i32.const 1048575)) (then return))
        \\   (if (i32.ne (i32.add (local.get $dst) (local.get $n)) (i32.add (local.get $p) (local.get $size)))
        \\     (then return))
        \\   (call $bounded (local.get $p) (local.get $size))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    var bounded = false;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$bounded")) {
            bounded = true;
            try std.testing.expectEqual(.dominated, site.status);
        } else try std.testing.expectEqual(.unproven, site.status);
    }
    try std.testing.expect(bounded);
}

test "a completed transfer advances the same cursor without unsigned carry" {
    for ([_]struct { memory: S = "(memory 1 2)", count: S = "(local.get 0)", between: S = "", ok: bool = false }{
        .{ .ok = true },
        .{ .memory = "(memory 1)" },
        .{ .count = "(local.get 1)" },
        .{ .between = "(global.set $p (local.get 1))" },
        .{ .between = "(call $change)" },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            "(module ",   item.memory,
            \\ (global $p (mut i32) (i32.const 200))
            \\ (func $change (global.set $p (i32.const -1)))
            \\ (func (export "step") (param i32 i32) (local $q i32)
            \\   (memory.copy (global.get $p) (i32.const 0) (local.get 0))
            ,
            item.between,
            \\   (if (local.tee $q (i32.add (global.get $p)
            ,
            item.count,
            \\     )) (then (global.set $p (local.get $q)))))
            \\ (func (export "see") (drop (i32.load8_u (global.get $p)))))
        }), &.{});
        try std.testing.expectEqual(item.ok, r.sites.items[2].address_min >= 200);
    }
}
