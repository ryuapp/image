const std = @import("std");
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const repeatCalls = @import("fixtures.zig").repeatCalls;

test "compound guards preserve each caller's length and index alignment" {
    const module =
        \\(module (memory 1)
        \\ (func $index (param $n i32) (param $i i32) (param $flag i32) (result i32)
        \\   (if (i32.and (i32.ge_u (local.get $n) (local.get $i)) (i32.ne (local.get $flag) (i32.const 0)))
        \\     (then (return (local.get $i))))
        \\   (i32.const 0))
        \\ (func $use (param $p i32) (param $n i32) (param $i i32) (param $flag i32) (local $j i32)
        \\   (local.set $j (call $index (local.get $n) (local.get $i) (local.get $flag)))
        \\   (drop (i32.load16_u offset=4 (i32.add (local.get $p) (local.get $j))))
        \\   (drop (i32.load16_u offset=5 (i32.add (local.get $p) (local.get $j)))))
        \\ (func (export "run") (param $x i32) (param $flag i32)
        \\   (call $use (global.get $small) (i32.const 14)
        \\      (i32.and (local.get $x) (i32.const 248)) (local.get $flag))
        \\   (call $use (global.get $large) (i32.const 38)
        \\      (i32.and (local.get $x) (i32.const 248)) (local.get $flag))))
    ;
    for ([_]bool{ true, false }) |both| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const code = if (both) module else try std.mem.replaceOwned(u8, a, module, "i32.and (i32.ge_u", "i32.or (i32.ge_u");
        const r = try checkedStorage(a,
            \\wat.array(subject, "$small", "0", 128, "i8", 14);
            \\wat.array(subject, "$large", "0", 256, "i8", 38);
        , code);
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(both, r.sites.items[0].live_allocation);
        try std.testing.expect(!r.sites.items[1].live_allocation);
    }
}

