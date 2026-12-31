//! Backwards induction for a byte prefix in linear memory. At a program
//! point the demand means that all bytes below min(count, capacity) are
//! at most the candidate bound. Counts use the ordinary i32 residue ring.
const std = @import("std");
const IR = @import("stack_ir.zig");
const SSA = @import("ssa_ir.zig");
const CFG = @import("flow_ir.zig");
const Flow = @import("inference.zig");
const Report = @import("proof_report.zig");
const Address = @import("ssa_address.zig");
const Storage = @import("proof_storage.zig");
const A = std.mem.Allocator;
const Query = @This();

const Need = struct { block: u32, end: usize, count: Address };
ctx: Flow.Context,
code: []const IR.Inst,
cfg: CFG,
ssa: SSA,
function: usize,
site: usize,
starts: []const usize,
pcs: []const usize,
sites: []const Report.Site,
limit: u32,
high: u32,
fuel: usize = 8192,
checked: std.ArrayList(usize) = .empty,
needs: std.ArrayList(Need) = .empty,

fn enqueue(q: *Query, a: A, n: Need) !bool {
    if (n.count.len == 0 and n.count.bias == 0) return true;
    for (q.needs.items) |prev| {
        if (prev.block == n.block and prev.end == n.end and prev.count.equal(&n.count)) return true;
    }
    if (q.needs.items.len >= 256) return false;
    try q.needs.append(a, n);
    return true;
}

fn assigned(q: *const Query, id: u32) ?u32 {
    const facts = q.ctx.relative.?[q.function];
    if (id == 0 or id >= facts.len) return null;
    const fact = facts[id];
    if (fact.low > fact.high) return null;
    return fact.high;
}

// If the prefix is known just before a previous visit to the same read,
// it covers any shorter request. In particular a pop followed by a
// conditional push adds either zero or one to the popped index.
fn prior(q: *const Query, n: Address, pc: usize) bool {
    var diff = n;
    diff.add(q.code, q.ssa, q.ssa.uses[pc].x, std.math.maxInt(u32)) catch return false;
    var total: u64 = diff.bias;
    for (diff.terms[0..diff.len]) |term| {
        const upper = q.assigned(term.id) orelse return false;
        total += @as(u64, upper) * term.scale;
        if (total > 1) return false;
    }
    return total <= 1;
}

fn overlaps(q: *const Query, w: *const Report.Site) bool {
    const read = q.sites[q.site];
    return w.write and w.memory == read.memory and Storage.touches(w, read.offset, q.limit);
}

// Calls preserve the prefix only if every write in the transitive
// closure misses it. The list doubles as a visited set for recursion.
fn preserved(q: *Query, a: A, funcs: anytype, f: usize) !bool {
    if (std.mem.indexOfScalar(usize, q.checked.items, f) != null) return true;
    var i = q.checked.items.len;
    try q.checked.append(a, f);
    while (i < q.checked.items.len) : (i += 1) {
        const fn_id = q.checked.items[i];
        const d = funcs[fn_id];
        if (d.host) return false;
        const code = (d.lowered orelse return false).code.items;
        if (code.len > q.fuel) return false;
        q.fuel -= code.len;
        for (q.sites[q.starts[fn_id]..q.starts[fn_id + 1]]) |*w| if (q.overlaps(w)) return false;
        for (code) |op| switch (op.op) {
            16 => if (std.mem.indexOfScalar(usize, q.checked.items, op.arg) == null) {
                if (q.checked.items.len >= 128) return false;
                try q.checked.append(a, op.arg);
            },
            17...25 => return false,
            else => {},
        };
    }
    return true;
}

// Every dynamic instance of a load used by a preceding write is earlier
// than the read being proved. No fact about a future visit is used.
fn valueUpper(q: *const Query, id: u32) ?u32 {
    const src = q.ssa.copyRoot(id) orelse id;
    if (src == q.pcs[q.site] + 1) return q.high;
    // Different uses of one producer may be subject to different guards.
    if (q.assigned(id)) |here| return @min(here, q.assigned(src) orelse here);
    return q.assigned(src);
}
fn store(q: *const Query, w: *const Report.Site, pc: usize, n: *Address) bool {
    if (!q.overlaps(w)) return true;
    const read = q.sites[q.site];
    const u = q.ssa.uses[pc];
    if (q.valueUpper(u.x)) |hi| {
        if (@as(u64, w.offset) + hi + w.width_max <= read.offset) return true;
    }
    if (w.offset != read.offset or q.code[pc].op != 58 or w.width_max != 1) return false;
    const hi = q.valueUpper(u.y) orelse return false;
    if (hi > q.high) return false;
    // Writing element k establishes [0,k+1) from [0,k). For a
    // different index the store still preserves every valid byte.
    const end = Address.init(q.code, q.ssa, u.x, 1) catch return false;
    if (n.equal(&end)) n.bias -%= 1;
    return true;
}

