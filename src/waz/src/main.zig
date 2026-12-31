const std = @import("std");
const c = @import("binaryen");
const S = []const u8;
const Z = [:0]const u8;
const Module = c.BinaryenModuleRef;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

const ast = @import("ast.zig");
const R = ast.Ref;

const Linker = @import("modules.zig").Linker;
const lower = @import("lower.zig");
const Ty = @import("ir.zig").Ty;
const sema = @import("sema.zig");
const Function = sema.Function;
const Names = std.StringHashMapUnmanaged(S);
const Unit = @import("graph.zig").Unit;
const Graph = @import("graph.zig").Graph;
const Project = @import("expand.zig").Project;
const Compiler = struct {
    analysis: sema.Sema = undefined,
    project: ?*const Project = null,
    preserved: std.StringHashMapUnmanaged(Z) = .empty,
    signatures: std.StringHashMapUnmanaged(Function) = .empty,

    last: ?i96 = null,
    import_symbols: bool = false,
    a: A,
    io: std.Io,
    path: S,
    source: S,
    location: ast.Location = .{},
    m: Module,
    fn report(self: *Compiler, label: S) void {
        const last = self.last orelse return;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        std.debug.print("{s}: {d} ms\n", .{ label, @divTrunc(now - last, 1000000) });
        self.last = now;
    }
    fn z(self: *Compiler, name: S) !Z {
        return self.a.dupeSentinel(u8, name, 0);
    }
    fn register(self: *Compiler, name: S, ex: c.BinaryenExportRef) !void {
        const target = try self.z(std.mem.span(c.BinaryenExportGetValue(ex)));
        const kind = c.BinaryenExportGetKind(ex);
        if (kind == c.BinaryenExternalMemory()) {
            if (c.BinaryenMemoryIs64(self.m, target)) return error.Memory64Unsupported;
            try self.analysis.memory(name, target, c.BinaryenMemoryGetInitial(self.m, target));
            return;
        }
        if (kind != c.BinaryenExternalFunction()) return;
        if (self.signatures.get(target)) |signature| return self.analysis.bind(name, signature);
        const f = c.BinaryenGetFunction(self.m, target) orelse return error.MissingFunction;
        // Waz calls have a single result. Multi-value WAT exports still
        // link and can be forwarded without a Waz call signature.
        if (c.BinaryenTypeArity(c.BinaryenFunctionGetResults(f)) > 1) return;
        const p = c.BinaryenFunctionGetParams(f);
        const types = try self.a.alloc(c.BinaryenType, c.BinaryenTypeArity(p));
        if (types.len > 0) c.BinaryenTypeExpand(p, types.ptr);
        const params = try self.a.alloc(Ty, types.len);
        for (types, 0..) |t, i| params[i] = Ty.basic(try lower.fromType(t));
        try self.analysis.bind(name, .{ .name = target, .params = params, .result = Ty.basic(try lower.fromType(c.BinaryenFunctionGetResults(f))) });
    }

    fn isInternal(key: S, g: *Graph) bool {
        for (g.order.items) |dep| if (dep.prefix.len != 0 and std.mem.startsWith(u8, key, dep.prefix)) return true;
        return false;
    }
    fn declarations(self: *Compiler) !void {
        const a = self.a;
        var graph = Graph{ .location = &self.location, .project = self.project, .plan = Plan.init(a, self.io, self.path) };
        _ = try graph.prepare(self.path, self.source);
        self.report("comptime");
        var link = Linker{ .a = a };

        for (graph.order.items) |u| {
            // WAT can refer to siblings in the importing file. Keep aliases
            // scoped so independent dependency graphs may reuse a name.
            var scope: Names = .empty;
            if (u.parent) |parent| scope = try parent.names.clone(a);
            var deps = u.names.iterator();
            while (deps.next()) |e| try scope.put(a, e.key_ptr.*, e.value_ptr.*);
            if (u.wat) {
                try link.add(try graph.plan.renderWat(u.prefix), u.prefix, &scope);
                continue;
            }
            if (try graph.plan.source(u.prefix)) |text| try link.add(text, u.prefix, &scope);
            for (u.regions.items) |region| {
                try link.fields.print(a, "(memory ${s} {d} {d})\n", .{ region.target, region.lo, region.hi });
            }
            for (u.symbols.values()) |sym| {
                if (sym.target == .memory and sym.exposed(u)) {
                    try link.fields.print(a, "(export \"{s}{s}\" (memory ${s}))\n", .{ u.prefix, sym.node.text(), sym.target.memory });
                }
            }
        }
        self.report("WAT modules");
        const host_imports = self.import_symbols or (if (self.project) |project| project.import_symbols else false);
        self.m = try link.finish(host_imports);
        c.BinaryenModuleSetFeatures(self.m, c.BinaryenFeatureAll());
        for (graph.order.items) |u| {
            if (u.wat) continue;
            self.analysis = .{ .a = self.a, .prefix = u.prefix };
            self.path = u.path;
            self.analysis.bindings = u.bindings;
            try self.bindImports(u, &graph);
            for (u.symbols.values()) |sym| {
                if (sym.target != .function or sym.node.tag() != .function) continue;
                sym.node.mark();
                try self.analysis.declare(sym.node);
            }
            // Function aliases use the original signature, including pointer regions.
            for (u.symbols.values()) |sym| {
                if (sym.target == .function and sym.node.tag() == .binding) {
                    try self.analysis.bind(sym.node.text(), self.analysis.funcs.get(sym.target.function).?);
                }
            }
            for (u.symbols.values()) |sym| {
                if (sym.target == .function and sym.node.tag() == .function) try self.function(sym.node, sym.exposed(u));
            }
            for (u.symbols.values()) |sym| {
                if (sym.target != .function or sym.node.tag() != .binding or !sym.exposed(u)) continue;
                const f = self.analysis.funcs.get(sym.target.function).?;
                try self.exportFunction(sym.node.text(), f);
            }
        }
    }
    fn bindImports(self: *Compiler, u: *Unit, graph: *Graph) !void {
        const a = self.a;
        var namespaces = u.names;
        const Forward = struct { target: Z, name: Z, kind: c.BinaryenExternalKind };
        var forwards: std.ArrayList(Forward) = .empty;
        for (u.symbols.values()) |sym| {
            const n = sym.node;
            const alias = n.text();
            switch (sym.target) {
                .memory => |mem| {
                    try self.analysis.memory(alias, mem, c.BinaryenMemoryGetInitial(self.m, mem));
                    self.analysis.memories.getPtr(alias).?.allocator = u.allocators.get(alias);
                },
                .external => |source| {
                    n.mark();
                    const ex = c.BinaryenGetExport(self.m, source) orelse return error.MissingExport;
                    if (n.tag() == .binding and n.at(0).id != 0 and c.BinaryenExportGetKind(ex) != c.BinaryenExternalMemory()) return error.TypeMismatch;
                    try self.register(alias, ex);
                    if (!sym.exposed(u)) continue;
                    try forwards.append(a, .{
                        .target = try self.z(std.mem.span(c.BinaryenExportGetValue(ex))),
                        .name = try self.z(try std.mem.concat(a, u8, &.{ u.prefix, alias })),
                        .kind = c.BinaryenExportGetKind(ex),
                    });
                },
                else => {},
            }
        }
        var i = c.BinaryenGetNumExports(self.m);
        while (i > 0) {
            i -= 1;
            const ex = c.BinaryenGetExportByIndex(self.m, i);
            const key = try self.z(std.mem.span(c.BinaryenExportGetName(ex)));
            if (self.analysis.memories.contains(key)) continue;
            var ns = namespaces.iterator();
            while (ns.next()) |e| {
                const prefix = e.value_ptr.*;
                if (std.mem.startsWith(u8, key, prefix)) try self.register(try std.mem.concat(a, u8, &.{ e.key_ptr.*, ".", key[prefix.len..] }), ex);
            }
            if (u.prefix.len == 0 and key.len != 0 and key[0] == 'm' and isInternal(key, graph)) c.BinaryenRemoveExport(self.m, key);
        }
        for (forwards.items) |f| {
            if (c.BinaryenGetExport(self.m, f.name) != null) return error.DuplicateExport;
            if (f.kind == c.BinaryenExternalFunction()) _ = c.BinaryenAddFunctionExport(self.m, f.target, f.name) else if (f.kind == c.BinaryenExternalGlobal()) _ = c.BinaryenAddGlobalExport(self.m, f.target, f.name) else if (f.kind == c.BinaryenExternalMemory()) _ = c.BinaryenAddMemoryExport(self.m, f.target, f.name) else return error.UnsupportedExport;
        }
    }
    fn function(self: *Compiler, n: R, public: bool) !void {
        const name = n.text();
        const f = self.analysis.funcs.get(name).?;
        const root = try self.analysis.function(n);
        if (f.policy == .never_inline) try self.preserved.put(self.a, f.name, f.name);
        for (self.analysis.body.code.items) |inst| {
            if (inst.op == .call and inst.op.call.prevent_inline) {
                const target = inst.op.call.name;
                try self.preserved.put(self.a, target, target);
            }
        }
        const body = try lower.lower(&self.analysis.body, self.a, self.m, root);
        const inner = f.name;
        const slots = try self.a.alloc(c.BinaryenType, self.analysis.slots.items.len);
        for (slots, self.analysis.slots.items) |*dest, t| dest.* = lower.toType(t);
        const vars = slots[f.params.len..];
        const signature = if (f.params.len == 0) c.BinaryenTypeNone() else c.BinaryenTypeCreate(slots.ptr, @intCast(f.params.len));
        _ = c.BinaryenAddFunction(self.m, inner, signature, lower.toType(self.analysis.result.wasm), vars.ptr, @intCast(vars.len), body);
        if (public) try self.exportFunction(name, f);
    }
    fn exportFunction(self: *Compiler, name: S, f: Function) !void {
        try f.checkExport();
        try self.signatures.put(self.a, f.name, f);
        const key = try self.z(try std.mem.concat(self.a, u8, &.{ self.analysis.prefix, name }));
        if (c.BinaryenGetExport(self.m, key) != null) return error.DuplicateExport;
        _ = c.BinaryenAddFunctionExport(self.m, f.name, key);
    }
    // Only release-only WAT features outside the native reader's grammar
    // need the previous Binaryen frontend. Never silently skip verification.
    fn binaryenOnly(self: *Compiler) !void {
        try self.declarations();
        if (c.BinaryenGetNumExports(self.m) == 0) return error.NoExports;
        if (!c.BinaryenModuleValidate(self.m)) return error.ValidationFailed;
    }
    fn validate(self: *Compiler) !void {
        try self.load(.{ .project = self.project, .import_symbols = self.import_symbols, .level = 3 });
    }
    fn load(self: *Compiler, options: cli.Options) !void {
        var kept: std.ArrayList(u32) = .empty;
        const bytes = @import("native.zig").buildModule(self.a, self.io, self.path, self.source, options, .{ .location = &self.location, .preserved = &kept }) catch |err| switch (err) {
            error.UnsupportedField, error.LinearBlockUnsupported, error.UnsupportedInstruction, error.UnknownOpcode => {
                if (options.verify_memory != null or options.level < 2) return err;
                return self.binaryenOnly();
            },
            else => return err,
        };
        self.m = c.BinaryenModuleReadWithFeatures(@ptrCast(@constCast(bytes.ptr)), bytes.len, c.BinaryenFeatureAll()) orelse return error.InvalidWasm;
        c.BinaryenModuleSetFeatures(self.m, c.BinaryenFeatureAll());
        if (!c.BinaryenModuleValidate(self.m)) return error.ValidationFailed;
        for (kept.items) |index| {
            const func = c.BinaryenGetFunctionByIndex(self.m, index) orelse return error.UnknownFunction;
            const target = std.mem.span(c.BinaryenFunctionGetName(func) orelse return error.UnknownFunction);
            try self.preserved.put(self.a, target, target);
        }
    }
    fn optimize(self: *Compiler, options: cli.Options) !void {
        c.BinaryenSetOptimizeLevel(@intCast(options.level));
        if (options.inline_limit) |size| c.BinaryenSetAlwaysInlineMaxSize(size);
        // Binaryen marks each callee before running its normal optimizer.
        var it = self.preserved.valueIterator();
        while (it.next()) |target| {
            defer c.BinaryenClearPassArguments();
            c.BinaryenSetPassArgument("no-inline", target.*.ptr);
            var passes = [_][*c]const u8{"no-inline"};
            c.BinaryenModuleRunPasses(self.m, &passes, 1);
        }
        c.BinaryenModuleOptimize(self.m);
        if (!c.BinaryenModuleValidate(self.m)) return error.ValidationFailed;
    }
};

