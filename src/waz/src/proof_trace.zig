//! Replay a bounded, deterministic path through private scalar updates.
//! Only publish a complete trace. Unknown branches or back edges leave
//! the ordinary summary intact. Physical bounds never grant a lifetime.
const proof = @import("proof.zig");
const Inst = @import("stack_ir.zig").Inst;
const State = proof.State;
const Value = proof.Value;
const Trace = @This();
pub const Body = struct {
    id: usize = 0,
    code: []const Inst,
    locals: usize,
    results: usize,
    pub fn init(code: []const Inst, locals: []const u8, results: usize, defs: anytype) ?Body {
        if (code.len > 160 or locals.len > 16) return null;
        for (locals) |t| if (t != 0x7f) return null;
        for (code) |ins| if (ins.op == 36 and defs[ins.arg].host) return null;
        return .{ .code = code, .locals = locals.len, .results = results };
    }
};

const Write = struct { id: u32, value: Value };
const End = struct { mem: u32, value: Value };
writes: [12]Write = undefined,
count: usize = 0,
ends: [4]End = undefined,
used: usize = 0,
fuel: usize = 192,
result: ?Value = null,

fn read(t: *Trace, p: *State, ctx: anytype, id: u32) !Value {
    for (t.writes[0..t.count]) |w| if (w.id == id) return w.value;
    return p.readGlobal(id, ctx.globals[id]);
}
fn put(t: *Trace, id: u32, v: Value) bool {
    for (t.writes[0..t.count]) |*w| if (w.id == id) {
        w.value = v;
        return true;
    };
    if (t.count == t.writes.len) return false;
    t.writes[t.count] = .{ .id = id, .value = v };
    t.count += 1;
    return true;
}

pub fn run(t: *Trace, p: *State, ctx: anytype, body: Body, args: []const Value, depth: usize) anyerror!bool {
    if (depth >= 4 or args.len > body.locals) return false;
    var locals: [16]Value = undefined;
    @memcpy(locals[0..args.len], args);
    @memset(locals[args.len..body.locals], try p.literal(0));
    var stack: [16]Value = undefined;
    var n: usize = 0;
    const graph = ctx.effects[body.id].graph.?;
    var pc: usize = 0;
    const code = body.code;
    while (pc < code.len) {
        if (t.fuel == 0) return false;
        t.fuel -= 1;
        const ins = code[pc];
        pc += 1;
        const j = ins.arg;
        if (n < ins.take or ins.give > 1) return false;
        const a = stack[n - ins.take .. n];
        n -= ins.take;
        if (n + ins.give > stack.len) return false;
        var v = Value{};
        switch (ins.op) {
            2, 3, 11 => if (n != 0 or ins.take != 0 or ins.give != 0) return false,
            4 => {
                // On a normal return a trapping arm cannot have run.
                if (pc + 1 >= code.len or code[pc].op != 0 or code[pc + 1].op != 11) return false;
                pc += 2;
            },
            13 => {
                if (n != 0 or a.len != 1 or a[0].lo == 0) return false;
                const target = graph.outgoing(pc - 1)[0];
                const dest = graph.blocks[target.to].start;
                if (dest <= pc or target.results != 0) return false;
                pc = dest;
            },
            16 => {
                const f = ctx.effects[j];
                if (f.expression) |e| {
                    if (e.reads_mutable) return false;
                    v = try e.eval(p, ctx, a);
                } else if (f.trace) |nested| {
                    if (!try t.run(p, ctx, nested, a, depth + 1)) return false;
                    v = t.result orelse .{};
                } else if (f.changes == 0 and f.kind == .aligned and a.len == 1) {
                    var x = a[0];
                    x.intersect(0, f.bound);
                    v = try @TypeOf(ctx).roundUp(p, x, f.padding);
                } else if (f.changes == 0 and f.kind == .reserve and a.len == 1) {
                    if (t.used == t.ends.len) return false;
                    t.ends[t.used] = .{ .mem = f.mem, .value = a[0] };
                    t.used += 1;
                } else if (f.changes != 0 or f.kind != .range or ins.give != 0) return false;
            },
            32 => v = locals[j],
            33, 34 => {
                v = a[0];
                locals[j] = v;
            },
            35 => v = if (ins.aux == 1) try p.literal(j) else try t.read(p, ctx, j),
            36 => if (!t.put(j, a[0])) return false,
            54...62 => {},
            65 => v = try p.literal(j),
            69 => v = try p.binary(70, a[0], try p.literal(0)),
            70...79, 106...108, 110, 112...118 => v = if (ins.op == 70 and State.same(a[0].expr, a[1].expr)) try p.literal(1) else try p.binary(ins.op, a[0], a[1]),
            else => return false,
        }
        if (ins.give == 1) {
            stack[n] = v;
            n += 1;
        }
    }
    if (n != body.results) return false;
    t.result = if (n == 1) stack[0] else null;
    return true;
}

pub fn bind(dst: *Value, x: Value) void {
    if (x.expr) |id| dst.expr = id;
    dst.intersect(x.lo, x.hi);
    dst.alignment = @max(dst.alignment, x.zeros());
}
pub fn bindGlobals(t: *const Trace, p: *State) !void {
    for (t.writes[0..t.count]) |w| {
        const slot = try p.globals.getOrPut(p.report.a, w.id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        bind(slot.value_ptr, w.value);
    }
}
pub fn commit(t: *const Trace, p: *State) !void {
    for (t.ends[0..t.used]) |end| try p.reserveEnd(end.mem, end.value);
}
