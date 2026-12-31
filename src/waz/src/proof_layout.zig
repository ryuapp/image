//! Backward proof of an object use in a private bump arena. Immediate
//! allocations publish on return. A staged placement needs a subsequent
//! checked reservation of that same cursor in the same memory.
const std = @import("std");
const inference = @import("inference.zig");
const Inst = @import("stack_ir.zig").Inst;
const Address = @import("ssa_address.zig");
const Source = @import("proof_report.zig").Source;
const Site = @import("proof_report.zig").Site;
const Layout = @This();
const Records = @import("proof_record_loop.zig");

const Commit = struct { cursor: u32, memory: u32 };
steps: []?u32,
callers: []std.ArrayList(Invocation),
complete: bool,
commits: []?Commit,
targets: []?u32,
checks: []bool,
views: []?u32,
limits: []?u32,

fn capacity(code: []const Inst, s: @import("ssa_ir.zig"), id: u32, limits: []const ?u32) ?u32 {
    if (id == 0 or id > code.len) return null;
    const op = code[id - 1];
    if (op.op == 16) return limits[op.arg];
    if (op.op != 116) return null;
    const u = s.uses[id - 1];
    if (u.x == 0 or u.x > code.len or u.y == 0 or u.y > code.len) return null;
    const pages = code[u.x - 1];
    const shift = code[u.y - 1];
    if (pages.op != 63 or shift.op != 65 or shift.arg != @ctz(@import("proof_ir.zig").page_bytes)) return null;
    return pages.arg;
}

pub fn viewMemory(l: Layout, code: []const Inst, s: @import("ssa_ir.zig"), pc: usize) ?u32 {
    const id = code[pc].arg;
    if (l.checks[id]) return capacity(code, s, s.uses[pc].z, l.limits);
    return l.views[id];
}

fn reservation(code: []const Inst, pc: usize, fx: anytype) ?Commit {
    if (pc == 0 or code[pc].op != 16) return null;
    const action = fx[code[pc].arg];
    const arg = code[pc - 1];
    if (action.kind != .reserve or arg.op != 35 or arg.aux != 0) return null;
    if (action.changes & inference.globalBit(arg.arg) != 0) return null;
    return .{ .cursor = arg.arg, .memory = action.mem };
}

// Accept only a mandatory top-level reservation. A branch out of the
// function can skip it, and a transitive mutation can invalidate its mark.
fn commit(code: []const Inst, fx: anytype, index: usize) ?Commit {
    var depth: usize = 0;
    for (code, 0..) |ins, pc| switch (ins.op) {
        2...4 => depth += 1,
        11 => depth -= 1,
        12...15 => return null,
        16 => if (depth == 0) {
            if (reservation(code, pc, fx)) |c| {
                if (fx[index].changes & inference.globalBit(c.cursor) == 0) return c;
            }
        },
        else => {},
    };
    return null;
}

