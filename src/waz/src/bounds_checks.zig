//! Remove guards only when the incoming SSA state proves that they cannot
//! fire. The optional, more expensive verifier runs on the rewritten IR.
const std = @import("std");
const Body = @import("stack_ir.zig");
const Inst = Body.Inst;
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Flow = @import("proof_dataflow.zig");
const Bounds = Flow.Bounds;
const proof = @import("proof.zig");
const A = std.mem.Allocator;
const Stats = struct { guards: usize = 0, calls: usize = 0 };

fn trapOnly(code: []const Inst, i: usize) bool {
    return code[i].op == 4 and i + 2 < code.len and code[i + 1].op == 0 and
        code[i + 2].op == 11 and code[i + 2].give == 0;
}

fn truth(always: bool, never: bool) Bounds {
    return .{ .lo = @intFromBool(always), .hi = @intFromBool(!never) };
}

// Only total, side-effect-free instructions can disappear with a predicate.
// In particular, even a bounded load may trap and is never discarded here.
fn pure(op: u16) bool {
    return switch (op) {
        27, 32, 35, 63, 65, 69...79, 106...108, 113...118 => true,
        else => false,
    };
}

fn calculate(p: *proof.State, memories: anytype, ins: Inst, x: Bounds, y: Bounds, z: Bounds) Bounds {
    return switch (ins.op) {
        27 => blk: {
            if (z.hi == 0) return y;
            if (z.lo != 0) return x;
            var both = x;
            both.join(y);
            break :blk both;
        },
        45 => .{ .hi = 255 },
        47 => .{ .hi = 65535 },
        63 => .{ .lo = memories[ins.arg].lo, .hi = memories[ins.arg].hi orelse 65536 },
        65 => .{ .lo = ins.arg, .hi = ins.arg },
        69 => truth(x.hi == 0, x.lo != 0),
        70, 71 => blk: {
            const equal = x.lo == x.hi and y.lo == y.hi and x.lo == y.lo;
            const distinct = x.hi < y.lo or y.hi < x.lo;
            break :blk if (ins.op == 70) truth(equal, distinct) else truth(distinct, equal);
        },
        73 => truth(x.hi < y.lo, x.lo >= y.hi),
        75 => truth(x.lo > y.hi, x.hi <= y.lo),
        77 => truth(x.hi <= y.lo, x.lo > y.hi),
        79 => truth(x.lo >= y.hi, x.hi < y.lo),
        72, 74, 76, 78 => .{ .hi = 1 },
        106...108, 113...118 => blk: {
            var v = proof.Value{};
            p.transferInteger(&v, ins.op, .{ .lo = x.lo, .hi = x.hi }, .{ .lo = y.lo, .hi = y.hi }, x.lo >= y.hi);
            break :blk .{ .lo = v.lo, .hi = v.hi };
        },
        else => .{},
    };
}

// Memory identity is kept separately from the scalar interval. The size
// read is local to a pure expression, so a call cannot grow memory between
// the read and its use. A 4 GiB byte count does not fit in i32.
const Operand = struct {
    bounds: Bounds = .{},
    pages: ?u32 = null,
    capacity: ?u32 = null,

    fn apply(p: *proof.State, memories: anytype, ins: Inst, args: []const Operand) Operand {
        const x: Operand = if (args.len > 0) args[0] else .{};
        const y: Operand = if (args.len > 1) args[1] else .{};
        const z: Operand = if (args.len > 2) args[2] else .{};
        var v = Operand{ .bounds = calculate(p, memories, ins, x.bounds, y.bounds, z.bounds) };
        if (ins.op == 63) v.pages = ins.arg;
        if (ins.op == 116 and x.bounds.hi < 65536 and y.bounds.lo == 16 and y.bounds.hi == 16)
            v.capacity = x.pages;
        if (y.capacity == x.bounds.memory and ins.op == 75) v.bounds = .{ .hi = 0 };
        if (x.capacity == y.bounds.memory and ins.op == 107)
            v.bounds.lo = @max(v.bounds.lo, y.bounds.room);
        return v;
    }
};
const Evaluation = struct { value: Operand = .{}, checked: bool = false };

