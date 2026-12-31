const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const checkTableProbe = @import("fixtures.zig").checkTableProbe;

test "related unsigned thresholds narrow a checked array only for the same SSA word" {
    for ([_]bool{ false, true }) |independent| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.array(subject, "$words", "0", 64, "i32", 13);
            \\wat.access(subject, "$get", "$words", "i32.load", "0", 0);
        , try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func (export "run") (param $x i32) (param $y i32) (local $p i32)
            \\   (local.set $p (select (i32.const 24) (i32.const 0) (i32.lt_u (local.get $x) (i32.const 8))))
            \\   (drop (call $get (i32.add (local.get $p)
            \\     (select (i32.const 48) (i32.const 0) (i32.le_u (i32.const 16)
            ,
            if (independent) "(local.get $y)" else "(local.get $x)",
            ")))))))",
        }));
        const site = r.sites.items[0];
        try std.testing.expectEqual(if (independent) @as(u32, 72) else 48, site.address_max);
        try std.testing.expectEqual(!independent, site.live_allocation);
        if (!independent) {
            for ([_]u32{ 0, 24, 48 }) |v| {
                try std.testing.expect(@import("../proof_storage.zig").touches(&site, site.offset + v, site.offset + v + 4));
            }
            try std.testing.expect(!@import("../proof_storage.zig").touches(&site, site.offset + 12, site.offset + 16));
        }
    }
}

test "the middle of an equality complement remains feasible at a later load" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $key i32) (local $a i32)
        \\   (local.set $a (select (i32.const 40) (i32.const 0) (i32.ne (local.get $key) (i32.const 7))))
        \\   (if (i32.eqz (i32.lt_u (local.get $key) (i32.const 5))) (then
        \\     (drop (i32.load (local.get $a)))))))
    , &.{});
    const site = r.sites.items[0];
    try std.testing.expectEqual(0, site.address_min);
    try std.testing.expectEqual(40, site.address_max);
}

test "static slots preserve identity through relocation, inlining and calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a,
        \\wat.array(subject, "$vec", "$left", 16, "i32", 3);
        \\wat.array(subject, "$next", "$left", 28, "i32", 1);
        \\wat.array(subject, "$other", "$right", 16, "i32", 1);
    ,
        \\(module (memory $left 1) (memory $right 1)
        \\ (func $read (param i32) (drop (i32.load offset=4 (local.get 0))))
        \\ (func (export "run")
        \\  (call $read (global.get $vec))
        \\  (drop (i32.load (i32.add (i32.const 8) (global.get $vec))))
        \\  (drop (i32.load (i32.add (global.get $vec) (i32.const 12))))
        \\  (drop (i32.load $right (global.get $vec)))
        \\  (drop (i32.load (i32.const 16)))
        \\  (drop (i32.load (i32.sub (global.get $vec) (i32.const 1))))
        \\  (drop (i64.load (global.get $next)))))
    );
    try std.testing.expectEqual(3, r.static_objects.len);
    try std.testing.expectEqual(7, r.sites.items.len);
    try std.testing.expectEqual(2, (try r.safetyCounts()).within_live_extent);
    try std.testing.expectEqual(6, (try r.safetyCounts()).with_candidate_source);
    const unbacked = try checkedStorage(a,
        \\wat.array(subject, "$x", "0", 8, "i8", 1);
    ,
        \\(module (memory 0 1)
        \\ (func (export "get") (result i32) (i32.load8_u (global.get $x))))
    );
    try std.testing.expect(!unbacked.sites.items[0].live_allocation);
    try std.testing.expect(unbacked.sites.items[0].status == .unproven);
}

test "variable field positions must fit the same record after forward and backward shifts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$bank", "0", 64, "i8", 60);
        \\wat.view(subject, "$rows", "$bank", 0, "i32", 5, 3);
    ,
        \\(module (memory 1)
        \\ (func $read (param $p i32) (param $k i32) (local $q i32)
        \\   (local.set $q (i32.add (local.get $p) (i32.and (local.get $k) (i32.const 3))))
        \\   (drop (i32.load offset=5 (local.get $q)))
        \\   (drop (i32.load offset=6 (local.get $q)))
        \\   (local.set $q (i32.sub (i32.add (local.get $p) (i32.const 4)) (i32.and (local.get $k) (i32.const 3))))
        \\   (drop (i32.load offset=4 (local.get $q)))
        \\   (drop (i32.load offset=7 (local.get $q))))
        \\ (func $run (export "run") (param $flag i32) (local $p i32)
        \\   (local.set $p (global.get $rows))
        \\   (loop $walk
        \\     (call $read (local.get $p) (local.get $flag))
        \\     (br_if $walk (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 12))) (i32.const 112))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(site.offset == 5 or site.offset == 4, site.live_allocation);
    }
}

