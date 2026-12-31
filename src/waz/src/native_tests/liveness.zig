const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedLoopModule = @import("fixtures.zig").checkedLoopModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a returned parent need not publish its separately reserved array" {
    for ([_]bool{ false, true }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, flexLayout, try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (global $slot (mut i32) (i32.const 0))
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32)
            \\   (loop $rows (drop (i64.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 8)))
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (result i32) (local $n i32) (local $parent i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $parent (global.get $base))
            \\   (local.set $p (i32.add (local.get $parent) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            ,
            if (publish) "(global.set $slot (local.get $p))" else "",
            " (call $visit (local.get $p) (local.get $n)) (local.get $parent)))",
        }));
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(@as(u32, 8), site.flex_extents[0].stride.?);
        try std.testing.expectEqual(!publish, site.reference_owners.len == 1);
        try std.testing.expectEqual(!publish, site.borrows.len == 1);
        if (publish) {
            try std.testing.expectEqual(0, site.reference_owners.len);
            try std.testing.expectEqual(0, site.borrows.len);
        }
    }
}

test "reverse record walks require the same reservation at every reaching call and a guarded step" {
    const cases = [_]struct {
        second: []const u8 = "0",
        step: []const u8 = "(local.get $stride)",
        stop: []const u8 = "le_u",
        floor: bool = true,
        change: []const u8 = "",
        width: []const u8 = "8",
        initial: bool = false,
        walked: bool = false,
    }{
        .{ .initial = true, .walked = true },
        .{ .second = "1" },
        .{ .step = "(i32.const 7)", .initial = true },
        .{ .stop = "lt_u", .initial = true },
        // The strict loop guard itself rules out a zero count for
        // the second load. It cannot justify the earlier load.
        .{ .floor = false, .walked = true },
        .{ .change = "(call $resize (i32.const 12))" },
        .{ .width = "4" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $smaller (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func $visit (param $p i32) (param $stride i32) (param $n i32) (param $cap i32) (param $read i32)
            \\   (local $at i32)
            \\   (local.set $at (i32.add (local.get $p) (i32.mul (i32.sub
            \\     (call $smaller (local.get $n) (local.get $cap)) (i32.const 1)) (local.get $stride))))
            ,
            if (case.floor) "(if (i32.lt_u (local.get $at) (local.get $p)) (then unreachable))" else "",
            \\   (if (local.get $read) (then (drop (i64.load (local.get $at)))))
            \\   (block $end (loop $walk
            \\     (br_if $end (i32.
            ,
            case.stop,
            " (local.get $at) (local.get $p)))",
            " (local.set $at (i32.sub (local.get $at) ",
            case.step,
            "))",
            \\     (if (local.get $read) (then (drop (i64.load (local.get $at)))))
            \\     (br $walk))))
            \\ (func $forward (param $p i32) (param $n i32) (param $cap i32)
            \\   (call $visit (local.get $p) (i32.const
            ,
            " ",
            case.width,
            ") (local.get $n) (local.get $cap) (i32.const 1))",
            \\   (call $visit (i32.const 960) (i32.const 12) (local.get $n) (local.get $cap) (i32.const
            ,
            " ",
            case.second,
            ")))",
            \\ (func (export "run") (param $x i32) (param $cap i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 31)) (i32.const 16)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 256)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            ,
            case.change,
            " (call $forward (local.get $p) (local.get $n) (local.get $cap))))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(@as(usize, 2), r.sites.items.len);
        errdefer std.debug.print("reverse walk {any}\n", .{case});
        try std.testing.expectEqual(case.initial, r.sites.items[0].flex_extents.len != 0);
        try std.testing.expectEqual(case.walked, r.sites.items[1].flex_extents.len != 0);
    }
}

test "a loop-header read requires a guard on every descending latch" {
    for ([_]bool{ true, false }) |guarded| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $walk (param $p i32) (param $n i32) (param $flag i32) (local $at i32)
            \\   (local.set $at (i32.add (local.get $p)
            \\     (i32.shl (i32.sub (local.get $n) (i32.const 1)) (i32.const 3))))
            \\   (block $end (loop $again
            \\     (drop (i64.load (local.get $at)))
            \\     (if (local.get $flag) (then
            ,
            if (guarded) "(br_if $end (i32.le_u (local.get $at) (local.get $p)))" else "",
            \\       (local.set $at (i32.sub (local.get $at) (i32.const 8)))
            \\       (br $again)))
            \\     (br_if $end (i32.ge_u (local.get $p) (local.get $at)))
            \\     (local.set $at (i32.sub (local.get $at) (i32.const 8)))
            \\     (br $again))))
            \\ (func (export "run") (param i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.const 4) (i32.and (local.get 0) (i32.const 15))))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 200)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $walk (local.get $p) (local.get $n) (local.get 0))))
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(guarded, r.sites.items[0].flex_extents.len != 0);
    }
}

