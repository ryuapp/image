//! Compile-time WAT fragment assembly. Operate on WAT tokens, never on
//! substrings in comments, quoted data, local names or labels.
const std = @import("std");
const ast = @import("ast.zig");
const R = ast.Ref;
const Layout = @import("static_layout.zig");
const types = @import("types.zig");
const Type = types.Id;
const A = std.mem.Allocator;
const S = []const u8;
const Buf = std.ArrayList(u8);
const Map = std.StringHashMapUnmanaged(*Field);

const space = " \r\n\t";
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: S, b: S) bool {
    return std.mem.startsWith(u8, a, b);
}
fn has(list: S, key: S) bool {
    var it = std.mem.tokenizeAny(u8, list, space);
    while (it.next()) |x| if (eq(x, key)) return true;
    return false;
}
fn unquote(s: S) !S {
    if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') return error.ExpectedString;
    return s[1 .. s.len - 1];
}
const Lex = struct {
    text: S,
    pos: usize = 0,
    fn next(l: *Lex) !S {
        const t = l.text;
        while (l.pos < t.len) {
            const i = l.pos;
            if (std.ascii.isWhitespace(t[i])) {
                l.pos += 1;
                continue;
            }
            if (starts(t[i..], ";;")) {
                l.pos = std.mem.findScalarPos(u8, t, i, '\n') orelse t.len;
                continue;
            }
            if (starts(t[i..], "(;")) {
                l.pos += 2;
                var depth: usize = 1;
                while (depth > 0) {
                    if (l.pos >= t.len) return error.OpenComment;
                    if (starts(t[l.pos..], "(;")) {
                        depth += 1;
                        l.pos += 2;
                    } else if (starts(t[l.pos..], ";)")) {
                        depth -= 1;
                        l.pos += 2;
                    } else l.pos += 1;
                }
                continue;
            }
            l.pos += 1;
            switch (t[i]) {
                '(', ')' => {},
                '"' => {
                    while (l.pos < t.len) : (l.pos += 1) {
                        if (t[l.pos] == '"') {
                            l.pos += 1;
                            return t[i..l.pos];
                        }
                        if (t[l.pos] == '\\') l.pos += 1;
                    }
                    return error.UnterminatedString;
                },
                else => while (l.pos < t.len and std.mem.findScalar(u8, space ++ "()\";", t[l.pos]) == null) {
                    l.pos += 1;
                },
            }
            return t[i..l.pos];
        }
        return "";
    }
    fn peek(l: *Lex) !S {
        const pos = l.pos;
        defer l.pos = pos;
        return l.next();
    }
    fn close(l: *Lex) !void {
        var d: usize = 1;
        while (d > 0) {
            const s = try l.next();
            if (s.len == 0) return error.UnclosedField;
            if (eq(s, "(")) d += 1;
            if (eq(s, ")")) d -= 1;
        }
    }
};
pub const Field = struct {
    registered: bool = false,
    file: ?usize = null,
    offset: ?usize = null,
    original_id: S = "",
    original_key: S = "",
    tail: Buf = .empty,
    refs: ?[]Ref = null,

    owner: S,
    raw: S,
    kind: S,
    id: S = "",
    key: S = "",
    mutable: bool = false,
    storage: ?Layout.Slot = null,
    address: ?u32 = null,
    initial_address: ?u32 = null,
    access: ?File.Access = null,
    projected: bool = false,
    init: S = "",
    init_offset: usize = 0,
    pub fn projectionBase(f: *Field) ?S {
        if (!f.projected) return null;
        const refs = f.refs.?;
        const ref = refs[refs.len - 2];
        return ref.change orelse ref.name;
    }
    pub fn dependency(f: *Field) S {
        const ref = f.refs.?[f.refs.?.len - 1];
        return ref.change orelse ref.name;
    }
    fn initialize(f: *Field, a: A, slot: *Field) !void {
        if (!eq(f.kind, "global") or f.storage != null or f.initial_address != null or
            !eq(slot.owner, f.owner) or !slot.registered or slot.address == null or
            (try f.references(a)).len != 0) return error.BadStaticSlot;
        var l = Lex{ .text = f.init };
        if (!eq(try l.next(), "(") or !eq(try l.next(), "i32.const")) return error.BadStaticSlot;
        try f.linkStorage(a, "global", slot.id);
        f.initial_address = slot.address;
    }
    fn linkStorage(f: *Field, a: A, kind: S, name: S) !void {
        const refs = try f.references(a);
        const all = try a.alloc(Ref, refs.len + 1);
        @memcpy(all[0..refs.len], refs);
        all[refs.len] = .{ .owner = f.owner, .kind = kind, .name = name, .op = "storage", .begin = 0, .end = 0 };
        f.refs = all;
    }
    fn read(l: *Lex, owner: S) !?Field {
        const first = try l.next();
        if (first.len == 0) return null;
        if (!eq(first, "(")) return error.ExpectedField;
        const begin = l.pos - 1;
        var f = Field{ .owner = owner, .raw = "", .kind = try l.next() };
        if (starts(try l.peek(), "$")) f.id = try l.next();
        if (eq(f.kind, "func") or eq(f.kind, "global") or eq(f.kind, "memory")) {
            while (eq(try l.peek(), "(")) {
                const at = l.pos;
                _ = try l.next();
                const sub = try l.next();
                if (eq(sub, "export")) f.key = try unquote(try l.next()) else if (eq(sub, "mut")) f.mutable = true else if (!eq(f.kind, "global")) {
                    l.pos = at;
                    break;
                }
                try l.close();
                f.init = l.text[at..l.pos];
                f.init_offset = at - begin;
            }
            // An immutable global has a bare type after its inline exports.
            // Capture its initializer separately from the export forms.
            if (eq(f.kind, "global") and !f.mutable and eq(try l.peek(), "i32")) {
                _ = try l.next();
                const at = l.pos;
                if (eq(try l.peek(), "(")) {
                    _ = try l.next();
                    try l.close();
                    f.init = l.text[at..l.pos];
                    f.init_offset = at - begin;
                }
            }
        }
        try l.close();
        f.original_id = f.id;
        f.original_key = f.key;
        f.offset = begin;
        f.raw = l.text[begin..l.pos];
        return f;
    }

    fn references(f: *Field, a: A) ![]Ref {
        if (f.refs) |rs| return rs;
        var rs: std.ArrayList(Ref) = .empty;
        var l = Lex{ .text = f.raw };
        while (true) {
            const op = try l.next();
            if (op.len == 0) break;
            const kind: S = blk: {
                if (has("call return_call ref.func", op)) break :blk "func";
                if (has("global.get global.set", op)) break :blk "global";
                if (starts(op, "memory.")) break :blk "memory";
                if (std.ascii.isAlphabetic(op[0]) and (std.mem.find(u8, op, ".load") != null or std.mem.find(u8, op, ".store") != null)) break :blk "memory";
                continue;
            };
            const n: usize = if (eq(op, "memory.copy")) 2 else 1;
            for (0..n) |_| {
                const v = try l.peek();
                const explicit = !eq(kind, "memory") or (!eq(op, "memory.init") and (starts(v, "$") or (n == 2 and eq(v, "0"))));
                const token = if (explicit) try l.next() else "";
                if (explicit and token.len == 0) return error.MissingOperand;
                try rs.append(a, .{ .owner = f.owner, .kind = kind, .name = if (explicit) token else "0", .op = op, .begin = l.pos - token.len, .end = l.pos });
            }
        }
        f.refs = rs.items;
        return rs.items;
    }
    fn render(f: *Field, a: A) !S {
        const rename = !eq(f.id, f.original_id);
        const reexport = !eq(f.key, f.original_key);
        if (!rename and !reexport and f.refs == null and f.tail.items.len == 0) return f.raw;
        var l = Lex{ .text = f.raw };
        _ = try l.next();
        _ = try l.next();
        var b: Buf = .empty;
        try b.appendSlice(a, f.raw[0..l.pos]);
        if (f.original_id.len > 0) _ = try l.next();
        if (f.id.len > 0) try b.print(a, " {s}", .{f.id});
        if (reexport) {
            if (f.original_key.len > 0) {
                if (!eq(try l.next(), "(") or !eq(try l.next(), "export")) return error.ExpectedInlineExport;
                try l.close();
            }
            if (f.key.len > 0) try b.print(a, " (export \"{s}\")", .{f.key});
        }
        var pos = l.pos;
        for (f.refs orelse &.{}) |ref| {
            if (eq(ref.op, "storage")) continue;
            const target = ref.change orelse continue;
            if (ref.begin < pos) return error.OverlappingEdits;
            try b.appendSlice(a, f.raw[pos..ref.begin]);
            if (ref.begin == ref.end) try b.append(a, ' ');
            try b.appendSlice(a, target);
            pos = ref.end;
        }
        if (f.initial_address) |address| {
            // A standard WAT constant expression, even when storage is local.
            const at = f.init_offset;
            try b.appendSlice(a, f.raw[pos..at]);
            try b.print(a, " (i32.const {d})", .{address});
            pos = at + f.init.len;
        }
        try b.appendSlice(a, f.raw[pos .. f.raw.len - 1]);
        try b.appendSlice(a, f.tail.items);
        try b.append(a, ')');
        return b.items;
    }
};
pub const Ref = struct { owner: S, kind: S, op: S, name: S, begin: usize, end: usize, immediate_end: ?usize = null, change: ?S = null };
const File = @import("instrument.zig").File;
const List = struct {
    ty: Type = .literal,
    items: std.ArrayList(Value) = .empty,
    seen: std.AutoHashMapUnmanaged(*Field, void) = .empty,
    fn add(l: *List, a: A, v: Value) !void {
        try l.items.append(a, v);
        if (v == .field) try l.seen.put(a, v.field, {});
    }
    fn contains(l: *List, item: Value) bool {
        if (item == .field) return l.seen.contains(item.field);
        for (l.items.items) |x| if (item.same(x)) return true;
        return false;
    }
};
const ArrayList = struct {
    ty: Type,
    shared: bool = false,
    data: List = .{},
};
pub const Value = union(enum) {
    none,
    boolean: bool,
    integer: struct { n: i64, ty: Type = .int },
    string: struct { data: S, ty: Type = .bytes },
    list: *List,
    array: *ArrayList,
    array_type: Type,
    mem,
    field: *Field,
    ref: *Ref,
    wat,
    debug,
    namespace: S,
    builder: *Project,
    root: *Project,
    package: *Package,
    memory: [:0]const u8,
    fn str(s: S) Value {
        return .{ .string = .{ .data = s } };
    }
    fn booleanOf(b: bool) Value {
        return .{ .boolean = b };
    }
    fn num(n: i64) Value {
        return .{ .integer = .{ .n = n } };
    }
    fn text(v: Value) !S {
        return if (v == .string) v.string.data else error.ExpectedString;
    }
    fn truth(v: Value) !bool {
        return if (v == .boolean) v.boolean else error.ExpectedBoolean;
    }
    fn sequence(a: A, ty: Type) !Value {
        const ptr = try a.create(List);
        ptr.* = .{ .ty = ty };
        return .{ .list = ptr };
    }
    fn same(v: Value, w: Value) bool {
        if (std.meta.activeTag(v) != std.meta.activeTag(w)) return false;
        return switch (v) {
            .string => eq(v.string.data, w.string.data),
            .integer => v.integer.n == w.integer.n,
            .boolean => v.boolean == w.boolean,
            .none, .wat, .debug, .mem => true,
            .namespace => eq(v.namespace, w.namespace),
            .builder => v.builder == w.builder,
            .root => v.root == w.root,
            .memory => eq(v.memory, w.memory),
            .package => v.package == w.package,
            .field => v.field == w.field,
            .list => v.list == w.list,
            .array => v.array == w.array,
            .array_type => v.array_type == w.array_type,
            .ref => v.ref == w.ref,
        };
    }
    fn len(v: Value) !usize {
        return switch (v) {
            .string => v.string.data.len,
            .list => v.list.items.items.len,
            else => error.ExpectedList,
        };
    }
    fn at(v: Value, i: usize) !Value {
        if (i >= try v.len()) return error.IndexOutOfBounds;
        if (v == .string) return .{ .integer = .{ .n = v.string.data[i], .ty = .byte } };
        return v.list.items.items[i];
    }
    fn u32Value(v: Value) !u32 {
        return std.math.cast(u32, try v.index()) orelse error.BadStaticSlot;
    }
    fn index(v: Value) !usize {
        if (v != .integer) return error.TypeMismatch;
        return std.math.cast(usize, v.integer.n) orelse error.IndexOutOfBounds;
    }
    fn typeId(v: Value) Type {
        return switch (v) {
            .integer => v.integer.ty,
            .string => v.string.ty,
            .list => v.list.ty,
            .array => v.array.ty,
            .array_type => .meta,
            inline else => |_, tag| @field(Type, @tagName(tag)),
        };
    }
};
pub const Binding = struct {
    name: S,
    value: Value,
    // Fixed at declaration, whether annotated or inferred. Null for constants.
    write_type: ?Type = null,
};
const Fn = struct { params: []const Param, result: Type };
pub const Param = struct { name: S, ty: Type };
const Fields = std.ArrayList(*Field);
const Embedded = struct {
    name: S,
    bytes: S,

    fn read(p: *Plan, args: []const Value) !Embedded {
        if (args.len != 2) return error.Arity;
        const name = try args[0].text();
        if (!identifier(name)) return error.InvalidIdentifier;
        return .{ .name = name, .bytes = try p.read(try args[1].text()) };
    }
};
pub const Package = struct {
    files: std.ArrayList(S) = .empty,
    embeds: std.ArrayList(Embedded) = .empty,

    pub fn expand(pkg: *const Package, p: *Plan) !void {
        for (pkg.files.items) |file| try p.include(file);
        for (pkg.embeds.items) |data| try p.embed(data);
    }
};

