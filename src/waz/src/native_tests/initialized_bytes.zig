const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedLoopModule = @import("fixtures.zig").checkedLoopModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "an optional buffer is required only on paths reaching the nested access" {
    const cases = [_]struct { guard: []const u8, valid: bool }{
        .{ .guard = "(local.get 0)", .valid = true },
        .{ .guard = "(i32.eqz (i32.eqz (local.get 0)))", .valid = true },
        .{ .guard = "(local.get 1)", .valid = false },
        .{ .guard = "(i32.or (local.get 0) (local.get 1))", .valid = false },
        .{ .guard = "(i32.const 0)", .valid = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $read (param i32)
            \\   (drop (i32.load (local.get 0)))
            \\   (drop (i32.load offset=1 (local.get 0))))
            \\ (func $relay (param i32) (call $read (local.get 0)))
            \\ (func $choose (param i32 i32)
            \\   (if
            ,
            case.guard,
            \\    (then (call $relay (local.get 0)))))
            \\ (func (export "run") (param i32)
            \\   (call $choose (i32.const 0) (local.get 0))
            \\   (call $choose (global.get $data) (local.get 0))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$data", "0", 128, "i32", 1);
        , body);
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| try std.testing.expectEqual(case.valid and site.offset == 0, site.live_allocation);
    }
}

test "join every arm, early return and public writer without trusting a constant initializer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $counter (mut i32) (i32.const 9))
        \\ (global $unknown (mut i32) (i32.const 0))
        \\ (func (export "set") (param i32)
        \\   (global.set $counter (i32.and (local.get 0) (i32.const 255)))
        \\   (global.set $unknown (local.get 0)))
        \\ (func $choose (param i32) (result i32)
        \\   (if (local.get 0) (then (return (i32.const 12)))) (i32.const 48))
        \\ (func (export "run") (param i32) (local i32)
        \\   (if (local.get 0) (then (local.set 1 (call $choose (local.get 0))))
        \\                     (else (local.set 1 (global.get $counter))))
        \\   (drop (i32.load (local.get 1)))
        \\   (drop (i32.load (global.get $unknown)))
        \\   (block (br_if 0 (local.get 0)) (local.set 1 (local.get 0)))
        \\   (drop (i32.load (local.get 1)))
        \\   (block (br_if 0 (local.get 0)) (local.set 1 (global.get $unknown)))
        \\   (drop (i32.load offset=1 (local.get 1)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status == .interval);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    // Before the block the global can still supply 255. On the taken
    // branch choose returned 12. The fallthrough overwrites it with 0.
    try std.testing.expectEqual(255, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[2].independent);
    try std.testing.expectEqual(12, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[3].status == .unproven);
}

test "passive sources have byte bounds independent of destination capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (data $a "ab" "\00") (data $b "abc") (data $c (i32.const 0) "abc")
        \\ (func (export "drop") (data.drop $b))
        \\ (func (export "run")
        \\  (memory.init $a (i32.const 0) (i32.const 1) (i32.const 2))
        \\  (memory.init $a (i32.const 0) (i32.const -1) (i32.const 2))
        \\  (memory.init $a (i32.const 0) (i32.const 3) (i32.const 0))
        \\  (memory.init $b (i32.const 0) (i32.const 0) (i32.const 1))
        \\  (memory.init $c (i32.const 0) (i32.const 0) (i32.const 1))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, true, false, false }) |site, expected| {
        try std.testing.expectEqual(expected, site.segment_source.?.proven);
    }
}

test "a forwarded index inherits only its own caller's loop invariant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i32", 6);
        \\wat.array(subject, "$b", "0", 512, "i32", 26);
    , checkedAllocatorModule ++
        \\ (func $read (param $p i32) (param $pitch i32)
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load (i32.add (local.get $p) (local.get $pitch))))
        \\   (drop (i32.load offset=1 (i32.add (local.get $p) (local.get $pitch)))))
        \\ (func $pass (param i32 i32) (call $read (local.get 1) (local.get 0)))
        \\ (func $rows (param $base i32) (param $pitch i32) (local $i i32)
        \\   (loop $step
        \\     (call $pass (local.get $pitch) (i32.add (local.get $base) (local.get $i)))
        \\     (br_if $step (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $pitch)))))
        \\ (func (export "run")
        \\   (call $rows (global.get $a) (i32.const 12))
        \\   (call $rows (global.get $b) (i32.const 52))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    for (sites[0..2]) |site| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(2, site.static_alternatives.len);
    }
    try std.testing.expect(!sites[2].live_allocation);
}