test "forward record walks keep all reachable call edges" {
    for ([_]bool{ true, false }) |skip| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $walk (param $p i32) (param $n i32) (param $skip i32) (local $i i32)
            \\   (if (local.get $skip) (then return))
            \\   (loop $rows
            \\     (drop (i64.load (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 3)))))
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.const 8) (i32.and (local.get 0) (i32.const 31))))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 360)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $walk (local.get $p) (local.get $n) (i32.const 0))
            \\   (call $walk (i32.const 2000) (local.get $n)
            ,
            if (skip) "(i32.const 1)" else "(local.get 0)",
            ")))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(@as(usize, @intFromBool(skip)), r.sites.items[0].flex_extents.len);
    }
}

test "stack lifetime follows the constructed address across an unrelated tee only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1)
        \\ (func $base (result i32) (global.get $tab))
        \\ (func $other (result i32) (i32.const 0))
        \\ (func (export "run") (param $v i32) (local $tmp i32)
        \\   (i32.store (call $base) (local.tee $tmp (local.get $v)))
        \\   (drop (i32.load (i32.add (call $base) (i32.and (local.get $tmp) (i32.const 12)))))
        \\   (i32.store (local.tee $tmp (call $base)) (i32.const 1))
        \\   (drop (i32.load (local.get $tmp)))
        \\   (i32.store (call $base) (call $other))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items, [_]bool{ true, true, false, false, false }) |site, expected| {
        const ref = site.local_reference orelse return error.MissingOwner;
        try std.testing.expectEqual(expected, ref.stack_only);
    }
}

test "typed results cannot acquire a caller lifetime through publication or forwarding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 8);",
        \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
        \\ (func $publish (result i32) (local $p i32)
        \\   (local.set $p (global.get $tab)) (global.set $saved (local.get $p)) (local.get $p))
        \\ (func $slot (result i32) (global.get $tab))
        \\ (func $forward (result i32) (local $p i32)
        \\   (local.set $p (call $slot)) (drop (i32.load (local.get $p))) (local.get $p))
        \\ (func (export "run")
        \\   (drop (i32.load (call $publish))) (drop (call $forward))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(site.local_reference == null);
}

test "borrowed storage requires disjoint activation chains for every supplying caller" {
    const cases = [_]struct { nested: bool = false, retain: bool = false }{
        .{}, .{ .nested = true }, .{ .retain = true },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $out (mut i32) (i32.const 0))
            \\ (func $use (param $p i32) (i32.store (local.get $p) (i32.const 0)))
            \\ (func $forward (param $p i32) (call $use (local.get $p)))
            \\ (func $read (drop (i32.load (global.get $tab))))
            \\ (func $first (call $forward (global.get $tab)))
            \\ (func $second (local $p i32)
            \\  (local.set $p (global.get $tab))
            ,
            if (case.nested) "(call $read)" else "",
            if (case.retain) "(global.set $out (local.get $p))" else "",
            \\  (call $forward (local.get $p)))
            \\ (func (export "run") (call $first) (call $second) (call $read)))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(2, c.within_live_extent);
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.retain)), c.scoped_references);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.retain)), c.repeated_writes_by_owner);
        for (r.sites.items) |site| {
            if (site.write) try std.testing.expectEqual(@as(usize, if (case.retain) 0 else 2), site.reference_owners.len);
        }
        try std.testing.expectEqual(@as(u64, @intFromBool(!case.nested and !case.retain)), c.pairs_separated_by_owner);
        try std.testing.expectEqual(c.pairs_separated_by_owner, c.additional_pairs_separate_while_live);
    }
}

