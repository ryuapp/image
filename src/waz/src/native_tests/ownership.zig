const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "parallel projections retain both identities and prove the actual index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$arena", "0", 64, "i8", 128);
        \\wat.view(subject, "$src", "$arena", 0, "i8", 16);
        \\wat.view(subject, "$same", "$arena", 0, "i8", 16);
        \\wat.view(subject, "$dst", "$arena", 32, "i32", 4, 2);
        \\wat.project(subject, "$at", "$dst", "i32.load", "0", 4, "$src");
    ;
    const r = try checkedStorage(a, layout,
        \\(module (memory 1)
        \\ (func (export "run") (param i32)
        \\  (drop (call $at (global.get $src)))
        \\  (drop (call $at (i32.add (global.get $src) (i32.const 8))))
        \\  (drop (call $at (global.get $same)))
        \\  (drop (call $at (i32.const 64)))
        \\  (drop (call $at (select (global.get $same) (global.get $src) (local.get 0))))
        \\  (drop (call $at (i32.add (global.get $src) (i32.const 1))))
        \\  (drop (call $at (i32.add (global.get $src) (i32.const 16))))))
    );
    try std.testing.expectEqual(7, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(36, site.offset);
        try std.testing.expectEqual(i < 2, site.live_allocation);
        if (i < 2) try std.testing.expectEqualStrings("$dst", r.static_objects[site.static_extent.?].name);
        try std.testing.expectEqual(i < 2, site.local_reference != null);
        if (site.local_reference) |ref| try std.testing.expectEqual(.local, ref.kind);
    }
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, layout ++
        \\wat.array(subject, "$foreign", "0", 256, "i8", 16);
        \\wat.project(subject, "$bad", "$foreign", "i32.load", "0", 0, "$src");
    , "(module (memory 1) (func (export \"run\") (drop (call $bad (global.get $src)))))"));
}

test "linker rejects overlapping owners and invalid Waz storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "wat.array(subject, \"$buf\", \"0\", 64, \"i8\", 32);";
    const module = "(module (memory 1 1))";
    try std.testing.expectError(error.OverlappingStaticSlots, checkedStorage(a, root ++ "wat.array(subject,\"$x\",\"0\",68,\"i32\",1);", module));
    for ([_]S{ "0,\"i8\",0", "0,\"i32\",1,0", "2,\"i32\",3", "65532,\"i32\",2", "0,\"f64\",1073741824", "0,\"f64\",1,1073741824", "0,\"i32\",1025,16" }) |shape| {
        const decl = try std.mem.concat(a, u8, &.{ "wat.array(subject,\"$x\",\"0\",", shape, ");" });
        try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, decl, module));
    }
    inline for (.{ "24,\"i64\",2", "4,\"i64\",1", "4294967280,\"v128\",2" }) |shape| {
        try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, root ++ "wat.view(subject,\"$v\",\"$buf\"," ++ shape ++ ");", module));
    }
    try std.testing.expectError(error.UnknownField, checkedStorage(a, "wat.view(subject,\"$v\",\"$v\",0,\"i32\",1);", module));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, root ++ "wat.view(subject,\"$v\",\"$buf\",0,\"i32\",1);wat.view(subject,\"$n\",\"$v\",4,\"i32\",1);", module));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, "wat.view(subject,\"$v\",\"$g\",0,\"i32\",1);", "(module (memory 1)(global $g i32 (i32.const 64)))"));
}