test "shared address helpers retain guarded bounds for each table length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { guard: []const u8, valid: bool }{
        .{ .guard = "(if (i32.ge_u (local.get 2) (local.get 1)) (then unreachable))", .valid = true },
        .{ .guard = "(if (i32.le_u (local.get 1) (local.get 2)) (then unreachable))", .valid = true },
        .{ .guard = "(if (i32.eqz (i32.lt_u (local.get 2) (local.get 1))) (then unreachable))", .valid = true },
        .{ .guard = "(if (i32.gt_u (local.get 2) (local.get 1)) (then unreachable))", .valid = false },
        .{ .guard = "(if (i32.ge_s (local.get 2) (local.get 1)) (then unreachable))", .valid = false },
        .{ .guard = "(if (local.get 3) (then (if (i32.ge_u (local.get 2) (local.get 1)) (then unreachable))))", .valid = false },
        .{ .guard = "(if (i32.ge_u (local.get 3) (local.get 1)) (then unreachable))", .valid = false },
        .{ .guard = "(if (i32.ge_u (local.get 2) (local.get 1)) (then unreachable)) (local.set 2 (local.get 3))", .valid = false },
    };
    for (cases) |c| {
        const wat = try std.fmt.allocPrint(a,
            \\(module (memory 1)
            \\ (func $element (param i32 i32 i32 i32) (result i32)
            \\   {s}
            \\   (i32.add (local.get 0) (i32.shl (local.get 2) (i32.const 3))))
            \\ (func $read (param i32 i32 i32 i32) (local i32)
            \\   (local.set 4 (call $element (local.get 0) (local.get 1) (local.get 2) (local.get 3)))
            \\   (drop (i32.load offset=4 (local.get 4)))
            \\   (drop (i32.load offset=5 (local.get 4))))
            \\ (func (export "run") (param i32 i32)
            \\   (call $read (global.get $long) (i32.const 8) (local.get 0) (local.get 1))
            \\   (call $read (global.get $short) (i32.const 2) (local.get 0) (local.get 1))))
        , .{c.guard});
        const r = try checkedStorage(a,
            \\wat.array(subject, "$long", "0", 64, "i32", 16);
            \\wat.array(subject, "$short", "0", 512, "i32", 4);
        , wat);
        try std.testing.expectEqual(c.valid, r.sites.items[0].live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
    }
}

