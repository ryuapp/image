const std = @import("std");
const ast = @import("ast.zig");
const formatter = @import("format.zig");
const S = []const u8;
const Dir = std.Io.Dir;
const Mode = enum { build, check, fmt, fmt_check };
const Project = @import("expand.zig").Project;
pub const Options = struct {
    project: ?*const Project = null,
    level: u32 = 1,
    inline_limit: ?u32 = null,
    import_symbols: bool = false,
    time_report: bool = false,
    verify_memory: ?S = null,
    contracts: ?S = null,
    instrument: ?@import("instrument.zig").Mode = null,
    report_path: ?S = null,
    testing: bool = false,
    local_counters: bool = false,
};
const Compile = *const fn (std.mem.Allocator, std.Io, S, S, ?S, Options) anyerror!void;

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
const usage =
    \\Usage: waz <command> [options]
    \\
    \\  waz build [file.waz] [-o output.wasm] [-O0..4] [--inline-limit N] [--import-symbols] [--time-report] [--verify-memory report.json [--contracts file.json]]
    \\  waz test [file.waz] [--test-filter text] [--asan|--loops|--coverage] [--strict]
    \\            [--test-no-exec] [-o output.wasm] [--hits-dir dir] [--report-dir dir]
    \\  waz check [--import-symbols] [paths...]  Validate Waz and imported WAT
    \\  waz fmt [--check] [paths...]            Format Waz files or check formatting
    \\
    \\build uses build.waz by default. CLI flags override project settings.
    \\Output defaults to waz-out/<entry>.wasm unless set by -o or setOutput.
    \\check defaults to build.waz if present. Directory checks and fmt recurse.
    \\
;

