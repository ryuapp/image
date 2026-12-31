const std = @import("std");
const graph = @import("../graph.zig");
const proof = @import("../proof.zig");
const S = []const u8;
const A = std.mem.Allocator;
const Link = @import("../native_link.zig").Link;
const Scope = @import("../native_link.zig").Scope;

pub fn testModule(a: A, wat: S, folding: bool) !S {
    var u = graph.Unit{ .path = "test.wat", .prefix = "" };
    var sc = Scope{ .u = &u };
    var l = Link{ .a = a, .optimize = folding };
    try l.read(&sc, wat);
    try l.bind(false);
    return l.emit();
}

pub fn checkedModule(a: A, wat: S, contracts: []const @import("../inference.zig").Contract) !proof.Report {
    var u = graph.Unit{ .path = "test.wat", .prefix = "" };
    var sc = Scope{ .u = &u };
    var report = proof.Report{ .a = a, .contracts = contracts };
    var l = Link{ .a = a, .optimize = true };
    try l.read(&sc, wat);
    try l.bind(false);
    l.report = &report;
    const bytes = try l.emit();
    try std.testing.expectEqualSlices(u8, try testModule(a, wat, true), bytes);
    return report;
}

pub fn checkedStorage(a: A, declarations: S, wat: S) !proof.Report {
    const expand = @import("../expand.zig");
    var plan = expand.Plan.init(a, std.testing.io, "layout.waz");
    try plan.importWat("", wat);
    const script = try std.mem.concat(a, u8, &.{ "comptime {\n", declarations, "\n}" });
    const tree = try @import("../ast.zig").parse(a, script, "layout.waz", null);
    try plan.evaluateWith(tree.at(0).at(0), &.{
        .{ .name = "wat", .value = .wat },
        .{ .name = "subject", .value = .{ .namespace = "" } },
    });
    var r = proof.Report{ .a = a };
    const text = try plan.renderWat("");
    var baseline: S = "";
    for ([_]bool{ false, true }) |verify| {
        var u = graph.Unit{ .path = "test.wat", .prefix = "" };
        var sc = Scope{ .u = &u };
        var l = Link{ .a = a, .optimize = true, .plan = &plan, .report = if (verify) &r else null };
        try l.read(&sc, text);
        try l.bind(false);
        const bytes = try l.emit();
        if (verify) try std.testing.expectEqualSlices(u8, baseline, bytes) else baseline = bytes;
    }
    return r;
}

pub const flexLayout =
    \\wat.array(subject, "$head", "0", 160, "i8", 4);
    \\wat.global(subject, "$base").setInitializer(wat.global(subject, "$head"));
    \\wat.flex(subject, "$tail", "$base");
;

pub const flexModule = checkedAllocatorModule ++
    \\ (global $base (mut i32) (i32.const 0))
    \\ (global $size (mut i32) (i32.const 0))
    \\ (func $resize (param i32)
    \\   (call $check (i32.add (global.get $base) (global.get $tail)) (local.get 0)))
    \\ (func $set (param i32) (global.set $size (local.get 0)))
    \\ (func $count (result i32) (i32.shl (global.get $size) (i32.const 1)))
;

pub const checkedLoopModule = checkedAllocatorModule ++
    \\ (global $origin (mut i32) (i32.const 0))
    \\ (func $ptr (param i32) (result i32) (i32.add (global.get $origin) (local.get 0)))
    \\ (func $span (param $base i32) (param $size i32) (param $limit i32) (result i32)
    \\   (local $end i32)
    \\   (local.set $end (i32.add (local.get $base) (local.get $size)))
    \\   (if (i32.le_u (local.get $end) (local.get $base)) (then unreachable))
    \\   (if (i32.gt_u (local.get $end) (local.get $limit)) (then unreachable))
    \\   (local.get $end))
;

