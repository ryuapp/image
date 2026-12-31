const std = @import("std");
const S = []const u8;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const flexLayout = @import("fixtures.zig").flexLayout;
const flexModule = @import("fixtures.zig").flexModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;
const repeatCalls = @import("fixtures.zig").repeatCalls;

test "select preserves a guaranteed prefix but only a common allocating call" {
    for ([_]bool{ true, false }) |same| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func (export "run") (param i32) (local $p i32)
            \\  (local.set $p (call $take (i32.const 8)))
            \\  (drop (i32.load (select (i32.add (local.get $p) (i32.const 4))
            ,
            if (same) "(local.get $p)" else "(call $take (i32.const 4))",
            "(local.get 0))))))",
        }), &.{});
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(same, site.allocation_call != null);
    }
}

test "a request must have enough bytes on every partition of its size" {
    for ([_]bool{ true, false }) |same| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func (export "run") (param $x i32) (param $y i32) (local $n i32)
            \\  (local.set $n (select (i32.const 24) (i32.const 0) (i32.lt_u (local.get $x) (i32.const 16))))
            \\  (drop (i32.load offset=20 (call $take (i32.add (local.get $n)
            \\   (select (i32.const 48) (i32.const 0) (i32.ge_u
            ,
            if (same) "(local.get $x)" else "(local.get $y)",
            "(i32.const 8)))))))))",
        }), &.{});
        const site = r.sites.items[0];
        const source = r.allocation_sources[site.provenance.sources[0]];
        try std.testing.expectEqual(if (same) @as(u32, 24) else 0, source.requested_min);
        try std.testing.expectEqual(source.requested_min, source.guaranteed_bytes);
        try std.testing.expectEqual(same, site.live_allocation);
    }
}

test "the allocating caller owns both private uses until the last use, unless the pointer escapes" {
    for ([_]bool{ false, true }) |publish| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (global $out (mut i32) (i32.const 0))
            \\ (func $put (param i32) (i32.store (local.get 0) (i32.const 1)))
            \\ (func $relay (param i32) (call $put (local.get 0)))
            \\ (func $get (param i32) (drop (i32.load (local.get 0))))
            \\ (func (export "run") (local $p i32)
            \\   (local.set $p (call $take (i32.const 4)))
            \\   (call $relay (local.get $p))
            \\   (call $get (local.get $p))
            ,
            if (publish) "(global.set $out (local.get $p))" else "",
            "))",
        }), &.{});
        try std.testing.expectEqual(2, r.sites.items.len);
        for (r.sites.items) |site| {
            try std.testing.expect(site.live_allocation);
            try std.testing.expect(site.birth != null);
            try std.testing.expect(site.local_reference == null);
            try std.testing.expectEqual(@intFromBool(!publish), site.reference_owners.len);
            try std.testing.expectEqual(@intFromBool(!publish), site.borrows.len);
            if (!publish) {
                const root = r.allocation_sources[site.birth.?.path[0]];
                try std.testing.expectEqual(root.function_index, site.borrows[0].function_index);
                try std.testing.expectEqual(root.instruction_index, site.borrows[0].root_instruction);
            }
        }
        const c = try r.safetyCounts();
        try std.testing.expectEqual(1, c.distinct_site_pairs_with_write);
        try std.testing.expectEqual(0, c.disjoint_site_pairs + c.additional_pairs_separate_while_live);
    }
}

test "the same checked suffix does not identify a common allocation on different caller edges" {
    for ([_]bool{ false, true }) |second| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $put (param $p i32) (param $n i32)
            \\   (if (i32.gt_u (local.get $n) (i32.const 100)) (then return))
            \\   (i32.store (local.get $p) (i32.const 0)))
            \\ (func (export "run") (param $n i32) (local $p i32)
            \\   (local.set $p (call $take (i32.add (local.get $n) (i32.const 4))))
            \\   (call $put (i32.add (local.get $p) (local.get $n)) (local.get $n))
            ,
            if (second) "(local.set $p (call $take (i32.add (local.get $n) (i32.const 4))))" else "",
            \\   (call $put (i32.add (local.get $p) (local.get $n)) (local.get $n))))
            ,
        }), &.{});
        const site = r.sites.items[0];
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(!second, site.allocation_call != null);
        try std.testing.expectEqual(!second, site.birth != null);
    }
}

