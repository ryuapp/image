const std = @import("std");
const graph = @import("../graph.zig");
const proof = @import("../proof.zig");
const S = []const u8;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Link = @import("../native_link.zig").Link;
const Scope = @import("../native_link.zig").Scope;
const buildBytes = @import("../native.zig").buildBytes;
const buildModule = @import("../native.zig").buildModule;
const testModule = @import("fixtures.zig").testModule;

test "Waz and WAT share stack folding, memory proofs and byte emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const m=@memory(1,1);
        \\export fn run():i32 {
        \\    const p:*u8=@ptrFromInt(4);
        \\    p.*=6*7;
        \\    return p.*;
        \\}
    ;
    const wat =
        \\(module (memory 1 1)
        \\ (func (export "run") (result i32) (local i32)
        \\  (local.set 0 (i32.const 4))
        \\  (i32.store8 (local.get 0) (i32.mul (i32.const 6) (i32.const 7)))
        \\  (return (i32.load8_u (local.get 0)))))
    ;
    var size: usize = 0;
    for ([_]u32{ 0, 1, 3 }) |level| {
        var report = proof.Report{ .a = a };
        const bytes = try buildModule(a, std.testing.io, "test.waz", source, .{ .level = level }, .{ .report = &report });
        try std.testing.expectEqualSlices(u8, try testModule(a, wat, level != 0), bytes);
        try std.testing.expectEqual(2, report.sites.items.len);
        for (report.sites.items) |site| try std.testing.expect(site.status == .constant);
        if (level == 0) size = bytes.len else try std.testing.expect(bytes.len < size);
    }
}

test "private address constants share emission without merging logical global indices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var u = graph.Unit{ .path = "globals.wat", .prefix = "" };
    var sc = Scope{ .u = &u };
    var link = Link{ .a = arena.allocator() };
    const base = try link.add(&sc, .global, "$base");
    base.storage = .{ .id = 0, .memory = "0", .base = 64, .alignment = 1, .bytes = 16, .record_bytes = 0 };
    for ([_]S{ "$one", "$export", "$two", "$cursor", "$after" }, 0..) |name, i| {
        const d = try link.add(&sc, .global, name);
        if (i != 4) d.initial_slot = base.name;
        if (i == 1) try link.expose(&u, "address", d);
        if (i == 3) d.mutable = true;
        _ = try link.use(d);
    }
    try link.indexGlobals();
    try std.testing.expectEqual(4, link.emitted_globals.?.len);
    for (link.live[3].items, [_]u32{ 0, 1, 0, 2, 3 }, 0..) |d, physical, logical| {
        try std.testing.expectEqual(logical, d.index.?);
        try std.testing.expectEqual(physical, d.emitted_global.?);
    }
}

test "Waz storage bindings emit the same code as ordinary WAT memargs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expand = @import("../expand.zig");
    var plan = expand.Plan.init(a, std.testing.io, "test.waz");
    try plan.importWat("",
        \\(module (memory 1)
        \\ (func (export "copy") (param i32)
        \\  (call $save (local.get 0) (call $get (local.get 0)))))
    );
    const tree = try @import("../ast.zig").parse(a,
        \\comptime {
        \\    wat.array(subject, "$data", "0", 256, "i32", 8);
        \\    wat.access(subject, "$get", "$data", "i32.load", "0", 4);
        \\    wat.access(subject, "$save", "$data", "i32.store", "0", 8);
        \\}
    , "test.waz", null);
    try plan.evaluateWith(tree.at(0).at(0), &.{
        .{ .name = "wat", .value = .wat },
        .{ .name = "subject", .value = .{ .namespace = "" } },
    });
    const text = try plan.renderWat("");
    // The rendered module also compiles with no storage metadata at all.
    _ = try testModule(a, text, false);
    for ([_]bool{ false, true }) |fold| {
        var u = graph.Unit{ .path = "test.wat", .prefix = "" };
        var sc = Scope{ .u = &u };
        var l = Link{ .a = a, .optimize = fold, .plan = &plan };
        try l.read(&sc, text);
        try l.bind(false);
        const expected = try testModule(a,
            \\(module (memory 1)
            \\ (func (export "copy") (param i32)
            \\   (i32.store offset=264 (local.get 0) (i32.load offset=260 (local.get 0)))))
        , fold);
        try std.testing.expectEqualSlices(u8, expected, try l.emit());
    }
}