const Plan = @import("expand.zig").Plan;
const cli = @import("cli.zig");
pub fn main(init: std.process.Init) void {
    cli.main(init, compileSource);
}
fn compileSource(a: A, io: std.Io, path: S, source: S, output: ?S, options: cli.Options) !void {
    var compiler = Compiler{ .project = options.project, .import_symbols = options.import_symbols, .a = a, .io = io, .path = path, .source = source, .location = .{ .path = path, .source = source }, .m = null };
    defer if (compiler.m != null) c.BinaryenModuleDispose(compiler.m);
    if (options.time_report) compiler.last = std.Io.Clock.awake.now(io).nanoseconds;
    compiler.load(options) catch |err| {
        compiler.location.report(err);
        return error.Diagnosed;
    };
    const dest = output orelse return;
    compiler.report("link and validate");
    try compiler.optimize(options);
    compiler.report("Binaryen optimize and validate");
    const out = c.BinaryenModuleAllocateAndWrite(compiler.m, null);
    const ptr = out.binary orelse return error.EmitFailed;
    defer std.c.free(ptr);
    const bytes: [*]const u8 = @ptrCast(ptr);
    const wasm = bytes[0..out.binaryBytes];
    // Avoid triggering file watchers again when a rebuild emits identical bytes.
    if (Dir.cwd().readFileAlloc(io, dest, a, .limited(wasm.len + 1))) |previous| {
        defer a.free(previous);
        if (eq(previous, wasm)) return;
    } else |_| {}
    if (std.fs.path.dirname(dest)) |dir| try Dir.cwd().createDirPath(io, dir);
    try Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = wasm });
    compiler.report("emit");
}
test {
    _ = cli;
}

