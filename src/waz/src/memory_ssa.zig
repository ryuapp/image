//! Sparse memory versions. A definition links to the previous version,
//! each block starts with a phi, and a load uses its incoming version.
//! Resolve only the bytes demanded by a use, translating address parameters
//! on each incoming edge. Unknown reaching values invalidate the whole use.
const std = @import("std");
const Graph = @import("flow_ir.zig");
const SSA = @import("ssa_ir.zig");
const Inst = @import("stack_ir.zig").Inst;
const opcode = @import("opcode.zig");
const A = std.mem.Allocator;
const Focus = @import("ssa_footprints.zig");
const Report = @import("proof_report.zig");

pub const Stop = enum { entry, may_alias, call, unknown_address, budget };

// Record the first obstacle on the demand that stopped. These counts
// partition unknown_address, not the sites downstream of each load.
pub const Unknown = enum {
    opaque_operand,
    block_load,
    block_call,
    block_global,
    block_expression,
    block_argument,
    copied_entry,
    different_entries,
    partial_definition,
    no_definition,
};

pub const Stats = struct {
    unknown_causes: std.enums.EnumFieldStruct(Unknown, usize, 0) = .{},

    word_loads: usize = 0,
    narrow_loads: usize = 0,
    narrow_forwarded: usize = 0,
    // Additional definitions for provenance only, after interval analysis.
    refined_words: usize = 0,
    caller_forwarded: usize = 0,
    forwarded: usize = 0,
    cross_block: usize = 0,
    multiple_definitions: usize = 0,
    entry: usize = 0,
    may_alias: usize = 0,
    call: usize = 0,
    unknown_address: usize = 0,
    budget: usize = 0,

    fn unknown(stats: *Stats, use: *SSA.Use, cause: Unknown) void {
        use.stop = .unknown_address;
        use.unknown = cause;
        stats.unknown_address += 1;
        switch (cause) {
            inline else => |why| @field(stats.unknown_causes, @tagName(why)) += 1,
        }
    }
};

const Address = @import("ssa_address.zig");
const Writes = @import("ssa_writes.zig");
const Iterations = @import("ssa_iterations.zig");
const Demand = struct { version: u32, addr: Address, memory: u32, progress: Iterations.Progress = .{} };

