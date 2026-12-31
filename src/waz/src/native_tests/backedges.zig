const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a loop without a back edge preserves its input until the first write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $x i32) (local $a i32)
        \\ (local.set $a (i32.const 128))
        \\ (loop (drop (i32.load (local.get $a))) (local.set $a (local.get $x)))
        \\ (drop (i32.load (local.get $a)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(128, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "a backedge constrains an arbitrary new value only after the first entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = "(module (memory 1) (func (export \"run\") (param $x i32)";
    const loop =
        \\ (loop (drop (i32.load (local.get $i)))
        \\ (local.set $i (local.get $x))
        \\ (br_if 0 (i32.le_u (local.get $i) (i32.and (local.get $x) (i32.const 65532)))))))
    ;
    const bounded = try checkedModule(arena.allocator(), prefix ++ "(local $i i32)" ++ loop, &.{});
    try std.testing.expect(bounded.sites.items[0].status == .interval);
    const unknown = try checkedModule(arena.allocator(), prefix ++ "(param $i i32)" ++ loop, &.{});
    try std.testing.expect(unknown.sites.items[0].status == .unproven);
}

test "a header test relates only mandatory increments to a nonzero index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $flag i32) (local $i i32) (local $p i32) (local $q i32)
        \\  (local.set $i (i32.const 4))
        \\  (block $tail (loop $next
        \\    (br_if $tail (i32.ge_u (local.get $i) (i32.const 100)))
        \\    (drop (i32.load (i32.sub (i32.add (local.get $p) (i32.const 4)) (local.get $i))))
        \\    (drop (i32.load (i32.sub (i32.add (local.get $q) (i32.const 4)) (local.get $i))))
        \\    (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\    (if (local.get $flag) (then (local.set $q (i32.add (local.get $q) (i32.const 1)))))
        \\    (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\    (br $next)))))
    , &.{});
    try std.testing.expectEqual(1, r.induction_loops);
    try std.testing.expectEqual(0, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "SSA induction combines distinct latch strides and proves the final byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32) (local i32 i32)
        \\   (local.set 1 (i32.const 65496))
        \\   (loop $again
        \\     (drop (i32.load (local.get 1)))
        \\     (drop (i32.load offset=1 (local.get 1)))
        \\     (if (local.get 0) (then
        \\       (local.set 1 (i32.add (local.get 1) (i32.const 2)))
        \\       (br_if $again (i32.lt_u (local.tee 2 (i32.add (local.get 2) (i32.const 2))) (i32.const 10)))
        \\       return))
        \\     (local.set 1 (i32.add (local.get 1) (i32.const 4)))
        \\     (br_if $again (i32.lt_u (local.tee 2 (i32.add (local.get 2) (i32.const 1))) (i32.const 10))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "block arguments meet loop entries and all back edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32 i32) (local i32)
        \\   (loop $again
        \\     (drop (i32.load (local.get 3)))
        \\     (local.set 3 (i32.and (local.get 0) (i32.const 255)))
        \\     (br_if $again (local.get 1))
        \\     (local.set 3 (i32.and (local.get 1) (i32.const 511)))
        \\     (br_if $again (local.get 0)))
        \\   (loop $next
        \\     (drop (i32.load (local.get 3)))
        \\     (local.set 3 (local.get 2))
        \\     (br_if $next (local.get 2)))))
    , &.{});
    try std.testing.expectEqual(1, r.flow.closed);
    try std.testing.expect(r.sites.items[0].address_max <= 511);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "memory SSA respects wrap and refuses extra backedges or ambiguous increments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(local.set $i (i32.add (local.get $i) (i32.const 1)))",
        "(br_if $next (local.get $b)) (local.set $i (i32.const 2))",
        "(if (local.get $b) (then (local.set $i (i32.const 2))) (else (local.set $i (i32.add (local.get $i) (i32.const 1)))))",
    }) |update| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $read (param $p i32) (param $b i32) (local $i i32)
            \\   (local.set $i (i32.const -1))
            \\   (loop $next
            \\     (drop (i32.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
        ++ update ++
            \\     (br_if $next (i32.lt_u (local.get $i) (i32.const 2)))))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (local.get 0) (i32.const 1))
            \\   (i32.store offset=4 (local.get 0) (i32.const 2))
            \\   (call $read (local.get 0) (local.get 1))))
        , &.{});
        try std.testing.expectEqual(0, r.memory_ssa.caller_forwarded);
    }
}

