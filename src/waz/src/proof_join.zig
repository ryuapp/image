//! Facts reaching a structured control-flow join. Retain SSA identity:
//! reconstructing an equal expression could reuse bounds from just one arm.
const std = @import("std");
const proof = @import("proof.zig");
const Fact = proof.State.Fact;

fn meet(comptime T: type, a: T, b: T) ?T {
    if (T != Fact) return if (std.meta.eql(a, b)) a else null;
    if (a.mem != b.mem or a.base != b.base) return null;
    return .{
        .mem = a.mem,
        .base = a.base,
        .finish = @min(a.finish, b.finish),
        .minimum = @min(a.minimum, b.minimum),
        .implied = a.implied or b.implied,
    };
}

// The accumulator belongs to the exit frame. Compact it in place.
// Beyond the search budget keep only an identical prefix.
pub fn common(comptime T: type, saved: []T, incoming: []const T) []T {
    var n: usize = 0;
    var budget: usize = 4096;
    for (saved, 0..) |item, i| {
        if (i < incoming.len and std.meta.eql(item, incoming[i])) {
            saved[n] = item;
            n += 1;
            continue;
        }
        for (incoming) |other| {
            if (budget == 0) return saved[0..n];
            budget -= 1;
            if (meet(T, item, other)) |both| {
                saved[n] = both;
                n += 1;
                break;
            }
        }
    }
    return saved[0..n];
}