test "nested views check immediate extents and keep the physical owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bank =
        \\wat.array(subject, "$bank", "$m", 64, "i8", 192);
        \\wat.view(subject, "$part", "$bank", 12, "i8", 48);
        \\wat.view(subject, "$words", "$part", 4, "i64", 4);
    ;
    const empty = "(module (memory 1) (memory $m 1))";
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, bank ++ "wat.view(subject,\"$past\",\"$words\",28,\"i32\",2);", empty));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, bank ++ "wat.view(subject,\"$misaligned\",\"$part\",8,\"i64\",2);", empty));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, bank ++ "wat.view(subject,\"$rec\",\"$words\",0,\"i32\",4,2);wat.view(subject,\"$v\",\"$rec\",0,\"i32\",1);", empty));
    const r = try checkedStorage(a, bank ++
        \\wat.view(subject, "$tail", "$words", 16, "i32", 4);
        \\wat.access(subject, "$read", "$tail", "i32.load", "$m", 12);
    ,
        \\(module (memory 1) (memory $m 1)
        \\ (func (export "run")
        \\  (drop (call $read (i32.const 0)))
        \\  (drop (i32.load $m offset=13 (global.get $tail)))
        \\  (memory.copy $m $m (global.get $tail) (i32.add (global.get $part) (i32.const 20)) (i32.const 8))
        \\  (memory.copy $m $m (global.get $tail) (global.get $words) (i32.const 8))))
    );
    for (r.static_objects[1..], [_]u32{ 76, 80, 96 }) |v, base| {
        try std.testing.expectEqual(base, v.base);
        try std.testing.expectEqual(0, v.backing.?);
        try std.testing.expectEqual(1, v.memory);
    }
    try std.testing.expectEqual(6, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expectEqual(1, (try r.safetyCounts()).disjoint_copies);
}

test "a trailing window reads its prefix without granting writes or escaping its immediate owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const owner =
        \\wat.array(subject, "$buf", "$m", 64, "i8", 96);
        \\wat.view(subject, "$span", "$buf", 16, "i8", 48);
    ;
    const layout = owner ++
        \\wat.window(subject, "$tail", "$span", 16, "i8", 32);
        \\wat.view(subject, "$part", "$tail", 0, "i8", 16);
    ;
    const r = try checkedStorage(a, layout,
        \\(module (memory 1) (memory $m 1)
        \\ (func $read (param i32) (result i32) (i32.load $m (local.get 0)))
        \\ (func (export "run")
        \\  (drop (call $read (i32.sub (global.get $tail) (i32.const 2))))
        \\  (i32.store $m (i32.sub (global.get $tail) (i32.const 2)) (i32.const 1))
        \\  (drop (i32.load $m (i32.sub (global.get $tail) (i32.const 17))))
        \\  (drop (i32.load $m (i32.sub (global.get $part) (i32.const 1))))
        \\  (drop (i32.load (i32.sub (global.get $tail) (i32.const 4))))
        \\  (memory.copy $m $m (global.get $tail) (i32.sub (global.get $tail) (i32.const 16)) (i32.const 12))))
    );
    try std.testing.expectEqual(7, r.sites.items.len);
    var reads: usize = 0;
    var writes: usize = 0;
    for (r.sites.items) |site| {
        if (!site.live_allocation) continue;
        if (site.write) {
            try std.testing.expectEqualStrings("$tail", r.static_objects[site.static_extent.?].name);
            writes += 1;
        } else {
            try std.testing.expectEqualStrings("$span", r.static_objects[site.static_extent.?].name);
            try std.testing.expectEqualStrings("$tail", r.static_objects[site.read_window_origin.?].name);
            try std.testing.expect(site.local_reference != null or site.borrows.len != 0);
            reads += 1;
        }
    }
    try std.testing.expectEqual(2, reads);
    try std.testing.expectEqual(1, writes);
    const empty = "(module (memory 1) (memory $m 1))";
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, owner ++ "wat.window(subject,\"$bad\",\"$span\",16,\"i8\",31);", empty));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, owner ++ "wat.window(subject,\"$bad\",\"$span\",16,\"i8\",33);", empty));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, owner ++ "wat.window(subject,\"$bad\",\"$span\",16,\"i8\",4,8);", empty));
}

