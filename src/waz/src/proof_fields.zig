//! Candidate flow through columns of typed record arrays. An unresolved
//! read may observe an earlier invocation or an uninitialized slot. Keep
//! the load frontier open even if there is just one matching store.
const std = @import("std");
const Report = @import("proof_report.zig");
const A = std.mem.Allocator;

const Field = struct {
    object: u32,
    byte: u32,

    // Avoid mixing two columns when only the row index is unknown.
    // Only use a residue if it fixes the position inside the full row.
    fn of(obj: Report.StaticObject, id: u32, site: Report.Site, residues: u64) ?Field {
        const stride = obj.record_bytes;
        if (stride == 0 or site.width_max > stride or !obj.covers(site, residues)) return null;
        const residue = if (site.address_min == site.address_max)
            site.address_min
        else if (site.congruence != null and site.congruence.?.stride % stride == 0)
            site.congruence.?.residue
        else blk: {
            if (residues == 0 or @bitSizeOf(u64) % stride != 0) return null;
            const first: u32 = @ctz(residues);
            var bits = residues;
            while (bits != 0) : (bits &= bits - 1) {
                if (@as(u32, @ctz(bits)) % stride != first % stride) return null;
            }
            break :blk first;
        };
        const byte: u32 = @intCast(@mod(@as(i64, residue) + site.offset - obj.base, stride));
        return .{ .object = id, .byte = byte };
    }
};

const Access = struct {
    site: u32,
    value: u32,
    lo: u64,
    end: u64,
};
const Bucket = struct {
    stores: std.ArrayList(Access) = .empty,
    loads: std.ArrayList(Access) = .empty,
};

pub fn index(a: A, r: *Report.Report, funcs: anytype, ctx: anytype, frames: anytype, starts: []const usize, pcs: []const usize, addresses: []const u32, relocations: []const ?u32, graph: anytype) !void {
    var fields: std.array_hash_map.Auto(Field, Bucket) = .empty;
    for (frames, ctx.effects, 0..) |frame, fx, f| {
        const s = fx.ssa orelse continue;
        const code = funcs[f].lowered.?.code.items;
        for (starts[f]..starts[f + 1]) |i| {
            const reloc = relocations[i] orelse continue;
            const object = r.allocation_sources[reloc].object orelse continue;
            const pc = pcs[i];
            // A projected field has an additional operand-origin obligation.
            // Do not forward it as a proven index before the path walk.
            if (code[pc].projection_base != null) continue;
            const op = code[pc].op;
            if (op != 40 and op != 54) continue;
            const use = s.uses[pc];
            if (op == 40 and use.memory != null) continue;
            const site = r.sites.items[i];
            if (site.imported_memory or site.width_max != 4) continue;
            const id = addresses[i] - frame.base;
            const low = if (id < fx.residues.len) fx.residues[id] else 0;
            const field = Field.of(r.static_objects[object], object, site, low) orelse continue;
            const entry = try fields.getOrPut(a, field);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const list = if (op == 54) &entry.value_ptr.stores else &entry.value_ptr.loads;
            try list.append(a, .{
                .site = @intCast(i),
                .value = frame.base + if (op == 54) use.y else @as(u32, @intCast(pc + 1)),
                .lo = @as(u64, site.address_min) + site.offset,
                .end = site.endMax(),
            });
        }
    }
    var matches: std.ArrayList(u32) = .empty;
    for (fields.values()) |bucket| {
        for (bucket.loads.items) |read| {
            matches.clearRetainingCapacity();
            for (bucket.stores.items) |write| {
                if (write.end <= read.lo or read.end <= write.lo) continue;
                try matches.append(a, write.site);
                try graph.recordEdge(read.value, write.value);
            }
            if (matches.items.len != 0)
                r.sites.items[read.site].record_stores = try r.a.dupe(u32, matches.items);
        }
    }
}