test "cyclic joins preserve the actual length of each forwarded array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i32", 8);
        \\wat.array(subject, "$b", "0", 512, "i32", 24);
        \\wat.array(subject, "$c", "0", 768, "i32", 4);
    , checkedAllocatorModule ++
        \\ (func $at (param i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
        \\ (func $visit (param $p i32) (param $n i32) (param $passes i32) (local $i i32)
        \\   (loop $outer
        \\     (local.set $i (i32.const 0))
        \\     (loop $inner
        \\       (if (i32.load (call $at (local.get $p) (local.get $i))) (then
        \\         (if (local.get $passes) (then (nop)))))
        \\       (br_if $inner (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        \\     (drop (i32.load offset=1 (call $at (local.get $p) (i32.sub (local.get $n) (i32.const 1)))))
        \\     (br_if $outer (local.tee $passes (i32.sub (local.get $passes) (i32.const 1))))))
        \\ (func (export "run") (param i32)
        \\   (call $visit (global.get $a) (i32.add (i32.and (local.get 0) (i32.const 7)) (i32.const 1)) (i32.const 2))
        \\   (call $visit (global.get $b) (i32.const 24) (i32.const 2))
        \\   (call $visit (global.get $c) (i32.add (i32.and (local.get 0) (i32.const 3)) (i32.const 1)) (i32.const 2))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expectEqual(3, sites[0].static_alternatives.len);
    try std.testing.expect(!sites[1].live_allocation);
}

test "a forwarded scalar retains every source including an incompatible last call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$short", "0", 256, "i32", 2);
        \\wat.array(subject, "$long", "0", 512, "i32", 16);
    , checkedAllocatorModule ++
        \\ (func $read (param i32 i32)
        \\   (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $wrap (param i32 i32) (call $read (local.get 0) (local.get 1)))
        \\ (func (export "run")
        \\   (call $wrap (global.get $short) (i32.const 4))
        \\   (call $wrap (global.get $long) (i32.const 60))
        \\   (call $wrap (global.get $short) (i32.const 8))))
    );
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "reaching placements preserve all bases even at a shared reservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$field", "$base", 12, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $use
        \\   (call $check (global.get $base) (i32.const 16))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $field)))))
        \\ (func (export "run") (param i32)
        \\   (if (local.get 0)
        \\     (then (global.set $base (i32.const 64)))
        \\     (else (global.set $base (i32.const 128))))
        \\   (call $use)))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    const b = r.sites.items[0].relative_anchor.?;
    try std.testing.expectEqual(64, b.low);
    try std.testing.expectEqual(128, b.high);
}

test "record columns connect candidate producers without claiming initialization or freshness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "$records", 96, "i32", 4, 4);
        \\wat.access(subject, "$save", "$rows", "i32.store", "$records", 8);
        \\wat.access(subject, "$other", "$rows", "i32.store", "$records", 4);
        \\wat.access(subject, "$read", "$rows", "i32.load", "$records", 8);
    , checkedAllocatorModule ++
        \\ (memory $records 1)
        \\ (func (export "write") (param i32)
        \\   (call $save (i32.shl (i32.and (local.get 0) (i32.const 3)) (i32.const 4)) (call $take (i32.const 16)))
        \\   (call $other (i32.const 0) (call $take (i32.const 4))))
        \\ (func (export "read") (param i32)
        \\   (drop (i32.load (call $read (i32.shl (i32.and (local.get 0) (i32.const 3)) (i32.const 4)))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    try std.testing.expectEqualSlices(u32, &.{0}, sites[2].record_stores);
    const info = sites[3].provenance;
    try std.testing.expectEqual(1, info.sources.len);
    try std.testing.expectEqual(16, r.allocation_sources[info.sources[0]].requested_min);
    try std.testing.expect(info.loaded and info.guaranteed_bytes == null and !sites[3].live_allocation);
}

test "a local prefix initializer needs the same reserved and published base" {
    const module = checkedLoopModule ++
        \\ (func (export "start") (param $x i32) (local $base i32)
        \\   (local.set $base (i32.and (local.get $x) (i32.const 8191)))
        \\   (call $check (i32.add (local.get $base) (global.get $tail)) (i32.const 128))
        \\   (memory.fill (local.get $base) (i32.const 0) (global.get $tail))
        \\   (global.set $origin (local.get $base))))
    ;
    for ([_][2][]const u8{
        .{ "start", "start" },
        .{ "(local.get $base) (global.get $tail)", "(global.get $tail) (local.get $base)" },
        .{ "(global.get $tail)) (i32.const 128)", "(i32.const 64)) (i32.const 128)" },
        .{ "(i32.const 0) (global.get $tail)", "(i32.const 0) (i32.const 64)" },
        .{ "(global.set $origin (local.get $base))", "(global.set $origin (local.get $x))" },
        .{ "(memory.fill", "(call $check (local.get $base) (i32.const 1)) (memory.fill" },
        .{ "(memory.fill (local.get $base)", "(memory.fill (local.get $x)" },
        .{ "(i32.and (local.get $x) (i32.const 8191))", "(local.get $x)" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$header", "$origin", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$header");
        , try std.mem.replaceOwned(u8, a, module, change[0], change[1]));
        errdefer std.debug.print("prefix initializer case {d}\n", .{i});
        const site = r.sites.items[0];
        try std.testing.expectEqual(i < 2, site.relative_extents.len != 0);
        try std.testing.expect(site.projection_anchor == null);
    }
}

test "allocation chains distinguish sibling calls without splitting an initializer from its caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $clear (param $n i32) (result i32) (local $p i32)
        \\   (local.set $p (call $take (local.get $n)))
        \\   (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\   (local.get $p))
        \\ (func $wrap (param i32) (result i32) (call $clear (local.get 0)))
        \\ (func $use (export "use") (param $n i32) (local $x i32) (local $y i32)
        \\   (local.set $x (call $wrap (local.get $n)))
        \\   (local.set $y (call $wrap (local.get $n)))
        \\   (memory.copy (local.get $x) (local.get $y) (local.get $n))
        \\   (memory.copy (local.get $x) (local.get $x) (local.get $n))))
    , &.{});
    var inner: ?@import("../proof_birth.zig") = null;
    var copies: usize = 0;
    for (r.sites.items) |s| {
        if (std.mem.eql(u8, s.instruction, "memory.fill")) inner = s.birth;
    }
    try std.testing.expectEqual(1, inner.?.path.len);
    for (r.sites.items, 0..) |s, i| {
        if (s.copy_separation == null) continue;
        const x = s.birth.?;
        const y = r.sites.items[i + 1].birth.?;
        try std.testing.expectEqual(3, x.path.len);
        try std.testing.expect(!inner.?.separateWhileLive(x));
        try std.testing.expect(!y.separateWhileLive(inner.?));
        try std.testing.expectEqual(copies == 0, x.separateWhileLive(y));
        if (copies == 1) try std.testing.expectEqual(.unknown, s.copy_separation.?);
        copies += 1;
    }
    try std.testing.expectEqual(2, copies);
    const totals = try r.safetyCounts();
    try std.testing.expectEqual(1, totals.disjoint_copies);
}

