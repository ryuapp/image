const std = @import("std");
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a conditional write invalidates the previous straight-line definition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $x i32) (local $i i32) (local $a i32)
        \\ (loop
        \\  (drop (i32.load (local.get $a)))
        \\  (local.set $i (i32.const 1))
        \\  (if (local.get $x) (then (local.set $i (local.get $x))))
        \\  (local.set $a (i32.mul (local.get $i) (i32.const 16)))
        \\  (br_if 0 (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].status == .unproven);
}

test "nested signed sweeps compose exclusive strides and reject extra writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (func (export "run") (param $flag i32)
        \\ (local $ptr i32) (local $x i32) (local $y i32)
        \\ (local.set $ptr (i32.const 65500))
        \\ (local.set $y (i32.const -1))
        \\ (loop $outer
        \\  (local.set $x (i32.const -1))
        \\  (loop $inner
        \\   (drop (i32.load (local.get $ptr)))
        \\   (if (local.get $flag)
        \\    (then (local.set $ptr (i32.add (local.get $ptr) (i32.const 4))))
        \\    (else (local.set $ptr (i32.add (local.get $ptr) (i32.const 2)))))
    ;
    const suffix =
        \\   (if (i32.lt_s (local.get $x) (i32.const 1)) (then
        \\    (local.set $x (i32.add (local.get $x) (i32.const 1))) (br $inner))))
        \\  (if (i32.lt_s (local.get $y) (i32.const 1)) (then
        \\   (local.set $y (i32.add (local.get $y) (i32.const 1))) (br $outer))))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ suffix, &.{});
    try std.testing.expect(r.sites.items[0].independent);
    inline for (.{
        "(local.set $ptr (i32.add (local.get $ptr) (i32.const 1)))",
        "(br_if $inner (local.get $flag))",
        "(local.set $x (i32.const -1))",
    }) |extra| {
        const changed = try checkedModule(arena.allocator(), prefix ++ extra ++ suffix, &.{});
        try std.testing.expect(!changed.sites.items[0].independent);
    }
}

test "stored parameter expressions must agree across every returning edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const head =
        \\(module (memory 1) (global $g (mut i32) (i32.const 0))
        \\ (func $store (param i32)
    ;
    const tail =
        \\  (global.set $g (i32.add (local.get 0) (i32.const 8)))
        \\  (i32.store (i32.const 20) (i32.add (local.get 0) (i32.const 12))))
        \\ (func $run (export "run") (param i32)
        \\  (call $store (local.get 0))
        \\  (drop (i32.load (i32.sub (global.get $g) (local.get 0))))
        \\  (drop (i32.load (i32.sub (i32.load (i32.const 20)) (local.get 0))))))
    ;
    for ([_]bool{ true, false }) |definite| {
        const src = if (definite) head ++ tail else head ++ "(if (local.get 0) (then (return)))" ++ tail;
        const r = try checkedModule(arena.allocator(), src, &.{});
        var n: usize = 0;
        for (r.sites.items) |site| {
            if (!std.mem.eql(u8, site.function, "$run") or site.address_max == 20) continue;
            try std.testing.expectEqual(definite, site.independent);
            if (definite) try std.testing.expectEqual(@as(u32, if (n == 0) 8 else 12), site.address_max);
            n += 1;
        }
        try std.testing.expectEqual(2, n);
    }
}

test "scalar page cases preserve distinct states and meet every overflow writer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const writers = comptime blk: {
        @setEvalBranchQuota(50000);
        var text: []const u8 = "";
        for (1..71) |i| {
            const guard = if (i == 31 or i == 66)
                "(if (i32.eq (memory.grow (i32.const 2)) (i32.const -1)) (then unreachable))"
            else
                "";
            text = text ++ std.fmt.comptimePrint("(func (export \"s{d}\") {s} (global.set $mode (i32.const {d})))", .{ i, guard, i });
        }
        break :blk text;
    };
    const report = try checkedModule(arena.allocator(),
        \\(module (memory 0 4) (global $mode (mut i32) (i32.const 0))
    ++ writers ++
        \\(func $leaf (param i32 i32)
        \\ (if (i32.eq (local.get 0) (i32.const 31)) (then (drop (i32.load (i32.const 131068)))))
        \\ (if (i32.eq (local.get 0) (i32.const 67)) (then (drop (i32.load (i32.const 131068))))))
        \\(func $run (export "run") (param i32)
        \\ (call $leaf (global.get $mode) (local.get 0))))
    , &.{});
    try std.testing.expectEqual(2, report.sites.items.len);
    try std.testing.expect(report.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, report.sites.items[1].status);
}

