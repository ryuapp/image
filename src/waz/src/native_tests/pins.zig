const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const checkedPrefixModule = @import("fixtures.zig").checkedPrefixModule;
const indexedPrefixModule = @import("fixtures.zig").indexedPrefixModule;
const savedMarkModule = @import("fixtures.zig").savedMarkModule;

test "a projected access borrows the source operand without shortening an escaped lifetime" {
    const layout =
        \\wat.array(subject, "$arena", "0", 64, "i8", 128);
        \\wat.view(subject, "$src", "$arena", 0, "i8", 16);
        \\wat.view(subject, "$dst", "$arena", 32, "i8", 16);
        \\wat.project(subject, "$store", "$dst", "i32.store", "0", 0, "$src");
    ;
    const source =
        \\(module (memory 1)
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $put (param i32)
        \\   (call $store (local.get 0) (i32.const 42)))
        \\ (func (export "run") (local $p i32)
        \\   (local.set $p (global.get $src))
        \\   (call $put (local.get $p))
        \\   (nop)))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |escape| {
        const module = if (escape) try std.mem.replaceOwned(u8, a, source, "(nop)", "(global.set $saved (local.get $p))") else source;
        const r = try checkedStorage(a, layout, module);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqualStrings("$dst", r.static_objects[site.static_extent.?].name);
        try std.testing.expect(site.local_reference == null);
        try std.testing.expectEqual(!escape, site.reference_owners.len == 1);
        if (escape) try std.testing.expectEqual(0, site.borrows.len);
    }
}

test "local references reject escaped aliases including late arguments and returned addresses" {
    const cases = [_][]const u8{
        "(global.set $out (local.get $p))",
        "(call $save (i32.const 0) (i32.const 0) (i32.const 0) (local.get $p))",
        "(return (local.get $p))",
    };
    for (cases) |escape| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $save (param i32 i32 i32 i32) (global.set $out (local.get 3)))
            \\ (func (export "read") (drop (i32.load (global.get $tab))))
            \\ (func (export "write") (result i32) (local $p i32)
            \\   (local.set $p (global.get $tab))
            \\   (i32.store (local.get $p) (i32.const 1))
            ,
            escape,
            " (i32.const 0)))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.local_references);
        try std.testing.expectEqual(0, c.pairs_separated_by_activation);
    }
}

test "only the returned argument saved at the same call site escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $index (param $p i32) (result i32)
        \\   (i32.add (local.get $p) (i32.const 4)))
        \\ (func $pair (param $x i32) (param $y i32) (result i32 i32)
        \\   (call $index (local.get $y)) (call $index (local.get $x)))
        \\ (func (export "run") (local $p i32) (local $q i32)
        \\   (local.set $p (global.get $tab))
        \\   (local.set $q (global.get $tab))
        \\   (i32.store (local.get $p) (i32.const 0))
        \\   (i32.store (local.get $q) (i32.const 1))
        \\   (call $pair (local.get $p) (local.get $q))
        \\   (drop) (global.set $saved)))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].local_reference != null);
    try std.testing.expect(r.sites.items[1].local_reference == null);
}

test "last use of a loan spans every receiving call and every returning control path" {
    const cases = [_]struct { body: S, separate: bool }{
        .{ .body = "(call $write (local.get $p)) (call $read (global.get $tab))", .separate = true },
        .{ .body = "(call $write (local.get $p)) (drop (i32.load (global.get $tab)))", .separate = true },
        .{ .body = "(call $write (local.get $p)) (call $read (local.get $p))", .separate = false },
        .{ .body = "(call $write (local.get $p)) (call $read (global.get $tab)) (drop (local.get $p))", .separate = false },
        .{ .body = "(loop $again (call $write (local.get $p)) (call $read (global.get $tab)) (br_if $again (local.get 0)))", .separate = false },
        .{ .body = "(if (local.get 0) (then (call $run (i32.const 0)))) (call $write (local.get $p)) (call $read (global.get $tab))", .separate = false },
        .{ .body = "(call $write (local.get $p)) (call $read (global.get $tab)) (if (local.get 0) (then (call $run (i32.const 0))))", .separate = true },
        .{ .body = "(call $write (local.get $p)) (call $read (global.get $tab)) (global.set $saved (local.get $p))", .separate = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func $store (param i32) (i32.store (local.get 0) (i32.const 1)))
            \\ (func $write (param i32) (call $store (local.get 0)))
            \\ (func $read (param i32) (drop (i32.load (local.get 0))))
            \\ (func $run (export "run") (param i32) (local $p i32)
            \\   (local.set $p (global.get $tab))
            ,
            case.body,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_borrow_lifetime);
        try std.testing.expectEqual(c.pairs_separated_by_borrow_lifetime, c.additional_pairs_separate_while_live);
    }
}