test "a nonzero guard restricts the matching offset before a reaching zero suffix" {
    inline for ([_]struct { fill: []const u8 = "0", n: []const u8 = "40", extra: []const u8 = "", compare: []const u8 = "gt_u", selected: []const u8 = "i", high: u32 = 60 }{
        .{ .high = 20 },                                                        .{ .fill = "256", .high = 20 }, .{ .n = "39" },                                                         .{ .fill = "1" },
        .{ .compare = "lt_u" },                                                 .{ .selected = "j" },           .{ .extra = "(i32.store8 (i32.const 423) (i32.const 1))", .high = 20 }, .{ .extra = "(i32.store8 (i32.const 424) (i32.const 1))" },
        .{ .extra = "(i32.store8 (i32.const 464) (i32.const 1))", .high = 20 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), "(module (memory 1) (func $edit " ++ case.extra ++ ")" ++
            \\ (func $run (export "run") (param $a i32) (param $b i32)
            \\ (local $i i32) (local $j i32) (local $f i32)
            \\ (local.set $i (i32.and (local.get $a) (i32.const 60)))
            \\ (local.set $j (i32.and (local.get $b) (i32.const 60)))
        ++ " (memory.fill (i32.const 424) (i32.const " ++ case.fill ++ ") (i32.const " ++ case.n ++ ")) " ++
            \\ (call $edit)
            \\ (local.set $f (i32.load offset=400 (local.get $i)))
            \\ (if (local.get $b) (then (drop (local.get $f))))
        ++ " (if (i32." ++ case.compare ++ " (local.get $f) (i32.const 3)) (then (drop (i32.load8_u offset=700 (local.get $" ++ case.selected ++ ")))))))", &.{});
        const read = for (r.sites.items) |site| {
            if (site.offset == 700) break site;
        } else return error.MissingRead;
        try std.testing.expectEqual(case.high, read.address_max);
    }
}

test "SSA table reads use every possible element of the reaching passive segment" {
    const header =
        \\wat.array(subject, "$table", "0", 100, "i8", 4);
        \\wat.array(subject, "$rows", "0", 256, "i32", 4);
        \\wat.access(subject, "$read", "$rows", "i32.load", "0", 0);
    ;
    const body =
        \\(module (memory 1)
        \\ (data $data "\f3\02\00\03\01\ff")
        \\ (func $init (memory.init $data (global.get $table) (i32.const 1) (i32.const 4)))
        \\ (func $change (i32.store8 (i32.const 101) (i32.const 4)))
        \\ (func $lookup (param i32) (local $v i32)
        \\   (local.set $v (i32.load8_u (i32.add (global.get $table) (i32.and (local.get 0) (i32.const 3)))))
        \\   (drop (call $read (i32.shl (local.get $v) (i32.const 2)))))
        \\ (func (export "run") (param i32)
    ;
    for ([_][]const u8{
        "(call $init)",
        "(call $init) (i32.store8 (i32.const 104) (i32.const 4))",
        "(call $init) (if (local.get 0) (then (call $change)))",
        "(if (local.get 0) (then (call $init)))",
        "(call $init) (memory.copy (global.get $table) (i32.const 32) (i32.const 4))",
        "(memory.init $data (global.get $table) (i32.const 2) (i32.const 4))",
    }, 0..) |step, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, header, try std.mem.concat(a, u8, &.{ body, step, "(call $lookup (local.get 0))))" }));
        var seen = false;
        for (r.sites.items) |site| if (std.mem.eql(u8, site.function, "$lookup") and site.offset == 256) {
            seen = true;
            try std.testing.expectEqual(i < 2, site.live_allocation);
            if (i < 2) try std.testing.expectEqual(12, site.address_max);
        };
        try std.testing.expect(seen);
    }
}

test "initialized scalar facts cross long computations and include both select arms" {
    const header =
        \\wat.array(subject, "$bytes", "0", 100, "i8", 2);
        \\wat.array(subject, "$targets", "0", 128, "i8", 4);
        \\wat.access(subject, "$read", "$targets", "i32.load8_u", "0", 0);
    ;
    for ([_][]const u8{ "2", "4" }, 0..) |other, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var chain: std.ArrayList(u8) = .empty;
        for (0..48) |_| try chain.appendSlice(a, "(local.set $v (i32.add (local.get $v) (i32.const 0)))");
        const r = try checkedStorage(a, header, try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (data $values "\01\03")
            \\ (func (export "run") (param i32) (local $v i32)
            \\   (memory.init $values (global.get $bytes) (i32.const 0) (i32.const 2))
            \\   (local.set $v (i32.load8_u (i32.add (global.get $bytes) (i32.and (local.get 0) (i32.const 1)))))
            ,
            chain.items,
            "(drop (call $read (select (local.get $v) (i32.const ",
            other,
            ") (local.get 0))))))",
        }));
        const site = r.sites.items[2];
        try std.testing.expectEqual(i == 0, site.live_allocation);
        try std.testing.expectEqual(3 + i, site.address_max);
    }
}

