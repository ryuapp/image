//! Replay complete families of callers and combine proof results across paths.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const S = []const u8;
const summary = @import("inference_summary.zig");
const Summary = summary.Summary;
const core = @import("inference.zig");
const globalBit = core.globalBit;
const partition = @import("proof_partition.zig");
const Context = core.Context;

// Each incoming edge costs one slot even when its source cannot be
// specialized. Spend the remaining slots on complete families, cheapest
// first. Calls from the same source always use the same replay mode.
pub const ReplayPlan = struct {
    const Group = struct { source: usize, extra: usize, dirty: bool };
    groups: [Calls.limit]Group = undefined,
    len: usize = 0,
    edges: usize = 0,
    mixed: bool = false,

    pub fn add(self: *ReplayPlan, source: usize, family: Calls, dirty: bool) void {
        self.edges += 1;
        if (self.edges > Calls.limit or !family.complete()) return;
        const extra = family.entries.items.len - 1;
        if (self.len != 0 and self.groups[self.len - 1].source == source) {
            self.groups[self.len - 1].extra += extra;
            return;
        }
        self.groups[self.len] = .{ .source = source, .extra = extra, .dirty = dirty };
        self.len += 1;
    }

    fn cheaper(_: void, a: Group, b: Group) bool {
        return a.extra < b.extra;
    }

    pub fn schedule(self: *ReplayPlan) usize {
        if (self.edges > Calls.limit) return 0;
        std.mem.sort(Group, self.groups[0..self.len], {}, cheaper);
        var count = self.edges;
        var changed = false;
        for (self.groups[0..self.len], 0..) |group, i| {
            if (count + group.extra > Calls.limit) {
                self.mixed = true;
                self.len = i;
                break;
            }
            changed = changed or group.dirty;
            count += group.extra;
        }
        return if (changed) count else 0;
    }

    pub fn specialized(self: *const ReplayPlan, source: usize) bool {
        for (self.groups[0..self.len]) |group| if (group.source == source) return true;
        return false;
    }
};

// Keep the actual argument expressions and their immutable environment
// for one verification pass. No snapshot escapes into the rolling summaries.
// A missed edge, a public entry, or a budget overrun disables replay.
pub const Calls = struct {
    expected: usize = 0,
    unreachable_edges: usize = 0,
    entries: std.ArrayList(proof.State) = .empty,
    transient: bool = false,
    pub const limit = 12;

    pub fn complete(c: Calls) bool {
        return c.entries.items.len != 0 and c.entries.items.len + c.unreachable_edges == c.expected;
    }

    pub fn capture(c: *Calls, p: *proof.State, arity: usize) !void {
        if (c.expected == 0 or (!c.transient and c.expected > limit)) return;
        if (p.stack.items.len < arity or c.entries.items.len >= c.expected) {
            c.expected = 0;
            return;
        }
        const a = p.report.a;
        const args = try a.dupe(Value, p.stack.items[p.stack.items.len - arity ..]);
        var view = proof.State.Snapshot{ .state = p };
        for (args) |*arg| arg.* = view.atExit(arg.*);
        var saved = proof.State{ .name = p.name, .report = p.report, .locals = args, .epochs = p.epochs, .issued = p.issued, .pages = try a.dupe(u32, p.pages), .globals = try p.globals.clone(a) };
        try saved.guards.appendSlice(a, p.guards.items);
        try saved.conditional.appendSlice(a, p.conditional.items);
        try saved.evidence.appendSlice(a, p.evidence.items);
        try saved.ranges.appendSlice(a, p.ranges.items);
        try saved.facts.appendSlice(a, p.facts.items);
        try saved.cells.appendSlice(a, p.cells.items);
        try c.entries.append(a, saved);
    }

    pub fn restore(p: *proof.State, saved: *const proof.State) !void {
        const a = p.report.a;
        @memcpy(p.locals[0..saved.locals.len], saved.locals);
        @memcpy(p.pages, saved.pages);
        p.epochs = saved.epochs;
        p.issued = saved.issued;
        p.globals = try saved.globals.clone(a);
        try p.guards.appendSlice(a, saved.guards.items);
        try p.conditional.appendSlice(a, saved.conditional.items);
        try p.evidence.appendSlice(a, saved.evidence.items);
        try p.ranges.appendSlice(a, saved.ranges.items);
        try p.facts.appendSlice(a, saved.facts.items);
        try p.cells.appendSlice(a, saved.cells.items);
        p.params = try a.alloc(Value, saved.locals.len);
        for (p.params, 0..) |*v, i| v.* = try p.get(@intCast(i));
    }
};

