const std = @import("std");
const eq = @import("../native_link.zig").eq;
const checkedModule = @import("fixtures.zig").checkedModule;
const checkedStorage = @import("fixtures.zig").checkedStorage;
const checkedLoopModule = @import("fixtures.zig").checkedLoopModule;
const checkedAllocatorModule = @import("fixtures.zig").checkedAllocatorModule;

test "loop-carried address intervals include intermediate writes and memarg offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "visit") (param i32) (local $p i32)
        \\   (local.set $p (select (i32.const 64) (i32.const 1024) (local.get 0)))
        \\   (loop $next
        \\     (i32.store offset=11 (local.get $p) (i32.const 1))
        \\     (br_if $next (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 8))) (i32.const 1024))))
        \\   (drop (i32.load8_u (i32.const 589)))))
    , &.{});
    const site = r.sites.items[0];
    for (8..129) |i| {
        const p = i * 8;
        try std.testing.expect(site.address_min <= p and p <= site.address_max);
        if (site.address_ranges.len != 0) {
            for (site.address_ranges) |part| {
                if (part.low <= p and p <= part.high) break;
            } else return error.MissingLoopAddress;
        }
    }
    try std.testing.expectEqual(0, (try r.safetyCounts()).disjoint_site_pairs);
}

test "a helper returning a typed address cannot claim its root is local" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(), "wat.array(subject, \"$tab\", \"0\", 128, \"i32\", 8);",
        \\(module (memory 1)
        \\ (func $origin (result i32) (local $p i32)
        \\   (local.set $p (global.get $tab))
        \\   (i32.store (local.get $p) (i32.const 0))
        \\   (local.get $p))
        \\ (func (export "run") (drop (call $origin))))
    );
    try std.testing.expectEqual(1, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].local_reference == null);
}

test "relocated memargs check the entire index interval in their own memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkedStorage(a,
        \\wat.array(subject, "$v", "$m", 512, "i16", 8);
        \\wat.access(subject, "$v.i32.load16_u.8", "$v", "i32.load16_u", "$m", 8);
        \\wat.access(subject, "$v.i32.load16_u.0", "$v", "i32.load16_u", "$m", 0);
        \\wat.access(subject, "$v.v128.store.0", "$v", "v128.store", "$m", 0);
    ,
        \\(module (memory 1) (memory $m 1)
        \\ (func (export "load") (param i32)
        \\   (drop (call $v.i32.load16_u.8 (i32.and (local.get 0) (i32.const 6))))
        \\   (drop (call $v.i32.load16_u.0 (i32.and (local.get 0) (i32.const 15))))
        \\   (call $v.v128.store.0 (i32.const 0) (v128.const i32x4 0 0 0 0))))
    );
    try std.testing.expectEqual(3, r.sites.items.len);
    try std.testing.expect(r.sites.items[0].live_allocation);
    try std.testing.expect(!r.sites.items[1].live_allocation);
    try std.testing.expect(r.sites.items[2].live_allocation);
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a,
        \\wat.array(subject, "$v", "$m", 512, "i16", 8);
        \\wat.access(subject, "$v.i32.load.0", "$v", "i32.load", "0", 0);
    ,
        \\(module (memory 1) (memory $m 1)
        \\ (func (export "f") (drop (call $v.i32.load.0 (i32.const 0)))))
    ));
}

test "relative spans require a nonwrapping backward step or enough remaining bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(),
        \\(module (memory 1)
        \\ (func (export "run") (param i32 i32 i32)
        \\  (drop (i32.load offset=16 (i32.add (local.get 0) (i32.const 8))))
        \\  (drop (i32.load (i32.add (local.get 0) (i32.const 24))))
        \\  (drop (i32.load (i32.add (local.get 0) (i32.const 25))))
        \\  (drop (i32.load (i32.add (local.get 1) (i32.const 8))))
        \\  (drop (i32.load (local.get 1)))
        \\  (drop (i32.load (i32.add (local.get 2) (i32.const 8))))
        \\  (if (i32.lt_u (local.get 2) (i32.const 131072))
        \\    (then (drop (i32.load offset=8 (local.get 2)))))))
    , &.{});
    for ([_]usize{ 1, 6 }) |i| try std.testing.expect(r.sites.items[i].status == .dominated);
    for ([_]usize{ 2, 4 }) |i| try std.testing.expect(r.sites.items[i].status == .unproven);
}