test "initialized table contents use reachable starting bytes with an immediate offset" {
    for ([_]struct { mask: []const u8, high: u32 }{
        .{ .mask = "6", .high = 4 },
        .{ .mask = "7", .high = 255 },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, "wat.array(subject, \"$a\", \"0\", 80, \"i8\", 8);", try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (data $data "\01\ff\02\fe\03\fd\04\fc")
            \\ (func (export "run") (param i32)
            \\  (memory.init $data (i32.const 80) (i32.const 0) (i32.const 8))
            \\  (drop (i32.load8_u (i32.load8_u offset=80 (i32.and (local.get 0) (i32.const
            ,
            " ",
            item.mask,
            ")))))))",
        }));
        const site = r.sites.items[2];
        try std.testing.expectEqual(1, site.address_min);
        try std.testing.expectEqual(item.high, site.address_max);
    }
}

test "initialized index ranges include unaligned reads and preserve sign extension" {
    for ([_]struct { read: []const u8, src: []const u8, low: u32, high: u32, shift: []const u8 = "16" }{
        .{ .read = "i32.load16_u", .src = "(memory.init $data (i32.const 80) (i32.const 0) (i32.const 5))", .low = 1, .high = 512, .shift = "0" },
        .{ .read = "i32.load16_s", .src = "(memory.fill (i32.const 80) (i32.const 254) (i32.const 5))", .low = 65535, .high = 65535 },
        .{ .read = "i32.load8_s", .src = "(memory.fill (i32.const 80) (i32.const 384) (i32.const 5))", .low = 65535, .high = 65535 },
        .{ .read = "i32.load", .src = "(memory.fill (i32.const 80) (i32.const 1) (i32.const 7))", .low = 257, .high = 257 },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, "wat.array(subject, \"$a\", \"0\", 80, \"i8\", 8);", try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (data $data "\01\00\02\00\01")
            \\ (func (export "run") (param i32)
            ,
            item.src,
            "(drop (i32.load8_u (i32.shr_u (",
            item.read,
            " offset=80 (i32.and (local.get 0) (i32.const 3))) (i32.const ",
            item.shift,
            "))))))",
        }));
        const site = r.sites.items[2];
        try std.testing.expectEqual(item.low, site.address_min);
        try std.testing.expectEqual(item.high, site.address_max);
    }
}

test "initialized byte ranges pass through tuple returns and all private callers" {
    for ([_][]const u8{ "3", "4" }, 0..) |last, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $pair (param i32) (result i32 i32)
            \\  (if (local.get 0) (then (return (i32.const 72) (i32.const 2))))
            \\  (i32.const 91) (i32.load8_u (i32.const 132)))
            \\ (func $use (param i32)
            \\  (drop (i32.load8_u (i32.add (global.get $array) (local.get 0)))))
            \\ (func (export "read") (param i32)
            \\  (memory.fill (i32.const 128) (i32.const 1) (i32.const 8))
            \\  (call $pair (local.get 0)) call $use drop
            \\  (call $use (i32.const
            ,
            " ",
            last,
            "))))",
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$array", "0", 160, "i8", 4);
        , body);
        const use = for (r.sites.items) |site| {
            if (std.mem.eql(u8, site.function, "$use")) break site;
        } else return error.MissingAccess;
        try std.testing.expectEqual(i == 0, use.live_allocation);
    }
}

test "initialized ranges survive calls but not clobbers, entry merges or loop writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (data $t "abcdefgh")
        \\ (func $init (memory.init $t (i32.const 128) (i32.const 0) (i32.const 8)))
        \\ (func $get (drop (i32.load offset=4 (i32.const 128))))
        \\ (func $mixed (drop (i32.load (i32.const 128))))
        \\ (func $change (i32.store8 (i32.const 135) (i32.const 1)))
        \\ (func (export "use") (param i32)
        \\  (call $init)
        \\  (i32.store (i32.const 136) (i32.const 0))
        \\  (call $get)
        \\  (call $mixed)
        \\  (drop (i32.load offset=5 (i32.const 128)))
        \\  (if (local.get 0) (then (call $change)))
        \\  (call $mixed)
        \\  (drop (i32.load (i32.const 132)))
        \\  (memory.fill (i32.const 128) (i32.const 0) (i32.const 8))
        \\  (loop $l
        \\    (drop (i32.load (i32.const 128)))
        \\    (i32.store (i32.const 128) (i32.const 1))
        \\    (br_if $l (local.get 0)))))
    , &.{});
    // Both calls of $mixed see the unchanged first word, even though
    // the second word can be overwritten between them.
    try std.testing.expectEqual(2, (try r.safetyCounts()).reads_from_initializer);
    for (r.sites.items) |site| if (site.initializer) |id| {
        try std.testing.expect(std.mem.eql(u8, site.function, "$get") or std.mem.eql(u8, site.function, "$mixed"));
        try std.testing.expectEqualStrings("$init", r.sites.items[id].function);
        try std.testing.expect(!site.live_allocation);
    };
}

