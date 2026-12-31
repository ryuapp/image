//! Return dependencies for the lifetime of a typed address. Each result
//! position has its own set of formal parameters. A nested call links only
//! the actual arguments at that call site, including inside recursion.
const std = @import("std");
const A = std.mem.Allocator;
const Flow = @This();
const opcode = @import("opcode.zig");
const Inst = @import("stack_ir.zig").Inst;

// Operand IDs whose contents may be published by this instruction.
// Direct calls and CFG return tuples require their own summaries.
pub fn sinks(ins: Inst, u: @import("ssa_ir.zig").Use) ?[3]u32 {
    const none = [3]u32{ 0, 0, 0 };
    if (inputs(ins) != 0) return none;
    return switch (ins.op) {
        0...5, 11...16, 26, 32...34 => none,
        // Size, bulk lengths and source offsets are consumed.
        64, opcode.misc + 8, opcode.misc + 10 => none,
        opcode.misc + 11 => .{ 0, u.y, 0 },
        // Loads and stores consume their address. Store data can escape.
        else => if (ins.take > 3) null else .{ if (opcode.memoryAlignment(ins.op) == null) u.x else 0, u.y, u.z },
    };
}

// Operand count for pure scalar data flow. A branch consumes its
// condition, and select forwards only its two value operands. If a
// predicate is also saved or returned, trace its inputs just like
// other arithmetic. The escape and return analyses must agree here.
pub fn inputs(ins: Inst) u2 {
    return switch (ins.op) {
        27 => 2, // select consumes its condition
        // A scalar conversion may change the representation of an
        // address, but only a subsequent use can publish it. Preserve
        // every input even for narrowing and lossy conversions.
        69...196, opcode.misc...opcode.misc + 7 => if (ins.give == 1 and (ins.take == 1 or ins.take == 2)) @intCast(ins.take) else 0,
        else => 0,
    };
}

const Result = struct {
    parameters: std.ArrayList(u32) = .empty,
    users: std.ArrayList(User) = .empty,
};

const User = struct {
    function: u32,
    result: u32,
    block: u32,
    arguments: []const u32,

    fn forward(user: User, queue: *Queue, parameter: u32) !bool {
        if (parameter >= user.arguments.len) return false;
        return queue.add(.{ .function = user.function, .result = user.result, .block = user.block, .id = user.arguments[parameter] });
    }
};

const Demand = struct { function: u32, result: u32, block: u32, id: u32 };
const Queue = struct {
    a: A,
    entries: std.array_hash_map.Auto(Demand, void) = .empty,
    fuel: usize = 2_000_000,

    fn add(q: *Queue, d: Demand) !bool {
        if (d.id == 0 or q.fuel == 0) return false;
        q.fuel -= 1;
        try q.entries.put(q.a, d, {});
        return true;
    }
};

pub const Value = struct { function: u32, id: u32 };
pub const Returned = std.AutoHashMapUnmanaged(Value, std.ArrayList(u32));

results: [][]Result,
// A caller may consume a result immediately. That still ends the
// defining activation before the caller can use a returned projection.
returned: Returned = .empty,
// A relocation returned by its defining invocation is never local to
// that invocation, even when a caller drops the result.
roots: std.ArrayList(Demand) = .empty,

fn record(flow: *Flow, a: A, value: Value, result: u32) !void {
    const entry = try flow.returned.getOrPut(a, value);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    if (std.mem.indexOfScalar(u32, entry.value_ptr.items, result) == null)
        try entry.value_ptr.append(a, result);
}

pub fn init(a: A, funcs: anytype, ctx: @import("inference.zig").Context, objects: []const @import("proof_report.zig").StaticObject) !?Flow {
    const effects = ctx.effects;
    var flow = Flow{ .results = try a.alloc([]Result, funcs.len) };
    var queue = Queue{ .a = a };
    defer queue.entries.deinit(a);
    for (funcs, effects, flow.results, 0..) |d, fx, *row, f| {
        row.* = try a.alloc(Result, d.results.len);
        @memset(row.*, .{});
        if (d.results.len == 0) continue;
        const s = fx.ssa orelse return null;
        const cfg = fx.graph orelse return null;
        const exit = cfg.blocks[cfg.blocks.len - 1];
        for (exit.incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            for (0..d.results.len) |i| {
                const id = s.returnValue(edge, d.results.len, i) orelse return null;
                if (!try queue.add(.{ .function = @intCast(f), .result = @intCast(i), .block = edge.from, .id = id })) return null;
            }
        }
    }
    var cursor: usize = 0;
    while (cursor < queue.entries.count()) : (cursor += 1) {
        const demand = queue.entries.keys()[cursor];
        const f = demand.function;
        const s = effects[f].ssa.?;
        const cfg = effects[f].graph.?;
        const code = funcs[f].lowered.?.code.items;
        const result = &flow.results[f][demand.result];
        if (demand.id >= s.phi_start) {
            const slot = demand.id - s.phi_start;
            if (slot < funcs[f].params.len) {
                // The entry value is visited once per result. Wake all
                // existing users when a new dependency reaches it.
                try result.parameters.append(a, slot);
                for (result.users.items) |user| if (!try user.forward(&queue, slot)) return null;
            }
            for (cfg.blocks[demand.block].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable) continue;
                const id = s.edgeValue(cfg, edge, demand.id) orelse return null;
                if (!try queue.add(.{ .function = f, .result = demand.result, .block = edge.from, .id = id })) return null;
            }
            continue;
        }
        const def = s.definition(code, demand.id) orelse return null;
        const op = code[def.pc];
        try flow.record(a, .{ .function = f, .id = demand.id }, demand.result);
        // The difference may reach this return through arithmetic, a
        // tuple or a join. Discharge only its two common base terms.
        if (op.op == 107) {
            if (try @import("proof_distance.zig").inputs(a, funcs, ctx, f, objects, .{ .block = demand.block, .id = demand.id })) |terms| {
                defer a.free(terms);
                for (terms) |term| {
                    if (!try queue.add(.{ .function = f, .result = demand.result, .block = term.block, .id = term.id })) return null;
                }
                continue;
            }
        }
        const use = s.uses[def.pc];
        const count = inputs(op);
        if (count != 0) {
            const args = [_]u32{ use.x, use.y };
            for (args[0..count]) |id| {
                if (!try queue.add(.{ .function = f, .result = demand.result, .block = demand.block, .id = id })) return null;
            }
            continue;
        }
        switch (op.op) {
            16 => {
                const callee = &flow.results[op.arg][def.index];
                const user = User{ .function = f, .result = demand.result, .block = demand.block, .arguments = use.args };
                try callee.users.append(a, user);
                for (callee.parameters.items) |slot| if (!try user.forward(&queue, slot)) return null;
            },
            65 => if (op.object != null) try flow.roots.append(a, demand),
            // A load consumes its address. The escape pass already
            // treats operands of unsupported operations as sinks.
            else => {},
        }
    }
    return flow;
}