test "a borrowed write counts all visits within each owner's invocation" {
    const once = "(call $forward (global.get $tab))";
    for ([_]struct { body: S, separate: bool, twice: bool = false }{
        .{ .body = once, .separate = true },
        .{ .body = "(if (local.get $n) (then " ++ once ++ ") (else " ++ once ++ "))", .separate = true },
        .{ .body = once ++ once, .separate = false },
        .{ .body = once, .separate = false, .twice = true },
        .{ .body = "(if (local.get $n) (then " ++ once ++ "))" ++ once, .separate = false },
        .{ .body = "(loop $again " ++ once ++ " (br_if $again (local.get $n)))", .separate = false },
        .{ .body = "(loop $again (br_if $again (local.get $n)))" ++ once, .separate = true },
        .{ .body = once ++ "(if (local.get $n) (then (call $root (i32.const 0))))", .separate = false },
        .{ .body = "(if (local.get $n) (then (call $root (i32.const 0))) (else " ++ once ++ "))", .separate = true },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $use (param $p i32) (i32.store (local.get $p) (i32.const 0)))
            \\ (func $forward (param $p i32) (call $use (local.get $p))
            ,
            if (case.twice) "(call $use (local.get $p))" else "",
            ") (func (export \"other\") (call $use (global.get $tab)))",
            " (func $root (export \"run\") (param $n i32)",
            case.body,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        errdefer std.debug.print("owner count case {d}\n", .{i});
        try std.testing.expectEqual(1, c.writes);
        try std.testing.expectEqual(1, c.within_live_extent);
        try std.testing.expectEqual(2, r.sites.items[0].reference_owners.len);
        try std.testing.expectEqual(case.separate, r.sites.items[0].once_per_owner);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.separate)), c.repeated_writes_by_owner);
        const borrowed = !case.separate and !case.twice;
        try std.testing.expectEqual(borrowed, r.sites.items[0].once_while_borrowed);
        try std.testing.expectEqual(@as(usize, @intFromBool(borrowed)), c.repeated_writes_by_borrow);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.twice)), c.repeated_writes_separate_while_live);
    }
}

test "the union of live loan paths must exclude a second write" {
    const save = "(local.set $p (global.get $tab))";
    const use = "(call $put (local.get $p))";
    const other = "(call $put (global.get $tab))";
    const again = "(br_if $more (local.get $n))";
    for ([_]struct { body: S, separate: bool = false }{
        .{ .body = save ++ use ++ save ++ use, .separate = true },
        .{ .body = save ++ use ++ use },
        .{ .body = save ++ use ++ other ++ "(drop (local.get $p))" },
        .{ .body = save ++ other ++ use },
        .{ .body = save ++ "(loop $more " ++ use ++ again ++ ")" },
        .{ .body = "(loop $more " ++ save ++ use ++ again ++ ")", .separate = true },
        .{ .body = save ++ use ++ "(if (local.get $n) (then " ++ use ++ "))" },
        .{ .body = save ++ "(if (local.get $n) (then (call $run (i32.const 0))))" ++ use },
        .{ .body = save ++ use ++ "(if (local.get $n) (then (call $run (i32.const 0))))", .separate = true },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $put (param $p i32) (i32.store (local.get $p) (i32.const 7)))
            \\ (func $run (export "run") (param $n i32) (local $p i32)
            ,
            case.body,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        errdefer std.debug.print("live path case {d}\n", .{i});
        try std.testing.expectEqual(1, c.writes);
        try std.testing.expectEqual(1, c.within_live_extent);
        try std.testing.expectEqual(1, c.sites_with_borrow_lifetimes);
        try std.testing.expect(!r.sites.items[0].once_per_owner);
        try std.testing.expectEqual(case.separate, r.sites.items[0].once_while_borrowed);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.separate)), c.repeated_writes_by_borrow);
        try std.testing.expectEqual(c.repeated_writes_by_borrow, c.repeated_writes_separate_while_live);
    }
}