fn verify(source: S) !void {
    return verifyResult(source, null);
}
fn verifyResult(source: S, expected: ?i32) !void {
    try verifySource(source, expected, false);
}
fn verifyExample(source: S, expected: ?i32) !void {
    try verifySource(source, expected, true);
}
fn verifySource(source: S, expected: ?i32, example: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cc = Compiler{ .a = arena.allocator(), .io = std.testing.io, .path = "examples/test.waz", .source = source, .location = .{ .path = "examples/test.waz", .source = source }, .m = null };
    var project: Project = undefined;
    if (example) {
        const path = "examples/build.waz";
        const file = try Dir.cwd().readFileAlloc(std.testing.io, path, cc.a, .limited(65536));
        project = try Project.parse(cc.a, std.testing.io, path, file);
        cc.project = &project;
    }
    defer if (cc.m != null) c.BinaryenModuleDispose(cc.m);
    try cc.validate();
    const native = try @import("native.zig").buildBytes(cc.a, cc.io, cc.path, source, .{ .project = cc.project });
    const dev = c.BinaryenModuleReadWithFeatures(@ptrCast(@constCast(native.ptr)), native.len, c.BinaryenFeatureAll()) orelse return error.InvalidWasm;
    defer c.BinaryenModuleDispose(dev);
    try std.testing.expect(c.BinaryenModuleValidate(dev));
    try cc.optimize(.{});
    try std.testing.expectEqual(@as(u32, 1), c.BinaryenGetNumExports(cc.m));
    for ([_]Module{ dev, cc.m }) |mod| if (expected) |value| {
        // Interpret both backends. A bad result traps in the start function.
        const ex = c.BinaryenGetExport(mod, "run") orelse return error.MissingExport;
        const call = c.BinaryenCall(mod, c.BinaryenExportGetValue(ex), null, 0, c.BinaryenTypeInt32());
        const mismatch = c.BinaryenBinary(mod, c.BinaryenNeInt32(), call, c.BinaryenConst(mod, c.BinaryenLiteralInt32(value)));
        const assert = c.BinaryenIf(mod, mismatch, c.BinaryenUnreachable(mod), null);
        const start = c.BinaryenAddFunction(mod, "__check", c.BinaryenTypeNone(), c.BinaryenTypeNone(), null, 0, assert);
        c.BinaryenSetStart(mod, start);
        try std.testing.expect(c.BinaryenModuleValidate(mod));
        c.BinaryenModuleInterpret(mod);
    };
    const out = c.BinaryenModuleAllocateAndWrite(cc.m, null);
    defer std.c.free(out.binary);
    const bytes: [*]const u8 = @ptrCast(out.binary.?);
    try std.testing.expectEqualSlices(u8, "\x00asm", bytes[0..4]);
}

test "WAT imports, aliases, inline WAT and private functions" {
    try verify(
        \\import { twice as double } from "./math.wat"
        \\fn add(x:i32):i32 { return wat { (i32.add (local.get $x) (i32.const 1)) } }
        \\export fn answer(x:i32):i32 { const t=add(x); return double(t) }
    );
}

test "function signatures are checked before lowering a call" {
    try std.testing.expectError(error.TypeMismatch, verify(
        \\import { twice } from "./math.wat"
        \\export fn bad(x:i64):i32 { return twice(x) }
    ));
    try std.testing.expectError(error.MissingExport, verify(
        \\import { absent } from "./math.wat"
    ));
}

test "typed locals, nested expressions and SIMD" {
    try verify("export fn f(x:f64):f64 { const n:f64 = -1.5; return x * (n + 3.0) }");
    try verify("export fn f(x:v128):v128 { return wat { (i32x4.add (local.get $x) (local.get $x)) } }");
    try std.testing.expectError(error.DuplicateLocal, verify("export fn f(x:i32):i32 { const x = 3; return x }"));
    try std.testing.expectError(error.UnknownName, verify("export fn f():i32 {return missing}"));
}

test "namespaced WAT imports with overlapping names" {
    try verifyResult(
        \\const a = @import("./math.wat");
        \\const b = @import("./other.wat");
        \\export fn run():i32 { return a.twice(5) + b.twice(6); }
    , 22);
    try std.testing.expectError(error.DuplicateModule, verify(
        \\const a = @import("./math.wat");
        \\const a = @import("./other.wat");
    ));
}
test "nested loops, break, continue, else and early return" {
    try verifyResult(
        \\export fn run():i32 {
        \\  var i = 0;
        \\  var total = 0;
        \\  while(i < 4) {
        \\    i = i + 1;
        \\    if(i == 2){continue;}
        \\    var j = 0;
        \\    while(j < 5) {
        \\      j = j + 1;
        \\      if(j > 2) {break;} else {total = total + i;}
        \\    }
        \\  }
        \\  if(total != 16){return 0;} else if (i >= 4) {return total;} else {return -1;}
        \\}
    , 16);
    try std.testing.expectError(error.ImmutableLocal, verify("export fn f(){ const n=1; n=3; }"));
    try std.testing.expectError(error.OutsideLoop, verify("export fn f(){break;}"));
    try std.testing.expectError(error.UnknownName, verify("export fn f():i32{if(1){const x=1;} return x;}"));
    try std.testing.expectError(error.MissingReturn, verify("export fn f():i32{if(0){return 1;}}"));
}
test "memory visibility follows function visibility" {
    try verify(
        \\const scratch = @memory(0);
        \\pub const data = @memory(1, 2);
        \\export const output: Memory = @memory(1 + 1, 4);
    );
    try verify(
        \\const banks = @import("lib/banks.waz");
        \\export const memory = banks.left;
    );
    try verifyResult(
        \\const banks = @import("lib/banks.waz");
        \\export fn run(): i32 {
        \\    const ptr: *addrspace(banks.right) u8 = @ptrFromInt(0);
        \\    ptr.* = 42;
        \\    return ptr.*;
        \\}
    , 42);
}

test "member aliases share memory and preserve function signatures" {
    try verifyResult(
        \\const core = @import("provider.wat");
        \\pub const pixels = core.memory;
        \\const twice = core.double;
        \\export fn run(): i32 {
        \\    const p: *addrspace(pixels) u8 = @ptrFromInt(0);
        \\    const q: *addrspace(core.memory) u8 = @ptrFromInt(0);
        \\    p.* = 21;
        \\    return twice(q.*);
        \\}
    , 42);
    try verify(
        \\const core = @import("provider.wat");
        \\pub const pixels = core.memory;
        \\export const memory = core.memory;
    );
    try std.testing.expectError(error.DuplicateExport, verify(
        \\const core = @import("provider.wat");
        \\pub const pixels = core.memory;
        \\export const pixels = core.double;
    ));
}

test "comptime and runtime references resolve forward memory aliases to one region" {
    try verifyResult(
        \\const b = buffer.Buffer(pixels, 0);
        \\export fn run(): i32 {
        \\    const p: *addrspace(banks.left) u8 = @ptrFromInt(0);
        \\    b.put(42);
        \\    return b.read(p);
        \\}
        \\pub const pixels: Memory = source;
        \\const source = banks.left;
        \\const banks = @import("lib/banks.waz");
        \\const buffer = @import("lib/buffer.waz");
    , 42);
    try verifyResult(
        \\comptime { std.debug.assert(pixels == data); }
        \\const data = pixels;
        \\const pixels = @memory(1);
        \\const b = buffer.Buffer(data, 0);
        \\const buffer = @import("lib/buffer.waz");
        \\const std = @import("std");
        \\export fn run(): i32 {
        \\    const p: *addrspace(pixels) u8 = @ptrFromInt(0);
        \\    p.* = 42;
        \\    return b.get();
        \\}
    , 42);
}