// Keep whole addresses rather than joining their terms. A predecessor
// that changes both the base and the offset contributes exactly one
// alternative, and each alternative needs a definition at every call.
const Entries = struct {
    const Form = struct { memory: u32, addr: Address };
    forms: [64]Form = undefined,
    len: usize = 0,

    fn add(entries: *Entries, memory: u32, addr: Address) Failure!void {
        for (entries.forms[0..entries.len]) |*old| if (old.memory == memory and old.addr.equal(&addr)) return;
        if (entries.len == entries.forms.len) return error.DifferentEntries;
        entries.forms[entries.len] = .{ .memory = memory, .addr = addr };
        entries.len += 1;
    }
};
pub const Reaching = struct {
    stores: []const u32 = &.{},
    callers: []const Source = &.{},

    fn save(r: Reaching, a: A) !*const Reaching {
        const result = try a.create(Reaching);
        result.* = r;
        return result;
    }
};
const Failure = error{ Entry, Alias, Call, Opaque, Budget, DifferentEntries, PartialDefinition, NoDefinition, BlockLoad, BlockCall, BlockGlobal, BlockExpression, BlockArgument };
const Versions = struct {
    cfg: Graph,
    ssa: SSA,
    code: []const Inst,
    previous: []u32,
    exits: []u32,
    limits: []u32,
    calls: []const ?Writes,
    changes: @import("inference.zig").GlobalMask,
    sites: []const ?*const Report.Site = &.{},

    fn address(v: Versions, id: u32, offset: u32) Failure!Address {
        return Address.init(v.code, v.ssa, id, offset);
    }

    // A plain load followed by a bit-preserving store is a snapshot.
    // Redirect only a completely covered lane. The source version is
    // the one before the load, even when a write intervenes. Restrict
    // the two instructions to one block so their SSA names and loop
    // iteration refer to the same activation.
    fn snapshot(v: Versions, def: u32, dst: Address, bytes: u32, item: *Demand, width: u32) Failure!?u32 {
        if (bytes < width or !dst.sameTerms(&item.addr)) return null;
        const delta = item.addr.bias -% dst.bias;
        if (delta > bytes - width) return null;
        const id = v.ssa.uses[def].y;
        if (id == 0 or id > def or v.cfg.block_at[id - 1] != v.cfg.block_at[def]) return null;
        const read = v.code[id - 1];
        const raw = switch (v.code[def].op) {
            54...57 => read.op == v.code[def].op - 14,
            opcode.simd + 11 => read.op == opcode.simd,
            else => false,
        };
        if (!raw) return null;
        item.addr = try v.address(v.ssa.uses[id - 1].x, read.aux +% delta);
        item.memory = read.arg;
        return v.previous[id - 1];
    }

    fn incoming(v: Versions, addr: Address, edge: Graph.Edge) Failure!Address {
        return addr.incoming(v.code, v.ssa, v.cfg, edge) catch |err| {
            if (err == error.Budget) return err;
            const first = v.ssa.blocks[edge.to].first;
            for (addr.terms[0..addr.len]) |t| {
                if (t.id >= Address.global_tag) continue;
                if (t.id >= first and t.id - first < v.ssa.locals + v.cfg.blocks[edge.to].height) continue;
                if (t.id == 0 or t.id > v.code.len) return error.BlockArgument;
                return switch (v.code[t.id - 1].op) {
                    16 => error.BlockCall,
                    35 => error.BlockGlobal,
                    40...53 => error.BlockLoad,
                    else => error.BlockExpression,
                };
            }
            return error.Opaque;
        };
    }

    fn resolve(v: Versions, pc: usize, mem: u32, addr: Address, lane: Address.Lane, effects: anytype, memories: anytype, out: *[32]u32, crossed: *bool, entries: *Entries, foreign: *Sources) Failure!usize {
        const width = @backingInt(lane);
        var work: [128]Demand = undefined;
        work[0] = .{ .version = v.previous[pc], .addr = addr, .memory = mem };
        var len: usize = 1;
        var cursor: usize = 0;
        var count: usize = 0;
        var initialized = false;
        var budget: usize = 512;
        while (cursor < len) : (cursor += 1) {
            var item = work[cursor];
            var version = item.version;
            while (version < v.code.len) {
                if (budget == 0) return error.Budget;
                budget -= 1;
                const ins = v.code[version];
                const use = v.ssa.uses[version];
                const def = version;
                version = v.previous[version];
                if (foreign.focus) |q| {
                    if (ins.op == 16) {
                        if (!q.dirty[ins.arg]) continue;
                    } else if (q.misses(v.sites[def].?)) continue;
                }
                if (ins.op == 16) {
                    if (effects[ins.arg].stores & @import("inference.zig").bit(item.memory) != 0) {
                        if (v.calls[ins.arg]) |writes| {
                            if (writes.disjoint(v.code, v.ssa, use.args, v.changes, item.memory, &item.addr, width)) continue;
                        }
                        if (!foreign.initializer(v, def, item.memory, &item.addr, lane, effects, memories)) return error.Call;
                        initialized = true;
                        break;
                    }
                    continue;
                }
                if (ins.arg != item.memory) {
                    if (memories[item.memory].host and memories[ins.arg].host) return error.Alias;
                    continue;
                }
                if (ins.op == opcode.misc + 10) {
                    // memory.copy snapshots the source before any write,
                    // including overlapping moves in the same memory.
                    if (use.z == 0 or use.z > v.code.len or v.code[use.z - 1].op != 65) return error.Alias;
                    const bytes = v.code[use.z - 1].arg;
                    if (bytes == 0) continue;
                    const dst = try v.address(use.x, 0);
                    if (dst.disjoint(bytes, &item.addr, width)) continue;
                    if (!dst.sameTerms(&item.addr)) return error.Alias;
                    const distance = item.addr.bias -% dst.bias;
                    if (bytes < width or distance > bytes - width) return error.Alias;
                    item.addr = try v.address(use.y, distance);
                    item.memory = ins.aux;
                    // The initial read interval no longer describes
                    // the source. Drop it for the rest of the demand.
                    foreign.focus = null;
                    continue;
                }
                const shift = opcode.memoryAlignment(ins.op) orelse return error.Alias;
                const store = try v.address(use.x, ins.aux);
                const bytes = @as(u32, 1) << shift;
                if (store.disjoint(bytes, &item.addr, width)) continue;
                if (!lane.defines(ins.op)) {
                    version = try v.snapshot(def, store, bytes, &item, width) orelse return error.Alias;
                    foreign.focus = null;
                    continue;
                }
                if (use.y == 0 or !store.sameLane(&item.addr, lane)) return error.Alias;
                if (std.mem.indexOfScalar(u32, out[0..count], def) == null) {
                    if (count == out.len) return error.Budget;
                    out[count] = def;
                    count += 1;
                }
                // A may-definition does not kill the previous version.
                if (store.equal(&item.addr)) break;
            } else {
                crossed.* = true;
                const b = version - v.code.len;
                if (b == 0) {
                    try entries.add(item.memory, item.addr);
                    continue;
                }
                for (v.cfg.blocks[b].incoming) |k| {
                    if (budget == 0) return error.Budget;
                    budget -= 1;
                    const edge = v.cfg.edges[k];
                    if (!v.cfg.blocks[edge.from].reachable) continue;
                    const progress = item.progress.prior(v.cfg, v.ssa, v.code, v.limits, edge) orelse continue;
                    const next = Demand{
                        .version = v.exits[edge.from],
                        .addr = try v.incoming(item.addr, edge),
                        .memory = item.memory,
                        .progress = progress,
                    };
                    for (work[0..len]) |seen| {
                        if (seen.version == next.version and seen.memory == next.memory and
                            seen.addr.equal(&next.addr) and seen.progress.covers(next.progress)) break;
                    } else {
                        if (len == work.len) return error.Budget;
                        work[len] = next;
                        len += 1;
                    }
                }
            }
        }
        if (entries.len != 0 and initialized) return error.Call;
        if (entries.len != 0 and count == 0) return error.Entry;
        if (entries.len != 0) return error.PartialDefinition;
        if (count == 0 and !initialized) return error.NoDefinition;
        return count;
    }
};

