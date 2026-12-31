const std = @import("std");
const S = []const u8;
const Z = [:0]const u8;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

const ast = @import("ast.zig");
const R = ast.Ref;

const Names = std.StringHashMapUnmanaged(S);
const expand = @import("expand.zig");
const Factory = struct {
    params: []const expand.Param,
    body: R,
    active: bool = false,
};
// A declaration is indexed before its initializer is evaluated. Resolved
// aliases carry the original identity, never another name to chase at use time.
const Target = union(enum) {
    pending,
    resolving,
    standard,
    allocator,
    testing,
    wat,
    namespace: *Unit,
    factory: *Factory,
    function: S,
    memory: Z,
    external: Z,
    parameter,
};

const Symbol = struct {
    node: R,
    target: Target = .pending,
    named_import: ?R = null,

    pub fn exposed(sym: Symbol, u: *Unit) bool {
        return sym.node.exposed(u.prefix.len != 0);
    }
};

pub const Unit = struct {
    path: S,
    prefix: S,
    root: ?R = null,
    parent: ?*Unit = null,
    loading: bool = true,
    wat: bool = false,
    std_name: S = "",
    testing_name: S = "",
    bindings: []const expand.Binding = &.{},
    symbols: std.array_hash_map.String(Symbol) = .empty,
    // These are linker inputs derived from the resolved declarations.
    names: Names = .empty,
    regions: std.ArrayList(struct { target: Z, lo: u32, hi: u32 }) = .empty,
    allocators: Names = .empty,

    // Claim the memory before resolving aliases or evaluating comptime code.
    // Declaration order cannot change whether raw access is permitted.
    fn collectAllocators(u: *Unit, a: A) !void {
        for (u.symbols.values()) |sym| {
            const n = sym.node;
            if (n.tag() != .binding or n.at(1).tag() != .call) continue;
            const call = n.at(1);
            const init = call.at(0);
            if (init.tag() != .member or !eq(init.text(), "init")) continue;
            const ty = init.at(0);
            if (ty.tag() != .member or !eq(ty.text(), "StaticAllocator")) continue;
            const heap = ty.at(0);
            if (heap.tag() != .member or !eq(heap.text(), "heap") or heap.at(0).tag() != .name or !eq(heap.at(0).text(), u.std_name)) continue;
            n.mark();
            if (!eq(n.first(), "const") or n.at(0).id != 0) return error.PrivateArenaRequired;
            if (call.count() != 2 or call.at(1).tag() != .name) return error.ExpectedArena;
            const key = call.at(1).text();
            const mem = (u.symbols.get(key) orelse return error.UnknownRegion).node;
            if (mem.tag() != .binding or !eq(mem.first(), "const") or !mem.at(1).callsBuiltin("memory")) return error.PrivateArenaRequired;
            if (u.allocators.contains(key)) return error.DuplicateAllocator;
            try u.allocators.put(a, key, n.text());
        }
    }

    fn declare(u: *Unit, a: A, sym: Symbol) !void {
        const n = sym.node;
        const name = n.text();
        n.mark();
        const entry = try u.symbols.getOrPut(a, name);
        if (entry.found_existing) {
            const prior = entry.value_ptr.node;
            if (n.tag() != prior.tag()) return error.DuplicateDeclaration;
            if (n.tag() == .function or n.tag() == .alias) return error.DuplicateFunction;
            if (n.tag() != .binding) return error.DuplicateDeclaration;
            if (n.at(1).callsBuiltin("memory") and prior.at(1).callsBuiltin("memory")) return error.DuplicateRegion;
            if (n.importPath() != null and prior.importPath() != null) return error.DuplicateModule;
            return error.DuplicateExport;
        }
        entry.value_ptr.* = sym;
    }
};
const Project = expand.Project;
pub const Graph = struct {
    location: ?*ast.Location = null,
    project: ?*const Project = null,
    plan: expand.Plan,
    testing: bool = false,
    instances: usize = 0,
    seen: std.StringHashMapUnmanaged(*Unit) = .empty,
    order: std.ArrayList(*Unit) = .empty,
    fn load(g: *Graph, path: S, source: ?S, depth: usize, package: ?*const expand.Package) anyerror!*Unit {
        const p = &g.plan;
        const a = p.a;
        if (g.seen.get(path)) |u| {
            if (u.loading) return error.ImportCycle;
            return u;
        }
        if (depth >= 96) return error.ImportDepth;
        const raw = std.mem.endsWith(u8, path, ".wat");
        if (package == null and !raw and !std.mem.endsWith(u8, path, ".waz")) return error.ExpectedWazOrWat;
        const prefix = if (depth == 0) "" else try std.fmt.allocPrint(a, "m{d}_", .{g.seen.count() - 1});
        const u = try a.create(Unit);
        const text = source orelse try Dir.cwd().readFileAlloc(p.io, path, a, .limited(if (raw) 64 * 1024 * 1024 else 8 * 1024 * 1024));
        if (std.mem.findScalar(u8, text, 0) != null) return error.UnexpectedNul;
        u.* = .{ .path = path, .prefix = prefix, .wat = raw };
        try g.seen.put(a, path, u);
        (try p.scopeFor(prefix)).aliases = &u.names;
        if (package) |pkg| {
            p.base = g.project.?.base;
            p.owner = prefix;
            try pkg.expand(p);
        } else if (raw) try p.importWat(prefix, text) else {
            u.root = try ast.parse(a, text, path, g.location);
            try g.header(u, depth);
        }
        u.loading = false;
        try g.order.append(a, u);
        return u;
    }

    fn header(g: *Graph, u: *Unit, depth: usize) anyerror!void {
        const p = &g.plan;
        const root = u.root.?;
        var scope = Scope{ .graph = g, .unit = u, .depth = depth };
        const previous = p.resolver;
        const owner = p.owner;
        const base = p.base;
        const std_name = p.std_name;
        defer {
            p.resolver = previous;
            p.owner = owner;
            p.base = base;
            p.std_name = std_name;
        }
        p.resolver = .{ .context = &scope, .lookup = Scope.lookup };
        p.owner = u.prefix;
        p.base = std.fs.path.dirname(u.path) orelse ".";

        // Finish indexing before resolving anything, so symbol addresses stay
        // stable during recursive evaluation and duplicates fail even if unused.
        for (root.children()) |id| {
            const n = root.get(id);
            if (n.node().test_name != null and !g.testing) continue;
            switch (n.tag()) {
                .compile => {},
                .named_import => for (n.children()) |kid| {
                    try u.declare(p.a, .{ .node = n.get(kid), .named_import = n });
                },
                .binding, .function => {
                    try u.declare(p.a, .{ .node = n });
                    if (n.importPath()) |file| if (eq(file, "\"std\"")) {
                        if (u.std_name.len != 0 or !eq(n.first(), "const")) return error.DuplicateModule;
                        u.std_name = n.text();
                    };
                },
                else => return error.Syntax,
            }
        }
        try u.collectAllocators(p.a);
        p.std_name = u.std_name;
        // Preserve the order of side effects. A forward reference forces just
        // its dependencies. Check remaining declarations even when unused.
        for (root.children()) |id| {
            const n = root.get(id);
            if (n.node().test_name != null and !g.testing) continue;
            n.mark();
            if (n.node().test_name != null) {
                for (n.at(2).children()) |kid| {
                    if (n.get(kid).discardedImport()) |file| _ = try scope.loadPath(file.text());
                }
            }
            switch (n.tag()) {
                .compile => try p.evaluateWith(n.at(0), u.bindings),
                .named_import => for (n.children()) |kid| {
                    _ = try scope.resolve(n.get(kid).text());
                },
                else => _ = try scope.resolve(n.text()),
            }
        }
    }
    pub fn prepare(g: *Graph, path: S, source: S) !*Unit {
        const full = try std.fs.path.resolveAlloc(g.plan.a, &.{path});
        const root = try g.load(full, source, 0, null);
        try g.plan.finish();
        return root;
    }
};

