const std = @import("std");
const Dir = std.Io.Dir;
const Project = @import("expand.zig").Project;
const Mode = @import("instrument.zig").Mode;
const S = []const u8;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

pub fn run(init: std.process.Init, args: []const [:0]const u8, compile: anytype) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    var path: ?S = null;
    var mode: Mode = .unit;
    var filter: S = "";
    var strict = false;
    var no_exec = false;
    var output: ?S = null;
    var hits: ?S = null;
    var report_dir: S = "waz-out";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--test-no-exec")) {
            no_exec = true;
        } else if (eq(arg, "--strict")) {
            strict = true;
        } else if (eq(arg, "--test-filter") or eq(arg, "-o") or eq(arg, "--hits-dir") or eq(arg, "--report-dir")) {
            i += 1;
            if (i == args.len) return error.InvalidArguments;
            if (eq(arg, "--test-filter")) filter = args[i] else if (eq(arg, "-o")) output = args[i] else if (eq(arg, "--hits-dir")) hits = args[i] else report_dir = args[i];
        } else if (eq(arg, "--asan") or eq(arg, "--loops") or eq(arg, "--coverage")) {
            if (mode != .unit) return error.InvalidArguments;
            mode = if (eq(arg, "--asan")) .address else if (eq(arg, "--loops")) .loop else .coverage;
        } else if (path == null and !std.mem.startsWith(u8, arg, "-") and std.mem.endsWith(u8, arg, ".waz")) path = arg else return error.InvalidArguments;
    }
    const counters = mode == .loop or mode == .coverage;
    if ((!counters or no_exec) and (strict or hits != null)) return error.InvalidArguments;
    const cwd = Dir.cwd();
    const manifest = "build.waz";
    const code = cwd.readFileAlloc(io, manifest, a, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var project: ?Project = if (code) |s| try Project.parse(a, io, manifest, s) else null;
    const entry = try std.fs.path.resolveAlloc(a, &.{path orelse if (project) |p| p.test_root orelse p.root else return error.MissingBuildFile});
    const selected = if (project) |*p| if (eq(entry, p.root) or (p.test_root != null and eq(entry, p.test_root.?))) p else null else null;
    const instrument = if (selected != null and selected.?.instrumentation != null) mode else if (mode != .unit) return error.MissingInstrumentation else null;
    const dest = output orelse try std.fmt.allocPrint(a, "waz-out/test/{s}-{s}.wasm", .{ std.fs.path.stem(entry), @tagName(mode) });
    if (!std.mem.endsWith(u8, dest, ".wasm")) return error.InvalidArguments;
    const source = try cwd.readFileAlloc(io, entry, a, .limited(8 * 1024 * 1024));
    try compile(a, io, entry, source, dest, .{
        .testing = true,
        .local_counters = !no_exec,
        .project = selected,
        .instrument = instrument,
    });
    if (no_exec) return 0;
    const dir = if (counters) hits orelse try std.fmt.allocPrint(a, "waz-out/test/{s}-hits", .{@tagName(mode)}) else "";
    if (counters) try cwd.createDirPath(io, dir);
    const map = try std.mem.concat(a, u8, &.{ dest, ".json" });
    const hitfile = if (counters) try std.fs.path.join(a, &.{ dir, "waz.bin" }) else "";
    const bytes = try cwd.readFileAlloc(io, dest, a, .limited(128 * 1024 * 1024));
    if (!try @import("runtime.zig").tests(a, io, bytes, filter, hitfile, mode, map)) return 1;
    if (counters) try @import("report.zig").run(a, io, mode == .loop, map, dir, report_dir, strict);
    return 0;
}