test "a signed displacement cannot underflow a memarg or rebase a relative array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        "wat.array(subject, \"$pages\", \"0\", 8, \"i16\", 16);",
        "wat.relative(subject, \"$pages\", \"$base\", 256, \"i16\", 16);",
    }) |decl| {
        try std.testing.expectError(error.BadStaticSlot, checkedStorage(
            a,
            decl ++ "wat.access(subject, \"$get\", \"$pages\", \"i32.load16_u\", \"0\", -16);",
            "(module (memory 1) (global $base (mut i32) (i32.const 0)) (func (export \"run\") (drop (call $get (i32.const 16)))))",
        ));
    }
}

test "relative memargs require the reserved anchor, live generation and full element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$table", "$base", 12, "i32", 4);
        \\wat.access(subject, "$at", "$table", "i32.load", "0", 0);
        \\wat.access(subject, "$later", "$table", "i32.load", "0", 1);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (global $other (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func (export "run") (param i32) (local $saved i32)
        \\   (global.set $base (i32.const 128))
        \\   (global.set $other (i32.const 128))
        \\   (drop (call $at (global.get $base)))
        \\   (call $reserve (call $ptr (i32.const 28)))
        \\   (drop (call $at (global.get $base)))
        \\   (drop (call $at (call $ptr (i32.and (local.get 0) (i32.const 12)))))
        \\   (drop (call $later (call $ptr (i32.const 12))))
        \\   (drop (call $at (i32.add (global.get $other) (i32.const 4))))
        \\   (local.set $saved (call $ptr (i32.const 0)))
        \\   (global.set $base (i32.const 256))
        \\   (call $reserve (call $ptr (i32.const 28)))
        \\   (drop (call $at (local.get $saved)))))
    );
    const expected = [_]bool{ false, true, true, false, false, false };
    try std.testing.expectEqual(expected.len, r.sites.items.len);
    for (expected, r.sites.items) |ok, site| {
        try std.testing.expectEqual(ok, site.live_allocation);
        try std.testing.expectEqual(ok, site.relative_extents.len == 1);
    }
}

test "relative bulk endpoints preserve displacement and transfer length correlations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$entries", "$base", 32, "i32", 16);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $at (param i32) (result i32)
        \\  (i32.add (global.get $base) (i32.add (global.get $entries) (i32.shl (local.get 0) (i32.const 2)))))
        \\ (func $fill (param $i i32) (param $j i32) (local $p i32) (local $n i32)
        \\  (local.set $p (call $at (local.get $i)))
        \\  (local.set $n (i32.shl (i32.sub (i32.const 15) (local.get $i)) (i32.const 2)))
        \\  (memory.copy (i32.add (local.get $p) (i32.const 4)) (local.get $p) (local.get $n))
        \\  (memory.fill (i32.add (local.get $p) (i32.const 5)) (i32.const 0) (local.get $n))
        \\  (memory.fill (call $at (local.get $j)) (i32.const 0) (local.get $n))
        \\ )
        \\ (func (export "run") (param i32 i32)
        \\  (global.set $base (i32.const 128))
        \\  (call $check (global.get $base) (i32.const 96))
        \\  (call $fill (i32.and (local.get 0) (i32.const 15)) (i32.and (local.get 1) (i32.const 15)))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items, 0..) |site, i| {
        try std.testing.expectEqual(i < 2, site.live_allocation);
        try std.testing.expectEqual(i < 2, site.relative_extents.len != 0);
    }
}

