//! Numeric invariants for globals across arbitrary calls into a module.
//! Starting the ordinary summary pass at top cannot discover e.g. a pair
//! of globals whose only updates copy each other. Start with initializers
//! here, and publish only after every write preserves the candidate.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;

const Changes = struct {
    lower: u8 = 0,
    upper: u8 = 0,

    fn include(c: *Changes, hyp: *Value, incoming: Value, outer: Value) bool {
        const before = hyp.*;
        hyp.join(incoming);
        // Widen an unstable endpoint to the previously proved bound.
        // Never extrapolate the other endpoint or the known low bits.
        if (hyp.lo < before.lo) {
            c.lower += 1;
            if (c.lower >= 4) hyp.lo = outer.lo;
        }
        if (hyp.hi > before.hi) {
            c.upper += 1;
            if (c.upper >= 4) hyp.hi = outer.hi;
        }
        hyp.intersect(outer.lo, outer.hi);
        hyp.alignment = @max(hyp.zeros(), outer.zeros());
        return before.lo != hyp.lo or before.hi != hyp.hi or before.zeros() != hyp.zeros();
    }
};

pub const Entry = struct {
    active: bool,
    fixed: bool,
    seen: bool = false,
    args: []Value,
    incoming: []Value,
    changes: []Changes,

    fn init(a: std.mem.Allocator, s: anytype) !Entry {
        const fixed = s.external or s.args.len == 0;
        const changes = try a.alloc(Changes, s.args.len);
        @memset(changes, .{});
        return .{ .active = fixed, .fixed = fixed, .args = try a.dupe(Value, s.args), .incoming = try a.alloc(Value, s.args.len), .changes = changes };
    }

    pub fn observe(e: *Entry, p: *proof.State) void {
        if (e.fixed) return;
        for (e.incoming, 0..) |*v, k| {
            const x = p.atExit(p.top(e.args.len - 1 - k));
            const number = Value{ .lo = x.lo, .hi = x.hi, .alignment = x.zeros() };
            if (e.seen) v.join(number) else v.* = number;
        }
        e.seen = true;
    }

    pub fn restrict(e: Entry, locals: []Value) void {
        for (e.args, locals[0..e.args.len]) |arg, *v| {
            v.intersect(arg.lo, arg.hi);
            v.alignment = @max(v.zeros(), arg.zeros());
        }
    }

    fn advance(e: *Entry, outer: []const Value) bool {
        if (!e.seen) return false;
        e.seen = false;
        var changed = !e.active;
        for (e.args, e.incoming, e.changes, outer) |*arg, v, *c, prior| {
            if (!e.active) {
                arg.intersect(v.lo, v.hi);
                arg.alignment = @max(arg.zeros(), v.zeros());
            } else if (c.include(arg, v, prior)) changed = true;
        }
        e.active = true;
        return changed;
    }
};

pub fn strengthen(funcs: anytype, memories: anytype, base: anytype, globals: []Value, use_prior: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var writers: std.ArrayList(usize) = .empty;
    const entries = try a.alloc(Entry, funcs.len);
    for (entries, base.old) |*entry, s| entry.* = try Entry.init(a, s);
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        for (body.code.items) |ins| if (ins.op == 36 or (ins.op == 16 and !entries[ins.arg].fixed)) {
            try writers.append(a, i);
            break;
        };
    };
    if (writers.items.len == 0) return;
    const updates = @import("proof_global_update.zig");
    const preserved = try a.alloc([]const updates.Bound, funcs.len);
    for (writers.items) |i| preserved[i] = try updates.infer(a, funcs, base, i, memories, use_prior);
    const candidates = try a.dupe(Value, base.initial);
    const changes = try a.alloc(Changes, globals.len);
    @memset(changes, .{});
    const writes = try a.alloc(Value, globals.len);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (0..40) |_| {
        // Host-controlled globals already have the full initial interval.
        @memcpy(writes, base.initial);
        for (writers.items) |i| {
            if (!entries[i].active) continue;
            const d = funcs[i];
            _ = scratch.reset(.retain_capacity);
            var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
            var ctx = base;
            ctx.at = i;
            ctx.numeric = entries;
            ctx.preserved_bound = preserved[i];
            ctx.globals = candidates;
            ctx.writes = writes;
            try d.lowered.?.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
        }
        var changed = false;
        for (changes, candidates, writes, globals) |*c, *hyp, v, outer| {
            if (c.include(hyp, v, outer)) changed = true;
        }
        for (entries, base.old) |*entry, s| {
            if (entry.advance(s.args)) changed = true;
        }
        if (changed) continue;
        // Include disconnected components using the ordinary envelope.
        // Absence of an observed edge is never itself a proof.
        for (entries) |*entry| if (!entry.active) {
            entry.active = true;
            entry.fixed = true;
            changed = true;
        };
        if (changed) continue;
        for (entries, base.old) |entry, s| entry.restrict(s.args);
        for (globals, candidates) |*v, hyp| {
            v.intersect(hyp.lo, hyp.hi);
            v.alignment = @max(v.alignment, hyp.zeros());
        }
        return;
    }
}