test "returned addresses preserve non-power-of-two record boundaries across calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 512, "i64", 16, 15);
    ,
        \\(module (memory 1)
        \\ (func $row (param $i i32) (result i32)
        \\   (if (i32.ge_u (local.get $i) (i32.const 15)) (then unreachable))
        \\   (i32.add (global.get $rows) (i32.mul (local.get $i) (i32.const 120))))
        \\ (func (export "write") (param $i i32)
        \\   (memory.fill (call $row (local.get $i)) (i32.const 0) (i32.const 120))
        \\   (i32.store offset=116 (call $row (local.get $i)) (i32.const 0))
        \\   (i32.store offset=117 (call $row (local.get $i)) (i32.const 0)))
        \\ (func (export "wrapped") (param $i i32) (local $p i32)
        \\   (local.set $p (i32.add (global.get $rows) (i32.mul (local.get $i) (i32.const 120))))
        \\   (if (i32.gt_u (i32.sub (local.get $p) (i32.const 512)) (i32.const 1800)) (then unreachable))
        \\   (memory.fill (local.get $p) (i32.const 0) (i32.const 120))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(4, sites.len);
    try std.testing.expectEqual(120, sites[0].congruence.?.stride);
    try std.testing.expectEqual(32, sites[0].congruence.?.residue);
    try std.testing.expect(sites[0].live_allocation and sites[1].live_allocation);
    // The third access stays in the array but enters the next record.
    try std.testing.expect(!sites[2].live_allocation);
    // A range check on the product does not rule out a prior wrap.
    try std.testing.expect(sites[3].congruence == null and !sites[3].live_allocation);
}

test "record fields can be certified by a common divisor of two strides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 516, "i32", 16, 5);
        \\wat.array(subject, "$packed", "0", 900, "i8", 16, 15);
        \\wat.access(subject, "$rows.i32.load.0", "$rows", "i32.load", "0", 0);
        \\wat.access(subject, "$rows.i32.load.1", "$rows", "i32.load", "0", 1);
        \\wat.access(subject, "$rows.i64.load.0", "$rows", "i64.load", "0", 0);
        \\wat.access(subject, "$rows.i32.load.68", "$rows", "i32.load", "0", 68);
        \\wat.access(subject, "$packed.i32.load.1", "$packed", "i32.load", "0", 1);
        \\wat.access(subject, "$packed.i32.load.2", "$packed", "i32.load", "0", 2);
    ,
        \\(module (memory 1)
        \\ (func (export "read") (param $i i32) (local $p i32)
        \\   (local.set $p (i32.and (local.get $i) (i32.const 252)))
        \\   (drop (call $rows.i32.load.0 (local.get $p)))
        \\   (drop (call $rows.i32.load.1 (local.get $p)))
        \\   (drop (call $rows.i64.load.0 (local.get $p)))
        \\   (drop (call $rows.i32.load.68 (local.get $p)))
        \\   (local.set $p (i32.mul (i32.and (local.get $i) (i32.const 15)) (i32.const 10)))
        \\   (drop (call $packed.i32.load.1 (local.get $p)))
        \\   (drop (call $packed.i32.load.2 (local.get $p)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(6, sites.len);
    // A four-byte step always stays aligned in a twenty-byte record.
    // Misalignment, excessive width and leaving the array are independent.
    try std.testing.expect(sites[0].live_allocation);
    for (sites[1..4]) |site| try std.testing.expect(!site.live_allocation);
    // Ten-byte steps visit positions 0, 10 and 5 in a fifteen-byte record.
    try std.testing.expect(sites[4].live_allocation and !sites[5].live_allocation);
}

test "record position cannot be inferred from one incoming edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 508, "i32", 16, 5);
    ,
        \\(module (memory 1)
        \\ (func $mixed (param $p i32) (drop (i64.load offset=12 (local.get $p))))
        \\ (func $literal (param $p i32) (drop (i32.load (local.get $p))))
        \\ (func (export "visit") (param $n i32) (local $at i32)
        \\   (call $mixed (global.get $rows))
        \\   (call $mixed (i32.add (global.get $rows) (i32.const 24)))
        \\   (call $literal (global.get $rows))
        \\   (call $literal (i32.const 508))
        \\   (local.set $at (global.get $rows))
        \\   (loop $more
        \\     (drop (i64.load offset=12 (local.get $at)))
        \\     (local.set $at (i32.add (local.get $at) (i32.const 24)))
        \\     (br_if $more (i32.lt_u (local.get $at) (i32.const 788))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| try std.testing.expect(!site.live_allocation);
}

test "linked record arrays require a complete field in every possible row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 12, "i32", 32, 8);
        \\wat.access(subject, "$rows.i32.load.28", "$rows", "i32.load", "0", 28);
        \\wat.access(subject, "$rows.i32.load.29", "$rows", "i32.load", "0", 29);
        \\wat.access(subject, "$rows.i64.load.24", "$rows", "i64.load", "0", 24);
        \\wat.access(subject, "$rows.i64.load.26", "$rows", "i64.load", "0", 26);
    ,
        \\(module (memory 1 1)
        \\ (func $offset (param $i i32) (result i32)
        \\   (i32.shl (i32.and (local.get $i) (i32.const 15)) (i32.const 5)))
        \\ (func (export "read") (param $i i32) (local $p i32)
        \\   (local.set $p (call $offset (local.get $i)))
        \\   (drop (call $rows.i32.load.28 (local.get $p)))
        \\   (drop (call $rows.i32.load.29 (local.get $p)))
        \\   (drop (call $rows.i32.load.28 (i32.add (local.get $p) (i32.and (local.get $i) (i32.const 1)))))
        \\   (drop (call $rows.i64.load.24 (i32.const 32)))
        \\   (drop (call $rows.i64.load.26 (i32.const 32)))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    try std.testing.expectEqual(32, r.static_objects[0].record_bytes);
    try std.testing.expectEqual(1024, r.static_objects[0].bytes);
    for (r.sites.items, [_]bool{ true, false, false, true, false }) |site, ok| {
        try std.testing.expectEqual(ok, site.live_allocation);
        try std.testing.expectEqual(ok, site.static_extent != null);
    }
}

test "physical bounds can follow a repeated predicate but not a reassigned slot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1) (func (export "run") (param $p i32) (param $q i32)
        \\ (param $flag i32) (param $next i32)
        \\ (if (local.get $flag)
        \\   (then (drop (i32.load (local.get $p))))
        \\   (else (drop (i32.load (local.get $q)))))
        \\ (if (local.get $flag)
        \\   (then (drop (i32.load (local.get $p))))
        \\   (else (drop (i32.load (local.get $q)))))
        \\ (local.set $flag (local.get $next))
        \\ (if (local.get $flag) (then (drop (i32.load (local.get $p)))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    try std.testing.expect(sites[2].status == .dominated and sites[3].status == .dominated);
    try std.testing.expect(sites[4].status == .unproven);
}

test "SSA keeps distinct tuple slots on both sides of a conditional join" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $pair (param i32) (result i32 i32)
        \\   (local.get 0) (i32.and (local.get 0) (i32.const 31)))
        \\ (func (export "run") (param i32 i32) (local i32 i32)
        \\   (call $pair (local.get 0)) (local.set 3) (local.set 2)
        \\   (if (local.get 1) (then (local.set 3 (i32.const 63))))
        \\   (drop (i32.load (local.get 3)))
        \\   (drop (i32.load (local.get 2)))))
    , &.{});
    try std.testing.expectEqual(63, r.sites.items[0].address_max);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "fill repetitions, clipped copy and assembled little endian fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $x i32)
        \\  (memory.fill (i32.const 100) (i32.const 257) (i32.const 40000))
        \\  (drop (i32.load (i32.load16_u (i32.const 40098))))
        \\  (drop (i32.load (i32.load (i32.const 40098))))
        \\  (memory.copy (i32.const 32) (i32.const 100) (i32.const 2))
        \\  (drop (i32.load (i32.load16_u (i32.const 32))))
        \\  (drop (i32.load (i32.load (i32.const 32))))
        \\  (i32.store8 (i32.const 250) (local.get $x))
        \\  (drop (i32.load (i32.load (i32.const 248))))
        \\  (i32.store16 (local.get $x) (i32.const 42))
        \\  (i32.store16 offset=2 (local.get $x) (i32.const 0))
        \\  (drop (i32.load (i32.load (local.get $x))))))
    , &.{});
    const sites = report.sites.items;
    try std.testing.expectEqual(257, sites[2].address_max);
    try std.testing.expect(sites[4].status == .unproven);
    try std.testing.expectEqual(257, sites[8].address_max);
    try std.testing.expect(sites[10].status == .unproven);
    try std.testing.expect(sites[13].status == .unproven);
    try std.testing.expectEqual(42, sites[17].address_max);
}

test "a loop reuses a field only after checking transitive writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\(func $write (param i32)
        \\  (i32.store8
    ;
    const suffix =
        \\ (local.get 0) (i32.const 1)))
        \\(func $run (export "run") (param $base i32) (param $n i32) (local $p i32)
        \\  (i32.store (local.get $base) (i32.const 24))
        \\  (loop
        \\    (drop (i32.load (local.get $p)))
        \\    (local.set $p (i32.load (local.get $base)))
        \\    (call $write (local.get $base))
        \\    (br_if 0 (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    ;
    const safe = try checkedModule(arena.allocator(), prefix ++ " offset=4" ++ suffix, &.{});
    const alias = try checkedModule(arena.allocator(), prefix ++ " offset=3" ++ suffix, &.{});
    const unknown = std.math.maxInt(u32);
    try std.testing.expectEqualStrings("i32.load", safe.sites.items[1].instruction);
    try std.testing.expectEqual(24, safe.sites.items[1].address_max);
    try std.testing.expectEqual(unknown, alias.sites.items[1].address_max);
    try std.testing.expect(alias.sites.items[1].status == .unproven);
}

test "a write after a field guard invalidates its postcondition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $inspect (param $record i32)
        \\  (if (i32.gt_u (i32.load (local.get $record)) (i32.const 64)) (then unreachable)) (i32.store (local.get $record) (i32.const -1)))
        \\(func $run (export "run") (param $p i32)
        \\  (call $inspect (local.get $p))
        \\  (drop (i32.load (i32.load (local.get $p))))))
    , &.{});
    var last: ?usize = null;
    for (r.sites.items, 0..) |site, i| {
        if (std.mem.eql(u8, site.function, "$run")) last = i;
    }
    const access = r.sites.items[last orelse return error.MissingAccess];
    try std.testing.expect(access.status == .unproven);
}