pub fn init(a: std.mem.Allocator, funcs: anytype, ctx: anytype) !Layout {
    const callers = try a.alloc(std.ArrayList(Invocation), funcs.len);
    @memset(callers, .empty);
    var complete = true;
    const steps = try a.alloc(?u32, funcs.len);
    const commits = try a.alloc(?Commit, funcs.len);
    const targets = try a.alloc(?u32, ctx.initial.len);
    const checks = try a.alloc(bool, funcs.len);
    const views = try a.alloc(?u32, funcs.len);
    const limits = try a.alloc(?u32, funcs.len);
    @memset(checks, false);
    @memset(views, null);
    @memset(limits, null);
    @memset(targets, null);
    @memset(steps, null);
    @memset(commits, null);
    for (funcs, 0..) |d, i| {
        const code = (d.lowered orelse continue).code.items;
        if (ctx.effects[i].ssa == null and code.len != 0) complete = false;
        commits[i] = commit(code, ctx.effects, i);
        if (d.params.len == 3 and d.results.len == 0)
            checks[i] = @import("proof_effect.zig").spanCheck(code, ctx.effects);
        if (d.params.len == 0 and d.results.len == 1 and code.len == 3 and code[2].op == 116)
            limits[i] = capacity(code, ctx.effects[i].ssa orelse continue, 3, limits);
        for (code, 0..) |ins, pc| {
            if (ins.op != 16) continue;
            if (ctx.effects[i].graph.?.blocks[ctx.effects[i].graph.?.block_at[pc]].reachable)
                try callers[ins.arg].append(a, .{ .caller = i, .pc = pc, .parent = null });
            const c = reservation(code, pc, ctx.effects) orelse continue;
            const prev = targets[c.cursor] orelse c.memory;
            targets[c.cursor] = if (prev == c.memory) c.memory else std.math.maxInt(u32);
        }
        if (d.params.len != 1 or d.results.len != 1) continue;
        const k = @import("proof_effect.zig").appendCursor(code, ctx.effects) orelse continue;
        if (ctx.initial[k].lo == ctx.initial[k].hi) steps[i] = k;
    }
    const layout = Layout{ .callers = callers, .complete = complete, .steps = steps, .commits = commits, .targets = targets, .checks = checks, .views = views, .limits = limits };
    // Only publish an unconditional forwarding call of the two original
    // parameters. No optional arm or substituted width becomes a check.
    for (funcs, ctx.effects, 0..) |d, fx, i| {
        if (d.params.len != 2 or d.results.len != 0) continue;
        const code = (d.lowered orelse continue).code.items;
        const s = fx.ssa orelse continue;
        const pc = code.len -| 1;
        if (code.len == 0 or code[pc].op != 16 or !checks[code[pc].arg]) continue;
        if (fx.graph.?.block_at[pc] != 0 or s.uses[pc].x != s.blocks[0].first or s.uses[pc].y != s.blocks[0].first + 1) continue;
        views[i] = layout.viewMemory(code, s, pc);
    }
    return layout;
}

// Only identify the target memory when all observed publications agree.
// The existence of a publication alone never proves it ran.
pub fn target(l: Layout, cursor: u32) ?u32 {
    const m = l.targets[cursor] orelse return null;
    return if (m == std.math.maxInt(u32)) null else m;
}

// Crossing an ordinary call in reverse has two cases: an access in
// the callee is quantified over every caller, while a returned pointer
// belongs to that exact invocation. Keep its actual arguments correlated.
const Invocation = struct {
    caller: usize,
    pc: usize,
    parent: ?*const Invocation,
    edges: ?[]const bool = null,
    // The extent demand at the call, in the caller's SSA namespace.
    length: ?Address = null,

    fn allows(frame: ?*const Invocation, k: u32) bool {
        const callee = frame orelse return true;
        const mask = callee.edges orelse return true;
        return mask[k];
    }
};

// Keep destination, source and length correlated even at a join. For
// adjacent ranges a modular distance of n implies the opposite distance
// is 2^32-n, so the half-address-space limit matters for a variable n.
const Copy = [3]Address;
fn disjoint(forms: Copy, max: u32) bool {
    const dst, const src, const n = forms;
    const len = if (n.len == 0) n.bias else max;
    if (dst.disjoint(len, &src, len)) return true;
    if (len > 1 << 31) return false;
    for (0..2) |i| {
        var end = forms[i];
        end.bias +%= n.bias;
        for (n.terms[0..n.len]) |t| end.insert(t.id, t.scale) catch return false;
        if (end.equal(&forms[1 - i])) return true;
    }
    return false;
}