test "address intervals follow suspended private slots and exclude only real gaps" {
    for ([_][]const u8{
        "",
        "(func (export \"override\") (param i32) (global.set $state (local.get 0)))",
        "(func (export \"inside\") (global.set $state (i32.const 4088)))",
    }, 0..) |extra, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $state (mut i32) (i32.const 0))
            \\ (func $address (param i32) (result i32)
            \\   (i32.add (local.get 0) (i32.const 8)))
            \\ (func (export "publish") (param i32 i32)
            \\   (global.set $state (i32.add (i32.and (local.get 0) (i32.const 31))
            \\     (select (i32.const 1024) (i32.const 8192) (local.get 1)))))
            \\ (func (export "resume") (local $p i32)
            \\   (if (i32.eqz (local.tee $p (global.get $state))) (then return))
            \\   (drop (i32.load (call $address (local.get $p))))
            \\   (i32.store (i32.const 4096) (i32.const 1)))
            ,
            extra,
            ")",
        });
        const r = try checkedModule(a, body, &.{});
        const sites = r.sites.items;
        try std.testing.expectEqual(2, sites.len);
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(@as(u64, 1), counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(@as(u64, @intFromBool(i == 0)), counts.disjoint_site_pairs);
        if (i == 0) {
            try std.testing.expectEqual(@as(u64, 1), counts.pairs_separated_by_interval);
            try std.testing.expectEqual(2, sites[0].address_ranges.len);
            try std.testing.expectEqual(1032, sites[0].address_ranges[0].low);
            try std.testing.expectEqual(8231, sites[0].address_ranges[1].high);
            try std.testing.expect(!sites[0].live_allocation);
        }
    }
}

test "non-nested activations separate references before examining stack lifetimes" {
    const cases = [_]struct { call: []const u8, separate: bool = false }{
        .{ .call = "", .separate = true },
        .{ .call = "(call $read)" },
        .{ .call = "(call $middle)" },
        .{ .call = "(call $cycle (i32.const 1))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $read (drop (i32.load (global.get $tab))))
            \\ (func $middle (call $read))
            \\ (func $cycle (param $again i32)
            \\   (if (local.get $again) (then (call $cycle (i32.const 0))) (else (call $middle))))
            \\ (func $write (i32.store (global.get $tab) (i32.const 1))
            ,
            case.call,
            \\ )
            \\ (func (export "run") (call $write) (call $read) (call $cycle (i32.const 1))))
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(2, c.local_references);
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_activation);
        try std.testing.expectEqual(@as(u64, @intFromBool(!case.separate)), c.pairs_separated_by_stack);
        try std.testing.expectEqual(1, c.additional_pairs_separate_while_live);
    }
}

test "a local reference can span only calls reachable after its producer" {
    const cases = [_]struct { body: S, separate: bool }{
        .{ .body = "(call $relay) (local.set $p (global.get $tab)) (call $other)", .separate = true },
        .{ .body = "(local.set $p (global.get $tab)) (call $relay)", .separate = false },
        // Re-entering the loop overwrites p before any use, so the
        // previous iteration's reference does not survive to the call.
        .{ .body = "(loop $again (call $relay) (local.set $p (global.get $tab)) (br_if $again (local.get 0)))", .separate = true },
        .{ .body = "(local.set $p (global.get $tab)) (loop $again (call $relay) (br_if $again (local.get 0)))", .separate = false },
        .{ .body = "(if (local.get 0) (then (call $relay) (return))) (local.set $p (global.get $tab))", .separate = true },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases) |case| {
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $read (drop (i32.load (global.get $tab))))
            \\ (func $relay (call $read))
            \\ (func $other)
            \\ (func (export "run") (param i32) (local $p i32)
            ,
            case.body,
            " (i32.store (local.get $p) (i32.const 0))))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_suspension);
        try std.testing.expectEqual(c.pairs_separated_by_suspension, c.additional_pairs_separate_while_live);
    }
}

test "a stack expression in the caller cannot suspend across a borrowed access" {
    for ([_]bool{ false, true }) |hold| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $put (param $p i32) (i32.store (local.get $p) (i32.const 9)))
            \\ (func $owner (call $put (global.get $tab)))
            \\ (func (export "run") (local $q i32)
            ,
            if (hold)
                "(local.set $q (global.get $tab)) (call $owner) (drop (i32.load (local.get $q)))"
            else
                "(call $owner) (drop (i32.load (global.get $tab)))",
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 256, \"i32\", 2);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(1, c.scoped_references);
        try std.testing.expectEqual(1, c.local_references);
        try std.testing.expectEqual(@as(u64, @intFromBool(!hold)), c.pairs_separated_by_owner);
        try std.testing.expectEqual(c.pairs_separated_by_owner, c.additional_pairs_separate_while_live);
    }
}

