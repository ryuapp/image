//! Forward a word from one pass to a later pass in reverse order.
//! The producer can stop early. For every possible final iteration,
//! the consumer must stop no later than the first produced element.
//! No assumption is made about capacities or successful prior accesses.
const iter = @import("ssa_iterations.zig");
const Loop = iter.Loop;
const Address = @import("ssa_address.zig");
const Graph = @import("flow_ir.zig");
const opcode = @import("opcode.zig");
const bit = @import("inference.zig").bit;

// Each visit starts at the header. Only the latch can revisit a block.
fn simple(loop: Loop) bool {
    const h = loop.jump.to;
    const end = loop.jump.from + 1;
    if (end - h > iter.max_blocks) return false;
    for (loop.graph.blocks[h + 1 .. end], h + 1..) |b, i| {
        if (!b.reachable) continue;
        for (b.incoming) |k| {
            const e = loop.graph.edges[k];
            if (loop.graph.blocks[e.from].reachable and (e.from < h or e.from >= i)) return false;
        }
    }
    return true;
}

// Reverse substitution is valid only across the normal exit of the
// previous loop. Reject any side entrance or intervening clobber.
fn preceding(read: Loop, memory: u32, effects: anytype) ?Loop {
    var e = read.entry;
    for (0..iter.max_blocks) |_| {
        if (e.from >= e.to) return null;
        const b = read.graph.blocks[e.from];
        if (e.kind == .no) for (b.outgoing) |jump| {
            if (jump.kind == .yes and jump.to <= jump.from)
                return Loop.at(read.graph, read.ssa, read.code, jump.to);
        };
        for (read.code[b.start..b.end]) |ins| {
            if (ins.op == 16 and effects[ins.arg].stores & bit(memory) != 0) return null;
            if (ins.writesMemory() and ins.arg == memory) return null;
        }
        var prev: ?Graph.Edge = null;
        for (b.incoming) |k| {
            const edge = read.graph.edges[k];
            if (!read.graph.blocks[edge.from].reachable) continue;
            if (prev != null) return null;
            prev = edge;
        }
        e = prev orelse return null;
    }
    return null;
}

// Re-express the first consumer value in terms of the last producer
// iteration. Its value for a producer of length n is first+(n-1)*step.
fn through(write: Loop, read: Loop, value: Address) ?Loop.Motion {
    var fuel: usize = 256;
    const at_exit = iter.project(read.graph, read.ssa, read.code, write.jump.from, read.entry.from, value, &fuel) orelse return null;
    return write.motion(at_exit);
}

fn lanesMiss(dst: Address, width: u32, addr: Address, step: u32, laps: u32) bool {
    var next = addr;
    for (0..laps + 1) |_| {
        if (!dst.disjoint(width, &next, 4)) return false;
        next.bias +%= step;
    }
    return true;
}

pub fn source(v: anytype, pc: usize, addr: Address, effects: anytype, memories: anytype) ?u32 {
    const mem = v.code[pc].arg;
    if (memories[mem].host or !v.cfg.cyclic or !v.cfg.summarize) return null;
    const read = Loop.at(v.cfg, v.ssa, v.code, v.cfg.block_at[pc]) orelse return null;
    if (!simple(read)) return null;
    const write = preceding(read, mem, effects) orelse return null;
    if (!simple(write)) return null;
    const laps = iter.limit(v.cfg, v.ssa, v.code, write.jump) orelse return null;
    const cursor = read.headerMotion(addr) orelse return null;
    const last = through(write, read, cursor.first) orelse return null;
    if (cursor.step == 0 or cursor.step +% last.step != 0) return null;

    // At the kth reverse step after k producer backedges, the read
    // cursor has reached element zero. Prove the guard false for each
    // k, not just for the largest trip count. This works modulo 2^32.
    const gate = iter.guard(read) orelse return null;
    const x = through(write, read, gate.lhs.first) orelse return null;
    const y = through(write, read, gate.rhs.first) orelse return null;
    var a = x.first;
    var b = y.first;
    for (0..laps + 1) |_| {
        if (!iter.fails(gate.op, a, b)) return null;
        a.bias +%= x.step +% gate.lhs.step;
        b.bias +%= y.step +% gate.rhs.step;
    }
    // A partial overlap with another producer element also invalidates
    // forwarding, even if there is only one static store instruction.
    var next = last.first;
    next.bias +%= last.step;
    if (laps != 0 and !lanesMiss(last.first, 4, next, last.step, laps - 1)) return null;

    var result: ?u32 = null;
    var fuel: usize = 512;
    for ([_]Loop{ write, read }, 0..) |loop, pass| {
        for (v.cfg.blocks[loop.jump.to .. loop.jump.from + 1], loop.jump.to..) |block, i| {
            if (!block.reachable) continue;
            for (block.start..block.end) |j| {
                if (fuel == 0) return null;
                fuel -= 1;
                const ins = v.code[j];
                if (ins.op == 16 and effects[ins.arg].stores & bit(mem) != 0) return null;
                if (!ins.writesMemory() or ins.arg != mem) continue;
                const shift = opcode.memoryAlignment(ins.op) orelse return null;
                const use = v.ssa.uses[j];
                const dest = Address.init(v.code, v.ssa, use.x, ins.aux) catch return null;
                if (pass == 0) {
                    // A single header store dominates every completed lap.
                    if (result != null or ins.op != 54 or use.y == 0 or i != loop.jump.to) return null;
                    const written = loop.headerMotion(dest) orelse return null;
                    if (!written.first.equal(&last.first) or written.step != last.step) return null;
                    result = @intCast(j);
                } else {
                    // A write on read lap j must miss all reads j..k.
                    const root = iter.project(v.cfg, v.ssa, v.code, read.jump.to, @intCast(i), dest, &fuel) orelse return null;
                    const lane = read.headerMotion(root) orelse return null;
                    if (lane.step != cursor.step or !lanesMiss(root, @as(u32, 1) << shift, addr, cursor.step, laps)) return null;
                }
            }
        }
    }
    return result;
}