fn versions(a: A, fx: anytype, ssa: SSA, code: []const Inst, calls: []const ?Writes) !Versions {
    const cfg = fx.graph.?;
    const v = Versions{
        .cfg = cfg,
        .ssa = ssa,
        .code = code,
        .previous = try a.alloc(u32, code.len),
        .exits = try a.alloc(u32, cfg.blocks.len),
        .limits = try a.alloc(u32, cfg.blocks.len),
        .calls = calls,
        .changes = fx.changes,
    };
    @memset(v.limits, Iterations.unvisited);
    for (cfg.blocks, 0..) |block, b| {
        if (!block.reachable) continue;
        var version: u32 = @intCast(code.len + b);
        for (block.start..block.end) |pc| {
            v.previous[pc] = version;
            if (code[pc].writesMemory() or code[pc].op == 16) version = @intCast(pc);
        }
        v.exits[b] = version;
    }
    return v;
}

const Caller = struct { function: u32, pc: u32 };
pub const Source = struct {
    function: u32,
    pc: u32,
    store: u32,
    value: u32,
    // The defining value belongs to the store's block, not the later
    // call site. Keep the linked IR, never the scratch version graph.
    block: u32,
    code: []const Inst,
    direct: bool,
};

// Revisit a caller only when one of its operands acquires a summary.
// A summary links the return value to the original arguments and
// stable globals. Store and global effects continue to use their own
// summaries, even when the result is a known address.
fn summarizeCalls(a: A, temp: A, bodies: []const ?Versions, incoming: []const std.ArrayList(Caller), funcs: anytype) !void {
    const State = enum { skip, queued, waiting };
    const states = try temp.alloc(State, bodies.len);
    const results = try temp.alloc([]?*const Address.Summary, bodies.len);
    var budget: usize = 4_000_000;
    var max_args: usize = 0;
    for (funcs) |f| max_args = @max(max_args, f.params.len);
    const scratch = try temp.alloc(?u32, max_args);
    var work: std.ArrayList(usize) = .empty;
    try work.ensureTotalCapacity(temp, bodies.len);
    for (bodies, incoming, funcs, states, 0..) |body, callers, f, *state, i| {
        state.* = .skip;
        if (body == null or callers.items.len == 0 or std.mem.indexOfScalar(u8, f.results, 0x7f) == null) continue;
        results[i] = try temp.alloc(?*const Address.Summary, f.results.len);
        @memset(results[i], null);
        state.* = .queued;
        work.appendAssumeCapacity(i);
    }
    while (work.pop()) |i| {
        const v = bodies[i].?;
        const arity = funcs[i].results.len;
        states[i] = .skip;
        // Each projection needs agreement on all exits. An unrelated
        // opaque result must not prevent propagation of a known address.
        for (funcs[i].results, results[i], 0..) |ty, *projection, index| {
            if (ty != 0x7f or projection.* != null) continue;
            if (Address.Summary.fromBody(v.code, v.ssa, v.cfg, arity, index)) |summary| {
                const saved = try a.create(Address.Summary);
                saved.* = summary;
                projection.* = saved;
            } else if (states[i] == .skip) states[i] = .waiting;
            for (incoming[i].items) |call| {
                const caller = bodies[call.function] orelse continue;
                const use = &caller.ssa.uses[call.pc];
                const slot = if (arity == 1) &use.call_address else &caller.ssa.projections[use.results - caller.code.len - 1 + index].address;
                if (slot.* != null) continue;
                // An exact expression proved with an actual argument may
                // be consumed only by this call, never by a sibling call.
                const saved = projection.* orelse blk: {
                    const bound = Address.Summary.atCall(v.code, v.ssa, v.cfg, arity, index, caller.ssa, caller.code, use.args, scratch, &budget) orelse continue;
                    if (!bound.result.stable(caller.changes)) continue;
                    const address = try a.create(Address.Summary);
                    address.* = bound;
                    break :blk address;
                };
                if (!saved.result.stable(caller.changes)) continue;
                slot.* = saved;
                if (states[call.function] == .waiting) {
                    states[call.function] = .queued;
                    work.appendAssumeCapacity(call.function);
                }
            }
        }
    }
}

