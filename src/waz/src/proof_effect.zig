//! Restricted SSA for checked memory helpers. Local names, stack order,
//! copies and temporary variables disappear during lowering. Only pure
//! expressions are interned. Every observable event on the normal path
//! has to be consumed by the effect proof.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const misc = @import("opcode.zig").misc;
const page_mask: u32 = @import("proof_ir.zig").page_bytes - 1;
const max = std.math.maxInt(u32);
const Ref = u16;
const none: Ref = 0;

const Op = enum { absent, param, literal, global, pages, add, sub, mask, either, shl, shr, eq, ne, zero, le, gt, ceil, fits, aligned, grown, fresh, widen, wide_literal, wide_add, wide_mul, wide_gt, wrap };
pub const Limit = struct { value: usize, upper: usize, lower: ?usize = null };
const Node = struct { op: Op, a: Ref = none, b: Ref = none, arg: u32 = 0 };
const Event = union(enum) {
    reject: Ref,
    enter: Ref,
    leave,
    grow: Ref,
    publish: struct { global: u32, end: Ref },
    reserve: struct { mem: u32, end: Ref, bound: u32 },
    ensure: struct { mem: u32, pages: Ref },
    range: struct { mem: u32, base: Ref, size: Ref, bound: u32 },
    alloc: struct { callee: u32, size: Ref },
    init: struct { mem: u32, base: Ref, size: Ref },
};