test "repeated uses of one write require separate dynamic reference lifetimes" {
    const layout = "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);";
    for ([_]struct { body: S, stack: usize = 0, activation: usize = 0 }{
        .{
            .body =
            \\ (loop $more
            \\   (i32.store (global.get $tab) (local.get $n))
            \\   (br_if $more (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
            ,
            .stack = 1,
        },
        .{
            .body =
            \\ (local.set $p (global.get $tab))
            \\ (loop $more
            \\   (i32.store (local.get $p) (local.get $n))
            \\   (br_if $more (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
            ,
        },
        .{
            .body =
            \\ (local.set $p (global.get $tab))
            \\ (if (local.get $n) (then (call $run (i32.const 0))))
            \\ (i32.store (local.get $p) (local.get $n))
            ,
        },
        .{
            .body =
            \\ (if (local.get $n) (then (call $run (i32.const 0))))
            \\ (local.set $p (global.get $tab))
            \\ (i32.store (local.get $p) (local.get $n))
            ,
            .activation = 1,
        },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = try std.mem.concat(a, u8, &.{
            "(module (memory 1) (func $run (export \"run\") (param $n i32) (local $p i32)",
            case.body,
            "))",
        });
        const r = try checkedStorage(a, layout, code);
        const c = try r.safetyCounts();
        errdefer std.debug.print("repeated use case {d}\n", .{i});
        try std.testing.expectEqual(1, c.writes);
        try std.testing.expectEqual(1, c.local_references);
        try std.testing.expectEqual(0, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(case.stack, c.repeated_writes_by_stack);
        try std.testing.expectEqual(case.activation, c.repeated_writes_by_activation);
        try std.testing.expectEqual(case.stack + case.activation, c.repeated_writes_separate_while_live);
    }
}

test "a repeated local write requires a dead reference on every returning edge" {
    for ([_]struct { before: S = "", during: S = "", after: S = "", separate: bool = true }{
        .{},
        // Keeping bits in a local is harmless when the next lap overwrites them.
        .{ .after = "(local.set $copy (local.get $p))" },
        .{ .before = "(drop (local.get $copy))", .after = "(local.set $copy (local.get $p))", .separate = false },
        .{ .before = "(drop (local.get $copy))", .after = "(if (local.get $n) (then (local.set $copy (i32.add (local.get $p) (i32.const 4))) (br $more)))", .separate = false },
        // The inner latch cannot repeat the store following that loop.
        .{ .during = "(loop $inner (br_if $inner (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))" },
        .{ .during = "(if (local.get $n) (then (call $run (i32.const 0))))", .separate = false },
        .{ .after = "(if (local.get $n) (then (call $run (i32.const 0))))" },
    }, 0..) |case, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $run (export "run") (param $n i32) (local $p i32) (local $copy i32)
            \\  (loop $more
            ,
            case.before,
            "(local.set $p (global.get $tab))",
            case.during,
            "(i32.store (local.get $p) (local.get $n))",
            case.after,
            "(br_if $more (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", code);
        const c = try r.safetyCounts();
        errdefer std.debug.print("iteration case {d}\n", .{i});
        try std.testing.expectEqual(1, c.writes);
        try std.testing.expectEqual(1, c.local_references);
        try std.testing.expectEqual(0, c.repeated_writes_by_stack);
        try std.testing.expectEqual(0, c.repeated_writes_by_activation);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.separate)), c.repeated_writes_by_iteration);
        try std.testing.expectEqual(c.repeated_writes_by_iteration, c.repeated_writes_separate_while_live);
    }
}

test "typed memargs in separate instructions have disjoint stack lifetimes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$tab", "0", 128, "i32", 8);
        \\wat.access(subject, "$get", "$tab", "i32.load", "0", 4);
        \\wat.access(subject, "$set", "$tab", "i32.store", "0", 4);
    ,
        \\(module (memory 1)
        \\ (func (export "write")
        \\   (call $set (i32.const 0) (call $get (i32.const 0))))
        \\ (func (export "read") (drop (call $get (i32.const 0)))))
    );
    const c = try r.safetyCounts();
    try std.testing.expectEqual(3, c.local_references);
    try std.testing.expectEqual(2, c.distinct_site_pairs_with_write);
    try std.testing.expectEqual(1, c.pairs_separated_by_activation);
    try std.testing.expectEqual(1, c.pairs_separated_by_stack);
    try std.testing.expectEqual(0, c.disjoint_site_pairs);
}

test "a symbolic page guard is scoped to its arm and memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 0 4) (memory $b 0 4)
        \\ (func (export "run") (param i32)
        \\  (if (i32.lt_u (local.get 0) (i32.shl (memory.size $a) (i32.const 16)))
        \\   (then (drop (i32.load8_u $a (local.get 0)))
        \\         (drop (i32.load8_u $b (local.get 0)))))
        \\  (drop (i32.load8_u $a (local.get 0)))))
    , &.{});
    // The strict guard supplies the byte directly, before solver queries.
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[0].independent_query == null);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[1].independent_query != null);
    // The true arm establishes one page. At the join only the
    // conditional floor survives, with zero on the false arm.
    try std.testing.expectEqual(1, r.sites.items[0].known_pages);
    try std.testing.expectEqual(0, r.sites.items[1].known_pages);
    const outside = r.sites.items[2];
    try std.testing.expectEqual(0, outside.known_pages);
    try std.testing.expect(!outside.independent);
    const k = outside.independent_query orelse return error.MissingQuery;
    const formula = r.queries.keys()[k];
    try std.testing.expect(std.mem.indexOf(u8, formula, "(bvugt end (ite (distinct ") != null);
    try std.testing.expect(std.mem.indexOf(u8, formula, "(_ bv65536 64) (_ bv0 64)") != null);
}

