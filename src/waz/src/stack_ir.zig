//! Shared function-local stack IR. Both front ends lower into execution
//! order. Opcodes encode the value types, take/give encode stack effects.
//! Branches and memory references are resolved before running any pass.
const std = @import("std");
const Bytes = @import("bytes.zig");
const proof = @import("proof.zig");
const opcode = @import("opcode.zig");
const simd = opcode.simd;
const misc = opcode.misc;
const S = []const u8;
const Body = @This();
pub const Inst = struct {
    op: u16,
    // Relocation on an address constant or a memory operand. Never serialized.
    object: ?u32 = null,
    // One-past a fixed prefix. Only a checked request supplies the tail extent.
    tail_of: ?u32 = null,
    // A projected memarg also requires proof of the operand origin.
    projection_base: ?u32 = null,
    // Byte offset into a runtime frame, never an absolute pointer.
    relative: ?u32 = null,
    take: u32,
    give: u32,
    // Literal bits, local index or memory index. For a copy aux is
    // the source memory. For a load/store it is the static offset.
    // For an i64 constant it contains the upper 32 bits.
    arg: u32 = 0,
    aux: u32 = 0,
    start: u32,
    // A memarg designates the accessed object, not the origin of
    // the scalar loaded from it.
    pub fn returnsRelocation(ins: Inst) bool {
        return ins.object != null and opcode.memoryAlignment(ins.op) == null;
    }

    pub fn writesMemory(ins: Inst) bool {
        return switch (ins.op) {
            54...62, simd + 11, simd + 88...simd + 91, misc + 8, misc + 10, misc + 11 => true,
            else => false,
        };
    }
};
code: std.ArrayList(Inst) = .empty,
// Variable-size immediates (block signatures, shuffle lanes, etc.) are
// stored separately. No source tokens or parser lifetimes survive here.
extra: Bytes,

pub fn add(b: *Body, op: u16, take: usize, give: usize) !void {
    try b.code.append(b.extra.a, .{ .op = op, .take = @intCast(take), .give = @intCast(give), .start = @intCast(b.extra.b.items.len) });
}
pub fn last(b: *Body) *Inst {
    return &b.code.items[b.code.items.len - 1];
}