test "relative offsets follow a saved base through joins but not replacement or mixed origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$front", "$base", 8, "i8", 4);
        \\wat.relative(subject, "$back", "$base", 32, "i8", 8);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func (export "run") (param $flag i32) (local $saved i32) (local $p i32)
        \\   (global.set $base (i32.const 128))
        \\   (call $check (global.get $base) (i32.const 40))
        \\   (local.set $saved (global.get $base))
        \\   (if (local.get $flag) (then (local.set $saved (global.get $base))))
        \\   (local.set $p (i32.add (local.get $saved)
        \\      (select (global.get $front) (global.get $back) (local.get $flag))))
        \\   (drop (i32.load (local.get $p)))
        \\   (drop (i32.load offset=1 (local.get $p)))
        \\   (drop (i32.load (i32.add (global.get $front)
        \\     (select (local.get $saved) (i32.const 128) (local.get $flag)))))
        \\   (if (local.get $flag) (then
        \\     (global.set $base (i32.const 256))
        \\     (call $check (global.get $base) (i32.const 40))))
        \\   (drop (i32.load (i32.add (local.get $saved) (global.get $front))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    try std.testing.expectEqual(2, r.sites.items[0].relative_extents.len);
    for (r.sites.items, 0..) |site, i| try std.testing.expectEqual(i == 0, site.live_allocation);
}

test "per-call transfer sizes follow the same relative array even at displacement zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$a", "$base", 0, "i8", 12);
        \\wat.relative(subject, "$b", "$base", 32, "i8", 48);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $write (param $offset i32) (param $n i32)
        \\   (memory.fill (call $ptr (i32.add (local.get $offset) (i32.const 4))) (i32.const 0) (local.get $n))
        \\   (memory.fill (call $ptr (i32.add (local.get $offset) (i32.const 5))) (i32.const 0) (local.get $n)))
        \\ (func (export "run")
        \\   (global.set $base (i32.const 128))
        \\   (call $reserve (call $ptr (i32.const 80)))
        \\   (call $write (global.get $a) (i32.const 8))
        \\   (call $write (global.get $b) (i32.const 32))))
    );
    const sites = r.sites.items;
    try std.testing.expectEqual(2, sites.len);
    try std.testing.expectEqual(32, sites[0].width_max);
    try std.testing.expectEqual(2, sites[0].relative_extents.len);
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expect(!sites[1].live_allocation);
}

test "a relative view enters a loop through an intermediate caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$short", "$base", 16, "i32", 2);
        \\wat.relative(subject, "$long", "$base", 64, "i32", 16);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $scan (param i32 i32) (local $p i32) (local $i i32)
        \\   (local.set $p (call $ptr (local.get 0)))
        \\   (loop $again
        \\     (drop (i32.load (local.get $p)))
        \\     (drop (i32.load offset=4 (local.get $p)))
        \\     (local.set $p (i32.add (local.get $p) (i32.const 4)))
        \\     (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get 1)))))
        \\ (func $wrap (param i32 i32) (call $scan (local.get 0) (local.get 1)))
        \\ (func (export "run")
        \\   (global.set $base (i32.const 256))
        \\   (call $reserve (call $ptr (i32.const 128)))
        \\   (call $wrap (global.get $short) (i32.const 2))
        \\   (call $wrap (global.get $long) (i32.const 16))))
    );
    const sites = r.sites.items;
    try std.testing.expect(sites[0].live_allocation);
    try std.testing.expectEqual(2, sites[0].relative_extents.len);
    try std.testing.expectEqual(2, sites[0].relative_spans.len);
    for (sites[0].relative_spans) |span| {
        try std.testing.expectEqual(2, span.phase.bits);
        try std.testing.expectEqual(0, span.phase.residue);
    }
    try std.testing.expect(!sites[1].live_allocation);
}

