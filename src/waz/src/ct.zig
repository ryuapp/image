//! Lower compile-time programs to Wasm. The guest owns control flow and
//! evaluation order. Typed values and compiler objects never leave the host.
const std = @import("std");
extern fn waz_eval([*]const u8, usize, *anyopaque, *const fn (*anyopaque, u32) callconv(.c) i32) ?[*:0]const u8;
const Bytes = @import("bytes.zig");
const R = @import("ast.zig").Ref;
const S = []const u8;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
pub const Op = enum(u32) { push_call, pop_call, statement, enter, leave, begin, apply, borrow, empty, discard, truth, iterate, next, unbind, finish, declare, bind, assign, result };
const Code = struct {
    w: Bytes,
    std_name: S,
    functions: std.array_hash_map.String(R) = .empty,
    steps: std.ArrayList(Step) = .empty,
    batches: std.ArrayList(Batch) = .empty,
    start: usize = 0,

    const Step = struct { op: Op, id: u32, argc: u32 };
    const Batch = struct { start: usize, end: usize };

    // Only straight-line host work can share a call. Wasm still owns every
    // control-flow edge, including loop exits, early returns and guest calls.
    fn emit(c: *Code, op: Op, n: R, argc: usize) !void {
        try c.steps.append(c.w.a, .{ .op = op, .id = n.id, .argc = @intCast(argc) });
        switch (op) {
            .truth, .next, .push_call, .result, .iterate, .unbind, .leave => try c.flush(),
            else => {},
        }
    }
    fn flush(c: *Code) !void {
        const end = c.steps.items.len;
        if (end == c.start) return;
        try c.w.byte(0x41);
        try c.w.sint(@intCast(c.batches.items.len));
        try c.w.raw("\x10\x00");
        const op = c.steps.items[end - 1].op;
        if (op != .truth and op != .next) try c.w.byte(0x1a);
        try c.batches.append(c.w.a, .{ .start = c.start, .end = end });
        c.start = end;
    }
    fn isStd(c: *Code, n: R) bool {
        return n.tag() == .name and eq(n.text(), c.std_name);
    }
    fn expr(c: *Code, n: R, borrow: bool, depth: usize) anyerror!void {
        if (depth >= 96) return error.ComptimeDepth;
        if (n.id == 0) return c.emit(.empty, n, 0);
        try c.emit(.begin, n, 0);
        var argc: usize = 0;
        switch (n.tag()) {
            .member => if (!c.isStd(n.at(0))) {
                try c.expr(n.at(0), true, depth + 1);
                argc = 1;
            },
            .call => {
                const f = n.at(0);
                const member = f.tag() == .member;
                if (!(member and c.isStd(f.at(0)) and eq(f.text(), "ArrayList"))) {
                    if (member) try c.expr(f.at(0), true, depth + 1) else try c.emit(.empty, n, 0);
                    for (n.children()[1..]) |id| try c.expr(n.get(id), false, depth + 1);
                    if (f.tag() == .name) if (c.functions.getIndex(f.text())) |idx| {
                        try c.emit(.push_call, n, n.count());
                        try c.w.byte(0x10);
                        try c.w.uint(idx + 2);
                        return c.emit(.pop_call, n, 0);
                    };
                    argc = n.count();
                }
            },
            .group, .list, .index, .slice, .unary, .binary => {
                for (n.children()) |id| try c.expr(n.get(id), borrow and n.tag() == .group, depth + 1);
                argc = n.count();
            },
            else => {},
        }
        try c.emit(if (borrow) .borrow else .apply, n, argc);
    }
    fn branch(c: *Code, n: R, depth: usize) anyerror!void {
        if (depth >= 96) return error.ComptimeDepth;
        try c.expr(n.at(0), false, 0);
        try c.emit(.truth, n, 0);
        try c.w.raw("\x04\x40");
        try c.block(n.at(1), depth + 1);
        const alt = n.at(2);
        if (alt.id != 0) {
            try c.w.byte(0x05);
            if (alt.tag() == .branch) try c.branch(alt, depth + 1) else try c.block(alt, depth + 1);
        }
        try c.w.byte(0x0b);
    }
    fn block(c: *Code, body: R, depth: usize) anyerror!void {
        if (depth >= 96) return error.ComptimeDepth;
        try c.emit(.enter, body, 0);
        for (body.children()) |id| {
            const n = body.get(id);
            try c.emit(.statement, n, 0);
            switch (n.tag()) {
                .function => try c.emit(.declare, n, 0),
                .ret => {
                    try c.expr(n.at(0), false, 0);
                    try c.emit(.result, n, 0);
                    try c.w.byte(0x0f);
                },
                .branch => try c.branch(n, depth),
                .each => {
                    try c.expr(n.at(0), false, 0);
                    try c.emit(.iterate, n, 0);
                    try c.w.raw("\x02\x40\x03\x40");
                    try c.emit(.next, n, 0);
                    try c.w.raw("\x45\x0d\x01");
                    try c.block(n.at(1), depth + 1);
                    try c.emit(.unbind, n, 0);
                    try c.w.raw("\x0c\x00\x0b\x0b");
                    try c.emit(.finish, n, 0);
                },
                .binding, .assign => {
                    if (n.tag() == .assign and n.at(0).tag() == .member) try c.expr(n.at(0).at(0), false, 0);
                    try c.expr(n.at(1), false, 0);
                    try c.emit(if (n.tag() == .binding) .bind else .assign, n, 0);
                },
                else => {
                    try c.expr(n, false, 0);
                    try c.emit(.discard, n, 0);
                },
            }
        }
        try c.emit(.leave, body, 0);
    }
};
pub fn execute(state: anytype, root: R, expression: bool, std_name: S) anyerror!void {
    const State = @TypeOf(state.*);
    const Bridge = struct {
        state: *State,
        code: *const Code,

        fn call(ptr: *anyopaque, index: u32) callconv(.c) i32 {
            const bridge: *@This() = @ptrCast(@alignCast(ptr));
            const s = bridge.state;
            const code = bridge.code;
            if (index >= code.batches.items.len) return -1;
            const batch = code.batches.items[index];
            var result: u32 = 0;
            for (code.steps.items[batch.start..batch.end]) |step| {
                result = s.step(step.op, step.id, step.argc) catch |err| {
                    s.err = err;
                    return -1;
                };
            }
            return @intCast(result);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var code = Code{ .w = .{ .a = a }, .std_name = std_name };
    if (!expression) for (root.children()) |id| {
        const n = root.get(id);
        if (n.tag() == .function) try code.functions.put(a, n.text(), n.at(2));
    };
    var wasm = Bytes{ .a = a };
    // Import ct.batch(i32) -> i32. All guest functions use
    // type 1, () -> void, and exchange typed values via the host stack.
    try wasm.raw("\x00asm\x01\x00\x00\x00" ++
        "\x01\x09\x02\x60\x01\x7f\x01\x7f\x60\x00\x00" ++
        "\x02\x0c\x01\x02ct\x05batch\x00\x00");
    var section = Bytes{ .a = a };
    const count = code.functions.count() + 1;
    try section.uint(count);
    for (0..count) |_| try section.byte(1);
    try wasm.section(3, &section);
    try wasm.raw("\x07\x07\x01\x03run\x00\x01");
    try section.uint(count);
    for (0..count) |i| {
        code.w.b.clearRetainingCapacity();
        try code.w.byte(0);
        const body = if (i == 0) root else code.functions.values()[i - 1];
        if (expression) try code.expr(body, false, 0) else try code.block(body, 0);
        try code.flush();
        try code.w.byte(0x0b);
        try section.vec(code.w.b.items);
    }
    try wasm.section(10, &section);
    var bridge = Bridge{ .state = state, .code = &code };
    if (waz_eval(wasm.b.items.ptr, wasm.b.items.len, &bridge, Bridge.call)) |msg| {
        if (state.err) |err| return err;
        std.debug.print("comptime: {s}\n", .{msg});
        return error.ComptimeFailed;
    }
}
