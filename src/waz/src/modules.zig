//! Binaryen has no module merge operation in its C API. Namespace the
//! canonical, named fields printed by Binaryen, never the input WAT.
const std = @import("std");
const c = @import("binaryen");
const S = []const u8;
const A = std.mem.Allocator;
const Buf = std.ArrayList(u8);
const Module = c.BinaryenModuleRef;
fn starts(s: S, p: S) bool {
    return std.mem.startsWith(u8, s, p);
}
fn parse(a: A, source: S) !Module {
    if (std.mem.findScalar(u8, source, 0) != null) return error.UnexpectedNul;
    const m = c.BinaryenModuleParseWithFeatures(try a.dupeSentinel(u8, source, 0), c.BinaryenFeatureAll()) orelse return error.InvalidWat;
    errdefer c.BinaryenModuleDispose(m);
    if (!c.BinaryenModuleValidate(m)) return error.InvalidWat;
    return m;
}
fn canonical(a: A, m: Module) !S {
    const ptr = c.BinaryenModuleAllocateAndWriteText(m) orelse return error.InvalidWat;
    defer std.c.free(ptr);
    const text = std.mem.trim(u8, std.mem.span(ptr), " \t\r\n");
    if (!starts(text, "(module") or text[text.len - 1] != ')') return error.InvalidWat;
    const begin = std.mem.findScalarPos(u8, text, 7, '(') orelse text.len - 1;
    const body = text[begin .. text.len - 1];
    return a.dupe(u8, body);
}
fn stringEnd(s: S, start: usize) !usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '"') return i + 1;
        if (s[i] == '\\') i += 1;
    }
    return error.InvalidWat;
}
fn fieldEnd(s: S) !usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => i = try stringEnd(s, i) - 1,
        '(' => depth += 1,
        ')' => {
            if (depth == 0) return error.InvalidWat;
            depth -= 1;
            if (depth == 0) return i + 1;
        },
        else => {},
    };
    return error.InvalidWat;
}
fn internal(s: S) !S {
    const pos = std.mem.findScalar(u8, s, '$') orelse return error.InvalidWat;
    return std.mem.sliceTo(s[pos + 1 ..], ' ');
}
pub const Linker = struct {
    a: A,
    imports: Buf = .empty,
    providers: std.ArrayList(?S) = .empty,
    fields: Buf = .empty,
    tables: usize = 0,
    has_start: bool = false,

    pub fn add(self: *Linker, source: S, prefix: S, scope: *const std.StringHashMapUnmanaged(S)) !void {
        const a = self.a;
        const m = try parse(a, source);
        defer c.BinaryenModuleDispose(m);
        self.tables += c.BinaryenGetNumTables(m);
        if (self.tables > 1) return error.MultipleTables;
        var text = try canonical(a, m);
        // A temporary last memory makes the printer emit explicit operands
        // even when a library only uses a single memory.
        const pad = "__waz_force_explicit_memory";
        if (c.BinaryenHasMemory(m)) {
            if (std.mem.find(u8, text, pad) != null) return error.ReservedMemoryName;
            const tmp = try parse(a, try std.mem.concat(a, u8, &.{ "(module ", text, " (memory $" ++ pad ++ " 0))" }));
            defer c.BinaryenModuleDispose(tmp);
            text = try canonical(a, tmp);
        }
        var first: ?S = null;
        while (true) {
            text = std.mem.trimStart(u8, text, " \t\r\n");
            if (text.len == 0) break;
            if (text[0] != '(') return error.InvalidWat;
            const len = try fieldEnd(text);
            const field = text[0..len];
            text = text[len..];
            const imp = starts(field, "(import ");
            const out = if (imp) &self.imports else &self.fields;
            if (starts(field, "(memory $" ++ pad ++ " ")) continue;
            if (starts(field, "(start ")) {
                if (self.has_start) return error.MultipleStarts;
                self.has_start = true;
            }
            if (starts(field, "(memory ") and first == null) first = try internal(field);
            if (imp and first == null) {
                if (std.mem.find(u8, field, "(memory $")) |pos| first = try internal(field[pos..]);
            }
            // Active segments targeting memory zero can omit (memory ...).
            var insert: ?usize = null;
            if (starts(field, "(data $")) {
                const p = 6 + (std.mem.findScalar(u8, field[6..], ' ') orelse return error.InvalidWat);
                if (field[p + 1] == '(' and !starts(field[p + 1 ..], "(memory ")) insert = p;
            }
            var i: usize = 0;
            while (i < field.len) {
                if (insert == i) {
                    const mem = first orelse return error.InvalidWat;
                    try out.print(a, " (memory {s}{s}{s})", .{ "$", prefix, mem });
                }
                if (field[i] == '"') {
                    const end = try stringEnd(field, i);
                    try out.append(a, '"');
                    if (imp and i == 8) try self.providers.append(a, scope.get(field[i + 1 .. end - 1]));
                    if (i == 8 and starts(field, "(export ")) try out.appendSlice(a, prefix);
                    try out.appendSlice(a, field[i + 1 .. end]);
                    i = end;
                    continue;
                }
                try out.append(a, field[i]);
                if (field[i] == '$' and i > 0 and std.ascii.isWhitespace(field[i - 1])) try out.appendSlice(a, prefix);
                i += 1;
            }
            try out.append(a, '\n');
        }
    }
    pub fn finish(self: *Linker, import_symbols: bool) !Module {
        const module = try parse(self.a, try std.mem.concat(self.a, u8, &.{ "(module\n", self.imports.items, self.fields.items, ")" }));
        if (self.imports.items.len == 0) return module;
        defer c.BinaryenModuleDispose(module);
        return parse(self.a, try @import("link.zig").resolve(self.a, module, self.providers.items, import_symbols, self.imports.items, self.fields.items));
    }
};
