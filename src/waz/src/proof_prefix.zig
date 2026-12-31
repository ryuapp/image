//! A dynamically sized, pinned prefix of a bump arena. Discover the
//! allocation, length publication and floor as one SSA transaction.
//! A zero length grants no bytes, including after a trapping reset.
const std = @import("std");
const effect = @import("proof_effect.zig");
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const A = std.mem.Allocator;
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Prefix = @This();

source: u32,
pin: Report.Pin,
minimum: u32,
window: effect.Window,
clobbers: []const bool,
windows: []const ?effect.Window,

const Publication = struct {
    function: u32,
    reset: usize,
    minimum: u32,
    clear: usize,
    base_store: ?usize,
    publish: usize,
    pin: usize,
    floor: u32,
    cursor: u32,
};

fn constant(code: []const Inst, id: u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const op = code[id - 1];
    if (op.op == 65 or (op.op == 35 and op.aux != 0)) return op.arg;
    return null;
}

fn advance(at: u32, allocator: anytype, code: []const Inst, args: []const u32) ?u32 {
    if (args.len != 1) return null;
    const bytes = constant(code, args[0]) orelse return null;
    const mask = allocator.padding;
    const amount = if (allocator.align_end) bytes else (std.math.add(u32, bytes, mask) catch return null) & ~mask;
    const end = std.math.add(u32, at, amount) catch return null;
    if (end > allocator.bound) return null;
    return if (allocator.align_end) (std.math.add(u32, end, mask) catch return null) & ~mask else end;
}

// Local copies are already folded into SSA IDs. A single basic block
// ensures that no branch can skip a required step or join mid-transaction.
fn transaction(code: []const Inst, s: SSA, effects: anytype, source: Report.Source, window: effect.Window) ?Publication {
    const limit = window.limit;
    const f = source.function_index;
    const pc = source.instruction_index;
    const cfg = effects[f].graph.?;
    const block = cfg.blocks[cfg.block_at[pc]];
    const call = effects[code[pc].arg];
    const cursor = call.global;
    const args = s.uses[pc].args;
    if (call.kind != .allocate or args.len == 0 or cursor == limit) return null;
    const size = args[args.len - 1];
    const base = window.savedBase();
    if (size == 0 or base == cursor) return null;
    var clear: ?usize = null;
    var reset: ?usize = null;
    var position: ?u32 = null;
    var minimum: u32 = 0;
    for (block.start..pc) |i| {
        const op = code[i];
        if (op.op == 16) {
            const earlier = effects[op.arg];
            if (earlier.kind != .allocate or earlier.global != cursor) {
                reset = null;
                position = null;
            } else {
                // Unknown sizes lose exact placement, but even an empty
                // allocation cannot move the cursor backwards. Both forms
                // of aligned advancement are monotonic in the old cursor.
                minimum = advance(minimum, earlier, code, s.uses[i].args) orelse minimum;
                if (position) |at| position = advance(at, earlier, code, s.uses[i].args);
            }
        }
        if (op.op != 36) continue;
        if (op.arg == limit) clear = if (constant(code, s.uses[i].x) == 0) i else null;
        if (op.arg == cursor) {
            position = constant(code, s.uses[i].x);
            minimum = position orelse 0;
            reset = if (position != null) i else null;
        }
    }
    if ((clear orelse return null) >= (reset orelse return null)) return null;
    if (base == null and position != window.origin.fixed) return null;
    var base_store: ?usize = null;
    var pin: ?usize = null;
    var last_advance: usize = pc;
    for (pc + 1..block.end) |i| {
        const op = code[i];
        if (op.op == 16) {
            const next = effects[op.arg];
            if (next.kind != .allocate or next.global != cursor) return null;
            last_advance = i;
        }
        if (op.op != 36) continue;
        if (op.arg == cursor) return null;
        const v = s.uses[i].x;
        if (base == op.arg) {
            if (v != pc + 1) return null;
            base_store = i;
        }
        if (op.arg == limit) {
            if (size != v or (base != null and base_store == null)) return null;
            const saved = pin orelse return null;
            return .{
                .function = f,
                .reset = reset.?,
                .minimum = minimum,
                .clear = clear.?,
                .base_store = base_store,
                .publish = i,
                .pin = saved,
                .floor = code[saved].arg,
                .cursor = cursor,
            };
        }
        if (v <= last_advance + 1 or v > i) continue;
        const def = code[v - 1];
        if (def.op == 35 and def.aux == 0 and def.arg == cursor) pin = i;
    }
    return null;
}

