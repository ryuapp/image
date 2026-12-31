//! Project values, borrowed extents and stored fields across function boundaries.
const std = @import("std");
const proof = @import("proof.zig");
const Value = proof.Value;
const A = std.mem.Allocator;
const umax = std.math.maxInt(u32);
const capacity = @import("inference_capacity.zig");
const roomAfter = capacity.roomAfter;
const mergeLocal = @import("proof_loop_state.zig").mergeLocal;
const Cell = proof.State.Cell;
const AllocationCall = @import("proof_values.zig").AllocationCall;

const Descriptors = @import("proof_descriptors.zig");

// Only keep global facts that hold for every incoming (or outgoing)
// edge. Expression nodes belong to a single invocation of the analyzer.
pub const Cells = std.AutoHashMapUnmanaged(u32, Value);
pub fn transferRefined(p: *proof.State, x: Value) Value {
    var v = x.summary();
    // Keep the guaranteed prefix even if the exact residual depends on
    // a private value that cannot be named by the receiving function.
    if (x.expr) |addr| if (addr.op != 65) {
        for (p.ranges.items) |r| {
            if (v.span) |span| if (span.memory != r.mem) continue;
            if (addr.size == 1 and r.base.size == 1) continue;
            const rest = Affine.physicalSuffix(p, r, addr) orelse continue;
            const bytes = rest.lower(p);
            if (bytes != 0 and (v.span == null or bytes > v.span.?.bytes))
                v.span = .{ .memory = r.mem, .bytes = bytes };
        }
    };
    if (x.borrow) |b| if (b.epoch == p.version(b.memory)) {
        v.borrow = .{ .memory = b.memory, .epoch = 0, .bytes = b.bytes, .origin = b.origin };
    };
    if (x.nonzero_borrow) |b| if (b.epoch == p.version(b.memory)) {
        // The conditional bound survives summary transfer, but its
        // expression belongs to this invocation's scratch allocator.
        v.nonzero_borrow = .{ .memory = b.memory, .epoch = 0, .bytes = b.bytes, .origin = b.origin };
    };
    return v;
}
pub fn unionValues(v: *Value, x: Value) void {
    v.nonzero_borrow = Value.nonzeroBorrow(v.*, x);
    v.borrow = Value.commonBorrow(v.borrow, x.borrow, .identity);
    v.join(x);
}
// Join address and capacity together, before joining their bounds.
// A large address may occur only on the edge with a larger memory.
pub fn capacityJoin(v: *Value, x: Value, left: []const u32, right: []const u32, comptime local: bool) void {
    const before = v.*;
    if (local) mergeLocal(v, x) else unionValues(v, x);
    if (before.hi == x.hi and before.span == null and x.span == null) return;
    var best: u64 = 0;
    for (left, right, 0..) |l, r, mem| {
        var a = roomAfter(l, before.hi);
        var b = roomAfter(r, x.hi);
        if (before.span) |span| if (span.memory == mem) {
            a = @max(a, span.bytes + 1);
        };
        if (x.span) |span| if (span.memory == mem) {
            b = @max(b, span.bytes + 1);
        };
        const shared = @min(a, b);
        const plain = roomAfter(@min(l, r), v.hi);
        if (shared > plain and shared - plain > best) {
            best = shared - plain;
            v.span = .{ .memory = @intCast(mem), .bytes = shared - 1 };
        }
    }
}
// A summary retains the minimum capacity common to all invocations.
// A rebound expression may also name the exact size in this invocation.
// ScalarExpr.operand has already filtered out expired borrows. Keep
// both facts only when they concern the same address in the same memory.
pub fn refineBorrow(summary: *Value, actual: Value) void {
    const current = actual.borrow orelse return;
    if (summary.borrow) |*saved| {
        if (saved.memory != current.memory) return;
        saved.bytes = @max(saved.bytes, current.bytes);
        if (saved.extent == null) saved.extent = current.extent;
    } else summary.borrow = current;
}