test "all incoming loop edges must justify a header bound even for irregular steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "walk") (param $n i32) (param $step i32) (local $i i32) (local $p i32)
        \\  (if (i32.eqz (local.get $n)) (then return))
        \\  (local.set $p (call $take (local.get $n)))
        \\  (loop $again
        \\   (drop (i32.load8_u (i32.add (local.get $p) (local.get $i))))
        \\   (local.set $i (i32.add (local.get $i) (local.get $step)))
        \\   (br_if $again (i32.gt_u (local.get $n) (local.get $i))))
        \\  (drop (i32.load8_u (i32.add (local.get $p) (local.get $i)))))
        \\ (func (export "mixed") (param $x i32) (local $i i32)
        \\  (loop $again
        \\   (drop (i32.load8_u (local.get $i)))
        \\   (local.set $i (local.get $x))
        \\   (br_if $again (i32.lt_u (local.get $i) (i32.const 65536)))
        \\   (br_if $again (i32.le_u (local.get $i) (i32.const 65536)))))
        \\ (func (export "entry") (param $i i32) (param $x i32)
        \\  (loop $again
        \\   (drop (i32.load8_u (local.get $i)))
        \\   (br_if $again (i32.lt_u (local.tee $i (local.get $x)) (i32.const 32))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expectEqual(65536, r.sites.items[2].address_max);
    try std.testing.expectEqual(std.math.maxInt(u32), r.sites.items[3].address_max);
}

test "loop alignment meets every assignment across backedges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 4)
        \\ (func (export "run") (param $p i32) (param $n i32)
        \\  (local.set $p (i32.and (local.get $p) (i32.const -16)))
        \\  (loop $aligned
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=12 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 16)))
        \\   (br_if $aligned (local.get $n)))
        \\  (loop $mixed
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=12 (local.get $p)))
        \\   (if (local.get $n) (then (local.set $p (i32.add (local.get $p) (i32.const 1)))))
        \\   (br_if $mixed (local.get $n)))))
    , &.{});
    try std.testing.expect(r.sites.items[1].status == .dominated);
    try std.testing.expect(!r.sites.items[1].independent);
    try std.testing.expect(r.sites.items[3].status == .unproven);
}

test "signed guards can exclude a back edge even with a finite ranking bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$left", "$base", 16, "i32", 1);
        \\wat.relative(subject, "$right", "$base", 64, "i32", 3);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param $offset i32) (param $n i32) (local $p i32) (local $i i32)
        \\  (local.set $i (i32.sub (i32.const 0) (local.get $n)))
        \\  (local.set $p (call $ptr (local.get $offset)))
        \\  (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (if (i32.lt_s (local.get $i) (local.get $n)) (then
        \\    (local.set $i (i32.add (local.get $i) (local.get $n)))
        \\    (br $again)))))
        \\ (func (export "run")
        \\  (global.set $base (i32.const 128))
        \\  (call $reserve (call $ptr (i32.const 128)))
        \\  (call $read (global.get $left) (i32.const 0))
        \\  (call $read (global.get $right) (i32.const 1))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expectEqual(2, r.sites.items[0].relative_extents.len);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a second latch can repeat a loop even when its signed gate is closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$left", "$base", 16, "i32", 1);
        \\wat.relative(subject, "$right", "$base", 64, "i32", 3);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param $offset i32) (param $n i32) (param $retry i32) (local $p i32) (local $i i32)
        \\  (local.set $i (i32.sub (i32.const 0) (local.get $n)))
        \\  (local.set $p (call $ptr (local.get $offset)))
        \\  (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (if (local.get $retry) (then (local.set $retry (i32.const 0)) (br $again)))
        \\   (if (i32.lt_s (local.get $i) (local.get $n)) (then
        \\    (local.set $i (i32.add (local.get $i) (local.get $n)))
        \\    (br $again)))))
        \\ (func (export "run")
        \\  (global.set $base (i32.const 128))
        \\  (call $reserve (call $ptr (i32.const 128)))
        \\  (call $read (global.get $left) (i32.const 0) (i32.const 1))
        \\  (call $read (global.get $right) (i32.const 1) (i32.const 0))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expect(!site.live_allocation);
        try std.testing.expectEqual(0, site.relative_extents.len);
    }
}

