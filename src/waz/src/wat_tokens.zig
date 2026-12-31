//! Flat, source-backed WAT. Each list stores the index immediately after
//! its closing paren, so declarations and instruction subtrees skip in O(1).
const std = @import("std");
const S = []const u8;
const A = std.mem.Allocator;
const Node = struct { start: u32, len: u32, end: u32, list: bool };
pub const Cursor = struct {
    source: S = "",
    nodes: []const Node = &.{},
    i: usize = 0,
    end: usize = 0,
    pub fn more(c: Cursor) bool {
        return c.i < c.end;
    }
    pub fn list(c: Cursor) bool {
        return c.more() and c.nodes[c.i].list;
    }
    pub fn text(c: Cursor) S {
        if (!c.more()) return "";
        const n = c.nodes[c.i];
        return c.source[n.start..][0..n.len];
    }
    pub fn is(c: Cursor, x: S) bool {
        return std.mem.eql(u8, c.text(), x);
    }
    pub fn take(c: *Cursor) !Cursor {
        if (!c.more()) return error.ExpectedToken;
        const old = c.*;
        c.i = c.nodes[c.i].end;
        return old;
    }
    pub fn children(c: Cursor) !Cursor {
        if (!c.list()) return error.ExpectedList;
        var r = c;
        r.end = c.nodes[c.i].end;
        r.i += 1;
        return r;
    }
    pub fn word(c: *Cursor) !S {
        if (c.list()) return error.ExpectedAtom;
        return (try c.take()).text();
    }
    pub fn index(c: *Cursor) !S {
        if (c.text().len > 0 and std.ascii.isDigit(c.text()[0])) return c.word();
        return c.name();
    }
    pub fn name(c: *Cursor) !S {
        if (c.text().len > 0 and c.text()[0] == '$') return c.word();
        return "";
    }
    pub fn string(c: *Cursor, a: A) !S {
        const s = try c.word();
        if (s.len < 2 or s[0] != '"') return error.ExpectedString;
        const raw = s[1 .. s.len - 1];
        if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
        const b = try a.alloc(u8, raw.len);
        var i: usize = 0;
        var n: usize = 0;
        while (i < raw.len) : (n += 1) {
            const ch = raw[i];
            i += 1;
            if (ch != '\\') {
                b[n] = ch;
                continue;
            }
            if (i >= raw.len) return error.BadEscape;
            const esc = raw[i];
            i += 1;
            b[n] = switch (esc) {
                '\\', '\'', '"' => esc,
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => blk: {
                    if (i >= raw.len) return error.BadEscape;
                    const hi = try std.fmt.charToDigit(esc, 16);
                    const lo = try std.fmt.charToDigit(raw[i], 16);
                    i += 1;
                    break :blk (hi << 4) | lo;
                },
            };
        }
        return b[0..n];
    }
    pub fn done(c: Cursor) !void {
        if (c.more()) return error.ExtraTokens;
    }
};
pub fn parse(a: A, s: S) !Cursor {
    if (s.len > std.math.maxInt(u32)) return error.SourceTooLarge;
    var nodes = try std.ArrayList(Node).initCapacity(a, s.len / 7);
    var stack: [512]usize = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    var head = false;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == ';' and i + 1 < s.len and s[i + 1] == ';') {
            i = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
            continue;
        }
        if (ch == '(' and i + 1 < s.len and s[i + 1] == ';') {
            var nesting: usize = 1;
            i += 2;
            while (nesting > 0) {
                if (i + 1 >= s.len) return error.UnclosedComment;
                if (s[i] == '(' and s[i + 1] == ';') {
                    nesting += 1;
                    i += 2;
                } else if (s[i] == ';' and s[i + 1] == ')') {
                    nesting -= 1;
                    i += 2;
                } else i += 1;
            }
            continue;
        }
        if (ch == '(') {
            if (head or depth == stack.len) return error.BadNesting;
            stack[depth] = nodes.items.len;
            depth += 1;
            head = true;
            i += 1;
            continue;
        }
        if (ch == ')') {
            if (head or depth == 0) return error.BadNesting;
            depth -= 1;
            nodes.items[stack[depth]].end = @intCast(nodes.items.len);
            i += 1;
            continue;
        }
        const start = i;
        if (ch == '"') {
            i += 1;
            while (i < s.len and s[i] != '"') : (i += 1) {
                if (s[i] == '\\') i += 1;
            }
            if (i >= s.len) return error.UnclosedString;
            i += 1;
        } else {
            while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != '(' and s[i] != ')' and s[i] != '"' and s[i] != ';') i += 1;
            if (i == start) return error.BadToken;
        }
        try nodes.append(a, .{ .start = @intCast(start), .len = @intCast(i - start), .end = @intCast(nodes.items.len + 1), .list = head });
        head = false;
    }
    if (depth != 0) return error.BadNesting;
    return .{ .source = s, .nodes = nodes.items, .end = nodes.items.len };
}