test "each result carries just the loans that can reach the result" {
    const cases = [_]struct { results: S, separate: bool }{
        .{ .results = "(local.get 0) (local.get 1)", .separate = true },
        .{ .results = "(local.get 1) (local.get 0)", .separate = false },
        .{ .results = "(local.get 1) (select (local.get 1) (local.get 0) (local.get 1))", .separate = false },
        .{ .results = "(local.get 1) (i32.add (local.get 0) (i32.const 4))", .separate = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $pair (param i32 i32) (result i32 i32)
            \\  (i32.store (local.get 0) (i32.const 0))
            ,
            case.results,
            \\ )
            \\ (func $forward (param i32 i32) (result i32 i32)
            \\  (call $pair (local.get 1) (local.get 0)))
            \\ (func (export "run") (param i32) (local $saved i32)
            \\  (call $forward (local.get 0) (global.get $tab)) (local.set $saved) drop
            \\  (drop (i32.load (global.get $tab)))
            \\  (drop (local.get $saved))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(1, c.sites_with_borrow_lifetimes);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_borrow_lifetime);
    }
}

test "multiple local uses stay confined across branches and loops unless one alias escapes" {
    const cases = [_]struct { tail: []const u8, confined: bool }{
        .{ .tail = "(i32.const 0)", .confined = true },
        .{ .tail = "(drop (local.get $q)) (i32.const 0)", .confined = true },
        .{ .tail = "(local.get $q)", .confined = false },
        .{ .tail = "(if (local.get $cond) (then (return (local.get $p)))) (i32.const 0)", .confined = false },
        .{ .tail = "(global.set $out (i32.add (local.get $q) (i32.const 4))) (i32.const 0)", .confined = false },
        .{ .tail = "(i32.store (i32.const 0) (local.get $q)) (i32.const 0)", .confined = false },
        .{ .tail = "(call $save (local.get $p)) (i32.const 0)", .confined = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $save (param i32) (global.set $out (local.get 0)))
            \\ (func (export "read") (drop (i32.load (global.get $tab))))
            \\ (func (export "write") (param $cond i32) (result i32) (local $p i32) (local $q i32)
            \\   (local.set $p (global.get $tab))
            \\   (i32.store (local.get $p) (i32.const 1))
            \\   (if (local.get $cond) (then (local.set $q (local.get $p))) (else (local.set $q (local.get $p))))
            \\   (loop $l
            \\     (i32.store (local.get $q) (i32.const 2))
            \\     (local.set $cond (i32.shr_u (local.get $cond) (i32.const 1)))
            \\     (br_if $l (local.get $cond)))
            ,
            case.tail,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(@as(u64, if (case.confined) 3 else 1), c.local_references);
        try std.testing.expectEqual(@as(u64, if (case.confined) 2 else 0), c.pairs_separated_by_activation);
    }
}

test "scalar conversions carry a loan up to the last use and preserve escapes across returns" {
    inline for ([_]struct { use: S, escapes: bool }{
        .{ .use = "(if (i64.gt_u (local.get $wide) (i64.const 6000)) (then unreachable))", .escapes = false },
        .{ .use = "(drop (f64.convert_i64_u (local.get $wide)))", .escapes = false },
        .{ .use = "(i64.store (i32.const 0) (local.get $wide))", .escapes = true },
        .{ .use = "(global.set $saved (i32.wrap_i64 (local.get $wide)))", .escapes = true },
        .{ .use = "(global.set $saved (i64.ne (i64.const 0) (local.get $wide)))", .escapes = true },
        .{ .use = "(global.set $saved (i32.trunc_f64_u (f64.convert_i64_u (local.get $wide))))", .escapes = true },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.array(subject, "$buf", "0", 512, "i8", 16);
        ,
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func $end (param i32) (result i64)
            \\   (i64.add (i64.const 4) (i64.extend_i32_u (local.get 0))))
            \\ (func (export "run") (local $p i32) (local $wide i64)
            \\   (local.set $p (global.get $buf))
            \\   (i32.store (local.get $p) (i32.const 1))
            \\   (local.set $wide (call $end (local.get $p)))
        ++ case.use ++ "))");
        const ref = r.sites.items[0].local_reference;
        try std.testing.expectEqual(!case.escapes, ref != null);
        if (ref) |local| {
            const ranges = local.live_ranges orelse return error.MissingLifetime;
            try std.testing.expect(ranges[0].end > local.instruction_index + 1);
        }
    }
}

test "a bulk operation cannot prove its own source, and branch-only facts do not escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 4) (func (export "run") (param i32 i32)
        \\ (if (local.get 0) (then (drop (i32.load (local.get 1)))))
        \\ (memory.copy (local.get 1) (local.get 1) (i32.const 4))
        \\ (drop (i32.load (local.get 1)))))
    , &.{});
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .unproven);
    try std.testing.expect(r.sites.items[3].status == .dominated);
}