test "loop travel intersects the header diameter only for non-wrapping motion" {
    const Relative = @import("../proof_dataflow.zig").Relative;
    const high = std.math.maxInt(u32);
    try std.testing.expectEqual(12, (Relative{ .low = 48, .high = 60, .travel = .{ .ahead = 180 } }).boundedTravel().?.ahead);
    const d = (Relative{ .low = 48, .high = 60, .travel = .{ .back = 30, .ahead = 2 } }).boundedTravel().?;
    try std.testing.expectEqual(12, d.back);
    try std.testing.expectEqual(2, d.ahead);
    try std.testing.expectEqual(36, d.expand(48, 60).?.lo);
    try std.testing.expectEqual(62, d.expand(48, 60).?.hi);
    try std.testing.expectEqual(null, d.expand(11, 60));
    try std.testing.expectEqual(null, d.expand(48, high - 1));
    try std.testing.expectEqual(30, (Relative{ .low = 4, .high = 12, .travel = .{ .back = 30, .ahead = 2 } }).boundedTravel().?.back);
    try std.testing.expectEqual(8, (Relative{ .low = 48, .high = 60, .travel = .{ .ahead = 8 } }).boundedTravel().?.ahead);
    try std.testing.expectEqual(180, (Relative{ .low = high - 12, .high = high, .travel = .{ .ahead = 180 } }).boundedTravel().?.ahead);
    try std.testing.expectEqual(null, (Relative{ .low = 48, .high = 60 }).boundedTravel());
}

