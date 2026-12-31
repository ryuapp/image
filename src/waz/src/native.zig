//! Native backend entry points and module build orchestration.
const std = @import("std");
const linker = @import("native_link.zig");
const Link = linker.Link;
const Scope = linker.Scope;
const S = []const u8;
const A = std.mem.Allocator;
const eq = linker.eq;
const cli = @import("cli.zig");
const graph = @import("graph.zig");
const proof = @import("proof.zig");
const Dir = std.Io.Dir;

pub const native_backend = true;
pub fn main(init: std.process.Init) void {
    cli.main(init, compile);
}
const Timer = struct {
    io: std.Io,
    last: ?i96 = null,
    fn report(t: *Timer, name: S) void {
        const start = t.last orelse return;
        const now = std.Io.Clock.awake.now(t.io).nanoseconds;
        std.debug.print("{s}: {d} ms\n", .{ name, @divTrunc(now - start, 1000000) });
        t.last = now;
    }
};
pub fn buildBytes(a: A, io: std.Io, path: S, source: S, options: cli.Options) !S {
    return buildModule(a, io, path, source, options, .{});
}
pub const Outputs = struct {
    location: ?*@import("ast.zig").Location = null,
    preserved: ?*std.ArrayList(u32) = null,
    report: ?*proof.Report = null,
};
pub fn buildModule(a: A, io: std.Io, path: S, source: S, options: cli.Options, outputs: Outputs) !S {
    var timer = Timer{ .io = io, .last = if (options.time_report) std.Io.Clock.awake.now(io).nanoseconds else null };
    var g = graph.Graph{ .location = outputs.location, .project = options.project, .plan = @import("expand.zig").Plan.init(a, io, path) };
    const plan = &g.plan;
    var probes: @import("instrument.zig").Probes = undefined;
    if (options.instrument) |mode| {
        probes = try .init(a, io, mode, if (options.project) |p| p.instrumentation else null);
        probes.local_counters = options.local_counters;
        plan.probes = &probes;
    }
    g.testing = options.testing;
    const root = try g.prepare(path, source);
    timer.report("comptime");
    var l = Link{ .a = a, .optimize = options.level != 0, .testing = options.testing, .time_report = options.time_report };
    if (plan.probes) |p| {
        var sc = Scope{ .u = root };
        const text = try std.mem.concat(a, u8, &.{ "(module\n", plan.bodies.get("").?.items, "\n", p.extra, "\n)" });
        try l.read(&sc, text);
        const entry = g.seen.get(options.project.?.root) orelse return error.MissingTestSubject;
        if (entry != root) {
            // Bind private WAT functions in the test subject's namespace without
            // exporting them from the Wasm instance. Public names take priority.
            var exported = l.public.iterator();
            while (exported.next()) |it| try l.exports.put(a, try std.mem.concat(a, u8, &.{ entry.prefix, it.key_ptr.* }), it.value_ptr.*);
            for (l.defs.items) |d| {
                if (d.k != .func or !std.mem.startsWith(u8, d.name, "$")) continue;
                const key = try std.mem.concat(a, u8, &.{ entry.prefix, d.name[1..] });
                if (!l.exports.contains(key)) try l.exports.put(a, key, d);
            }
        }
        // Test modules may import other Waz files. The projected WAT has
        // already supplied the subject's aliases, so only visit runtime code.
        for (g.order.items) |u| {
            if (u.wat) continue;
            for (u.symbols.values()) |sym| {
                if (sym.target == .function) break;
            } else continue;
            if (u == root) try l.declarations(&sc) else {
                const dep = try a.create(Scope);
                dep.* = .{ .u = u };
                try l.declarations(dep);
            }
        }
        try l.bind(true);
        const bytes = try l.emit();
        if (options.report_path) |file| try p.save(file);
        return bytes;
    }
    l.plan = plan;
    const scopes = try a.alloc(Scope, g.order.items.len);
    for (g.order.items, scopes) |u, *sc| {
        sc.* = .{ .u = u };
        for (u.regions.items) |r| {
            const d = try l.add(sc, .memory, r.target);
            d.lo = r.lo;
            d.hi = r.hi;
            try l.internal.put(l.a, r.target, d);
        }
        if (u.wat) try l.read(sc, try plan.renderWat(u.prefix)) else if (try plan.source(u.prefix)) |s| try l.read(sc, s);
    }
    for (scopes) |*sc| if (!sc.u.wat) try l.declarations(sc);
    l.ordered = options.level >= 2;
    try l.bind(options.import_symbols or (if (options.project) |p| p.import_symbols else false));
    timer.report("parse and link");
    var report = proof.Report{ .a = a };
    l.report = outputs.report orelse if (options.verify_memory != null) &report else null;
    if (options.contracts) |file| {
        const raw = try Dir.cwd().readFileAlloc(io, file, a, .limited(1024 * 1024));
        report.contracts = try std.json.parseFromSliceLeaky([]const @import("inference.zig").Contract, a, raw, .{});
    }
    const wasm = try l.emit();
    if (outputs.preserved) |list| for (l.live[0].items, 0..) |d, i| {
        if (d.preserve) try list.append(a, @intCast(i));
    };
    if (options.verify_memory) |file| try l.report.?.save(io, file);
    timer.report("validate and emit");
    return wasm;
}
fn compile(a: A, io: std.Io, path: S, source: S, output: ?S, options: cli.Options) !void {
    var opts = options;
    if (output == null) opts.level = 0;
    if (options.instrument != null) opts.report_path = output;
    const wasm = try buildBytes(a, io, path, source, opts);
    const dest = output orelse return;
    if (Dir.cwd().readFileAlloc(io, dest, a, .limited(wasm.len + 1))) |previous| {
        if (eq(previous, wasm)) return;
    } else |_| {}
    if (std.fs.path.dirname(dest)) |dir| try Dir.cwd().createDirPath(io, dir);
    try Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = wasm });
}

