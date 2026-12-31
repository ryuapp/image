const std = @import("std");
const S = []const u8;
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "a slow loop counter does not erase an independent recursive alignment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$buf\", \"0\", 384, \"i8\", 128);",
        \\(module (memory 1)
        \\ (func $read (param $p i32) (param $other i32)
        \\   (drop (i32.load16_u offset=6 (i32.add (global.get $buf)
        \\     (i32.shl (i32.and (local.get $p) (i32.const 63)) (i32.const 1)))))
        \\   (drop (i32.load16_u offset=6 (i32.add (global.get $buf)
        \\     (i32.shl (i32.and (local.get $other) (i32.const 63)) (i32.const 1))))))
        \\ (func $forward (param $p i32) (param $n i32) (local $i i32)
        \\   (loop $l
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (br_if $l (i32.lt_u (local.get $i) (local.get $n))))
        \\   (call $read (i32.shr_u (local.get $p) (i32.const 1)) (local.get $i)))
        \\ (func $split (param $p i32) (param $n i32) (local $half i32)
        \\   (if (i32.eq (local.get $n) (i32.const 4)) (then (return)))
        \\   (call $forward (local.get $p) (i32.const 63))
        \\   (local.set $half (i32.shr_u (local.get $n) (i32.const 1)))
        \\   (call $split (local.get $p) (local.get $half))
        \\   (call $split (i32.add (local.get $p) (local.get $half)) (local.get $half)))
        \\ (func (export "run") (param $p i32)
        \\   (call $split (i32.and (local.get $p) (i32.const 4032)) (i32.const 64))))
    );
    try std.testing.expectEqual(504, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "recursive call guards preserve alignment across a shift and a wrapped lane" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, "wat.array(subject, \"$buf\", \"0\", 384, \"i8\", 128);",
        \\(module (memory 1)
        \\ (func $read (param $p i32) (local $lane i32)
        \\   (local.set $lane (i32.shl (i32.and (local.get $p) (i32.const 63)) (i32.const 1)))
        \\   (drop (i32.load16_u offset=6 (i32.add (global.get $buf) (local.get $lane))))
        \\   (drop (i32.load16_u offset=8 (i32.add (global.get $buf) (local.get $lane)))))
        \\ (func $divide (param $p i32) (param $n i32) (local $half i32)
        \\   (if (i32.eq (local.get $n) (i32.const 4)) (then (return)))
        \\   (call $read (i32.shr_u (local.get $p) (i32.const 1)))
        \\   (local.set $half (i32.shr_u (local.get $n) (i32.const 1)))
        \\   (call $divide (local.get $p) (local.get $half))
        \\   (call $divide (i32.add (local.get $p) (local.get $half)) (local.get $half)))
        \\ (func (export "run") (param $word i32)
        \\   (call $divide (i32.and (local.get $word) (i32.const 4032)) (i32.const 64))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(504, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "recursive partitions retain a common end across nested callers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a, "wat.array(subject, \"$buf\", \"0\", 384, \"i8\", 64);",
        \\(module (memory 1)
        \\ (func $consume (param $x i32) (param $n i32) (local $i i32)
        \\   (loop $read
        \\     (drop (i32.load8_u (i32.add (global.get $buf) (i32.add (local.get $x) (local.get $i)))))
        \\     (br_if $read (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $n))))
        \\   (drop (i32.load8_u (i32.add (global.get $buf) (i32.add (local.get $x) (local.get $n))))))
        \\ (func $divide (param $p i32) (param $length i32) (local $half i32)
        \\   (if (i32.eq (local.get $length) (i32.const 4)) (then (return)))
        \\   (call $consume (local.get $p) (local.get $length))
        \\   (local.set $half (i32.shr_u (local.get $length) (i32.const 1)))
        \\   (call $divide (local.get $p) (local.get $half))
        \\   (call $divide (i32.add (local.get $p) (local.get $half)) (local.get $half)))
        \\ (func (export "run") (call $divide (i32.const 0) (i32.const 64))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expectEqual(444, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "recursive returns propagate an escape through parameter permutations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);",
        \\(module (memory 1)
        \\ (func $rec (param $a i32) (param $b i32) (param $c i32) (param $n i32) (result i32)
        \\   (if (local.get $n) (then (return (call $rec (local.get $b) (local.get $c)
        \\      (local.get $a) (i32.sub (local.get $n) (i32.const 1))))))
        \\   (local.get $a))
        \\ (func (export "run") (param $n i32) (result i32) (local $p i32)
        \\   (local.set $p (global.get $tab))
        \\   (i32.store (local.get $p) (i32.const 0))
        \\   (call $rec (i32.const 0) (i32.const 0) (local.get $p) (local.get $n))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].local_reference == null);
    try std.testing.expectEqual(0, r.sites.items[0].reference_owners.len);
}

test "recursive calls preserve bounds from every entry and every return" {
    inline for ([_]struct { extra: []const u8, lo: u32, high: u32 }{
        .{ .extra = "", .lo = 2048, .high = 4096 },
        .{ .extra = "(func (export \"again\") (call $f (i32.const 1) (i32.const 8) (i32.const 8192)))", .lo = 8, .high = 8192 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $swap (param $x i32) (param $y i32) (result i32 i32)
            \\    (local.get $y) (local.get $x))
            \\ (func $f (param $n i32) (param $a i32) (param $b i32)
            \\   (drop (i32.load8_u (local.get $a)))
            \\   (if (local.get $n) (then
            \\     (i32.sub (local.get $n) (i32.const 1))
            \\     (call $swap (local.get $a) (local.get $b))
            \\     (call $f))))
            \\ (func (export "run") (param $n i32)
            \\   (call $f (local.get $n) (i32.const 2048) (i32.const 4096)))
        ++ case.extra ++ ")", &.{});
        try std.testing.expectEqual(case.lo, r.sites.items[0].address_min);
        try std.testing.expectEqual(case.high, r.sites.items[0].address_max);
    }
}

test "argument partitions follow permuted mutual calls and reject an external entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 0 5)
        \\(func $reserve
        \\ (if (i32.eq (memory.grow (i32.const 3)) (i32.const -1)) (then unreachable)))
        \\(func $visit
    ;
    const suffix =
        \\(param $depth i32) (param $flag i32)
        \\ (if (local.get $depth)
        \\   (then (call $next (local.get $flag) (i32.sub (local.get $depth) (i32.const 1))) (return)))
        \\ (if (local.get $flag)
        \\   (then (drop (i32.load (i32.const 196604))))))
        \\(func $next (param $flag i32) (param $n i32)
        \\ (call $visit (local.get $n) (local.get $flag)))
        \\(func $run (export "run") (param i32)
        \\ (call $visit (local.get 0) (i32.const 0))
        \\ (call $reserve)
        \\ (call $next (i32.const 1) (local.get 0))))
    ;
    const closed = try checkedModule(arena.allocator(), prefix ++ suffix, &.{});
    try std.testing.expectEqual(1, closed.sites.items.len);
    try std.testing.expectEqual(3, closed.sites.items[0].known_pages);
    try std.testing.expect(closed.sites.items[0].independent);
    const open = try checkedModule(arena.allocator(), prefix ++ "(export \"visit\")" ++ suffix, &.{});
    try std.testing.expectEqual(.unproven, open.sites.items[0].status);
    const bypass = try checkedModule(arena.allocator(),
        \\(module (memory 0 5)
        \\(func $reserve
        \\ (if (i32.eq (memory.grow (i32.const 3)) (i32.const -1)) (then unreachable)))
        \\(func $visit (param $depth i32) (param $flag i32)
        \\ (if (local.get $depth)
        \\   (then (call $next (local.get $flag) (i32.sub (local.get $depth) (i32.const 1))) (return)))
        \\ (if (local.get $flag)
        \\   (then (drop (i32.load (i32.const 196604))))))
        \\(func $next (param $flag i32) (param $n i32)
        \\ (call $visit (local.get $n) (local.get $flag)))
        \\(func $run (export "run") (param i32)
        \\ (call $visit (local.get 0) (i32.const 0))
        \\ (if (local.get 0) (then (call $reserve)))
        \\ (call $next (i32.const 1) (local.get 0))))
    , &.{});
    try std.testing.expectEqual(.unproven, bypass.sites.items[0].status);
}

test "normal return page induction requires every finite exit of mutual recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 0 8)
        \\(memory $other 0 8)
        \\(func $a (param i32)
        \\ (if (local.get 0)
        \\   (then (call $b (i32.sub (local.get 0) (i32.const 1))) (return)))
        \\ (if (i32.eq (memory.grow (i32.const 2)) (i32.const -1)) (then unreachable)))
        \\(func $b (param i32)
    ;
    const suffix =
        \\(call $a (local.get 0)))
        \\(func $run (export "run") (param i32)
        \\ (call $a (local.get 0))
        \\ (drop (i32.load (i32.const 131068)))
        \\ (drop (i32.load (i32.const 131069)))
        \\ (drop (i32.load $other (i32.const 0)))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ suffix, &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expectEqual(2, r.sites.items[0].known_pages);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .unproven);
    const bypass = try checkedModule(arena.allocator(), prefix ++ "(br_if 0 (local.get 0))" ++ suffix, &.{});
    try std.testing.expectEqual(0, bypass.sites.items[0].known_pages);
    try std.testing.expect(bypass.sites.items[0].status == .unproven);
}

test "recursive subdivision preserves strides only under a matching stop condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { seed: []const u8, stop: []const u8, aligned: bool }{
        .{ .seed = "(i32.const 64)", .stop = "(i32.eq (local.get 1) (i32.const 4))", .aligned = true },
        .{ .seed = "(i32.const 64)", .stop = "(i32.eq (i32.const 4) (local.get 1))", .aligned = true },
        .{ .seed = "(i32.const 64)", .stop = "(i32.eq (local.get 0) (i32.const 4))", .aligned = false },
        .{ .seed = "(local.get 0)", .stop = "(i32.eq (local.get 1) (i32.const 4))", .aligned = false },
        .{ .seed = "(i32.const 6)", .stop = "(i32.eq (local.get 1) (i32.const 4))", .aligned = false },
    };
    for (cases) |c| {
        const body = try std.fmt.allocPrint(a,
            \\(module (memory 1)
            \\ (func $visit (param i32 i32) (local i32)
            \\   (drop (i32.load (local.get 0)))
            \\   (if {s} (then return))
            \\   (local.set 2 (i32.shr_u (local.get 1) (i32.const 1)))
            \\   (call $visit (local.get 0) (local.get 2))
            \\   (call $visit (i32.add (local.get 0) (local.get 2)) (local.get 2)))
            \\ (func (export "run") (param i32) (call $visit (i32.const 0) {s})))
        , .{ c.stop, c.seed });
        const r = try checkedModule(a, body, &.{});
        const bits = r.sites.items[0].address_residues orelse [2]u32{ 0xffffffff, 0xffffffff };
        if (c.aligned) {
            try std.testing.expectEqual([2]u32{ 0x11111111, 0x11111111 }, bits);
        } else try std.testing.expect((bits[0] | bits[1]) & 0xeeeeeeee != 0);
    }
}

test "cursor marks survive nested recursion and invariant loop backedges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $rewind (param i32) (global.set $top (local.get 0)))
        \\ (func $walk (export "walk") (param $n i32) (local $mark i32)
        \\  (local.set $mark (global.get $top))
        \\  (loop $l
        \\   (drop (call $take (i32.const 7)))
        \\   (if (local.get $n) (then (call $walk (i32.const 0))))
        \\   (br_if $l (local.tee $n (i32.shr_u (local.get $n) (i32.const 1)))))
        \\  (call $rewind (local.get $mark))))
    , &.{});
    try std.testing.expectEqual(1, (try r.safetyCounts()).fresh_restores);
}