test "page counts survive grow-or-skip joins but remain scoped to a memory and edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 0 4) (memory $b 0 4)
        \\ (func $ensure
        \\  (if (i32.eqz (memory.size $a))
        \\   (then (if (i32.eq (memory.grow $a (i32.const 1)) (i32.const -1)) (then unreachable)))))
        \\ (func (export "run")
        \\  (call $ensure)
        \\  (drop (i32.load $a (i32.const 65532)))
        \\  (block $out
        \\   (br_if $out (memory.size $b))
        \\   (drop (i32.load $b (i32.const 0))))
        \\  (if (i32.lt_u (memory.size $a) (i32.const 2)) (then unreachable))
        \\  (drop (i32.load $a (i32.const 131068)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[2].independent);
}

test "copy snapshots overlapping records, preserving the original lifetime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (memory $other 1)
        \\ (func (export "run") (param $base i32) (local $p i32)
        \\  (local.set $p (call $take (i32.const 12)))
        \\  (i32.store (local.get $base) (i32.const 0))
        \\  (i32.store offset=4 (local.get $base) (local.get $p))
        \\  (memory.copy (i32.add (local.get $base) (i32.const 4)) (local.get $base) (i32.const 8))
        \\  (drop (i32.load offset=8 (i32.load offset=8 (local.get $base))))
        \\  (memory.copy $other 0 (i32.const 64) (i32.add (local.get $base) (i32.const 8)) (i32.const 4))
        \\  (drop (i32.load offset=8 (i32.load $other (i32.const 64))))
        \\  (drop (i32.load $other offset=8 (i32.load $other (i32.const 64))))
        \\  (call $reset)
        \\  (drop (i32.load offset=8 (i32.load $other (i32.const 64))))))
    , &.{});
    const s = r.sites.items;
    try std.testing.expectEqual(14, s.len);
    try std.testing.expect(s[5].live_allocation);
    try std.testing.expect(s[9].live_allocation);
    try std.testing.expect(!s[11].live_allocation);
    try std.testing.expect(!s[13].live_allocation);
}

