//! Recognize scalar computations and memory effects from instructions and control flow.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const A = std.mem.Allocator;
const Inst = @import("stack_ir.zig").Inst;
const umax = std.math.maxInt(u32);
const S = []const u8;
const core = @import("inference.zig");
const GlobalMask = core.GlobalMask;
const globalBit = core.globalBit;
const Context = core.Context;

// Retain small total expressions in the summary. Re-evaluate them with
// caller values, without rewriting calls or duplicating emitted code.
pub const Expression = struct {
    code: []const Inst,
    params: usize,
    locals: usize,
    cost: usize,
    depth: usize,
    reads_mutable: bool,
    pub fn recognize(code: []const Inst, params: usize, locals: S, fx: []const Effect) ?Expression {
        if (code.len == 0 or code.len > 48 or locals.len > 24 or params > locals.len) return null;
        for (locals) |t| if (t != 0x7f) return null;
        var cost = code.len;
        var mutable = false;
        var depth: usize = 1;
        var n: usize = 0;
        for (code) |ins| {
            switch (ins.op) {
                16 => {
                    const child = fx[ins.arg].expression orelse return null;
                    mutable = mutable or child.reads_mutable;
                    cost += child.cost;
                    depth = @max(depth, child.depth + 1);
                    if (cost > 96 or depth > 6) return null;
                },
                35 => mutable = mutable or ins.aux == 0,
                27, 32...34, 65, 69...79, 106...108, 110, 112...118 => {},
                else => return null,
            }
            if (ins.take > n) return null;
            n = n - ins.take + ins.give;
        }
        if (n != 1) return null;
        return .{ .code = code, .params = params, .locals = locals.len, .cost = cost, .depth = depth, .reads_mutable = mutable };
    }
    pub fn eval(e: Expression, p: *proof.State, ctx: Context, args: []const Value) anyerror!Value {
        var stack: [48]Value = undefined;
        var locals: [24]Value = undefined;
        // Give a value whose expression exceeded the DAG budget a
        // fresh identity. Repeated reads of this parameter still agree.
        for (args, 0..) |arg, i| locals[i] = try p.symbolic(arg);
        @memset(locals[e.params..e.locals], Value{ .hi = 0 });
        var n: usize = 0;
        for (e.code) |ins| {
            const result = switch (ins.op) {
                16 => try ctx.effects[ins.arg].expression.?.eval(p, ctx, stack[n - ins.take .. n]),
                32 => locals[ins.arg],
                33, 34 => blk: {
                    locals[ins.arg] = stack[n - 1];
                    break :blk stack[n - 1];
                },
                35 => if (ins.aux == 1) try p.literal(ins.arg) else try p.readGlobal(ins.arg, ctx.globals[ins.arg]),
                65 => try p.literal(ins.arg),
                69 => try p.binary(70, stack[n - 1], try p.literal(0)),
                27 => try p.select(stack[n - 3], stack[n - 2], stack[n - 1]),
                else => try p.binary(ins.op, stack[n - 2], stack[n - 1]),
            };
            n -= ins.take;
            if (ins.give != 0) {
                stack[n] = result;
                n += 1;
            }
        }
        return stack[0];
    }
};
// A checked positive update is monotone on normal return if the old
// value and the checked ceiling both leave room for the increment.
// The property is closed under composition, choice and repetition.
pub const Advance = struct {
    global: u32,
    step: u32,
    bound: u32,
    minimum: u32,

    pub fn update(code: []const Inst, i: usize, fx: []const Effect) ?Advance {
        if (i < 3 or code[i].op != 36 or i + 2 >= code.len) return null;
        const j = code[i].arg;
        if (code[i + 1].op != 35 or code[i + 1].aux != 0 or code[i + 1].arg != j or code[i + 2].op != 16) return null;
        const check = &fx[code[i + 2].arg];
        if (check.kind != .reserve or code[i - 1].op != 106 or !literal(code[i - 2])) return null;
        const increment = code[i - 2].arg;
        if (increment == 0 or increment > umax - check.bound) return null;
        var source = code[i - 3];
        if (source.op == 32 and i >= 5 and code[i - 4].op == 33 and code[i - 4].arg == source.arg) source = code[i - 5];
        if (source.op != 35 or source.aux != 0 or source.arg != j) return null;
        var minimum = increment;
        for (code[0..i]) |ins| if (ins.op <= 15) {
            minimum = 0;
            break;
        };
        return .{ .global = j, .step = increment, .bound = check.bound, .minimum = minimum };
    }
    pub fn inferBody(code: []const Inst, fx: []const Effect, aliases: []const GlobalMask, initial: []const Value) ?Advance {
        var seed: ?Advance = null;
        for (code, 0..) |ins, i| {
            if (ins.op == 36) seed = update(code, i, fx);
            if (ins.op == 16) if (fx[ins.arg].advance) |a| {
                seed = a;
                seed.?.minimum = 0;
            };
            if (seed != null) break;
        }
        var result = seed orelse return null;
        const j = result.global;
        if (initial[j].lo != initial[j].hi) return null;
        for (code, 0..) |ins, i| {
            const next = switch (ins.op) {
                36 => if (aliases[ins.arg] & globalBit(j) != 0) update(code, i, fx) orelse return null else continue,
                16 => if (fx[ins.arg].changes & globalBit(j) != 0) fx[ins.arg].advance orelse return null else continue,
                else => continue,
            };
            if (next.global != j) return null;
            result.step = @max(result.step, next.step);
            result.bound = @max(result.bound, next.bound);
        }
        if (result.step > umax - result.bound) return null;
        return result;
    }
    pub fn after(a: Advance, v: Value, repeated: bool) ?Value {
        if (v.hi > umax - a.step) return null;
        return .{ .lo = v.lo + (if (repeated) 0 else a.minimum), .hi = @max(v.hi, a.bound) };
    }
};
const Trace = @import("proof_trace.zig");
pub const Effect = struct {
    window: ?effect_ir.Window = null,
    page_slack: []const u8 = &.{},
    residues: []const u64 = &.{},
    trace: ?Trace.Body = null,
    graph: ?@import("flow_ir.zig") = null,
    ssa: ?@import("ssa_ir.zig") = null,
    dataflow_scratch: ?*std.heap.ArenaAllocator = null,
    padding: u32 = 0,
    page_test: ?struct { add: u32, threshold: u32, op: u16 } = null,
    align_end: bool = false,
    advance: ?Advance = null,
    expression: ?Expression = null,
    guard_limits: []const @import("proof_call_guard.zig").Limit = &.{},
    finite: ?*@import("proof_finite.zig") = null,
    result_slice: ?@import("proof_result_slice.zig") = null,
    kind: enum { unknown, fits, checked_product, ceil_pages, reserve, range, extend, allocate, ensure, mark, aligned } = .unknown,
    mem: u32 = 0,
    global: u32 = 0,
    bound: u32 = 0,
    stores: u64 = 0,
    rewinds: u64 = 0,
    restores: ?u32 = null,
    preserved: ?u32 = null,
    changes: GlobalMask = 0,
};
// These are proof rules on resolved IR, never promises keyed by a function
// name. Equality of local/global indices and overflow limits is essential.
const loops = @import("proof_loop.zig");
const literal = loops.literal;
const effect_ir = @import("proof_effect.zig");