test "re-export aliases of imported and local declarations without exporting intermediates" {
    try verify(
        \\export const memory = pixels;
        \\pub const pixels = banks.left;
        \\const banks = @import("lib/banks.waz");
    );
    try verify("const data = @memory(1); pub const pixels = data; export const memory = pixels;");
    try verifyResult(
        \\export const run = answer;
        \\const answer = calculate;
        \\fn calculate(): i32 { return twice(21); }
        \\const twice = duplicate;
        \\const duplicate = math.double;
        \\const math = @import("provider.wat");
    , 42);
    try verifyResult(
        \\const compute = add;
        \\export fn run(): i32 { return compute(20, 22); }
        \\fn add(a: i32, b: i32): i32 { return a + b; }
    , 42);
    try std.testing.expectError(error.MissingExport, verify(
        \\export const run = hidden;
        \\const hidden = state.step;
        \\const state = @import("lib/state.waz");
    ));
}

test "one namespace rejects collisions in either order including named imports" {
    const mem = "const pixels = @memory(1); ";
    const func = "fn pixels(): i32 { return 42; } ";
    const named = "import { twice as pixels } from \"math.wat\" ";
    const module = "const pixels = @import(\"math.wat\"); ";
    for ([_]S{ mem ++ func, func ++ mem, named ++ mem, func ++ named, module ++ func }) |source| {
        try std.testing.expectError(error.DuplicateDeclaration, verify(source));
    }
}

test "declaration cycles fail during resolution, independent of use" {
    try std.testing.expectError(error.DeclarationCycle, verify("const a = a;"));
    try std.testing.expectError(error.DeclarationCycle, verify("const a = b; const b = c; const c = a;"));
    try std.testing.expectError(error.DeclarationCycle, verify("const m = @memory(size); const size = m;"));
    try std.testing.expectError(error.UnknownName, verify("const a = missing;"));
    try std.testing.expectError(error.TypeMismatch, verify("const a: Memory = f; fn f() {}"));
    try std.testing.expectError(error.TypeMismatch, verify("const a: Memory = math.twice; const math = @import(\"math.wat\");"));
}

test "memory declarations require constants and valid memory32 limits" {
    try std.testing.expectError(error.Immutable, verify("var buf = @memory(1);"));
    try std.testing.expectError(error.TypeMismatch, verify("const buf: i32 = @memory(1);"));
    try std.testing.expectError(error.TypeMismatch, verify("const buf = @memory(true);"));
    try std.testing.expectError(error.Arity, verify("const buf = @memory();"));
    try std.testing.expectError(error.Arity, verify("const buf = @memory(0,1,2);"));
    try std.testing.expectError(error.InvalidMemoryLimits, verify("const buf = @memory(-1);"));
    try std.testing.expectError(error.InvalidMemoryLimits, verify("const buf = @memory(2,1);"));
    try std.testing.expectError(error.InvalidMemoryLimits, verify("const buf = @memory(1,65537);"));
    try std.testing.expectError(error.DuplicateRegion, verify("const x = @memory(1); pub const x = @memory(1);"));
}

test "pointer regions, element size, sign extension and offsets" {
    try verifyResult(
        \\const first = @memory(1); const second = @memory(1);
        \\fn get():i32 {
        \\  const values:[]addrspace(first) i16=first[0..6];
        \\  return values[2];
        \\}
        \\export fn run():i32 {
        \\  const x:[]addrspace(first) i16=first[0..6];
        \\  const y:[]addrspace(second) i16=second[0..6];
        \\  const c:*addrspace(first) u8 = @ptrFromInt(4);
        \\  x[2] = -2; y[2] = 18;
        \\  return get()+y[2]+c.*;
        \\}
    , 270);
    const prefix = "const x = @memory(1); const y = @memory(1); fn use(p:*addrspace(x) u8):i32{return p.*;} ";
    try std.testing.expectError(error.MemoryMismatch, verify(prefix ++ "export fn f(q:*addrspace(y) u8):i32{return use(q);}"));
    try std.testing.expectError(error.ElementMismatch, verify(prefix ++ "export fn f(q:*addrspace(x) u16):i32{return use(q);}"));
    try std.testing.expectError(error.MemoryMismatch, verify(prefix ++ "export fn f():i32{return use(0);}"));
    try std.testing.expectError(error.UnknownRegion, verify("export fn f(q:*addrspace(bad) u8){}"));
}

test "distinct WAT memories, active data segments and aliases of one file" {
    const src = try Dir.cwd().readFileAlloc(std.testing.io, "examples/regions.waz", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(src);
    try verifyResult(src, 4747);
    try std.testing.expectError(error.MemoryMismatch, verify(
        \\const a = @import("./left.wat");
        \\const b = @import("./right.wat");
        \\export fn run(x: *addrspace(a.bytes) u8): *addrspace(b.bytes) u8 { return x; }
    ));
}

test "link forward references to functions globals and memory" {
    try verifyResult("const consumer = @import(\"consumer.wat\"); const provider = @import(\"provider.wat\"); export const run = consumer.answer;", 42);
}
test "host imports require opt-in and cannot mask a broken provider" {
    const source =
        \\const consumer = @import("consumer.wat");
        \\export const run = consumer.answer;
    ;
    try std.testing.expectError(error.UnresolvedImport, verify(source));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]S{
        source,
        source ++ " const provider = @import(\"math.wat\");",
        "const provider = @import(\"provider.wat\"); const bad = @import(\"mismatch.wat\");",
    };
    for (cases, 0..) |code, i| {
        var cc = Compiler{ .a = arena.allocator(), .io = std.testing.io, .path = "examples/test.waz", .source = code, .import_symbols = true, .m = null };
        defer if (cc.m != null) c.BinaryenModuleDispose(cc.m);
        switch (i) {
            0 => try cc.validate(),
            1 => try std.testing.expectError(error.UnresolvedImport, cc.validate()),
            else => try std.testing.expectError(error.ImportTypeMismatch, cc.validate()),
        }
    }
}
test "reject incompatible imports even if unused" {
    try std.testing.expectError(error.ImportTypeMismatch, verify(
        \\const provider = @import("provider.wat");
        \\const bad = @import("mismatch.wat");
    ));
}
test "do not silently drop missing reexports" {
    try std.testing.expectError(error.MissingExport, verify(
        \\const provider = @import("provider.wat");
        \\export const missing = provider.missing;
    ));
}

test "infer a pointer region only for a unique memory" {
    try verifyResult(
        \\const bytes = @memory(1);
        \\fn get(p: *addrspace(bytes) u8): i32 { return p.*; }
        \\export fn run(): i32 {
        \\    const p: *u8 = @ptrFromInt(5);
        \\    const s: []u8 = bytes[@intFromPtr(p)..7];
        \\    s[1] = 37;
        \\    const q: *u8 = @ptrFromInt(6);
        \\    return get(q) + @intFromPtr(p);
        \\}
    , 42);
    try std.testing.expectError(error.UnknownRegion, verify("export fn f(p: *u8) {}"));
    try std.testing.expectError(error.AmbiguousRegion, verify("const a = @memory(1); const b = @memory(1); export fn f(p: *u8) {}"));
    try std.testing.expectError(error.TypeMismatch, verify("export fn f(): i32 { return 1 ++ 2; }"));
}