const Graph = struct {
    nodes: [192]Node = undefined,
    len: usize = 1,
    events: [12]Event = undefined,
    count: usize = 0,
    result: Ref = none,
    aligned_limits: [192]u32 = @splat(max),
    limits: ?[]const ?Limit = null,

    fn intern(g: *Graph, node: Node) Ref {
        for (g.nodes[1..g.len], 1..) |n, k| if (std.meta.eql(n, node)) return @intCast(k);
        // One node per instruction, plus the three parameters, optional
        // normalizations and the expected expressions used in matching.
        std.debug.assert(g.len < g.nodes.len);
        g.nodes[g.len] = node;
        g.len += 1;
        return @intCast(g.len - 1);
    }
    fn lit(g: *Graph, bits: u32) Ref {
        return g.intern(.{ .op = .literal, .arg = bits });
    }
    fn binary(g: *Graph, op: Op, lhs: Ref, rhs: Ref) Ref {
        const swap = switch (op) {
            .add, .wide_mul, .mask, .eq, .ne => lhs > rhs,
            else => false,
        };
        return g.intern(.{ .op = op, .a = if (swap) rhs else lhs, .b = if (swap) lhs else rhs });
    }
    fn emit(g: *Graph, e: Event) void {
        g.events[g.count] = e;
        g.count += 1;
    }
    fn lower(g: *Graph, code: []const Inst, args: []const Ref, effects: anytype) bool {
        var locals: [48]Ref = @splat(none);
        @memcpy(locals[0..args.len], args);
        var stack: [96]Ref = undefined;
        var n: usize = 0;
        var inside = false;
        var published = false;
        var grew = false;
        var i: usize = 0;
        while (i < code.len) : (i += 1) {
            const x = code[i];
            const j = x.arg;
            if (g.count == g.events.len or x.take > n or x.give > 1) return false;
            const in = stack[n - x.take .. n];
            n -= x.take;
            var v: Ref = none;
            switch (x.op) {
                1, 26 => {},
                32...34 => {
                    if (j >= locals.len) return false;
                    if (x.op != 32) {
                        // A write in an optional arm needs a phi node.
                        if (inside) return false;
                        locals[j] = in[0];
                    }
                    if (locals[j] == none) return false;
                    v = locals[j];
                },
                35 => {
                    if (x.aux != 0) v = g.lit(j) else {
                        if (published) return false;
                        v = g.intern(.{ .op = .global, .arg = j });
                    }
                },
                36 => {
                    published = true;
                    g.emit(.{ .publish = .{ .global = j, .end = in[0] } });
                },
                63 => {
                    if (grew) return false;
                    v = g.intern(.{ .op = .pages, .arg = j });
                },
                64 => {
                    if (grew) return false;
                    grew = true;
                    v = g.intern(.{ .op = .grown, .a = in[0], .arg = j });
                    g.emit(.{ .grow = v });
                },
                65 => v = g.lit(j),
                66 => if (x.aux == 0) {
                    v = g.intern(.{ .op = .wide_literal, .arg = j });
                } else return false,
                124 => v = g.binary(.wide_add, in[0], in[1]),
                69 => v = g.intern(.{ .op = .zero, .a = in[0] }),
                173 => v = g.intern(.{ .op = .widen, .a = in[0] }),
                167 => v = g.intern(.{ .op = .wrap, .a = in[0] }),
                126 => v = g.binary(.wide_mul, in[0], in[1]),
                86 => v = g.binary(.wide_gt, in[0], in[1]),
                84 => v = g.binary(.wide_gt, in[1], in[0]),
                70, 71, 73, 75, 77, 79, 106, 107, 113, 114, 116, 118 => {
                    const op: Op = switch (x.op) {
                        70 => .eq,
                        71 => .ne,
                        73, 75 => .gt,
                        77, 79 => .le,
                        106 => .add,
                        107 => .sub,
                        113 => .mask,
                        114 => .either,
                        116 => .shl,
                        118 => .shr,
                        else => unreachable,
                    };
                    const reverse = x.op == 73 or x.op == 79;
                    v = g.binary(op, in[@intFromBool(reverse)], in[@intFromBool(!reverse)]);
                },
                4 => {
                    if (x.take != 1 or x.give != 0) return false;
                    // A diagnostic call may run before a terminal trap.
                    // No branch, return or handler may escape this arm.
                    var k = i + 1;
                    while (k < code.len and (code[k].op == 65 or code[k].op == 16 or code[k].op == 1)) k += 1;
                    if (k + 1 < code.len and code[k].op == 0 and code[k + 1].op == 11) {
                        g.emit(.{ .reject = in[0] });
                        i = k + 1;
                    } else {
                        if (inside) return false;
                        g.emit(.{ .enter = in[0] });
                        inside = true;
                    }
                },
                11 => {
                    if (!inside or x.give != 0) return false;
                    inside = false;
                    g.emit(.leave);
                },
                16 => {
                    const f = effects[j];
                    const constraint = if (g.limits) |limits| limits[j] else null;
                    if (constraint) |c| {
                        v = in[c.value];
                        g.emit(.{ .reject = g.binary(.gt, v, in[c.upper]) });
                        if (c.lower) |floor| {
                            if (g.count == g.events.len) return false;
                            g.emit(.{ .reject = g.binary(.gt, in[floor], v) });
                        }
                    } else switch (f.kind) {
                        .fits => {
                            if (g.nodes[in[2]].op != .literal) return false;
                            v = g.intern(.{ .op = .fits, .a = in[0], .b = in[1], .arg = g.nodes[in[2]].arg });
                        },
                        .ceil_pages => v = g.intern(.{ .op = .ceil, .a = in[0] }),
                        .aligned => {
                            v = g.intern(.{ .op = .aligned, .a = in[0], .arg = f.padding });
                            g.aligned_limits[v] = @min(g.aligned_limits[v], (f.bound +| f.padding) & ~f.padding);
                        },
                        .mark => {
                            if (published) return false;
                            v = g.intern(.{ .op = .global, .arg = f.global });
                        },
                        .reserve => g.emit(.{ .reserve = .{ .mem = f.mem, .end = in[0], .bound = f.bound } }),
                        .ensure => {
                            if (f.page_test != null) return false;
                            g.emit(.{ .ensure = .{ .mem = f.mem, .pages = in[0] } });
                        },
                        .range, .extend => {
                            g.emit(.{ .range = .{ .mem = f.mem, .base = in[0], .size = in[1], .bound = f.bound } });
                            if (f.kind == .extend) v = g.binary(.add, in[0], in[1]);
                        },
                        .allocate => {
                            published = true;
                            g.emit(.{ .alloc = .{ .callee = j, .size = in[in.len - 1] } });
                            v = g.intern(.{ .op = .fresh, .arg = j });
                        },
                        else => return false,
                    }
                },
                misc + 10, misc + 11 => g.emit(.{ .init = .{ .mem = j, .base = in[0], .size = in[2] } }),
                else => return false,
            }
            if (x.give == 1) {
                if (v == none) return false;
                stack[n] = v;
                n += 1;
            }
        }
        if (inside or n > 1) return false;
        if (n == 1) g.result = stack[0];
        return true;
    }

    fn ceiling(g: *Graph, ref: Ref, size: Ref) ?u32 {
        const n = g.nodes[ref];
        if (n.op != .gt or n.a != size or g.nodes[n.b].op != .literal) return null;
        return g.nodes[n.b].arg;
    }

    fn sumLimit(g: *Graph, ref: Ref, x: Ref, y: Ref) ?u32 {
        const n = g.nodes[ref];
        if (n.op != .zero) return null;
        const test_sum = g.nodes[n.a];
        if (test_sum.op != .fits or test_sum.a != x or test_sum.b != y) return null;
        return test_sum.arg;
    }

    fn padding(g: *Graph, ref: Ref, base: Ref) ?u32 {
        if (base == ref) return 0;
        const n = g.nodes[ref];
        if (n.op != .mask) return null;
        for ([_]Ref{ n.a, n.b }, [_]Ref{ n.b, n.a }) |m, sum| {
            if (g.nodes[m].op != .literal) continue;
            const pad = ~g.nodes[m].arg;
            if (pad == max or (pad & (pad + 1)) != 0) continue;
            if (sum == g.binary(.add, base, g.lit(pad))) return pad;
        }
        return null;
    }

    // The false arm guarantees capacity already. A normal exit from
    // the true arm must have grown the same memory by the exact gap.
    const Growth = struct { mem: u32, need: Ref };
    fn growth(g: *Graph, events: []const Event) ?Growth {
        if (events.len == 1 and events[0] == .ensure)
            return .{ .mem = events[0].ensure.mem, .need = events[0].ensure.pages };
        if (events.len != 4 or events[0] != .enter or events[1] != .grow or events[2] != .reject or events[3] != .leave) return null;
        const guard = g.nodes[events[0].enter];
        const have = g.nodes[guard.b];
        const result = events[1].grow;
        const grow = g.nodes[result];
        if (guard.op != .gt or have.op != .pages or have.arg != grow.arg or
            grow.a != g.binary(.sub, guard.a, guard.b)) return null;
        const trap = events[2].reject;
        if (trap != g.binary(.eq, result, g.lit(max)) and
            !(g.nodes[trap].op == .zero and g.nodes[trap].a == g.binary(.ne, result, g.lit(max)))) return null;
        return .{ .mem = have.arg, .need = guard.a };
    }

    fn rounded(g: *Graph, ref: Ref, end: Ref) bool {
        const n = g.nodes[ref];
        return (n.op == .ceil and n.a == end) or
            ref == g.binary(.shr, g.binary(.add, end, g.lit(page_mask)), g.lit(16));
    }
};