// A checked view guarantees relative + width <= length on every
// returning path. Rebase both endpoints in the caller only when the
// complete interval fits in a word. No allocation identity is inferred
// from this arithmetic fact.
pub fn bindWindow(p: *proof.State, globals: []const Value, w: effect_ir.Window, result: *Value) !void {
    const size = try p.readGlobal(w.limit, globals[w.limit]);
    if (size.hi < w.bytes) return;
    const base = switch (w.origin) {
        .fixed => |offset| try p.literal(offset),
        .saved => |slot| try p.readGlobal(slot, globals[slot]),
    };
    const high = std.math.add(u32, base.hi, size.hi) catch return;
    result.intersect(base.lo, high - w.bytes);
    const limit = if (base.hi == 0) size else try p.binary(106, base, size);
    result.* = try p.symbolic(result.*);
    const end = try p.binary(106, result.*, try p.literal(w.bytes));
    try p.assume(try p.binary(77, end, limit), true);
}

// Prove a global identity on normal return independently of the write
// mask. Internal observers still see all temporary writes and epochs
// still expire. Never clear a bit shared by unrelated globals.
pub fn preservedGlobal(code: []const Inst, fx: []const Effect, definitions: anytype) ?u32 {
    if (code.len < 4) return null;
    const restore = code[code.len - 1];
    const source = code[code.len - 2];
    if (restore.op != 36 or source.op != 32 or definitions[restore.arg].host) return null;
    const g = restore.arg;
    var depth: usize = 0;
    var captured = false;
    for (code[0 .. code.len - 2], 0..) |ins, i| switch (ins.op) {
        2, 3, 4 => depth += 1,
        11 => depth -= 1,
        12, 13 => if (ins.arg >= depth) return null,
        14, 15 => return null,
        33, 34 => if (ins.arg == source.arg) {
            if (captured or depth != 0 or i == 0) return null;
            const read = code[i - 1];
            if (read.op != 35 or read.aux != 0 or read.arg != g) return null;
            captured = true;
        },
        36 => if (!captured and ins.arg == g) return null,
        16 => if (!captured and fx[ins.arg].changes & globalBit(g) != 0) return null,
        else => {},
    };
    return if (captured and depth == 0) g else null;
}

