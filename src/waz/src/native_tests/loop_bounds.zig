const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const checkTableProbe = @import("fixtures.zig").checkTableProbe;

test "joint loop ranges preserve selected strides, sibling counters and the last access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$buffer", "0", 384, "i8", 64);
    ,
        \\(module (memory 1)
        \\ (func (export "run") (param i32) (local $stride i32) (local $i i32) (local $j i32)
        \\  (local.set $stride (select (i32.const 16) (i32.const 32) (local.get 0)))
        \\  (loop $body
        \\    (local.set $i (i32.add (local.get $i) (local.get $stride)))
        \\    (drop (v128.load (i32.add (global.get $buffer) (i32.sub (local.get $i) (i32.const 16)))))
        \\    (drop (v128.load offset=1 (i32.add (global.get $buffer) (i32.sub (local.get $i) (i32.const 16)))))
        \\    (drop (i32.load (i32.add (global.get $buffer) (local.get $j))))
        \\    (local.set $j (i32.add (local.get $j) (i32.const 20)))
        \\    (br_if $body (i32.lt_u (local.get $i) (i32.const 64))))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expectEqual(432, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expectEqual(444, r.sites.items[2].address_max);
    try std.testing.expect(r.sites.items[2].live_allocation);
}

test "entry expressions keep the common origin of a loop base and stride" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$table", "0", 160, "i8", 64);
    ;
    const module =
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (param $y i32)
        \\   (local $k i32) (local $step i32) (local $base i32) (local $i i32)
        \\   (local.set $k (i32.and (local.get $x) (i32.const 3)))
        \\   (local.set $step (select (i32.const 4) (i32.const 16) (i32.lt_u (local.get $k) (i32.const 2))))
        \\   (local.set $base (select
        \\     (select (i32.const 48) (i32.const 12) (i32.eq (local.get $k) (i32.const 1)))
        \\     (i32.const 0) (i32.and (local.get $k) (i32.const 1))))
        \\   (loop $scan
        \\     (drop (i32.load (i32.add (global.get $table) (local.get $base))))
        \\     (local.set $base (i32.add (local.get $base) (local.get $step)))
        \\     (br_if $scan (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4))))))
    ;
    const r = try checkedStorage(a, layout, module);
    const site = r.sites.items[0];
    try std.testing.expectEqual(220, site.address_max);
    try std.testing.expect(site.live_allocation);
    const variants = [_][2]S{
        .{ "(i32.lt_u (local.get $k)", "(i32.lt_u (i32.and (local.get $y) (i32.const 3))" },
        .{ "(i32.const 12)", "(i32.const 16)" },
        .{ "(i32.const 48)", "(i32.const 49)" },
    };
    for (variants) |pair| {
        const other = try std.mem.replaceOwned(u8, a, module, pair[0], pair[1]);
        const result = try checkedStorage(a, layout, other);
        try std.testing.expect(result.sites.items[0].address_max > 220);
        try std.testing.expect(!result.sites.items[0].live_allocation);
    }
}

test "a loop-carried static pointer preserves identity but still needs an independent bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a,
        \\wat.array(subject, "$a", "0", 64, "i32", 8);
    ,
        \\(module (memory 1)
        \\ (func $read (param i32)
        \\   (drop (i32.load (local.get 0)))
        \\   (drop (i32.load offset=4 (local.get 0))))
        \\ (func (export "scan") (local $p i32)
        \\   (local.set $p (global.get $a))
        \\   (loop $next
        \\     (call $read (local.get $p))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\     (br_if $next (i32.lt_u (local.get $p) (i32.const 96))))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "loop assignments can use the bounded incoming counter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (local $i i32) (local $a i32)
        \\ (loop
        \\  (drop (i32.load (local.get $a)))
        \\  (local.set $a (i32.mul (local.get $i) (i32.const 16)))
        \\  (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 128))))
        \\ (drop (i32.load (local.get $a)))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    // The final assignment is only observed after the loop.
    try std.testing.expectEqual(126 * 16, r.sites.items[0].address_max);
    try std.testing.expectEqual(127 * 16, r.sites.items[1].address_max);
    try std.testing.expect(r.sites.items[0].independent);
}