test "a bulk postcondition is unavailable to its own source and preceding load" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32)
        \\   (drop (i32.load8_u (local.get 0)))
        \\   (memory.copy (local.get 0) (local.get 1) (i32.const 24))
        \\   (block (nop))
        \\   (drop (i32.load offset=20 (local.get 1)))
        \\   (drop (i32.load offset=21 (local.get 1)))))
    , &.{});
    for ([_]usize{ 0, 1, 2, 4 }) |i| try std.testing.expectEqual(.unproven, r.sites.items[i].status);
    try std.testing.expect(!r.sites.items[3].independent and r.sites.items[3].status != .unproven);
}

test "page slack survives transfers between paired words only with checked writers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wat =
        \\(module (memory 1 4)
        \\ (global $x (mut i32) (i32.const 0))
        \\ (global $y (mut i32) (i32.const 0))
        \\ (func $grow (param $n i32)
        \\  (if (i32.lt_u (memory.size) (local.get $n))
        \\   (then (if (i32.eq (memory.grow (i32.sub (local.get $n) (memory.size))) (i32.const -1))
        \\    (then unreachable)))))
        \\ (func $space (param $n i32)
        \\  (call $grow (i32.add (i32.const 1) (i32.gt_u (local.get $n) (i32.const 65504)))))
        \\ (func (export "set") (param $n i32) (param $prefix i32)
        \\  (if (i32.gt_u (local.get $prefix) (i32.const 50000)) (then unreachable))
        \\  (if (i32.gt_u (local.get $n) (i32.const 100000)) (then unreachable))
        \\  (if (i32.lt_u (local.get $n) (global.get $x)) (then unreachable))
        \\  (call $space (i32.add (local.get $prefix) (local.get $n)))
        \\  (global.set $y (i32.sub (local.get $n) (global.get $x))))
        \\ (func (export "move") (param $n i32)
        \\  (if (i32.gt_u (local.get $n) (global.get $y)) (then unreachable))
        \\  (global.set $y (i32.const 0))
        \\  (global.set $x (i32.add (global.get $x) (local.get $n))))
        \\ (func (export "use")
        \\  (memory.fill (i32.const 32) (i32.const 0) (global.get $x))
        \\  (memory.fill (i32.const 33) (i32.const 0) (global.get $x)))
    ;
    const r = try checkedModule(arena.allocator(), wat ++ ")", &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    const extra = try checkedModule(arena.allocator(), wat ++
        \\ (func (export "write") (global.set $y (i32.const 70000))))
    , &.{});
    try std.testing.expect(extra.sites.items[0].status == .unproven);
}

test "only unconditional parameter spans cross calls and computed alignment is not a load hint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $left 0 4) (memory $right 0 4)
        \\ (func (export "run") (param $p i32) (param $q i32) (local $a i32)
        \\  (local.set $a (i32.and (local.get $p) (i32.const -16)))
        \\  (call $touch (local.get $a))
        \\  (drop (v128.load $left (local.get $a)))
        \\  (drop (v128.load $right (local.get $a)))
        \\  (call $maybe (local.get $q))
        \\  (drop (i32.load $left (local.get $q)))
        \\  (drop (v128.load $left (local.get $q))))
        \\ (func $touch (param i32) (drop (i32.load8_u $left (local.get 0))))
        \\ (func $maybe (param i32)
        \\  (if (local.get 0) (then (return)))
        \\  (drop (v128.load $left (local.get 0)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].status == .dominated);
    for (r.sites.items[1..4]) |site| try std.testing.expect(site.status == .unproven);
}

