//! Resolve signatures and lexical scopes, check region-aware types, and build typed IR.
//! No Binaryen expressions are allocated during this pass.
const std = @import("std");
const S = []const u8;
const Z = [:0]const u8;
const T = u8;
const A = std.mem.Allocator;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

const ast = @import("ast.zig");
const R = ast.Ref;

fn typename(t: T) S {
    if (t == 0x7f) return "i32";
    if (t == 0x7e) return "i64";
    if (t == 0x7d) return "f32";
    if (t == 0x7c) return "f64";
    if (t == 0x7b) return "v128";
    if (t == 0x40) return "void";
    return "unsupported";
}
const ir = @import("ir.zig");
const Id = ir.Id;
const Ty = ir.Ty;
const typeOf = ir.typeOf;
fn isCompare(op: S) bool {
    return eq(op, "==") or eq(op, "!=") or eq(op, "<") or eq(op, ">") or eq(op, "<=") or eq(op, ">=");
}
fn compare(t: T, op: S) !std.wasm.Opcode {
    inline for (.{ "i32", "i64", "f32", "f64" }, .{ 0x7f, 0x7e, 0x7d, 0x7c }) |kind, code| {
        if (t == code) {
            const sign = if (comptime kind[0] == 'i') "_s" else "";
            if (eq(op, "==")) return @field(std.wasm.Opcode, kind ++ "_eq");
            if (eq(op, "!=")) return @field(std.wasm.Opcode, kind ++ "_ne");
            if (eq(op, "<")) return @field(std.wasm.Opcode, kind ++ "_lt" ++ sign);
            if (eq(op, ">")) return @field(std.wasm.Opcode, kind ++ "_gt" ++ sign);
            if (eq(op, "<=")) return @field(std.wasm.Opcode, kind ++ "_le" ++ sign);
            if (eq(op, ">=")) return @field(std.wasm.Opcode, kind ++ "_ge" ++ sign);
        }
    }
    return error.InvalidComparison;
}
fn int() Ty {
    return Ty.basic(0x7f);
}
fn check(t: Ty, want: ?Ty) !void {
    if (want) |w| {
        if (t.wasm != w.wasm) return error.TypeMismatch;
        if (!eq(t.memory orelse "", w.memory orelse "")) return error.MemoryMismatch;
        if (!eq(t.element, w.element)) return error.ElementMismatch;
    }
}
const Plan = @import("arena.zig");
const Region = struct { name: Z, bytes: u64, allocator: ?S = null };
const Env = struct {
    testing_std: S,
    testing_name: S,
    funcs: std.StringHashMapUnmanaged(Function),
    memories: std.StringHashMapUnmanaged(Region),
    bindings: []const expand.Binding,
};
const Frame = struct { name: Z, parent: ?*const Frame, label: Z };
pub const Function = struct {
    name: Z,
    params: []Ty,
    result: Ty,
    policy: ast.CallPolicy = .auto,
    decl: ?R = null,
    env: ?*Env = null,
    pub fn checkExport(f: Function) !void {
        for (f.params) |t| if (t.managed) return error.ArenaEscape;
    }
};
const Local = struct { name: S, ty: Ty, index: u32, mutable: bool, constant: ?i32 = null, count: ?i32 = null };
const Loop = ir.Loop;

fn arithmetic(t: T, op: u8) !std.wasm.Opcode {
    inline for (.{ "i32", "i64", "f32", "f64" }, .{ 0x7f, 0x7e, 0x7d, 0x7c }) |kind, code| {
        if (t == code) return switch (op) {
            '+' => @field(std.wasm.Opcode, kind ++ "_add"),
            '-' => @field(std.wasm.Opcode, kind ++ "_sub"),
            '*' => @field(std.wasm.Opcode, kind ++ "_mul"),
            else => unreachable,
        };
    }
    return error.InvalidOperation;
}