test "loop bounds and strides consume full invariant expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (func (export "run") (local $n i32) (local $i i32) (local $ptr i32)
        \\ (local.set $n (i32.const 64))
        \\ (loop
        \\  (drop (i32.load offset=12 (local.get $ptr)))
        \\  (local.set $ptr (i32.add (local.get $ptr) (i32.shl (i32.const 4) (i32.const 2))))
    ;
    const suffix =
        \\  (br_if 0 (i32.lt_u
        \\    (local.tee $i (i32.add (local.get $i) (i32.sub (i32.const 3) (i32.const 2))))
        \\    (i32.mul (local.get $n) (local.get $n)))))))
    ;
    const fixed = try checkedModule(arena.allocator(), prefix ++ suffix, &.{});
    try std.testing.expect(fixed.sites.items[0].independent);
    const modified = try checkedModule(arena.allocator(), prefix ++ "(local.set $n (i32.const 65))" ++ suffix, &.{});
    try std.testing.expect(!modified.sites.items[0].independent);
    const overshoot = try checkedModule(arena.allocator(), prefix ++ "(local.set $ptr (i32.add (local.get $ptr) (i32.const 4)))" ++ suffix, &.{});
    try std.testing.expect(!overshoot.sites.items[0].independent);
}

test "separated loop updates must dominate the comparison to bound other counters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1) (func (export "run") (param $flag i32)
        \\ (local $i i32) (local $p i32)
        \\ (loop (drop (i32.load (local.get $p)))
    ;
    const update = "(local.set $i (i32.add (local.get $i) (i32.const 1)))";
    const suffix =
        \\ (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\ (br_if 0 (i32.lt_u (local.get $i) (i32.const 16384))))))
    ;
    const bounded = try checkedModule(arena.allocator(), prefix ++ update ++ suffix, &.{});
    try std.testing.expect(bounded.sites.items[0].status == .interval);
    const skipped = try checkedModule(arena.allocator(), prefix ++ "(block (br_if 0 (local.get $flag))" ++ update ++ ")" ++ suffix, &.{});
    try std.testing.expect(skipped.sites.items[0].status == .unproven);
}

test "signed countdown exits below zero and equality requires a reachable endpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "signed") (param $x i32) (local $i i32) (local $p i32) (local $n i32)
        \\  (local.set $i (i32.const 7))
        \\  (block $out (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (local.set $i (i32.sub (local.get $i) (i32.const 3)))
        \\   (br_if $again (i32.ge_s (local.get $i) (i32.const 0))))))
        \\ (func (export "zero") (param $x i32) (local $i i32) (local $p i32) (local $n i32)
        \\  (local.set $i (i32.const 9))
        \\  (block $out (loop $again
        \\   (br_if $out (i32.eqz (local.get $i)))
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (local.set $i (i32.sub (local.get $i) (i32.const 3)))
        \\   (br $again))))
        \\ (func (export "skip") (param $x i32) (local $i i32) (local $p i32) (local $n i32)
        \\  (local.set $i (i32.const 8))
        \\  (block $out (loop $again
        \\   (br_if $out (i32.eqz (local.get $i)))
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (local.set $i (i32.sub (local.get $i) (i32.const 3)))
        \\   (br $again))))
        \\ (func (export "negative") (param $x i32) (local $i i32) (local $p i32) (local $n i32)
        \\  (local.set $i (i32.const -2147483648))
        \\  (block $out (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (local.set $i (i32.sub (local.get $i) (i32.const 3)))
        \\   (br_if $again (i32.ge_s (local.get $i) (i32.const 0))))))
        \\ (func (export "dynamic") (param $x i32) (local $i i32) (local $p i32) (local $n i32)
        \\  (local.set $n (i32.add (i32.and (local.get $x) (i32.const 28)) (i32.const 4)))
        \\  (block $out (loop $again
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (local.set $i (i32.add (local.get $i) (i32.const 4)))
        \\   (br_if $again (i32.ne (local.get $i) (local.get $n)))))))
    , &.{});
    try std.testing.expectEqual(5, r.sites.items.len);
    for ([_]usize{ 0, 1, 4 }) |i| try std.testing.expect(r.sites.items[i].independent);
    for ([_]usize{ 2, 3 }) |i| try std.testing.expect(r.sites.items[i].status == .unproven);
}