fn separate(l: Layout, funcs: anytype, ctx: anytype, id: usize, block: u32, forms: Copy, max: u32, depth: usize, fuel: *usize) bool {
    if (fuel.* == 0) return false;
    fuel.* -= 1;
    if (disjoint(forms, max)) return true;
    if (depth == 0) return false;
    const fx = ctx.effects[id];
    const s = fx.ssa orelse return false;
    const g = fx.graph.?;
    const code = funcs[id].lowered.?.code.items;
    var trace: Address.Trace(3) = .{};
    trace.start(block, forms);
    var reached = false;
    while (trace.next(code, s, g, fuel) catch return false) |entry| {
        reached = true;
        if (disjoint(entry, max)) continue;
        if (ctx.old[id].external or !l.complete or l.callers[id].items.len == 0) return false;
        for (l.callers[id].items) |inv| {
            var actual: Copy = undefined;
            for (entry, &actual) |form, *out| out.* = translate(funcs, ctx.effects, id, form, inv) orelse return false;
            const from = ctx.effects[inv.caller].graph.?.block_at[inv.pc];
            if (!l.separate(funcs, ctx, inv.caller, from, actual, max, depth - 1, fuel)) return false;
        }
    }
    return reached;
}

pub fn proveCopy(l: Layout, funcs: anytype, ctx: anytype, site: *Site, id: usize, pc: usize) void {
    if (site.copy_separation != .unknown) return;
    const fx = ctx.effects[id];
    const s = fx.ssa orelse return;
    const code = funcs[id].lowered.?.code.items;
    const u = s.uses[pc];
    var forms: Copy = undefined;
    for ([3]u32{ u.x, u.y, u.z }, &forms) |operand, *form| form.* = Address.init(code, s, operand, 0) catch return;
    var fuel: usize = 1024;
    if (l.separate(funcs, ctx, id, fx.graph.?.block_at[pc], forms, site.width_max, 6, &fuel))
        site.copy_separation = .affine;
}

const Path = struct {
    function: usize,
    block: u32,
    end: usize,
    addr: Address,
    count: ?Address = null,
    committed: bool = false,
    guarded: bool = false,
    depth: usize = 0,
    frame: ?*const Invocation = null,
    prior: ?*const Path = null,

    // A repeated demand closes an inductive loop only after the transfer
    // across its entire backedge, including every intervening invalidation.
    // Reachability ensures a loop header also has a finite entry path.
    fn invariant(p: *const Path) bool {
        var prev = p.prior;
        while (prev) |q| : (prev = q.prior) {
            if (p.block != q.block or p.end != q.end or p.committed != q.committed or p.guarded != q.guarded or
                !p.addr.equal(&q.addr)) continue;
            if (p.count) |n| {
                if (q.count != null and n.equal(&q.count.?)) return true;
            } else if (q.count == null) return true;
        }
        return false;
    }
};

fn translate(funcs: anytype, effects: anytype, fn_id: usize, addr: Address, frame: Invocation) ?Address {
    const fx = effects[frame.caller];
    const s = fx.ssa orelse return null;
    const callee = effects[fn_id].ssa orelse return null;
    const code = funcs[frame.caller].lowered.?.code.items;
    return addr.translate(code, s, callee.blocks[0].first, s.uses[frame.pc].args, fx.changes) catch null;
}

// Compare a bulk operation with the requested number of bytes, before
// alignment. Affine forms live in Z/(2^32). A constant difference is
// only spare capacity if the sum cannot wrap at any possible length.
fn coversLength(request: Address, count: Address, offset: u32, width: u32) bool {
    if (!request.sameTerms(&count)) return false;
    const spare = request.bias -% count.bias;
    return offset <= spare and width <= std.math.maxInt(u32) - spare;
}

// A request made after a branch uses that block's parameters, not the
// function's. Recover a single entry expression only if every incoming
// definition agrees, including loop-carried definitions.
pub fn entrySize(funcs: anytype, effects: anytype, f: usize, block: u32, size: Address, fuel: *usize) ?Address {
    const fx = effects[f];
    const cfg = fx.graph orelse return null;
    if (cfg.blocks[0].incoming.len != 0) return null;
    if (block == 0) return size;
    const s = fx.ssa orelse return null;
    const code = funcs[f].lowered.?.code.items;
    var trace: Address.Trace(1) = .{};
    trace.start(block, .{size});
    var entry: ?Address = null;
    while (trace.next(code, s, cfg, fuel) catch return null) |args| {
        if (entry) |prior| if (!prior.equal(&args[0])) return null;
        entry = args[0];
    }
    return entry;
}