test "a byte step can borrow a returned element bound only from the same path" {
    const module =
        \\(module (memory 1 1)
        \\ (func $scale (param i32) (result i32) (i32.shl (local.get 0) (i32.const 2)))
        \\ (func $limit (param i32)
        \\   (if (i32.gt_u (local.get 0) (i32.const 128)) (then unreachable)))
        \\ (func (export "scan") (param $count i32) (param $other i32) (param $cond i32)
        \\   (local $step i32) (local $p i32)
        \\   (local.set $p (global.get $items))
        \\   (loop $walk
        \\     (if (i32.gt_u (local.get $p) (i32.const 252)) (then return))
        \\     (drop (i32.load (local.get $p)))
        \\     (local.set $step (call $scale (local.get $count)))
        \\     (if (local.get $cond) (then (local.set $step (call $scale (local.get $count)))))
        \\     (call $limit (local.get $count))
        \\     (local.set $p (i32.add (local.get $p) (local.get $step)))
        \\     (br $walk))))
    ;
    for ([_][]const u8{ "$count", "$other" }, 0..) |arg, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const replacement = try std.mem.concat(a, u8, &.{ "(then (local.set $step (call $scale (local.get ", arg });
        const r = try checkedStorage(a,
            \\wat.array(subject, "$items", "0", 128, "i8", 128);
        , try std.mem.replaceOwned(u8, a, module, "(then (local.set $step (call $scale (local.get $count", replacement));
        try std.testing.expectEqual(i == 0, r.sites.items[0].live_allocation);
    }
}

test "one shorter caller prevents a common allocation guarantee" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param i32 i32)
        \\   (memory.fill (local.get 0) (i32.const 0) (local.get 1)))
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 0 (i32.and (local.get 0) (i32.const 1023)))
        \\   (local.set 1 (call $take (i32.add (local.get 0) (i32.const 4))))
        \\   (call $read (i32.add (local.get 1) (i32.const 4)) (local.get 0))
        \\   (call $read (i32.add (local.get 1) (i32.const 5)) (local.get 0))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "cyclic copies keep only common bounds and live borrows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "f") (param $x i32) (local $a i32) (local $b i32) (local $p i32) (local $q i32)
        \\  (local.set $p (call $take (i32.const 64)))
        \\  (local.set $q (call $take (i32.const 16)))
        \\  (loop $next
        \\   (drop (i32.load (local.get $a)))
        \\   (drop (v128.load (local.get $p)))
        \\   (drop (i32.load offset=16 (local.get $p)))
        \\   (local.set $a (local.get $b))
        \\   (local.set $b (i32.and (local.get $x) (i32.const 1023)))
        \\   (local.set $p (local.get $q))
        \\   (br_if $next (local.get $x)))
        \\  (loop $late
        \\   (drop (i32.load (local.get $p)))
        \\   (call $reset)
        \\   (br_if $late (local.get $x)))))
    , &.{});
    try std.testing.expectEqual(1023, r.sites.items[0].address_max);
    try std.testing.expect(r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
    try std.testing.expect(!r.sites.items[3].live_allocation);
}

test "each projected array keeps its own reservation through private forwarding calls" {
    inline for (.{ 48, 47 }) |capacity| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$front", "$base", 4, "i8", 4);
            \\wat.relative(subject, "$back", "$base", 44, "i8", 4);
        , checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $read (param $offset i32)
            \\   (drop (i32.load (i32.add (global.get $base) (local.get $offset)))))
            \\ (func $pass (param i32) (call $read (local.get 0)))
            \\ (func $small
            \\   (global.set $base (i32.const 32))
            \\   (call $check (global.get $base) (i32.const 8))
            \\   (call $pass (global.get $front)))
            \\ (func $large
            \\   (global.set $base (i32.const 256))
            \\   (call $check (global.get $base) (i32.const
        ++ std.fmt.comptimePrint(" {d}))", .{capacity}) ++
            \\   (call $pass (global.get $back)))
            \\ (func (export "run") (call $small) (call $large)))
        );
        const site = r.sites.items[0];
        try std.testing.expectEqual(capacity == 48, site.live_allocation);
        if (capacity == 48) {
            try std.testing.expectEqual(2, site.relative_extents.len);
            try std.testing.expectEqual(2, site.provenance.sources.len);
            for (site.provenance.sources) |id| {
                const src = r.allocation_sources[id];
                const view = r.relative_views[src.relative_view.?];
                try std.testing.expectEqualStrings(if (view.offset == 4) "$small" else "$large", src.function);
            }
        }
    }
}

test "indexed allocation demands cross returns and preserve the intervening epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $choose (param i32 i32) (result i32)
        \\   (if (result i32) (local.get 1)
        \\     (then (i32.add (local.get 0) (i32.and (local.get 1) (i32.const 12))))
        \\     (else (call $reset) (call $take (i32.const 4)))))
        \\ (func (export "run") (param i32) (local $p i32)
        \\   (drop (call $choose (i32.const 0) (local.get 0)))
        \\   (local.set $p (call $choose (call $take (i32.const 16)) (local.get 0)))
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (loop $again
        \\     (drop (i32.load (local.get $p)))
        \\     (call $reset)
        \\     (br_if $again (local.get 0)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[0].joined_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "a stored allocation crosses memory SSA joins only in a preserved epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param i32) (local i32)
        \\   (local.set 1 (call $take (i32.const 12)))
        \\   (if (local.get 0)
        \\     (then (i32.store (i32.const 32) (local.get 1)))
        \\     (else (i32.store (i32.const 32) (i32.add (local.get 1) (i32.const 4)))))
        \\   (drop (i32.load offset=4 (i32.load (i32.const 32))))
        \\   (drop (i32.load offset=5 (i32.load (i32.const 32))))))
    , &.{});
    try std.testing.expect(r.sites.items[3].live_allocation);
    try std.testing.expect(!r.sites.items[5].live_allocation);
    const stale = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run")
        \\   (i32.store (i32.const 32) (call $take (i32.const 16)))
        \\   (call $reset)
        \\   (drop (i32.load (i32.load (i32.const 32))))))
    , &.{});
    try std.testing.expect(!stale.sites.items[2].live_allocation);
}