test "countdown couples the cursor to visits only when subtraction cannot wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (local $p i32)
        \\ (if (i32.gt_u (local.get $n) (i32.const 65536)) (then unreachable))
        \\ (block (loop
        \\ (br_if 1 (i32.lt_u (local.get $n) (i32.const
    ;
    const suffix =
        \\ )))
        \\ (drop (v128.load (local.get $p)))
        \\ (local.set $p (i32.add (local.get $p) (i32.const 16)))
        \\ (local.set $n (i32.sub (local.get $n) (i32.const 16)))
        \\ (br 0)))))
    ;
    const good = try checkedModule(arena.allocator(), prefix ++ " 16" ++ suffix, &.{});
    try std.testing.expectEqual(1, good.induction_loops);
    try std.testing.expectEqual(65536, good.sites.items[0].address_max);
    try std.testing.expect(good.sites.items[0].independent_query != null);
    const wrap = try checkedModule(arena.allocator(), prefix ++ " 15" ++ suffix, &.{});
    try std.testing.expectEqual(0, wrap.induction_loops);
    try std.testing.expect(wrap.sites.items[0].status == .unproven);
}

test "only bounded nonwrapping induction establishes a loop invariant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = "(module (memory 1) (func (export \"run\") ";
    const body =
        \\ (loop (drop (i32.load (i32.mul (local.get $i) (i32.const 4))))
        \\ (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 100))))))
    ;
    const r = try checkedModule(arena.allocator(), prefix ++ "(local $i i32)" ++ body, &.{});
    try std.testing.expect(r.induction_loops == 1 and r.sites.items[0].status == .interval);
    const unknown = try checkedModule(arena.allocator(), prefix ++ "(param $i i32)" ++ body, &.{});
    try std.testing.expect(unknown.induction_loops == 0 and unknown.sites.items[0].status == .unproven);
}

test "alignment induction closes a private return cycle and checks every exported writer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const module =
        \\(module (memory 1)
        \\ (global $p (mut i32) (i32.const 0))
        \\ (func $advance (param i32) (result i32)
        \\   (i32.add (global.get $p) (i32.and (local.get 0) (i32.const -16))))
        \\ (func (export "update") (param i32)
        \\   (global.set $p (call $advance (local.get 0))))
        \\ (func (export "read")
        \\   (drop (i32.load8_u (global.get $p)))
        \\   (drop (i32.load8_u offset=15 (global.get $p))))
    ;
    const stable = try checkedModule(arena.allocator(), module ++ ")", &.{});
    try std.testing.expectEqual(.unproven, stable.sites.items[0].status);
    try std.testing.expect(stable.sites.items[1].status != .unproven and !stable.sites.items[1].independent);
    const other = try checkedModule(arena.allocator(), module ++
        \\ (func (export "reset") (param i32)
        \\   (global.set $p (local.get 0))
        \\   (if (i32.and (local.get 0) (i32.const 15)) (then unreachable))))
    , &.{});
    try std.testing.expectEqual(.unproven, other.sites.items[1].status);
}

test "SSA induction refuses a stationary path and a wrapping rank" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "stationary") (param i32) (local i32 i32)
        \\   (loop $again
        \\     (drop (i32.load (local.get 1)))
        \\     (local.set 1 (i32.add (local.get 1) (i32.const 4)))
        \\     (br_if $again (local.get 0))
        \\     (br_if $again (i32.lt_u (local.tee 2 (i32.add (local.get 2) (i32.const 1))) (i32.const 10)))))
        \\ (func (export "wrap") (local i32 i32)
        \\   (local.set 0 (i32.const 65532))
        \\   (local.set 1 (i32.const -2))
        \\   (loop $again
        \\     (drop (i32.load (local.get 0)))
        \\     (local.set 0 (i32.add (local.get 0) (i32.const 4)))
        \\     (br_if $again (i32.lt_u (local.tee 1 (i32.add (local.get 1) (i32.const 2))) (i32.const 10))))))
    , &.{});
    for (r.sites.items) |site| try std.testing.expectEqual(.unproven, site.status);
}