test "caller specialization cannot discard an external invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.array(subject, "$x", "0", 128, "i32", 4);
    ,
        \\(module (memory 1)
        \\ (func $reader (export "read") (param i32 i32)
        \\   (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func (export "run") (call $reader (global.get $x) (i32.const 0))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "project caller rows into a shared memory query even beyond the replay limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wat =
        \\(module (memory 1)
        \\ (func $get (param $p i32) (param $n i32) (param $i i32)
        \\  (if (i32.lt_u (local.get $i) (local.get $n)) (then
        \\    (drop (i32.load8_u (i32.add (local.get $p) (local.get $i)))))))
        \\ (func (export "run") (param i32)
        \\  (call $get (i32.const 65500) (i32.const 36) (local.get 0))
    ;
    const calls = comptime blk: {
        var list: []const u8 = "";
        for (0..16) |_| list = list ++ "(call $get (i32.const 1) (i32.const 65535) (local.get 0))";
        break :blk list;
    };
    // A complete replay may discharge the exact fit and detach its
    // query. Move one caller past the boundary to test the SMT projection.
    const fit = try checkedModule(arena.allocator(), wat ++ calls ++ "))", &.{});
    try std.testing.expect(fit.sites.items[0].independent);
    const over = try std.mem.replaceOwned(u8, arena.allocator(), wat ++ calls ++ "))", "65500", "65501");
    const report = try checkedModule(arena.allocator(), over, &.{});
    const site = report.sites.items[0];
    try std.testing.expect(!site.independent);
    const formula = report.queries.keys()[site.independent_query orelse return error.MissingProjection];
    try std.testing.expect(std.mem.indexOf(u8, formula, "(or (and (bvugt end") != null);
    try std.testing.expectEqual(3, std.mem.count(u8, formula, "(and (bvugt end "));
}

test "loop summaries replay pure calls but exclude transitive mutable reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const code =
        \\(module (memory 1) (global $g (mut i32) (i32.const 0))
        \\ (func $mask (param i32) (result i32) (i32.and (local.get 0) (i32.const 255)))
        \\ (func $read (result i32) (global.get $g))
        \\ (func $outer (result i32) (call $read))
        \\ (func (export "run") (param $x i32) (local $p i32) (local $q i32)
        \\  (global.set $g (i32.const 0))
        \\  (loop
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load (local.get $q)))
        \\   (local.set $p (call $mask (local.get $x)))
        \\   (global.set $g (local.get $x))
        \\   (local.set $q (call $outer))
        \\   (br_if 0 (local.get $x)))))
    ;
    const r = try checkedModule(arena.allocator(), code, &.{});
    try std.testing.expectEqual(255, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "caller replay requires evidence for every feasible arm and at least one visit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\(module (memory 1)
        \\ (func $inner (param $flag i32) (param $p i32) (param $q i32)
        \\  (if (i32.and (local.get $flag) (i32.const 1)) (then (drop (i32.load (local.get $p)))))
        \\  (if (i32.eqz (local.get $flag)) (then (drop (i32.load (local.get $p)))))
        \\  (if (i32.const 0) (then (drop (i32.load (local.get $q))))))
        \\ (func $run (export "run") (param i32)
        \\  (call $inner (i32.const 1) (i32.const 0) (local.get 0))
        \\  (call $inner (i32.const 2) (local.get 0) (local.get 0))
        \\  (call $inner (i32.const 0) (local.get 0) (local.get 0))))
    ;
    // Only one odd value in [0,2]. Its projected interval selects
    // the correct argument tuple without replaying any callers.
    const compact = try checkedModule(arena.allocator(), source, &.{});
    try std.testing.expectEqual(0, compact.sites.items[0].call_contexts);
    try std.testing.expectEqual(0, compact.sites.items[0].address_max);
    try std.testing.expect(compact.sites.items[0].independent);
    try std.testing.expect(compact.sites.items[1].status == .unproven);
    try std.testing.expect(compact.sites.items[2].status == .unproven);
    // The hull [1,3] still includes the even middle caller.
    const wider = try std.mem.replaceOwned(u8, arena.allocator(), source, "(call $inner (i32.const 1)", "(call $inner (i32.const 3)");
    const r = try checkedModule(arena.allocator(), wider, &.{});
    try std.testing.expectEqual(3, r.sites.items[0].call_contexts);
    try std.testing.expect(r.sites.items[0].status == .dominated);
    try std.testing.expect(r.sites.items[1].status == .unproven);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "nested private updates replay only a determined exit and discard partial traces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (global $x (mut i32) (i32.const 0))
        \\ (global $y (mut i32) (i32.const 0))
        \\ (func $set (param i32)
        \\   (global.set $x (local.get 0))
        \\   (global.set $y (global.get $x)))
        \\ (func $choose (param i32)
        \\   (global.set $x (i32.const 400))
        \\   (block (loop
        \\     (br_if 1 (i32.eq (local.get 0) (global.get $y)))
        \\     (global.set $x (local.get 0)))))
        \\ (func $wrapper (param i32)
        \\   (call $set (local.get 0))
        \\   (call $choose (local.get 0)))
        \\ (func (export "run") (param i32 i32)
        \\   (call $wrapper (local.get 0))
        \\   (drop (i32.load (global.get $x)))
        \\   (call $choose (local.get 1))
        \\   (drop (i32.load (global.get $x)))))
    , &.{});
    try std.testing.expectEqual(400, r.sites.items[0].address_max);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "bounded helper replay specializes expressions and preserves the unrestricted caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $cap (param i32 i32) (result i32)
        \\  (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
        \\ (func $scale (param i32 i32) (result i32) (local i32)
        \\  (local.set 2 (call $cap (local.get 0) (local.get 1)))
        \\  (i32.shl (local.get 2) (i32.const 2)))
        \\ (func (export "run") (param i32 i32)
        \\  (drop (i32.load (call $scale (local.get 0) (i32.const 16383))))
        \\  (drop (i32.load (call $scale (local.get 0) (local.get 1))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expect(r.sites.items[1].status == .unproven);
}

test "tuple projections specialize independently and distinct exits keep their union" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func $pair (param i32 i32) (result i32 i32)
        \\   (if (local.get 1)
        \\     (then (return (local.get 0) (i32.const 3))))
        \\   (local.get 0) (i32.const 5))
        \\ (func (export "run") (param i32) (local i32 i32)
        \\   (call $pair (i32.const 11) (local.get 0)) (local.set 2) (local.set 1)
        \\   (drop (i32.load8_u (local.get 1)))
        \\   (drop (i32.load8_u (local.get 2)))
        \\   (call $pair (i32.const 17) (local.get 0)) drop (local.set 1)
        \\   (drop (i32.load8_u (local.get 1)))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual([2]u32{ 1 << 11, 0 }, sites[0].address_residues.?);
    try std.testing.expectEqual([2]u32{ (1 << 3) | (1 << 5), 0 }, sites[1].address_residues.?);
    try std.testing.expectEqual([2]u32{ 1 << 17, 0 }, sites[2].address_residues.?);
}

test "allocation requests are replayed in the producing activation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $slot (mut i32) (i32.const 0))
        \\ (func $make (param i32) (result i32) (call $take (local.get 0)))
        \\ (func $publish (param i32) (global.set $slot (call $make (local.get 0))))
        \\ (func (export "run") (param i32)
        \\   (call $publish (i32.const 16))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $publish (i32.const 15))
        \\   (drop (i32.load offset=12 (global.get $slot)))
        \\   (call $publish (local.get 0))
        \\   (drop (i32.load offset=12 (global.get $slot)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0, site.live_allocation);
}

test "guarded argument tuples preserve live extents beyond caller replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const calls = " (call $read (i32.const 0) (i32.const 0) (i32.const 0))";
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param $tag i32) (param $p i32) (param $len i32)
        \\   (if (local.get $tag) (then
        \\    (memory.fill (local.get $p) (i32.const 0) (local.get $len))
        \\    (call $reset)
        \\    (memory.fill (local.get $p) (i32.const 0) (local.get $len)))))
        \\ (func (export "run") (param $n i32)
        \\   (call $read (i32.const 1) (call $take (local.get $n)) (local.get $n))
    ++ (comptime repeatCalls(calls)) ++ "))", &.{});
    try std.testing.expectEqual(0, r.sites.items[0].call_contexts);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "split queries keep every unresolved arm and preserve independent evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\(func $run (export "run") (param $x i32) (param $f i32) (local $y i32)
        \\ (local.set $x (i32.and (local.get $x) (i32.const 65532)))
        \\ (if (local.get $f)
        \\  (then (local.set $y (i32.xor (local.get $x) (i32.const 65532))))
        \\  (else (local.set $y (i32.const 0))))
        \\ (drop (i32.load (i32.add (local.get $x) (local.get $y))))
        \\ (drop (i32.load offset=1 (i32.add (local.get $x) (local.get $y))))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    const safe = r.sites.items[0];
    try std.testing.expect(safe.independent_path_query != null);
    try std.testing.expect(safe.independent_path_query != safe.independent_query);
    // A scheduled query does not count as proof until the solver confirms it.
    try std.testing.expectEqual(.unproven, safe.status);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
}