test "variable positive steps stay within the checked loop header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$bytes", "0", 80, "i8", 16);
    , checkedAllocatorModule ++
        \\ (func $walk (param $p i32) (param $step i32)
        \\  (loop $next
        \\   (drop (i32.load8_u (local.get $p)))
        \\   (drop (i32.load8_u offset=1 (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.add (i32.const 1) (i32.and (local.get $step) (i32.const 7)))))
        \\   (br_if $next (i32.lt_u (local.get $p) (i32.const 96)))))
        \\ (func (export "run") (param i32)
        \\  (call $walk (global.get $bytes) (local.get 0))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "strict order carries an unsigned cursor past a header before a dynamic block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 256, "i8", 64);
    , checkedAllocatorModule ++
        \\ (func $blocks (param $p i32) (param $end i32) (local $k i32) (local $wide i32)
        \\   (loop $next
        \\     (if (i32.ge_u (local.get $p) (local.get $end)) (then unreachable))
        \\     (local.set $wide (i32.and (i32.load8_u (local.get $p)) (i32.const 1)))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\     (if (i32.lt_u (i32.sub (local.get $end) (local.get $p)) (i32.shl (i32.const 8) (local.get $wide))) (then unreachable))
        \\     (local.set $k (i32.const 0))
        \\     (loop $index
        \\       (drop (i32.load8_u (i32.add (local.get $p) (local.get $k))))
        \\       (drop (i32.load8_u offset=2 (i32.add (local.get $p) (local.get $k))))
        \\       (br_if $index (i32.lt_u (local.tee $k (i32.add (local.get $k) (i32.const 1))) (i32.const 8))))
        \\     (local.set $p (i32.add (local.get $p) (i32.shl (i32.const 8) (local.get $wide))))
        \\     (br_if $next (i32.lt_u (local.get $p) (local.get $end)))))
        \\ (func (export "run") (param $last i32)
        \\   (call $blocks (global.get $a) (i32.add (global.get $a) (i32.and (local.get $last) (i32.const 63))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(sites[1].live_allocation);
    try std.testing.expectEqual(318, sites[1].address_max);
    try std.testing.expect(!sites[2].live_allocation);
}

test "copy cycles keep the entry, a second latch and computed replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$bytes", "0", 256, "i8", 16);
    , checkedAllocatorModule ++
        \\ (func (export "run") (param $which i32) (param $seed i32)
        \\   (local $i i32) (local $left i32) (local $right i32) (local $next i32)
        \\   (local $carry i32) (local $limited i32) (local $late i32)
        \\   (local.set $carry (local.get $seed))
        \\   (loop $cycle
        \\     (local.set $next (local.get $left))
        \\     (local.set $left (local.get $right))
        \\     (local.set $right (select (local.get $i) (local.get $next) (local.get $which)))
        \\     (local.set $carry (select (local.get $left) (local.get $carry) (local.get $which)))
        \\     (local.set $limited (i32.add (local.get $limited) (i32.const 1)))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (if (i32.eq (local.get $i) (i32.const 4)) (then
        \\       (local.set $late (i32.and (local.get $seed) (i32.const 31)))
        \\       (br $cycle)))
        \\     (local.set $late (select (local.get $right) (local.get $late) (local.get $which)))
        \\     (br_if $cycle (i32.lt_u (local.get $i) (i32.const 16))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (local.get $left))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (local.get $right))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (local.get $carry))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (local.get $limited))))
        \\   (drop (i32.load8_u (i32.add (global.get $bytes) (local.get $late))))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    for (sites[0..2]) |site| try std.testing.expect(site.live_allocation);
    for (sites[2..]) |site| try std.testing.expect(!site.live_allocation);
}

test "a tuple tag dies at the defining call on a loop backedge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "$m", 128, "i8", 8);
        \\wat.array(subject, "$b", "$n", 128, "i8", 8);
    ,
        \\(module (memory $m 1) (memory $n 1)
        \\ (func $choose (param i32) (result i32 i32)
        \\   (if (local.get 0) (then (return (i32.const 3) (global.get $b))))
        \\   (i32.const 0) (global.get $a))
        \\ (func (export "run") (param $n i32) (local $prev i32) (local $p i32) (local $tag i32)
        \\   (local.set $prev (global.get $a))
        \\   (loop $again
        \\     (call $choose (i32.and (local.get $n) (i32.const 1))) (local.set $p) (local.set $tag)
        \\     (if (i32.eqz (local.get $tag)) (then
        \\       (drop (i32.load $m (local.get $p)))
        \\       (drop (i32.load $m (local.get $prev)))))
        \\     (local.set $prev (local.get $p))
        \\     (br_if $again (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a checked tail binds adjacent variable slices without widening a fixed header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header =
        \\wat.array(subject, "$field", "0", 320, "i8", 1);
    ;
    const r = try checkedStorage(a, header, checkedAllocatorModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func (export "init") (param $n i32) (local $second i32)
        \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 127)) (i32.const 1)))
        \\   (local.set $second (i32.add (global.get $field) (local.get $n)))
        \\   (call $check (i32.add (local.get $n) (local.get $second)) (i32.const 50))
        \\   (global.set $saved (local.get $second)))
        \\ (func (export "read") (result i32) (i32.load8_u (global.get $saved))))
    );
    const site = r.sites.items[0];
    try std.testing.expect(!site.live_allocation);
    try std.testing.expectEqual(1, site.provenance.reservations.len);
    const res = r.reservation_sources[site.provenance.reservations[0]];
    const prefix = res.prefix orelse return error.NoPartition;
    try std.testing.expectEqual(3, prefix.boundaries.len);
    try std.testing.expectEqual(1, prefix.min_bytes);
    try std.testing.expectEqual(128, prefix.max_bytes);
    try std.testing.expectEqual(1, prefix.publications.len);
    try std.testing.expect(prefix.publications[0].may_be_zero);
    try std.testing.expectEqualSlices(u32, &.{1}, prefix.publications[0].positions);
    try std.testing.expectEqual(320, r.static_objects[prefix.object].base);
    try std.testing.expectEqual(1, r.static_objects[prefix.object].bytes);
}