// Interpret small wrappers with the actual argument intervals. Only accept
// straight-line, total computations and proven-false trap branches. A shared
// fuel budget bounds both recursion and expansion of a call DAG.
fn evaluate(p: *proof.State, funcs: anytype, memories: anytype, call: Inst, args: []const Operand, fuel: *usize, depth: usize) ?Evaluation {
    const d = funcs[call.arg];
    const body = d.lowered orelse return null;
    const code = body.code.items;
    if (depth == 0 or code.len > fuel.* or call.give > 1 or args.len != d.params.len) return null;
    fuel.* -= code.len;
    var stack: [16]Operand = undefined;
    var len: usize = 0;
    var result = Evaluation{};
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        const ins = code[i];
        if (ins.take > len) return null;
        len -= ins.take;
        const operands = stack[len..][0..ins.take];
        if (trapOnly(code, i)) {
            if (operands.len != 1 or operands[0].bounds.hi != 0) return null;
            result.checked = true;
            i += 2;
            continue;
        }
        if (len == stack.len) return null;
        if (ins.op == 16) {
            const nested = evaluate(p, funcs, memories, ins, operands, fuel, depth - 1) orelse return null;
            result.checked = result.checked or nested.checked;
            stack[len] = nested.value;
        } else if (ins.op == 32) {
            if (ins.arg >= args.len) return null;
            stack[len] = args[ins.arg];
        } else if (pure(ins.op)) {
            stack[len] = Operand.apply(p, memories, ins, operands);
        } else return null;
        len += ins.give;
    }
    if (len != call.give) return null;
    if (len == 1) result.value = stack[0];
    return result;
}

// All backward edges target the top of a structured loop. A local with
// no definition in the loop body keeps the preheader value on every
// iteration. Stack arguments and assigned locals stay unconstrained.
fn loopInvariant(flow: Flow, block: usize, slot: u32) bool {
    if (slot >= flow.ssa.locals) return false;
    const start = flow.graph.blocks[block].start;
    if (start == 0 or flow.code[start - 1].op != 3) return false;
    const end = flow.graph.regions[start - 1].end;
    for (flow.code[start..end]) |ins| {
        if ((ins.op == 33 or ins.op == 34) and ins.arg == slot) return false;
    }
    return true;
}

fn incoming(flow: Flow, block: usize, slot: u32) Bounds {
    var joined: ?Bounds = null;
    for (flow.graph.blocks[block].incoming) |idx| {
        const e = flow.graph.edges[idx];
        if (!flow.graph.blocks[e.from].reachable) continue;
        if (e.from >= block) {
            if (!loopInvariant(flow, block, slot)) return .{};
            continue;
        }
        const arg = flow.ssa.argument(flow.graph, e, slot);
        const v = flow.edgeValue(e, arg);
        if (joined) |*b| b.join(v) else joined = v;
    }
    return joined orelse .{};
}

// The operand slice must be a self-contained expression in one basic block.
// Never remove an enclosing block's stack values, a local.tee or an effect.
fn expression(code: []const Inst, removable: []const bool, floor: usize, pc: usize) ?usize {
    var need: usize = code[pc].take;
    var start = pc;
    while (need != 0) {
        if (start == floor) return null;
        start -= 1;
        if (!removable[start] or code[start].give != 1) return null;
        need = need - 1 + code[start].take;
    }
    return start;
}

const Entry = struct {
    params: []Bounds,
    open: bool,
    protocol: bool,
    seen: bool = false,
    pending: usize = 0,

    fn record(self: *Entry, ids: []const u32, values: []const Bounds) void {
        if (self.open) return;
        if (ids.len != self.params.len) {
            self.open = true;
            return;
        }
        for (self.params, ids) |*dst, id| {
            if (self.seen) dst.join(values[id]) else dst.* = values[id];
        }
        self.seen = true;
    }
};