// If a disjunction traps, each component is false on normal return.
fn upperBound(g: *const Graph, reject: Ref, value: Ref, kind: Op, fuel: *usize) ?u32 {
    if (fuel.* == 0) return null;
    fuel.* -= 1;
    const cmp = g.nodes[reject];
    if (cmp.op == .either)
        return upperBound(g, cmp.a, value, kind, fuel) orelse upperBound(g, cmp.b, value, kind, fuel);
    if (cmp.op != .gt or cmp.a != value or g.nodes[cmp.b].op != kind) return null;
    return g.nodes[cmp.b].arg;
}

// Maximum over an unsigned expression, with no intermediate wrap.
// Only previously interned nodes can be operands, so this is a DAG pass.
fn wideBounds(g: *const Graph) [192]?u64 {
    var bounds: [192]?u64 = @splat(null);
    for (g.nodes[1..g.len], 1..) |node, i| {
        bounds[i] = switch (node.op) {
            .wide_literal => node.arg,
            .widen => if (g.nodes[node.a].op == .literal) g.nodes[node.a].arg else max,
            .wide_add => std.math.add(u64, bounds[node.a] orelse continue, bounds[node.b] orelse continue) catch null,
            .wide_mul => std.math.mul(u64, bounds[node.a] orelse continue, bounds[node.b] orelse continue) catch null,
            else => null,
        };
    }
    return bounds;
}

