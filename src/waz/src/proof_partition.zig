//! Schedule path-sensitive analysis of conditional reservations.
//! A partition covers the entire input domain. An internal node is
//! admitted only after *all* non-self predecessors have been admitted.
const std = @import("std");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const max = std.math.maxInt(u32);

pub const Cut = struct {
    param: u32,
    at: u32,
    pub fn restrict(c: Cut, upper: bool, v: anytype) bool {
        const lo = if (upper) c.at else 0;
        const hi = if (upper) max else c.at - 1;
        if (lo > v.hi or hi < v.lo) return false;
        v.intersect(lo, hi);
        return true;
    }
};

// A branch that writes a global before a capacity check is a useful
// partition point. This heuristic only selects a parameter boundary.
// It supplies no facts about the guard, global, or reservation itself.
pub fn candidate(code: []const Inst, args: anytype, effects: anytype) ?Cut {
    var reserve: usize = 0;
    for (code, 0..) |ins, i| {
        if (ins.op != 16) continue;
        switch (effects[ins.arg].kind) {
            .range, .extend, .reserve, .allocate => reserve = i,
            else => {},
        }
    }
    var i = reserve;
    while (i > 3) {
        i -= 1;
        if (code[i].op != 4 or code[i - 3].op != 32 or code[i - 2].op != 65) continue;
        const param = code[i - 3].arg;
        if (param >= args.len) continue;
        const constant = code[i - 2].arg;
        const at = switch (code[i - 1].op) {
            73, 79 => constant,
            75, 77 => constant +% 1,
            70, 71 => if (constant == 0) @as(u32, 1) else constant,
            else => continue,
        };
        if (args[param].lo >= at or args[param].hi < at) continue;
        for (code[i + 1 .. reserve]) |body| {
            if (body.op == 11) break;
            if (body.op == 36) return .{ .param = param, .at = at };
        }
    }
    return null;
}

// A decision outside a loop executes at most once per invocation. Replaying
// both outcomes covers even the paths that bypass the decision. The
// ranking affects cost only, never the facts on either edge.
pub const Path = struct {
    first: usize,
    second: ?usize,
    bits: usize,

    pub fn outcome(self: Path, i: usize) ?bool {
        if (self.first == i) return self.bits & 1 != 0;
        if (self.second == i) return self.bits & 2 != 0;
        return null;
    }
};

pub const Decisions = struct {
    const Item = struct { index: usize, score: usize };
    items: [10]Item = undefined,
    count: usize = 0,

    fn offer(self: *Decisions, item: Item) void {
        var i: usize = 0;
        while (i < self.count and self.items[i].score >= item.score) i += 1;
        if (i == self.items.len) return;
        self.count = @min(self.count + 1, self.items.len);
        std.mem.copyBackwards(Item, self.items[i + 1 .. self.count], self.items[i .. self.count - 1]);
        self.items[i] = item;
    }

    pub fn analyze(a: A, code: []const Inst, effects: anytype, g: @import("flow_ir.zig")) !Decisions {
        const none = @import("flow_ir.zig").none;
        const scores = try a.alloc(u8, code.len);
        defer a.free(scores);
        @memset(scores, 0);
        var result: Decisions = .{};
        for (code, g.regions, 0..) |ins, r, i| {
            if (ins.op == 11) {
                const scope = g.regions[r.parent];
                const score = scores[r.parent];
                if (!scope.in_loop and code[r.parent].op == 4 and i + 1 < code.len and score > 0)
                    result.offer(.{ .index = r.parent, .score = @as(usize, score) + @as(usize, @intFromBool(scope.alternate != none)) });
                if (scope.parent != none) scores[scope.parent] = @max(scores[scope.parent], score);
                continue;
            }
            if (!r.in_loop and ins.op == 13 and g.outgoing(i)[0].to != g.blocks.len - 1)
                result.offer(.{ .index = i, .score = 0 });
            if (!r.in_loop and ins.op == 27) result.offer(.{ .index = i, .score = 1 });
            if (r.parent == none) continue;
            const weight: usize = switch (ins.op) {
                16 => switch (effects[ins.arg].kind) {
                    .range, .extend, .reserve, .allocate => 5,
                    else => 1,
                },
                33, 34 => 2,
                36 => 3,
                64 => 5,
                else => 0,
            };
            scores[r.parent] = @max(scores[r.parent], @as(u8, @intCast(weight)));
        }
        return result;
    }
};

