//! Require an unsigned minimum. A signed clamp may cross the sign bit.
const Context = @import("inference.zig").Context;
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Extremum = @import("ssa_extremum.zig");

pub fn operands(funcs: anytype, ctx: Context, code: []const Inst, s: SSA, id: u32) ?[2]u32 {
    const pair = Extremum.get(code, s, id) orelse blk: {
        // Single-function verification can run before module linking.
        const def = s.definition(code, id) orelse return null;
        const op = code[def.pc];
        if (op.op != 16) return null;
        const fx = ctx.effects[op.arg];
        const body = (funcs[op.arg].lowered orelse return null).code.items;
        const result = Extremum.fromBody(body, fx.ssa orelse return null, fx.graph orelse return null, op.give, def.index) orelse return null;
        break :blk result.bind(s.uses[def.pc].args) orelse return null;
    };
    if (pair.kind != .min_u) return null;
    return .{ pair.x, pair.y };
}
