const std = @import("std");
const ast = @import("ast.zig");
const S = []const u8;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
fn one(s: S, choices: S) bool {
    var it = std.mem.tokenizeScalar(u8, choices, ' ');
    while (it.next()) |word| if (eq(s, word)) return true;
    return false;
}

const Writer = struct {
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    indent: usize = 0,
    fn add(w: *Writer, s: S) !void {
        try w.out.appendSlice(w.a, s);
    }
    fn newline(w: *Writer) !void {
        if (w.out.items.len == 0 or w.out.items[w.out.items.len - 1] == '\n') return;
        try w.add("\n");
    }
    fn write(w: *Writer, s: S, space: bool) !void {
        if (w.out.items.len == 0 or w.out.items[w.out.items.len - 1] == '\n') {
            for (0..w.indent) |_| try w.add("    ");
        } else if (space) try w.add(" ");
        try w.add(s);
    }
};

/// Preserve comments and quoted paths. The payload of an inline WAT
/// expression belongs to Binaryen and is never tokenized as Waz.
pub fn format(a: std.mem.Allocator, source: S) !S {
    return render(a, try ast.parse(a, source, "", null), source);
}
const Layout = struct {
    block_open: bool = false,
    block_end: bool = false,
    indent: bool = false,
    dedent: bool = false,
    split: bool = false,
};
pub fn render(a: std.mem.Allocator, root: ast.Ref, source: S) !S {
    const layout = try a.alloc(Layout, root.tokens().len);
    defer a.free(layout);
    @memset(layout, .{});
    // Plan line breaks from child boundaries, leaving comments in token gaps.
    for (root.tree.nodes.items[1..], 1..) |node, index| {
        const n = root.get(@intCast(index));
        switch (node.tag) {
            .block => {
                layout[node.first].block_open = true;
                layout[node.end - 1].block_end = true;
            },
            .params, .list, .call, .group => {
                const skip: usize = if (node.tag == .call) 1 else 0;
                if (n.count() == skip) continue;
                const gap = source[root.tokens()[node.token].end..root.tokens()[node.token + 1].start];
                if (std.mem.findScalar(u8, gap, '\n') == null) continue;
                for (n.children()[skip..]) |child| layout[n.get(child).node().first].split = true;
                layout[node.token + 1].indent = true;
                layout[node.end - 1].dedent = true;
            },
            else => {},
        }
    }
    var i: usize = 0;
    var w = Writer{ .a = a };
    var prev: S = "";
    var unary = false;
    var capture = false;
    var line = false;
    while (i < root.tokens().len) : (i += 1) {
        const token = root.tokens()[i];
        const start = if (i == 0) 0 else root.tokens()[i - 1].end;
        const gap = source[start..token.start];
        var comments = std.mem.splitScalar(u8, gap, '\n');
        var first = true;
        while (comments.next()) |part| {
            const comment = std.mem.trim(u8, part, " \t\r");
            if (comment.len != 0) {
                if (!first) try w.newline();
                try w.write(comment, true);
                try w.newline();
            }
            first = false;
        }
        const tok = root.spelling(i);
        if (token.kind == .eof) break;
        const block = layout[i].block_open;
        const end = layout[i].block_end;
        const literal_end = token.role == .list_close;
        if (end or layout[i].dedent) w.indent -= 1;
        if (layout[i].indent) w.indent += 1;
        const has_break = std.mem.findScalar(u8, gap, '\n') != null;
        if (layout[i].split or layout[i].dedent or end or (line and !one(tok, "else ;")) or (has_break and !one(tok, "{ else") and !one(prev, "= ( , + ++ - * :"))) {
            try w.newline();
            if (!end and w.indent == 0 and eq(prev, "}") and !eq(tok, ";") and std.mem.findScalar(u8, gap, '/') == null) try w.add("\n");
            if (eq(prev, ";") and std.mem.countScalar(u8, gap, '\n') > 1 and std.mem.findScalar(u8, gap, '/') == null) try w.add("\n");
        }
        line = false;
        const tight = capture or one(tok, "; , ) ] : ..") or (eq(tok, "[") and token.role != .type_open) or (eq(tok, ".") and token.role != .list_dot) or (literal_end and eq(prev, "{")) or one(prev, "( [ @ ! . ..") or
            (eq(tok, "(") and !one(prev, "if for while return = + ++ - * == != <= >= < > ,")) or
            (i > 0 and root.tokens()[i - 1].role == .type_close) or unary;
        if (eq(tok, "|")) capture = !capture;
        unary = token.role == .unary;
        if (token.role == .wat_open) {
            const payload = root.spelling(i + 1);
            try w.write("{", true);
            if (std.mem.findScalar(u8, payload, '\n') != null) {
                try w.add(payload);
            } else {
                try w.add(" ");
                try w.add(std.mem.trim(u8, payload, " \t"));
                try w.add(" ");
            }
            try w.add("}");
            i += 2;
            prev = "wat_body";
            continue;
        }
        try w.write(tok, !tight);
        if (block) w.indent += 1;
        line = block or end or eq(tok, ";");
        prev = tok;
    }
    try w.newline();
    return w.out.items;
}

test "format is idempotent and keeps WAT and line comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try format(a,
        \\const m=@import("./dir/a.wat"); // module
        \\export fn f(p:*addrspace(buf) u8,s:[]u8):i32{if(p.*>=2){return -1;}else{return wat{(i32.const  3)};}}
    );
    try std.testing.expectEqualStrings(
        \\const m = @import("./dir/a.wat"); // module
        \\export fn f(p: *addrspace(buf) u8, s: []u8): i32 {
        \\    if (p.* >= 2) {
        \\        return -1;
        \\    } else {
        \\        return wat { (i32.const  3) };
        \\    }
        \\}
        \\
    , got);
    try std.testing.expectEqualStrings(got, try format(a, got));
    try std.testing.expectError(error.UnclosedDelimiter, format(a, "fn f(){"));
}

test "format pointer types, slices and concatenation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try format(a, "fn f(p:*u8,a:[]const u8):[3]u8{return a[1..2]++a[..2];}");
    try std.testing.expectEqualStrings(
        \\fn f(p: *u8, a: []const u8): [3]u8 {
        \\    return a[1..2] ++ a[..2];
        \\}
        \\
    , got);
    try std.testing.expectEqualStrings(got, try format(a, got));
}

test "keep build groups without detaching comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\const std = @import("std");
        \\
        \\pub fn build(b: std.Build) {
        \\    const root = b.addRootModule("main.waz");
        \\    root.import_symbols = true;
        \\
        \\    const math = b.addWatModule();
        \\    // Shared definitions.
        \\    math.addFile("math.wat");
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(source, try format(arena.allocator(), source));
}

test "format nested list literals and member calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try format(a, "const x=F(.{},.{\n.{1,2}, .{3}.len,});");
    try std.testing.expectEqualStrings(
        \\const x = F(.{}, .{
        \\    .{ 1, 2 },
        \\    .{ 3 }.len,
        \\});
        \\
    , got);
    try std.testing.expectEqualStrings(got, try format(a, got));
}