test "loop projections constrain only the edge on which the operand was tested" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (param $x i32)
        \\   (loop $again
        \\     (if (i32.lt_u (local.get $x) (i32.const 64)) (then
        \\       (drop (i32.load8_u (local.get $x)))
        \\       (local.set $x (i32.add (local.get $x) (i32.const 1))))
        \\      (else (local.set $x (i32.const 128))))
        \\     (drop (i32.load8_u (local.get $x)))
        \\     (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    , &.{});
    try std.testing.expectEqual(63, r.sites.items[0].address_max);
    try std.testing.expectEqual(128, r.sites.items[1].address_max);
}

test "projection cannot cancel a potentially wrapping prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $use (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "run") (param i32 i32) (local i32)
        \\   (local.set 2 (call $take (i32.add (local.get 0) (local.get 1))))
        \\   (call $use (i32.add (local.get 2) (local.get 0)) (local.get 1))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "relative projections retain the invocation that supplies the displacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$left", "$base", 16, "i32", 2);
        \\wat.relative(subject, "$right", "$base", 64, "i32", 16);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $element (param $offset i32) (param $index i32) (result i32)
        \\   (call $ptr (i32.add (local.get $offset) (i32.shl (local.get $index) (i32.const 2)))))
        \\ (func $load (param i32) (drop (i32.load (local.get 0))))
        \\ (func (export "run") (param i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (call $ptr (i32.const 128)))
        \\   (call $parent (local.get 0)))
        \\ (func $parent (param i32)
        \\   (call $load (call $element (global.get $left) (i32.and (local.get 0) (i32.const 1))))
        \\   (call $load (call $element (global.get $right) (i32.const 15)))
        \\   (drop (i32.load (call $element (global.get $left) (i32.const 2))))
        \\   (drop (i32.load (call $element (global.get $left) (local.get 0))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    var matched: usize = 0;
    for (r.sites.items) |site| {
        if (site.live_allocation) {
            try std.testing.expectEqualStrings("$load", site.function);
            try std.testing.expectEqual(2, site.relative_extents.len);
            matched += 1;
        } else try std.testing.expectEqual(0, site.relative_extents.len);
    }
    try std.testing.expectEqual(1, matched);
}

test "carry only effects between a relative projection and its consumption" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$data", "$base", 16, "i32", 4);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param i32) (drop (i32.load (local.get 0))))
        \\ (func $other (param i32) (drop (i32.load (local.get 0))))
        \\ (func (export "run") (param i32) (local $p i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (call $ptr (i32.const 32)))
        \\   (local.set $p (call $ptr (global.get $data)))
        \\   (if (local.get 0) (then (call $read (local.get $p))))
        \\   (global.set $base (i32.const 256))
        \\   (call $reserve (call $ptr (i32.const 32)))
        \\   (call $other (local.get $p))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expectEqual(std.mem.eql(u8, "$read", site.function), site.live_allocation);
}

test "tagged returns constrain only sibling projections from the same invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "$m", 128, "i8", 8);
        \\wat.array(subject, "$b", "$n", 128, "i8", 8);
    ,
        \\(module (memory $m 1) (memory $n 1)
        \\ (func $choose (param i32) (result i32 i32)
        \\   (if (local.get 0) (then (return (i32.const 7) (global.get $a))))
        \\   (i32.const 8) (global.get $b))
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $q i32) (local $tag i32)
        \\   (call $choose (local.get 0)) (local.set $p) (local.set $tag)
        \\   (call $choose (local.get 1)) (local.set $q) drop
        \\   (if (i32.eq (local.get $tag) (i32.const 7)) (then
        \\     (drop (i32.load $m (local.get $p)))
        \\     (drop (i32.load $m (local.get $q)))
        \\     (drop (i32.load $n (local.get $p)))))
        \\   (if (i32.ne (i32.const 8) (local.get $tag)) (then (return)))
        \\   (drop (i32.load $n (local.get $p)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, [_]bool{ true, false, false, true }) |site, live| try std.testing.expectEqual(live, site.live_allocation);
}

test "borrowed projections follow every result lane that carries the address" {
    const cases = [_]struct {
        first: S,
        use: S,
        receive: S = "(call $make) (local.set $p) (local.set $x) (drop (i32.load (local.get $p)))",
        loans: usize = 0,
        discarded: bool = false,
    }{
        .{ .first = "(i32.const 5)", .use = "(global.set $saved (local.get $x))", .loans = 1 },
        .{ .first = "(i32.const 5)", .use = "(global.set $saved (local.get $p))", .loans = 0 },
        .{ .first = "(local.get $p)", .use = "(global.set $saved (local.get $x))", .loans = 0 },
        .{ .first = "(local.get $p)", .use = "(drop (i32.load (local.get $x)))", .loans = 2 },
        // Both invocations remain live through their own drop.
        .{ .first = "(i32.const 5)", .receive = "(call $make) drop drop ", .use = "(call $make) drop drop", .loans = 2, .discarded = true },
        .{ .first = "(i32.const 5)", .receive = "(call $make) drop drop ", .use = "(call $make) drop (global.set $saved)", .loans = 2, .discarded = true },
        .{ .first = "(i32.const 5)", .receive = "(call $make) drop drop ", .use = "(call $make) (global.set $saved) drop" },
        .{ .first = "(local.get $p)", .receive = "(call $make) drop drop ", .use = "(call $make) drop (global.set $saved)" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $make (result i32 i32) (local $p i32)
            \\   (local.set $p (i32.add (global.get $base) (global.get $item)))
            \\   (drop (i32.load (local.get $p)))
            ,
            case.first,
            \\   (local.get $p))
            \\ (func (export "run") (local $x i32) (local $p i32)
            \\   (global.set $base (i32.const 64))
            \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
            ,
            case.receive,
            case.use,
            "))",
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$item", "$base", 12, "i32", 1);
        , wat);
        const site = r.sites.items[0];
        try std.testing.expectEqual(1, site.relative_extents.len);
        try std.testing.expect(site.local_reference == null);
        try std.testing.expectEqual(@intFromBool(case.loans != 0), site.reference_owners.len);
        try std.testing.expectEqual(case.loans, site.borrows.len);
        if (case.loans == 1) try std.testing.expectEqual(1, site.borrows[0].root_result);
        if (case.discarded) {
            try std.testing.expect(site.borrows[0].root_instruction != site.borrows[1].root_instruction);
            for (site.borrows) |loan| {
                try std.testing.expectEqual(1, loan.root_result);
                try std.testing.expectEqual(loan.root_instruction + 2, loan.lifetime.ranges[0].end);
                try std.testing.expectEqual(1, loan.lifetime.calls.len);
            }
        } else if (case.loans == 2) try std.testing.expect(site.borrows[0].root_result != site.borrows[1].root_result);
    }
}

test "returned projections are bounded by every private receiver" {
    const cases = [_]struct { use: S, private: bool, traced: bool = false }{
        .{ .use = "(drop (i32.load (call $relay)))", .private = true, .traced = true },
        .{ .use = "(drop (call $relay))", .private = true },
        .{ .use = "(global.set $saved (call $relay))", .private = false },
        .{ .use = "(global.set $saved (call $make))", .private = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $make (result i32) (i32.add (global.get $base) (global.get $item)))
            \\ (func $relay (result i32) (call $make))
            \\ (func $read (drop (i32.load (call $relay))))
            \\ (func $other
            ,
            case.use,
            \\ )
            \\ (func (export "run")
            \\   (global.set $base (i32.const 64))
            \\   (call $reserve (i32.add (global.get $base) (i32.const 16)))
            \\   (call $read) (call $other)))
        });
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$item", "$base", 12, "i32", 1);
        , wat);
        try std.testing.expectEqual(@as(usize, if (case.traced) 2 else 1), r.sites.items.len);
        for (r.sites.items) |site| {
            try std.testing.expectEqual(1, site.relative_extents.len);
            try std.testing.expect(site.local_reference == null);
            try std.testing.expectEqual(@as(usize, if (case.private) 2 else 0), site.reference_owners.len);
            try std.testing.expectEqual(@as(usize, if (case.traced) 2 else 0), site.borrows.len);
            for (site.borrows) |loan| {
                try std.testing.expectEqual(1, loan.lifetime.calls.len);
                try std.testing.expectEqual(loan.root_instruction, loan.lifetime.ranges[0].start);
                try std.testing.expect(loan.lifetime.ranges[0].end > loan.root_instruction + 1);
            }
        }
    }
}