// Reverse a read through any number of forwarding functions. A repeated
// demand closes a cycle only for the same *whole* affine address. Every
// other incoming edge, including each preheader, remains on the worklist.
const CallerSearch = struct {
    const Request = struct { function: usize, memory: u32, addr: Address, direct: bool };
    pending: [128]Request = undefined,
    len: usize = 0,

    fn enqueue(q: *CallerSearch, function: usize, entries: *const Entries, direct: bool) bool {
        for (entries.forms[0..entries.len]) |form| {
            for (q.pending[0..q.len]) |*seen| {
                if (seen.function == function and seen.memory == form.memory and seen.direct == direct and seen.addr.equal(&form.addr)) break;
            } else {
                if (q.len == q.pending.len) return false;
                q.pending[q.len] = .{ .function = function, .memory = form.memory, .addr = form.addr, .direct = direct };
                q.len += 1;
            }
        }
        return true;
    }
};

const Sources = struct {
    bodies: []const ?Versions,
    focus: ?*const Focus = null,
    sources: [64]Source = undefined,
    count: usize = 0,

    fn add(q: *Sources, v: Versions, call: Caller, store: u32, direct: bool) bool {
        const value = v.ssa.uses[store].y;
        for (q.sources[0..q.count]) |old| {
            if (old.function == call.function and old.pc == call.pc and old.store == store and old.direct == direct) return true;
        }
        if (q.count == q.sources.len) return false;
        q.sources[q.count] = .{
            .function = call.function,
            .pc = call.pc,
            .store = store,
            .value = value,
            .block = v.cfg.block_at[store],
            .code = v.code,
            .direct = direct,
        };
        q.count += 1;
        return true;
    }

    // Walk backwards from *all* normal returns of the writer. Discharge
    // a path only at a full lane store to the exact requested address in
    // caller coordinates. A store to an adjacent field is transparent.
    // Unlike a may-write footprint, a missing path invalidates the result.
    fn initializer(q: *Sources, caller: Versions, pc: u32, mem: u32, addr: *const Address, lane: Address.Lane, effects: anytype, memories: anytype) bool {
        const index = caller.code[pc].arg;
        const v = q.bodies[index] orelse return false;
        const g = v.cfg;
        if (memories[mem].host or !g.summarize or g.blocks.len > Iterations.max_blocks) return false;
        const exit = g.blocks.len - 1;
        if (!g.blocks[exit].reachable) return false;
        // The requested lane is fixed in caller coordinates. Each block
        // therefore has just one demand, even on a back edge. A path to
        // the entry with no definition still rejects zero-trip loops.
        var seen: [Iterations.max_blocks]bool = @splat(false);
        var pending: [Iterations.max_blocks]u32 = undefined;
        pending[0] = @intCast(exit);
        seen[exit] = true;
        var count: usize = 1;
        var fuel: usize = 512;
        var defined = false;
        while (count != 0) {
            count -= 1;
            const b = pending[count];
            var version = v.exits[b];
            while (version < v.code.len) {
                if (fuel == 0) return false;
                fuel -= 1;
                const store = version;
                const ins = v.code[store];
                version = v.previous[store];
                if (ins.op == 16) {
                    if (effects[ins.arg].stores & @import("inference.zig").bit(mem) == 0) continue;
                } else if (ins.arg != mem) continue;
                switch (Writes.overlap(v, store, caller, pc, mem, addr, lane, &fuel)) {
                    .misses => continue,
                    .unknown => return false,
                    .defines => {
                        if (v.ssa.uses[store].y == 0 or !q.add(v, .{ .function = index, .pc = store }, store, false)) return false;
                        defined = true;
                        break;
                    },
                }
            } else {
                if (b == 0) return false;
                var reached = false;
                for (g.blocks[b].incoming) |edge| {
                    const pred = g.edges[edge].from;
                    if (!g.blocks[pred].reachable) continue;
                    if (fuel == 0) return false;
                    fuel -= 1;
                    reached = true;
                    if (seen[pred]) continue;
                    seen[pred] = true;
                    pending[count] = pred;
                    count += 1;
                }
                if (!reached) return false;
            }
        }
        if (!defined) return false;
        return true;
    }
};

