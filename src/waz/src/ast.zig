//! Immutable syntax shared by the evaluator, compiler, dependency walker and formatter.
//! Storage belongs to the compilation arena. Node zero denotes an omitted child.
const std = @import("std");
const Scanner = @import("scanner.zig").Scanner;
const A = std.mem.Allocator;
const S = []const u8;
const Id = u32;
const Ids = std.ArrayList(Id);
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}
pub const Tag = enum {
    root,
    block,
    function,
    params,
    param,
    pointer,
    slice_type,
    deref,
    sequence_type,
    named_import,
    alias,
    compile,
    binding,
    assign,
    ret,
    branch,
    repeat,
    each,
    jump,
    number,
    string,
    name,
    builtin,
    modifier,
    member,
    call,
    list,
    index,
    slice,
    group,
    unary,
    binary,
    wat,
};
// Child spans in extra are ordered by syntax. Functions store params, result,
// body. Bindings store annotation, initializer. Calls start with the callee.
pub const CallPolicy = enum { auto, always_inline, never_inline };
const Node = struct { tag: Tag, test_name: ?S = null, height: u8 = 0, policy: CallPolicy = .auto, token: Id, first: Id, end: Id, offset: Id, len: Id };
pub const Token = struct {
    start: Id,
    end: Id,
    kind: enum { word, number, string, symbol, payload, eof },
    role: enum { normal, list_open, list_close, list_dot, unary, wat_open, type_open, type_close } = .normal,
};
pub const Location = struct {
    path: S = "",
    source: S = "",
    pos: usize = 0,
    pub fn report(l: Location, err: anyerror) void {
        const before = l.source[0..l.pos];
        const line = 1 + std.mem.countScalar(u8, before, '\n');
        const col = if (std.mem.findScalarLast(u8, before, '\n')) |i| before.len - i else before.len + 1;
        std.debug.print("{s}:{d}:{d}: {s}\n", .{ l.path, line, col, @errorName(err) });
    }
};
const Tree = struct {
    source: S,
    path: S,
    location: ?*Location,
    tokens: std.ArrayList(Token) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    extra: Ids = .empty,
    fn token(t: *const Tree, i: Id) S {
        const k = t.tokens.items[i];
        return t.source[k.start..k.end];
    }
    fn mark(t: *const Tree, i: Id) void {
        if (t.location) |l| l.* = .{ .path = t.path, .source = t.source, .pos = t.tokens.items[i].start };
    }
};
pub const Ref = struct {
    tree: *const Tree,
    id: Id,
    pub fn get(r: Ref, id: Id) Ref {
        return .{ .tree = r.tree, .id = id };
    }
    pub fn node(r: Ref) Node {
        return r.tree.nodes.items[r.id];
    }
    pub fn tag(r: Ref) Tag {
        return r.node().tag;
    }
    pub fn text(r: Ref) S {
        return r.node().test_name orelse r.tree.token(r.node().token);
    }
    pub fn first(r: Ref) S {
        return r.tree.token(r.node().first);
    }
    pub fn children(r: Ref) []const Id {
        const n = r.node();
        return r.tree.extra.items[n.offset..][0..n.len];
    }
    pub fn at(r: Ref, i: usize) Ref {
        return r.get(r.children()[i]);
    }
    pub fn count(r: Ref) usize {
        return r.node().len;
    }
    pub fn mark(r: Ref) void {
        r.tree.mark(r.node().token);
    }
    pub fn tokens(r: Ref) []const Token {
        return r.tree.tokens.items;
    }
    pub fn spelling(r: Ref, i: usize) S {
        return r.tree.token(@intCast(i));
    }
    pub fn discardedImport(r: Ref) ?Ref {
        if (r.tag() != .assign or r.at(0).tag() != .name or !eq(r.at(0).text(), "_")) return null;
        const x = r.at(1);
        if (!x.callsBuiltin("import") or x.count() != 2 or x.at(1).tag() != .string) return null;
        return x.at(1);
    }
    pub fn importPath(r: Ref) ?S {
        if (r.tag() == .named_import) return r.text();
        if (r.tag() != .binding) return null;
        const x = r.at(1);
        if (x.tag() != .call or x.count() != 2 or x.at(0).tag() != .builtin or !eq(x.at(0).text(), "import") or x.at(1).tag() != .string) return null;
        return x.at(1).text();
    }
    pub fn callsBuiltin(r: Ref, name: S) bool {
        return r.tag() == .call and r.at(0).tag() == .builtin and eq(r.at(0).text(), name);
    }
    pub fn exposed(r: Ref, dependency: bool) bool {
        return eq(r.first(), "export") or (dependency and eq(r.first(), "pub"));
    }
};
pub fn parse(a: A, source: S, path: S, loc: ?*Location) !Ref {
    if (loc) |l| l.* = .{ .path = path, .source = source };
    if (source.len >= std.math.maxInt(Id)) return error.SourceTooLarge;
    const tree = try a.create(Tree);
    tree.* = .{ .source = source, .path = path, .location = loc };
    var scan = Scanner{ .source = source };
    while (true) {
        scan.skip();
        const start = scan.pos;
        if (loc) |l| l.pos = start;
        const word = scan.next();
        const i: Id = @intCast(tree.tokens.items.len);
        const prev = if (i > 0) tree.token(i - 1) else "";
        if (eq(word, "\"")) return error.UnterminatedString;
        try tree.tokens.append(a, .{ .start = @intCast(start), .end = @intCast(scan.pos), .kind = if (word.len == 0) .eof else if (word[0] == '"') .string else if (std.ascii.isDigit(word[0])) .number else if (std.ascii.isAlphabetic(word[0]) or word[0] == '_') .word else .symbol });
        if (word.len == 0) break;
        if (eq(prev, "wat") and eq(word, "{")) {
            tree.tokens.items[i].role = .wat_open;
            const end = std.mem.findScalarPos(u8, source, scan.pos, '}') orelse return error.UnterminatedWat;
            try tree.tokens.append(a, .{ .start = @intCast(scan.pos), .end = @intCast(end), .kind = .payload });
            scan.pos = end;
        }
    }
    try tree.nodes.append(a, .{ .tag = .root, .first = 0, .token = 0, .end = 0, .offset = 0, .len = 0 });
    var p = Parser{ .t = tree, .a = a };
    errdefer tree.mark(p.i);
    return .{ .tree = tree, .id = try p.body(true) };
}
const Parser = struct {
    a: A,
    t: *Tree,
    i: Id = 0,
    depth: usize = 0,
    fn enter(p: *Parser) !void {
        if (p.depth >= 128) return error.SyntaxDepth;
        p.depth += 1;
    }
    fn tok(p: *Parser) S {
        return p.t.token(p.i);
    }
    fn kind(p: *Parser) @FieldType(Token, "kind") {
        return p.t.tokens.items[p.i].kind;
    }
    fn is(p: *Parser, s: S) bool {
        return eq(p.tok(), s);
    }
    fn eat(p: *Parser, s: S) bool {
        if (!p.is(s)) return false;
        p.i += 1;
        return true;
    }
    fn need(p: *Parser, s: S) !void {
        if (!p.eat(s)) return error.Syntax;
    }
    fn id(p: *Parser) !Id {
        if (p.kind() != .word) return error.ExpectedIdentifier;
        p.i += 1;
        return p.i - 1;
    }
    fn add(p: *Parser, tag: Tag, first: Id, token: Id, kids: []const Id) !Id {
        // Precedence parsing can build deep left spines even at shallow parser depth.
        var height: u8 = 1;
        for (kids) |child| height = @max(height, p.t.nodes.items[child].height + 1);
        if (height > 128) return error.SyntaxDepth;
        const n: Node = .{ .height = height, .tag = tag, .first = first, .token = token, .end = p.i, .offset = @intCast(p.t.extra.items.len), .len = @intCast(kids.len) };
        try p.t.extra.appendSlice(p.a, kids);
        try p.t.nodes.append(p.a, n);
        return @intCast(p.t.nodes.items.len - 1);
    }
    fn leaf(p: *Parser, tag: Tag) !Id {
        const i = p.i;
        p.i += 1;
        return p.add(tag, i, i, &.{});
    }
    fn name(p: *Parser) !Id {
        const i = try p.id();
        return p.add(.name, i, i, &.{});
    }
    fn qualified(p: *Parser) !Id {
        const i = p.i;
        const x = try p.name();
        if (!p.eat(".")) return x;
        return p.add(.member, i, try p.id(), &.{x});
    }
    fn ty(p: *Parser) anyerror!Id {
        try p.enter();
        defer p.depth -= 1;
        const i = p.i;
        const is_slice = p.is("[") and eq(p.t.token(i + 1), "]") and !eq(p.t.token(i + 2), "const");
        if (is_slice) {
            p.t.tokens.items[i].role = .type_open;
            p.t.tokens.items[i + 1].role = .type_close;
            p.i += 2;
        }
        if (is_slice or p.eat("*")) {
            if (!is_slice) p.t.tokens.items[i].role = .unary;
            var region: Id = 0;
            if (p.eat("addrspace")) {
                try p.need("(");
                region = try p.qualified();
                try p.need(")");
            }
            return p.add(if (is_slice) .slice_type else .pointer, i, i, &.{ region, try p.name() });
        }
        if (!p.eat("[")) return p.qualified();
        p.t.tokens.items[i].role = .type_open;
        const len = if (p.kind() == .number) try p.leaf(.number) else 0;
        try p.need("]");
        p.t.tokens.items[p.i - 1].role = .type_close;
        if (len == 0) try p.need("const");
        return p.add(.sequence_type, i, i, &.{ len, try p.ty() });
    }
    fn body(p: *Parser, root: bool) anyerror!Id {
        try p.enter();
        defer p.depth -= 1;
        const i = p.i;
        if (!root) try p.need("{");
        var kids: Ids = .empty;
        defer kids.deinit(p.a);
        while (p.kind() != .eof and !p.is("}")) {
            if (p.is("test") and (p.t.tokens.items[p.i + 1].kind == .string or eq(p.t.token(p.i + 1), "{"))) {
                if (!root) return error.TestOutsideModule;
                const start = p.i;
                p.i += 1;
                const test_title = if (p.kind() == .string) blk: {
                    const n = p.t.token(p.i);
                    p.i += 1;
                    break :blk n;
                } else try std.fmt.allocPrint(p.a, "@test{d}", .{start});
                const params = try p.add(.params, start, start, &.{});
                const test_id = try p.add(.function, start, start, &.{ params, 0, try p.body(false) });
                p.t.nodes.items[test_id].test_name = test_title;
                try kids.append(p.a, test_id);
            } else try kids.append(p.a, try p.statement());
            _ = p.eat(";");
        }
        if (!root) {
            if (!p.eat("}")) return error.UnclosedDelimiter;
        } else if (p.kind() != .eof) return error.UnmatchedDelimiter;
        return p.add(if (root) .root else .block, i, i, kids.items);
    }
    fn statement(p: *Parser) anyerror!Id {
        const i = p.i;
        if (p.eat("comptime")) return p.add(.compile, i, i, &.{try p.body(false)});
        const public = p.eat("pub");
        const exported = !public and p.eat("export");
        const policy: CallPolicy = if (p.eat("inline")) .always_inline else if (p.eat("noinline")) .never_inline else .auto;
        if (policy != .auto and !p.is("fn")) return error.ExpectedFunction;
        if (p.eat("fn")) {
            const key = try p.id();
            const start = p.i;
            try p.need("(");
            var args: Ids = .empty;
            defer args.deinit(p.a);
            while (!p.eat(")")) {
                const at = p.i;
                _ = p.eat("comptime");
                const arg = try p.id();
                try p.need(":");
                try args.append(p.a, try p.add(.param, at, arg, &.{try p.ty()}));
                if (!p.eat(",")) {
                    try p.need(")");
                    break;
                }
            }
            const params = try p.add(.params, start, start, args.items);
            const result = if (p.eat(":")) try p.ty() else 0;
            const id_node = try p.add(.function, i, key, &.{ params, result, try p.body(false) });
            p.t.nodes.items[id_node].policy = policy;
            return id_node;
        }
        if (p.eat("const") or (!public and !exported and p.eat("var"))) {
            const key = try p.id();
            const ann = if (p.eat(":")) try p.ty() else 0;
            try p.need("=");
            const val = try p.expr(0);
            return p.add(.binding, i, key, &.{ ann, val });
        }
        if (public or exported) return error.Syntax;
        if (p.eat("import")) {
            try p.need("{");
            var kids: Ids = .empty;
            defer kids.deinit(p.a);
            while (true) {
                const src = try p.name();
                const key = if (p.eat("as")) try p.id() else p.t.nodes.items[src].token;
                try kids.append(p.a, try p.add(.alias, p.t.nodes.items[src].first, key, &.{src}));
                if (!p.eat(",")) break;
            }
            try p.need("}");
            try p.need("from");
            if (p.kind() != .string) return error.ExpectedPath;
            p.i += 1;
            return p.add(.named_import, i, p.i - 1, kids.items);
        }
        if (p.eat("return")) {
            const val = if (p.is(";") or p.is("}")) 0 else try p.expr(0);
            return p.add(.ret, i, i, &.{val});
        }
        if (p.eat("break") or p.eat("continue")) return p.add(.jump, i, i, &.{});
        if (p.eat("if") or p.eat("while") or p.eat("for")) {
            try p.enter();
            defer p.depth -= 1;
            try p.need("(");
            const cond = try p.expr(0);
            try p.need(")");
            if (eq(p.t.token(i), "for")) {
                try p.need("|");
                const capture = try p.id();
                try p.need("|");
                return p.add(.each, i, capture, &.{ cond, try p.body(false) });
            }
            const yes = try p.body(false);
            if (eq(p.t.token(i), "while")) return p.add(.repeat, i, i, &.{ cond, yes });
            const no = if (p.eat("else")) if (p.is("if")) try p.statement() else try p.body(false) else 0;
            return p.add(.branch, i, i, &.{ cond, yes, no });
        }
        const x = try p.expr(0);
        if (p.eat("=")) return p.add(.assign, i, p.i - 1, &.{ x, try p.expr(0) });
        return x;
    }

    fn series(p: *Parser, i: Id, callee: Id) anyerror!Id {
        var kids: Ids = .empty;
        defer kids.deinit(p.a);
        const close = if (callee == 0) "}" else ")";
        const open = p.i - 1;
        if (callee != 0) try kids.append(p.a, callee);
        while (!p.eat(close)) {
            try kids.append(p.a, try p.expr(0));
            if (!p.eat(",")) {
                try p.need(close);
                break;
            }
        }
        if (callee == 0) p.t.tokens.items[p.i - 1].role = .list_close;
        return p.add(if (callee == 0) .list else .call, i, open, kids.items);
    }
    fn atom(p: *Parser) anyerror!Id {
        const i = p.i;
        if (p.is("[")) return p.ty();
        if (p.eat(".")) {
            if (p.kind() == .word) return p.add(.modifier, i, try p.id(), &.{});
            try p.need("{");
            p.t.tokens.items[i].role = .list_dot;
            p.t.tokens.items[i + 1].role = .list_open;
            return p.series(i, 0);
        }
        if (p.eat("(")) {
            const x = try p.expr(0);
            try p.need(")");
            return p.add(.group, i, i, &.{x});
        }
        if (p.eat("!") or p.eat("-")) {
            p.t.tokens.items[i].role = .unary;
            return p.add(.unary, i, i, &.{try p.expr(4)});
        }
        if (p.eat("@")) return p.add(.builtin, i, try p.id(), &.{});
        if (p.is("wat") and p.t.tokens.items[i + 1].role == .wat_open) {
            p.i += 3;
            try p.need("}");
            return p.add(.wat, i, i + 2, &.{});
        }
        return switch (p.kind()) {
            .number => p.leaf(.number),
            .string => p.leaf(.string),
            .word => p.name(),
            else => error.ExpectedExpression,
        };
    }
    fn expr(p: *Parser, min: u8) anyerror!Id {
        try p.enter();
        defer p.depth -= 1;
        const i = p.i;
        var x = try p.atom();
        while (true) {
            const at = p.i;
            if (p.eat(".")) {
                x = if (p.eat("*")) try p.add(.deref, i, at, &.{x}) else try p.add(.member, i, try p.id(), &.{x});
                continue;
            }
            if (p.eat("(")) {
                x = try p.series(i, x);
                continue;
            }
            if (p.eat("[")) {
                const key = if (p.is("..")) 0 else try p.expr(0);
                if (p.eat("..")) {
                    const end = if (p.is("]")) 0 else try p.expr(0);
                    try p.need("]");
                    x = try p.add(.slice, i, at, &.{ x, key, end });
                } else {
                    try p.need("]");
                    x = try p.add(.index, i, at, &.{ x, key });
                }
                continue;
            }
            const prec: u8 = if (p.is("*")) 3 else if (p.is("+") or p.is("-") or p.is("++")) 2 else if (p.is("==") or p.is("!=") or p.is("<") or p.is(">") or p.is("<=") or p.is(">=")) 1 else 0;
            if (prec <= min) break;
            p.i += 1;
            const rhs = try p.expr(prec);
            x = try p.add(.binary, i, at, &.{ x, rhs });
        }
        return x;
    }
};
test "flat indices preserve precedence and operator location" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var loc = Location{};
    const tree = try parse(arena.allocator(), "// note\nconst x = 1 + 2 * 3;", "m.waz", &loc);
    const sum = tree.at(0).at(1);
    try std.testing.expectEqualStrings("+", sum.text());
    try std.testing.expectEqualStrings("*", sum.at(1).text());
    sum.mark();
    try std.testing.expectEqual(@as(usize, 20), loc.pos);
}
test "long left-associated expressions have bounded traversal depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var source: std.ArrayList(u8) = .empty;
    for (0..150) |_| try source.appendSlice(arena.allocator(), "1+");
    try source.append(arena.allocator(), '1');
    try std.testing.expectError(error.SyntaxDepth, parse(arena.allocator(), source.items, "test.waz", null));
}
test "parse errors locate the unexpected token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var l = Location{};
    try std.testing.expectError(error.ExpectedExpression, parse(arena.allocator(), "const x = ;", "broken.waz", &l));
    try std.testing.expectEqualStrings("broken.waz", l.path);
    try std.testing.expectEqual(@as(usize, 10), l.pos);
}