test "conditional reservations propagate through private calls and self recursion only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $end (mut i32) (i32.const 0))
        \\ (global $active (mut i32) (i32.const 0))
        \\ (func $read (drop (i32.load offset=96 (global.get $base))))
        \\ (func $other (drop (i32.load offset=96 (global.get $base))))
        \\ (func $visit (param i32)
        \\  (if (global.get $active) (then (call $read) (call $other)))
        \\  (if (local.get 0) (then (call $visit (i32.const 0)))))
        \\ (func (export "run") (param $n i32) (param $p i32)
        \\   (if (i32.gt_u (local.get $n) (i32.const 12)) (then (return)))
        \\   (global.set $base (i32.and (local.get $p) (i32.const 131071)))
        \\   (global.set $end (global.get $base))
        \\   (if (i32.lt_u (local.get $n) (i32.const 12)) (then
        \\     (global.set $end (i32.add (global.get $base) (i32.const 96)))))
        \\   (call $check (global.get $end) (i32.const 4))
        \\   (global.set $active (i32.sub (i32.const 12) (local.get $n)))
        \\   (call $visit (i32.const 1)))
        \\ (func (export "outside") (call $other)))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(std.mem.eql(u8, site.function, "$read"), site.independent);
        try std.testing.expect(!site.live_allocation);
    }
}