pub fn optimize(b: *Body) void {
    var n: usize = 0;
    for (b.code.items) |inst| {
        if (inst.op >= 106 and inst.op <= 108 and n >= 2 and b.code.items[n - 2].op == 65 and b.code.items[n - 1].op == 65) {
            const lhs = &b.code.items[n - 2].arg;
            const rhs = b.code.items[n - 1].arg;
            const left = &b.code.items[n - 2].object;
            const right = b.code.items[n - 1].object;
            const rel = &b.code.items[n - 2].relative;
            const rhs_rel = b.code.items[n - 1].relative;
            if (rel.* != null or rhs_rel != null) {
                rel.* = if (inst.op == 106 and left.* == null and right == null and
                    lhs.* <= std.math.maxInt(u32) - rhs and (rel.* == null or rhs_rel == null))
                    rel.* orelse rhs_rel
                else
                    null;
                left.* = null;
            } else {
                left.* = switch (inst.op) {
                    106 => if (lhs.* > std.math.maxInt(u32) - rhs or (left.* != null and right != null)) null else left.* orelse right,
                    107 => if (right == null and lhs.* >= rhs) left.* else null,
                    else => null,
                };
            }
            lhs.* = switch (inst.op) {
                106 => lhs.* +% rhs,
                107 => lhs.* -% rhs,
                108 => lhs.* *% rhs,
                else => unreachable,
            };
            n -= 1;
        } else {
            b.code.items[n] = inst;
            n += 1;
        }
    }
    b.code.items.len = n;
}
// Immediates occupy the half-open slice up to the next instruction.
// Compact the two arrays in lockstep, including trailing immediates.
pub fn erase(b: *Body, dead: []const bool) void {
    var count: usize = 0;
    var used: usize = 0;
    const code = b.code.items;
    const bytes = b.extra.b.items;
    for (code, dead, 0..) |ins, skip, i| {
        if (skip) continue;
        const end = if (i + 1 < code.len) code[i + 1].start else bytes.len;
        const len = end - ins.start;
        @memmove(bytes[used..][0..len], bytes[ins.start..end]);
        code[count] = ins;
        code[count].start = @intCast(used);
        count += 1;
        used += len;
    }
    b.code.items.len = count;
    b.extra.b.items.len = used;
}
pub fn clone(b: *const Body, a: std.mem.Allocator) !Body {
    return .{ .code = try b.code.clone(a), .extra = .{ .a = a, .b = try b.extra.b.clone(a) } };
}
pub fn emit(b: *const Body, out: *Bytes) !void {
    const code = b.code.items;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        const inst = code[i];
        // Keep both absolute and frame-relative object identities for
        // analysis. A linked base of zero adds nothing to the byte index.
        if (inst.op == 65 and inst.arg == 0 and (inst.relative != null or inst.object != null) and
            i + 1 < code.len and code[i + 1].op == 106)
        {
            i += 1;
            continue;
        }
        if (inst.op >= misc) {
            try out.byte(if (inst.op >= simd) 0xfd else 0xfc);
            try out.uint(inst.op & 255);
        } else try out.byte(@intCast(inst.op));
        if (inst.op == 16) {
            try out.uint(inst.arg);
        } else if (inst.op == 65) {
            try out.sint(@as(i32, @bitCast(inst.arg)));
        } else {
            const end = if (i + 1 < b.code.items.len) b.code.items[i + 1].start else b.extra.b.items.len;
            try out.raw(b.extra.b.items[inst.start..end]);
        }
    }
    try out.byte(11);
}
const names = blk: {
    @setEvalBranchQuota(100000);
    var table: [768]S = @splat("");
    for (opcode.ops.keys()) |key| {
        const op = opcode.ops.get(key).?;
        if (op < table.len) table[op] = key;
    }
    break :blk table;
};

// Assumptions can restore physical spans as well as refine scalar
// bounds. None of this edge-local state may reach a sibling edge.
const EdgeState = struct {
    locals: []proof.Value,
    pages: []u32,
    guards: usize,
    facts: usize,
    ranges: usize,

    fn capture(p: *proof.State) !EdgeState {
        return .{
            .locals = try p.report.a.dupe(proof.Value, p.locals),
            .pages = try p.report.a.dupe(u32, p.pages),
            .guards = p.guards.items.len,
            .facts = p.facts.items.len,
            .ranges = p.ranges.items.len,
        };
    }
    fn restore(s: EdgeState, p: *proof.State) void {
        @memcpy(p.locals, s.locals);
        @memcpy(p.pages, s.pages);
        p.guards.shrinkRetainingCapacity(s.guards);
        p.facts.shrinkRetainingCapacity(s.facts);
        p.ranges.shrinkRetainingCapacity(s.ranges);
    }
};

// Float values are abstracted by the low word of trunc_sat_i32_s.
// This projection commutes with copies, select and exact f32 promotion.
// Arithmetic and reinterpretation remain unknown. Read the encoded
// literal so both input syntaxes use exactly the emitted bits.
fn projectedLiteral(b: *const Body, inst: Inst) u32 {
    const bytes = b.extra.b.items[inst.start..];
    const x: f64 = if (inst.op == 67)
        @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little)))
    else
        @bitCast(std.mem.readInt(u64, bytes[0..8], .little));
    if (std.math.isNan(x)) return 0;
    const i: i32 = @intFromFloat(std.math.clamp(x, -2147483648.0, 2147483647.0));
    return @bitCast(i);
}