// A dependency can rely on its entry point's comptime transformations.
// Check directory roots, and also visit any disconnected import cycles.
const CheckSet = struct {
    const Item = struct {
        deps: std.ArrayList(S) = .empty,
        imported: bool = false,
        reached: bool = false,
    };
    a: std.mem.Allocator,
    items: std.StringHashMapUnmanaged(Item) = .empty,
    fn add(set: *CheckSet, scratch: std.mem.Allocator, path: S, source: S) !void {
        const file = try std.fs.path.resolveAlloc(set.a, &.{path});
        var loc = ast.Location{};
        const root = ast.parse(scratch, source, file, &loc) catch |err| {
            loc.report(err);
            return error.Diagnosed;
        };
        var item = Item{};
        for (root.children()) |id| {
            const tok = root.get(id).importPath() orelse continue;
            if (std.mem.endsWith(u8, tok, ".waz\"")) {
                const dep = try std.fs.path.resolveAlloc(set.a, &.{ std.fs.path.dirname(file) orelse ".", tok[1 .. tok.len - 1] });
                try item.deps.append(set.a, dep);
            }
        }
        try set.items.put(set.a, file, item);
    }
    fn check(set: *CheckSet, r: *Runner) !void {
        var it = set.items.valueIterator();
        while (it.next()) |node| for (node.deps.items) |key| if (set.items.getPtr(key)) |child| {
            child.imported = true;
        };
        var queue: std.ArrayList(S) = .empty;
        for ([_]bool{ false, true }) |imported| {
            var entries = set.items.iterator();
            while (entries.next()) |e| {
                const node = e.value_ptr;
                if (node.reached or node.imported != imported) continue;
                r.visit(e.key_ptr.*);
                try queue.append(set.a, e.key_ptr.*);
                while (queue.pop()) |key| {
                    const child = set.items.getPtr(key) orelse continue;
                    if (child.reached) continue;
                    child.reached = true;
                    try queue.appendSlice(set.a, child.deps.items);
                }
            }
        }
    }
};
const Runner = struct {
    pending: ?*CheckSet = null,
    io: std.Io,
    mode: Mode,
    output: ?S = null,
    options: Options = .{},
    compile: Compile,
    failed: bool = false,

    fn file(r: *Runner, path: S, permissions: std.Io.File.Permissions) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try Dir.cwd().readFileAlloc(r.io, path, a, .limited(8 * 1024 * 1024));
        if (std.mem.findScalar(u8, source, 0) != null) return error.UnexpectedNul;
        if (r.pending) |set| {
            if (eq(std.fs.path.basename(path), "build.waz")) {
                _ = try Project.parse(a, r.io, path, source);
                return;
            }
            return set.add(a, path, source);
        }
        if (r.mode == .build or r.mode == .check) {
            var options = r.options;
            // Direct builds and recursive checks may start outside the
            // directory containing a project's named imports.
            var project: Project = undefined;
            // A nested example can have its own named imports. Keep the
            // selected manifest for its entry point, even in a subdirectory.
            if (options.project == null or (r.mode == .check and !eq(path, options.project.?.root))) {
                if (std.fs.path.dirname(path)) |dir| {
                    const manifest = try std.fs.path.join(a, &.{ dir, "build.waz" });
                    const code = Dir.cwd().readFileAlloc(r.io, manifest, a, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
                        error.FileNotFound => null,
                        else => return err,
                    };
                    if (code) |text| {
                        project = try Project.parse(a, r.io, manifest, text);
                        options.project = &project;
                    }
                }
            }
            if (r.mode == .check) {
                if (options.project) |proj| if (proj.test_root) |test_root| {
                    if (eq(try std.fs.path.resolveAlloc(a, &.{path}), test_root)) {
                        options.testing = true;
                        if (proj.instrumentation != null) options.instrument = .unit;
                    }
                };
            }
            try r.compile(a, r.io, path, source, r.output, options);
            return;
        }
        var loc = ast.Location{};
        const root = ast.parse(a, source, path, &loc) catch |err| {
            loc.report(err);
            return error.Diagnosed;
        };
        const text = try formatter.render(a, root, source);
        if (eq(text, source)) return;
        if (r.mode == .fmt_check) {
            r.failed = true;
        } else {
            var tmp = try Dir.cwd().createFileAtomic(r.io, path, .{ .replace = true, .permissions = permissions });
            defer tmp.deinit(r.io);
            try tmp.file.writeStreamingAll(r.io, text);
            if (@import("builtin").os.tag == .windows) {
                // Windows can reject directory-relative renames in a sandbox.
                // Replace the same-directory temporary file by path instead.
                const base = std.fmt.hex(tmp.file_basename_hex);
                const from = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", &base });
                const old = try std.unicode.wtf8ToWtf16LeAllocZ(a, from);
                const new = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
                tmp.file.close(r.io);
                tmp.file_open = false;
                if (MoveFileExW(old, new, 1) == 0) return error.ReplaceFailed;
                tmp.file_exists = false;
            } else try tmp.replace(r.io);
        }
        std.debug.print("{s}\n", .{path});
    }
    fn visit(r: *Runner, path: S) void {
        r.walk(path) catch |err| {
            r.failed = true;
            if (err != error.Diagnosed) std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
        };
    }
    fn walk(r: *Runner, path: S) !void {
        const stat = try Dir.cwd().statFile(r.io, path, .{ .follow_symlinks = false });
        if (stat.kind == .file) {
            if (!std.mem.endsWith(u8, path, ".waz")) return error.ExpectedWazSource;
            return r.file(path, stat.permissions);
        }
        if (stat.kind != .directory or r.mode == .build) return error.ExpectedWazSource;
        var dir = try Dir.cwd().openDir(r.io, path, .{ .iterate = true });
        defer dir.close(r.io);
        var it = dir.iterate();
        while (try it.next(r.io)) |entry| {
            const n = entry.name;
            if (entry.kind == .directory) {
                if (n[0] == '.' or eq(n, "zig-pkg") or eq(n, "zig-out") or eq(n, "waz-out") or eq(n, "node_modules")) continue;
            } else if (entry.kind != .file or !std.mem.endsWith(u8, n, ".waz")) continue;
            const child = try std.fs.path.join(std.heap.page_allocator, &.{ path, n });
            defer std.heap.page_allocator.free(child);
            r.visit(child);
        }
    }
};
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) i32;