test "copy separation accounts for imports, empty ranges, affine offsets and overlap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var u = graph.Unit{ .path = "test.wat", .prefix = "" };
    var sc = Scope{ .u = &u };
    var r = proof.Report{ .a = a };
    var link = Link{ .a = a, .optimize = true, .report = &r };
    try link.read(&sc,
        \\(module
        \\ (import "m" "x" (memory $a 1))
        \\ (import "m" "y" (memory $b 1))
        \\ (memory $private 1)
        \\ (func (export "run") (param i32)
        \\  (memory.copy $b $a (local.get 0) (local.get 0) (i32.const 4))
        \\  (memory.copy $private $b (local.get 0) (local.get 0) (i32.const 4))
        \\  (memory.copy $a $a (local.get 0) (local.get 0) (i32.const 0))
        \\  (memory.copy $a $a (i32.const 16) (i32.const 12) (i32.const 4))
        \\  (memory.copy $a $a (local.get 0) (i32.add (local.get 0) (i32.const 8)) (i32.const 8))
        \\  (memory.copy $a $a (local.get 0) (i32.add (local.get 0) (i32.const 7)) (i32.const 8))))
    );
    try link.bind(true);
    _ = try link.emit();
    const counts = try r.safetyCounts();
    try std.testing.expectEqual(6, counts.copies);
    try std.testing.expectEqual(4, counts.disjoint_copies);
    try std.testing.expectEqual(51, counts.distinct_site_pairs_with_write);
    try std.testing.expect(r.sites.items[0].copy_separation == .unknown);
    try std.testing.expect(r.sites.items[2].copy_separation == .distinct_memory);
    try std.testing.expect(r.sites.items[8].copy_separation == .affine);
    try std.testing.expect(r.sites.items[10].copy_separation == .unknown);
}

test "WAT proof tracks wrapping, guards, loops, symbolic addresses and distinct memories without changing emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wat =
        \\(module (memory $a 1) (memory $b 0 2)
        \\ (func (export "run") (param $x i32)
        \\  (drop (i32.load (i32.const 65532)))
        \\  (drop (i32.load8_u (i32.and (local.get $x) (i32.const 255))))
        \\  (if (i32.lt_u (local.get $x) (i32.const 65533))
        \\    (then (drop (i32.load (local.get $x)))))
        \\  (block $done (loop $again
        \\    (br_if $done (i32.ge_u (local.get $x) (i32.const 1024)))
        \\    (drop (v128.load (i32.mul (local.get $x) (i32.const 16))))
        \\    (local.set $x (i32.add (local.get $x) (i32.const 1)))
        \\    (br $again)))
        \\  (drop (i32.load (i32.sub (i32.add (local.get $x) (i32.const 1)) (local.get $x))))
        \\  (drop (i32.load (i32.sub (local.get $x) (local.get $x))))
        \\  (drop (i32.load $b offset=4 (local.get $x)))
        \\  (drop (i32.load $b (local.get $x)))
        \\  (drop (i32.load $a (local.get $x)))
        \\  (drop (v128.load $a offset=1 (i32.const 65520)))
        \\  (drop (i32.load $a (i32.add (i32.const -1) (i32.const 1))))
        \\  (memory.copy $a $b (i32.const 0) (local.get $x) (i32.const 12))))
    ;
    var u = graph.Unit{ .path = "test.wat", .prefix = "" };
    var sc = Scope{ .u = &u };
    var report = proof.Report{ .a = a };
    var l = Link{ .a = a, .optimize = true, .report = &report };
    try l.read(&sc, wat);
    try l.bind(false);
    const bytes = try l.emit();
    try std.testing.expectEqualSlices(u8, try testModule(a, wat, true), bytes);
    // Modulo 2^32, (x + 1) - x is exactly one, including at UINT32_MAX.
    const expected = [_]@TypeOf(report.sites.items[0].status){ .constant, .interval, .interval, .interval, .constant, .constant, .unproven, .dominated, .unproven, .unproven, .constant, .constant, .unproven };
    try std.testing.expectEqual(expected.len, report.sites.items.len);
    for (expected, report.sites.items) |status, site| try std.testing.expectEqual(status, site.status);
    try std.testing.expectEqual(1, report.sites.items[4].address_max);
    try std.testing.expect(report.sites.items[4].independent);
    try std.testing.expect(report.sites.items[4].query == null);
}