test "a join of allocation sites keeps the request local to each predecessor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $pair (param i32) (result i32 i32)
        \\   (if (local.get 0) (then (return (i32.const 1) (call $take (i32.const 8)))))
        \\   (i32.const 2) (i32.add (call $take (i32.const 32)) (i32.const 20)))
        \\ (func (export "run") (param i32) (local i32)
        \\   (call $pair (local.get 0)) (local.set 1) drop
        \\   (drop (i32.load offset=4 (local.get 1)))
        \\   (drop (i32.load offset=5 (local.get 1)))
        \\   (call $reset)
        \\   (drop (i32.load (local.get 1)))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expectEqual(2, r.sites.items[0].provenance.sources.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(r.sites.items[0].joined_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(!r.sites.items[2].live_allocation);
}

test "indexed calls can use reserved headroom with an exact composite size" {
    const body = flexModule ++
        \\ (func $consume (param $p i32)
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (drop (i32.load offset=2 (local.get $p))))
        \\ (func $walk (param $count i32) (local $i i32) (local $ptr i32)
        \\   (local.set $ptr (global.get $base))
        \\   (block $done (loop $next
        \\     (br_if $done (i32.ge_u (local.get $i) (local.get $count)))
        \\     (call $consume (i32.add (local.get $ptr) (local.get $i)))
        \\     (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\     (br $next))))
        \\ (func (export "run") (param $count i32) (param $extra i32)
        \\   (if (i32.gt_u (local.get $count) (i32.const 1024)) (then unreachable))
        \\   (call $resize (i32.add (local.get $count) (i32.and (local.get $extra) (i32.const 31))))
        \\   (call $walk (local.get $count))))
    ;
    for ([_]struct { from: S, to: S, valid: bool = false }{
        .{ .from = "offset=1", .to = "offset=1", .valid = true },
        .{ .from = "(i32.and (local.get $extra) (i32.const 31))", .to = "(local.get $extra)" },
        .{ .from = "(call $walk (local.get $count))", .to = "(call $walk (local.get $extra))" },
        .{ .from = "(block $done", .to = "(call $resize (local.get $count)) (block $done" },
        .{ .from = "(block $done", .to = "(global.set $base (i32.const 200)) (block $done" },
        .{ .from = "(drop (i32.load offset=1", .to = "(call $resize (i32.const 1)) (drop (i32.load offset=1" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.replaceOwned(u8, a, body, case.from, case.to);
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(2, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
        try std.testing.expectEqual(0, r.sites.items[1].flex_extents.len);
    }
}

test "reservations starting at a typed head count only the requested bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), flexLayout, flexModule ++
        \\ (func $read (result i32) (i32.load offset=16 (global.get $base)))
        \\ (func (export "run") (param i32) (local $old i32)
        \\   (call $check (global.get $base) (i32.const 20))
        \\   (drop (call $read))
        \\   (drop (i32.load offset=17 (global.get $base)))
        \\   (local.set $old (global.get $base))
        \\   (drop (call $extend (global.get $base) (i32.const 32)))
        \\   (drop (i32.load offset=28 (global.get $base)))
        \\   (drop (i32.load offset=28 (local.get $old)))
        \\   (drop (i32.load offset=29 (global.get $base)))
        \\   (call $check (i32.add (global.get $base) (i32.const 8)) (i32.const 32))
        \\   (drop (i32.load offset=5 (global.get $base)))
        \\   (call $check (global.get $base) (local.get 0))
        \\   (memory.fill (global.get $base) (i32.const 0) (local.get 0))))
    );
    const expected = [_]bool{ false, true, false, false, false, true };
    try std.testing.expectEqual(expected.len + 1, r.sites.items.len);
    var i: usize = 0;
    for (r.sites.items) |site| {
        if (std.mem.eql(u8, site.function, "$read")) {
            try std.testing.expect(site.flex_extents.len != 0);
            continue;
        }
        try std.testing.expectEqual(expected[i], site.flex_extents.len != 0);
        i += 1;
    }
    try std.testing.expectEqual(expected.len, i);
}

test "transfer products follow argument permutations into the allocating helper" {
    const cases = [_]struct { reserve: S, between: S = "", valid: bool = false }{
        .{ .reserve = "(local.get 1)", .valid = true },
        .{ .reserve = "(i32.mul (i32.const 3) (local.get 1))", .valid = true },
        .{ .reserve = "(local.get 0)" },
        .{ .reserve = "(i32.shl (local.get 1) (i32.const 31))" },
        .{ .reserve = "(local.get 1)", .between = "(call $resize (i32.const 1))" },
        .{ .reserve = "(local.get 1)", .between = "(global.set $base (i32.const 12))" },
        .{ .reserve = "(local.get 1)", .between = "(local.set 0 (local.get 1))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const wat = try std.mem.concat(a, u8, &.{
            flexModule,
            \\ (func $allocate (param i32 i32) (call $resize
            ,
            case.reserve,
            \\ ))
            \\ (func $fill (param i32 i32) (memory.fill (global.get $base) (i32.const 1) (local.get 1)))
            \\ (func (export "run") (param i32 i32)
            \\   (if (i32.gt_u (local.get 0) (i32.const 2048)) (then unreachable))
            \\   (call $allocate (local.get 1) (local.get 0))
            ,
            case.between,
            " (call $fill (local.get 1) (local.get 0))))",
        });
        const r = try checkedStorage(a, flexLayout, wat);
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].flex_extents.len != 0);
    }
}

