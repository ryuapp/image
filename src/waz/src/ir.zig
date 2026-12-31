//! Function-local typed IR. Operands are indices into the preceding instructions.
//! The emitter has no dependency on the Waz parser or its lexical scope.
const std = @import("std");
const Z = [:0]const u8;
const S = []const u8;
const T = u8;
pub const Literal = union(enum) { int32: i32, int64: i64, float32: f32, float64: f64 };
const A = std.mem.Allocator;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
pub const Ty = struct {
    wasm: T,
    memory: ?Z = null,
    element: S = "",
    initial_bytes: u64 = 0,
    // Compiler-only provenance. Neither field changes the Wasm representation.
    managed: bool = false,
    allocation: ?usize = null,
    pub fn isSlice(t: Ty) bool {
        return t.memory != null and t.wasm == 0x7e;
    }
    pub fn basic(t: T) Ty {
        return .{ .wasm = t };
    }
    pub fn size(t: Ty) u32 {
        if (eq(t.element, "u8") or eq(t.element, "i8")) return 1;
        if (eq(t.element, "u16") or eq(t.element, "i16")) return 2;
        if (eq(t.element, "i64") or eq(t.element, "f64")) return 8;
        if (eq(t.element, "v128")) return 16;
        return 4;
    }
    pub fn value(t: Ty) !T {
        if (t.memory == null) return error.NotPointer;
        return if (t.size() < 4) 0x7f else typeOf(t.element);
    }
};
pub fn typeOf(name: S) !T {
    if (eq(name, "i32")) return 0x7f;
    if (eq(name, "i64")) return 0x7e;
    if (eq(name, "f32")) return 0x7d;
    if (eq(name, "f64")) return 0x7c;
    if (eq(name, "v128")) return 0x7b;
    if (eq(name, "void")) return 0x40;
    return error.UnknownType;
}

pub const Id = u32;
pub const Loop = struct { exit: Z, again: Z };
pub const Op = union(enum) {
    literal: Literal,
    get: u32,
    set: struct { slot: u32, value: Id },
    cast: Id,
    not: Id,
    wrap: Id,
    trap,
    binary: struct { code: std.wasm.Opcode, left: Id, right: Id },
    call: struct { name: Z, args: []const Id, expect_trap: bool = false, prevent_inline: bool = false },
    inline_block: struct { label: Z, body: Id },
    inline_return: struct { label: Z, value: ?Id },
    load: struct { ptr: Id, region: Ty },
    store: struct { ptr: Id, region: Ty, value: Id },
    ret: ?Id,
    block: []const Id,
    branch: struct { cond: Id, yes: Id, no: ?Id },
    repeat: struct { cond: Id, body: Id, labels: Loop },
    jump: Z,
    wat: Z,
};
pub const Inst = struct { ty: Ty, op: Op };
pub const Body = struct {
    code: std.ArrayList(Inst) = .empty,
    pub fn add(b: *Body, a: A, ty: Ty, op: Op) !Id {
        const id: Id = @intCast(b.code.items.len);
        try b.code.append(a, .{ .ty = ty, .op = op });
        return id;
    }
    pub fn tyOf(b: *const Body, id: Id) Ty {
        return b.code.items[id].ty;
    }
};
