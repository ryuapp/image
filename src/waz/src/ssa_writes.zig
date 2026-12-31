//! May-write footprints for memory SSA. Every reachable destination must
//! be represented. Missing bodies, untranslatable paths and exhausted
//! budgets make the affected memories opaque. Never use a partial set.
const std = @import("std");
const Address = @import("ssa_address.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const opcode = @import("opcode.zig");
const bit = @import("inference.zig").bit;
const GlobalMask = @import("inference.zig").GlobalMask;
const A = std.mem.Allocator;
const Writes = @This();

first: u32,
ranges: []const Range,
clobbered: u64,

const Range = struct {
    memory: u32,
    dest: Address,
    bytes: Address,

    fn equal(x: *const Range, y: *const Range) bool {
        return x.memory == y.memory and x.dest.equal(&y.dest) and x.bytes.equal(&y.bytes);
    }

    fn translate(r: *const Range, code: []const Inst, s: SSA, first: u32, args: []const u32, changes: GlobalMask) ?Range {
        return .{
            .memory = r.memory,
            .dest = r.dest.translate(code, s, first, args, changes) catch return null,
            .bytes = r.bytes.translate(code, s, first, args, changes) catch return null,
        };
    }

    fn store(code: []const Inst, s: SSA, pc: usize) ?Range {
        const ins = code[pc];
        const u = s.uses[pc];
        // For a bulk operation aux is not a destination offset. Carry
        // the length through calls until the actual arguments are known.
        if (ins.op == opcode.misc + 8 or ins.op == opcode.misc + 10 or ins.op == opcode.misc + 11) return .{
            .memory = ins.arg,
            .dest = Address.init(code, s, u.x, 0) catch return null,
            .bytes = Address.init(code, s, u.z, 0) catch return null,
        };
        const shift = opcode.memoryAlignment(ins.op) orelse return null;
        return .{
            .memory = ins.arg,
            .dest = Address.init(code, s, u.x, ins.aux) catch return null,
            .bytes = .{ .bias = @as(u32, 1) << shift },
        };
    }
};

pub fn disjoint(w: Writes, code: []const Inst, s: SSA, args: []const u32, changes: GlobalMask, memory: u32, addr: *const Address, width: u32) bool {
    if (w.clobbered & bit(memory) != 0) return false;
    for (w.ranges) |*r| {
        if (r.memory != memory) continue;
        const actual = r.translate(code, s, w.first, args, changes) orelse return false;
        if (actual.bytes.len != 0 or !actual.dest.disjoint(actual.bytes.bias, addr, width)) return false;
    }
    return true;
}

const Builder = struct {
    ranges: [64]Range = undefined,
    len: usize = 0,
    fuel: usize = 1024,
    clobbered: u64 = 0,

    fn add(b: *Builder, r: Range) bool {
        if (r.bytes.len == 0 and r.bytes.bias == 0) return true;
        for (b.ranges[0..b.len]) |*saved| if (saved.equal(&r)) return true;
        if (b.len == b.ranges.len) return false;
        b.ranges[b.len] = r;
        b.len += 1;
        return true;
    }

    // Pass the destination and length over the same predecessor edge.
    // Only entry parameters and stable globals can leave this function.
    fn collect(b: *Builder, v: anytype, pc: usize, r: Range) bool {
        var paths: Address.Trace(2) = .{};
        paths.start(v.cfg.block_at[pc], .{ r.dest, r.bytes });
        while (paths.next(v.code, v.ssa, v.cfg, &b.fuel) catch return false) |entry| {
            if (!b.add(.{ .memory = r.memory, .dest = entry[0], .bytes = entry[1] })) return false;
        }
        return true;
    }

    fn record(b: *Builder, v: anytype, pc: usize, stores: u64) void {
        const ins = v.code[pc];
        if (ins.op == 16) {
            if (stores & ~b.clobbered == 0) return;
            const child = v.calls[ins.arg] orelse {
                b.clobbered |= stores;
                return;
            };
            b.clobbered |= child.clobbered;
            for (child.ranges) |*r| {
                if (b.clobbered & bit(r.memory) != 0) continue;
                const actual = r.translate(v.code, v.ssa, child.first, v.ssa.uses[pc].args, v.changes);
                if (actual == null or !b.collect(v, pc, actual.?)) b.clobbered |= bit(r.memory);
            }
        } else {
            if (b.clobbered & bit(ins.arg) != 0) return;
            const r = Range.store(v.code, v.ssa, pc);
            if (r == null or !b.collect(v, pc, r.?)) b.clobbered |= bit(ins.arg);
        }
    }

    fn scan(b: *Builder, v: anytype, effects: anytype, memories: anytype) bool {
        if (!v.cfg.summarize) return false;
        // Trace visits (block, destination, length) tuples. An invariant
        // back edge closes immediately. Changing ranges must converge to
        // a finite set within budget or invalidate the entire memory.
        for (v.code, 0..) |ins, pc| {
            if (!v.cfg.blocks[v.cfg.block_at[pc]].reachable) continue;
            if (ins.op == 16) {
                b.record(v, pc, effects[ins.arg].stores);
            } else if (ins.writesMemory()) {
                if (memories[ins.arg].host) return false;
                b.record(v, pc, 0);
            }
        }
        // A failed path may already have emitted some ranges.
        var kept: usize = 0;
        for (b.ranges[0..b.len]) |r| {
            if (b.clobbered & bit(r.memory) != 0) continue;
            b.ranges[kept] = r;
            kept += 1;
        }
        b.len = kept;
        return true;
    }
};

// Process leaves before callers. A recursive component, an opaque callee
// or a saturated effect mask never releases its waiting callers.
pub fn build(a: A, calls: []?Writes, bodies: anytype, incoming: anytype, effects: anytype, memories: anytype) !void {
    const pending = try a.alloc(usize, calls.len);
    @memset(pending, 0);
    for (effects, incoming) |fx, users| {
        if (fx.stores == 0) continue;
        for (users.items) |call| pending[call.function] += 1;
    }
    var ready: std.ArrayList(usize) = .empty;
    for (effects, pending, 0..) |fx, n, i| {
        if (n == 0 and fx.stores != 0) try ready.append(a, i);
    }
    while (ready.pop()) |i| {
        const v = bodies[i] orelse continue;
        if (effects[i].stores == std.math.maxInt(u64)) continue;
        var b = Builder{};
        if (!b.scan(v, effects, memories)) continue;
        calls[i] = .{ .first = v.ssa.blocks[0].first, .clobbered = b.clobbered, .ranges = try a.dupe(Range, b.ranges[0..b.len]) };
        for (incoming[i].items) |call| {
            pending[call.function] -= 1;
            if (pending[call.function] == 0) try ready.append(a, call.function);
        }
    }
}

// Compare a writer's instruction with one lane in its caller. Substitute
// the destination and count together on every path to the instruction.
// Only a direct store of exactly this width supplies an SSA value.
pub const Overlap = enum { misses, defines, unknown };
pub fn overlap(v: anytype, pc: usize, caller: anytype, call: usize, memory: u32, addr: *const Address, lane: Address.Lane, fuel: *usize) Overlap {
    var b = Builder{ .fuel = fuel.*, .clobbered = ~bit(memory) };
    defer fuel.* = b.fuel;
    b.record(v, pc, bit(memory));
    if (b.clobbered & bit(memory) != 0) return .unknown;
    var result: ?Overlap = null;
    for (b.ranges[0..b.len]) |*r| {
        const actual = r.translate(caller.code, caller.ssa, v.ssa.blocks[0].first, caller.ssa.uses[call].args, caller.changes) orelse return .unknown;
        if (actual.bytes.len != 0) return .unknown;
        const next: Overlap = if (actual.dest.disjoint(actual.bytes.bias, addr, @backingInt(lane)))
            .misses
        else if (lane.defines(v.code[pc].op) and actual.dest.equal(addr))
            .defines
        else
            return .unknown;
        if (result != null and result.? != next) return .unknown;
        result = next;
    }
    return result orelse .misses;
}