test "relative offsets require a complete live reservation and exact view width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$vec", "$base", 16, "i32", 4);
        \\wat.relative(subject, "$tail", "$base", 28, "i32", 2);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $ptr (param i32) (result i32) (i32.add (global.get $base) (local.get 0)))
        \\ (func $read (param i32)
        \\   (drop (i32.load offset=12 (call $ptr (local.get 0))))
        \\   (drop (i32.load offset=13 (call $ptr (local.get 0)))))
        \\ (func (export "run") (param i32)
        \\   (global.set $base (i32.and (local.get 0) (i32.const 255)))
        \\   (drop (i32.load (call $ptr (global.get $vec))))
        \\   (call $reserve (call $ptr (i32.const 32)))
        \\   (drop (i32.load (call $ptr (global.get $vec))))
        \\   (drop (i32.load (call $ptr (i32.const 16))))
        \\   (drop (i32.load (call $ptr (global.get $tail))))
        \\   (call $read (global.get $vec))
        \\   (global.set $base (i32.const 0))
        \\   (drop (i32.load (call $ptr (global.get $vec))))))
    );
    try std.testing.expectEqual(7, r.sites.items.len);
    var claims: usize = 0;
    var positions: usize = 0;
    for (r.sites.items) |site| {
        const expect = if (eq(site.function, "$read")) site.offset == 12 else blk: {
            positions += 1;
            break :blk positions == 2;
        };
        try std.testing.expectEqual(expect, site.relative_extents.len != 0);
        if (site.relative_extents.len > 0) {
            try std.testing.expect(site.live_allocation);
            try std.testing.expectEqualSlices(u32, &.{0}, site.relative_extents);
            claims += 1;
        }
    }
    try std.testing.expectEqual(2, claims);
}

test "relative storage checks every caller, memory and base write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const declarations =
        \\wat.relative(subject, "$v", "$base", 32, "i32", 2);
        \\wat.relative(subject, "$w", "$base", 8, "i32", 1);
        \\wat.relative(subject, "$other", "$top", 32, "i32", 2);
    ;
    const r = try checkedStorage(arena.allocator(), declarations, checkedAllocatorModule ++
        \\ (memory $m 1)
        \\ (global $base (mut i32) (i32.const 64))
        \\ (func $resetBase (global.set $base (i32.const 64)))
        \\ (func $at (param i32) (result i32) (i32.add (local.get 0) (global.get $base)))
        \\ (func $kernel (drop (i32.load (call $at (global.get $v)))))
        \\ (func $good (param i32) (drop (i32.load (call $at (local.get 0)))))
        \\ (func (export "run") (param i32)
        \\   (global.set $base (i32.const 64))
        \\   (call $reserve (i32.add (global.get $base) (i32.const 40)))
        \\   (call $kernel)
        \\   (call $good (global.get $v)) (call $good (global.get $w))
        \\   (drop (i32.load $m (call $at (global.get $v))))
        \\   (drop (i32.load (call $at (global.get $other))))
        \\   (drop (i32.load (call $at (select (global.get $v) (i32.const 32) (local.get 0)))))
        \\   (call $resetBase) (call $kernel)
        \\   (drop (i32.load (call $at (global.get $v)))))
        \\ (func (export "conditional") (param i32)
        \\   (if (local.get 0) (then
        \\      (global.set $base (i32.const 64))
        \\      (call $reserve (i32.add (global.get $base) (i32.const 40)))))
        \\   (drop (i32.load (call $at (global.get $v))))))
    );
    try std.testing.expectEqual(7, r.sites.items.len);
    for (r.sites.items) |site| {
        const count: usize = if (eq(site.function, "$good")) 2 else 0;
        try std.testing.expectEqual(count, site.relative_extents.len);
    }
}

test "relative storage rejects unsupported layouts and wrapped endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const decl = "wat.relative(subject, \"$x\", \"$b\", 4, \"i32\", 1);";
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a, decl, "(module (memory 1) (global $b i32 (i32.const 0)))"));
    try std.testing.expectError(error.BadStaticSlot, checkedStorage(a,
        \\wat.relative(subject, "$x", "$b", 4294967292, "i32", 1);
    , "(module (memory 1) (global $b (mut i32) (i32.const 0)))"));
    const r = try checkedStorage(a, decl, checkedAllocatorModule ++
        \\ (global $b (mut i32) (i32.const 0))
        \\ (func (export "read") (result i32)
        \\   (global.set $b (i32.const -4))
        \\   (call $reserve (i32.add (global.get $b) (i32.const 8)))
        \\   (i32.load (i32.add (global.get $b) (global.get $x)))))
    );
    try std.testing.expectEqual(0, r.sites.items[0].relative_extents.len);
}

