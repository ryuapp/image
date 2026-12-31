//! Loop bounds for private global counters updated by callees.
//! Only exact modular translations common to all normal exits count.
//! No callee identity or application-specific convention is required.
const std = @import("std");
const proof = @import("proof.zig");
const inference = @import("inference.zig");
const Inst = @import("stack_ir.zig").Inst;
const Counter = @This();
const max = std.math.maxInt(u32);

const Header = struct { id: u32, lo: u32, hi: u32 };
headers: [16]Header = undefined,
count: usize = 0,
trips: ?u32 = null,

fn translation(ctx: inference.Context, callee: u32, id: u32) ?i32 {
    const summary = &ctx.old[callee];
    if (!summary.has_exit) return null;
    for (summary.updates.rules) |rule| {
        if (rule.id != id or rule.expr.n != 3) continue;
        const t = &rule.expr.terms;
        const reverse = t[0].op == 65 and t[2].op == 106;
        const input = t[@intFromBool(reverse)];
        const by = t[@intFromBool(!reverse)];
        if (input.op != 32 or input.arg != summary.args.len or by.op != 65) return null;
        return switch (t[2].op) {
            106 => @bitCast(by.arg),
            107 => @bitCast(0 -% by.arg),
            else => null,
        };
    }
    return null;
}

const Change = struct { lo: i64 = 0, hi: i64 = 0 };

fn change(ctx: inference.Context, body: []const Inst, id: u32) ?Change {
    const mask = inference.globalBit(id);
    var sum = Change{};
    var depth: usize = 0;
    for (body) |ins| switch (ins.op) {
        2, 4 => depth += 1,
        3, 14 => return null,
        11 => depth -= 1,
        36 => if (ctx.aliases[ins.arg] & mask != 0) return null,
        16 => {
            if (ctx.effects[ins.arg].changes & mask == 0) continue;
            const delta = translation(ctx, ins.arg, id) orelse return null;
            // A top-level instruction dominates the sole tail branch.
            // Nested calls can execute at most once per visit.
            sum.lo += if (depth == 0) delta else @min(delta, 0);
            sum.hi += if (depth == 0) delta else @max(delta, 0);
        },
        else => {},
    };
    return sum;
}

fn minimum(body: []const Inst, id: u32) ?u32 {
    if (body.len < 4) return null;
    const tail = body[body.len - 4 ..];
    if (tail[0].op != 35 or tail[0].aux != 0 or tail[0].arg != id or tail[1].op != 65) return null;
    const limit = tail[1].arg;
    return switch (tail[2].op) {
        75 => if (limit < max) limit + 1 else null,
        79 => limit,
        else => null,
    };
}

pub fn infer(p: *proof.State, ctx: inference.Context, body: []const Inst, local_trips: ?u32) Counter {
    var result = Counter{};
    if (body.len == 0 or body.len > 2048) return result;
    const branch = body[body.len - 1];
    if (branch.op != 13 or branch.arg != 0) return result;
    var it = p.globals.iterator();
    while (it.next()) |entry| {
        if (result.count == result.headers.len) break;
        const id = entry.key_ptr.*;
        if (ctx.initial[id].lo != ctx.initial[id].hi) continue;
        const delta = change(ctx, body, id) orelse continue;
        if (delta.lo == 0 and delta.hi == 0) continue;
        const start = p.atExit(entry.value_ptr.*);
        var next = Header{ .id = id, .lo = start.lo, .hi = start.hi };
        if (delta.hi < 0) {
            const floor = minimum(body, id) orelse continue;
            next.lo = @min(start.lo, floor);
            // Only the total translation matters at the next header.
            // A wrapped decrement would invalidate the visit bound.
            if (next.lo < -delta.lo) continue;
            result.trips = @intCast((start.hi -| floor) / @as(u64, @intCast(-delta.hi)));
        } else if (delta.lo >= 0) {
            const n = local_trips orelse continue;
            const advance = @as(u64, @intCast(delta.hi)) *| n;
            if (advance > max - start.hi) continue;
            next.hi += @intCast(advance);
        } else continue;
        result.headers[result.count] = next;
        result.count += 1;
    }
    return result;
}

pub fn apply(self: *const Counter, p: *proof.State) !void {
    for (self.headers[0..self.count]) |h| {
        try p.globals.put(p.report.a, h.id, .{ .lo = h.lo, .hi = h.hi });
    }
}
