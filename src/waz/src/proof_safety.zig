//! Separate object, epoch and byte-range obligations. None of these
//! diagnostics grant permissions to the optimizer or change a proof.
const std = @import("std");
const proof = @import("proof.zig");
const StaticObject = @import("proof_report.zig").StaticObject;
const RelativeView = @import("proof_report.zig").RelativeView;
const Site = @import("proof_report.zig").Site;
const RelativeSpan = @import("proof_report.zig").RelativeSpan;
const Prefix = @import("proof_cursor_prefix.zig");
const Activation = @import("proof_activation.zig");
const Revocation = @import("proof_revocation.zig");
const Mark = @import("proof_mark.zig");
const Release = @import("proof_release.zig");

pub const Event = struct {
    function_index: usize,
    function: []const u8,
    instruction_index: usize,
    cursor: u32,
    // A forwarding call adds an obligation at the caller. The original
    // publication site is still counted and checked independently.
    forwarded_by: ?u32 = null,
    nonincreasing: bool = false,
    zero_guard: ?u32 = null,
    consumption: ?Revocation.Consumption = null,
    local_consumption: ?Mark.Witness = null,
    relocation_consumption: ?Mark.Witness = null,
    trim_consumption: ?@import("proof_trim.zig").Witness = null,
    protected_sources: []const u32 = &.{},
    relocated_tail: ?@import("proof_tail.zig").Move = null,
    slot_consumption: ?Release.Witness = null,
    certified_callers: usize = 0,
    kind: enum { allocation, restore_definition, cursor_write, fresh_restore, unknown_restore },

    pub fn singleUse(ev: Event) bool {
        return ev.consumption != null or ev.local_consumption != null or ev.relocation_consumption != null or ev.trim_consumption != null or ev.slot_consumption != null or ev.certified_callers != 0;
    }
};

pub fn trackCursors(r: *proof.Report, funcs: anytype, ctx: @import("inference.zig").Context, memories: anytype) !void {
    const start_event = r.cursor_events.items.len;
    const effects = ctx.effects;
    const cursors = ctx.cursors;
    const initial = ctx.initial;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const summaries = try a.alloc(?[]bool, cursors.len);
    @memset(summaries, null);
    const helpers = @import("proof_effect.zig");
    const limits = try a.alloc(?helpers.Limit, funcs.len);
    const restores = try a.alloc(?u32, funcs.len);
    const bounded = try a.alloc(bool, funcs.len);
    const forwards = try a.alloc(?u32, funcs.len);
    const guards = try a.alloc(?u32, funcs.len);
    @memset(guards, null);
    @memset(forwards, null);
    @memset(limits, null);
    @memset(bounded, false);
    for (funcs, limits) |d, *limit| {
        if (d.results.len != 1) continue;
        limit.* = helpers.checkedIdentity((d.lowered orelse continue).code.items, d.params.len, effects);
    }
    for (funcs, effects, 0..) |d, fx, i| {
        restores[i] = fx.restores;
        if (d.params.len != 1 or d.results.len != 0) continue;
        const body = (d.lowered orelse continue).code.items;
        if (restores[i] == null) if (helpers.guardedForward(body, effects)) |forward| {
            forwards[i] = forward.target;
            if (forward.zero_global) |id| {
                if (initial[id].lo == initial[id].hi and effects[forward.target].changes & @import("inference.zig").globalBit(id) == 0)
                    guards[i] = id;
            }
        };
        const target = helpers.boundedRestore(body, effects, limits) orelse continue;
        if (cursors[target] == 0 or initial[target].lo != initial[target].hi) continue;
        restores[i] = target;
        bounded[i] = true;
    }
    // Least fixed point seeded only by actual publications. A cycle
    // consisting entirely of forwarders supplies no evidence.
    while (true) {
        var changed = false;
        for (forwards, 0..) |callee, i| {
            const j = callee orelse continue;
            if (restores[i] != null or restores[j] == null) continue;
            restores[i] = restores[j];
            bounded[i] = bounded[j];
            if (guards[i] == null) guards[i] = guards[j];
            changed = true;
        }
        if (!changed) break;
    }
    for (funcs, effects, 0..) |d, fx, i| {
        const code = (d.lowered orelse continue).code.items;
        for (code, 0..) |ins, pc| {
            if (ins.op != 36 and ins.op != 16) continue;
            if (fx.graph) |g| if (!g.blocks[g.block_at[pc]].reachable) continue;
            const cursor = if (ins.op == 36) ins.arg else restores[ins.arg] orelse continue;
            if (cursors[cursor] == 0) continue;
            var ev = Event{ .function_index = i, .function = d.name, .instruction_index = pc, .cursor = cursor, .kind = .cursor_write };
            if (ins.op == 36) {
                if (fx.kind == .allocate and fx.global == cursor) ev.kind = .allocation;
                if (restores[i] == cursor) ev.kind = .restore_definition;
            } else {
                ev.kind = .unknown_restore;
                if (forwards[ins.arg] != null) ev.forwarded_by = ins.arg;
                ev.nonincreasing = bounded[ins.arg];
                // Include the actual edge inside a guarded wrapper. It
                // can be reached only after all of its guards passed.
                if (ev.nonincreasing) {
                    ev.zero_guard = guards[ins.arg];
                    if (forwards[i] == ins.arg) ev.zero_guard = guards[i];
                    ev.consumption = try Revocation.consumption(a, funcs, effects, initial, forwards, bounded, i, pc, cursor);
                }
                if (initial[cursor].lo == initial[cursor].hi) {
                    if (ev.nonincreasing) ev.relocated_tail = @import("proof_tail.zig").recognize(code, fx, effects, memories, pc, cursor, cursors[cursor]);
                    if (summaries[cursor] == null) {
                        const stable = try a.alloc(bool, funcs.len);
                        try Prefix.prefixes(a, funcs, effects, restores, cursor, stable);
                        summaries[cursor] = stable;
                    }
                    var reads: std.ArrayList(u32) = .empty;
                    defer reads.deinit(a);
                    if (try Prefix.fresh(a, code, fx, pc, cursor, summaries[cursor].?, &reads)) {
                        ev.kind = .fresh_restore;
                        if (ev.nonincreasing and Revocation.terminal(funcs, effects, forwards, bounded, ins.arg, cursor))
                            ev.local_consumption = try Mark.prove(a, r.a, funcs, effects, initial, cursors, i, pc, reads.items);
                    } else if (ev.relocated_tail) |move| {
                        if (move.snapshot(code, fx.ssa.?, pc, cursor)) |read| {
                            if (Revocation.terminal(funcs, effects, forwards, bounded, ins.arg, cursor))
                                ev.relocation_consumption = try Mark.prove(a, r.a, funcs, effects, initial, cursors, i, pc, &.{read});
                        }
                    } else if (ev.nonincreasing and ev.consumption == null and Revocation.terminal(funcs, effects, forwards, bounded, ins.arg, cursor)) {
                        ev.trim_consumption = try @import("proof_trim.zig").prove(a, r.a, funcs, ctx, i, pc, cursor);
                        if (ev.trim_consumption == null)
                            ev.slot_consumption = try Release.candidate(a, r.a, funcs, ctx, i, pc, cursor);
                    }
                }
            }
            try r.cursor_events.append(r.a, ev);
        }
    }
    Release.finish(funcs, ctx, r.cursor_events.items[start_event..], forwards);
}

pub const Separation = enum { empty, distinct_memory, interval, affine, relative, pinned, arena, unknown };

