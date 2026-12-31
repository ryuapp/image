//! Discharge typed accesses after stack operands have been resolved.
//! Names are only report labels. A bulk operation commits its effects
//! in the interpreter after all its operands have been checked.
const std = @import("std");
const proof = @import("proof.zig");
const State = proof.State;
const Value = proof.Value;
const Expr = proof.Expr;
const TupleRow = proof.TupleRow;
const Tagged = @import("proof_values.zig").Tagged;
const Site = @import("proof_report.zig").Site;
const Ir = @import("proof_ir.zig");
const affine = @import("proof_affine.zig");
const query = @import("proof_query.zig");

pub const Access = struct {
    instruction: []const u8,
    kind: enum { scalar, bulk },
    memory: u32,
    initial_pages: u32,
    page_slack: u8 = 0,
    base: Value,
    offset: u32 = 0,
    width: Value,
};

fn tupleIn(e: *const Expr) ?*const Tagged {
    if (e.tagged) |tag| return tag;
    if (e.a) |left| if (tupleIn(left)) |tag| return tag;
    return tupleIn(e.b orelse return null);
}

// Re-evaluate an address or width under one complete entry/exit
// tuple. Keep only numeric bounds and spans valid in that row.
fn inRow(p: *State, tag: *const Tagged, row: TupleRow, e: *const Expr) !Value {
    var v = Value{ .lo = e.lo, .hi = e.hi, .alignment = e.zeros };
    if (e.op == 65) return .{ .lo = e.value, .hi = e.value };
    if (e.tagged == tag) {
        const k = std.mem.findScalar(*const Expr, tag.symbols, e) orelse return v;
        v = row.slots[k].value;
        if (v.borrow) |*b| {
            b.epoch = tag.epochs[@as(u6, @truncate(b.memory))];
            if (b.epoch != p.version(b.memory)) v.borrow = null;
        }
    } else if (Ir.Op.arithmetic(e.op)) {
        const left = try inRow(p, tag, row, e.a.?);
        const right = try inRow(p, tag, row, e.b.?);
        v = try p.binary(e.op, left, right);
        v.expr = null;
    }
    v.intersect(e.lo, e.hi);
    return v;
}

fn tupleAccess(p: *State, site: *Site, base: Value, width: Value) !bool {
    const addr = base.expr orelse return false;
    const tag = tupleIn(addr) orelse (if (width.expr) |w| tupleIn(w) else null) orelse return false;
    const mask = p.feasible(tag);
    if (mask == 0) return false;
    var live = true;
    for (tag.rows, 0..) |row, i| {
        if (mask & (@as(u16, 1) << @intCast(i)) == 0) continue;
        const ptr = try inRow(p, tag, row, addr);
        const n = if (width.expr) |w| @min(width.hi, (try inRow(p, tag, row, w)).hi) else width.hi;
        const finish = @as(u64, site.offset) + n;
        if (ptr.borrow) |b| if (b.memory == site.memory and finish <= b.bytes) continue;
        if (site.offset == 0 and addr.tagged == tag) {
            if (std.mem.findScalar(*const Expr, tag.symbols, addr)) |k| {
                const slot = row.slots[k];
                if (slot.region) |span| {
                    if (span.memory == site.memory and State.atMost(width.expr, tag.symbols[span.width])) {
                        if (ptr.borrow == null or ptr.borrow.?.memory != site.memory or slot.length != span.width)
                            live = false;
                        continue;
                    }
                }
            }
        }
        live = false;
        if (ptr.span) |s| if (s.memory == site.memory and finish <= s.bytes) continue;
        const pages = @max(site.known_pages, row.pages[site.memory]);
        if (@as(u64, @min(ptr.hi, base.hi)) + finish > @as(u64, pages) * Ir.page_bytes) return false;
    }
    site.live_allocation = live;
    site.call_contexts = tag.callers;
    return true;
}

