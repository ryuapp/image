//! Persistent slices in two private words. Both ends of the invariant
//! are mathematical byte addresses: base <= pointer <= pointer+left <= end.
//! A call may suspend at any instruction that can trap or transfer control.
//! A pair of assignments is atomic only across an uninterrupted sequence
//! of non-trapping scalar instructions, with no intervening memory access.
const std = @import("std");
const ir = @import("inference.zig");
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Report = @import("proof_report.zig");
const minimum = @import("proof_minimum.zig");

const Block = struct {
    code: []const Inst,
    s: SSA,
    start: usize,
    end: usize,
    ctx: ir.Context,

    // Reading the right cell is insufficient. It must still contain
    // this definition when we observe the transfer or update.
    fn current(b: Block, id: u32, pc: usize) ?u32 {
        if (id <= b.start or id > pc) return null;
        const read = b.code[id - 1];
        if (read.op != 35 or read.aux != 0) return null;
        const mask = ir.globalBit(read.arg);
        for (b.code[id..pc]) |op| {
            if (op.op == 36 and b.ctx.aliases[op.arg] & mask != 0) return null;
            if (op.op == 16 and b.ctx.effects[op.arg].changes & mask != 0) return null;
        }
        return read.arg;
    }

    fn limited(b: Block, funcs: anytype, id: u32, pc: usize, slot: u32) bool {
        if (b.current(id, pc) == slot) return true;
        const operands = minimum.operands(funcs, b.ctx, b.code, b.s, id) orelse return false;
        for (operands) |part| if (b.current(part, pc) == slot) return true;
        return false;
    }
};

const Pair = struct {
    pointer: u32,
    left: u32,
    object: u32,

    // Advance by d and consume exactly d from the same snapshot.
    // No trapping operation, branch, call or unrelated write can
    // leave a half-updated pair observable, even on later entry.
    fn transfer(p: Pair, funcs: anytype, b: Block, pc: usize) ?usize {
        const next = b.s.uses[pc].x;
        if (next <= b.start or next > pc or b.code[next - 1].op != 106) return null;
        const add = b.s.uses[next - 1];
        const delta = if (b.current(add.x, pc) == p.pointer) add.y else if (b.current(add.y, pc) == p.pointer) add.x else return null;
        if (!b.limited(funcs, delta, pc, p.left)) return null;
        for (pc + 1..b.end) |k| switch (b.code[k].op) {
            1, 32...35, 65, 107 => {},
            36 => {
                if (b.code[k].arg != p.left) return null;
                const value = b.s.uses[k].x;
                if (value <= b.start or value > k or b.code[value - 1].op != 107) return null;
                const sub = b.s.uses[value - 1];
                if (sub.y != delta or b.current(sub.x, k) != p.left) return null;
                return k;
            },
            else => return null,
        };
        return null;
    }

    fn closed(p: Pair, funcs: anytype, ctx: ir.Context, obj: Report.StaticObject) bool {
        if (p.pointer == p.left or obj.record_bytes != 0 or
            obj.bytes > std.math.maxInt(u32) - obj.base) return false;
        const initial = ctx.initial[p.pointer];
        const count = ctx.initial[p.left];
        if (initial.lo != obj.base or initial.hi != obj.base or count.hi > obj.bytes or count.lo > count.hi) return false;
        const rows = ctx.relative orelse return false;
        for (funcs, ctx.effects, 0..) |d, fx, f| {
            if (fx.changes & (ir.globalBit(p.pointer) | ir.globalBit(p.left)) == 0) continue;
            const code = (d.lowered orelse return false).code.items;
            const cfg = fx.graph orelse return false;
            const s = fx.ssa orelse return false;
            for (cfg.blocks) |block| {
                if (!block.reachable) continue;
                const b = Block{ .code = code, .s = s, .start = block.start, .end = block.end, .ctx = ctx };
                var at_base = false;
                var pc: usize = block.start;
                while (pc < block.end) : (pc += 1) {
                    const op = code[pc];
                    if (op.op == 16 and ctx.effects[op.arg].changes & ir.globalBit(p.pointer) != 0) at_base = false;
                    if (op.op != 36) continue;
                    const id = s.uses[pc].x;
                    if (op.arg == p.pointer) {
                        if (id > block.start and id <= pc and code[id - 1].op == 65 and code[id - 1].object == p.object and code[id - 1].arg == obj.base) {
                            // Resetting to the start can only enlarge room.
                            at_base = true;
                            continue;
                        }
                        pc = p.transfer(funcs, b, pc) orelse return false;
                        at_base = false;
                    } else if (op.arg == p.left) {
                        if (id == 0 or pc + 1 >= rows[f].len) return false;
                        const high = rows[f][pc + 1].global_high;
                        if (high > obj.bytes or (!at_base and high != 0)) return false;
                    }
                }
            }
        }
        return true;
    }
};

pub fn prove(r: *Report.Report, funcs: anytype, ctx: ir.Context, site: *Report.Site, f: usize, pc: usize, id: u32) void {
    if (site.live_allocation or site.imported_memory or site.offset != 0) return;
    const code = funcs[f].lowered.?.code.items;
    if (!@import("proof_invocations.zig").isTransfer(code[pc].op)) return;
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return;
    const block = cfg.blocks[cfg.block_at[pc]];
    const s = fx.ssa orelse return;
    const b = Block{ .code = code, .s = s, .start = block.start, .end = block.end, .ctx = ctx };
    const ptr = b.current(id, pc) orelse return;
    if (ptr >= r.initial_objects.len) return;
    const object = r.initial_objects[ptr] orelse return;
    const obj = r.static_objects[object];
    if (obj.memory != site.memory) return;
    if (site.status == .unproven and @as(u64, obj.base) + obj.bytes > @as(u64, site.initial_pages) * @import("proof_ir.zig").page_bytes) return;
    const width = s.uses[pc].z;
    const parts = minimum.operands(funcs, ctx, code, s, width) orelse [2]u32{ width, 0 };
    for (parts) |part| {
        const left = b.current(part, pc) orelse continue;
        const pair = Pair{ .pointer = ptr, .left = left, .object = object };
        if (!pair.closed(funcs, ctx, obj)) continue;
        const lower = @max(site.address_min, obj.base);
        const upper = @min(site.endMax(), @as(u64, obj.base) + obj.bytes);
        if (lower > upper or lower > site.address_max) continue;
        site.address_min = lower;
        site.address_max = @min(site.address_max, obj.base + obj.bytes);
        site.end_bound = upper;
        if (site.status == .unproven) site.status = .interval;
        site.static_extent = object;
        site.live_allocation = true;
        return;
    }
}