test "multiple incoming sizes stay paired with each branch allocation through a wrapper" {
    for (0..2) |short| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var wat: std.ArrayList(u8) = .empty;
        try wat.appendSlice(a, checkedAllocatorModule ++
            \\ (func $write (param $capacity i32) (param $index i32) (param $size i32)
            \\   (local $p i32)
            \\   (if (i32.and (local.get $index) (i32.const 1))
            \\     (then (local.set $p (call $take (local.get $capacity))))
            \\     (else (local.set $p (call $take (local.get $capacity)))))
            \\   (call $check (local.get $p) (i32.const 64))
            \\   (memory.fill (i32.add (local.get $p) (local.get $index)) (i32.const 9) (local.get $size)))
            \\ (func $pass (param i32 i32 i32)
            \\   (call $write (local.get 0) (local.get 1) (local.get 2)))
            \\ (func (export "run")
        );
        for (0..20) |i| {
            const start = i + 2;
            const bytes = i + 1;
            const capacity = start + bytes - (if (i == 7) short else 0);
            try wat.print(a, "(call $pass (i32.const {d}) (i32.const {d}) (i32.const {d}))", .{ capacity, start, bytes });
        }
        try wat.appendSlice(a, "))");
        const r = try checkedModule(a, wat.items, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expectEqual(20, site.width_max);
        try std.testing.expectEqual(short == 0, site.joined_allocation);
        try std.testing.expectEqual(short == 0, site.live_allocation);
    }
}

test "conditional accesses pair each reachable call with its own allocation" {
    inline for (.{ "(i32.const 0)", "(local.get 0)", "(i32.const 1)" }, 0..) |enable, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedStorage(arena.allocator(),
            \\wat.relative(subject, "$row", "$base", 8, "i8", 12);
            \\wat.array(subject, "$fixed", "0", 48, "i8", 12);
        , checkedAllocatorModule ++
            \\ (global $base (mut i32) (i32.const 0))
            \\ (func $use (param $view i32) (param $fixed i32) (param $size i32) (param $run i32)
            \\   (local $buf i32)
            \\   (local.set $buf (call $take (local.get $size)))
            \\   (if (local.get $run) (then
            \\     (drop (i32.load offset=8 (i32.add (global.get $base) (local.get $view))))
            \\     (memory.fill (local.get $fixed) (i32.const 0) (local.get $size))
            \\     (drop (i32.load offset=8 (local.get $buf))))))
            \\ (func (export "run") (param i32)
            \\   (global.set $base (i32.const 64))
            \\   (call $check (global.get $base) (i32.const 20))
            \\   (call $use (global.get $row) (global.get $fixed) (i32.const 12) (i32.const 1))
            \\   (call $use (i32.const 8) (i32.add (global.get $fixed) (i32.const 11)) (i32.const 4)
        ++ enable ++ ")))");
        try std.testing.expectEqual(3, r.sites.items.len);
        for (r.sites.items) |site| try std.testing.expectEqual(i == 0, site.live_allocation);
    }
}

test "a transfer must fit the request of every allocation invocation" {
    inline for (.{ 12, 13 }) |length| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
            \\ (func $write (param $bytes i32) (param $index i32) (param $n i32)
            \\   (local $p i32)
            \\   (local.set $p (call $take (local.get $bytes)))
            \\   (memory.fill (i32.add (local.get $p) (local.get $index)) (i32.const 7) (local.get $n)))
            \\ (func (export "run")
            \\   (call $write (i32.const 8) (i32.const 4) (i32.const 4))
            \\   (call $write (i32.const 28) (i32.const 16) (i32.const
        ++ std.fmt.comptimePrint(" {d}))))", .{length}), &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(length, r.sites.items[0].width_max);
        try std.testing.expectEqual(length == 12, r.sites.items[0].live_allocation);
    }
}

test "invocation-specific sizes cannot revive an earlier allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $write (param $bytes i32) (param $index i32)
        \\   (local $p i32)
        \\   (local.set $p (call $take (local.get $bytes)))
        \\   (call $reset)
        \\   (i32.store (i32.add (local.get $p) (local.get $index)) (i32.const 0)))
        \\ (func (export "run")
        \\   (call $write (i32.const 8) (i32.const 4))
        \\   (call $write (i32.const 28) (i32.const 24))))
    , &.{});
    try std.testing.expect(!r.sites.items[0].live_allocation);
}

