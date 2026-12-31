//! Canonical affine addresses in the i32 residue ring. Roots are SSA
//! IDs in one block. A caller or predecessor must substitute every root.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const inference = @import("inference.zig");
pub const Error = error{ Opaque, Budget };
const Term = struct { id: u32, scale: u32 };
const Address = @This();
// SSA IDs are bounded by the graph builder. The upper half denotes
// globals that the enclosing function and its callees cannot mutate.
pub const global_tag: u32 = 1 << 31;
bias: u32 = 0,
len: u8 = 0,
terms: [6]Term = @splat(.{ .id = 0, .scale = 0 }),

// An affine return value may refer only to parameters of the entry
// block and globals that remain stable in the caller. Opaque SSA atoms
// are useful inside their own block but cannot escape as formal terms.
pub const Summary = struct {
    first: u32,
    result: Address,

    // Only specialize an address expression at a particular call edge.
    // The callee is unchanged. Direct numeric arguments may discharge
    // variable strides, but a relocation must retain its own identity.
    pub fn atCall(code: []const Inst, s: SSA, g: Graph, arity: usize, index: usize, caller: SSA, parent: []const Inst, args: []const u32, scratch: []?u32, fuel: *usize) ?Summary {
        if (!g.summarize or s.params != args.len or args.len == 0 or args.len > scratch.len) return null;
        if (fuel.* < code.len + args.len) return null;
        fuel.* -= code.len + args.len;
        const values = scratch[0..args.len];
        for (args, values) |arg, *value| {
            value.* = null;
            const root = caller.copyRoot(arg) orelse continue;
            const n = literal(parent, root) orelse continue;
            const op = parent[root - 1];
            if (!op.returnsRelocation() and op.relative == null and op.tail_of == null) value.* = n;
        }
        var bound = s;
        bound.literal_parameters = values;
        for (code, s.uses) |op, use| {
            if (op.op != 108 and op.op != 116) continue;
            if (bound.literalParameter(use.y) != null or (op.op == 108 and bound.literalParameter(use.x) != null))
                return fromBody(code, bound, g, arity, index);
        }
        return null;
    }

    // A guard may trap or choose an equivalent computation. Follow all
    // reachable normal exits using the label's stack convention, never
    // the value that happened to precede the last end instruction.
    pub fn fromBody(code: []const Inst, s: SSA, g: Graph, arity: usize, index: usize) ?Summary {
        if (!g.summarize) return null;
        const exit = g.blocks[g.blocks.len - 1];
        if (!exit.reachable) return null;
        var answer: ?Address = null;
        var fuel: usize = 1024;
        for (exit.incoming) |k| {
            const e = g.edges[k];
            if (!g.blocks[e.from].reachable) continue;
            const id = s.returnValue(e, arity, index) orelse return null;
            const addr = Address.init(code, s, id, 0) catch return null;
            var paths: Trace(1) = .{};
            paths.start(e.from, .{addr});
            while (paths.next(code, s, g, &fuel) catch return null) |entry| {
                if (answer) |first| {
                    if (!first.equal(&entry[0])) return null;
                } else answer = entry[0];
            }
        }
        return .{ .first = s.blocks[0].first, .result = answer orelse return null };
    }
};

// Backward substitution to the function entry. Keep correlated forms
// together (e.g. the destination and byte count of one copy). A repeated
// demand closes a cycle only for the same block and the entire tuple.
// Exhausting the iterator successfully is required before publication.
pub fn Trace(comptime width: usize) type {
    return struct {
        const Self = @This();
        const Forms = [width]Address;
        const Request = struct { block: u32, forms: Forms };
        work: [128]Request = undefined,
        count: usize = 0,
        cursor: usize = 0,

        pub fn start(t: *Self, block: u32, forms: Forms) void {
            t.work[0] = .{ .block = block, .forms = forms };
            t.count = 1;
            t.cursor = 0;
        }

        fn seen(t: *const Self, item: *const Request) bool {
            search: for (t.work[0..t.count]) |*old| {
                if (old.block != item.block) continue;
                for (&old.forms, &item.forms) |*a, *b| if (!a.equal(b)) continue :search;
                return true;
            }
            return false;
        }

        pub fn next(t: *Self, code: []const Inst, s: SSA, g: Graph, fuel: *usize) Error!?Forms {
            return t.nextAt(code, s, g, fuel, 0);
        }

        // For an induction step, substitute up to the loop header. A
        // path bypassing it cannot establish a recurrence at that header.
        pub fn nextAt(t: *Self, code: []const Inst, s: SSA, g: Graph, fuel: *usize, stop: u32) Error!?Forms {
            const forms = try t.nextLocal(code, s, g, fuel, stop) orelse return null;
            if (stop == 0) {
                const first = s.blocks[0].first;
                for (&forms) |*form| {
                    for (form.terms[0..form.len]) |term| {
                        if (term.id >= global_tag) continue;
                        if (term.id < first or term.id - first >= s.params) return error.Opaque;
                    }
                }
            }
            return forms;
        }

        // Within one invocation, a value produced in the entry block
        // can still name a local factor. It must never be exported as
        // a function summary. nextAt() checks parameters at that boundary.
        pub fn nextLocal(t: *Self, code: []const Inst, s: SSA, g: Graph, fuel: *usize, stop: u32) Error!?Forms {
            while (t.cursor < t.count) {
                const item = &t.work[t.cursor];
                t.cursor += 1;
                if (item.block < stop) return error.Opaque;
                if (item.block == stop) return item.forms;
                var reached = false;
                for (g.blocks[item.block].incoming) |k| {
                    const e = g.edges[k];
                    if (!g.blocks[e.from].reachable) continue;
                    reached = true;
                    if (fuel.* == 0) return error.Budget;
                    fuel.* -= 1;
                    var prev = Request{ .block = e.from, .forms = undefined };
                    for (&item.forms, &prev.forms) |*form, *dest| dest.* = try form.incoming(code, s, g, e);
                    if (t.seen(&prev)) continue;
                    if (t.count == t.work.len) return error.Budget;
                    t.work[t.count] = prev;
                    t.count += 1;
                }
                if (!reached) return error.Opaque;
            }
            return null;
        }
    };
}