test "only matching snapshots preserve the caller prefix across recursive branches" {
    const module = checkedAllocatorModule ++
        \\ (func $restore (param i32) (global.set $top (local.get 0)))
        \\ (func $scratch (param $n i32) (local $mark i32) (local $temp i32)
        \\   (if (local.get $n) (then
        \\     (if (i32.and (local.get $n) (i32.const 1))
        \\       (then (local.set $mark (global.get $top)))
        \\       (else (local.set $mark (global.get $top))))
        \\     (local.set $temp (call $take (i32.const 32)))
        \\     (call $scratch (i32.sub (local.get $n) (i32.const 1)))
        \\     (call $restore (local.get $mark))
        \\     (drop (i32.load (local.get $temp))))))
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\   (local.set $p (call $take (i32.const 8)))
        \\   (call $scratch (local.get $n))
        \\   (drop (i32.load offset=4 (local.get $p)))))
    ;
    for ([_][2]S{
        .{ "32", "32" },
        .{ "(else (local.set $mark (global.get $top)))", "(else (local.set $mark (local.get $n)))" },
        .{ "(call $restore", "(call $reset) (call $restore" },
        .{ "(call $restore", "(local.set $mark (i32.const 100)) (call $restore" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, module, change[0], change[1]);
        const r = try checkedModule(a, body, &.{});
        errdefer std.debug.print("recursive restoration {d}\n", .{i});
        try std.testing.expectEqual(2, r.sites.items.len);
        var inner: usize = 0;
        for (r.sites.items) |site| {
            const temporary = std.mem.eql(u8, site.function, "$scratch");
            inner += @intFromBool(temporary);
            errdefer std.debug.print("site {s} offset {d} live {}\n", .{ site.function, site.offset, site.live_allocation });
            try std.testing.expectEqual(!temporary and i == 0, site.live_allocation);
        }
        try std.testing.expectEqual(1, inner);
    }
}

