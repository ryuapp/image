const std = @import("std");
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const savedMarkModule = @import("fixtures.zig").savedMarkModule;

test "snapshots retain the publisher across helpers but not through a rewind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $publish (param i32) (global.set $ptr (local.get 0)))
        \\ (func $read (result i32) (i32.load (global.get $ptr)))
        \\ (func $run (export "run") (param $n i32) (local $v i32)
        \\   (call $publish (call $take (i32.const 8)))
        \\   (local.set $v (call $read))
        \\   (drop (i32.load offset=4 (global.get $ptr)))
        \\   (drop (i32.load offset=5 (global.get $ptr)))
        \\   (if (local.get $n) (then (call $reset)))
        \\   (drop (i32.load (global.get $ptr))))
        \\ (func (export "external") (result i32) (i32.load (global.get $ptr))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    var births: usize = 0;
    for (r.sites.items) |site| {
        const fresh = std.mem.eql(u8, site.function, "$read") or site.offset == 4;
        try std.testing.expectEqual(fresh, site.birth != null);
        births += @intFromBool(fresh);
    }
    try std.testing.expectEqual(2, births);
}

test "coexisting views of distinct reservations survive a checked rewind but not a reset" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = checkedAllocatorModule ++
        \\ (global $sizeA (mut i32) (i32.const 0))
        \\ (global $sizeB (mut i32) (i32.const 0))
        \\ (global $a (mut i32) (i32.const 0))
        \\ (global $b (mut i32) (i32.const 0))
        \\ (global $floor (mut i32) (i32.const 0))
        \\ (func $open (export "open") (param $n i32) (param $m i32)
        \\   (global.set $sizeA (i32.const 0))
        \\   (global.set $sizeB (i32.const 0))
        \\   (global.set $top (i32.const 0))
        \\   (drop (call $take (i32.const 24)))
        \\   (global.set $a (call $take (local.get $n)))
        \\   (drop (call $take (i32.const 8)))
        \\   (global.set $b (call $take (local.get $m)))
        \\   (global.set $floor (global.get $top))
        \\   (global.set $sizeA (local.get $n))
        \\   (global.set $sizeB (local.get $m)))
        \\ (func $restore (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (if (i32.lt_u (local.get 0) (global.get $floor)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $entryA (param $i i32) (result i32)
        \\   (if (i32.ge_u (local.get $i) (i32.shr_u (global.get $sizeA) (i32.const 3))) (then unreachable))
        \\   (i32.add (global.get $a) (i32.shl (local.get $i) (i32.const 3))))
        \\ (func $entryB (param $i i32) (result i32)
        \\   (if (i32.ge_u (local.get $i) (i32.shr_u (global.get $sizeB) (i32.const 3))) (then unreachable))
        \\   (i32.add (global.get $b) (i32.shl (local.get $i) (i32.const 3))))
        \\ (func (export "use") (param $i i32) (param $j i32) (param $mark i32)
        \\   (call $restore (local.get $mark))
        \\   (memory.copy (call $entryA (local.get $i)) (call $entryB (local.get $j)) (i32.const 4))))
    ;
    const r = try checkedModule(a, source, &.{});
    const c = try r.safetyCounts();
    try std.testing.expectEqual(1, c.restores_preserving_pins);
    try std.testing.expectEqual(0, c.fresh_restores);
    try std.testing.expectEqual(0, c.disjoint_site_pairs);
    try std.testing.expectEqual(1, c.additional_pairs_separate_while_live);
    try std.testing.expectEqual(1, c.disjoint_copies);
    try std.testing.expectEqual(24, r.sites.items[0].address_min);
    try std.testing.expectEqual(32, r.sites.items[1].address_min);
    try std.testing.expectEqual(.pinned, r.sites.items[0].copy_separation.?);
    for (r.cursor_events.items) |ev| if (ev.nonincreasing) {
        try std.testing.expectEqual(2, ev.protected_sources.len);
    };
    inline for (.{
        .{ "call $entryB", "call $entryA" },
        .{ "(global.get $floor)", "(i32.const 0)" },
        .{ "(call $restore (local.get $mark))", "(global.set $floor (i32.const 0)) (call $restore (local.get $mark))" },
        .{ "(call $entryB (local.get $j))", "(block (result i32) (call $open (local.get $i) (local.get $j)) (call $entryB (local.get $j)))" },
    }) |edit| {
        const variant = try std.mem.replaceOwned(u8, a, source, edit[0], edit[1]);
        const changed = try checkedModule(a, variant, &.{});
        const counts = try changed.safetyCounts();
        try std.testing.expectEqual(0, counts.additional_pairs_separate_while_live);
        try std.testing.expectEqual(0, counts.disjoint_copies);
    }
}

test "every reader must consume or reject a disarmed checkpoint" {
    const code = checkedAllocatorModule ++
        \\ (global $pending (mut i32) (i32.const -1))
        \\ (func $publish (param i32)
        \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
        \\   (global.set $top (local.get 0)))
        \\ (func $release (param i32) (call $publish (local.get 0)))
        \\ (func (export "start") (param i32)
        \\   (global.set $pending (global.get $top))
        \\   (drop (call $take (local.get 0))))
        \\ (func (export "done") (param $keep i32) (param $ptr i32) (param $len i32)
        \\   (local $saved i32)
        \\   (if (i32.eqz (local.get $keep)) (then
        \\     (call $release (global.get $pending))
        \\     (global.set $pending (i32.const -1)) (return)))
        \\   (if (i32.or (i32.lt_u (local.get $ptr) (local.tee $saved (global.get $pending)))
        \\     (i32.eqz (call $fits (local.get $ptr) (local.get $len) (global.get $top)))) (then unreachable))
        \\   (global.set $pending (i32.const -1))
        \\   (if (i32.eq (local.get $keep) (i32.const 1)) (then
        \\     (local.set $ptr (local.get $saved))))
        \\   (call $release (i32.and (i32.add (i32.add (local.get $ptr) (local.get $len))
        \\       (i32.const 7)) (i32.const -8)))))
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedModule(a, code, &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(3, counts.restore_calls);
    try std.testing.expectEqual(2, counts.slot_single_use_restores);
    // The same gate expressed as the negation of a positive conjunction.
    const reordered = try std.mem.replaceOwned(u8, a, code,
        \\(i32.or (i32.lt_u (local.get $ptr) (local.tee $saved (global.get $pending)))
        \\     (i32.eqz (call $fits (local.get $ptr) (local.get $len) (global.get $top))))
    ,
        \\(i32.eqz (i32.and (i32.le_u (local.tee $saved (global.get $pending)) (local.get $ptr))
        \\     (call $fits (local.get $ptr) (local.get $len) (global.get $top))))
    );
    try std.testing.expect(!std.mem.eql(u8, code, reordered));
    const alternate = try checkedModule(a, reordered, &.{});
    try std.testing.expectEqual(3, (try alternate.safetyCounts()).single_use_restores);
    try std.testing.expectEqual(1, counts.forwarded_single_use_restores);
    try std.testing.expectEqual(3, counts.single_use_restores);
    for (r.cursor_events.items) |ev| if (ev.certified_callers != 0) {
        try std.testing.expectEqual(2, ev.certified_callers);
    };
    for ([_][2][]const u8{
        .{ "(i32.const -1)", "(i32.const 120)" },
        .{ "(global $pending (mut i32)", "(global $pending (export \"pending\") (mut i32)" },
        .{ "(global.set $pending (i32.const -1)) (return)", "(return)" },
        .{ "(global.set $pending (i32.const -1)) (return)", "(call $reset) (global.set $pending (i32.const -1)) (return)" },
        .{ "(i32.lt_u (local.get $ptr)", "(i32.gt_u (local.get $ptr)" },
        .{ "(i32.or (i32.lt_u", "(i32.and (i32.lt_u" },
        .{ "(local.set $ptr (local.get $saved))", "(local.set $ptr (local.get $keep))" },
        .{ "(i32.const 7))", "(i32.const 6))" },
        .{ "(local $saved i32)", "(local $saved i32) (drop (global.get $pending))" },
        .{ "(if (i32.eq (local.get $keep)", "(call $reset) (if (i32.eq (local.get $keep)" },
    }) |pair| {
        const changed = try std.mem.replaceOwned(u8, a, code, pair[0], pair[1]);
        try std.testing.expect(!std.mem.eql(u8, code, changed));
        const bad = try checkedModule(a, changed, &.{});
        const c = try bad.safetyCounts();
        try std.testing.expectEqual(0, c.single_use_restores);
    }
    for ([_][]const u8{
        try std.mem.replaceOwned(u8, a, code, "(func $release (param", "(func $release (export \"release\") (param"),
        try std.mem.replaceOwned(u8, a, code, "(local $saved i32)", "(local $saved i32) (call $release (i32.const 0))"),
    }) |other| {
        const open = try checkedModule(a, other, &.{});
        const c = try open.safetyCounts();
        try std.testing.expectEqual(2, c.slot_single_use_restores);
        try std.testing.expectEqual(0, c.forwarded_single_use_restores);
    }
}

test "a private mark is consumed once per publication, independently of freshness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedModule(a, savedMarkModule, &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(2, counts.restore_calls);
    try std.testing.expectEqual(2, counts.zero_guarded_restores);
    try std.testing.expectEqual(2, counts.single_use_restores);
    try std.testing.expectEqual(1, counts.forwarded_single_use_restores);
    try std.testing.expectEqual(0, counts.fresh_restores);
    for (r.cursor_events.items) |ev| if (ev.consumption) |c| {
        try std.testing.expect(c.slot != ev.zero_guard.?);
        try std.testing.expect(c.clear_instruction_index > ev.instruction_index);
    };
    const masked = try std.mem.replaceOwned(u8, a, savedMarkModule, "i32.or (global.get $held)", "i32.and (global.get $held)");
    const partial = try checkedModule(a, masked, &.{});
    try std.testing.expectEqual(0, (try partial.safetyCounts()).zero_guarded_restores);
    try std.testing.expectEqual(2, (try partial.safetyCounts()).single_use_restores);
}