test "live calls retain forward dependencies and discard unused definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "(func (export \"x\") (result i32) (call $a)) (func $a (result i32) (i32.const 42))";
    try std.testing.expectEqualSlices(u8, try testModule(a, "(module " ++ root ++ ")", true), try testModule(a, "(module (func $unused) " ++ root ++ ")", true));
    try std.testing.expectError(error.StackUnderflow, testModule(a, "(module (func $unused (i32.add)) " ++ root ++ ")", true));
    try std.testing.expectError(error.UnresolvedImport, testModule(a, "(module (import \"env\" \"x\" (func)) " ++ root ++ ")", true));
}

test "development folding uses wrapping i32 semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "(module (func (export \"x\") (result i32) ";
    const source = prefix ++ "(i32.add (i32.const 0xffffffff) (i32.const 1))))";
    const folded = try testModule(a, source, true);
    try std.testing.expectEqualSlices(u8, try testModule(a, prefix ++ "(i32.const 0)))", true), folded);
    try std.testing.expect((try testModule(a, source, false)).len > folded.len);
}

test "guard elimination uses the incoming edge, preserving immediates and operand effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start =
        \\(module (memory 1 1)
        \\ (func (export "run") (param i32) (result i32)
        \\  (if (i32.gt_u (local.get 0) (i32.const 17)) (then unreachable))
    ;
    const redundant =
        \\  (if (i32.gt_u (local.get 0) (i32.const 24)) (then unreachable))
        \\  (if (i32.ge_u (i32.and (local.get 0) (i32.const 7)) (i32.const 8)) (then unreachable))
    ;
    const end =
        \\  (if (i32.gt_u (local.tee 0 (i32.const 1)) (i32.const 2)) (then unreachable))
        \\  (if (i32.gt_u (i32.load8_u offset=70000 (local.get 0)) (i32.const 255)) (then unreachable))
        \\  (i32.load offset=291 (local.get 0))))
    ;
    try std.testing.expectEqualSlices(u8, try testModule(a, start ++ end, false), try testModule(a, start ++ redundant ++ end, true));
    try std.testing.expect((try testModule(a, start ++ redundant ++ end, false)).len > (try testModule(a, start ++ end, false)).len);
}

test "guard elimination joins all callers and keeps entry points unrestricted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const guard = "(if (i32.gt_u (local.get 0) (i32.const 7)) (then unreachable))";
    const f = "(func $check (param i32) ";
    const safe = "(func (export \"small\") (param i32) (call $check (i32.and (local.get 0) (i32.const 7))))";
    const any = "(func (export \"large\") (param i32) (call $check (local.get 0)))";
    const single = "(module " ++ f ++ guard ++ ") " ++ safe ++ ")";
    try std.testing.expect((try testModule(a, single, true)).len < (try testModule(a, single, false)).len);
    const mixed = "(module " ++ f ++ guard ++ ") " ++ safe ++ any ++ ")";
    const exposed = "(module (func $check (export \"direct\") (param i32) " ++ guard ++ ") " ++ safe ++ ")";
    for ([_]S{ mixed, exposed }) |wat| {
        const bytes = try testModule(a, wat, true);
        // The known small call may disappear, but the body is still guarded.
        try std.testing.expect(std.mem.find(u8, bytes, &.{ 75, 4, 0x40, 0, 11 }) != null);
    }
}

test "guard elimination cannot use a later check, a sibling path or a loop's first iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wat =
        \\(module
        \\ (func (export "run") (param i32 i32)
        \\  (if (local.get 1) (then (local.set 0 (i32.const 0))))
        \\  (if (i32.ge_u (local.get 0) (i32.const 8)) (then unreachable))
        \\  (loop $more
        \\    (if (i32.ge_u (local.get 0) (i32.const 8)) (then unreachable))
        \\    (local.set 0 (i32.add (local.get 0) (i32.const 1)))
        \\    (br_if $more (local.get 1)))))
    ;
    try std.testing.expectEqualSlices(u8, try testModule(a, wat, false), try testModule(a, wat, true));
}

