//! A counted scalar access requires the whole prefix of records. Keep
//! the count and base paired on the way back to the actual allocation.
const Inst = @import("stack_ir.zig").Inst;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Address = @import("ssa_address.zig");
const Demand = @This();

base: Address,
count: Address,
pitch: u32,
header: u32 = 0,

// Transport one affine expression to a dominating loop header. Every
// predecessor of a join must agree. A side entry or nested cycle makes
// the translation fail, as does running out of budget.
const Trace = struct {
    code: []const Inst,
    s: SSA,
    cfg: Graph,
    stop: u32,
    fuel: *usize,
    fn at(t: Trace, block: u32, expr: Address, depth: u8) ?Address {
        if (block == t.stop) return expr;
        if (block < t.stop or depth >= 32) return null;
        var common: ?Address = null;
        for (t.cfg.blocks[block].incoming) |k| {
            const e = t.cfg.edges[k];
            if (!t.cfg.blocks[e.from].reachable) continue;
            if (e.from >= block or t.fuel.* == 0) return null;
            t.fuel.* -= 1;
            const prev = expr.incoming(t.code, t.s, t.cfg, e) catch return null;
            const value = t.at(e.from, prev, depth + 1) orelse return null;
            if (common) |old| if (!value.equal(&old)) return null;
            common = value;
        }
        return common;
    }
    fn carried(t: Trace, edge: Graph.Edge, v: Address) ?Address {
        const at_end = v.incoming(t.code, t.s, t.cfg, edge) catch return null;
        return t.at(edge.from, at_end, 0);
    }
};

// A latch must test the next index even when a conditional splits the
// loop body. The initial access is unconditional, so zero records must
// separately be ruled out at allocation.
pub fn infer(code: []const Inst, s: SSA, cfg: Graph, block: u32, addr: Address, bytes: u32) ?Demand {
    if (block == 0 or bytes == 0 or !cfg.cyclic or !cfg.blocks[block].reachable) return null;
    var header = block;
    var fuel: usize = 256;
    while (header != 0 and block - header < 32) : (header -= 1) {
        const t = Trace{ .code = code, .s = s, .cfg = cfg, .stop = header, .fuel = &fuel };
        if (fromHeader(t, block, addr, bytes)) |found| return found;
    }
    return null;
}

fn fromHeader(t: Trace, block: u32, address: Address, bytes: u32) ?Demand {
    const code = t.code;
    const cfg = t.cfg;
    const s = t.s;
    var back: ?Graph.Edge = null;
    var entry: ?Graph.Edge = null;
    for (cfg.blocks[t.stop].incoming) |k| {
        const e = cfg.edges[k];
        if (!cfg.blocks[e.from].reachable) continue;
        if (e.from >= t.stop) {
            if (back != null or e.kind != .yes or e.from < block) return null;
            back = e;
        } else {
            if (entry != null) return null;
            entry = e;
        }
    }
    const loop = back orelse return null;
    const first = entry orelse return null;
    const condition = s.blocks[loop.from].condition;
    if (condition == 0 or condition > code.len or code[condition - 1].op != 73) return null;
    const cmp = s.uses[condition - 1];
    const next = t.at(loop.from, Address.init(code, s, cmp.x, 0) catch return null, 0) orelse return null;
    if (next.len != 1 or next.bias != 1 or next.terms[0].scale != 1) return null;
    const index = next.terms[0].id;
    const start = Address.init(code, s, s.edgeValue(cfg, first, index) orelse return null, 0) catch return null;
    if (start.len != 0 or start.bias != 0) return null;
    var i = Address{};
    i.insert(index, 1) catch return null;
    const carried = t.carried(loop, i) orelse return null;
    if (!next.equal(&carried)) return null;
    const count = t.at(loop.from, Address.init(code, s, cmp.y, 0) catch return null, 0) orelse return null;
    if (count.len != 1 or count.terms[0].scale != 1 or count.bias != 0) return null;
    const repeated = t.carried(loop, count) orelse return null;
    if (!count.equal(&repeated)) return null;
    const addr = t.at(block, address, 0) orelse return null;
    if (addr.len != 2) return null;
    const at: usize = if (addr.terms[0].id == index) 0 else if (addr.terms[1].id == index) 1 else return null;
    const pitch = addr.terms[at].scale;
    if (@as(u64, addr.bias) + bytes > pitch or addr.terms[1 - at].scale != 1) return null;
    var base = Address{};
    base.insert(addr.terms[1 - at].id, 1) catch return null;
    const again = t.carried(loop, base) orelse return null;
    if (!base.equal(&again)) return null;
    return .{ .base = base, .count = count, .pitch = pitch, .header = t.stop };
}

pub fn guarded(code: []const Inst, s: SSA, e: Graph.Edge, base: Address) bool {
    var id = s.blocks[e.from].condition;
    if (e.kind == .no and id != 0 and id <= code.len and code[id - 1].op == 69) {
        id = s.uses[id - 1].x;
    } else if (e.kind != .yes) return false;
    const tested = Address.init(code, s, id, 0) catch return false;
    return base.equal(&tested);
}

// Do not substitute a modular product for a mathematical length.
// In particular a zero-size allocation may return a non-null pointer.
pub fn covers(funcs: anytype, effects: anytype, f: usize, pc: usize, needed: Demand) bool {
    const code = funcs[f].lowered.?.code.items;
    const fx = effects[f];
    const s = fx.ssa orelse return false;
    const cfg = fx.graph orelse return false;
    const place = code[pc].arg;
    if (funcs[place].params.len != 1 or needed.base.bias != 0) return false;
    const step = @import("proof_effect.zig").appendPolicy(funcs[place].lowered.?.code.items, effects) orelse return false;
    if (!step.nonempty) return false;
    const id = s.uses[pc].x;
    if (id == 0 or id > pc or cfg.block_at[pc] != cfg.block_at[id - 1]) return false;
    const op = code[id - 1];
    if (op.op != 16 or effects[op.arg].kind != .checked_product) return false;
    const factors = s.uses[id - 1];
    for ([_]u32{ factors.x, factors.y }, [_]u32{ factors.y, factors.x }) |size, n| {
        const stride = Address.init(code, s, size, 0) catch continue;
        if (stride.len != 0 or stride.bias != needed.pitch) continue;
        const actual = Address.init(code, s, n, 0) catch continue;
        if (actual.equal(&needed.count)) return true;
    }
    return false;
}