test "counted records preserve checked pitch, origin, neighbours and lifetime" {
    const mod = flexModule ++
        \\ (global $padding i32 (i32.const 30))
        \\ (func $product (param i32 i32) (result i32) (local $n i64)
        \\   (local.set $n (i64.mul (i64.extend_i32_u (local.get 0)) (i64.extend_i32_u (local.get 1))))
        \\   (if (i64.gt_u (local.get $n) (i64.extend_i32_u (i32.const 262144))) (then unreachable))
        \\   (i32.wrap_i64 (local.get $n)))
        \\ (func $work (param $p i32) (param $q i32) (param $dst i32) (param $n i32)
        \\    (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\    (memory.fill (local.get $q) (i32.const 0) (local.get $n))
        \\    (memory.fill (local.get $dst) (i32.const 0) (i32.add (local.get $n) (i32.const 1))))
        \\ (func (export "make") (param $n i32) (param $count i32)
        \\    (local $pitch i32) (local $idx i32) (local $ptr i32) (local $dst i32)
        \\    (if (i32.eqz (local.get $count)) (then unreachable))
        \\    (if (i32.eqz (local.tee $pitch (i32.add (local.get $n) (i32.const 1)))) (then unreachable))
        \\    (call $check (global.get $base)
        \\      (i32.add (global.get $padding) (call $product (local.get $pitch) (local.get $count))))
        \\    (local.set $dst (i32.add (global.get $base) (i32.const 30)))
        \\    (local.set $idx (local.get $count))
        \\    (loop $visit
        \\      (local.set $idx (i32.sub (local.get $idx) (i32.const 1)))
        \\      (local.set $ptr (i32.add (global.get $base) (i32.mul (local.get $n) (local.get $idx))))
        \\      (call $work (local.get $ptr)
        \\        (select (i32.sub (local.get $ptr) (local.get $n)) (local.get $ptr) (local.get $idx))
        \\        (i32.add (local.get $dst) (i32.mul (local.get $pitch) (local.get $idx)))
        \\        (local.get $n))
        \\      (br_if $visit (local.get $idx)))))
    ;
    for ([_]struct { from: S, to: S, expected: u3 = 0 }{
        .{ .from = "(loop $visit", .to = "(loop $visit", .expected = 7 },
        .{ .from = "(if (i32.eqz (local.get $count)) (then unreachable))", .to = "" },
        .{ .from = "(local.set $idx (local.get $count))", .to = "(local.set $idx (local.get $n))" },
        .{ .from = "(br_if $visit (local.get $idx))", .to = "(br_if $visit (local.get $n))" },
        .{ .from = "(local.get $ptr) (local.get $idx))", .to = "(local.get $ptr) (local.get $count))", .expected = 5 },
        .{ .from = "(local.get $pitch) (local.get $idx)", .to = "(local.get $pitch) (local.get $count)", .expected = 3 },
        .{ .from = "(global.get $base) (i32.const 30)", .to = "(global.get $base) (i32.const 31)", .expected = 3 },
        .{ .from = "(call $work (local.get $ptr)", .to = "(call $resize (i32.const 6)) (call $work (local.get $ptr)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, flexLayout, try std.mem.replaceOwned(u8, a, mod, case.from, case.to));
        try std.testing.expectEqual(3, r.sites.items.len);
        var got: u3 = 0;
        for (r.sites.items, 0..) |site, i| if (site.published_slice) |w| {
            if (w.grid_view != null) got |= @as(u3, 1) << @intCast(i);
        };
        try std.testing.expectEqual(case.expected, got);
        if (case.expected == 7) {
            const sites = r.sites.items;
            for (sites) |site| try std.testing.expectEqual(1, site.borrows.len);
            try std.testing.expectEqual(sites[0].borrows[0].root_instruction, sites[1].borrows[0].root_instruction);
            try std.testing.expect(sites[0].borrows[0].root_instruction != sites[2].borrows[0].root_instruction);
        }
    }
    // Saving one input also exposes its clamped predecessor's common
    // base. The independently acquired destination remains local.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const escaped = try checkedStorage(a, flexLayout, try std.mem.replaceOwned(
        u8,
        a,
        mod,
        "(memory.fill (local.get $p)",
        "(global.set $size (local.get $p)) (memory.fill (local.get $p)",
    ));
    for (escaped.sites.items, 0..) |site, i| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(i == 2, site.borrows.len != 0);
    }
}

