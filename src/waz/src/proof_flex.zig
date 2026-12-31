//! A flexible member supplies a displacement, never a length. Recover
//! construction of the whole frame from a checked range and track the
//! same request back from a transfer, including across private calls.
const std = @import("std");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Inst = @import("stack_ir.zig").Inst;
const Cursor = @import("proof_cursor.zig");
const Replay = @import("proof_scalar_slice.zig");
const Need = Cursor.Need;
const Projection = @import("proof_relative.zig").Projection;
const original = @import("proof_dynamic.zig").original;
const Mask = Inference.GlobalMask;
const A = std.mem.Allocator;
const Frame = struct { view: u32, memory: u32 };

fn constructor(r: *const Report.Report, funcs: anytype, ctx: Context, f: usize) ?Frame {
    const d = funcs[f];
    if (d.params.len != 1 or d.results.len != 0) return null;
    const code = (d.lowered orelse return null).code.items;
    const fx = ctx.effects[f];
    const s = fx.ssa orelse return null;
    var result: ?Frame = null;
    for (code, 0..) |ins, pc| switch (ins.op) {
        16 => {
            const action = ctx.effects[ins.arg];
            if (result != null or action.kind != .range or action.changes != 0 or action.rewinds != 0) return null;
            const args = s.uses[pc];
            if (args.x == 0 or args.x > pc or code[args.x - 1].op != 106 or args.y != s.phi_start) return null;
            const sum = s.uses[args.x - 1];
            for ([_]u32{ sum.x, sum.y }, [_]u32{ sum.y, sum.x }) |base, delta| {
                if (base == 0 or base > pc or delta == 0 or delta > pc) continue;
                const read = code[base - 1];
                const imm = code[delta - 1];
                if (read.op != 35 or read.aux != 0 or imm.op != 65) continue;
                const id = imm.relative orelse continue;
                const view = r.relative_views[id];
                if (!view.flexible or view.anchor != read.arg or imm.arg != view.offset) continue;
                const prefix = r.initial_objects[view.anchor] orelse continue;
                const head = r.static_objects[prefix];
                if (head.memory != action.mem or head.bytes != view.offset) continue;
                // The range checks the sum after the i32.add. Exclude
                // carry in that addition independently of the check.
                const high = @min(ctx.globals[view.anchor].hi, ctx.relative.?[f][base].global_high);
                if (high > std.math.maxInt(u32) - view.offset) continue;
                result = .{ .view = id, .memory = action.mem };
                break;
            }
            if (result == null) return null;
        },
        32, 33, 34, 35, 65, 106 => {},
        else => return null,
    };
    return result;
}

// An integer getter is repeatable only while all its global inputs are
// unchanged. In particular, equal ranges of two loads prove nothing.
fn inputs(funcs: anytype, f: u32, fuel: *usize) ?Mask {
    const code = (funcs[f].lowered orelse return null).code.items;
    if (fuel.* == 0 or code.len >= fuel.*) return null;
    fuel.* -= code.len + 1;
    var dependencies: Mask = 0;
    for (code) |ins| switch (ins.op) {
        16 => dependencies |= inputs(funcs, ins.arg, fuel) orelse return null,
        35 => if (ins.aux == 0) {
            dependencies |= Inference.globalBit(ins.arg);
        },
        32...34, 65, 66, 106...138, 167, 172, 173 => {},
        else => return null,
    };
    return dependencies;
}

const Key = struct {
    kind: enum { global, getter },
    arg: u32,
    dependencies: Mask,

    fn read(funcs: anytype, code: []const Inst, id: u32, start: usize, end: usize) ?Key {
        if (id <= start or id > end) return null;
        const ins = code[id - 1];
        if (ins.op == 35 and ins.aux == 0) return .{ .kind = .global, .arg = ins.arg, .dependencies = Inference.globalBit(ins.arg) };
        if (ins.op != 16 or ins.take != 0 or ins.give != 1) return null;
        var fuel: usize = 128;
        return .{ .kind = .getter, .arg = ins.arg, .dependencies = inputs(funcs, ins.arg, &fuel) orelse return null };
    }
};

fn modifies(ctx: Context, ins: Inst, mask: Mask) bool {
    return switch (ins.op) {
        16 => ctx.effects[ins.arg].changes & mask != 0,
        36 => ctx.aliases[ins.arg] & mask != 0,
        else => false,
    };
}

const Size = @import("proof_frame_size.zig");
const Point = struct {
    demand: ?Size = null,
    selected: ?SSA.Definition = null,
    f: usize,
    block: u32,
    pc: usize,
    local: bool = false,
    // Upper bound on the exclusive end of a still-live frame. This
    // travels with the path, including through nested continuations.
    ceiling: ?u32 = null,
    continuation: ?struct { point: u32, pc: usize } = null,
};
// Match a sequence base, base+n, ..., base+k*n where the last
// element is reserved with that very same n. The frame must have
// a typed, invariant origin. The successful checked grow bounds n,
// so each earlier addition can be checked for carry independently.
// Do not propagate a placement through another growth or rewind.
fn partition(funcs: anytype, ctx: Context, r: *const Report.Report, stable: []const ?u32, replaces: []const u64, site: *const Report.Site, p: Point, ptr: u32) ?Report.FlexExtent {
    const fx = ctx.effects[p.f];
    const code = funcs[p.f].lowered.?.code.items;
    const s = fx.ssa.?;
    const need = Need{ .f = p.f, .block = p.block, .until = p.pc, .id = ptr, .end = 0 };
    const address = original(ctx, code, need, ptr);
    const width = original(ctx, code, need, s.uses[p.pc].z);
    const start = fx.graph.?.blocks[p.block].start;
    if (address <= start or address > p.pc or width == 0) return null;
    const mask = Inference.bit(site.memory);
    var pc = p.pc;
    while (pc > start) {
        pc -= 1;
        const ins = code[pc];
        if (ins.op == 36 and ctx.cursors[ins.arg] & mask != 0) return null;
        if (ins.op != 16) continue;
        const action = ctx.effects[ins.arg];
        if (action.rewinds & mask != 0) return null;
        if (action.kind != .range or action.mem != site.memory) {
            if (replaces[ins.arg] & mask != 0) return null;
            continue;
        }
        const args = s.uses[pc];
        if (action.changes != 0 or args.y != width) return null;
        var id = args.x;
        var steps: u32 = 0;
        var distance: ?u32 = null;
        while (id > start and id <= pc and code[id - 1].op == 106) {
            if (address == id) distance = steps;
            const add = s.uses[id - 1];
            const next = if (add.x == width) add.y else if (add.y == width) add.x else return null;
            if (next >= id) return null;
            steps += 1;
            id = next;
        }
        if (steps == 0 or id <= start or id > pc) return null;
        const base = code[id - 1];
        if (base.op != 35 or base.aux != 0 or base.arg >= stable.len) return null;
        const root = stable[base.arg] orelse return null;
        const obj = r.static_objects[root];
        if (obj.memory != site.memory or obj.base > action.bound) return null;
        const cap = @min(action.bound, ctx.relative.?[p.f][width].high);
        if (cap > (std.math.maxInt(u32) - obj.base) / steps) return null;
        // Only a fresh read of the same root can substitute for the
        // original SSA value. Never accept an older candidate address.
        const read = code[address - 1];
        if (address == id or (address > pc + 1 and read.op == 35 and read.aux == 0 and read.arg == base.arg)) distance = steps;
        const slot = steps - (distance orelse return null);
        for (code[id..p.pc]) |op| if (modifies(ctx, op, Inference.globalBit(base.arg))) return null;
        for (r.relative_views, 0..) |view, v| {
            if (!view.flexible or view.anchor != base.arg or view.offset != obj.bytes) continue;
            return .{
                .view = @intCast(v),
                .constructor = ins.arg,
                .function_index = @intCast(p.f),
                .instruction_index = @intCast(pc),
                .request = width,
                .slot = slot,
                .slots = steps + 1,
            };
        }
        return null;
    }
    return null;
}

