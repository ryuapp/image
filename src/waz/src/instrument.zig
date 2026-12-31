//! Instrument folded WAT before comptime cloning. Site IDs are shared
//! by all clones of an instruction and never enter normal builds.
const std = @import("std");
const tokens = @import("wat_tokens.zig");
const C = tokens.Cursor;
const A = std.mem.Allocator;
const S = []const u8;
const Buf = std.ArrayList(u8);
pub const File = struct {
    pub const Access = struct { op: S, memory: S, offset: u32, lane: ?u32 = null };
    path: S,
    text: S,
    // Resolved in this file's module scope before instrumentation flattens it.
    static_bases: std.StringHashMapUnmanaged(u32) = .empty,
    accessors: std.StringHashMapUnmanaged(Access) = .empty,
};
pub const Mode = enum { unit, address, loop, coverage };
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
fn has(s: S, k: S) bool {
    return std.mem.find(u8, s, k) != null;
}
fn read(a: A, io: std.Io, base: S, path: S) !S {
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.resolveAlloc(a, &.{ base, path }), a, .limited(16 * 1024 * 1024));
}
const Buffer = struct { name: S, start: S, length: S };
const Hook = struct { name: S, wat: S };
const Range = struct { memory: S, names: []const S = &.{}, path: S = "", start: u32, length: u32, write: ?bool = null, bulk: ?bool = null, address: ?u32 = null };
const Config = struct {
    unit: ?S = null,
    loop: ?S = null,
    address: ?S = null,
    runtime: ?S = null,
    buffers: []const Buffer = &.{},
    entry: []const Hook = &.{},
    exit: []const Hook = &.{},
    peaks: []const struct { path: S, exclude: S = "", global: S } = &.{},
    limits: []const struct { memory: S, global: S } = &.{},
    ranges: []const Range = &.{},
};
pub const Site = struct { line: u32, id: u32 };
pub const Function = struct { line: u32, id: u32, name: S };
pub const Branch = struct { line: u32, op: S, ids: []const u32 };
pub const CoverageFile = struct { path: S, text: S, functions: []const Function, branches: []const Branch, instructions: []const Site };
pub const Coverage = struct { words: usize, files: []const CoverageFile };
pub const Probes = struct {
    a: A,
    io: std.Io,
    mode: Mode,
    local_counters: bool = false,
    config: Config = .{},
    base: S = "",
    extra: S = "",
    out: Buf = .empty,
    helpers: Buf = .empty,
    sites: std.ArrayList(S) = .empty,
    files: std.ArrayList(CoverageFile) = .empty,
    production: usize = 0,
    next: u32 = 0,
    wrappers: std.StringHashMapUnmanaged(usize) = .empty,
    matched: std.StringHashMapUnmanaged(void) = .empty,
    pub fn init(a: A, io: std.Io, mode: Mode, path: ?S) !Probes {
        var p = Probes{ .a = a, .io = io, .mode = mode };
        if (path) |file| {
            p.base = std.fs.path.dirname(file) orelse ".";
            p.config = try std.json.parseFromSliceLeaky(Config, a, try read(a, io, ".", file), .{ .allocate = .alloc_always });
            if (p.config.unit) |unit| p.extra = try read(a, io, p.base, unit);
        }
        return p;
    }
    pub fn save(p: *Probes, dest: S) !void {
        if (p.mode == .unit) return;
        const meta = try std.mem.concat(p.a, u8, &.{ dest, ".json" });
        const json = if (p.mode == .loop) try std.json.Stringify.valueAlloc(p.a, .{ .sites = p.sites.items, .production = p.production }, .{}) else if (p.mode == .coverage) try std.json.Stringify.valueAlloc(p.a, Coverage{ .words = (p.next + 31) / 32, .files = p.files.items }, .{}) else try std.json.Stringify.valueAlloc(p.a, p.sites.items, .{});
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(meta)) |dir| try cwd.createDirPath(p.io, dir);
        try cwd.writeFile(p.io, .{ .sub_path = meta, .data = json });
    }
    pub fn rewrite(p: *Probes, files: []const File, data: S) !S {
        const a = p.a;
        for (files) |file| try p.process(file);
        p.production = p.sites.items.len;
        const fixture = switch (p.mode) {
            .address => p.config.address,
            .loop => p.config.loop,
            else => null,
        };
        if (fixture) |path| try p.process(.{ .path = path, .text = try read(a, p.io, p.base, path) });
        var module: Buf = .empty;
        try module.appendSlice(a, "(module\n");
        switch (p.mode) {
            .unit => {},
            .loop => {
                try module.appendSlice(a, "(import \"loops\" \"stop\" (func $__stop (param i32 i32)))\n");
                for (0..p.sites.items.len) |i| if (p.local_counters) try module.print(a, "(global $__peak{0d} (export \"waz:counter:{0d}\") (mut i32) (i32.const 0))\n", .{i}) else try module.print(a, "(import \"peaks\" \"{d}\" (global $__peak{d} (mut i32)))\n", .{ i, i });
                // Keep the limit shared across cloned functions.
                p.extra = try std.mem.concat(a, u8, &.{ p.extra, "\n", @embedFile("loop.wat") });
            },
            .coverage => for (0..(p.next + 31) / 32) |i| if (p.local_counters) try module.print(a, "(global $__cov{0d} (export \"waz:counter:{0d}\") (mut i32) (i32.const 0))\n", .{i}) else try module.print(a, "(import \"coverage\" \"{d}\" (global $__cov{d} (mut i32)))\n", .{ i, i }),
            .address => {
                for (p.config.buffers) |spec| if (!p.matched.contains(spec.name)) return error.MissingBufferTarget;
                try module.appendSlice(a, "(import \"asan\" \"fault\" (func $__fault (param i32 i32 i64 i32 i32 i32 i32)))\n");
                if (p.config.runtime) |path| try p.out.appendSlice(a, try read(a, p.io, p.base, path));
            },
        }
        for ([_]S{ p.out.items, data, p.helpers.items, ")" }) |s| {
            try module.append(a, '\n');
            try module.appendSlice(a, s);
        }
        return module.items;
    }
    fn process(p: *Probes, file: File) !void {
        try p.out.append(p.a, '\n');
        if (p.mode == .unit) return p.out.appendSlice(p.a, file.text);
        var fields = try tokens.parse(p.a, file.text);
        var state = State{ .p = p, .a = p.a, .file = file, .lines = try p.a.alloc(u32, fields.end), .out = &p.out };
        var pos: usize = 0;
        var line: u32 = 1;
        for (fields.nodes, 0..) |n, i| {
            line += @intCast(std.mem.countScalar(u8, file.text[pos..n.start], '\n'));
            state.lines[i] = line;
            pos = n.start;
        }
        while (fields.more()) {
            const f = try fields.take();
            if (f.is("func")) try state.function(f) else try state.raw(f);
        }
        if (p.mode == .coverage) try p.files.append(p.a, .{ .path = file.path, .text = file.text, .functions = state.functions.items, .instructions = state.instructions.items, .branches = state.branches.items });
    }
};
fn decl(c: C) bool {
    return c.list() and (c.is("param") or c.is("local") or c.is("export") or c.is("type") or c.is("result"));
}
const State = struct {
    p: *Probes,
    a: A,
    file: File,
    lines: []u32,
    out: *Buf,
    name: S = "",
    functions: std.ArrayList(Function) = .empty,
    branches: std.ArrayList(Branch) = .empty,
    instructions: std.ArrayList(Site) = .empty,
    region: ?u32 = null,
    contract: bool = false,
    peak: S = "(i32.const 0)",
    fn put(s: *State, t: S) !void {
        try s.out.appendSlice(s.a, t);
    }
    fn print(s: *State, comptime fmt: S, args: anytype) !void {
        try s.out.print(s.a, fmt, args);
    }
    fn raw(s: *State, t: C) anyerror!void {
        if (!t.list()) {
            try s.put(" ");
            return s.put(t.text());
        }
        try s.put(" (");
        try s.put(t.text());
        var args = try t.children();
        while (args.more()) try s.raw(try args.take());
        try s.put(")");
    }
    fn function(s: *State, t: C) !void {
        const line = s.lines[t.i];
        var f = try t.children();
        try s.put("\n(func");
        const name = try f.name();
        s.name = name;
        if (name.len != 0) try s.print(" {s}", .{name}) else if (f.is("export")) {
            var ex = try f.children();
            s.name = try ex.string(s.a);
        }
        while (decl(f)) try s.raw(try f.take());
        switch (s.p.mode) {
            .unit => unreachable,
            .loop => {
                const start = s.p.sites.items.len;
                var code: Buf = .empty;
                const dest = s.out;
                s.out = &code;
                while (f.more()) try s.loop(try f.take());
                s.out = dest;
                for (start..s.p.sites.items.len) |i| try s.print(" (local $__iterations{d} i32)", .{i});
                try s.put(code.items);
            },
            .coverage => {
                try s.put(" (local $__condition i32)");
                try s.functions.append(s.a, .{ .name = s.name, .line = line, .id = try s.mark() });
                try s.sequence(f);
            },
            .address => {
                s.peak = "(i32.const 0)";
                for (s.p.config.peaks) |r| if (has(s.file.path, r.path) and (r.exclude.len == 0 or !std.mem.endsWith(u8, s.file.path, r.exclude))) {
                    s.peak = try std.fmt.allocPrint(s.a, "(global.get {s})", .{r.global});
                    break;
                };
                s.contract = false;
                for (s.p.config.buffers) |b| if (eq(b.name, name)) {
                    try s.p.matched.put(s.a, name, {});
                    s.contract = true;
                    try s.print(" (local $__start i32) (local $__length i32) (local.set $__start {s}) (local.set $__length {s})", .{ b.start, b.length });
                    break;
                };
                for (s.p.config.entry) |h| if (eq(name, h.name)) try s.put(h.wat);
                while (f.more()) try s.address(try f.take());
                for (s.p.config.exit) |h| if (eq(name, h.name)) try s.put(h.wat);
            },
        }
        try s.put(")");
    }
    fn loop(s: *State, t: C) anyerror!void {
        if (!t.list()) {
            if (t.is("loop")) return error.FlatLoop;
            return s.raw(t);
        }
        var f = try t.children();
        if (t.is("loop")) {
            const id = s.p.sites.items.len;
            const label = try f.name();
            try s.p.sites.append(s.a, try std.fmt.allocPrint(s.a, "{s}:{d} {s} {s}", .{ s.file.path, s.lines[t.i], s.name, label }));
            try s.print(" (local.set $__iterations{d} (i32.const 0)) (loop {s}", .{ id, label });
            while (decl(f)) try s.raw(try f.take());
            try s.print(" (local.set $__iterations{0d} (call $__tick (i32.const {0d}) (local.get $__iterations{0d}))) (if (i32.gt_u (local.get $__iterations{0d}) (global.get $__peak{0d})) (then (global.set $__peak{0d} (local.get $__iterations{0d}))))", .{id});
        } else try s.print(" ({s}", .{t.text()});
        while (f.more()) try s.loop(try f.take());
        try s.put(")");
    }

    fn mark(s: *State) !u32 {
        const id = s.p.next;
        s.p.next += 1;
        s.region = id;
        try s.print(" (global.set $__cov{0d} (i32.or (global.get $__cov{0d}) (i32.const {1d})))", .{ id / 32, @as(u32, 1) << @intCast(id % 32) });
        return id;
    }
    fn count(s: *State, line: u32) !void {
        const id = s.region orelse try s.mark();
        try s.instructions.append(s.a, .{ .id = id, .line = line });
    }
    fn sequence(s: *State, body: C) anyerror!void {
        var f = body;
        while (f.more()) {
            const t = try f.take();
            if (t.list()) {
                try s.expression(t);
                continue;
            }
            try s.count(s.lines[t.i]);
            try s.raw(t);
            if (t.is("call") or t.is("local.set") or t.is("i32.const")) try s.raw(try f.take()) else if (t.is("return") or t.is("unreachable")) s.region = null else if (!t.is("drop")) return error.FlatOpcode;
        }
    }
    // Emit operands in stack order so a probe never re-evaluates a condition.
    fn expression(s: *State, t: C) anyerror!void {
        const op = t.text();
        const line = s.lines[t.i];
        var args = try t.children();
        if (t.is("loop") or t.is("block")) {
            try s.count(line);
            try s.print(" ({s} {s}", .{ op, try args.name() });
            while (decl(args)) try s.raw(try args.take());
            if (t.is("loop")) s.region = null;
            try s.sequence(args);
            try s.put(")");
            s.region = null;
            return;
        }
        if (t.is("if")) {
            var header = args;
            _ = try args.name();
            while (decl(args)) _ = try args.take();
            header.end = args.i;
            var condition = args;
            while (args.more() and !args.is("then")) _ = try args.take();
            condition.end = args.i;
            try s.sequence(condition);
            try s.count(line);
            try s.put(" (if");
            while (header.more()) try s.raw(try header.take());
            try s.put(" (then");
            const yes = try s.mark();
            try s.sequence(try (try args.take()).children());
            try s.put(") (else");
            const no = try s.mark();
            if (args.is("else")) try s.sequence(try (try args.take()).children());
            try args.done();
            try s.put("))");
            try s.branches.append(s.a, .{ .line = line, .op = op, .ids = try s.a.dupe(u32, &.{ yes, no }) });
            s.region = null;
            return;
        }
        var imm = args;
        while (args.more() and !args.list()) _ = try args.take();
        imm.end = args.i;
        try s.sequence(args);
        try s.count(line);
        if (t.is("br_if") or t.is("br_table")) {
            try s.put(" (local.set $__condition)");
            const ids = try s.a.alloc(u32, if (t.is("br_if")) 2 else imm.end - imm.i);
            if (t.is("br_if")) {
                try s.put(" (if (local.get $__condition) (then");
                ids[0] = try s.mark();
                try s.put(") (else");
                ids[1] = try s.mark();
                try s.put("))");
            } else for (ids, 0..) |*id, i| {
                try s.print(" (if ({s} (local.get $__condition) (i32.const {d})) (then", .{ if (i + 1 == ids.len) @as(S, "i32.ge_u") else "i32.eq", i });
                id.* = try s.mark();
                try s.put("))");
            }
            try s.put(" (local.get $__condition)");
            try s.branches.append(s.a, .{ .line = line, .op = op, .ids = ids });
        }
        try s.print(" ({s}", .{op});
        while (imm.more()) try s.raw(try imm.take());
        try s.put(")");
        if (t.is("br") or t.is("br_if") or t.is("br_table") or t.is("return") or t.is("unreachable")) s.region = null;
    }

    const opcode = @import("opcode.zig");
    // The contracts belong to the project. The opcode table, wrapper ABI,
    // operand order and address arithmetic are shared by all projects.
    fn range(s: *State, mem: S, write: bool, bulk: bool, offset: u32, operand: ?u32) ?usize {
        const name = std.mem.trimStart(u8, s.name, "$");
        for (s.p.config.ranges, 0..) |r, i| {
            if (!eq(mem, r.memory) or !has(s.file.path, r.path)) continue;
            if (r.write) |w| if (w != write) continue;
            if (r.bulk) |b| if (b != bulk) continue;
            if (r.address) |x| if (x != offset and x != operand) continue;
            if (r.names.len != 0) {
                for (r.names) |n| {
                    if (eq(n, name)) break;
                } else continue;
            }
            return i;
        }
        return null;
    }
    fn bounds(s: *State, idx: usize, write: bool, mem: S, offset: u32, n: S, rule: ?usize) !void {
        const addr = try std.fmt.allocPrint(s.a, "(i64.add (i64.extend_i32_u (local.get $a{d})) (i64.const {d}))", .{ idx, offset });
        const flag = @intFromBool(write);
        const end = try std.fmt.allocPrint(s.a, "(i64.add {s} (i64.extend_i32_u {s}))", .{ addr, n });
        if (rule) |i| {
            const r = s.p.config.ranges[i];
            try s.print(" (if (i32.or (i64.lt_u {s} (i64.const {d})) (i64.gt_u {s} (i64.const {d}))) (then (call $__fault (local.get $site) (i32.const {d}) {s} {s} (i32.const {d}) (i32.const {d}) (i32.const 1)) unreachable))", .{ addr, r.start, end, @as(u64, r.start) + r.length, flag, addr, n, r.start, r.length });
            return;
        }
        for (s.p.config.limits) |limit| if (eq(mem, limit.memory)) {
            try s.print(" (if (i64.gt_u {s} (i64.extend_i32_u (global.get {s}))) (then (call $__fault (local.get $site) (i32.const {d}) {s} {s} (i32.const 0) (global.get {s}) (i32.const 1)) unreachable))", .{ end, limit.global, flag, addr, n, limit.global });
            return;
        };
        if (s.p.config.runtime == null or (mem.len != 0 and !eq(mem, "0"))) {
            try s.print(" (if (i64.gt_u {s} (i64.shl (i64.extend_i32_u (memory.size {s})) (i64.const 16))) (then (call $__fault (local.get $site) (i32.const {d}) {s} {s} (i32.const 0) (i32.shl (memory.size {s}) (i32.const 16)) (i32.const 0)) unreachable))", .{ end, mem, flag, addr, n, mem });
        } else try s.print(" (call $__check {s} {s} (local.get $site) (i32.const {d}) (local.get $base) (local.get $len) {s})", .{ addr, n, flag, s.peak });
    }
    fn address(s: *State, t: C) anyerror!void {
        var op = t.text();
        // WAT identifiers and strings can contain an opcode as a substring.
        const mem = op.len != 0 and op[0] != '$' and op[0] != '"' and
            (has(op, ".load") or has(op, ".store") or has(op, ".atomic.") or (std.mem.startsWith(u8, op, "memory.") and !t.is("memory.size") and !t.is("memory.grow")));
        if (!t.list()) {
            if (mem) return error.FlatMemoryAccess;
            return s.raw(t);
        }
        var f = try t.children();
        // Inline typed accessors at the original call site so checks use
        // the calling function's buffer, peak, and source location.
        const access = if (t.is("call")) s.file.accessors.get(f.text()) else null;
        if (access) |a| {
            _ = try f.word();
            op = a.op;
        } else if (!mem) {
            try s.print(" ({s}", .{op});
            while (f.more()) try s.address(try f.take());
            return s.put(")");
        }
        const bulk = t.is("memory.copy") or t.is("memory.fill") or t.is("memory.init");
        const store = bulk or has(op, ".store");
        const ty = op[0..std.mem.findScalar(u8, op, '.').?];
        const n = if (bulk) @as(S, "(local.get $a2)") else blk: {
            const code = opcode.ops.get(op) orelse return error.UnsupportedMemoryAccess;
            const shift = opcode.memoryAlignment(code) orelse return error.UnsupportedMemoryAccess;
            break :blk try std.fmt.allocPrint(s.a, "(i32.const {d})", .{@as(u32, 1) << shift});
        };
        var key: Buf = .empty;
        try key.appendSlice(s.a, op);
        var memories = [_]S{ "", "" };
        var offset: u32 = 0;
        if (access) |a| {
            if (!eq(a.memory, "0")) {
                memories[0] = a.memory;
                try key.print(s.a, " {s}", .{a.memory});
            }
            offset = a.offset;
            try key.print(s.a, " offset={d}", .{offset});
            if (a.lane) |lane| try key.print(s.a, " {d}", .{lane});
        }
        var i: usize = 0;
        while (f.more() and !f.list()) : (i += 1) {
            const word = try f.word();
            try key.print(s.a, " {s}", .{word});
            if (std.mem.startsWith(u8, word, "offset=")) offset = try std.fmt.parseInt(u32, word[7..], 0) else if (i < 2 and (word[0] == '$' or (bulk and std.ascii.isDigit(word[0])))) memories[i] = word;
        }
        if (t.is("memory.init") and i == 1) memories[0] = "";
        var operand: ?u32 = null;
        if (t.is("memory.copy") and f.more()) {
            var probe = f;
            _ = try probe.take();
            if (probe.is("i32.const")) {
                var value = try probe.children();
                operand = std.fmt.parseInt(u32, try value.word(), 0) catch null;
            } else if (probe.is("global.get")) {
                var value = try probe.children();
                operand = s.file.static_bases.get(try value.word());
            }
        }
        const dst = s.range(memories[0], store, bulk, offset, operand);
        const src = s.range(memories[1], false, bulk, offset, operand);
        const wrapper = try std.fmt.allocPrint(s.a, "{s} {?d} {?d} {s}", .{ s.peak, dst, src, key.items });
        const result = try s.p.wrappers.getOrPut(s.a, wrapper);
        if (!result.found_existing) {
            const id = s.p.wrappers.count() - 1;
            result.value_ptr.* = id;
            const original = s.out;
            s.out = &s.p.helpers;
            defer s.out = original;
            try s.print("\n(func $__access{d} (param $a0 i32)", .{id});
            const pair = store or std.mem.endsWith(u8, op, "_lane");
            if (bulk) try s.put(" (param $a1 i32) (param $a2 i32)") else if (pair) try s.print(" (param $a1 {s})", .{ty});
            try s.put(" (param $site i32) (param $base i32) (param $len i32)");
            if (!store) try s.print(" (result {s})", .{ty});
            try s.bounds(0, store, memories[0], offset, n, dst);
            if (t.is("memory.copy")) try s.bounds(1, false, memories[1], offset, n, src);
            try s.print(" ({s} (local.get $a0)", .{key.items});
            if (pair) try s.put(" (local.get $a1)");
            if (bulk) try s.put(" (local.get $a2)");
            try s.put("))");
        }
        try s.print(" (call $__access{d}", .{result.value_ptr.*});
        while (f.more()) try s.address(try f.take());
        try s.print(" (i32.const {d})", .{s.p.sites.items.len});
        try s.p.sites.append(s.a, try std.fmt.allocPrint(s.a, "{s}:{d} {s} {s}", .{ s.file.path, s.lines[t.i], s.name, key.items }));
        try s.put(if (s.contract) " (local.get $__start) (local.get $__length))" else " (i32.const 0) (i32.const -1))");
    }
};
test "address probes share wrappers without merging access sites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Probes.init(arena.allocator(), std.testing.io, .address, null);
    const wat = try p.rewrite(&.{.{ .path = "example.wat", .text =
        \\(func $f (drop (i32.load (i32.const 0)))
        \\         (drop (i32.load (i32.const 4))))
    }}, "");
    try std.testing.expectEqual(1, p.wrappers.count());
    try std.testing.expectEqual(2, p.sites.items.len);
    try std.testing.expectEqualStrings("example.wat:2 $f i32.load", p.sites.items[1]);
    try std.testing.expectEqual(2, std.mem.count(u8, wat, "(call $__access0"));
}
test "bulk source probes distinguish named arrays in the same memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try Probes.init(a, std.testing.io, .address, null);
    p.config.ranges = &.{
        .{ .memory = "$m", .write = false, .address = 32, .start = 32, .length = 16 },
        .{ .memory = "$m", .write = false, .start = 16, .length = 16 },
    };
    var file = File{ .path = "copy.wat", .text =
        \\(func $f (memory.copy 0 $m (i32.const 0) (global.get $a) (i32.const 4))
        \\         (memory.copy 0 $m (i32.const 0) (global.get $b) (i32.const 4)))
    };
    try file.static_bases.put(a, "$a", 16);
    try file.static_bases.put(a, "$b", 32);
    _ = try p.rewrite(&.{file}, "");
    try std.testing.expectEqual(2, p.wrappers.count());
}
test "storage accessor checks follow the caller rather than the generated file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try Probes.init(a, std.testing.io, .address, null);
    var file = File{ .path = "caller.wat", .text = "(func $put (call $slot.i32.store (i32.const 0) (i32.const 1)))" };
    try file.accessors.put(a, "$slot.i32.store", .{ .op = "i32.store", .memory = "$m", .offset = 16 });
    p.config.ranges = &.{.{ .memory = "$m", .path = "caller.wat", .names = &.{"put"}, .start = 16, .length = 4 }};
    const wat = try p.rewrite(&.{file}, "");
    try std.testing.expectEqual(1, p.sites.items.len);
    try std.testing.expectEqualStrings("caller.wat:1 $put i32.store $m offset=16", p.sites.items[0]);
    try std.testing.expect(has(wat, "(i32.const 16) (i32.const 4) (i32.const 1)"));
}
test "flat accesses and loops cannot silently bypass checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Probes.init(arena.allocator(), std.testing.io, .address, null);
    _ = try p.process(.{ .path = "names", .text = "(func $buffer.i32.store (call $buffer.i32.load.8 (i32.const 0)))" });
    try std.testing.expectError(error.FlatMemoryAccess, p.process(.{ .path = "f", .text = "(func i32.const 0 i32.load drop)" }));
    var q = try Probes.init(arena.allocator(), std.testing.io, .loop, null);
    try std.testing.expectError(error.FlatLoop, q.process(.{ .path = "f", .text = "(func loop end)" }));
}
test "coverage preserves a single evaluation of the branch condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = try Probes.init(arena.allocator(), std.testing.io, .coverage, null);
    const wat = try p.rewrite(&.{.{ .path = "f", .text = "(func $f (loop $l (br_if $l (call $condition))))" }}, "");
    try std.testing.expectEqual(1, std.mem.count(u8, wat, "(call $condition)"));
    const ids = p.files.items[0].branches[0].ids;
    try std.testing.expectEqual(2, ids.len);
    try std.testing.expect(ids[0] != ids[1]);
}
