//! Replay normal completions in program order. Each use sees the
//! restrictions in force at that point. Never narrow an earlier definition
//! or publish a callee parameter until all incoming calls have contributed.
const std = @import("std");
const Flow = @import("proof_dataflow.zig");
const Ranges = @import("proof_ranges.zig");
const Proof = @import("proof.zig");
const Interval = @import("proof_report.zig").AnchorRange;
const max = std.math.maxInt(u32);

const Destination = union(enum) {
    argument: u32,
    result: struct { arity: usize, slot: usize },
};

fn joinedExit(state: Flow, index: usize, dest: Destination) Interval {
    var lo: u32 = max;
    var hi: u32 = 0;
    for (state.graph.blocks[index].incoming) |k| {
        const edge = state.graph.edges[k];
        if (!state.graph.blocks[edge.from].reachable) continue;
        const id = switch (dest) {
            .argument => |slot| state.ssa.argument(state.graph, edge, slot),
            .result => |out| state.ssa.returnValue(edge, out.arity, out.slot) orelse 0,
        };
        const bound = Ranges.atExit(state.code, state.ssa, state.graph, edge, state.after, id);
        lo = @min(lo, bound.low);
        hi = @max(hi, bound.high);
        if (lo == 0 and hi == max) break;
    }
    return .{ .low = lo, .high = hi };
}

fn tighten(dest: *Flow.Relative, value: Interval) bool {
    const lo = @max(dest.low, value.low);
    const hi = @min(dest.high, value.high);
    if (lo > hi or (lo == dest.low and hi == dest.high)) return false;
    dest.low = lo;
    dest.high = hi;
    return true;
}

pub fn refine(a: std.mem.Allocator, r: *Proof.Report, funcs: anytype, memories: anytype, ctx: @import("inference.zig").Context, layout: @import("proof_layout.zig"), live: *const @import("proof_reachability.zig"), dirty: []bool, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype) !void {
    const rows = ctx.relative orelse return;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var numeric = try Proof.State.init(r, "", 0, 0);
    numeric.ceilings = try temp.alloc(u32, memories.len);
    for (memories, numeric.ceilings) |m, *cap| cap.* = m.hi orelse 65536;

    const joined = try temp.alloc([]Interval, funcs.len);
    var largest: usize = 0;
    for (funcs, rows, joined) |func, row, *params| {
        largest = @max(largest, row.len);
        params.* = try temp.alloc(Interval, func.params.len);
        @memset(params.*, .{ .low = max, .high = 0 });
    }
    const scratch = try temp.alloc(Flow.Bounds, largest);
    for (funcs, ctx.effects, rows, 0..) |func, fx, row, f| {
        if (func.host or func.lowered == null) return;
        const s = fx.ssa orelse return;
        const graph = fx.graph orelse return;
        const code = func.lowered.?.code.items;
        const state = Flow{
            .bounds = &.{},
            .after = scratch[0..row.len],
            .code = code,
            .graph = graph,
            .ssa = s,
            .prior = r.use_prior,
        };
        for (row, state.after) |value, *bound| {
            bound.* = if (value.low <= value.high) .{ .lo = value.low, .hi = value.high } else .{};
        }
        var local = ctx;
        local.at = f;
        // Every block owns fresh SSA arguments. No normal-exit fact
        // from a sibling block can constrain an incoming value here.
        var next = starts[f];
        for (graph.blocks, s.blocks, 0..) |block, entry, index| {
            if (!block.reachable or block.start == code.len) continue;
            // Join on fresh block arguments, never on the definition that
            // preceded the check. For a back edge not yet scanned, after
            // still contains the already proven unconditional intervals.
            if (index != 0) for (entry.live) |slot| {
                const id = entry.first + slot;
                const dest = &row[id];
                if (dest.low >= dest.high) continue;
                if (!tighten(dest, joinedExit(state, index, .{ .argument = slot }))) continue;
                state.after[id] = .{ .lo = dest.low, .hi = dest.high };
                dirty[f] = true;
            };
            for (block.start..block.end) |pc| {
                const op = code[pc];
                while (next < starts[f + 1] and pcs[next] < pc) next += 1;
                while (next < starts[f + 1] and pcs[next] == pc) : (next += 1) {
                    if (addresses[next] == max) continue;
                    const id = addresses[next] - frames[f].base;
                    if (id == 0) continue;
                    const site = &r.sites.items[next];
                    if (site.address_min >= site.address_max) continue;
                    const value = Ranges.atUse(code, s, block, state.after, id);
                    if (value.low > site.address_max or value.high < site.address_min) continue;
                    if (site.end_bound) |end| {
                        if (value.low > end) continue;
                        site.end_bound = @min(end, @as(u64, value.high) + site.width_max);
                    }
                    site.address_min = @max(site.address_min, value.low);
                    site.address_max = @min(site.address_max, value.high);
                }
                if (op.op == 36 and op.aux == 0 and s.uses[pc].x != 0) {
                    const value = Ranges.atUse(code, s, block, state.after, s.uses[pc].x);
                    const dest = &row[pc + 1];
                    if (value.low <= dest.global_high and value.high >= dest.global_low) {
                        dest.global_low = @max(dest.global_low, value.low);
                        dest.global_high = @min(dest.global_high, value.high);
                    }
                }
                if (op.op == 16 and live.includes(ctx, f, pc)) {
                    const args = s.uses[pc].args;
                    if (args.len != joined[op.arg].len) return;
                    for (args, joined[op.arg], funcs[op.arg].params) |id, *dest, ty| {
                        if (ty != 0x7f) continue;
                        const value = if (id == 0) Interval{ .low = 0, .high = max } else Ranges.atUse(code, s, block, state.after, id);
                        dest.low = @min(dest.low, value.low);
                        dest.high = @max(dest.high, value.high);
                    }
                }
                state.commit(pc, &numeric, local);
            }
        }

        // Each return slot is bound to its own call projection. Even
        // when an argument is returned unchanged, its postcondition
        // applies only to users of the result, never to earlier code.
        for (func.results, 0..) |ty, slot| {
            if (ty != 0x7f) continue;
            const exit = joinedExit(state, graph.blocks.len - 1, .{ .result = .{ .arity = func.results.len, .slot = slot } });
            for (layout.callers[f].items) |call| {
                const caller = ctx.effects[call.caller].ssa orelse continue;
                const id = if (func.results.len == 1) call.pc + 1 else caller.uses[call.pc].results + slot;
                if (tighten(&rows[call.caller][id], exit)) dirty[call.caller] = true;
            }
        }
    }
    for (joined, rows, ctx.effects, 0..) |params, row, fx, f| {
        if (ctx.old[f].external or fx.graph.?.blocks[0].incoming.len != 0) continue;
        for (params, 0..) |bound, j| {
            if (tighten(&row[fx.ssa.?.phi_start + j], bound)) dirty[f] = true;
        }
    }
}
