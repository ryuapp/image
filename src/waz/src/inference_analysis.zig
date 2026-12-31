//! Build call graph effects, iterate function summaries and discharge proof obligations.
//! Bounded, descending call analysis. Every round starts from a safe
//! overapproximation. Callers join by union of arguments and intersection
//! of guaranteed pages. Public entry points never inherit caller facts.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const umax = std.math.maxInt(u32);
const Descriptors = @import("proof_descriptors.zig");
const summary = @import("inference_summary.zig");
const Summary = summary.Summary;
const sameValues = summary.sameValues;
const stable = summary.stable;
const effects = @import("inference_effects.zig");
const Expression = effects.Expression;
const Advance = effects.Advance;
const Trace = @import("proof_trace.zig");
const Effect = effects.Effect;
const effect_ir = @import("proof_effect.zig");
const preservedGlobal = effects.preservedGlobal;
const forwardIdentity = effects.forwardIdentity;
const restoresArgument = effects.restoresArgument;
const initialEffects = effects.initialEffects;
const capacity = @import("inference_capacity.zig");
const Capacities = capacity.Capacities;
const replay = @import("inference_replay.zig");
const ReplayPlan = replay.ReplayPlan;
const Calls = replay.Calls;
const replayFamily = replay.replayFamily;
const partitionedProofs = replay.partitionedProofs;
const core = @import("inference.zig");
const bit = core.bit;
const GlobalMask = core.GlobalMask;
const globalBit = core.globalBit;
const Balance = @import("proof_balance.zig");
const Context = core.Context;
const checkContracts = core.checkContracts;