test "nonzero page induction meets all alternatives and separates memories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const core =
        \\(module (memory 0 2) (memory $other 0 2)
        \\(global $a (mut i32) (i32.const 0))
        \\(global $b (mut i32) (i32.const 0))
        \\(func $run (export "run") (param $n i32) (param $flag i32)
        \\ (if (global.get $b) (then (drop (i32.load (i32.const 16))) (drop (i32.load $other (i32.const 16)))))
        \\ (if (local.get $flag)
        \\  (then
        \\   (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\   (global.set $a (local.get $n)))
        \\  (else
        \\   (if (i32.gt_u (local.get $n) (global.get $a)) (then unreachable))
        \\   (global.set $a (i32.const 0))
        \\   (global.set $b (i32.add (global.get $b) (local.get $n))))))
    ;
    const r = try checkedModule(arena.allocator(), core ++ ")", &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
    const other = try checkedModule(arena.allocator(), core ++
        \\(func (export "set") (param i32) (global.set $a (local.get 0))))
    , &.{});
    try std.testing.expectEqual(.unproven, other.sites.items[0].status);
}

test "pair induction bounds transfers across calls and includes every writer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const core =
        \\(module (memory 1)
        \\(global $x (mut i32) (i32.const 0)) (global $y (mut i32) (i32.const 0))
        \\(func $run (export "run") (param $n i32) (param $flag i32)
        \\ (drop (i32.load (i32.add (global.get $x) (global.get $y))))
        \\ (if (local.get $flag)
        \\  (then
        \\   (if (i32.gt_u (local.get $n) (i32.const 40000)) (then unreachable))
        \\   (if (i32.lt_u (local.get $n) (global.get $x)) (then unreachable))
        \\   (global.set $y (i32.sub (local.get $n) (global.get $x))))
        \\  (else
        \\   (if (i32.gt_u (local.get $n) (global.get $y)) (then unreachable))
        \\   (global.set $y (i32.const 0))
        \\   (global.set $x (i32.add (global.get $x) (local.get $n)))))
        \\ (drop (i32.load (global.get $x)))
        \\ (drop (i32.load (global.get $y))))
    ;
    const r = try checkedModule(arena.allocator(), core ++ ")", &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items) |site| {
        try std.testing.expectEqual(40000, site.address_max);
        try std.testing.expect(site.independent);
    }
    const other = try checkedModule(arena.allocator(), core ++
        \\ (func (export "external") (param i32) (global.set $x (local.get 0))))
    , &.{});
    try std.testing.expect(other.sites.items[0].status == .unproven);
    const stale = try checkedModule(arena.allocator(), core ++
        \\ (func $old (export "stale") (local $prior i32)
        \\  (local.set $prior (global.get $x))
        \\  (global.set $x (i32.const 0))
        \\  (global.set $y (i32.const 40000))
        \\  (drop (i32.load (i32.add (local.get $prior) (global.get $y))))))
    , &.{});
    for (stale.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$old")) {
            try std.testing.expect(site.status == .unproven);
            return;
        }
    }
    return error.MissingAccess;
}

test "a detached countdown synchronizes reverse strides only for reachable zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\(func $run (export "run") (local $count i32) (local $p i32) (local $step i32)
        \\ (local.set $step (i32.const 3))
    ;
    const middle =
        \\ (loop
        \\   (local.set $count (i32.sub (local.get $count) (local.get $step)))
        \\   (local.set $p (i32.sub (local.get $p) (i32.const 16)))
    ;
    const suffix =
        \\   (drop (v128.load (local.get $p)))
        \\   (br_if 0 (local.get $count)))))
    ;
    const count = "(local.set $count (i32.const 12288))";
    const end = "(local.set $p (i32.const 65536))";
    const good = try checkedModule(arena.allocator(), prefix ++ count ++ end ++ middle ++ suffix, &.{});
    try std.testing.expectEqual(65520, good.sites.items[0].address_max);
    try std.testing.expect(good.sites.items[0].independent);
    const cases = [_][]const u8{
        prefix ++ count ++ "(local.set $p (i32.const 65535))" ++ middle ++ suffix,
        prefix ++ "(local.set $count (i32.const 12289))" ++ end ++ middle ++ suffix,
        prefix ++ count ++ end ++ middle ++ "(local.set $p (i32.add (local.get $p) (i32.const 32)))" ++ suffix,
    };
    for (cases) |code| {
        const invalid = try checkedModule(arena.allocator(), code, &.{});
        try std.testing.expectEqual(.unproven, invalid.sites.items[0].status);
    }
}

test "a secondary induction variable advances at most once per bounded loop iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (local $count i32) (local $end i32) (local $address i32)
        \\  (local.set $end (i32.const 4096))
        \\  (loop (drop (v128.load (local.get $address)))
        \\   (local.set $address (i32.add (local.get $address) (i32.const 16)))
        \\   (br_if 0 (i32.lt_u (local.tee $count (i32.add (local.get $count) (i32.const 1))) (local.get $end))))
        \\  (drop (v128.load (local.get $address)))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(65520, r.sites.items[0].address_max);
    try std.testing.expect(!r.sites.items[1].independent);
}