test "a partial update preserves exactly the initialized bytes needed to bound an index" {
    for ([_]bool{ false, true }) |overlap| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (data $seed "0123456789abcdef0123456789abcdef\01\02\00\03\ff\ff\ff\ff")
            \\ (func $change (param i32) (i32.store8 (i32.const
            ,
            if (overlap) " 163 " else " 164 ",
            \\) (local.get 0)))
            \\ (func (export "run") (param i32 i32)
            \\  (memory.init $seed (i32.const 128) (i32.const 0) (i32.const 40))
            \\  (if (local.get 0) (then (call $change (local.get 0))))
            \\  (drop (i32.load8_u (i32.add (global.get $items)
            \\    (i32.load8_u offset=160 (i32.and (local.get 1) (i32.const 3))))))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 256, \"i8\", 4);", module);
        var reads: usize = 0;
        for (r.sites.items) |site| {
            if (site.write) continue;
            reads += 1;
            if (site.offset == 160) {
                try std.testing.expectEqual(!overlap, site.initializer != null);
            } else {
                try std.testing.expectEqual(!overlap, site.live_allocation);
            }
        }
        try std.testing.expectEqual(2, reads);
    }
}

test "copy reads see the old initializer and dynamic lengths do not establish a full definition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32)
        \\  (memory.fill (i32.const 16) (i32.const 0) (i32.const 8))
        \\  (memory.copy (i32.const 18) (i32.const 16) (i32.const 4))
        \\  (drop (i32.load (i32.const 18)))
        \\  (memory.fill (i32.const 16) (i32.const 0) (local.get 0))
        \\  (drop (i32.load (i32.const 18)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(0, sites[2].initializer.?);
    try std.testing.expectEqual(1, sites[3].initializer.?);
    try std.testing.expect(sites[5].initializer == null);
}

test "a fully initialized table survives the loop exit but holes and overwrites do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "3", "4", "4" }, .{ "", "", "(i32.store8 offset=7 (local.get 0) (i32.const 1))", "" }, .{ "2", "2", "2", "1" }, 0..) |count, overwrite, shift, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "init") (param i32 i32) (local i32)
            \\   (local.set 0 (i32.and (local.get 0) (i32.const 1020)))
            \\   (loop $fill
            \\     (i32.store (i32.add (local.get 0) (i32.shl (local.get 2)
        ++ "(i32.const " ++ shift ++ ")))" ++
            \\       (i32.add (local.get 2) (i32.const 9)))
            \\     (br_if $fill (i32.lt_u (local.tee 2 (i32.add (local.get 2) (i32.const 1)))
        ++ "(i32.const " ++ count ++ "))))" ++ overwrite ++
            \\   (drop (i32.load (i32.load (i32.add (local.get 0)
            \\     (i32.shl (i32.and (local.get 1) (i32.const 3)) (i32.const 2))))))))
        , &.{});
        const read = r.sites.items[r.sites.items.len - 1];
        try std.testing.expectEqual(i == 0, read.independent);
        if (i != 0) try std.testing.expectEqual(.unproven, read.status);
    }
}

test "initialized lanes cross calls only when all returning paths cover the index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "256", "255", "256" }, .{ "", "", "(i32.store8 offset=1023 (local.get 0) (i32.const 255))" }, 0..) |count, overwrite, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $build (param $base i32) (local $i i32)
            \\   (loop $init
            \\     (i32.store (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 2)))
            \\       (i32.add (i32.const 1024) (local.get $i)))
            \\     (br_if $init (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1)))
        ++ "(i32.const " ++ count ++ ")))))" ++
            \\ (func $lookup (param $base i32) (param $index i32)
            \\   (drop (i32.load (i32.load (i32.add (local.get $base)
            \\     (i32.shl (i32.and (local.get $index) (i32.const 255)) (i32.const 2)))))))
            \\ (func (export "run") (param i32 i32)
            \\   (local.set 0 (i32.and (local.get 0) (i32.const 4092)))
            \\   (call $build (local.get 0))
        ++ overwrite ++
            \\   (call $lookup (local.get 0) (local.get 1))))
        , &.{});
        var pos: ?usize = null;
        for (r.sites.items, 0..) |site, i| if (std.mem.endsWith(u8, site.function, "lookup")) {
            pos = i;
        };
        const use = r.sites.items[pos orelse return error.MissingSite];
        try std.testing.expectEqual(k == 0, use.independent);
        if (k != 0) try std.testing.expectEqual(.unproven, use.status);
    }
}