// One replay family is a complete cover. Every reachable unresolved
// alternative must contribute its counterexample, even when some
// alternatives already have a direct proof. Never mix partial families.
pub const Result = struct {
    const S = []const u8;
    const Report = @import("proof_report.zig").Report;
    const Site = @import("proof_report.zig").Site;
    seen: bool = false,
    physical: bool = true,
    live: bool = true,
    missing: bool = false,
    terms: [4]S = undefined,
    count: usize = 0,
    bytes: usize = 0,

    pub fn observe(self: *Result, a: A, replay: *const Report, site: Site, original: ?S) !void {
        self.seen = true;
        self.live = self.live and site.live_allocation;
        if (site.status != .unproven) return;
        self.physical = false;
        if (self.missing) return;
        const id = site.query orelse {
            self.missing = true;
            return;
        };
        const term = replay.queries.keys()[id];
        if (original) |old| if (std.mem.eql(u8, old, term)) {
            // This disjunction cannot improve on the original query.
            self.missing = true;
            return;
        };
        for (self.terms[0..self.count]) |other| if (std.mem.eql(u8, term, other)) return;
        if (self.count == self.terms.len or term.len > 24576 - self.bytes) {
            self.missing = true;
            return;
        }
        self.terms[self.count] = try a.dupe(u8, term);
        self.count += 1;
        self.bytes += term.len;
    }

    pub fn publish(self: *const Result, r: *Report, pos: usize) !void {
        if (!self.seen) return;
        const site = &r.sites.items[pos];
        if (self.live) site.live_allocation = true;
        if (site.status != .unproven) return;
        if (self.physical) {
            site.status = .dominated;
            site.query = null;
            return;
        }
        if (self.missing or self.count == 0) return;
        const len = if (self.count == 1) self.bytes else self.bytes + self.count + 4;
        if (r.paths.get(pos)) |old| if (old.len <= len) return;
        const formula = try @import("proof_smt.zig").anyCaller(r.a, self.terms[0..self.count]);
        try r.paths.put(r.a, pos, formula);
    }
};

pub const Graph = struct {
    incoming: []usize,
    recursive: []bool,

    pub fn init(a: A, funcs: anytype) !Graph {
        const incoming = try a.alloc(usize, funcs.len);
        const recursive = try a.alloc(bool, funcs.len);
        @memset(incoming, 0);
        @memset(recursive, false);
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            for (body.code.items) |ins| if (ins.op == 16) {
                if (ins.arg == i) recursive[i] = true else incoming[ins.arg] += 1;
            };
        };
        return .{ .incoming = incoming, .recursive = recursive };
    }
    pub fn region(g: Graph, a: A, root: usize, funcs: anytype, summaries: anytype) ![]const usize {
        const pending = try a.dupe(usize, g.incoming);
        var order: std.ArrayList(usize) = .empty;
        try order.append(a, root);
        var i: usize = 0;
        while (i < order.items.len) : (i += 1) {
            const current = order.items[i];
            const body = funcs[current].lowered orelse continue;
            for (body.code.items) |ins| {
                if (ins.op != 16 or ins.arg == root or ins.arg == current or summaries[ins.arg].external) continue;
                pending[ins.arg] -= 1;
                if (pending[ins.arg] == 0) try order.append(a, ins.arg);
            }
        }
        return order.items;
    }
};
