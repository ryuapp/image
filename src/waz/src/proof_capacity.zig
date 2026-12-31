//! Induction over private global writes. Check one physical memory at a
//! time, without exporting provisional bounds to the caller summaries.
const std = @import("std");
const proof = @import("proof.zig");
const page = @import("proof_ir.zig").page_bytes;
const Value = proof.Value;
const Check = @This();

// Encode a guaranteed endpoint as one, reserving zero for no evidence.
const Room = struct {
    all: u64 = 0,
    positive: u64 = 0,

    fn from(v: Value, mem: u32, pages: u32) Room {
        var bytes = (@as(u64, pages) * page + 1) -| v.hi;
        if (v.span) |s| if (s.memory == mem) {
            bytes = @max(bytes, s.bytes + 1);
        };
        var positive = bytes;
        if (v.nonzero_span) |s| if (s.memory == mem) {
            positive = @max(positive, s.bytes + 1);
        };
        return .{ .all = bytes, .positive = positive };
    }

    fn apply(self: Room, v: *Value, mem: u32, replace: bool) void {
        if (self.all != 0) {
            if (v.span == null or replace or (v.span.?.memory == mem and v.span.?.bytes < self.all - 1))
                v.span = .{ .memory = mem, .bytes = self.all - 1 };
        }
        if (self.positive > self.all) {
            if (v.nonzero_span == null or replace or (v.nonzero_span.?.memory == mem and v.nonzero_span.?.bytes < self.positive - 1))
                v.nonzero_span = .{ .memory = mem, .bytes = self.positive - 1 };
        }
    }
};

memory: u32,
rooms: []Room,
observed: []bool,
changed: bool = false,

pub fn store(c: *Check, j: u32, p: *proof.State, v: Value) void {
    const room = &c.rooms[j];
    if (room.positive == 0) return;
    const evidence = Room.from(v, c.memory, p.pages[c.memory]);
    const before = room.*;
    room.all = @min(room.all, evidence.all);
    if (v.hi != 0) {
        c.observed[j] = true;
        room.positive = @min(room.positive, evidence.positive);
    }
    if (!std.meta.eql(before, room.*)) c.changed = true;
}

pub fn strengthen(funcs: anytype, memories: anytype, base: anytype, globals: []Value, use_prior: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const written = try a.alloc(bool, globals.len);
    @memset(written, false);
    var writers: std.ArrayList(usize) = .empty;
    for (funcs, 0..) |d, i| if (d.lowered) |body| {
        var relevant = false;
        for (body.code.items) |ins| {
            if (ins.op != 36) continue;
            const init = base.initial[ins.arg];
            if (init.lo != init.hi or globals[ins.arg].hi == 0) continue;
            written[ins.arg] = true;
            relevant = true;
        }
        if (relevant) try writers.append(a, i);
    };
    if (writers.items.len == 0) return;
    const candidates = try a.alloc(Value, globals.len);
    const rooms = try a.alloc(Room, globals.len);
    const observed = try a.alloc(bool, globals.len);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (memories[0..@min(64, memories.len)], 0..) |memory, index| {
        const mem: u32 = @intCast(index);
        @memset(observed, false);
        for (rooms, written, base.initial) |*room, active, init| {
            room.* = if (active) Room.from(init, mem, memory.lo) else .{};
            // A zero initializer imposes no condition on nonzero writes.
            if (active and init.hi == 0) room.positive = @max(room.all, @as(u64, memory.hi orelse 65536) * page);
        }
        for (0..12) |_| {
            @memcpy(candidates, globals);
            for (rooms, candidates) |room, *v| room.apply(v, mem, true);
            var check = Check{ .memory = mem, .rooms = rooms, .observed = observed };
            for (writers.items) |i| {
                const d = funcs[i];
                const body = d.lowered.?;
                for (body.code.items) |ins| {
                    if (ins.op == 36 and rooms[ins.arg].positive != 0) break;
                } else continue;
                _ = scratch.reset(.retain_capacity);
                var tmp = proof.Report{ .a = scratch.allocator(), .collecting = true, .use_prior = use_prior };
                var ctx = base;
                ctx.at = i;
                ctx.globals = candidates;
                ctx.room_check = &check;
                try body.verify(&tmp, d.name, d.locals.len, d.params.len, memories, ctx);
            }
            if (check.changed) continue;
            // Only a complete stable sweep can publish an invariant.
            for (rooms, globals, observed) |room, *v, seen| {
                if (!seen) continue;
                const trivial = (@as(u64, memory.lo) * page + 1) -| v.hi;
                var useful = room;
                if (useful.all <= trivial) useful.all = 0;
                if (useful.positive <= trivial) useful.positive = 0;
                useful.apply(v, mem, false);
            }
            break;
        }
    }
}