pub const checkedAllocatorModule =
    \\(module (memory 1 4) (global $top (mut i32) (i32.const 100))
    \\ (func $fits (param i32 i32 i32) (result i32)
    \\  (i32.and (i32.le_u (local.get 0) (local.get 2)) (i32.le_u (local.get 1) (i32.sub (local.get 2) (local.get 0)))))
    \\ (func $pages (param i32) (result i32) (i32.shr_u (i32.add (local.get 0) (i32.const 65535)) (i32.const 16)))
    \\ (func $reserve (param i32) (local i32)
    \\  (if (i32.gt_u (local.get 0) (i32.const 262144)) (then unreachable))
    \\  (local.set 1 (call $pages (local.get 0)))
    \\  (if (i32.gt_u (local.get 1) (memory.size))
    \\   (then (if (i32.eq (memory.grow (i32.sub (local.get 1) (memory.size))) (i32.const -1)) (then unreachable)))))
    \\ (func $check (param i32 i32)
    \\  (if (i32.eqz (call $fits (local.get 0) (local.get 1) (i32.const 262144))) (then unreachable))
    \\  (call $reserve (i32.add (local.get 0) (local.get 1))))
    \\ (func $extend (param i32 i32) (result i32)
    \\  (call $check (local.get 0) (local.get 1)) (i32.add (local.get 0) (local.get 1)))
    \\ (func $take (param i32) (result i32) (global.get $top)
    \\  (global.set $top (call $extend (global.get $top) (local.get 0))))
    \\ (func $reset (global.set $top (i32.const 100)))
;

pub const checkedPrefixModule = checkedAllocatorModule ++
    \\ (global $size (mut i32) (i32.const 0))
    \\ (global $floor (mut i32) (i32.const 0))
    \\ (func $open (export "open") (param $n i32)
    \\   (global.set $size (i32.const 0))
    \\   (global.set $top (i32.const 0))
    \\   (drop (call $take (local.get $n)))
    \\   (drop (call $take (i32.const 48)))
    \\   (global.set $floor (global.get $top))
    \\   (global.set $size (local.get $n)))
    \\ (func $clamp (param $pos i32) (param $low i32) (param $high i32) (result i32)
    \\   (if (i32.or (i32.lt_u (local.get $pos) (local.get $low))
    \\               (i32.gt_u (local.get $pos) (local.get $high))) (then unreachable))
    \\   (local.get $pos))
    \\ (func $restore (param $p i32)
    \\   (global.set $top (call $clamp (local.get $p) (global.get $floor) (global.get $top))))
    \\ (func $record (param $i i32) (result i32) (local $p i64)
    \\   (local.set $p (i64.mul (i64.extend_i32_u (local.get $i)) (i64.const 24)))
    \\   (if (i64.gt_u (i64.add (local.get $p) (i64.const 24))
    \\       (i64.extend_i32_u (global.get $size))) (then unreachable))
    \\   (i32.wrap_i64 (local.get $p)))
;

pub const indexedPrefixModule = checkedAllocatorModule ++
    \\ (global $size (mut i32) (i32.const 0))
    \\ (global $start (mut i32) (i32.const 0))
    \\ (global $floor (mut i32) (i32.const 0))
    \\ (func $open (export "open") (param $n i32) (param $first i32)
    \\   (global.set $size (i32.const 0))
    \\   (global.set $top (i32.const 0))
    \\   (drop (call $take (local.get $first)))
    \\   (global.set $start (call $take (local.get $n)))
    \\   (global.set $floor (global.get $top))
    \\   (global.set $size (local.get $n)))
    \\ (func $item (param $i i32) (result i32)
    \\   (if (i32.ge_u (local.get $i) (i32.shr_u (global.get $size) (i32.const 3))) (then unreachable))
    \\   (i32.add (global.get $start) (i32.shl (local.get $i) (i32.const 3))))
;

pub const savedMarkModule = checkedAllocatorModule ++
    \\ (global $slot (mut i32) (i32.const 0))
    \\ (global $held (mut i32) (i32.const 0))
    \\ (func $release (param i32)
    \\   (if (i32.gt_u (local.get 0) (global.get $top)) (then unreachable))
    \\   (global.set $top (local.get 0)))
    \\ (func $forward (param i32)
    \\   (if (i32.or (global.get $held) (i32.and (local.get 0) (i32.const 3))) (then unreachable))
    \\   (call $release (local.get 0)))
    \\ (func (export "save") (param i32)
    \\   (global.set $slot (global.get $top))
    \\   (drop (call $take (local.get 0))))
    \\ (func (export "consume") (param i32)
    \\   (if (global.get $slot) (then
    \\     (call $forward (global.get $slot))
    \\     (global.set $slot (i32.const 0)))))
    \\ (func (export "busy") (param i32)
    \\   (global.set $held (local.get 0))))
;

pub fn repeatCalls(comptime call: []const u8) []const u8 {
    const pair = call ++ call;
    const four = pair ++ pair;
    return four ++ four ++ four ++ four;
}

// Both the base and the selected lane depend on exported arguments.
// Unwritten words hold an invalid pointer, even on a fresh instance.
pub const TableProbe = struct {
    count: S = "256",
    shift: S = "2",
    field: S = "0",
    lookup_shift: ?S = null,
    lookup_field: ?S = null,
    value_base: S = "65277",
    final_offset: S = "0",
    before: S = "",
    after: S = "",
};

pub fn checkTableProbe(a: A, comptime probe: TableProbe, expected: bool) !void {
    const r = try checkedModule(a,
        \\(module (memory 1)
        \\ (func (export "probe") (param $base i32) (param $key i32)
        \\   (local $i i32) (local $j i32) (local $p i32)
        \\   (local.set $base (i32.and (local.get $base) (i32.const 1020)))
        \\   (local.set $key (i32.and (local.get $key) (i32.const 255)))
        \\   (memory.fill (local.get $base) (i32.const 255) (i32.const 4096))
    ++ probe.before ++
        \\   (loop $init
    ++ "(i32.store offset=" ++ probe.field ++
        \\     (i32.add (local.get $base) (i32.shl (local.get $i)
    ++ "(i32.const " ++ probe.shift ++ ")))" ++
        \\     (i32.add (local.get $i)
    ++ "(i32.const " ++ probe.value_base ++ ")))" ++
        \\     (br_if $init (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1)))
    ++ "(i32.const " ++ probe.count ++ "))))" ++
        \\   (local.set $p (i32.add (local.get $base) (i32.shl (local.get $key)
    ++ "(i32.const " ++ (probe.lookup_shift orelse probe.shift) ++ "))))" ++ probe.after ++
        "(drop (i32.load offset=" ++ probe.final_offset ++ " (i32.load offset=" ++
        (probe.lookup_field orelse probe.field) ++ " (local.get $p))))))", &.{});
    const selected = r.sites.items[r.sites.items.len - 2];
    const dereference = r.sites.items[r.sites.items.len - 1];
    try std.testing.expect(selected.independent);
    try std.testing.expectEqual(expected, dereference.independent);
    if (!expected) try std.testing.expectEqual(.unproven, dereference.status);
}