test "comptime byte slices, typed arrays and nested slices" {
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    fn join(a: []const u8, b: []const u8): [3]u8 { return a ++ b; }
        \\    const input: [4]u8 = .{ 36, 97, 98, 99 };
        \\    const text = join(input[1..3], input[3..]);
        \\    std.debug.assert(text == "abc");
        \\    std.debug.assert(text[0] == 97);
        \\    std.debug.assert(input[..1] == "$");
        \\    std.debug.assert(input[4..].len == 0);
        \\    const parts: []const []const u8 = std.mem.words("one two");
        \\    std.debug.assert(std.mem.stripPrefix(parts[1], "t") == "wo");
        \\    std.debug.assert(std.mem.startsWith(parts[0], "on"));
        \\    var names = std.ArrayList([]const u8).empty;
        \\    names.append(text);
        \\    std.debug.assert(std.mem.contains(names.items, "abc"));
        \\    const nums: [3]int = .{ 1, 2 } ++ .{ 3 };
        \\    const rest: []const int = nums[1..];
        \\    std.debug.assert(rest.len == 2);
        \\    std.debug.assert(rest[0] == 2);
        \\    var sum = 0;
        \\    for ("**") |c| { sum = sum + c; }
        \\    std.debug.assert(sum == 84);
        \\}
        \\export fn run(): i32 {return 42;}
    , 42);
}

test "reject bad sequence types, lengths and bounds" {
    inline for (.{
        "const a: [2]int = .{ 1 };",
        "var a: []const int = .{ 1 }; a = .{ true };",
        "const a: []const u8 = .{ 256 };",
        "fn f(x: []const WatField) {} f(.{ 1 });",
        "fn f(): [2]u8 { return \"x\"; } f();",
        "const a = \"a\" + \"b\";",
        "const a = 1 ++ 2;",
        "var a = std.ArrayList(int).empty; a.append(false);",
    }) |body| try std.testing.expectError(error.TypeMismatch, verify("const std = @import(\"std\"); comptime { " ++ body ++ " }"));
    inline for (.{ "\"x\"[1]", ".{1}[-1]", "\"ab\"[2..1]", ".{}[..1]" }) |expr|
        try std.testing.expectError(error.IndexOutOfBounds, verify("comptime { const x = " ++ expr ++ "; }"));
    try std.testing.expectError(error.UnknownParameterType, verify("comptime { fn f(x: str) {} }"));
    try std.testing.expectError(error.UnknownParameterType, verify("comptime { fn f(x: List) {} }"));
}

test "inferred mutable bindings retain their initial types" {
    inline for (.{
        "var n = 1; n = \"oops\";",
        "var xs = .{ 1, 2 }; xs = .{ true };",
        "var b = \"a\"[0]; b = 256;",
        "const a: [2]u8 = \"ab\"; var b = a; b = \"a\";",
        "var a = std.ArrayList(int).empty; a = std.ArrayList(bool).empty;",
    }) |body| try std.testing.expectError(error.TypeMismatch, verify("const std = @import(\"std\"); comptime { " ++ body ++ " }"));
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    var n = 1;
        \\    n = n + 2;
        \\    var xs = .{ 1, 2 };
        \\    xs = .{ n };
        \\    std.debug.assert(xs[0] == 3);
        \\    std.debug.assert(xs[..] == xs);
        \\}
        \\export fn run(): i32 { return 42; }
    , 42);
}

test "empty slices retain element types across calls, concatenation and snapshots" {
    inline for (.{
        "const a: []const int = .{1}; const b: []const bool = a[0..0];",
        "const a: []const bool = std.ArrayList(int).empty.items;",
        "fn f(x: []const bool) {} const a: [0]int = .{}; f(a);",
        "fn f(): []const int { return .{}; } const b: []const bool = f();",
        "const a: []const int = .{}; const b: []const bool = .{}; const c = a ++ b;",
        "const a: []const []const int = .{}; const b: []const []const bool = a;",
        "const a: []const int = .{}; const b: []const u8 = a;",
        "const a: []const WatField = std.mem.words(\"\");",
    }) |body| try std.testing.expectError(error.TypeMismatch, verify("const std = @import(\"std\"); comptime { " ++ body ++ " }"));
}

test "append requires mutable storage and does not mutate a copied list" {
    const header = "const std = @import(\"std\"); comptime { const a = std.ArrayList(int).empty; ";
    try std.testing.expectError(error.Immutable, verify(header ++ "a.append(1); }"));
    try std.testing.expectError(error.Immutable, verify(header ++ "(a).append(1); }"));
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    const a = std.ArrayList(int).empty;
        \\    var b = a;
        \\    b.append(1);
        \\    const snapshot = b;
        \\    b.append(2);
        \\    std.debug.assert(a.items.len == 0);
        \\    std.debug.assert(snapshot.items.len == 1);
        \\    std.debug.assert(b.items[1] == 2);
        \\}
        \\export fn run(): i32 { return 42; }
    , 42);
}

test "bytes support sequence membership and concatenation in both directions" {
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    const a: []const u8 = "ab" ++ .{99};
        \\    const b: [3]u8 = .{97} ++ "bc";
        \\    std.debug.assert(a == b);
        \\    std.debug.assert(std.mem.contains(a, 97));
        \\    std.debug.assert(std.mem.contains(b[1..], 99));
        \\    std.debug.assert(!std.mem.contains(a[0..0], 97));
        \\    var bytes = std.ArrayList(u8).empty;
        \\    bytes.append(97);
        \\    std.debug.assert(bytes.items ++ .{98,99} == "abc");
        \\    std.debug.assert(std.mem.contains(.{97,98,99}, 97));
        \\}
        \\export fn run(): i32 { return 42; }
    , 42);
    try std.testing.expectError(error.TypeMismatch, verify("comptime { const a = \"ab\" ++ .{256}; }"));
}