test "frame cursors charge complete travel before and after projection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$data", "$base", 16, "i32", 4);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $walk (param $off i32) (local $p i32) (local $i i32)
        \\   (local.set $p (call $ptr (local.get $off)))
        \\   (loop $again
        \\      (drop (i32.load (local.get $p)))
        \\      (drop (i32.load offset=1 (local.get $p)))
        \\      (drop (i32.load (call $ptr (local.get $off))))
        \\      (drop (i32.load offset=1 (call $ptr (local.get $off))))
        \\      (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\      (local.set $off (i32.add (local.get $off) (i32.const 4)))
        \\      (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4)))))
        \\ (func (export "run")
        \\   (global.set $base (i32.const 192))
        \\   (call $reserve (call $ptr (i32.const 32)))
        \\   (call $walk (global.get $data))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(1 - i % 2, site.relative_extents.len);
}

test "nullable partition projections require a nonzero arm and both extent choices" {
    const header =
        \\wat.array(subject, "$field", "0", 320, "i8", 1);
        \\wat.global(subject, "$next").setInitializer(wat.global(subject, "$field"));
    ;
    const body = checkedAllocatorModule ++
        \\ (global $next (mut i32) (i32.const 0))
        \\ (func (export "setup") (param $n i32) (local $edge i32)
        \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 255)) (i32.const 1)))
        \\   (local.set $edge (i32.add (global.get $field) (local.get $n)))
        \\   (call $check (i32.add (local.get $edge) (local.get $n)) (i32.const 16))
        \\   (global.set $next (local.get $edge)))
        \\ (func $write (param $p i32) (param $len i32) (param $pick i32) (local $count i32)
        \\   (if (i32.eqz (local.get $p)) (then return))
        \\   (local.set $count (i32.const 0))
        \\   (if (local.get $pick) (then (local.set $count (local.get $len))))
        \\   (memory.fill (local.get $p) (i32.const 1) (local.get $count)))
        \\ (func (export "use") (param $n i32) (param $flag i32) (param $pick i32)
        \\   (if (i32.ge_u (local.get $n) (i32.sub (global.get $next) (global.get $field))) (then unreachable))
        \\   (call $write (select (i32.add (global.get $next) (i32.const 1)) (i32.const 0) (local.get $flag))
        \\     (local.get $n) (local.get $pick))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "(local.get $p)", .to = "(local.get $p)", .valid = true },
        .{ .from = "(then return)", .to = "(then nop)" },
        .{ .from = "(call $write (select", .to = "(call $check (global.get $next) (i32.const 8)) (call $write (select" },
        .{ .from = "(local.set $count (i32.const 0))", .to = "(local.set $count (i32.const 512))" },
        .{ .from = "(global.set $next (local.get $edge))", .to = "(global.set $next (local.get $n))" },
        .{ .from = "(global $next (mut", .to = "(global $next (export \"edge\") (mut" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a, header, try std.mem.replaceOwned(u8, a, body, case.from, case.to));
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].live_allocation);
    }
}