const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Guard = struct { id: u32, truth: bool };

fn condition(code: []const Inst, s: SSA, cfg: Graph, edge: Graph.Edge) ?Guard {
    if (edge.kind != .yes and edge.kind != .no) return null;
    const id = s.blocks[edge.from].condition;
    const pred = cfg.blocks[edge.from];
    if (id <= pred.start or id > pred.end) return null;
    const op = code[id - 1];
    if (op.op != 35 or op.aux != 0) return null;
    return .{ .id = op.arg, .truth = edge.kind == .yes };
}

const argument = SSA.edgeValue;

// Split a request at its incoming edges. An unmatched arm must contradict
// an unchanged branch condition on the way from reservation to use.
fn requestMatches(a: A, funcs: anytype, ctx: Context, f: usize, pc: usize, key: Key, guard: ?Guard) !bool {
    const fx = ctx.effects[f];
    const s = fx.ssa.?;
    const cfg = fx.graph.?;
    const code = funcs[f].lowered.?.code.items;
    const Branch = struct { block: u32, stop: usize, id: u32 };
    var work: std.array_hash_map.Auto(Branch, void) = .empty;
    defer work.deinit(a);
    try work.put(a, .{ .block = cfg.block_at[pc], .stop = pc, .id = s.uses[pc].y }, {});
    var i: usize = 0;
    var found = false;
    const mask = key.dependencies | if (guard) |g| Inference.globalBit(g.id) else 0;
    paths: while (i < work.count()) : (i += 1) {
        if (work.count() > 128) return false;
        const p = work.keys()[i];
        const block = cfg.blocks[p.block];
        if (p.id != 0) if (Key.read(funcs, code, p.id, block.start, p.stop)) |src| {
            if (std.meta.eql(src, key)) {
                for (code[p.id..p.stop]) |ins| if (modifies(ctx, ins, key.dependencies)) return false;
                found = true;
                continue :paths;
            }
        };
        if (p.block == 0) return false;
        for (code[block.start..p.stop]) |ins| if (modifies(ctx, ins, mask)) return false;
        var any = false;
        for (block.incoming) |k| {
            const e = cfg.edges[k];
            if (!cfg.blocks[e.from].reachable) continue;
            if (e.from >= p.block) return false;
            any = true;
            if (guard) |g| if (condition(code, s, cfg, e)) |prior| {
                if (prior.id == g.id and prior.truth != g.truth) {
                    const guard_read = s.blocks[e.from].condition;
                    for (code[guard_read..cfg.blocks[e.from].end]) |ins| if (modifies(ctx, ins, Inference.globalBit(g.id))) return false;
                    continue;
                }
            };
            const next = argument(s, cfg, e, p.id) orelse 0;
            try work.put(a, .{ .block = e.from, .stop = cfg.blocks[e.from].end, .id = next }, {});
        }
        if (!any) return false;
    }
    return found;
}

const sameValue = SSA.sameValue;

fn suffix(a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, replaces: []const u64, site: *const Report.Site, start: Point, ptr: u32) !?Report.FlexExtent {
    const f = start.f;
    const code = funcs[f].lowered.?.code.items;
    const fx = ctx.effects[f];
    const cfg = fx.graph.?;
    const s = fx.ssa.?;
    const need = Need{ .f = f, .block = start.block, .until = start.pc, .id = ptr, .end = 0 };
    var id = original(ctx, code, need, ptr);
    const width = original(ctx, code, need, s.uses[start.pc].z);
    const key = Key.read(funcs, code, width, cfg.blocks[start.block].start, start.pc) orelse return null;
    const mask = Inference.bit(site.memory);
    var guard: ?Guard = null;
    var pc = start.pc;
    var b = start.block;
    while (true) {
        const block = cfg.blocks[b];
        while (pc > block.start) {
            pc -= 1;
            const op = code[pc];
            if (modifies(ctx, op, key.dependencies | if (guard) |g| Inference.globalBit(g.id) else 0)) return null;
            if (op.op == 36 and ctx.cursors[op.arg] & mask != 0) return null;
            if (op.op != 16) continue;
            const action = ctx.effects[op.arg];
            if (action.rewinds & mask != 0) return null;
            if (replaces[op.arg] & mask == 0) continue;
            var fuel: usize = 128;
            if (action.kind != .range or action.mem != site.memory or action.changes != 0 or !sameValue(s, cfg, b, id, s.uses[pc].x, &fuel)) return null;
            if (!try requestMatches(a, funcs, ctx, f, pc, key, guard)) return null;
            const view = try @import("proof_relative.zig").suffixView(a, funcs, ctx, layout, r.relative_views, f, pc, start.pc, site.memory) orelse return null;
            return .{ .view = view, .constructor = op.arg, .function_index = @intCast(f), .instruction_index = @intCast(pc), .request = s.uses[pc].y };
        }
        if (b == 0 or block.incoming.len != 1) return null;
        const edge = cfg.edges[block.incoming[0]];
        if (edge.from >= b) return null;
        if (guard == null) guard = condition(code, s, cfg, edge);
        id = argument(s, cfg, edge, id) orelse return null;
        b = edge.from;
        pc = cfg.blocks[b].end;
    }
}