pub const Window = struct {
    pub const Origin = union(enum) {
        fixed: u32,
        saved: u32,
    };

    origin: Origin = .{ .fixed = 0 },
    limit: u32,
    bytes: u32,
    // Relative to the published base. An arbitrary byte window does
    // not imply alignment, even when its checked length is a power of two.
    index_shift: u5 = 0,

    pub fn savedBase(w: Window) ?u32 {
        return if (w.origin == .saved) w.origin.saved else null;
    }

    pub fn sameAllocation(w: Window, other: Window) bool {
        return w.limit == other.limit and std.meta.eql(w.origin, other.origin);
    }
};

// For stride 2^k the unsigned check index < length >> k proves
// (index << k) + stride <= length, including a partial last record.
// The arena proof separately ties the base and length to one allocation.
fn indexedWindow(g: *const Graph) ?Window {
    const result = g.nodes[g.result];
    if (result.op != .add) return null;
    const first = g.nodes[result.a];
    const base = if (first.op == .global) first else g.nodes[result.b];
    const offset = if (first.op == .global) g.nodes[result.b] else first;
    if (base.op != .global or offset.op != .shl) return null;
    const scale = g.nodes[offset.b];
    if (scale.op != .literal or scale.arg >= 32) return null;
    var out: ?Window = null;
    for (g.events[0..g.count]) |ev| {
        if (ev != .reject) return null;
        const cmp = g.nodes[ev.reject];
        if (cmp.op != .le or cmp.b != offset.a) continue;
        const count = g.nodes[cmp.a];
        if (count.op != .shr or count.b != offset.b) continue;
        const limit = g.nodes[count.a];
        if (limit.op != .global or limit.arg == base.arg) continue;
        const shift: u5 = @intCast(scale.arg);
        out = .{ .origin = .{ .saved = base.arg }, .limit = limit.arg, .bytes = @as(u32, 1) << shift, .index_shift = shift };
    }
    return out;
}

// Recognize a returned position whose complete byte range is checked
// against a private length. A check on the truncated sum is not enough.
pub fn checkedWindow(code: []const Inst, arity: usize, effects: anytype) ?Window {
    var args: [48]Ref = undefined;
    if (code.len > 96 or arity > args.len) return null;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    for (args[0..arity], 0..) |*arg, i| arg.* = g.intern(.{ .op = .param, .arg = @intCast(i) });
    if (!g.lower(code, args[0..arity], effects)) return null;
    // Check the relative interval in wide arithmetic, then translate
    // it by exactly the allocation origin. The allocator proves that
    // origin + requested length fits in this memory.
    var relative = g.nodes[g.result];
    var origin: Window.Origin = .{ .fixed = 0 };
    if (relative.op == .add) {
        const lhs = g.nodes[relative.a];
        const rhs = g.nodes[relative.b];
        const base = if (lhs.op == .wrap) rhs else lhs;
        relative = if (lhs.op == .wrap) lhs else rhs;
        if (relative.op != .wrap) return indexedWindow(&g);
        origin = switch (base.op) {
            .literal => .{ .fixed = base.arg },
            .global => .{ .saved = base.arg },
            else => return null,
        };
    }
    if (relative.op != .wrap) return null;
    const at = relative.a;
    const bounds = wideBounds(&g);
    var out: ?Window = null;
    for (g.events[0..g.count]) |ev| {
        if (ev != .reject) return null;
        const test_node = g.nodes[ev.reject];
        if (test_node.op != .wide_gt or bounds[test_node.a] == null) continue;
        const end = g.nodes[test_node.a];
        const ceiling_node = g.nodes[test_node.b];
        if (end.op != .wide_add or ceiling_node.op != .widen) continue;
        const limit = g.nodes[ceiling_node.a];
        if (limit.op != .global) continue;
        const length = g.nodes[if (end.a == at) end.b else if (end.b == at) end.a else continue];
        if (length.op != .wide_literal or length.arg == 0) continue;
        if (origin != .saved or origin.saved != limit.arg) out = .{ .origin = origin, .limit = limit.arg, .bytes = length.arg };
    }
    return out;
}