// Both operands of one copy are evaluated in the same state. Cross-site
// comparisons below cannot rely on this correlation.
pub fn separateCopy(p: *proof.State, dst: Site, src: Site) Separation {
    if (dst.width_max == 0) return .empty;
    if (dst.memory != src.memory and !(dst.imported_memory and src.imported_memory)) return .distinct_memory;
    if (dst.endMax() <= src.address_min or src.endMax() <= dst.address_min) return .interval;
    const affine = @import("proof_affine.zig");
    const x = p.top(2);
    const y = p.top(1);
    if (affine.separation(x.expr, y.expr)) |sep| {
        if (sep.disjoint(dst.width_max, src.width_max)) return .affine;
    }
    if (affine.disjointSpans(p, x, y, p.top(0))) return .affine;
    return .unknown;
}

pub const Counts = struct {
    reads: usize = 0,
    reads_from_initializer: usize = 0,
    writes: usize = 0,
    with_candidate_source: usize = 0,
    without_candidate: struct {
        fixed_address: usize = 0,
        indexed_base: usize = 0,
        range_reference: usize = 0,
        other: usize = 0,
    } = .{},
    within_extent: usize = 0,
    current_epoch: usize = 0,
    within_live_extent: usize = 0,
    control_excluded: usize = 0,
    control_excluded_without_live_extent: usize = 0,
    cursor_writes: usize = 0,
    restore_calls: usize = 0,
    forwarded_restores: usize = 0,
    nonincreasing_restores: usize = 0,
    fresh_restores: usize = 0,
    zero_guarded_restores: usize = 0,
    single_use_restores: usize = 0,
    local_single_use_restores: usize = 0,
    relocation_single_use_restores: usize = 0,
    trim_single_use_restores: usize = 0,
    slot_single_use_restores: usize = 0,
    forwarded_single_use_restores: usize = 0,
    restores_preserving_pins: usize = 0,
    relocated_tails: usize = 0,
    copies: usize = 0,
    disjoint_copies: usize = 0,
    // One bulk operation on two live ranges of one object. These
    // transfers may overlap and are excluded from disjoint_copies.
    moves_in_static_object: usize = 0,
    moves_in_live_frame: usize = 0,
    copies_separated_by_object: usize = 0,
    copies_separated_by_interval: usize = 0,
    copies_separated_by_residue: usize = 0,
    copies_separated_by_pattern: usize = 0,
    distinct_site_pairs_with_write: u64 = 0,
    // Independent diagonal obligations. Each write site counts once,
    // regardless of how often it executes.
    repeated_writes_separate_while_live: usize = 0,
    repeated_writes_by_stack: usize = 0,
    repeated_writes_by_activation: usize = 0,
    repeated_writes_by_iteration: usize = 0,
    repeated_writes_by_owner: usize = 0,
    repeated_writes_by_borrow: usize = 0,
    unresolved_pairs: Pending = .{},
    disjoint_site_pairs: u64 = 0,
    pairs_separated_by_object: u64 = 0,
    pairs_separated_by_interval: u64 = 0,
    pairs_separated_by_residue: u64 = 0,
    pairs_separated_by_pattern: u64 = 0,
    // Not part of disjoint_site_pairs. These may reuse addresses across resets.
    additional_pairs_separate_while_live: u64 = 0,
    local_references: usize = 0,
    pairs_separated_by_activation: u64 = 0,
    pairs_separated_by_stack: u64 = 0,
    pairs_separated_by_suspension: u64 = 0,
    pairs_separated_by_last_use: u64 = 0,
    sites_with_borrow_lifetimes: usize = 0,
    pairs_separated_by_borrow_lifetime: u64 = 0,
    scoped_references: usize = 0,
    pairs_separated_by_owner: u64 = 0,
    pairs_separated_by_birth_while_live: u64 = 0,
    pairs_separated_by_projection_while_live: u64 = 0,
    // Subset needing a narrower byte demand than the enclosing view.
    pairs_separated_by_subrange_while_live: u64 = 0,
    pairs_separated_by_phase_while_live: u64 = 0,
    pairs_separated_by_pinned_field: u64 = 0,
};

const Move = enum { unknown, fixed, frame };

// The bulk instruction consumes both pointers at the same point. A
// common root alone is too coarse: require the same object, its immediate
// child, or two siblings. Each operand must have its own bounds proof.
fn moveOwner(dst: Site, src: Site, objects: []const StaticObject, views: []const RelativeView) Move {
    if (dst.memory != src.memory or dst.imported_memory or src.imported_memory or
        !dst.write or src.write or dst.status == .unproven or src.status == .unproven or
        !dst.live_allocation or !src.live_allocation) return .unknown;
    if (dst.static_extent) |x| {
        const y = src.static_extent orelse return .unknown;
        if (x >= objects.len or y >= objects.len) return .unknown;
        const left = objects[x];
        const right = objects[y];
        if (left.memory != dst.memory or right.memory != src.memory) return .unknown;
        if (x == y or left.parent == y or right.parent == x or
            (left.parent != null and left.parent == right.parent)) return .fixed;
        return .unknown;
    }
    // Both lifetime traces cover this instruction. Rebinding the private
    // anchor in either interval invalidates its projection certificate.
    const base = dst.projection_anchor orelse return .unknown;
    if (src.projection_anchor != base) return .unknown;
    for ([_]Site{ dst, src }) |site| {
        if (site.relative_anchor == null or site.relative_extents.len == 0) return .unknown;
        for (site.relative_extents) |id| if (id >= views.len or views[id].anchor != base or views[id].flexible) return .unknown;
    }
    return .frame;
}

// A union of two objects is not the interval between them. Views retain
// their own extents even when they share physical storage.
fn alternatives(site: *const Site) []const u32 {
    if (site.static_extent) |*object| return @as(*const [1]u32, object);
    return site.static_alternatives;
}

// Lift start classes to all bytes touched. A wide operation can span
// two periods. An absent fixed point never supplies separation evidence.
const all_bytes = std.math.maxInt(u64);
fn footprint(s: *const Site) u64 {
    if (s.width_max == 0) return 0;
    if (s.width_max >= 64) return all_bytes;
    const words = s.address_residues orelse return all_bytes;
    const starts = @as(u64, words[0]) | (@as(u64, words[1]) << 32);
    if (starts == 0) return all_bytes;
    var mask = std.math.rotl(u64, starts, s.offset & 63);
    var covered: u32 = 1;
    while (covered < s.width_max) {
        const add = @min(covered, s.width_max - covered);
        mask |= std.math.rotl(u64, mask, add);
        covered += add;
    }
    return mask;
}

const Span = struct { start: u64, end: u64 };

// A flexible view denotes a nonempty suffix at run time. Its zero
// declared storage is not an upper bound. Collect the complete set of
// alternatives, including fixed members from the same call family.
fn projectionMembers(a: std.mem.Allocator, site: *const Site, views: []const RelativeView) ![]const u32 {
    if (!site.live_allocation or site.imported_memory or site.relative_anchor == null or views.len == 0) return &.{};
    if (site.checked_views.len == 0) {
        for (site.relative_extents) |id| if (id >= views.len or views[id].flexible) return &.{};
        return site.relative_extents;
    }
    if (site.relative_extents.len != 0) return &.{};
    const ids = try a.alloc(u32, site.checked_views.len);
    var len: usize = 0;
    for (site.checked_views) |w| {
        if (w.view >= views.len or views[w.view].flexible != (w.guard != null)) return &.{};
        if (std.mem.indexOfScalar(u32, ids[0..len], w.view) == null) {
            ids[len] = w.view;
            len += 1;
        }
    }
    return ids[0..len];
}