pub fn verify(b: *const Body, r: *proof.Report, name: S, n: usize, params: usize, memories: anytype, context: @import("inference.zig").Context) !void {
    var ctx = context;
    var p = try proof.State.init(r, name, n, params);
    p.pages = try r.a.alloc(u32, memories.len);
    p.ceilings = try r.a.alloc(u32, memories.len);
    for (memories, p.pages, p.ceilings) |m, *dest, *ceiling| {
        dest.* = m.lo;
        ceiling.* = m.hi orelse 65536;
    }
    try ctx.enter(&p);
    var inputs = @import("proof_updates.zig").Inputs{};
    if (ctx.next != null and ctx.effects[ctx.at].kind == .unknown) {
        try inputs.capture(&p, b.code.items, ctx.globals);
        ctx.entry_values = &inputs;
    }
    const Frame = @import("inference.zig").Frame;
    var frames: std.ArrayList(Frame) = .empty;
    var base: usize = 0;
    const graph = ctx.effects[ctx.at].graph.?;
    const summarize = graph.summarize;
    const flow = try @import("proof_dataflow.zig").solve(&p, ctx, b.code.items);
    // Attach only after the transient numeric solver has discarded its
    // scratch expressions. Never carry a projection to another invocation.
    var projection = proof.State.Projection{};
    p.projection = &projection;
    if (flow) |f| {
        if (f.relative.len != 0) for (f.relative, f.bounds) |*fact, bound| {
            fact.low = bound.lo;
            fact.high = bound.hi;
        };
    }
    if (!r.collecting) {
        r.flow.functions += 1;
        r.flow.blocks += graph.blocks.len;
        r.flow.edges += graph.edges.len;
        if (ctx.effects[ctx.at].ssa) |ssa| {
            r.flow.ssa += 1;
            for (ssa.blocks) |block| r.flow.live_parameters += block.live.len;
        }
        if (flow != null) r.flow.closed += 1;
    }
    var reachable = true;
    var pending: ?@import("inference.zig").PendingAppend = null;
    const Checkpoint = @import("inference.zig").Checkpoint;
    var checkpoint: ?Checkpoint = null;
    for (b.code.items, 0..) |inst, i| {
        if (flow) |solution| solution.enter(i, &p);
        const op = inst.op;
        const j = inst.arg;
        const len = p.stack.items.len;
        var result: ?proof.Value = null;
        const sites_before = r.sites.items.len;
        const decision = if (ctx.path) |path| path.outcome(i) else null;
        if (decision != null) {
            if (op != 4 and op != 13 and op != 27) return error.InvalidBlock;
            for (frames.items) |outer| if (outer.kind == 3) return error.InvalidBlock;
        }
        if (reachable and (op == 12 or (op == 13 and decision != false and p.top(0).hi != 0))) {
            // Branch arguments and postconditions see the taken edge;
            // the next instruction sees only the fallthrough edge.
            const saved = if (op == 13) try EdgeState.capture(&p) else null;
            if (op == 13) try p.assume(p.top(0), true);
            if (j < frames.items.len) {
                try frames.items[frames.items.len - 1 - j].edge(&p, @intFromBool(op == 13));
            } else if (summarize) try ctx.finish(&p, @intFromBool(op == 13));
            if (saved) |edge| edge.restore(&p);
        }
        switch (op) {
            2, 3, 4 => {
                var frame = try Frame.open(&p, b.code.items[i..], base, ctx, memories, graph.regions[i], i, flow);
                if (op == 4) {
                    frame.alternate_reachable = reachable and p.top(0).lo == 0;
                    reachable = reachable and p.top(0).hi != 0;
                    if (decision) |taken| {
                        reachable = reachable and taken;
                        frame.alternate_reachable = frame.alternate_reachable and !taken;
                    }
                    try p.assume(p.top(0), true);
                }
                try frames.append(r.a, frame);
                base = @max(base, len -| inst.take);
                try p.sync(base);
                continue;
            },
            5, 11 => {
                const frame = &frames.items[frames.items.len - 1];
                const fallthrough = reachable;
                if (op == 5) {
                    if (fallthrough) try frame.edge(&p, 0);
                    try frame.alternate(&p);
                    reachable = frame.alternate_reachable;
                    try p.sync(base);
                } else {
                    const joined = try frame.close(&p, fallthrough);
                    reachable = fallthrough or frame.unknown_target or frame.exits != null;
                    try p.sync(base);
                    try p.sync(base + inst.give);
                    if (inst.give != 0) @memcpy(p.stack.items[base..], joined);
                    base = (frames.pop() orelse return error.InvalidBlock).base;
                }
                continue;
            },
            0, 12, 14, 15 => {
                if (op == 14 and !summarize) {
                    for (frames.items) |*frame| frame.unknown_target = true;
                } else if (op == 14 and reachable) {
                    const saved = try EdgeState.capture(&p);
                    for (graph.outgoing(i)) |edge| {
                        const depth = edge.depth;
                        const k = edge.selector;
                        const test_op: u16 = if (edge.kind == .default) 79 else 70;
                        try p.assume(try p.binary(test_op, p.top(0), try p.literal(@intCast(k))), true);
                        if (depth < frames.items.len) {
                            try frames.items[frames.items.len - 1 - depth].edge(&p, 1);
                        } else try ctx.finish(&p, 1);
                        saved.restore(&p);
                    }
                }
                if (op == 15 and summarize and reachable) try ctx.finish(&p, 0);
                reachable = false;
                p.cells.clearRetainingCapacity();
                try p.sync(base);
                p.forget();
                continue;
            },
            16 => {
                result = try ctx.call(&p, j, i, reachable);
                if (reachable and frames.items.len == 0) if (checkpoint) |saved| {
                    saved.restore(ctx, &p, b.code.items, i);
                };
                if (ctx.effects[j].kind == .range and !memories[ctx.effects[j].mem].host)
                    pending = ctx.pendingAppend(&p, b.code.items, i);
                if (ctx.effects[j].kind == .reserve) ctx.appended(&p, b.code.items, i);
            },
            36 => {
                const value = p.refine(p.top(0));
                if (reachable and ctx.path == null and ctx.caller == null) {
                    if (ctx.relative) |facts| {
                        const row = facts[ctx.at];
                        if (i + 1 < row.len) {
                            row[i + 1].global_low = value.lo;
                            row[i + 1].global_high = value.hi;
                        }
                    }
                }
                if (ctx.total_check) |t| try t.store(&p, j, value, b.code.items[i + 1 ..], ctx.globals);
                try ctx.store(&p, j, value, i);
            },
            27 => {
                if (decision) |taken| {
                    // Both operands have already executed, even the discarded one.
                    const cond = p.top(0);
                    reachable = reachable and (if (taken) cond.hi != 0 else cond.lo == 0);
                    try p.assume(cond, taken);
                    result = p.refine(if (taken) p.top(2) else p.top(1));
                } else result = try p.select(p.top(2), p.top(1), p.top(0));
            },
            63 => result = try p.memorySize(j),
            64 => result = .{ .grown = .{ .mem = j, .bytes = (@as(u64, p.pages[j]) + p.top(0).lo) * 65536 } },
            13 => {
                reachable = reachable and decision != true and p.top(0).lo == 0;
                try p.assume(p.top(0), false);
            },
            32...34 => {
                if (op != 32) p.locals[j] = p.top(0);
                if (op != 32 and reachable and frames.items.len == 0) {
                    if (try Checkpoint.capture(ctx, &p, b.code.items, i)) |saved| checkpoint = saved;
                }
                if (op != 33) result = try p.get(j);
            },
            35 => {
                result = if (inst.aux != 0) try p.literal(j) else try p.readGlobal(j, ctx.globals[j]);
                if (inst.aux == 0) try @import("proof_descriptors.zig").Window.apply(ctx.windows, &p, j);
            },
            // Reduction modulo 2^32 commutes with these operations. Do
            // not use the low word as the truth value of a wide comparison.
            65, 66 => result = try p.literal(j),
            67, 68 => result = try p.literal(b.projectedLiteral(inst)),
            // Signed truncation agrees on normal exits. The inverse
            // conversion is exact for every signed i32 in binary64.
            168, 170, 183, 187, misc, misc + 2 => result = p.top(0),
            103...105, 121...123 => result = p.top(0).bitCount(op),
            167, 172, 173 => result = p.top(0),
            124...126 => result = try p.binary(op - 18, p.top(1), p.top(0)),
            131...133 => result = try p.binary(op - 18, p.top(1), p.top(0)),
            86, 90 => if (i != 0 and b.code.items[i - 1].op == 173) {
                // x <= zext(y) implies low(x) <= y, and likewise for <.
                // The converse fails when x has a nonzero high word.
                const guard = try p.binary(if (op == 86) 75 else 79, p.top(1), p.top(0));
                result = .{ .hi = 1, .on_false = guard.expr };
            },
            69 => result = try p.binary(70, p.top(0), try p.literal(0)),
            70...79, 106...118 => {
                // A completed integer division or remainder implies a
                // nonzero divisor. Expression replay alone cannot grant it.
                if (op >= 109 and op <= 112) try p.assume(p.top(0), true);
                result = try p.binary(op, p.top(1), p.top(0));
            },
            misc + 8, misc + 10, misc + 11 => {
                try p.access(.{ .instruction = names[op], .kind = .bulk, .memory = j, .initial_pages = memories[j].lo, .base = p.top(2), .offset = 0, .width = p.top(0) });
                if (op == misc + 10) try p.access(.{ .instruction = "memory.copy.source", .kind = .bulk, .memory = inst.aux, .initial_pages = memories[inst.aux].lo, .base = p.top(1), .offset = 0, .width = p.top(0) });
                if (op == misc + 8 and !r.collecting) {
                    const available: u32 = @intCast(ctx.segments[inst.aux].len);
                    const src = p.top(1);
                    const proven = @as(u64, src.hi) + p.top(0).hi <= available;
                    r.sites.items[r.sites.items.len - 1].segment_source = .{
                        .index = inst.aux,
                        .available_min = available,
                        .offset_max = src.hi,
                        .proven = proven,
                        .query = if (proven) null else p.segmentQuery(src, p.top(0), available) catch |err| switch (err) {
                            error.UnsupportedExpression => null,
                            else => return err,
                        },
                    };
                }
                // Record both endpoints only after both checks.
                // Snapshot before overwriting: source and destination may
                // overlap. Only complete fields survive; a copied pointer
                // keeps its original memory and epoch, even across memories.
                var snapshot: [proof.State.cell_limit]proof.State.Cell = undefined;
                var count: usize = 0;
                if (op == misc + 10) for (p.cells.items) |cell| {
                    if (cell.mem != inst.aux) continue;
                    const delta = cell.relative(p.top(1), p.top(0).lo) orelse continue;
                    snapshot[count] = cell;
                    snapshot[count].offset = delta;
                    count += 1;
                };
                try ctx.writeMemory(&p, if (memories[j].host) null else j, p.top(2), 0, p.top(0).hi);
                const cache = @import("proof_cells.zig");
                if (op == misc + 8) try cache.retainInit(&p, j, p.top(2), ctx.segments[inst.aux], p.top(1), p.top(0));
                if (op == misc + 11) try cache.retainFill(&p, j, p.top(2), p.top(1), p.top(0).lo);
                for (snapshot[0..count]) |cell| {
                    const index = p.cells.items.len;
                    _ = try p.retainCell(j, p.top(2), cell.offset, cell.width, cell.value);
                    if (index < p.cells.items.len)
                        p.cells.items[index].copyLayout(cell, p.top(0).lo - cell.offset);
                }
                if (r.use_prior) {
                    // Zero may mean a possible drop. Only a fixed nonzero
                    // length is both a lower and an upper bound here.
                    if (op == misc + 8 and ctx.segments[inst.aux].len != 0) p.completedRange(ctx.segments[inst.aux].len, p.top(1), p.top(0));
                    try p.range(j, p.top(2), p.top(0));
                    if (op == misc + 10) try p.range(inst.aux, p.top(1), p.top(0));
                    try p.remember(j, p.top(2), p.top(0).lo);
                    if (op == misc + 10) try p.remember(inst.aux, p.top(1), p.top(0).lo);
                }
            },
            else => if (opcode.memoryAlignment(op)) |shift| {
                const depth: usize = @intFromBool((op >= 54 and op <= 62) or op == simd + 11 or (op >= simd + 84 and op <= simd + 91));
                const addr = if (pending) |append| append.address(&p, i, j, p.top(depth)) else p.top(depth);
                const slack = ctx.effects[ctx.at].page_slack;
                try p.access(.{ .instruction = names[op], .kind = .scalar, .memory = j, .initial_pages = memories[j].lo, .base = addr, .page_slack = if (slack.len == 0) 0 else slack[i], .offset = inst.aux, .width = try p.literal(@as(u32, 1) << shift) });
                const width = @as(u32, 1) << shift;
                const contents = @import("proof_cells.zig");
                if (contents.Read.decode(op)) |read| result = try p.loadInt(j, p.top(0), inst.aux, read);
                if (inst.writesMemory()) {
                    try ctx.writeMemory(&p, if (memories[j].host) null else j, p.top(1), inst.aux, width);
                    if (op == 54 or op == 55 or (op >= 58 and op <= 62)) {
                        const bytes = @min(width, 4);
                        const low = try contents.truncateWord(&p, p.top(0), bytes);
                        _ = try p.retainCell(j, p.top(1), inst.aux, bytes, low);
                    }
                }
            } else if (opcode.simdInteger(op)) |range| {
                result = .{ .hi = range.unsignedMax() };
            },
        }
        if (!r.collecting and sites_before < r.sites.items.len) {
            const sites = r.sites.items[sites_before..];
            sites[0].write = inst.writesMemory();
            for (sites) |*site| site.imported_memory = memories[site.memory].host;
            if (op == misc + 10) sites[0].copy_separation = @import("proof_safety.zig").separateCopy(&p, sites[0], sites[1]);
            if (reachable) {
                if (flow) |solution| @import("proof_offset.zig").discharge(solution, ctx.globals, i, sites);
            }
        }
        if (ctx.visited) |visited| {
            if (r.sites.items.len > visited.len) return error.InvalidBlock;
            @memset(visited[sites_before..r.sites.items.len], reachable);
        }
        const tuple = if (op == 16 and inst.give > 1) try ctx.tuple(&p, j, inst.give) else null;
        const remaining = @max(base, len -| inst.take);
        try p.sync(remaining);
        try p.sync(remaining + inst.give);
        if (tuple) |values| @memcpy(p.stack.items[remaining..], values);
        if (inst.give == 1) {
            // Unknown results still have a stable identity within this
            // invocation. Give both the summary and final passes the same
            // symbols before tee, call, or assignment can create aliases.
            var computed = result orelse proof.Value{};
            if (flow) |solution| solution.refineResult(i, &computed);
            // The stack proof also sees dominating guards and summaries
            // of predicates. Retain those bounds at the defining SSA
            // instruction, never at a possibly reused local slot.
            if (op >= 106 and op <= 120 and reachable and ctx.path == null and ctx.caller == null) {
                if (ctx.relative) |facts| {
                    const row = facts[ctx.at];
                    if (i + 1 < row.len) {
                        const v = p.refine(computed);
                        const fact = &row[i + 1];
                        if (v.lo <= v.hi and v.lo <= fact.high and v.hi >= fact.low) {
                            fact.low = @max(fact.low, v.lo);
                            fact.high = @min(fact.high, v.hi);
                        }
                    }
                }
            }
            if (op == 35 and inst.aux == 0 and reachable and ctx.path == null and ctx.caller == null) {
                if (ctx.relative) |facts| {
                    const row = facts[ctx.at];
                    if (i + 1 < row.len) {
                        row[i + 1].global_low = computed.lo;
                        row[i + 1].global_high = computed.hi;
                    }
                }
            }
            const v = try p.symbolic(computed);
            // On a full 4 GiB memory the low 32 bits are zero,
            // still a conservative lower bound.
            if (op == 63) try p.range(j, try p.literal(0), try p.binary(116, v, try p.literal(16)));
            if (v.borrow) |borrow| if (borrow.extent) |extent| {
                if (op == 16) try p.range(borrow.memory, v, .{ .expr = extent });
            };
            if (reachable) p.observeCapacity(v);
            try p.set(remaining + 1, v);
        }
    }
    if (frames.items.len != 0) return error.InvalidBlock;
    if (summarize and reachable) try ctx.finish(&p, 0);
}