test "deferred allocation follows calls in both directions without mixing argument sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $free (mut i32) (i32.const 80))
        \\ (func $place (param i32) (result i32) (local i32)
        \\   (local.set 1 (global.get $free))
        \\   (if (i32.gt_u (local.get 0) (i32.const 500)) (then unreachable))
        \\   (if (i32.gt_u (local.get 1) (i32.sub (i32.const 500) (local.get 0))) (then unreachable))
        \\   (global.set $free (i32.add (local.get 1) (local.get 0)))
        \\   (local.get 1))
        \\ (func $make (param i32) (result i32)
        \\   (call $place (local.get 0))
        \\   (call $reserve (global.get $free)))
        \\ (func $write (param i32) (i32.store (local.get 0) (i32.const 42)))
        \\ (func $mixed (param i32) (i32.store (local.get 0) (i32.const 42)))
        \\ (func $public (export "public") (param i32) (i32.store (local.get 0) (i32.const 42)))
        \\ (func (export "run") (local $p i32)
        \\   (local.set $p (call $make (i32.const 12)))
        \\   (call $write (local.get $p))
        \\   (call $mixed (local.get $p))
        \\   (call $public (local.get $p))
        \\   (drop (i32.load offset=8 (local.get $p)))
        \\   (local.set $p (call $make (i32.const 2)))
        \\   (call $mixed (local.get $p))
        \\   (drop (i32.load (local.get $p)))))
    , &.{});
    var seen: usize = 0;
    for (r.sites.items) |site| {
        const expected = std.mem.eql(u8, site.function, "$write") or site.offset == 8;
        try std.testing.expectEqual(expected, site.live_allocation);
        seen += @intFromBool(expected);
    }
    try std.testing.expectEqual(2, seen);
}

test "deferred reservations cover returned offsets only after all exits update the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (global $limit (mut i32) (i32.const 0))
        \\ (func $append (param $x i32) (result i32) (local $end i32)
        \\   (local.set $x (i32.and (i32.load (local.get $x)) (i32.const 131071)))
    ;
    const suffix =
        \\   (local.set $end (i32.add (local.get $x) (i32.const 16)))
        \\   (global.set $limit (select (global.get $limit) (local.get $end) (i32.gt_u (global.get $limit) (local.get $end))))
        \\   (local.get $x))
        \\ (func $commit (call $reserve (global.get $limit)))
        \\ (func $run (export "run") (param i32 i32) (local $x i32) (local $y i32)
        \\   (local.set $x (call $append (i32.and (local.get 0) (i32.const 65532))))
        \\   (local.set $y (call $append (i32.and (local.get 1) (i32.const 65532))))
        \\   (call $commit)
        \\   (drop (i32.load offset=12 (local.get $x)))
        \\   (drop (i32.load offset=12 (local.get $y)))
        \\   (drop (i32.load offset=13 (local.get $x)))))
    ;
    const early = "(if (i32.and (local.get $x) (i32.const 1)) (then (return (local.get $x))))";
    inline for (.{ "", early }) |extra| {
        const r = try checkedModule(arena.allocator(), prefix ++ extra ++ suffix, &.{});
        var checked: usize = 0;
        for (r.sites.items) |site| {
            if (!std.mem.eql(u8, site.function, "$run")) continue;
            try std.testing.expectEqual(extra.len == 0 and site.offset == 12, site.independent);
            try std.testing.expect(!site.live_allocation);
            checked += 1;
        }
        try std.testing.expectEqual(3, checked);
    }
}

test "allocation epochs follow reachable exits, including alternate arms and block exits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func (export "run") (param $flag i32) (local $old i32) (local $p i32)
        \\  (loop
        \\   (local.set $old (call $take (i32.const 8)))
        \\   (if (local.get $flag)
        \\    (then (call $reset) (local.set $p (call $take (i32.const 4))))
        \\    (else (drop (i32.load (local.get $old))) (local.set $p (local.get $old))))
        \\   (drop (i32.load (local.get $old)))
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (block $done
        \\    (br_if $done (local.get $flag))
        \\    (call $reset)
        \\    (drop (call $take (i32.const 8))))
        \\   (drop (i32.load (local.get $p)))))
        \\ (func (export "other") (param $flag i32) (local $p i32)
        \\  (loop
        \\   (local.set $p (call $take (i32.const 8)))
        \\   (if (local.get $flag) (then (call $reset) (return)))
        \\   (drop (i32.load (local.get $p)))
        \\   (call $reset)
        \\   (drop (i32.load (local.get $p))))))
    , &.{});
    const expected = [_]bool{ true, false, true, false, false, true, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (r.sites.items, expected) |site, live| try std.testing.expectEqual(live, site.live_allocation);
}

