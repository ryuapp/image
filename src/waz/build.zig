const std = @import("std");

pub fn build(b: *std.Build) !void {
    const local = b.option([]const u8, "binaryen", "Binaryen install directory");
    const with_binaryen = b.option(bool, "with-binaryen", "Build the optimizing backend") orelse (local != null);
    const target = b.standardTargetOptions(.{ .default_target = if (local != null and @import("builtin").os.tag == .windows) .{ .abi = .msvc } else .{} });
    const optimize = b.standardOptimizeOption(.{});
    const image = b.step("prove-image", "Check image arithmetic and resampling proofs");
    const resize = b.step("prove-resize", "Prove resampling identities and rounding bounds");
    inline for (.{
        .{ "src/proof_resample.zig", "resample" },
        .{ "src/proof_image.zig", "image math " },
    }, 0..) |suite, index| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{ .root_source_file = b.path(suite[0]), .target = target, .optimize = optimize }),
            .filters = &.{suite[1]},
        });
        const run_proofs = b.addRunArtifact(tests);
        run_proofs.setCwd(b.path("."));
        // Always read the current WAT fragments and run the proof checks.
        run_proofs.has_side_effects = true;
        if (index == 0) resize.dependOn(&run_proofs.step);
        image.dependOn(&run_proofs.step);
    }
    const dev = b.createModule(.{ .root_source_file = b.path("src/native.zig"), .target = target, .optimize = optimize, .strip = if (optimize == .fast) true else null });
    const runtime = switch (target.result.os.tag) {
        .windows => if (target.result.cpu.arch == .x86_64) b.lazyDependency("wasmtime_x86_64_windows", .{}) else return error.UnsupportedTarget,
        .linux => switch (target.result.cpu.arch) {
            .x86_64 => b.lazyDependency("wasmtime_x86_64_linux", .{}),
            .aarch64 => b.lazyDependency("wasmtime_aarch64_linux", .{}),
            else => return error.UnsupportedTarget,
        },
        .macos => if (target.result.cpu.arch == .aarch64) b.lazyDependency("wasmtime_aarch64_macos", .{}) else return error.UnsupportedTarget,
        else => return error.UnsupportedTarget,
    } orelse return;
    try linkWasmtime(b, dev, runtime, target);
    const exe = b.addExecutable(.{ .name = "waz", .root_module = dev });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Compile a Waz program").dependOn(&run.step);
    const test_step = b.step("test", "Run compiler tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dev })).step);
    if (!with_binaryen) return;
    const root = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true, .strip = if (optimize == .fast) true else null });
    try linkWasmtime(b, root, runtime, target);
    const api = if (local) |dir| blk: {
        const prefix: std.Build.LazyPath = .{ .cwd_relative = b.pathResolve(&.{dir}) };
        if (target.result.os.tag == .windows) {
            root.addObjectFile(prefix.path(b, "lib/binaryen.lib"));
        } else {
            root.addLibraryPath(prefix.path(b, "lib"));
            root.linkSystemLibrary("binaryen", .{});
        }
        break :blk prefix.path(b, "include/binaryen-c.h");
    } else blk: {
        const dep = b.lazyDependency("binaryen", .{}) orelse return;
        root.linkLibrary(try binaryen(b, dep, target));
        break :blk dep.path("src/binaryen-c.h");
    };
    const header = b.addTranslateC(.{ .root_source_file = api, .target = target, .optimize = optimize });
    root.addImport("binaryen", header.createModule());
    b.installArtifact(b.addExecutable(.{ .name = "waz-opt", .root_module = root }));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
}