test "rounded dimensions require the same divisor and a valid stride phase" {
    const module = checkedLoopModule ++
        \\ (func $round (param i32 i32) (result i32)
        \\   (i32.add (i32.div_u (i32.sub (local.get 0) (i32.const 1)) (local.get 1)) (i32.const 1)))
        \\ (func $walk (param $limit i32) (param $n i32) (param $step i32)
        \\   (local $base i32) (local $i i32)
        \\   (local.set $base (call $ptr (global.get $tail)))
        \\   (drop (call $span (local.get $base)
        \\     (i32.mul (call $round (local.get $n) (i32.const 2)) (local.get $step)) (local.get $limit)))
        \\   (loop $loop
        \\     (i32.store (i32.add (local.get $base)
        \\       (i32.shr_u (i32.mul (local.get $step) (local.get $i)) (i32.const 1))) (i32.const 0))
        \\     (br_if $loop (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 2))) (local.get $n)))))
        \\ (func (export "test") (param $x i32) (local $limit i32)
        \\   (global.set $origin (i32.const 128))
        \\   (local.set $limit (call $ptr (i32.add (global.get $tail) (i32.and (local.get $x) (i32.const 4095)))))
        \\   (call $check (local.get $limit) (i32.const 4))
        \\   (call $walk (local.get $limit) (i32.add (i32.const 1) (i32.and (local.get $x) (i32.const 63))) (i32.const 4))))
    ;
    for ([_][2][]const u8{
        .{ "i32.shr_u", "i32.shr_u" },
        .{ "(i32.shr_u (i32.mul (local.get $step) (local.get $i)) (i32.const 1))", "(i32.mul (local.get $step) (i32.div_u (local.get $i) (i32.const 2)))" },
        .{ "(local.get $i) (i32.const 2)", "(local.get $i) (i32.const 1)" },
        .{ "$round (local.get $n) (i32.const 2)", "$round (local.get $n) (i32.const 4)" },
        .{ "(local.get 0) (i32.const 1)", "(local.get 0) (i32.const 2)" },
        .{ "i32.shr_u", "i32.shr_s" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$prefix", "$origin", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$prefix");
        , try std.mem.replaceOwned(u8, a, module, change[0], change[1]));
        errdefer std.debug.print("rounded case {d}\n", .{i});
        try std.testing.expectEqual(i < 2, r.sites.items[0].checked_views.len != 0);
        try std.testing.expectEqual(i < 2, r.sites.items[0].local_reference != null);
    }
    // Publishing the address does not change the checked byte range.
    // It does prevent using this call's lifetime for the reference.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const escaped = try std.mem.replaceOwned(u8, a, module, "(func $round", "(global $saved (mut i32) (i32.const 0)) (func $round");
    const r = try checkedStorage(a,
        \\wat.relative(subject, "$prefix", "$origin", 0, "i32", 16);
        \\wat.flex(subject, "$tail", "$prefix");
    , try std.mem.replaceOwned(u8, a, escaped, "(loop $loop", "(global.set $saved (local.get $base)) (loop $loop"));
    const site = r.sites.items[0];
    try std.testing.expect(site.checked_views.len != 0);
    try std.testing.expect(site.local_reference == null);
    try std.testing.expectEqual(0, site.reference_owners.len);
}