fn callersFor(a: A, start: usize, forms: *const Entries, incoming: []const std.ArrayList(Caller), bodies: []const ?Versions, roots: []const bool, funcs: anytype, lane: Address.Lane, effects: anytype, memories: anytype, focus: ?*const Focus) ![]const Source {
    var q = CallerSearch{};
    var foreign = Sources{ .bodies = bodies, .focus = focus };
    if (!q.enqueue(start, forms, true)) return &.{};
    var cursor: usize = 0;
    var fuel: usize = 256;
    while (cursor < q.len) : (cursor += 1) {
        const request = &q.pending[cursor];
        const index = request.function;
        // Check visibility at every hop. A public wrapper can supply a
        // different record from any of its statically known callers.
        if (roots[index] or funcs[index].host or incoming[index].items.len == 0) return &.{};
        const target = bodies[index] orelse return &.{};
        for (incoming[index].items) |call| {
            if (fuel == 0) return &.{};
            fuel -= 1;
            const v = bodies[call.function] orelse return &.{};
            const args = v.ssa.uses[call.pc].args;
            const actual = request.addr.translate(v.code, v.ssa, target.ssa.blocks[0].first, args, v.changes) catch return &.{};
            var defs: [32]u32 = undefined;
            var crossed = false;
            var entries = Entries{};
            const count = v.resolve(call.pc, request.memory, actual, lane, effects, memories, &defs, &crossed, &entries, &foreign) catch |err| {
                // Entry is returned only if every traversed write is
                // disjoint and no predecessor has a partial definition.
                if (err != error.Entry or !q.enqueue(call.function, &entries, false)) return &.{};
                continue;
            };
            for (defs[0..count]) |store| if (!foreign.add(v, call, store, request.direct)) return &.{};
        }
    }
    return a.dupe(Source, foreign.sources[0..foreign.count]);
}

