//! Track explicit copies of a private cursor snapshot. The caller has
//! already proved freshness on every incoming edge. That proof excludes
//! a second visit to the same restore with the old snapshot. Here we
//! rule out a different consumer, including one reached via a helper.
const std = @import("std");
const A = std.mem.Allocator;

pub const Witness = struct {
    read_instructions: []const u32,
    private_slots: []const u32,
};

const Flow = struct {
    a: A,
    private: std.array_hash_map.Auto(u32, void) = .empty,
    fuel: usize = 1 << 20,

    const Outcome = enum { confined, returned, unknown };

    // One activation at a time. A callee's possible return is propagated
    // only to this call site. A missing body or an unfinished fixed point
    // cannot justify discarding a possible use.
    fn visit(self: *Flow, funcs: anytype, effects: anytype, initial: anytype, cursors: []const u64, f: usize, seeds: []const u32, consumer: ?usize, depth: usize) std.mem.Allocator.Error!Outcome {
        if (depth > 24) return .unknown;
        const d = funcs[f];
        const code = (d.lowered orelse return .unknown).code.items;
        const cfg = effects[f].graph orelse return .unknown;
        const s = effects[f].ssa orelse return .unknown;
        const marked = try self.a.alloc(bool, s.size);
        defer self.a.free(marked);
        @memset(marked, false);
        for (seeds) |id| {
            if (id == 0 or id >= s.size) return .unknown;
            marked[id] = true;
        }
        var returns = false;
        var used = false;
        while (true) {
            if (s.size > self.fuel) return .unknown;
            self.fuel -= s.size;
            var changed = false;
            for (cfg.blocks) |block| {
                if (!block.reachable or block.start == code.len) continue;
                for (block.start..block.end) |pc| {
                    const op = code[pc];
                    const use = s.uses[pc];
                    if (op.op == 16) {
                        for (use.args, 0..) |id, i| {
                            if (!marked[id]) continue;
                            if (pc == consumer) {
                                if (use.args.len != 1 or op.give != 0) return .unknown;
                                used = true;
                                continue;
                            }
                            const callee = effects[op.arg].ssa orelse return .unknown;
                            if (i >= funcs[op.arg].params.len or i >= callee.locals) return .unknown;
                            const arg = callee.blocks[0].first + @as(u32, @intCast(i));
                            switch (try self.visit(funcs, effects, initial, cursors, op.arg, &.{arg}, null, depth + 1)) {
                                .unknown => return .unknown,
                                .confined => {},
                                .returned => {
                                    const first = if (op.give == 1) pc + 1 else use.results;
                                    if (first == 0 or op.give == 0) return .unknown;
                                    for (marked[first..][0..op.give]) |*v| v.* = true;
                                },
                            }
                        }
                        continue;
                    }
                    if (op.take > 3) return .unknown;
                    if (!marked[use.x] and !marked[use.y] and !marked[use.z]) continue;
                    switch (op.op) {
                        // SSA has already renamed local copies. A branch,
                        // comparison, drop or load address does not forward
                        // the cursor value into its result.
                        26, 32...34, 40...53, 69...102 => {},
                        36 => {
                            const j = op.arg;
                            if (cursors[j] != 0 or initial[j].lo != initial[j].hi) return .unknown;
                            try self.private.put(self.a, j, {});
                        },
                        27, 103...196 => {
                            if (op.give != 1) return .unknown;
                            marked[pc + 1] = true;
                        },
                        // In particular a memory store loses the identity
                        // of the recipient. Never treat it as a final use.
                        else => return .unknown,
                    }
                }
                for (block.outgoing) |edge| {
                    const dest = cfg.blocks[edge.to];
                    if (dest.start == code.len) {
                        for (0..d.results.len) |i| {
                            const result = s.returnValue(edge, d.results.len, i) orelse return .unknown;
                            if (result == 0) return .unknown;
                            if (marked[result]) returns = true;
                        }
                        continue;
                    }
                    for (0..s.locals + dest.height) |k| {
                        const arg = s.argument(cfg, edge, @intCast(k));
                        if (!marked[arg]) continue;
                        const slot = s.blocks[edge.to].first + k;
                        if (!marked[slot]) {
                            marked[slot] = true;
                            changed = true;
                        }
                    }
                }
            }
            if (!changed) break;
        }
        if (consumer != null and !used) return .unknown;
        return if (returns) .returned else .confined;
    }
};

pub fn prove(a: A, out: A, funcs: anytype, effects: anytype, initial: anytype, cursors: []const u64, f: usize, pc: usize, reads: []const u32) !?Witness {
    if (reads.len == 0) return null;
    const seeds = try a.alloc(u32, reads.len);
    defer a.free(seeds);
    for (seeds, reads) |*id, pos| id.* = pos + 1;
    var flow = Flow{ .a = a };
    defer flow.private.deinit(a);
    if (try flow.visit(funcs, effects, initial, cursors, f, seeds, pc, 0) != .confined) return null;
    // A private spill can outlive this invocation. Reconsider every read
    // in every function, even on disjoint branches. A value reloaded
    // from a spill is never granted the original consumer exception.
    var i: usize = 0;
    while (i < flow.private.count()) : (i += 1) {
        const slot = flow.private.keys()[i];
        for (funcs, 0..) |d, j| {
            const body = d.lowered orelse return null;
            if (body.code.items.len > flow.fuel) return null;
            flow.fuel -= body.code.items.len;
            for (body.code.items, 0..) |op, pos| {
                if (op.op != 35 or op.aux != 0 or op.arg != slot) continue;
                if (try flow.visit(funcs, effects, initial, cursors, j, &.{@intCast(pos + 1)}, null, 0) != .confined) return null;
            }
        }
    }
    return .{
        .read_instructions = try out.dupe(u32, reads),
        .private_slots = try out.dupe(u32, flow.private.keys()),
    };
}