test "windowed loop needs both the entry bound and nonwrapping lookahead" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param $n i32) (local $i i32)
        \\  (if (i32.ge_u (local.get $n) (i32.const 16)) (then
        \\   (loop $unbounded
        \\    (local.set $i (i32.add (local.get $i) (i32.const 16)))
        \\    (br_if $unbounded (i32.le_u (i32.add (local.get $i) (i32.const 16)) (local.get $n))))))
        \\  (local.set $i (i32.const 0))
        \\  (if (i32.gt_u (local.get $n) (i32.const 65536)) (then return))
        \\  (if (i32.ge_u (local.get $n) (i32.const 16)) (then
        \\   (loop $bounded
        \\    (drop (v128.load (local.get $i)))
        \\    (local.set $i (i32.add (local.get $i) (i32.const 16)))
        \\    (br_if $bounded (i32.le_u (i32.add (local.get $i) (i32.const 16)) (local.get $n))))))
        \\  (local.set $i (i32.const 65536))
        \\  (loop $late
        \\   (drop (v128.load (local.get $i)))
        \\   (local.set $i (i32.add (local.get $i) (i32.const 16)))
        \\   (br_if $late (i32.le_u (i32.add (local.get $i) (i32.const 16)) (local.get $n))))))
    , &.{});
    try std.testing.expectEqual(1, r.induction_loops);
    try std.testing.expectEqual(65520, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[0].independent and !r.sites.items[1].independent);
}

test "memory SSA carries scaled subscripts across a loop and separates strided fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $base i32) (param $i i32) (param $n i32) (local $p i32) (local $q i32)
        \\   (local.set $p (call $take (i32.const 28)))
        \\   (local.set $q (call $take (i32.const 16)))
        \\   (i32.store (i32.add (local.get $base) (i32.shl (local.get $i) (i32.const 4))) (local.get $p))
        \\   (loop $each
        \\     (i32.store offset=4 (i32.add (local.get $base) (i32.mul (i32.const 16) (local.get $n))) (i32.const 0))
        \\     (drop (i32.load offset=12 (i32.load (i32.add (i32.mul (local.get $i) (i32.const 16)) (local.get $base)))))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (i32.store offset=16 (i32.add (local.get $base) (i32.shl (i32.sub (local.get $i) (i32.const 1)) (i32.const 4))) (local.get $q))
        \\     (br_if $each (i32.lt_u (local.get $i) (local.get $n))))))
    , &.{});
    const site = r.sites.items[3];
    try std.testing.expectEqual(2, site.provenance.sources.len);
    try std.testing.expectEqual(16, site.provenance.guaranteed_bytes.?);
    try std.testing.expect(site.independent);
}

test "loop memory induction joins branch updates and rejects uncontrolled writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "(i32.add (local.get $v) (i32.const 5))", "(local.get $other)" }, 0..) |value, j| {
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func (export "run") (param $other i32) (local $i i32) (local $v i32)
            \\   (i32.store (i32.const 0) (i32.const 100))
            \\   (loop $each
            \\     (local.set $v (i32.load (i32.const 0)))
            \\     (drop (i32.load8_u (local.get $v)))
            \\     (if (i32.and (local.get $i) (local.get $other))
            \\       (then (i32.store (i32.const 0) (i32.add (local.get $v) (i32.const 3))))
            \\       (else (i32.store (i32.const 0)
        ++ value ++
            \\ )))
            \\     (br_if $each (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 10))))))
        , &.{});
        try std.testing.expectEqual(j == 0, r.sites.items[2].independent);
        if (j == 0) try std.testing.expectEqual(145, r.sites.items[2].address_max);
    }
}