const Scope = struct {
    graph: *Graph,
    unit: *Unit,
    depth: usize,
    nesting: usize = 0,

    fn lookup(ctx: *anyopaque, name: S) anyerror!?expand.Value {
        const self: *Scope = @ptrCast(@alignCast(ctx));
        if (!self.unit.symbols.contains(name)) return null;
        if (self.unit.allocators.contains(name)) return error.RawArenaAccess;
        return switch (try self.resolve(name)) {
            .namespace => |dep| .{ .namespace = dep.prefix },
            .memory => |target| .{ .memory = target },
            .wat => .wat,
            else => null,
        };
    }

    fn resolve(self: *Scope, name: S) anyerror!Target {
        const u = self.unit;
        const sym = u.symbols.getPtr(name) orelse return error.UnknownName;
        switch (sym.target) {
            .resolving => return error.DeclarationCycle,
            .pending => {},
            else => return sym.target,
        }
        const n = sym.node;
        n.mark();
        if (self.nesting >= 256) return error.DeclarationDepth;
        self.nesting += 1;
        defer self.nesting -= 1;
        sym.target = .resolving;
        const target = try self.initializer(sym);
        n.mark();
        const p = &self.graph.plan;
        if (n.tag() == .binding and n.at(0).id != 0) {
            if (n.at(0).tag() != .name or !eq(n.at(0).text(), "Memory")) return error.TypeMismatch;
            // The kind of a WAT export is checked after linking.
            if (target != .memory and target != .external) return error.TypeMismatch;
        }
        switch (target) {
            .namespace => |dep| {
                if (!eq(n.first(), "const")) return error.UnsupportedExport;
                try u.names.put(p.a, name, dep.prefix);
            },
            .memory => |mem| {
                if (sym.exposed(u)) try (try p.scopeFor(u.prefix)).regions.put(p.a, name, mem);
            },
            .function, .external => {},
            else => if (n.tag() == .binding and !eq(n.first(), "const")) return error.UnsupportedExport,
        }
        sym.target = target;
        return target;
    }

    fn module(self: *Scope, name: S) !*Unit {
        if (!self.unit.symbols.contains(name)) return error.UnknownModule;
        return switch (try self.resolve(name)) {
            .namespace => |dep| dep,
            else => error.UnknownModule,
        };
    }

    fn initializer(self: *Scope, sym: *Symbol) !Target {
        const u = self.unit;
        const p = &self.graph.plan;
        const a = p.a;
        const n = sym.node;
        if (n.tag() == .function) {
            const params = n.at(0);
            if (params.count() == 0 or !eq(params.at(0).first(), "comptime")) return .{ .function = n.text() };
            if (n.node().policy != .auto) return error.RuntimeFunctionRequired;
            if (!eq(n.first(), "pub") or n.at(1).id != 0) return error.Syntax;
            const ctor = try a.create(Factory);
            ctor.* = .{ .params = try p.parameters(params, true), .body = n.at(2) };
            return .{ .factory = ctor };
        }
        if (sym.named_import) |imp| return self.member(try self.loadImport(imp), n.at(0).text());
        const x = n.at(1);
        if (x.tag() == .call and x.count() == 2 and x.at(1).tag() == .name) {
            if (u.allocators.get(x.at(1).text())) |owner| {
                if (eq(owner, n.text())) return .allocator;
            }
        }
        if (x.callsBuiltin("memory")) {
            if (eq(n.first(), "var")) return error.Immutable;
            const limits = try p.memoryLimits(x, u.bindings);
            const target = try std.fmt.allocPrintSentinel(a, "region_{s}{s}", .{ u.prefix, n.text() }, 0);
            if (u.allocators.contains(n.text()) and limits[0] != limits[1]) return error.FixedMemoryRequired;
            try u.regions.append(a, .{ .target = target, .lo = limits[0], .hi = limits[1] });
            return .{ .memory = target };
        }
        if (eq(n.first(), "var")) return error.Syntax;
        if (x.tag() == .name) {
            if (u.allocators.contains(x.text())) return error.RawArenaAccess;
            const target = try self.resolve(x.text());
            return switch (target) {
                .memory, .function, .external, .namespace, .wat => target,
                else => error.TypeMismatch,
            };
        }
        if (x.tag() == .member and x.at(0).tag() == .name) {
            const owner = x.at(0).text();
            if (eq(owner, u.std_name) and eq(x.text(), "wat")) return .wat;
            if (eq(owner, u.std_name) and eq(x.text(), "testing")) {
                if (u.testing_name.len != 0) return error.DuplicateModule;
                u.testing_name = n.text();
                return .testing;
            }
            return self.member(try self.module(owner), x.text());
        }
        if (!eq(n.first(), "const")) return error.Syntax;
        if (n.importPath() != null) {
            if (eq(u.std_name, n.text())) return .standard;
            return .{ .namespace = try self.loadImport(n) };
        }
        if (x.tag() != .call or x.at(0).tag() != .member or x.at(0).at(0).tag() != .name) return error.Syntax;
        return .{ .namespace = try self.instantiate(x) };
    }

    fn member(self: *Scope, dep: *Unit, name: S) !Target {
        const p = &self.graph.plan;
        if (dep.symbols.get(name)) |sym| {
            if (sym.target == .memory and sym.exposed(dep)) return sym.target;
        }
        const key = try std.fmt.allocPrintSentinel(p.a, "{s}{s}", .{ dep.prefix, name }, 0);
        return .{ .external = key };
    }

    fn loadImport(self: *Scope, n: R) !*Unit {
        return self.loadPath(n.importPath() orelse return error.ExpectedPath);
    }
    fn loadPath(self: *Scope, file: S) anyerror!*Unit {
        const g = self.graph;
        const p = &g.plan;
        const a = p.a;

        if (file.len < 3) return error.ExpectedPath;
        const name = file[1 .. file.len - 1];
        if (eq(name, "std")) return error.DuplicateModule;
        const pkg = if (g.project) |project| project.imports.get(name) else null;
        const base = p.base;
        const owner = p.owner;
        defer {
            p.base = base;
            p.owner = owner;
        }
        const dep = if (pkg) |module_pkg|
            try g.load(try std.mem.concat(a, u8, &.{ "\x00", name }), "", self.depth + 1, module_pkg)
        else
            try g.load(try std.fs.path.resolveAlloc(a, &.{ base, name }), null, self.depth + 1, null);
        if (dep.parent == null) {
            dep.parent = self.unit;
            (try p.scopeFor(dep.prefix)).parent = &self.unit.names;
        }
        return dep;
    }

    fn instantiate(self: *Scope, x: R) !*Unit {
        const g = self.graph;
        const u = self.unit;
        const p = &g.plan;
        const a = p.a;
        const dep = try self.module(x.at(0).at(0).text());
        const callee = dep.symbols.get(x.at(0).text()) orelse return error.UnknownComptimeFunction;
        if (callee.target != .factory or !callee.exposed(dep)) return error.UnknownComptimeFunction;
        const ctor = callee.target.factory;
        if (ctor.active) return error.ImportCycle;
        if (self.depth + 1 >= 96) return error.ImportDepth;
        const bindings = try p.arguments(x, ctor.params, u.bindings);
        const instance = try a.create(Unit);
        const prefix = try std.fmt.allocPrint(a, "mi{d}_", .{g.instances});
        g.instances += 1;
        instance.* = .{
            .path = dep.path,
            .prefix = prefix,
            .root = ctor.body,
            .parent = u,
            .bindings = bindings,
            .std_name = dep.std_name,
            .names = try dep.names.clone(a),
        };
        // Capture imports from the defining scope, without inheriting exports.
        for (dep.symbols.values()) |sym| {
            switch (sym.target) {
                .namespace, .standard, .wat => try instance.declare(a, sym),
                .external => if (sym.named_import != null) try instance.declare(a, sym),
                else => {},
            }
        }
        for (bindings, 0..) |arg, i| {
            try instance.declare(a, .{
                .node = callee.node.at(0).at(i),
                .target = if (arg.value == .memory) .{ .memory = arg.value.memory } else .parameter,
            });
        }
        const scope = try p.scopeFor(prefix);
        scope.aliases = &instance.names;
        scope.parent = &u.names;
        ctor.active = true;
        defer ctor.active = false;
        try g.header(instance, self.depth + 1);
        instance.loading = false;
        try g.order.append(a, instance);
        return instance;
    }
};
