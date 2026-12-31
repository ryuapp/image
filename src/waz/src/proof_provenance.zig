//! Demand-driven provenance over the linked SSA graph. Edges point from
//! a use to every possible producer. Allocation IDs identify instructions,
//! not dynamic instances. No provenance fact grants a lifetime.
const std = @import("std");
const opcode = @import("opcode.zig");
const report = @import("proof_report.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const Projection = @import("proof_relative.zig").Projection;
const none = std.math.maxInt(u32);
// Candidate provenance may follow arithmetic, masks and storage edges.
// Only these explicit transfers also preserve the actual i32 value.
// A literal can rule out an incoming path, but cannot confer an object.
const Transfer = union(enum) { unknown, forward, constant: u32 };

const Node = struct {
    transfer: Transfer = .unknown,
    through_cell: bool = false,
    first: u32 = none,
    stop: ?@import("memory_ssa.zig").Stop = null,
    unknown: ?@import("memory_ssa.zig").Unknown = null,
    allocation: u32 = none,
    reservation: u32 = none,
    indexed_base: ?u32 = null,
    leaf: enum { internal, external, literal, load, unresolved } = .internal,
    stamp: u32 = 0,
    first_visit: u32 = none,
};

// A call ID is the nonzero SSA result of the invocation. Pushing a
// fifth ID discards only the oldest binding. Popping an empty string
// conservatively enumerates all callers. Globals erase the entire string.
const Context = u128;
const Visit = struct {
    node: u32,
    context: Context,
    next: u32,
    distance: u32,
    widened: bool = false,
};
const Edge = struct { source: u32, offset: u32, next: u32, call: u32 = 0, kind: enum { plain, enter, leave, global } = .plain };
const Frame = struct { base: u32, args: u32, results: u32 };
const Difference = struct {
    sum: u32,
    table: u32,
    delta: u32,
    member: u32,
    origin: u32,

    // table + (member - origin). Defer the second edge until the
    // graph contains all incoming arguments, including later callers.
    fn recognize(r: *const report.Report, code: []const Inst, ssa: anytype, base: u32, dest: u32, x: u32, y: u32) ?Difference {
        for ([_]u32{ x, y }, [_]u32{ y, x }) |delta, table| {
            if (delta == 0 or delta > code.len or code[delta - 1].op != 107) continue;
            const sub = ssa.uses[delta - 1];
            if (sub.y == 0 or sub.y >= delta) continue;
            const ref = code[sub.y - 1];
            const id = ref.object orelse continue;
            if (ref.op != 65 or ref.arg != r.static_objects[id].base) continue;
            return .{ .sum = dest, .table = base + table, .delta = base + delta, .member = base + sub.x, .origin = id };
        }
        return null;
    }
};
// Describe a leaf in the original linked function, without retaining
// pointers to the scratch graph. A phi index is an SSA ID, not a PC.
fn locate(id: u32, frames: []const Frame, funcs: anytype, kind: @FieldType(report.Frontier, "kind")) report.Frontier {
    var lo: usize = 0;
    var hi = frames.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (frames[mid].args <= id) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return .{ .kind = kind, .location = .global, .index = id };
    const frame = frames[lo - 1];
    const d = funcs[lo - 1];
    var result = report.Frontier{ .kind = kind, .location = .ssa, .index = id -| frame.base, .function_index = @intCast(lo - 1), .function = d.name };
    if (id < frame.results) {
        result.location = .parameter;
        result.index = id - frame.args;
    } else if (id < frame.base) {
        result.location = .result;
        result.index = id - frame.results;
    } else if (d.lowered) |body| {
        if (result.index != 0 and result.index <= body.code.items.len) {
            result.location = .instruction;
            result.index -= 1;
        }
    }
    return result;
}

// Check the complete source set again with the call bindings that can
// actually reach a use. Keep the unconditional report intact. Numeric
// bounds alone never identify an allocation or discard a pointer source.
pub const CallSources = struct {
    graph: *Graph,
    frames: []const Frame,
    address: ?u32,
    forwarded: *[]const Projection,

    // Only the original SSA address may supply lenders. Rewriting a
    // value to its numeric equivalent does not preserve the loan.
    pub fn retainOrigins(self: CallSources, origins: []const Projection) !void {
        if (self.address == null or self.forwarded.*.len != 0 or origins.len == 0) return;
        self.forwarded.* = try self.graph.a.dupe(Projection, origins);
    }

    pub fn covered(self: CallSources, family: @import("proof_invocations.zig"), block: u32, objects: []const u32) !bool {
        const g = self.graph;
        const address = self.address orelse return false;
        const key = try g.beginWalk();
        defer g.finishWalk();
        for (family.paths, 0..) |path, i| {
            if (!family.reaches(i, block)) continue;
            // Forget outer bindings. The normal graph walk widens to
            // all callers when this binding is consumed or escapes.
            const call = self.frames[path.caller].base + @as(u32, @intCast(path.pc)) + 1;
            try g.push(key, address, 0, call);
        }
        if (g.queue.items.len == 0) return false;
        var cursor: usize = 0;
        var witnessed = false;
        while (cursor < g.queue.items.len) : (cursor += 1) {
            const v = g.visits.items[g.queue.items[cursor]];
            const id = g.nodes[v.node].allocation;
            if (id != none) {
                const obj = g.sources.items[id].object orelse return false;
                if (std.mem.indexOfScalar(u32, objects, obj) == null) return false;
                witnessed = true;
            }
            _ = try g.follow(key, v);
        }
        return witnessed;
    }
};

const Graph = struct {
    epoch: u32 = 0,
    a: A,
    nodes: []Node,
    edges: std.ArrayList(Edge) = .empty,
    sources: std.ArrayList(report.Source) = .empty,
    reservations: std.ArrayList(report.Reservation) = .empty,
    bindings: std.ArrayList(struct { token: u32, next: u32 }) = .empty,
    visits: std.ArrayList(Visit) = .empty,
    splits: usize = 0,
    queue: std.ArrayList(u32) = .empty,

    // Walk only exact value transfers. Enumerate all callers even when a
    // particular use is more constrained. A cycle needs a concrete seed.
    // Unknown values, folded displacements and external entries fail closed.
    fn exactBases(g: *const Graph, objects: []const report.StaticObject, start: u32, origin: ?u32) bool {
        var todo: [128]u32 = undefined;
        todo[0] = start;
        var len: usize = 1;
        var head: usize = 0;
        var seeded = false;
        while (head < len) : (head += 1) {
            const n = g.nodes[todo[head]];
            if (n.leaf != .internal) return false;
            switch (n.transfer) {
                .unknown => return false,
                .constant => |address| {
                    if (n.allocation == none) return false;
                    const id = g.sources.items[n.allocation].object orelse return false;
                    const obj = objects[id];
                    if (address != obj.base) return false;
                    if (origin) |first| {
                        const ref = objects[first];
                        if (obj.memory != ref.memory or obj.base < ref.base) return false;
                        if (id != first and (ref.parent == null or obj.parent != ref.parent)) return false;
                    }
                    seeded = true;
                },
                .forward => {
                    if (n.first == none) return false;
                    var edge = n.first;
                    while (edge != none) {
                        const e = g.edges.items[edge];
                        edge = e.next;
                        if (e.offset != 0) return false;
                        if (std.mem.indexOfScalar(u32, todo[0..len], e.source) != null) continue;
                        if (len == todo.len) return false;
                        todo[len] = e.source;
                        len += 1;
                    }
                },
            }
        }
        return seeded;
    }

    // Placement has multiple producers but only one commitment event.
    // Retain every binding without introducing new pointer flow edges.
    fn bindReservation(g: *Graph, id: u32, token: u32) !void {
        const node = &g.nodes[id];
        try g.bindings.append(g.a, .{ .token = token, .next = node.reservation });
        node.reservation = @intCast(g.bindings.items.len - 1);
    }

    fn connect(g: *Graph, dest: u32, src: u32, offset: u32) !void {
        const n = &g.nodes[dest];
        try g.edges.append(g.a, .{ .source = src, .offset = offset, .next = n.first });
        n.first = @intCast(g.edges.items.len - 1);
    }

    fn callEdge(g: *Graph, dest: u32, src: u32, call: u32, entering: bool) !void {
        try g.connect(dest, src, 0);
        const e = &g.edges.items[g.nodes[dest].first];
        e.kind = if (entering) .enter else .leave;
        e.call = call;
    }

    pub fn recordEdge(g: *Graph, load: u32, value: u32) !void {
        // A stored value may outlive its call frame. Never inherit the
        // reader's call string, offset guarantee or allocation epoch.
        std.debug.assert(g.nodes[load].leaf == .load);
        try g.connect(load, value, none);
        g.edges.items[g.nodes[load].first].kind = .global;
    }

    // A merge can use two results of the same helper. The two results
    // must return to their own actuals, not every other call of that
    // helper. Keep displacements and widening local to each binding.
    fn push(g: *Graph, key: u32, id: u32, offset: u32, context: Context) !void {
        const n = &g.nodes[id];
        if (n.stamp != key) {
            n.stamp = key;
            n.first_visit = none;
        }
        var index = n.first_visit;
        var count: usize = 0;
        while (index != none) : (count += 1) {
            const v = &g.visits.items[index];
            if (v.context == context or v.context == 0) {
                if (v.distance >= offset) return;
                v.distance = if (v.widened) none else offset;
                v.widened = true;
                try g.queue.append(g.a, index);
                return;
            }
            index = v.next;
        }
        // Saturation introduces a wildcard. Previously queued bindings
        // remain live and the wildcard handles every further alternative.
        const binding = if (count == 0 or (count < 16 and g.splits < 65536)) context else 0;
        if (count != 0 and binding != 0) g.splits += 1;
        n.first_visit = try g.addVisit(.{ .node = id, .context = binding, .distance = offset, .next = n.first_visit });
    }

    fn addVisit(g: *Graph, v: Visit) !u32 {
        const index: u32 = @intCast(g.visits.items.len);
        try g.visits.append(g.a, v);
        try g.queue.append(g.a, index);
        return index;
    }

    // Restrict an exact finite set of incoming values by the range at
    // the use. Traverse the *complete* visit set, not the diagnostic
    // frontier (which contains only the first witness of each kind).
    // All dependencies of a forwarding cycle are present in this set.
    fn choices(g: *Graph, r: *report.Report, site: *report.Site, funcs: anytype, forwarded: *[]const Projection) !void {
        if (site.imported_memory) return;
        const info = site.provenance;
        if (info.derived or info.external or info.unresolved or info.loaded or info.other_memory) return;
        // Keep SSA definitions separate even when the storage is the same.
        // A global can preserve a value after its defining activation ends.
        var roots: std.array_hash_map.Auto(Projection, void) = .empty;
        defer roots.deinit(g.a);
        var direct = true;
        var covered = info.literal and !site.live_allocation and site.status != .unproven and site.width_max != 0;
        var objects: std.ArrayList(u32) = .empty;
        defer objects.deinit(g.a);
        for (g.visits.items) |visit| {
            const n = g.nodes[visit.node];
            if (n.through_cell) direct = false;
            switch (n.transfer) {
                .unknown => return,
                .forward => if (n.first == none) return,
                .constant => |value| {
                    // Filter the operand *before* applying the memarg.
                    if (value < site.address_min or value > site.address_max) continue;
                    if (n.allocation == none) return;
                    const src = g.sources.items[n.allocation];
                    const id = src.object orelse return;
                    if (direct) {
                        const ins = funcs[src.function_index].lowered.?.code.items[src.instruction_index];
                        if (ins.op == 65 and ins.arg == value and ins.object == id) {
                            try roots.put(g.a, .{ .function = src.function_index, .id = src.instruction_index + 1 }, {});
                        } else direct = false;
                    }
                    if (!covered) continue;
                    var exact = site.*;
                    exact.address_min = value;
                    exact.address_max = value;
                    // A maximum end for the joined pointer is not a
                    // per-object length. Check the complete transfer.
                    exact.end_bound = null;
                    covered = r.static_objects[id].covers(exact, 0);
                    if (std.mem.indexOfScalar(u32, objects.items, id) == null) try objects.append(g.a, id);
                },
            }
        }
        // The width may require an independent per-arm proof. The
        // activation pass still requires complete spatial evidence.
        if (direct) forwarded.* = try g.a.dupe(Projection, roots.keys());
        if (!covered or objects.items.len == 0) return;
        std.mem.sort(u32, objects.items, {}, std.sort.asc(u32));
        if (objects.items.len == 1 and r.static_objects[objects.items[0]].covers(site.*, 0)) {
            site.static_extent = objects.items[0];
        } else {
            site.static_alternatives = try r.a.dupe(u32, objects.items);
        }
        site.live_allocation = true;
    }

    fn beginWalk(g: *Graph) !u32 {
        g.epoch = try std.math.add(u32, g.epoch, 1);
        return g.epoch;
    }

    fn finishWalk(g: *Graph) void {
        g.queue.clearRetainingCapacity();
        g.visits.clearRetainingCapacity();
        g.splits = 0;
    }

    fn follow(g: *Graph, key: u32, visit: Visit) !bool {
        var constant_steps = true;
        var link = g.nodes[visit.node].first;
        while (link != none) {
            const e = g.edges.items[link];
            link = e.next;
            const context = switch (e.kind) {
                .plain => visit.context,
                .global => 0,
                .enter => (visit.context << 32) | e.call,
                .leave => blk: {
                    if (visit.context != 0 and @as(u32, @truncate(visit.context)) != e.call) continue;
                    break :blk visit.context >> 32;
                },
            };
            if (e.offset == none) constant_steps = false;
            try g.push(key, e.source, visit.distance +| e.offset, context);
        }
        return constant_steps;
    }

    fn resolve(g: *Graph, r: *report.Report, site: *report.Site, addr: u32, frames: []const Frame, funcs: anytype, residues: u64, roots: *[]const Projection) !void {
        const key = try g.beginWalk();
        defer g.finishWalk();
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(g.a);
        var reservations: std.ArrayList(u32) = .empty;
        defer reservations.deinit(g.a);
        var bases: std.ArrayList(u32) = .empty;
        defer bases.deinit(g.a);
        var room: u32 = none;
        var deferred = false;
        // Keep loss of precision in a numeric induction separate from
        // loss of identity. A phi of constant pointer steps preserves the
        // allocation even when the distance domain widens to infinity.
        var constant_steps = true;
        var info = &site.provenance;
        try g.push(key, addr, 0, 0);
        var witnesses: [4]report.Frontier = undefined;
        var count: usize = 0;
        var cursor: usize = 0;
        while (cursor < g.queue.items.len) : (cursor += 1) {
            const visit = g.visits.items[g.queue.items[cursor]];
            const id = visit.node;
            const n = g.nodes[id];
            // These are independent diagnostic channels. A checked range
            // can be shared, and a table base carries no allocation size.
            var binding = n.reservation;
            while (binding != none) : (binding = g.bindings.items[binding].next) {
                const token = g.bindings.items[binding].token;
                const source = g.reservations.items[token];
                if (source.memory == site.memory and std.mem.indexOfScalar(u32, reservations.items, token) == null)
                    try reservations.append(g.a, token);
            }
            if (n.indexed_base) |k| {
                if (std.mem.indexOfScalar(u32, bases.items, k) == null) try bases.append(g.a, k);
            }
            if (visit.distance != 0) info.derived = true;
            if (visit.distance == none) info.uncertain_offset = true;
            if (n.allocation != none) {
                const source = g.sources.items[n.allocation];
                if (source.layout_cursor != null or source.object != null) deferred = true;
                if (source.memory != site.memory) info.other_memory = true;
                if (std.mem.indexOfScalar(u32, ids.items, n.allocation) == null)
                    try ids.append(g.a, n.allocation);
                if (source.object != null) continue;
                if (visit.distance > source.guaranteed_bytes) info.uncertain_offset = true;
                room = @min(room, source.guaranteed_bytes -| visit.distance);
            } else {
                const kind: ?@FieldType(report.Frontier, "kind") = switch (n.leaf) {
                    .literal => .literal,
                    .external => if (visit.context == 0 or n.first == none) .external else null,
                    .load => .load,
                    .unresolved => .unresolved,
                    .internal => if (n.first == none) .unresolved else null,
                };
                if (kind) |k| {
                    const seen = switch (k) {
                        .literal => &info.literal,
                        .external => &info.external,
                        .load => &info.loaded,
                        .unresolved => &info.unresolved,
                    };
                    if (!seen.*) {
                        seen.* = true;
                        witnesses[count] = locate(id, frames, funcs, k);
                        witnesses[count].memory_stop = n.stop;
                        witnesses[count].memory_unknown = n.unknown;
                        count += 1;
                    }
                }
            }
            if (!try g.follow(key, visit)) constant_steps = false;
        }
        if (deferred) try g.choices(r, site, funcs, roots);
        if (count != 0) info.frontier = try r.a.dupe(report.Frontier, witnesses[0..count]);
        info.reservations = try publish(r.a, reservations.items);
        info.static_bases = try publish(r.a, bases.items);
        if (ids.items.len == 0) return;
        std.mem.sort(u32, ids.items, {}, std.sort.asc(u32));
        info.sources = try r.a.dupe(u32, ids.items);
        // A linked object exists for the instance lifetime. Require a
        // single unambiguous identity and independent physical backing.
        // In this case the separate absolute interval check below is
        // mandatory. Never use a widened distance to infer remaining size.
        if (deferred and constant_steps and !info.literal and !info.external and !info.loaded and !info.unresolved and !info.other_memory) {
            const object = g.sources.items[ids.items[0]].object orelse return;
            for (ids.items[1..]) |id| if (g.sources.items[id].object != object) return;
            if (r.static_objects[object].covers(site.*, residues)) {
                site.static_extent = object;
                if (site.status != .unproven) site.live_allocation = true;
            }
        }
        if (deferred or info.literal or info.external or info.loaded or info.unresolved or info.other_memory or info.uncertain_offset) return;
        info.guaranteed_bytes = room;
        if (site.status == .unproven and @as(u64, site.offset) + site.width_max <= room)
            site.status = .interval;
    }
};

fn publish(a: A, ids: []u32) ![]const u32 {
    if (ids.len == 0) return &.{};
    std.mem.sort(u32, ids, {}, std.sort.asc(u32));
    return a.dupe(u32, ids);
}

// Preserve the displacement in base + stride * index as a possible
// static table origin. It is neither an allocation nor an extent.
fn scaled(code: []const Inst, s: anytype, id: u32) bool {
    if (id == 0 or id > code.len) return false;
    const u = s.uses[id - 1];
    return switch (code[id - 1].op) {
        108 => (literal(code, u.x) orelse literal(code, u.y) orelse 0) > 1,
        116 => (literal(code, u.y) orelse 0) & 31 != 0,
        else => false,
    };
}

fn literal(code: []const Inst, id: u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const ins = code[id - 1];
    return if (ins.op == 65 and ins.object == null) ins.arg else null;
}

// The initial walk sees the unsplit range of a request. Import the
// common lower bound only after storage and path refinement has met
// every incoming edge. A layout step alone never grants live capacity.
fn refineRequests(sources: []report.Source, funcs: anytype, ctx: anytype) void {
    const rows = ctx.relative orelse return;
    for (sources) |*src| {
        if (src.object != null or src.relative_view != null) continue;
        const f = src.function_index;
        const pc = src.instruction_index;
        const call = funcs[f].lowered.?.code.items[pc];
        if (call.op != 16 or call.give != 1) continue;
        const effect = ctx.effects[call.arg];
        const allocated = src.layout_cursor == null;
        if (allocated and (effect.kind != .allocate or effect.mem != src.memory)) continue;
        const ssa = ctx.effects[f].ssa orelse continue;
        const args = ssa.uses[pc].args;
        if (args.len == 0) continue;
        const id = args[args.len - 1];
        if (id == 0 or id >= rows[f].len) continue;
        const size = rows[f][id];
        if (size.low > size.high) continue;
        src.requested_min = @max(src.requested_min, size.low);
        if (allocated) src.guaranteed_bytes = @min(src.requested_min, effect.bound);
    }
}

pub fn analyze(r: *report.Report, funcs: anytype, memories: anytype, original: anytype, starts: []const usize) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const layout = try @import("proof_layout.zig").init(a, funcs, original);
    var ctx = if (layout.complete) try @import("memory_ssa.zig").refine(a, r, funcs, memories, original, starts) else original;
    // Inductive invariant for private cursors. A write can preserve the
    // exact base only if its SSA definition carries that same storage id.
    // Otherwise keep all incoming definitions in the graph, but do not
    // allow static path replay to stop at a read of this global.
    const stable = try a.dupe(?u32, r.initial_objects);
    const GlobalDefs = @import("proof_global_defs.zig");
    var globals: GlobalDefs = .{};
    var definitions: GlobalDefs.Definitions = .empty;
    defer definitions.deinit(a);
    const frames = try a.alloc(Frame, funcs.len);
    // Distinguish an instance's initial definition from the phi collecting
    // all stores. Reaching a known initializer must never hide a later write.
    const seed_base = ctx.globals.len;
    var size: usize = seed_base + r.initial_objects.len;
    for (ctx.effects, frames, funcs) |effect, *frame, d| {
        const args = size;
        size += d.params.len;
        const results = size;
        size += d.results.len;
        if (size > 4_000_000) return;
        frame.* = .{ .args = @intCast(args), .results = @intCast(results), .base = @intCast(size) };
        if (effect.ssa) |ssa| size += ssa.size;
    }
    if (size > 4_000_000) return;
    var g = Graph{ .a = a, .nodes = try a.alloc(Node, size) };
    var differences: std.ArrayList(Difference) = .empty;
    @memset(g.nodes, .{});
    const addresses = try a.alloc(u32, r.sites.items.len);
    const pcs = try a.alloc(usize, addresses.len);
    const relocations = try a.alloc(?u32, addresses.len);
    @memset(relocations, null);
    @memset(addresses, none);
    for (ctx.globals, 0..) |_, i| {
        if (i < r.initial_objects.len and r.initial_objects[i] != null) {
            try g.connect(@intCast(i), @intCast(seed_base + i), 0);
            continue;
        }
        g.nodes[i].leaf = if (ctx.initial[i].lo == ctx.initial[i].hi) .literal else .external;
    }
    for (funcs, ctx.effects, frames, 0..) |d, fx, f, i| {
        if (ctx.old[i].external) for (g.nodes[f.args..f.results]) |*n| {
            n.leaf = .external;
        };
        const ssa = fx.ssa orelse {
            // Without the body graph we cannot enumerate all calls.
            if (d.lowered) |body| if (body.code.items.len != 0) return;
            for (g.nodes[f.results..f.base]) |*n| n.leaf = .external;
            continue;
        };
        // Parameters and results have one edge for every call or
        // reachable normal return, subject to the call-string binding.
        if (layout.complete) for (g.nodes[f.args..f.base]) |*n| {
            n.transfer = .forward;
        };
        const cfg = fx.graph.?;
        const code = d.lowered.?.code.items;
        const base = f.base;
        g.nodes[base].leaf = .unresolved;
        // Use definition-time bounds, never a fact learned after a call.
        var numeric: ?@import("proof_dataflow.zig") = null;
        for (code, 0..) |ins, pc| {
            if (ins.op != 16) continue;
            const kind = ctx.effects[ins.arg].kind;
            const first = ssa.uses[pc].x;
            const sum = first > 0 and first <= code.len and code[first - 1].op == 106;
            if (kind != .allocate and layout.steps[ins.arg] == null and
                !(sum and fx.kind == .unknown and (kind == .range or kind == .extend))) continue;
            var summary = report.Report{ .a = a, .collecting = true, .use_prior = r.use_prior };
            var state = try @import("proof.zig").State.init(&summary, d.name, d.locals.len, d.params.len);
            @memcpy(state.locals[0..d.params.len], ctx.old[i].args);
            state.pages = try a.alloc(u32, memories.len);
            state.ceilings = try a.alloc(u32, memories.len);
            for (memories, state.pages, state.ceilings) |m, *lo, *hi| {
                lo.* = m.lo;
                hi.* = m.hi orelse 65536;
            }
            var frame = ctx;
            frame.at = i;
            numeric = try @import("proof_dataflow.zig").solve(&state, frame, code);
            break;
        }
        var pos = starts[i];
        for (cfg.blocks, ssa.blocks, 0..) |block, phi, b| {
            if (!block.reachable or block.start == code.len) continue;
            for (phi.live) |slot| {
                const to = base + phi.first + slot;
                g.nodes[to].transfer = .forward;
                if (b == 0) {
                    if (slot < d.params.len) try g.connect(to, f.args + slot, 0) else {
                        g.nodes[to].leaf = .literal;
                        g.nodes[to].transfer = .{ .constant = 0 };
                    }
                }
                for (block.incoming) |k| {
                    const e = cfg.edges[k];
                    if (cfg.blocks[e.from].reachable)
                        try g.connect(to, base + ssa.argument(cfg, e, slot), 0);
                }
            }
        }
        const exit = cfg.blocks[cfg.blocks.len - 1];
        for (exit.incoming) |k| {
            const from = cfg.edges[k].from;
            if (!cfg.blocks[from].reachable) continue;
            for (0..d.results.len) |j| {
                const id = ssa.returnValue(cfg.edges[k], d.results.len, j) orelse return;
                try g.connect(f.results + @as(u32, @intCast(j)), base + id, 0);
            }
        }
        for (code, ssa.uses, 0..) |ins, use, pc| {
            const live = cfg.blocks[cfg.block_at[pc]].reachable;
            const bulk = ins.op == opcode.misc + 8 or ins.op == opcode.misc + 10 or ins.op == opcode.misc + 11;
            if (bulk or opcode.memoryAlignment(ins.op) != null) {
                const count: usize = if (ins.op == opcode.misc + 10) 2 else 1;
                if (pos + count > starts[i + 1]) return;
                if (live) {
                    @memset(pcs[pos..][0..count], pc);
                    addresses[pos] = base + use.x;
                    if (ins.object) |object| {
                        relocations[pos] = @intCast(g.sources.items.len);
                        try g.sources.append(a, .{ .object = object, .function = d.name, .function_index = @intCast(i), .instruction_index = @intCast(pc), .memory = r.static_objects[object].memory, .guaranteed_bytes = 0 });
                    }
                    if (count == 2) addresses[pos + 1] = base + use.y;
                }
                pos += count;
            }
            if (!live) continue;
            const dest = base + @as(u32, @intCast(pc + 1));
            const id = ins.arg;
            if (ins.op == 65) g.nodes[dest].transfer = .{ .constant = id };
            switch (ins.op) {
                16 => {
                    const callee = frames[id];
                    for (use.args, 0..) |arg, j| try g.callEdge(callee.args + @as(u32, @intCast(j)), base + arg, dest, false);
                    const effect = ctx.effects[id];
                    // Track explicit (base, size) reservations through the
                    // same SSA edges as allocation results. A mutable global
                    // identifies possible producers only, even across calls.
                    const check = layout.viewMemory(code, ssa, pc);
                    if ((check != null or effect.kind == .range or effect.kind == .extend) and fx.kind == .unknown and use.x != 0) {
                        const origin = if (use.x <= code.len) code[use.x - 1] else null;
                        const slot = if (origin) |v| (if (v.op == 35 and v.aux == 0) v.arg else null) else null;
                        const token: u32 = @intCast(g.reservations.items.len);
                        var res = report.Reservation{ .function_index = @intCast(i), .function = d.name, .memory = check orelse effect.mem, .kind = if (check != null) .check else .reserve, .instruction_index = @intCast(pc), .global = slot };
                        if (check == null) if (numeric) |*flow| {
                            res.prefix = try @import("proof_partitions.zig").infer(r.a, flow, r.static_objects, effect.mem, use.x, effect.bound);
                        };
                        try g.reservations.append(a, res);
                        if (res.prefix) |prefix| {
                            for (prefix.boundaries) |mark| try g.bindReservation(base + mark, token);
                        } else try g.bindReservation(slot orelse base + use.x, token);
                    }
                    const cursor = layout.steps[id];
                    const planned = if (cursor) |c| layout.target(c) else null;
                    if ((effect.kind == .allocate or planned != null) and ins.give == 1 and use.args.len != 0) {
                        const size_id = use.args[use.args.len - 1];
                        const bytes = if (numeric) |n| n.bounds[size_id].lo else literal(code, size_id) orelse 0;
                        g.nodes[dest].allocation = @intCast(g.sources.items.len);
                        try g.sources.append(a, .{ .function = d.name, .function_index = @intCast(i), .instruction_index = @intCast(pc), .memory = planned orelse effect.mem, .guaranteed_bytes = if (planned != null) 0 else @min(bytes, effect.bound), .layout_cursor = cursor, .requested_min = bytes });
                    } else for (0..ins.give) |j| {
                        const index: u32 = @intCast(j);
                        const target = if (ins.give == 1) dest else base + use.results + index;
                        g.nodes[target].transfer = .forward;
                        try g.callEdge(target, callee.results + index, dest, true);
                    }
                },
                35 => if (ins.aux == 0) {
                    g.nodes[dest].through_cell = true;
                    if (try globals.find(a, funcs, ctx, layout, i, pc, id)) |sources| {
                        const values = try a.alloc(GlobalDefs.Value, sources.len);
                        try definitions.put(a, dest, values);
                        g.nodes[dest].transfer = .forward;
                        for (sources, values) |src, *value| {
                            value.* = .{ .f = src.f, .value = src.value };
                            const owner = frames[src.f].base;
                            if (src.enter) |call| {
                                try g.callEdge(dest, owner + src.value, base + call + 1, true);
                            } else if (src.caller != null and !src.transitive) {
                                try g.callEdge(dest, owner + src.value, owner + @as(u32, @intCast(src.caller.? + 1)), false);
                            } else {
                                try g.connect(dest, owner + src.value, 0);
                                if (src.transitive) g.edges.items[g.nodes[dest].first].kind = .global;
                            }
                        }
                    } else {
                        if (id < r.initial_objects.len) if (r.initial_objects[id]) |object| {
                            const seed = &g.nodes[seed_base + id];
                            if (seed.allocation == none) {
                                const obj = r.static_objects[object];
                                seed.allocation = @intCast(g.sources.items.len);
                                seed.transfer = .{ .constant = obj.base };
                                try g.sources.append(a, .{ .object = object, .function = d.name, .function_index = @intCast(i), .instruction_index = @intCast(pc), .memory = obj.memory, .guaranteed_bytes = 0 });
                            }
                        };
                        try g.connect(dest, id, 0);
                        g.edges.items[g.nodes[dest].first].kind = .global;
                    }
                } else {
                    g.nodes[dest].leaf = .literal;
                },
                36 => {
                    if (id < stable.len) if (stable[id]) |object| {
                        const reset = use.x != 0 and use.x <= code.len and
                            code[use.x - 1].op == 65 and code[use.x - 1].object == object and
                            code[use.x - 1].arg == r.static_objects[object].base;
                        if (!reset) stable[id] = null;
                    };
                    try g.connect(id, base + use.x, 0);
                },
                27 => {
                    g.nodes[dest].transfer = .forward;
                    try g.connect(dest, base + use.x, 0);
                    try g.connect(dest, base + use.y, 0);
                },
                40 => {
                    const reaching = use.memory orelse {
                        g.nodes[dest].leaf = .load;
                        g.nodes[dest].stop = use.stop;
                        g.nodes[dest].unknown = use.unknown;
                        continue;
                    };
                    for (reaching.callers) |src| {
                        const caller = frames[src.function].base;
                        if (src.direct) {
                            try g.callEdge(dest, caller + src.value, caller + src.pc + 1, false);
                        } else {
                            // A transitive definition crosses multiple frames.
                            // Matching only the last call would discard paths.
                            // Forget the context and follow every producer.
                            try g.connect(dest, caller + src.value, 0);
                            g.edges.items[g.nodes[dest].first].kind = .global;
                        }
                    }
                    for (reaching.stores) |store| try g.connect(dest, base + ssa.uses[store].y, 0);
                },
                65, 66 => if (ins.object) |index| {
                    const obj = r.static_objects[index];
                    g.nodes[dest].allocation = @intCast(g.sources.items.len);
                    try g.sources.append(a, .{ .object = index, .function = d.name, .function_index = @intCast(i), .instruction_index = @intCast(pc), .memory = obj.memory, .guaranteed_bytes = 0 });
                } else {
                    g.nodes[dest].leaf = .literal;
                },
                167, 172, 173 => try g.connect(dest, base + use.x, 0),
                // Widening an address before an add/sub and wrapping it
                // back preserves possible origins, not an exact distance.
                124, 125 => {
                    try g.connect(dest, base + use.x, none);
                    if (ins.op == 124) try g.connect(dest, base + use.y, none);
                },
                106, 107 => {
                    if (ins.op == 106) {
                        if (scaled(code, ssa, use.x)) g.nodes[dest].indexed_base = literal(code, use.y);
                        if (scaled(code, ssa, use.y)) g.nodes[dest].indexed_base = literal(code, use.x);
                    }
                    if (literal(code, use.y)) |v| {
                        try g.connect(dest, base + use.x, if (ins.op == 106) v else 0 -% v);
                    } else if (ins.op == 106 and literal(code, use.x) != null) {
                        try g.connect(dest, base + use.y, literal(code, use.x).?);
                    } else {
                        if (ins.op == 106) {
                            if (Difference.recognize(r, code, ssa, base, dest, use.x, use.y)) |diff| {
                                try g.connect(dest, diff.table, none);
                                try differences.append(a, diff);
                                continue;
                            }
                            try g.connect(dest, base + use.y, none);
                        }
                        try g.connect(dest, base + use.x, none);
                    }
                },
                113, 114, 115 => {
                    if (literal(code, use.x) == null) try g.connect(dest, base + use.x, none);
                    if (literal(code, use.y) == null) try g.connect(dest, base + use.y, none);
                },
                else => if (ins.give == 1) {
                    g.nodes[dest].leaf = if (opcode.memoryAlignment(ins.op) != null) .load else .unresolved;
                },
            }
        }
        if (pos != starts[i + 1]) return;
    }
    // The difference of ordered sibling bases is a byte count, not
    // another candidate for the resulting pointer. Numeric analysis
    // still has to prove every offset fits the chosen destination.
    for (differences.items) |d| {
        if (layout.complete and g.exactBases(r.static_objects, d.member, d.origin) and
            g.exactBases(r.static_objects, d.table, null)) continue;
        try g.connect(d.sum, d.delta, none);
    }
    if (layout.complete) for (g.reservations.items) |*res| {
        if (res.prefix) |*prefix| prefix.publications = try @import("proof_partitions.zig").publications(a, r, funcs, ctx, res.*);
    };
    r.reservation_sources = try r.a.dupe(report.Reservation, g.reservations.items);
    var constraints = try @import("proof_residues.zig").Constraints.init(a, funcs.len);
    if (layout.complete) try @import("proof_ranges.zig").infer(r, funcs, ctx, frames, starts, addresses, &definitions, &constraints);
    for (frames, ctx.effects, 0..) |frame, fx, j| {
        for (starts[j]..starts[j + 1]) |i| {
            const id = addresses[i] -% frame.base;
            if (addresses[i] == none or id >= fx.residues.len) continue;
            const bits = fx.residues[id];
            if (bits != 0 and bits != std.math.maxInt(u64))
                r.sites.items[i].address_residues = .{ @truncate(bits), @truncate(bits >> 32) };
        }
    }
    const storage = try @import("proof_storage.zig").analyze(a, funcs, ctx, starts, r.sites.items, pcs, addresses);
    // Keep the original SSA operands for numeric and field analysis. Only
    // provenance and escape tracing can substitute a path-proved origin.
    const resolved = try a.dupe(u32, addresses);
    const forwarded = try a.alloc([]const Projection, addresses.len);
    @memset(forwarded, &.{});
    // Only this verification run may observe masks conditioned on
    // its range and memory facts. Never mutate shared summaries.
    const effects = try a.dupe(@import("inference_effects.zig").Effect, ctx.effects);
    ctx.effects = effects;
    const live = if (layout.complete) try @import("proof_reachability.zig").classify(a, funcs, ctx, starts, pcs, r.sites.items) else @import("proof_reachability.zig"){};
    const live_layout = try live.invocations(a, ctx, layout);
    const numeric_layout = try live.withFallback(a, live_layout, layout);
    try @import("proof_storage.zig").refine(a, r, funcs, memories, ctx, numeric_layout, &live, starts, pcs, addresses, resolved, frames, storage, &constraints, effects);
    refineRequests(g.sources.items, funcs, ctx);
    r.allocation_sources = try r.a.dupe(report.Source, g.sources.items);
    try @import("proof_fields.zig").index(a, r, funcs, ctx, frames, starts, pcs, addresses, relocations, &g);
    var invocations = try @import("proof_invocations.zig").Cache.init(a, memories, r.use_prior, ctx);
    defer invocations.arena.deinit();
    for (frames, 0..) |f, j| {
        if (starts[j] == starts[j + 1]) continue;
        const code = funcs[j].lowered.?.code.items;
        for (starts[j]..starts[j + 1]) |i| {
            if (addresses[i] == none) continue;
            const pc = pcs[i];
            const site = &r.sites.items[i];
            try @import("proof_affine_interval.zig").publish(r.a, ctx, code, j, pc, addresses[i] - f.base, site);
            @import("proof_choice.zig").refineEnd(ctx, code, j, pc, addresses[i] - f.base, site);
            site.intersectCapacity(invocations.ceilings[site.memory]);
            if (!@import("proof_invocations.zig").isTransfer(code[pc].op)) continue;
            // Only reduce after collecting both operands of a copy.
            const copy = code[pc].op == opcode.misc + 10;
            if (copy and (i == starts[j] or addresses[i - 1] == none or pcs[i - 1] != pc)) continue;
            const length = ctx.effects[j].ssa.?.uses[pc].z;
            if (length == 0) continue;
            const ranges = @import("proof_ranges.zig");
            const operands = r.sites.items[i - @intFromBool(copy) .. i + 1];
            ranges.transfer(operands, ranges.guardedLimits(ctx, code, j, length));
        }
        for (starts[j]..starts[j + 1]) |i| {
            const addr = addresses[i];
            if (addr == none) continue;
            const site = &r.sites.items[i];
            if (site.copy_separation == .unknown) layout.proveCopy(funcs, ctx, site, j, pcs[i]);
            const low = ctx.effects[j].residues;
            const residues = if (addr - f.base < low.len) low[addr - f.base] else 0;
            if (residues != 0 and residues != std.math.maxInt(u64)) {
                const mask = if (site.address_residues) |bits| residues & (@as(u64, bits[0]) | (@as(u64, bits[1]) << 32)) else residues;
                if (mask != 0) {
                    site.address_residues = .{ @truncate(mask), @truncate(mask >> 32) };
                    site.intersectResidues(mask);
                }
            }
            try @import("proof_ranges.zig").intersectBounds(r.a, site);
            if (site.address_min == site.address_max) site.provenance.fixed_address = @as(u64, site.address_min) + site.offset;
            if (relocations[i]) |id| {
                // For a relocated memarg, the operand is an unsigned byte
                // index. Wasm adds the displacement without i32 wrapping.
                const object = r.allocation_sources[id].object.?;
                site.provenance.sources = try r.a.dupe(u32, &.{id});
                site.provenance.derived = true;
                const ins = funcs[j].lowered.?.code.items[pcs[i]];
                const valid = if (ins.projection_base) |source|
                    try @import("proof_static_path.zig").project(a, r, funcs, ctx, layout, site, j, pcs[i], addr - f.base, residues, stable, source, object)
                else
                    r.static_objects[object].covers(site.*, residues);
                if (valid) {
                    site.static_extent = object;
                    if (site.status != .unproven) site.live_allocation = true;
                }
                continue;
            }
            try g.resolve(r, site, resolved[i], frames, funcs, residues, &forwarded[i]);
            if (resolved[i] != addr) forwarded[i] = &.{};
            if (layout.complete) @import("proof_window_cursor.zig").prove(r, funcs, ctx, site, j, pcs[i], addr - f.base);
            @import("proof_chunk.zig").prove(funcs, ctx, r.static_objects, site, j, pcs[i], addr - f.base, stable);
            try @import("proof_static_path.zig").prove(a, r, funcs, ctx, layout, site, j, pcs[i], addr - f.base, residues, stable);
            try @import("proof_alternatives.zig").prove(r, funcs, ctx, layout, site, j, pcs[i], addr - f.base, residues, stable, &invocations, .{ .graph = &g, .forwarded = &forwarded[i], .frames = frames, .address = if (resolved[i] == addr) addr else null });
            try @import("proof_tuple_span.zig").prove(r, funcs, ctx, site, j, pcs[i], addr - f.base);
            try @import("proof_global_variant.zig").prove(a, r, funcs, ctx, layout, site, j, pcs[i], addr - f.base, stable);
            layout.prove(funcs, ctx, site, r.allocation_sources, j, pcs[i], addr - f.base, &invocations);
        }
        for (starts[j]..starts[j + 1]) |i| {
            if (addresses[i] == none or !r.sites.items[i].write) continue;
            const op = funcs[j].lowered.?.code.items[pcs[i]].op;
            if (!@import("proof_invocations.zig").isTransfer(op)) continue;
            const count: usize = if (op == opcode.misc + 10) 2 else 1;
            @import("proof_return_choice.zig").share(ctx, funcs, j, pcs[i], r.sites.items[i..][0..count]);
        }
    }
    try @import("proof_dynamic.zig").analyze(a, r, funcs, &invocations, ctx, layout, starts, pcs, addresses, frames);
    const relative = @import("proof_relative.zig");
    const projections = try a.alloc([]const relative.Projection, r.sites.items.len);
    @memset(projections, &.{});
    try @import("proof_views.zig").analyze(a, r, funcs, ctx, layout, starts, pcs, addresses, frames, projections);
    try relative.analyze(a, r, funcs, &invocations, ctx, layout, starts, pcs, addresses, frames, projections);
    if (try @import("proof_flex.zig").analyze(a, r, funcs, ctx, layout, live_layout, starts, pcs, addresses, frames, stable, &invocations, projections)) |replaces| {
        try @import("proof_published.zig").analyze(a, r, funcs, memories, ctx, layout, starts, pcs, addresses, frames, replaces);
        try @import("proof_append.zig").analyze(a, r, funcs, ctx, layout, replaces, starts, pcs, addresses, frames);
    }
    try @import("proof_birth.zig").finish(r, funcs, ctx);
    if (layout.complete) try @import("proof_activation.zig").analyze(a, r, funcs, ctx, layout, starts, pcs, resolved, frames, projections, forwarded, stable);
}

test "binding saturation revisits every caller without losing pending offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var nodes = [_]Node{ .{}, .{} };
    var graph = Graph{ .a = arena.allocator(), .nodes = &nodes };
    for (1..33) |i| try graph.push(1, 0, 4, i);
    const wildcard = nodes[0].first_visit;
    try std.testing.expectEqual(0, graph.visits.items[wildcard].context);
    try std.testing.expectEqual(1, graph.visits.items[graph.queue.items[0]].context);
    try graph.push(1, 0, 12, 1);
    try std.testing.expectEqual(wildcard, graph.queue.items[graph.queue.items.len - 1]);
    try std.testing.expectEqual(12, graph.visits.items[wildcard].distance);
    try graph.push(1, 0, 16, 33);
    try std.testing.expectEqual(none, graph.visits.items[wildcard].distance);
    try graph.push(1, 1, 4, 1);
    try std.testing.expectEqual(1, graph.visits.items[nodes[1].first_visit].context);
}