pub const Project = struct {
    base: S,
    root: S = "",
    output: ?S = null,
    test_root: ?S = null,
    instrumentation: ?S = null,
    level: u32 = 1,
    inline_limit: ?u32 = null,
    import_symbols: bool = false,
    imports: std.StringHashMapUnmanaged(*Package) = .empty,

    pub fn parse(a: A, io: std.Io, path: S, source: S) !Project {
        var loc = ast.Location{};
        return parseAt(a, io, path, source, &loc) catch |err| {
            if (@import("builtin").is_test) return err;
            loc.report(err);
            return error.Diagnosed;
        };
    }
    fn parseAt(a: A, io: std.Io, path: S, source: S, loc: *ast.Location) !Project {
        var plan = Plan.init(a, io, path);
        var project = Project{ .base = plan.base };
        var vm = VM{ .a = a, .p = &plan };
        const root = try ast.parse(a, source, path, loc);
        if (root.count() != 2) return error.InvalidBuild;
        const first_is_build = root.at(0).tag() == .function;
        const imp = root.at(@intFromBool(first_is_build));
        if (imp.tag() != .binding or !eq(imp.first(), "const") or imp.at(0).id != 0 or
            !eq(imp.importPath() orelse return error.InvalidBuild, "\"std\"")) return error.InvalidBuild;
        plan.std_name = imp.text();
        const build = root.at(@intFromBool(!first_is_build));
        build.mark();
        if (build.tag() != .function or !eq(build.first(), "pub") or !eq(build.text(), "build") or build.at(0).count() != 1 or build.at(1).id != 0) return error.InvalidBuild;
        const arg = build.at(0).at(0);
        const ty = plan.pool.resolve(a, arg.at(0), plan.std_name) catch |err| switch (err) {
            error.UnknownParameterType => return error.InvalidBuild,
            else => return err,
        };
        if (ty != .builder or eq(arg.first(), "comptime")) return error.InvalidBuild;
        const name = arg.text();
        if (eq(name, plan.std_name)) return error.DuplicateLocal;
        try vm.vars.append(a, .{ .name = name, .value = .{ .builder = &project } });
        if (try vm.run(build.at(2)) != null) return error.InvalidBuild;
        if (project.root.len == 0) return error.MissingRoot;
        return project;
    }
};
const Names = std.StringHashMapUnmanaged(S);
const Import = struct { module: S, key: S };
const Scope = struct {
    raw: ?*Fields = null,
    symbols: std.StringHashMapUnmanaged(Map) = .empty,
    entries: Map = .empty,
    regions: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    imports: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(Import)) = .empty,
    exports: std.StringHashMapUnmanaged(struct { kind: S, id: S }) = .empty,
    parent: ?*const Names = null,
    aliases: ?*const Names = null,

    fn lookup(scope: *const Scope, kind: S, id: S) ?*Field {
        const m = scope.symbols.get(kind) orelse return null;
        return m.get(id);
    }
    fn register(scope: *Scope, a: A, f: *Field) !void {
        if (f.id.len != 0) {
            const m = try scope.symbols.getOrPut(a, f.kind);
            if (!m.found_existing) m.value_ptr.* = .empty;
            if (m.value_ptr.contains(f.id)) return error.DuplicateWatSymbol;
            try m.value_ptr.put(a, f.id, f);
        }
        if (f.key.len != 0) {
            if (scope.entries.contains(f.key)) return error.DuplicateExport;
            try scope.entries.put(a, f.key, f);
        }
    }
    // Track named imports and explicit exports separately from the mutable
    // field index. Providers can be declared later in the same parent.
    fn declaration(scope: *Scope, a: A, f: *Field) !void {
        var l = Lex{ .text = f.raw };
        _ = try l.next();
        _ = try l.next();
        const imp = eq(f.kind, "import");
        const module = if (imp) try unquote(try l.next()) else "";
        const key = try unquote(try l.next());
        if (!eq(try l.next(), "(")) return;
        const kind = try l.next();
        const id = try l.next();
        if (!starts(id, "$")) return;
        if (imp) {
            const table = try scope.imports.getOrPut(a, kind);
            if (!table.found_existing) table.value_ptr.* = .empty;
            try table.value_ptr.put(a, id, .{ .module = module, .key = key });
        } else try scope.exports.put(a, key, .{ .kind = kind, .id = id });
    }
};
pub const Plan = struct {
    pool: types.Pool = .{},
    a: A,
    io: std.Io,
    base: S,
    files: std.ArrayList(File) = .empty,
    owner: S = "",
    resolver: ?struct {
        context: *anyopaque,
        lookup: *const fn (*anyopaque, S) anyerror!?Value,
    } = null,
    imports: std.StringHashMapUnmanaged(Buf) = .empty,
    exports: std.StringHashMapUnmanaged(Buf) = .empty,
    bodies: std.StringHashMapUnmanaged(Buf) = .empty,
    fields: Fields = .empty,
    data: Buf = .empty,
    scopes: std.StringHashMapUnmanaged(Scope) = .empty,
    std_name: S = "",
    input: ?S = null,
    probes: ?*@import("instrument.zig").Probes = null,
    boundary: bool = false,
    generated_file: ?usize = null,
    pub fn init(a: A, io: std.Io, path: S) Plan {
        return .{ .a = a, .io = io, .base = std.fs.path.dirname(path) orelse "." };
    }
    fn read(p: *Plan, path: S) !S {
        const full = try std.fs.path.resolveAlloc(p.a, &.{ p.base, path });
        return std.Io.Dir.cwd().readFileAlloc(p.io, full, p.a, .limited(64 * 1024 * 1024));
    }
    fn collect(p: *Plan, text: S, owner: S, file: ?usize) !Fields {
        var fields: Fields = .empty;
        var l = Lex{ .text = text };
        while (try Field.read(&l, owner)) |f| {
            const ptr = try p.a.create(Field);
            ptr.* = f;
            ptr.file = file;
            try fields.append(p.a, ptr);
        }
        return fields;
    }
    pub fn scopeFor(p: *Plan, owner: S) !*Scope {
        const entry = try p.scopes.getOrPut(p.a, owner);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }
    fn fieldsFor(p: *Plan, owner: S) *Fields {
        if (p.scopes.getPtr(owner)) |scope| if (scope.raw) |fs| return fs;
        return &p.fields;
    }
    // A complete .wat import remains a separate linker input, outside
    // the fragment instrumentation stream.
    pub fn importWat(p: *Plan, owner: S, text: S) !void {
        var lex = Lex{ .text = text };
        if (!eq(try lex.next(), "(") or !eq(try lex.next(), "module")) return error.ExpectedModule;
        if (starts(try lex.peek(), "$")) _ = try lex.next();
        const start = lex.pos;
        try lex.close();
        const fields = try p.a.create(Fields);
        fields.* = try p.collect(text[start .. lex.pos - 1], owner, null);
        if ((try lex.next()).len != 0) return error.TrailingInput;
        const scope = try p.scopeFor(owner);
        scope.raw = fields;
        for (fields.items) |f| {
            if (has("import export", f.kind)) try scope.declaration(p.a, f);
            try scope.register(p.a, f);
            f.registered = true;
        }
    }
    pub fn renderWat(p: *Plan, owner: S) !S {
        var buf: Buf = .empty;
        try buf.appendSlice(p.a, "(module\n");
        for (p.fieldsFor(owner).items) |f| {
            try buf.appendSlice(p.a, try f.render(p.a));
            try buf.append(p.a, '\n');
        }
        try buf.append(p.a, ')');
        return buf.items;
    }
    fn index(p: *Plan, f: *Field) !void {
        if (f.registered) return error.AlreadyRegistered;
        try (try p.scopeFor(f.owner)).register(p.a, f);
        f.registered = true;
    }
    fn unindex(p: *Plan, f: *Field) void {
        const scope = p.scopes.getPtr(f.owner).?;
        if (f.id.len != 0) _ = scope.symbols.getPtr(f.kind).?.remove(f.id);
        if (f.key.len != 0) _ = scope.entries.remove(f.key);
        f.registered = false;
    }
    fn add(p: *Plan, f: *Field) !void {
        try p.index(f);
        try p.fieldsFor(f.owner).append(p.a, f);
    }
    pub fn lookup(p: *Plan, owner: S, kind: S, id: S) ?*Field {
        const scope = p.scopes.getPtr(owner) orelse return null;
        return scope.lookup(kind, id);
    }
    fn exported(p: *Plan, owner: S, key: S) ?*Field {
        const scope = p.scopes.getPtr(owner) orelse return null;
        if (scope.entries.get(key)) |f| return f;
        const ex = scope.exports.get(key) orelse return null;
        return scope.lookup(ex.kind, ex.id);
    }
    fn target(p: *Plan, r: Ref) ?*Field {
        const id = r.change orelse r.name;
        const scope = p.scopes.getPtr(r.owner) orelse return null;
        if (scope.lookup(r.kind, id)) |f| return f;
        if (scope.imports.get(r.kind)) |by_id| {
            if (by_id.get(id)) |imp| {
                const local = if (scope.aliases) |names| names.get(imp.module) else null;
                const owner = local orelse (scope.parent orelse return null).get(imp.module) orelse return null;
                const f = p.exported(owner, imp.key) orelse return null;
                return if (eq(f.kind, r.kind)) f else null;
            }
        }
        // Helpers injected into a flat instrumentation unit belong to its root.
        if (p.input != null) return p.lookup("", r.kind, id);
        return null;
    }
    fn include(p: *Plan, name: S) !void {
        const text = try p.read(name);
        const idx = p.files.items.len;
        const fields = try p.collect(text, p.owner, idx);
        try p.bodies.put(p.a, p.owner, p.bodies.get(p.owner) orelse .empty);
        var has_body = false;
        var declarations = false;
        for (fields.items) |f| {
            if (eq(f.kind, "module")) return error.ExpectedWatFields;
            if (eq(f.kind, "import") or eq(f.kind, "export")) {
                try (try p.scopeFor(p.owner)).declaration(p.a, f);
                const dest = if (eq(f.kind, "import")) &p.imports else &p.exports;
                const buf = try dest.getOrPut(p.a, p.owner);
                if (!buf.found_existing) buf.value_ptr.* = .empty;
                try buf.value_ptr.appendSlice(p.a, f.raw);
                try buf.value_ptr.append(p.a, '\n');
                declarations = true;
            } else {
                try p.add(f);
                has_body = true;
            }
        }
        if (has_body) {
            // The instrumentation backend assembles a single module, so
            // cross-module imports and exports must not enter its source.
            if (declarations) {
                var src: Buf = .empty;
                for (fields.items) |f| if (f.registered) {
                    f.offset = src.items.len;
                    try src.appendSlice(p.a, f.raw);
                    try src.append(p.a, '\n');
                };
                try p.files.append(p.a, .{ .path = name, .text = src.items });
            } else try p.files.append(p.a, .{ .path = name, .text = text });
        }
    }
    fn embed(p: *Plan, data: Embedded) !void {
        const bytes = data.bytes;
        const entry = try p.bodies.getOrPut(p.a, p.owner);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        const body = entry.value_ptr;
        const begin = p.data.items.len;
        try p.data.print(p.a, "(data {s} \"", .{data.name});
        const hex = "0123456789abcdef";
        for (bytes) |byte| try p.data.appendSlice(p.a, &.{ '\\', hex[byte >> 4], hex[byte & 15] });
        try p.data.appendSlice(p.a, "\")\n");
        try body.appendSlice(p.a, p.data.items[begin..]);
    }
    fn install(p: *Plan, f: *Field, kind: S, targetName: S) !void {
        // Storage references are graph edges, separate from text edits.
        try f.linkStorage(p.a, kind, targetName);
        if (p.generated_file == null) {
            p.generated_file = p.files.items.len;
            try p.files.append(p.a, .{ .path = "<generated>", .text = "" });
        }
        f.file = p.generated_file;
        try p.add(f);
    }

    fn declareStorage(p: *Plan, op: S, args: []const Value) !void {
        const project = eq(op, "project");
        const flex = eq(op, "flex");
        if (flex and args.len != 3) return error.Arity;
        const arity: usize = if (flex) 3 else if (project) 7 else 6;
        if (args.len < arity or args.len > arity + 1 or args[0] != .namespace) return error.Arity;
        const owner = args[0].namespace;
        const name = try args[1].text();
        const targetName = try args[2].text();
        if (!identifier(name) or (!identifier(targetName) and !eq(targetName, "0"))) return error.InvalidWatName;
        const f = try p.a.create(Field);
        if (flex) {
            // A flexible member has no static extent. Its actual displacement
            // comes from the layout of the prefix, even without verification.
            const anchor = p.target(.{ .owner = owner, .kind = "global", .name = targetName, .op = "storage", .begin = 0, .end = 0 }) orelse return error.UnknownField;
            // A fixed prefix has a link-time end address. The flexible
            // member names that boundary but supplies no storage of its own.
            if (anchor.address) |base| {
                const shape = anchor.storage orelse return error.BadStaticSlot;
                if (shape.relative or shape.window or shape.record_bytes != 0 or shape.flexible) return error.BadStaticSlot;
                const end = std.math.add(u32, base, shape.bytes) catch return error.BadStaticSlot;
                const raw = try std.fmt.allocPrint(p.a, "(global {s} i32 (i32.const {d}))", .{ name, end });
                f.* = .{ .owner = owner, .raw = raw, .kind = "global", .id = name, .original_id = name, .storage = .{
                    .flexible = true,
                    .base = end,
                    .bytes = 0,
                    .alignment = 1,
                    .record_bytes = 0,
                    .view = false,
                } };
                return p.install(f, "global", targetName);
            }
            const moving = anchor.storage != null and anchor.storage.?.relative;
            const header = if (moving) anchor else blk: {
                if (!anchor.mutable or anchor.initial_address == null) return error.BadStaticSlot;
                break :blk p.target(.{ .owner = owner, .kind = "global", .name = anchor.dependency(), .op = "storage", .begin = 0, .end = 0 }) orelse return error.UnknownField;
            };
            const prefix = header.storage orelse return error.BadStaticSlot;
            if (prefix.relative != moving or prefix.window or prefix.record_bytes != 0 or prefix.flexible) return error.BadStaticSlot;
            if (moving and prefix.base != 0) return error.BadStaticSlot;
            const raw = try std.fmt.allocPrint(p.a, "(global {s} i32 (i32.const {d}))", .{ name, prefix.bytes });
            f.* = .{ .owner = owner, .raw = raw, .kind = "global", .id = name, .original_id = name, .storage = .{
                .relative = true,
                .flexible = true,
                .base = prefix.bytes,
                .bytes = 0,
                .alignment = 1,
                .record_bytes = 0,
                .view = false,
            } };
            // Keep the parent edge even when its displacement is zero. The
            // linker resolves the mutable base through the parent.
            return p.install(f, "global", targetName);
        }
        const window = eq(op, "window");
        const view = window or eq(op, "view");
        if (!project and !eq(op, "access")) {
            const lanes = if (args.len == 7) try args[6].u32Value() else 0;
            if (args.len == 7 and lanes == 0) return error.BadStaticSlot;
            var shape = try Layout.Slot.init(try args[3].u32Value(), try args[4].text(), try args[5].u32Value(), lanes, view);
            shape.relative = eq(op, "relative");
            shape.window = window;
            if (shape.relative and (lanes != 0 or @as(u64, shape.base) + shape.bytes > std.math.maxInt(u32))) return error.BadStaticSlot;
            var address = shape.base;
            if (view) {
                const parent = p.target(.{ .owner = owner, .kind = "global", .name = targetName, .op = "storage", .begin = 0, .end = 0 }) orelse return error.UnknownField;
                const container = parent.storage orelse return error.BadStaticSlot;
                if (window and (lanes != 0 or shape.base == 0 or @as(u64, shape.base) + shape.bytes != container.bytes)) return error.BadStaticSlot;
                if (container.record_bytes != 0 or @as(u64, shape.base) + shape.bytes > container.bytes) return error.BadStaticSlot;
                address = std.math.add(u32, parent.address orelse return error.BadStaticSlot, shape.base) catch return error.BadStaticSlot;
            }
            if (address % shape.alignment != 0) return error.BadStaticSlot;
            const raw = try std.fmt.allocPrint(p.a, "(global {s} i32 (i32.const {d}))", .{ name, address });
            f.* = .{ .owner = owner, .raw = raw, .kind = "global", .id = name, .original_id = name, .storage = shape, .address = if (shape.relative) null else address };
            return p.install(f, if (view or shape.relative) "global" else "memory", targetName);
        }
        const slot = p.target(.{ .owner = owner, .kind = "global", .name = targetName, .op = "storage", .begin = 0, .end = 0 }) orelse return error.UnknownField;
        // For a relative array the immediate is a displacement. The
        // caller must supply the actual base as part of its operand.
        const base = slot.address orelse blk: {
            const shape = slot.storage orelse return error.BadStaticSlot;
            if (!shape.relative or shape.flexible) return error.BadStaticSlot;
            break :blk shape.base;
        };
        const ins = try args[3].text();
        const memory = try args[4].text();
        if (!identifier(memory) and !eq(memory, "0")) return error.InvalidWatName;
        const opcode = @import("opcode.zig");
        const code = opcode.ops.get(ins) orelse return error.UnknownOpcode;
        if (opcode.memoryAlignment(code) == null) return error.UnknownOpcode;
        const store = std.mem.find(u8, ins, ".store") != null;
        const ty = ins[0..std.mem.findScalar(u8, ins, '.').?];
        const lane = std.mem.endsWith(u8, ins, "_lane");
        if (lane != (args.len == arity + 1)) return error.Arity;
        const suffix = if (lane) try std.fmt.allocPrint(p.a, " {d}", .{try args[arity].u32Value()}) else "";
        // A parallel view uses the same index from a different origin.
        // Both dependencies participate in specialization and linking.
        var displacement = base;
        if (project) {
            const origin = try args[6].text();
            const anchor = p.target(.{ .owner = owner, .kind = "global", .name = origin, .op = "storage", .begin = 0, .end = 0 }) orelse return error.UnknownField;
            displacement = std.math.sub(u32, slot.address orelse return error.BadStaticSlot, anchor.address orelse return error.BadStaticSlot) catch return error.BadStaticSlot;
        }
        // A biased index may count from one, or from the first nonzero
        // page. Only a linked absolute address can absorb a negative
        // displacement. The memarg remains unsigned, and the original
        // object's lower bound is checked independently of the bias.
        const delta = args[5];
        if (delta != .integer) return error.TypeMismatch;
        if (delta.integer.n < 0 and (project or slot.address == null)) return error.BadStaticSlot;
        const sum = std.math.add(i64, displacement, delta.integer.n) catch return error.BadStaticSlot;
        const offset = std.math.cast(u32, sum) orelse return error.BadStaticSlot;
        const signature = try std.fmt.allocPrint(p.a, "(param i32){s}{s}", .{
            if (store or lane) try std.fmt.allocPrint(p.a, " (param {s})", .{ty}) else "",
            if (!store) try std.fmt.allocPrint(p.a, " (result {s})", .{ty}) else "",
        });
        const raw = try std.fmt.allocPrint(p.a, "(func {s} {s} ({s} {s} offset={d}{s} (local.get 0){s}))", .{ name, signature, ins, if (eq(memory, "0")) "" else memory, offset, suffix, if (store or lane) " (local.get 1)" else "" });
        f.* = .{ .owner = owner, .raw = raw, .kind = "func", .id = name, .original_id = name, .access = .{
            .op = ins,
            .memory = memory,
            .offset = offset,
            .lane = if (lane) try args[arity].u32Value() else null,
        }, .projected = project };
        if (project) try f.linkStorage(p.a, "global", try args[6].text());
        try p.install(f, "global", targetName);
    }
    fn renderFiles(p: *Plan) ![]File {
        const files = try p.a.dupe(File, p.files.items);
        var i: usize = 0;
        for (files, 0..) |*file, id| {
            var b: Buf = .empty;
            var pos: usize = 0;
            while (i < p.fields.items.len and p.fields.items[i].file == id) : (i += 1) {
                const f = p.fields.items[i];
                if (f.offset) |at| {
                    try b.appendSlice(p.a, file.text[pos..at]);
                    pos = at + f.raw.len;
                } else try b.append(p.a, '\n');
                if (p.probes.?.mode == .address) {
                    for (try f.references(p.a)) |ref| {
                        if (!eq(ref.op, "global.get") and !eq(ref.op, "call")) continue;
                        const slot = p.target(ref) orelse continue;
                        if (slot.access) |access| try file.accessors.put(p.a, ref.change orelse ref.name, access);
                        if (slot.address) |base| try file.static_bases.put(p.a, ref.change orelse ref.name, base);
                    }
                }
                try b.appendSlice(p.a, try f.render(p.a));
            }
            try b.appendSlice(p.a, file.text[pos..]);
            file.text = b.items;
        }
        if (i != p.fields.items.len) return error.NonFragmentField;
        return files;
    }
    fn instrument(p: *Plan) !void {
        if (p.boundary) return error.DuplicateBoundary;
        p.boundary = true;
        if (p.probes) |probes| p.input = try probes.rewrite(try p.renderFiles(), p.data.items);
        const wat = p.input orelse return;
        var l = Lex{ .text = wat };
        if (!eq(try l.next(), "(") or !eq(try l.next(), "module")) return error.ExpectedModule;
        const begin = l.pos;
        try l.close();
        // Flattening loses module boundaries. Restore them from unambiguous
        // original declarations, leaving new instrumentation in the root.
        var original = Scope{};
        for (p.fields.items) |f| try original.register(p.a, f);
        p.fields = try p.collect(wat[begin .. l.pos - 1], "", null);
        if ((try l.next()).len != 0) return error.TrailingInput;
        var scopes = p.scopes.valueIterator();
        while (scopes.next()) |scope| {
            if (scope.raw != null) continue;
            scope.symbols = .empty;
            scope.entries = .empty;
        }
        for (p.fields.items) |f| {
            const prev = original.lookup(f.kind, f.id) orelse original.entries.get(f.key) orelse continue;
            f.owner = prev.owner;
            // Reachability still needs storage globals when cloning the
            // instrumented graph. Keep instrumented accessor bodies intact.
            f.storage = prev.storage;
            f.address = prev.address;
            if (prev.initial_address) |address| {
                try f.linkStorage(p.a, "global", prev.dependency());
                f.initial_address = address;
            }
        }
        try p.bodies.put(p.a, "", .empty);
        for (p.fields.items) |f| try p.index(f);
    }
    pub fn parameters(p: *Plan, args: R, compile: bool) ![]const Param {
        const params = try p.a.alloc(Param, args.count());
        for (params, 0..) |*arg, i| {
            const node = args.at(i);
            const key = node.text();
            for (params[0..i]) |other| if (eq(other.name, key)) return error.DuplicateLocal;
            const ty = node.at(0);
            if (compile and !eq(node.first(), "comptime")) return error.Syntax;
            arg.* = .{ .name = key, .ty = try p.pool.resolve(p.a, ty, p.std_name) };
        }
        return params;
    }
    pub fn arguments(p: *Plan, call: R, params: []const Param, outer: []const Binding) ![]const Binding {
        var vm = VM{ .a = p.a, .p = p };
        try vm.vars.appendSlice(p.a, outer);
        var buf: [8]Value = undefined;
        const values = try vm.items(call, 1, &buf);
        if (values.len != params.len) return error.Arity;
        const bound = try p.a.alloc(Binding, params.len);
        for (params, values, bound) |param, value, *b| {
            b.* = .{ .name = param.name, .value = try vm.coerce(value, param.ty) };
        }
        return bound;
    }
    pub fn memoryLimits(p: *Plan, call: R, bindings: []const Binding) ![2]u32 {
        if (call.count() < 2 or call.count() > 3) return error.Arity;
        var vm = VM{ .a = p.a, .p = p };
        try vm.vars.appendSlice(p.a, bindings);
        var limits = [2]u32{ 0, 65536 };
        for (call.children()[1..], 0..) |id, i| {
            const value = try vm.expr(call.get(id));
            if (value != .integer) return error.TypeMismatch;
            limits[i] = std.math.cast(u32, value.integer.n) orelse return error.InvalidMemoryLimits;
        }
        if (limits[0] > limits[1] or limits[1] > 65536) return error.InvalidMemoryLimits;
        return limits;
    }
    pub fn evaluateWith(p: *Plan, body: R, bindings: []const Binding) !void {
        var vm = VM{ .a = p.a, .p = p, .params = bindings };
        try vm.vars.appendSlice(p.a, bindings);
        _ = try vm.run(body);
    }
    pub fn finish(p: *Plan) !void {
        if ((p.probes != null) and !p.boundary) return error.MissingInstrumentationBoundary;
        for (p.fields.items) |f| {
            const body = p.bodies.getPtr(if (p.input != null) "" else f.owner) orelse return error.UnknownWatOwner;
            try body.append(p.a, '\n');
            try body.appendSlice(p.a, try f.render(p.a));
        }
    }
    pub fn source(p: *Plan, path: S) !?S {
        const body = p.bodies.get(path) orelse return null;
        const imports = p.imports.get(path) orelse Buf.empty;
        const exports = p.exports.get(path) orelse Buf.empty;
        return try std.mem.concat(p.a, u8, &.{ "(module\n", imports.items, body.items, "\n", exports.items, ")" });
    }
};
fn identifier(s: S) bool {
    if (s.len < 2 or s[0] != '$') return false;
    for (s[1..]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-./:<=>?@\\^_~|", c) == null) return false;
    return true;
}
const VM = struct {
    a: A,
    p: *Plan,
    vars: std.ArrayList(Binding) = .empty,
    funcs: std.StringHashMapUnmanaged(Fn) = .empty,
    floor: usize = 0,
    params: []const Binding = &.{},
    depth: usize = 0,
    fuel: usize = 10_000_000,
    fn tick(v: *VM) !void {
        if (v.fuel == 0) return error.ComptimeLimit;
        v.fuel -= 1;
    }
    fn binding(v: *VM, name: S) ?*Binding {
        var i = v.vars.items.len;
        while (i > v.floor) {
            i -= 1;
            if (eq(v.vars.items[i].name, name)) return &v.vars.items[i];
        }
        return null;
    }
    fn sliceType(v: *VM, elem: Type) !Type {
        return v.p.pool.intern(v.a, .{ .kind = .slice, .element = elem });
    }
    fn sequence(v: *VM, elem: Type) !Value {
        return Value.sequence(v.a, try v.sliceType(elem));
    }
    // An anonymous literal can still take its type from the destination.
    // Once inferred, the element type survives slicing down to zero items.
    fn infer(v: *VM, value: Value) anyerror!Value {
        if (value.typeId() != .literal) return value;
        if (value.list.items.items.len == 0) return error.CannotInferElement;
        const first = try v.infer(value.list.items.items[0]);
        return v.coerce(value, try v.sliceType(first.typeId()));
    }
    fn coerce(v: *VM, value: Value, ty: Type) anyerror!Value {
        const actual = value.typeId();
        if (actual == ty) return value;
        if (value == .integer and (ty == .byte or ty == .int)) {
            if (ty == .byte and std.math.cast(u8, value.integer.n) == null) return error.TypeMismatch;
            return .{ .integer = .{ .n = value.integer.n, .ty = ty } };
        }
        const target = v.p.pool.get(ty) orelse return error.TypeMismatch;
        if (target.kind == .array_list) return error.TypeMismatch;
        const size = value.len() catch return error.TypeMismatch;
        if (target.kind == .array and size != target.len) return error.TypeMismatch;
        if (actual != .literal) {
            const src = v.p.pool.get(actual) orelse return error.TypeMismatch;
            if (src.element != target.element) return error.TypeMismatch;
            if (value == .string) return .{ .string = .{ .data = value.string.data, .ty = ty } };
            // Immutable sequences can share their values and field lookup index.
            const view = try v.a.create(List);
            view.* = value.list.*;
            view.ty = ty;
            return .{ .list = view };
        }
        if (target.element == .byte) {
            const buf = try v.a.alloc(u8, size);
            for (buf, value.list.items.items) |*dest, item| {
                try v.tick();
                dest.* = @intCast((try v.coerce(item, .byte)).integer.n);
            }
            return .{ .string = .{ .data = buf, .ty = ty } };
        }
        const out = try Value.sequence(v.a, ty);
        for (value.list.items.items) |item| {
            try v.tick();
            try out.list.add(v.a, try v.coerce(item, target.element));
        }
        return out;
    }
    fn concat(v: *VM, left: Value, right: Value) !Value {
        if ((left != .list and left != .string) or (right != .list and right != .string)) return error.TypeMismatch;
        const known = v.p.pool.get(left.typeId()) orelse v.p.pool.get(right.typeId());
        const ty = if (known) |k| try v.sliceType(k.element) else .literal;
        const lhs = try v.coerce(left, ty);
        const rhs = try v.coerce(right, ty);
        if (ty == .bytes) {
            if (lhs.string.data.len + rhs.string.data.len > 64 * 1024 * 1024) return error.ComptimeLimit;
            return Value.str(try std.mem.concat(v.a, u8, &.{ lhs.string.data, rhs.string.data }));
        }
        const out = try Value.sequence(v.a, ty);
        try v.copyItems(out.list, lhs.list.items.items);
        try v.copyItems(out.list, rhs.list.items.items);
        return out;
    }
    // A method borrows its receiver. Reading a list as a value instead
    // shares its storage until the first write through either binding.
    fn append(v: *VM, receiver: R, item: Value) !Value {
        var node = receiver;
        while (node.tag() == .group) node = node.at(0);
        if (node.tag() != .name) return error.Immutable;
        const dest = v.binding(node.text()) orelse return error.UnknownComptimeName;
        const ty = dest.write_type orelse return error.Immutable;
        var array = dest.value.array;
        const elem = v.p.pool.get(ty).?.element;
        const x = try v.coerce(item, elem);
        if (array.shared) {
            const copy = try v.a.create(ArrayList);
            copy.* = .{ .ty = array.ty };
            try v.copyItems(&copy.data, array.data.items.items);
            dest.value.array = copy;
            array = copy;
        }
        try array.data.add(v.a, x);
        return .none;
    }
    fn method(v: *VM, x: Value, op: S, args: []const Value) anyerror!Value {
        const a = v.a;
        const p = v.p;
        const n = args.len;
        switch (x) {
            .builder => |b| {
                if (eq(op, "addRootModule") and n == 1) {
                    if (b.root.len != 0) return error.DuplicateRoot;
                    const file = try args[0].text();
                    if (!std.mem.endsWith(u8, file, ".waz") or eq(std.fs.path.basename(file), "build.waz")) return error.ExpectedWazSource;
                    b.root = try std.fs.path.resolveAlloc(a, &.{ b.base, file });
                    return .{ .root = b };
                }
                if (eq(op, "addWatModule") and n == 0) {
                    const pkg = try a.create(Package);
                    pkg.* = .{};
                    return .{ .package = pkg };
                }
                if (eq(op, "setTestRoot") and n == 1) {
                    if (b.test_root != null) return error.DuplicateTestRoot;
                    b.test_root = try std.fs.path.resolveAlloc(a, &.{ b.base, try args[0].text() });
                    return .none;
                }
                if (eq(op, "setInstrumentation") and n == 1) {
                    if (b.instrumentation != null) return error.DuplicateInstrumentation;
                    b.instrumentation = try std.fs.path.resolveAlloc(a, &.{ b.base, try args[0].text() });
                    return .none;
                }
                if (eq(op, "setOutput") and n == 1) {
                    const file = try args[0].text();
                    if (!std.mem.endsWith(u8, file, ".wasm")) return error.InvalidOutput;
                    b.output = try std.fs.path.resolveAlloc(a, &.{ b.base, file });
                    return .none;
                }
                if ((eq(op, "setOptimizeLevel") or eq(op, "setAlwaysInlineMaxSize")) and n == 1) {
                    if (args[0] != .integer) return error.ExpectedInteger;
                    const num = std.math.cast(u32, args[0].integer.n) orelse return error.InvalidBuildOption;
                    if (eq(op, "setOptimizeLevel")) {
                        if (num > 4) return error.InvalidBuildOption;
                        b.level = num;
                    } else b.inline_limit = num;
                    return .none;
                }
            },
            .root => |b| {
                if (eq(op, "addImport") and n == 2 and args[1] == .package) {
                    const name = try args[0].text();
                    if (name.len == 0 or std.mem.findAny(u8, name, "./\\") != null) return error.InvalidModuleName;
                    if (b.imports.contains(name)) return error.DuplicateModule;
                    try b.imports.put(a, name, args[1].package);
                    return .none;
                }
            },
            .package => |pkg| {
                if (eq(op, "addFile") and n == 1) {
                    const file = try args[0].text();
                    if (!std.mem.endsWith(u8, file, ".wat")) return error.ExpectedWatFields;
                    try pkg.files.append(a, file);
                    return .none;
                }
                if (eq(op, "embed")) {
                    const data = try Embedded.read(p, args);
                    try pkg.embeds.append(a, data);
                    return Value.num(@intCast(data.bytes.len));
                }
            },
            .debug => {
                if (eq(op, "assert")) {
                    if (n != 1) return error.Arity;
                    if (!try args[0].truth()) return error.ComptimeAssertion;
                    return .none;
                }
            },
            .wat => {
                if (has("array view window relative flex access project", op)) {
                    try p.declareStorage(op, args);
                    return .none;
                }
                if (eq(op, "instrument") and n == 0) {
                    try p.instrument();
                    return .none;
                }
                if (eq(op, "reachable") and n == 2 and args[0] == .list and args[1] == .list) {
                    // Copyable closure in stable breadth-first order. Memory
                    // mappings and shared state are chosen by the caller.
                    const out = try v.sequence(.field);
                    for (args[0].list.items.items) |item| {
                        if (item != .field) return error.UnknownField;
                        if (!out.list.seen.contains(item.field)) try out.list.add(a, item);
                    }
                    var i: usize = 0;
                    while (i < out.list.items.items.len) : (i += 1) {
                        const f = out.list.items.items[i].field;
                        for (try f.references(a)) |r| {
                            try v.tick();
                            if (eq(r.kind, "memory")) continue;
                            const target = p.target(r) orelse continue;
                            // A bound address follows its storage when a closure
                            // is copied to another memory, even if immutable.
                            if (!eq(target.kind, "func") and !target.mutable and target.storage == null and target.initial_address == null) continue;
                            if (args[1].list.seen.contains(target) or out.list.seen.contains(target)) continue;
                            try out.list.add(a, .{ .field = target });
                        }
                    }
                    return out;
                }
                if (eq(op, "func") or eq(op, "global") or eq(op, "memory") or eq(op, "find")) {
                    const count: usize = if (eq(op, "find")) 2 else 1;
                    if (n != count and n != count + 1) return error.Arity;
                    const owner = if (n == count) p.owner else if (args[0] == .namespace) args[0].namespace else return error.ExpectedModule;
                    const id = try args[n - 1].text();
                    const field = p.lookup(owner, if (count == 2) try args[n - 2].text() else op, id);
                    return if (field) |f| .{ .field = f } else .none;
                }
                if (eq(op, "add")) {
                    if (n != 2) return error.Arity;
                    if (args[0] != .namespace) return error.ExpectedModule;
                    if (args[1] != .field) return error.TypeMismatch;
                    const field = args[1].field;
                    if (!eq(field.owner, args[0].namespace)) return error.WrongModule;
                    try p.add(field);
                    return .none;
                }
                if (eq(op, "insertAfter") and n == 2 and args[0] == .field and args[1] == .field) {
                    const fields = p.fieldsFor(args[0].field.owner);
                    const at = std.mem.findScalar(*Field, fields.items, args[0].field) orelse return error.UnknownField;
                    const copy = args[1].field;
                    if (copy.offset != null) return error.ExpectedClone;
                    copy.file = args[0].field.file;
                    if (!eq(copy.owner, args[0].field.owner)) return error.WrongModule;
                    try fields.insert(a, at + 1, copy);
                    try p.index(copy);
                    return .none;
                }
                if (eq(op, "fields") and n <= 1) {
                    const owner = if (n == 0) p.owner else if (args[0] == .namespace) args[0].namespace else return error.ExpectedModule;
                    const list = try v.sequence(.field);
                    for (p.fieldsFor(owner).items) |f| if (eq(f.owner, owner)) try list.list.add(a, .{ .field = f });
                    return list;
                }
            },
            .field => |f| {
                if (n == 0) {
                    if (eq(op, "owner")) return .{ .namespace = f.owner };
                    if (eq(op, "kind")) return Value.str(f.kind);
                    if (eq(op, "name")) return Value.str(f.id);
                    if (eq(op, "exportName")) return Value.str(f.key);
                    if (eq(op, "mutable")) return Value.booleanOf(f.mutable);
                    if (eq(op, "initializer")) {
                        if (f.initial_address != null) return Value.str(try std.fmt.allocPrint(a, "(global.get {s})", .{f.dependency()}));
                        return Value.str(f.init);
                    }
                    if (eq(op, "clone")) {
                        const copy = try a.create(Field);
                        copy.* = f.*;
                        copy.offset = null;
                        copy.registered = false;
                        if (f.refs) |rs| copy.refs = try a.dupe(Ref, rs);
                        copy.tail = try f.tail.clone(a);
                        return .{ .field = copy };
                    }
                    if (eq(op, "refs")) {
                        const l = try v.sequence(.ref);
                        for (try f.references(a)) |*ref| try l.list.add(a, .{ .ref = ref });
                        return l;
                    }
                }
                if (n == 1) {
                    if (eq(op, "setInitializer") and args[0] == .field) {
                        try f.initialize(a, args[0].field);
                        return .none;
                    }
                    const name = try args[0].text();
                    if (eq(op, "rename")) {
                        if (!identifier(name)) return error.InvalidWatName;
                        const registered = f.registered;
                        if (registered) p.unindex(f);
                        f.id = name;
                        if (registered) try p.index(f);
                        return .none;
                    }
                    if (eq(op, "setExport")) {
                        if (!has("func global", f.kind) or std.mem.findAny(u8, name, "\"\\\r\n") != null) return error.InvalidExport;
                        const registered = f.registered;
                        if (registered) p.unindex(f);
                        f.key = name;
                        if (registered) try p.index(f);
                        return .none;
                    }
                    if (eq(op, "append")) {
                        if (!eq(f.kind, "func")) return error.ExpectedFunction;
                        var l = Lex{ .text = name };
                        if (!eq(try l.next(), "(")) return error.ExpectedExpression;
                        try l.close();
                        if ((try l.next()).len != 0) return error.TrailingInput;
                        try f.tail.append(a, '\n');
                        try f.tail.appendSlice(a, name);
                        return .none;
                    }
                }
            },
            .ref => |ref| {
                if (n == 0) {
                    if (eq(op, "kind")) return Value.str(ref.kind);
                    if (eq(op, "op")) return Value.str(ref.op);
                    if (eq(op, "name")) return Value.str(ref.change orelse ref.name);
                    if (eq(op, "target")) {
                        const f = p.target(ref.*) orelse return .none;
                        return .{ .field = f };
                    }
                }
                if (eq(op, "bind") and n == 1) {
                    const id = try args[0].text();
                    if (!identifier(id)) return error.InvalidWatName;
                    ref.change = id;
                    return .none;
                }
            },
            .mem => {
                if (eq(op, "words") and n == 1) {
                    const l = try v.sequence(.bytes);
                    var it = std.mem.tokenizeAny(u8, try args[0].text(), space);
                    while (it.next()) |w| try l.list.add(a, Value.str(w));
                    return l;
                }
                if (eq(op, "contains") and n == 2) {
                    if (args[0] == .list) return Value.booleanOf(args[0].list.contains(args[1]));
                    if (args[0] == .string) {
                        const item = try v.coerce(args[1], .byte);
                        return Value.booleanOf(std.mem.findScalar(u8, args[0].string.data, @intCast(item.integer.n)) != null);
                    }
                }
                if (eq(op, "startsWith") and n == 2) return Value.booleanOf(starts(try args[0].text(), try args[1].text()));
                if (eq(op, "stripPrefix") and n == 2) {
                    const str = try args[0].text();
                    const prefix = try args[1].text();
                    if (!starts(str, prefix)) return error.ExpectedPrefix;
                    return Value.str(str[prefix.len..]);
                }
            },
            else => {},
        }
        return error.InvalidMethodOrArguments;
    }
    fn member(v: *VM, owner: S, key: S) !?Value {
        const scope = v.p.scopes.getPtr(owner) orelse return null;
        if (scope.regions.get(key)) |target| return Value{ .memory = target };
        const f = v.p.exported(owner, key) orelse return null;
        return Value{ .field = f };
    }
    fn items(v: *VM, n: R, skip: usize, buf: *[8]Value) anyerror![]const Value {
        const len = n.count() - skip;
        const out = if (len <= buf.len) buf[0..len] else try v.a.alloc(Value, len);
        for (out, 0..) |*item, i| item.* = try v.expr(n.at(i + skip));
        return out;
    }
    fn copyItems(v: *VM, out: *List, values: []const Value) !void {
        for (values) |item| {
            try v.tick();
            try out.add(v.a, item);
        }
    }
    fn apply(v: *VM, n: R, values: []const Value, borrow: bool) anyerror!Value {
        const tok = n.text();
        switch (n.tag()) {
            .group => return values[0],
            .list => {
                const result = try Value.sequence(v.a, .literal);
                for (values) |x| try result.list.add(v.a, x);
                return result;
            },
            .index => {
                const base = values[0];
                return base.at(try (values[1]).index());
            },
            .slice => {
                const base = values[0];
                const size = try base.len();
                const lo = if (n.at(1).id == 0) 0 else try (values[1]).index();
                const hi = if (n.at(2).id == 0) size else try (values[2]).index();
                if (lo > hi or hi > size) return error.IndexOutOfBounds;
                if (base == .string) return Value.str(base.string.data[lo..hi]);
                if (size == 0 and base.typeId() == .literal) return base;
                const typed = try v.infer(base);
                if (typed == .string) return Value.str(typed.string.data[lo..hi]);
                const ty = try v.sliceType(v.p.pool.get(typed.typeId()).?.element);
                if (lo == 0 and hi == size) return v.coerce(typed, ty);
                const out = try Value.sequence(v.a, ty);
                try v.copyItems(out.list, typed.list.items.items[lo..hi]);
                return out;
            },
            .number => return Value.num(try std.fmt.parseInt(i64, tok, 10)),
            .string => return Value.str(try unquote(tok)),
            .name => {
                if (eq(tok, "true") or eq(tok, "false")) return Value.booleanOf(eq(tok, "true"));
                if (eq(tok, "null")) return .none;
                if (v.binding(tok)) |b| {
                    if (!borrow and b.value == .array) b.value.array.shared = true;
                    return b.value;
                }
                if (v.p.resolver) |resolver| {
                    if (try resolver.lookup(resolver.context, tok)) |value| return value;
                }
                return error.UnknownComptimeName;
            },
            .unary => {
                const x = values[0];
                if (eq(tok, "!")) return Value.booleanOf(!try x.truth());
                if (x != .integer) return error.TypeMismatch;
                return Value.num(try std.math.sub(i64, 0, x.integer.n));
            },
            .member => {
                const base = n.at(0);
                if (base.tag() == .name and eq(base.text(), v.p.std_name)) {
                    if (eq(tok, "debug")) return .debug;
                    if (eq(tok, "mem")) return .mem;
                    if (eq(tok, "wat")) return .wat;
                    return error.UnknownComptimeName;
                }
                const x = values[0];
                if (x == .root and eq(tok, "import_symbols")) return Value.booleanOf(x.root.import_symbols);
                if (x == .array_type and eq(tok, "empty")) {
                    const array = try v.a.create(ArrayList);
                    array.* = .{ .ty = x.array_type };
                    return .{ .array = array };
                }
                if ((x == .string or x == .list) and eq(tok, "len")) return Value.num(@intCast(try x.len()));
                if (x == .array and eq(tok, "items")) {
                    const elem = v.p.pool.get(x.array.ty).?.element;
                    if (elem == .byte) return v.coerce(.{ .list = &x.array.data }, .bytes);
                    const out = try v.sequence(elem);
                    try v.copyItems(out.list, x.array.data.items.items);
                    return out;
                }
                if (x != .namespace) return error.ExpectedModule;
                return try v.member(x.namespace, tok) orelse error.UnknownExport;
            },
            .call => {
                const fn_node = n.at(0);
                if (fn_node.tag() == .member and eq(fn_node.text(), "ArrayList") and fn_node.at(0).tag() == .name and eq(fn_node.at(0).text(), v.p.std_name)) {
                    if (n.count() != 2) return error.Arity;
                    const elem = try v.p.pool.resolve(v.a, n.at(1), v.p.std_name);
                    return .{ .array_type = try v.p.pool.intern(v.a, .{ .kind = .array_list, .element = elem }) };
                }
                const receiver = if (fn_node.tag() == .member) values[0] else null;
                const args = values[1..];
                fn_node.mark();
                if (receiver) |obj| {
                    if (obj == .array and eq(fn_node.text(), "append")) {
                        if (args.len != 1) return error.Arity;
                        return v.append(fn_node.at(0), args[0]);
                    }
                    return v.method(obj, fn_node.text(), args);
                }
                if (fn_node.tag() == .builtin) {
                    if (!eq(fn_node.text(), "field")) return error.UnknownBuiltin;
                    if (args.len != 2) return error.Arity;
                    if (args[0] != .namespace) return error.ExpectedModule;
                    return try v.member(args[0].namespace, try args[1].text()) orelse .none;
                }
                return error.UnknownComptimeFunction;
            },
            .binary => {},
            else => return error.ExpectedExpression,
        }
        const op = tok;
        var result = values[0];
        const rhs = values[1];
        n.mark();
        if (eq(op, "++")) return v.concat(result, rhs);
        if (eq(op, "==") or eq(op, "!=")) result = Value.booleanOf(result.same(rhs) == eq(op, "==")) else if (result == .integer and rhs == .integer) {
            const a = result.integer.n;
            const b = rhs.integer.n;
            result = switch (op[0]) {
                '+' => Value.num(try std.math.add(i64, a, b)),
                '-' => Value.num(try std.math.sub(i64, a, b)),
                '*' => Value.num(try std.math.mul(i64, a, b)),
                '<' => Value.booleanOf(if (eq(op, "<=")) a <= b else a < b),
                '>' => Value.booleanOf(if (eq(op, ">=")) a >= b else a > b),
                else => unreachable,
            };
        } else return error.TypeMismatch;

        return result;
    }
    const ct = @import("ct.zig");
    const Frame = struct {
        const Cursor = struct { value: Value, pos: usize = 0 };
        const Call = struct { floor: usize, depth: usize, scopes: usize, loops: usize, ty: Type };
        v: *VM,
        root: R,
        calls: std.ArrayList(Call) = .empty,
        scopes: std.ArrayList(usize) = .empty,
        loops: std.ArrayList(Cursor) = .empty,
        stack: std.ArrayList(Value) = .empty,
        result: ?Value = null,
        err: ?anyerror = null,
        pub fn step(f: *Frame, op: ct.Op, id: u32, argc: u32) anyerror!u32 {
            const v = f.v;
            const n = f.root.get(id);
            switch (op) {
                .push_call => {
                    const callee = n.at(0);
                    callee.mark();
                    const func = v.funcs.get(callee.text()) orelse return error.UnknownComptimeFunction;
                    const args = f.stack.items[f.stack.items.len - argc + 1 ..];
                    if (args.len != func.params.len) return error.Arity;
                    try f.calls.append(v.a, .{ .floor = v.floor, .depth = v.depth, .scopes = f.scopes.items.len, .loops = f.loops.items.len, .ty = func.result });
                    v.floor = v.vars.items.len;
                    try v.vars.appendSlice(v.a, v.params);
                    for (func.params, args) |param, arg| try v.vars.append(v.a, .{ .name = param.name, .value = try v.coerce(arg, param.ty) });
                    f.stack.shrinkRetainingCapacity(f.stack.items.len - argc);
                },
                .pop_call => {
                    const call = f.calls.pop().?;
                    v.vars.shrinkRetainingCapacity(v.floor);
                    v.floor = call.floor;
                    v.depth = call.depth - 1;
                    f.scopes.shrinkRetainingCapacity(call.scopes);
                    f.loops.shrinkRetainingCapacity(call.loops);
                    try f.stack.append(v.a, try v.coerce(f.result orelse .none, call.ty));
                    f.result = null;
                },
                .statement => {
                    n.mark();
                    try v.tick();
                },
                .begin, .enter => {
                    if (v.depth >= 96) return error.ComptimeDepth;
                    v.depth += 1;
                    if (op == .enter) try f.scopes.append(v.a, v.vars.items.len) else {
                        try v.tick();
                        n.mark();
                    }
                },
                .leave => {
                    v.vars.shrinkRetainingCapacity(f.scopes.pop().?);
                    v.depth -= 1;
                },
                .apply, .borrow => {
                    const base = f.stack.items.len - argc;
                    n.mark();
                    const value = try v.apply(n, f.stack.items[base..], op == .borrow);
                    f.stack.shrinkRetainingCapacity(base);
                    try f.stack.append(v.a, value);
                    v.depth -= 1;
                },
                .discard => _ = f.stack.pop().?,
                .empty => try f.stack.append(v.a, .none),
                .truth => return @intFromBool(try f.stack.pop().?.truth()),
                .iterate => try f.loops.append(v.a, .{ .value = f.stack.pop().? }),
                .next => {
                    const it = &f.loops.items[f.loops.items.len - 1];
                    if (it.pos >= try it.value.len()) return 0;
                    try v.tick();
                    try v.vars.append(v.a, .{ .name = n.text(), .value = try it.value.at(it.pos) });
                    it.pos += 1;
                    return 1;
                },
                .unbind => _ = v.vars.pop().?,
                .finish => _ = f.loops.pop().?,
                .result => {
                    if (f.scopes.items.len == 1) return error.UnexpectedReturn;
                    f.result = f.stack.pop().?;
                },
                .declare => {
                    if (f.scopes.items.len != 1 or !eq(n.first(), "fn")) return error.NestedFunction;
                    if (v.funcs.contains(n.text())) return error.DuplicateFunction;
                    const args = try v.p.parameters(n.at(0), false);
                    const result = try v.p.pool.resolve(v.a, n.at(1), v.p.std_name);
                    try v.funcs.put(v.a, n.text(), .{ .params = args, .result = result });
                },
                .bind => {
                    if (!has("const var", n.first())) return error.Syntax;
                    var value = f.stack.pop().?;
                    const ann = n.at(0);
                    const mutable = eq(n.first(), "var");
                    if (ann.id != 0) value = try v.coerce(value, try v.p.pool.resolve(v.a, ann, v.p.std_name)) else if (mutable) value = try v.infer(value);
                    const start = f.scopes.items[f.scopes.items.len - 1];
                    for (v.vars.items[start..]) |b| if (eq(n.text(), b.name)) return error.DuplicateLocal;
                    try v.vars.append(v.a, .{ .name = n.text(), .value = value, .write_type = if (mutable) value.typeId() else null });
                },
                .assign => {
                    const lhs = n.at(0);
                    const value = f.stack.pop().?;
                    if (lhs.tag() == .member) {
                        const owner = f.stack.pop().?;
                        if (owner != .root or !eq(lhs.text(), "import_symbols")) return error.Immutable;
                        owner.root.import_symbols = try value.truth();
                    } else {
                        if (lhs.tag() != .name) return error.Syntax;
                        const dest = v.binding(lhs.text()) orelse return error.UnknownComptimeName;
                        const ty = dest.write_type orelse return error.Immutable;
                        dest.value = try v.coerce(value, ty);
                    }
                },
            }
            return 0;
        }
        fn execute(f: *Frame, expression: bool) anyerror!void {
            const v = f.v;
            const floor = v.floor;
            defer v.floor = floor;
            const depth = v.depth;
            defer v.depth = depth;
            const start = v.vars.items.len;
            defer v.vars.shrinkRetainingCapacity(start);
            try ct.execute(f, f.root, expression, v.p.std_name);
        }
    };
    fn expr(v: *VM, n: R) anyerror!Value {
        var frame = Frame{ .v = v, .root = n };
        try frame.execute(true);
        return frame.stack.pop().?;
    }
    fn run(v: *VM, body: R) anyerror!?Value {
        var frame = Frame{ .v = v, .root = body };
        try frame.execute(false);
        return frame.result;
    }
};