fn covers(funcs: anytype, effects: anytype, source: Source, path: Path, offset: u32, width: u32, count: ?Address) bool {
    const needed = @as(u64, offset) + width;
    if (needed <= source.requested_min) return true;
    var fn_id = path.function;
    const s = effects[fn_id].ssa orelse return false;
    const code = funcs[fn_id].lowered.?.code.items;
    const args = s.uses[source.instruction_index].args;
    var size = Address.init(code, s, args[args.len - 1], 0) catch return false;
    if (count) |n| if (coversLength(size, n, offset, width)) return true;

    // Entering through a return value or a published pointer records
    // exactly which caller supplied these arguments. Match lengths only
    // after both operands have been translated to the same frame.
    var parent = path.frame;
    var block = path.block;
    var fuel: usize = 256;
    while (parent) |inv| {
        if (size.len == 0) break;
        size = entrySize(funcs, effects, fn_id, block, size, &fuel) orelse return false;
        size = translate(funcs, effects, fn_id, size, inv.*) orelse return false;
        if (inv.length) |n| if (coversLength(size, n, offset, width)) return true;
        fn_id = inv.caller;
        block = effects[fn_id].graph.?.block_at[inv.pc];
        parent = inv.parent;
    }
    return size.len == 0 and needed <= size.bias;
}

fn advances(l: Layout, effects: anytype, callee: u32, cursor: u32) bool {
    return l.steps[callee] == cursor or
        (effects[callee].kind == .allocate and effects[callee].global == cursor);
}

// Group candidates by memory, cursor, and publication protocol. A join
// can have a different allocating instruction on each predecessor. The
// sources do not grant authority: each path must reach its own actual
// call result, and its own requested length must cover the demand.
const Family = struct {
    const Witness = struct {
        first: ?u32 = null,
        joined: bool = false,
    };
    witness: *Witness,
    cache: *@import("proof_invocations.zig").Cache,
    sources: []const Source,
    ids: []const u32,
    memory: u32,
    cursor: u32,
    staged: bool,
    pitch: u32 = 0,

    fn matches(group: Family, funcs: anytype, effects: anytype, src: Source) bool {
        if (src.memory != group.memory or src.object != null or src.relative_view != null) return false;
        if (src.layout_cursor) |c| return group.staged and c == group.cursor;
        if (group.staged) return false;
        const call = funcs[src.function_index].lowered.?.code.items[src.instruction_index];
        return effects[call.arg].global == group.cursor;
    }

    fn definition(group: Family, funcs: anytype, effects: anytype, f: usize, pc: usize) ?Source {
        for (group.ids) |i| {
            const src = group.sources[i];
            if (src.function_index != f or src.instruction_index != pc or !group.matches(funcs, effects, src)) continue;
            if (group.witness.first) |first| {
                if (first != i) group.witness.joined = true;
            } else group.witness.first = i;
            return src;
        }
        return null;
    }

    // Appending through a helper can change the cursor while preserving
    // the committed prefix. A placement plan has different commit rules,
    // so its cursor may only be advanced by a recognized planning step.
    fn survives(group: Family, l: Layout, ctx: anytype, callee: u32) bool {
        const fx = ctx.effects[callee];
        if (fx.changes & inference.globalBit(group.cursor) == 0 or l.advances(ctx.effects, callee, group.cursor)) return true;
        const mask = inference.bit(group.memory);
        return !group.staged and ctx.cursors[group.cursor] & mask != 0 and fx.rewinds & mask == 0;
    }
};

// Memory SSA proves value identity, not the lifetime of the pointee.
// The direct entry block can only observe earlier instructions. For
// other blocks include all potential loops in the preservation check.
fn preserved(l: Layout, funcs: anytype, ctx: anytype, group: Family, f: usize, start: usize, end: usize, fuel: *usize) bool {
    const code = funcs[f].lowered.?.code.items;
    const g = ctx.effects[f].graph.?;
    const straight = g.block_at[end] == 0 and g.blocks[0].incoming.len == 0;
    if (straight and start > end) return false;
    const interval = if (straight) code[start..end] else code;
    if (interval.len > fuel.*) return false;
    fuel.* -= interval.len;
    for (interval) |op| {
        if (op.op == 36 and op.arg == group.cursor) return false;
        if (op.op == 16 and !group.survives(l, ctx, op.arg)) return false;
    }
    return true;
}