pub fn sameTerms(x: *const Address, y: *const Address) bool {
    if (x.len != y.len) return false;
    for (x.terms[0..x.len], y.terms[0..y.len]) |a, b| if (a.id != b.id or a.scale != b.scale) return false;
    return true;
}

pub fn equal(x: *const Address, y: *const Address) bool {
    return x.bias == y.bias and x.sameTerms(y);
}

pub fn insert(x: *Address, id: u32, scale: u32) Error!void {
    if (scale == 0) return;
    var i: usize = 0;
    while (i < x.len and x.terms[i].id < id) i += 1;
    if (i < x.len and x.terms[i].id == id) {
        x.terms[i].scale +%= scale;
        if (x.terms[i].scale == 0) {
            x.len -= 1;
            while (i < x.len) : (i += 1) x.terms[i] = x.terms[i + 1];
        }
        return;
    }
    if (x.len == x.terms.len) return error.Budget;
    var k: usize = x.len;
    while (k > i) : (k -= 1) x.terms[k] = x.terms[k - 1];
    x.terms[i] = .{ .id = id, .scale = scale };
    x.len += 1;
}

fn literal(code: []const Inst, id: u32) ?u32 {
    if (id == 0 or id > code.len or code[id - 1].op != 65) return null;
    return code[id - 1].arg;
}

fn factor(code: []const Inst, s: SSA, id: u32) ?u32 {
    return literal(code, id) orelse s.literalParameter(id);
}

fn expand(x: *Address, code: []const Inst, s: SSA, id: u32, scale: u32, fuel: *u32, comptime typed: bool) Error!void {
    if (scale == 0) return;
    if (id == 0) return error.Opaque;
    if (fuel.* == 0) return error.Budget;
    fuel.* -= 1;
    if (id >= s.phi_start and id - s.phi_start < s.locals and id - s.phi_start >= s.params) return;
    if (id > code.len) {
        if (!typed and id < s.phi_start) {
            const result = s.projections[id - code.len - 1];
            if (result.address) |callee|
                return x.substitute(code, s, &callee.result, callee.first, s.uses[result.pc].args, scale, fuel);
        }
        return x.insert(id, scale);
    }
    const ins = code[id - 1];
    const u = s.uses[id - 1];
    // Preserve the point of each read and the original layout identity.
    // Numeric summaries cannot carry those across calls.
    if (typed and (ins.relative != null or ins.op == 35 or ins.op == 16))
        return x.insert(id, scale);
    switch (ins.op) {
        16 => if (u.call_address) |callee|
            return x.substitute(code, s, &callee.result, callee.first, u.args, scale, fuel),
        35 => {
            if (ins.aux != 0) {
                x.bias +%= scale *% ins.arg;
                return;
            }
            if (u.invariant_global) return x.insert(global_tag | ins.arg, scale);
        },
        65 => {
            x.bias +%= scale *% ins.arg;
            return;
        },
        106, 107 => {
            try x.expand(code, s, u.x, scale, fuel, typed);
            return x.expand(code, s, u.y, if (ins.op == 106) scale else 0 -% scale, fuel, typed);
        },
        108 => {
            if (factor(code, s, u.x)) |n| return x.expand(code, s, u.y, scale *% n, fuel, typed);
            if (factor(code, s, u.y)) |n| return x.expand(code, s, u.x, scale *% n, fuel, typed);
        },
        116 => if (factor(code, s, u.y)) |n| return x.expand(code, s, u.x, scale << @truncate(n), fuel, typed),
        else => {},
    }
    return x.insert(id, scale);
}