pub fn verify(r: *proof.Report, funcs: anytype, memories: anytype, roots: []const bool, initial: []const Value, definitions: anytype, segments: []const []const u8) !void {
    // After linking, distinct defined globals never alias. Imports can
    // refer to the same host cell, even under different module names.
    const aliases = try r.a.alloc(GlobalMask, definitions.len);
    var imported: GlobalMask = 0;
    for (definitions, 0..) |def, i| if (def.host) {
        imported |= globalBit(@intCast(i));
    };
    for (definitions, 0..) |def, i| aliases[i] = if (def.host) imported else globalBit(@intCast(i));
    var dataflow_scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer dataflow_scratch.deinit();
    const fx = try initialEffects(r.a, funcs);
    for (funcs, fx) |d, *effect| {
        if (!std.mem.eql(u8, d.results, "\x7f")) continue;
        const code = (d.lowered orelse continue).code.items;
        effect.window = effect_ir.checkedWindow(code, d.params.len, fx);
    }
    // Only admit acyclic, side-effect-free summaries. Imported calls
    // and recursive edges never become eligible for expression replay.
    for (0..6) |_| {
        var changed = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            if (fx[i].expression != null or !std.mem.eql(u8, d.results, "\x7f")) continue;
            fx[i].expression = Expression.recognize(body.code.items, d.params.len, d.locals, fx);
            if (fx[i].expression != null) changed = true;
        };
        if (!changed) break;
    }
    // A private cursor cannot alias a different global. If a cursor is
    // imported or externally mutable, conservatively invalidate on any write.
    const cursors = try r.a.alloc(u64, initial.len);
    @memset(cursors, 0);
    for (fx) |effect| if (effect.kind == .allocate) {
        cursors[effect.global] |= if (memories[effect.mem].host) std.math.maxInt(u64) else bit(effect.mem);
        if (initial[effect.global].lo != initial[effect.global].hi) {
            @memset(cursors, std.math.maxInt(u64));
            break;
        }
    };
    // Include inlined cursor updates before computing transitive rewinds.
    for (funcs) |d| if (d.lowered) |body| {
        for (body.code.items, 0..) |ins, i| {
            if (ins.op != 36 or initial[ins.arg].lo != initial[ins.arg].hi) continue;
            const advance = Advance.update(body.code.items, i, fx) orelse continue;
            const mem = fx[body.code.items[i + 2].arg].mem;
            if (!memories[mem].host) cursors[advance.global] |= bit(mem);
        }
    };
    // Close effects over the call graph. A proven append cannot
    // revoke an earlier borrow on a normal return.
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        for (body.code.items) |ins| {
            if (ins.writesMemory()) fx[i].stores |= if (memories[ins.arg].host) std.math.maxInt(u64) else bit(ins.arg);
            if (ins.op != 36) continue;
            if (fx[i].kind == .unknown) fx[i].rewinds |= cursors[ins.arg];
            fx[i].changes |= aliases[ins.arg];
        }
    } else {
        fx[i].stores = std.math.maxInt(u64);
        fx[i].changes = std.math.maxInt(GlobalMask);
        fx[i].rewinds = std.math.maxInt(u64);
    };
    for (0..32) |_| {
        var changed = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            const prev = fx[i].changes;
            const previous_stores = fx[i].stores;
            const revoked = fx[i].rewinds;
            for (body.code.items) |ins| if (ins.op == 16) {
                fx[i].stores |= fx[ins.arg].stores;
                fx[i].changes |= fx[ins.arg].changes;
                if (fx[i].kind == .unknown) fx[i].rewinds |= fx[ins.arg].rewinds;
            };
            changed = changed or previous_stores != fx[i].stores or prev != fx[i].changes or revoked != fx[i].rewinds;
        };
        if (!changed) break;
    } else {
        for (fx) |*f| {
            f.stores = std.math.maxInt(u64);
            f.changes = std.math.maxInt(GlobalMask);
            f.rewinds = std.math.maxInt(u64);
        }
    }
    for (0..12) |_| {
        var progress = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            if (fx[i].advance != null) continue;
            fx[i].advance = Advance.inferBody(body.code.items, fx, aliases, initial);
            if (fx[i].advance != null) progress = true;
        };
        if (!progress) break;
    }
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        fx[i].preserved = preservedGlobal(body.code.items, fx, definitions);
        if (fx[i].kind == .unknown and fx[i].changes != 0 and d.results.len <= 1)
            fx[i].trace = Trace.Body.init(body.code.items, d.locals, d.results.len, definitions);
        if (fx[i].trace) |*t| t.id = i;
        fx[i].dataflow_scratch = &dataflow_scratch;
        fx[i].graph = try @import("flow_ir.zig").init(r.a, &body);
        fx[i].ssa = try @import("ssa_ir.zig").init(r.a, fx[i].graph.?, body.code.items, d.locals.len, d.results.len);
        if (fx[i].ssa) |*ssa| {
            ssa.params = @intCast(d.params.len);
            try ssa.indexCopies(r.a, fx[i].graph.?);
            _ = dataflow_scratch.reset(.retain_capacity);
            ssa.copy_cycles = try @import("ssa_copies.zig").build(r.a, dataflow_scratch.allocator(), ssa.*, fx[i].graph.?, body.code.items);
            if (d.results.len == 1 and d.results[0] == 0x7f)
                fx[i].result_slice = try @import("proof_result_slice.zig").init(r.a, body.code.items, ssa.*, fx[i].graph.?);
            @import("proof_nonzero.zig").index(body.code.items, ssa.*, fx[i].graph.?);
        }
    };
    try @import("proof_finite.zig").discover(r.a, funcs, fx);
    try @import("memory_ssa.zig").build(r.a, funcs, roots, fx, memories, &r.memory_ssa);
    try @import("proof_residues.zig").infer(r.a, funcs, fx, roots, initial);
    for (0..8) |_| {
        var progress = false;
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            if (fx[i].preserved != null) continue;
            fx[i].preserved = forwardIdentity(body.code.items, fx);
            progress = progress or fx[i].preserved != null;
        };
        if (!progress) break;
    }
    for (fx, 0..) |*f, i| {
        if (f.kind == .unknown and f.rewinds != 0) f.restores = restoresArgument(funcs, i);
    }
    _ = dataflow_scratch.reset(.retain_capacity);
    try @import("proof_cursor_prefix.zig").refine(dataflow_scratch.allocator(), funcs, fx, cursors, initial);
    // Recompute from scratch with no access-derived capacities, even in
    // summaries, so a chain of dependent accesses is not counted as a
    // self-contained bounds proof. Independent queries use the same solver.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var baseline = proof.Report{ .a = arena.allocator(), .use_prior = false, .static_objects = r.static_objects, .initial_objects = r.initial_objects, .relative_views = r.relative_views };
    const start = r.sites.items.len;
    // Both analyses read the same lowered bodies, graphs and SSA. Keep
    // every mutable part of the effect table private to its own pass.
    var independent_scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer independent_scratch.deinit();
    const separate = try arena.allocator().dupe(Effect, fx);
    for (separate) |*effect| {
        effect.dataflow_scratch = &independent_scratch;
        if (effect.finite) |spec| {
            const isolated = try arena.allocator().create(@import("proof_finite.zig"));
            isolated.* = spec.*;
            effect.finite = isolated;
        }
    }
    const inputs = .{ &baseline, funcs, memories, roots, initial, separate, cursors, aliases, segments };
    const Independent = struct {
        failure: ?anyerror = null,

        fn run(self: *@This(), args: @TypeOf(inputs)) void {
            @call(.auto, analyze, args) catch |err| {
                self.failure = err;
            };
        }
    };
    var isolated_pass = Independent{};
    {
        const worker = if (@import("builtin").single_threaded) null else std.Thread.spawn(.{}, Independent.run, .{ &isolated_pass, inputs }) catch null;
        defer if (worker) |thread| thread.join();
        if (worker == null) isolated_pass.run(inputs);
        try analyze(r, funcs, memories, roots, initial, fx, cursors, aliases, segments);
    }
    if (isolated_pass.failure) |err| return err;
    for (r.sites.items[start..], baseline.sites.items) |*site, other| {
        site.independent = other.status != .unproven;
        if (other.query) |q| {
            const key = baseline.queries.keys()[q];
            if (r.queries.getIndex(key)) |idx| {
                site.independent_query = idx;
            } else if (r.queries.count() < proof.query_limit) {
                site.independent_query = (try r.queries.getOrPut(r.a, try r.a.dupe(u8, key))).index;
            }
        }
        if (other.segment_source) |src| {
            const dest = &site.segment_source.?;
            dest.proven = dest.proven or src.proven;
            if (src.call_contexts != 0) dest.call_contexts = src.call_contexts;
            if (src.query) |q| dest.independent_query = try r.intern(baseline.queries.keys()[q]);
        }
        if (other.live_allocation) {
            site.live_allocation = true;
            if (site.fixed_tail == null) site.fixed_tail = other.fixed_tail;
        }
        if (other.call_contexts != 0) site.call_contexts = other.call_contexts;
        if (site.independent and site.status == .unproven) {
            site.status = other.status;
            site.established_pages = other.established_pages;
            site.live_allocation = other.live_allocation;
            site.query = null;
            site.prior_access = false;
        }
    }
    // Keep the original solver budget available to context-free proofs.
    for ([_]*proof.Report{ &baseline, r }) |source| {
        for (source.pending.items) |pending| {
            const site = &r.sites.items[if (source == r) pending.site else start + pending.site];
            // A later complete family may already have discharged the
            // obligation. Its evidence must not be attributed to an older
            // pending query with a different number of callers.
            const independent = source != r;
            switch (pending.target) {
                .memory => if (site.independent or (!independent and site.status != .unproven)) continue,
                .extent => if (source.sites.items[pending.site].live_allocation) continue,
                .segment => if (source.sites.items[pending.site].segment_source.?.proven) continue,
            }
            const idx = (try r.intern(pending.formula)) orelse continue;
            switch (pending.target) {
                .segment => {
                    const src = &site.segment_source.?;
                    src.call_contexts = pending.count;
                    if (source == r) src.caller_query = idx else src.independent_caller_query = idx;
                },
                .extent, .memory => {
                    site.call_contexts = pending.count;
                    if (source == r) {
                        if (pending.target == .extent) site.caller_extent_query = idx else site.caller_query = idx;
                    } else {
                        if (pending.target == .extent) site.independent_extent_query = idx else site.independent_caller_query = idx;
                    }
                },
            }
        }
    }
    // Reserve the solver budget for caller replay before considering path queries.
    for ([_]*proof.Report{ &baseline, r }) |source| {
        for (r.sites.items[start..], 0..) |*site, i| {
            if (site.independent or (source == r and site.status != .unproven)) continue;
            const formula = source.paths.get(if (source == r) start + i else i) orelse continue;
            const id = (try r.intern(formula)) orelse continue;
            if (source == r) site.path_query = id else site.independent_path_query = id;
        }
    }
    // A standalone proof of an allocation extent also establishes
    // physical bounds. Keep its counterexample in the independent pass
    // even when the ordinary memory query lost its pointer relation.
    for (r.sites.items[start..], baseline.sites.items) |*site, other| {
        if (site.independent or site.independent_extent_query != null) continue;
        const q = other.allocation_query orelse continue;
        site.independent_extent_query = try r.intern(baseline.queries.keys()[q]);
    }
}

