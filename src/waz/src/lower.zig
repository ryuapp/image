//! Binaryen adapter for the shared typed IR.
const std = @import("std");
const c = @import("binaryen");
const Body = @import("ir.zig").Body;
const Id = @import("ir.zig").Id;
const A = std.mem.Allocator;
const Expr = c.BinaryenExpressionRef;
pub fn fromType(t: c.BinaryenType) !u8 {
    if (t == c.BinaryenTypeInt32()) return 0x7f;
    if (t == c.BinaryenTypeInt64()) return 0x7e;
    if (t == c.BinaryenTypeFloat32()) return 0x7d;
    if (t == c.BinaryenTypeFloat64()) return 0x7c;
    if (t == c.BinaryenTypeVec128()) return 0x7b;
    if (t == c.BinaryenTypeNone()) return 0x40;
    if (t == c.BinaryenTypeUnreachable()) return 0;
    return error.UnsupportedType;
}
pub fn toType(t: u8) c.BinaryenType {
    return switch (t) {
        0x7f => c.BinaryenTypeInt32(),
        0x7e => c.BinaryenTypeInt64(),
        0x7d => c.BinaryenTypeFloat32(),
        0x7c => c.BinaryenTypeFloat64(),
        0x7b => c.BinaryenTypeVec128(),
        0x40 => c.BinaryenTypeNone(),
        0 => c.BinaryenTypeUnreachable(),
        else => unreachable,
    };
}
fn binary(op: std.wasm.Opcode) c.BinaryenOp {
    if (op == .i64_and) return c.BinaryenAndInt64();
    if (op == .i64_shr_u) return c.BinaryenShrUInt64();
    if (op == .i32_or) return c.BinaryenOrInt32();
    inline for (.{ "i32", "i64", "f32", "f64" }, .{ "Int32", "Int64", "Float32", "Float64" }) |t, kind| {
        inline for (.{ "add", "sub", "mul", "eq", "ne", "lt", "gt", "le", "ge" }, .{ "Add", "Sub", "Mul", "Eq", "Ne", "Lt", "Gt", "Le", "Ge" }, 0..) |name, bin, i| {
            const signed = comptime t[0] == 'i' and i >= 5;
            if (op == @field(std.wasm.Opcode, t ++ "_" ++ name ++ (if (signed) "_s" else ""))) return @field(c, "Binaryen" ++ bin ++ (if (signed) "S" else "") ++ kind)();
        }
    }
    unreachable;
}
pub fn lower(b: *const Body, a: A, m: c.BinaryenModuleRef, root: Id) !Expr {
    const out = try a.alloc(Expr, b.code.items.len);
    defer a.free(out);
    var args: std.ArrayList(Expr) = .empty;
    defer args.deinit(a);
    for (b.code.items, 0..) |ins, i| {
        const t = toType(ins.ty.wasm);
        out[i] = switch (ins.op) {
            .literal => |x| c.BinaryenConst(m, switch (x) {
                .int32 => |val| c.BinaryenLiteralInt32(val),
                .int64 => |val| c.BinaryenLiteralInt64(val),
                .float32 => |val| c.BinaryenLiteralFloat32(val),
                .float64 => |val| c.BinaryenLiteralFloat64(val),
            }),
            .get => |slot| c.BinaryenLocalGet(m, slot, t),
            .set => |x| c.BinaryenLocalSet(m, x.slot, out[x.value]),
            .cast => |id| out[id],
            .wrap => |id| c.BinaryenUnary(m, c.BinaryenWrapInt64(), out[id]),
            .trap => c.BinaryenUnreachable(m),
            .not => |id| c.BinaryenUnary(m, c.BinaryenEqZInt32(), out[id]),
            .binary => |x| c.BinaryenBinary(m, binary(x.code), out[x.left], out[x.right]),
            .call, .block => blk: {
                const ids = if (ins.op == .call) ins.op.call.args else ins.op.block;
                try args.resize(a, ids.len);
                for (ids, args.items) |id, *dest| dest.* = out[id];
                const len: u32 = @intCast(ids.len);
                break :blk if (ins.op == .call) c.BinaryenCall(m, ins.op.call.name, args.items.ptr, len, t) else c.BinaryenBlock(m, null, args.items.ptr, len, c.BinaryenTypeAuto());
            },
            .load => |x| c.BinaryenLoad(m, x.region.size(), x.region.size() < 4 and x.region.element[0] == 'i', 0, 1, t, out[x.ptr], x.region.memory.?),
            .store => |x| c.BinaryenStore(m, x.region.size(), 0, 1, out[x.ptr], out[x.value], toType(try x.region.value()), x.region.memory.?),
            .inline_block => |x| blk: {
                var inner = [_]Expr{out[x.body]};
                break :blk c.BinaryenBlock(m, x.label, &inner, 1, t);
            },
            .inline_return => |x| c.BinaryenBreak(m, x.label, null, if (x.value) |v| out[v] else null),
            .ret => |id| c.BinaryenReturn(m, if (id) |v| out[v] else null),
            .branch => |x| c.BinaryenIf(m, out[x.cond], out[x.yes], if (x.no) |id| out[id] else null),
            .jump => |label| c.BinaryenBreak(m, label, null, null),
            .repeat => |x| blk: {
                const l = x.labels;
                const stop = c.BinaryenBreak(m, l.exit, c.BinaryenUnary(m, c.BinaryenEqZInt32(), out[x.cond]), null);
                var seq = [_]Expr{ stop, out[x.body], c.BinaryenBreak(m, l.again, null, null) };
                var content = [_]Expr{c.BinaryenLoop(m, l.again, c.BinaryenBlock(m, null, &seq, 3, c.BinaryenTypeAuto()))};
                break :blk c.BinaryenBlock(m, l.exit, &content, 1, c.BinaryenTypeAuto());
            },
            .wat => |text| blk: {
                const tmp = c.BinaryenModuleParseWithFeatures(text.ptr, c.BinaryenFeatureAll()) orelse return error.InvalidWat;
                defer c.BinaryenModuleDispose(tmp);
                if (c.BinaryenGetNumFunctions(tmp) != 1 or !c.BinaryenModuleValidate(tmp)) return error.InvalidWat;
                const fun = c.BinaryenGetFunction(tmp, "expr") orelse return error.InvalidWat;
                break :blk c.BinaryenExpressionCopy(c.BinaryenFunctionGetBody(fun), m);
            },
        };
    }
    return out[root];
}