test "relative frames meet all reservations and retain distinct origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$near", "$base", 12, "i32", 1);
        \\wat.relative(subject, "$far", "$base", 16, "i32", 1);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func $both
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $near))))
        \\   (drop (i32.load (i32.add (global.get $base) (global.get $far)))))
        \\ (func $inner (param i32)
        \\   (call $check (global.get $base) (i32.add (i32.and (local.get 0) (i32.const 15)) (i32.const 16)))
        \\   (call $both))
        \\ (func (export "run") (param i32)
        \\   (global.set $base (i32.const 64))
        \\   (if (local.get 0)
        \\     (then (call $inner (local.get 0)))
        \\     (else (call $reserve (i32.add (global.get $base) (i32.const 32)))
        \\           (call $both)))))
    );
    try std.testing.expectEqual(2, r.sites.items.len);
    var hits: usize = 0;
    for (r.sites.items) |site| {
        if (site.relative_extents.len == 0) continue;
        hits += 1;
        try std.testing.expectEqualSlices(u32, &.{0}, site.relative_extents);
        var owners: usize = 0;
        for (site.provenance.sources) |id| {
            const origin = r.allocation_sources[id];
            if (origin.relative_view == 0) owners += 1;
        }
        try std.testing.expectEqual(2, owners);
    }
    try std.testing.expectEqual(1, hits);
}

test "relative indexing works without an unrelated static allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$v", "$base", 16, "i32", 4);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const -1))
        \\ (func (export "run") (param i32) (local i32)
        \\   (global.set $base (i32.const 32))
        \\   (call $check (global.get $base) (i32.const 32))
        \\   (local.set 1 (i32.and (local.get 0) (i32.const 12)))
        \\   (drop (i32.load (i32.add (global.get $base) (i32.add (global.get $v) (local.get 1)))))
        \\   (drop (i32.load offset=1 (i32.add (global.get $base) (i32.add (global.get $v) (local.get 1)))))))
    );
    try std.testing.expectEqual(0, r.static_objects.len);
    try std.testing.expectEqual(1, r.sites.items[0].relative_extents.len);
    try std.testing.expectEqual(0, r.sites.items[1].relative_extents.len);
}

test "a loop over a checked relative span must use the original reservation endpoint" {
    const base = checkedLoopModule ++
        \\ (func $walk (param $limit i32) (param $offset i32) (param $n i32)
        \\   (local $p i32) (local $i i32)
        \\   (local.set $p (call $ptr (local.get $offset)))
        \\   (drop (call $span (local.get $p) (i32.shl (local.get $n) (i32.const 4)) (local.get $limit)))
        \\   (loop $each
        \\     (i32.store offset=12 (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 4))) (i32.const 0))
        \\     (br_if $each (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n)))))
        \\ (func $pass (param i32 i32) (call $walk (local.get 0) (global.get $tail) (local.get 1)))
        \\ (func (export "start") (param $a i32) (param $b i32) (local $limit i32)
        \\   (global.set $origin (i32.const 200))
        \\   (local.set $limit (call $ptr (i32.add (global.get $tail) (i32.and (local.get $a) (i32.const 4095)))))
        \\   (call $check (local.get $limit) (if (result i32) (local.get $a) (then (i32.const 4)) (else (i32.const 0))))
        \\   (call $pass (local.get $limit) (i32.and (local.get $b) (i32.const 255)))))
    ;
    for ([_][2][]const u8{
        .{ "offset=12", "offset=12" },
        .{ "(call $pass", "(call $walk (local.get $limit) (global.get $prefix) (i32.const 4)) (call $pass" },
        .{ "(call $pass", "(call $walk (local.get $a) (global.get $tail) (i32.const 4)) (call $pass" },
        .{ "(then (i32.const 4))", "(then (local.set $limit (local.get $a)) (i32.const 4))" },
        .{ "offset=12", "offset=13" },
        .{ "i32.le_u", "i32.lt_u" },
        .{ "i32.gt_u (local.get $end)", "i32.gt_u (local.get $base)" },
        .{ "br_if $each (i32.lt_u", "br_if $each (i32.le_u" },
        .{ "(i32.and (local.get $b) (i32.const 255))", "(local.get $b)" },
        .{ "(call $pass (local.get $limit)", "(call $pass (local.get $a)" },
        .{ "(call $pass", "(call $check (local.get $a) (i32.const 8)) (call $pass" },
        .{ "(call $pass", "(global.set $origin (i32.const 128)) (call $pass" },
        .{ "(local.get $n) (i32.const 4)", "(local.get $n) (i32.const 3)" },
    }, 0..) |change, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, base, change[0], change[1]);
        const r = try checkedStorage(a,
            \\wat.relative(subject, "$prefix", "$origin", 0, "i32", 16);
            \\wat.flex(subject, "$tail", "$prefix");
        , body);
        try std.testing.expectEqual(1, r.sites.items.len);
        const site = r.sites.items[0];
        try std.testing.expectEqual(i < 2, site.checked_views.len != 0);
        if (i == 1) {
            try std.testing.expectEqual(2, site.checked_views.len);
            try std.testing.expect((site.checked_views[0].guard == null) != (site.checked_views[1].guard == null));
            try std.testing.expectEqual(0, site.relative_extents.len);
        }
    }
}