test "little endian subwords extend correctly and wide stores only cache the low word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run")
        \\  (i64.store (i32.const 16) (i64.const 0x12348005))
        \\  (drop (i32.load (i32.load16_u offset=2 (i32.const 16))))
        \\  (drop (i32.load (i32.load8_s offset=1 (i32.const 16))))
        \\  (drop (i32.load (i32.wrap_i64 (i64.load8_u (i32.const 16)))))
        \\  (drop (i32.load (i32.load (i32.const 20))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(0x1234, sites[2].address_max);
    try std.testing.expectEqual(0xffffff80, sites[4].address_max);
    try std.testing.expect(sites[4].status == .unproven);
    try std.testing.expectEqual(5, sites[6].address_max);
    try std.testing.expect(sites[8].status == .unproven);
}

test "transitive store effects distinguish copy destinations from sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory $a 1) (memory $b 1)
        \\ (func $copy (memory.copy $b $a (i32.const 0) (i32.const 0) (i32.const 4)))
        \\ (func $inner (call $copy))
        \\ (func (export "run")
        \\  (i32.store $a (i32.const 0) (i32.const 12))
        \\  (i32.store $b (i32.const 0) (i32.const 24))
        \\  (call $inner)
        \\  (drop (i32.load $a (i32.load $a (i32.const 0))))
        \\  (drop (i32.load $b (i32.load $b (i32.const 0))))))
    , &.{});
    // The source remains unchanged and the destination now holds its copy.
    try std.testing.expectEqual(12, r.sites.items[3].address_max);
    try std.testing.expectEqual(12, r.sites.items[5].address_max);
}

test "transitive writes rebind their base per call and respect half-open intervals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $set (param i32) (i32.store8 offset=8 (local.get 0) (i32.const 2)))
        \\ (func $relay (param i32) (call $set (local.get 0)))
        \\ (func (export "run") (param i32 i32)
        \\  (i32.store offset=4 (local.get 0) (i32.const 32))
        \\  (call $relay (local.get 0))
        \\  (drop (i32.load (i32.load offset=4 (local.get 0))))
        \\  (call $relay (local.get 1))
        \\  (drop (i32.load (i32.load offset=4 (local.get 0))))))
    , &.{});
    try std.testing.expectEqual(32, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[2].independent);
    try std.testing.expect(!r.sites.items[4].independent);
}

test "narrow memory SSA truncates incoming stores and translates the exact copied lane" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 2)
        \\ (func $put (param i32)
        \\   (i32.store16 (local.get 0) (i32.const 65541)))
        \\ (func $use (param i32)
        \\   (drop (i32.load8_u offset=10 (i32.load8_u (local.get 0)))))
        \\ (func (export "run") (param i32)
        \\   (i32.store8 (i32.const 1) (i32.const 259))
        \\   (call $use (i32.const 1))
        \\   (call $put (i32.const 3))
        \\   (memory.copy (i32.const 7) (i32.const 3) (i32.const 2))
        \\   (drop (i32.load8_u offset=20 (i32.load16_u (i32.const 7))))
        \\   (if (local.get 0)
        \\    (then (i32.store8 (i32.const 9) (i32.const 262)))
        \\    (else (i32.store8 (i32.const 9) (i32.const 10))))
        \\   (drop (i32.load8_u offset=30 (i32.load8_u (i32.const 9))))))
    , &.{});
    try std.testing.expect(r.memory_ssa.narrow_forwarded >= 3);
    var seen: usize = 0;
    for (r.sites.items) |site| {
        const expected: u32 = switch (site.offset) {
            10 => 3,
            20 => 5,
            30 => 10,
            else => continue,
        };
        try std.testing.expectEqual(expected, site.address_max);
        seen += 1;
    }
    try std.testing.expectEqual(3, seen);
}