// Only an unconditional comparison against the same returned value
// contributes a lower bound. A disjunction can reject on either side.
fn lowerBound(g: *const Graph, reject: Ref, value: Ref, kind: Op, fuel: *usize) ?u32 {
    if (fuel.* == 0) return null;
    fuel.* -= 1;
    const cmp = g.nodes[reject];
    if (cmp.op == .either)
        return lowerBound(g, cmp.a, value, kind, fuel) orelse lowerBound(g, cmp.b, value, kind, fuel);
    if (cmp.op != .gt or cmp.b != value or g.nodes[cmp.a].op != kind) return null;
    return g.nodes[cmp.a].arg;
}

// Preserve the argument positions, including when the checked value
// is not the first parameter or comparisons are reversed.
pub fn checkedIdentity(code: []const Inst, arity: usize, effects: anytype) ?Limit {
    var args: [48]Ref = undefined;
    if (code.len > 96 or arity < 2 or arity > args.len) return null;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    for (args[0..arity], 0..) |*arg, i| arg.* = g.intern(.{ .op = .param, .arg = @intCast(i) });
    if (!g.lower(code, args[0..arity], effects) or g.nodes[g.result].op != .param) return null;
    var upper: ?u32 = null;
    var lower: ?usize = null;
    var fuel: usize = g.nodes.len;
    for (g.events[0..g.count]) |ev| {
        if (ev != .reject) return null;
        if (upperBound(&g, ev.reject, g.result, .param, &fuel)) |k| upper = k;
        if (lowerBound(&g, ev.reject, g.result, .param, &fuel)) |k| lower = k;
    }
    return .{ .value = g.nodes[g.result].arg, .upper = upper orelse return null, .lower = lower };
}

// Classify checked assignments independently from saved-mark proofs.
// A non-increasing cursor can still land inside a live object.
pub fn boundedRestore(code: []const Inst, effects: anytype, limits: []const ?Limit) ?u32 {
    return (restoreBounds(code, effects, limits) orelse return null).cursor;
}

// Infer the call edge independently of its target's eventual effect. On
// every normal return this wrapper delegates exactly once with the entry
// value. Neither a coincidentally equal expression nor a second call can
// stand in for the original mark.
pub const Forward = struct { target: u32, zero_global: ?u32 = null };

// On normal return every rejection predicate is false. A bitwise
// union is zero only when both operands are zero. A mask does not
// imply that its input is zero.
fn mustBeZero(g: *const Graph, id: Ref, fuel: *usize) ?u32 {
    if (fuel.* == 0) return null;
    fuel.* -= 1;
    const v = g.nodes[id];
    switch (v.op) {
        .global => return v.arg,
        .either => return mustBeZero(g, v.a, fuel) orelse mustBeZero(g, v.b, fuel),
        .ne => {
            for ([_]Ref{ v.a, v.b }, [_]Ref{ v.b, v.a }) |val, other| {
                if (g.nodes[other].op == .literal and g.nodes[other].arg == 0)
                    return mustBeZero(g, val, fuel);
            }
        },
        else => {},
    }
    return null;
}