pub fn forwardIdentity(code: []const Inst, fx: []const Effect) ?u32 {
    for (code) |ins| {
        if (ins.op != 16) continue;
        const g = fx[ins.arg].preserved orelse continue;
        for (code) |other| {
            if (other.op == 36 and other.arg == g) return null;
            if (other.op == 16 and fx[other.arg].changes & globalBit(g) != 0 and fx[other.arg].preserved != g) return null;
        }
        return g;
    }
    return null;
}

// A cursor restored from a private, dominating snapshot never moves
// below its value on entry. Locally the restore still ends every borrow:
// only the caller's pre-existing extents can cross the whole call.
pub fn restoresArgument(funcs: anytype, target: usize) ?u32 {
    const d = funcs[target];
    if (!std.mem.eql(u8, d.params, "\x7f") or d.results.len != 0) return null;
    const code = (d.lowered orelse return null).code.items;
    if (code.len < 2 or code[0].op != 32 or code[0].arg != 0 or code[code.len - 1].op != 36) return null;
    if (code.len > 2) {
        // Allow a predicate to trap on invalid marks. Every normal
        // return must use its unmodified first argument.
        const check = code[code.len - 2];
        if (check.op != 16 or check.take != code.len - 2 or check.give != 1) return null;
        for (code[1 .. code.len - 2]) |ins| if (ins.op != 35 and !literal(ins)) return null;
        const helper = (funcs[check.arg].lowered orelse return null).code.items;
        if (helper.len == 0 or helper[helper.len - 1].op != 32 or helper[helper.len - 1].arg != 0) return null;
        for (helper) |ins| switch (ins.op) {
            0, 4, 5, 11, 32, 65, 69...79, 113, 114 => {},
            else => return null,
        };
    }
    return code[code.len - 1].arg;
}
// Shared with guard elimination. Changes to a checked growth or allocation
// protocol must not invalidate the summary used by its callers.
pub fn initialEffects(a: A, funcs: anytype) ![]Effect {
    const fx = try a.alloc(Effect, funcs.len);
    @memset(fx, .{});
    for (0..8) |_| {
        var progress = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            if (fx[i].kind != .unknown) continue;
            fx[i] = effect_ir.infer(Effect, body.code.items, d.params.len, fx);
            if (fx[i].kind != .unknown) progress = true;
        };
        if (!progress) break;
    }
    return fx;
}