test "frame transfer owners require a nonescaping address even after forwarding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $forward (param i32) (result i32) (local.get 0))
        \\ (func (export "run") (local $p i32)
        \\   (call $resize (i32.const 40))
        \\   (memory.fill (global.get $base) (i32.const 0) (i32.const 8))
        \\   (local.set $p (global.get $base))
        \\   (memory.fill (call $forward (local.get $p)) (i32.const 0) (i32.const 8))
        \\   (global.set $size (local.get $p))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expect(site.flex_extents.len != 0);
        try std.testing.expectEqual(i == 0, site.local_reference != null);
    }
}

test "last use separates local borrows only after every copy dies" {
    const cases = [_]struct { body: S, separate: bool }{
        .{ .body = "(i32.store (local.get $p) (i32.const 0)) (drop (i32.load (global.get $tab)))", .separate = true },
        .{ .body = "(local.set $q (i32.add (local.get $p) (i32.const 0))) (drop (i32.load (global.get $tab))) (i32.store (local.get $q) (i32.const 0))", .separate = false },
        .{ .body = "(i32.store (local.get $p) (i32.const 0)) (drop (i32.load (global.get $tab))) (drop (local.get $p))", .separate = false },
        .{ .body = "(loop $again (i32.store (local.get $p) (i32.const 0)) (drop (i32.load (global.get $tab))) (br_if $again (local.get 0)))", .separate = false },
        .{ .body = "(i32.store (local.get $p) (i32.const 0)) (if (local.get 0) (then (drop (i32.load (global.get $tab)))))", .separate = true },
        .{ .body = "(if (local.get 0) (then (call $run (i32.const 0)))) (i32.store (local.get $p) (i32.const 0)) (drop (i32.load (global.get $tab)))", .separate = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $run (export "run") (param i32) (local $p i32) (local $q i32)
            \\   (local.set $p (global.get $tab))
            ,
            case.body,
            "))",
        });
        const r = try checkedStorage(a, "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);", wat);
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs);
        try std.testing.expectEqual(@as(u64, @intFromBool(case.separate)), c.pairs_separated_by_last_use);
        try std.testing.expectEqual(c.pairs_separated_by_last_use, c.additional_pairs_separate_while_live);
    }
}

