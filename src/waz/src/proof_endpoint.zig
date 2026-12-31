//! Joint bounds for a variable-width access to a subobject. The address
//! and the count can share an induction variable with opposite signs.
const std = @import("std");
const Address = @import("ssa_address.zig");
const Context = @import("inference.zig").Context;
const View = @import("proof_report.zig").RelativeView;
const Inst = @import("stack_ir.zig").Inst;

const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");

// A displacement can be selected in a different block from the matching
// end. Retain a predicate only while it is the same SSA value, including
// along edges that pass it as a block argument.
pub const Interval = struct {
    block: u32,
    until: usize,
    forms: [2]Address,
    views: [2]?u32 = .{ null, null },
    condition: u32 = 0,
    truth: bool = false,

    pub fn init(code: []const Inst, s: SSA, block: u32, pc: usize, ptr: u32) ?Interval {
        var first = Address{};
        first.addTyped(code, s, ptr, 1) catch return null;
        var last = first;
        last.addTyped(code, s, s.uses[pc].z, 1) catch return null;
        return .{ .block = block, .until = pc, .forms = .{ first, last } };
    }

    pub fn incoming(self: Interval, code: []const Inst, s: SSA, cfg: Graph, edge: Graph.Edge) ?Interval {
        var previous = self;
        previous.block = edge.from;
        previous.until = cfg.blocks[edge.from].end;
        const slot = self.condition -% s.blocks[self.block].first;
        previous.condition = if (slot < s.locals + cfg.blocks[self.block].height)
            s.argument(cfg, edge, slot)
        else
            0;
        for (&previous.forms) |*form| form.* = form.incomingTyped(code, s, cfg, edge) catch return null;
        return previous;
    }

    // Split one selected displacement at a time. Losing a predicate may
    // introduce extra combinations but must not drop a possible arm.
    pub fn split(self: Interval, code: []const Inst, s: SSA, out: *[2]Interval) ?usize {
        for (self.forms, 0..) |form, index| {
            if (self.views[index] != null) continue;
            for (form.terms[0..form.len]) |t| {
                if (t.scale != 1 or t.id == 0 or t.id > code.len) continue;
                const op = code[t.id - 1];
                const selected = op.op == 27;
                if (!selected and (op.op != 65 or op.relative == null)) continue;
                const u = s.uses[t.id - 1];
                if (selected and u.z == 0) return null;
                var count: usize = 0;
                for ([_]bool{ true, false }) |truth| {
                    if (selected and self.condition == u.z and self.truth != truth) continue;
                    var arm = self;
                    const x = &arm.forms[index];
                    x.insert(t.id, std.math.maxInt(u32)) catch return null;
                    if (selected) {
                        arm.condition = u.z;
                        arm.truth = truth;
                        x.addTyped(code, s, if (truth) u.x else u.y, 1) catch return null;
                    } else {
                        arm.views[index] = op.relative;
                        x.bias +%= op.arg;
                    }
                    out[count] = arm;
                    count += 1;
                    if (!selected) break;
                }
                return count;
            }
        }
        return 0;
    }

    // Modulo 2^32 the difference between the endpoints equals the actual
    // unsigned count. Ordered, non-wrapping endpoints in one checked
    // prefix make that count unique. The caller still has to prove both
    // base reads, the reservation and all intervening memory effects.
    pub fn prefix(self: Interval, views: []const View) ?u32 {
        const field = views[self.views[0] orelse return null];
        const tail = views[self.views[1] orelse return null];
        const id = tail.prefix orelse return null;
        const parent = views[id];
        if (field.flexible or !tail.flexible or field.anchor != parent.anchor or
            parent.offset != 0 or @as(u64, field.offset) + field.bytes > parent.bytes) return null;
        const begin = self.forms[0].bias;
        const end = self.forms[1].bias;
        if (begin < field.offset or begin - field.offset > field.bytes or end < begin or end > parent.bytes) return null;
        return id;
    }
};

const modulus = @as(u128, 1) << 32;

// Is there an integer in [lo, hi] whose memory32 residue is in
// (length, cap]? Only the first possible forbidden interval matters.
fn fits(lo: u128, hi: u128, length: u32, cap: u64) bool {
    if (cap >= modulus or lo > hi) return false;
    if (length >= cap) return true;
    const cycle = lo / modulus + @intFromBool(lo % modulus > cap);
    return cycle * modulus + length + 1 > hi;
}

// The caller has traced the pointer to this precise live view, allowing
// its one-past address. Prove that the end also belongs to the view.
// Any result using the memory ceiling needs a physical proof for this
// very instruction before the caller may publish it.
pub fn within(code: []const Inst, ctx: Context, f: usize, pc: usize, ptr: u32, view: View, min_base: u32, pages: u32) bool {
    const s = ctx.effects[f].ssa orelse return false;
    const width = s.uses[pc].z;
    if (width == 0) return false;
    const facts = (ctx.relative orelse return false)[f];
    var end = Address.init(code, s, ptr, 0) catch return false;
    end.add(code, s, width, 1) catch return false;
    end.insert(Address.global_tag | view.anchor, std.math.maxInt(u32)) catch return false;
    end.bias -%= view.offset;
    var lo: u128 = end.bias;
    var hi: u128 = end.bias;
    for (end.terms[0..end.len]) |t| {
        if (t.id >= Address.global_tag) {
            const global = ctx.globals[t.id - Address.global_tag];
            if (global.lo > global.hi) return false;
            lo += @as(u128, t.scale) * global.lo;
            hi += @as(u128, t.scale) * global.hi;
        } else {
            if (t.id == 0 or t.id >= facts.len) return false;
            const v = facts[t.id];
            if (v.low > v.high) return false;
            lo += @as(u128, t.scale) * v.low;
            hi += @as(u128, t.scale) * v.high;
        }
    }
    const limit = @as(u64, pages) << 16;
    const origin = @as(u64, min_base) + view.offset;
    if (limit < origin) return false;
    return fits(lo, hi, view.bytes, limit - origin);
}

test "exclude only residues outside the object and within the physical ceiling" {
    try std.testing.expect(fits(modulus - 8, modulus + 32, 32, 65536));
    try std.testing.expect(!fits(modulus - 8, modulus + 33, 32, 65536));
    try std.testing.expect(!fits(modulus - 8, modulus + 32, 32, modulus - 8));
    try std.testing.expect(!fits(0, 0, 64, modulus));
    try std.testing.expect(!fits(1, 3 * modulus + 1, 16, 4096));
    try std.testing.expect(fits(3 * modulus + 4, 3 * modulus + 16, 16, 4096));
}