// Convert both static and moving objects to byte intervals. Absolute
// ranges can be compared across calls without assuming two reads of
// a mutable anchor saw the same epoch, or even the same value.
fn regions(a: std.mem.Allocator, site: *const Site, objects: []const StaticObject, views: []const RelativeView, members: []const u32) ![]const Span {
    if (!site.live_allocation or site.imported_memory) return &.{};
    const ids = alternatives(site);
    if (ids.len != 0 and objects.len != 0) {
        const spans = try a.alloc(Span, ids.len);
        for (spans, ids) |*span, id| {
            const o = objects[id];
            span.* = .{ .start = o.base, .end = @as(u64, o.base) + o.bytes };
        }
        return spans;
    }
    const base = site.relative_anchor orelse return &.{};
    if (views.len == 0 or base.low > base.high) return &.{};
    const spans = try a.alloc(Span, members.len);
    for (spans, members) |*span, id| {
        const v = views[id];
        if (v.flexible) {
            span.* = .{ .start = @as(u64, base.low) + v.offset, .end = site.endMax() };
            continue;
        }
        // The relative hull already includes the memarg and access width.
        // Cross it with every possible base, even across distinct epochs.
        const bytes = RelativeSpan.extent(id, v, site.relative_spans);
        span.* = .{ .start = @as(u64, base.low) + bytes.start, .end = @as(u64, base.high) + bytes.end };
    }
    return spans;
}

fn window(a: std.mem.Allocator, s: *const Site, objects: []const StaticObject, views: []const RelativeView) !Window {
    const lo = @as(u64, s.address_min) + s.offset;
    const hi = s.endMax();
    const members = try projectionMembers(a, s, views);
    var spans = try regions(a, s, objects, views, members);
    for (spans) |span| {
        if (span.start <= lo and hi <= span.end) {
            spans = &.{};
            break;
        }
    }
    const objects_only = spans;
    // Intersect every possible byte interval with every possible
    // object. Equal positions in two lists need not be correlated.
    if (s.address_ranges.len != 0) {
        var clipped: std.ArrayList(Span) = .empty;
        const whole = [_]Span{.{ .start = lo, .end = hi }};
        const candidates = if (spans.len == 0) &whole else spans;
        for (s.address_ranges) |range| for (candidates) |candidate| {
            const start = @max(candidate.start, @as(u64, range.low) + s.offset, lo);
            const end = @min(candidate.end, @as(u64, range.high) + s.offset + s.width_max, hi);
            if (start < end) try clipped.append(a, .{ .start = start, .end = end });
        };
        if (clipped.items.len != 0) spans = clipped.items;
    }
    return .{
        .live = s.live_allocation and !s.imported_memory,
        .spans = spans,
        .objects_only = objects_only,
        .memory = if (s.imported_memory) null else s.memory,
        .start = lo,
        .end = hi,
        .write = s.write,
        .bytes = footprint(s),
        .width = s.width_max,
        .field = Field.from(s),
        .pin = if (s.live_allocation and !s.imported_memory) s.pin else null,
        .birth = if (s.live_allocation and !s.imported_memory) s.birth else null,
        .projection = if (s.live_allocation and !s.imported_memory and s.relative_anchor != null) s.projection_anchor else null,
        .members = members,
        .slices = s.relative_spans,
        .owners = if (s.live_allocation and !s.imported_memory) s.reference_owners else &.{},
        .once_per_owner = s.once_per_owner,
        .once_while_borrowed = s.once_while_borrowed,
        .borrows = if (s.live_allocation and !s.imported_memory) s.borrows else &.{},
        .reference = if (s.live_allocation and !s.imported_memory) s.local_reference else null,
        .activation = if (s.live_allocation and !s.imported_memory and s.local_reference != null) s.local_reference.?.function_index else null,
    };
}

// Byte positions modulo the stride of an affine address. Unlike a mask
// this represents arbitrary strides, including non-powers of two.
const Field = struct {
    period: u32,
    phase: u32,
    width: u32,

    fn from(site: *const Site) ?Field {
        const c = site.congruence orelse return null;
        if (c.stride <= site.width_max or site.width_max == 0) return null;
        return .{ .period = c.stride, .phase = @intCast((@as(u64, c.residue) + site.offset) % c.stride), .width = site.width_max };
    }

    // Span bounds include every touched byte. A fixed start can clip
    // them directly, without representing a 2^32 period in a u32.
    fn projection(span: RelativeSpan, width: u32, lo: *u64, hi: *u64) ?Field {
        const p = span.phase;
        if (p.bits == 32) {
            lo.* = @max(lo.*, p.residue);
            hi.* = @min(hi.*, @as(u64, p.residue) + width);
            return null;
        }
        const period = @as(u32, 1) << @intCast(p.bits);
        if (period <= width) return null;
        return .{ .period = period, .phase = p.residue & (period - 1), .width = width };
    }

    fn distinct(x: Field, y: Field) bool {
        const g = std.math.gcd(x.period, y.period);
        const d = (@as(u64, g) + y.phase - x.phase % g) % g;
        return d >= x.width and g - d >= y.width;
    }

    fn next(f: Field, pos: u64) u64 {
        const d = (pos + f.period - f.phase) % f.period;
        return if (d < f.width) pos else pos + f.period - d;
    }
};

// Advance only across bytes excluded by at least one necessary condition.
// Never infer separation from exhaustion of the search budget.
fn mayTouch(lo: u64, hi: u64, mask: u64, x: ?Field, y: ?Field) bool {
    if (mask == 0 or lo >= hi) return false;
    var pos = lo;
    for (0..64) |_| {
        const prev = pos;
        pos += @ctz(std.math.rotr(u64, mask, pos & 63));
        if (pos >= hi) return false;
        if (x) |f| pos = f.next(pos);
        if (y) |f| pos = f.next(pos);
        if (pos >= hi) return false;
        if (pos == prev or (x == null and y == null)) return true;
    }
    return true;
}

// A width-w access straddles a record only if its first byte is in
// the last w-1 positions. Express that set in the same coordinates
// as the SSA address, before the instruction offset. This test cannot
// supply an origin or prove that a whole array covers the access.
pub fn withinRecordRanges(site: *const Site, base: u32, stride: u32, residues: u64) bool {
    const width = site.width_max;
    if (stride == 0 or width <= 1) return true;
    if (width > stride) return false;
    const crossing = Field{
        .period = stride,
        .phase = @intCast(@mod(@as(i64, base) - site.offset - (width - 1), stride)),
        .width = width - 1,
    };
    const starts: ?Field = if (site.congruence) |c|
        .{ .period = c.stride, .phase = c.residue, .width = 1 }
    else
        null;
    const mask = if (residues == 0) all_bytes else residues;
    const whole = [_]@import("proof_report.zig").AnchorRange{.{ .low = site.address_min, .high = site.address_max }};
    const ranges = if (site.address_ranges.len != 0) site.address_ranges else &whole;
    var covered = false;
    for (ranges) |part| {
        const lo = @max(part.low, site.address_min);
        const hi = @min(part.high, site.address_max);
        if (lo > hi) continue;
        if (mayTouch(lo, @as(u64, hi) + 1, mask, starts, crossing)) return false;
        covered = true;
    }
    return covered;
}

// A common byte must satisfy both phases *inside* the intersection.
// The caller supplies the separate proof of a shared, unchanged origin.
pub fn separateSpans(x: RelativeSpan, y: RelativeSpan, left: u32, right: u32) bool {
    if (left == 0 or right == 0 or x.disjoint(y) or x.phase.apart(y.phase, left, right)) return true;
    var lo: u64 = @max(x.start, y.start);
    var hi: u64 = @min(x.end, y.end);
    const a = Field.projection(x, left, &lo, &hi);
    const b = Field.projection(y, right, &lo, &hi);
    return !mayTouch(lo, hi, all_bytes, a, b);
}

const Reason = enum { object, interval, residue, pattern, unknown };