test "a checked span is removable only after a sufficient access to the same memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Keep this helper externally reachable, even when an individual call
    // is removable. Its original two checks must remain in the module.
    const start =
        \\(module (memory $first 1 8) (memory $second 1 8)
        \\ (func $span (export "span") (param i32 i32)
        \\  (if (i32.gt_u (local.get 0) (i32.shl (memory.size $first) (i32.const 16))) (then unreachable))
        \\  (if (i32.gt_u (local.get 1) (i32.sub (i32.shl (memory.size $first) (i32.const 16)) (local.get 0))) (then unreachable)))
        \\ (func (export "read") (param i32)
    ;
    const load = "(drop (i32.load $first (local.get 0)))";
    const other = "(drop (i32.load $second (local.get 0)))";
    const check = "(call $span (local.get 0) (i32.const 4))";
    const wider = "(call $span (local.get 0) (i32.const 5))";
    try std.testing.expectEqualSlices(u8, try testModule(a, start ++ load ++ "))", false), try testModule(a, start ++ load ++ check ++ "))", true));
    for ([_]S{ start ++ other ++ check ++ "))", start ++ check ++ load ++ "))", start ++ load ++ wider ++ "))" }) |wat| {
        try std.testing.expectEqualSlices(u8, try testModule(a, wat, false), try testModule(a, wat, true));
    }
}

test "wrapped memory byte counts and arithmetic cannot justify guard removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wat =
        \\(module (memory 1 65536)
        \\ (func $check (export "check") (param i32)
        \\  (if (i32.gt_u (local.get 0) (i32.shl (memory.size) (i32.const 16))) (then unreachable)))
        \\ (func (export "read") (param i32)
        \\  (drop (i32.load (local.get 0)))
        \\  (call $check (local.get 0))
        \\  (if (i32.lt_u (i32.add (local.get 0) (i32.const 8)) (local.get 0)) (then unreachable))))
    ;
    try std.testing.expectEqualSlices(u8, try testModule(a, wat, false), try testModule(a, wat, true));
}

test "development validation checks lanes and stack types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.BadLane, testModule(a, "(module (func (export \"x\") (param v128) (result i32) (i32x4.extract_lane 4 (local.get 0))))", true));
    try std.testing.expectError(error.TypeMismatch, testModule(a, "(module (func (export \"x\") (result i32) (i64.const 0)))", true));
}

test "compile the standalone examples with the native backend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "main", "imports", "link", "regions", "memory", "params" }) |name| {
        const path = try std.fmt.allocPrint(a, "examples/{s}.waz", .{name});
        const source = try Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(65536));
        const wasm = try buildBytes(a, std.testing.io, path, source, .{});
        try std.testing.expect(std.mem.startsWith(u8, wasm, "\x00asm"));
    }
}