test "indexed bases, singleton addresses and reservations do not grant allocation lifetimes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (memory $other 1)
        \\ (func $indexed (param i32) (result i32)
        \\   (i32.add (i32.shl (local.get 0) (i32.const 4)) (i32.const 187)))
        \\ (func (export "go") (param i32)
        \\   (drop (i32.load (call $indexed (local.get 0))))
        \\   (drop (i32.load offset=3 (i32.const 81)))
        \\   (call $check (local.get 0) (i32.const 19))
        \\   (drop (i32.load offset=2 (local.get 0)))
        \\   (drop (i32.load $other (local.get 0)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqualSlices(u32, &.{187}, sites[0].provenance.static_bases);
    try std.testing.expectEqual(84, sites[1].provenance.fixed_address.?);
    try std.testing.expectEqual(1, sites[2].provenance.reservations.len);
    try std.testing.expectEqual(0, sites[3].provenance.reservations.len);
    for (sites) |site| {
        try std.testing.expectEqual(0, site.provenance.sources.len);
        try std.testing.expect(!site.live_allocation);
    }
}

test "checked initialization before cursor publication is scoped to the reserved bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "append") (param $p i32)
        \\  (if (i32.ne (local.get $p) (global.get $top)) (then unreachable))
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (i32.store offset=4 (local.get $p) (i32.const 0))
        \\  (i32.store offset=5 (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 8)))
        \\  (call $reset)
        \\  (i32.store (local.get $p) (i32.const 0)))
        \\ (func (export "other") (param $p i32)
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (i32.store (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 8))))
        \\ (func (export "changed") (local $p i32)
        \\  (local.set $p (global.get $top))
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (call $reset)
        \\  (i32.store (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 8))))
        \\ (func (export "short") (local $p i32)
        \\  (local.set $p (global.get $top))
        \\  (call $check (local.get $p) (i32.const 8))
        \\  (i32.store (local.get $p) (i32.const 0))
        \\  (global.set $top (i32.add (local.get $p) (i32.const 2)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false, false, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "reserving a nonescaping subrange permits a local loan even when its parent is returned" {
    const Case = struct {
        reserve: S = "(call $check (local.get $child) (i32.const 8))",
        publish: S = "",
        result: S = "(local.get $parent)",
        local: bool = false,
    };
    const cases = [_]Case{
        .{ .local = true },
        .{ .reserve = "" },
        .{ .reserve = "(call $check (local.get $child) (i32.const 7))" },
        .{ .reserve = "(call $check (i32.add (local.get $parent) (i32.const 16)) (i32.const 8))" },
        .{ .reserve = "(if (local.get $flag) (then (call $check (local.get $child) (i32.const 8))))" },
        .{ .publish = "(global.set $out (local.get $child))" },
        .{ .result = "(local.get $child)" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $out (mut i32) (i32.const 0))
            \\ (func (export "run") (param $flag i32) (result i32) (local $parent i32) (local $child i32)
            \\   (local.set $parent (global.get $items))
            \\   (local.set $child (i32.add (local.get $parent) (i32.const 16)))
            ,
            case.reserve,
            "(i32.store offset=4 (local.get $child) (i32.const 1))",
            case.publish,
            case.result,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$items\", \"0\", 256, \"i32\", 16);", module);
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(case.local, site.local_reference != null);
        if (site.local_reference) |ref| {
            try std.testing.expectEqual(.projection, ref.kind);
            try std.testing.expect(ref.root_instruction < ref.instruction_index);
        }
    }
}