test "taken branch bounds do not escape the join and wide comparisons are one-way" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i64)
        \\  (block $ok
        \\   (br_if $ok (i32.lt_u (local.get 0) (i32.const 256)))
        \\   (return))
        \\  (drop (i32.load (local.get 0)))
        \\  (if (i64.gt_u (local.get 1) (i64.extend_i32_u (i32.const 4095)))
        \\   (then (drop (i32.load (i32.wrap_i64 (local.get 1))))))
        \\  (drop (i32.load (i32.wrap_i64 (local.get 1))))))
    , &.{});
    try std.testing.expectEqual(255, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[1].independent and !r.sites.items[2].independent);
}

test "projection lifetimes start at the complete address and end only without escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$item", "$base", 4, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $addr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $forward (param i32) (result i32) (local.get 0))
        \\ (func (export "run") (result i32) (local i32)
        \\   (global.set $base (i32.const 64))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 8)))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $item))))
        \\   (drop (i32.load (call $addr (global.get $item))))
        \\   (local.set 0 (call $addr (global.get $item)))
        \\   (drop (i32.load (local.get 0)))
        \\   (global.set $saved (call $forward (local.get 0)))
        \\   (local.set 0 (i32.add (global.get $base) (global.get $item)))
        \\   (drop (i32.load (local.get 0)))
        \\   (call $forward (local.get 0))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(1, site.relative_extents.len);
        try std.testing.expectEqual(i < 2, site.local_reference != null);
        try std.testing.expectEqual(0, site.reference_owners.len);
        if (site.local_reference) |root| try std.testing.expect(root.kind == .projection);
    }
    try std.testing.expect(r.sites.items[0].local_reference.?.stack_only);
}

test "a sibling tag confines a returned loan only for that invocation" {
    const cases = [_]struct { tag: S = "(i32.const 17)", before: S = "", sink: S = "(global.set $saved (local.get $p))", confined: bool = false }{
        .{ .confined = true },
        .{ .tag = "(i32.const 3)" },
        .{ .tag = "(local.get 0)" },
        .{ .before = "(call $send (i32.const 0)) drop (local.set $kind)" },
        .{ .before = "(call $save (local.get $p))" },
        .{ .before = "(global.set $saved (i32.add (local.get $p) (i32.const 4)))" },
        .{ .before = "(loop $again (br_if $again (local.get 0)))" },
        .{ .sink = "(call $save (local.get $p))", .confined = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $save (param i32) (global.set $saved (local.get 0)))
            \\ (func $make (result i32) (i32.add (global.get $base) (global.get $item)))
            \\ (func $pair (param i32) (result i32 i32)
            ,
            case.tag,
            \\   (call $make))
            \\ (func $send (param i32) (result i32 i32)
            \\   (if (local.get 0) (then (return (call $pair (local.get 0)))))
            \\   (i32.const 3) (i32.const 42))
            \\ (func $read (drop (i32.load (call $make))))
            \\ (func $receive (param i32) (local $kind i32) (local $p i32)
            \\   (call $send (local.get 0)) (local.set $p) (local.set $kind)
            ,
            case.before,
            \\   (if (i32.eq (local.get $kind) (i32.const 3)) (then
            ,
            case.sink,
            \\   )))
            \\ (func (export "run") (param i32)
            \\   (global.set $base (i32.const 64))
            \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
            \\   (call $read) (call $receive (local.get 0))))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$item", "$base", 12, "i32", 1);
        , wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(@as(usize, if (case.confined) 2 else 0), r.sites.items[0].reference_owners.len);
    }
}