test "prove slice bounds and refuse unproven indices by default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const guarded = "const m=@memory(1); export fn f(s:[]u8,t:[]u8):i32{";
    _ = try buildBytes(a, std.testing.io, "test.waz", guarded ++ "if(s.len>0){return s[0];}return 0;}", .{});
    for ([_]S{ "if(s.len>0){return t[0];}return 0;}", "if(s.len>=1){return s[1];}return 0;}", "if(s.len>0){return 1;}return s[0];}" }) |tail| {
        try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, "test.waz", try std.mem.concat(a, u8, &.{ guarded, tail }), .{}));
    }
    const head = "const mem=@memory(1); export fn f(n:i32){const p:*u16=@ptrFromInt(8); const s:[]u16=mem[8..24];";
    const path = "test.waz";
    _ = try buildBytes(a, std.testing.io, path, head ++ "s[7]=1; var i=0; while(i<s.len){s[i]=i; i=i+1;}}", .{});
    _ = try buildBytes(a, std.testing.io, path, head ++ "var i=0; while(i<7){s[i+1]=i; i=i+1;}}", .{});
    try std.testing.expectError(error.IndexOutOfBounds, buildBytes(a, std.testing.io, path, head ++ "s[4*2]=1;}", .{}));
    try std.testing.expectError(error.IndexOutOfBounds, buildBytes(a, std.testing.io, path, head ++ "const bad=s[-1];}", .{}));
    try std.testing.expectError(error.IndexOutOfBounds, buildBytes(a, std.testing.io, path, head ++ "var i=0; while(i<s.len){s[i+1]=1; i=i+1;}}", .{}));
    try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, path, head ++ "s[n]=1;}", .{}));
    try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, path, head ++ "const x=s[n];}", .{}));
    try std.testing.expectError(error.UnprovenSliceExtent, buildBytes(a, std.testing.io, path, head ++ "const q:*u16=@ptrFromInt(n); const x=q[0..1];}", .{}));
    try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, path, head ++ "var i=0; while(i<s.len){if(n){i=n;} s[i]=1; i=i+1;}}", .{}));
    try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, path, head ++ "var i=0; while(i<s.len){if(i<7){s[i+1]=1;} i=i+1;}}", .{}));
    try std.testing.expectError(error.UnboundedPointerIndex, buildBytes(a, std.testing.io, path, head ++ "p[0]=0;}", .{}));
    try std.testing.expectError(error.NegativeSliceLength, buildBytes(a, std.testing.io, path, head ++ "const x=p[0..-1];}", .{}));
    try std.testing.expectError(error.SliceAddressOverflow, buildBytes(a, std.testing.io, path, head ++ "const x:[]u16=mem[-3..1];}", .{}));
    try std.testing.expectError(error.UnprovenSliceExtent, buildBytes(a, std.testing.io, path, head ++ "const x=p[0..n];}", .{}));
    try std.testing.expectError(error.InlineWatWithSlice, buildBytes(a, std.testing.io, path, head ++ "const x:i32=wat { (i32.const 1) };}", .{}));
}

test "slice construction respects the source capacity and initial pages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "test.waz";
    const head = "const m=@memory(1,4); export fn run(){const p:*u8=@ptrFromInt(1); const parent:[]u8=m[32..36];";
    for ([_]S{
        "const s=p[0..10000];}",
        "const s=parent[0..5];}",
        "const x=parent; const s=x[3..5];}",
        "const s:[]u16=m[65535..65537];}",
        "const s:[]v128=m[65521..65537];}",
        "const s=m[65536..65537];}",
    }) |tail| try std.testing.expectError(error.SliceOutOfBounds, buildBytes(a, std.testing.io, path, try std.mem.concat(a, u8, &.{ head, tail }), .{}));
    _ = try buildBytes(a, std.testing.io, path, head ++ "const a:[]u16=m[65534..65536]; const empty=m[65536..65536]; const b=parent[3..4]; b[0]=1;}", .{});
    try std.testing.expectError(error.PointerOutOfBounds, buildBytes(a, std.testing.io, path, head ++ "const q:*u16=@ptrFromInt(65535); q.*=1;}", .{}));
    try std.testing.expectError(error.SliceOutOfBounds, buildBytes(a, std.testing.io, path, "const m=@memory(0,1); fn f(){const s=m[0..1];}", .{}));
    try std.testing.expectError(error.NotPointer, buildBytes(a, std.testing.io, path, head ++ "parent.*=1;}", .{}));
    try std.testing.expectError(error.PointerTypeRequired, buildBytes(a, std.testing.io, path, head ++ "const x:[]u8=@ptrFromInt(32);}", .{}));
    try std.testing.expectError(error.MemoryMismatch, buildBytes(a, std.testing.io, path, "const a=@memory(1); const b=@memory(1); fn f(){const s:[]addrspace(a) u8=b[0..1];}", .{}));
    try std.testing.expectError(error.UnprovenIndex, buildBytes(a, std.testing.io, path, "const m=@memory(1); fn f(a:[]u8,b:[]u8){var i=0; while(i<a.len){ b[i]=1; i=i+1;}}", .{}));
}