pub fn guardedForward(code: []const Inst, effects: anytype) ?Forward {
    if (code.len < 2 or code.len > 96) return null;
    const last = code[code.len - 1];
    if (last.op != 16 or last.take != 1 or last.give != 0) return null;
    const prefix = code[0 .. code.len - 1];
    for (prefix) |ins| if (ins.op == 16) return null;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    const mark = g.intern(.{ .op = .param });
    if (!g.lower(prefix, &.{mark}, effects) or g.result != mark) return null;
    var result = Forward{ .target = last.arg };
    var fuel: usize = g.nodes.len;
    for (g.events[0..g.count]) |ev| {
        if (ev != .reject) return null;
        if (result.zero_global == null) result.zero_global = mustBeZero(&g, ev.reject, &fuel);
    }
    return result;
}

pub const Restore = struct { cursor: u32, floor: ?u32 };
pub fn restoreBounds(code: []const Inst, effects: anytype, limits: []const ?Limit) ?Restore {
    if (code.len > 96) return null;
    var g = Graph{ .limits = limits };
    g.nodes[none] = .{ .op = .absent };
    const value = g.intern(.{ .op = .param });
    if (!g.lower(code, &.{value}, effects) or g.count < 2) return null;
    const last = g.events[g.count - 1];
    if (last != .publish or last.publish.end != value) return null;
    var floor: ?u32 = null;
    var checked = false;
    var fuel: usize = g.nodes.len;
    for (g.events[0 .. g.count - 1]) |ev| {
        if (ev != .reject) return null;
        if (upperBound(&g, ev.reject, value, .global, &fuel) == last.publish.global) checked = true;
        if (lowerBound(&g, ev.reject, value, .global, &fuel)) |id| floor = id;
    }
    return if (checked) .{ .cursor = last.publish.global, .floor = floor } else null;
}