test "a staged bump returns an offset, only the committed layout gives a live extent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (global $pending (mut i32) (i32.const 13))
        \\ (func $put (param i32) (result i32) (local i32)
        \\  (local.set 1 (global.get $pending))
        \\  (if (i32.gt_u (local.get 0) (i32.const 1000)) (then unreachable))
        \\  (if (i32.gt_u (local.get 1) (i32.sub (i32.const 1000) (local.get 0))) (then unreachable))
        \\  (global.set $pending (i32.add (local.get 1) (local.get 0)))
        \\  (local.get 1))
        \\ (func $flush (call $reserve (global.get $pending)))
        \\ (func (export "use") (param i32) (local $p i32)
        \\  (local.set $p (i32.add (call $put (i32.const 9)) (i32.const 2)))
        \\  (drop (i32.load (local.get $p)))
        \\  (if (local.get 0) (then (call $flush)))
        \\  (drop (i32.load (local.get $p)))
        \\  (drop (call $put (i32.const 19)))
        \\  (call $flush)
        \\  (drop (i32.load offset=3 (local.get $p)))
        \\  (drop (i32.load offset=4 (local.get $p)))
        \\  (global.set $pending (i32.const 13))
        \\  (call $flush)
        \\  (drop (i32.load (local.get $p)))))
    , &.{});
    try std.testing.expectEqual(2, r.allocation_sources.len);
    for (r.sites.items, 0..) |site, k| {
        try std.testing.expectEqual(1, site.provenance.sources.len);
        try std.testing.expectEqual(k == 2, site.live_allocation);
    }
}

test "stored byte extents rebind multiple fields and require a matching layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedModule(arena.allocator(), checkedAllocatorModule ++
        \\ (func $save (param $record i32) (local $count i32) (local $size i32)
        \\  (local.set $count (i32.load (i32.const 16)))
        \\  (local.set $size (i32.load (i32.const 20)))
        \\  (i32.store (local.get $record) (call $take (i32.mul (local.get $count) (local.get $size))))
        \\  (i32.store offset=4 (local.get $record) (local.get $count))
        \\  (i32.store offset=8 (local.get $record) (local.get $size)))
        \\ (func (export "run") (param i32)
        \\  (call $save (local.get 0))
        \\  (memory.fill (i32.load (local.get 0)) (i32.const 0)
        \\   (i32.mul (i32.load offset=4 (local.get 0)) (i32.load offset=8 (local.get 0))))
        \\  (call $save (local.get 0))
        \\  (i32.store8 offset=9 (local.get 0) (i32.const 1))
        \\  (memory.fill (i32.load (local.get 0)) (i32.const 0)
        \\   (i32.mul (i32.load offset=4 (local.get 0)) (i32.load offset=8 (local.get 0))))))
    , &.{});
    var count: usize = 0;
    for (r.sites.items) |site| {
        if (!std.mem.eql(u8, site.instruction, "memory.fill")) continue;
        try std.testing.expectEqual(count == 0, site.live_allocation);
        count += 1;
    }
    try std.testing.expectEqual(2, count);
}