test "returned address expressions retain only current allocation epochs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $seen (mut i32) (i32.const 0))
        \\ (func $offset (export "offset") (param $p i32) (param $n i32) (result i32)
        \\    (global.set $seen (local.get $n))
        \\    (i32.add (local.get $p) (local.get $n)))
        \\ (func $release (export "release") (param $p i32) (result i32)
        \\    (call $reset) (i32.add (local.get $p) (i32.const 4)))
        \\ (func (export "run") (local $p i32) (local $q i32)
        \\    (local.set $p (call $take (i32.const 8)))
        \\    (local.set $q (call $offset (local.get $p) (i32.const 4)))
        \\    (drop (i32.load (local.get $q)))
        \\    (drop (i32.load offset=4 (local.get $q)))
        \\    (drop (i32.load (call $release (local.get $p))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, live|
        try std.testing.expectEqual(live, site.live_allocation);
}

test "rounding the size preserves an unaligned start and excludes padding from borrows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $mark (result i32)
        \\  (if (i32.eqz (global.get $top)) (then unreachable)) (global.get $top))
        \\ (func $round (param i32) (result i32)
        \\  (if (i32.gt_u (local.get 0) (i32.const 262144)) (then unreachable))
        \\  (i32.and (i32.add (local.get 0) (i32.const 15)) (i32.const -16)))
        \\ (func $padded (param i32) (result i32) (local i32)
        \\  (local.set 1 (call $mark))
        \\  (global.set $top (call $extend (local.get 1) (call $round (local.get 0))))
        \\  (local.get 1))
        \\ (func (export "run") (local $p i32)
        \\  (global.set $top (i32.const 100))
        \\  (local.set $p (call $padded (i32.const 5)))
        \\  (drop (i32.load8_u offset=4 (local.get $p)))
        \\  (drop (i32.load8_u offset=5 (local.get $p)))
        \\  (drop (i32.load (call $padded (i32.const 4))))))
    , &.{});
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expectEqual(116, r.sites.items[2].address_max);
}

test "tuple arithmetic keeps per-call offsets paired with allocation sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $read (param i32 i32) (local i32)
        \\   (local.set 2 (i32.add (local.get 0) (i32.shl (local.get 1) (i32.const 2))))
        \\   (drop (i32.load (local.get 2)))
        \\   (drop (i32.load offset=1 (local.get 2))))
        \\ (func (export "run")
        \\   (call $read (call $take (i32.const 4)) (i32.const 0))
    ++ (comptime repeatCalls(" (call $read (call $take (i32.const 36)) (i32.const 8))")) ++ "))", &.{});
    try std.testing.expectEqual(17, r.sites.items[0].call_contexts);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
}

test "an aligned index into a completed range leaves one unit but no live borrow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 0)
        \\ (func (export "walk") (param $p i32) (param $size i32) (param $i i32)
        \\  (local.set $size (i32.and (local.get $size) (i32.const -4)))
        \\  (local.set $i (i32.and (local.get $i) (i32.const -4)))
        \\  (memory.fill (local.get $p) (i32.const 0) (local.get $size))
        \\  (if (i32.lt_u (local.get $i) (local.get $size)) (then
        \\    (drop (i32.load (i32.add (local.get $i) (local.get $p))))
        \\    (drop (i32.load offset=1 (i32.add (local.get $p) (local.get $i))))))))
    , &.{});
    try std.testing.expectEqual(3, r.sites.items.len);
    const load = r.sites.items[1];
    try std.testing.expect(load.status == .dominated);
    try std.testing.expect(!load.independent and !load.live_allocation);
    try std.testing.expect(r.sites.items[2].status == .unproven);
}

test "guarded variable sums transfer the reservation only if the carry is excluded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = checkedAllocatorModule ++
        \\ (func (export "run") (param $x i32) (param $n i32) (local $end i32)
        \\  (local.set $end (i32.add (local.get $x) (local.get $n)))
    ;
    const suffix =
        \\  (call $reserve (local.get $end))
        \\  (memory.fill (local.get $x) (i32.const 0) (local.get $n))))
    ;
    const carry = try checkedModule(arena.allocator(), prefix ++
        \\ (if (i32.lt_u (local.get $end) (local.get $x)) (then unreachable))
    ++ suffix, &.{});
    try std.testing.expect(carry.sites.items[0].independent);
    try std.testing.expect(carry.sites.items[0].address_max <= 262144);
    const space =
        \\ (if (i32.gt_u (local.get $x) (i32.sub (i32.const 262144) (local.get $n))) (then unreachable))
    ;
    const both = try checkedModule(arena.allocator(), prefix ++
        \\ (if (i32.gt_u (local.get $n) (i32.const 262144)) (then unreachable))
    ++ space ++ suffix, &.{});
    try std.testing.expect(both.sites.items[0].independent);
    const missing = try checkedModule(arena.allocator(), prefix ++ space ++ suffix, &.{});
    try std.testing.expect(missing.sites.items[0].status == .unproven);
    const absent = try checkedModule(arena.allocator(), prefix ++ suffix, &.{});
    try std.testing.expect(absent.sites.items[0].status == .unproven);
}