test "countdown stride needs a reachable zero and a positive initial count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $n i32) (local $p i32) (local $i i32)
        \\  (local.set $p (call $take (i32.const 16)))
        \\  (local.set $i (i32.add (i32.and (local.get $n) (i32.const 12)) (i32.const 4)))
        \\  (loop $aligned
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $aligned (local.tee $i (i32.sub (local.get $i) (i32.const 4)))))
        \\  (local.set $p (call $take (i32.const 16)))
        \\  (local.set $i (i32.and (local.get $n) (i32.const 12)))
        \\  (loop $zero
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $zero (local.tee $i (i32.sub (local.get $i) (i32.const 4)))))
        \\  (local.set $p (call $take (i32.const 16)))
        \\  (local.set $i (i32.const 7))
        \\  (loop $unaligned
        \\   (drop (i32.load (local.get $p)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $unaligned (local.tee $i (i32.sub (local.get $i) (i32.const 4)))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "outer induction skips nested writes but preserves a single outer stride" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $again i32) (local $i i32) (local $p i32) (local $q i32)
        \\  (local.set $p (call $take (i32.const 16)))
        \\  (local.set $q (call $take (i32.const 16)))
        \\  (loop $outer
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load (local.get $q)))
        \\   (loop $inner
        \\    (local.set $q (i32.add (local.get $q) (i32.const 4)))
        \\    (br_if $inner (local.get $again)))
        \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\   (br_if $outer (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 4))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "a symbolic trip limit requires the gate to fail on every possible repeat" {
    const prefix = checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func (export "run") (param $d i32) (param $other i32) (local $i i32) (local $p i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 28)))
        \\   (local.set $p (global.get $cells))
        \\   (local.set $i (i32.sub (i32.const 0) (local.get $d)))
        \\   (loop $walk
        \\     (drop (i32.load (i32.add (global.get $base) (local.get $p))))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
    ;
    const update =
        \\     (local.set $i (i32.add (local.get $i) (local.get $d))) (br $walk)
    ;
    const cases = [_]S{
        prefix ++ "(if (i32.ge_s (local.get $i) (local.get $d)) (then return))" ++ update ++ ")))",
        prefix ++ "(if (i32.le_s (local.get $i) (local.get $d)) (then " ++ update ++ ")))))",
        prefix ++ "(if (i32.lt_s (local.get $i) (local.get $other)) (then " ++ update ++ ")))))",
        prefix ++ "(br_if $walk (local.get $other)) (if (i32.lt_s (local.get $i) (local.get $d)) (then " ++ update ++ ")))))",
        prefix ++ "(if (i32.lt_s (local.get $i) (local.get $d)) (then (local.set $d (local.get $other)) " ++ update ++ ")))))",
    };
    for (cases, 0..) |source, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$cells", "$base", 16, "i32", 3);
        , source);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "forwarding paths retain both the base and the loop bound through reordered parameters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$short", "0", 256, "i32", 2);
        \\wat.array(subject, "$long", "0", 512, "i32", 17);
    , checkedAllocatorModule ++
        \\ (func $scan (param $p i32) (param $length i32) (local $i i32)
        \\   (loop $again
        \\     (drop (i32.load (local.get $p)))
        \\     (drop (i32.load offset=1 (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\     (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $length)))))
        \\ (func $inner (param i32 i32) (call $scan (local.get 1) (local.get 0)))
        \\ (func $outer (param i32 i32) (call $inner (i32.add (local.get 1) (i32.const 1)) (local.get 0)))
        \\ (func (export "run")
        \\   (call $outer (global.get $short) (i32.const 1))
        \\   (call $outer (global.get $long) (i32.const 16))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expectEqual(2, sites[0].static_alternatives.len);
    try std.testing.expect(!sites[1].live_allocation);
}

test "byte prefix induction follows conditional writes and preceding visits across calls" {
    inline for ([_]struct { perturb: []const u8 = "", before: []const u8 = "", push: []const u8 = "", valid: bool = false, at: u32 = 501 }{
        .{ .valid = true },
        .{ .at = 502 },
        .{ .perturb = "(i32.store8 (i32.const 520) (i32.const 255))", .valid = true },
        .{ .perturb = "(i32.store8 (i32.const 515) (i32.const 255))" },
        .{ .perturb = "(i32.store16 (i32.const 511) (i32.const 65535))" },
        .{ .before = "(local.set $n (i32.const 1))" },
        .{ .push = "(local.set $n (i32.add (local.get $n) (i32.const 1)))" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), "(module (memory 1) (func $edit " ++ case.perturb ++ ") (func $next (call $edit)) " ++
            \\ (func $run (export "run") (param $mask i32)
            \\   (local $n i32) (local $i i32) (local $v i32)
        ++ case.before ++
            \\   (loop $fill
            \\     (if (i32.and (local.get $mask) (i32.shl (i32.const 1) (local.get $i))) (then
            \\       (i32.store8 offset=512 (local.get $n) (local.get $i))
            \\       (local.set $n (i32.add (local.get $n) (i32.const 1)))))
        ++ case.push ++
            \\     (br_if $fill (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 8))))
            \\   (loop $drain
            \\     (if (i32.ge_u (local.tee $n (i32.sub (local.get $n) (i32.const 1))) (i32.const 8)) (then return))
            \\     (local.set $v (i32.load8_u offset=512 (local.get $n)))
            \\     (drop (i32.load8_u offset=256 (local.get $v)))
            \\     (call $next)
        ++ std.fmt.comptimePrint(" (i32.store offset={d} (local.get $v) (i32.const 0)) ", .{case.at}) ++
            \\     (if (local.get $v) (then (drop (local.get $n))))
            \\     (local.set $n (i32.add (local.get $n) (i32.eqz (local.get $mask))))
            \\     (local.set $mask (i32.const 1))
            \\     (br_if $drain (local.get $n)))))
        , &.{});
        const read = for (r.sites.items) |site| {
            if (site.offset == 256) break site;
        } else return error.MissingRead;
        try std.testing.expectEqual(if (case.valid) @as(u32, 7) else @as(u32, 255), read.address_max);
    }
}