test "arena alignment and reuse emit the same Wasm as hand placement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const planned =
        \\const std = @import("std");
        \\const m = @memory(1, 1);
        \\const pool = std.heap.StaticAllocator.init(m);
        \\export fn f(n: i32): i32 {
        \\    const x = pool.alloc(u8, 3);
        \\    const y: []u16 = pool.alloc(u16, 2);
        \\    x[0] = n;
        \\    y[1] = x[0];
        \\    pool.free(x);
        \\    const z = pool.alloc(u8, 4);
        \\    z[3] = n;
        \\    return y[1] + z[3];
        \\}
    ;
    const manual =
        \\const m = @memory(1, 1);
        \\export fn f(n: i32): i32 {
        \\    const x = m[0..3];
        \\    const y: []u16 = m[4..8];
        \\    x[0] = n;
        \\    y[1] = x[0];
        \\    const z = m[0..4];
        \\    z[3] = n;
        \\    return y[1] + z[3];
        \\}
    ;
    const expected = try buildBytes(a, std.testing.io, "test.waz", manual, .{});
    try std.testing.expectEqualSlices(u8, expected, try buildBytes(a, std.testing.io, "test.waz", planned, .{}));
}

test "arena lifetimes include aliases, subslices and call boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "const std=@import(\"std\"); const m=@memory(1,1); const pool=std.heap.StaticAllocator.init(m); export fn f(n:i32):i32{const x=pool.alloc(u8, 4); ";
    for ([_]struct { anyerror, S }{
        .{ error.UseAfterFree, "const y=x[1..3]; pool.free(x); const z=pool.alloc(u8, 4); y[0]=1;" },
        .{ error.UseAfterFree, "const y:[]u8=x; pool.free(x); const k=y.len;" },
        .{ error.DoubleFree, "pool.free(x); pool.free(x);" },
        .{ error.NotAllocationOwner, "const y=x; pool.free(y);" },
        .{ error.CrossScopeFree, "if(n>0){pool.free(x);}" },
        .{ error.ArenaExhausted, "const y:[]u16=pool.alloc(u16, 32767);" },
        .{ error.UnprovenAllocationSize, "const y=pool.alloc(u8, n);" },
        .{ error.UnprovenArenaCall, "const y=f(n);" },
        .{ error.RawArenaAccess, "const y=m[0..1];" },
        .{ error.SliceOutOfBounds, "const y=x[1..5];" },
    }) |case| {
        const source = try std.mem.concat(a, u8, &.{ head, case[1], "return n;}" });
        try std.testing.expectError(case[0], buildBytes(a, std.testing.io, "test.waz", source, .{}));
    }
    try std.testing.expectError(error.PrivateArenaRequired, buildBytes(a, std.testing.io, "test.waz", "const std=@import(\"std\"); export const m=@memory(1,1); const pool=std.heap.StaticAllocator.init(m);", .{}));
    try std.testing.expectError(error.ArenaEscape, buildBytes(a, std.testing.io, "test.waz", "const std=@import(\"std\"); const m=@memory(1,1); const pool=std.heap.StaticAllocator.init(m); export fn f(x:[]u8):i32{return x.len;}", .{}));
}

test "static allocator claims exactly one private fixed memory regardless of declaration order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "test.waz";
    const pool = "const pool=lib.heap.StaticAllocator.init(m); const lib=@import(\"std\");";
    const fixed = "const m=@memory(1,1);";
    const run = "export fn f():i32 {const x=pool.alloc(u16,8); const y=x[4..]; return y.len;}";
    _ = try buildBytes(a, std.testing.io, path, pool ++ run ++ fixed, .{});
    try std.testing.expectError(error.FixedMemoryRequired, buildBytes(a, std.testing.io, path, pool ++ "const m=@memory(1,2);", .{}));
    try std.testing.expectError(error.RawArenaAccess, buildBytes(a, std.testing.io, path, "const alias=m;" ++ fixed ++ pool, .{}));
    try std.testing.expectError(error.DuplicateAllocator, buildBytes(a, std.testing.io, path, pool ++ fixed ++ "const other=lib.heap.StaticAllocator.init(m);", .{}));
    try std.testing.expectError(error.MemoryMismatch, buildBytes(a, std.testing.io, path, pool ++ fixed ++ "const n=@memory(1,1);const other=lib.heap.StaticAllocator.init(n);fn f(){const x=pool.alloc(u8,1);other.free(x);}", .{}));
    try std.testing.expectError(error.PartialElement, buildBytes(a, std.testing.io, path, fixed ++ "fn f(){const x:[]u16=m[..3];}", .{}));
    try std.testing.expectError(error.ElementMismatch, buildBytes(a, std.testing.io, path, pool ++ fixed ++ "fn f(){const x:[]u16=pool.alloc(u8,1);}", .{}));
}