fn separation(x: Window, y: Window) Reason {
    const lo = @max(x.start, y.start);
    const hi = @min(x.end, y.end);
    if (lo >= hi) return .object;
    const whole = [_]Span{.{ .start = lo, .end = hi }};
    const xs = if (x.spans.len == 0) &whole else x.spans;
    const ys = if (y.spans.len == 0) &whole else y.spans;
    const mask = x.bytes & y.bytes;
    const distinct = x.field != null and y.field != null and x.field.?.distinct(y.field.?);
    var common = false;
    for (xs) |a| for (ys) |b| {
        const start = @max(lo, a.start, b.start);
        const end = @min(hi, a.end, b.end);
        if (start >= end) continue;
        if (mask == 0) return .residue;
        if (distinct) return .pattern;
        if (mayTouch(start, end, mask, x.field, y.field)) return .unknown;
        common = true;
    };
    if (common) return .pattern;
    // Credit an existing object proof once even if the interval
    // alternatives independently exclude all the same bytes.
    const left = if (x.objects_only.len == 0) &whole else x.objects_only;
    const right = if (y.objects_only.len == 0) &whole else y.objects_only;
    for (left) |a| for (right) |b| {
        if (@max(a.start, b.start, lo) < @min(a.end, b.end, hi)) return .interval;
    };
    return .object;
}