test "a joined position and loop limit retain their common split only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout =
        \\wat.array(subject, "$row", "0", 512, "i8", 256);
        \\wat.access(subject, "$put", "$row", "i32.store", "0", 0);
    ;
    const run =
        \\(module (memory 1)
        \\ (func (export "run") (param $x i32) (param $n i32) (param $mode i32) (local $i i32)
        \\  (local.set $x (i32.and (local.get $x) (i32.const 252)))
        \\  (local.set $n (i32.and (local.get $n) (i32.const 252)))
        \\  (if (i32.gt_u (i32.add (local.get $x) (local.get $n)) (i32.const 256)) (then return))
        \\  (if (local.get $mode) (then
        \\   (local.set $x (i32.shr_u (local.get $x) (i32.const 1)))
        \\   (local.set $n (i32.shr_u (local.get $n) (i32.const 1)))))
    ;
    const loop =
        \\  (if (i32.eqz (local.get $n)) (then return))
        \\  (loop $next
        \\   (call $put (i32.add (local.get $x) (local.get $i)) (i32.const 0))
        \\   (br_if $next (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $n))))))
    ;
    const good = try checkedStorage(a, layout, run ++ loop);
    try std.testing.expectEqual(252, good.sites.items[0].address_max);
    try std.testing.expect(good.sites.items[0].live_allocation);
    const changed = try checkedStorage(a, layout, run ++
        \\ (local.set $mode (i32.load8_u (i32.const 16)))
        \\ (if (local.get $mode) (then (local.set $n (i32.const 252))))
    ++ loop);
    try std.testing.expect(!changed.sites.items[1].live_allocation);
}