pub fn check(p: *State, a: Access) !void {
    const instruction = a.instruction;
    const mem = a.memory;
    const pages = a.initial_pages;
    var base = a.base;
    const offset = a.offset;
    const width = a.width;
    const r = p.report;
    // A comparison may be established after the address was computed.
    // Project at the use, before recording any effect of this access.
    if (!r.collecting and base.lo != base.hi and p.guards.items.len != 0)
        affine.refineAccess(p, &base);
    const capacity = @as(u64, p.pages[mem]) * Ir.page_bytes;
    const lower_end = @as(u64, base.lo) + offset + width.lo;
    const scalar = r.use_prior and a.kind == .scalar;
    const current = p.pages[mem];
    if (scalar) p.ensure(mem, lower_end);
    if (r.collecting) {
        if (scalar) try p.remember(mem, base, @as(u64, offset) + width.lo + a.page_slack);
        return;
    }
    var site = Site{ .function = p.name, .instruction = instruction, .memory = mem, .initial_pages = pages, .known_pages = current, .address_min = base.lo, .address_max = base.hi, .width_max = width.hi, .offset = offset };
    site.congruence = affine.congruence(p, base);
    if (a.kind == .bulk) {
        site.exact_bulk = width.lo == width.hi;
        site.end_bound = affine.endBound(p, base, width);
        site.end_bound = @import("proof_totals.zig").endBound(p, base, width, site.end_bound);
    }
    if (base.borrow) |b| {
        if (b.memory == mem and b.epoch == p.version(b.memory) and (@as(u64, offset) + width.hi <= b.bytes or (offset == 0 and affine.equivalent(b.extent, width.expr)))) site.live_allocation = true;
    }
    if (site.live_allocation) {
        site.allocation_call = base.borrow.?.origin;
    } else if (affine.withinAllocation(p, mem, base, offset, width)) {
        site.live_allocation = true;
        site.allocation_call = if (base.displacement) |d| d.origin else base.borrow.?.origin;
    }
    if (base.borrow) |b| {
        site.allocation_origin = if (b.memory != mem) .other_memory else if (b.epoch != p.version(mem)) .expired else .direct;
    } else if (base.displacement) |d| {
        site.allocation_origin = if (d.memory != mem) .other_memory else if (d.epoch != p.version(mem)) .expired else .derived;
    }
    if (site.live_allocation or site.endMax() <= capacity) {
        if (!site.live_allocation and site.endMax() > @as(u64, pages) * Ir.page_bytes) site.established_pages = current;
        site.status = if (site.live_allocation) .interval else if (site.established_pages > pages) .dominated else if (base.lo == base.hi and width.lo == width.hi) .constant else .interval;
    } else if ((base.span != null and base.span.?.memory == mem and base.span.?.bytes >= @as(u64, offset) + width.hi) or p.covered(mem, base, @as(u64, offset) + width.hi)) {
        site.status = .dominated;
    } else if (a.kind == .bulk and width.span != null and width.span.?.memory == mem and
        width.span.?.bytes >= @as(u64, base.hi) + offset)
    {
        // Physical containment is symmetric in base and length.
        // Allocation ownership still belongs only to the address.
        site.status = .dominated;
    } else if (a.kind == .bulk and offset == 0 and @import("proof_totals.zig").covers(p, mem, base, width)) {
        site.status = .dominated;
    } else if (try tupleAccess(p, &site, base, width)) {
        site.status = if (site.live_allocation) .interval else .dominated;
    } else if (base.expr != null and width.expr != null) {
        for (p.ranges.items) |saved| {
            if (saved.mem != mem) continue;
            if ((offset == 0 and
                (State.atMost(base.expr, saved.base) or affine.equivalent(saved.base, base.expr)) and
                (State.atMost(width.expr, saved.width) or affine.equivalent(saved.width, width.expr))) or
                affine.contains(p, saved, base, offset, width) or
                @import("proof_inclusion.zig").contains(p, saved, base, offset, width))
            {
                site.status = .dominated;
                break;
            }
        }
        if (site.status == .unproven and @import("proof_endpoints.zig").covers(p, mem, base, offset, width))
            site.status = .dominated;
        if (r.emit_queries and site.status == .unproven) site.query = query.memory(p, &site, base.expr.?, offset, width.expr.?, capacity) catch |err| switch (err) {
            error.UnsupportedExpression => blk: {
                site.query_skip = .expression_limit;
                break :blk null;
            },
            else => return err,
        };
    } else site.query_skip = if (base.expr == null) .missing_address else .missing_width;
    if (r.emit_queries and !site.live_allocation and width.expr != null) {
        site.allocation_query = query.checkExtent(p, mem, base, offset, width.expr.?) catch |err| switch (err) {
            error.UnsupportedExpression => null,
            else => return err,
        };
    }
    try r.sites.append(r.a, site);
    // Do not use the destination of a bulk copy to justify its source.
    if (scalar) try p.remember(mem, base, @as(u64, offset) + width.lo + a.page_slack);
}