fn analyze(r: *proof.Report, funcs: anytype, memories: anytype, roots: []const bool, initial: []const Value, fx: []Effect, cursors: []const u64, aliases: []const GlobalMask, segments: []const []const u8) !void {
    // Only adjacent rounds are needed. Summaries never hold expression
    // pointers into the per-function scratch allocator.
    var pools = [_]std.heap.ArenaAllocator{ std.heap.ArenaAllocator.init(std.heap.page_allocator), std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    defer for (&pools) |*pool| pool.deinit();
    var sums = try pools[0].allocator().alloc(Summary, funcs.len);
    for (funcs, 0..) |d, i| sums[i] = try Summary.init(pools[0].allocator(), d.params.len, d.results.len, memories.len, roots[i] or d.host);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var globals = try pools[0].allocator().alloc(Value, initial.len);
    @memset(globals, .{});
    var cases = proof.PageCases{};
    const unbound = Context{ .segments = segments, .aliases = aliases, .initial = initial, .cases = cases, .effects = fx, .globals = globals, .cursors = cursors, .old = sums };
    for (fx, 0..) |*effect, i| {
        if (effect.expression == null) continue;
        _ = scratch.reset(.retain_capacity);
        effect.guard_limits = try @import("proof_call_guard.zig").infer(r.a, scratch.allocator(), unbound, i);
    }
    try @import("proof_alignment.zig").infer(funcs, memories, unbound, globals);
    var balance = Balance{ .a = r.a };
    var windows: []const Descriptors.Window = &.{};
    const summary_budget = 24;
    const feedback_budget = 8;
    var refined = false;
    for (0..summary_budget) |round| {
        const pool = &pools[(round + 1) % 2];
        _ = pool.reset(.retain_capacity);
        const a = pool.allocator();
        r.rounds = round + 1;
        // Include initialization and every possible writer. External cells
        // start at the top element and cannot acquire a closed-world bound.
        const writes = try a.dupe(Value, initial);
        const caps = try Capacities.init(a, initial, memories);
        var published = try Descriptors.init(a, initial.len);
        const observed = try proof.PageCases.init(a, initial, memories);
        const next = try a.alloc(Summary, funcs.len);
        for (funcs, 0..) |d, i| {
            next[i] = try Summary.init(a, d.params.len, d.results.len, memories.len, sums[i].external);
            if (sums[i].external) continue;
            const body = d.lowered orelse continue;
            for (body.code.items) |ins| if (ins.op == 16 and ins.arg == i) {
                const pages = try a.alloc(u32, memories.len);
                @memset(pages, umax);
                const upper = try a.alloc(u32, d.params.len);
                @memset(upper, 0);
                const unchanged = try a.alloc(bool, d.params.len);
                @memset(unchanged, true);
                next[i].induction = .{ .sums = try @import("proof_recursion.zig").Sums.init(a, d.params.len), .pages = pages, .upper = upper, .unchanged = unchanged, .args = try a.alloc(Value, d.params.len) };
                break;
            };
        }
        for (funcs, 0..) |d, i| if (d.lowered) |body| {
            _ = scratch.reset(.retain_capacity);
            var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = r.use_prior };
            try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, .{ .descriptor_check = &published, .windows = windows, .balances = if (refined) balance.pairs.items else &.{}, .segments = segments, .aliases = aliases, .initial = initial, .cases = cases, .effects = fx, .globals = globals, .cursors = cursors, .writes = writes, .balance = if (refined) null else &balance, .capacities = caps, .observed = observed, .old = sums, .next = next, .at = i });
        };
        for (next, fx) |*s, f| if (s.induction) |*entry| try entry.apply(s, f.changes);
        const checked = try published.finish(funcs, initial, memories);
        const same_windows = Descriptors.eql(checked, windows);
        windows = checked;
        caps.publish(writes, memories);
        if (refined) balance.publish(writes, memories);
        for (sums, next) |prev, current| {
            for (prev.results, current.results) |old, *slot| slot.value.alignment = @max(old.value.zeros(), slot.value.zeros());
            if (round == 0) for (prev.args, current.args) |old, *v| {
                v.alignment = @max(old.zeros(), v.zeros());
            };
        }
        if (round == 0) for (globals, writes) |old, *v| {
            v.alignment = @max(old.zeros(), v.zeros());
        };
        if (round != 0) {
            // Intersect only persistent numeric invariants. Recompute
            // expression identities and lifetimes in the current arena.
            for (sums, next) |prev, current| {
                for (prev.args, current.args) |old, *v| {
                    v.intersect(old.lo, old.hi);
                    v.alignment = @max(old.zeros(), v.zeros());
                }
                for (prev.incoming, current.incoming) |old, *v| v.* = @max(old, v.*);
                for (prev.outgoing, current.outgoing) |old, *v| v.* = @max(old, v.*);
            }
            for (globals, writes) |old, *v| {
                v.intersect(old.lo, old.hi);
                v.alignment = @max(old.zeros(), v.zeros());
            }
        }
        if (refined) {
            try observed.retainFloors(a, cases);
            for (sums, next) |prev, current| {
                try current.argument_cases.retainFloors(a, prev.argument_cases);
                try current.result_cases.retainFloors(a, prev.result_cases);
            }
        }
        const converged = same_windows and sameValues(globals, writes) and cases.eql(observed) and stable(sums, next);
        if (!refined and (converged or round + 1 == summary_budget - feedback_budget)) {
            // The bottom-up pass may converge before a cyclic global has
            // any useful bound. Always run induction before accepting it.
            const seed = Context{ .segments = segments, .aliases = aliases, .initial = initial, .cases = observed, .effects = fx, .globals = writes, .cursors = cursors, .old = next };
            try @import("proof_globals.zig").strengthen(funcs, memories, seed, writes, r.use_prior);
            try balance.strengthen(funcs, memories, seed, writes, r.use_prior);
            try @import("proof_pages.zig").strengthen(funcs, memories, seed, r.use_prior);
            refined = true;
        } else if (converged) break;
        cases = observed;
        sums = next;
        globals = writes;
    }
    r.endpoint_relations.published_windows = windows.len;
    r.endpoint_relations.global_windows = try r.a.dupe(Descriptors.Window, windows);
    try checkContracts(funcs, sums, r.contracts);
    // Count final function/global summaries once, independently of the
    // number of solver passes and accesses they ultimately discharge.
    for (sums) |s| {
        for (s.updates.bounds) |bound| {
            if (bound.monotone) r.endpoint_relations.monotone_globals += 1;
            r.endpoint_relations.returned_spans += @popCount(bound.widths);
        }
    }
    const calls = try r.a.alloc(Calls, funcs.len);
    @memset(calls, .{});
    const starts = try r.a.alloc(usize, funcs.len + 1);
    for (funcs) |d| if (d.lowered) |body| {
        for (body.code.items) |ins| if (ins.op == 16 and !sums[ins.arg].external) {
            calls[ins.arg].expected += 1;
        };
    };
    var context = Context{ .windows = windows, .balances = balance.pairs.items, .segments = segments, .aliases = aliases, .initial = initial, .cases = cases, .effects = fx, .globals = globals, .cursors = cursors, .old = sums };
    try @import("proof_globals.zig").strengthen(funcs, memories, context, globals, r.use_prior);
    try @import("proof_pages.zig").strengthen(funcs, memories, context, r.use_prior);
    try @import("proof_capacity.zig").strengthen(funcs, memories, context, globals, r.use_prior);
    context.totals = try @import("proof_totals.zig").infer(funcs, memories, context, r);
    var relative_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer relative_arena.deinit();
    // Loop displacements refine raw addresses too. Computing them must
    // not depend on whether a module defines a typed view or an allocator.
    if (memories.len != 0) {
        const Relative = @import("proof_dataflow.zig").Relative;
        const facts = try relative_arena.allocator().alloc([]Relative, funcs.len);
        for (facts, fx) |*row, effect| {
            row.* = try relative_arena.allocator().alloc(Relative, if (effect.ssa) |s| s.size else 0);
            @memset(row.*, .{});
        }
        context.relative = facts;
    }
    for (funcs, 0..) |d, i| {
        starts[i] = r.sites.items.len;
        var ctx = context;
        ctx.at = i;
        ctx.calls = calls;
        if (d.lowered) |body| try body.verify(r, d.name, d.locals.len, d.params.len, memories, ctx);
    }
    starts[funcs.len] = r.sites.items.len;
    // Cursor consumption can depend on the final SSA interval solution.
    try @import("proof_safety.zig").trackCursors(r, funcs, context, memories);
    try @import("proof_provenance.zig").analyze(r, funcs, memories, context, starts);
    context.relative = null;
    // Follow complete families of incoming calls across wrappers. Each
    // entry can reference expressions from previous layers, so all layers
    // share an arena until the final replay has consumed the snapshots.
    var chain = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer chain.deinit();
    const ca = chain.allocator();
    const changed = try ca.alloc(bool, funcs.len);
    for (calls, changed) |c, *dirty| dirty.* = c.complete();
    for (0..6) |depth| {
        const expanded = try ca.alloc(Calls, funcs.len);
        @memset(expanded, .{});
        const plans = try ca.alloc(ReplayPlan, funcs.len);
        @memset(plans, .{});
        for (funcs, calls, changed, 0..) |d, c, dirty, i| if (d.lowered) |body| {
            var needed = dirty and depth < 3;
            if (dirty and !needed) {
                outer: for (c.entries.items) |entry| {
                    for (entry.locals) |v| if (v.borrow != null or v.displacement != null) {
                        needed = true;
                        break :outer;
                    };
                }
            }
            for (body.code.items) |ins| {
                if (ins.op != 16 or calls[ins.arg].expected == 0) continue;
                plans[ins.arg].add(i, c, needed);
            }
        };
        for (expanded, plans) |*dest, *plan| dest.expected = plan.schedule();
        var progress = false;
        for (funcs, calls, 0..) |d, c, i| {
            const body = d.lowered orelse continue;
            var modes = [_]bool{ false, false };
            for (body.code.items) |ins| {
                if (ins.op == 16 and expanded[ins.arg].expected > 0)
                    modes[@intFromBool(plans[ins.arg].specialized(i))] = true;
            }
            for (modes, 0..) |needed, mode| {
                if (!needed) continue;
                var layer = proof.Report{ .a = ca, .use_prior = r.use_prior, .emit_queries = false };
                const specific = mode != 0;
                for (0..if (specific) c.entries.items.len else 1) |index| {
                    var ctx = context;
                    ctx.at = i;
                    if (specific) ctx.caller = &c.entries.items[index];
                    ctx.calls = expanded;
                    ctx.plans = plans;
                    try body.verify(&layer, d.name, d.locals.len, d.params.len, memories, ctx);
                }
            }
        }
        @memset(changed, false);
        for (calls, expanded, changed, plans, 0..) |*dest, candidate, *dirty, *plan, i| {
            if (!candidate.complete()) continue;
            // A partial expansion is a second complete proof opportunity.
            // Keep the previous family for deeper propagation and SMT.
            if (plan.mixed) {
                try replayFamily(r, funcs[i], memories, starts, context, i, candidate, &scratch, false);
                continue;
            }

            dirty.* = true;
            dest.* = candidate;
            progress = true;
        }
        if (!progress) break;
    }
    for (calls, 0..) |c, i| {
        try replayFamily(r, funcs[i], memories, starts, context, i, c, &scratch, true);
    }
    try @import("proof_replay.zig").stream(Calls, r, funcs, memories, starts, context, calls);
    try partitionedProofs(r, funcs, memories, starts, context);
    // Recheck the original physical obligation after all caller and
    // value refinements. Do not use a clipped end or a successful
    // access as evidence for itself. Only the declared minimum counts.
    for (r.sites.items[starts[0]..]) |*site| {
        if (site.status != .unproven or site.control_excluded or site.address_min > site.address_max) continue;
        const end = @as(u64, site.address_max) + site.offset + site.width_max;
        if (end <= @as(u64, site.initial_pages) * @import("proof_ir.zig").page_bytes) {
            site.status = .interval;
            site.query_skip = null;
        }
    }
}