test "memory SSA rejects partial and transformed register copies" {
    inline for (.{ "(i64.load (i32.const 4))", "(i64.xor (i64.load (i32.const 4)) (i64.const 1))" }, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1) (func (export "run")
            \\  (i32.store (i32.const 4) (i32.const 9))
            \\  (i32.store (i32.const 8) (i32.const 11))
            \\  (i64.store (i32.const 32)
        ++ source ++ ")" ++
            \\  (drop (i32.load (i32.const 32)))
            \\  (drop (i32.load (i32.const 38)))))
        , &.{});
        try std.testing.expectEqual(1 - i, r.memory_ssa.forwarded);
        try std.testing.expectEqual(1 + i, r.memory_ssa.may_alias);
    }
}

test "narrow memory SSA rejects a partial definition and widens across truncation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 2)
        \\ (func (export "run") (param i32)
        \\  (i32.store16 (i32.const 1) (i32.const 4))
        \\  (i32.store8 (i32.const 2) (local.get 0))
        \\  (drop (i32.load16_u (i32.const 1)))
        \\  (i32.store8 (i32.const 99) (i32.add (i32.const 255) (i32.and (local.get 0) (i32.const 1))))
        \\  (drop (i32.load8_u (i32.load8_u (i32.const 99))))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.narrow_forwarded);
    try std.testing.expectEqual(0, r.sites.items[5].address_min);
    try std.testing.expectEqual(255, r.sites.items[5].address_max);
}

test "memory SSA joins all entry addresses and needs a whole definition for every one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "(i32.store8 offset=5 (local.get 0) (i32.const 0))" }, 0..) |overwrite, i| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $read (param i32 i32)
            \\   (if (local.get 1) (then (local.set 0 (i32.add (local.get 0) (i32.const 4)))))
            \\   (drop (i32.load offset=8 (i32.load (local.get 0)))))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (local.get 0) (call $take (i32.const 24)))
            \\   (i32.store offset=4 (local.get 0) (call $take (i32.const 12)))
        ++ overwrite ++
            \\   (call $read (local.get 0) (local.get 1))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.caller_forwarded);
        var found = false;
        for (r.sites.items) |site| if (site.offset == 8) {
            found = true;
            try std.testing.expectEqual(i != 0, site.provenance.loaded);
            if (i == 0) {
                try std.testing.expectEqual(12, site.provenance.guaranteed_bytes.?);
                try std.testing.expectEqual(2, site.provenance.sources.len);
            }
        };
        try std.testing.expect(found);
    }
}

test "memory SSA bounds loop entry alternatives only on a proved final comparison" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "2", "3" }, 0..) |bound, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $read (param $p i32) (local $i i32)
            \\   (loop $next
            \\     (drop (i32.load (local.get $p)))
            \\     (local.set $p (i32.add (local.get $p) (i32.const 8)))
            \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        ++ "     (br_if $next (i32.lt_u (local.get $i) (i32.const " ++ bound ++ " )))))" ++
            \\ (func (export "run") (param i32)
            \\   (i32.store (local.get 0) (i32.const 42))
            \\   (i32.store offset=8 (local.get 0) (i32.const 21))
            \\   (call $read (local.get 0))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.caller_forwarded);
    }
}

test "memory SSA pairs reversing passes at every exit without using prior capacities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $base i32) (param $x i32)
        \\   (local $i i32) (local $end i32) (local $sum i32)
        \\   (local.set $i (local.get $base))
        \\   (local.set $end (i32.add (local.get $base) (i32.const 24)))
        \\   (loop $write
        \\     (i32.store offset=64 (local.get $i) (i32.and (local.get $x) (i32.const 255)))
        \\     (if (local.get $x) (then (local.set $sum (i32.add (local.get $sum) (i32.const 1)))))
        \\     (br_if $write (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $end))))
        \\   (loop $read
        \\     (local.set $i (i32.sub (local.get $i) (i32.const 4)))
        \\     (drop (i32.load8_u offset=7 (i32.load offset=64 (local.get $i))))
        \\     (i32.store16 (local.get $i) (local.get $sum))
        \\     (br_if $read (i32.gt_u (local.get $i) (i32.sub (local.get $end) (i32.const 24)))))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.forwarded);
    try std.testing.expectEqual(1, r.memory_ssa.cross_block);
    for (r.sites.items) |site| if (site.offset == 7) {
        try std.testing.expect(site.independent);
        try std.testing.expect(site.address_max <= 255);
        return;
    };
    return error.MissingLoad;
}