test "concurrent projections require an unchanged base from projection to use" {
    inline for (.{ "", "(global.set $base (i32.const 8))" }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$lhs", "$base", 0, "i32", 2);
            \\wat.relative(subject, "$rhs", "$base", 8, "i32", 2);
        , checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func (export "go") (param i32) (local $p i32)
            \\   (global.set $base (i32.and (local.get 0) (i32.const 255)))
            \\   (call $check (global.get $base) (i32.const 16))
            \\   (local.set $p (i32.add (global.get $base) (global.get $lhs)))
        ++ change ++
            \\   (i32.store (local.get $p) (i32.const 0))
            \\   (drop (i32.load (i32.add (global.get $base) (global.get $rhs))))))
        );
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(1, counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, counts.disjoint_site_pairs);
        try std.testing.expectEqual(i == 0, r.sites.items[0].projection_anchor != null);
        try std.testing.expectEqual(@as(u64, @intFromBool(i == 0)), counts.pairs_separated_by_projection_while_live);
    }
}

test "affine tuple projections are independent and require agreement on every exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $pair (param i32 i32) (result i32 i32 i32)
        \\  (if (local.get 1)
        \\   (then (return (local.get 0) (i32.add (local.get 0) (i32.const 16)) (local.get 1))))
        \\  (local.get 0) (i32.add (local.get 0) (i32.const 16)) (local.get 0))
        \\ (func (export "run") (param i32 i32) (local $p i32) (local $q i32) (local $r i32)
        \\   (call $pair (local.get 0) (local.get 1))
        \\   (local.set $r) (local.set $q) (local.set $p)
        \\   (memory.copy (local.get $p) (local.get $q) (i32.const 12))
        \\   (memory.copy (local.get $p) (local.get $r) (i32.const 12))))
    , &.{});
    try std.testing.expect(r.sites.items[0].copy_separation == .affine);
    try std.testing.expect(r.sites.items[2].copy_separation == .unknown);
}