pub fn replayFamily(r: *proof.Report, d: anytype, memories: anytype, starts: []const usize, context: Context, i: usize, c: Calls, scratch: *std.heap.ArenaAllocator, queries: bool) !void {
    const body = d.lowered orelse return;
    const sites = r.sites.items[starts[i]..starts[i + 1]];
    if (!c.complete() or !@import("proof_replay.zig").needsReplay(sites)) return;
    const count = c.entries.items.len;
    _ = scratch.reset(.retain_capacity);
    var replay = proof.Report{ .a = scratch.allocator(), .use_prior = r.use_prior, .emit_queries = queries };
    const visited = try replay.a.alloc(bool, count * sites.len);
    @memset(visited, true);
    for (c.entries.items) |*entry| {
        var ctx = context;
        ctx.at = i;
        ctx.caller = entry;
        ctx.visited = visited;
        try body.verify(&replay, d.name, d.locals.len, d.params.len, memories, ctx);
    }
    if (replay.sites.items.len != count * sites.len) return error.InvalidBlock;
    for (sites, 0..) |*site, k| {
        // An infeasible arm in one caller cannot veto another
        // caller's proof. Do not count a wholly unseen site as safe.
        var reached = false;
        var live = true;
        var physical = true;
        for (0..count) |j| {
            if (!visited[k + j * sites.len]) continue;
            reached = true;
            const check = replay.sites.items[k + j * sites.len];
            live = live and check.live_allocation;
            physical = physical and check.status != .unproven;
        }
        if (!reached) continue;
        // A joined object proof can now precede a complete independent
        // caller proof. Retain the actual replay evidence in either order.
        if (live and site.joined_allocation and site.call_contexts == 0) site.call_contexts = count;
        if ((live and !site.live_allocation) or (physical and site.status == .unproven)) {
            site.call_contexts = count;
            if (live) site.live_allocation = true;
            if (site.status == .unproven) {
                site.status = .dominated;
                site.query = null;
            }
        }
        if (queries and !site.live_allocation) try replayQuery(r, &replay, visited, starts[i] + k, k, sites.len, count, .extent);
        if (queries and site.status == .unproven) try replayQuery(r, &replay, visited, starts[i] + k, k, sites.len, count, .memory);
        if (site.segment_source) |*src| {
            if (src.proven) continue;
            for (0..count) |j| {
                if (!visited[k + j * sites.len]) continue;
                if (!replay.sites.items[k + j * sites.len].segment_source.?.proven) break;
            } else {
                src.proven = true;
                src.call_contexts = count;
                continue;
            }
            if (queries) try replayQuery(r, &replay, visited, starts[i] + k, k, sites.len, count, .segment);
        }
    }
}

