//! A checked range may publish its start and an exclusive end separately.
//! Treat them as one value only if every write is part of one uninterrupted
//! publication. Before the first publication the pair is empty.
const std = @import("std");
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Flow = @import("inference.zig");
const Inst = @import("stack_ir.zig").Inst;
const Cursor = @import("proof_slice_cursor.zig");
const A = std.mem.Allocator;
const Pair = @This();

base: u32,
end: u32,
minimum: u32,
maximum: u32,

pub const Witness = struct {
    reservation: usize,
    base_global: u32,
    end_global: u32,
    pointer_parameter: u32,
    end_parameter: u32,
    cursor: Cursor.Witness,
};

fn pair(funcs: anytype, ctx: Flow.Context, r: *const Report.Report, res: Report.Reservation) ?Pair {
    const pre = res.prefix orelse return null;
    const f = res.function_index;
    const pc = res.instruction_index;
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return null;
    const s = fx.ssa orelse return null;
    const code = funcs[f].lowered.?.code.items;
    const bounds = (ctx.relative orelse return null)[f];
    const action = ctx.effects[code[pc].arg];
    if (action.kind != .range or action.changes != 0 or action.rewinds != 0) return null;
    const call = s.uses[pc];
    if (call.y == 0 or call.x != pre.boundaries[pre.boundaries.len - 1]) return null;
    const minimum: u64 = r.static_objects[pre.object].base + @as(u64, pre.min_bytes) * (pre.boundaries.len - 1);
    if (minimum > action.bound) return null;
    var base: ?u32 = null;
    var end: ?u32 = null;
    for (pc + 1..cfg.blocks[cfg.block_at[pc]].end) |i| {
        const op = code[i];
        // Do not cross a call, branch or potentially trapping operation.
        switch (op.op) {
            32, 33, 34, 65, 106 => continue,
            36 => {},
            else => break,
        }
        const id = s.uses[i].x;
        if (id == call.x) {
            base = op.arg;
        } else if (id > pc + 1 and id <= i and code[id - 1].op == 106) {
            const add = s.uses[id - 1];
            const length = if (add.x == call.x) add.y else if (add.y == call.x) add.x else continue;
            if (length == 0) continue;
            if (length != call.y) {
                // A checked request may include trailing storage. Its
                // addition must not wrap before the check takes place.
                if (call.y > pc or code[call.y - 1].op != 106) continue;
                const req = s.uses[call.y - 1];
                if (req.x == 0 or req.y == 0 or (req.x != length and req.y != length)) continue;
                if (req.x >= bounds.len or req.y >= bounds.len) continue;
                const x = bounds[req.x];
                const y = bounds[req.y];
                if (x.low > x.high or y.low > y.high or x.high > std.math.maxInt(u32) - y.high) continue;
            }
            end = op.arg;
        }
        if (base != null and end != null) break;
    }
    const b = base orelse return null;
    const e = end orelse return null;
    if (b == e or ctx.initial[b].hi != 0 or ctx.initial[e].hi != 0) return null;
    var writes: usize = 0;
    for (funcs) |d| {
        const body = d.lowered orelse return null;
        for (body.code.items) |op| if (op.op == 36 and (op.arg == b or op.arg == e)) {
            writes += 1;
        };
    }
    if (writes != 2) return null;
    return .{ .base = b, .end = e, .minimum = @intCast(minimum), .maximum = action.bound };
}

fn read(code: []const Inst, start: usize, pc: usize, id: u32, slot: u32) bool {
    if (id <= start or id > pc) return false;
    const op = code[id - 1];
    return op.op == 35 and op.aux == 0 and op.arg == slot;
}

fn binds(p: Pair, funcs: anytype, ctx: Flow.Context, layout: Layout, f: usize, ptr: usize, end: usize, invalid: []const bool) bool {
    if (layout.callers[f].items.len == 0 or invalid[f]) return false;
    for (layout.callers[f].items) |call| {
        if (invalid[call.caller]) return false;
        const fx = ctx.effects[call.caller];
        const code = funcs[call.caller].lowered.?.code.items;
        const cfg = fx.graph orelse return false;
        const s = fx.ssa orelse return false;
        const args = s.uses[call.pc].args;
        const start = cfg.blocks[cfg.block_at[call.pc]].start;
        if (ptr >= args.len or end >= args.len or !read(code, start, call.pc, args[end], p.end)) return false;
        const id = args[ptr];
        if (read(code, start, call.pc, id, p.base)) continue;
        if (id <= start or id > call.pc or code[id - 1].op != 27) return false;
        const select = s.uses[id - 1];
        const other = if (read(code, start, call.pc, select.x, p.base)) select.y else if (read(code, start, call.pc, select.y, p.base)) select.x else return false;
        if (other <= start or other > call.pc or code[other - 1].op != 65 or code[other - 1].arg != 0) return false;
    }
    return true;
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: Flow.Context, layout: Layout, starts: []const usize, pcs: []const usize, replaces: []const u64, index: usize) !void {
    const res = r.reservation_sources[index];
    const p = pair(funcs, ctx, r, res) orelse return;
    const mask = Flow.globalBit(p.base) | Flow.globalBit(p.end);
    const invalid = try a.alloc(bool, funcs.len);
    defer a.free(invalid);
    for (ctx.effects, replaces, invalid) |fx, replace, *bad| {
        bad.* = fx.changes & mask != 0 or (fx.rewinds | replace) & Flow.bit(res.memory) != 0;
    }
    for (funcs, 0..) |d, f| {
        if (invalid[f] or d.params.len < 2 or ctx.old[f].external) continue;
        const sites = r.sites.items[starts[f]..starts[f + 1]];
        for (sites) |site| {
            if (!site.live_allocation and site.memory == res.memory and !site.imported_memory) break;
        } else continue;
        const code = d.lowered.?.code.items;
        for (0..d.params.len) |ptr| {
            for (0..d.params.len) |end| {
                if (end == ptr or !p.binds(funcs, ctx, layout, f, ptr, end, invalid)) continue;
                for (sites, starts[f]..) |*site, i| {
                    if (site.memory != res.memory or site.imported_memory or site.live_allocation or site.control_excluded) continue;
                    const cursor = try Cursor.publishedRange(a, r.a, code, ctx, f, pcs[i], @intCast(ptr), @intCast(end), p.minimum, site.*) orelse continue;
                    site.published_tail = .{ .reservation = index, .base_global = p.base, .end_global = p.end, .pointer_parameter = @intCast(ptr), .end_parameter = @intCast(end), .cursor = cursor };
                    site.live_allocation = true;
                    if (site.status == .unproven) site.status = .dominated;
                    const end_limit = @min(site.endMax(), p.maximum);
                    if (end_limit >= site.offset) {
                        site.end_bound = end_limit - site.offset;
                        if (@import("opcode.zig").memoryAlignment(code[pcs[i]].op) != null and
                            @as(u64, site.address_min) + site.width_max <= site.end_bound.?)
                        {
                            site.address_max = @min(site.address_max, @as(u32, @intCast(site.end_bound.? - site.width_max)));
                        }
                    }
                }
            }
        }
    }
}
