//! Match a bounded record walk to a dynamically allocated suffix.
//! Keep the pointer separate from its required byte count across calls.
//! A modular equality alone cannot establish an unsigned capacity.
const std = @import("std");
const Address = @import("ssa_address.zig");
const Inference = @import("inference.zig");
const Layout = @import("proof_layout.zig");
const Cursor = @import("proof_cursor.zig");
const Product = @import("proof_product.zig");
const Dynamic = @import("proof_dynamic.zig");
const Source = @import("proof_report.zig").Source;

// When a guard concerns the unused suffix of an allocation, carry
// only unchanged argument identities through intermediate calls.
// Missing bindings lose precision and never supply a bound.
const Bindings = struct {
    const missing = std.math.maxInt(u32);
    slots: [16]u32 = @splat(missing),

    fn init(count: usize) Bindings {
        var out = Bindings{};
        for (0..@min(out.slots.len, count)) |i| out.slots[i] = @intCast(i);
        return out;
    }

    fn forward(self: Bindings, s: @import("ssa_ir.zig"), args: []const u32) Bindings {
        var next = Bindings{};
        for (self.slots, 0..) |slot, i| {
            if (slot >= args.len) continue;
            const parameter = s.parameter(args[slot]) orelse continue;
            next.slots[i] = parameter - s.phi_start;
        }
        return next;
    }
};

const Demand = struct {
    tracked: Bindings,
    f: usize,
    slot: u32,
    bytes: Address,
    high: u32,
};

fn add(x: *Address, other: Address, scale: u32) bool {
    x.bias +%= scale *% other.bias;
    for (other.terms[0..other.len]) |t| x.insert(t.id, t.scale *% scale) catch return false;
    return true;
}

// At a call the actual base may include a prefix scaled by another
// argument. A comparison in the consumer can narrow that argument,
// but only on this edge and only for the very same SSA value.
fn prefixHigh(a: std.mem.Allocator, funcs: anytype, ctx: Inference.Context, n: Cursor.Need, f: usize, prefix: Address, actuals: []const u32, use: Dynamic.Use, ceiling: u32) !?u32 {
    const s = ctx.effects[f].ssa.?;
    var high = prefix.bias;
    if (high > ceiling) return null;
    for (prefix.terms[0..prefix.len]) |t| {
        var atom = Address{};
        atom.insert(t.id, 1) catch return null;
        var bound = Dynamic.upperBound(ctx, f, atom, use) orelse return null;
        const limit = (ceiling - high) / t.scale;
        if (bound > limit and t.id < Address.global_tag) {
            const param = s.parameter(t.id);
            for (actuals, 0..) |id, slot| {
                if (id != t.id and (param == null or s.parameter(id) != param)) continue;
                bound = try Product.parameterHigh(a, funcs, ctx, n, slot, limit) orelse continue;
                break;
            }
        }
        if (bound > limit) return null;
        high += bound * t.scale;
    }
    return high;
}

