const std = @import("std");

const S = []const u8;
const Mode = @import("instrument.zig").Mode;
const A = std.mem.Allocator;
extern fn waz_tests([*]const u8, usize, [*]const u8, usize, *anyopaque, *const fn (*anyopaque, u32, [*]const u8, usize, u32) callconv(.c) void) ?[*:0]const u8;
const Report = struct {
    a: A,
    mode: Mode,
    sites: []const S,
    counters: std.ArrayList(u32) = .empty,
    passed: usize = 0,
    failed: usize = 0,
    err: ?anyerror = null,
    fn counter(r: *Report, name: S, value: u32) !void {
        const idx = try std.fmt.parseInt(usize, name["waz:counter:".len..], 10);
        if (idx >= r.counters.items.len) try r.counters.appendNTimes(r.a, 0, idx + 1 - r.counters.items.len);
        const dst = &r.counters.items[idx];
        dst.* = if (r.mode == .loop) @max(dst.*, value) else dst.* | value;
    }
    fn event(ptr: *anyopaque, kind: u32, p: [*]const u8, n: usize, value: u32) callconv(.c) void {
        const r: *Report = @ptrCast(@alignCast(ptr));
        const name = p[0..n];
        switch (kind) {
            0 => r.passed += 1,
            1 => {
                r.failed += 1;
                std.debug.print("FAIL {s}: ", .{name});
            },
            2 => if (value < r.sites.len and (std.mem.eql(u8, name, "fault") or std.mem.eql(u8, name, "stop"))) std.debug.print("{s} at {s}\n", .{ name, r.sites[value] }) else std.debug.print("{s}\n", .{name}),
            3 => r.counter(name, value) catch |err| {
                r.err = err;
            },
            else => unreachable,
        }
    }
};
pub fn tests(a: A, io: std.Io, bytes: S, filter: S, hitfile: S, mode: Mode, map: S) !bool {
    const sites: []const S = switch (mode) {
        .loop => (try std.json.parseFromSliceLeaky(struct { sites: []const S }, a, try std.Io.Dir.cwd().readFileAlloc(io, map, a, .limited(1 << 24)), .{ .ignore_unknown_fields = true })).sites,
        .address => try std.json.parseFromSliceLeaky([]const S, a, try std.Io.Dir.cwd().readFileAlloc(io, map, a, .limited(1 << 24)), .{}),
        else => &.{},
    };
    var r = Report{ .a = a, .mode = mode, .sites = sites };
    if (waz_tests(bytes.ptr, bytes.len, filter.ptr, filter.len, &r, Report.event)) |msg| {
        std.debug.print("Wasmtime: {s}\n", .{msg});
        return error.TestRuntime;
    }
    if (r.err) |err| return err;
    if (!@import("builtin").is_test) std.debug.print("{d} passed, {d} failed\n", .{ r.passed, r.failed });
    if (hitfile.len > 0) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hitfile, .data = std.mem.sliceAsBytes(r.counters.items) });
    return r.failed == 0 and r.passed != 0;
}