fn rewrite(a: A, funcs: anytype, memories: anytype, d: anytype, body: *Body, stats: *Stats, entries: []Entry, index: usize) !void {
    const code = body.code.items;
    for (code, 0..) |ins, pc| {
        if (trapOnly(code, pc) or ins.op == 16) break;
    } else return;
    const g = try Graph.init(a, body);
    const ssa = try SSA.init(a, g, code, d.locals.len, d.results.len) orelse {
        for (code) |ins| if (ins.op == 16) {
            entries[ins.arg].open = true;
        };
        return;
    };
    const entry = entries[index];
    const values = try a.alloc(Bounds, ssa.size);
    @memset(values, .{});
    const flow = Flow{ .bounds = values, .after = values, .ssa = ssa, .graph = g, .code = code, .prior = false };
    var report = proof.Report{ .a = a };
    var p = try proof.State.init(&report, "", 0, 0);
    const removable = try a.alloc(bool, code.len);
    const dead = try a.alloc(bool, code.len);
    @memset(removable, false);
    @memset(dead, false);
    var changed = false;
    for (g.blocks, ssa.blocks, 0..) |b, block, idx| {
        if (!b.reachable or b.start == code.len) continue;
        for (block.live) |slot| {
            if (idx == 0) {
                if (slot < d.params.len) {
                    if (entry.seen and !entry.open) values[block.first + slot] = entry.params[slot];
                } else if (slot < d.locals.len) values[block.first + slot] = .{ .hi = 0 };
            } else values[block.first + slot] = incoming(flow, idx, slot);
        }
        for (b.start..b.end) |pc| {
            const ins = code[pc];
            const u = ssa.uses[pc];
            var end: usize = 0;
            if (ins.op == 16) {
                entries[ins.arg].record(u.args, values);
                var args: [16]Operand = undefined;
                if (u.args.len > args.len) continue;
                for (u.args, 0..) |id, k| args[k] = .{ .bounds = values[id] };
                var fuel: usize = 128;
                const result = evaluate(&p, funcs, memories, ins, args[0..u.args.len], &fuel, 8) orelse continue;
                removable[pc] = true;
                if (ins.give == 1) values[pc + 1] = result.value.bounds;
                if (ins.give == 0 and result.checked) end = pc + 1;
            } else {
                removable[pc] = pure(ins.op);
                if (ins.give == 1) values[pc + 1] = calculate(&p, memories, ins, values[u.x], values[u.y], values[u.z]);
                // A completed access certifies this SSA address only on its
                // normal successor. Never use the access guarded by a check.
                if (@import("opcode.zig").memoryAlignment(ins.op)) |shift| {
                    if (u.x != 0) values[u.x].include(ins.arg, @as(u64, ins.aux) + (@as(u64, 1) << shift));
                }
                if (trapOnly(code, pc) and block.condition != 0 and values[block.condition].hi == 0) end = pc + 3;
            }
            // A guard can be redundant for the current set of callers but
            // essential to the unconditional postcondition of a memory
            // primitive. Keep that proof local to the primitive.
            if (end == 0 or entry.protocol) continue;
            const start = expression(code, removable, b.start, pc) orelse continue;
            @memset(dead[start..end], true);
            changed = true;
            if (ins.op == 16) stats.calls += 1 else stats.guards += 1;
        }
    }
    if (changed) body.erase(dead);
}

// All references in this IR are direct. Visit callers before callees. An
// exported entry or an unresolved cycle has unrestricted parameter ranges.
pub fn run(a: A, scratch: *std.heap.ArenaAllocator, funcs: anytype, memories: anytype, roots: []const bool) !Stats {
    var stats = Stats{};
    const entries = try a.alloc(Entry, funcs.len);
    const queue = try a.alloc(usize, funcs.len);
    const effects = try @import("inference.zig").initialEffects(a, funcs);
    for (funcs, entries, roots, effects) |d, *entry, root, fx| {
        const placement = d.params.len == 1 and d.results.len == 1 and d.lowered != null and
            @import("proof_effect.zig").appendCursor(d.lowered.?.code.items, effects) != null;
        entry.* = .{ .params = try a.alloc(Bounds, d.params.len), .open = root or d.host, .protocol = fx.kind != .unknown or placement };
    }
    for (funcs) |d| if (d.lowered) |body| {
        for (body.code.items) |ins| if (ins.op == 16) {
            entries[ins.arg].pending += 1;
        };
    };
    var tail: usize = 0;
    for (entries, 0..) |entry, i| if (entry.pending == 0) {
        queue[tail] = i;
        tail += 1;
    };
    var head: usize = 0;
    while (head < tail) : (head += 1) {
        const i = queue[head];
        const d = funcs[i];
        const body = if (d.lowered) |*b| b else continue;
        // Count edges before compacting instructions. The worklist cannot
        // observe an entry until this caller has recorded every argument.
        for (body.code.items) |ins| if (ins.op == 16) {
            entries[ins.arg].pending -= 1;
            if (entries[ins.arg].pending == 0) {
                queue[tail] = ins.arg;
                tail += 1;
            }
        };
        _ = scratch.reset(.retain_capacity);
        try rewrite(scratch.allocator(), funcs, memories, d, body, &stats, entries, i);
    }
    for (entries) |*entry| if (entry.pending != 0) {
        entry.open = true;
    };
    for (funcs, entries, 0..) |d, entry, i| if (entry.pending != 0) {
        if (d.lowered) |*body| {
            _ = scratch.reset(.retain_capacity);
            try rewrite(scratch.allocator(), funcs, memories, d, body, &stats, entries, i);
        }
    };
    return stats;
}