test "recursive sum invariant needs every seed and every continuing edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\ (func $walk (param $pos i32) (param $n i32) (local $half i32)
        \\  (drop (i32.load (local.get $pos)))
        \\  (if (i32.eqz (local.get $n)) (then (return)))
        \\  (local.set $half (i32.shr_u (local.get $n) (i32.const 1)))
        \\  (call $walk (local.get $pos) (local.get $half))
        \\  (call $walk (i32.add (local.get $pos) (local.get $half)) (local.get $half))
    ;
    const root =
        \\ )
        \\ (func (export "run") (call $walk (i32.const 65501) (i32.const 31)))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ root ++ ")", &.{});
    try std.testing.expect(good.sites.items[0].independent);
    const grow = try checkedModule(arena.allocator(), prefix ++ "(call $walk (i32.add (local.get $pos) (local.get $n)) (local.get $half))" ++ root ++ ")", &.{});
    try std.testing.expect(!grow.sites.items[0].independent);
    const other = try checkedModule(arena.allocator(), prefix ++ root ++ "(func (export \"other\") (param i32) (call $walk (local.get 0) (i32.const 31))))", &.{});
    try std.testing.expect(!other.sites.items[0].independent);
}

test "recursive coordinates retain the last span only for closed shift chains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const walk =
        \\(module (memory 1)
        \\ (func $split (param $pos i32) (param $n i32) (local $half i32)
        \\  (drop (i32.load (local.get $pos)))
        \\  (drop (i32.load8_u (local.get $n)))
        \\  (if (i32.eq (i32.const 4) (local.get $n)) (then return))
        \\  (local.set $half (i32.shr_u (local.get $n) (i32.const 1)))
        \\  (call $split (local.get $pos) (local.get $half))
        \\  (call $split (i32.add (local.get $pos) (local.get $half)) (local.get $half))
    ;
    const root =
        \\ )
        \\ (func (export "run") (call $split (i32.const 65472) (i32.const 64)))
    ;
    const good = try checkedModule(a, walk ++ root ++ ")", &.{});
    try std.testing.expectEqual(65532, good.sites.items[0].address_max);
    try std.testing.expectEqual(4, good.sites.items[1].address_min);
    // A second seed may skip the stopping value entirely.
    const mixed = try checkedModule(a, walk ++ root ++ "(func (export \"other\") (call $split (i32.const 65472) (i32.const 48))))", &.{});
    try std.testing.expectEqual(0, mixed.sites.items[1].address_min);
    const skip = try checkedModule(a, walk ++ "(call $split (local.get $pos) (i32.shr_u (local.get $n) (i32.const 3)))" ++ root ++ ")", &.{});
    try std.testing.expectEqual(0, skip.sites.items[1].address_min);
    const odd = try checkedModule(a, walk ++ ") (func (export \"start\") (call $split (i32.const 0) (i32.const 31))))", &.{});
    try std.testing.expectEqual(0, odd.sites.items[1].address_min);
}