test "a returned field agrees with the next read of that location" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $read (param i32) (result i32) (i32.load (local.get 0)))
        \\(func $run (export "run") (param i32)
        \\ (drop (i32.load (i32.sub (call $read (local.get 0)) (i32.load (local.get 0)))))))
    , &.{});
    var last: ?usize = null;
    for (r.sites.items, 0..) |site, i| {
        if (std.mem.eql(u8, site.function, "$run")) last = i;
    }
    const access = r.sites.items[last orelse return error.MissingAccess];
    try std.testing.expectEqual(0, access.address_max);
}

test "integer fields survive calls and joins only on agreeing paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $write (param i32 i32)
        \\  (if (local.get 1)
        \\   (then (i32.store offset=4 (local.get 0) (i32.const 240)))
        \\   (else (i32.store offset=4 (local.get 0) (i32.const 128))))
        \\  (return))
        \\ (func $read (param i32)
        \\  (drop (i32.load (i32.load offset=4 (local.get 0)))))
        \\ (func (export "run") (param i32 i32)
        \\  (call $write (local.get 0) (local.get 1))
        \\  (call $read (local.get 0))
        \\  (drop (i32.load (i32.load offset=4 (local.get 0))))
        \\  (if (local.get 1)
        \\   (then (i32.store8 offset=7 (local.get 0) (i32.const 1))))
        \\  (drop (i32.load (i32.load offset=4 (local.get 0))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(240, sites[1].address_max);
    try std.testing.expectEqual(240, sites[sites.len - 1].address_max);
    try std.testing.expect(sites[1].independent and sites[sites.len - 1].independent);
    try std.testing.expect(!sites[4].independent);
}

test "branch tables recover conditional pages through returned values and merge repeated labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0 4)
        \\ (global $state (mut i32) (i32.const 0))
        \\ (func (export "init")
        \\  (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\  (global.set $state (i32.const 5)))
        \\ (func $read (param i32) (result i32)
        \\  (if (local.get 0) (then (return (i32.const 6))))
        \\  (global.get $state))
        \\ (func (export "dispatch") (param i32)
        \\  (block $other (block $ready
        \\   (br_table $ready $other (i32.sub (call $read (local.get 0)) (i32.const 5))))
        \\   (drop (i32.load (i32.const 65532))) (return))
        \\  (drop (i32.load (i32.const 0))))
        \\ (func (export "merged") (param i32)
        \\  (block $other (block $both
        \\   (br_table $both $both $other (i32.sub (call $read (local.get 0)) (i32.const 5))))
        \\   (drop (i32.load (i32.const 0))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    for (r.sites.items[1..]) |site| try std.testing.expect(!site.independent);
}

test "byte cells survive writes to independent array fields only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param i32 i32 i32)
        \\   (i32.store16 (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 3))) (i32.const 11))
        \\   (i32.store16 offset=2 (i32.add (local.get 0) (i32.mul (local.get 2) (i32.const 8))) (i32.const 22))
        \\   (drop (i32.load8_u (i32.load16_u (i32.add (i32.mul (local.get 1) (i32.const 8)) (local.get 0)))))
        \\   (i32.store16 offset=1 (i32.add (local.get 0) (i32.mul (local.get 2) (i32.const 8))) (local.get 2))
        \\   (drop (i32.load8_u (i32.load16_u (i32.add (i32.mul (local.get 1) (i32.const 8)) (local.get 0)))))))
    , &.{});
    try std.testing.expectEqual(11, r.sites.items[3].address_max);
    try std.testing.expect(r.sites.items[6].address_max > 11);
}