pub fn infer(comptime Effect: type, code: []const Inst, arity: usize, effects: []const Effect) Effect {
    if (code.len == 0 or code.len > 96 or arity > 3) return .{};
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    const x = g.intern(.{ .op = .param, .arg = 0 });
    const y = g.intern(.{ .op = .param, .arg = 1 });
    const z = g.intern(.{ .op = .param, .arg = 2 });
    const args = [_]Ref{ x, y, z };
    if (!g.lower(code, args[0..arity], effects)) return .{};
    const events = g.events[0..g.count];
    const out = g.result;
    if (events.len == 0) {
        if (arity == 3 and out == g.binary(.mask, g.binary(.le, x, z), g.binary(.le, y, g.binary(.sub, z, x)))) return .{ .kind = .fits };
        if (arity == 1 and g.rounded(out, x)) return .{ .kind = .ceil_pages };
        return .{};
    }
    if (arity == 1 and out == none) {
        if (g.growth(events)) |gr| {
            if (gr.need == x) return .{ .kind = .ensure, .mem = gr.mem };
            // Preserve a comparison-based request for replay on the
            // caller's operand, including its individual summands.
            const sum = g.nodes[gr.need];
            if (sum.op == .add) {
                const flip = g.nodes[sum.b].op == .literal;
                const base = g.nodes[if (flip) sum.b else sum.a];
                const cmp = g.nodes[if (flip) sum.a else sum.b];
                if (base.op == .literal and (cmp.op == .gt or cmp.op == .le)) {
                    const k = g.nodes[if (cmp.a == x) cmp.b else cmp.a];
                    if (k.op == .literal and (cmp.a == x or cmp.b == x)) {
                        const op: u16 = if (cmp.op == .gt) (if (cmp.a == x) 75 else 73) else (if (cmp.a == x) 77 else 79);
                        return .{ .kind = .ensure, .mem = gr.mem, .page_test = .{ .add = base.arg, .threshold = k.arg, .op = op } };
                    }
                }
            }
        }
    }
    if (events[0] == .reject) {
        const guard = events[0].reject;
        if (arity == 0 and events.len == 1 and g.nodes[out].op == .global and g.nodes[guard].op == .zero and g.nodes[guard].a == out)
            return .{ .kind = .mark, .global = g.nodes[out].arg };
        // Two zero-extended words multiply without overflow in i64.
        // Narrow only when the *same* product passed the unsigned test.
        if (arity == 2 and events.len == 1 and g.nodes[out].op == .wrap) {
            const product = g.nodes[out].a;
            const check = g.nodes[guard];
            const limit = g.nodes[check.b];
            const lhs = g.intern(.{ .op = .widen, .a = x });
            const rhs = g.intern(.{ .op = .widen, .a = y });
            if (check.op == .wide_gt and check.a == product and limit.op == .widen and g.nodes[limit.a].op == .literal and
                product == g.binary(.wide_mul, lhs, rhs))
                return .{ .kind = .checked_product, .bound = g.nodes[limit.a].arg };
        }
        if (arity == 1) {
            if (g.ceiling(guard, x)) |bound| {
                if (events.len == 1 and out != none) {
                    const pad = g.padding(out, x) orelse return .{};
                    if (bound <= max - pad) return .{ .kind = .aligned, .padding = pad, .bound = bound };
                }
                const gr = g.growth(events[1..]) orelse return .{};
                if (out == none and bound <= max - page_mask and g.rounded(gr.need, x))
                    return .{ .kind = .reserve, .mem = gr.mem, .bound = bound };
            }
            const last = events[events.len - 1];
            if (last != .publish or g.nodes[out].op != .global or g.nodes[out].arg != last.publish.global) return .{};
            const bound = g.sumLimit(guard, out, x) orelse return .{};
            const end = last.publish.end;
            const pad = g.padding(end, g.binary(.add, out, x)) orelse return .{};
            if (pad > max - page_mask or bound > max - page_mask - pad) return .{};
            const gr = g.growth(events[1 .. events.len - 1]) orelse return .{};
            if (g.rounded(gr.need, end)) return .{ .kind = .allocate, .mem = gr.mem, .global = last.publish.global, .bound = bound, .padding = pad, .align_end = true };
        }
        if (arity == 2 and events.len == 2 and events[1] == .reserve and out == none) {
            const bound = g.sumLimit(guard, x, y) orelse return .{};
            const res = events[1].reserve;
            if (res.end == g.binary(.add, x, y)) return .{ .kind = .range, .mem = res.mem, .bound = @min(bound, res.bound) };
        }
    }
    if (events[0] == .range) {
        const span = events[0].range;
        const end = g.binary(.add, span.base, span.size);
        if (arity == 2 and events.len == 1 and span.base == x and span.size == y and out == end)
            return .{ .kind = .extend, .mem = span.mem, .bound = span.bound };
        if (arity == 1 and events.len == 2 and events[1] == .publish and span.base == out and g.nodes[out].op == .global) {
            const put = events[1].publish;
            if (put.global != g.nodes[out].arg or put.end != end) return .{};
            const size = g.nodes[span.size];
            if (span.size != x and !(size.op == .aligned and size.a == x)) return .{};
            return .{ .kind = .allocate, .mem = span.mem, .global = put.global, .bound = span.bound, .padding = if (span.size == x) 0 else size.arg };
        }
    }
    if (arity > 0 and events[0] == .alloc and g.nodes[out].op == .fresh) {
        const alloc = events[0].alloc;
        if (alloc.size != args[arity - 1]) return .{};
        const f = effects[alloc.callee];
        if (events.len == 2 and events[1] == .init) {
            const init = events[1].init;
            if (init.base != out or init.mem != f.mem or init.size != alloc.size) return .{};
        } else if (events.len != 1) return .{};
        return f;
    }
    return .{};
}

// An append may publish its new cursor before a separate call reserves
// the pages. This only establishes a layout, never a usable pointer.
pub const Append = struct { cursor: u32, nonempty: bool };

pub fn appendCursor(code: []const Inst, effects: anytype) ?u32 {
    return (appendPolicy(code, effects) orelse return null).cursor;
}