test "affine indexing borrows the input before the helper and includes its escapes" {
    const body = flexModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $index (param $i i32) (param $p i32) (result i32)
        \\   (drop (local.get $p))
        \\   (i32.add (i32.shl (local.get $i) (i32.const 2)) (local.get $p)))
        \\ (func $walk (param $n i32) (local $i i32) (local $ptr i32)
        \\   (if (i32.gt_u (local.get $n) (i32.const 1073741823)) (then unreachable))
        \\   (block $done (loop $next
        \\     (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        \\     (local.set $ptr (call $index (local.get $i) (global.get $base)))
        \\     (drop (local.get $ptr))
        \\     (drop (i32.load (local.get $ptr)))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (br $next))))
        \\ (func (export "run") (param $n i32)
        \\   (call $resize (i32.shl (local.get $n) (i32.const 2)))
        \\   (call $walk (local.get $n))))
    ;
    for ([_]S{ "", "$p", "$ptr" }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = if (publish.len == 0) body else blk: {
            const discard = try std.mem.concat(a, u8, &.{ "(drop (local.get ", publish, "))" });
            const save = try std.mem.concat(a, u8, &.{ "(global.set $saved (local.get ", publish, "))" });
            break :blk try std.mem.replaceOwned(u8, a, body, discard, save);
        };
        const r = try checkedStorage(a, flexLayout, source);
        const site = r.sites.items[0];
        try std.testing.expect(site.flex_extents.len != 0);
        try std.testing.expectEqual(publish.len == 0, site.local_reference != null);
        if (site.local_reference) |ref| try std.testing.expect(!ref.stack_only);
    }
}

test "an indexed frame reference belongs to its producer unless a copy escapes" {
    const body = flexModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $read (param $p i32)
        \\   (drop (local.get $p))
        \\   (drop (i32.load8_u (local.get $p))))
        \\ (func $walk (param $n i32) (local $i i32)
        \\   (block $done (loop $next
        \\     (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        \\     (call $read (i32.add (global.get $base) (local.get $i)))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (br $next))))
        \\ (func (export "run") (param $n i32)
        \\   (call $resize (local.get $n))
        \\   (call $walk (local.get $n))))
    ;
    for ([_]enum { direct, published, derived }{ .direct, .published, .derived }) |example| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = switch (example) {
            .direct => body,
            .published => try std.mem.replaceOwned(u8, a, body, "(drop (local.get $p))", "(global.set $saved (local.get $p))"),
            // An affine simplification can recover the same extent but
            // must not restart the reference after the publication.
            .derived => blk: {
                const mod = try std.mem.replaceOwned(u8, a, body, "(local $i i32)", "(local $i i32) (local $q i32)");
                break :blk try std.mem.replaceOwned(u8, a, mod, "(call $read (i32.add (global.get $base) (local.get $i)))",
                    \\ (local.set $q (i32.add (global.get $base) (local.get $i)))
                    \\ (global.set $saved (local.get $q))
                    \\ (call $read (i32.add (local.get $q) (i32.const 1)))
                );
            },
        };
        const r = try checkedStorage(a, flexLayout, wat);
        const site = r.sites.items[0];
        try std.testing.expect(site.flex_extents.len != 0);
        try std.testing.expect(site.local_reference == null);
        try std.testing.expectEqual(@as(usize, @intFromBool(example == .direct)), site.reference_owners.len);
    }
}

