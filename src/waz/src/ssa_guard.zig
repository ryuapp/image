//! Necessary branch conditions on SSA block arguments. Each clause
//! requires at least one nonzero argument. Dropping a clause can only
//! add paths. A path is excluded only when every term is known zero.
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const Guard = @This();

const Clause = [4]u32;
const empty: Clause = @splat(0);
clauses: [2]Clause = @splat(empty),

const Transfer = struct {
    s: SSA,
    code: []const Inst,
    cfg: Graph,
    block: usize,
    fuel: u8 = 32,

    fn literal(t: *const Transfer, id: u32) ?u32 {
        if (id == 0 or id > t.code.len or t.code[id - 1].op != 65) return null;
        return t.code[id - 1].arg;
    }

    // Return false if the entire disjunction has to be forgotten.
    fn term(t: *Transfer, dst: *Clause, id: u32) bool {
        if (id == 0 or t.fuel == 0) return false;
        t.fuel -= 1;
        if (t.literal(id)) |k| return k == 0;
        if (id <= t.code.len) {
            const use = t.s.uses[id - 1];
            switch (t.code[id - 1].op) {
                114 => return t.term(dst, use.x) and t.term(dst, use.y), // or
                71 => { // x != 0
                    if (t.literal(use.x) == 0) return t.term(dst, use.y);
                    if (t.literal(use.y) == 0) return t.term(dst, use.x);
                },
                else => {},
            }
            return false;
        }
        const first = t.s.blocks[t.block].first;
        if (id < first or id - first >= t.s.locals + t.cfg.blocks[t.block].height) return false;
        // Ordinary Wasm locals are initialized to zero on function entry.
        if (t.block == 0 and t.cfg.blocks[0].incoming.len == 0 and
            id - first >= t.s.params and id - first < t.s.locals) return true;
        for (dst) |*slot| {
            if (slot.* == id) return true;
            if (slot.* == 0) {
                slot.* = id;
                return true;
            }
        }
        return false;
    }

    fn require(t: *Transfer, g: *Guard, id: u32, taken: bool) bool {
        if (t.fuel == 0 or id == 0) return true;
        t.fuel -= 1;
        if (id <= t.code.len) {
            const use = t.s.uses[id - 1];
            const op = t.code[id - 1].op;
            if (op == 69) return t.require(g, use.x, !taken);
            if (op == 113 and taken) return t.require(g, use.x, true) and t.require(g, use.y, true);
            if ((op == 70 and !taken) or (op == 71 and taken)) {
                if (t.literal(use.x) == 0) return t.require(g, use.y, true);
                if (t.literal(use.y) == 0) return t.require(g, use.x, true);
            }
        }
        if (!taken) return true;
        var clause = empty;
        return !t.term(&clause, id) or g.add(clause);
    }
};

fn add(g: *Guard, clause: Clause) bool {
    if (clause[0] == 0) return false;
    for (&g.clauses) |*slot| {
        if (@import("std").mem.eql(u32, slot, &clause)) break;
        if (slot[0] == 0) {
            slot.* = clause;
            break;
        }
    }
    return true;
}

pub fn incoming(g: Guard, s: SSA, code: []const Inst, cfg: Graph, edge: Graph.Edge) ?Guard {
    var result = Guard{};
    var t = Transfer{ .s = s, .code = code, .cfg = cfg, .block = edge.from };
    const first = s.blocks[edge.to].first;
    for (g.clauses) |clause| {
        if (clause[0] == 0) break;
        var next = empty;
        for (clause) |id| {
            if (id == 0) continue;
            if (id < first or id - first >= s.locals + cfg.blocks[edge.to].height) break;
            if (!t.term(&next, s.argument(cfg, edge, id - first))) break;
        } else if (!result.add(next)) return null;
    }
    if ((edge.kind == .yes or edge.kind == .no) and
        !t.require(&result, s.blocks[edge.from].condition, edge.kind == .yes)) return null;
    return result;
}