comptime {
    if (@import("builtin").is_test) {
        _ = @import("native_tests/aliasing.zig");
        _ = @import("native_tests/allocations.zig");
        _ = @import("native_tests/arithmetic.zig");
        _ = @import("native_tests/backedges.zig");
        _ = @import("native_tests/capacity.zig");
        _ = @import("native_tests/control_flow.zig");
        _ = @import("native_tests/cursors.zig");
        _ = @import("native_tests/descriptors.zig");
        _ = @import("native_tests/emission.zig");
        _ = @import("native_tests/endpoints.zig");
        _ = @import("native_tests/frames.zig");
        _ = @import("native_tests/global_updates.zig");
        _ = @import("native_tests/globals.zig");
        _ = @import("native_tests/guards.zig");
        _ = @import("native_tests/initialized_bytes.zig");
        _ = @import("native_tests/joins.zig");
        _ = @import("native_tests/liveness.zig");
        _ = @import("native_tests/loop_bounds.zig");
        _ = @import("native_tests/loops.zig");
        _ = @import("native_tests/memory_ssa.zig");
        _ = @import("native_tests/ownership.zig");
        _ = @import("native_tests/pages.zig");
        _ = @import("native_tests/pins.zig");
        _ = @import("native_tests/provenance.zig");
        _ = @import("native_tests/publication.zig");
        _ = @import("native_tests/published_slices.zig");
        _ = @import("native_tests/ranges.zig");
        _ = @import("native_tests/recursion.zig");
        _ = @import("native_tests/relative_views.zig");
        _ = @import("native_tests/replay.zig");
        _ = @import("native_tests/restore_protocols.zig");
        _ = @import("native_tests/rewinds.zig");
        _ = @import("native_tests/separation.zig");
        _ = @import("native_tests/summaries.zig");
        _ = @import("native_tests/transfers.zig");
    }
}