const expand = @import("expand.zig");
pub const Sema = struct {
    plan: Plan = .{},
    borrowed: bool = false,
    in_test: bool = false,
    has_slice: bool = false,
    range: ?Induction = null,
    length_facts: std.ArrayList(LengthFact) = .empty,
    testing_std: S = "",
    testing_name: S = "",
    a: A,
    prefix: S = "",
    body: ir.Body = .{},
    bindings: []const expand.Binding = &.{},
    funcs: std.StringHashMapUnmanaged(Function) = .empty,
    memories: std.StringHashMapUnmanaged(Region) = .empty,
    locals: std.ArrayList(Local) = .empty,
    slots: std.ArrayList(T) = .empty,
    // Physical slots for this function's numeric local references. Inlined
    // helpers allocate in the same Wasm function but have their own indices.
    local_indices: std.ArrayList(u32) = .empty,
    result: Ty = undefined,
    labels: usize = 0,
    env: ?*Env = null,
    frame: ?*const Frame = null,
    fn z(self: *Sema, name: S) !Z {
        return self.a.dupeSentinel(u8, name, 0);
    }
    fn find(self: *Sema, name: S) ?Local {
        for (self.locals.items) |l| if (eq(l.name, name)) return l;
        return null;
    }
    fn local(self: *Sema, name: S, t: Ty, mutable: bool) !u32 {
        if (t.wasm == 0x40) return error.VoidLocal;
        if (t.isSlice()) self.has_slice = true;
        if (self.find(name) != null) return error.DuplicateLocal;
        const idx: u32 = @intCast(self.slots.items.len);
        if (idx >= 50000) return error.TooManyLocals;
        try self.slots.append(self.a, t.wasm);
        try self.local_indices.append(self.a, idx);
        try self.locals.append(self.a, .{ .name = name, .ty = t, .index = idx, .mutable = mutable });
        return idx;
    }
    fn assertion(self: *Sema, n: R, method: S) anyerror!Id {
        if (eq(method, "expectTrap")) {
            if (n.count() != 2 or n.at(1).tag() != .call) return error.ExpectedCall;
            const id = try self.call(n.at(1));
            const ins = &self.body.code.items[id];
            if (ins.op != .call) return error.ExpectedCall;
            ins.op.call.expect_trap = true;
            ins.ty = none();
            return id;
        }
        const cond = if (eq(method, "expect")) blk: {
            if (n.count() != 2) return error.Arity;
            break :blk try self.expression(n.at(1), int());
        } else if (eq(method, "expectEqual")) blk: {
            if (n.count() != 3) return error.Arity;
            const x = try self.expression(n.at(1), null);
            const t = self.body.tyOf(x);
            const y = try self.expression(n.at(2), t);
            break :blk try self.emit(int(), .{ .binary = .{ .code = try compare(t.wasm, "=="), .left = x, .right = y } });
        } else return error.UnknownFunction;
        const line = 1 + std.mem.countScalar(u8, n.tree.source[0..n.tokens()[n.node().first].start], '\n');
        const site = try std.fmt.allocPrintSentinel(self.a, "!{s}:{d}: {s}", .{ std.fs.path.basename(n.tree.path), line, method }, 0);
        const fail = try self.emit(none(), .{ .call = .{ .name = site, .args = &.{} } });
        return self.emit(none(), .{ .branch = .{ .cond = try self.emit(int(), .{ .not = cond }), .yes = fail, .no = null } });
    }
    fn qualified(self: *Sema, n: R) !S {
        if (n.tag() == .name) return n.text();
        if (n.tag() != .member or n.at(0).tag() != .name) return error.ExpectedIdentifier;
        return std.mem.concat(self.a, u8, &.{ n.at(0).text(), ".", n.text() });
    }
    pub fn memory(self: *Sema, key: S, name: Z, pages: u32) !void {
        try self.memories.put(self.a, key, .{ .name = name, .bytes = @as(u64, pages) * 65536 });
    }
    fn readType(self: *Sema, n: R) !Ty {
        n.mark();
        if (n.tag() == .member) return error.TypeMismatch;
        if (n.tag() != .pointer and n.tag() != .slice_type) return Ty.basic(try typeOf(n.text()));
        const region = if (n.at(0).id != 0)
            self.memories.get(try self.qualified(n.at(0))) orelse return error.UnknownRegion
        else blk: {
            var it = self.memories.valueIterator();
            const first = (it.next() orelse return error.UnknownRegion).*;
            while (it.next()) |other| if (!eq(first.name, other.name)) return error.AmbiguousRegion;
            break :blk first;
        };
        if (region.allocator != null and n.tag() == .pointer) return error.RawArenaAccess;
        const t = Ty{ .managed = region.allocator != null, .wasm = if (n.tag() == .slice_type) 0x7e else int().wasm, .memory = region.name, .initial_bytes = region.bytes, .element = n.at(1).text() };
        if (try t.value() == 0x40) return error.InvalidElement;
        return t;
    }
    pub fn bind(self: *Sema, name: S, f: Function) !void {
        if (self.funcs.contains(name)) return error.DuplicateFunction;
        try self.funcs.put(self.a, name, f);
    }
    fn appendWat(self: *Sema, text: *std.ArrayList(u8), payload: S) !void {
        if (self.frame == null and self.local_indices.items.len == self.slots.items.len) return text.appendSlice(self.a, payload);
        var words = try @import("wat_tokens.zig").parse(self.a, payload);
        var start: usize = 0;
        while (words.more()) : (words.i += 1) {
            // Raw transfers could escape into the caller's control stack.
            if (self.frame != null and (words.is("return") or words.is("br") or words.is("br_if") or words.is("br_table") or std.mem.startsWith(u8, words.text(), "return_call"))) return error.InlineWatControlFlow;
            if (!words.is("local.get") and !words.is("local.set") and !words.is("local.tee")) continue;
            words.i += 1;
            if (!words.more() or words.list()) return error.InvalidWat;
            if (words.text()[0] == '$') continue;
            const i = try std.fmt.parseInt(u32, words.text(), 0);
            if (i >= self.local_indices.items.len) return error.UnknownLocal;
            const token = words.nodes[words.i];
            try text.appendSlice(self.a, payload[start..token.start]);
            try text.print(self.a, "{d}", .{self.local_indices.items[i]});
            start = token.start + token.len;
        }
        try text.appendSlice(self.a, payload[start..]);
    }
    fn inlineWat(self: *Sema, result: T, payload: S) !Z {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(self.a, "(module (func $expr ");
        for (self.slots.items, 0..) |t, i| {
            var visible = false;
            for (self.locals.items) |l| if (l.index == i) {
                try text.print(self.a, "(param {s}{s} {s}) ", .{ "$", l.name, typename(t) });
                visible = true;
                break;
            };
            if (!visible) try text.print(self.a, "(param {s}) ", .{typename(t)});
        }
        if (result != 0x40) try text.print(self.a, "(result {s}) ", .{typename(result)});
        try self.appendWat(&text, payload);
        try text.appendSlice(self.a, "))");
        return self.z(text.items);
    }
    fn emit(self: *Sema, t: Ty, op: ir.Op) !Id {
        return self.body.add(self.a, t, op);
    }
    fn none() Ty {
        return Ty.basic(0x40);
    }
    fn never() Ty {
        return Ty.basic(0);
    }
    const Induction = struct { index: u32, limit: ?i32, source: ?u32, straight: bool };

    fn constantInt(self: *Sema, id: Id) ?i32 {
        return switch (self.body.code.items[id].op) {
            .literal => |x| if (x == .int32) x.int32 else null,
            .get => |slot| for (self.locals.items) |l| {
                if (l.index == slot) break l.constant;
            } else null,
            .cast => |x| self.constantInt(x),
            .binary => |x| blk: {
                const left = self.constantInt(x.left) orelse return null;
                const right = self.constantInt(x.right) orelse return null;
                break :blk switch (x.code) {
                    .i32_add => left +% right,
                    .i32_sub => left -% right,
                    .i32_mul => left *% right,
                    else => null,
                };
            },
            else => null,
        };
    }
    fn receiver(self: *Sema, n: R, method: S) ?Region {
        if (n.tag() != .call) return null;
        const callee = n.at(0);
        if (callee.tag() != .member or !eq(callee.text(), method) or callee.at(0).tag() != .name) return null;
        const name = callee.at(0).text();
        if (self.find(name) != null) return null;
        var it = self.memories.valueIterator();
        while (it.next()) |region| {
            if (region.allocator) |owner| if (eq(owner, name)) return region.*;
        }
        return null;
    }
    fn allocate(self: *Sema, region: Region, n: R, want: ?Ty) !Id {
        if (n.count() != 3) return error.Arity;
        if (self.borrowed) return error.AllocationWhileBorrowed;
        if (n.at(1).tag() != .name) return error.InvalidElement;
        var t = Ty{ .wasm = 0x7e, .memory = region.name, .initial_bytes = region.bytes, .element = n.at(1).text(), .managed = true };
        if (try t.value() == 0x40) return error.InvalidElement;
        try check(t, want);
        const count = self.constantInt(try self.expression(n.at(2), int())) orelse return error.UnprovenAllocationSize;
        if (count < 0) return error.NegativeSliceLength;
        const range = try self.plan.place(self.a, region.name, region.bytes, @intCast(self.slots.items.len), t.size(), @intCast(count));
        t.allocation = range.id;
        return self.packedView(t, range.offset, count);
    }
    fn packedView(self: *Sema, t: Ty, base: u32, count: i32) !Id {
        const packed_bits = (@as(i64, count) << 32) | base;
        self.has_slice = true;
        return self.emit(t, .{ .literal = .{ .int64 = packed_bits } });
    }
    fn free(self: *Sema, region: Region, n: R, scope: Plan.Mark) !void {
        n.mark();
        if (n.count() != 2 or n.at(1).tag() != .name) return error.ExpectedAllocation;
        const l = self.find(n.at(1).text()) orelse return error.UnknownName;
        if (!eq(l.ty.memory orelse "", region.name)) return error.MemoryMismatch;
        try self.plan.release(scope, l.ty.allocation orelse return error.NotAllocationOwner, l.index);
    }
    // An opaque call can re-enter a function with the same static frame.
    // Inline calls share the caller's plan. Separate leaf functions can
    // borrow slices because they cannot allocate or call out.
    fn isLeaf(n: R) bool {
        if (n.tag() == .wat) return false;
        if (n.tag() == .call and (n.at(0).tag() != .builtin or n.callsBuiltin("call"))) return false;
        for (n.children()) |id| if (id != 0 and !isLeaf(n.get(id))) return false;
        return true;
    }
    // The Wasm ABI packs a memory32 byte offset in the low half and an
    // element count in the high half. The memory identity stays in the type.
    fn view(self: *Sema, n: R, want: ?Ty) !Id {
        const source = try self.qualified(n.at(0));
        const offset = if (n.at(1).id == 0) 0 else self.constantInt(try self.expression(n.at(1), int())) orelse return error.UnprovenSliceExtent;
        const limit: ?i32 = if (n.at(2).id == 0) null else self.constantInt(try self.expression(n.at(2), int())) orelse return error.UnprovenSliceExtent;
        var count: i32 = undefined;
        var t: Ty = undefined;
        var base: u64 = 0;
        if (self.find(source)) |l| {
            try self.plan.check(l.ty.allocation);
            _ = try l.ty.value();
            t = l.ty;
            t.wasm = 0x7e;
            // A *T proves at most one element. A derived slice can only
            // narrow its parent's range, even if the memory has more space.
            const capacity = if (l.ty.isSlice()) l.count orelse return error.UnprovenSliceExtent else 1;
            const stop = limit orelse capacity;
            if (stop < offset) return error.NegativeSliceLength;
            if (offset < 0 or stop > capacity) return error.SliceOutOfBounds;
            count = stop - offset;
            const start: u32 = @bitCast(l.constant orelse return error.UnprovenSliceExtent);
            base = start + @as(u64, @intCast(offset)) * t.size();
        } else {
            const region = self.memories.get(source) orelse return error.UnknownRegion;
            if (region.allocator != null) return error.RawArenaAccess;
            t = want orelse Ty{ .wasm = 0x7e, .memory = region.name, .initial_bytes = region.bytes, .element = "u8" };
            if (!t.isSlice()) return error.ExpectedSliceType;
            if (!eq(t.memory.?, region.name)) return error.MemoryMismatch;
            base = @as(u32, @bitCast(offset));
            const stop: u64 = if (limit) |v| @as(u32, @bitCast(v)) else region.bytes;
            if (stop < base) return error.SliceAddressOverflow;
            const bytes = stop - base;
            if (bytes % t.size() != 0) return error.PartialElement;
            count = std.math.cast(i32, bytes / t.size()) orelse return error.SliceAddressOverflow;
        }
        const end = base + @as(u64, @intCast(count)) * t.size();
        if (base >= 1 << 32 or end > 1 << 32) return error.SliceAddressOverflow;
        if (end > t.initial_bytes) return error.SliceOutOfBounds;
        return self.packedView(t, @intCast(base), count);
    }
    fn sliceMetadata(self: *Sema, slot: u32, x: Id) void {
        const dest = &self.locals.items[self.locals.items.len - 1];
        std.debug.assert(dest.index == slot);
        switch (self.body.code.items[x].op) {
            .literal => |v| {
                dest.count = @intCast(v.int64 >> 32);
                dest.constant = @truncate(v.int64);
            },
            .get => |src| for (self.locals.items) |l| {
                if (l.index == src) {
                    dest.count = l.count;
                    dest.constant = l.constant;
                    break;
                }
            },
            else => {},
        }
    }
    fn wide(self: *Sema, x: i64) !Id {
        return self.emit(Ty.basic(0x7e), .{ .literal = .{ .int64 = x } });
    }
    fn binaryOp(self: *Sema, t: Ty, code: std.wasm.Opcode, left: Id, right: Id) !Id {
        return self.emit(t, .{ .binary = .{ .code = code, .left = left, .right = right } });
    }
    fn sliceLength(self: *Sema, l: Local) !Id {
        const value = try self.emit(l.ty, .{ .get = l.index });
        return self.binaryOp(Ty.basic(0x7e), .i64_shr_u, value, try self.wide(32));
    }
    // Host calls can supply arbitrary i64 values. Check once at the ABI
    // boundary, never per element. All arithmetic fits in signed i64.
    fn validateSlice(self: *Sema, l: Local) !Id {
        const w = Ty.basic(0x7e);
        const base = try self.binaryOp(w, .i64_and, try self.emit(l.ty, .{ .get = l.index }), try self.wide(0xffffffff));
        const bytes = try self.binaryOp(w, .i64_mul, try self.sliceLength(l), try self.wide(l.ty.size()));
        const end = try self.binaryOp(w, .i64_add, base, bytes);
        const too_long = try self.binaryOp(int(), .i64_gt_s, try self.sliceLength(l), try self.wide(std.math.maxInt(i32)));
        const outside = try self.binaryOp(int(), .i64_gt_s, end, try self.wide(@intCast(l.ty.initial_bytes)));
        const cond = try self.binaryOp(int(), .i32_or, too_long, outside);
        return self.emit(none(), .{ .branch = .{ .cond = cond, .yes = try self.emit(never(), .trap), .no = null } });
    }
    fn deref(self: *Sema, n: R) !Id {
        const ptr = try self.expression(n.at(0), null);
        const t = self.body.tyOf(ptr);
        if (t.memory == null or t.isSlice()) return error.NotPointer;
        if (self.constantInt(ptr)) |offset| {
            const base: u32 = @bitCast(offset);
            if (@as(u64, base) + t.size() > t.initial_bytes) return error.PointerOutOfBounds;
        }
        return ptr;
    }

    fn writes(n: R, name: S) bool {
        if (n.tag() == .assign and n.at(0).tag() == .name and eq(n.at(0).text(), name)) return true;
        for (n.children()) |id| if (id != 0 and writes(n.get(id), name)) return true;
        return false;
    }

    // Induction: zero initially, i < limit at entry, at most one increment
    // at the very end. Since limit is signed i32, i + 1 cannot wrap.
    fn induction(self: *Sema, prev: Id, loop: R) ?Induction {
        const init = self.body.code.items[prev].op;
        if (init != .set or self.constantInt(init.set.value) != 0) return null;
        const cond = loop.at(0);
        if (cond.tag() != .binary or !eq(cond.text(), "<") or cond.at(0).tag() != .name) return null;
        const name = cond.at(0).text();
        const index = self.find(name) orelse return null;
        if (index.index != init.set.slot or index.ty.wasm != int().wasm) return null;
        const rhs = cond.at(1);
        var source: ?u32 = null;
        const limit: ?i32 = if (rhs.tag() == .member and eq(rhs.text(), "len") and rhs.at(0).tag() == .name) blk: {
            const view_local = self.find(rhs.at(0).text()) orelse return null;
            if (!view_local.ty.isSlice()) return null;
            source = view_local.index;
            break :blk view_local.count;
        } else if (rhs.tag() == .number)
            std.fmt.parseInt(i32, rhs.text(), 0) catch return null
        else
            return null;
        const body = loop.at(1);
        if (body.tag() != .block or body.count() == 0) return null;
        const step = body.at(body.count() - 1);
        if (step.tag() != .assign or step.at(0).tag() != .name or !eq(step.at(0).text(), name)) return null;
        const add = step.at(1);
        if (add.tag() != .binary or !eq(add.text(), "+") or add.at(0).tag() != .name or !eq(add.at(0).text(), name) or add.at(1).tag() != .number or !eq(add.at(1).text(), "1")) return null;
        var straight = true;
        for (body.children()[0 .. body.count() - 1]) |id| {
            const stmt = body.get(id);
            if (writes(stmt, name)) return null;
            if (stmt.tag() != .assign and stmt.tag() != .binding) straight = false;
        }
        return .{ .index = index.index, .limit = limit, .source = source, .straight = straight };
    }

    // Inside the true arm of a length comparison the named slice has a
    // known minimum length. Slice bindings cannot be reassigned.
    const LengthFact = struct { slot: u32, minimum: i64 };
    fn guardedLength(self: *Sema, n: R) ?LengthFact {
        if (n.tag() != .binary or (!eq(n.text(), ">") and !eq(n.text(), ">="))) return null;
        const lhs = n.at(0);
        if (lhs.tag() != .member or !eq(lhs.text(), "len") or lhs.at(0).tag() != .name or n.at(1).tag() != .number) return null;
        const l = self.find(lhs.at(0).text()) orelse return null;
        if (!l.ty.isSlice()) return null;
        const k: i64 = std.fmt.parseInt(i32, n.at(1).text(), 0) catch return null;
        return .{ .slot = l.index, .minimum = k + @as(i64, @intFromBool(eq(n.text(), ">"))) };
    }
    fn verifyIndex(self: *Sema, l: Local, index: Id) !void {
        if (!l.ty.isSlice()) return error.UnboundedPointerIndex;
        if (self.constantInt(index)) |i| {
            if (i < 0) return error.IndexOutOfBounds;
            if (l.count) |count| {
                if (i >= count) return error.IndexOutOfBounds;
                return;
            }
            for (self.length_facts.items) |f| if (l.index == f.slot and i < f.minimum) return;
            return error.UnprovenIndex;
        }
        const op = self.body.code.items[index].op;
        if (self.range) |r| {
            // For i + k the accessed interval is [k, limit + k). Calculate
            // in i64 so an overflowing endpoint can never justify elision.
            const add = op == .binary and op.binary.code == .i32_add;
            const variable = if (add) self.body.code.items[op.binary.left].op else op;
            const offset = if (add) self.constantInt(op.binary.right) else @as(?i32, 0);
            if (variable == .get and variable.get == r.index and offset != null) {
                const k: i64 = offset.?;
                if (k == 0 and r.source == l.index) return;
                const limit = r.limit orelse return error.UnprovenIndex;
                const count = l.count orelse return error.UnprovenIndex;
                if (k >= 0 and limit + k <= count) return;
                if (r.straight and limit > 0) return error.IndexOutOfBounds;
            }
        }
        return error.UnprovenIndex;
    }
    fn address(self: *Sema, l: Local, n: R) !Id {
        _ = try l.ty.value();
        try self.plan.check(l.ty.allocation);
        const index = try self.expression(n, int());
        n.mark();
        try self.verifyIndex(l, index);
        const width = l.ty.size();
        const base = try self.emit(int(), .{ .wrap = try self.emit(l.ty, .{ .get = l.index }) });
        const offset = if (width == 1) index else try self.emit(int(), .{ .binary = .{ .code = .i32_mul, .left = index, .right = try self.emit(int(), .{ .literal = .{ .int32 = @intCast(width) } }) } });
        return self.emit(int(), .{ .binary = .{ .code = .i32_add, .left = base, .right = offset } });
    }
    fn expression(self: *Sema, n: R, want: ?Ty) anyerror!Id {
        n.mark();
        const id = try self.analyze(n, want);
        n.mark();
        try check(self.body.tyOf(id), want);
        return id;
    }

    fn call(self: *Sema, n: R) anyerror!Id {
        const explicit = n.callsBuiltin("call");
        var requested: ast.CallPolicy = .auto;
        if (explicit) {
            if (n.count() != 4) return error.Arity;
            const mod = n.at(1);
            if (mod.tag() != .modifier) return error.ExpectedCallModifier;
            requested = std.meta.stringToEnum(ast.CallPolicy, mod.text()) orelse return error.UnsupportedCallModifier;
            if (n.at(3).tag() != .list) return error.ExpectedArgumentList;
        }
        const target = if (explicit) n.at(2) else n.at(0);
        const list = if (explicit) n.at(3) else n;
        const offset: usize = if (explicit) 0 else 1;
        const f = self.funcs.get(try self.qualified(target)) orelse return error.UnknownFunction;
        if (requested != .auto and f.policy != .auto and requested != f.policy) return error.ConflictingInlinePolicy;
        const policy = if (requested == .auto) f.policy else requested;
        if (list.count() != f.params.len + offset) return error.Arity;
        const args = try self.a.alloc(Id, f.params.len);
        for (f.params, 0..) |t, i| args[i] = try self.expression(list.at(i + offset), t);
        if (policy == .always_inline) return self.expandCall(f, args);
        if (self.plan.live != 0 or self.borrowed) {
            const decl = f.decl orelse return error.UnprovenArenaCall;
            if (!isLeaf(decl.at(2))) return error.UnprovenArenaCall;
        }
        return self.emit(f.result, .{ .call = .{ .name = f.name, .args = args, .prevent_inline = policy == .never_inline } });
    }

    // Reuse the caller's IR and slot space but resolve names in the callee's
    // module. Argument stores precede the body, including for unused parameters.
    fn expandCall(self: *Sema, f: Function, args: []const Id) anyerror!Id {
        const decl = f.decl orelse return error.InlineBodyUnavailable;
        const env = f.env.?;
        var frame = self.frame;
        var depth: usize = 0;
        while (frame) |current| : (depth += 1) {
            if (eq(current.name, f.name)) return error.RecursiveInline;
            if (depth >= 48) return error.InlineDepthExceeded;
            frame = current.parent;
        }
        if (self.body.code.items.len >= 1000000 or self.slots.items.len + args.len > 50000) return error.InlineExpansionTooLarge;
        self.labels += 1;
        const label = try std.fmt.allocPrintSentinel(self.a, "inline{d}", .{self.labels}, 0);
        const active = Frame{ .name = f.name, .parent = self.frame, .label = label };
        var child = Sema{
            .a = self.a,
            .frame = &active,
            .plan = self.plan,
            .borrowed = self.borrowed,
            .testing_std = env.testing_std,
            .testing_name = env.testing_name,
            .result = f.result,
            .funcs = env.funcs,
            .memories = env.memories,
            .bindings = env.bindings,
            .slots = self.slots,
            .body = self.body,
            .labels = self.labels,
        };
        defer {
            self.plan = child.plan;
            self.slots = child.slots;
            self.body = child.body;
            self.labels = child.labels;
            self.has_slice = self.has_slice or child.has_slice;
        }
        const seq = try self.a.alloc(Id, args.len + 1);
        for (args, f.params, 0..) |arg, t, i| {
            const slot = try child.local(decl.at(0).at(i).text(), t, false);
            seq[i] = try child.emit(none(), .{ .set = .{ .slot = slot, .value = arg } });
        }
        const root = try child.statement(decl.at(2), null);
        const ty = child.body.tyOf(root);
        if (f.result.wasm != none().wasm and ty.wasm != never().wasm) return error.MissingReturn;
        seq[args.len] = root;
        const body = try child.emit(ty, .{ .block = seq });
        return child.emit(f.result, .{ .inline_block = .{ .label = label, .body = body } });
    }
    fn returnValue(self: *Sema, value: ?Id) !Id {
        if (self.frame) |frame| return self.emit(never(), .{ .inline_return = .{ .label = frame.label, .value = value } });
        return self.emit(never(), .{ .ret = value });
    }

    fn analyze(self: *Sema, n: R, want: ?Ty) anyerror!Id {
        const tok = n.text();
        switch (n.tag()) {
            .group => return self.expression(n.at(0), want),
            .unary, .number => {
                if (eq(tok, "!")) return self.emit(int(), .{ .not = try self.expression(n.at(0), int()) });
                if (n.tag() == .unary and n.at(0).tag() != .number) return error.BadNumber;
                const literal = if (n.tag() == .unary) try std.mem.concat(self.a, u8, &.{ tok, n.at(0).text() }) else tok;
                const t = (want orelse int()).wasm;
                const v: ir.Literal = switch (t) {
                    0x7f => .{ .int32 = try std.fmt.parseInt(i32, literal, 0) },
                    0x7e => .{ .int64 = try std.fmt.parseInt(i64, literal, 0) },
                    0x7d => .{ .float32 = try std.fmt.parseFloat(f32, literal) },
                    0x7c => .{ .float64 = try std.fmt.parseFloat(f64, literal) },
                    else => return error.BadNumber,
                };
                return self.emit(Ty.basic(t), .{ .literal = v });
            },
            .wat => {
                const t = want orelse return error.WatNeedsResultType;
                if (t.memory != null) return error.PointerTypeRequired;
                return self.emit(t, .{ .wat = try self.inlineWat(t.wasm, tok) });
            },
            .binary => {
                if (eq(tok, "++")) return error.TypeMismatch;
                const left = try self.analyze(n.at(0), want);
                const ty = self.body.tyOf(left);
                if (ty.memory != null) return error.PointerArithmetic;
                const right = try self.expression(n.at(1), ty);
                const cmp = isCompare(tok);
                const code = if (cmp) try compare(ty.wasm, tok) else try arithmetic(ty.wasm, tok[0]);
                return self.emit(if (cmp) int() else ty, .{ .binary = .{ .code = code, .left = left, .right = right } });
            },
            .call => {
                const callee = n.at(0);
                if (self.testing_name.len > 0 and callee.tag() == .member and callee.at(0).tag() == .name and eq(callee.at(0).text(), self.testing_name)) return self.assertion(n, callee.text());
                if (self.testing_std.len > 0 and callee.tag() == .member and callee.at(0).tag() == .member and eq(callee.at(0).text(), "testing") and callee.at(0).at(0).tag() == .name and eq(callee.at(0).at(0).text(), self.testing_std)) return self.assertion(n, callee.text());
                if (callee.tag() == .builtin and !n.callsBuiltin("call")) {
                    if (n.count() != 2) return error.Arity;
                    if (eq(callee.text(), "ptrFromInt")) {
                        const t = want orelse return error.PointerTypeRequired;
                        if (t.memory == null or t.isSlice()) return error.PointerTypeRequired;
                        return self.emit(t, .{ .cast = try self.expression(n.at(1), int()) });
                    }
                    if (eq(callee.text(), "intFromPtr")) {
                        const x = try self.expression(n.at(1), null);
                        if (self.body.tyOf(x).memory == null or self.body.tyOf(x).isSlice()) return error.NotPointer;
                        return self.emit(int(), .{ .cast = x });
                    }
                    return error.UnknownBuiltin;
                }
                return self.call(n);
            },
            .deref => {
                const ptr = try self.deref(n);
                const t = self.body.tyOf(ptr);
                return self.emit(Ty.basic(try t.value()), .{ .load = .{ .ptr = ptr, .region = t } });
            },
            .slice => return self.view(n, want),
            .index => {
                const l = self.find(try self.qualified(n.at(0))) orelse return error.UnknownName;
                const ptr = try self.address(l, n.at(1));
                return self.emit(Ty.basic(try l.ty.value()), .{ .load = .{ .ptr = ptr, .region = l.ty } });
            },
            .name, .member => {},
            else => return error.ExpectedExpression,
        }
        const name = try self.qualified(n);
        if (n.tag() == .member and eq(tok, "len")) {
            if (self.find(n.at(0).text())) |l| {
                try self.plan.check(l.ty.allocation);
                if (l.count) |count| return self.emit(int(), .{ .literal = .{ .int32 = count } });
                if (l.ty.isSlice()) return self.emit(int(), .{ .wrap = try self.sliceLength(l) });
            }
        }
        if (self.find(name)) |l| {
            try self.plan.check(l.ty.allocation);
            return self.emit(l.ty, .{ .get = l.index });
        }
        for (self.bindings) |b| if (eq(b.name, name)) {
            const num: i64 = switch (b.value) {
                .integer => b.value.integer.n,
                .boolean => @intFromBool(b.value.boolean),
                else => return error.TypeMismatch,
            };
            const t = (want orelse int()).wasm;
            const lit: ir.Literal = switch (t) {
                0x7e => .{ .int64 = num },
                0x7f => .{ .int32 = std.math.cast(i32, num) orelse return error.Overflow },
                else => return error.TypeMismatch,
            };
            return self.emit(Ty.basic(t), .{ .literal = lit });
        };
        return error.UnknownName;
    }
    fn statement(self: *Sema, n: R, loop: ?Loop) anyerror!Id {
        n.mark();
        switch (n.tag()) {
            .block => {
                const old = self.locals.items.len;
                defer self.locals.shrinkRetainingCapacity(old);
                const scope = self.plan.mark();
                defer self.plan.restore(scope);
                const ids = try self.a.alloc(Id, n.count());
                var ty = none();
                var used: usize = 0;
                for (0..n.count()) |i| {
                    if (self.receiver(n.at(i), "free")) |region| {
                        try self.free(region, n.at(i), scope);
                        continue;
                    }
                    const outer_range = self.range;
                    defer self.range = outer_range;
                    if (used > 0 and n.at(i).tag() == .repeat) self.range = self.induction(ids[used - 1], n.at(i));
                    const id = try self.statement(n.at(i), loop);
                    ids[used] = id;
                    used += 1;
                    if (self.body.tyOf(id).wasm == never().wasm) ty = never();
                }
                return self.emit(ty, .{ .block = ids[0..used] });
            },
            .ret => {
                if (n.at(0).id == 0) {
                    if (self.result.wasm != none().wasm) return error.MissingReturn;
                    return self.returnValue(null);
                }
                const value = try self.expression(n.at(0), self.result);
                if (self.result.wasm == none().wasm) {
                    const ret = try self.returnValue(null);
                    return self.emit(never(), .{ .block = try self.a.dupe(Id, &.{ value, ret }) });
                }
                return self.returnValue(value);
            },
            .branch => {
                const cond = try self.expression(n.at(0), int());
                const yes = blk: {
                    const old = self.length_facts.items.len;
                    defer self.length_facts.shrinkRetainingCapacity(old);
                    if (self.guardedLength(n.at(0))) |fact| try self.length_facts.append(self.a, fact);
                    break :blk try self.statement(n.at(1), loop);
                };
                const no = if (n.at(2).id == 0) null else try self.statement(n.at(2), loop);
                const stops = no != null and self.body.tyOf(yes).wasm == never().wasm and self.body.tyOf(no.?).wasm == never().wasm;
                return self.emit(if (stops) never() else none(), .{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
            },
            .repeat => {
                self.labels += 1;
                const l = Loop{ .exit = try std.fmt.allocPrintSentinel(self.a, "exit{d}", .{self.labels}, 0), .again = try std.fmt.allocPrintSentinel(self.a, "again{d}", .{self.labels}, 0) };
                const cond = try self.expression(n.at(0), int());
                const body = try self.statement(n.at(1), l);
                return self.emit(none(), .{ .repeat = .{ .cond = cond, .body = body, .labels = l } });
            },
            .jump => {
                const l = loop orelse return error.OutsideLoop;
                return self.emit(never(), .{ .jump = if (eq(n.text(), "break")) l.exit else l.again });
            },
            .binding => {
                if (!eq(n.first(), "const") and !eq(n.first(), "var")) return error.Syntax;
                const ty = if (n.at(0).id == 0) null else try self.readType(n.at(0));
                const x = if (self.receiver(n.at(1), "alloc")) |region| try self.allocate(region, n.at(1), ty) else try self.expression(n.at(1), ty);
                const slot = try self.local(n.text(), self.body.tyOf(x), eq(n.first(), "var"));
                if (self.body.tyOf(x).isSlice()) {
                    if (!eq(n.first(), "const")) return error.ImmutableSlice;
                    self.sliceMetadata(slot, x);
                } else if (eq(n.first(), "const")) self.locals.items[self.locals.items.len - 1].constant = self.constantInt(x);
                return self.emit(none(), .{ .set = .{ .slot = slot, .value = x } });
            },
            .assign => {
                if (self.in_test and n.discardedImport() != null) return self.emit(none(), .{ .block = &.{} });
                const dest = n.at(0);
                if (dest.tag() == .deref) {
                    const ptr = try self.deref(dest);
                    const t = self.body.tyOf(ptr);
                    const x = try self.expression(n.at(1), Ty.basic(try t.value()));
                    return self.emit(none(), .{ .store = .{ .ptr = ptr, .region = t, .value = x } });
                }
                if (dest.tag() == .index) {
                    const l = self.find(try self.qualified(dest.at(0))) orelse return error.UnknownName;
                    const ptr = try self.address(l, dest.at(1));
                    const x = try self.expression(n.at(1), Ty.basic(try l.ty.value()));
                    return self.emit(none(), .{ .store = .{ .ptr = ptr, .region = l.ty, .value = x } });
                }
                const l = self.find(try self.qualified(dest)) orelse return error.UnknownName;
                if (!l.mutable) return error.ImmutableLocal;
                return self.emit(none(), .{ .set = .{ .slot = l.index, .value = try self.expression(n.at(1), l.ty) } });
            },
            else => return self.expression(n, none()),
        }
    }
    pub fn declare(self: *Sema, n: R) !void {
        const params = try self.a.alloc(Ty, n.at(0).count());
        for (params, 0..) |*t, i| {
            const arg = n.at(0).at(i);
            if (eq(arg.first(), "comptime")) return error.Syntax;
            t.* = try self.readType(arg.at(0));
        }
        const result = if (n.at(1).id != 0) try self.readType(n.at(1)) else none();
        if (result.managed) return error.ArenaEscape;
        const inner = try std.fmt.allocPrintSentinel(self.a, "__waz_{s}{s}", .{ self.prefix, n.text() }, 0);
        if (self.env == null) self.env = try self.a.create(Env);
        try self.bind(n.text(), .{ .name = inner, .params = params, .result = result, .env = self.env, .decl = n, .policy = n.node().policy });
    }
    pub fn function(self: *Sema, n: R) !Id {
        n.mark();
        const name = n.text();
        const f = self.funcs.get(name).?;
        // All declarations and aliases are now bound. Keep this immutable
        // environment for calls from subsequent modules.
        self.env.?.* = .{ .testing_std = self.testing_std, .testing_name = self.testing_name, .funcs = self.funcs, .memories = self.memories, .bindings = self.bindings };
        self.locals.clearRetainingCapacity();
        self.slots.clearRetainingCapacity();
        self.local_indices.clearRetainingCapacity();
        self.body.code.clearRetainingCapacity();
        self.has_slice = false;
        self.borrowed = false;
        self.in_test = n.node().test_name != null;
        self.result = f.result;
        for (f.params, 0..) |t, i| _ = try self.local(n.at(0).at(i).text(), t, false);
        var prefix: std.ArrayList(Id) = .empty;
        for (self.locals.items) |l| if (l.ty.isSlice()) {
            if (l.ty.managed) {
                self.borrowed = true;
                continue;
            }
            try prefix.append(self.a, try self.validateSlice(l));
        };
        const root = try self.statement(n.at(2), null);
        // Inline WAT can mutate even immutable locals, invalidating proofs.
        if (self.has_slice) for (self.body.code.items) |inst| {
            if (inst.op == .wat) return error.InlineWatWithSlice;
        };
        if (f.result.wasm != none().wasm and self.body.tyOf(root).wasm != never().wasm) return error.MissingReturn;
        if (prefix.items.len == 0) return root;
        try prefix.append(self.a, root);
        return self.emit(self.body.tyOf(root), .{ .block = prefix.items });
    }
};
test "semantic analysis constructs typed IR before emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try ast.parse(a, "fn calc(n:i64):i64{return n+1;}", "test.waz", null);
    var sem = Sema{ .a = a };
    try sem.declare(root.at(0));
    const id = try sem.function(root.at(0));
    const code = sem.body.code.items;
    const sum = code[code[code[id].op.block[0]].op.ret.?];
    try std.testing.expectEqual(0x7e, sum.ty.wasm);
    try std.testing.expectEqual(@as(u32, 0), code[sum.op.binary.left].op.get);
    try std.testing.expect(code[sum.op.binary.right].op == .literal);
}