test "evaluate comptime functions with typed arguments and a growing list" {
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    fn times(x: int, y: int): int { return x * y; }
        \\    var queue = std.ArrayList(int).empty;
        \\    queue.append(1);
        \\    queue.append(2);
        \\    const numbers = queue.items;
        \\    std.debug.assert(.{ .{}, numbers }.len == 2);
        \\    std.debug.assert(.{}.len == 0);
        \\    var total = 0;
        \\    for (numbers) |n| {
        \\        if (n == 2) { queue.append(3); }
        \\        total = total + times(n,7);
        \\    }
        \\    std.debug.assert(numbers.len == 2);
        \\    std.debug.assert(total + times(queue.items[2], 7) == 42);
        \\}
        \\export fn run(): i32 {return 42;}
    , 42);
}
test "redirect direct calls on a clone without mutating its source" {
    try verifyExample(
        \\const std = @import("std");
        \\const wat = std.wat;
        \\const math = @import("math");
        \\comptime {
        \\    const base = wat.func(math,"$sum");
        \\    const copy = base.clone();
        \\    copy.rename("$sum2");
        \\    for (copy.refs()) |ref| {
        \\        if (ref.name() == "$one") { ref.bind("$two"); }
        \\    }
        \\    for (base.refs()) |ref| { std.debug.assert(ref.name() == "$one"); }
        \\    std.debug.assert(wat.fields(math).len == 4);
        \\    wat.insertAfter(base,copy);
        \\    std.debug.assert(wat.fields(math).len == 5);
        \\}
        \\export const run = math.run;
    , 42);
}
test "comptime calls unwind nested loops and preserve the caller's operands" {
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    fn choose(comptime a: int): int {
        \\        for (.{ 1, 2, 3 }) |i| {
        \\            if (i == a) { return i * 10; }
        \\        }
        \\        return 0;
        \\    }
        \\    fn twice(comptime a: int): int { return choose(a) + choose(a); }
        \\    var sum = 0;
        \\    for (.{ 0, 1, 2, 3 }) |i| { sum = sum + twice(i); }
        \\    std.debug.assert(sum == 120);
        \\}
        \\export fn run(): i32 { return 42; }
    , 42);
}
test "comptime batches stop at errors and execute only the selected branch" {
    try verifyResult(
        \\const std = @import("std");
        \\comptime {
        \\    var n = 0;
        \\    for (.{ 1, 2, 3 }) |i| {
        \\        if (i == 1) { n = n + 1; }
        \\        else if (i == 2) { n = n * 10; }
        \\        else { n = n + 4; }
        \\        n = n + 1;
        \\    }
        \\    std.debug.assert(n == 26);
        \\}
        \\export fn run(): i32 { return 42; }
    , 42);
    try std.testing.expectError(error.ComptimeAssertion, verify(
        \\const std = @import("std");
        \\comptime { std.debug.assert(false); missing(); }
    ));
}
test "check parameter types, mutation and bounded recursion" {
    try std.testing.expectError(error.TypeMismatch, verify("comptime { fn f(x: WatRef) {} f(1); }"));
    try std.testing.expectError(error.Immutable, verify("comptime { const x = 3; x = 4; }"));
    try std.testing.expectError(error.ComptimeDepth, verify("comptime { fn f() { f(); } f(); }"));
}
test "std.wat cannot load files or select files by name" {
    const header = "const std = @import(\"std\"); const wat = std.wat; const math = @import(\"math\"); comptime { ";
    try std.testing.expectError(error.InvalidMethodOrArguments, verifyExample(header ++ "wat.include(\"math-fields.wat\"); }", null));
    try std.testing.expectError(error.InvalidMethodOrArguments, verifyExample(header ++ "wat.read(math,\"entry-fields.wat\"); }", null));
    try std.testing.expectError(error.InvalidMethodOrArguments, verifyExample(header ++ "wat.embed(\"$weights\",\"math-fields.wat\",0); }", null));
    try std.testing.expectError(error.InvalidMethodOrArguments, verifyExample(header ++ "wat.fields(math,\"entry-fields.wat\"); }", null));
}
test "structured memory operands preserve data, local names and SIMD lanes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var plan = Plan.init(arena.allocator(), std.testing.io, "example.waz");
    plan.std_name = "std";
    plan.input =
        \\(module
        \\ (data $d "call $child")
        \\ (global $g (mut i32) (i32.const 1))
        \\ (func $child (local $g i32) (v128.store32_lane 0 (global.get $g) (v128.const i32x4 1 2 3 4))
        \\   (memory.copy 0 $io (local.get $g) (i32.const 0) (i32.const 1))))
    ;
    const program =
        \\comptime {
        \\  const wat = std.wat;
        \\  wat.instrument();
        \\  const fn1 = wat.find("func","$child");
        \\  for (fn1.refs()) |ref| {
        \\    if (ref.kind() == "memory") {
        \\        if (ref.name() == "0") { ref.bind("$buf"); } else { ref.bind("$bufio"); }
        \\    } else { ref.bind("$buf_g"); }
        \\  }
        \\}
    ;
    const root = try ast.parse(plan.a, program, "test.waz", null);
    try plan.evaluateWith(root.at(0).at(0), &.{});
    try plan.finish();
    const out = plan.bodies.get("").?.items;
    for ([_]S{ "(local.get $g)", "v128.store32_lane $buf 0", "global.get $buf_g", "memory.copy $buf $bufio", "\"call $child\"" }) |str| try std.testing.expect(std.mem.find(u8, out, str) != null);
}

test "nested imports and reexports share a single state instance" {
    try verifyResult(
        \\const counter = @import("lib/counter.waz");
        \\const state = @import("./lib/state.waz");
        \\const alias = @import("lib/../lib/state.waz");
        \\export fn run(): i32 {
        \\    const p: *addrspace(alias.bytes) u8 = @ptrFromInt(0);
        \\    return counter.next() * 100 + state.increment() * 10 + alias.read(p);
        \\}
    , 122);
}
test "Waz imports enforce private symbols, cycles and pointer regions" {
    try std.testing.expectError(error.ImportCycle, verify("const self = @import(\"./test.waz\");"));
    try std.testing.expectError(error.UnknownFunction, verify(
        \\const state = @import("lib/state.waz");
        \\export fn run(): i32 { return state.step(); }
    ));
    try std.testing.expectError(error.MemoryMismatch, verify(
        \\const state = @import("lib/state.waz");
        \\const other = @memory(1);
        \\export fn run(): i32 {
        \\  const p: *addrspace(other) u8 = @ptrFromInt(0);
        \\  return state.read(p);
        \\}
    ));
}
test "a Waz dependency can compose build inputs and expose a single public entry" {
    try verifyExample(
        \\const composed = @import("compose.waz");
        \\export const run = composed.run;
    , 42);
}

test "build.waz resolves named modules once and keeps ordered fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try Project.parse(a, std.testing.io, "examples/build.waz",
        \\const std = @import("std");
        \\pub fn build(b: std.Build) {
        \\    const root = b.addRootModule("lib/root.waz");
        \\    const math = b.addWatModule();
        \\    for (.{ "math-fields.wat", "entry-fields.wat" }) |file| {
        \\        math.addFile(file);
        \\    }
        \\    root.addImport("math", math);
        \\    b.setOptimizeLevel(4);
        \\    b.setAlwaysInlineMaxSize(140);
        \\    b.setOutput("out.wasm");
        \\}
    );
    try std.testing.expect(!project.import_symbols and project.level == 4 and project.inline_limit == 140);
    try std.testing.expectEqualStrings("out.wasm", std.fs.path.basename(project.output.?));
    var g = Graph{ .project = &project, .plan = Plan.init(a, std.testing.io, project.root) };
    _ = try g.prepare(project.root,
        \\const one = @import("math");
        \\const two = @import("math");
    );
    try std.testing.expectEqual(2, g.order.items.len);
    try std.testing.expectEqual(2, g.plan.files.items.len);
    try std.testing.expectEqualStrings("math-fields.wat", g.plan.files.items[0].path);
}
test "std.Build resolves through the actual standard library import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try Project.parse(a, std.testing.io, "build.waz",
        \\pub fn build(b: lib.Build) {
        \\    const builder: lib.Build = b;
        \\    const root = builder.addRootModule("main.waz");
        \\}
        \\const lib = @import("std");
    );
    const pre = "const std = @import(\"std\"); ";
    for ([_]S{
        "pub fn build(b: std.Build) {}",
        pre ++ "pub fn build(b: Build) {}",
        pre ++ "pub fn build(b: other.Build) {}",
        pre ++ "pub fn build(b: std.Module) {}",
    }) |source| try std.testing.expectError(error.InvalidBuild, Project.parse(a, std.testing.io, "build.waz", source));
    try std.testing.expectError(error.TypeMismatch, verify("const pixels: other.Memory = @memory(1);"));
    try std.testing.expectError(error.TypeMismatch, verify("export fn run(x: other.i32) {}"));
}
test "build.waz rejects ambiguous roots, imports and invalid options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pre = "const std = @import(\"std\"); pub fn build(b: std.Build) { ";
    const start = pre ++ "const root = b.addRootModule(\"main.waz\"); ";
    try std.testing.expectError(error.MissingRoot, Project.parse(a, std.testing.io, "build.waz", pre ++ "}"));
    try std.testing.expectError(error.DuplicateRoot, Project.parse(a, std.testing.io, "build.waz", start ++ "b.addRootModule(\"other.waz\"); }"));
    try std.testing.expectError(error.DuplicateModule, Project.parse(a, std.testing.io, "build.waz", start ++ "root.addImport(\"m\", b.addWatModule()); root.addImport(\"m\", b.addWatModule()); }"));
    try std.testing.expectError(error.InvalidBuildOption, Project.parse(a, std.testing.io, "build.waz", start ++ "b.setOptimizeLevel(5); }"));
    try std.testing.expectError(error.ExpectedBoolean, Project.parse(a, std.testing.io, "build.waz", start ++ "root.import_symbols = 1; }"));
    try std.testing.expectError(error.Immutable, Project.parse(a, std.testing.io, "build.waz", start ++ "b.import_symbols = true; }"));
}
test "project embeds return the exact byte length and imports may be re-enabled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = try Project.parse(a, std.testing.io, "examples/build.waz",
        \\const std = @import("std");
        \\pub fn build(b: std.Build) {
        \\    const root = b.addRootModule("main.waz");
        \\    std.debug.assert(!root.import_symbols);
        \\    root.import_symbols = true;
        \\    std.debug.assert(root.import_symbols);
        \\    const math = b.addWatModule();
        \\    const size = math.embed("$weights", "math-fields.wat");
        \\    std.debug.assert(size > 0);
        \\    root.addImport("math", math);
        \\}
    );
    try std.testing.expect(project.import_symbols);
    const pkg = project.imports.get("math").?;
    const bytes = try Dir.cwd().readFileAlloc(std.testing.io, "examples/math-fields.wat", a, .limited(4096));
    try std.testing.expectEqualStrings(bytes, pkg.embeds.items[0].bytes);
    try std.testing.expectError(error.ComptimeAssertion, Project.parse(a, std.testing.io, "examples/build.waz",
        \\const std = @import("std");
        \\pub fn build(b: std.Build) {
        \\    const math = b.addWatModule();
        \\    std.debug.assert(math.embed("$weights", "math-fields.wat") == 0);
        \\}
    ));
}