test "inline allocation respects caller ranges and blocks release their slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const std = @import("std");
        \\const m = @memory(1, 1);
        \\const pool = std.heap.StaticAllocator.init(m);
        \\fn read(s: []u8): i32 {
        \\    if (s.len > 0) { return s[0]; }
        \\    return 0;
        \\}
        \\inline fn tmp(): i32 {
        \\    const b = pool.alloc(u8, 8);
        \\    b[0] = 7;
        \\    return b[0];
        \\}
        \\test "borrow" {
        \\    const x = pool.alloc(u8, 4);
        \\    x[0] = 42;
        \\    std.testing.expectEqual(7, tmp());
        \\    std.testing.expectEqual(42, read(x));
        \\    pool.free(x);
        \\    if (1) { const y = pool.alloc(u8, 65536); y[0] = 1; }
        \\    const z = pool.alloc(u8, 65536);
        \\    z[65535] = 8;
        \\    std.testing.expectEqual(8, z[65535]);
        \\}
    ;
    const bytes = try buildBytes(a, std.testing.io, "test.waz", source, .{ .testing = true });
    try std.testing.expect(try @import("../runtime.zig").tests(a, std.testing.io, bytes, "", "", .unit, ""));
}

test "pass and return slices with a symbolic loop bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const std = @import("std");
        \\const mem = @memory(1);
        \\fn fill(s: []u8): i32 {
        \\    var i = 0;
        \\    while (i < s.len) {
        \\        s[i] = 42;
        \\        i = i + 1;
        \\    }
        \\    return s.len;
        \\}
        \\fn data(): []u8 {
        \\    const root: []u8 = mem[16..21];
        \\    return root[1..4];
        \\}
        \\test "view" {
        \\    const p: *u8 = @ptrFromInt(16);
        \\    p.* = 5;
        \\    std.testing.expectEqual(3,fill(data()));
        \\    const check: []u8 = mem[16..21];
        \\    std.testing.expectEqual(5,p.*);
        \\    std.testing.expectEqual(42,check[3]);
        \\    std.testing.expectEqual(0,check[4]);
        \\}
    ;
    const bytes = try buildBytes(a, std.testing.io, "test.waz", source, .{ .testing = true });
    try std.testing.expect(try @import("../runtime.zig").tests(a, std.testing.io, bytes, "", "", .unit, ""));
}

test "proven loads and stores preserve neighboring bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const std = @import("std");
        \\const mem = @memory(1);
        \\test "bounds" {
        \\    const s:[]u16 = mem[32..40];
        \\    const adjacent:*u16 = @ptrFromInt(40);
        \\    adjacent.* = 42;
        \\    var i = 0;
        \\    while (i < s.len) {
        \\        s[i] = 1234;
        \\        i = i + 1;
        \\    }
        \\    std.testing.expectEqual(1234,s[3]);
        \\    std.testing.expectEqual(42,adjacent.*);
        \\}
    ;
    const bytes = try buildBytes(a, std.testing.io, "test.waz", source, .{ .testing = true });
    try std.testing.expect(try @import("../runtime.zig").tests(a, std.testing.io, bytes, "", "", .unit, ""));
}