test "bulk transfers may cover a fixed sequence of complete records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 1024, "i8", 4, 4);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param i32)
        \\   (memory.fill (global.get $rows) (i32.const 0) (i32.const 16))
        \\   (memory.fill (global.get $rows) (i32.const 0) (i32.const 15))
        \\   (memory.fill (global.get $rows) (i32.const 0) (select (i32.const 16) (i32.const 15) (local.get 0)))
        \\   (memory.fill (i32.add (global.get $rows) (i32.const 1)) (i32.const 0) (i32.const 16))
        \\   (drop (v128.load (global.get $rows)))
        \\   (memory.fill (global.get $rows) (i32.const 0) (i32.const 12))
        \\   (memory.fill (i32.add (global.get $rows) (i32.const 4)) (i32.const 0) (i32.const 8))
        \\   (memory.fill (i32.add (global.get $rows) (i32.const 1)) (i32.const 0) (i32.const 8))
        \\   (memory.fill (i32.add (global.get $rows) (i32.const 4)) (i32.const 0) (i32.const 9))
        \\   (memory.fill (i32.add (global.get $rows) (i32.const 12)) (i32.const 0) (i32.const 8))
        \\   (memory.fill (global.get $rows) (i32.const 0) (select (i32.const 8) (i32.const 7) (local.get 0)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(11, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(sites[0].static_extent != null);
    try std.testing.expectEqual(16, sites[2].width_max);
    for (sites[1..5]) |s| try std.testing.expect(!s.live_allocation);
    for (sites[5..7]) |s| try std.testing.expect(s.live_allocation);
    for (sites[7..]) |s| try std.testing.expect(!s.live_allocation);
}

test "a scaled index recovers a whole record larger than the residue domain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$rows", "0", 1024, "i8", 5, 128);
    ,
        \\(module (memory 1)
        \\ (func $write (param $i i32)
        \\   (memory.fill (i32.add (global.get $rows) (i32.shl (local.get $i) (i32.const 2))) (i32.const 0) (i32.const 128))
        \\   (memory.fill (i32.add (global.get $rows) (i32.shl (local.get $i) (i32.const 1))) (i32.const 0) (i32.const 128)))
        \\ (func (export "run") (param i32)
        \\   (call $write (i32.and (local.get 0) (i32.const 96)))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a batch guard covers the full vector across records only without wrap" {
    const Case = struct {
        cmp: []const u8 = "gt_u",
        advance: []const u8 = "4",
        offset: []const u8 = "0",
        index: []const u8 = "(i32.and (local.get $i) (i32.const 63))",
        ok: bool = false,
    };
    for ([_]Case{
        .{ .ok = true },
        .{ .advance = "3" },
        .{ .advance = "3", .cmp = "ge_u", .ok = true },
        .{ .offset = "1" },
        .{ .offset = "1", .advance = "5", .ok = true },
        .{ .cmp = "lt_u" },
        .{ .index = "(local.get $i)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $at (param i32 i32) (result i32) (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
            \\ (func $visit (param $p i32) (param $n i32) (param $i i32)
            \\   (if (i32.
            ,
            case.cmp,
            " (i32.add (local.get $i) (i32.const ",
            case.advance,
            ")) (local.get $n)) (then return))",
            " (drop (v128.load offset=",
            case.offset,
            " (call $at (local.get $p) (local.get $i)))))",
            \\ (func (export "run") (param $x i32) (param $i i32) (local $n i32) (local $p i32)
            \\   (local.set $n (i32.add (i32.and (local.get $x) (i32.const 31)) (i32.const 8)))
            \\   (local.set $p (i32.add (global.get $base) (i32.const 64)))
            \\   (call $check (local.get $p) (i32.shl (local.get $n) (i32.const 2)))
            \\   (call $visit (local.get $p) (local.get $n)
            ,
            case.index,
            ")))",
        });
        const r = try checkedStorage(a, flexLayout, body);
        try std.testing.expectEqual(case.ok, r.sites.items[0].flex_extents.len != 0);
    }
}

test "consecutive variable slots preserve their exact SSA boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func (export "run") (param $n i32) (param $m i32) (local $b i32) (local $c i32)
        \\   (local.set $b (i32.add (global.get $base) (local.get $n)))
        \\   (local.set $c (i32.add (local.get $n) (local.get $b)))
        \\   (call $check (local.get $c) (local.get $n))
        \\   (memory.fill (global.get $base) (i32.const 0) (local.get $n))
        \\   (memory.fill (local.get $b) (i32.const 1) (local.get $n))
        \\   (memory.fill (local.get $c) (i32.const 2) (local.get $n))
        \\   (memory.fill (local.get $b) (i32.const 3) (local.get $m))
        \\   (call $resize (i32.const 1))
        \\   (memory.fill (local.get $c) (i32.const 0) (local.get $n))))
    );
    try std.testing.expectEqual(5, r.sites.items.len);
    for (r.sites.items[0..3], 0..) |site, i| {
        try std.testing.expectEqual(1, site.flex_extents.len);
        try std.testing.expectEqual(3, site.flex_extents[0].slots);
        try std.testing.expectEqual(i, site.flex_extents[0].slot.?);
    }
    for (r.sites.items[3..]) |site| try std.testing.expectEqual(0, site.flex_extents.len);
}

test "variable slots reject skewed strides, stale placements and rebinds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "(call $check (local.get 2) (local.get 1))",
        "(call $check (local.get 2) (local.get 0)) (call $another)",
        "(call $check (local.get 2) (local.get 0)) (global.set $base (i32.const 320))",
        "(call $check (i32.add (local.get 2) (local.get 1)) (local.get 0))",
    }) |setup| {
        const body = try std.mem.concat(arena.allocator(), u8, &.{
            flexModule,
            \\ (func $another (call $check (global.get $base) (i32.const 2)))
            \\ (func (export "run") (param i32 i32) (local i32)
            \\   (local.set 2 (i32.add (global.get $base) (local.get 0)))
            ,
            setup,
            " (memory.fill (local.get 2) (i32.const 0) (local.get 0))))",
        });
        const r = try checkedStorage(arena.allocator(), flexLayout, body);
        try std.testing.expectEqual(0, r.sites.items[0].flex_extents.len);
    }
}

test "a checked last slot alone cannot rule out carry in earlier additions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = flexModule ++
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\   (local.set $p (i32.add (global.get $base) (local.get $n)))
        \\   (local.set $p (i32.add (local.get $p) (local.get $n)))
        \\   (local.set $p (i32.add (local.get $p) (local.get $n)))
        \\   (call $check (local.get $p) (local.get $n))
        \\   (memory.fill (global.get $base) (i32.const 0) (local.get $n))))
    ;
    const small = try checkedStorage(a, flexLayout, body);
    try std.testing.expectEqual(1, small.sites.items[0].flex_extents.len);
    try std.testing.expectEqual(4, small.sites.items[0].flex_extents[0].slots);
    const memory = try std.mem.replaceOwned(u8, a, body, "(memory 1 4)", "(memory 1 32767)");
    const large = try checkedStorage(a, flexLayout, try std.mem.replaceOwned(u8, a, memory, "262144", "2147418112"));
    try std.testing.expectEqual(0, large.sites.items[0].flex_extents.len);
}