fn reload(l: Layout, funcs: anytype, ctx: anytype, group: Family, path: Path, pc: usize, bias: u32, committed: bool, width: u32, fuel: *usize) bool {
    const s = ctx.effects[path.function].ssa.?;
    const reaching = s.uses[pc].memory orelse return false;
    if (reaching.stores.len == 0 and reaching.callers.len == 0) return false;
    // Caller stores require checking both the tail in the caller and
    // the prefix in this frame. A transitive definition does not carry
    // that full chain of epochs yet.
    if (reaching.callers.len != 0 and !l.preserved(funcs, ctx, group, path.function, 0, pc, fuel)) return false;
    for (0..reaching.stores.len + reaching.callers.len) |k| {
        var f = path.function;
        var end = pc;
        var frame = path.frame;
        const store = if (k < reaching.stores.len) reaching.stores[k] else blk: {
            const origin = reaching.callers[k - reaching.stores.len];
            if (!origin.direct) return false;
            f = origin.function;
            end = origin.pc;
            if (frame) |inv| {
                if (inv.caller != f or inv.pc != end) return false;
                frame = inv.parent;
            }
            break :blk origin.store;
        };
        const code = funcs[f].lowered.?.code.items;
        if (code[store].op != 54 or !l.preserved(funcs, ctx, group, f, store, end, fuel)) return false;
        const fx = ctx.effects[f];
        const t = fx.ssa.?;
        const value = Address.init(code, t, t.uses[store].y, bias) catch return false;
        if (!l.walk(funcs, ctx, group, .{
            .function = f,
            .block = fx.graph.?.block_at[store],
            .end = store,
            .addr = value,
            .committed = committed,
            .depth = path.depth + 1,
            .frame = frame,
        }, width, fuel)) return false;
    }
    return true;
}