test "a cursor rewind preserves unchanged bytes but cannot renew a loan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (data $table "\01\02\03\04")
        \\ (func (export "run") (param i32) (local $p i32)
        \\  (local.set $p (call $take (i32.const 4)))
        \\  (memory.init $table (i32.const 100) (i32.const 0) (i32.const 4))
        \\  (call $reset)
        \\  (drop (i32.load (i32.const 100)))
        \\  (drop (i32.load (local.get $p)))
        \\  (if (local.get 0) (then (i32.store8 (i32.const 103) (i32.const 0))))
        \\  (drop (i32.load (i32.const 100)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    try std.testing.expectEqual(0, sites[1].initializer.?);
    try std.testing.expect(!sites[1].live_allocation);
    try std.testing.expect(!sites[2].live_allocation);
    try std.testing.expect(sites[4].initializer == null);
}

test "pinned fields keep only common displacement bits through calls and choices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = indexedPrefixModule ++
        \\ (func $pair (param $p i32) (param $q i32) (param $flag i32)
        \\   (i32.store (local.get $p) (i32.const 0))
        \\   (drop (i32.load (i32.add (i32.const 4) (local.get $q))))
        \\   (drop (i32.load offset=3 (local.get $q)))
        \\   (drop (i32.load8_u (select (local.get $p) (i32.add (local.get $q) (i32.const 4)) (local.get $flag)))))
        \\ (func (export "use") (param $i i32) (param $j i32)
        \\   (call $pair (call $item (local.get $i)) (call $item (local.get $j)) (local.get $i)))
        \\)
    ;
    const r = try checkedModule(a, body, &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    for (sites) |site| try std.testing.expect(site.live_allocation);
    for (sites[0..3]) |site| try std.testing.expectEqual(1, site.borrows.len);
    try std.testing.expectEqual(sites[1].borrows[0].root_instruction, sites[2].borrows[0].root_instruction);
    try std.testing.expect(sites[0].borrows[0].root_instruction != sites[1].borrows[0].root_instruction);
    try std.testing.expectEqual(2, sites[3].borrows.len);
    try std.testing.expectEqual(3, sites[1].pin.?.phase.bits);
    try std.testing.expectEqual(4, sites[1].pin.?.phase.residue);
    try std.testing.expectEqual(2, sites[3].pin.?.phase.bits);
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(3, counts.distinct_site_pairs_with_write);
    try std.testing.expectEqual(1, counts.pairs_separated_by_pinned_field);
    try std.testing.expectEqual(1, counts.additional_pairs_separate_while_live);
}

test "checked projections of a pinned allocation can expire independently" {
    const module = checkedPrefixModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func $write (param $p i32)
        \\   (i32.store (local.get $p) (i32.const 1)))
        \\ (func (export "run") (param $i i32) (local $p i32)
        \\   (local.set $p (call $record (local.get $i)))
        \\   (call $write (local.get $p))
        \\   (drop (i32.load (call $record (local.get $i))))
    ;
    for ([_][]const u8{ "", "(global.set $saved (local.get $p))" }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{ module, publish, "))" });
        const r = try checkedModule(a, body, &.{});
        const sites = r.sites.items;
        try std.testing.expectEqual(2, sites.len);
        for (sites) |site| try std.testing.expect(site.live_allocation and site.pin != null);
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(1, counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(@as(u64, @intFromBool(publish.len == 0)), counts.additional_pairs_separate_while_live);
    }
}

test "untracked pin projections at a join lose the lender but retain the capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, checkedPrefixModule ++
        \\ (func (export "run") (param $i i32) (local $p i32)
    );
    for (0..63) |_| try body.appendSlice(a, " (drop (call $record (local.get $i)))");
    try body.appendSlice(a,
        \\ (local.set $p (call $record (local.get $i)))
        \\ (drop (i32.load (local.get $p)))
        \\ (drop (i32.load (select (local.get $p) (call $record (local.get $i)) (local.get $i))))))
    );
    const r = try checkedModule(a, body.items, &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    for (sites) |site| try std.testing.expect(site.live_allocation and site.pin != null);
    try std.testing.expectEqual(1, sites[0].borrows.len);
    try std.testing.expectEqual(0, sites[1].reference_owners.len);
}