test "decision replay preserves capacity on both edges and evaluates both select inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const branch = try checkedModule(a,
        \\(module (memory 1 2)
        \\(func $run (export "run") (param $a i32) (param $b i32) (local $p i32)
        \\ (if (i32.and (local.get $a) (local.get $b))
        \\  (then
        \\    (if (i32.eq (memory.grow (i32.const 1)) (i32.const -1)) (then unreachable))
        \\    (local.set $p (i32.const 65536)))
        \\  (else (local.set $p (i32.const 65532))))
        \\ (drop (i32.load (local.get $p)))
        \\ (drop (i32.load offset=1 (local.get $p)))))
    , &.{});
    try std.testing.expectEqual(2, branch.sites.items.len);
    try std.testing.expect(branch.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, branch.sites.items[1].status);
    const selected = try checkedModule(a,
        \\(module (memory 1)
        \\(func $run (export "run") (param $p i32) (local $addr i32)
        \\ (local.set $addr (select (local.get $p) (i32.const 0) (i32.lt_u (local.get $p) (i32.const 65533))))
        \\ (drop (i32.load (local.get $addr)))
        \\ (drop (i32.load offset=1 (local.get $addr)))
        \\ (drop (select (i32.load (local.get $p)) (i32.const 0) (i32.const 0)))))
    , &.{});
    try std.testing.expectEqual(3, selected.sites.items.len);
    try std.testing.expect(selected.sites.items[0].independent);
    try std.testing.expectEqual(.unproven, selected.sites.items[1].status);
    try std.testing.expectEqual(.unproven, selected.sites.items[2].status);
}

test "streamed call families require all arguments and preserve external entry points" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\(module (memory 1)
        \\ (func $read (param $x i32) (param $y i32)
        \\   (drop (i32.load (i32.xor (local.get $x) (local.get $y)))))
        \\ (func $external (export "external") (param $x i32) (param $y i32)
        \\   (drop (i32.load (i32.xor (local.get $x) (local.get $y)))))
        \\ (func (export "run")
    ;
    const calls = comptime blk: {
        var text: []const u8 = "";
        @setEvalBranchQuota(100000);
        for (0..18) |i| {
            const args = std.fmt.comptimePrint(" (i32.const {d}) (i32.const {d})", .{ i * 65536, i * 65536 + 4 });
            text = text ++ " (call $read" ++ args ++ ") (call $external" ++ args ++ ")";
        }
        break :blk text;
    };
    const good = try checkedModule(arena.allocator(), prefix ++ calls ++ "))", &.{});
    for (good.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) {
            try std.testing.expect(site.independent);
            try std.testing.expectEqual(18, site.call_contexts);
        } else try std.testing.expect(site.status == .unproven);
    }
    const mixed = try checkedModule(arena.allocator(), prefix ++ calls ++ " (call $read (i32.const 0) (i32.const 65536))))", &.{});
    for (mixed.sites.items) |site| try std.testing.expect(site.status == .unproven);
}