pub fn appendPolicy(code: []const Inst, effects: anytype) ?Append {
    if (code.len == 0 or code.len > 96) return null;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    const size = g.intern(.{ .op = .param });
    if (!g.lower(code, &.{size}, effects) or g.count < 2) return null;
    const base = g.result;
    if (g.nodes[base].op != .global) return null;
    const cursor = g.nodes[base].arg;
    const last = g.events[g.count - 1];
    if (last != .publish or last.publish.global != cursor) return null;
    const end = g.nodes[last.publish.end];
    if (end.op != .add or (end.a != base and end.b != base)) return null;
    const delta = if (end.a == base) end.b else end.a;
    const step = g.nodes[delta];
    if (delta != size and !(step.op == .aligned and step.a == size)) return null;
    var limit = g.aligned_limits[delta];
    var bounded = false;
    var nonempty = false;
    for (g.events[0 .. g.count - 1]) |ev| {
        if (ev != .reject) return null;
        if (g.nodes[ev.reject].op == .zero and g.nodes[ev.reject].a == size) nonempty = true;
        if (g.sumLimit(ev.reject, base, delta) != null) bounded = true;
        if (g.ceiling(ev.reject, delta)) |k| limit = @min(limit, k);
        const cmp = g.nodes[ev.reject];
        if (cmp.op != .gt or cmp.a != base) continue;
        const diff = g.nodes[cmp.b];
        if (diff.op == .sub and diff.b == delta and g.nodes[diff.a].op == .literal and limit <= g.nodes[diff.a].arg)
            bounded = true;
    }
    return if (bounded) .{ .cursor = cursor, .nonempty = nonempty } else null;
}

pub const CheckedSpan = struct { base: u32, length: u32, limit: u32 };

// On a normal return, base < base + size <= limit. The strict
// comparison rules out both overflow and an empty span. Keep argument
// identities so the caller can bind the ceiling to an actual owner.
pub fn checkedSpan(code: []const Inst, arity: usize, effects: anytype) ?CheckedSpan {
    if (code.len == 0 or code.len > 96 or arity > 48) return null;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    var args: [48]Ref = undefined;
    for (args[0..arity], 0..) |*arg, i| arg.* = g.intern(.{ .op = .param, .arg = @intCast(i) });
    if (!g.lower(code, args[0..arity], effects)) return null;
    const sum = g.nodes[g.result];
    if (sum.op != .add) return null;
    for ([_]Ref{ sum.a, sum.b }, [_]Ref{ sum.b, sum.a }) |p, n| {
        const base = g.nodes[p];
        const length = g.nodes[n];
        if (base.op != .param or length.op != .param) continue;
        var positive = false;
        var limit: ?u32 = null;
        for (g.events[0..g.count]) |ev| {
            if (ev != .reject) return null;
            const cmp = g.nodes[ev.reject];
            if (cmp.a != g.result) continue;
            if (cmp.op == .le and cmp.b == p) positive = true;
            if (cmp.op == .gt and g.nodes[cmp.b].op == .param) limit = g.nodes[cmp.b].arg;
        }
        if (positive and limit != null) return .{ .base = base.arg, .length = length.arg, .limit = limit.? };
    }
    return null;
}

// Parameterized checks are useful provenance witnesses when an enclosing
// wrapper supplies the byte limit. Unlike an allocator, a check need not
// own the storage or establish its lifetime.
pub fn spanCheck(code: []const Inst, effects: anytype) bool {
    if (code.len == 0 or code.len > 96) return false;
    var g = Graph{};
    g.nodes[none] = .{ .op = .absent };
    const base = g.intern(.{ .op = .param, .arg = 0 });
    const size = g.intern(.{ .op = .param, .arg = 1 });
    const limit = g.intern(.{ .op = .param, .arg = 2 });
    if (!g.lower(code, &.{ base, size, limit }, effects) or g.count != 2 or g.result != none) return false;
    if (g.events[0] != .reject or g.events[1] != .reject) return false;
    const first = g.binary(.gt, base, limit);
    const second = g.binary(.gt, size, g.binary(.sub, limit, base));
    return g.events[0].reject == first and g.events[1].reject == second;
}