test "memory SSA reads the pre-copy version and rejects incomplete transfers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run")
        \\   (i32.store (i32.const 8) (call $take (i32.const 24)))
        \\   (memory.copy (i32.const 6) (i32.const 4) (i32.const 8))
        \\   (drop (i32.load (i32.load (i32.const 10))))
        \\   (memory.copy (i32.const 10) (i32.const 4) (i32.const 3))
        \\   (drop (i32.load (i32.load (i32.const 10))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(24, sites[4].provenance.guaranteed_bytes.?);
    try std.testing.expect(sites[8].provenance.loaded);
}

test "bounded loop carries an array value through a store to the next index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $base i32) (local $i i32) (local $v i32)
        \\   (i32.store (local.get $base) (i32.const 100))
        \\   (loop $each
        \\     (local.set $v (i32.load (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 2)))))
        \\     (drop (i32.load8_u (local.get $v)))
        \\     (i32.store offset=4 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 4)))
        \\       (i32.add (local.get $v) (i32.const 7)))
        \\     (br_if $each (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 10))))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.multiple_definitions);

    try std.testing.expectEqual(163, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[2].independent);
}

test "memory SSA joins predecessor stores through translated addresses and read-only calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (drop (i32.load (i32.const 0))))
        \\ (func (export "run") (param i32 i32) (local i32 i32)
        \\   (local.set 2 (call $take (i32.const 32)))
        \\   (local.set 3 (call $take (i32.const 16)))
        \\   (if (local.get 0)
        \\     (then (i32.store offset=4 (local.get 1) (local.get 2)))
        \\     (else (i32.store (i32.add (local.get 1) (i32.const 4)) (local.get 3))))
        \\   (call $read)
        \\   (i32.store (local.get 1) (i32.const 0))
        \\   (drop (i32.load offset=12 (i32.load offset=4 (local.get 1))))))
    , &.{});
    try std.testing.expectEqual(1, r.memory_ssa.multiple_definitions);
    for (r.sites.items) |site| if (site.offset == 12) {
        try std.testing.expectEqual(16, site.provenance.guaranteed_bytes.?);
        try std.testing.expectEqual(2, site.provenance.sources.len);
        try std.testing.expect(site.independent);
        return;
    };
    return error.MissingLoad;
}

test "memory SSA retains loop invariants and rejects partial, missing and clobbered definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $write (i32.store (i32.const 4) (i32.const 1)))
        \\ (func (export "run") (param i32)
        \\   (if (local.get 0) (then (call $write)))
        \\   (drop (i32.load (i32.const 4)))
        \\   (i32.store (i32.const 4) (i32.const 42))
        \\   (loop (i32.store8 (i32.const 8) (i32.const 1)) (br_if 0 (local.get 0)))
        \\   (drop (i32.load (i32.const 4)))
        \\   (i32.store8 (i32.const 7) (i32.const 1))
        \\   (drop (i32.load (i32.const 4)))
        \\   (i32.store (i32.const 4) (i32.const 42))
        \\   (call $write)
        \\   (drop (i32.load (i32.const 4)))))
    , &.{});
    try std.testing.expectEqual(4, r.memory_ssa.word_loads);
    try std.testing.expectEqual(1, r.memory_ssa.forwarded);
    try std.testing.expectEqual(1, r.memory_ssa.cross_block);
    try std.testing.expect(r.memory_ssa.call > 0 and r.memory_ssa.may_alias > 0);
}