test "affine projection never truncates an interval spanning the wrap point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1)
        \\  (func (export "run") (param i32 i32)
        \\    (drop (i32.load8_u (i32.sub
        \\      (i32.add (local.get 0) (i32.and (local.get 1) (i32.const 255)))
        \\      (local.get 0))))
        \\    (drop (i32.load8_u (i32.sub
        \\      (i32.add (local.get 0) (i32.and (local.get 1) (i32.const 255)))
        \\      (i32.add (local.get 0) (i32.const 1)))))))
    , &.{});
    try std.testing.expectEqual(255, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "signed float projection preserves only compatible conversions and conditional ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (memory $full 65536)
        \\ (func $check (param $p i32) (param $n i32) (param $flag i32) (result f64)
        \\  (if (local.get $flag) (then (return (f64.const 0.75))))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (f64.promote_f32 (f32.const -2.5)))
        \\ (func $constants (export "constants")
        \\  (drop (i32.load8_u $full (i32.trunc_sat_f64_s (f64.const 123.75))))
        \\  (drop (i32.load8_u $full (i32.trunc_sat_f32_s (f32.const -1.25))))
        \\  (drop (i32.load8_u $full (i32.trunc_sat_f64_s (f64.const 1e30))))
        \\  (drop (i32.load8_u $full (i32.trunc_sat_f64_s (f64.const -1e30))))
        \\ )
        \\ (func $run (export "run") (param $p i32) (param $n i32) (param $flag i32)
        \\  (if (i32.trunc_sat_f64_s (call $check (local.get $p) (local.get $n) (local.get $flag)))
        \\   (then (memory.fill (local.get $p) (i32.const 0) (local.get $n))))))
    , &.{});
    var i: usize = 0;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$constants")) {
            const expected = [_]u32{ 123, 4294967295, 2147483647, 2147483648 };
            try std.testing.expectEqual(expected[i], site.address_max);
            i += 1;
        } else if (std.mem.eql(u8, site.function, "$run")) {
            try std.testing.expect(site.status == .dominated and !site.independent);
        } else try std.testing.expect(site.status == .unproven);
    }
    try std.testing.expectEqual(4, i);
    try std.testing.expectEqual(6, r.sites.items.len);
}

test "a pending extent retains its lending activation without certifying storage" {
    for ([_]S{ "", "(global.set $saved (local.get $q))" }, 0..) |save, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $put (param i32) (i32.store (local.get 0) (i32.const 3)))
            \\ (func (export "write") (param $n i32) (local $q i32)
            \\   (local.set $q (i32.add (global.get $base) (i32.and (local.get $n) (i32.const 255))))
            ,
            save,
            \\   (call $put (local.get $q)))
            \\ (func (export "other") (i32.store (global.get $base) (i32.const 1))))
            ,
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$header", "0", 96, "i8", 8);
            \\wat.global(subject, "$base").setInitializer(wat.global(subject, "$header"));
        , body);
        try std.testing.expectEqual(2, r.sites.items.len);
        const site = for (r.sites.items) |it| {
            if (std.mem.eql(u8, it.function, "$put")) break it;
        } else return error.MissingStore;
        try std.testing.expect(!site.live_allocation and site.static_extent == null);
        try std.testing.expectEqual(i == 0, site.reference_owners.len != 0);
        try std.testing.expectEqual(i == 0, site.borrows.len != 0);
        const counts = try r.safetyCounts();
        try std.testing.expectEqual(1, counts.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, counts.disjoint_site_pairs);
        try std.testing.expectEqual(0, counts.additional_pairs_separate_while_live);
    }
}

test "a returned interior pointer stays borrowed in every receiver even before solving its extent" {
    for ([_]S{ "(drop (call $lend (local.get 0)))", "(global.set $saved (call $lend (local.get 0)))" }, 0..) |use, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (global $base (mut i32) (i32.const 0))
            \\ (global $saved (mut i32) (i32.const 0))
            \\ (func $put (param i32) (i32.store (local.get 0) (i32.const 3)))
            \\ (func $lend (param $n i32) (result i32) (local $q i32)
            \\   (local.set $q (i32.add (global.get $base) (i32.and (local.get $n) (i32.const 255))))
            \\   (call $put (local.get $q))
            \\   (local.get $q))
            \\ (func (export "first") (param i32) (drop (call $lend (local.get 0))))
            \\ (func (export "second") (param i32)
            ,
            use,
            "))",
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$header", "0", 96, "i8", 8);
            \\wat.global(subject, "$base").setInitializer(wat.global(subject, "$header"));
        , body);
        const site = r.sites.items[0];
        try std.testing.expect(!site.live_allocation and site.local_reference == null);
        try std.testing.expectEqual(@as(usize, if (i == 0) 2 else 0), site.reference_owners.len);
        try std.testing.expectEqual(site.reference_owners.len, site.borrows.len);
    }
}