// Only immutable indices cross the summary boundary. Reconstruct the
// extent after all globals have been installed in the new invocation.
const GlobalValue = struct {
    value: Value,
    length: ?ScalarExpr,
    binding: ?ScalarExpr = null,

    // An immutable expression over actual arguments can be rebound after
    // the callee's writes. Do not read any other cell while installing
    // the summary or depend on the iteration order of the global map.
    pub fn bind(self: *const GlobalValue, p: *proof.State, args: []const Value) !Value {
        var v = self.value;
        if (v.borrow) |*b| b.epoch = p.version(b.memory);
        if (v.nonzero_borrow) |*b| b.epoch = p.version(b.memory);
        const expr = self.binding orelse return v;
        for (expr.terms[0..expr.n]) |t| if (t.op == 32 and t.arg >= args.len) return v;
        const actual = try expr.evaluate(p, args, &.{}, &.{}, true);
        v.expr = actual.expr;
        v.intersect(actual.lo, actual.hi);
        v.alignment = @max(v.alignment, actual.zeros());
        if (actual.span) |span| if (v.span == null or (v.span.?.memory == span.memory and v.span.?.bytes < span.bytes)) {
            v.span = span;
        };
        refineBorrow(&v, actual);
        v.displacement = actual.displacement;
        v.lower = actual.lower;
        return v;
    }

    fn merge(self: *GlobalValue, incoming: GlobalValue) void {
        unionValues(&self.value, incoming.value);
        if (!std.meta.eql(self.binding, incoming.binding)) self.binding = null;
        if (!std.meta.eql(self.length, incoming.length)) self.length = null;
    }
};
pub const GlobalSummary = std.AutoHashMapUnmanaged(u32, GlobalValue);
fn globalValue(view: *proof.State.Snapshot, args: []const Value, raw: Value) GlobalValue {
    const p = view.state;
    const refined = view.refine(raw);
    const v = transferRefined(p, refined);
    var out = GlobalValue{ .value = v, .length = null };
    if (raw.expr) |e| if (e.op != 65) {
        out.binding = ScalarExpr.capture(args, e);
    };
    out.length = Projected.live(p, args, refined, &out.value);
    return out;
}
pub fn mergeGlobals(a: A, cells: *GlobalSummary, p: *proof.State, first: bool, args: []const Value) !void {
    var view = proof.State.Snapshot{ .state = p };
    if (first) {
        var it = p.globals.iterator();
        while (it.next()) |e| {
            const entry = globalValue(&view, args, e.value_ptr.*);
            const x = entry.value;
            if (entry.binding != null or x.lo != 0 or x.hi != umax or x.span != null or x.borrow != null or x.nonzero_borrow != null or x.nonzero_span != null or x.alignment != 0)
                try cells.put(a, e.key_ptr.*, entry);
        }
    } else {
        var it = cells.iterator();
        while (it.next()) |e| {
            const x = globalValue(&view, args, p.globals.get(e.key_ptr.*) orelse .{});
            e.value_ptr.merge(x);
        }
    }
}
pub fn applyGlobals(p: *proof.State, cells: *const GlobalSummary, args: []const Value, globals: []const Value) !void {
    var it = cells.iterator();
    while (it.next()) |e| {
        const j = e.key_ptr.*;
        const v = try e.value_ptr.bind(p, args);
        // Entries that survived the write mask still refer to the very
        // same caller symbol. Keep its extent and epoch across read-only calls.
        if (p.globals.getPtr(j)) |old| {
            if (old.expr == null) old.expr = v.expr;
            old.intersect(v.lo, v.hi);
            old.alignment = @max(old.alignment, v.alignment);
            if (v.span) |span| if (old.span == null or (old.span.?.memory == span.memory and old.span.?.bytes < span.bytes)) {
                old.span = span;
            };
            if (old.borrow == null or old.borrow.?.epoch != p.version(old.borrow.?.memory)) old.borrow = v.borrow;
            continue;
        }
        if (v.expr != null or v.lo != 0 or v.hi != umax or v.span != null or v.borrow != null or v.nonzero_borrow != null or v.nonzero_span != null or v.alignment != 0) try p.globals.put(p.report.a, e.key_ptr.*, v);
    }
    it = cells.iterator();
    while (it.next()) |e| {
        const binding = e.value_ptr.length orelse continue;
        var b = e.value_ptr.value.borrow orelse continue;
        const len = try binding.bindBoundary(p, args, globals);
        const v = p.globals.getPtr(e.key_ptr.*) orelse continue;
        b.epoch = p.version(b.memory);
        b.extent = len.expr;
        b.bytes = @max(b.bytes, len.lo);
        v.borrow = b;
    }
}
// Serialize expressions over parameters, literals and locations known at the boundary.
// Scratch symbols (loads, unknown calls, loop values) never escape a body.
pub const ScalarExpr = struct {
    const Term = struct { op: u16, arg: u32 = 0 };
    terms: [25]Term = @splat(.{ .op = 0 }),
    n: usize = 0,
    pub fn capture(params: []const Value, expr: ?*const proof.Expr) ?ScalarExpr {
        var out = ScalarExpr{};
        if (!out.walk(params, expr orelse return null, null, null)) return null;
        return out;
    }
    fn captureBoundary(p: *proof.State, args: []const Value, x: *const proof.Expr) ?ScalarExpr {
        if (capture(args, x)) |simple| return simple;
        var out = ScalarExpr{};
        if (!out.walk(args, x, p, null)) return null;
        return out;
    }
    fn walk(e: *ScalarExpr, params: []const Value, x: *const proof.Expr, state: ?*proof.State, refs: ?*FieldRefs) bool {
        var remaining: usize = e.terms.len;
        return e.visit(params, x, state, refs, &remaining);
    }
    // Choices are SSA leaves in a body, but expand into trees here.
    // Bound visits before descent, including a shared or deeply nested arm.
    fn visit(e: *ScalarExpr, params: []const Value, x: *const proof.Expr, state: ?*proof.State, refs: ?*FieldRefs, remaining: *usize) bool {
        if (remaining.* == 0) return false;
        remaining.* -= 1;
        const term: Term = blk: {
            for (params, 0..) |v, i| if (proof.State.same(v.expr, x)) break :blk .{ .op = 32, .arg = @intCast(i) };
            if (x.op == 65) break :blk .{ .op = 65, .arg = x.value };
            if (state) |p| {
                // An expression can outlive the cell it came from. Only bind
                // globals that still contain it at this exact boundary.
                var it = p.globals.iterator();
                var cell: ?u32 = null;
                while (it.next()) |entry| {
                    if (proof.State.same(entry.value_ptr.expr, x))
                        cell = @min(cell orelse umax, entry.key_ptr.*);
                }
                if (cell) |j| break :blk .{ .op = 35, .arg = j };
                if (refs) |fields| for (p.cells.items) |other| {
                    if (!proof.State.same(x, other.value.expr)) continue;
                    const key = Location.capture(p, params, other) orelse continue;
                    if (fields.intern(key)) |k| break :blk .{ .op = 40, .arg = k };
                };
            }
            if (x.choice) |c| {
                if (!e.visit(params, c.yes.expr orelse return false, state, refs, remaining) or
                    !e.visit(params, c.no.expr orelse return false, state, refs, remaining) or
                    !e.visit(params, c.condition, state, refs, remaining)) return false;
                break :blk .{ .op = 27 };
            }
            if ((x.op < 106 or x.op > 118) and (x.op < 70 or x.op > 79) and x.op != proof.min_u and x.op != proof.max_u) return false;
            if (!e.visit(params, x.a orelse return false, state, refs, remaining) or !e.visit(params, x.b orelse return false, state, refs, remaining)) return false;
            break :blk .{ .op = x.op };
        };
        if (e.n == e.terms.len) return false;
        e.terms[e.n] = term;
        e.n += 1;
        return true;
    }
    pub fn bindBoundary(e: ScalarExpr, p: *proof.State, args: []const Value, globals: []const Value) !Value {
        return e.bind(p, args, globals, &.{});
    }
    pub fn bind(e: ScalarExpr, p: *proof.State, args: []const Value, globals: []const Value, fields: []const Value) !Value {
        return e.evaluate(p, args, globals, fields, false);
    }
    // A return expression is evaluated after applying the callee's
    // rewinds. Never retag a caller's stale extent with a new epoch.
    fn operand(p: *proof.State, x: Value, comptime address: bool) Value {
        var v = Value{ .expr = x.expr, .lo = x.lo, .hi = x.hi, .alignment = x.zeros() };
        if (address) {
            v.span = x.span;
            v.nonzero_span = x.nonzero_span;
            if (x.borrow) |b| if (b.epoch == p.version(b.memory)) {
                v.borrow = b;
            };
            if (x.nonzero_borrow) |b| if (b.epoch == p.version(b.memory)) {
                v.nonzero_borrow = b;
            };
            if (x.displacement) |d| if (d.epoch == p.version(d.memory)) {
                v.displacement = d;
            };
        }
        return v;
    }
    pub fn evaluate(e: ScalarExpr, p: *proof.State, args: []const Value, globals: []const Value, fields: []const Value, comptime address: bool) !Value {
        var stack: [25]Value = undefined;
        var n: usize = 0;
        for (e.terms[0..e.n]) |term| {
            const x = switch (term.op) {
                32 => operand(p, args[term.arg], address),
                35 => operand(p, try p.readGlobal(term.arg, globals[term.arg]), address),
                40 => operand(p, fields[term.arg], address),
                65 => try p.literal(term.arg),
                27 => blk: {
                    n -= 3;
                    break :blk try p.select(stack[n], stack[n + 1], stack[n + 2]);
                },
                proof.min_u, proof.max_u => blk: {
                    n -= 2;
                    const test_value = try p.binary(if (term.op == proof.min_u) 73 else 75, stack[n], stack[n + 1]);
                    break :blk try p.select(stack[n], stack[n + 1], test_value);
                },
                else => blk: {
                    n -= 2;
                    break :blk try p.binary(term.op, stack[n], stack[n + 1]);
                },
            };
            stack[n] = x;
            n += 1;
        }
        return stack[0];
    }
};
// Summaries name memory locations by stable indices, never by an Expr
// allocated in the caller's scratch arena. An absolute address includes
// the static instruction offset, which does not wrap in memory32.
const Location = struct {
    memory: u32,
    base: union(enum) { absolute, param: usize, global: u32 },
    offset: u32,
    width: u32,

    pub fn capture(p: *proof.State, args: []const Value, c: Cell) ?Location {
        var key = Location{ .memory = c.mem, .base = .absolute, .offset = c.offset, .width = c.width };
        if (c.base.lo == c.base.hi) {
            key.offset = std.math.add(u32, c.base.lo, c.offset) catch return null;
            return key;
        }
        const address = Cell.address(c.base, c.offset);
        if (address.base == null) return null;
        key.offset = address.offset;
        for (args, 0..) |arg, i| if (proof.State.same(address.base, arg.expr)) {
            key.base = .{ .param = i };
            return key;
        };
        var it = p.globals.iterator();
        var idx: ?u32 = null;
        while (it.next()) |g| if (proof.State.same(address.base, g.value_ptr.expr)) {
            idx = @min(idx orelse umax, g.key_ptr.*);
        };
        key.base = .{ .global = idx orelse return null };
        return key;
    }

    fn resolve(key: Location, p: *proof.State, args: []const Value, globals: []const Value) !Value {
        return switch (key.base) {
            .absolute => try p.literal(0),
            .param => |i| if (i < args.len) args[i] else Value{},
            .global => |j| try p.readGlobal(j, globals[j]),
        };
    }
};
// Stored descriptors can use several fields to encode a byte extent.
// Slots are local to one expression and never depend on the order of the
// caller's cell cache. A missing or overwritten field invalidates the recipe.
pub const FieldRefs = struct {
    keys: [4]?Location = @splat(null),
    // A snapshot can name a field only if its value is still in the
    // cache at this boundary. An intervening write invalidates the name.
    pub fn capture(self: *FieldRefs, p: *proof.State, args: []const Value, x: *const proof.Expr) ?ScalarExpr {
        if (ScalarExpr.captureBoundary(p, args, x)) |plain| return plain;
        var expression = ScalarExpr{};
        if (!expression.walk(args, x, p, self)) return null;
        return expression;
    }

    // Reference the current bytes without claiming any physical capacity.
    // The key must be common to all incoming edges or all normal returns.
    pub fn bind(self: *const FieldRefs, p: *proof.State, args: []const Value, globals: []const Value, out: *[4]Value) ![]const Value {
        for (self.keys, 0..) |entry, i| {
            const key = entry orelse return out[0..i];
            const addr = try key.resolve(p, args, globals);
            out[i] = try p.loadInt(key.memory, addr, key.offset, .{ .width = key.width, .signed = false });
        }
        return out;
    }
    fn intern(self: *FieldRefs, key: Location) ?u32 {
        for (&self.keys, 0..) |*slot, i| {
            if (slot.*) |old| {
                if (!std.meta.eql(old, key)) continue;
            } else slot.* = key;
            return @intCast(i);
        }
        return null;
    }
};
pub const Contents = struct {
    const Series = @import("proof_cells.zig").Series;
    const Field = struct {
        key: Location,
        // A table can begin after a variable-size prefix. Keep the
        // address as an expression of the immutable boundary arguments;
        // the static memarg offset stays outside memory32 arithmetic.
        computed_base: ?ScalarExpr = null,
        repetitions: u32,
        series: ?Series,
        series_length: ?ScalarExpr = null,
        info: GlobalValue,
        refs: FieldRefs = .{},

        fn address(field: *const Field, p: *proof.State, args: []const Value, globals: []const Value) !Value {
            if (field.computed_base) |base| return base.bindBoundary(p, args, globals);
            return field.key.resolve(p, args, globals);
        }
    };
    fields: []Field = &.{},

    pub fn observe(self: *Contents, a: A, p: *proof.State, args: []const Value, first: bool) !void {
        if (!first and self.fields.len == 0) return;
        var view = proof.State.Snapshot{ .state = p };
        var known: [proof.State.cell_limit]Field = undefined;
        var n: usize = 0;
        for (p.cells.items) |cell| {
            var computed: ?ScalarExpr = null;
            const key = Location.capture(p, args, cell) orelse blk: {
                if (cell.series == null) continue;
                computed = ScalarExpr.capture(args, cell.base.expr) orelse continue;
                break :blk Location{ .memory = cell.mem, .base = .absolute, .offset = cell.offset, .width = cell.width };
            };
            const info = globalValue(&view, args, cell.value);
            var item = Field{ .key = key, .computed_base = computed, .repetitions = cell.repetitions, .series = cell.series, .info = info };
            if (cell.length != null) item.series_length = ScalarExpr.capture(args, cell.length);
            if (info.value.borrow != null and cell.value.borrow != null and info.length == null) {
                if (cell.value.borrow.?.extent) |extent| {
                    var expression = ScalarExpr{};
                    if (expression.walk(args, extent, p, &item.refs))
                        item.info.length = expression
                    else
                        item.refs = .{};
                }
            }
            known[n] = item;
            n += 1;
        }
        if (first) {
            self.fields = try a.dupe(Field, known[0..n]);
            return;
        }
        var kept: usize = 0;
        for (self.fields) |*old| {
            for (known[0..n]) |new| {
                if (!std.meta.eql(old.key, new.key) or !std.meta.eql(old.computed_base, new.computed_base)) continue;
                old.repetitions = @min(old.repetitions, new.repetitions);
                old.series = Series.common(old.series, new.series);
                if (old.series == null or !std.meta.eql(old.series_length, new.series_length)) old.series_length = null;
                old.info.merge(new.info);
                if (old.info.length == null or !std.meta.eql(old.refs, new.refs)) {
                    old.info.length = null;
                    old.refs = .{};
                }
                self.fields[kept] = old.*;
                kept += 1;
                break;
            }
        }
        self.fields = self.fields[0..kept];
    }

    fn find(p: *proof.State, key: Location, addr: Value) ?usize {
        for (p.cells.items, 0..) |cell, i| {
            if (cell.mem == key.memory and cell.width == key.width and cell.matches(addr, key.offset)) return i;
        }
        return null;
    }
    pub fn apply(self: Contents, p: *proof.State, args: []const Value, globals: []const Value) !void {
        const start = p.cells.items.len;
        for (self.fields) |field| {
            if (p.cells.items.len >= proof.State.cell_limit) break;
            const key = field.key;
            const addr = try field.address(p, args, globals);
            if (find(p, key, addr) != null) continue;
            const v = try field.info.bind(p, args);
            const index = p.cells.items.len;
            _ = try p.retainCell(key.memory, addr, key.offset, key.width, v);
            if (index < p.cells.items.len) {
                p.cells.items[index].repetitions = field.repetitions;
                p.cells.items[index].series = field.series;
                if (field.series_length) |len| {
                    const count = try len.bindBoundary(p, args, globals);
                    p.cells.items[index].length = count.expr;
                }
            }
        }
        // Resolve lengths only after their sibling fields have been bound.
        for (self.fields) |field| {
            if (field.info.value.borrow == null) continue;
            const addr = try field.address(p, args, globals);
            const i = find(p, field.key, addr) orelse continue;
            if (i < start) continue;
            const binding = field.info.length orelse continue;
            var fields: [4]Value = undefined;
            var count: usize = 0;
            for (field.refs.keys) |maybe_key| {
                const key = maybe_key orelse break;
                const base = try key.resolve(p, args, globals);
                const slot = find(p, key, base) orelse break;
                fields[count] = p.cells.items[slot].value;
                count += 1;
            }
            if (count < fields.len and field.refs.keys[count] != null) continue;
            const len = try binding.bind(p, args, globals, fields[0..count]);
            var b = field.info.value.borrow.?;
            b.epoch = p.version(b.memory);
            b.extent = len.expr;
            b.bytes = @max(b.bytes, len.lo);
            p.cells.items[i].value.borrow = b;
        }
    }
};