test "linear address differences distinguish backward wrap and distinct input slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\ (module (memory 1 32)
        \\ (func (export "run") (param $x i32) (param $i i32) (param $j i32)
        \\  (drop (i32.load offset=16 (i32.add (local.get $x) (i32.shl (local.get $i) (i32.const 2)))))
        \\  (drop (i32.load (i32.add (i32.mul (local.get $i) (i32.const 4)) (i32.add (local.get $x) (i32.const 16)))))
        \\  (drop (i32.load (i32.add (i32.mul (local.get $i) (i32.const 4)) (i32.sub (local.get $x) (i32.const 1)))))
        \\  (drop (i32.load (i32.add (i32.mul (local.get $j) (i32.const 4)) (local.get $x))))))
    , &.{});
    try std.testing.expectEqual(.dominated, r.sites.items[1].status);
    try std.testing.expectEqual(.unproven, r.sites.items[2].status);
    try std.testing.expectEqual(.unproven, r.sites.items[3].status);
}

test "a loop may index a complete word table but not a hole or a partial overwrite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(i32.store offset=4 (local.get 0) (i32.const 8))", "", "(i32.store offset=4 (local.get 0) (i32.const 8)) (i32.store8 offset=6 (local.get 0) (i32.const 7))" }, 0..) |middle, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "lookup") (param i32) (local i32)
            \\   (local.set 0 (i32.and (local.get 0) (i32.const 1023)))
            \\   (i32.store (local.get 0) (i32.const 4))
        ++ middle ++
            \\   (i32.store offset=8 (local.get 0) (i32.const 12))
            \\   (loop $again
            \\     (drop (i32.load (i32.load (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))))
            \\     (br_if $again (i32.lt_u (local.tee 1 (i32.add (local.get 1) (i32.const 1))) (i32.const 3))))))
        , &.{});
        const last = r.sites.items[r.sites.items.len - 1];
        try std.testing.expectEqual(i == 0, last.independent);
        if (i != 0) try std.testing.expectEqual(.unproven, last.status);
    }
}