test "fixed header tails require a checked extent and a current typed origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$packet", "0", 160, "i8", 48);
        \\wat.view(subject, "$header", "$packet", 16, "i8", 32);
        \\wat.flex(subject, "$payload", "$header");
        \\wat.flex(subject, "$alternate", "$packet");
    , checkedAllocatorModule ++
        \\ (func (export "run") (param i32 i32 i32) (local i32 i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 255)))
        \\   (local.set 1 (i32.and (local.get 1) (i32.const 255)))
        \\   (local.set 2 (i32.and (local.get 2) (i32.const 255)))
        \\   (local.set 3 (i32.add (local.get 0) (local.get 1)))
        \\   (if (i32.gt_u (local.get 3) (i32.const 300)) (then return))
        \\   (drop (call $take (i32.const 4)))
        \\   (local.set 4 (global.get $payload))
        \\   (call $check (global.get $payload) (local.get 3))
        \\   (memory.fill (i32.add (global.get $payload) (local.get 0)) (i32.const 0) (local.get 1))
        \\   (memory.fill (i32.add (global.get $payload) (local.get 0)) (i32.const 0) (local.get 2))
        \\   (memory.fill (i32.add (local.get 0) (global.get $alternate)) (i32.const 0) (local.get 1))
        \\   (memory.fill (i32.add (local.get 4) (local.get 0)) (i32.const 0) (local.get 1))
        \\   (call $check (global.get $payload) (i32.add (local.get 3) (i32.const 8)))
        \\   (memory.fill (i32.add (local.get 0) (global.get $payload)) (i32.const 0) (local.get 1))
        \\   (call $check (i32.const 208) (local.get 3))
        \\   (memory.fill (i32.add (global.get $payload) (local.get 0)) (i32.const 0) (local.get 1))
        \\   (call $check (global.get $payload) (i32.const 8))
        \\   (memory.fill (global.get $payload) (i32.const 0) (i32.const 9))
        \\   (memory.fill (global.get $payload) (i32.const 0) (i32.const 8))
        \\   (call $reset)
        \\   (memory.fill (global.get $payload) (i32.const 0) (i32.const 8))))
    );
    const expected = [_]?u32{ 0, null, null, null, 8, null, null, 0, null };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected) |site, spare| {
        try std.testing.expectEqual(spare != null, site.live_allocation);
        try std.testing.expectEqual(spare, if (site.fixed_tail) |w| w.max_spare else null);
    }
}

test "parallel pointer induction needs the same advance on every backedge" {
    for ([_][]const u8{ "8", "9", "7" }, 0..) |step, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $visit (param $p i32) (param $n i32) (local $i i32)
            \\   (loop $rows (drop (i64.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const
            ,
            " ",
            step,
            ")))",
            \\     (br_if $rows (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\ (func (export "run") (param $x i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 63)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 3)))
            \\   (call $visit (local.get $p) (local.get $n))))
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(i == 0, r.sites.items[0].flex_extents.len != 0);
    }
}