// Retry unresolved words with proven absolute footprints. Keep the
// original SSA immutable: the independent bounds pass can run in
// parallel and neither pass may use its own conclusion as a premise.
pub fn refine(a: A, r: *Report.Report, funcs: anytype, memories: anytype, ctx: @import("inference.zig").Context, starts: []const usize) !@import("inference.zig").Context {
    for (memories) |m| if (m.host) return ctx;
    for (funcs) |d| if (d.host) return ctx;
    const bodies = try a.alloc(?Versions, funcs.len);
    @memset(bodies, null);
    const calls = try a.alloc(?Writes, funcs.len);
    @memset(calls, null);
    const incoming = try a.alloc(std.ArrayList(Caller), funcs.len);
    @memset(incoming, .empty);
    const roots = try a.alloc(bool, funcs.len);
    var focus = try Focus.init(a, funcs.len);
    for (funcs, ctx.effects, 0..) |d, fx, f| {
        roots[f] = ctx.old[f].external;
        const code = (d.lowered orelse return ctx).code.items;
        if (code.len == 0) continue;
        const s = fx.ssa orelse return ctx;
        const g = fx.graph orelse return ctx;
        if (!g.summarize) return ctx;
        var v = try versions(a, fx, s, code, calls);
        const sites = try a.alloc(?*const Report.Site, code.len);
        @memset(sites, null);
        var pos = starts[f];
        for (code, 0..) |ins, pc| {
            if (ins.op == 16) {
                if (g.blocks[g.block_at[pc]].reachable)
                    try incoming[ins.arg].append(a, .{ .function = @intCast(f), .pc = @intCast(pc) });
                continue;
            }
            if (ins.op >= 17 and ins.op <= 25) return ctx;
            if (!ins.writesMemory() and opcode.memoryAlignment(ins.op) == null) continue;
            if (pos >= starts[f + 1]) return ctx;
            const site = &r.sites.items[pos];
            if (site.memory != ins.arg or site.write != ins.writesMemory()) return ctx;
            sites[pc] = site;
            if (site.write) try focus.track(a, f, site);
            pos += if (ins.op == opcode.misc + 10) @as(usize, 2) else 1;
        }
        if (pos != starts[f + 1]) return ctx;
        v.sites = sites;
        bodies[f] = v;
    }
    try Writes.build(a, calls, bodies, incoming, ctx.effects, memories);
    const effects = try a.dupe(@TypeOf(ctx.effects[0]), ctx.effects);
    for (bodies, 0..) |body, f| {
        const v = body orelse continue;
        var private: ?[]SSA.Use = null;
        for (v.code, 0..) |ins, pc| {
            if (ins.op != 40 or !v.cfg.blocks[v.cfg.block_at[pc]].reachable) continue;
            const u = v.ssa.uses[pc];
            if (u.memory != null or !focus.prepare(v.sites[pc].?, incoming)) continue;
            const addr = v.address(u.x, ins.aux) catch continue;
            var defs: [32]u32 = undefined;
            var crossed = false;
            var entries = Entries{};
            var foreign = Sources{ .bodies = bodies, .focus = &focus };
            const reaching: Reaching = result: {
                const n = v.resolve(pc, ins.arg, addr, .word, ctx.effects, memories, &defs, &crossed, &entries, &foreign) catch |err| {
                    if (err != error.Entry or roots[f] or foreign.focus == null) continue;
                    const sources = try callersFor(a, f, &entries, incoming, bodies, roots, funcs, .word, ctx.effects, memories, foreign.focus);
                    if (sources.len == 0) continue;
                    break :result .{ .callers = sources };
                };
                break :result .{ .stores = try a.dupe(u32, defs[0..n]), .callers = try a.dupe(Source, foreign.sources[0..foreign.count]) };
            };
            if (private == null) {
                private = try a.dupe(SSA.Use, v.ssa.uses);
                effects[f].ssa.?.uses = private.?;
            }
            const use = &private.?[pc];
            use.memory = try reaching.save(a);
            use.stop = null;
            use.unknown = null;
            r.memory_ssa.refined_words += 1;
        }
    }
    var result = ctx;
    result.effects = effects;
    return result;
}