test "the checked index must use the initialized length across calls and overwrites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "",
        "(i32.store8 offset=3063 (local.get $base) (i32.const 255))",
        "",
        "",
        "(i32.store8 offset=3072 (local.get $base) (i32.const 255))",
        "",
        "(memory.copy (i32.const 8192) (local.get $base) (i32.const 3064))",
        "(memory.copy (i32.const 8192) (local.get $base) (i32.const 3063))",
    }, 0..) |damage, k| {
        const compare = if (k == 2) "i32.gt_u" else "i32.ge_u";
        const len = if (k == 3) "$other" else "$n";
        const field = if (k == 5) "2" else "0";
        const target = if (k >= 6) "(i32.const 8192)" else "(local.get $base)";
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 2)
            \\ (func $populate (param $base i32) (param $n i32) (local $i i32)
            \\   (loop $again
            \\     (i32.store (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 12)))
            \\       (i32.add (local.get $i) (i32.const 1000)))
            \\     (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func $read (export "read") (param $base i32) (param $n i32) (param $i i32) (param $other i32)
            \\   (local.set $base (i32.and (local.get $base) (i32.const 4092)))
            \\   (if (i32.gt_u (local.get $n) (i32.const 256)) (then return))
            \\   (call $populate (local.get $base) (local.get $n))
        ++ damage ++ "(if (" ++ compare ++ " (local.get $i) (local.get " ++ len ++ ")) (then return))" ++
            "(drop (i32.load (i32.load offset=" ++ field ++
            " (i32.add " ++ target ++ " (i32.mul (local.get $i) (i32.const 12))))))))", &.{});
        var found: ?usize = null;
        for (r.sites.items, 0..) |site, i| if (std.mem.endsWith(u8, site.function, "read")) {
            found = i;
        };
        const use = r.sites.items[found orelse return error.MissingSite];
        const complete = k == 0 or k == 4 or k == 6;
        try std.testing.expectEqual(complete, use.independent);
        if (!complete) try std.testing.expectEqual(.unproven, use.status);
    }
}

test "passive bytes include every aligned source and later partial overwrites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (data $values "\03\00\0d" "\00\09\00\02\00")
        \\ (func (export "read") (param i32) (local $n i32)
        \\  (memory.init $values (i32.const 15)
        \\   (i32.shl (i32.and (local.get 0) (i32.const 3)) (i32.const 1)) (i32.const 2))
        \\  (local.set $n (i32.load16_u (i32.const 15)))
        \\  (drop (i32.load8_u offset=65522 (local.get $n)))
        \\  (drop (i32.load8_u offset=65523 (local.get $n))))
        \\ (func (export "overwrite")
        \\  (memory.init $values (i32.const 4) (i32.const 2) (i32.const 2))
        \\  (i32.store8 (i32.const 5) (i32.const 1))
        \\  (drop (i32.load8_u offset=65522 (i32.load16_u (i32.const 4)))))
        \\ (func (export "partial") (param i32)
        \\  (memory.init $values (i32.const 8) (i32.const 2)
        \\   (i32.add (i32.and (local.get 0) (i32.const 1)) (i32.const 1)))
        \\  (drop (i32.load8_u offset=65522 (i32.load8_u (i32.const 8))))
        \\  (drop (i32.load8_u offset=65522 (i32.load8_u (i32.const 9))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(13, sites.len);
    try std.testing.expect(sites[0].segment_source.?.proven);
    try std.testing.expectEqual(13, sites[2].address_max);
    try std.testing.expect(sites[2].independent);
    try std.testing.expectEqual(.unproven, sites[3].status);
    try std.testing.expectEqual(269, sites[7].address_max);
    try std.testing.expect(!sites[7].independent);
    try std.testing.expect(sites[10].independent);
    try std.testing.expectEqual(.unproven, sites[12].status);
}

test "only retained passive segments supply contents and source bounds are independent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (data $live "\01\02") (data $dead "\03") (data $active (i32.const 2) "\04")
        \\ (func (export "discard") (data.drop $dead))
        \\ (func (export "dynamic") (param i32)
        \\  (memory.init $live (i32.const 4) (local.get 0) (i32.const 1))
        \\  (drop (i32.load8_u offset=65533 (i32.load8_u (i32.const 4)))))
        \\ (func (export "dropped")
        \\  (memory.init $dead (i32.const 4) (i32.const 0) (i32.const 1))
        \\  (drop (i32.load8_u offset=65531 (i32.load8_u (i32.const 4)))))
        \\ (func (export "active")
        \\  (memory.init $active (i32.const 4) (i32.const 0) (i32.const 1))
        \\  (drop (i32.load8_u offset=65531 (i32.load8_u (i32.const 4)))))
        \\ (func (export "outside")
        \\  (memory.init $live (i32.const 4) (i32.const -1) (i32.const 1))
        \\  (drop (i32.load8_u offset=65531 (i32.load8_u (i32.const 4))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(12, sites.len);
    for ([_]usize{ 0, 3, 6, 9 }) |i| {
        try std.testing.expect(!sites[i].segment_source.?.proven);
        try std.testing.expect(!sites[i + 2].independent);
        if (i != 0) try std.testing.expectEqual(.unproven, sites[i + 2].status);
    }
    try std.testing.expectEqual(2, sites[2].address_max);
}

test "a zero base cannot justify an arbitrary length and a nonzero initializer must fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tail =
        \\ (func (export "publish") (param i32 i32)
        \\   (global.set $p (i32.const 0))
        \\   (global.set $n (local.get 1))
        \\   (if (i32.eqz (local.get 0)) (then return))
        \\   (memory.fill (local.get 0) (i32.const 0) (global.get $n))
        \\   (global.set $p (local.get 0)))
        \\ (func (export "read")
        \\   (memory.fill (global.get $p) (i32.const 0) (global.get $n))))
    ;
    for ([_][]const u8{ "0", "65535" }, 0..) |seed, k| {
        const wat = try std.fmt.allocPrint(a, "(module (memory 1 4) (global $p (mut i32) (i32.const {s})) (global $n (mut i32) (i32.const {s})) {s}", .{ seed, seed, tail });
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(k == 0)), r.endpoint_relations.published_windows);
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| try std.testing.expectEqual(.unproven, site.status);
    }
}

