//! Prove origins of pointers read from a private discriminated record
//! spread across globals. A state can survive arbitrary calls, traps,
//! and resumptions. Only indivisible publications establish a variant.
const std = @import("std");
const A = std.mem.Allocator;
const SSA = @import("ssa_ir.zig");
const Layout = @import("proof_layout.zig");
const Context = @import("inference.zig").Context;
const Report = @import("proof_report.zig");
const Ranges = @import("proof_ranges.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;

const Value = struct { f: usize, block: u32, id: u32 };
const Work = std.array_hash_map.Auto(Value, void);
const Variant = struct { tag: u32, ptr: u32, value: u32 };

fn guard(code: []const Inst, s: SSA, g: Graph, edge: Graph.Edge, id: u32) ?Variant {
    const tag = SSA.Tag.incomingTag(null, s, code, g, edge) orelse return null;
    const a = (s.definition(code, tag.id) orelse return null).pc;
    const b = (s.definition(code, id) orelse return null).pc;
    if (g.block_at[a] != edge.from or g.block_at[b] != edge.from) return null;
    if (code[a].op != 35 or code[b].op != 35 or code[a].aux != 0 or code[b].aux != 0 or code[a].arg == code[b].arg) return null;
    // A call or a write between the two reads breaks the snapshot.
    for (code[@min(a, b) + 1 .. @max(a, b)]) |op| if (op.op == 36 or (op.op >= 16 and op.op <= 25)) return null;
    return .{ .tag = code[a].arg, .ptr = code[b].arg, .value = tag.value };
}

fn formal(a: A, s: SSA, g: Graph, pc: usize, fuel: *usize) !?u32 {
    const v = try s.uniqueSource(a, g, .{ .block = g.block_at[pc], .id = s.uses[pc].x }, fuel) orelse return null;
    if (v.block != 0 or v.id < s.phi_start or v.id - s.phi_start >= s.params) return null;
    return v.id - s.phi_start;
}

fn excludes(ctx: Context, code: []const Inst, f: usize, id: u32, value: u32, depth: u8) bool {
    if (id == 0 or depth == 0) return false;
    const interval = Ranges.limits(ctx, f, id);
    if (interval.low <= interval.high and (interval.low > value or interval.high < value)) return true;
    if (id > code.len) return false;
    if (code[id - 1].op == 65) return code[id - 1].arg != value;
    if (code[id - 1].op != 27) return false;
    const use = ctx.effects[f].ssa.?.uses[id - 1];
    return excludes(ctx, code, f, use.x, value, depth - 1) and excludes(ctx, code, f, use.y, value, depth - 1);
}

// The initial tag cannot denote this variant. Every subsequent write
// either leaves the implication intact or publishes both fields from
// actual arguments of a single call. A standalone payload write loses
// the invariant, even if it writes a numerically in-range address.
fn writers(a: A, funcs: anytype, ctx: Context, layout: Layout, v: Variant, work: *Work, fuel: *usize) !bool {
    const start = ctx.initial[v.tag];
    if (start.lo != start.hi or start.lo == v.value or ctx.initial[v.ptr].lo != ctx.initial[v.ptr].hi) return false;
    var found = false;
    for (funcs, ctx.effects, 0..) |func, fx, f| {
        if (func.host) return false;
        const code = func.lowered.?.code.items;
        const s = fx.ssa orelse continue;
        const g = fx.graph.?;
        var i: usize = 0;
        while (i < code.len) : (i += 1) {
            if (code[i].op != 36 or !g.blocks[g.block_at[i]].reachable) continue;
            if (code[i].arg == v.ptr) return false;
            if (code[i].arg != v.tag) continue;
            if (excludes(ctx, code, f, s.uses[i].x, v.value, 8)) continue;
            const tag = try formal(a, s, g, i, fuel) orelse return false;
            // Do not cross any call, branch, trap, or observation of
            // partially published data, even on exceptional paths.
            const end = g.blocks[g.block_at[i]].end;
            i += 1;
            while (i < end) : (i += 1) switch (code[i].op) {
                32...34, 65 => {},
                36 => {
                    if (code[i].arg == v.ptr) break;
                    if (code[i].arg == v.tag) return false;
                },
                else => return false,
            };
            if (i >= end or ctx.old[f].external) return false;
            const ptr = try formal(a, s, g, i, fuel) orelse return false;
            for (layout.callers[f].items) |call| {
                const outer = ctx.effects[call.caller];
                const args = outer.ssa.?.uses[call.pc].args;
                if (tag >= args.len or ptr >= args.len or fuel.* == 0) return false;
                fuel.* -= 1;
                if (excludes(ctx, funcs[call.caller].lowered.?.code.items, call.caller, args[tag], v.value, 8)) continue;
                try work.put(a, .{ .f = call.caller, .block = outer.graph.?.block_at[call.pc], .id = args[ptr] }, {});
                found = true;
            }
        }
    }
    return found;
}

// Trace just copies, joins and direct arguments. No interpretation of
// arithmetic or indices as pointers. Every feasible leaf must carry a
// relocation, including alternatives that never pass through a global.
pub fn prove(a: A, r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, site: *Report.Site, f: usize, pc: usize, id: u32, stable: []const ?u32) !void {
    if (!layout.complete or stable.len != ctx.initial.len or site.live_allocation or site.status == .unproven or site.imported_memory or site.width_max == 0 or id == 0) return;
    var work: Work = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .f = f, .block = ctx.effects[f].graph.?.block_at[pc], .id = id }, {});
    var objects: [64]u32 = undefined;
    var count: usize = 0;
    var low: u32 = std.math.maxInt(u32);
    var high: u32 = 0;
    var fuel: usize = 2048;
    var filtered = false;
    var i: usize = 0;
    while (i < work.count()) : (i += 1) {
        if (fuel == 0) return;
        fuel -= 1;
        const d = work.keys()[i];
        const fx = ctx.effects[d.f];
        const s = fx.ssa orelse return;
        const g = fx.graph.?;
        const code = funcs[d.f].lowered.?.code.items;
        if (d.id >= s.phi_start) {
            if (d.block == 0) {
                const slot = d.id - s.phi_start;
                if (slot >= funcs[d.f].params.len or ctx.old[d.f].external or g.blocks[0].incoming.len != 0) return;
                const calls = layout.callers[d.f].items;
                if (calls.len == 0 or calls.len > fuel) return;
                fuel -= calls.len;
                for (calls) |call| {
                    const outer = ctx.effects[call.caller];
                    const args = outer.ssa.?.uses[call.pc].args;
                    if (slot >= args.len) return;
                    try work.put(a, .{ .f = call.caller, .block = outer.graph.?.block_at[call.pc], .id = args[slot] }, {});
                }
                continue;
            }
            var incoming = false;
            for (g.blocks[d.block].incoming) |k| {
                const edge = g.edges[k];
                if (!g.blocks[edge.from].reachable) continue;
                incoming = true;
                const arg = s.edgeValue(g, edge, d.id) orelse return;
                if (guard(code, s, g, edge, arg)) |v| {
                    if (stable[v.ptr] == null) {
                        if (!try writers(a, funcs, ctx, layout, v, &work, &fuel)) return;
                        filtered = true;
                        continue;
                    }
                }
                try work.put(a, .{ .f = d.f, .block = edge.from, .id = arg }, {});
            }
            if (!incoming) return;
            continue;
        }
        const ins = code[(s.definition(code, d.id) orelse return).pc];
        const index = switch (ins.op) {
            65 => ins.object orelse return,
            35 => if (ins.aux == 0) stable[ins.arg] orelse return else return,
            else => return,
        };
        const obj = r.static_objects[index];
        if (obj.memory != site.memory or (ins.op == 65 and ins.arg != obj.base)) return;
        const end = @as(u64, site.offset) + site.width_max;
        if (end > obj.bytes or (obj.record_bytes != 0 and end > obj.record_bytes)) return;
        if (std.mem.indexOfScalar(u32, objects[0..count], index) != null) continue;
        if (count == objects.len) return;
        low = @min(low, obj.base);
        high = @max(high, obj.base);
        objects[count] = index;
        count += 1;
    }
    if (!filtered or count == 0 or low > site.address_max or high < site.address_min) return;
    try Ranges.publish(r.a, site, Ranges.Set.single(low, high));
    if (site.address_min < low or site.address_max > high) return;
    std.mem.sort(u32, objects[0..count], {}, std.sort.asc(u32));
    if (count == 1) site.static_extent = objects[0] else site.static_alternatives = try r.a.dupe(u32, objects[0..count]);
    site.live_allocation = true;
}
