//! Fold large incoming families one caller invocation at a time. Only
//! Boolean evidence survives the scratch arenas. No replay observations
//! feed back into the summaries used to establish the incoming families.
const std = @import("std");
const proof = @import("proof.zig");
const Site = @import("proof_report.zig").Site;
const Context = @import("inference.zig").Context;

const Evidence = struct {
    seen: bool = false,
    physical: bool = true,
    live: bool = true,
    segment: bool = true,

    fn observe(e: *Evidence, check: Site) void {
        e.seen = true;
        e.physical = e.physical and check.status != .unproven;
        e.live = e.live and check.live_allocation;
        if (check.segment_source) |s| e.segment = e.segment and s.proven;
    }

    // These are exactly the conclusions commit can still change. Each
    // observed context can only remove candidates. An unseen site is
    // never treated as a successful proof.
    fn pending(e: Evidence, site: Site) bool {
        if (e.live and (!site.live_allocation or (site.joined_allocation and site.call_contexts == 0))) return true;
        if ((e.live or e.physical) and site.status == .unproven) return true;
        if (site.segment_source) |s| return e.segment and !s.proven;
        return false;
    }

    fn commit(e: Evidence, site: *Site, count: usize) void {
        if (!e.seen) return;
        if (e.live and site.joined_allocation and site.call_contexts == 0) site.call_contexts = count;
        if (e.live and !site.live_allocation) {
            site.live_allocation = true;
            site.call_contexts = count;
        }
        if ((e.physical or e.live) and site.status == .unproven) {
            site.status = .dominated;
            site.call_contexts = count;
            site.query = null;
        }
        if (site.segment_source) |*s| if (!s.proven and e.segment) {
            s.proven = true;
            s.call_contexts = count;
        };
    }
};

pub fn needsReplay(sites: []const Site) bool {
    for (sites) |site| if ((Evidence{}).pending(site)) return true;
    return false;
}

const Plan = struct {
    expected: usize = 0,
    observed: usize = 0,
    reached: usize = 0,
    enabled: bool = false,
};

pub fn stream(comptime Calls: type, r: *proof.Report, funcs: anytype, memories: anytype, starts: []const usize, context: Context, calls: []const Calls) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plans = try a.alloc(Plan, funcs.len);
    @memset(plans, .{});
    for (funcs, calls) |d, family| {
        const body = d.lowered orelse continue;
        const count = if (family.complete()) family.entries.items.len else 1;
        for (body.code.items) |ins| if (ins.op == 16) {
            plans[ins.arg].expected += count;
        };
    }
    for (plans, funcs, 0..) |*plan, d, i| {
        const body = d.lowered orelse continue;
        if (context.old[i].external or plan.expected <= Calls.limit) continue;
        // Limit work, never truncate an incoming family.
        if (plan.expected > 256 or body.code.items.len > 131072 / plan.expected) continue;
        for (r.sites.items[starts[i]..starts[i + 1]]) |site| {
            if (site.status == .unproven or (!site.live_allocation and site.allocation_origin != .none) or
                (site.segment_source != null and !site.segment_source.?.proven))
            {
                plan.enabled = true;
                break;
            }
        }
    }

    const facts = try a.alloc(Evidence, r.sites.items.len);
    @memset(facts, .{});
    const batch = try a.alloc(Calls, funcs.len);
    const visited = try a.alloc(bool, r.sites.items.len);
    var source = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer source.deinit();
    var target = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer target.deinit();
    for (funcs, calls, 0..) |d, family, i| {
        const body = d.lowered orelse continue;
        for (body.code.items) |ins| {
            if (ins.op == 16 and plans[ins.arg].enabled) break;
        } else continue;
        const specific = family.complete();
        for (0..if (specific) family.entries.items.len else 1) |index| {
            _ = source.reset(.retain_capacity);
            @memset(batch, .{});
            var active = false;
            for (body.code.items) |ins| if (ins.op == 16 and plans[ins.arg].enabled) {
                batch[ins.arg].transient = true;
                batch[ins.arg].expected += 1;
                active = true;
            };
            if (!active) break;
            var layer = proof.Report{ .a = source.allocator(), .use_prior = r.use_prior, .emit_queries = false };
            var ctx = context;
            ctx.at = i;
            ctx.calls = batch;
            if (specific) ctx.caller = &family.entries.items[index];
            try body.verify(&layer, d.name, d.locals.len, d.params.len, memories, ctx);
            for (batch, plans, 0..) |incoming, *plan, j| {
                if (!incoming.transient or !plan.enabled) continue;
                const count = incoming.entries.items.len;
                if (incoming.expected == 0 or count + incoming.unreachable_edges != incoming.expected) {
                    plan.enabled = false;
                    continue;
                }
                plan.observed += incoming.expected;
                plan.reached += count;
                const callee = funcs[j];
                const evidence = facts[starts[j]..starts[j + 1]];
                const mask = visited[0..evidence.len];
                for (incoming.entries.items) |*entry| {
                    _ = target.reset(.retain_capacity);
                    var result = proof.Report{ .a = target.allocator(), .use_prior = r.use_prior, .emit_queries = false };
                    var inner = context;
                    inner.at = j;
                    inner.caller = entry;
                    inner.visited = mask;
                    @memset(mask, true);
                    try callee.lowered.?.verify(&result, callee.name, callee.locals.len, callee.params.len, memories, inner);
                    if (result.sites.items.len != evidence.len) return error.InvalidBlock;
                    for (evidence, mask, result.sites.items) |*e, seen, check| if (seen) {
                        e.observe(check);
                    };
                    // No evidence from an incomplete family is published.
                    // Abandon it only if no remaining caller can alter
                    // the report, including segment and joined witnesses.
                    for (evidence, r.sites.items[starts[j]..starts[j + 1]]) |e, site| {
                        if (e.pending(site)) break;
                    } else {
                        plan.enabled = false;
                        break;
                    }
                }
            }
        }
    }
    for (plans, 0..) |plan, i| {
        if (!plan.enabled or plan.expected != plan.observed or plan.reached == 0) continue;
        for (starts[i]..starts[i + 1]) |k| facts[k].commit(&r.sites.items[k], plan.reached);
    }
}