// Keep the ordinary sweep for numeric intervals. Revisit only pairs
// involving a narrowed window, once per pair regardless of how many
// alternatives overlap. The sorted order groups imported aliases too.
fn refinedPairs(starts: []const Window, views: []const RelativeView, nested: []const []const u32, out: *Counts) void {
    var first: usize = 0;
    for (starts, 0..) |w, i| {
        if (starts[first].memory != w.memory) first = i;
        if (!w.narrowed()) continue;
        for (starts[first..], first..) |other, j| {
            if (other.memory != w.memory or other.start >= w.end) break;
            if (j == i or (j < i and other.narrowed())) continue;
            if (other.end <= w.start or !(w.write or other.write)) continue;
            switch (separation(w, other)) {
                .object => out.pairs_separated_by_object += 1,
                .interval => out.pairs_separated_by_interval += 1,
                .residue => out.pairs_separated_by_residue += 1,
                .pattern => out.pairs_separated_by_pattern += 1,
                .unknown => if (w.separatePins(other, nested)) {
                    out.pairs_separated_by_pinned_field += @intFromBool(w.pin.?.allocation == other.pin.?.allocation);
                    out.additional_pairs_separate_while_live += 1;
                } else if (w.birth != null and other.birth != null and w.birth.?.separateWhileLive(other.birth.?)) {
                    out.pairs_separated_by_birth_while_live += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (w.separateProjections(other, views)) |why| {
                    out.pairs_separated_by_subrange_while_live += @intFromBool(why == .subrange);
                    out.pairs_separated_by_phase_while_live += @intFromBool(why == .phase);
                    out.pairs_separated_by_projection_while_live += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (Activation.separate(nested, w.activation, other.activation)) {
                    out.pairs_separated_by_activation += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (Activation.separateStack(nested, w.reference, other.reference)) {
                    out.pairs_separated_by_stack += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (w.separateOwners(other, nested, false)) {
                    out.pairs_separated_by_owner += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (w.separateOwners(other, nested, true)) {
                    out.pairs_separated_by_suspension += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (Activation.separateLifetimes(nested, w.reference, other.reference)) {
                    out.pairs_separated_by_last_use += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else if (w.separateBorrows(other, nested)) {
                    out.pairs_separated_by_borrow_lifetime += 1;
                    out.additional_pairs_separate_while_live += 1;
                } else out.unresolved_pairs.add(w, other),
            }
        }
    }
}

// Classify the first missing condition after all spatial and temporal
// refinements. Two wide intervals do not enter refinedPairs, so account
// for their overlap in the sweep itself, without enumerating those pairs.
const Pending = struct {
    missing_extent: u64 = 0,
    missing_owner: u64 = 0,
    lifetime_not_separated: u64 = 0,

    fn add(p: *Pending, x: Window, y: Window) void {
        if (!x.live or !y.live) {
            p.missing_extent += 1;
        } else if ((x.activation == null and x.owners.len == 0) or
            (y.activation == null and y.owners.len == 0))
        {
            p.missing_owner += 1;
        } else p.lifetime_not_separated += 1;
    }

    const Active = struct {
        total: u64 = 0,
        writes: u64 = 0,

        fn conflicts(a: Active, w: Window) u64 {
            return if (w.write) a.total else a.writes;
        }
    };

    // An unrefined interval has no owner. A live extent on both
    // sides therefore leaves only the owner obligation.
    const Broad = struct {
        buckets: [2]Active = @splat(.{}),

        fn update(b: *Broad, w: Window, comptime enter: bool) void {
            if (w.narrowed()) return;
            const bucket = &b.buckets[@intFromBool(w.live)];
            if (enter) {
                bucket.total += 1;
                bucket.writes += @intFromBool(w.write);
            } else {
                bucket.total -= 1;
                bucket.writes -= @intFromBool(w.write);
            }
        }

        fn record(b: Broad, w: Window, p: *Pending) void {
            if (w.narrowed()) return;
            p.missing_extent += b.buckets[0].conflicts(w);
            const live = b.buckets[1].conflicts(w);
            if (w.live) p.missing_owner += live else p.missing_extent += live;
        }
    };
};

const Window = struct {
    live: bool,
    bytes: u64,
    width: u32,
    field: ?Field,
    pin: ?@import("proof_report.zig").Pin,
    birth: ?@import("proof_birth.zig"),
    spans: []const Span,
    objects_only: []const Span = &.{},
    activation: ?u32 = null,
    reference: ?Activation.Reference = null,
    owners: []const u32 = &.{},
    once_per_owner: bool = false,
    once_while_borrowed: bool = false,
    borrows: []const @import("proof_borrow.zig").Borrow = &.{},
    projection: ?u32,
    members: []const u32,
    slices: []const RelativeSpan = &.{},
    memory: ?u32,
    start: u64,
    end: u64,
    write: bool,

    // Both pointer expressions were traced from an unchanged private
    // binding to their respective uses. If these spans overlap, that
    // binding has the same value at the common point. Check the entire
    // cross product; neither matching site names nor a common caller
    // would establish the correlation across different activations.
    const Projection = enum { view, subrange, phase };
    fn separateProjections(x: Window, y: Window, views: []const RelativeView) ?Projection {
        const anchor = x.projection orelse return null;
        if (y.projection != anchor or x.members.len == 0 or y.members.len == 0) return null;
        var why: Projection = .view;
        for (x.members) |i| for (y.members) |j| {
            const a = views[i];
            const b = views[j];
            if (a.anchor != anchor or b.anchor != anchor) return null;
            // A fixed prefix can end at the start of a checked tail.
            // No ordering is implied between two variable-length tails.
            if ((!a.flexible and @as(u64, a.offset) + a.bytes <= b.offset) or
                (!b.flexible and @as(u64, b.offset) + b.bytes <= a.offset)) continue;
            if (a.flexible or b.flexible) return null;
            const left = RelativeSpan.extent(i, a, x.slices);
            const right = RelativeSpan.extent(j, b, y.slices);
            if (left.disjoint(right)) {
                if (why == .view) why = .subrange;
            } else {
                if (!separateSpans(left, right, x.width, y.width)) return null;
                why = .phase;
            }
        };
        return why;
    }

    fn separatePins(x: Window, y: Window, nested: []const []const u32) bool {
        const a = x.pin orelse return false;
        const b = y.pin orelse return false;
        if (a.separateWhileLive(b, x.width, y.width)) return true;
        const left = a.receiver orelse return false;
        const right = b.receiver orelse return false;
        if (left.function != right.function or left.instruction != right.instruction) return false;
        if (x.borrows.len != 1 or y.borrows.len != 1) return false;
        if (!Activation.sameReceiver(nested, x.borrows[0], y.borrows[0], left.function, left.instruction)) return false;
        return left.phase.apart(right.phase, x.width, y.width);
    }

    fn separateOwners(x: Window, y: Window, nested: []const []const u32, comptime suspension: bool) bool {
        if (suspension) {
            if ((x.reference == null or x.reference.?.suspension_calls == null) and
                (y.reference == null or y.reference.?.suspension_calls == null)) return false;
        } else if (x.owners.len == 0 and y.owners.len == 0) return false;
        const left: []const u32 = if (x.activation) |f| &.{f} else x.owners;
        const right: []const u32 = if (y.activation) |f| &.{f} else y.owners;
        if (left.len == 0 or right.len == 0) return false;
        const left_stack = if (x.reference) |ref| ref.stack_only else false;
        const right_stack = if (y.reference) |ref| ref.stack_only else false;
        for (left) |i| for (right) |j| {
            if (suspension) {
                if (!Activation.separateSuspensions(nested, i, x.reference, j, y.reference)) return false;
            } else if (!Activation.apart(nested, i, left_stack, j, right_stack)) return false;
        };
        return true;
    }

    fn separateBorrows(x: Window, y: Window, nested: []const []const u32) bool {
        if (x.borrows.len == 0 and y.borrows.len == 0) return false;
        const lender = if (x.borrows.len != 0) x else y;
        const other = if (x.borrows.len != 0) y else x;
        if (other.reference) |ref| {
            for (lender.borrows) |loan| if (!Activation.separateLocalBorrow(nested, ref, loan)) return false;
        } else {
            if (other.borrows.len == 0) return false;
            for (lender.borrows) |left| for (other.borrows) |right| {
                if (!Activation.separateBorrows(nested, left, right)) return false;
            };
        }
        return true;
    }

    fn narrowed(w: Window) bool {
        return w.spans.len != 0 or w.bytes != all_bytes or w.field != null or w.pin != null or w.birth != null or w.projection != null or w.activation != null or w.owners.len != 0;
    }

    fn before(a: Window, b: Window, by_end: bool) bool {
        if (a.memory != b.memory) return a.memory != null and (b.memory == null or a.memory.? < b.memory.?);
        return if (by_end) a.end < b.end else a.start < b.start;
    }
    fn starts(_: void, a: Window, b: Window) bool {
        return before(a, b, false);
    }
    fn ends(_: void, a: Window, b: Window) bool {
        return before(a, b, true);
    }
};

// Sweep half-open ranges instead of materializing a quadratic pair set.
// All imported memories share one alias class. This is a lower bound on
// spatial separation, not a count of borrows or conflicting executions.
pub fn count(a: std.mem.Allocator, sites: []const Site, events: []const Event, objects: []const StaticObject, views: []const RelativeView) !Counts {
    return countScoped(a, sites, events, objects, views, &.{});
}

pub fn countScoped(a: std.mem.Allocator, sites: []const Site, events: []const Event, objects: []const StaticObject, views: []const RelativeView, calls: []const []const u32) !Counts {
    var out = Counts{};
    for (events) |ev| switch (ev.kind) {
        .cursor_write => out.cursor_writes += 1,
        .unknown_restore, .fresh_restore => {
            out.restore_calls += 1;
            out.forwarded_restores += @intFromBool(ev.forwarded_by != null);
            out.nonincreasing_restores += @intFromBool(ev.nonincreasing);
            out.zero_guarded_restores += @intFromBool(ev.zero_guard != null);
            out.single_use_restores += @intFromBool(ev.singleUse());
            out.slot_single_use_restores += @intFromBool(ev.slot_consumption != null);
            out.forwarded_single_use_restores += @intFromBool(ev.certified_callers != 0);
            out.trim_single_use_restores += @intFromBool(ev.trim_consumption != null);
            out.relocation_single_use_restores += @intFromBool(ev.relocation_consumption != null);
            out.local_single_use_restores += @intFromBool(ev.local_consumption != null);
            out.restores_preserving_pins += @intFromBool(ev.protected_sources.len != 0);
            out.relocated_tails += @intFromBool(ev.relocated_tail != null);
            if (ev.kind == .fresh_restore) out.fresh_restores += 1;
        },
        else => {},
    };
    const windows = try a.alloc(Window, sites.len);
    defer a.free(windows);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (windows, sites) |*w, *site| w.* = try window(scratch.allocator(), site, objects, views);
    var n: usize = 0;
    for (sites, 0..) |site, i| {
        out.distinct_site_pairs_with_write += if (site.write) i else out.writes;
        if (site.write) out.writes += 1 else out.reads += 1;
        if (site.initializer != null) out.reads_from_initializer += 1;
        const p = site.provenance;
        if (p.sources.len != 0) {
            out.with_candidate_source += 1;
        } else if (p.fixed_address != null) {
            out.without_candidate.fixed_address += 1;
        } else if (p.static_bases.len != 0) {
            out.without_candidate.indexed_base += 1;
        } else if (p.reservations.len != 0) {
            out.without_candidate.range_reference += 1;
        } else {
            out.without_candidate.other += 1;
        }
        if (site.live_allocation) out.within_live_extent += 1;
        if (site.control_excluded) {
            out.control_excluded += 1;
            if (!site.live_allocation) out.control_excluded_without_live_extent += 1;
        }
        if (site.live_allocation or site.allocation_origin == .direct or site.allocation_origin == .derived) out.current_epoch += 1;
        if (site.live_allocation or (site.provenance.guaranteed_bytes != null and
            @as(u64, site.offset) + site.width_max <= site.provenance.guaranteed_bytes.?)) out.within_extent += 1;
        if (site.copy_separation) |sep| {
            out.copies += 1;
            if (sep != .unknown) out.disjoint_copies += 1;
            if (sep == .unknown and i + 1 < sites.len) {
                const dst = windows[i];
                const src = windows[i + 1];
                const reason = separation(dst, src);
                if (reason != .unknown) out.disjoint_copies += 1;
                switch (reason) {
                    .object => out.copies_separated_by_object += 1,
                    .interval => out.copies_separated_by_interval += 1,
                    .residue => out.copies_separated_by_residue += 1,
                    .pattern => out.copies_separated_by_pattern += 1,
                    .unknown => switch (moveOwner(site, sites[i + 1], objects, views)) {
                        .fixed => out.moves_in_static_object += 1,
                        .frame => out.moves_in_live_frame += 1,
                        .unknown => {},
                    },
                }
            }
        }
        if (site.width_max == 0) continue;
        windows[n] = windows[i];
        n += 1;
    }
    const starts = windows[0..n];
    const ends = try a.dupe(Window, starts);
    defer a.free(ends);
    std.mem.sort(Window, starts, {}, Window.starts);
    std.mem.sort(Window, ends, {}, Window.ends);
    var cursor: usize = 0;
    var active_writes: u64 = 0;
    var broad = Pending.Broad{};
    out.disjoint_site_pairs = out.distinct_site_pairs_with_write;
    for (starts, 0..) |w, i| {
        while (cursor < i and (ends[cursor].memory != w.memory or ends[cursor].end <= w.start)) : (cursor += 1) {
            active_writes -= @intFromBool(ends[cursor].write);
            broad.update(ends[cursor], false);
        }
        out.disjoint_site_pairs -= if (w.write) i - cursor else active_writes;
        broad.record(w, &out.unresolved_pairs);
        broad.update(w, true);
        active_writes += @intFromBool(w.write);
    }
    const nested = try Activation.closure(scratch.allocator(), calls, sites);
    for (windows[0..n]) |w| {
        if (w.write) {
            if (w.reference) |ref| {
                if (Activation.separateExecutions(nested, ref)) {
                    out.repeated_writes_separate_while_live += 1;
                    if (ref.stack_only) {
                        out.repeated_writes_by_stack += 1;
                    } else if (ref.once_per_activation) {
                        out.repeated_writes_by_activation += 1;
                    } else out.repeated_writes_by_iteration += 1;
                }
            } else if (w.owners.len != 0 and nested.len != 0) {
                // For nested owners the outer live call includes the
                // entire inner invocation, including its write.
                if (w.once_per_owner) {
                    out.repeated_writes_separate_while_live += 1;
                    out.repeated_writes_by_owner += 1;
                } else if (w.once_while_borrowed and w.borrows.len != 0) {
                    out.repeated_writes_separate_while_live += 1;
                    out.repeated_writes_by_borrow += 1;
                }
            }
        }
        out.local_references += @intFromBool(w.activation != null);
        out.scoped_references += @intFromBool(w.owners.len != 0);
        out.sites_with_borrow_lifetimes += @intFromBool(w.borrows.len != 0);
    }
    refinedPairs(starts, views, nested, &out);
    out.disjoint_site_pairs += out.pairs_separated_by_object + out.pairs_separated_by_interval + out.pairs_separated_by_residue + out.pairs_separated_by_pattern;
    const pending = out.unresolved_pairs;
    std.debug.assert(out.repeated_writes_separate_while_live <= out.writes and
        out.repeated_writes_separate_while_live == out.repeated_writes_by_stack + out.repeated_writes_by_activation +
            out.repeated_writes_by_iteration + out.repeated_writes_by_owner + out.repeated_writes_by_borrow);
    std.debug.assert(out.distinct_site_pairs_with_write == out.disjoint_site_pairs + out.additional_pairs_separate_while_live +
        pending.missing_extent + pending.missing_owner + pending.lifetime_not_separated);
    return out;
}

test "byte classes account for every byte of unaligned and wrapping fields" {
    var site = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4095, .width_max = 1, .offset = 0 };
    try std.testing.expectEqual(all_bytes, footprint(&site));
    for ([_]u64{ 1, 0x8000000000000001, 0x4040404040404040, 0x1020000040000080 }) |bits| {
        site.address_residues = .{ @truncate(bits), @truncate(bits >> 32) };
        for (0..64) |off| {
            site.offset = @intCast(off);
            var expected: u64 = 0;
            for (0..66) |size| {
                site.width_max = @intCast(size);
                try std.testing.expectEqual(expected, footprint(&site));
                expected |= std.math.rotl(u64, bits, (size + off) % 64);
            }
        }
    }
}

test "arbitrary record periods and clipped byte masks agree with enumeration" {
    for (1..26) |i| for (1..26) |j| {
        const x = Field{ .period = @intCast(i + 1), .phase = @intCast(i), .width = @intCast(1 + i / 3) };
        const y = Field{ .period = @intCast(j + 1), .phase = @intCast(j / 2), .width = @intCast(1 + j / 4) };
        const mask = std.math.rotl(u64, 0x3100200004000081, i + j);
        const lo = i * j + 13;
        const hi = lo + 131;
        var common = false;
        var clipped = false;
        for (0..@max(x.period * y.period, hi)) |p| {
            if ((p + x.period - x.phase) % x.period >= x.width) continue;
            if ((p + y.period - y.phase) % y.period >= y.width) continue;
            common = true;
            if (p >= lo and p < hi and mask & (@as(u64, 1) << @intCast(p % 64)) != 0) clipped = true;
        }
        try std.testing.expectEqual(!common, x.distinct(y));
        try std.testing.expectEqual(clipped, mayTouch(lo, hi, mask, x, y));
    };
}

test "record crossings intersect ranges, low bits and affine starts before the offset" {
    const obj = StaticObject{ .name = "", .memory = 0, .base = 11, .bytes = 256, .record_bytes = 30 };
    var site = Site{ .function = "", .instruction = "", .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 11, .address_max = 95, .width_max = 4, .offset = 2 };
    site.address_ranges = &.{ .{ .low = 11, .high = 35 }, .{ .low = 41, .high = 65 }, .{ .low = 71, .high = 95 } };
    try std.testing.expect(obj.covers(site, 0));
    site.offset += 1;
    try std.testing.expect(!obj.covers(site, 0));
    for (2..19) |stride| for (2..stride + 1) |width| for (0..9) |offset| {
        site.width_max = @intCast(width);
        site.offset = @intCast(offset);
        const period: u32 = @intCast(2 + offset);
        site.congruence = .{ .stride = period, .residue = 11 % period };
        const mask = std.math.rotl(u64, 0x0880210104004801, width + stride) | (1 << 11);
        var fits = true;
        for (site.address_ranges) |part| {
            for (part.low..part.high + 1) |p| {
                if (p % period != 11 % period or mask & (@as(u64, 1) << @truncate(p)) == 0) continue;
                if ((p + offset - obj.base) % stride + width > stride) fits = false;
            }
        }
        try std.testing.expectEqual(fits, withinRecordRanges(&site, obj.base, @intCast(stride), mask));
    };
}

test "relative phases need a common byte inside the shared interval" {
    const x = RelativeSpan{ .view = 0, .start = 0, .end = 35, .phase = .{ .bits = 4 } };
    var y = RelativeSpan{ .view = 1, .start = 6, .end = 11, .phase = .{ .bits = 2, .residue = 2 } };
    try std.testing.expect(!x.disjoint(y) and !x.phase.apart(y.phase, 3, 1));
    try std.testing.expect(separateSpans(x, y, 3, 1));
    try std.testing.expect(separateSpans(y, x, 1, 3));
    y.end = 19;
    try std.testing.expect(!separateSpans(x, y, 3, 1));
    y.phase = .fixed(18);
    try std.testing.expect(!separateSpans(x, y, 3, 1));
    try std.testing.expect(separateSpans(x, y, 2, 1));
    y.phase = .{};
    try std.testing.expect(!separateSpans(x, y, 2, 1));
}

test "strided copies include wraparound bytes and respect every alternative" {
    var dst = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4092, .width_max = 4, .offset = 11, .congruence = .{ .stride = 12, .residue = 0 }, .copy_separation = .unknown };
    var src = dst;
    src.copy_separation = null;
    src.write = false;
    src.congruence = .{ .stride = 36, .residue = 3 };
    src.offset = 0;
    const a = std.testing.allocator;
    const separate = try count(a, &.{ dst, src }, &.{}, &.{}, &.{});
    try std.testing.expectEqual(1, separate.copies_separated_by_pattern);
    try std.testing.expectEqual(1, separate.pairs_separated_by_pattern);
    dst.width_max = 5;
    src.width_max = 5;
    const overlap = try count(a, &.{ dst, src }, &.{}, &.{}, &.{});
    try std.testing.expectEqual(0, overlap.disjoint_copies);
    try std.testing.expectEqual(0, overlap.disjoint_site_pairs);
    var x = try window(a, &dst, &.{}, &.{});
    const y = try window(a, &src, &.{}, &.{});
    x.spans = &.{.{ .start = 16, .end = 39 }};
    try std.testing.expectEqual(Reason.pattern, separation(x, y));
    x.spans = &.{ x.spans[0], .{ .start = 39, .end = 40 } };
    try std.testing.expectEqual(Reason.unknown, separation(x, y));
    dst.offset = std.math.maxInt(u32);
    dst.congruence.?.residue = 11;
    try std.testing.expectEqual(2, Field.from(&dst).?.phase);
    dst.width_max = 12;
    try std.testing.expect(Field.from(&dst) == null);
}

test "interleaved fields are disjoint until a store reaches the next lane" {
    const base = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4088, .width_max = 4, .offset = 0, .address_residues = .{ 0x01010101, 0x01010101 } };
    var sites = [_]Site{ base, base, base };
    sites[0].copy_separation = .unknown;
    sites[1].write = false;
    sites[1].offset = 4;
    sites[2].width_max = 5;
    const counts = try count(std.testing.allocator, &sites, &.{}, &.{}, &.{});
    try std.testing.expectEqual(3, counts.distinct_site_pairs_with_write);
    try std.testing.expectEqual(1, counts.disjoint_site_pairs);
    try std.testing.expectEqual(1, counts.pairs_separated_by_residue);
    try std.testing.expectEqual(1, counts.copies_separated_by_residue);
}

test "object sweep counts every write pair once across overlapping alternatives" {
    const objects = [_]StaticObject{
        .{ .name = "data", .memory = 0, .base = 8, .bytes = 40 },
        .{ .name = "a", .memory = 0, .base = 8, .bytes = 8, .backing = 0 },
        .{ .name = "b", .memory = 0, .base = 16, .bytes = 8, .backing = 0 },
        .{ .name = "c", .memory = 0, .base = 32, .bytes = 16, .backing = 0 },
        .{ .name = "ab", .memory = 0, .base = 12, .bytes = 8, .backing = 0 },
        .{ .name = "b2", .memory = 0, .base = 16, .bytes = 8, .backing = 0 },
    };
    const groups = [_][]const u32{ &.{0}, &.{1}, &.{2}, &.{ 1, 3 }, &.{ 2, 4 }, &.{ 1, 2, 3 }, &.{ 1, 3 }, &.{5}, &.{4} };
    var sites: [128]Site = undefined;
    var by_object: usize = 0;
    var apart: usize = 0;
    for (&sites, 0..) |*s, k| {
        const i: u32 = @intCast(k);
        const set = groups[i % groups.len];
        var lo: u32 = 48;
        var hi: u32 = 0;
        for (set) |id| {
            lo = @min(lo, objects[id].base);
            hi = @max(hi, objects[id].base + objects[id].bytes);
        }
        s.* = .{
            .function = "",
            .instruction = "",
            .write = i % 3 == 0,
            .memory = 0,
            .initial_pages = 0,
            .known_pages = 0,
            .address_min = lo,
            .address_max = hi - 4,
            .width_max = 4,
            .offset = 0,
            .live_allocation = true,
            .static_extent = if (set.len == 1) set[0] else null,
            .static_alternatives = if (set.len > 1) set else &.{},
        };
        for (sites[0..k], 0..) |t, j| {
            if (!s.write and !t.write) continue;
            if (s.memory != t.memory or s.address_max + 4 <= t.address_min or t.address_max + 4 <= s.address_min) {
                apart += 1;
                continue;
            }
            const prev = groups[j % groups.len];
            var overlap = false;
            for (8..48) |byte| {
                var left = false;
                var right = false;
                for (prev) |id| left = left or (byte >= objects[id].base and byte < objects[id].base + objects[id].bytes);
                for (set) |id| right = right or (byte >= objects[id].base and byte < objects[id].base + objects[id].bytes);
                overlap = overlap or (left and right);
            }
            if (!overlap) by_object += 1;
        }
    }
    const got = try count(std.testing.allocator, &sites, &.{}, &objects, &.{});
    const missing = try count(std.testing.allocator, &sites, &.{}, &.{}, &.{});
    try std.testing.expectEqual(0, missing.pairs_separated_by_object);
    try std.testing.expect(by_object > 0);
    try std.testing.expectEqual(by_object, got.pairs_separated_by_object);
    try std.testing.expectEqual(apart + by_object, got.disjoint_site_pairs);
}

test "numeric windows can fall in gaps of a certified union in either sweep order" {
    const objects = [_]StaticObject{
        .{ .name = "upper", .memory = 0, .base = 64, .bytes = 8 },
        .{ .name = "lower", .memory = 0, .base = 8, .bytes = 8 },
    };
    var sites: [100]Site = undefined;
    var expected: usize = 0;
    for (&sites, 0..) |*s, k| {
        const i: u32 = @intCast(k);
        const group = i % 3 == 0;
        const start = if (group) i % 20 else i % 75;
        s.* = .{
            .function = "",
            .instruction = "",
            .write = i % 4 == 0,
            .memory = 0,
            .initial_pages = 1,
            .known_pages = 1,
            .address_min = start,
            .address_max = if (group) 71 else start + i % 7,
            .width_max = 1,
            .offset = 0,
            .live_allocation = group,
            .static_alternatives = if (group) &.{ 0, 1 } else &.{},
        };
        for (sites[0..k]) |t| {
            if ((!s.write and !t.write) or group == t.live_allocation) continue;
            if (s.address_max < t.address_min or t.address_max < s.address_min) continue;
            // The group itself may start in the gap, excluding the
            // lower view even when the raw interval includes its tail.
            const first = @max(s.address_min, t.address_min);
            const last = @min(s.address_max, t.address_max);
            for (first..last + 1) |byte| {
                if ((8 <= byte and byte < 16) or (64 <= byte and byte < 72)) break;
            } else expected += 1;
        }
    }
    const got = try count(std.testing.allocator, &sites, &.{}, &objects, &.{});
    try std.testing.expect(expected > 0);
    try std.testing.expectEqual(expected, got.pairs_separated_by_object);
}

test "intersecting view and interval facts preserves gaps for typed addresses" {
    const objects = [_]StaticObject{
        .{ .name = "buf", .memory = 0, .base = 0, .bytes = 96 },
        .{ .name = "a", .memory = 0, .base = 0, .bytes = 8, .backing = 0 },
        .{ .name = "b", .memory = 0, .base = 64, .bytes = 8, .backing = 0 },
        .{ .name = "c", .memory = 0, .base = 32, .bytes = 8, .backing = 0 },
    };
    // Both unions contain b. One interval stops before b begins.
    const groups = [_][]const u32{ &.{}, &.{0}, &.{ 1, 2 }, &.{ 2, 3 }, &.{ 1, 3 } };
    var sites: [96]Site = undefined;
    var masks: [sites.len]u128 = undefined;
    var disjoint: u64 = 0;
    var by_object: u64 = 0;
    for (&sites, 0..) |*s, i| {
        const set = groups[i % groups.len];
        const lo: u32 = if (i % groups.len == 2) 0 else @intCast((i * 7) % 40);
        const hi: u32 = @intCast(40 + (i * 23) % 57);
        var mask: u128 = 0;
        for (lo..hi) |byte| {
            var include = set.len == 0;
            for (set) |id| include = include or (byte >= objects[id].base and byte < objects[id].base + objects[id].bytes);
            if (include) mask |= @as(u128, 1) << @intCast(byte);
        }
        masks[i] = mask;
        s.* = .{
            .function = "",
            .instruction = "",
            .write = i % 4 != 2,
            .memory = 0,
            .initial_pages = 1,
            .known_pages = 1,
            .address_min = lo,
            .address_max = hi - 1,
            .width_max = 1,
            .offset = 0,
            .live_allocation = set.len > 0,
            .static_extent = if (set.len == 1) set[0] else null,
            .static_alternatives = if (set.len > 1) set else &.{},
        };
        for (sites[0..i], masks[0..i]) |prev, bits| {
            if ((!s.write and !prev.write) or mask & bits != 0) continue;
            disjoint += 1;
            if (prev.address_max >= lo and hi > prev.address_min) by_object += 1;
        }
    }
    const got = try count(std.testing.allocator, &sites, &.{}, &objects, &.{});
    try std.testing.expect(by_object > 0);
    try std.testing.expectEqual(disjoint, got.disjoint_site_pairs);
    try std.testing.expectEqual(by_object, got.pairs_separated_by_object);
}

test "the interval sweep matches direct enumeration including imported aliases" {
    var sites: [128]Site = undefined;
    var pairs: u64 = 0;
    var disjoint: u64 = 0;
    var no_extent: u64 = 0;
    var no_owner: u64 = 0;
    for (&sites, 0..) |*s, k| {
        const i: u32 = @intCast(k);
        const addr = if (i % 5 == 0) std.math.maxInt(u32) - i else (i * 17) % 32;
        s.* = .{
            .function = "",
            .instruction = "",
            .write = i % 3 == 0,
            .memory = i % 4,
            .imported_memory = i % 4 >= 2,
            .live_allocation = i % 5 != 0,
            .initial_pages = 0,
            .known_pages = 0,
            .address_min = addr,
            .address_max = addr + i % 5,
            .width_max = i % 7,
            .offset = i % 11,
        };
        for (sites[0..k]) |t| {
            if (!s.write and !t.write) continue;
            pairs += 1;
            if ((s.memory != t.memory and !(s.imported_memory and t.imported_memory)) or
                s.width_max == 0 or t.width_max == 0 or
                @as(u64, s.address_max) + s.offset + s.width_max <= @as(u64, t.address_min) + t.offset or
                @as(u64, t.address_max) + t.offset + t.width_max <= @as(u64, s.address_min) + s.offset)
            {
                disjoint += 1;
            } else if (s.imported_memory or t.imported_memory or !s.live_allocation or !t.live_allocation) {
                no_extent += 1;
            } else no_owner += 1;
        }
    }
    const counts = try count(std.testing.allocator, &sites, &.{}, &.{}, &.{});
    try std.testing.expectEqual(pairs, counts.distinct_site_pairs_with_write);
    try std.testing.expectEqual(disjoint, counts.disjoint_site_pairs);
    try std.testing.expectEqual(no_extent, counts.unresolved_pairs.missing_extent);
    try std.testing.expectEqual(no_owner, counts.unresolved_pairs.missing_owner);
}

test "moving objects retain gaps but never assume an equal base across sites" {
    const views = [_]RelativeView{
        .{ .name = "field", .offset = 32, .bytes = 4, .anchor = 1 },
        .{ .name = "other", .offset = 64, .bytes = 4, .anchor = 1 },
        .{ .name = "middle", .offset = 48, .bytes = 4, .anchor = 1 },
    };
    const left = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4095, .width_max = 4, .offset = 0, .live_allocation = true, .relative_anchor = .{ .low = 100, .high = 104 }, .relative_extents = &.{ 0, 1 } };
    var right = left;
    right.write = false;
    right.relative_extents = &.{2};
    const a = std.testing.allocator;
    const gap = try count(a, &.{ left, right }, &.{}, &.{}, &views);
    try std.testing.expectEqual(1, gap.pairs_separated_by_object);
    // Different placements of the same anchor can put middle over other.
    right.relative_anchor.?.high = 116;
    const moving = try count(a, &.{ left, right }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, moving.disjoint_site_pairs);
    try std.testing.expectEqual(0, moving.additional_pairs_separate_while_live);
    var bound = left;
    bound.projection_anchor = 1;
    right.projection_anchor = 1;
    const scoped = try count(a, &.{ bound, right }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, scoped.disjoint_site_pairs);
    try std.testing.expectEqual(1, scoped.pairs_separated_by_projection_while_live);
    right.projection_anchor = 2;
    try std.testing.expectEqual(0, (try count(a, &.{ bound, right }, &.{}, &.{}, &views)).additional_pairs_separate_while_live);
    right.projection_anchor = 1;
    right.relative_extents = &.{ 1, 2 };
    try std.testing.expectEqual(0, (try count(a, &.{ bound, right }, &.{}, &.{}, &views)).additional_pairs_separate_while_live);
    right.relative_extents = &.{2};
    right.live_allocation = false;
    try std.testing.expectEqual(0, (try count(a, &.{ bound, right }, &.{}, &.{}, &views)).additional_pairs_separate_while_live);
    right.live_allocation = true;
    right.relative_anchor = null;
    const missing = try count(a, &.{ left, right }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, missing.disjoint_site_pairs);
}

test "absolute separation uses all moving bases and all relative alternatives" {
    const views = [_]RelativeView{
        .{ .name = "field", .offset = 32, .bytes = 128, .anchor = 1 },
        .{ .name = "prefix", .offset = 0, .bytes = 32, .anchor = 1 },
    };
    const a = std.testing.allocator;
    var moving = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4095, .width_max = 4, .offset = 0, .live_allocation = true, .relative_anchor = .{ .low = 128, .high = 256 }, .relative_extents = &.{0}, .relative_spans = &.{.{ .view = 0, .start = 96, .end = 100 }} };
    var other = Site{ .function = "", .instruction = "", .write = false, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 0, .width_max = 4, .offset = 0 };
    for ([_]u32{ 220, 221, 355, 356 }, [_]usize{ 1, 0, 0, 1 }) |address, expected| {
        other.address_min = address;
        other.address_max = address;
        try std.testing.expectEqual(expected, (try count(a, &.{ moving, other }, &.{}, &.{}, &views)).disjoint_site_pairs);
    }
    other.address_min = 180;
    other.address_max = 180;
    moving.relative_extents = &.{ 0, 1 };
    try std.testing.expectEqual(0, (try count(a, &.{ moving, other }, &.{}, &.{}, &views)).disjoint_site_pairs);
    moving.relative_extents = &.{0};
    moving.relative_spans = &.{.{ .view = 0, .start = 96, .end = 161 }};
    try std.testing.expectEqual(0, (try count(a, &.{ moving, other }, &.{}, &.{}, &views)).disjoint_site_pairs);
}

test "checked tails separate from fixed prefixes only across a complete set of bindings" {
    const views = [_]RelativeView{
        .{ .name = "header", .offset = 0, .bytes = 32, .anchor = 1 },
        .{ .name = "payload", .offset = 32, .bytes = 0, .anchor = 1, .flexible = true, .prefix = 0 },
        .{ .name = "field", .offset = 64, .bytes = 32, .anchor = 1 },
    };
    const a = std.testing.allocator;
    var fixed = Site{ .function = "", .instruction = "", .write = true, .memory = 0, .initial_pages = 1, .known_pages = 1, .address_min = 0, .address_max = 4095, .width_max = 4, .offset = 0, .live_allocation = true, .relative_anchor = .{ .low = 128, .high = 256 }, .relative_extents = &.{0}, .projection_anchor = 1 };
    var tail = fixed;
    tail.relative_extents = &.{};
    const checked = @import("proof_report.zig").CheckedView{ .view = 1, .guard = 4, .function_index = 0, .instruction_index = 1 };
    tail.checked_views = &.{checked};
    const scoped = try count(a, &.{ fixed, tail }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, scoped.disjoint_site_pairs);
    try std.testing.expectEqual(1, scoped.pairs_separated_by_projection_while_live);
    tail.projection_anchor = null;
    try std.testing.expectEqual(0, (try count(a, &.{ fixed, tail }, &.{}, &.{}, &views)).additional_pairs_separate_while_live);
    tail.relative_anchor.?.low = 256;
    try std.testing.expectEqual(1, (try count(a, &.{ fixed, tail }, &.{}, &.{}, &views)).pairs_separated_by_object);
    tail.projection_anchor = 1;
    tail.checked_views = &.{ checked, .{ .view = 0, .guard = null, .function_index = 1, .instruction_index = 2 } };
    const mixed = try count(a, &.{ fixed, tail }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, mixed.disjoint_site_pairs + mixed.additional_pairs_separate_while_live);
    tail.checked_views = &.{checked};
    fixed.relative_extents = &.{2};
    for ([_]Site{ fixed, tail }) |s| {
        const pending = try count(a, &.{ s, tail }, &.{}, &.{}, &views);
        try std.testing.expectEqual(0, pending.disjoint_site_pairs + pending.additional_pairs_separate_while_live);
    }
    fixed.relative_extents = &.{0};
    tail.checked_views = &.{.{ .view = 1, .guard = null, .function_index = 0, .instruction_index = 1 }};
    const missing = try count(a, &.{ fixed, tail }, &.{}, &.{}, &views);
    try std.testing.expectEqual(0, missing.disjoint_site_pairs + missing.additional_pairs_separate_while_live);
}
