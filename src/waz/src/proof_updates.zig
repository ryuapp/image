//! Express a private global's final value using its incoming value,
//! immutable arguments and (for single-result calls) the return value.
//! Only recipes common to every normal exit survive. These are numeric
//! equalities and never transfer an allocation or its lifetime.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const State = proof.State;
const Scalar = @import("inference.zig").ScalarExpr;
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const Updates = @This();
const limit = 8;
const Rule = struct { id: u32, expr: Scalar };
const Bound = @import("proof_inclusion.zig").Bound;
rules: []Rule = &.{},
bounds: []Bound = &.{},

pub const Inputs = struct {
    const Slot = struct { id: u32, value: Value };
    slots: [limit]Slot = undefined,
    n: usize = 0,

    pub fn capture(self: *Inputs, p: *State, code: []const Inst, globals: []const Value) !void {
        if (p.params.len > 24) return;
        for (code) |ins| {
            if (ins.op != 36) continue;
            for (self.slots[0..self.n]) |old| {
                if (old.id == ins.arg) break;
            } else {
                if (self.n == limit) break;
                self.slots[self.n] = .{ .id = ins.arg, .value = try p.readGlobal(ins.arg, globals[ins.arg]) };
                self.n += 1;
            }
        }
    }
};

pub fn observe(self: *Updates, a: A, p: *State, inputs: Inputs, ret: Value, first: bool) !void {
    if (inputs.n == 0 or (!first and self.rules.len == 0 and self.bounds.len == 0)) return;
    var inferred: [limit]Bound = undefined;
    var used: usize = 0;
    for (inputs.slots[0..inputs.n]) |slot| {
        const out = p.globals.get(slot.id) orelse continue;
        var relation = Bound.infer(p, slot.id, slot.value, out, ret);
        if (!first) {
            for (self.bounds) |prior| {
                if (prior.global != slot.id) continue;
                relation.monotone = relation.monotone and prior.monotone;
                relation.widths &= prior.widths;
                break;
            } else continue;
        }
        if (!relation.monotone and relation.widths == 0) continue;
        inferred[used] = relation;
        used += 1;
    }
    if (first) {
        self.bounds = try a.dupe(Bound, inferred[0..used]);
    } else {
        self.bounds.len = used;
        @memcpy(self.bounds, inferred[0..used]);
    }
    var args: [26]Value = undefined;
    const n = p.params.len;
    @memcpy(args[0..n], p.params);
    args[n + 1] = ret;
    var found: [limit]Rule = undefined;
    var count: usize = 0;
    for (inputs.slots[0..inputs.n]) |slot| {
        const out = p.globals.get(slot.id) orelse continue;
        if (State.same(out.expr, slot.value.expr)) continue;
        args[n] = slot.value;
        const expr = Scalar.capture(args[0 .. n + 2], out.expr) orelse continue;
        for (expr.terms[0..expr.n]) |term| {
            if (term.op == 32 and term.arg >= n) break;
        } else continue;
        const rule = Rule{ .id = slot.id, .expr = expr };
        if (!first) {
            for (self.rules) |existing| {
                if (std.meta.eql(rule, existing)) break;
            } else continue;
        }
        found[count] = rule;
        count += 1;
    }
    if (first) {
        self.rules = try a.dupe(Rule, found[0..count]);
    } else {
        self.rules.len = count;
        @memcpy(self.rules, found[0..count]);
    }
}

pub fn eql(self: Updates, other: Updates) bool {
    if (self.rules.len != other.rules.len or self.bounds.len != other.bounds.len) return false;
    for (self.bounds, other.bounds) |x, y| if (!std.meta.eql(x, y)) return false;
    for (self.rules, other.rules) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

pub const Previous = [2 * limit]Value;
pub fn snapshot(self: Updates, p: *State, globals: []const Value, previous: *Previous) !void {
    for (self.rules, 0..) |rule, i| previous[i] = try p.readGlobal(rule.id, globals[rule.id]);
    for (self.bounds, 0..) |b, i| previous[limit + i] = try p.readGlobal(b.global, globals[b.global]);
}

pub fn apply(self: Updates, p: *State, previous: *const Previous, actual: []const Value, result: Value, globals: []const Value) !void {
    const n = actual.len;
    if (n > 24) return;
    var args: [26]Value = undefined;
    @memcpy(args[0..n], actual);
    args[n + 1] = result;
    for (self.rules, 0..) |rule, i| {
        args[n] = previous[i];
        const derived = try rule.expr.evaluate(p, args[0 .. n + 2], &.{}, &.{}, true);
        if (derived.expr == null and derived.span == null) continue;
        const slot = try p.globals.getOrPut(p.report.a, rule.id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        const v = slot.value_ptr;
        // A guard or a returned alias may already name this output.
        // Keep that SSA identity and connect it to the reconstructed
        // expression instead of detaching earlier constraints.
        if (derived.expr) |e| {
            if (v.expr != null) {
                if (!State.same(v.expr, e)) try p.assume(try p.binary(70, v.*, derived), true);
            } else v.expr = e;
        }
        if (derived.span) |span| {
            if (v.span == null or (v.span.?.memory == span.memory and v.span.?.bytes < span.bytes))
                v.span = span;
        }
        v.intersect(derived.lo, derived.hi);
        v.alignment = @max(v.zeros(), derived.zeros());
        v.lower = derived.lower;
    }
    for (self.bounds, 0..) |b, i| try b.apply(p, previous[limit + i], result, actual, globals);
}