fn closed(funcs: anytype, ctx: anytype, restores: []const ?effect.Restore, pubn: Publication, window: effect.Window) bool {
    const limit = window.limit;
    if (window.savedBase()) |base| {
        if (ctx.initial[base].lo != ctx.initial[base].hi or base == pubn.floor) return false;
    }
    for ([_]u32{ pubn.floor, pubn.cursor, limit }) |slot|
        if (ctx.initial[slot].lo != ctx.initial[slot].hi) return false;
    if (ctx.initial[limit].hi != 0) return false;
    // The only writes to the private arena cursor outside the reset
    // must advance it or return above the very same published floor.
    for (funcs, ctx.effects, restores, 0..) |d, fx, restore, f| {
        if (d.host) return false;
        const body = d.lowered orelse return false;
        for (body.code.items, 0..) |op, pc| {
            if (op.op != 36) continue;
            const owner = f == pubn.function;
            if (window.savedBase() == op.arg and !(owner and pc == pubn.base_store)) return false;
            if (op.arg == limit and !(owner and (pc == pubn.clear or pc == pubn.publish))) return false;
            if (op.arg == pubn.floor and !(owner and pc == pubn.pin)) return false;
            if (op.arg != pubn.cursor or (owner and pc == pubn.reset)) continue;
            if (fx.kind == .allocate and fx.global == pubn.cursor) continue;
            const bound = restore orelse return false;
            if (bound.cursor != pubn.cursor or bound.floor != pubn.floor) return false;
        }
    }
    return true;
}

pub fn infer(a: A, funcs: anytype, ctx: anytype, layout: Layout, sources: []const Report.Source) ![]const Prefix {
    if (!layout.complete) return &.{};
    const windows = try a.alloc(?effect.Window, funcs.len);
    const limits = try a.alloc(?effect.Limit, funcs.len);
    const restores = try a.alloc(?effect.Restore, funcs.len);
    @memset(windows, null);
    @memset(limits, null);
    @memset(restores, null);
    for (funcs, 0..) |d, f| {
        if (d.results.len != 1) continue;
        const code = (d.lowered orelse return &.{}).code.items;
        limits[f] = effect.checkedIdentity(code, d.params.len, ctx.effects);
        windows[f] = ctx.effects[f].window;
    }
    for (funcs, 0..) |d, f| {
        if (d.params.len != 1 or d.results.len != 0) continue;
        restores[f] = effect.restoreBounds((d.lowered orelse return &.{}).code.items, ctx.effects, limits);
    }
    var out: std.ArrayList(Prefix) = .empty;
    next: for (windows) |candidate| {
        const window = candidate orelse continue;
        for (out.items) |known| if (known.window.sameAllocation(window)) continue :next;
        for (sources, 0..) |source, id| {
            if (source.object != null or source.layout_cursor != null) continue;
            const f = source.function_index;
            const code = funcs[f].lowered.?.code.items;
            const s = ctx.effects[f].ssa orelse continue;
            const pubn = transaction(code, s, ctx.effects, source, window) orelse continue;
            const pin = Report.Pin{
                .function = pubn.function,
                .reset = @intCast(pubn.reset),
                .cursor = pubn.cursor,
                .floor = pubn.floor,
                .publish = @intCast(pubn.pin),
                .allocation = source.instruction_index,
            };
            if (!closed(funcs, ctx, restores, pubn, window)) continue;
            // The reverse call closure is exact even when compact effect
            // masks collide. It is not safe to retain a view across reset.
            const clobbers = try a.alloc(bool, funcs.len);
            @memset(clobbers, false);
            var queue: std.ArrayList(usize) = .empty;
            defer queue.deinit(a);
            try queue.append(a, f);
            clobbers[f] = true;
            var pos: usize = 0;
            while (pos < queue.items.len) : (pos += 1) {
                for (layout.callers[queue.items[pos]].items) |inv| {
                    if (clobbers[inv.caller]) continue;
                    clobbers[inv.caller] = true;
                    try queue.append(a, inv.caller);
                }
            }
            try out.append(a, .{ .source = @intCast(id), .minimum = pubn.minimum, .pin = pin, .window = window, .windows = windows, .clobbers = clobbers });
            continue :next;
        }
    }
    return out.items;
}