const Affine = @import("proof_affine.zig");

// A summary owns its terms. Only immutable formal indices and constants
// cross the invocation boundary, never pointers to the caller's graph.
pub const Projected = struct {
    mem: u32,
    width: ScalarExpr,

    fn encode(args: []const Value, f: Affine) ?ScalarExpr {
        var out = ScalarExpr{};
        for (args, 0..) |arg, i| {
            if (f.matches(arg.expr orelse continue)) {
                out.terms[0] = .{ .op = 32, .arg = @intCast(i) };
                out.n = 1;
                return out;
            }
        }
        for (f.terms[0..f.count]) |t| {
            if (t.coefficient == 0) continue;
            const join = out.n != 0;
            if (!out.walk(args, t.atom, null, null)) return null;
            if (out.n + 3 > out.terms.len) return null;
            if (t.coefficient != 1) {
                out.terms[out.n] = .{ .op = 65, .arg = t.coefficient };
                out.terms[out.n + 1] = .{ .op = 108 };
                out.n += 2;
            }
            if (join) {
                out.terms[out.n] = .{ .op = 106 };
                out.n += 1;
            }
        }
        if (out.n == 0 or f.constant != 0) {
            if (out.n + 2 > out.terms.len) return null;
            out.terms[out.n] = .{ .op = 65, .arg = f.constant };
            out.n += 1;
            if (out.n > 1) {
                out.terms[out.n] = .{ .op = 106 };
                out.n += 1;
            }
        }
        return out;
    }

    // Return values may be the only names for the factors of an extent.
    // Capture them together at the return, before discarding the callee's
    // expressions. The resulting bound is physical, with no lifetime claim.
    pub fn returned(p: *proof.State, results: []const Value, value: Value) ?Projected {
        if (results.len == 0) return null;
        const addr = value.expr orelse return null;
        if (value.borrow) |b| {
            if (b.epoch == p.version(b.memory)) {
                if (ScalarExpr.capture(results, b.extent)) |width|
                    return .{ .mem = b.memory, .width = width };
            }
        }
        for (p.ranges.items) |r| {
            if (!proof.State.same(addr, r.base)) continue;
            if (ScalarExpr.capture(results, r.width)) |width|
                return .{ .mem = r.mem, .width = width };
        }
        return physical(p, results, value);
    }

    pub fn physical(p: *proof.State, args: []const Value, value: Value) ?Projected {
        const addr = value.expr orelse return null;
        if (addr.op == 65) return null;
        for (p.ranges.items) |r| {
            if (addr.size == 1 and r.base.size == 1 and !proof.State.same(addr, r.base)) continue;
            const rest = Affine.physicalSuffix(p, r, addr) orelse continue;
            const width = encode(args, rest) orelse continue;
            if (width.n == 1 and width.terms[0].op == 65 and width.terms[0].arg == 0) continue;
            return .{ .mem = r.mem, .width = width };
        }
        return null;
    }

    pub fn live(p: *proof.State, args: []const Value, value: Value, out: *Value) ?ScalarExpr {
        if (out.borrow != null) if (value.borrow.?.extent) |size| {
            if (ScalarExpr.captureBoundary(p, args, size)) |e| return e;
        };
        const rest = Affine.liveSuffix(p, value) orelse return null;
        const mem = value.displacement.?.memory;
        if (out.borrow) |b| if (b.memory != mem) return null;
        const bytes = rest.lower(p);
        if (out.borrow == null or out.borrow.?.bytes < bytes)
            out.borrow = .{ .memory = mem, .bytes = bytes, .epoch = 0, .origin = value.displacement.?.origin };
        return encode(args, rest);
    }
};

