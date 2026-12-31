const std = @import("std");
const probes = @import("instrument.zig");
const A = std.mem.Allocator;
const S = []const u8;
const Buf = std.ArrayList(u8);
const Dir = std.Io.Dir;
fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

fn merge(words: []u32, bytes: S, loops: bool) !void {
    if (bytes.len != words.len * 4) return error.InvalidCounters;
    for (words, 0..) |*word, i| {
        const n = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        word.* = if (loops) @max(word.*, n) else word.* | n;
    }
}
pub fn run(a: A, io: std.Io, loops: bool, map: S, hits: S, output: S, strict: bool) !void {
    const raw = try Dir.cwd().readFileAlloc(io, map, a, .limited(128 * 1024 * 1024));
    const Sites = struct { sites: []const S, production: usize };
    const meta = if (loops) try std.json.parseFromSliceLeaky(Sites, a, raw, .{}) else null;
    const cov = if (!loops) try std.json.parseFromSliceLeaky(probes.Coverage, a, raw, .{}) else null;
    const words = try a.alloc(u32, if (meta) |m| m.sites.len else cov.?.words);
    @memset(words, 0);
    var dir = try Dir.cwd().openDir(io, hits, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, a, .limited(words.len * 4 + 1));
        defer a.free(bytes);
        try merge(words, bytes, loops);
    }
    const out = if (loops) output else try std.fs.path.join(a, &.{ output, "wat-coverage" });
    try Dir.cwd().createDirPath(io, out);
    var dest = try Dir.cwd().openDir(io, out, .{});
    defer dest.close(io);
    var score: Metric = .{};
    if (meta) |m| {
        if (m.production > words.len) return error.InvalidMetadata;
        const rows = try a.alloc(struct { site: S, peak: u32 }, m.production);
        for (rows, 0..) |*r, i| {
            r.* = .{ .site = m.sites[i], .peak = words[i] };
            score.add(r.peak != 0);
            if (r.peak == 0) std.debug.print("Missed {s}\n", .{r.site});
        }
        try dest.writeFile(io, .{ .sub_path = "loop-report.json", .data = try std.json.Stringify.valueAlloc(a, rows, .{}) });
        score.log("loops");
    } else score = try coverage(a, io, dest, cov.?.files, words);
    if (score.covered == 0) return error.NoHits;
    if (strict and score.covered != score.total) return error.IncompleteCoverage;
}
const Metric = struct {
    covered: usize = 0,
    total: usize = 0,
    fn add(m: *Metric, b: bool) void {
        m.covered += @intFromBool(b);
        m.total += 1;
    }
    fn pct(m: Metric) f64 {
        return 100 * @as(f64, @floatFromInt(m.covered)) / @as(f64, @floatFromInt(@max(1, m.total)));
    }
    fn log(m: Metric, name: S) void {
        std.debug.print("{s} {d}/{d} ({d:.2}%)\n", .{ name, m.covered, m.total, m.pct() });
    }
};
const metrics = .{ "functions", "branches", "lines", "instructions" };
const Stats = struct {
    functions: Metric = .{},
    branches: Metric = .{},
    lines: Metric = .{},
    instructions: Metric = .{},
    fn row(s: Stats, a: A, b: *Buf) !void {
        inline for (metrics) |f| {
            const m = @field(s, f);
            try b.print(a, "<td>{d:.2}% ({d}/{d})</td>", .{ m.pct(), m.covered, m.total });
        }
        try b.appendSlice(a, "</tr>");
    }
};
const Result = struct { path: S, functions: Metric, branches: Metric, lines: Metric, instructions: Metric };
fn hit(words: []const u32, id: u32) !bool {
    if (id / 32 >= words.len) return error.InvalidMetadata;
    return words[id / 32] & (@as(u32, 1) << @truncate(id)) != 0;
}
fn escape(a: A, b: *Buf, text: S) !void {
    for (text) |c| switch (c) {
        '&' => try b.appendSlice(a, "&amp;"),
        '<' => try b.appendSlice(a, "&lt;"),
        '>' => try b.appendSlice(a, "&gt;"),
        else => try b.append(a, c),
    };
}
const Line = struct { executed: ?bool = null, notes: Buf = .empty };
fn describe(a: A, file: probes.CoverageFile, words: []const u32, l: *Buf, src: *Buf) !Stats {
    var s: Stats = .{};
    const lines = try a.alloc(Line, 2 + std.mem.countScalar(u8, file.text, '\n'));
    @memset(lines, .{});
    try l.print(a, "TN:wat\nSF:{s}\n", .{file.path});
    for (file.functions) |f| {
        const ok = try hit(words, f.id);
        if (f.line >= lines.len) return error.InvalidMetadata;
        s.functions.add(ok);
        try l.print(a, "FN:{d},{s}\nFNDA:{d},{s}\n", .{ f.line, f.name, @intFromBool(ok), f.name });
        if (!ok) try lines[f.line].notes.appendSlice(a, " uncovered function");
    }
    for (file.branches, 0..) |b, i| {
        if (b.line >= lines.len) return error.InvalidMetadata;
        var reached = false;
        for (b.ids) |id| reached = reached or try hit(words, id);
        for (b.ids, 0..) |id, j| {
            const ok = try hit(words, id);
            s.branches.add(ok);
            const flag: S = if (!reached) "-" else if (ok) "1" else "0";
            try l.print(a, "BRDA:{d},{d},{d},{s}\n", .{ b.line, i, j, flag });
            if (!ok) {
                const label: S = if (eq(b.op, "br_table")) try std.fmt.allocPrint(a, "{d}", .{j}) else if (j == 0) "true" else "false";
                try lines[b.line].notes.print(a, " {s} {s} missed", .{ b.op, label });
            }
        }
    }
    for (file.instructions) |ins| {
        if (ins.line >= lines.len) return error.InvalidMetadata;
        const ok = try hit(words, ins.id);
        s.instructions.add(ok);
        const line = &lines[ins.line];
        line.executed = (line.executed orelse false) or ok;
    }
    var iter = std.mem.splitScalar(u8, file.text, '\n');
    for (lines[1..], 1..) |line, n| {
        if (line.executed) |ok| {
            s.lines.add(ok);
            try l.print(a, "DA:{d},{d}\n", .{ n, @intFromBool(ok) });
        }
        const status: S = if (line.executed == false) "miss" else if (line.notes.items.len > 0) "partial" else if (line.executed == true) "hit" else "";
        try src.print(a, "<span class=\"{s}\">{d:5}  ", .{ status, n });
        try escape(a, src, iter.next().?);
        try src.appendSlice(a, "<b>");
        try escape(a, src, line.notes.items);
        try src.appendSlice(a, "</b></span>\n");
    }
    try l.print(a, "FNF:{d}\nFNH:{d}\nBRF:{d}\nBRH:{d}\nLF:{d}\nLH:{d}\nend_of_record\n", .{ s.functions.total, s.functions.covered, s.branches.total, s.branches.covered, s.lines.total, s.lines.covered });
    return s;
}
fn coverage(a: A, io: std.Io, dest: Dir, files: []const probes.CoverageFile, words: []const u32) !Metric {
    var l: Buf = .empty;
    var src: Buf = .empty;
    var html: Buf = .empty;
    var total: Stats = .{};
    const results = try a.alloc(Result, files.len);
    for (files, results, 0..) |file, *r, i| {
        try src.print(a, "<h2 id=f{d}>", .{i});
        try escape(a, &src, file.path);
        try src.appendSlice(a, " <a href=\"#top\">Top</a></h2><pre>");
        const s = try describe(a, file, words, &l, &src);
        try src.appendSlice(a, "</pre>");
        r.* = .{ .path = file.path, .functions = s.functions, .branches = s.branches, .lines = s.lines, .instructions = s.instructions };
        inline for (metrics) |f| {
            @field(total, f).covered += @field(s, f).covered;
            @field(total, f).total += @field(s, f).total;
        }
    }
    try html.appendSlice(a,
        \\<!doctype html><meta charset=utf-8><title>WAT coverage</title>
        \\<style>body{font:15px system-ui;margin:2em}td,th{padding:.4em;text-align:left}pre{overflow:auto}span{display:inline-block;min-width:100%}.hit{background:#e2f6eb}.miss{background:#ffd9db}.partial{background:#ffedb1}b{color:#912d19}</style>
        \\<h1 id=top>WAT coverage</h1><p>Green means executed, red means missed and yellow marks missing outcomes. Lines count if any instruction ran. Instructions count source opcodes in reached blocks before optimization.</p>
        \\<table><tr><th>File</th><th>Functions</th><th>Branches</th><th>Lines</th><th>Instructions</th></tr><tr><th>All files</th>
    );
    try total.row(a, &html);
    for (results, 0..) |r, i| {
        try html.print(a, "<tr><td><a href=\"#f{d}\">", .{i});
        try escape(a, &html, r.path);
        try html.appendSlice(a, "</a></td>");
        try (Stats{ .functions = r.functions, .branches = r.branches, .lines = r.lines, .instructions = r.instructions }).row(a, &html);
    }
    try html.appendSlice(a, "</table>");
    try html.appendSlice(a, src.items);
    try dest.writeFile(io, .{ .sub_path = "index.html", .data = html.items });
    try dest.writeFile(io, .{ .sub_path = "lcov.info", .data = l.items });
    try dest.writeFile(io, .{ .sub_path = "summary.json", .data = try std.json.Stringify.valueAlloc(a, .{ .total = total, .files = results }, .{ .whitespace = .indent_2 }) });
    inline for (metrics) |f| @field(total, f).log(f);
    return total.branches;
}
test "loop peaks take max, coverage combines bits and rejects truncated counters" {
    var words = [_]u32{2};
    try merge(&words, &.{ 1, 0, 0, 0 }, true);
    try std.testing.expectEqual(2, words[0]);
    try merge(&words, &.{ 1, 0, 0, 0 }, false);
    try std.testing.expectEqual(3, words[0]);
    try std.testing.expectError(error.InvalidCounters, merge(&words, &.{1}, false));
}
