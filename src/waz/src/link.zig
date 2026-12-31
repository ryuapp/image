//! Resolve explicitly named dependencies in the normalized WAT from modules.zig.
//! Missing namespaces require opt-in host imports. Never rewrite quoted strings,
//! locals, block labels, type names, or passive data segment names.
const std = @import("std");
const c = @import("binaryen");
const S = []const u8;
const A = std.mem.Allocator;
const Map = std.StringHashMapUnmanaged(S);
const Module = c.BinaryenModuleRef;
const Buf = std.ArrayList(u8);
const Kind = enum { func, global, memory };
fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}
fn starts(x: S, y: S) bool {
    return std.mem.startsWith(u8, x, y);
}

fn compatible(m: Module, kind: Kind, src: [:0]const u8, dst: [:0]const u8, ex: c.BinaryenExportRef) bool {
    const k = c.BinaryenExportGetKind(ex);
    switch (kind) {
        .func => {
            if (k != c.BinaryenExternalFunction()) return false;
            const f = c.BinaryenGetFunction(m, src) orelse return false;
            const g = c.BinaryenGetFunction(m, dst) orelse return false;
            return c.BinaryenFunctionGetParams(f) == c.BinaryenFunctionGetParams(g) and c.BinaryenFunctionGetResults(f) == c.BinaryenFunctionGetResults(g);
        },
        .global => {
            if (k != c.BinaryenExternalGlobal()) return false;
            const f = c.BinaryenGetGlobal(m, src) orelse return false;
            const g = c.BinaryenGetGlobal(m, dst) orelse return false;
            return c.BinaryenGlobalGetType(f) == c.BinaryenGlobalGetType(g) and c.BinaryenGlobalIsMutable(f) == c.BinaryenGlobalIsMutable(g);
        },
        .memory => return k == c.BinaryenExternalMemory() and c.BinaryenMemoryIs64(m, src) == c.BinaryenMemoryIs64(m, dst) and
            c.BinaryenMemoryIsShared(m, src) == c.BinaryenMemoryIsShared(m, dst) and c.BinaryenMemoryGetInitial(m, dst) >= c.BinaryenMemoryGetInitial(m, src) and
            (!c.BinaryenMemoryHasMax(m, src) or (c.BinaryenMemoryHasMax(m, dst) and c.BinaryenMemoryGetMax(m, dst) <= c.BinaryenMemoryGetMax(m, src))),
    }
}

fn operand(op: S, index: usize) ?Kind {
    if (index == 0) {
        if (eq(op, "call") or eq(op, "return_call") or eq(op, "ref.func") or eq(op, "start") or eq(op, "func")) return .func;
        if (eq(op, "global") or eq(op, "global.get") or eq(op, "global.set")) return .global;
        if (eq(op, "memory") or starts(op, "memory.") or std.mem.find(u8, op, ".load") != null or std.mem.find(u8, op, ".store") != null or std.mem.find(u8, op, ".atomic.") != null) return .memory;
    }
    if (index == 1 and eq(op, "memory.copy")) return .memory;
    return null;
}
const Aliases = std.EnumArray(Kind, Map);
fn lookup(aliases: *const Map, key: S) !S {
    var current = key;
    var left = aliases.count();
    while (aliases.get(current)) |next| {
        if (left == 0) return error.CyclicReexport;
        left -= 1;
        current = next;
    }
    return current;
}
pub fn resolve(a: A, m: Module, providers: []const ?S, import_symbols: bool, imports: S, fields: S) !S {
    var aliases = Aliases.initFill(.empty);
    var out: Buf = .empty;
    try out.appendSlice(a, "(module\n");
    var it = std.mem.tokenizeScalar(u8, imports, '\n');
    var index: usize = 0;
    while (it.next()) |line| : (index += 1) {
        if (index >= providers.len) return error.InvalidImport;
        // Binaryen prints core imports as (import "module" "name" (kind $id ...)).
        var parts = std.mem.splitScalar(u8, line, '"');
        _ = parts.next();
        const ns = parts.next() orelse return error.InvalidImport;
        const prefix = providers[index] orelse {
            if (!import_symbols) {
                if (!@import("builtin").is_test) std.debug.print("unresolved module {s} (use --import-symbols for host imports)\n", .{ns});
                return error.UnresolvedImport;
            }
            try out.appendSlice(a, line);
            try out.append(a, '\n');
            continue;
        };
        _ = parts.next();
        const key = parts.next() orelse return error.InvalidImport;
        var spec = std.mem.tokenizeAny(u8, parts.next() orelse return error.InvalidImport, " ()");
        const kind = std.meta.stringToEnum(Kind, spec.next() orelse return error.InvalidImport) orelse return error.UnsupportedImport;
        const id = spec.next() orelse return error.InvalidImport;
        if (id[0] != '$') return error.InvalidImport;
        const src = try a.dupeSentinel(u8, id[1..], 0);
        const name = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ prefix, key }, 0);
        const ex = c.BinaryenGetExport(m, name) orelse {
            if (!@import("builtin").is_test) std.debug.print("missing export {s}.{s}\n", .{ ns, key });
            return error.UnresolvedImport;
        };
        const dst = std.mem.span(c.BinaryenExportGetValue(ex));
        if (!compatible(m, kind, src, dst, ex)) return error.ImportTypeMismatch;
        try aliases.getPtr(kind).put(a, src, dst);
    }
    if (index != providers.len) return error.InvalidImport;
    var op: S = "";
    var n: usize = 0;
    var i: usize = 0;
    while (i < fields.len) {
        const start = i;
        switch (fields[i]) {
            '"' => {
                i += 1;
                while (i < fields.len and fields[i] != '"') : (i += 1) if (fields[i] == '\\') {
                    i += 1;
                };
                if (i >= fields.len) return error.InvalidString;
                i += 1;
            },
            '(' => {
                i += 1;
                const begin = i;
                while (i < fields.len and !std.ascii.isWhitespace(fields[i]) and fields[i] != ')') i += 1;
                op = fields[begin..i];
                n = 0;
            },
            '$' => {
                i += 1;
                while (i < fields.len and !std.ascii.isWhitespace(fields[i]) and fields[i] != ')') i += 1;
                if (operand(op, n)) |k| {
                    try out.append(a, '$');
                    try out.appendSlice(a, try lookup(aliases.getPtr(k), fields[start + 1 .. i]));
                    n += 1;
                    continue;
                }
                n += 1;
            },
            else => i += 1,
        }
        try out.appendSlice(a, fields[start..i]);
    }
    try out.append(a, ')');
    return out.items;
}