test "module arguments bind memory and integer constants per instance" {
    try verifyResult(
        \\const demo = @import("params.waz");
        \\export const run = demo.run;
    , 42);
}
test "module calls reject wrong arity, types and unknown memories" {
    const pre = "const banks = @import(\"lib/banks.waz\"); const buffer = @import(\"lib/buffer.waz\"); const b = buffer.Buffer(";
    try std.testing.expectError(error.Arity, verify(pre ++ "banks.left);"));
    try std.testing.expectError(error.TypeMismatch, verify(pre ++ "\"left\", 0);"));
    try std.testing.expectError(error.UnknownExport, verify(pre ++ "banks.missing, 0);"));
    try std.testing.expectError(error.ComptimeAssertion, verify(pre ++ "banks.left, 65536);"));
}

test "module calls retain pointer identity across specializations" {
    try std.testing.expectError(error.MemoryMismatch, verify(
        \\const banks = @import("lib/banks.waz");
        \\const buffer = @import("lib/buffer.waz");
        \\const left = buffer.Buffer(banks.left, 0);
        \\export fn run(): i32 {
        \\    const p: *addrspace(banks.right) u8 = @ptrFromInt(0);
        \\    return left.read(p);
        \\}
    ));
}

test "std.wat isolates same-named symbols, exports and dependency edges" {
    try verifyExample(
        \\const example = @import("scopes.waz");
        \\export const run = example.run;
    , 4241);
    try std.testing.expectError(error.UnknownComptimeName, verify("comptime { wat.fields(); }"));
    try std.testing.expectError(error.UnknownComptimeName, verifyExample(
        \\const example = @import("scopes.waz");
        \\comptime { wat.fields(); }
    , null));
    try std.testing.expectError(error.WrongModule, verifyExample(
        \\const std = @import("std");
        \\const a = @import("leftMath");
        \\const b = @import("rightMath");
        \\comptime { std.wat.insertAfter(std.wat.func(a,"$sum"),std.wat.func(b,"$sum").clone()); }
    , null));
}

test "scoped edits of complete WAT imports stay local" {
    try verifyResult(
        \\const std = @import("std");
        \\const a = @import("math.wat");
        \\const b = @import("other.wat");
        \\comptime {
        \\    const wat = std.wat;
        \\    const left = wat.func(a, "$double");
        \\    const right = wat.func(b, "$double");
        \\    std.debug.assert(left != right);
        \\    left.rename("$changed");
        \\    std.debug.assert(wat.func(a, "$double") == null);
        \\    std.debug.assert(wat.func(a, "$changed") == left);
        \\    for (b.twice.refs()) |ref| { std.debug.assert(ref.target() == right); }
        \\}
        \\export fn run(): i32 { return a.twice(1) + b.twice(20); }
    , 42);
}
test "a WAT reference resolves its imported alias to the provider export" {
    try verifyResult(
        \\const std = @import("std");
        \\const consumer = @import("consumer.wat");
        \\const provider = @import("provider.wat");
        \\comptime {
        \\    std.debug.assert(std.mem.contains(std.wat.reachable(.{ consumer.answer }, .{}), provider.double));
        \\}
        \\export const run = consumer.answer;
    , 42);
}

test "wat.add checks destination and preserves the source namespace" {
    const setup =
        \\const std = @import("std");
        \\const wat = std.wat;
        \\const a = @import("math.wat");
        \\const b = @import("other.wat");
        \\comptime {
        \\    const copy = a.twice.clone();
        \\    copy.rename("$another");
        \\    copy.setExport("another");
    ;
    try verifyResult(setup ++
        \\    std.debug.assert(copy.owner() == a);
        \\    wat.add(a, copy);
        \\    std.debug.assert(wat.func(b, "$another") == null);
        \\}
        \\export fn run(): i32 { return a.another(21); }
    , 42);
    try std.testing.expectError(error.WrongModule, verify(setup ++ "wat.add(b, copy); }"));
    try std.testing.expectError(error.Arity, verify(setup ++ "wat.add(copy); }"));
    try std.testing.expectError(error.AlreadyRegistered, verify(setup ++ "wat.add(a, a.twice); }"));
}

test "@field resolves computed public names within the selected namespace" {
    try verifyResult(
        \\const std = @import("std");
        \\const math = @import("math.wat");
        \\const other = @import("other.wat");
        \\const banks = @import("lib/banks.waz");
        \\const buffer = @import("lib/buffer.waz");
        \\const buf = buffer.Buffer(@field(banks, "le" ++ "ft"), 0);
        \\comptime {
        \\    const key = "twi" ++ "ce";
        \\    std.debug.assert(@field(math, key) == math.twice);
        \\    std.debug.assert(@field(math, key) != @field(other, key));
        \\    std.debug.assert(@field(math, "$double") == null);
        \\    std.debug.assert(@field(banks, "missing") == null);
        \\    std.debug.assert(@field(banks, "left") == banks.left);
        \\    math.twice.setExport("math.twice");
        \\    std.debug.assert(@field(math, key) == null);
        \\    std.debug.assert(@field(math, "math." ++ key).kind() == "func");
        \\}
        \\export fn run(): i32 { buf.put(42); return buf.get(); }
    , 42);
    try std.testing.expectError(error.Arity, verify("comptime { @field(1); }"));
    try std.testing.expectError(error.ExpectedModule, verify("comptime { @field(1, \"x\"); }"));
    try std.testing.expectError(error.ExpectedString, verify("const m = @import(\"math.wat\"); comptime { @field(m, 1); }"));
}
test "debug assertions require an explicit standard module and a boolean" {
    try std.testing.expectError(error.UnknownComptimeFunction, verify("comptime { assert(true); }"));
    try std.testing.expectError(error.UnknownComptimeName, verify("comptime { std.debug.assert(true); }"));
    const start = "const lib = @import(\"std\"); comptime { lib.debug.assert(";
    try std.testing.expectError(error.ComptimeAssertion, verify(start ++ "false); }"));
    try std.testing.expectError(error.ExpectedBoolean, verify(start ++ "1); }"));
    try std.testing.expectError(error.Arity, verify(start ++ "); }"));
}