test "state cycles retain growth only when every entry and write validates it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (global $phase (mut i32) (i32.const 0))
        \\ (func (export "begin") (call $reserve (i32.const 131072))
        \\   (global.set $phase (i32.const 1)))
        \\ (func $consume (drop (i32.load (i32.const 131068)))
        \\   (global.set $phase (i32.const 1)))
        \\ (func (export "resume")
        \\   (if (i32.eq (global.get $phase) (i32.const 1)) (then (call $consume))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ ")", &.{});
    try std.testing.expect(good.sites.items[0].independent);
    try std.testing.expect(!good.sites.items[0].live_allocation);
    inline for (.{
        "(func (export \"start\") (global.set $phase (i32.const 1)))",
        "(func (export \"other\") (call $consume))",
        "(func (export \"range\") (param i32) (global.set $phase (local.get 0)))",
    }) |extra| {
        const other = try checkedModule(arena.allocator(), prefix ++ extra ++ ")", &.{});
        try std.testing.expect(!other.sites.items[0].independent);
    }
}

test "memory SSA substitutes equivalent addresses over guards, loops and normal exits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "16", "15" }, .{ 1, 0 }) |stride, expected| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $offset (param i32 i32) (result i32)
            \\   (if (i32.lt_u (local.get 1) (i32.const 1)) (then unreachable))
            \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 4))))
            \\ (func $field (param $base i32) (param $idx i32) (param $n i32) (result i32)
            \\   (local $p i32)
            \\   (if (local.get $n) (then (return (call $offset (local.get $base) (local.get $idx)))))
            \\   (local.set $p (i32.add (local.get $base) (i32.mul (local.get $idx) (i32.const
        ++ " " ++ stride ++
            \\   ))))
            \\   (loop $l (br_if $l (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
            \\   (local.get $p))
            \\ (func (export "run") (param i32 i32 i32)
            \\   (i32.store (call $field (local.get 0) (local.get 1) (local.get 2)) (i32.const 7))
            \\   (drop (i32.load (i32.add (i32.mul (local.get 1) (i32.const 16)) (local.get 0))))))
        , &.{});
        try std.testing.expectEqual(expected, r.memory_ssa.forwarded);
    }
}

test "memory SSA keeps call effects and refuses a moving loop address" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $advance (param $p i32) (param $n i32) (result i32)
        \\   (loop $l
        \\     (local.set $p (i32.add (local.get $p) (i32.const 8)))
        \\     (br_if $l (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
        \\   (local.get $p))
        \\ (func $update (param i32 i32) (result i32)
        \\   (i32.store8 (local.get 1) (i32.const 0)) (local.get 0))
        \\ (func (export "moving") (param i32 i32)
        \\   (i32.store (call $advance (local.get 0) (local.get 1)) (i32.const 7))
        \\   (drop (i32.load offset=8 (local.get 0))))
        \\ (func (export "write") (param i32 i32)
        \\   (i32.store (local.get 0) (i32.const 7))
        \\   (drop (i32.load (call $update (local.get 0) (local.get 1))))))
    , &.{});
    try std.testing.expectEqual(0, r.memory_ssa.forwarded);
}

test "loop memory joins whole word replacements but rejects partial writes and large replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(i32.store ", "(i32.store ", "(i32.store offset=1 " }, .{ "65532", "65533", "65532" }, 0..) |store, replacement, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func (export "table") (param i32) (local i32 i32)
            \\   (local.set 0 (i32.and (local.get 0) (i32.const 1020)))
            \\   (i32.store (local.get 0) (i32.const 4))
            \\   (i32.store offset=4 (local.get 0) (i32.const 8))
            \\   (loop $again
            \\     (local.set 2 (i32.add (local.get 0) (i32.shl (i32.and (local.get 1) (i32.const 1)) (i32.const 2))))
            \\     (drop (i32.load (i32.load (local.get 2))))
        ++ store ++ "(local.get 2) (i32.const " ++ replacement ++ "))" ++
            \\     (br_if $again (i32.lt_u (local.tee 1 (i32.add (local.get 1) (i32.const 1))) (i32.const 8))))))
        , &.{});
        try std.testing.expectEqual(i == 0, r.sites.items[3].independent);
        if (i != 0) try std.testing.expectEqual(.unproven, r.sites.items[3].status);
    }
}

