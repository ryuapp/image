//! Solver lifecycle, query interning and serialization of proof results.
const std = @import("std");
const A = std.mem.Allocator;
const S = []const u8;
const safety = @import("proof_safety.zig");
pub const query_limit = 4096;
const Status = enum { constant, interval, smt, dominated, unproven };
pub const StaticObject = struct {
    name: S,
    memory: u32,
    backing: ?u32 = null,
    parent: ?u32 = null,
    // The immediate container of an explicit trailing window. Only loads
    // may span its prefix. Ordinary subviews never inherit this relation.
    read_window: ?u32 = null,
    base: u32,
    bytes: u32,

    record_bytes: u32 = 0,

    // Starts congruent modulo m repeat within a record modulo gcd(m, stride).
    // Each cell of that size is wholly inside a record. The last possible
    // start in the record has exactly cell - position bytes left.
    fn fieldFits(cell: u32, relative: i64, width: u32) bool {
        return width <= cell and @mod(relative, cell) <= cell - width;
    }

    pub fn withinRecord(obj: StaticObject, site: Site, residues: u64) bool {
        const stride = obj.record_bytes;
        if (stride == 0 or site.width_max <= 1) return true;
        if (site.width_max > stride) return false;
        const first = @as(u64, site.address_min) + site.offset;
        const last = site.endMax() - 1;
        if (first >= obj.base and (first - obj.base) / stride == (last - obj.base) / stride) return true;
        if (site.congruence) |c| {
            const relative = @as(i64, c.residue) + site.offset - obj.base;
            if (fieldFits(std.math.gcd(c.stride, stride), relative, site.width_max)) return true;
        }
        const cell = std.math.gcd(@as(u32, @bitSizeOf(@TypeOf(residues))), stride);
        var bits = residues;
        while (bits != 0) : (bits &= bits - 1) {
            const relative = @as(i64, @ctz(bits)) + site.offset - obj.base;
            if (!fieldFits(cell, relative, site.width_max)) break;
        }
        if (residues != 0 and bits == 0) return true;
        return safety.withinRecordRanges(&site, obj.base, stride, residues);
    }

    pub fn covers(obj: StaticObject, site: Site, residues: u64) bool {
        const first = @as(u64, site.address_min) + site.offset;
        const end = site.endMax();
        if (site.memory != obj.memory or first < obj.base or end > @as(u64, obj.base) + obj.bytes) return false;
        // A fixed bulk interval can be partitioned into complete records
        // when both endpoints lie on record boundaries within the array.
        // Neither a scalar nor an upper bound on a variable length is
        // evidence for this. Keep field-level reasoning separate.
        const stride = obj.record_bytes;
        if (site.exact_bulk and site.address_min == site.address_max and
            stride != 0 and obj.bytes % stride == 0 and
            (first - obj.base) % stride == 0 and site.width_max % stride == 0 and
            first + site.width_max == end) return true;
        return obj.withinRecord(site, residues);
    }
};
pub const RelativeView = struct {
    name: S,
    anchor: u32,
    offset: u32,
    bytes: u32,
    flexible: bool = false,
    prefix: ?u32 = null,
};
// Half-open byte interval relative to the unchanged frame base. Each
// member is the union hull over all paths reaching that same view.
pub const RelativeSpan = struct {
    view: u32,
    start: u32,
    end: u32,
    phase: @import("proof_residues.zig").Phase = .{},

    pub fn extent(index: u32, v: RelativeView, spans: []const RelativeSpan) RelativeSpan {
        const whole = RelativeSpan{ .view = index, .start = v.offset, .end = v.offset + v.bytes };
        for (spans) |span| {
            if (span.view == index and span.start >= whole.start and span.start <= span.end and span.end <= whole.end)
                return span;
        }
        return whole;
    }

    pub fn disjoint(x: RelativeSpan, y: RelativeSpan) bool {
        return x.end <= y.start or y.end <= x.start;
    }
};
pub const CheckedView = struct {
    view: u32,
    function_index: u32,
    instruction_index: u32,
    // Fixed alternatives need no dynamic span guard.
    guard: ?u32,
};
pub const FlexExtent = struct {
    view: u32,
    constructor: u32,
    function_index: u32,
    instruction_index: u32,
    request: u32,
    slot: ?u32 = null,
    slots: u32 = 1,
    stride: ?u32 = null,
};
pub const Source = struct {
    relative_view: ?u32 = null,
    object: ?u32 = null,
    function: S,
    function_index: u32,
    instruction_index: u32,
    memory: u32,
    guaranteed_bytes: u32,
    layout_cursor: ?u32 = null,
    requested_min: u32 = 0,
};
pub const Reservation = struct {
    kind: enum { reserve, check },
    function_index: u32,
    function: S,
    instruction_index: u32,
    memory: u32,
    global: ?u32,
    prefix: ?@import("proof_partitions.zig").Partition = null,
};
pub const Frontier = struct {
    kind: enum { external, literal, load, unresolved },
    memory_stop: ?@import("memory_ssa.zig").Stop = null,
    memory_unknown: ?@import("memory_ssa.zig").Unknown = null,
    function_index: ?u32 = null,
    function: ?S = null,
    location: enum { global, parameter, result, instruction, ssa },
    index: u32,
};
pub const Congruence = struct { stride: u32, residue: u32 };
pub const AnchorRange = struct { low: u32, high: u32 };