pub fn run(init: std.process.Init, compile: Compile) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2 or eq(args[1], "--help") or eq(args[1], "-h") or (args.len == 3 and eq(args[2], "--help"))) {
        std.debug.print("{s}", .{usage});
        return 0;
    }
    if (eq(args[1], "test")) {
        if (!@hasDecl(@import("root"), "native_backend")) return error.NativeRequired;
        return @import("test_runner.zig").run(init, args[2..], compile);
    }
    const mode: Mode = if (eq(args[1], "build")) .build else if (eq(args[1], "fmt")) .fmt else if (eq(args[1], "check")) .check else return error.InvalidArguments;
    var r = Runner{ .mode = mode, .io = init.io, .compile = compile };
    var paths: std.ArrayList(S) = .empty;
    var explicit_level = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-o") and mode == .build and r.output == null and i + 1 < args.len) {
            i += 1;
            r.output = args[i];
        } else if (mode == .build and arg.len == 3 and eq(arg[0..2], "-O") and arg[2] >= '0' and arg[2] <= '4') {
            explicit_level = true;
            r.options.level = arg[2] - '0';
        } else if (mode == .build and eq(arg, "--inline-limit") and i + 1 < args.len) {
            i += 1;
            r.options.inline_limit = try std.fmt.parseInt(u32, args[i], 10);
        } else if ((mode == .build or mode == .check) and eq(arg, "--import-symbols")) {
            r.options.import_symbols = true;
        } else if (mode == .build and eq(arg, "--time-report")) {
            r.options.time_report = true;
        } else if (mode == .build and eq(arg, "--verify-memory") and i + 1 < args.len) {
            i += 1;
            if (!std.mem.endsWith(u8, args[i], ".json")) return error.InvalidArguments;
            r.options.verify_memory = args[i];
        } else if (mode == .build and eq(arg, "--contracts") and i + 1 < args.len) {
            i += 1;
            r.options.contracts = args[i];
        } else if (eq(arg, "--check") and mode == .fmt) {
            r.mode = .fmt_check;
        } else if (std.mem.startsWith(u8, arg, "-")) return error.InvalidArguments else try paths.append(a, arg);
    }
    if (r.options.contracts != null and r.options.verify_memory == null) return error.InvalidArguments;
    if (mode == .build or mode == .check) {
        if (mode == .build and paths.items.len > 1) return error.InvalidArguments;
        const explicit = paths.items.len == 1 and eq(std.fs.path.basename(paths.items[0]), "build.waz");
        const manifest = if (explicit) paths.items[0] else "build.waz";
        const source = Dir.cwd().readFileAlloc(init.io, manifest, a, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => if (explicit or (mode == .build and paths.items.len == 0)) return error.MissingBuildFile else null,
            else => return err,
        };
        if (source) |code| {
            const project = try a.create(Project);
            project.* = try Project.parse(a, init.io, manifest, code);
            if (explicit or paths.items.len == 0) {
                paths.clearRetainingCapacity();
                try paths.append(a, project.root);
            }
            if (mode == .check or eq(try std.fs.path.resolveAlloc(a, &.{paths.items[0]}), project.root)) {
                r.options.project = project;
                if (!explicit_level) r.options.level = project.level;
                if (r.options.inline_limit == null) r.options.inline_limit = project.inline_limit;
                if (mode == .build and r.output == null) r.output = project.output;
            }
        }
    }
    if (@hasDecl(@import("root"), "native_backend") and mode == .build and r.options.level >= 2) {
        const dir = try std.process.executableDirPathAlloc(init.io, a);
        const argv = try a.alloc(S, args.len);
        argv[0] = try std.fs.path.join(a, &.{ dir, if (@import("builtin").os.tag == .windows) "waz-opt.exe" else "waz-opt" });
        @memcpy(argv[1..], args[1..]);
        var child = std.process.spawn(init.io, .{ .argv = argv }) catch |err| {
            std.debug.print("cannot launch waz-opt ({s}). Run zig build -Dwith-binaryen=true in the Waz directory.\n", .{@errorName(err)});
            return error.Diagnosed;
        };
        return switch (try child.wait(init.io)) {
            .exited => |code| code,
            else => 1,
        };
    }
    if (mode == .build) {
        if (paths.items.len != 1 or !std.mem.endsWith(u8, paths.items[0], ".waz")) return error.InvalidArguments;
        if (r.output == null) {
            const base = if (r.options.project) |project| project.base else "";
            r.output = try defaultOutput(a, base, paths.items[0]);
        }
        if (!std.mem.endsWith(u8, r.output.?, ".wasm")) return error.InvalidArguments;
    }
    var checks = CheckSet{ .a = a };
    if (mode == .check) r.pending = &checks;
    if (paths.items.len == 0) r.visit(".") else for (paths.items) |path| r.visit(path);
    r.pending = null;
    try checks.check(&r);
    return @intFromBool(r.failed);
}
fn defaultOutput(a: std.mem.Allocator, base: S, entry: S) !S {
    const filename = try std.mem.concat(a, u8, &.{ std.fs.path.stem(entry), ".wasm" });
    defer a.free(filename);
    return std.fs.path.join(a, &.{ base, "waz-out", filename });
}

test "default output uses the entry basename under the project or working directory" {
    const a = std.testing.allocator;
    const standalone = try defaultOutput(a, "", "src/main.waz");
    defer a.free(standalone);
    try std.testing.expectEqualStrings("waz-out" ++ std.fs.path.sep_str ++ "main.wasm", standalone);
    const project = try defaultOutput(a, "demo", "demo/src/image.core.waz");
    defer a.free(project);
    try std.testing.expectEqualStrings("demo" ++ std.fs.path.sep_str ++ "waz-out" ++ std.fs.path.sep_str ++ "image.core.wasm", project);
}

pub fn main(init: std.process.Init, compile: Compile) void {
    const status = run(init, compile) catch |err| {
        if (err == error.Diagnosed) std.process.exit(1);
        std.debug.print("waz: {s}\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    if (status != 0) std.process.exit(status);
}
test {
    _ = formatter;
}