// An interior address need not be in bounds at the call. The callee
// may narrow the dimensions before its first access. Transport only the
// identity of the size and the ordered additions, never a capacity or a
// non-wrapping assumption. Each edge must agree on the same expressions.
pub const PendingProjection = struct {
    origin: ?AllocationCall,
    memory: u32,
    extent: ScalarExpr,
    offsets: []const ScalarExpr,

    pub fn capture(a: A, p: *proof.State, args: []const Value, value: Value) !?PendingProjection {
        const root = value.displacement orelse return null;
        if (root.epoch != p.version(root.memory)) return null;
        const size = ScalarExpr.capture(args, root.extent) orelse return null;
        var offsets: [6]ScalarExpr = undefined;
        var count: usize = 0;
        var step = value.displacement;
        while (step) |d| : (step = d.previous) {
            if (count == offsets.len or d.memory != root.memory or d.epoch != root.epoch or
                !proof.State.same(d.extent, root.extent)) return null;
            offsets[count] = ScalarExpr.capture(args, d.delta) orelse return null;
            count += 1;
        }
        return .{ .origin = root.origin, .memory = root.memory, .extent = size, .offsets = try a.dupe(ScalarExpr, offsets[0..count]) };
    }

    pub fn eql(left: ?PendingProjection, right: ?PendingProjection) bool {
        return samePath(left, right) and (left == null or std.meta.eql(left.?.origin, right.?.origin));
    }

    pub fn merge(left: *?PendingProjection, right: ?PendingProjection) void {
        if (!samePath(left.*, right)) {
            left.* = null;
        } else if (left.*) |*item| {
            item.origin = AllocationCall.common(item.origin, right.?.origin);
        }
    }

    fn samePath(left: ?PendingProjection, right: ?PendingProjection) bool {
        const x = left orelse return right == null;
        const y = right orelse return false;
        if (x.memory != y.memory or !std.meta.eql(x.extent, y.extent) or x.offsets.len != y.offsets.len) return false;
        for (x.offsets, y.offsets) |i, j| if (!std.meta.eql(i, j)) return false;
        return true;
    }

    pub fn bind(self: PendingProjection, p: *proof.State, target: *Value) !void {
        const Step = @import("proof_values.zig").Displacement;
        const size = try self.extent.bindBoundary(p, p.params, &.{});
        const extent = size.expr orelse return;
        var chain: ?*const Step = null;
        var i = self.offsets.len;
        while (i != 0) {
            i -= 1;
            const offset = try self.offsets[i].bindBoundary(p, p.params, &.{});
            const delta = offset.expr orelse return;
            const node = try p.report.a.create(Step);
            node.* = .{
                .memory = self.memory,
                .origin = self.origin,
                .epoch = p.version(self.memory),
                .extent = extent,
                .delta = delta,
                .previous = chain,
                .depth = @intCast(self.offsets.len - i),
            };
            chain = node;
        }
        target.displacement = chain;
    }
};
