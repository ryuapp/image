//! Allocation epochs follow control-flow edges. A saved edge records
//! the current versions only. Fresh IDs are never rolled back when an
//! alternate arm starts or when a branch falls through.
const std = @import("std");
const State = @import("proof.zig").State;
const Value = @import("proof.zig").Value;

pub fn capture(p: *State) ![]usize {
    return p.report.a.dupe(usize, p.epochs[0..@min(p.pages.len, p.epochs.len)]);
}

pub fn restore(p: *State, saved: []const usize) void {
    @memcpy(p.epochs[0..saved.len], saved);
}

pub const Join = struct {
    left: []const usize,
    right: []const usize,
    merged: [64]usize = undefined,

    pub fn init(left: []const usize, p: *State) Join {
        var join = Join{ .left = left, .right = p.epochs[0..left.len] };
        for (left, join.right, 0..) |a, b, i| {
            join.merged[i] = if (a == b) a else p.freshEpoch(i);
        }
        return join;
    }

    // A version from just one path cannot become the version of the join.
    // Retag only direct evidence valid at that predecessor. The ordinary
    // value meet still checks memory identity and takes the smaller extent.
    pub fn project(self: *const Join, v: Value, side: enum { left, right }) Value {
        const source = if (side == .left) self.left else self.right;
        var out = v;
        inline for (.{ "borrow", "nonzero_borrow" }) |name| {
            if (@field(out, name)) |*b| {
                const i: u6 = @truncate(b.memory);
                if (source[i] == b.epoch) b.epoch = self.merged[i];
            }
        }
        return out;
    }
};