// A predicate computed inside the block cannot be substituted as a
// block argument. Check both possible values of its result. Replacing it
// with the larger value alone would be wrong at the i32 wrap boundary.
fn crossing(q: *Query, a: A, n: Address, edge: CFG.Edge) !bool {
    if (q.fuel == 0) return false;
    q.fuel -= 1;
    const pred = q.cfg.blocks[edge.from];
    const b = q.cfg.blocks[edge.to];
    for (n.terms[0..n.len]) |term| {
        if (term.id <= b.start or term.id > b.end) continue;
        const op = q.code[term.id - 1].op;
        if (op < 69 or op > 102) return false;
        var remainder = n;
        remainder.insert(term.id, 0 -% term.scale) catch return false;
        if (!try q.crossing(a, remainder, edge)) return false;
        remainder.bias +%= term.scale;
        return q.crossing(a, remainder, edge);
    }
    const translated = n.incoming(q.code, q.ssa, q.cfg, edge) catch return false;
    return q.enqueue(a, .{ .block = edge.from, .end = pred.end, .count = translated });
}

fn verify(q: *Query, a: A, funcs: anytype) !bool {
    const first = q.pcs[q.site];
    const initial = Address.init(q.code, q.ssa, q.ssa.uses[first].x, 1) catch return false;
    if (!try q.enqueue(a, .{ .block = q.cfg.block_at[first], .end = first, .count = initial })) return false;
    var i: usize = 0;
    next: while (i < q.needs.items.len) : (i += 1) {
        const need = q.needs.items[i];
        const b = q.cfg.blocks[need.block];
        var count = need.count;
        var pc = need.end;
        var pos = q.starts[q.function + 1];
        while (pc > b.start) {
            if (q.fuel == 0) return false;
            q.fuel -= 1;
            pc -= 1;
            if (pc == first and q.prior(count, pc)) continue :next;
            while (pos > q.starts[q.function] and q.pcs[pos - 1] >= pc) {
                pos -= 1;
                if (q.pcs[pos] == pc and !q.store(&q.sites[pos], pc, &count)) return false;
            }
            const op = q.code[pc];
            if (op.op == 16 and !try q.preserved(a, funcs, op.arg)) return false;
            if (op.op >= 17 and op.op <= 25) return false;
            if (count.len == 0 and count.bias == 0) continue :next;
        }
        if (need.block == 0) return false;
        var seen = false;
        for (b.incoming) |k| {
            const edge = q.cfg.edges[k];
            const pred = q.cfg.blocks[edge.from];
            if (!pred.reachable) continue;
            seen = true;
            if (!try q.crossing(a, count, edge)) return false;
        }
        if (!seen) return false;
    }
    return true;
}

pub fn refine(a: A, r: *const Report.Report, funcs: anytype, ctx: Flow.Context, starts: []const usize, pcs: []const usize, f: usize) !bool {
    const fx = ctx.effects[f];
    const cfg = fx.graph orelse return false;
    const s = fx.ssa orelse return false;
    if (!cfg.cyclic or cfg.blocks[0].incoming.len != 0) return false;
    const code = funcs[f].lowered.?.code.items;
    const sites = r.sites.items;
    const row = ctx.relative.?[f];
    var changed = false;
    // Site indices are issued in instruction order, including both
    // operands of a copy. The backward cursor depends on this order.
    if (!std.sort.isSorted(usize, pcs[starts[f]..starts[f + 1]], {}, std.sort.asc(usize))) return false;
    var budget: usize = 32768;
    for (starts[f]..starts[f + 1]) |i| {
        const site = sites[i];
        const pc = pcs[i];
        if (site.write or site.imported_memory or code[pc].op != 45 or site.width_max != 1 or row[pc + 1].high == 0) continue;
        if (site.address_min > site.address_max or site.endMax() > std.math.maxInt(u32)) continue;
        const limit = std.math.add(u32, site.offset, site.address_max) catch continue;
        if (limit == std.math.maxInt(u32)) continue;
        var q = Query{ .ctx = ctx, .code = code, .cfg = cfg, .ssa = s, .function = f, .site = i, .sites = sites, .starts = starts, .pcs = pcs, .limit = limit + 1, .high = 0 };
        defer q.checked.deinit(a);
        defer q.needs.deinit(a);
        // Candidate generation is independent of the proof. The
        // backwards transfer checks even writes omitted from this join.
        var found = false;
        for (starts[f]..starts[f + 1]) |j| {
            if (code[pcs[j]].op != 58 or sites[j].memory != site.memory or sites[j].offset != site.offset) continue;
            const value = s.uses[pcs[j]].y;
            const upper = q.valueUpper(value) orelse continue;
            if (upper >= 255) continue;
            found = true;
            q.high = @max(q.high, upper);
        }
        if (!found or q.high >= row[pc + 1].high or q.high < row[pc + 1].low) continue;
        if (budget == 0) break;
        const allowance = @min(budget, 8192);
        q.fuel = allowance;
        const proved = try q.verify(a, funcs);
        budget -= allowance - q.fuel;
        if (!proved) continue;
        row[pc + 1].high = q.high;
        changed = true;
    }
    return changed;
}