const Scan = struct {
    invocations: *@import("proof_invocations.zig").Cache,
    work: std.array_hash_map.Auto(Point, void) = .empty,
    found: std.ArrayList(Report.FlexExtent) = .empty,
    roots: std.array_hash_map.Auto(Projection, void) = .empty,
    frames: []const ?Frame,
    direct: []const ?Frame,
    replaces: []const u64,
    replay: Replay,
    tables: @import("proof_slot_walk.zig"),

    const Reservation = struct { frame: Frame, request: u32, prefix: u32 };

    // A wrapper reserves the tail of a typed header. A raw range
    // starting at the invariant head reserves only its explicit size.
    // Never project a reservation backwards across a gap.
    fn reservation(scan: *const Scan, ctx: Context, r: *const Report.Report, body: []const Inst, f: usize, pc: usize) ?Reservation {
        const callee = body[pc].arg;
        const fx = ctx.effects[f];
        const args = fx.ssa.?.uses[pc];
        if (scan.frames[callee]) |frame| return .{
            .frame = frame,
            .request = args.x,
            .prefix = r.relative_views[frame.view].offset,
        };
        const action = ctx.effects[callee];
        if ((action.kind != .range and action.kind != .extend) or action.changes != 0 or action.rewinds != 0) return null;
        const start = fx.graph.?.blocks[fx.graph.?.block_at[pc]].start;
        if (args.x <= start or args.x > pc or args.y == 0) return null;
        const id = scan.frameBase(ctx, body, f, start, args.x) orelse return null;
        const op = body[id - 1];
        if (op.op != 35 or op.aux != 0 or op.arg >= scan.direct.len) return null;
        const frame = scan.direct[op.arg] orelse return null;
        if (frame.memory != action.mem) return null;
        if (!scan.survives(ctx, body[id..pc], Inference.bit(action.mem), op.arg)) return null;
        return .{ .frame = frame, .request = args.y, .prefix = 0 };
    }

    // Recover the original anchor read, not merely its numeric value.
    // Follow a published copy only inside this block. A forwarding call
    // must carry a single unscaled base and zero displacement on all
    // normal exits. The caller checks all effects since the original read.
    fn frameBase(scan: *const Scan, ctx: Context, code: []const Inst, f: usize, begin: usize, value: u32) ?u32 {
        const s = ctx.effects[f].ssa.?;
        const facts = ctx.relative.?[f];
        var id = value;
        while (id > begin and id <= code.len) {
            const op = code[id - 1];
            if (op.op == 35 and op.aux == 0) {
                if (op.arg < scan.direct.len and scan.direct[op.arg] != null) return id;
                const source = published(ctx, code, s, begin, id);
                if (source >= id) return null;
                id = source;
                continue;
            }
            const use = s.uses[id - 1];
            if (op.op == 106) {
                const next = if (use.y != 0 and facts[use.y].high == 0 and facts[use.y].low == 0)
                    use.x
                else if (use.x != 0 and facts[use.x].high == 0 and facts[use.x].low == 0)
                    use.y
                else
                    return null;
                if (next >= id) return null;
                id = next;
                continue;
            }
            if (op.op != 16 or op.give != 1) return null;
            const form = use.call_address orelse return null;
            if (form.result.bias != 0) return null;
            var base: ?u32 = null;
            for (form.result.terms[0..form.result.len]) |term| {
                if (term.id >= @import("ssa_address.zig").global_tag) return null;
                const slot = term.id -% form.first;
                if (slot >= use.args.len) return null;
                const arg = use.args[slot];
                if (arg == 0) return null;
                if (facts[arg].high == 0 and facts[arg].low == 0) continue;
                if (base != null or term.scale != 1 or arg >= id) return null;
                base = arg;
            }
            id = base orelse return null;
        }
        return null;
    }

    // Replay only this reservation's size. The call chain comes from
    // matched return edges, not from other users of the same constructor.
    fn minimum(scan: *Scan, funcs: anytype, p: Point, request: u32, low: u32) u32 {
        var chain: [16]Replay.Call = undefined;
        var count: usize = 0;
        var at = p;
        while (at.continuation) |back| {
            if (count == chain.len) break;
            at = scan.work.keys()[back.point];
            chain[count] = .{ .caller = at.f, .pc = back.pc, .parent = null };
            if (count != 0) chain[count - 1].parent = &chain[count];
            count += 1;
        }
        if (count == 0) return low;
        scan.replay.fuel = 2048;
        const size = scan.replay.scalar(funcs, p.f, p.block, request, &chain[0], 32);
        return if (size.lo <= size.hi) @max(low, size.lo) else low;
    }

    // A global can publish an interior pointer. Recover the exact SSA
    // value from the nearest reaching write in this block. An aliasing
    // write or opaque effect hides all older definitions. The lifetime
    // walk still starts at the original producer, before publication.
    fn published(ctx: Context, code: []const Inst, s: SSA, begin: usize, id: u32) u32 {
        if (id <= begin or id > code.len) return id;
        const read = code[id - 1];
        if (read.op != 35 or read.aux != 0) return id;
        const bit = Inference.globalBit(read.arg);
        var pc = id - 1;
        while (pc > begin) {
            pc -= 1;
            const ins = code[pc];
            if (ins.op == 36 and ins.arg == read.arg) return s.uses[pc].x;
            if (modifies(ctx, ins, bit)) break;
        }
        return id;
    }

    // Translate the whole end along each edge. The offset and length
    // must come from the same caller and the same predecessor.
    fn accessEnd(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, site: *const Report.Site, start: Point, ptr: u32) !bool {
        const fx = ctx.effects[start.f];
        const code = funcs[start.f].lowered.?.code.items;
        var use = Need{ .f = start.f, .block = start.block, .until = start.pc, .id = ptr, .end = 0 };
        const begin = fx.graph.?.blocks[start.block].start;
        use.id = published(ctx, code, fx.ssa.?, begin, original(ctx, code, use, ptr));
        const end = @import("proof_frame_end.zig").fromAccess(ctx, code, site, use) orelse return false;
        scan.found.clearRetainingCapacity();
        scan.roots.clearRetainingCapacity();
        return scan.checkEnd(a, funcs, ctx, layout, r, site, start, end);
    }

    fn checkEnd(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, site: *const Report.Site, start: Point, end: @import("proof_frame_end.zig")) !bool {
        const Address = @import("ssa_address.zig");
        const code = funcs[start.f].lowered.?.code.items;
        const before = scan.found.items.len;
        const base = end.base;
        const read = code[base - 1];
        const mask = Inference.bit(site.memory);
        if (!scan.survives(ctx, code[base..start.pc], mask, read.arg)) return false;
        // Keep the use that this invocation must reach separate from
        // the current position of the backwards walk. On a call edge
        // the target becomes the call, never a block of the callee.
        const Demand = struct { point: Point, end: Address, target: u32 };
        var demands: std.array_hash_map.Auto(Demand, void) = .empty;
        defer demands.deinit(a);
        try demands.put(a, .{ .point = .{ .f = start.f, .block = start.block, .pc = base - 1, .local = true }, .end = end.form, .target = start.block }, {});
        var i: usize = 0;
        paths: while (i < demands.count()) : (i += 1) {
            if (demands.count() > 1024) return false;
            const d = demands.keys()[i];
            const p = d.point;
            const effect = ctx.effects[p.f];
            const cfg = effect.graph.?;
            const block = cfg.blocks[p.block];
            const s = effect.ssa.?;
            const body = funcs[p.f].lowered.?.code.items;
            var pc = p.pc;
            while (pc > block.start) {
                pc -= 1;
                const ins = body[pc];
                if (ins.op == 16) if (scan.reservation(ctx, r, body, p.f, pc)) |res| {
                    const frame = res.frame;
                    if (frame.memory != site.memory) continue;
                    if (r.relative_views[frame.view].anchor != read.arg) return false;
                    const request = res.request;
                    const size = Address.init(body, s, request, 0) catch return false;
                    if (!end.fits(ctx, p.f, p.local, d.end, size, res.prefix)) return false;
                    try scan.found.append(a, .{ .view = frame.view, .constructor = ins.arg, .function_index = @intCast(p.f), .instruction_index = @intCast(pc), .request = request });
                    continue :paths;
                };
                if (!scan.survives(ctx, body[pc..][0..1], mask, read.arg)) return false;
            }
            var reached = false;
            if (p.block == 0) {
                if (ctx.old[p.f].external) return false;
                for (layout.callers[p.f].items) |c| {
                    if (!try scan.invocations.canReach(funcs, p.f, c.caller, c.pc, d.target)) continue;
                    const outer = ctx.effects[c.caller];
                    const caller = funcs[c.caller].lowered.?.code.items;
                    const ss = outer.ssa.?;
                    const bound = d.end.translate(caller, ss, s.phi_start, ss.uses[c.pc].args, outer.changes) catch return false;
                    const target = outer.graph.?.block_at[c.pc];
                    try demands.put(a, .{ .point = .{ .f = c.caller, .block = target, .pc = c.pc }, .end = bound, .target = target }, {});
                    reached = true;
                }
            }
            for (block.incoming) |k| {
                const edge = cfg.edges[k];
                const pred = cfg.blocks[edge.from];
                if (!pred.reachable) continue;
                const bound = d.end.incoming(body, s, cfg, edge) catch return false;
                try demands.put(a, .{ .point = .{ .f = p.f, .block = edge.from, .pc = pred.end }, .end = bound, .target = d.target }, {});
                reached = true;
            }
            if (!reached) return false;
        }
        if (scan.found.items.len == before) return false;
        try scan.recordTransfer(a, ctx, start, base, read.arg);
        return true;
    }

    // Use the original SSA read so all derived uses (including those
    // passed through forwarding calls) participate in escape analysis.
    fn recordTransfer(scan: *Scan, a: A, ctx: Context, start: Point, id: u32, anchor: u32) !void {
        if (ctx.initial[anchor].lo != ctx.initial[anchor].hi) return;
        try scan.roots.put(a, .{ .function = @intCast(start.f), .id = id }, {});
    }

    fn prove(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, site: *const Report.Site, start: Point, ptr: u32) !bool {
        const code = funcs[start.f].lowered.?.code.items;
        const fx = ctx.effects[start.f];
        const use = Need{ .f = start.f, .block = start.block, .until = start.pc, .id = ptr, .end = 0 };
        const address = original(ctx, code, use, ptr);
        const begin = fx.graph.?.blocks[start.block].start;
        const width = original(ctx, code, use, fx.ssa.?.uses[start.pc].z);
        if (address > start.pc or (address > begin and code[address - 1].op == 16))
            return scan.returned(a, funcs, ctx, layout, r, site, start, address, width);
        if (address <= begin) return false;
        const op = code[address - 1];
        if (op.op != 35 or op.aux != 0) return false;
        const anchor = op.arg;
        const key = Key.read(funcs, code, width, begin, start.pc);
        scan.found.clearRetainingCapacity();
        if (!try scan.reaching(a, funcs, ctx, layout, r, site.memory, start, anchor, site.width_max, .{ .address = address, .width = width, .key = key })) {
            // Follow a variable transfer as a byte demand through the
            // same call edges as an indexed access. There is no excess
            // displacement because the transfer starts at the anchor.
            var symbolic = start;
            symbolic.demand = try Size.operand(a, funcs, ctx, start.f, start.pc, width, site.width_max) orelse return false;
            scan.found.clearRetainingCapacity();
            if (!try scan.reaching(a, funcs, ctx, layout, r, site.memory, symbolic, anchor, 0, .{ .address = address, .width = width, .key = null })) return false;
        }
        try scan.recordTransfer(a, ctx, start, address, anchor);
        return true;
    }

    // Bind a returned frame to the arguments of this particular call.
    // A helper may change the cursor before constructing it. From the
    // read of the returned base onwards, no effect may replace the frame.
    fn returned(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, site: *const Report.Site, start: Point, address: u32, width: u32) !bool {
        const outer = ctx.effects[start.f];
        const code = funcs[start.f].lowered.?.code.items;
        const def = outer.ssa.?.definition(code, address) orelse return false;
        const call = code[def.pc];
        if (call.op != 16 or def.pc >= start.pc or outer.graph.?.block_at[def.pc] != start.block) return false;
        const mask = Inference.bit(site.memory);
        if (scan.replaces[call.arg] & mask == 0) return false;
        const fx = ctx.effects[call.arg];
        const cfg = fx.graph orelse return false;
        const s = fx.ssa orelse return false;
        if (cfg.blocks[0].incoming.len != 0) return false;
        const body = funcs[call.arg].lowered.?.code.items;
        const feasible = try scan.invocations.reachable(funcs, call.arg, start.f, def.pc);
        const binding = ReturnBinding{ .args = outer.ssa.?.uses[def.pc].args, .width = width, .feasible = feasible };
        const Exit = struct { block: u32, id: u32 };
        var paths: std.array_hash_map.Auto(Exit, void) = .empty;
        defer paths.deinit(a);
        for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
            if (feasible) |edges| if (!edges[k]) continue;
            const edge = cfg.edges[k];
            if (!cfg.blocks[edge.from].reachable) continue;
            const id = s.returnValue(edge, call.give, def.index) orelse return false;
            try paths.put(a, .{ .block = edge.from, .id = id }, {});
        }
        scan.found.clearRetainingCapacity();
        var root: ?u32 = null;
        var i: usize = 0;
        while (i < paths.count()) : (i += 1) {
            if (paths.count() > 256) return false;
            const path = paths.keys()[i];
            const block = cfg.blocks[path.block];
            if (path.id >= s.phi_start) {
                if (path.block == 0) return false;
                var seen = false;
                for (block.incoming) |k| {
                    if (feasible) |edges| if (!edges[k]) continue;
                    const edge = cfg.edges[k];
                    if (!cfg.blocks[edge.from].reachable) continue;
                    const id = argument(s, cfg, edge, path.id) orelse return false;
                    try paths.put(a, .{ .block = edge.from, .id = id }, {});
                    seen = true;
                }
                if (!seen) return false;
                continue;
            }
            if (path.id <= block.start or path.id > block.end) return false;
            const op = body[path.id - 1];
            if (op.op != 35 or op.aux != 0 or (root != null and root.? != op.arg)) return false;
            root = op.arg;
            const read = Point{ .f = call.arg, .block = path.block, .pc = path.id - 1 };
            if (!try scan.reaching(a, funcs, ctx, layout, r, site.memory, read, op.arg, site.width_max, .{ .address = path.id, .width = 0, .key = null, .binding = binding })) return false;
        }
        const anchor = root orelse return false;
        for (paths.keys()) |path| {
            const block = cfg.blocks[path.block];
            const from = if (path.id >= s.phi_start) block.start else path.id;
            if (!scan.survives(ctx, body[from..block.end], mask, anchor)) return false;
        }
        return scan.survives(ctx, code[def.pc + 1 .. start.pc], mask, anchor);
    }

    fn survives(scan: *const Scan, ctx: Context, code: []const Inst, mask: u64, anchor: u32) bool {
        for (code) |op| {
            if (op.op == 16 and (scan.replaces[op.arg] | ctx.effects[op.arg].rewinds) & mask != 0) return false;
            if (op.op == 36 and ctx.cursors[op.arg] & mask != 0) return false;
            if (modifies(ctx, op, Inference.globalBit(anchor))) return false;
        }
        return true;
    }

    // The pointer recurrence establishes a byte demand only. Require
    // the current frame, its own base read, and an exact request.
    fn matrix(scan: *Scan, funcs: anytype, ctx: Context, r: *const Report.Report, memory: u32, n: Need) ?Report.FlexExtent {
        const walk = @import("proof_matrix.zig").find(funcs, ctx, n) orelse return null;
        const code = funcs[n.f].lowered.?.code.items;
        const cfg = ctx.effects[n.f].graph.?;
        const block = cfg.blocks[walk.preheader];
        if (walk.base <= block.start or walk.base > block.end) return null;
        const root = code[walk.base - 1];
        if (root.op != 35 or root.aux != 0) return null;
        const mask = Inference.bit(memory);
        var pc = block.end;
        while (pc > block.start) {
            pc -= 1;
            const op = code[pc];
            if (op.op != 16) continue;
            const res = scan.reservation(ctx, r, code, n.f, pc) orelse continue;
            if (res.frame.memory != memory or r.relative_views[res.frame.view].anchor != root.arg) continue;
            if (!scan.survives(ctx, code[pc + 1 .. cfg.blocks[walk.last].end], mask, root.arg)) return null;
            if (walk.base <= pc and !scan.survives(ctx, code[walk.base..pc], mask, root.arg)) return null;
            if (!Size.matchesProduct(funcs, ctx, n.f, pc, res.request, walk.stride, &.{ walk.columns, walk.rows })) return null;
            return .{ .view = res.frame.view, .constructor = op.arg, .function_index = @intCast(n.f), .instruction_index = pc, .request = res.request };
        }
        return null;
    }

    const ReturnBinding = struct {
        args: []const u32,
        width: u32,
        feasible: ?[]const bool,

        fn matches(b: ReturnBinding, s: SSA, request: u32) bool {
            const slot = (s.parameter(request) orelse return false) - s.phi_start;
            return b.width != 0 and slot < b.args.len and b.args[slot] == b.width;
        }
    };
    const Transfer = struct { address: u32, width: u32, key: ?Key, binding: ?ReturnBinding = null };

    // The affine form used for bounds can fold nested arithmetic.
    // It cannot turn an addition to an existing pointer into a fresh
    // projection. Require the anchor itself as a direct SSA operand.
    fn projectionRoot(a: A, funcs: anytype, ctx: Context, n: Need, anchor: u32) !?u32 {
        const fx = ctx.effects[n.f];
        const s = fx.ssa.?;
        const code = funcs[n.f].lowered.?.code.items;
        if (n.id == 0 or n.id > code.len) return null;
        if (s.returnedBase(code, n.id)) |base| {
            // A helper may retain its argument or an intermediate result.
            // Start the loan at the actual read, before the call, so the
            // escape and last-use walks cover the entire invocation.
            if (base <= fx.graph.?.blocks[n.block].start or base >= n.id) return null;
            const read = code[base - 1];
            if (read.op == 35 and read.aux == 0 and read.arg == anchor) return base;
            return null;
        }
        if (code[n.id - 1].op != 106) return null;
        const args = s.uses[n.id - 1];
        var fuel: usize = 256;
        for ([_]u32{ args.x, args.y }) |id| {
            const def = try s.uniqueSource(a, fx.graph.?, .{ .block = n.block, .id = id }, &fuel) orelse continue;
            if (def.id == 0 or def.id > code.len) continue;
            const op = code[def.id - 1];
            if (op.op == 35 and op.aux == 0 and op.arg == anchor) return n.id;
        }
        return null;
    }

    // A caller can construct the end of a scan from the same length
    // supplied to an earlier reservation. The fixed prefix covers the
    // entire access even on an unguarded first iteration with length zero.
    fn argumentEnd(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, anchors: []const bool, memory: u32, n: Need) !bool {
        const fx = ctx.effects[n.f];
        const code = funcs[n.f].lowered.?.code.items;
        const callers = layout.callers[n.f].items;
        if (ctx.old[n.f].external or callers.len == 0 or callers.len > 256) return false;
        const walk = try @import("proof_endpoint_walk.zig").infer(a, code, fx.ssa.?, fx.graph.?, n, anchors) orelse return false;
        defer a.free(walk.roots);
        const mask = Inference.bit(memory);
        if (!scan.survives(ctx, code, mask, walk.anchor)) return false;
        scan.found.clearRetainingCapacity();
        scan.roots.clearRetainingCapacity();
        for (callers) |c| {
            const outer = ctx.effects[c.caller];
            const cfg = outer.graph.?;
            const body = funcs[c.caller].lowered.?.code.items;
            const block = cfg.block_at[c.pc];
            const begin = cfg.blocks[block].start;
            const endpoint = walk.endpoint(body, outer.ssa.?, begin, c.pc) orelse return false;
            if (!scan.survives(ctx, body[endpoint.read..c.pc], mask, walk.anchor)) return false;
            const size = try Size.operand(a, funcs, ctx, c.caller, c.pc, endpoint.length, std.math.maxInt(u32)) orelse return false;
            const point = Point{ .f = c.caller, .block = block, .pc = c.pc, .demand = size };
            if (!try scan.reaching(a, funcs, ctx, layout, r, memory, point, walk.anchor, walk.slack, null)) return false;
        }
        for (walk.roots) |id| try scan.roots.put(a, .{ .function = @intCast(n.f), .id = id }, {});
        return true;
    }

    // Follow the pointer and its byte demand back to the frame read.
    // Cover every intervening effect, including a collapsed induction's
    // back edges. A reservation after the read cannot revive a pointer.
    fn derived(scan: *Scan, q: *Cursor, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, anchors: []const bool, site: *Report.Site, start: Point, ptr: u32) !bool {
        const end = std.math.add(u32, site.offset, site.width_max) catch return false;
        const mask = Inference.bit(site.memory);
        var root: ?u32 = null;
        scan.found.clearRetainingCapacity();
        scan.roots.clearRetainingCapacity();
        var complete = true;
        var all_indexed = true;
        q.reset();
        const access = Need{ .f = start.f, .block = start.block, .until = start.pc, .id = ptr, .end = end };
        try q.push(access);
        while (q.next()) |n| {
            if (q.seen.count() > 1024 or n.id == 0) return false;
            const s = ctx.effects[n.f].ssa orelse return false;
            if (n.id >= s.size) return false;
            // The consumer may use a pointer computed by a caller's
            // guarded loop. Resolve its byte demand at that computation,
            // keeping the intervening lifetime checks in q.spans.
            if (n.resolved()) |need| {
                const before = scan.found.items.len;
                if (try scan.indexed(q.a, funcs, ctx, layout, r, anchors, site.memory, need)) {
                    const anchor = r.relative_views[scan.found.items[before].view].anchor;
                    if (root != null and root.? != anchor) return false;
                    root = anchor;
                    // Retain the full address producer, never its count
                    // or the arithmetic that computed a displacement.
                    if (try projectionRoot(q.a, funcs, ctx, n, anchor)) |id|
                        try scan.roots.put(q.a, .{ .function = @intCast(n.f), .id = id }, {})
                    else
                        complete = false;
                    continue;
                }
            }
            if (try @import("proof_frame_walk.zig").prove(q.a, funcs, ctx, layout, r, scan.replaces, site.memory, n)) |proof| {
                all_indexed = false;
                const anchor = r.relative_views[proof.extent.view].anchor;
                if (root != null and root.? != anchor) return false;
                root = anchor;
                try scan.found.append(q.a, proof.extent);
                // A walk of the original demand proves both inequalities:
                // address + offset + width <= checked end <= memory size.
                // A witness for just one predecessor cannot do this.
                if (std.meta.eql(n, access)) {
                    const limit = proof.end;
                    if (limit >= end and limit < site.endMax()) site.end_bound = limit - site.offset;
                    if (site.status == .unproven) site.status = .dominated;
                }
                if (complete) complete = try proof.lenders(q.a, funcs, ctx, layout, anchor, &scan.roots);
                continue;
            }
            const code = funcs[n.f].lowered.?.code.items;
            if (n.id <= code.len) {
                const op = code[n.id - 1];
                if (op.op == 35 and op.aux == 0 and anchors[op.arg]) {
                    all_indexed = false;
                    if (root != null and root.? != op.arg) return false;
                    root = op.arg;
                    try scan.roots.put(q.a, .{ .function = @intCast(n.f), .id = n.id }, {});
                    if (!try q.segment(ctx, n, n.id - 1)) return false;
                    const read = Point{ .f = n.f, .block = n.block, .pc = n.id - 1 };
                    const demand = n.resolved() orelse return false;
                    if (!try scan.reaching(q.a, funcs, ctx, layout, r, site.memory, read, op.arg, demand.end, null)) return false;
                    continue;
                }
            }
            if (!try q.forward(funcs, ctx, layout, n)) return false;
        }
        const anchor = root orelse return false;
        if (!complete or ctx.initial[anchor].lo != ctx.initial[anchor].hi)
            scan.roots.clearRetainingCapacity();
        for (q.spans.items) |span| {
            if (!scan.survives(ctx, funcs[span.f].lowered.?.code.items[span.start..span.end], mask, anchor)) return false;
        }
        if (all_indexed and !@import("proof_invocations.zig").isTransfer(funcs[start.f].lowered.?.code.items[start.pc].op))
            scan.backing(ctx, site, end);
        return true;
    }

    // Each indexed demand has been checked against its own reservation
    // on every incoming path and the intervening epochs are unchanged.
    // Only an actual nonwrapping grow supplies physical backing. A size
    // check or a numeric ceiling by itself cannot establish this property.
    fn backing(scan: *const Scan, ctx: Context, site: *Report.Site, end: u32) void {
        if (scan.found.items.len == 0) return;
        var ceiling: u32 = 0;
        for (scan.found.items) |w| {
            const effect = ctx.effects[w.constructor];
            if ((effect.kind != .range and effect.kind != .extend) or effect.mem != site.memory) return;
            ceiling = @max(ceiling, effect.bound);
        }
        if (ceiling < end or site.address_min > ceiling - end) return;
        site.address_max = @min(site.address_max, ceiling - end);
        if (site.status == .unproven) site.status = .dominated;
    }

    fn indexed(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, anchors: []const bool, memory: u32, n: Need) !bool {
        const Product = @import("proof_product.zig");
        const stop = n.until orelse return false;
        const block = ctx.effects[n.f].graph.?.blocks[n.block];
        if (n.id > stop or stop > block.end) return false;
        var candidates: std.ArrayList(Product.Indexed) = .empty;
        defer candidates.deinit(a);
        try Product.anchored(a, funcs, ctx, n, anchors, &candidates);
        for (candidates.items) |index| {
            // The anchor read can precede the addressing instruction.
            // Do not let a later reservation revive a captured pointer.
            const code = funcs[n.f].lowered.?.code.items;
            const lifetime = if (index.carried) code else code[block.start..stop];
            if (!scan.survives(ctx, lifetime, Inference.bit(memory), index.base)) continue;
            const before = scan.found.items.len;
            var demand = Size.indexed(index.count, index.stride, index.upper);
            if (index.rows) |rows| demand = Size.rectangular(index.count, rows, index.stride, index.upper);
            const point = Point{ .f = n.f, .block = n.block, .pc = stop, .demand = demand };
            if (try scan.reaching(a, funcs, ctx, layout, r, memory, point, index.base, index.excess, null)) return true;
            scan.found.shrinkRetainingCapacity(before);
        }
        return false;
    }

    // If the caller builds the frame itself, recover the last constructor
    // before both argument reads. Keep the call site in the witness: two
    // calls with the same argument slots need not share a reservation.
    fn localWindow(scan: *Scan, a: A, funcs: anytype, ctx: Context, r: *const Report.Report, memory: u32, c: @import("proof_walk_window.zig").Owners.Owner, width: u32) !bool {
        const g = ctx.effects[c.caller].graph.?;
        if (c.first_read >= c.pc) return false;
        const first = g.block_at[c.first_read];
        const last = g.block_at[c.pc];
        const start = g.blocks[first].start;
        if (c.first_read <= start) return false;
        // The constructor must dominate the call. Allow diamonds and
        // inner loops, but reject any entry bypassing the first block
        // or coming back after the call. Check every arm for invalidation.
        if (first != last) {
            for (g.blocks[first + 1 .. last + 1]) |block| {
                for (block.incoming) |k| {
                    const from = g.edges[k].from;
                    if (g.blocks[from].reachable and (from < first or from >= last)) return false;
                }
            }
        }
        const code = funcs[c.caller].lowered.?.code.items;
        const mask = Inference.bit(memory);
        if (!scan.survives(ctx, code[c.first_read..c.pc], mask, c.anchor)) return false;
        var pc: usize = c.first_read;
        while (pc > start) {
            pc -= 1;
            const op = code[pc];
            if (op.op == 16 and scan.replaces[op.arg] & mask != 0) {
                const res = scan.reservation(ctx, r, code, c.caller, pc) orelse return false;
                if (res.frame.memory != memory or r.relative_views[res.frame.view].anchor != c.anchor) return false;
                const need = Size.indexed(c.length, 1, std.math.maxInt(u32));
                if (!need.matchesPadded(funcs, ctx, c.caller, pc, res.request, width -| res.prefix)) return false;
                try scan.found.append(a, .{ .view = res.frame.view, .constructor = op.arg, .function_index = @intCast(c.caller), .instruction_index = @intCast(pc), .request = res.request });
                return true;
            }
            if (!scan.survives(ctx, code[pc..][0..1], mask, c.anchor)) return false;
        }
        return false;
    }

    fn borrowedRange(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, site: *Report.Site, n: Need) !bool {
        const Product = @import("proof_product.zig");
        var candidates: std.ArrayList(Product.Indexed) = .empty;
        defer candidates.deinit(a);
        try Product.indexed(a, funcs, ctx, n, &candidates);
        next: for (candidates.items) |index| {
            const family = try @import("proof_frame_borrow.zig").trace(a, funcs, ctx, layout, site, n.f, index) orelse continue;
            defer a.free(family.frames);
            defer a.free(family.roots);
            scan.found.clearRetainingCapacity();
            scan.roots.clearRetainingCapacity();
            const anchor = funcs[family.roots[0].f].lowered.?.code.items[family.roots[0].end.base - 1].arg;
            for (family.frames) |frame| {
                if (!scan.survives(ctx, funcs[frame.f].lowered.?.code.items, Inference.bit(site.memory), anchor)) continue :next;
            }
            for (family.roots) |root| {
                if (funcs[root.f].lowered.?.code.items[root.end.base - 1].arg != anchor) continue :next;
                const point = Point{ .f = root.f, .block = root.block, .pc = root.pc };
                if (!try scan.checkEnd(a, funcs, ctx, layout, r, site, point, root.end)) continue :next;
            }
            return true;
        }
        return false;
    }

    fn parameterWindow(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, anchors: []const bool, site: *Report.Site, n: Need) !bool {
        const memory = site.memory;
        var floor: u32 = std.math.maxInt(u32);
        const Window = @import("proof_walk_window.zig");
        const family = try Window.owners(a, funcs, ctx, layout, anchors, scan.tables, n) orelse return false;
        const mask = Inference.bit(memory);
        scan.found.clearRetainingCapacity();
        scan.roots.clearRetainingCapacity();
        // Each binding includes the cursor's nonwrapping lower bound.
        // A later reservation may invalidate the object, but cannot
        // change the number that was read from the original anchor.
        for (family.bindings) |c| {
            const range = ctx.globals[c.anchor];
            if (range.lo > range.hi) return false;
            floor = @min(floor, range.lo);
        }
        if (floor <= site.address_max) site.address_min = @max(site.address_min, floor);
        for (family.bindings) |c| {
            const body = funcs[c.caller].lowered.?.code.items;
            const anchor = c.anchor;
            for (family.frames) |frame| {
                if (!scan.survives(ctx, funcs[frame.f].lowered.?.code.items, mask, anchor)) return false;
            }
            if (try scan.localWindow(a, funcs, ctx, r, memory, c, n.end)) continue;
            // Follow the frame through the caller from its entry. Every
            // other reservation in that activation must be beyond its
            // actual allocation, not just beyond the bytes used here.
            const d = Size.indexed(c.length, 1, std.math.maxInt(u32));
            var room: ?u32 = null;
            for (body, 0..) |op, pc| {
                if (modifies(ctx, op, Inference.globalBit(anchor))) return false;
                if (op.op == 36 and ctx.cursors[op.arg] & mask != 0) return false;
                if (op.op != 16) continue;
                const effect = ctx.effects[op.arg];
                if (effect.rewinds & mask != 0) return false;
                if (scan.replaces[op.arg] & mask == 0) continue;
                if (effect.kind != .range and effect.kind != .extend) return false;
                if (effect.mem != memory or effect.changes != 0 or effect.rewinds != 0) return false;
                const distance = Window.clearance(body, ctx, c.caller, pc, scan.invocations.ceilings[memory], anchor, d) orelse return false;
                room = @min(room orelse distance, distance);
            }
            const point = Point{ .f = c.caller, .block = 0, .pc = 0, .demand = d };
            if (!try scan.reachingImpl(a, funcs, ctx, layout, r, memory, point, anchor, n.end, null, room)) return false;
        }
        return true;
    }

    fn reaching(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, memory: u32, start: Point, anchor: u32, end: u64, transfer: ?Transfer) !bool {
        return scan.reachingImpl(a, funcs, ctx, layout, r, memory, start, anchor, end, transfer, null);
    }

    fn reachingImpl(scan: *Scan, a: A, funcs: anytype, ctx: Context, layout: Layout, r: *const Report.Report, memory: u32, start: Point, anchor: u32, end: u64, transfer: ?Transfer, room: ?u32) !bool {
        const mask = Inference.bit(memory);
        const base_mask = Inference.globalBit(anchor);
        const key = if (transfer) |t| t.key else null;
        const first = scan.found.items.len;
        scan.work.clearRetainingCapacity();
        try scan.work.put(a, start, {});
        var i: usize = 0;
        paths: while (i < scan.work.count()) : (i += 1) {
            if (scan.work.count() > 1024) return false;
            const p = scan.work.keys()[i];
            var ceiling = p.ceiling;
            const cfg = ctx.effects[p.f].graph.?;
            const block = cfg.blocks[p.block];
            const body = funcs[p.f].lowered.?.code.items;
            var pc = p.pc;
            while (pc > block.start) {
                pc -= 1;
                const ins = body[pc];
                if (ins.op == 16) {
                    if (scan.reservation(ctx, r, body, p.f, pc)) |res| {
                        const frame = res.frame;
                        if (frame.memory != memory) continue;
                        const view = r.relative_views[frame.view];
                        if (view.anchor != anchor) return false;
                        if (transfer) |t| if (p.local and pc >= t.address - 1) return false;
                        const request = res.request;
                        if (request == 0) return false;
                        const size = ctx.relative.?[p.f][request];
                        if (size.low > size.high) return false;
                        if (ceiling) |limit| {
                            const base = ctx.globals[anchor];
                            if (base.lo > base.hi or @as(u64, base.hi) + res.prefix + size.high > limit) return false;
                        }
                        if (p.demand) |demand| {
                            const padding = std.math.cast(u32, end -| res.prefix) orelse return false;
                            if (!demand.matchesPadded(funcs, ctx, p.f, pc, request, padding)) return false;
                            if (room) |space| {
                                if (res.prefix > space) return false;
                                const actual = try Size.operand(a, funcs, ctx, p.f, pc, request, demand.upper) orelse return false;
                                if (!std.meta.eql(actual, demand)) return false;
                            }
                        } else if (end > @as(u64, res.prefix) + size.low and
                            end > @as(u64, res.prefix) + scan.minimum(funcs, p, request, size.low))
                        {
                            const t = transfer orelse return false;
                            const width = t.width;
                            if (t.binding) |binding| {
                                if (!binding.matches(ctx.effects[p.f].ssa.?, request)) return false;
                            } else if (!(p.local and request == width)) {
                                const snapshot = key orelse return false;
                                const src = Key.read(funcs, body, request, block.start, pc) orelse return false;
                                if (!std.meta.eql(snapshot, src)) return false;
                                for (body[request..pc]) |step| if (modifies(ctx, step, src.dependencies)) return false;
                                if (p.local and width <= pc) {
                                    for (body[width..pc]) |step| if (modifies(ctx, step, src.dependencies)) return false;
                                }
                            }
                        }
                        try scan.found.append(a, .{ .view = frame.view, .constructor = ins.arg, .function_index = @intCast(p.f), .instruction_index = @intCast(pc), .request = request });
                        continue :paths;
                    }
                    const effect = ctx.effects[ins.arg];
                    if (effect.rewinds & mask != 0) return false;
                    if (scan.replaces[ins.arg] & mask != 0) {
                        if (funcs[ins.arg].host) return false;
                        if (transfer) |t| {
                            if (t.binding != null or (p.local and pc >= t.address - 1)) return false;
                            if (p.local and key != null and t.width <= pc) return false;
                        }
                        // A separate checked range cannot establish our
                        // frame. It can precede it entirely, or constrain
                        // the end of the original reservation on this path.
                        if (effect.kind == .range or effect.kind == .extend) {
                            if (effect.mem != memory or effect.changes != 0 or effect.rewinds != 0) return false;
                            const args = ctx.effects[p.f].ssa.?.uses[pc];
                            if (args.x == 0 or args.y == 0) return false;
                            const facts = ctx.relative.?[p.f];
                            const other = facts[args.x];
                            const len = facts[args.y];
                            const base = ctx.globals[anchor];
                            if (other.low > other.high or len.low > len.high or base.lo > base.hi) return false;
                            if (@as(u64, other.high) + len.high <= base.lo) continue;
                            if (other.low <= base.hi) return false;
                            ceiling = @min(ceiling orelse other.low, other.low);
                            continue;
                        }
                        const graph = effect.graph orelse return false;
                        const exit = graph.blocks.len - 1;
                        if (!graph.blocks[exit].reachable) return false;
                        const nested = if (p.demand) |d| d.callee(ctx, p.f, pc) orelse return false else null;
                        if (nested) |demand| {
                            if (p.selected) |def| if (def.pc == pc) {
                                const s = effect.ssa orelse return false;
                                const callee = funcs[ins.arg].lowered.?.code.items;
                                const feasible = try scan.invocations.reachable(funcs, ins.arg, p.f, pc);
                                var possible = false;
                                for (graph.blocks[exit].incoming) |k| {
                                    if (feasible) |edges| if (!edges[k]) continue;
                                    const e = graph.edges[k];
                                    const block_from = graph.blocks[e.from];
                                    if (!block_from.reachable) continue;
                                    const value = s.returnValue(e, ins.give, def.index) orelse return false;
                                    if (value != 0 and value <= callee.len and callee[value - 1].op == 65 and callee[value - 1].arg == 0) continue;
                                    possible = true;
                                    try scan.work.put(a, .{ .f = ins.arg, .block = e.from, .pc = block_from.end, .demand = demand, .ceiling = ceiling, .continuation = .{ .point = @intCast(i), .pc = pc } }, {});
                                }
                                if (!possible) return false;
                                continue :paths;
                            };
                        }
                        try scan.work.put(a, .{
                            .f = ins.arg,
                            .demand = nested,
                            .ceiling = ceiling,
                            .block = @intCast(exit),
                            .pc = graph.blocks[exit].end,
                            .continuation = .{ .point = @intCast(i), .pc = pc },
                        }, {});
                        continue :paths;
                    }
                }
                if (ins.op == 36 and ctx.cursors[ins.arg] & mask != 0) return false;
                const dims = if (p.demand) |d| d.globals() else 0;
                if (modifies(ctx, ins, base_mask | dims | if (key) |k| k.dependencies else 0)) return false;
            }
            var reached = false;
            if (p.block == 0) {
                if (p.continuation) |back| {
                    var before = scan.work.keys()[back.point];
                    before.pc = back.pc;
                    before.ceiling = ceiling;
                    try scan.work.put(a, before, {});
                } else {
                    if (ctx.old[p.f].external or (transfer != null and transfer.?.binding != null)) return false;
                    if (p.demand != null and block.incoming.len != 0) return false;
                    for (layout.callers[p.f].items) |c| {
                        const outer = ctx.effects[c.caller].graph.?;
                        const demand = if (p.demand) |d| try d.caller(a, funcs, ctx, c.caller, c.pc) orelse return false else null;
                        try scan.work.put(a, .{ .f = c.caller, .block = outer.block_at[c.pc], .pc = c.pc, .demand = demand, .ceiling = ceiling }, {});
                    }
                    if (layout.callers[p.f].items.len == 0) return false;
                }
                reached = true;
            }
            // This frame is entered backwards from a specific call.
            // Other calls to the same helper may leave the old frame
            // untouched, or construct a shorter one. Only exclude edges
            // disproved with the actual caller's closed argument tuple.
            const feasible = if (p.continuation) |back|
                try scan.invocations.reachable(funcs, p.f, scan.work.keys()[back.point].f, back.pc)
            else if (transfer != null and transfer.?.binding != null)
                transfer.?.binding.?.feasible
            else
                null;
            for (block.incoming) |k| {
                if (feasible) |edges| if (!edges[k]) continue;
                const b = cfg.edges[k].from;
                if (!cfg.blocks[b].reachable) continue;
                const selected = if (p.demand != null) Size.selected(body, ctx.effects[p.f].ssa.?, cfg, cfg.edges[k]) else null;
                try scan.work.put(a, .{ .f = p.f, .block = b, .pc = cfg.blocks[b].end, .continuation = p.continuation, .demand = p.demand, .selected = selected, .ceiling = ceiling }, {});
                reached = true;
            }
            if (!reached) return false;
        }
        return scan.found.items.len > first;
    }
};