test "a loop's full displacement interval must fit in the same live allocation" {
    for ([_]struct { bias: S = "60", bytes: S = "94", tail: S = "", valid: bool = false }{
        .{ .valid = true }, .{ .bias = "59" }, .{ .bytes = "93" }, .{ .tail = "(call $reset)" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const module = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func (export "run") (param i32) (local $p i32) (local $i i32)
            \\  (local.set $p (i32.add (call $take (i32.const
            ,
            " ",
            case.bytes,
            ")) (i32.const ",
            case.bias,
            ")))",
            \\  (loop $body
            \\    (drop (i32.load (local.get $p)))
            \\    (local.set $p (i32.add (local.get $p) (select (i32.const -4) (i32.const 2) (local.get 0))))
            ,
            case.tail,
            \\    (br_if $body (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 16))))))
        });
        const r = try checkedModule(a, module, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.valid, r.sites.items[0].live_allocation);
    }
}

test "a return tag selects a live allocation only for its own call and epoch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $maybe (param i32) (result i32 i32)
        \\  (if (local.get 0) (then (return (i32.const 7) (call $take (i32.const 16)))))
        \\  (i32.const 8) (i32.const -1))
        \\ (func (export "run") (param i32 i32) (local $tag i32) (local $a i32) (local $b i32)
        \\  (call $maybe (local.get 0)) (local.set $a) (local.set $tag)
        \\  (call $maybe (local.get 1)) (local.set $b) drop
        \\  (if (i32.eq (local.get $tag) (i32.const 7)) (then
        \\   (drop (v128.load (local.get $a)))
        \\   (drop (v128.load (local.get $b)))
        \\   (call $reset)
        \\   (drop (v128.load (local.get $a)))))))
    , &.{});
    for (r.sites.items, [_]bool{ true, false, false }) |site, expected|
        try std.testing.expectEqual(expected, site.live_allocation);
}