fn binaryen(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget) !*std.Build.Step.Compile {
    const msvc = target.result.abi == .msvc;
    const m = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = if (msvc) true else null, .link_libcpp = !msvc });
    if (msvc) {
        m.addCMacro("_CRT_SECURE_NO_WARNINGS", "1");
        m.linkSystemLibrary("libcpmt", .{});
    }
    const io = b.graph.io;
    const dir = dep.builder.root.root_dir.handle;
    const generated = b.addWriteFiles();
    _ = generated.add("config.h", "#define PROJECT_VERSION \"133\"\n");
    m.addIncludePath(generated.getDirectory());
    m.addIncludePath(dep.path("src"));
    m.addIncludePath(dep.path("third_party/FP16/include"));

    // Use the library sources only. The optional outlining pass requires LLVM.
    const common = [_][]const u8{ "-std=c++20", "-fno-rtti", "-DSKIP_OUTLINING", "-DNDEBUG", "-O1" };
    const flags: []const []const u8 = if (msvc) &(common ++ .{"-Wno-unused-command-line-argument"}) else &common;
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(b.allocator, "src/binaryen-c.cpp");
    for ([_][]const u8{ "ir", "asmjs", "cfg", "emscripten-optimizer", "interpreter", "passes", "parser", "support", "wasm", "analysis" }) |sub| {
        const path = b.fmt("src/{s}", .{sub});
        var folder = try dir.openDir(io, path, .{ .iterate = true });
        defer folder.close(io);
        var it = folder.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".cpp")) continue;
            if (std.mem.startsWith(u8, entry.name, "suffix_tree") or std.mem.eql(u8, entry.name, "Outlining.cpp") or std.mem.eql(u8, entry.name, "hash-stringify-walker.cpp")) continue;
            try files.append(b.allocator, b.fmt("{s}/{s}", .{ path, entry.name }));
        }
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    m.addCSourceFiles(.{ .root = dep.path(""), .files = files.items, .flags = flags });

    // Fill in Binaryen's upstream template with the null-terminated intrinsic WAT.
    const wat = try dir.readFileAlloc(io, "src/passes/wasm-intrinsics.wat", b.allocator, .limited(1024 * 1024));
    const template = try dir.readFileAlloc(io, "src/passes/WasmIntrinsics.cpp.in", b.allocator, .limited(4096));
    var data: std.Io.Writer.Allocating = .init(b.allocator);
    for (wat) |byte| try data.writer.print("{d},", .{byte});
    try data.writer.writeByte('0');
    const cpp = try std.mem.replaceOwned(u8, b.allocator, template, "@WASM_INTRINSICS_EMBED@", data.written());
    m.addCSourceFile(.{ .file = generated.add("WasmIntrinsics.cpp", cpp), .flags = flags });
    return b.addLibrary(.{ .name = "binaryen", .root_module = m });
}

fn linkWasmtime(b: *std.Build, m: *std.Build.Module, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget) !void {
    m.link_libc = true;
    const mingw = target.result.os.tag == .windows and target.result.abi == .gnu;
    if (mingw) {
        const sdk = try std.zig.WindowsSdk.find(b.allocator, b.graph.io, target.result.cpu.arch, &b.graph.environ_map);
        const dir = sdk.msvc_lib_dir orelse return error.MissingMsvc;
        // Wasmtime needs MSVC RTTI and floating-point support. Linking all
        // of libcmt would introduce a second TLS implementation.
        for ([_][]const u8{ "std_type_info_static.obj", "fltused.obj", "delete_scalar_size.obj", "delete_scalar.obj" }) |name| {
            const extract = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "p" });
            extract.addFileArg(.{ .cwd_relative = b.pathJoin(&.{ dir, "libcmt.lib" }) });
            extract.addArg(name);
            m.addObjectFile(extract.captureStdOut(.{ .basename = name }));
        }
    }
    m.addIncludePath(dep.path("include"));
    const flags = [_][]const u8{ "-std=c11", "-DLIBWASM_STATIC" };
    m.addCSourceFile(.{ .file = b.path("runtime/bridge.c"), .flags = if (mingw) &(flags ++ .{"-fms-extensions"}) else &flags });
    if (target.result.os.tag == .windows)
        m.addLibraryPath(dep.path("lib"))
    else
        m.addObjectFile(dep.path("lib/libwasmtime.a"));
    switch (target.result.os.tag) {
        .windows => for ([_][]const u8{ "ws2_32", "advapi32", "userenv", "ntdll", "shell32", "ole32", "bcrypt" }) |lib| m.linkSystemLibrary(lib, .{}),
        .linux => for ([_][]const u8{ "pthread", "dl", "m", "unwind" }) |lib| m.linkSystemLibrary(lib, .{}),
        .macos => {
            m.linkFramework("CoreFoundation", .{});
            m.linkFramework("Security", .{});
        },
        else => unreachable,
    }
}