test "a strided table covers only its own lanes and retains distinct value ranges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try checkTableProbe(a, .{ .shift = "3", .field = "4" }, true);
    try checkTableProbe(a, .{ .shift = "3", .field = "4", .lookup_field = "0" }, false);
    try checkTableProbe(a, .{ .shift = "3", .lookup_shift = "2" }, false);
    const other =
        \\(loop $other
        \\  (i32.store offset=4 (i32.add (local.get $base) (i32.shl (local.get $j) (i32.const 3)))
        \\    (i32.add (local.get $j) (i32.const 65536)))
        \\  (br_if $other (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (i32.const 256))))
    ;
    try checkTableProbe(a, .{ .shift = "3", .before = other }, true);
    try checkTableProbe(a, .{ .shift = "3", .before = other, .lookup_field = "4" }, false);
}

test "a second update to the same indexed cell cannot reuse the initial table bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // For key 255 the first increment fits and the second crosses the page.
    const updates =
        \\(loop $again
        \\  (i32.store (local.get $p) (i32.add (i32.load (local.get $p)) (i32.const 1)))
        \\  (br_if $again (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (i32.const 2))))
    ;
    try checkTableProbe(arena.allocator(), .{ .value_base = "65276", .after = updates }, false);
}

test "a copied table keeps only complete lanes and joins both paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "1024", "1023" }, 0..) |bytes, n| {
        const copy =
            \\(memory.copy (i32.add (local.get $base) (i32.const 4096)) (local.get $base)
        ++ "(i32.const " ++ bytes ++ "))" ++
            \\(local.set $p (i32.add (local.get $p) (i32.const 4096)))
        ;
        try checkTableProbe(a, .{ .after = copy }, n == 0);
    }
    const damage =
        \\(if (local.get $key) (then (i32.store8 offset=1023 (local.get $base) (i32.const 1))))
    ;
    try checkTableProbe(a, .{ .after = damage }, false);
}

test "a counted record store distinguishes repetitions, field offsets and holes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The loop consumes two index units per record. A write three bytes
    // into the next record overlaps even though the loop body is straight.
    inline for (.{ "4", "8", "3", "15", "4", "4" }, .{ "0", "0", "0", "0", "4", "0" }, .{ "512", "511", "512", "512", "512", "510" }, 0..) |sibling, field, count, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "records") (param $base i32) (param $key i32)
            \\   (local $i i32) (local $p i32)
            \\   (local.set $base (i32.and (local.get $base) (i32.const 4092)))
            \\   (loop $init
            \\     (local.set $p (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 6))))
            \\     (i32.store (local.get $p) (i32.add (i32.const 1024) (local.get $i)))
        ++ "(i32.store8 offset=" ++ sibling ++
            \\       (local.get $p) (i32.const 255))
            \\     (br_if $init (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 2)))
        ++ "(i32.const " ++ count ++ "))))" ++
            \\   (local.set $p (i32.add (local.get $base)
            \\     (i32.mul (i32.const 12) (i32.and (local.get $key) (i32.const 255)))))
        ++ "(drop (i32.load (i32.load offset=" ++ field ++ " (local.get $p))))))", &.{});
        const use = r.sites.items[r.sites.items.len - 1];
        try std.testing.expectEqual(k < 2, use.independent);
        if (k >= 2) try std.testing.expectEqual(.unproven, use.status);
    }
}

test "bounded forward and reverse writes preserve only untouched record fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "0", "4" }, .{ "3", "3", "4" }, 0..) |offset, count, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func $paint (param $base i32) (param $start i32) (param $end i32)
            \\   (local $count i32) (local $i i32) (local $p i32)
            \\   (local.set $count (i32.sub (local.get $end) (local.get $start)))
            \\   (if (i32.ge_u (i32.sub (local.get $count) (i32.const 1))
        ++ "        (i32.const " ++ count ++ ")) (then unreachable))" ++
            \\   (local.set $i (local.get $start))
            \\   (local.set $p (local.get $base))
            \\   (loop $up
            \\     (i32.store (local.get $p) (i32.const 0))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
            \\     (br_if $up (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $end))))
            \\   (loop $down
            \\     (local.set $p (i32.sub (local.get $p) (i32.const 4)))
            \\     (i32.store (local.get $p) (i32.const -1))
            \\     (br_if $down (i32.ne (local.get $p) (local.get $base)))))
            \\ (func (export "run") (param $base i32) (param $key i32) (param $a i32) (param $b i32)
            \\   (local $i i32) (local $p i32)
            \\   (local.set $base (i32.and (local.get $base) (i32.const 2047)))
            \\   (loop $fill
            \\     (local.set $p (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 4))))
            \\     (i32.store (local.get $p) (i32.add (i32.and (local.get $i) (i32.const 255)) (i32.const 4096)))
        ++ "     (call $paint (i32.add (local.get $p) (i32.const " ++ offset ++ ")) (local.get $a) (local.get $b))" ++
            \\     (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 256))))
            \\   (drop (i32.load offset=12 (i32.load (i32.add (local.get $base)
            \\     (i32.shl (i32.and (local.get $key) (i32.const 255)) (i32.const 4))))))))
        , &.{});
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 12) {
            checked = true;
            try std.testing.expectEqual(k == 0, site.independent);
            if (k != 0) try std.testing.expectEqual(.unproven, site.status);
        };
        try std.testing.expect(checked);
    }
}