test "SSA induction follows affine calls with a scaled runtime increment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $advance (param i32 i32) (result i32)
        \\   (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
        \\ (func (export "walk") (param i32) (local i32 i32)
        \\   (local.set 1 (i32.const 65448))
        \\   (loop $again
        \\     (drop (i32.load (local.get 1)))
        \\     (drop (i32.load offset=1 (local.get 1)))
        \\     (local.set 1 (call $advance (local.get 1) (i32.and (local.get 0) (i32.const 3))))
        \\     (br_if $again (i32.lt_u (local.tee 2 (i32.add (local.get 2) (i32.const 1))) (i32.const 8))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "a 256 word induction table includes its last element and the last physical byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The last stored value is 65277 + 255 = 65532.
    try checkTableProbe(a, .{}, true);
    try checkTableProbe(a, .{ .final_offset = "1" }, false);
    try checkTableProbe(a, .{ .count = "255" }, false);
    try checkTableProbe(a, .{ .lookup_field = "4" }, false);
    try checkTableProbe(a, .{ .after = "(i32.store8 offset=1018 (local.get $base) (i32.const 1))" }, false);
}

test "an unrolled countdown and its scalar tail retain only the checked surplus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "8", "7", "8" }, .{ "4", "4", "3" }, 0..) |prefix, needed, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 32)
            \\ (func (export "walk") (param $p i32) (param $n i32) (param $stop i32)
            \\  (local.set $n (i32.and (local.get $n) (i32.const 255)))
            \\  (memory.fill (local.get $p) (i32.const 0)
            \\   (i32.add (i32.mul (local.get $n) (i32.const 4))
        ++ "(i32.const " ++ prefix ++ ")))" ++
            \\  (block $tail (loop $batch
            \\   (if (local.get $stop) (then return))
        ++ " (br_if $tail (i32.lt_u (local.get $n) (i32.const " ++ needed ++ ")))" ++
            \\   (drop (i32.load offset=20 (local.get $p)))
            \\   (local.set $p (i32.add (local.get $p) (i32.const 16)))
            \\   (local.set $n (i32.sub (local.get $n) (i32.const 4)))
            \\   (br $batch)))
            \\  (if (local.get $n) (then (loop $single
            \\   (drop (i32.load offset=8 (local.get $p)))
            \\   (local.set $p (i32.add (local.get $p) (i32.const 4)))
            \\   (br_if $single (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))))
        , &.{});
        try std.testing.expectEqual(3, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[1].status == .unproven);
        if (i < 2) try std.testing.expectEqual(i != 0, r.sites.items[2].status == .unproven);
    }
}

test "loop induction joins both local and helper seeds before narrowing the recurrence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "120", "65534" }, 0..) |seed, k| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 1)
            \\ (func $init
            \\   (i32.store (i32.const 0) (i32.const
        ++ " " ++ seed ++ ")))" ++
            \\ (func (export "run") (param i32) (local $i i32) (local $v i32)
            \\   (if (local.get 0) (then (call $init)) (else (i32.store (i32.const 0) (i32.const 100))))
            \\   (loop $each
            \\     (local.set $v (i32.load (i32.const 0)))
            \\     (drop (i32.load8_u (local.get $v)))
            \\     (i32.store (i32.const 0) (i32.add (local.get $v) (i32.const 3)))
            \\     (br_if $each (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 10))))))
        , &.{});
        try std.testing.expectEqual(1, r.memory_ssa.caller_forwarded);
        var checked = false;
        for (r.sites.items) |site| if (std.mem.eql(u8, site.instruction, "i32.load8_u")) {
            try std.testing.expectEqual(k == 0, site.independent);
            if (k == 0) try std.testing.expectEqual(147, site.address_max);
            checked = true;
        };
        try std.testing.expect(checked);
    }
}

test "parallel cursors carry argument order through a loop only for compatible strides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "5" }, 0..) |step, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 8)
            \\ (func $consume (param $p i32) (param $q i32)
            \\  (loop $next
            \\    (drop (i32.load (local.get $p)))
            \\    (drop (i32.load (local.get $q)))
            \\    (local.set $p (i32.add (local.get $p) (i32.const 4)))
        ++ " (local.set $q (i32.add (local.get $q) (i32.const " ++ step ++ ")))" ++
            \\    (br_if $next (i32.lt_u (local.get $p) (i32.const 131072)))))
            \\ (func (export "run") (param $p i32) (param $q i32)
            \\  (local.set $p (i32.and (local.get $p) (i32.const 131071)))
            \\  (if (i32.le_u (local.get $q) (local.get $p))
            \\    (then (call $consume (local.get $p) (local.get $q))))
            \\  (if (i32.ge_u (local.get $p) (i32.const 4))
            \\    (then (call $consume (local.get $p) (i32.sub (local.get $p) (i32.const 4)))))))
        , &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(.unproven, r.sites.items[0].status);
        try std.testing.expectEqual(i != 0, r.sites.items[1].status == .unproven);
    }
}

test "a post-tested clamped transfer covers zero or more bytes without borrowing" {
    for ([_]bool{ false, true }) |shifted| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            \\(module (memory 1)
            \\ (func $cap (param i32 i32) (result i32)
            \\   (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func (export "run") (param $n i32) (local $i i32) (local $part i32)
            \\   (if (i32.gt_u (local.get $n) (i32.const 128)) (then unreachable))
            ,
            if (shifted) "(local.set $i (i32.const 127))" else "",
            \\   (loop $more
            \\     (local.set $part (call $cap (i32.const 13) (i32.sub (local.get $n) (local.get $i))))
            \\     (memory.fill (i32.add (global.get $out) (local.get $i)) (i32.const 0) (local.get $part))
            \\     (br_if $more (i32.lt_u (local.tee $i (i32.add (local.get $i) (local.get $part))) (local.get $n))))))
        });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$out", "0", 256, "i8", 128);
        , wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        if (shifted) {
            try std.testing.expect(site.endMax() >= 396);
        } else {
            try std.testing.expectEqual(384, site.endMax());
        }
        try std.testing.expectEqual(!shifted, site.live_allocation);
    }
}

test "a post-tested reader sees the first complete record even for a zero count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "0", "1", "0" }, .{ "16", "16", "17" }, 0..) |initial, off, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 16)
            \\ (func (export "run") (param $base i32) (param $n i32)
            \\   (local $i i32)
            \\   (loop $write
            \\     (i32.store offset=16 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 20))) (i32.const 1))
            \\     (br_if $write (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
        ++ " (local.set $i (i32.const " ++ initial ++ "))" ++
            \\   (loop $read
        ++ " (drop (i32.load offset=" ++ off ++
            \\       (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 20)))))
            \\     (br_if $read (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))))
        , &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(i != 0, r.sites.items[1].status == .unproven);
        try std.testing.expect(!r.sites.items[1].independent);
    }
}