test "replay budgets retain unrestricted edges alongside complete small families" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const core = checkedAllocatorModule ++
        \\ (func $leaf (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $mixed (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $large (param i32)
        \\  (call $leaf (call $take (i32.const 4)) (i32.const 0))
        \\  (call $mixed (local.get 0) (i32.const 0)))
        \\ (func $small (param i32 i32)
        \\  (call $leaf (local.get 0) (local.get 1))
        \\  (call $mixed (local.get 0) (local.get 1)))
        \\ (func (export "run") (param i32)
        \\  (call $small (call $take (i32.const 4)) (i32.const 0))
        \\  (call $small (call $take (i32.const 36)) (i32.const 32))
    ;
    const many = comptime blk: {
        var text: []const u8 = "";
        for (0..11) |_| text = text ++ " (call $large (local.get 0))";
        break :blk text;
    };
    const r = try checkedModule(arena.allocator(), core ++ many ++ "))", &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$leaf")) {
            try std.testing.expect(site.live_allocation);
            try std.testing.expectEqual(3, site.call_contexts);
        } else {
            try std.testing.expect(!site.live_allocation);
            try std.testing.expectEqual(.unproven, site.status);
        }
    }
}

test "nested replay preserves correlated offsets and includes external entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $leaf (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $mixed (param i32 i32)
        \\  (drop (i32.load (i32.add (local.get 0) (local.get 1)))))
        \\ (func $wrapper (param i32 i32)
        \\  (call $leaf (local.get 0) (local.get 1))
        \\  (call $mixed (local.get 0) (local.get 1)))
        \\ (func $outer (param i32 i32) (call $wrapper (local.get 0) (local.get 1)))
        \\ (func (export "other") (param i32)
        \\  (call $leaf (call $take (i32.const 8)) (i32.const 4))
        \\  (call $mixed (local.get 0) (i32.const 0)))
        \\ (func (export "run")
        \\  (call $outer (call $take (i32.const 4)) (i32.const 0))
        \\  (call $outer (call $take (i32.const 36)) (i32.const 32))))
    , &.{});
    try std.testing.expectEqual(2, r.sites.items.len);
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$leaf")) {
            try std.testing.expect(site.live_allocation);
            try std.testing.expectEqual(3, site.call_contexts);
        } else try std.testing.expect(!site.live_allocation);
    }
}

test "finite SSA replay includes internal extrema on both sides of an early return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 64)
        \\ (func $curve (param $x i32) (result i32)
        \\   (i32.mul (local.get $x) (i32.sub (i32.const 32) (local.get $x))))
        \\ (func $choose (export "choose") (param $x i32) (param $mode i32) (result i32)
        \\   (if (local.get $mode) (then (return (call $curve (local.get $x)))))
        \\   (i32.add (local.get $x) (i32.const 15)))
        \\ (func (export "read") (param $x i32) (param $mode i32)
        \\   (local $i i32)
        \\   (local.set $i (call $choose (i32.and (local.get $x) (i32.const 31))
        \\     (i32.and (local.get $mode) (i32.const 1))))
        \\   (drop (i32.load8_u offset=65279 (local.get $i)))
        \\   (drop (i32.load8_u offset=65280 (local.get $i))))
        \\ (func (export "wider") (param $x i32)
        \\   (drop (i32.load8_u (call $choose (i32.and (local.get $x) (i32.const 63)) (i32.const 1))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].independent);
    try std.testing.expectEqual(256, r.sites.items[0].address_max);
    try std.testing.expectEqual(.unproven, r.sites.items[1].status);
    try std.testing.expectEqual(.unproven, r.sites.items[2].status);
}

test "SSA replay bounds counted loops separately across effectful calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1 64)
        \\ (global $state (mut i32) (i32.const 0))
        \\ (func $next (result i32)
        \\   (global.set $state (i32.shr_u (global.get $state) (i32.const 1)))
        \\   (i32.and (global.get $state) (i32.const 1)))
        \\ (func $fold (param $count i32) (result i32) (local $x i32)
        \\   (loop $more
        \\     (local.set $x (i32.or (i32.shl (local.get $x) (i32.const 1)) (call $next)))
        \\     (br_if $more (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))
        \\   (local.get $x))
        \\ (func (export "run") (param i32)
        \\   (global.set $state (local.get 0))
        \\   (drop (i32.load (i32.shl (i32.const 1) (call $fold (i32.const 2)))))
        \\   (drop (i32.load (call $fold (i32.const 8))))
        \\   (drop (i32.load (call $fold (i32.const 20))))
        \\   (drop (i32.load (call $fold (local.get 0))))
        \\   (drop (i32.load (call $fold (i32.const 0))))))
    , &.{});
    const sites = r.sites.items;
    try std.testing.expectEqual(5, sites.len);
    try std.testing.expectEqual(8, sites[0].address_max);
    try std.testing.expectEqual(255, sites[1].address_max);
    try std.testing.expectEqual(1048575, sites[2].address_max);
    for (sites[2..]) |site| try std.testing.expectEqual(.unproven, site.status);
}