test "fixed-width accesses compare displacements against a checked end including memarg offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "4", "5" }, 0..) |offset, i| {
        const r = try checkedModule(arena.allocator(),
            \\(module (memory 1 32)
            \\ (func (export "read") (param $base i32) (param $size i32) (param $i i32)
            \\   (if (i32.lt_u (local.get $size) (i32.const 8)) (then return))
            \\   (if (i32.gt_u (local.get $i) (i32.sub (local.get $size) (i32.const 8))) (then return))
            \\   (memory.fill (local.get $base) (i32.const 0) (local.get $size))
        ++ "(drop (i32.load offset=" ++ offset ++
            \\     (i32.add (local.get $base) (local.get $i))))))
        , &.{});
        const load = r.sites.items[1];
        try std.testing.expect(!load.independent);
        try std.testing.expectEqual(i != 0, load.status == .unproven);
    }
}

test "bounded cursors cover the entire interval of one reserved view" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkedStorage(arena.allocator(),
        \\wat.relative(subject, "$table", "$base", 0, "i8", 32);
        \\wat.access(subject, "$at", "$table", "i32.load8_u", "0", 0);
    , checkedAllocatorModule ++
        \\ (global $base (mut i32) (i32.const 0))
        \\ (func (export "run") (param $i i32) (local $lo i32) (local $hi i32) (local $p i32)
        \\   (global.set $base (i32.add (i32.const 128) (i32.and (local.get $i) (i32.const 4095))))
        \\   (call $check (global.get $base) (i32.const 32))
        \\   (local.set $lo (i32.add (global.get $base) (i32.and (local.get $i) (i32.const 7))))
        \\   (local.set $hi (i32.add (global.get $base) (i32.const 32)))
        \\   (local.set $p (i32.sub (local.get $hi) (i32.const 1)))
        \\   (loop $back
        \\     (drop (call $at (i32.sub (local.get $p) (i32.const 1))))
        \\     (br_if $back (i32.gt_u (local.tee $p (i32.sub (local.get $p) (i32.const 1))) (local.get $lo))))
        \\   (local.set $p (local.get $lo))
        \\   (loop $forth
        \\     (drop (call $at (local.get $p)))
        \\     (br_if $forth (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 1))) (local.get $hi))))
        \\   (local.set $p (local.get $lo))
        \\   (loop $inclusive
        \\     (drop (call $at (local.get $p)))
        \\     (br_if $inclusive (i32.le_u (local.tee $p (i32.add (local.get $p) (i32.const 1))) (local.get $hi))))
        \\   (local.set $p (local.get $lo))
        \\   (loop $rebound
        \\     (drop (call $at (local.get $p)))
        \\     (global.set $base (i32.const 256))
        \\     (br_if $rebound (i32.lt_u (local.tee $p (i32.add (local.get $p) (i32.const 1))) (local.get $hi))))))
    );
    try std.testing.expectEqual(4, r.sites.items.len);
    for (r.sites.items[0..2], [_]u32{ 31, 32 }) |site, end| {
        try std.testing.expect(site.live_allocation);
        try std.testing.expectEqual(1, site.relative_spans.len);
        const span = site.relative_spans[0];
        try std.testing.expectEqual(0, span.start);
        try std.testing.expectEqual(end, span.end);
        try std.testing.expectEqual(0, span.phase.bits);
    }
    for (r.sites.items[2..]) |site| try std.testing.expect(!site.live_allocation);
}