fn walk(l: Layout, funcs: anytype, ctx: anytype, group: Family, path: Path, width: u32, fuel: *usize) bool {
    const cursor = group.cursor;
    if (path.depth > 48 or fuel.* == 0) return false;
    if (group.pitch != 0) {
        if (path.count == null or path.frame != null) return false;
        if (path.guarded) {
            // A branch that left a local at its Wasm zero initializer
            // cannot supply the guarded pointer. Resolve it independently
            // of cursor effects preceding that branch, including a reset.
            var probe: usize = 128;
            if (entrySize(funcs, ctx.effects, path.function, path.block, path.addr, &probe)) |initial| {
                if (initial.len == 0 and initial.bias == 0) return true;
            }
        }
    }
    if (path.invariant()) return true;
    fuel.* -= 1;
    const effects = ctx.effects;
    const fx = &effects[path.function];
    const code = funcs[path.function].lowered.?.code.items;
    const s = fx.ssa orelse return false;
    const g = fx.graph.?;
    var committed = path.committed;
    var pc = path.end;
    var addr = path.addr;
    var count = path.count;
    while (pc > g.blocks[path.block].start) {
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        pc -= 1;
        const root = if (addr.len == 1 and addr.terms[0].scale == 1) addr.terms[0].id else 0;
        if (root == pc + 1 and code[pc].op == 16) if (group.definition(funcs, effects, path.function, pc)) |source| {
            if (!committed) return false;
            if (group.pitch != 0) return Records.covers(funcs, effects, path.function, pc, .{ .base = addr, .count = count orelse return false, .pitch = group.pitch });
            return covers(funcs, effects, source, path, addr.bias, width, count);
        };
        const ins = code[pc];
        if (count) |n| {
            if (ins.op == 36 and !n.stable(inference.globalBit(ins.arg))) count = null;
            if (ins.op == 16 and !n.stable(effects[ins.arg].changes)) count = null;
        }
        if (ins.op == 36 and ins.arg == cursor) return false;
        if (group.pitch != 0 and (ins.op == 40 or ins.op == 35) and root == pc + 1) return false;
        if (ins.op == 40 and root == pc + 1)
            return l.reload(funcs, ctx, group, path, pc, addr.bias, committed, width, fuel);
        // A local snapshot denotes the value at global.get, not the
        // current value. Only start following the slot at its read.
        if (ins.op == 35 and ins.aux == 0 and root == pc + 1) {
            addr.terms[0].id = Address.global_tag | ins.arg;
            continue;
        }
        if (ins.op == 36 and !addr.stable(ctx.aliases[ins.arg])) {
            if (group.pitch != 0 or root != Address.global_tag | ins.arg) return false;
            addr = Address.init(code, s, s.uses[pc].x, addr.bias) catch return false;
            continue;
        }
        if (ins.op != 16) continue;
        // A global may be a second result channel. Follow it backwards
        // from every normal return, including paths with no publication.
        // The ordinary walk checks cursor changes after the last write.
        const published = !addr.stable(effects[ins.arg].changes);
        if (published and root < Address.global_tag) return false;
        const producer = s.definition(code, root);
        if (published or (producer != null and producer.?.pc == pc)) {
            if (group.pitch != 0) return false;
            const callee = &effects[ins.arg];
            const t = callee.ssa orelse return false;
            const cfg = callee.graph.?;
            const body = funcs[ins.arg].lowered.?.code.items;
            const frame = Invocation{
                .caller = path.function,
                .pc = pc,
                .parent = path.frame,
                .length = count,
                .edges = group.cache.reachable(funcs, ins.arg, path.function, pc) catch null,
            };
            var reached = false;
            for (cfg.blocks[cfg.blocks.len - 1].incoming) |k| {
                const edge = cfg.edges[k];
                if (!cfg.blocks[edge.from].reachable or !Invocation.allows(&frame, k)) continue;
                const value = if (published) addr else blk: {
                    const result = t.returnValue(edge, ins.give, producer.?.index) orelse return false;
                    break :blk Address.init(body, t, result, addr.bias) catch return false;
                };
                if (!l.walk(funcs, ctx, group, .{
                    .function = ins.arg,
                    .block = edge.from,
                    .end = cfg.blocks[edge.from].end,
                    .addr = value,
                    .committed = committed,
                    .depth = path.depth + 1,
                    .frame = &frame,
                }, width, fuel)) return false;
                reached = true;
            }
            return reached;
        }
        if (l.advances(effects, ins.arg, cursor)) continue;
        if (!group.survives(l, ctx, ins.arg)) return false;
        const c = l.commits[ins.arg] orelse reservation(code, pc, effects) orelse continue;
        if (c.memory == group.memory and c.cursor == cursor) committed = true;
    }
    var reached = false;
    if (path.block == 0) {
        if (g.blocks[0].incoming.len != 0) return false;
        if (path.frame == null and (ctx.old[path.function].external or !l.complete)) return false;
        const calls: []const Invocation = if (path.frame) |inv| &.{inv.*} else l.callers[path.function].items;
        for (calls) |inv| {
            // Globals here denote the callee entry state. In the caller
            // the same slots are observed just before this invocation.
            const parent = effects[inv.caller];
            const outer = parent.ssa orelse return false;
            const value = addr.translate(funcs[inv.caller].lowered.?.code.items, outer, s.blocks[0].first, outer.uses[inv.pc].args, 0) catch return false;
            const cfg = effects[inv.caller].graph.?;
            if (!l.walk(funcs, ctx, group, .{
                .function = inv.caller,
                .frame = inv.parent,
                .block = cfg.block_at[inv.pc],
                .end = inv.pc,
                .addr = value,
                .guarded = path.guarded,
                .count = if (count) |n| n.translate(funcs[inv.caller].lowered.?.code.items, outer, s.blocks[0].first, outer.uses[inv.pc].args, 0) catch null else inv.length,
                .committed = committed,
                .depth = path.depth + 1,
            }, width, fuel)) return false;
            reached = true;
        }
        return reached;
    }
    for (g.blocks[path.block].incoming) |k| {
        const edge = g.edges[k];
        const pred = g.blocks[edge.from];
        if (!pred.reachable or !Invocation.allows(path.frame, k)) continue;
        const prev = addr.incoming(code, s, g, edge) catch return false;
        if (!l.walk(funcs, ctx, group, .{
            .function = path.function,
            .block = edge.from,
            .end = pred.end,
            .addr = prev,
            .guarded = path.guarded or (group.pitch != 0 and Records.guarded(code, s, edge, prev)),
            .count = if (count) |n| n.incoming(code, s, g, edge) catch null else null,
            .committed = committed,
            .depth = path.depth + 1,
            .frame = path.frame,
            .prior = &path,
        }, width, fuel)) return false;
        reached = true;
    }
    return reached;
}

