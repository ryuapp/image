//! Reconstruct slices from a published partition boundary. At each use
//! the current boundary defines the pitch, even across suspensions. Never
//! transfer the lifetime of a saved pointer into a later publication.
const std = @import("std");
const Report = @import("proof_report.zig");
const Layout = @import("proof_layout.zig");
const Inference = @import("inference.zig");
const Context = Inference.Context;
const SSA = @import("ssa_ir.zig");
const Graph = @import("flow_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const A = std.mem.Allocator;
const Part = @This();

object: u32,
base: u32,
replaces: []const u64,
boundary: u32,
memory: u32,

// Only the first internal boundary determines the pitch directly.
// The slot initially holds the named start (empty), and every later
// publication must be the exact checked SSA value from this placement.
fn published(funcs: anytype, ctx: Context, r: *const Report.Report, res: Report.Reservation, slot: u32) bool {
    const pre = res.prefix.?;
    const obj = r.static_objects[pre.object];
    if (slot >= r.initial_objects.len or r.initial_objects[slot] != pre.object or
        ctx.initial[slot].lo != obj.base or ctx.initial[slot].hi != obj.base) return false;
    var written = false;
    for (funcs, ctx.effects, 0..) |d, fx, f| {
        const code = (d.lowered orelse return false).code.items;
        for (code, 0..) |op, pc| {
            if (op.op != 36 or op.arg != slot) continue;
            if (f != res.function_index or pc <= res.instruction_index) return false;
            const cfg = fx.graph orelse return false;
            if (cfg.block_at[pc] != cfg.block_at[res.instruction_index] or
                fx.ssa.?.uses[pc].x != pre.boundaries[1]) return false;
            for (code[res.instruction_index + 1 .. pc]) |between| if (between.op == 16) return false;
            written = true;
        }
    }
    return written;
}

pub const Input = struct {
    trailing: u32 = 0,
    ptr: u32,
    len: u32,
    prefix: u32,
    nullable: bool,
};

const Cursor = @import("proof_slice_cursor.zig");

pub const Endpoint = struct {
    reservation: usize,
    boundary: u32,
    ptr: u32,
    end: u32,
    calls: []const Call,
    cursor: Cursor.Witness,

    const Call = struct {
        caller: u32,
        instruction: u32,
        input: Input,
        sum: u32,
        advances: []const u32,
    };
};

// The pointer passed with an exclusive end may already have advanced
// past that end. Only a lower bound is transferred here. A checked use
// in the callee must supply the upper bound before any byte is claimed.
fn bindEndpoints(part: Part, a: A, funcs: anytype, ctx: Context, layout: Layout, f: usize, ptr: u32, end: u32, calls: *std.ArrayList(Endpoint.Call)) !bool {
    calls.clearRetainingCapacity();
    var fuel: usize = 512;
    var advances: std.ArrayList(u32) = .empty;
    defer advances.deinit(a);
    for (layout.callers[f].items) |call| {
        if (fuel == 0) return false;
        fuel -= 1;
        const fx = ctx.effects[call.caller];
        if (fx.changes & Inference.globalBit(part.boundary) != 0 or (fx.rewinds | part.replaces[call.caller]) & Inference.bit(part.memory) != 0) return false;
        const code = funcs[call.caller].lowered.?.code.items;
        const cfg = fx.graph orelse return false;
        const s = fx.ssa orelse return false;
        const args = s.uses[call.pc].args;
        if (ptr >= args.len or end >= args.len) return false;
        const block = cfg.block_at[call.pc];
        const pair = try Cursor.sum(a, code, s, cfg, .{ .block = block, .id = args[end] }, &fuel) orelse return false;
        if (pair.x == pair.y) return false;
        for ([_]u32{ pair.x, pair.y }, [_]u32{ pair.y, pair.x }) |p, n| {
            const input = try part.bind(a, funcs, ctx, layout, call.caller, p, n, &fuel, 12) orelse continue;
            if (input.nullable) continue;
            advances.clearRetainingCapacity();
            if (!try Cursor.fromBase(a, code, ctx, call.caller, .{ .block = block, .id = args[ptr] }, p, &advances)) continue;
            try calls.append(a, .{
                .caller = @intCast(call.caller),
                .instruction = @intCast(call.pc),
                .input = input,
                .sum = pair.instruction,
                .advances = try a.dupe(u32, advances.items),
            });
            break;
        } else return false;
    }
    return calls.items.len != 0;
}

const Reader = struct {
    a: A,
    part: Part,
    s: SSA,
    cfg: Graph,
    code: []const Inst,
    fuel: usize = 2048,

    fn literal(b: *const Reader, id: u32) ?u32 {
        if (id == 0 or id > b.code.len) return null;
        const op = b.code[id - 1];
        return if (op.op == 65 and op.object == null and op.relative == null) op.arg else null;
    }
    fn mark(b: *const Reader, id: u32) ?u32 {
        if (id == 0 or id > b.code.len) return null;
        const op = b.code[id - 1];
        if (op.op == 65 and op.object == b.part.object and op.arg == b.part.base) return 0;
        if (op.op == 35 and op.aux == 0 and op.arg == b.part.boundary) return 1;
        return null;
    }

    // The caller does not write the boundary, so separate reads of
    // the same private word agree. Selects must preserve the field
    // displacement on all non-null arms.
    const Field = struct { offset: u32 = 0, nullable: bool = false };
    fn field(b: *Reader, block: u32, id: u32, depth: u8) !?Field {
        if (depth == 0 or b.fuel == 0) return null;
        b.fuel -= 1;
        const at = try b.s.uniqueSource(b.a, b.cfg, .{ .block = block, .id = id }, &b.fuel) orelse return null;
        if (at.id == 0 or at.id > b.code.len) return null;
        if (b.mark(at.id) != null) return .{};
        const u = b.s.uses[at.id - 1];
        switch (b.code[at.id - 1].op) {
            106 => {
                const offset = b.literal(u.y) orelse return null;
                const f = try b.field(at.block, u.x, depth - 1) orelse return null;
                if (f.nullable) return null;
                return .{ .offset = std.math.add(u32, f.offset, offset) catch return null };
            },
            27 => {
                if (b.literal(u.y) == 0) {
                    var f = try b.field(at.block, u.x, depth - 1) orelse return null;
                    f.nullable = true;
                    return f;
                }
                const x = try b.field(at.block, u.x, depth - 1) orelse return null;
                const y = try b.field(at.block, u.y, depth - 1) orelse return null;
                if (x.offset != y.offset) return null;
                return .{ .offset = x.offset, .nullable = x.nullable or y.nullable };
            },
            else => return null,
        }
    }

    fn guarded(b: *Reader, block: u32, id: u32, offset: u32, depth: u8) bool {
        if (depth == 0 or block == 0 or id < b.s.phi_start or b.fuel == 0) return false;
        b.fuel -= 1;
        var any = false;
        incoming: for (b.cfg.blocks[block].incoming) |k| {
            const edge = b.cfg.edges[k];
            if (!b.cfg.blocks[edge.from].reachable) continue;
            const arg = b.s.edgeValue(b.cfg, edge, id) orelse return false;
            any = true;
            var buf: [8]SSA.Condition = undefined;
            for (b.s.conditions(b.cfg, b.code, edge, &buf) orelse &.{}) |c| {
                const op = b.code[c.id - 1].op;
                if (!((op == 73 and c.taken) or (op == 79 and !c.taken))) continue;
                const u = b.s.uses[c.id - 1];
                if (u.x != arg or u.y == 0 or u.y > b.code.len or b.code[u.y - 1].op != 107) continue;
                const sub = b.s.uses[u.y - 1];
                if (b.mark(sub.x) == 1 and b.mark(sub.y) == 0 and offset <= 1) continue :incoming;
            }
            if (edge.from >= block or !b.guarded(edge.from, arg, offset, depth - 1)) return false;
        }
        return any;
    }

    // Compare a fresh global read in the transfer block with the one
    // checked by its predecessor. Only the suffix of the predecessor
    // and the prefix of the successor lie between those reads.
    fn stable(b: *Reader, ctx: Context, lo: usize, hi: usize, slot: u32) bool {
        for (b.code[lo..hi]) |op| switch (op.op) {
            36 => if (op.arg == slot) return false,
            16 => if (ctx.effects[op.arg].changes & Inference.globalBit(slot) != 0) return false,
            else => {},
        };
        return true;
    }

    fn matches(b: *Reader, ctx: Context, edge: Graph.Edge, checked: u32, used: u32) bool {
        if (checked == 0 or used == 0) return false;
        if (b.s.edgeValue(b.cfg, edge, used)) |id| return b.s.sameValue(b.cfg, edge.from, checked, id, &b.fuel);
        const before = b.cfg.blocks[edge.from];
        const after = b.cfg.blocks[edge.to];
        if (checked <= before.start or checked > before.end or used <= after.start or used > after.end) return false;
        const a = b.code[checked - 1];
        const c = b.code[used - 1];
        if (a.op != 35 or a.aux != 0 or c.op != 35 or c.aux != 0 or a.arg != c.arg) return false;
        if (ctx.initial[a.arg].lo != ctx.initial[a.arg].hi) return false;
        return b.stable(ctx, checked, before.end, a.arg) and b.stable(ctx, after.start, used - 1, a.arg);
    }

    // If data < pitch, the caller may consume data or data + 1 bytes.
    // The strict comparison also rules out wrap in that increment.
    fn capacity(b: *Reader, block: u32, id: u32) !bool {
        if (b.guarded(block, id, 0, 16)) return true;
        const p = try b.s.uniqueSource(b.a, b.cfg, .{ .block = block, .id = id }, &b.fuel) orelse return false;
        if (p.id > b.code.len or b.code[p.id - 1].op != 106) return false;
        const pair = b.s.uses[p.id - 1];
        const data = if (b.literal(pair.x) == 1) pair.y else if (b.literal(pair.y) == 1) pair.x else return false;
        return b.guarded(p.block, data, 1, 16);
    }

    fn bounded(b: *Reader, ctx: Context, block: u32, cap: u32, index: u32, debit: u32) bool {
        if (block == 0 or cap < b.s.phi_start) return false;
        var seen = false;
        incoming: for (b.cfg.blocks[block].incoming) |k| {
            const e = b.cfg.edges[k];
            if (!b.cfg.blocks[e.from].reachable) continue;
            const limit = b.s.edgeValue(b.cfg, e, cap) orelse return false;
            seen = true;
            var buf: [8]SSA.Condition = undefined;
            for (b.s.conditions(b.cfg, b.code, e, &buf) orelse return false) |cond| {
                const cmp = @import("proof.zig").Guard.comparison(b.code[cond.id - 1].op, cond.taken) orelse continue;
                const u = b.s.uses[cond.id - 1];
                const pos = if (cmp.reverse) u.y else u.x;
                if ((if (cmp.reverse) u.x else u.y) != limit) continue;
                if (b.matches(ctx, e, pos, index) and b.matches(ctx, e, pos, debit)) continue :incoming;
            }
            return false;
        }
        return seen;
    }

    // A chunk starts at slot + used. Its length must be at most
    // capacity - used, with the same used value on all incoming edges.
    fn chunk(b: *Reader, funcs: anytype, ctx: Context, pc: usize, site: Report.Site, reservation: usize) !?Chunk {
        const op = b.code[pc];
        const misc = @import("opcode.zig").misc;
        if (op.op != misc + 10 and op.op != misc + 11 and op.op != misc + 8) return null;
        const u = b.s.uses[pc];
        const addr = if (site.write) u.x else if (op.op == misc + 10) u.y else return null;
        const block = b.cfg.block_at[pc];
        const first = b.cfg.blocks[block].start;
        if (addr <= first or addr > pc or b.code[addr - 1].op != 106) return null;
        const pair = b.s.uses[addr - 1];
        const lengths = @import("proof_minimum.zig").operands(funcs, ctx, b.code, b.s, u.z) orelse [2]u32{ u.z, 0 };
        for (lengths) |len| {
            if (len <= first or len > pc or b.code[len - 1].op != 107) continue;
            const diff = b.s.uses[len - 1];
            if (!try b.capacity(block, diff.x)) continue;
            for ([_]u32{ pair.x, pair.y }, [_]u32{ pair.y, pair.x }) |slot, index| {
                const origin = try b.field(block, slot, 10) orelse continue;
                if (origin.nullable or origin.offset != 0 or !b.bounded(ctx, block, diff.x, index, diff.y)) continue;
                return .{ .reservation = reservation, .boundary = b.part.boundary, .instruction = @intCast(pc), .capacity = diff.x, .offset = index, .remaining = len };
            }
        }
        return null;
    }
};

pub const Chunk = struct {
    reservation: usize,
    boundary: u32,
    instruction: u32,
    capacity: u32,
    offset: u32,
    remaining: u32,
};

// Forward a slice through entry parameters only if the same argument
// pair reaches the callee from every call. No recursive assumptions.
fn bind(part: Part, a: A, funcs: anytype, ctx: Context, layout: Layout, f: usize, ptr: u32, len: u32, fuel: *usize, depth: u8) !?Input {
    if (depth == 0 or ctx.old[f].external or layout.callers[f].items.len == 0) return null;
    var result: ?Input = null;
    for (layout.callers[f].items) |call| {
        if (fuel.* == 0) return null;
        fuel.* -= 1;
        const fx = ctx.effects[call.caller];
        if (fx.changes & Inference.globalBit(part.boundary) != 0 or (fx.rewinds | part.replaces[call.caller]) & Inference.bit(part.memory) != 0) return null;
        const s = fx.ssa orelse return null;
        const args = s.uses[call.pc].args;
        if (ptr >= args.len or len >= args.len or args[ptr] == 0 or args[len] == 0) return null;
        const cfg = fx.graph.?;
        const block = cfg.block_at[call.pc];
        const code = funcs[call.caller].lowered.?.code.items;
        const binding = if (s.parameter(args[ptr])) |p| forward: {
            const n = s.parameter(args[len]) orelse return null;
            break :forward try part.bind(a, funcs, ctx, layout, call.caller, p - s.phi_start, n - s.phi_start, fuel, depth - 1) orelse return null;
        } else direct: {
            var b = Reader{ .a = a, .part = part, .cfg = cfg, .s = s, .code = code };
            const field = try b.field(block, args[ptr], 10) orelse return null;
            if (!b.guarded(block, args[len], field.offset, 16)) return null;
            break :direct Input{ .ptr = ptr, .len = len, .prefix = field.offset, .nullable = field.nullable };
        };
        if (result) |*prior| {
            prior.prefix = @min(prior.prefix, binding.prefix);
            prior.nullable = prior.nullable or binding.nullable;
        } else result = .{ .ptr = ptr, .len = len, .prefix = binding.prefix, .nullable = binding.nullable };
    }
    return result;
}

pub const Slice = struct {
    memory: u32,
    input: Input,

    pub fn apply(slice: Slice, p: *@import("proof.zig").State) !void {
        const arg = slice.input;
        var size = p.params[arg.len];
        if (arg.trailing != 0) size = try p.binary(106, size, try p.literal(arg.trailing));
        const dest = &p.locals[arg.ptr];
        if (arg.nullable) {
            dest.nonzero_borrow = .{ .memory = slice.memory, .epoch = p.version(slice.memory), .bytes = size.lo, .extent = size.expr };
        } else {
            try p.range(slice.memory, p.params[arg.ptr], size);
            dest.borrow = .{ .memory = slice.memory, .epoch = p.version(slice.memory), .bytes = size.lo, .extent = size.expr };
        }
    }
};

fn header(ctx: Context, code: []const Inst, f: usize, id: u32, input: Input, site: Report.Site) bool {
    if (input.nullable or input.prefix == 0 or id == 0 or id > code.len or code[id - 1].op != 107) return false;
    const s = ctx.effects[f].ssa.?;
    const u = s.uses[id - 1];
    if (s.parameter(u.x) != s.phi_start + input.ptr or u.y == 0 or u.y > code.len or code[u.y - 1].op != 65) return false;
    const back = code[u.y - 1].arg;
    return back <= input.prefix and @as(u64, site.offset) + site.width_max <= back;
}

// A branch can choose the full extent or a shorter prefix, and the
// merged local may have lost its relation to the formal length. Split
// only on a decision outside all loops and require both outcomes.
fn splitLength(code: []const Inst, cfg: Graph, s: SSA, len: u32) ?usize {
    for (code, cfg.regions, 0..) |op, scope, pc| {
        if (op.op != 33 and op.op != 34) continue;
        if (s.parameter(s.uses[pc].x) != s.phi_start + len) continue;
        if (scope.in_loop or scope.parent == Graph.none or code[scope.parent].op != 4) continue;
        return scope.parent;
    }
    return null;
}

pub const Witness = struct {
    reservation: usize,
    boundary: ?u32 = null,
    grid_view: ?u32 = null,
    input: Input,
    decision: ?usize = null,
    cursor: ?@import("proof_slice_cursor.zig").Witness = null,
};

fn certify(site: *Report.Site, witness: Witness) void {
    site.published_slice = witness;
    // The accepted reservation both fits the memory and contains
    // each checked record. Its subrange proof also bounds the address.
    if (witness.grid_view != null and site.status == .unproven) site.status = .dominated;
    if (site.status != .unproven) site.live_allocation = true;
}

fn splitReplay(a: A, r: *Report.Report, d: anytype, memories: anytype, ctx: Context, sites: []Report.Site, witness: Witness) !void {
    const visited = try a.alloc(bool, sites.len * 2);
    @memset(visited, false);
    var tmp = Report.Report{ .a = a, .use_prior = r.use_prior, .emit_queries = r.emit_queries };
    for (0..2) |bits| {
        var check = ctx;
        check.visited = visited;
        check.path = .{ .first = witness.decision.?, .second = null, .bits = bits };
        try d.lowered.?.verify(&tmp, d.name, d.locals.len, d.params.len, memories, check);
        if (tmp.sites.items.len != sites.len * (bits + 1)) return error.InvalidBlock;
    }
    next: for (sites, 0..) |*site, i| {
        if (site.memory != ctx.published_slice.?.memory or site.imported_memory or site.live_allocation) continue;
        var terms: [2][]const u8 = undefined;
        var count: usize = 0;
        if (!visited[i] and !visited[i + sites.len]) continue;
        for ([_]usize{ i, i + sites.len }) |k| {
            if (!visited[k]) continue;
            const proof = tmp.sites.items[k];
            if (proof.live_allocation) continue;
            const q = proof.allocation_query orelse continue :next;
            terms[count] = tmp.queries.keys()[q];
            count += 1;
        }
        if (count == 0) {
            certify(site, witness);
        } else if (site.allocation_query == null) {
            site.allocation_query = try r.intern(try @import("proof_smt.zig").anyCaller(a, terms[0..count]));
        }
    }
}

pub fn replay(a: A, r: *Report.Report, funcs: anytype, memories: anytype, ctx: Context, starts: []const usize, addresses: []const u32, frames: anytype, f: usize, memory: u32, origin: Witness) !void {
    const input = origin.input;
    const fx = ctx.effects[f];
    const d = funcs[f];
    const body = d.lowered orelse return;
    const sites = r.sites.items[starts[f]..starts[f + 1]];
    var check = ctx;
    check.relative = null;
    check.at = f;
    check.published_slice = .{ .memory = memory, .input = input };
    var witness = origin;
    if (splitLength(body.code.items, fx.graph.?, fx.ssa.?, input.len)) |decision| {
        witness.decision = decision;
        try splitReplay(a, r, d, memories, check, sites, witness);
        witness.decision = null;
    }
    var tmp = Report.Report{ .a = a, .use_prior = r.use_prior, .emit_queries = r.emit_queries };
    try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, check);
    if (tmp.sites.items.len != sites.len) return error.InvalidBlock;
    for (sites, tmp.sites.items, 0..) |*site, proof, i| {
        if (site.memory != memory or site.imported_memory or site.live_allocation) continue;
        if (origin.grid_view != null) {
            // Both analyses cover every invocation. Preserve tighter
            // address bounds established by the complete record span.
            const low = @max(site.address_min, proof.address_min);
            const high = @min(site.address_max, proof.address_max);
            if (low <= high) {
                site.address_min = low;
                site.address_max = high;
            }
        }
        if (proof.live_allocation or header(ctx, body.code.items, f, addresses[starts[f] + i] -% frames[f].base, input, site.*)) {
            certify(site, witness);
        } else if (proof.allocation_query) |q| {
            if (site.allocation_query == null) site.allocation_query = try r.intern(tmp.queries.keys()[q]);
        }
    }
}

