//! Lower function bodies and initializers to stack IR and encode instruction operands.
const std = @import("std");
const linker = @import("native_link.zig");
const Link = linker.Link;
const Scope = linker.Scope;
const S = []const u8;
const eq = linker.eq;
const B = std.ArrayList(u8);
const C = @import("wat_tokens.zig").Cursor;
const parse = @import("wat_tokens.zig").parse;
const Bytes = @import("bytes.zig");
const Kind = linker.Kind;
const Def = linker.Def;
const number = linker.number;
const integer = linker.integer;
const typ = linker.typ;
const opcode = @import("opcode.zig");
const misc = opcode.misc;
const simd = opcode.simd;
const ops = opcode.ops;
pub fn encode(l: *Link, d: *Def, live: bool) !S {
    _ = l.scratch.reset(.retain_capacity);
    var e = Encoder{ .l = l, .d = d, .live = live, .body = .{ .extra = .{ .a = l.scratch.allocator() } } };
    return e.run() catch |err| {
        if (!@import("builtin").is_test) std.debug.print("{s}: {s} near {s}\n", .{ d.sc.u.path, d.name, e.current });
        return err;
    };
}
const I = 0x7f;
const J = 0x7e;
const F = 0x7d;
const D = 0x7c;
const V = 0x7b;
const Frame = struct { name: S, base: usize, dead: bool = false, types: S };
const Encoder = struct {
    l: *Link,
    d: *Def,
    body: @import("stack_ir.zig"),
    live: bool,
    pops: usize = 0,
    current: S = "",
    stack: B = .empty,
    frames: std.ArrayList(Frame) = .empty,

    fn emitIR(e: *Encoder, id: u32) anyerror!void {
        const ins = e.d.instructions[id];
        const b = &e.body;
        const w = &b.extra;
        switch (ins.op) {
            .literal => |lit| switch (lit) {
                .int32 => |x| {
                    try b.add(65, 0, 1);
                    b.last().arg = @bitCast(x);
                },
                .int64 => |x| {
                    try b.add(66, 0, 1);
                    b.last().arg = @truncate(@as(u64, @bitCast(x)));
                    b.last().aux = @truncate(@as(u64, @bitCast(x)) >> 32);
                    try w.sint(x);
                },
                .float32 => |x| {
                    try b.add(67, 0, 1);
                    try w.raw(&std.mem.toBytes(x));
                },
                .float64 => |x| {
                    try b.add(68, 0, 1);
                    try w.raw(&std.mem.toBytes(x));
                },
            },
            .get => |slot| {
                try b.add(32, 0, 1);
                b.last().arg = slot;
                try w.uint(slot);
            },
            .set => |x| {
                try e.emitIR(x.value);
                try b.add(33, 1, 0);
                b.last().arg = x.slot;
                try w.uint(x.slot);
            },
            .cast => |x| try e.emitIR(x),
            .wrap => |x| {
                try e.emitIR(x);
                try b.add(@backingInt(std.wasm.Opcode.i32_wrap_i64), 1, 1);
            },
            .trap => try b.add(0, 0, 0),
            .not => |x| {
                try e.emitIR(x);
                try b.add(69, 1, 1);
            },
            .binary => |x| {
                try e.emitIR(x.left);
                try e.emitIR(x.right);
                try b.add(@backingInt(x.code), 2, 1);
            },
            .call => |x| {
                for (x.args) |arg| try e.emitIR(arg);
                const target = try e.l.lookup(x.name);
                try b.add(16, target.params.len, target.results.len);
                b.last().arg = if (e.live) try e.l.use(target) else 0;
            },
            .load, .store => {
                const store = ins.op == .store;
                const t = if (store) ins.op.store.region else ins.op.load.region;
                try e.emitIR(if (store) ins.op.store.ptr else ins.op.load.ptr);
                if (store) try e.emitIR(ins.op.store.value);
                const mem = try e.l.use(try e.l.lookup(t.memory.?));
                const value = try t.value();
                const op: u16 = if (value == V) (if (store) simd + 11 else simd) else if (t.size() < 4) blk: {
                    const signed = t.element[0] == 'i';
                    break :blk if (store) (if (t.size() == 1) 58 else 59) else if (t.size() == 1) (if (signed) 44 else 45) else (if (signed) 46 else 47);
                } else (if (store) @as(u16, 54) else @as(u16, 40)) + (I - value);
                try b.add(op, if (store) 2 else 1, @intFromBool(!store));
                b.last().arg = mem;
                try w.byte(if (mem == 0) 0 else 64);
                if (mem != 0) try w.uint(mem);
                try w.byte(0);
            },
            .inline_block => |x| {
                try b.add(2, 0, 0);
                try w.byte(ins.ty.wasm);
                try e.frames.append(e.l.a, .{ .name = x.label, .base = 0, .types = "" });
                try e.emitIR(x.body);
                _ = e.frames.pop();
                // A result block is entered only via a value-carrying branch.
                if (ins.ty.wasm != 0x40) try b.add(0, 0, 0);
                try b.add(11, 0, @intFromBool(ins.ty.wasm != 0x40));
            },
            .inline_return => |x| {
                if (x.value) |v| try e.emitIR(v);
                try b.add(12, 0, 0);
                b.last().arg = @intCast(try e.label(x.label));
                try w.uint(b.last().arg);
            },
            .ret => |x| {
                if (x) |v| try e.emitIR(v);
                try b.add(15, 0, 0);
            },
            .block => |ids| for (ids) |child| try e.emitIR(child),
            .branch => |x| {
                try e.emitIR(x.cond);
                try b.add(4, 1, 0);
                try w.byte(64);
                try e.frames.append(e.l.a, .{ .name = "", .base = 0, .types = "" });
                try e.emitIR(x.yes);
                if (x.no) |no| {
                    try b.add(5, 0, 0);
                    try e.emitIR(no);
                }
                _ = e.frames.pop();
                try b.add(11, 0, 0);
                if (ins.ty.wasm == 0) try b.add(0, 0, 0);
            },
            .jump => |name| {
                try b.add(12, 0, 0);
                b.last().arg = @intCast(try e.label(name));
                try w.uint(b.last().arg);
            },
            .repeat => |x| {
                try b.add(2, 0, 0);
                try w.byte(64);
                try b.add(3, 0, 0);
                try w.byte(64);
                for ([_]S{ x.labels.exit, x.labels.again }) |name| try e.frames.append(e.l.a, .{ .name = name, .base = 0, .types = "" });
                try e.emitIR(x.cond);
                try b.add(69, 1, 1);
                try b.add(13, 1, 0);
                b.last().arg = 1;
                try w.uint(1);
                try e.emitIR(x.body);
                try b.add(12, 0, 0);
                try w.uint(0);
                try b.add(11, 0, 0);
                try b.add(11, 0, 0);
                _ = e.frames.pop();
                _ = e.frames.pop();
            },
            .wat => |text| {
                var module = try (try parse(e.l.a, text)).children();
                var f = try (try module.take()).children();
                try module.done();
                _ = try f.name();
                var tmp = Def{ .sc = e.d.sc, .name = "", .k = .func };
                var count: usize = 0;
                while (f.is("param")) {
                    var par = try (try f.take()).children();
                    const key = try par.name();
                    if (key.len != 0) try tmp.names.put(e.l.a, key, @intCast(count));
                    count += 1;
                }
                tmp.locals = e.d.locals[0..count];
                if (f.is("result")) {
                    _ = try f.take();
                    tmp.results = try e.l.a.dupe(u8, &.{ins.ty.wasm});
                }
                var isolated = Scope{ .u = e.d.sc.u };
                if (!e.l.testing) tmp.sc = &isolated;
                var nested = Encoder{ .l = e.l, .body = b.*, .d = &tmp, .live = e.live };
                try nested.frame("", tmp.results, false, f);
                b.* = nested.body;
            },
        }
    }

    fn run(e: *Encoder) !S {
        var out = Bytes{ .a = e.l.a };
        if (e.d.k == .func) {
            const locals = e.d.locals[e.d.params.len..];
            var n: usize = 0;
            for (locals, 0..) |t, i| {
                if (i == 0 or locals[i - 1] != t) n += 1;
            }
            try out.uint(n);
            var i: usize = 0;
            while (i < locals.len) {
                const start = i;
                i += 1;
                while (i < locals.len and locals[i] == locals[start]) i += 1;
                try out.uint(i - start);
                try out.byte(locals[start]);
            }
        }
        if (e.d.waz_sig != null) try e.emitIR(e.d.root) else try e.frame("", e.d.results, false, e.d.body);
        if (e.l.optimize) e.body.optimize();
        if (!e.live) return "";
        const deferred = (e.l.ordered or e.l.optimize) and e.d.k == .func;
        if (deferred or (e.l.report != null and e.d.k == .func)) e.d.lowered = try e.body.clone(e.l.a);
        if (!deferred) try e.body.emit(&out);
        return out.b.items;
    }
    fn top(e: *Encoder) *Frame {
        return &e.frames.items[e.frames.items.len - 1];
    }
    fn pop(e: *Encoder, want: u8) !u8 {
        if (e.stack.items.len == e.top().base) {
            if (e.top().dead) return want;
            return error.StackUnderflow;
        }
        const got = e.stack.pop().?;
        e.pops += 1;
        if (want != 0 and got != 0 and got != want) return error.TypeMismatch;
        return got;
    }
    fn push(e: *Encoder, t: u8) !void {
        try e.stack.append(e.l.a, t);
    }
    fn consume(e: *Encoder, ts: S) !void {
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            _ = try e.pop(ts[i]);
        }
    }
    fn dead(e: *Encoder) void {
        e.top().dead = true;
        e.stack.items.len = e.top().base;
    }
    fn frame(e: *Encoder, name: S, results: S, loop: bool, body: C) anyerror!void {
        const base = e.stack.items.len;
        try e.frames.append(e.l.a, .{ .name = name, .base = base, .types = if (loop) "" else results });
        try e.seq(body);
        try e.consume(results);
        if (e.stack.items.len != base) return error.StackImbalance;
        _ = e.frames.pop();
    }
    fn seq(e: *Encoder, c: C) anyerror!void {
        var f = c;
        while (f.more()) {
            const node = try f.take();
            if (node.list()) {
                var args = try node.children();
                try e.instruction(node.text(), &args, true);
                try args.done();
            } else try e.instruction(node.text(), &f, false);
        }
    }
    fn ref(e: *Encoder, k: Kind, id: S) !u32 {
        const d = try e.d.sc.resolve(k, id);
        if (!e.live) return 0;
        return e.l.use(d);
    }
    fn label(e: *Encoder, id: S) !usize {
        const fs = e.frames.items;
        if (id.len > 0 and !std.ascii.isDigit(id[0])) {
            var i = fs.len;
            while (i > 0) {
                i -= 1;
                if (eq(fs[i].name, id)) return fs.len - 1 - i;
            }
        } else {
            const j = try number(id);
            if (j < fs.len) return j;
        }
        return error.UnknownLabel;
    }
    fn constant(e: *Encoder, comptime T: type, s: S) !void {
        const v = if (T == f32 or T == f64) try std.fmt.parseFloat(T, s) else try integer(T, s);
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(@Int(.unsigned, @bitSizeOf(T)), &buf, @bitCast(v), .little);
        try e.body.extra.raw(&buf);
    }
    // Only fold exact scalar constants. Do not discard an operand that
    // could trap or have side effects, even for x * 0.
    fn instruction(e: *Encoder, name: S, args: *C, folded: bool) anyerror!void {
        e.current = name;
        const op = ops.get(name) orelse return error.UnknownOpcode;
        if (e.d.k == .global and !(op >= 65 and op <= 68) and op != simd + 12 and op != 35) return error.InvalidInitializer;
        if (op >= 2 and op <= 4) {
            if (!folded) return error.LinearBlockUnsupported;
            const id = try args.name();
            var result: S = "";
            if (args.is("result")) {
                var r = try (try args.take()).children();
                const values = try e.l.a.alloc(u8, r.end - r.i);
                for (values) |*v| v.* = try typ(try r.word());
                result = values;
            }
            if (op == 4) {
                if (!args.is("then")) {
                    var cond = try args.take();
                    cond.end = args.i;
                    try e.seq(cond);
                }

                _ = try e.pop(I);
            }
            try e.body.add(op, @intFromBool(op == 4), 0);
            if (result.len <= 1) {
                try e.body.extra.byte(if (result.len == 0) 0x40 else result[0]);
            } else {
                var sig = Bytes{ .a = e.l.a };
                try sig.raw(&.{ 0x60, 0 });
                try sig.vec(result);
                try e.body.extra.sint(@intCast((try e.l.types.getOrPut(e.l.a, sig.b.items)).index));
            }
            if (op == 4) {
                if (!args.is("then")) return error.ExpectedThen;
                try e.frame(id, result, false, try (try args.take()).children());
                if (args.is("else")) {
                    try e.body.add(5, 0, 0);
                    try e.frame(id, result, false, try (try args.take()).children());
                } else if (result.len != 0) return error.ExpectedElse;
            } else {
                try e.frame(id, result, op == 3, args.*);
                args.i = args.end;
            }
            try e.stack.appendSlice(e.l.a, result);
            try e.body.add(11, 0, result.len);
            return;
        }
        var imm = args.*;
        if (folded) {
            if (op != simd + 12) {
                while (args.more() and !args.list()) _ = try args.take();
            } else args.i = args.end;
            imm.end = args.i;
            try e.seq(args.*);
            args.i = args.end;
        }
        // Generated accessors have an ordinary WAT body. Inline their one
        // instruction after evaluating the arguments in source order.
        if (op == 16) {
            var call = imm;
            const callee = try e.d.sc.resolve(.func, try call.word());
            if (callee.accessor) |slot_name| {
                const def = try (try callee.sc.resolve(.global, slot_name)).actual();
                var body = callee.body;
                const node = try body.take();
                try body.done();
                var operands = try node.children();
                var actual = operands;
                while (operands.more() and !operands.list()) _ = try operands.take();
                actual.end = operands.i;
                try e.instruction(node.text(), &actual, false);
                try actual.done();
                const inst = e.body.last();
                if (def.storage) |slot| {
                    if (e.live and inst.arg != slot.memory_index.?) return error.BadStaticSlot;
                    if (callee.projection_base) |name_ref| {
                        const base = (try (try callee.sc.resolve(.global, name_ref)).actual()).storage orelse return error.BadStaticSlot;
                        if (e.live and ((base.backing orelse base.id) != (slot.backing orelse slot.id) or
                            base.memory_index != slot.memory_index or base.base > slot.base or inst.aux < slot.base - base.base)) return error.BadStaticSlot;
                        inst.projection_base = base.id;
                    }
                    inst.object = slot.id;
                } else if (def.relative) |view| {
                    inst.relative = view.id;
                } else return error.BadStaticSlot;
                if (folded) try call.done() else args.* = call;
                return;
            }
        }
        e.current = name;
        const before = e.stack.items.len;
        e.pops = 0;
        try e.body.add(op, 0, 0);
        const inst = e.body.last();
        switch (op) {
            0 => e.dead(),
            1 => {},
            12, 13, 14 => {
                if (op != 12) _ = try e.pop(I);
                var count: usize = 1;
                if (op == 14) {
                    if (!folded or !imm.more()) return error.InvalidBranch;
                    count = imm.end - imm.i;
                    try e.body.extra.uint(count - 1);
                }
                var types: S = "";
                for (0..count) |i| {
                    const depth = try e.label(try imm.word());
                    inst.arg = @intCast(depth);
                    try e.body.extra.uint(depth);
                    const ts = e.frames.items[e.frames.items.len - 1 - depth].types;
                    if (i != 0 and !eq(types, ts)) return error.TypeMismatch;
                    types = ts;
                }
                try e.consume(types);
                if (op == 13) try e.stack.appendSlice(e.l.a, types) else e.dead();
            },
            15 => {
                try e.consume(e.d.results);
                e.dead();
            },
            16 => {
                const d = try e.d.sc.resolve(.func, try imm.word());
                try e.consume(d.params);
                try e.stack.appendSlice(e.l.a, d.results);
                inst.arg = if (e.live) try e.l.use(d) else 0;
            },
            26 => {
                _ = try e.pop(0);
            },
            27 => {
                _ = try e.pop(I);
                const t = try e.pop(0);
                const u = try e.pop(t);
                try e.push(if (t != 0) t else u);
            },
            32...34 => {
                const id = try imm.word();
                const j = e.d.names.get(id) orelse try number(id);
                if (j >= e.d.locals.len) return error.UnknownLocal;
                try e.body.extra.uint(j);
                const t = e.d.locals[j];
                inst.arg = j;
                if (op != 32) _ = try e.pop(t);
                if (op != 33) try e.push(t);
            },
            35, 36 => {
                const d = try e.d.sc.resolve(.global, try imm.word());
                const actual = try d.actual();
                if (actual.fixed_tail) |prefix_name| {
                    if (op != 35) return error.ImmutableGlobal;
                    const parent = try (try actual.sc.resolve(.global, prefix_name)).actual();
                    const slot = parent.storage orelse return error.BadStaticSlot;
                    inst.op = 65;
                    inst.arg = std.math.add(u32, slot.base, slot.bytes) catch return error.BadStaticSlot;
                    inst.tail_of = slot.id;
                    try e.push(I);
                } else if (actual.relative) |view| {
                    if (op != 35) return error.ImmutableGlobal;
                    inst.op = 65;
                    inst.arg = view.offset;
                    inst.relative = view.id;
                    try e.push(I);
                } else if (actual.storage) |slot| {
                    if (op != 35) return error.ImmutableGlobal;
                    inst.op = 65;
                    inst.arg = slot.base;
                    inst.object = slot.id;
                    try e.push(I);
                } else {
                    inst.arg = try e.l.use(d);
                    try e.body.extra.uint(actual.emitted_global orelse inst.arg);
                    if (op == 35) {
                        if (e.d.k == .global and (!(try d.actual()).host or d.mutable)) return error.InvalidInitializer;
                        if (e.l.optimize or e.l.report != null) {
                            const def = try d.actual();
                            var body = def.body;
                            // Preserve a storage binding as a global identity.
                            // The initial value already carries its exact range.
                            if (!def.host and !def.mutable and def.initial_slot == null and def.results[0] == I and body.is("i32.const")) {
                                if (body.list()) body = try body.children() else _ = try body.take();
                                inst.arg = @bitCast(try integer(i32, try body.word()));
                                inst.aux = 1;
                            }
                        }
                        try e.push(d.results[0]);
                    } else {
                        if (!d.mutable) return error.ImmutableGlobal;
                        _ = try e.pop(d.results[0]);
                    }
                }
            },
            40...62, simd...simd + 11, simd + 84...simd + 93 => try e.memarg(op, &imm),
            63, 64 => {
                inst.arg = try e.ref(.memory, try imm.index());
                try e.body.extra.uint(inst.arg);
                if (op == 64) _ = try e.pop(I);
                try e.push(I);
            },
            65 => {
                const v = try integer(i32, try imm.word());
                inst.arg = @bitCast(v);
                try e.push(I);
            },
            66 => {
                const value = try integer(i64, try imm.word());
                inst.arg = @truncate(@as(u64, @bitCast(value)));
                inst.aux = @truncate(@as(u64, @bitCast(value)) >> 32);
                try e.body.extra.sint(value);
                try e.push(J);
            },
            67 => {
                try e.constant(f32, try imm.word());
                try e.push(F);
            },
            68 => {
                try e.constant(f64, try imm.word());
                try e.push(D);
            },
            69...196, misc...misc + 7 => try e.scalar(op),
            misc + 8...misc + 11 => {
                const first = if (op <= misc + 9) try imm.word() else try imm.index();
                if (op == misc + 8) {
                    const two = imm.more() and (folded or std.mem.startsWith(u8, imm.text(), "$"));
                    inst.aux = try e.ref(.data, if (two) try imm.word() else first);
                    try e.body.extra.uint(inst.aux);
                    const mem = try e.ref(.memory, if (two) first else "");
                    try e.body.extra.uint(mem);
                    inst.arg = mem;
                } else if (op == misc + 9) {
                    inst.aux = try e.ref(.data, first);
                    try e.body.extra.uint(inst.aux);
                } else {
                    const mem = try e.ref(.memory, first);
                    try e.body.extra.uint(mem);
                    inst.arg = mem;
                    if (op == misc + 10) {
                        const src = try e.ref(.memory, try imm.index());
                        try e.body.extra.uint(src);
                        inst.aux = src;
                    }
                }
                if (op != misc + 9) try e.consume(&.{ I, I, I });
            },
            simd + 12 => {
                const shape = try imm.word();
                inline for (.{ "i8x16", "i16x8", "i32x4", "i64x2", "f32x4", "f64x2" }, .{ i8, i16, i32, i64, f32, f64 }) |s, T| {
                    if (eq(shape, s)) {
                        for (0..16 / @sizeOf(T)) |_| try e.constant(T, try imm.word());
                        break;
                    }
                } else return error.BadVector;
                try e.push(V);
            },
            simd + 13...simd + 83, simd + 94...simd + 255 => try e.vector(op - simd, name, &imm),
            else => return error.UnsupportedInstruction,
        }
        inst.take = @intCast(e.pops);
        inst.give = @intCast(e.stack.items.len -| (before - e.pops));
        if (folded) try imm.done() else args.* = imm;
    }
    fn lane(e: *Encoder, f: *C, n: usize) !void {
        const j = try number(try f.word());
        if (j >= n) return error.BadLane;
        try e.body.extra.byte(@intCast(j));
    }
    fn memarg(e: *Encoder, op: u16, f: *C) !void {
        const mem = try e.ref(.memory, try f.name());
        const natural = opcode.memoryAlignment(op) orelse return error.UnknownOpcode;
        var offset: u32 = 0;
        var alignment: u32 = natural;
        if (std.mem.startsWith(u8, f.text(), "offset=")) {
            const word = (try f.word())[7..];
            offset = try number(word);
        }
        if (std.mem.startsWith(u8, f.text(), "align=")) {
            const v = try number((try f.word())[6..]);
            if (@popCount(v) != 1 or @ctz(v) > natural) return error.BadAlignment;
            alignment = @ctz(v);
        }
        try e.body.extra.uint(if (mem == 0) alignment else alignment | 64);
        if (mem != 0) try e.body.extra.uint(mem);
        try e.body.extra.uint(offset);
        const is_lane = op >= simd + 84 and op <= simd + 91;
        if (is_lane) try e.lane(f, @as(usize, 16) >> natural);
        const store = (op >= 54 and op <= 62) or op == simd + 11 or (is_lane and op >= simd + 88);
        const t: u8 = switch (op) {
            40, 44...47, 54, 58, 59 => I,
            41, 48...53, 55, 60...62 => J,
            42, 56 => F,
            43, 57 => D,
            else => V,
        };
        e.body.last().arg = mem;
        e.body.last().aux = offset;
        if (store or is_lane) _ = try e.pop(t);
        _ = try e.pop(I);
        if (!store) try e.push(t);
    }
    fn scalar(e: *Encoder, op: u16) !void {
        const input: u8 = switch (op) {
            69...79, 103...120, 172, 173, 178, 179, 183, 184, 190, 192, 193 => I,
            80...90, 121...138, 167, 180, 181, 185, 186, 191, 194...196 => J,
            91...96, 139...152, 168, 169, 174, 175, 187, 188, misc, misc + 1, misc + 4, misc + 5 => F,
            else => D,
        };
        const output: u8 = switch (op) {
            69...102, 167...171, 188, 192, 193, misc...misc + 3 => I,
            172...177, 189, 194...196, misc + 4...misc + 7 => J,
            178...182, 190 => F,
            183...187, 191 => D,
            else => input,
        };
        switch (op) {
            70...79, 81...102, 106...120, 124...138, 146...152, 160...166 => {
                _ = try e.pop(input);
            },
            else => {},
        }
        _ = try e.pop(input);
        try e.push(output);
    }
    fn vector(e: *Encoder, op: u16, name: S, f: *C) !void {
        if (op == 13) for (0..16) |_| try e.lane(f, 32);
        if (op >= 15 and op <= 34) {
            const t: u8 = switch (op) {
                18, 29, 30 => J,
                19, 31, 32 => F,
                20, 33, 34 => D,
                else => I,
            };
            if (op <= 20) {
                _ = try e.pop(t);
                return e.push(V);
            }
            try e.lane(f, switch (op) {
                21...23 => 16,
                24...26 => 8,
                27, 28, 31, 32 => 4,
                else => 2,
            });
            const replace = op == 23 or op == 26 or op == 28 or op == 30 or op == 32 or op == 34;
            if (replace) _ = try e.pop(t);
            _ = try e.pop(V);
            return e.push(if (replace) V else t);
        }
        const sub = name[(std.mem.findScalar(u8, name, '.') orelse return error.BadVector) + 1 ..];
        const scalar_result = eq(sub, "any_true") or eq(sub, "all_true") or eq(sub, "bitmask");
        if (eq(sub, "shl") or std.mem.startsWith(u8, sub, "shr_")) _ = try e.pop(I) else if (!scalar_result) {
            const unary = inline for (.{ "not", "abs", "neg", "popcnt", "ceil", "floor", "trunc", "nearest", "sqrt", "extend_", "extadd_", "convert_", "demote_", "promote_" }) |s| {
                if (std.mem.startsWith(u8, sub, s)) break true;
            } else false;
            if (!unary) _ = try e.pop(V);
            if (eq(sub, "bitselect")) _ = try e.pop(V);
        }
        _ = try e.pop(V);
        try e.push(if (scalar_result) I else V);
    }
};