test "memory SSA follows complete initialization across loops, fills and nested writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(call $tag (local.get 0) (i32.const 4))",
        "(call $tag (local.get 0) (i32.const 5))",
        "(memory.fill (local.get 0) (i32.const 0) (local.get 1))",
        "(i32.store8 offset=7 (local.get 0) (i32.const 3))",
    }, 0..) |tail, i| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $tag (param i32 i32)
            \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
            \\ (func $init (param i32 i32)
            \\   (i32.store offset=4 (local.get 0) (call $take (i32.const 24)))
            \\   (loop
            \\     (memory.fill (local.get 0) (i32.const 0) (i32.const 4))
        ++ tail ++
            \\     (br_if 0 (local.tee 1 (i32.sub (local.get 1) (i32.const 1))))))
            \\ (func (export "run") (param i32 i32)
            \\   (call $init (local.get 0) (local.get 1))
            \\   (drop (i32.load offset=16 (i32.load offset=4 (local.get 0))))))
        , &.{});
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 16) {
            try std.testing.expectEqual(i != 0, site.provenance.loaded);
            if (i == 0) try std.testing.expectEqual(@as(?u32, 24), site.provenance.guaranteed_bytes);
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "memory SSA rejects an initializer with a zero-trip path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $init (param i32 i32)
        \\   (block (loop
        \\     (br_if 1 (i32.eqz (local.get 1)))
        \\     (i32.store (local.get 0) (call $take (i32.const 24)))
        \\     (local.set 1 (i32.sub (local.get 1) (i32.const 1)))
        \\     (br 0))))
        \\ (func (export "run") (param i32 i32)
        \\   (call $init (local.get 0) (local.get 1))
        \\   (drop (i32.load (local.get 0)))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.call);
}