pub fn analyze(a: A, r: *Report.Report, funcs: anytype, memories: anytype, ctx: Context, layout: Layout, starts: []const usize, pcs: []const usize, addresses: []const u32, frames: anytype, replaces: []const u64) !void {
    if (!layout.complete) return;
    try @import("proof_grid.zig").analyze(a, r, funcs, memories, ctx, layout, starts, addresses, frames, replaces);
    for (r.reservation_sources, 0..) |res, index| {
        const pre = res.prefix orelse continue;
        if (pre.boundaries.len < 3 or res.kind != .reserve) continue;
        try @import("proof_published_tail.zig").analyze(a, r, funcs, ctx, layout, starts, pcs, replaces, index);
        for (pre.publications) |pub_slot| {
            if (pub_slot.may_be_zero or !published(funcs, ctx, r, res, pub_slot.slot)) continue;
            const part = Part{ .object = pre.object, .base = r.static_objects[pre.object].base, .replaces = replaces, .boundary = pub_slot.slot, .memory = res.memory };
            for (funcs, ctx.effects, 0..) |d, fx, f| {
                if (fx.changes & Inference.globalBit(part.boundary) != 0 or (fx.rewinds | replaces[f]) & Inference.bit(part.memory) != 0) continue;
                const sites = r.sites.items[starts[f]..starts[f + 1]];
                const relevant = for (sites) |site| {
                    if (site.live_allocation or site.imported_memory or site.memory != part.memory) continue;
                    if (std.mem.indexOfScalar(u32, site.provenance.reservations, @intCast(index)) != null) break true;
                } else false;
                if (!relevant) continue;
                const body = d.lowered orelse continue;
                const cfg = fx.graph orelse continue;
                const s = fx.ssa orelse continue;
                for (sites, starts[f]..) |*site, i| {
                    if (site.live_allocation or site.status == .unproven or site.imported_memory or site.memory != part.memory or site.offset != 0) continue;
                    var reader = Reader{ .a = a, .part = part, .cfg = cfg, .s = s, .code = body.code.items };
                    site.published_chunk = try reader.chunk(funcs, ctx, pcs[i], site.*, index) orelse continue;
                    site.live_allocation = true;
                }
                if (d.params.len < 2 or ctx.old[f].external) continue;
                for (0..d.params.len) |ptr| {
                    for (0..d.params.len) |len| {
                        if (ptr == len) continue;
                        var fuel: usize = 128;
                        const input = try part.bind(a, funcs, ctx, layout, f, @intCast(ptr), @intCast(len), &fuel, 12) orelse continue;
                        const witness = Witness{ .reservation = index, .boundary = part.boundary, .input = input };
                        try replay(a, r, funcs, memories, ctx, starts, addresses, frames, f, part.memory, witness);
                        for (sites, starts[f]..) |*site, i| {
                            if (site.live_allocation or site.imported_memory or site.memory != part.memory) continue;
                            var checked = witness;
                            checked.cursor = try @import("proof_slice_cursor.zig").prove(a, r.a, d.lowered.?.code.items, ctx, f, pcs[i], input, site.*) orelse continue;
                            certify(site, checked);
                        }
                    }
                }
                var calls: std.ArrayList(Endpoint.Call) = .empty;
                defer calls.deinit(a);
                for (0..d.params.len) |end| {
                    for (0..d.params.len) |ptr| {
                        if (ptr == end or !try part.bindEndpoints(a, funcs, ctx, layout, f, @intCast(ptr), @intCast(end), &calls)) continue;
                        for (sites, starts[f]..) |*site, i| {
                            if (site.live_allocation or site.imported_memory or site.memory != part.memory) continue;
                            const witness = try Cursor.proveRange(a, r.a, body.code.items, ctx, f, pcs[i], @intCast(ptr), .{ .end = @intCast(end) }, site.*) orelse continue;
                            const edges = try r.a.dupe(Endpoint.Call, calls.items);
                            for (edges) |*edge| edge.advances = try r.a.dupe(u32, edge.advances);
                            site.published_endpoint = .{
                                .reservation = index,
                                .boundary = part.boundary,
                                .ptr = @intCast(ptr),
                                .end = @intCast(end),
                                .calls = edges,
                                .cursor = witness,
                            };
                            site.live_allocation = true;
                        }
                    }
                }
            }
        }
    }
}