test "a header preserves only words whose assignments cannot reach its backedges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (global $end (mut i32) (i32.const 0))
        \\ (func $claim (param $n i32) (param $steps i32) (result i32)
        \\   (local $p i32) (local $stop i32)
        \\   (if (i32.gt_u (local.get $n) (i32.const 4096)) (then unreachable))
        \\   (local.set $n (i32.and (i32.add (local.get $n) (i32.const 7)) (i32.const -8)))
        \\   (local.set $p (i32.const 65536))
        \\   (loop $retry
        \\     (if (i32.gt_u (local.get $p) (i32.const 131072)) (then unreachable))
        \\     (local.set $stop (i32.add (local.get $p) (local.get $n)))
        \\     (block $done (loop $step
        \\       (br_if $done (i32.eqz (local.get $steps)))
        \\       (local.set $steps (i32.sub (local.get $steps) (i32.const 1)))
        \\       (if (i32.eqz (local.get $steps)) (then
        \\         (local.set $p (i32.const 131072))
    ;
    const suffix =
        \\       (br $step))))
        \\   (global.set $end (local.get $stop))
        \\   (local.get $p))
        \\ (func $publish (call $reserve (global.get $end)))
        \\ (func (export "run") (param i32 i32) (local i32)
        \\   (local.set 2 (call $claim (local.get 0) (local.get 1)))
        \\   (call $publish)
        \\   (memory.fill (local.get 2) (i32.const 0) (local.get 0))))
    ;
    inline for (.{ "(br $retry)))", "(br $step)))" }, .{ true, false }) |branch, valid| {
        const r = try checkedModule(arena.allocator(), prefix ++ branch ++ suffix, &.{});
        try std.testing.expectEqual(valid, r.sites.items[0].independent);
    }
}