test "memory SSA requires a complete field definition on every normal initializer exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(i32.store offset=8 (local.get 0) (call $take (i32.const 20))) (i32.store offset=12 (local.get 0) (i32.const 0))",
        "(return)",
        "(i32.store offset=8 (local.get 0) (call $take (i32.const 20))) (i32.store8 offset=11 (local.get 0) (i32.const 255))",
        "(i32.store offset=8 (local.get 1) (call $take (i32.const 20)))",
    }, 0..) |tail, i| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $read (param i32)
            \\   (drop (i32.load offset=16 (i32.load offset=12 (local.get 0)))))
            \\ (func $init (param i32 i32)
            \\   (if (local.get 1) (then
            \\      (i32.store offset=8 (local.get 0) (call $take (i32.const 32))) (return)))
        ++ tail ++
            \\ )
            \\ (func (export "run") (param i32 i32)
            \\   (call $init (i32.add (local.get 0) (i32.const 4)) (local.get 1))
            \\   (call $read (local.get 0))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.caller_forwarded);
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 16) {
            try std.testing.expectEqual(i != 0, site.provenance.loaded);
            if (i == 0) {
                try std.testing.expectEqual(2, site.provenance.sources.len);
                try std.testing.expectEqual(20, site.provenance.guaranteed_bytes.?);
            }
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "memory SSA joins local and initializer definitions across branches without excluding either" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "65508", "65508", "65509" }, .{ "65508", "65509", "65508" }, 0..) |local, remote, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func $init (param i32)
        ++ "  (i32.store offset=4 (local.get 0) (i32.const " ++ remote ++ ")))" ++
            \\ (func (export "run") (param i32 i32)
            \\   (if (local.get 1) (then (call $init (local.get 0)))
        ++ "   (else (i32.store offset=4 (local.get 0) (i32.const " ++ local ++ "))))" ++
            \\   (drop (i32.load offset=24 (i32.load offset=4 (local.get 0))))))
        , &.{});
        try std.testing.expectEqual(1, r.memory_ssa.caller_forwarded);
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 24) {
            try std.testing.expectEqual(i == 0, site.status != .unproven);
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "SIMD byte bounds reach scalar reads through calls and per-range clobbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $make (param v128)
        \\   (v128.store offset=9 (i32.const 30)
        \\     (i8x16.add (v128.const i8x16 0 1 3 7 0 0 0 0 0 0 0 0 0 0 0 0)
        \\       (i8x16.min_u (local.get 0) (i8x16.splat (i32.const 5))))))
        \\ (func (export "run") (param v128 i32)
        \\   (call $make (local.get 0))
        \\   (i32.store8 (i32.const 43) (local.get 1))
        \\   (drop (i32.load8_u offset=65523
        \\     (i32.load8_u offset=39 (i32.and (local.get 1) (i32.const 3)))))
        \\   (drop (i32.load8_u (i32.load16_u (i32.const 40))))
        \\   (drop (i32.load8_u (i32.load16_u (i32.const 42))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(8, sites.len);
    // Linked functions need not be in source order.
    const writer = if (sites[0].write and sites[0].width_max == 16) @as(usize, 0) else 7;
    const reads = if (writer == 0) sites[2..] else sites[1..7];
    try std.testing.expectEqual(@as(?usize, writer), reads[0].initializer);
    try std.testing.expectEqual(12, reads[1].address_max);
    try std.testing.expect(reads[1].independent);
    try std.testing.expectEqual(8 * 256 + 6, reads[3].address_max);
    try std.testing.expect(reads[4].initializer == null);
}

test "byte arithmetic distinguishes modular and saturated addition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param v128) (local v128)
        \\   (local.set 1 (i8x16.min_u (local.get 0) (i8x16.splat (i32.const 4))))
        \\   (v128.store (i32.const 24) (i8x16.add (local.get 1)
        \\      (v128.const i8x16 254 127 0 0 0 0 0 0 0 0 0 0 0 0 0 0)))
        \\   (v128.store (i32.const 40) (i8x16.add_sat_u (local.get 1) (i8x16.splat (i32.const 254))))
        \\   (drop (i32.load8_u (i32.load8_u (i32.const 24))))
        \\   (drop (i32.load8_u (i32.load8_s (i32.const 25))))
        \\   (drop (i32.load8_u (i32.load8_u (i32.const 40))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(255, sites[3].address_max);
    try std.testing.expectEqual(0, sites[3].address_min);
    try std.testing.expect(!sites[5].independent);
    try std.testing.expectEqual(254, sites[7].address_min);
    try std.testing.expectEqual(255, sites[7].address_max);
}

test "the low bits of a table result survive a helper return and a branch" {
    for ([_]bool{ false, true }) |extra| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (data $t "\00\05\42
            ,
            if (extra) "\\47" else "\\46",
            \\")
            \\ (func $get (param i32) (result i32)
            \\    (i32.load8_u offset=80 (i32.and (local.get 0) (i32.const 3))))
            \\ (func (export "run") (param i32) (local $x i32)
            \\    (memory.init $t (i32.const 80) (i32.const 0) (i32.const 4))
            \\    (local.set $x (call $get (local.get 0)))
            \\    (if (local.get 0) (then
            \\      (drop (i32.load8_u offset=65533 (i32.and (local.get $x) (i32.const 3))))))))
        });
        const r = try checkedModule(a, body, &.{});
        for (r.sites.items) |site| {
            if (site.offset != 65533) continue;
            try std.testing.expectEqual(@as(u32, if (extra) 3 else 2), site.address_max);
            try std.testing.expectEqual(!extra, site.independent);
            break;
        } else return error.MissingRead;
    }
}

test "a guarded argument retains its low field across packing and a call" {
    for ([_]bool{ false, true }) |other| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $pack (param i32 i32) (result i32)
            \\   (i32.or (i32.shl (local.get 0) (i32.const 6)) (local.get 1)))
            \\ (func (export "run") (param i32 i32) (local $k i32)
            \\   (if (i32.ge_u (local.get 1) (i32.const 5)) (then return))
            \\   (local.set $k (call $pack (local.get 0) (local.get 1)))
            ,
            if (other) "(if (local.get 0) (then (local.set $k (call $pack (local.get 0) (i32.const 137)))))" else "",
            \\   (drop (i32.load8_u offset=4096 (i32.and (local.get $k) (i32.const 63))))))
        });
        const r = try checkedModule(a, body, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        const read = r.sites.items[0];
        try std.testing.expectEqual(@as(u32, if (other) 9 else 4), read.address_max);
        try std.testing.expectEqual(@as(u32, if (other) 543 else 31), read.address_residues.?[0]);
    }
}