test "a projected recursive bound follows a helper only on every incoming call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod =
        \\(module (memory 1)
        \\ (func $fill (param $x i32) (param $size i32)
        \\  (memory.fill (i32.add (i32.const 256) (i32.shr_u (local.get $x) (i32.const 2)))
        \\   (i32.const 0) (i32.shr_u (local.get $size) (i32.const 2))))
        \\ (func $split (param $x i32) (param $n i32) (local $h i32)
        \\  (call $fill (local.get $x) (local.get $n))
        \\  (if (i32.eq (local.get $n) (i32.const 4)) (then (return)))
        \\  (local.set $h (i32.shr_u (local.get $n) (i32.const 1)))
        \\  (call $split (local.get $x) (local.get $h))
        \\  (call $split (i32.add (local.get $x) (local.get $h)) (local.get $h)))
        \\ (func (export "run") (call $split (i32.const 128) (i32.const 64)))
    ;
    const good = try checkedModule(a, mod ++ ")", &.{});
    try std.testing.expectEqual(304, good.sites.items[0].endMax());
    const other = try checkedModule(a, mod ++ "(func (export \"extra\") (call $fill (i32.const 180) (i32.const 64))))", &.{});
    try std.testing.expect(other.sites.items[0].endMax() >= 317);
}

test "a recursive partition and strided child loop stay within the original array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$row", "0", 256, "i8", 128);
        \\wat.access(subject, "$put", "$row", "i32.store", "0", 0);
    ;
    const body =
        \\(module (memory 1)
        \\ (func $write (param $base i32) (param $size i32) (local $i i32)
        \\  (loop $next
        \\   (call $put (i32.add (local.get $base) (local.get $i)) (i32.const 0))
        \\   (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $size)))))
        \\ (func $visit (param $x i32) (param $n i32) (local $half i32)
        \\  (call $write (local.get $x) (local.get $n))
        \\  (if (i32.eq (local.get $n) (i32.const 4)) (then (return)))
        \\  (local.set $half (i32.shr_u (local.get $n) (i32.const 1)))
        \\  (call $visit (local.get $x) (local.get $half))
        \\  (call $visit (i32.add (local.get $half) (local.get $x)) (local.get $half)))
        \\ (func (export "run") (call $visit (i32.const 64) (i32.const 64)))
    ;
    const good = try checkedStorage(a, layout, body ++ ")");
    try std.testing.expectEqual(1, good.sites.items.len);
    try std.testing.expectEqual(124, good.sites.items[0].address_max);
    try std.testing.expect(good.sites.items[0].live_allocation);
    const mixed = try checkedStorage(a, layout, body ++
        \\ (func (export "extra") (call $write (i32.const 124) (i32.const 5))))
    );
    try std.testing.expect(!mixed.sites.items[0].live_allocation);
    // 33 -> 16 -> 8 -> 4. The odd entry also executes an iteration at 32.
    const odd = try checkedStorage(a, layout, body ++
        \\ (func (export "odd") (call $visit (i32.const 95) (i32.const 33))))
    );
    try std.testing.expect(!odd.sites.items[0].live_allocation);
}