test "list literals replace the global list constructor" {
    try std.testing.expectError(error.UnknownComptimeFunction, verify("comptime { list(); }"));
}

test "public helpers stay internal at the entry point" {
    try std.testing.expectError(error.NoExports, verify("pub fn helper(): i32 { return 42; }"));
    try verifyResult("pub fn helper(): i32 { return 42; } export fn run(): i32 { return helper(); }", 42);
}
test "namespace calls require a named public comptime function" {
    const pre = "const buffer = @import(\"lib/buffer.waz\"); ";
    try std.testing.expectError(error.UnknownComptimeFunction, verify(pre ++ "const b = buffer.Missing(0);"));
    try std.testing.expectError(error.Syntax, verify(pre ++ "const b = buffer(0);"));
    try std.testing.expectError(error.DuplicateFunction, verify("pub fn F(comptime x: int) {} pub fn F(comptime y: int) {}"));
}
test "comptime constructors can follow runtime helpers" {
    try verifyResult(
        \\pub fn helper(): i32 { return 42; }
        \\pub fn First(comptime x: int) {}
        \\export fn run(): i32 { return helper(); }
        \\pub fn Second(comptime y: []const u8) {}
    , 42);
    try std.testing.expectError(error.DuplicateFunction, verify("fn F() {} pub fn F(comptime x: int) {}"));
}

test "resolve forward signatures before checking bodies" {
    try verifyResult("export fn run():i32 { return twice(21); } fn twice(x:i32):i32 { return x*2; }", 42);
    try std.testing.expectError(error.Arity, verify("export fn run():i32 { return twice(); } fn twice(x:i32):i32 { return x*2; }"));
}
test "unselected comptime branches are parsed but never evaluated" {
    try verifyResult("comptime { if(false){ missing(); } } export fn run():i32 {return 42;}", 42);
    try std.testing.expectError(error.ExpectedExpression, verify("comptime { if(false){ const x=; } }"));
}
test "type diagnostics refer to the expression in the original source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "export fn run():i32 {\n    return bad;\n}";
    var cc = Compiler{ .a = arena.allocator(), .io = std.testing.io, .path = "test.waz", .source = src, .m = null };
    defer if (cc.m != null) c.BinaryenModuleDispose(cc.m);
    try std.testing.expectError(error.UnknownName, cc.validate());
    try std.testing.expectEqual(std.mem.find(u8, src, "bad").?, cc.location.pos);
}

test "inline calls isolate returns, loop labels and numeric WAT locals" {
    try verifyResult(
        \\inline fn step(x:i32):i32 {
        \\    var i = 0;
        \\    while(i < x) {
        \\        i = i + 1;
        \\        if (i == 2) { return wat { (i32.add (local.get 0) (local.get $i)) }; }
        \\    }
        \\    return 0;
        \\}
        \\inline fn outer(x:i32):i32 { return step(x) + 1; }
        \\export fn run():i32 {
        \\    var x = 30;
        \\    const result = @call(.auto, outer, .{9});
        \\    return wat { (i32.add (local.get 0) (local.get 1)) };
        \\}
    , 42);
}
test "inline arguments run once in order even when unused, including void calls" {
    try verifyResult(
        \\const mem = @memory(1);
        \\fn next():i32 {
        \\    const p:*addrspace(mem) u8 = @ptrFromInt(0);
        \\    p.* = p.*+1;
        \\    return p.*;
        \\}
        \\inline fn pair(a:i32, b:i32, c:i32):i32 { return a*10+a+b; }
        \\inline fn stop() { return; }
        \\export fn run():i32 {
        \\    @call(.auto, stop, .{});
        \\    return pair(next(),next(),next()) + next();
        \\}
    , 17);
}

fn hasDirectCall(expr: c.BinaryenExpressionRef) bool {
    if (expr == null) return false;
    const tag = c.BinaryenExpressionGetId(expr);
    if (tag == c.BinaryenCallId()) return true;
    if (tag == c.BinaryenReturnId()) return hasDirectCall(c.BinaryenReturnGetValue(expr));
    if (tag == c.BinaryenBlockId()) {
        for (0..c.BinaryenBlockGetNumChildren(expr)) |i| {
            if (hasDirectCall(c.BinaryenBlockGetChildAt(expr, @intCast(i)))) return true;
        }
    }
    return false;
}
test "call policy survives both native emission and Binaryen optimization" {
    const source =
        \\inline fn square(x:i32):i32 {return x*x;}
        \\noinline fn keep(x:i32):i32 {return x+9;}
        \\fn plain(x:i32):i32{return x*3;}
        \\export fn a(x:i32):i32{return square(x);}
        \\export fn b(x:i32):i32{return keep(x);}
        \\export fn c(x:i32):i32{return @call(.always_inline,plain,.{x});}
        \\export fn d(x:i32):i32{return @call(.never_inline,plain,.{x});}
        \\export fn e(x:i32):i32{return @call(.auto,square,.{x})+1;}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cc = Compiler{ .a = arena.allocator(), .io = std.testing.io, .source = source, .path = "calls.waz", .m = null };
    defer if (cc.m != null) c.BinaryenModuleDispose(cc.m);
    try cc.validate();
    try cc.optimize(.{ .level = 3 });
    for ([_]u32{ 0, 1, 3 }) |level| {
        const bytes = if (level == 3) blk: {
            const out = c.BinaryenModuleAllocateAndWrite(cc.m, null);
            defer std.c.free(out.binary);
            const ptr: [*]const u8 = @ptrCast(out.binary.?);
            break :blk try cc.a.dupe(u8, ptr[0..out.binaryBytes]);
        } else try @import("native.zig").buildBytes(cc.a, cc.io, cc.path, source, .{ .level = level });
        const m = c.BinaryenModuleReadWithFeatures(@ptrCast(@constCast(bytes.ptr)), bytes.len, c.BinaryenFeatureAll()) orelse return error.InvalidWasm;
        defer c.BinaryenModuleDispose(m);
        try std.testing.expect(c.BinaryenModuleValidate(m));
        inline for (.{ "a", "b", "c", "d", "e" }, .{ false, true, false, true, false }) |name, want| {
            const ex = c.BinaryenGetExport(m, name) orelse return error.MissingExport;
            const f = c.BinaryenGetFunction(m, c.BinaryenExportGetValue(ex)) orelse return error.UnknownFunction;
            try std.testing.expectEqual(want, hasDirectCall(c.BinaryenFunctionGetBody(f)));
        }
    }
}

test "forced expansion through a reexport keeps the defining module's scope" {
    try verifyResult(
        \\const counter = @import("lib/counter.waz");
        \\const state = @import("lib/state.waz");
        \\fn step():i32 { return 10; }
        \\export fn run():i32 {
        \\    const p:*addrspace(state.bytes) u8 = @ptrFromInt(0);
        \\    const x = @call(.always_inline, counter.next, .{});
        \\    return x * 10 + @call(.always_inline, state.read, .{p});
        \\}
    , 11);
}
