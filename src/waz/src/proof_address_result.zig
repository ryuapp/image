//! A helper can construct a typed address for a caller. Its own
//! activation ends on return. The receiver may own a short-lived reference
//! only if all exits construct it and no second copy can outlive the call.
const std = @import("std");
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Returned = @import("proof_return_flow.zig").Returned;
const A = std.mem.Allocator;
const Result = @This();

function: u32,
instruction: u32,
object: u32,

fn derives(a: A, root: u32, code: []const Inst, s: SSA, cfg: Graph, input: SSA.BlockValue, budget: *usize) !bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    const source = try s.uniqueSource(a, cfg, input, budget) orelse return false;
    if (source.id == root + 1) return true;
    if (source.id > code.len) return false;
    const pc = source.id - 1;
    const op = code[pc].op;
    if (op != 106 and op != 107) return false;
    const use = s.uses[pc];
    if (try derives(a, root, code, s, cfg, .{ .block = source.block, .id = use.x }, budget)) return true;
    return op == 106 and try derives(a, root, code, s, cfg, .{ .block = source.block, .id = use.y }, budget);
}

// Guards may inspect state without forwarding that state as an address.
// Consult the SSA result slice for this particular read, including paths
// through block arguments. Missing summaries cannot discharge a read.
fn independentRead(returned: ?Returned, f: usize, pc: usize) bool {
    const slice = returned orelse return false;
    return !slice.contains(.{ .function = @intCast(f), .id = @intCast(pc + 1) });
}

// A scalar helper may compute or validate the displacement while the
// base is on the stack. Reject hidden address inputs and publications.
// The receiver still needs independent range and escape proofs.
fn scalarHelper(d: anytype, f: usize, returned: ?Returned) bool {
    if (d.host or d.results.len != 1) return false;
    const code = (d.lowered orelse return false).code.items;
    for (code, 0..) |op, pc| switch (op.op) {
        0...5, 11...15, 26, 27, 32...34, 63, 69...79, 103...120 => {},
        35 => if (!independentRead(returned, f, pc)) return false,
        65 => if (op.object != null or op.relative != null) return false,
        else => return false,
    };
    return true;
}

// A setup call with no results before the relocation cannot receive
// the address on an acyclic path. Otherwise only allow scalar helpers
// that take the original parameters, never a copy of the new address.
pub fn infer(a: A, funcs: anytype, effects: anytype, returned: ?Returned) ![]const ?Result {
    const table = try a.alloc(?Result, funcs.len);
    @memset(table, null);
    const scalar = try a.alloc(bool, funcs.len);
    defer a.free(scalar);
    for (funcs, scalar, 0..) |d, *ok, f| ok.* = scalarHelper(d, f, returned);
    functions: for (funcs, effects, 0..) |d, fx, f| {
        if (d.results.len != 1) continue;
        const code = (d.lowered orelse continue).code.items;
        const s = fx.ssa orelse continue;
        const cfg = fx.graph orelse continue;
        var origin: ?Result = null;
        for (code, 0..) |op, i| switch (op.op) {
            0...5, 11...15, 26, 27, 32...34, 63, 69...79, 103...120 => {},
            35 => if (!independentRead(returned, f, i)) continue :functions,
            16 => {
                if (cfg.cyclic) continue :functions;
                if (origin == null and op.give == 0) continue;
                if (op.arg >= scalar.len or !scalar[op.arg]) continue :functions;
                for (s.uses[i].args) |id| if (s.parameter(id) == null) continue :functions;
            },
            65 => if (op.object) |object| {
                if (origin != null) continue :functions;
                origin = .{ .function = @intCast(f), .instruction = @intCast(i), .object = object };
            },
            else => continue :functions,
        };
        const result = origin orelse continue;
        var any = false;
        var budget: usize = 128;
        for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            const id = s.returnValue(edge, 1, 0) orelse continue :functions;
            if (!try derives(a, result.instruction, code, s, cfg, .{ .block = edge.from, .id = id }, &budget)) continue :functions;
            any = true;
        }
        if (any) table[f] = result;
    }
    return table;
}