test "memory SSA skips nested calls only if every destination misses the load" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "3" }, 0..) |offset, i| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $put (param i32 i32)
            \\   (if (local.get 1)
            \\     (then (i32.store offset=8 (local.get 0) (i32.const 23)))
        ++ "     (else (i32.store8 offset=" ++ offset ++
            \\       (local.get 0) (i32.const 255)))))
            \\ (func $wrap (param i32 i32)
            \\   (call $put (i32.add (local.get 0) (i32.const 12)) (local.get 1)))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store offset=12 (local.get 0) (call $take (i32.const 24)))
            \\   (call $wrap (local.get 0) (local.get 1))
            \\   (drop (i32.load offset=12 (local.get 0)))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.forwarded);
        try std.testing.expectEqual(i, r.memory_ssa.call);
    }
}

test "memory SSA translates bulk destination and length on the same incoming edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(i32.const 4)", "(i32.const 5)", "(local.get 1)" }, 0..) |len, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $fill (param i32 i32 i32) (local i32)
            \\   (local.set 3 (i32.const 8))
            \\   (if (local.get 1) (then
            \\     (local.set 0 (i32.add (local.get 0) (i32.const 4)))
            \\     (local.set 3 (local.get 2))))
            \\   (memory.fill (local.get 0) (i32.const 0) (local.get 3)))
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store offset=8 (local.get 0) (i32.const 31))
        ++ " (call $fill (local.get 0) (local.get 1) " ++ len ++ ")" ++
            \\   (drop (i32.load offset=8 (local.get 0)))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 0)), r.memory_ssa.forwarded);
        try std.testing.expectEqual(@as(usize, @intFromBool(i != 0)), r.memory_ssa.call);
    }
}

test "memory SSA joins foreign numeric definitions and stops at a public intermediate entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "", "", "(export \"forward\")", "" }, .{ "65516", "65517", "65516", "" }, 0..) |visibility, second_value, i| {
        const second = if (second_value.len == 0) "" else " (i32.store offset=4 (local.get 0) (i32.const " ++ second_value ++ "))";
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func $read (param i32)
            \\   (drop (i32.load offset=16 (i32.load offset=4 (local.get 0)))))
        ++ " (func $forward " ++ visibility ++
            \\  (param i32) (call $read (local.get 0)))
            \\ (func (export "a") (param i32 i32)
            \\   (i32.store offset=4 (local.get 0) (i32.and (local.get 1) (i32.const 255)))
            \\   (call $forward (local.get 0)))
            \\ (func (export "b") (param i32)
        ++ second ++
            \\   (call $forward (local.get 0))))
        , &.{});
        try std.testing.expectEqual(@as(usize, @intFromBool(i < 2)), r.memory_ssa.caller_forwarded);
        var checked = false;
        for (r.sites.items) |site| if (site.offset == 16) {
            try std.testing.expectEqual(i == 0, site.status != .unproven);
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "a dynamic store extent excludes final padding and cannot underflow at a zero bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "1", "1", "0" }, .{ "8", "9", "8" }, 0..) |plus, tail, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 2)
            \\ (func (export "run") (param $base i32) (param $n i32)
            \\   (local $i i32)
            \\   (local.set $n (i32.add (i32.and (local.get $n) (i32.const 255))
        ++ " (i32.const " ++ plus ++ ")))" ++
            \\   (loop $fill
            \\     (f32.store offset=4 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 12))) (f32.const 0))
            \\     (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
            \\   (memory.fill (local.get $base) (i32.const 0)
            \\     (i32.add (i32.mul (i32.sub (local.get $n) (i32.const 1)) (i32.const 12))
        ++ " (i32.const " ++ tail ++ ")))))", &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        const fill = r.sites.items[1];
        try std.testing.expectEqual(k == 0, fill.status != .unproven);
        try std.testing.expect(!fill.independent and !fill.live_allocation);
    }
}