test "a strided window preserves the last row but requires a positive header count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(if (i32.eqz (local.get $n)) (then return))", "" }, 0..) |positive, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 64)
            \\ (func (export "run") (param $p i32) (param $n i32) (param $stride i32) (param $width i32)
            \\  (local.set $n (i32.and (local.get $n) (i32.const 255)))
            \\  (local.set $stride (i32.and (local.get $stride) (i32.const 1023)))
            \\  (local.set $width (i32.and (local.get $width) (i32.const 255)))
        ++ positive ++
            \\  (memory.fill (local.get $p) (i32.const 0)
            \\   (i32.add (i32.mul (i32.sub (local.get $n) (i32.const 1)) (local.get $stride)) (local.get $width)))
            \\  (loop $rows
            \\   (memory.fill (local.get $p) (i32.const 0) (local.get $width))
            \\   (local.set $p (i32.add (local.get $p) (local.get $stride)))
            \\   (br_if $rows (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
        , &.{});
        const site = r.sites.items[1];
        try std.testing.expectEqual(i != 0, site.status == .unproven);
        try std.testing.expect(!site.independent and !site.live_allocation);
    }
}

test "SSA backedges assign simultaneous loop arguments and never return partial results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 64)
        \\ (func $rotate (param $a i32) (param $b i32) (param $n i32) (result i32) (local $temp i32)
        \\   (loop $again
        \\     (local.set $temp (local.get $a))
        \\     (local.set $a (local.get $b))
        \\     (local.set $b (local.get $temp))
        \\     (br_if $again (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
        \\   (local.get $b))
        \\ (func (export "run")
        \\   (drop (i32.load8_u (call $rotate (i32.const 65536) (i32.const 7) (i32.const 2)))))
        \\ (func (export "odd")
        \\   (drop (i32.load8_u (call $rotate (i32.const 65536) (i32.const 7) (i32.const 3)))))
        \\ (func (export "long")
        \\   (drop (i32.load8_u (call $rotate (i32.const 65536) (i32.const 7) (i32.const 50001))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(7, sites[0].address_max);
    for (sites[1..]) |site| try std.testing.expectEqual(.unproven, site.status);
}

test "memory SSA keeps a read-only strided field through wrappers and every loop preheader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(i32.store offset=8 (local.get $p) (local.get $n))",
        "(i32.store8 offset=7 (local.get $p) (local.get $n))",
        "(local.set $p (i32.add (local.get $p) (i32.const 16)))",
    }, 0..) |backedge, i| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $read (param i32)
            \\   (drop (i32.load offset=12 (i32.load offset=4 (local.get 0)))))
            \\ (func $walk (param $p i32) (param $n i32)
            \\   (loop $more
            \\     (call $read (local.get $p))
        ++ backedge ++
            \\     (br_if $more (local.tee $n (i32.sub (local.get $n) (i32.const 1))))))
            \\ (func $forward (param i32 i32 i32)
            \\   (call $walk (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 4))) (local.get 2)))
            \\ (func (export "a") (param i32 i32 i32)
            \\   (i32.store offset=4 (i32.add (local.get 0) (i32.mul (local.get 1) (i32.const 16))) (call $take (i32.const 24)))
            \\   (call $forward (local.get 0) (local.get 1) (local.get 2)))
            \\ (func (export "b") (param i32 i32)
            \\   (i32.store offset=20 (local.get 0) (call $take (i32.const 16)))
            \\   (call $forward (local.get 0) (i32.const 1) (local.get 1))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.caller_forwarded);
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 12) {
            try std.testing.expectEqual(i != 0, site.provenance.loaded);
            if (i == 0) {
                try std.testing.expectEqual(2, site.provenance.sources.len);
                try std.testing.expectEqual(16, site.provenance.guaranteed_bytes.?);
            }
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "a runtime stride follows the same induction variable on every backedge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "",
        "(local.set $stride (i32.add (local.get $stride) (i32.const 1)))",
        "(if (local.get $flag) (then (local.set $p (i32.add (local.get $p) (i32.const 1)))))",
    }, 0..) |update, variant| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory $mem 0 1024)
            \\ (func $run (export "run") (param $base i32) (param $n i32) (param $pitch i32)
            \\    (param $column i32) (param $stop i32) (param $flag i32)
            \\  (local $stride i32) (local $p i32) (local $extent i32) (local $i i32)
            \\  (if (i32.gt_u (local.get $n) (i32.const 512)) (then return))
            \\  (if (i32.eqz (local.get $n)) (then return))
            \\  (if (i32.gt_u (local.get $pitch) (i32.const 8192)) (then return))
            \\  (if (i32.gt_u (local.get $column) (i32.const 8192)) (then return))
            \\  (if (i32.gt_u (i32.add (local.get $column) (i32.const 4)) (local.get $stop)) (then return))
            \\  (if (i32.gt_u (local.get $stop) (local.get $pitch)) (then return))
            \\  (local.set $stride (i32.shl (local.get $pitch) (i32.const 2)))
            \\  (local.set $extent (i32.mul (local.get $n) (local.get $stride)))
            \\  (if (i32.gt_u (local.get $base) (i32.shl (memory.size $mem) (i32.const 16))) (then unreachable))
            \\  (if (i32.gt_u (local.get $extent) (i32.sub (i32.shl (memory.size $mem) (i32.const 16)) (local.get $base))) (then unreachable))
            \\  (local.set $p (i32.add (local.get $base) (i32.shl (local.get $column) (i32.const 2))))
            \\  (loop $step
            \\     (drop (v128.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (local.get $stride)))
        ++ update ++
            \\     (br_if $step (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
            \\)
        , &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(variant != 0, r.sites.items[0].status == .unproven);
    }
}

test "only a nonescaping transfer can borrow a fresh fixed tail locally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$header", "0", 256, "i8", 16);
        \\wat.flex(subject, "$payload", "$header");
    , checkedAllocatorModule ++
        \\ (global $saved (mut i32) (i32.const 0))
        \\ (func (export "run") (local $ptr i32)
        \\   (drop (call $take (i32.const 4)))
        \\   (call $check (global.get $payload) (i32.const 12))
        \\   (memory.fill (global.get $payload) (i32.const 0) (i32.const 12))
        \\   (local.set $ptr (global.get $payload))
        \\   (memory.fill (local.get $ptr) (i32.const 1) (i32.const 12))
        \\   (global.set $saved (local.get $ptr))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    const local, const published = r.sites.items[0..2].*;
    try std.testing.expect(local.live_allocation and published.live_allocation);
    try std.testing.expect(local.fixed_tail.?.root_instruction > local.fixed_tail.?.instruction_index);
    try std.testing.expectEqual(local.fixed_tail.?.root_instruction, local.local_reference.?.root_instruction);
    try std.testing.expect(published.fixed_tail != null and published.local_reference == null);
}