pub fn build(a: A, funcs: anytype, roots: []const bool, effects: anytype, memories: anytype, totals: *Stats) !void {
    var narrow = Stats{};
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const bodies = try temp.alloc(?Versions, funcs.len);
    @memset(bodies, null);
    const incoming = try temp.alloc(std.ArrayList(Caller), funcs.len);
    @memset(incoming, .empty);
    const calls = try temp.alloc(?Writes, funcs.len);
    @memset(calls, null);
    var complete = true;
    for (funcs, effects, 0..) |d, fx, i| {
        const body = d.lowered orelse continue;
        const ssa = fx.ssa orelse {
            if (body.code.items.len != 0) complete = false;
            continue;
        };
        const cfg = fx.graph.?;
        bodies[i] = try versions(temp, fx, ssa, body.code.items, calls);
        for (body.code.items, 0..) |ins, pc| {
            if (ins.op == 35 and ins.aux == 0 and ins.arg < Address.global_tag - 1)
                ssa.uses[pc].invariant_global = fx.changes & @import("inference.zig").globalBit(ins.arg) == 0;
            if (ins.op == 16 and cfg.blocks[cfg.block_at[pc]].reachable)
                try incoming[ins.arg].append(temp, .{ .function = @intCast(i), .pc = @intCast(pc) });
        }
    }
    try summarizeCalls(a, temp, bodies, incoming, funcs);
    try @import("ssa_extremum.zig").link(a, temp, bodies, incoming, funcs);
    try Writes.build(temp, calls, bodies, incoming, effects, memories);
    for (bodies, 0..) |body, i| {
        const v = body orelse continue;
        const cfg = v.cfg;
        const ssa = v.ssa;
        for (v.code, 0..) |ins, pc| {
            const lane = Address.Lane.load(ins.op) orelse continue;
            if (!cfg.blocks[cfg.block_at[pc]].reachable) continue;
            const stats = if (lane == .word) totals else &narrow;
            if (lane == .word) totals.word_loads += 1 else totals.narrow_loads += 1;
            defer if (lane != .word and ssa.uses[pc].memory != null) {
                totals.narrow_forwarded += 1;
            };
            var defs: [32]u32 = undefined;
            var crossed = false;
            var entries = Entries{};
            const addr = v.address(ssa.uses[pc].x, ins.aux) catch |err| {
                if (err == error.Budget) {
                    ssa.uses[pc].stop = .budget;
                    stats.budget += 1;
                } else stats.unknown(&ssa.uses[pc], .opaque_operand);
                continue;
            };
            var foreign = Sources{ .bodies = bodies };
            const n = v.resolve(pc, ins.arg, addr, lane, effects, memories, &defs, &crossed, &entries, &foreign) catch |err| alternate: {
                foreign.count = 0;
                // Independent loop summary. Never combine its definition
                // with a partial list from an unsuccessful demand walk.
                const reverse = if (lane == .word) @import("ssa_reverse.zig").source(v, pc, addr, effects, memories) else null;
                if (reverse) |store| {
                    crossed = true;
                    defs[0] = store;
                    break :alternate 1;
                }
                if (err == error.Entry and complete and !roots[i] and !funcs[i].host) {
                    const sources = try callersFor(a, i, &entries, incoming, bodies, roots, funcs, lane, effects, memories, null);
                    if (sources.len != 0) {
                        ssa.uses[pc].memory = try (Reaching{ .callers = sources }).save(a);
                        stats.caller_forwarded += 1;
                        continue;
                    }
                }
                if (err == error.Entry and entries.len == 1 and entries.forms[0].memory != ins.arg) {
                    stats.unknown(&ssa.uses[pc], .copied_entry);
                    continue;
                }
                if (err == error.Entry and entries.len > 1) {
                    stats.unknown(&ssa.uses[pc], .different_entries);
                    continue;
                }
                const stop: Stop = switch (err) {
                    error.Entry => .entry,
                    error.Alias => .may_alias,
                    error.Call => .call,
                    error.Budget => .budget,
                    else => {
                        stats.unknown(&ssa.uses[pc], switch (err) {
                            error.Opaque => .opaque_operand,
                            error.BlockLoad => .block_load,
                            error.BlockCall => .block_call,
                            error.BlockGlobal => .block_global,
                            error.BlockExpression => .block_expression,
                            error.BlockArgument => .block_argument,
                            error.DifferentEntries => .different_entries,
                            error.PartialDefinition => .partial_definition,
                            error.NoDefinition => .no_definition,
                            else => unreachable,
                        });
                        continue;
                    },
                };
                ssa.uses[pc].stop = stop;
                switch (stop) {
                    inline else => |why| @field(stats, @tagName(why)) += 1,
                }
                continue;
            };
            if (foreign.count != 0) {
                ssa.uses[pc].memory = try (Reaching{
                    .stores = try a.dupe(u32, defs[0..n]),
                    .callers = try a.dupe(Source, foreign.sources[0..foreign.count]),
                }).save(a);
                stats.caller_forwarded += 1;
                continue;
            }
            stats.forwarded += 1;
            if (crossed) stats.cross_block += 1;
            if (n > 1) stats.multiple_definitions += 1;
            ssa.uses[pc].memory = try (Reaching{ .stores = try a.dupe(u32, defs[0..n]) }).save(a);
        }
    }
}
