const std = @import("std");
const S = []const u8;

pub const Scanner = struct {
    source: S,
    pos: usize = 0,
    pub fn skip(s: *Scanner) void {
        while (s.pos < s.source.len) {
            if (std.ascii.isWhitespace(s.source[s.pos])) {
                s.pos += 1;
                continue;
            }
            if (std.mem.startsWith(u8, s.source[s.pos..], "//")) {
                s.pos = std.mem.findScalarPos(u8, s.source, s.pos, '\n') orelse s.source.len;
                continue;
            }
            break;
        }
    }
    pub fn next(s: *Scanner) S {
        s.skip();
        const start = s.pos;
        if (start == s.source.len) return "";
        const first = s.source[start];
        s.pos += 1;
        if (std.ascii.isAlphanumeric(first) or first == '_') {
            while (s.pos < s.source.len) : (s.pos += 1) {
                const ch = s.source[s.pos];
                if (!std.ascii.isAlphanumeric(ch) and ch != '_' and !(std.ascii.isDigit(first) and ch == '.' and s.pos + 1 < s.source.len and std.ascii.isDigit(s.source[s.pos + 1]))) break;
            }
        } else if (first == '"') {
            if (std.mem.findScalarPos(u8, s.source, s.pos, '"')) |end| s.pos = end + 1;
        }
        if ((first == '.' or first == '+') and s.pos < s.source.len and s.source[s.pos] == first) s.pos += 1;
        if ((first == '=' or first == '!' or first == '<' or first == '>') and s.pos < s.source.len and s.source[s.pos] == '=') s.pos += 1;
        return s.source[start..s.pos];
    }
};