test "a reloaded allocation retains the length of this invocation only" {
    for ([_]struct { between: S = "", valid: bool = false }{
        .{ .valid = true },
        .{ .between = "(call $reset)" },
        .{ .between = "(drop (call $publish (local.get 1)))" },
        .{ .between = "(local.set $n (local.get 1))" },
        .{ .between = "(i32.store (i32.const 16) (local.get 1))" },
    }) |item| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try checkedModule(a, try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $publish (param i32) (result i32)
            \\   (i32.store (i32.const 16) (call $take (local.get 0)))
            \\   (local.get 0))
            \\ (func $read (result i32) (i32.load (i32.const 16)))
            \\ (func (export "run") (param i32 i32) (local $n i32)
            \\   (local.set $n (call $publish (local.get 0)))
            ,
            item.between,
            \\   (memory.fill (call $read) (i32.const 0) (local.get $n))))
            ,
        }), &.{});
        var found = false;
        for (r.sites.items) |site| {
            if (!std.mem.eql(u8, site.instruction, "memory.fill")) continue;
            try std.testing.expectEqual(item.valid, site.live_allocation);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "a record walk charges the first unguarded iteration to its allocation suffix" {
    const cases = [_]struct { spare: S = "7", reset: S = "", count: S = "(local.get $n)", prefix: S = "(local.get $head)", fits: bool = false }{
        .{ .fits = true },
        .{ .spare = "6" },
        .{ .reset = "(call $reset)" },
        .{ .count = "(i32.add (local.get $n) (i32.const 2))" },
        .{ .prefix = "(i32.add (local.get $head) (i32.const 1))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $walk (param $ptr i32) (param $count i32) (local $index i32) (local $p i32)
            \\  (loop $next
            \\   (local.set $p (i32.add (local.get $ptr) (i32.mul (local.get $index) (i32.const 13))))
            \\   (call $check (local.get $p) (i32.const 7))
            \\   (i32.store offset=3 (local.get $p) (i32.const 9))
            \\   (br_if $next (i32.lt_u (local.tee $index (i32.add (local.get $index) (i32.const 1))) (local.get $count)))))
            \\ (func $wrap (param $n i32) (param $head i32) (param $base i32)
            ,
            case.reset,
            " (call $walk (i32.add (local.get $base) (i32.shl ",
            case.prefix,
            " (i32.const 1))) ",
            case.count,
            "))",
            \\ (func (export "run") (param $head i32) (param $n i32) (local $size i32)
            \\   (local.set $head (i32.and (local.get $head) (i32.const 255)))
            \\   (local.set $n (i32.and (local.get $n) (i32.const 127)))
            \\   (local.set $size (i32.add (i32.mul (local.get $head) (i32.const 2)) (i32.mul (local.get $n) (i32.const 13))))
            \\   (if (i32.gt_u (local.get $size) (i32.const 4096)) (then unreachable))
            \\   (call $wrap (local.get $n) (local.get $head) (call $take (i32.add (local.get $size)
            ,
            "(i32.const ",
            case.spare,
            "))))))",
        });
        const r = try checkedModule(a, text, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.fits, r.sites.items[0].live_allocation);
    }
}

test "caller projections use only dominant unsigned checks on the same actuals" {
    const guards =
        \\ (if (i32.gt_u (local.get $n) (i32.const 300)) (then unreachable))
        \\ (if (i32.gt_u (local.get $k) (i32.const 500)) (then unreachable))
    ;
    const cases = [_]struct { before: S = guards, after: S = "", k: S = "(local.get $prefix)", fits: bool = false }{
        .{ .fits = true },
        .{ .before = "", .after = guards },
        .{ .k = "(i32.const 2)" },
        .{ .before = "(if (local.get $n) (then " ++ guards ++ "))" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.mem.concat(a, u8, &.{
            checkedAllocatorModule,
            \\ (func $visit (param $base i32) (param $n i32) (param $k i32) (local $p i32)
            ,
            case.before,
            \\   (local.set $p (i32.add (local.get $base) (i32.mul (local.get $n) (i32.const 6))))
            \\   (call $check (local.get $p) (i32.const 4))
            \\   (drop (i32.load (local.get $p)))
            ,
            case.after,
            \\ )
            \\ (func $send (param $prefix i32) (param $size i32) (param $base i32) (local $a i32)
            \\   (local.set $a (i32.add (local.get $base) (i32.mul (local.get $prefix) (i32.const 8))))
            \\   (if (i32.eqz (local.get $base)) (then unreachable))
            \\   (call $visit (local.get $a) (local.get $size)
            ,
            " ",
            case.k,
            "))",
            \\ (func (export "run") (param i32 i32)
            \\   (call $send (local.get 0) (local.get 1) (call $take (i32.add (i32.const 4)
            \\     (i32.add (i32.mul (local.get 1) (i32.const 6)) (i32.mul (local.get 0) (i32.const 8))))))))
        });
        const r = try checkedModule(a, text, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.fits, r.sites.items[0].live_allocation);
    }
}

test "guarded windows require a common anchor, ordered limits and the same live request" {
    const cases = [_]struct {
        order: S = "(if (i32.gt_u (local.get $k) (local.get $n)) (then unreachable))",
        other: S = "(i32.add (local.get $base) (i32.const 150))",
        ptr: S = "(i32.add (local.get $base) (i32.and (local.get $i) (i32.const 1023)))",
        reserve: S = "4",
        reset: S = "",
        pass: S = "(local.get $m)",
        fits: bool = false,
    }{
        .{ .fits = true },   .{ .order = "" },              .{ .ptr = "(local.get $i)" }, .{ .other = "(i32.const 0)" },
        .{ .reserve = "3" }, .{ .reset = "(call $reset)" }, .{ .pass = "(i32.const 1)" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try std.fmt.allocPrint(a, checkedAllocatorModule ++
            \\ (func $lower (param i32 i32) (result i32)
            \\  (select (local.get 0) (local.get 1) (i32.lt_u (local.get 0) (local.get 1))))
            \\ (func $read (param i32)
            \\  (call $check (local.get 0) (i32.const 8))
            \\  (drop (i64.load (local.get 0))))
            \\ (func $walk (param $base i32) (param $n i32) (param $k i32) (param $m i32) (param $i i32)
            \\  (local $end i32) (local $ptr i32)
            \\  (if (i32.gt_u (local.get $n) (i32.const 255)) (then unreachable))
            \\  (if (i32.gt_u (local.get $m) (i32.const 400)) (then unreachable))
            \\  {s}
            \\  (local.set $ptr {s})
            \\  (loop $forward
            \\   (br_if $forward (local.tee $i (i32.shr_u (local.get $i) (i32.const 1)))))
            \\  (local.set $end (call $lower (i32.add (local.get $base) (i32.mul (local.get $k) (i32.const 9))) {s}))
            \\  (if (i32.gt_u (local.get $ptr) (i32.sub (local.get $end) (i32.const 4))) (then return))
            \\  {s}
            \\  (call $read (local.get $ptr)))
            \\ (func $send (param $n i32) (param $m i32) (param $k i32) (param $i i32) (param $p i32)
            \\  (call $walk (local.get $p) (local.get $n) (local.get $k) {s} (local.get $i)))
            \\ (func (export "run") (param i32 i32 i32 i32)
            \\   (call $send (local.get 0) (local.get 1) (local.get 2) (local.get 3)
            \\     (call $take (i32.add (i32.add (i32.mul (local.get 0) (i32.const 9)) (i32.mul (local.get 1) (i32.const 5)))
            \\       (i32.const {s}))))))
        , .{ case.order, case.ptr, case.other, case.reset, case.pass, case.reserve });
        const r = try checkedModule(a, text, &.{});
        try std.testing.expectEqual(1, r.sites.items.len);
        try std.testing.expectEqual(case.fits, r.sites.items[0].live_allocation);
    }
}