// Only specialize entries. Every call still uses the unconditional
// return and mutation summaries. This permits re-entry at a different
// argument value without assuming that a split persists across calls.
pub fn partitionedProofs(r: *proof.Report, funcs: anytype, memories: anytype, starts: []const usize, context: Context) !void {
    const graph = try partition.Graph.init(r.a, funcs);
    const Result = partition.Result;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = arena.allocator();
    for (funcs, 0..) |root, j| {
        const body = root.lowered orelse continue;
        const primary = partition.candidate(body.code.items, context.old[j].args, context.effects);
        _ = arena.reset(.retain_capacity);
        const choices = try partition.Decisions.analyze(a, body.code.items, context.effects, context.effects[j].graph.?);
        if (primary == null and choices.count == 0) continue;
        const order = try graph.region(a, j, funcs, context.old);
        const paired = @intFromBool(choices.count > 1 and choices.items[1].score >= 5);
        for (0..choices.count + 1 + paired) |pass| {
            const pair = pass > choices.count;
            if (pass == 0 and primary == null) continue;
            if (pass != 0) {
                for (order) |i| {
                    for (r.sites.items[starts[i]..starts[i + 1]]) |site| {
                        if (site.status == .unproven or (!site.live_allocation and site.allocation_origin != .none)) break;
                    } else continue;
                    break;
                } else break;
            }
            const results = try a.alloc([]Result, funcs.len);
            for (order) |i| {
                results[i] = try a.alloc(Result, starts[i + 1] - starts[i]);
                @memset(results[i], .{});
            }
            const paths: usize = if (pair) 4 else 2;
            for (0..paths) |bits| {
                const inputs = try a.alloc(?*Summary, funcs.len);
                @memset(inputs, null);
                for (order[1..]) |i| {
                    const entry = try a.create(Summary);
                    entry.* = try Summary.init(a, funcs[i].params.len, funcs[i].results.len, memories.len, false);
                    inputs[i] = entry;
                }
                for (order) |i| {
                    const d = funcs[i];
                    const inner = d.lowered orelse continue;
                    if (inputs[i]) |entry| {
                        if (entry.calls == 0) continue;
                        if (graph.recursive[i]) {
                            // On a self edge only memory growth and immutable
                            // global values are inductive. Never inherit seed
                            // aliases, borrowed storage or parameter bounds.
                            var recursive = context.old[i];
                            recursive.entry_cells = try recursive.entry_cells.clone(a);
                            recursive.incoming = try a.dupe(u32, recursive.incoming);
                            for (recursive.incoming, entry.incoming) |*n, other| n.* = @max(n.*, other);
                            var it = entry.entry_cells.iterator();
                            while (it.next()) |cell| {
                                const k = cell.key_ptr.*;
                                if (context.effects[i].changes & globalBit(k) != 0) continue;
                                try recursive.entry_cells.put(a, k, .{ .value = cell.value_ptr.value.summary(), .length = null });
                            }
                            entry.* = recursive;
                        }
                    }
                    _ = scratch.reset(.retain_capacity);
                    var tmp = proof.Report{ .a = scratch.allocator(), .use_prior = r.use_prior };
                    const rows = results[i];
                    const visited = try tmp.a.alloc(bool, rows.len);
                    @memset(visited, false);
                    var ctx = context;
                    ctx.inputs = inputs;
                    ctx.at = i;
                    ctx.visited = visited;
                    if (i == j) {
                        if (pass == 0) {
                            ctx.split = .{ .cut = primary.?, .upper = bits != 0 };
                        } else {
                            ctx.path = .{
                                .first = choices.items[if (pair) 0 else pass - 1].index,
                                .second = if (pair) choices.items[1].index else null,
                                .bits = bits,
                            };
                        }
                    }
                    try inner.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
                    if (tmp.sites.items.len != rows.len) return error.InvalidBlock;
                    for (rows, visited, tmp.sites.items, starts[i]..) |*row, reached, site, pos| {
                        if (!reached) continue;
                        const old = r.sites.items[pos].query;
                        try row.observe(a, &tmp, site, if (old) |q| r.queries.keys()[q] else null);
                    }
                }
            }
            for (order) |i| {
                for (results[i], starts[i]..) |*row, pos| try row.publish(r, pos);
            }
        }
    }
}

// A counterexample at any incoming call invalidates the proof. Disjoin
// counterexample formulas: even if two arms use the same variable names,
// satisfiability of either arm suffices. Never conjoin different callers.
fn replayQuery(r: *proof.Report, replay: *proof.Report, visited: []const bool, pos: usize, k: usize, stride: usize, count: usize, target: proof.Report.Target) !void {
    const original = r.sites.items[pos];
    const old = switch (target) {
        .extent => original.allocation_query,
        .memory => original.query,
        .segment => original.segment_source.?.query,
    };
    var terms: [Calls.limit]S = undefined;
    var n: usize = 0;
    var bytes: usize = 0;
    for (0..count) |j| {
        if (!visited[j * stride + k]) continue;
        const site = replay.sites.items[j * stride + k];
        const idx = (switch (target) {
            .extent => if (site.live_allocation) continue else site.allocation_query,
            .memory => if (site.status != .unproven) continue else site.query,
            .segment => if (site.segment_source.?.proven) continue else site.segment_source.?.query,
        }) orelse return;
        const formula = replay.queries.keys()[idx];
        if (old) |q| if (std.mem.eql(u8, formula, r.queries.keys()[q])) return;
        for (terms[0..n]) |term| {
            if (std.mem.eql(u8, term, formula)) break;
        } else {
            bytes += formula.len;
            // Share the query budget across the entire replay group.
            // Repeated callers do not consume additional space.
            if (bytes > Calls.limit * 2048) return;
            terms[n] = formula;
            n += 1;
        }
    }
    if (n == 0) return;
    const formula = try @import("proof_smt.zig").anyCaller(r.a, terms[0..n]);
    try r.pending.append(r.a, .{ .site = pos, .count = count, .target = target, .formula = formula });
}
