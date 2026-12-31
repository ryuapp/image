//! Simultaneous induction over the whole linked module. Every private
//! entry, normal return and global assignment must preserve the proposed
//! low bits. A signature contains numbers only, never an SSA identity.
const std = @import("std");
const proof = @import("proof.zig");
const Dataflow = @import("proof_dataflow.zig");
const inference = @import("inference.zig");

fn weaken(dest: *proof.Value, bits: u5, changed: *bool) void {
    if (dest.alignment <= bits) return;
    dest.alignment = bits;
    changed.* = true;
}

pub fn infer(funcs: anytype, memories: anytype, ctx: inference.Context, globals: []proof.Value) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    for (globals, ctx.initial) |*v, init| v.alignment = init.zeros();
    for (ctx.old, funcs) |summary, d| {
        if (!summary.external) for (summary.args) |*v| {
            v.alignment = 16;
        };
        if (d.lowered != null) for (summary.results) |*slot| {
            slot.value.alignment = 16;
        };
    }
    for (0..32) |_| {
        var changed = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            var report = proof.Report{ .a = a, .collecting = true, .use_prior = false };
            const summary = ctx.old[i];
            var state = try proof.State.init(&report, d.name, d.locals.len, d.params.len);
            @memcpy(state.locals[0..summary.args.len], summary.args);
            state.pages = try a.alloc(u32, memories.len);
            state.ceilings = try a.alloc(u32, memories.len);
            for (memories, state.pages, state.ceilings) |m, *lo, *hi| {
                lo.* = m.lo;
                hi.* = m.hi orelse 65536;
            }
            var frame = ctx;
            frame.at = i;
            const facts = try Dataflow.solve(&state, frame, body.code.items);
            const g = ctx.effects[i].graph.?;
            for (body.code.items, 0..) |ins, pc| {
                if (ins.op != 16 and ins.op != 36) continue;
                if (!g.blocks[g.block_at[pc]].reachable) continue;
                // Only the input version may be used. A subsequent check
                // cannot constrain an argument already passed to a callee.
                if (ins.op == 36) {
                    const bits = if (facts) |s| s.bounds[s.ssa.uses[pc].x].zeros else 0;
                    weaken(&globals[ins.arg], bits, &changed);
                } else {
                    const callee = ctx.old[ins.arg];
                    for (callee.args, 0..) |*arg, k| {
                        const bits = if (facts) |s| s.bounds[s.ssa.uses[pc].args[k]].zeros else 0;
                        weaken(arg, bits, &changed);
                    }
                }
            }
            if (summary.results.len == 0) continue;
            const exits = g.blocks[g.blocks.len - 1].incoming;
            for (exits) |k| {
                const pred = g.edges[k].from;
                if (!g.blocks[pred].reachable) continue;
                for (summary.results, 0..) |*slot, j| {
                    const bits = if (facts) |s| blk: {
                        const id = s.ssa.returnValue(g.edges[k], summary.results.len, j) orelse break :blk 0;
                        break :blk s.bounds[id].zeros;
                    } else 0;
                    weaken(&slot.value, bits, &changed);
                }
            }
        };
        if (!changed) return;
    }
    // No provisional assumption can leak out on budget exhaustion.
    for (globals) |*v| v.alignment = 0;
    for (ctx.old) |summary| {
        for (summary.args) |*v| v.alignment = 0;
        for (summary.results) |*slot| slot.value.alignment = 0;
    }
}