test "reject invalid inline requests even on the native check path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const check = struct {
        fn rejects(allocator: A, err: anyerror, source: S) !void {
            try std.testing.expectError(err, buildBytes(allocator, std.testing.io, "examples/test.waz", source, .{}));
        }
    }.rejects;
    try check(a, error.ConflictingInlinePolicy, "noinline fn f(){} export fn run(){ @call(.always_inline,f,.{}); }");
    try check(a, error.ConflictingInlinePolicy, "inline fn f(){} export fn run(){ @call(.never_inline,f,.{}); }");
    try check(a, error.RecursiveInline, "inline fn a(){ b(); } inline fn b(){ a(); } export fn run(){a();}");
    try check(a, error.InlineBodyUnavailable, "const m=@import(\"./math.wat\"); export fn run():i32{return @call(.always_inline,m.twice,.{2});}");
    try check(a, error.UnsupportedCallModifier, "fn f(){} export fn run(){ @call(.unknown,f,.{}); }");
    try check(a, error.ExpectedArgumentList, "fn f(){} export fn run(){ @call(.auto,f,0); }");
    try check(a, error.Arity, "fn f(){} export fn run(){ @call(.auto,f,.{1}); }");
    try check(a, error.TypeMismatch, "inline fn f(x:i64){} export fn run(x:i32){f(x);}");
}

test "test declarations are compiled only in test mode and support anonymous blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const std = @import("std");
        \\const testing = std.testing;
        \\export fn entry() {}
        \\test "math" { testing.expectEqual(1, 1); }
        \\test { std.testing.expect(1); }
    ;
    const release = try buildBytes(a, std.testing.io, "example.waz", source, .{});
    const tests = try buildBytes(a, std.testing.io, "example.waz", source, .{ .testing = true });
    try std.testing.expectEqual(0, std.mem.count(u8, release, "waz:test:"));
    try std.testing.expectEqual(2, std.mem.count(u8, tests, "waz:test:"));
    try std.testing.expectError(error.Arity, buildBytes(a, std.testing.io, "example.waz", "const std = @import(\"std\"); test { std.testing.expect(); }", .{ .testing = true }));
}

test "test-only imports follow the module graph once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\test {
        \\    _ = @import("main.waz");
        \\    _ = @import("./main.waz");
        \\}
    ;
    const tests = try buildBytes(a, std.testing.io, "examples/root.waz", source, .{ .testing = true });
    try std.testing.expectEqual(2, std.mem.count(u8, tests, "waz:test:"));
    _ = try buildBytes(a, std.testing.io, "examples/root.waz", "export fn entry() {} test { _ = @import(\"missing.waz\"); }", .{});
}

test "Wasmtime preserves vector lanes and independent memories and resets test globals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const std = @import("std");
        \\const lanes = @import("./lanes.wat");
        \\const left = @import("./left.wat");
        \\const right = @import("./right.wat");
        \\fn calc(): i32 { return lanes.through(); }
        \\test "vector" {
        \\    std.testing.expectEqual(3, left.read());
        \\    std.testing.expectEqual(7, right.read());
        \\    std.testing.expectEqual(1, lanes.next());
        \\    std.testing.expectEqual(42, calc());
        \\}
        \\test "fresh" { std.testing.expectEqual(1, lanes.next()); }
    ;
    const bytes = try buildBytes(a, std.testing.io, "examples/root.waz", source, .{ .testing = true });
    try std.testing.expect(try @import("../runtime.zig").tests(a, std.testing.io, bytes, "", "", .unit, ""));
}

test "memory SSA cannot separate two imported memories or an opaque host call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "(i32.store $b (i32.const 0) (i32.const 13))", "(call $host)" }) |body| {
        var u = graph.Unit{ .path = "test.wat", .prefix = "" };
        var sc = Scope{ .u = &u };
        var report = proof.Report{ .a = a };
        var l = Link{ .a = a, .optimize = true, .report = &report };
        try l.read(&sc,
            \\(module
            \\ (import "env" "a" (memory $a 1))
            \\ (import "env" "b" (memory $b 1))
            \\ (import "env" "host" (func $host))
        ++ " (func $put " ++ body ++ ")" ++
            \\ (func (export "run")
            \\   (i32.store $a (i32.const 0) (i32.const 23))
            \\   (call $put)
            \\   (drop (i32.load $a (i32.const 0)))))
        );
        try l.bind(true);
        _ = try l.emit();
        try std.testing.expectEqual(0, report.memory_ssa.forwarded);
        try std.testing.expectEqual(1, report.memory_ssa.call);
    }
}