// A range constructor may replace a flexible frame even if it
// doesn't move the allocation cursor. Include indirect callers.
pub fn propagateReplacements(a: A, ctx: Context, layout: Layout, replaces: []u64) !void {
    for (ctx.effects, 0..) |effect, f| {
        if (effect.kind == .range or effect.kind == .extend) replaces[f] |= Inference.bit(effect.mem);
    }
    var todo: std.ArrayList(usize) = .empty;
    defer todo.deinit(a);
    for (replaces, 0..) |mask, i| if (mask != 0) {
        try todo.append(a, i);
    };
    while (todo.pop()) |f| for (layout.callers[f].items) |call| {
        if (replaces[call.caller] & replaces[f] == replaces[f]) continue;
        replaces[call.caller] |= replaces[f];
        try todo.append(a, call.caller);
    };
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, ctx: Context, layout: Layout, live_layout: Layout, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype, stable: []const ?u32, invocations: *@import("proof_invocations.zig").Cache, projections: [][]const Projection) !?[]const u64 {
    if (!layout.complete or ctx.relative == null) return null;
    const moving = for (r.relative_views) |v| {
        if (v.flexible) break true;
    } else false;
    const constructors = try a.alloc(?Frame, funcs.len);
    const replaces = try a.alloc(u64, funcs.len);
    @memset(replaces, 0);
    var active: u64 = 0;
    for (funcs, 0..) |_, f| {
        constructors[f] = if (moving) constructor(r, funcs, ctx, f) else null;
        if (constructors[f]) |frame| {
            replaces[f] = Inference.bit(frame.memory);
        }
    }
    try propagateReplacements(a, ctx, layout, replaces);
    for (replaces) |mask| active |= mask;
    if (active == 0) return null;
    const anchors = try a.alloc(bool, ctx.globals.len);
    @memset(anchors, false);
    const direct = try a.alloc(?Frame, ctx.globals.len);
    @memset(direct, null);
    for (r.relative_views, 0..) |view, v| {
        if (!view.flexible or view.anchor >= stable.len) continue;
        const obj = r.static_objects[stable[view.anchor] orelse continue];
        if (obj.bytes != view.offset) continue;
        direct[view.anchor] = .{ .view = @intCast(v), .memory = obj.memory };
        anchors[view.anchor] = true;
    }
    for (constructors) |entry| if (entry) |frame| {
        anchors[r.relative_views[frame.view].anchor] = true;
    };
    var numeric = try @import("proof.zig").State.init(r, "", 0, 0);
    var cursor = Cursor{ .a = a, .invocations = invocations, .replay = .{ .ctx = ctx, .numeric = &numeric } };
    var scan = Scan{
        .frames = constructors,
        .direct = direct,
        .replaces = replaces,
        .replay = cursor.replay,
        .invocations = invocations,
        .tables = .{ .starts = starts, .pcs = pcs, .sites = r.sites.items, .closed = @import("proof_slot_walk.zig").direct(funcs) },
    };
    for (frames, ctx.effects, 0..) |frame, fx, f| {
        const cfg = fx.graph orelse continue;
        for (starts[f]..starts[f + 1]) |i| {
            const site = &r.sites.items[i];
            if (site.live_allocation or site.imported_memory or
                active & Inference.bit(site.memory) == 0 or addresses[i] == std.math.maxInt(u32)) continue;
            const pc = pcs[i];
            const start = Point{ .f = f, .block = cfg.block_at[pc], .pc = pc, .local = true };
            const ptr = addresses[i] - frame.base;
            if (@import("proof_invocations.zig").isTransfer(funcs[f].lowered.?.code.items[pc].op)) transfer: {
                if (site.offset != 0) continue;
                if (@import("proof_suffix.zig").prove(ctx, funcs[f].lowered.?.code.items, r.static_objects, replaces, site, f, pc, ptr)) |w| {
                    site.fixed_tail = w;
                    if (site.status != .unproven) site.live_allocation = true;
                    continue;
                }
                if (!moving) continue;
                // The exact reservation witness also covers an empty
                // transfer. It still needs a current pointer and request.
                scan.roots.clearRetainingCapacity();
                if (try suffix(a, funcs, ctx, layout, r, replaces, site, start, ptr)) |proof| {
                    site.flex_extents = try r.a.dupe(Report.FlexExtent, &.{proof});
                } else if (site.width_max == 0) {
                    continue;
                } else if (partition(funcs, ctx, r, stable, replaces, site, start, ptr)) |proof| {
                    site.flex_extents = try r.a.dupe(Report.FlexExtent, &.{proof});
                } else if (try @import("proof_adjacent.zig").transfer(a, ctx, funcs[f].lowered.?.code.items, replaces, direct, f, pc, ptr, site)) |proof| {
                    site.flex_extents = try r.a.dupe(Report.FlexExtent, &.{proof});
                } else if (try scan.prove(a, funcs, ctx, layout, r, site, start, ptr) or
                    try scan.accessEnd(a, funcs, ctx, layout, r, site, start, ptr))
                {
                    site.flex_extents = try r.a.dupe(Report.FlexExtent, scan.found.items);
                    projections[i] = try a.dupe(Projection, scan.roots.keys());
                } else break :transfer;
                if (site.status != .unproven) site.live_allocation = true;
                continue;
            }
            // A correlated count can prove a transfer even when its maximum
            // would not fit. Otherwise charge the full upper bound to this
            // operand, just as for a scalar access. Copy operands have
            // independent origins and may use different proofs.
            if (!moving or site.width_max == 0) continue;
            const end = std.math.add(u32, site.offset, site.width_max) catch continue;
            const n = Need{ .f = f, .id = ptr, .block = start.block, .end = end, .until = pc };
            if (try scan.derived(&cursor, funcs, ctx, layout, r, anchors, site, start, ptr) or
                try scan.argumentEnd(a, funcs, ctx, layout, r, anchors, site.memory, n) or
                try scan.parameterWindow(a, funcs, ctx, live_layout, r, anchors, site, n) or
                try scan.borrowedRange(a, funcs, ctx, layout, r, site, n) or
                (!@import("proof_invocations.zig").isTransfer(funcs[f].lowered.?.code.items[pc].op) and
                    try scan.accessEnd(a, funcs, ctx, layout, r, site, start, ptr)))
            {
                projections[i] = try a.dupe(Projection, scan.roots.keys());
            } else if (!try @import("proof_strided.zig").prove(a, funcs, ctx, layout, invocations, r, replaces, n, site.memory, &scan.found)) {
                const witness = scan.matrix(funcs, ctx, r, site.memory, n) orelse continue;
                scan.found.clearRetainingCapacity();
                try scan.found.append(a, witness);
            }
            site.flex_extents = try r.a.dupe(Report.FlexExtent, scan.found.items);
            if (site.status != .unproven) site.live_allocation = true;
        }
    }
    return replaces;
}