test "a consumed mark across a loop and a transitive reset both invalidate freshness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $rewind (param i32) (global.set $top (local.get 0)))
        \\ (func (export "walk") (param i32) (local $m i32)
        \\  (local.set $m (global.get $top))
        \\  (loop $l
        \\   (drop (call $take (i32.const 1)))
        \\   (call $rewind (local.get $m))
        \\   (br_if $l (local.get 0)))
        \\  (local.set $m (global.get $top))
        \\  (call $outer)
        \\  (call $rewind (local.get $m)))
        \\ (func $outer (call $inner))
        \\ (func $inner (call $reset)))
    , &.{});
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(2, counts.restore_calls);
    try std.testing.expectEqual(0, counts.fresh_restores);
}

test "conditional return crosses a call but expires after rewind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $maybe (param $flag i32) (result i32)
        \\  (if (local.get $flag) (then (return (i32.const 0))))
        \\  (call $take (i32.const 8)))
        \\ (func (export "run") (param $flag i32) (local $p i32)
        \\  (global.set $top (i32.const 100))
        \\  (local.set $p (call $maybe (local.get $flag)))
        \\  (if (local.get $p) (then (drop (i32.load offset=4 (local.get $p)))))
        \\  (call $reset)
        \\  (if (local.get $p) (then (drop (i32.load offset=4 (local.get $p)))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "local checkpoint protects only unchanged live pre-mark extents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $restore (param i32) (global.set $top (local.get 0)))
        \\ (func (export "run") (param $n i32) (local $p i32) (local $m i32) (local $q i32)
        \\  (local.set $p (call $take (local.get $n)))
        \\  (local.set $q (call $take (i32.const 16)))
        \\  (local.set $m (global.get $top))
        \\  (local.set $q (call $take (i32.const 16)))
        \\  (call $restore (local.get $m))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (drop (i32.load (local.get $q)))
        \\  (local.set $p (call $take (i32.const 8)))
        \\  (local.set $m (global.get $top))
        \\  (call $reset)
        \\  (call $restore (local.get $m))
        \\  (drop (i32.load (local.get $p)))
        \\  (local.set $p (call $take (i32.const 8)))
        \\  (local.set $m (global.get $top))
        \\  (if (local.get $n) (then (local.set $m (i32.const 100))))
        \\  (call $restore (local.get $m))
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false, false }) |site, live|
        try std.testing.expectEqual(live, site.live_allocation);
}

test "walk a dynamic allocation across private scratch rewinds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $restore (param i32) (global.set $top (local.get 0)))
        \\ (func $inner (local $mark i32)
        \\  (local.set $mark (global.get $top))
        \\  (drop (call $take (i32.const 16)))
        \\  (call $restore (local.get $mark)))
        \\ (func $unrelated (param i32) (local $mark i32)
        \\  (local.set $mark (global.get $top))
        \\  (local.set $mark (local.get 0))
        \\  (call $restore (local.get $mark)))
        \\ (func (export "run") (param $n i32) (local $p i32) (local $i i32)
        \\  (if (i32.ge_u (i32.sub (local.get $n) (i32.const 1)) (i32.const 1024)) (then return))
        \\  (local.set $p (call $take (i32.mul (local.get $n) (i32.const 12))))
        \\  (loop $forward
        \\   (call $inner)
        \\   (drop (i32.load offset=8 (local.get $p)))
        \\   (drop (i32.load offset=9 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 12)))
        \\   (br_if $forward (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        \\  (local.set $p (call $take (i32.shl (local.get $n) (i32.const 3))))
        \\  (loop $reverse
        \\   (drop (i64.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 8)))
        \\   (br_if $reverse (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
        \\  (local.set $p (call $take (i32.const 16)))
        \\  (call $unrelated (i32.const 100))
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, true, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "end pointer walk keeps exactly one live element until rewind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32) (local $p i32) (local $end i32)
        \\  (local.set $n (i32.add (i32.const 16) (i32.and (local.get $n) (i32.const 240))))
        \\  (local.set $p (call $take (local.get $n)))
        \\  (local.set $end (i32.add (local.get $p) (local.get $n)))
        \\  (loop
        \\   (drop (v128.load (local.get $p)))
        \\   (drop (v128.load offset=1 (local.get $p)))
        \\   (br_if 0 (i32.ne (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end))))
        \\  (drop (i32.load8_u (local.get $p))))
        \\ (func (export "odd") (local $p i32) (local $end i32)
        \\  (local.set $p (call $take (i32.const 31)))
        \\  (local.set $end (i32.add (local.get $p) (i32.const 31)))
        \\  (loop
        \\   (drop (v128.load (local.get $p)))
        \\   (br_if 0 (i32.ne (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end)))))
        \\ (func (export "reset") (local $p i32) (local $end i32)
        \\  (local.set $p (call $take (i32.const 32)))
        \\  (local.set $end (i32.add (local.get $p) (i32.const 32)))
        \\  (loop
        \\   (drop (v128.load (local.get $p)))
        \\   (call $reset)
        \\   (br_if 0 (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 16))) (local.get $end))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "selected allocation keeps its own length and expires at a rewind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param i32) (local $p i32)
        \\  (local.set $p (if (result i32) (local.get 0)
        \\   (then (call $take (i32.const 16))) (else (call $take (i32.const 4)))))
        \\  (if (local.get 0)
        \\   (then (drop (v128.load (local.get $p)))
        \\    (call $reset) (drop (v128.load (local.get $p))))
        \\   (else (drop (v128.load (local.get $p)))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "stored pointer and dynamic extent survive a call but not a rewind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $save (param $record i32) (local $n i32)
        \\  (local.set $n (i32.load (i32.const 16)))
        \\  (i32.store (local.get $record) (call $take (local.get $n)))
        \\  (i32.store offset=4 (local.get $record) (local.get $n)))
        \\ (func $fill (param i32)
        \\  (memory.fill (i32.load (local.get 0)) (i32.const 0) (i32.load offset=4 (local.get 0))))
        \\ (func (export "run") (param i32)
        \\  (call $save (local.get 0))
        \\  (call $fill (local.get 0))
        \\  (call $save (local.get 0))
        \\  (call $reset)
        \\  (memory.fill (i32.load (local.get 0)) (i32.const 0) (i32.load offset=4 (local.get 0)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expect(sites[2].allocation_origin == .expired);
    try std.testing.expect(!sites[2].live_allocation);
    try std.testing.expect(sites[sites.len - 1].live_allocation);
}

test "allocation extents survive bounded offsets but expire on rewind through a call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (memory $second 1 4) (global $top2 (mut i32) (i32.const 100))
        \\ (func $reserve2 (param i32) (local i32)
        \\  (if (i32.gt_u (local.get 0) (i32.const 262144)) (then unreachable))
        \\  (local.set 1 (call $pages (local.get 0)))
        \\  (if (i32.gt_u (local.get 1) (memory.size $second))
        \\   (then (if (i32.eq (memory.grow $second (i32.sub (local.get 1) (memory.size $second))) (i32.const -1)) (then unreachable)))))
        \\ (func $check2 (param i32 i32)
        \\  (if (i32.eqz (call $fits (local.get 0) (local.get 1) (i32.const 262144))) (then unreachable))
        \\  (call $reserve2 (i32.add (local.get 0) (local.get 1))))
        \\ (func $extend2 (param i32 i32) (result i32)
        \\  (call $check2 (local.get 0) (local.get 1)) (i32.add (local.get 0) (local.get 1)))
        \\ (func $take2 (param i32) (result i32) (global.get $top2)
        \\  (global.set $top2 (call $extend2 (global.get $top2) (local.get 0))))
        \\ (func $reset2 (global.set $top2 (i32.const 100)))
        \\ (func $release (call $reset2))
        \\ (func $init (param i32 i32)
        \\  (memory.fill (local.get 0) (i32.const 0) (i32.mul (local.get 1) (i32.const 4))))
        \\ (func $array (param i32) (result i32) (call $take (i32.mul (local.get 0) (i32.const 4))))
        \\ (global $other (mut i32) (i32.const 0))
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (global $len (mut i32) (i32.const 0))
        \\ (func $make (param i32)
        \\  (global.set $len (local.get 0))
        \\  (global.set $ptr (call $take (local.get 0))))
        \\ (func $use
        \\  (memory.fill (global.get $ptr) (i32.const 0) (global.get $len))
        \\  (global.set $len (global.get $other))
        \\  (memory.fill (global.get $ptr) (i32.const 0) (global.get $len)))
        \\ (func $slice (result i32 i32) (local i32)
        \\  (local.set 0 (global.get $other))
        \\  (call $take (local.get 0)) (local.get 0))
        \\ (func $clear (param i32 i32) (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "run") (param $n i32) (param $i i32) (local $p i32) (local $alias i32) (local $q i32)
        \\  (local.set $p (call $take (local.get $n)))
        \\  (call $clear (local.get $p) (local.get $n))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (local.set $alias (i32.add (call $take (i32.const 8)) (i32.const 4)))
        \\  (drop (i32.load (local.get $alias)))
        \\  (global.set $other (local.get $n))
        \\  (if (i32.lt_u (local.get $i) (local.get $n))
        \\    (then (drop (i32.load8_u (i32.add (local.get $p) (local.get $i))))
        \\          (drop (i32.load (i32.add (local.get $p) (local.get $i))))))
        \\  (local.set $q (call $take2 (i32.const 4)))
        \\  (call $release)
        \\  (drop (i32.load (local.get $alias)))
        \\  (drop (i32.load $second (local.get $q)))
        \\  (call $reset) (drop (i32.load (local.get $alias)))
        \\  (local.set $p (call $array (local.get $n)))
        \\  (call $init (local.get $p) (local.get $n))
        \\  (memory.fill (local.get $p) (i32.const 0) (i32.mul (local.get $n) (i32.const 4)))
        \\  (memory.fill (local.get $p) (i32.const 0) (i32.mul (local.get $i) (i32.const 4)))
        \\  (call $slice) (local.set $n) (local.set $p)
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (call $reset)
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $n))
        \\  (call $make (local.get $i))
        \\  (memory.fill (global.get $ptr) (i32.const 0) (local.get $i))
        \\  (call $use)))
    , &.{});
    try std.testing.expectEqual(6, r.allocations);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[1].live_allocation);
    try std.testing.expect(r.sites.items[2].live_allocation);
    try std.testing.expect(!r.sites.items[3].live_allocation);
    try std.testing.expect(r.sites.items[4].live_allocation);
    try std.testing.expect(!r.sites.items[5].live_allocation);
    try std.testing.expect(!r.sites.items[6].live_allocation);
    try std.testing.expect(r.sites.items[7].live_allocation);
    try std.testing.expect(!r.sites.items[8].live_allocation);
    try std.testing.expect(r.sites.items[9].live_allocation);
    try std.testing.expect(r.sites.items[9].independent);
    try std.testing.expect(!r.sites.items[10].live_allocation);
    try std.testing.expect(r.sites.items[10].allocation_origin == .expired);
    try std.testing.expect(r.sites.items[11].live_allocation);
    try std.testing.expect(r.sites.items[11].independent);
    try std.testing.expect(r.sites.items[12].live_allocation);
    try std.testing.expect(r.sites.items[12].independent);
    try std.testing.expect(r.sites.items[13].live_allocation);
    try std.testing.expect(r.sites.items[14].live_allocation);
    try std.testing.expect(!r.sites.items[15].live_allocation);
}