// An allocation in a single-entry sequence of monotonic advances. A
// reset expires ALL of these views. Static instruction identity alone
// cannot establish that two pointers belong to the same activation.
pub const Pin = struct {
    function: u32,
    reset: u32,
    cursor: u32,
    floor: u32,
    publish: u32,
    allocation: u32,
    phase: @import("proof_residues.zig").Phase = .{},
    // Relative to a particular returned address, not the publication.
    // A comparison also needs a shared, non-reentrant receiving activation.
    receiver: ?struct {
        function: u32,
        instruction: u32,
        phase: @import("proof_residues.zig").Phase,
    } = null,

    pub fn separateWhileLive(x: Pin, y: Pin, left: u32, right: u32) bool {
        if (x.function != y.function or x.reset != y.reset or x.cursor != y.cursor or
            x.floor != y.floor or x.publish != y.publish) return false;
        return x.allocation != y.allocation or x.phase.apart(y.phase, left, right);
    }
};
pub const Site = struct {
    pub fn hasPublication(site: *const Site) bool {
        return site.published_slice != null or site.published_tail != null or
            site.published_endpoint != null or site.published_chunk != null;
    }

    // A window extends the range of a read, never the lifetime of
    // the pointer. Its SSA definition still names the narrower child.
    pub fn staticOrigin(site: *const Site) ?u32 {
        return site.read_window_origin orelse site.static_extent;
    }

    pub fn hasStaticOrigin(site: *const Site, obj: u32) bool {
        return obj == site.staticOrigin() or std.mem.indexOfScalar(u32, site.static_alternatives, obj) != null;
    }

    // Intersect the unsigned interval with the possible low six bits.
    // An empty intersection gives no witness and never certifies a site.
    pub fn intersectResidues(site: *Site, bits: u64) void {
        const lo, const hi = @import("proof_residues.zig").intersect(site.address_min, site.address_max, bits) orelse return;
        if (site.end_bound) |end| {
            if (lo > end) return;
            site.end_bound = @min(end, @as(u64, hi) + site.width_max);
        }
        site.address_min = lo;
        site.address_max = hi;
    }

    pub fn endMax(site: Site) u64 {
        return (site.end_bound orelse (@as(u64, site.address_max) + site.width_max)) + site.offset;
    }

    // After a physical proof, the end cannot exceed the declared memory
    // maximum. Keep this as a joint bound: the largest bulk transfer may
    // start much earlier than the largest address. Never use this fact
    // to establish the physical proof itself.
    pub fn intersectCapacity(site: *Site, pages: u32) void {
        if (site.status == .unproven or site.imported_memory or pages > 65536) return;
        const bytes = @as(u64, pages) * @import("proof_ir.zig").page_bytes;
        if (bytes < site.offset or site.endMax() <= bytes) return;
        const limit = bytes - site.offset;
        if (site.address_min >= limit) return;
        site.end_bound = limit;
    }

    provenance: struct {
        sources: []const u32 = &.{},
        reservations: []const u32 = &.{},
        static_bases: []const u32 = &.{},
        fixed_address: ?u64 = null,
        frontier: []const Frontier = &.{},
        derived: bool = false,
        uncertain_offset: bool = false,
        other_memory: bool = false,
        external: bool = false,
        loaded: bool = false,
        literal: bool = false,
        unresolved: bool = false,
        guaranteed_bytes: ?u32 = null,
    } = .{},
    function: S,
    instruction: S,
    memory: u32,
    initial_pages: u32,
    known_pages: u32,
    write: bool = false,
    imported_memory: bool = false,
    address_min: u32 = 0,
    copy_separation: ?safety.Separation = null,
    address_max: u32,
    width_max: u32,
    exact_bulk: bool = false,
    // Exclusive bound on the correlated address + length, before memarg.
    end_bound: ?u64 = null,
    congruence: ?Congruence = null,
    // Possible address residues before memarg displacement. Two words
    // keep the JSON report lossless for readers using binary64 numbers.
    address_residues: ?[2]u32 = null,
    address_ranges: []const AnchorRange = &.{},
    allocation_call: ?@import("proof_values.zig").AllocationCall = null,
    birth: ?@import("proof_birth.zig") = null,
    pinned_source: ?u32 = null,
    pin: ?Pin = null,
    offset: u32,
    call_contexts: usize = 0,
    caller_query: ?usize = null,
    caller_extent_query: ?usize = null,
    path_query: ?usize = null,
    independent_path_query: ?usize = null,
    independent_caller_query: ?usize = null,
    independent_extent_query: ?usize = null,
    allocation_query: ?usize = null,
    status: Status = .unproven,
    query: ?usize = null,
    query_skip: ?enum { missing_address, missing_width, expression_limit, no_relation, query_limit } = null,
    independent_query: ?usize = null,
    prior_access: bool = false,
    independent: bool = false,
    allocation_origin: enum { none, direct, derived, expired, other_memory } = .none,
    live_allocation: bool = false,
    control_excluded: bool = false,
    joined_allocation: bool = false,
    local_reference: ?@import("proof_activation.zig").Reference = null,
    reference_owners: []const u32 = &.{},
    once_per_owner: bool = false,
    once_while_borrowed: bool = false,
    borrows: []const @import("proof_borrow.zig").Borrow = &.{},
    static_extent: ?u32 = null,
    read_window_origin: ?u32 = null,
    static_alternatives: []const u32 = &.{},
    // Possible writers of the same record field, indexed by report site.
    // These are not must-reaching definitions.
    record_stores: []const u32 = &.{},
    appended_record: ?@import("proof_append.zig").Witness = null,
    flex_extents: []const FlexExtent = &.{},
    checked_views: []const CheckedView = &.{},
    published_slice: ?@import("proof_published.zig").Witness = null,
    published_endpoint: ?@import("proof_published.zig").Endpoint = null,
    published_tail: ?@import("proof_published_tail.zig").Witness = null,
    published_chunk: ?@import("proof_published.zig").Chunk = null,
    fixed_tail: ?@import("proof_suffix.zig").Witness = null,
    retained_prefix: ?@import("proof_retained.zig").Witness = null,
    relative_extents: []const u32 = &.{},
    relative_spans: []const RelativeSpan = &.{},
    relative_anchor: ?AnchorRange = null,
    projection_anchor: ?u32 = null,
    initializer: ?usize = null,
    established_pages: u32 = 0,
    segment_source: ?struct {
        index: u32,
        available_min: u32,
        offset_max: u32,
        query: ?usize = null,
        independent_query: ?usize = null,
        caller_query: ?usize = null,
        independent_caller_query: ?usize = null,
        call_contexts: usize = 0,
        proven: bool,
    } = null,
};
pub const Report = struct {
    a: A,
    scratch: @import("proof_ir.zig") = .{},
    collecting: bool = false,
    // Scratch replays can consume direct proofs without queueing SMT.
    emit_queries: bool = true,
    use_prior: bool = true,
    rounds: usize = 0,
    unknown: usize = 0,
    contracts: []const @import("inference.zig").Contract = &.{},
    checked_grows: usize = 0,
    allocations: usize = 0,
    cursor_events: std.ArrayList(safety.Event) = .empty,
    memory_ssa: @import("memory_ssa.zig").Stats = .{},
    endpoint_relations: struct {
        monotone_globals: usize = 0,
        returned_spans: usize = 0,
        published_windows: usize = 0,
        global_windows: []const @import("proof_descriptors.zig").Window = &.{},
    } = .{},
    static_objects: []const StaticObject = &.{},
    initial_objects: []const ?u32 = &.{},
    relative_views: []const RelativeView = &.{},
    allocation_sources: []const Source = &.{},
    reservation_sources: []const Reservation = &.{},
    activation_calls: []const []const u32 = &.{},

    deferred_windows: std.ArrayList(Window) = .empty,
    induction_loops: usize = 0,
    flow: struct { functions: usize = 0, blocks: usize = 0, edges: usize = 0, ssa: usize = 0, closed: usize = 0, live_parameters: usize = 0 } = .{},
    sites: std.ArrayList(Site) = .empty,
    queries: std.array_hash_map.String(void) = .empty,

    pending: std.ArrayList(Pending) = .empty,
    paths: std.AutoHashMapUnmanaged(usize, S) = .empty,
    retries: usize = 0,
    // A modular endpoint becomes a mathematical end only after proving
    // that this access fits the physical memory. Never feed that evidence
    // back into its own solver query.
    pub const Window = struct {
        index: usize,
        sources: []const u32,
        views: []const u32,
        spans: []const RelativeSpan = &.{},
        bases: AnchorRange,
        projection_anchor: ?u32,

        pub fn publish(w: Window, site: *Site) void {
            if (site.status == .unproven) return;
            site.provenance.sources = w.sources;
            site.relative_extents = w.views;
            site.relative_spans = w.spans;
            site.relative_anchor = w.bases;
            site.projection_anchor = w.projection_anchor;
            site.live_allocation = true;
        }
    };
    pub const Target = enum { memory, extent, segment };
    pub const Pending = struct { site: usize, count: usize, target: Target, formula: S };
    pub fn intern(r: *Report, formula: S) !?usize {
        if (r.queries.getIndex(formula)) |idx| return idx;
        if (r.queries.count() == query_limit) return null;
        return (try r.queries.getOrPut(r.a, try r.a.dupe(u8, formula))).index;
    }

    pub const Answer = enum { proved, unknown, sat };

    /// Run a stand-alone batch using the same strict answer decoder as reports.
    pub fn checkScript(io: std.Io, script: S, answers: []Answer) !void {
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, ".waz-proof-{x}.smt2", .{nonce});
        var batch = Batch{ .path = path, .temporary = true, .script = script, .answers = answers, .first = 0, .stride = 1 };
        try batch.check(io);
    }
    const Batch = struct {
        script: S,
        answers: []Answer,
        first: usize,
        stride: usize,
        path: S,
        temporary: bool,
        failure: ?anyerror = null,

        fn run(batch: *Batch, io: std.Io) void {
            batch.check(io) catch |err| {
                batch.failure = err;
            };
        }
        fn check(batch: *Batch, io: std.Io) !void {
            const dir = std.Io.Dir.cwd();
            if (batch.temporary) {
                const file = try dir.createFile(io, batch.path, .{ .exclusive = true });
                const write = file.writeStreamingAll(io, batch.script);
                file.close(io);
                write catch |err| {
                    dir.deleteFile(io, batch.path) catch {};
                    return err;
                };
            }
            defer if (batch.temporary) dir.deleteFile(io, batch.path) catch {};
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const res = try std.process.run(scratch.allocator(), io, .{ .argv = &.{ "z3", "-smt2", batch.path } });
            if (res.term != .exited or res.term.exited != 0) return error.SolverFailed;
            var lines = std.mem.tokenizeAny(u8, res.stdout, "\r\n");
            var i = batch.first;
            while (i < batch.answers.len) : (i += batch.stride) {
                const result = &batch.answers[i];
                const answer = lines.next() orelse return error.SolverFailed;
                result.* = if (std.mem.eql(u8, answer, "unsat")) .proved else if (std.mem.eql(u8, answer, "unknown")) .unknown else if (std.mem.eql(u8, answer, "sat")) .sat else return error.SolverFailed;
            }
            if (lines.next() != null) return error.SolverFailed;
        }
    };

    const Pass = enum { initial, retry, isolated, fresh_default };
    fn batchSolve(r: *Report, io: std.Io, path: S, script: *std.ArrayList(u8), indices: []const usize, pass: Pass) ![]Answer {
        const retry = pass != .initial;
        const isolated = pass == .isolated or pass == .fresh_default;
        const total = indices.len;
        const answers = try r.a.alloc(Answer, total);
        var jobs: [4]Batch = undefined;
        const count = @min(jobs.len, if (retry) total else (total + 127) / 128);
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        for (jobs[0..count], 0..) |*job, j| {
            // Expensive multi-caller obligations cluster at the end. Stripe
            // them across workers, keeping original result indices.
            var part: std.ArrayList(u8) = .empty;
            // Deterministic solver work limit, with a separate wall clock backstop.

            const budget: u32 = if (isolated) 6000000 else if (retry) 1500000 else 300000;
            const timeout: u32 = if (isolated) 2500 else 1000;
            try part.print(r.a, "(set-logic QF_BV)\n(set-option :rlimit {d})\n(set-option :timeout {d})\n", .{ budget, timeout });
            for (0..64) |i| try part.print(r.a, "(declare-const x{d} (_ BitVec 32))\n", .{i});
            const header = part.items.len;
            const check = if (pass == .isolated) "(check-sat-using qfbv)" else "(check-sat)";
            var k = j;
            while (k < total) : (k += count) {
                // Give hard obligations a fresh solver state, independent
                // of which other obligations landed on the same worker.
                if (isolated and k != j) {
                    try part.appendSlice(r.a, "(reset)\n");
                    try part.ensureUnusedCapacity(r.a, header);
                    part.appendSliceAssumeCapacity(part.items[0..header]);
                }
                const idx = indices[k];
                try part.print(r.a, "; query {d}\n(push)\n(assert {s})\n{s}\n(pop)\n", .{ idx, r.queries.keys()[idx], check });
            }
            if (script.items.len != 0) try script.appendSlice(r.a, "(reset)\n");
            try script.appendSlice(r.a, part.items);
            job.* = .{ .path = if (!retry and count == 1) path else try std.fmt.allocPrint(r.a, "{s}.{x}.{d}", .{ path, nonce, j }), .script = part.items, .temporary = retry or count > 1, .answers = answers, .first = j, .stride = count };
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script.items });
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (jobs[0..count]) |*job| group.async(io, Batch.run, .{ job, io });
        try group.await(io);
        for (jobs[0..count]) |job| {
            if (job.failure) |err| {
                std.debug.print("memory proof needs z3 on PATH ({s})\n", .{@errorName(err)});
                return err;
            }
        }
        return answers;
    }
    fn solve(r: *Report, io: std.Io, file: S) !void {
        const total = r.queries.count();
        if (total == 0) return;
        const indices = try r.a.alloc(usize, total);
        for (indices, 0..) |*idx, i| idx.* = i;
        const path = try std.mem.concat(r.a, u8, &.{ file, ".smt2" });
        var script: std.ArrayList(u8) = .empty;
        const answers = try r.batchSolve(io, path, &script, indices, .initial);
        var n: usize = 0;
        for (answers, 0..) |answer, i| if (answer == .unknown) {
            indices[n] = i;
            n += 1;
        };
        r.retries = n;
        if (n != 0) {
            const second = try r.batchSolve(io, path, &script, indices[0..n], if (n <= 16) .isolated else .retry);
            for (second, indices[0..n]) |answer, idx| {
                answers[idx] = answer;
            }
            // A fresh solver gives the remaining queries a clean budget.
            var left: usize = 0;
            for (indices[0..n]) |idx| if (answers[idx] == .unknown) {
                indices[left] = idx;
                left += 1;
            };
            if (left > 0 and n > 16) {
                const last = try r.batchSolve(io, path, &script, indices[0..left], if (left <= 64) .isolated else .retry);
                for (last, indices[0..left]) |answer, idx| answers[idx] = answer;
            }
            // An incremental context shares learned clauses and resource
            // history. A clean default solve can settle bit-vector queries
            // that the explicit tactic leaves undecided, and vice versa.
            // Only retry the bounded tail, retaining every decisive answer.
            var pending: usize = 0;
            for (indices[0..left]) |idx| if (answers[idx] == .unknown) {
                indices[pending] = idx;
                pending += 1;
            };
            if (pending > 0 and pending <= 64) {
                const final = try r.batchSolve(io, path, &script, indices[0..pending], .fresh_default);
                for (final, indices[0..pending]) |answer, idx| answers[idx] = answer;
            }
            for (indices[0..pending]) |idx| {
                if (answers[idx] == .unknown) r.unknown += 1;
            }
        }
        for (r.sites.items) |*s| {
            if (s.segment_source) |*src| {
                for ([_]?usize{ src.query, src.independent_query, src.caller_query, src.independent_caller_query }) |candidate| {
                    if (candidate) |q| if (answers[q] == .proved) {
                        src.proven = true;
                        break;
                    };
                }
            }
            if (s.path_query) |q| if (answers[q] == .proved and s.status == .unproven) {
                s.status = .smt;
                s.query = q;
            };
            if (s.independent_path_query) |q| if (answers[q] == .proved) {
                s.independent_query = q;
            };
            if (s.caller_query) |q| if (answers[q] == .proved and s.status == .unproven) {
                s.status = .smt;
                s.query = q;
            };
            if (s.caller_extent_query) |q| if (answers[q] == .proved) {
                s.allocation_query = q;
            };
            if (s.independent_caller_query) |q| if (answers[q] == .proved) {
                s.independent_query = q;
            };
            if (s.independent_extent_query) |q| if (answers[q] == .proved) {
                s.independent_query = q;
                s.allocation_query = q;
            };
            if (s.allocation_query) |q| if (answers[q] == .proved) {
                s.live_allocation = true;
                if (s.status == .unproven) {
                    s.status = .smt;
                    s.query = q;
                }
            };
            if (s.query) |q| if (answers[q] == .proved) {
                s.status = .smt;
            };
            if (s.independent_query) |q| if (answers[q] == .proved) {
                s.independent = true;
                if (s.status == .unproven or s.status == .smt) {
                    s.status = .smt;
                    s.query = q;
                    s.prior_access = false;
                }
            };
        }
    }
    pub fn safetyCounts(r: *const Report) !safety.Counts {
        return safety.countScoped(r.a, r.sites.items, r.cursor_events.items, r.static_objects, r.relative_views, r.activation_calls);
    }

    pub fn save(r: *Report, io: std.Io, file: S) !void {
        try r.solve(io, file);
        for (r.deferred_windows.items) |w| w.publish(&r.sites.items[w.index]);
        var counts: [5]usize = @splat(0);
        for (r.sites.items) |*site| {
            if ((site.static_extent != null or site.static_alternatives.len != 0 or site.relative_extents.len != 0 or site.flex_extents.len != 0 or site.checked_views.len != 0 or site.published_slice != null) and site.status != .unproven) site.live_allocation = true;
            counts[@backingInt(site.status)] += 1;
            if (site.status != .unproven or site.query != null) site.query_skip = null;
        }
        var independent: usize = 0;
        var live: usize = 0;
        var pages: usize = 0;
        for (r.sites.items) |site| {
            independent += @intFromBool(site.independent);
            live += @intFromBool(site.live_allocation);
            pages += @intFromBool(site.established_pages > site.initial_pages);
        }
        const data = try std.json.Stringify.valueAlloc(r.a, .{ .contracts = r.contracts.len, .safety = try r.safetyCounts(), .activation_calls = r.activation_calls, .cursor_events = r.cursor_events.items, .flow = r.flow, .rounds = r.rounds, .induction_loops = r.induction_loops, .checked_grows = r.checked_grows, .allocations = r.allocations, .memory_ssa = r.memory_ssa, .endpoint_relations = r.endpoint_relations, .static_objects = r.static_objects, .relative_views = r.relative_views, .allocation_sources = r.allocation_sources, .reservation_sources = r.reservation_sources, .within_live_allocation = live, .without_prior_access = independent, .additional_page_facts = pages, .total = r.sites.items.len, .constant = counts[0], .interval = counts[1], .smt = counts[2], .dominated = counts[3], .unproven = counts[4], .queries = r.queries.count(), .solver_retries = r.retries, .solver_unknown = r.unknown, .sites = r.sites.items }, .{});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = data });
        std.debug.print("IR memory ranges: {d}/{d} proven (constant {d}, interval {d}, SMT {d} from {d} queries, dominated {d}); {d} unproven\n", .{ r.sites.items.len - counts[4], r.sites.items.len, counts[0], counts[1], counts[2], r.queries.count(), counts[3], counts[4] });
    }
};