test "shared readers retain non-power-of-two row sizes through a stride helper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$a", "0", 516, "i8", 4, 30);
        \\wat.array(subject, "$b", "0", 952, "i8", 4, 24);
    ,
        \\(module (memory 1)
        \\ (func $at (param $p i32) (param $step i32) (param $row i32) (result i32)
        \\   (i32.add (local.get $p) (i32.mul (local.get $row) (local.get $step))))
        \\ (func $read (param $p i32)
        \\   (drop (v128.load offset=8 (local.get $p)))
        \\   (drop (v128.load offset=9 (local.get $p))))
        \\ (func (export "run") (param $row i32)
        \\   (local.set $row (i32.and (local.get $row) (i32.const 3)))
        \\   (call $read (call $at (global.get $a) (i32.const 30) (local.get $row)))
        \\   (call $read (call $at (global.get $b) (i32.const 24) (local.get $row)))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expectEqual(2, sites[0].static_alternatives.len);
    try std.testing.expect(!sites[1].live_allocation);
}

test "an indexed alternative borrows from every producing activation unless one escapes" {
    for ([_]bool{ false, true }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.array(subject, "$first", "0", 64, "i32", 4);
            \\wat.array(subject, "$second", "0", 256, "i32", 4);
        , try std.mem.concat(a, u8, &.{
            \\(module (memory 1) (global $saved (mut i32) (i32.const 0))
            \\ (func $get (param $p i32) (param $i i32)
            \\   (drop (i32.load (i32.add (i32.and (local.get $i) (i32.const 12)) (local.get $p)))))
            \\ (func $left (param $i i32)
            \\   (call $get (global.get $first) (local.get $i)))
            \\ (func $right (param $i i32) (local $base i32)
            \\   (local.set $base (global.get $second))
            \\   (call $get (local.get $base) (local.get $i))
            ,
            if (publish) "(global.set $saved (local.get $base))" else "",
            \\ )
            \\ (func (export "run") (param $i i32) (call $left (local.get $i)) (call $right (local.get $i))))
        }));
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(2, site.static_alternatives.len);
        try std.testing.expectEqual(if (publish) @as(usize, 0) else 2, site.reference_owners.len);
        try std.testing.expectEqual(site.reference_owners.len, site.borrows.len);
    }
}

test "an early return narrows a shared index only in the invocation selecting it" {
    for ([_]bool{ false, true }) |unknown| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedStorage(a,
            \\wat.array(subject, "$small", "0", 64, "i32", 4);
            \\wat.array(subject, "$large", "0", 256, "i32", 10);
        , try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $last (param $compact i32) (result i32)
            \\   (if (local.get $compact) (then (return (i32.const 12))))
            \\   (i32.const 36))
            \\ (func $read (param $base i32) (param $flag i32)
            \\   (drop (i32.load (i32.add (local.get $base) (call $last (local.get $flag))))))
            \\ (func (export "run") (param $flag i32)
            \\   (call $read (global.get $small)
            ,
            if (unknown) "(local.get $flag)" else "(i32.const 1)",
            \\ )
            \\   (call $read (global.get $large) (i32.const 0))))
        }));
        const site = r.sites.items[0];
        try std.testing.expectEqual(!unknown, site.live_allocation);
        if (!unknown) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}

test "a bounded family of calls checks the last array as well as the first" {
    for ([_]bool{ false, true }) |outside| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Keep the same two roots across a large fan-in. Each call
        // forwards its chosen base through the same chain of helpers.
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a,
            \\(module (memory 1)
            \\ (func $identity (param i32) (result i32) (local.get 0))
            \\ (func $read (param $p i32) (param $i i32) (param $enable i32)
            \\   (if (local.get $enable) (then (drop (i32.load
        );
        for (0..12) |_| try body.appendSlice(a, "(call $identity ");
        try body.appendSlice(a, "(i32.add (local.get $p) (local.get $i))");
        for (0..12) |_| try body.append(a, ')');
        try body.appendSlice(a,
            \\ )))))
            \\ (func (export "run") (param $flag i32) (local $a i32) (local $b i32)
            \\   (local.set $a (global.get $first))
            \\   (local.set $b (global.get $second))
        );
        for (0..48) |_| {
            try body.appendSlice(a, "(call $read (local.get $a) (i32.const 12) (local.get $flag))");
            try body.appendSlice(a, "(call $read (local.get $b) (i32.const 36) (local.get $flag))");
        }
        try body.appendSlice(a, "(call $read (local.get $a) (i32.const ");
        try body.appendSlice(a, if (outside) "16" else "8");
        try body.appendSlice(a, ") (local.get $flag))))");
        const r = try checkedStorage(a,
            \\wat.array(subject, "$first", "0", 64, "i32", 4);
            \\wat.array(subject, "$second", "0", 256, "i32", 10);
        , body.items);
        const site = r.sites.items[0];
        try std.testing.expectEqual(!outside, site.live_allocation);
        if (!outside) try std.testing.expectEqual(2, site.static_alternatives.len);
    }
}