test "a pinned array binds the returned base, original request and checked stride" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = indexedPrefixModule ++
        \\ (func $read (param $p i32) (result i32) (i32.load offset=4 (local.get $p)))
        \\ (func (export "use") (param $i i32)
        \\   (drop (call $read (call $item (local.get $i)))))
        \\)
    ;
    const valid = try checkedModule(a, body, &.{});
    const site = valid.sites.items[0];
    try std.testing.expect(site.live_allocation);
    try std.testing.expectEqual(1, site.pinned_source.?);
    inline for (.{
        .{ "offset=4", "offset=5" },
        .{ "i32.ge_u", "i32.gt_u" },
        .{ "i32.shl (local.get $i) (i32.const 3)", "i32.shl (local.get $i) (i32.const 4)" },
        .{ "i32.shr_u", "i32.shr_s" },
        .{ "(global.set $size (local.get $n))", "(global.set $size (local.get $first))" },
        .{ "(global.set $start (call $take (local.get $n)))", "(global.set $start (local.get $first)) (drop (call $take (local.get $n)))" },
        .{ "(global $start (mut", "(global $start (export \"base\") (mut" },
        .{ "(global.set $floor", "(global.set $start (i32.const 0)) (global.set $floor" },
        .{ "(drop (call $read", "(global.set $start (i32.const 0)) (drop (call $read" },
    }) |mutation| {
        const variant = try std.mem.replaceOwned(u8, a, body, mutation[0], mutation[1]);
        try std.testing.expect(!std.mem.eql(u8, body, variant));
        const r = try checkedModule(a, variant, &.{});
        try std.testing.expect(!r.sites.items[0].live_allocation);
    }
}

test "a consumable mark cannot escape, bypass its test or survive a failed clear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2]S{
        .{ "(if (global.get $slot)", "(if (local.get 0)" },
        .{ "(if (global.get $slot)", "(if (i32.eqz (global.get $slot))" },
        .{ "(global.set $slot (i32.const 0))", "" },
        .{ "(global.set $slot (i32.const 0))", "(global.set $slot (i32.const 1))" },
        .{ "(global.set $slot (i32.const 0))", "(if (local.get 0) (then (global.set $slot (i32.const 0))))" },
        .{ "(global.set $slot (i32.const 0))", "(drop (i32.div_u (i32.const 1) (local.get 0))) (global.set $slot (i32.const 0))" },
        .{ "(global.set $held (local.get 0))", "(global.set $held (global.get $slot))" },
        .{ "(call $forward (global.get $slot))", "(global.set $slot (local.get 0)) (call $forward (global.get $slot))" },
        .{ "(global $slot (mut i32)", "(global $slot (export \"slot\") (mut i32)" },
        .{ "(global.set $top (local.get 0))", "(global.set $top (local.get 0)) (drop (i32.div_u (i32.const 1) (local.get 0)))" },
    }) |edit| {
        const wat = try std.mem.replaceOwned(u8, a, savedMarkModule, edit[0], edit[1]);
        const r = try checkedModule(a, wat, &.{});
        try std.testing.expectEqual(0, (try r.safetyCounts()).single_use_restores);
    }
}

test "a single checked receiver separates fields only within its activation" {
    for ([_]struct { enter: []const u8 = "", second: []const u8 = "(local.get $p)", between: []const u8 = "", exit: []const u8 = "", valid: bool = false }{
        .{ .valid = true },
        .{ .second = "(call $record (local.get $j))" },
        .{ .second = "(select (local.get $p) (i32.add (local.get $p) (i32.const 8)) (local.get $j))", .valid = true },
        .{ .between = "(if (local.get $j) (then (call $run (local.get $j) (i32.const 0))))" },
        .{ .enter = "(loop $again", .exit = "(br_if $again (local.get $j)))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Arbitrary byte windows have no common alignment or fixed stride.
        const prefix = try std.mem.replaceOwned(u8, a, checkedPrefixModule, "(i64.mul (i64.extend_i32_u (local.get $i)) (i64.const 24))", "(i64.extend_i32_u (local.get $i))");
        const body = try std.mem.concat(a, u8, &.{
            prefix,
            \\ (func $write (param $p i32)
            \\   (i32.store (local.get $p) (i32.const 0)))
            \\ (func $run (export "run") (param $i i32) (param $j i32) (local $p i32)
            ,
            case.enter,
            "(local.set $p (call $record (local.get $i))) (call $write (local.get $p)) ",
            case.between,
            " (drop (i32.load offset=4 ",
            case.second,
            "))",
            " (drop (i32.load offset=3 (local.get $p)))",
            case.exit,
            "))",
        });
        const r = try checkedModule(a, body, &.{});
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(2, counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.valid)), counts.pairs_separated_by_pinned_field);
    }
}