pub fn add(x: *Address, code: []const Inst, s: SSA, id: u32, scale: u32) Error!void {
    var fuel: u32 = 64;
    try x.expand(code, s, id, scale, &fuel, false);
}

pub fn addTyped(x: *Address, code: []const Inst, s: SSA, id: u32, scale: u32) Error!void {
    var fuel: u32 = 64;
    try x.expand(code, s, id, scale, &fuel, true);
}

pub fn init(code: []const Inst, s: SSA, id: u32, offset: u32) Error!Address {
    var x = Address{ .bias = offset };
    var fuel: u32 = 64;
    try x.expand(code, s, id, 1, &fuel, false);
    return x;
}

// Rewrite all arguments on one edge together. Never pair a base from
// one predecessor with an index from another.
pub fn incoming(x: *const Address, code: []const Inst, s: SSA, g: Graph, e: Graph.Edge) Error!Address {
    return x.rewrite(code, s, g, e, false);
}

pub fn incomingTyped(x: *const Address, code: []const Inst, s: SSA, g: Graph, e: Graph.Edge) Error!Address {
    return x.rewrite(code, s, g, e, true);
}

fn rewrite(x: *const Address, code: []const Inst, s: SSA, g: Graph, e: Graph.Edge, comptime typed: bool) Error!Address {
    var result = Address{ .bias = x.bias };
    const first = s.blocks[e.to].first;
    for (x.terms[0..x.len]) |term| {
        if (term.id >= global_tag) {
            try result.insert(term.id, term.scale);
            continue;
        }
        if (term.id < first or term.id - first >= s.locals + g.blocks[e.to].height) return error.Opaque;
        const arg = s.argument(g, e, term.id - first);
        if (typed) try result.addTyped(code, s, arg, term.scale) else try result.add(code, s, arg, term.scale);
    }
    return result;
}

pub fn stable(x: *const Address, changes: inference.GlobalMask) bool {
    for (x.terms[0..x.len]) |t| {
        if (t.id >= global_tag and changes & inference.globalBit(t.id - global_tag) != 0) return false;
    }
    return true;
}

// Compose in the residue ring under one shared expansion budget. A
// nested call may reference any actual argument multiple times.
fn substitute(x: *Address, code: []const Inst, s: SSA, form: *const Address, first: u32, args: []const u32, scale: u32, fuel: *u32) Error!void {
    x.bias +%= form.bias *% scale;
    for (form.terms[0..form.len]) |t| {
        const k = t.scale *% scale;
        if (t.id >= global_tag) {
            try x.insert(t.id, k);
            continue;
        }
        if (t.id < first or t.id - first >= args.len) return error.Opaque;
        try x.expand(code, s, args[t.id - first], k, fuel, false);
    }
}

pub fn translate(x: *const Address, code: []const Inst, s: SSA, first: u32, args: []const u32, changes: inference.GlobalMask) Error!Address {
    if (!x.stable(changes)) return error.Opaque;
    var y = Address{};
    var fuel: u32 = 64;
    try y.substitute(code, s, x, first, args, 1, &fuel);
    return y;
}

// All possible differences are congruent to the bias difference modulo
// gcd(2^32, each coefficient difference). Even unknown indices cannot
// alias fields in distinct lanes of a strided array.
fn differenceMask(x: *const Address, y: *const Address) u64 {
    var bits: u6 = 32;
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len or j < y.len) {
        const a = if (i < x.len) x.terms[i].id else std.math.maxInt(u32);
        const b = if (j < y.len) y.terms[j].id else std.math.maxInt(u32);
        var diff: u32 = 0;
        if (a <= b) {
            diff = x.terms[i].scale;
            i += 1;
        }
        if (b <= a) {
            diff -%= y.terms[j].scale;
            j += 1;
        }
        bits = @min(bits, @ctz(diff));
    }
    return (@as(u64, 1) << bits) - 1;
}

pub const Lane = enum(u32) {
    byte = 1,
    half = 2,
    word = 4,

    pub fn load(op: u32) ?Lane {
        return switch (op) {
            40 => .word,
            45 => .byte,
            47 => .half,
            else => null,
        };
    }

    pub fn defines(lane: Lane, op: u32) bool {
        return switch (lane) {
            .word => op == 54,
            .byte => op == 58,
            .half => op == 59,
        };
    }
};

// Equally wide overlapping cells coincide if their addresses differ by
// a multiple of their width. Absolute alignment is immaterial.
pub fn sameLane(x: *const Address, y: *const Address, lane: Lane) bool {
    const mask = @backingInt(lane) - 1;
    return (x.bias ^ y.bias) & mask == 0 and x.differenceMask(y) >= mask;
}

pub fn disjoint(x: *const Address, width: u32, y: *const Address, other: u32) bool {
    if (width == 0 or other == 0) return true;
    const mask = x.differenceMask(y);
    return ((y.bias -% x.bias) & mask) >= width and ((x.bias -% y.bias) & mask) >= other;
}