pub fn prove(l: Layout, funcs: anytype, ctx: anytype, site: *Site, sources: []const Source, function: usize, pc: usize, id: u32, cache: *@import("proof_invocations.zig").Cache) void {
    // An earlier interval proof does not say whether multiple allocation
    // sites supply the access. Keep that independent evidence on joins.
    if (site.live_allocation and site.provenance.sources.len < 2) return;
    const fx = ctx.effects[function];
    const s = fx.ssa orelse return;
    const code = funcs[function].lowered.?.code.items;
    const addr = Address.init(code, s, id, 0) catch return;
    // Memarg offsets do not wrap, even when i32 pointer arithmetic does.
    const bytes = @as(u64, site.offset) + site.width_max;
    if (bytes > std.math.maxInt(u32)) return;
    const misc = @import("opcode.zig").misc;
    const bulk = switch (code[pc].op) {
        misc + 8, misc + 10, misc + 11 => true,
        else => false,
    };
    const ids = site.provenance.sources;
    groups: for (ids, 0..) |index, pos| {
        const src = sources[index];
        if (src.object != null or src.relative_view != null or src.memory != site.memory) continue;
        const alloc = funcs[src.function_index].lowered.?.code.items[src.instruction_index];
        const cursor = src.layout_cursor orelse ctx.effects[alloc.arg].global;
        if (ctx.initial[cursor].lo != ctx.initial[cursor].hi) continue;
        var witness = Family.Witness{};
        const group = Family{ .cache = cache, .sources = sources, .ids = ids, .memory = site.memory, .cursor = cursor, .staged = src.layout_cursor != null, .witness = &witness };
        for (ids[0..pos]) |other| if (group.matches(funcs, ctx.effects, sources[other])) continue :groups;
        var fuel: usize = 1024;
        const path = Path{
            .function = function,
            .block = fx.graph.?.block_at[pc],
            .end = pc,
            .addr = addr,
            .committed = !group.staged,
            .count = if (bulk and site.offset == 0) Address.init(code, s, s.uses[pc].z, 0) catch null else null,
        };
        if (!l.walk(funcs, ctx, group, path, @intCast(bytes), &fuel) or witness.first == null) {
            if (bulk or !group.staged) continue;
            const demand = Records.infer(code, s, fx.graph.?, path.block, addr, @intCast(bytes)) orelse continue;
            // First cover the path from the header to this field. Walk
            // backward from the header through every latch as well, so a
            // rewind after the field invalidates the next iteration.
            var records = group;
            records.pitch = demand.pitch;
            var prefix = path;
            const first = fx.graph.?.blocks[demand.header].start;
            if (!l.preserved(funcs, ctx, group, function, first, pc, &fuel)) continue;
            prefix.block = demand.header;
            prefix.end = first;
            prefix.addr = demand.base;
            prefix.count = demand.count;
            witness = .{};
            fuel = 1024;
            if (!l.walk(funcs, ctx, records, prefix, @intCast(bytes), &fuel) or witness.first == null) continue;
        }
        site.joined_allocation = witness.joined;
        site.live_allocation = true;
        if (site.status == .unproven) site.status = .dominated;
        return;
    }
}