fn covers(a: std.mem.Allocator, funcs: anytype, ctx: Inference.Context, layout: Layout, source: Source, initial: Demand, origin: Cursor.Need) !bool {
    const mask = Inference.bit(source.memory);
    var work: std.array_hash_map.Auto(Demand, void) = .empty;
    defer work.deinit(a);
    try work.put(a, initial, {});
    var index: usize = 0;
    var fuel: usize = 2048;
    var seen = false;
    while (index < work.count()) : (index += 1) {
        const d = work.keys()[index];
        const body = ctx.effects[d.f];
        if (ctx.old[d.f].external or body.rewinds & mask != 0 or body.graph.?.blocks[0].incoming.len != 0) return false;
        const calls = layout.callers[d.f].items;
        if (calls.len == 0 or fuel < calls.len) return false;
        fuel -= calls.len;
        for (calls) |c| {
            const f = c.caller;
            const fx = ctx.effects[f];
            const cfg = fx.graph.?;
            const s = fx.ssa.?;
            const code = funcs[f].lowered.?.code.items;
            const args = s.uses[c.pc].args;
            if (d.slot >= args.len or args[d.slot] == 0) return false;
            const block = cfg.block_at[c.pc];
            const first = cfg.blocks[block].start;
            const use = Dynamic.Use{ .code = code, .start = first, .pc = c.pc };
            var bytes = d.bytes.translate(code, s, body.ssa.?.phi_start, args, body.changes) catch return false;
            const tracked = d.tracked.forward(s, args);
            var prefix = Address.init(code, s, args[d.slot], 0) catch return false;
            // A computed pointer carried through a loop can be a phi
            // with a single expression at entry. Translate the whole
            // call tuple together before comparing entry parameters.
            var entry = false;
            if (args[d.slot] >= s.phi_start and s.parameter(args[d.slot]) == null) {
                prefix = Layout.entrySize(funcs, ctx.effects, f, block, prefix, &fuel) orelse return false;
                bytes = Layout.entrySize(funcs, ctx.effects, f, block, bytes, &fuel) orelse return false;
                entry = true;
            }
            var root: ?u32 = null;
            for (prefix.terms[0..prefix.len]) |t| {
                if (t.scale != 1 or t.id >= Address.global_tag) continue;
                const producer = t.id > first and t.id <= c.pc and code[t.id - 1].op == 16 and ctx.effects[code[t.id - 1].arg].kind == .allocate;
                if (!producer and s.parameter(t.id) == null) continue;
                if (root != null) return false;
                root = t.id;
            }
            const base = root orelse return false;
            prefix.insert(base, std.math.maxInt(u32)) catch return false;
            const offset = if (index == 0)
                try prefixHigh(a, funcs, ctx, origin, f, prefix, args, use, std.math.maxInt(u32) - d.high) orelse return false
            else
                Dynamic.upperBound(ctx, f, prefix, use) orelse return false;
            const high = std.math.add(u32, d.high, offset) catch return false;
            if (!add(&bytes, prefix, 1)) return false;
            if (s.parameter(base)) |parameter| {
                const form = if (entry) bytes else Layout.entrySize(funcs, ctx.effects, f, block, bytes, &fuel) orelse return false;
                for (form.terms[0..form.len]) |t| if (t.id -% s.phi_start >= s.params) return false;
                try work.put(a, .{ .tracked = tracked, .f = f, .slot = parameter - s.phi_start, .bytes = form, .high = high }, {});
                continue;
            }

            // Only the allocating activation can discharge a demand.
            // From its return through the actual call no reset is allowed.
            if (source.function_index != f or source.instruction_index != base - 1) return false;
            const op = code[base - 1];
            const alloc = ctx.effects[op.arg];
            if (op.give != 1 or alloc.mem != source.memory or ctx.initial[alloc.global].lo != ctx.initial[alloc.global].hi) return false;
            for (code[base..c.pc]) |step| switch (step.op) {
                36 => if (ctx.cursors[step.arg] & mask != 0) return false,
                16 => if (ctx.effects[step.arg].rewinds & mask != 0) return false,
                else => {},
            };
            const inputs = s.uses[base - 1].args;
            if (inputs.len == 0) return false;
            var gap = Address.init(code, s, inputs[inputs.len - 1], 0) catch return false;
            if (!add(&gap, bytes, std.math.maxInt(u32))) return false;
            if (!Dynamic.boundedSpare(ctx, f, gap, high, use)) {
                const normalized = Layout.entrySize(funcs, ctx.effects, f, block, gap, &fuel) orelse return false;
                if (!Dynamic.fitsSpare(ctx, f, normalized, high)) {
                    var bindings: [16]u32 = @splat(0);
                    for (tracked.slots, 0..) |slot, i| {
                        if (slot != Bindings.missing) bindings[i] = s.phi_start + slot;
                    }
                    _ = try prefixHigh(a, funcs, ctx, origin, f, normalized, &bindings, use, std.math.maxInt(u32) - high) orelse return false;
                }
            }
            seen = true;
        }
    }
    return seen;
}

pub fn prove(a: std.mem.Allocator, funcs: anytype, ctx: Inference.Context, layout: Layout, n: Cursor.Need, source: Source) !bool {
    if (source.object != null or source.relative_view != null or source.layout_cursor != null or n.until == null) return false;
    const d = n.resolved() orelse return false;
    var walks: std.ArrayList(Product.Indexed) = .empty;
    defer walks.deinit(a);
    if (d.id >= ctx.effects[d.f].ssa.?.phi_start) {
        try @import("proof_guarded_window.zig").collect(a, funcs, ctx, d, &walks);
    } else try Product.padded(a, funcs, ctx, d, &walks);
    const tracked = Bindings.init(ctx.effects[d.f].ssa.?.params);
    for (walks.items) |w| {
        var bytes = Address{ .bias = w.excess };
        bytes.insert(ctx.effects[d.f].ssa.?.phi_start + w.count, w.stride) catch continue;
        const high = std.math.add(u32, w.upper, w.excess) catch continue;
        if (try covers(a, funcs, ctx, layout, source, .{ .tracked = tracked, .f = d.f, .slot = w.base, .bytes = bytes, .high = high }, d)) return true;
    }
    return false;
}