test "recursive induction includes mutation, increasing edges and unreserved entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $ptr (mut i32) (i32.const 0))
        \\ (func $change (global.set $ptr (i32.const -1)))
        \\ (func $walk (param $n i32)
        \\  (drop (i32.load (global.get $ptr)))
        \\  (drop (i32.load (local.get $n)))
        \\  (drop (i32.load (i32.const 131068)))
        \\  (if (local.get $n) (then
        \\   (call $change)
        \\   (call $walk (i32.add (local.get $n) (i32.const 1))))))
        \\ (func (export "a")
        \\  (call $reserve (i32.const 131072))
        \\  (global.set $ptr (call $take (i32.const 4)))
        \\  (call $walk (i32.const 128)))
        \\ (func (export "b") (global.set $ptr (i32.const 8)) (call $walk (i32.const 0))))
    , &.{});
    for (r.sites.items) |site| try std.testing.expect(!site.independent);
}

test "memory SSA keeps opaque writers, recursion and changing loop writes as barriers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{
        "(i32.store (local.get 1) (i32.const 0))",
        "(if (local.get 1) (then (call $put (local.get 1) (i32.const 0))))",
        "(loop (i32.store offset=4 (local.get 0) (i32.const 1)) (local.set 0 (local.get 1)) (br_if 0 (local.get 1)))",
    }) |body| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1)
            \\ (func $put (param i32 i32)
            \\   (i32.store offset=4 (local.get 0) (i32.const 13))
        ++ body ++ ")" ++
            \\ (func (export "run") (param i32 i32)
            \\   (i32.store (local.get 0) (i32.const 23))
            \\   (call $put (local.get 0) (local.get 1))
            \\   (drop (i32.load (local.get 0)))))
        , &.{});
        try std.testing.expectEqual(0, r.memory_ssa.forwarded);
        try std.testing.expectEqual(1, r.memory_ssa.call);
    }
}
