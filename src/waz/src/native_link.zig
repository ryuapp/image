//! Link Waz and WAT definitions and write Wasm sections. Scopes retain the original
//! index spaces until imports and aliases have been resolved.
const std = @import("std");
const sema = @import("sema.zig");
const ir = @import("ir.zig");
const encode = @import("native_encode.zig").encode;
const misc = @import("opcode.zig").misc;
const I = 0x7f;
const graph = @import("graph.zig");
const C = @import("wat_tokens.zig").Cursor;
const parse = @import("wat_tokens.zig").parse;
const A = std.mem.Allocator;
const S = []const u8;
const B = std.ArrayList(u8);
const Map = std.StringHashMapUnmanaged(*Def);
pub const Kind = enum(u8) { func = 0, memory = 2, global = 3, data = 4 };
pub fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}
pub fn number(s: S) !u32 {
    return std.fmt.parseInt(u32, s, 0);
}
fn kind(s: S) !Kind {
    inline for (std.meta.tags(Kind)) |k| if (eq(s, @tagName(k))) return k;
    return error.UnsupportedField;
}
pub fn typ(s: S) !u8 {
    inline for (.{ "i32", "i64", "f32", "f64", "v128" }, 0..) |t, i| if (eq(s, t)) return 0x7f - i;
    return error.UnknownType;
}
const Bytes = @import("bytes.zig");
pub const Scope = struct {
    u: *graph.Unit,
    ids: [5]Map = @splat(.empty),
    slots: [5]std.ArrayList(*Def) = @splat(.empty),
    pub fn resolve(sc: *Scope, k: Kind, s: S) !*Def {
        const j = @backingInt(k);
        if (s.len > 0 and s[0] == '$') return sc.ids[j].get(s) orelse {
            std.debug.print("unknown {s} {s}\n", .{ @tagName(k), s });
            return error.UnknownName;
        };
        const i = if (s.len == 0) 0 else try number(s);
        if (i >= sc.slots[j].items.len) return error.BadIndex;
        return sc.slots[j].items[i];
    }
};
const StaticSlot = struct {
    window: bool = false,
    id: u32,
    memory: S,
    parent: ?S = null,
    memory_index: ?u32 = null,
    alignment: u32,
    base: u32,
    bytes: u32,
    record_bytes: u32,
    backing: ?u32 = null,
};
pub const Def = struct {
    storage: ?StaticSlot = null,
    initial_slot: ?S = null,
    emitted_global: ?u32 = null,
    fixed_tail: ?S = null,
    relative: ?struct { id: u32, anchor: S, offset: u32, bytes: u32, flexible: bool } = null,
    accessor: ?S = null,
    projection_base: ?S = null,
    ordinal: usize = 0,
    lowered: ?@import("stack_ir.zig") = null,
    preserve: bool = false,
    waz_sig: ?sema.Function = null,
    instructions: []const ir.Inst = &.{},
    root: u32 = 0,
    sc: *Scope,
    k: Kind,
    name: S,
    body: C = .{},
    params: S = "",
    results: S = "",
    locals: S = "",
    names: std.StringHashMapUnmanaged(u32) = .empty,
    lo: u32 = 0,
    hi: ?u32 = null,
    mutable: bool = false,
    ns: ?S = null,
    field: S = "",
    target: ?*Def = null,
    host: bool = false,
    index: ?u32 = null,
    signature: u32 = 0,
    code: S = "",
    pub fn actual(d: *Def) !*Def {
        var p = d;
        var n: usize = 0;
        while (p.target) |q| : (n += 1) {
            if (n > 1024) return error.CircularImport;
            p = q;
        }
        return p;
    }
    fn describe(d: *Def, b: *Bytes) !void {
        switch (d.k) {
            .func => try b.uint(d.signature),
            .memory => {
                try b.byte(@intFromBool(d.hi != null));
                try b.uint(d.lo);
                if (d.hi) |hi| try b.uint(hi);
            },
            .global => {
                try b.raw(d.results);
                try b.byte(@intFromBool(d.mutable));
            },
            .data => unreachable,
        }
    }
};
const proof = @import("proof.zig");
pub const Link = struct {
    plan: ?*@import("expand.zig").Plan = null,
    ordered: bool = false,
    scratch: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),
    report: ?*proof.Report = null,
    a: A,
    defs: std.ArrayList(*Def) = .empty,
    objects: std.ArrayList(*Def) = .empty,
    offsets: std.ArrayList(*Def) = .empty,
    exports: Map = .empty,
    public: std.array_hash_map.String(*Def) = .empty,
    live: [5]std.ArrayList(*Def) = @splat(.empty),
    emitted_globals: ?[]const *Def = null,
    hosts: std.ArrayList(*Def) = .empty,
    start: ?*Def = null,
    types: std.array_hash_map.String(void) = .empty,
    optimize: bool = true,
    time_report: bool = false,
    internal: Map = .empty,
    testing: bool = false,
    // A host trampoline catches traps without unwinding the test itself.
    fn trapCheck(l: *Link, sc: *Scope, callee: S) ![:0]const u8 {
        const target = try l.lookup(callee);
        const key = try std.fmt.allocPrintSentinel(l.a, "__trap_{d}", .{target.ordinal}, 0);
        if (!l.internal.contains(key)) {
            const d = try l.add(sc, .func, key);
            d.params = target.params;
            d.ns = "waz:trap";
            d.field = key;
            try l.internal.put(l.a, key, d);
            if ((try l.public.fetchPut(l.a, key, target)) != null) return error.DuplicateExport;
        }
        return key;
    }

    fn assertionFailed(l: *Link, sc: *Scope, site: S) ![:0]const u8 {
        const key = try std.fmt.allocPrintSentinel(l.a, "__fail_{d}", .{l.defs.items.len}, 0);
        const d = try l.add(sc, .func, key);
        d.ns = "waz:fail";
        d.field = site;
        try l.internal.put(l.a, key, d);
        return key;
    }
    fn register(l: *Link, sem: *sema.Sema, key: S, d: *Def) !void {
        if (d.k != .memory and d.k != .func) return;
        const id = try std.fmt.allocPrintSentinel(l.a, "#{d}", .{d.ordinal}, 0);
        if (d.k == .memory) return sem.memory(key, id, d.lo);
        if (d.waz_sig) |f| return sem.bind(key, f);
        if (d.results.len > 1) return;
        const params = try l.a.alloc(ir.Ty, d.params.len);
        for (params, d.params) |*dest, t| dest.* = ir.Ty.basic(t);
        try sem.bind(key, .{ .name = id, .params = params, .result = ir.Ty.basic(if (d.results.len == 0) 0x40 else d.results[0]) });
    }
    pub fn declarations(l: *Link, sc: *Scope) !void {
        const u = sc.u;
        var sem = sema.Sema{ .testing_std = if (l.testing) u.std_name else "", .testing_name = if (l.testing) u.testing_name else "", .a = l.a, .prefix = u.prefix, .bindings = u.bindings };
        var needs_sem = false;
        for (u.symbols.values()) |sym| {
            const key = sym.node.text();
            const d = switch (sym.target) {
                .memory => |name| l.internal.get(name) orelse return error.UnknownRegion,
                .external => |name| l.exports.get(name) orelse if (l.testing and l.public.contains(key)) l.public.get(key).? else return error.MissingExport,
                .function => {
                    needs_sem = true;
                    continue;
                },
                else => continue,
            };
            if (sym.node.tag() == .binding and sym.node.at(0).id != 0 and d.k != .memory) return error.TypeMismatch;
            try l.register(&sem, key, d);
            if (sym.target == .memory) sem.memories.getPtr(key).?.allocator = u.allocators.get(key);
            if (sym.exposed(u) and !(l.testing and l.public.get(key) == d)) try l.expose(u, key, d);
        }
        if (!needs_sem) return;
        var ns = u.names.iterator();
        while (ns.next()) |n| {
            var ex = l.exports.iterator();
            while (ex.next()) |entry| {
                const key = entry.key_ptr.*;
                const prefix = n.value_ptr.*;
                if (std.mem.startsWith(u8, key, prefix)) {
                    const name = try std.mem.concat(l.a, u8, &.{ n.key_ptr.*, ".", key[prefix.len..] });
                    try l.register(&sem, name, entry.value_ptr.*);
                }
            }
        }
        for (u.symbols.values()) |sym| {
            if (sym.target != .function or sym.node.tag() != .function) continue;
            try sem.declare(sym.node);
            const f = sem.funcs.get(sym.node.text()).?;
            const d = try l.add(sc, .func, f.name);
            d.waz_sig = f;
            d.preserve = f.policy == .never_inline;
            try l.internal.put(l.a, f.name, d);
            const params = try l.a.alloc(u8, f.params.len);
            for (params, f.params) |*dest, t| dest.* = t.wasm;
            d.params = params;
            if (f.result.wasm != 0x40) d.results = try l.a.dupe(u8, &.{f.result.wasm});
        }
        for (u.symbols.values()) |sym| {
            if (sym.target != .function) continue;
            const f = sem.funcs.get(sym.target.function) orelse return error.UnknownName;
            if (sym.node.tag() == .binding) try sem.bind(sym.node.text(), f);
            if (sym.exposed(u)) try l.expose(u, sym.node.text(), try l.lookup(f.name));
        }
        for (u.symbols.values()) |sym| {
            if (sym.target != .function or sym.node.tag() != .function) continue;
            const d = try l.lookup(sem.funcs.get(sym.node.text()).?.name);
            const root = sem.function(sym.node) catch |err| {
                if (!@import("builtin").is_test) std.debug.print("{s}: {s}: {s}\n", .{ u.path, sym.node.text(), @errorName(err) });
                return err;
            };
            if (sym.node.node().test_name) |raw| {
                const name = if (raw[0] == '"') raw[1 .. raw.len - 1] else raw;
                const key = try std.fmt.allocPrint(l.a, "waz:test:{s}:{s}", .{ u.prefix, name });
                if ((try l.public.fetchPut(l.a, key, d)) != null) return error.DuplicateExport;
            }
            for (sem.body.code.items) |*ins| {
                if (ins.op != .call) continue;
                const call = &ins.op.call;
                if (call.prevent_inline) (try l.lookup(call.name)).preserve = true;
                if (call.expect_trap) call.name = try l.trapCheck(sc, call.name) else if (std.mem.startsWith(u8, call.name, "!")) call.name = try l.assertionFailed(sc, call.name[1..]);
            }
            d.locals = try l.a.dupe(u8, sem.slots.items);
            d.instructions = try l.a.dupe(ir.Inst, sem.body.code.items);
            d.root = root;
        }
    }
    pub fn lookup(l: *Link, name: S) !*Def {
        if (name.len != 0 and name[0] == '#') {
            const i = try number(name[1..]);
            if (i >= l.defs.items.len) return error.UnknownName;
            return l.defs.items[i];
        }
        return l.internal.get(name) orelse return error.UnknownName;
    }

    pub fn add(l: *Link, sc: *Scope, k: Kind, name: S) !*Def {
        const d = try l.a.create(Def);
        d.* = .{ .sc = sc, .k = k, .name = name };
        const j = @backingInt(k);
        if (name.len != 0 and (try sc.ids[j].fetchPut(l.a, name, d)) != null) return error.DuplicateName;
        try sc.slots[j].append(l.a, d);
        d.ordinal = l.defs.items.len;
        try l.defs.append(l.a, d);
        return d;
    }
    pub fn expose(l: *Link, u: *graph.Unit, key: S, d: *Def) !void {
        if (d.waz_sig) |sig| try sig.checkExport();
        const full = try std.mem.concat(l.a, u8, &.{ u.prefix, key });
        if ((try l.exports.fetchPut(l.a, full, d)) != null) return error.DuplicateExport;
        if (u.prefix.len == 0) try l.public.put(l.a, key, d);
    }
    pub fn read(l: *Link, sc: *Scope, source: S) !void {
        var tree = try parse(l.a, source);
        if (!tree.is("module")) return error.ExpectedModule;
        var fields = try (try tree.take()).children();
        try tree.done();
        _ = try fields.name();
        const initial = fields;
        while (fields.more()) {
            const field = try fields.take();
            if (field.is("export") or field.is("start")) continue;
            var f = try field.children();
            var ns: ?S = null;
            var key: S = "";
            var tag = field.text();
            if (field.is("import")) {
                ns = try f.string(l.a);
                key = try f.string(l.a);
                tag = f.text();
                const decl = try f.take();
                try f.done();
                f = try decl.children();
            }
            const k = try kind(tag);
            const d = try l.add(sc, k, try f.name());
            while (f.is("export") or f.is("import")) {
                const sub = try f.take();
                var e = try sub.children();
                if (sub.is("export")) try l.expose(sc.u, try e.string(l.a), d) else {
                    ns = try e.string(l.a);
                    key = try e.string(l.a);
                }
                try e.done();
            }
            d.ns = ns;
            d.field = key;
            const meta = if (l.plan) |plan| plan.lookup(sc.u.prefix, tag, d.name) else null;
            if (meta) |m| if (m.access != null) {
                d.accessor = m.dependency();
                d.projection_base = m.projectionBase();
            };
            switch (k) {
                .func => {
                    var slots: B = .empty;
                    var results: B = .empty;
                    var count: usize = 0;
                    while (f.is("param") or f.is("local") or f.is("result")) {
                        const sub = try f.take();
                        var e = try sub.children();
                        const id = try e.name();
                        if (id.len != 0 and (try d.names.fetchPut(l.a, id, @intCast(slots.items.len))) != null) return error.DuplicateLocal;
                        while (e.more()) {
                            const t = try typ(try e.word());
                            if (sub.is("result")) try results.append(l.a, t) else {
                                try slots.append(l.a, t);
                                if (sub.is("param")) count += 1;
                            }
                            if (id.len != 0) try e.done();
                        }
                    }
                    d.params = slots.items[0..count];
                    d.locals = slots.items;
                    d.results = results.items;
                },
                .global => {
                    if (f.is("mut")) {
                        var e = try (try f.take()).children();
                        d.mutable = true;
                        d.results = try l.a.dupe(u8, &.{try typ(try e.word())});
                        try e.done();
                    } else d.results = try l.a.dupe(u8, &.{try typ(try f.word())});
                    if (meta) |m| if (m.initial_address != null) {
                        if (ns != null or d.results[0] != I) return error.BadStaticSlot;
                        d.initial_slot = m.dependency();
                    };
                    if (meta) |m| if (m.storage) |shape| {
                        if (ns != null or d.mutable or d.results[0] != I or d.name.len == 0) return error.BadStaticSlot;
                        const dep = m.dependency();
                        if (shape.flexible and !shape.relative) {
                            d.fixed_tail = dep;
                        } else if (shape.relative) {
                            d.relative = .{ .id = @intCast(l.offsets.items.len), .anchor = dep, .offset = shape.base, .bytes = shape.bytes, .flexible = shape.flexible };
                            try l.offsets.append(l.a, d);
                        } else {
                            d.storage = .{ .window = shape.window, .id = @intCast(l.objects.items.len), .memory = if (shape.view) "0" else dep, .parent = if (shape.view) dep else null, .base = shape.base, .alignment = shape.alignment, .bytes = shape.bytes, .record_bytes = shape.record_bytes };
                            try l.objects.append(l.a, d);
                        }
                    };
                },
                .memory => {
                    d.lo = try number(try f.word());
                    if (f.more()) d.hi = try number(try f.word());
                    if (d.lo > (d.hi orelse 65536) or (d.hi orelse 0) > 65536) return error.BadLimits;
                    try f.done();
                },
                .data => {},
            }
            if (ns != null) try f.done();
            d.body = f;
        }
        fields = initial;
        while (fields.more()) {
            const field = try fields.take();
            if (field.is("export")) {
                var f = try field.children();
                const key = try f.string(l.a);
                const ref = try f.take();
                var e = try ref.children();
                try l.expose(sc.u, key, try sc.resolve(try kind(ref.text()), try e.word()));
                try e.done();
                try f.done();
            } else if (field.is("start")) {
                if (l.start != null) return error.MultipleStart;
                var f = try field.children();
                l.start = try sc.resolve(.func, try f.word());
                try f.done();
            }
        }
    }
    pub fn bind(l: *Link, allow: bool) !void {
        for (l.defs.items) |d| if (d.ns) |ns| {
            const u = d.sc.u;
            const prefix = u.names.get(ns) orelse (if (u.parent) |p| p.names.get(ns) else null) orelse {
                if (!allow and !(l.testing and (eq(ns, "waz:trap") or eq(ns, "waz:fail")))) return error.UnresolvedImport;
                d.host = true;
                try l.hosts.append(l.a, d);
                _ = try l.use(d);
                continue;
            };
            const key = try std.mem.concat(l.a, u8, &.{ prefix, d.field });
            const target = l.exports.get(key) orelse {
                if (!@import("builtin").is_test) std.debug.print("missing {s}.{s}\n", .{ ns, d.field });
                return error.UnresolvedImport;
            };
            if (target.k != d.k or !eq(d.params, target.params) or !eq(d.results, target.results) or d.mutable != target.mutable or d.lo > target.lo or (d.hi != null and (target.hi orelse 65537) > d.hi.?)) return error.ImportTypeMismatch;
            d.target = target;
            if (d.preserve) (try d.actual()).preserve = true;
        };
        for (l.defs.items) |d| {
            const def = try d.actual();
            if (d.k != .func and def.storage == null and def.relative == null and def.fixed_tail == null) _ = try l.use(d);
        }
        for (l.public.values()) |d| _ = try l.use(d);
        if (l.start) |d| {
            if (d.params.len + d.results.len != 0) return error.InvalidStart;
            _ = try l.use(d);
        }
    }
    // Resolve after imports so aliases identify one physical memory.
    // Placement reserves a logical object, never a guarantee of memory.grow.
    fn placeObjects(l: *Link) !void {
        const relative = try l.a.alloc(@import("proof_report.zig").RelativeView, l.offsets.items.len);
        for (l.offsets.items, relative) |d, *view| {
            const offset = d.relative.?;
            const target = try (try d.sc.resolve(.global, offset.anchor)).actual();
            var base = target;
            var prefix: ?u32 = null;
            if (offset.flexible) {
                if (target.relative) |parent| {
                    if (parent.flexible or parent.offset != 0 or parent.bytes != offset.offset) return error.BadStaticSlot;
                    base = try (try target.sc.resolve(.global, parent.anchor)).actual();
                    prefix = parent.id;
                }
            }
            if (base.host or !base.mutable or base.results[0] != I) return error.BadStaticSlot;
            view.* = .{ .name = d.name, .anchor = base.index orelse return error.BadStaticSlot, .offset = offset.offset, .bytes = offset.bytes, .flexible = offset.flexible, .prefix = prefix };
        }
        if (l.report) |r| r.relative_views = relative;
        const layout = try l.a.alloc(@import("proof_report.zig").StaticObject, l.objects.items.len);
        for (l.objects.items, 0..) |d, i| {
            const slot = &d.storage.?;
            if (slot.parent != null) continue;
            const mem = try (try d.sc.resolve(.memory, slot.memory)).actual();
            const end = @as(u64, slot.base) + slot.bytes;
            if (mem.host or slot.base % slot.alignment != 0 or end > @as(u64, mem.hi orelse 65536) * 65536) return error.BadStaticSlot;
            slot.memory_index = mem.index.?;
            for (l.objects.items[0..i], 0..) |prior, j| {
                if (prior.storage.?.parent != null) continue;
                const p = layout[j];
                if (p.memory == mem.index.? and slot.base < @as(u64, p.base) + p.bytes and p.base < end) return error.OverlappingStaticSlots;
            }
            layout[i] = .{ .name = d.name, .memory = mem.index.?, .base = slot.base, .bytes = slot.bytes, .record_bytes = slot.record_bytes };
        }
        // Imported and cloned parents may follow their children. Walk each
        // unresolved chain once, checking *each* immediate container before
        // flattening to the allocation that owns the physical bytes.
        var path: std.ArrayList(*Def) = .empty;
        defer path.deinit(l.a);
        for (l.objects.items) |d| {
            var parent = d;
            while (parent.storage.?.memory_index == null) {
                if (path.items.len == layout.len) return error.BadStaticSlot;
                try path.append(l.a, parent);
                const name = parent.storage.?.parent orelse return error.BadStaticSlot;
                parent = try (try parent.sc.resolve(.global, name)).actual();
                if (parent.storage == null) return error.BadStaticSlot;
            }
            var parent_id = parent.storage.?.id;
            var container = layout[parent_id];
            while (path.pop()) |child| {
                const slot = &child.storage.?;
                if (container.record_bytes != 0 or @as(u64, slot.base) + slot.bytes > container.bytes) return error.BadStaticSlot;
                if (slot.window and (slot.record_bytes != 0 or slot.base == 0 or @as(u64, slot.base) + slot.bytes != container.bytes)) return error.BadStaticSlot;
                slot.base = std.math.add(u32, container.base, slot.base) catch return error.BadStaticSlot;
                if (slot.base % slot.alignment != 0) return error.BadStaticSlot;
                slot.memory_index = container.memory;
                container = .{ .name = child.name, .memory = container.memory, .base = slot.base, .bytes = slot.bytes, .record_bytes = slot.record_bytes, .backing = container.backing orelse parent_id, .parent = parent_id, .read_window = if (slot.window) parent_id else null };
                slot.backing = container.backing;
                parent_id = slot.id;
                layout[slot.id] = container;
            }
        }
        for (l.defs.items) |d| if (d.initial_slot) |name| {
            const slot = (try (try d.sc.resolve(.global, name)).actual()).storage orelse return error.BadStaticSlot;
            var body = d.body;
            if (!body.is("i32.const")) return error.BadStaticSlot;
            if (body.list()) body = try body.children() else _ = try body.take();
            if (@as(u32, @bitCast(try integer(i32, try body.word()))) != slot.base) return error.BadStaticSlot;
        };
        if (l.report) |r| r.static_objects = layout;
    }
    // Keep one IR identity for each binding, including copies in other
    // memories. Private immutable addresses need only one Wasm global per
    // numeric value. Exported globals have observable object identity.
    pub fn indexGlobals(l: *Link) !void {
        const globals = l.live[3].items;
        for (globals) |d| {
            if (d.initial_slot != null and !d.mutable) break;
        } else return;
        var exported: std.AutoHashMapUnmanaged(*Def, void) = .empty;
        defer exported.deinit(l.a);
        for (l.public.values()) |d| if (d.k == .global) {
            try exported.put(l.a, try d.actual(), {});
        };
        var addresses: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer addresses.deinit(l.a);
        const physical = try l.a.alloc(*Def, globals.len);
        var count: u32 = 0;
        for (globals) |d| {
            if (!d.mutable and !exported.contains(d)) {
                if (d.initial_slot) |name| {
                    const slot = (try (try d.sc.resolve(.global, name)).actual()).storage.?;
                    const entry = try addresses.getOrPut(l.a, slot.base);
                    if (entry.found_existing) {
                        d.emitted_global = entry.value_ptr.*;
                        continue;
                    }
                    entry.value_ptr.* = count;
                }
            }
            d.emitted_global = count;
            physical[count] = d;
            count += 1;
        }
        l.emitted_globals = physical[0..count];
    }
    pub fn use(l: *Link, d: *Def) !u32 {
        const t = try d.actual();
        if (t.storage != null or t.relative != null or t.fixed_tail != null) return error.BadStaticSlot;
        if (t.index) |i| return i;
        const list = &l.live[@backingInt(t.k)];
        t.index = @intCast(list.items.len);
        try list.append(l.a, t);
        return t.index.?;
    }
    pub fn emit(l: *Link) !S {
        defer l.scratch.deinit();
        try l.placeObjects();
        try l.indexGlobals();
        // Encoding a live call assigns its target an index and queues its body.
        const funcs = &l.live[0];
        var i: usize = 0;
        while (i < funcs.items.len) : (i += 1) {
            const d = funcs.items[i];
            if (!d.host) d.code = try encode(l, d, true);
        }
        for (l.defs.items) |d| if (d.k == .func and d.index == null and d.ns == null) {
            _ = try encode(l, d, false);
        };
        if (l.optimize or l.report != null) {
            const roots = try l.a.alloc(bool, funcs.items.len);
            @memset(roots, false);
            for (l.public.values()) |d| if (d.k == .func) {
                roots[(try d.actual()).index.?] = true;
            };
            if (l.start) |d| roots[(try d.actual()).index.?] = true;
            if (l.optimize) {
                const removed = try @import("bounds_checks.zig").run(l.a, &l.scratch, funcs.items, l.live[2].items, roots);
                if (l.time_report) std.debug.print("bounds checks removed: {d} inline, {d} calls\n", .{ removed.guards, removed.calls });
            }
            if (l.report) |r| {
                const initial = try l.a.alloc(proof.Value, l.live[3].items.len);
                const origins = try r.a.alloc(?u32, initial.len);
                @memset(origins, null);
                r.initial_objects = origins;
                @memset(initial, .{});
                for (l.live[3].items, 0..) |def, j| {
                    var body = def.body;
                    if (def.host or def.results[0] != I or !body.is("i32.const")) continue;
                    if (body.list()) body = try body.children() else _ = try body.take();
                    const k: u32 = @bitCast(try integer(i32, try body.word()));
                    initial[j] = .{ .lo = k, .hi = k };
                    if (def.initial_slot) |name| origins[j] = (try (try def.sc.resolve(.global, name)).actual()).storage.?.id;
                }
                for (l.public.values()) |d| if (d.k == .global) {
                    initial[(try d.actual()).index.?] = .{};
                    origins[(try d.actual()).index.?] = null;
                };
                // Active segments are dropped by instantiation. A drop anywhere
                // in the linked module can also precede a later exported call.
                const passive = try l.a.alloc(S, l.live[4].items.len);
                for (l.live[4].items, passive) |segment, *bytes| {
                    var f = segment.body;
                    bytes.* = "";
                    if (f.list()) continue;
                    var content: B = .empty;
                    while (f.more()) try content.appendSlice(l.a, try f.string(l.a));
                    if (content.items.len > std.math.maxInt(u32)) return error.DataTooLarge;
                    bytes.* = content.items;
                }
                for (funcs.items) |d| if (d.lowered) |body| {
                    for (body.code.items) |ins| if (ins.op == misc + 9) {
                        passive[ins.aux] = "";
                    };
                };
                try @import("inference.zig").verify(r, funcs.items, l.live[2].items, roots, initial, l.live[3].items, passive);
            }
        }
        // Binaryen inlining depends on definition order. Keep imports first,
        // discard dead functions and assign final call indices in source order.
        if (l.ordered or l.optimize) {
            const earlier = if (l.ordered) try l.a.dupe(*Def, funcs.items) else null;
            if (earlier) |original| {
                var next: usize = 0;
                while (next < original.len and original[next].host) next += 1;
                for (l.defs.items) |d| {
                    if (d.k != .func or d.ns != null or d.index == null) continue;
                    funcs.items[next] = d;
                    d.index = @intCast(next);
                    next += 1;
                }
            }
            for (funcs.items) |d| if (d.lowered) |*body| {
                if (earlier) |original| for (body.code.items) |*inst| if (inst.op == 16) {
                    inst.arg = original[inst.arg].index.?;
                };
                var buf = Bytes{ .a = l.a };
                try buf.raw(d.code);
                try body.emit(&buf);
                d.code = buf.b.items;
            };
        }
        var out = Bytes{ .a = l.a };
        var b = Bytes{ .a = l.a };
        try out.raw("\x00asm\x01\x00\x00\x00");
        const types = &l.types;
        for (funcs.items) |d| {
            var sig = Bytes{ .a = l.a };
            try sig.byte(0x60);
            try sig.vec(d.params);
            try sig.vec(d.results);
            d.signature = @intCast((try types.getOrPut(l.a, sig.b.items)).index);
        }
        try b.uint(types.count());
        for (types.keys()) |key| try b.raw(key);
        try out.section(1, &b);
        try b.uint(l.hosts.items.len);
        for (l.hosts.items) |d| {
            try b.vec(d.ns.?);
            try b.vec(d.field);
            try b.byte(@backingInt(d.k));
            try d.describe(&b);
        }
        try out.section(2, &b);
        for ([_]u8{ 0, 2, 3 }) |j| {
            const list = if (j == 3) l.emitted_globals orelse l.live[j].items else l.live[j].items;
            var n: usize = 0;
            while (n < list.len and list[n].host) n += 1;
            try b.uint(list.len - n);
            for (list[n..]) |d| {
                try d.describe(&b);
                if (d.k == .global) try b.raw(try encode(l, d, true));
            }
            try out.section(j + 3, &b);
        }
        if (l.public.count() == 0) return error.NoExports;
        try b.uint(l.public.count());
        for (l.public.keys(), l.public.values()) |key, d| {
            try b.vec(key);
            try b.byte(@backingInt(d.k));
            try b.uint((try d.actual()).emitted_global orelse try l.use(d));
        }
        try out.section(7, &b);
        if (l.start) |d| {
            try b.uint(try l.use(d));
            try out.section(8, &b);
        }
        const segments = l.live[4].items;
        try b.uint(segments.len);
        try out.section(12, &b);
        var n: usize = 0;
        while (n < funcs.items.len and funcs.items[n].host) n += 1;
        try b.uint(funcs.items.len - n);
        for (funcs.items[n..]) |d| try b.vec(d.code);
        try out.section(10, &b);
        try b.uint(segments.len);
        for (segments) |d| {
            var f = d.body;
            if (f.list()) {
                var mem: S = "";
                if (f.is("memory")) {
                    var m = try (try f.take()).children();
                    mem = try m.word();
                    try m.done();
                }
                const idx = try l.use(try d.sc.resolve(.memory, mem));
                if (idx == 0) try b.byte(0) else {
                    try b.byte(2);
                    try b.uint(idx);
                }
                var offset = try f.take();
                if (offset.is("offset")) offset = try offset.children();
                if (!offset.is("i32.const")) return error.BadOffset;
                var e = try offset.children();
                try b.byte(0x41);
                try b.sint(try integer(i32, try e.word()));
                try e.done();
                try b.byte(11);
            } else try b.byte(1);
            var content: B = .empty;
            while (f.more()) try content.appendSlice(l.a, try f.string(l.a));
            try b.vec(content.items);
        }
        try out.section(11, &b);
        return out.b.items;
    }
};

pub fn integer(comptime T: type, s: S) !T {
    if (s.len > 0 and s[0] == '-') return std.fmt.parseInt(T, s, 0);
    return @bitCast(try std.fmt.parseInt(@Int(.unsigned, @bitSizeOf(T)), s, 0));
}
