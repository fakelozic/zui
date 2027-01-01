//! docsnip: keeps the code blocks in the docs copied from files the build compiles.
//!
//! In Markdown, a marker line names a region; the fenced block right below it is that region's
//! copy:
//!
//!     <!-- snippet: examples/counter.zig#main -->
//!     ```zig
//!     (refreshed from the region)
//!     ```
//!
//! In the source file (any language that has `//` comments), the region is the lines between
//! `// snippet: main` and its `// end-snippet`, with their common indentation removed. Regions
//! may nest; the marker lines of a region inside another are left out of the outer copy.
//! A marker inside some other code block is only shown, not processed.
//!
//! Usage: `docsnip [--check] <root> <folder-or-file.md>...`. Snippet paths are relative to
//! `<root>`. Without `--check` it rewrites stale blocks; with it, it lists them and exits with 1.
//! `zig build docsnip` and `zig build docsnip-check` run it on `docs/` and `README.md`.

const std = @import("std");

/// Something wrong with a marker or a region. Each is reported with its Markdown line.
pub const Problem = struct {
    /// What went wrong.
    kind: Kind,
    /// 1-based line in the Markdown file.
    line: usize,
    /// The marker's `path#name`. Points into the Markdown.
    target: []const u8,

    /// The kinds of problem.
    pub const Kind = enum {
        /// The marker isn't `<!-- snippet: path#name -->`.
        bad_marker,
        /// No ``` fence on the line after the marker.
        no_fence,
        /// The fence is never closed.
        open_fence,
        /// The source file can't be read.
        no_file,
        /// The file has no such region, or it never ends.
        no_region,
        /// The block differs from the region (only reported by `--check`).
        stale,
    };

    /// `line: words`, without the path.
    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}: ", .{p.line});
        switch (p.kind) {
            .bad_marker => try w.print("marker '{s}' isn't <!-- snippet: path#name -->", .{p.target}),
            .no_fence => try w.print("snippet {s} has no ``` block on the next line", .{p.target}),
            .open_fence => try w.print("snippet {s}: the ``` block is never closed", .{p.target}),
            .no_file => try w.print("snippet {s}: can't read the file", .{p.target}),
            .no_region => try w.print("snippet {s}: no region '// snippet: name' ... '// end-snippet'", .{p.target}),
            .stale => try w.print("snippet {s} is stale: run `zig build docsnip`", .{p.target}),
        }
    }
};

const marker_open = "<!-- snippet:";
const marker_close = "-->";
const region_open = "// snippet:";
const region_close = "// end-snippet";

/// The region `name` of `source`, dedented, one line per entry with no newlines; null if absent
/// or never closed. The lines point into `source`, but the slice of them is allocated.
pub fn region(gpa: std.mem.Allocator, source: []const u8, name: []const u8) error{OutOfMemory}!?[][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);
    var inside = false;
    // Regions opened inside this one and not yet closed.
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, region_open)) {
            const this = std.mem.trim(u8, trimmed[region_open.len..], " \t");
            if (!inside) {
                if (std.mem.eql(u8, this, name)) inside = true;
            } else depth += 1;
            continue;
        }
        if (std.mem.eql(u8, trimmed, region_close)) {
            if (!inside) continue;
            if (depth == 0) return try dedent(gpa, &lines);
            depth -= 1;
            continue;
        }
        if (inside) try lines.append(gpa, line);
    }
    lines.deinit(gpa);
    return null;
}

fn dedent(gpa: std.mem.Allocator, lines: *std.ArrayList([]const u8)) error{OutOfMemory}![][]const u8 {
    var common: usize = std.math.maxInt(usize);
    for (lines.items) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const indent = line.len - std.mem.trimStart(u8, line, " \t").len;
        common = @min(common, indent);
    }
    for (lines.items) |*line| {
        line.* = if (std.mem.trim(u8, line.*, " \t").len == 0) "" else line.*[@min(common, line.len)..];
    }
    return lines.toOwnedSlice(gpa);
}

/// Reads a snippet's source file; null if it can't.
pub const Reader = struct {
    /// Opaque state for `readFn`.
    context: *anyopaque,
    /// Returns the file's bytes, owned by the caller (freed with the same allocator), or null.
    readFn: *const fn (context: *anyopaque, gpa: std.mem.Allocator, path: []const u8) ?[]u8,
};

/// `markdown` with every snippet block refreshed, and the problems found. When nothing changed,
/// `text` equals `markdown` byte for byte. The caller frees `text` and `problems`.
pub const Result = struct {
    /// The refreshed Markdown.
    text: []u8,
    /// Problems in source order. A block whose region can't be found is left as it was.
    problems: []Problem,
    /// How many blocks changed.
    changed: usize,

    /// Frees both slices.
    pub fn deinit(r: Result, gpa: std.mem.Allocator) void {
        gpa.free(r.text);
        gpa.free(r.problems);
    }
};

/// Refreshes the snippet blocks of one Markdown file.
pub fn refresh(gpa: std.mem.Allocator, markdown: []const u8, reader: Reader) error{OutOfMemory}!Result {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var problems: std.ArrayList(Problem) = .empty;
    errdefer problems.deinit(gpa);
    var changed: usize = 0;

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, markdown, '\n');
    while (it.next()) |line| try lines.append(gpa, line);

    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        try appendLine(gpa, &out, line, i + 1 == lines.items.len);
        const trimmed = std.mem.trim(u8, std.mem.trimEnd(u8, line, "\r"), " \t");
        // A code block of its own: copied as it is, markers shown inside it included.
        const own_ticks = fenceTicks(trimmed);
        if (own_ticks >= 3) {
            var end = i + 1;
            while (end < lines.items.len) : (end += 1) {
                const t = std.mem.trim(u8, std.mem.trimEnd(u8, lines.items[end], "\r"), " ");
                if (countTicks(t) >= own_ticks and t.len == countTicks(t)) break;
            }
            // A block that is never closed hides every marker after it: say so.
            if (end >= lines.items.len) try problems.append(gpa, .{ .kind = .open_fence, .line = i + 1, .target = trimmed });
            const stop = @min(end, lines.items.len - 1);
            for (lines.items[i + 1 .. stop + 1], i + 1..) |l, k| try appendLine(gpa, &out, l, k + 1 == lines.items.len);
            i = stop;
            continue;
        }
        if (!std.mem.startsWith(u8, trimmed, marker_open)) continue;
        const number = i + 1;
        if (!std.mem.endsWith(u8, trimmed, marker_close)) {
            try problems.append(gpa, .{ .kind = .bad_marker, .line = number, .target = trimmed });
            continue;
        }
        const target = std.mem.trim(u8, trimmed[marker_open.len .. trimmed.len - marker_close.len], " \t");
        const path, const name = std.mem.cutScalar(u8, target, '#') orelse {
            try problems.append(gpa, .{ .kind = .bad_marker, .line = number, .target = trimmed });
            continue;
        };
        if (path.len == 0 or name.len == 0) {
            try problems.append(gpa, .{ .kind = .bad_marker, .line = number, .target = trimmed });
            continue;
        }
        // The fence: the very next line.
        if (i + 1 >= lines.items.len) {
            try problems.append(gpa, .{ .kind = .no_fence, .line = number, .target = target });
            continue;
        }
        const fence_line = std.mem.trimEnd(u8, lines.items[i + 1], "\r");
        const fence_trimmed = std.mem.trimStart(u8, fence_line, " ");
        const ticks = fenceTicks(fence_trimmed);
        if (ticks < 3) {
            try problems.append(gpa, .{ .kind = .no_fence, .line = number, .target = target });
            continue;
        }
        // Find the closing fence.
        var close = i + 2;
        while (close < lines.items.len) : (close += 1) {
            const t = std.mem.trim(u8, std.mem.trimEnd(u8, lines.items[close], "\r"), " ");
            if (countTicks(t) >= ticks and t.len == countTicks(t)) break;
        }
        if (close >= lines.items.len) {
            try problems.append(gpa, .{ .kind = .open_fence, .line = number, .target = target });
            // The rest of the file is inside the open block: copy it as it is, and stop.
            for (lines.items[i + 1 ..], i + 1..) |l, k| try appendLine(gpa, &out, l, k + 1 == lines.items.len);
            break;
        }
        const source = reader.readFn(reader.context, gpa, path) orelse {
            try problems.append(gpa, .{ .kind = .no_file, .line = number, .target = target });
            continue;
        };
        defer gpa.free(source);
        const body = try region(gpa, source, name) orelse {
            try problems.append(gpa, .{ .kind = .no_region, .line = number, .target = target });
            continue;
        };
        defer gpa.free(body);

        // The block's lines are indented like its fence (a block inside a list item).
        const indent = fence_line[0 .. fence_line.len - fence_trimmed.len];
        var same = close - (i + 2) == body.len;
        if (same) for (body, lines.items[i + 2 .. close]) |want, have| {
            const have_clean = std.mem.trimEnd(u8, have, "\r");
            const expect_len = if (want.len == 0) 0 else indent.len + want.len;
            if (have_clean.len != expect_len or (want.len > 0 and (!std.mem.startsWith(u8, have_clean, indent) or !std.mem.eql(u8, have_clean[indent.len..], want)))) {
                same = false;
                break;
            }
        };
        // The fence line, unchanged.
        try appendLine(gpa, &out, lines.items[i + 1], false);
        if (same) {
            for (lines.items[i + 2 .. close]) |l| try appendLine(gpa, &out, l, false);
        } else {
            changed += 1;
            for (body) |l| {
                if (l.len > 0) try out.appendSlice(gpa, indent);
                try appendLine(gpa, &out, l, false);
            }
        }
        // The closing fence, copied here: left to the loop, it would look like an opening fence and
        // swallow the next snippet's marker (zui review, 2026-12-09).
        try appendLine(gpa, &out, lines.items[close], close + 1 == lines.items.len);
        i = close;
    }
    return .{ .text = try out.toOwnedSlice(gpa), .problems = try problems.toOwnedSlice(gpa), .changed = changed };
}

fn appendLine(gpa: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8, last: bool) error{OutOfMemory}!void {
    try out.appendSlice(gpa, line);
    if (!last) try out.append(gpa, '\n');
}

/// The backticks opening a fenced code block, or 0 if `text` isn't one. As in CommonMark, a backtick
/// fence's info string can't contain a backtick, so a line like "```x```" is inline code, not a fence.
fn fenceTicks(text: []const u8) usize {
    const n = countTicks(text);
    if (n < 3 or std.mem.findScalar(u8, text[n..], '`') != null) return 0;
    return n;
}

fn countTicks(text: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and text[n] == '`') n += 1;
    return n;
}

const FileReader = struct {
    io: std.Io,
    root: std.Io.Dir,

    fn read(context: *anyopaque, gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
        const self: *FileReader = @ptrCast(@alignCast(context));
        // Only paths inside the root.
        if (std.Io.Dir.path.isAbsolute(path)) return null;
        // A `..` component leaves the root; `a..b.zig` is an ordinary name.
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
        return self.root.readFileAlloc(self.io, path, gpa, .limited(4 << 20)) catch null;
    }
};

/// Refreshes (or with `--check`, checks) the Markdown files named on the command line.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var err_buf: [4096]u8 = undefined;
    var err_out: std.Io.File.Writer = .init(.stderr(), io, &err_buf);
    const w = &err_out.interface;
    defer w.flush() catch {};

    var check_only = false;
    var positional: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--check")) check_only = true else try positional.append(arena, arg);
    }
    if (positional.items.len < 2) {
        try w.writeAll("usage: docsnip [--check] <root> <folder-or-file.md>...\n");
        try w.flush();
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var root = try cwd.openDir(io, positional.items[0], .{});
    defer root.close(io);
    var reader_state: FileReader = .{ .io = io, .root = root };
    const reader: Reader = .{ .context = &reader_state, .readFn = FileReader.read };

    var files: std.ArrayList([]const u8) = .empty;
    for (positional.items[1..]) |arg| {
        var dir = root.openDir(io, arg, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try files.append(arena, arg);
                continue;
            },
            // A docs folder that isn't there yet has nothing to check.
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".md")) continue;
            try files.append(arena, try std.Io.Dir.path.join(arena, &.{ arg, entry.path }));
        }
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var failed = false;
    for (files.items) |path| {
        const markdown = root.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(markdown);
        const result = try refresh(gpa, markdown, reader);
        defer result.deinit(gpa);
        for (result.problems) |p| try w.print("{s}:{f}\n", .{ path, p });
        if (result.problems.len > 0) failed = true;
        if (result.changed == 0) continue;
        if (check_only) {
            failed = true;
            try w.print("{s}: {d} snippet block(s) stale: run `zig build docsnip`\n", .{ path, result.changed });
        } else {
            try root.writeFile(io, .{ .sub_path = path, .data = result.text });
            try w.print("{s}: {d} snippet block(s) refreshed\n", .{ path, result.changed });
        }
    }
    if (failed) {
        try w.flush();
        std.process.exit(1);
    }
}

const MapReader = struct {
    files: []const struct { []const u8, []const u8 },

    fn read(context: *anyopaque, gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
        const self: *MapReader = @ptrCast(@alignCast(context));
        for (self.files) |f| if (std.mem.eql(u8, f[0], path)) return gpa.dupe(u8, f[1]) catch null;
        return null;
    }
};

const example =
    \\const std = @import("std");
    \\
    \\// snippet: main
    \\pub fn main() void {
    \\    // snippet: inner
    \\    const x = 1;
    \\
    \\    _ = x;
    \\    // end-snippet
    \\}
    \\// end-snippet
    \\
;

fn refreshWith(markdown: []const u8) !Result {
    var map: MapReader = .{ .files = &.{.{ "examples/hello.zig", example }} };
    return refresh(std.testing.allocator, markdown, .{ .context = &map, .readFn = MapReader.read });
}

test "a region is dedented, and the markers of regions inside it are left out" {
    const gpa = std.testing.allocator;
    const main_lines = (try region(gpa, example, "main")).?;
    defer gpa.free(main_lines);
    const want_main = [_][]const u8{ "pub fn main() void {", "    const x = 1;", "", "    _ = x;", "}" };
    try std.testing.expectEqual(want_main.len, main_lines.len);
    for (want_main, main_lines) |a, b| try std.testing.expectEqualStrings(a, b);
    const inner = (try region(gpa, example, "inner")).?;
    defer gpa.free(inner);
    try std.testing.expectEqualStrings("const x = 1;", inner[0]);
    try std.testing.expect(try region(gpa, example, "missing") == null);
    try std.testing.expect(try region(gpa, "// snippet: open\nx\n", "open") == null);
}

test "a stale block is refreshed, and a fresh one is left byte for byte" {
    const stale =
        \\# Hello
        \\
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\const x = 2;
        \\```
        \\
        \\Text after.
        \\
    ;
    const fresh =
        \\# Hello
        \\
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\const x = 1;
        \\
        \\_ = x;
        \\```
        \\
        \\Text after.
        \\
    ;
    const r1 = try refreshWith(stale);
    defer r1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), r1.changed);
    try std.testing.expectEqual(@as(usize, 0), r1.problems.len);
    try std.testing.expectEqualStrings(fresh, r1.text);
    const r2 = try refreshWith(fresh);
    defer r2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), r2.changed);
    try std.testing.expectEqualStrings(fresh, r2.text);
}

test "a block inside a list item keeps its indentation" {
    const md =
        \\1. Write this:
        \\   <!-- snippet: examples/hello.zig#inner -->
        \\   ```zig
        \\   ```
    ;
    const want =
        \\1. Write this:
        \\   <!-- snippet: examples/hello.zig#inner -->
        \\   ```zig
        \\   const x = 1;
        \\
        \\   _ = x;
        \\   ```
    ;
    const r = try refreshWith(md);
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(want, r.text);
    const again = try refreshWith(r.text);
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), again.changed);
}

test "broken markers, missing files and regions, and open fences are reported" {
    const md =
        \\<!-- snippet: examples/hello.zig -->
        \\<!-- snippet: examples/hello.zig#inner
        \\<!-- snippet: examples/hello.zig#inner -->
        \\no fence here
        \\<!-- snippet: examples/missing.zig#main -->
        \\```zig
        \\```
        \\<!-- snippet: examples/hello.zig#nothing -->
        \\```zig
        \\```
        \\<!-- snippet: examples/hello.zig#main -->
        \\```zig
        \\never closed
    ;
    const r = try refreshWith(md);
    defer r.deinit(std.testing.allocator);
    const kinds = [_]Problem.Kind{ .bad_marker, .bad_marker, .no_fence, .no_file, .no_region, .open_fence };
    try std.testing.expectEqual(kinds.len, r.problems.len);
    for (kinds, r.problems) |k, p| try std.testing.expectEqual(k, p.kind);
    try std.testing.expectEqual(@as(usize, 11), r.problems[5].line);
    // Nothing is changed when every block has a problem.
    try std.testing.expectEqualStrings(md, r.text);
}

test "a marker shown inside another code block is left alone" {
    const md =
        \\Write this above the block:
        \\
        \\````markdown
        \\<!-- snippet: examples/hello.zig#nothing -->
        \\```zig
        \\```
        \\````
        \\
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\```
        \\
    ;
    const r = try refreshWith(md);
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), r.problems.len);
    try std.testing.expectEqual(@as(usize, 1), r.changed);
    try std.testing.expect(std.mem.startsWith(u8, r.text, md[0 .. std.mem.find(u8, md, "````\n\n").? + 6]));
    try std.testing.expect(std.mem.endsWith(u8, r.text, "```zig\nconst x = 1;\n\n_ = x;\n```\n"));
}

test "every block of several in one file is checked and refreshed" {
    // A stale second and third block (the review found the second of every pair skipped).
    const md =
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\const x = 1;
        \\
        \\_ = x;
        \\```
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\stale
        \\```
        \\
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\```
        \\<!-- snippet: examples/missing.zig#main -->
        \\```zig
        \\```
        \\
    ;
    const r = try refreshWith(md);
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), r.changed);
    try std.testing.expectEqual(@as(usize, 1), r.problems.len);
    try std.testing.expectEqual(Problem.Kind.no_file, r.problems[0].kind);
    try std.testing.expectEqual(@as(usize, 15), r.problems[0].line);
    const again = try refreshWith(r.text);
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), again.changed);
}

test "an inline ```code``` line is not a fence, and an unclosed block is reported" {
    const md =
        \\```zig fmt``` runs first.
        \\<!-- snippet: examples/hello.zig#inner -->
        \\```zig
        \\```
        \\
        \\```text
        \\never closed
        \\<!-- snippet: examples/hello.zig#inner -->
    ;
    const r = try refreshWith(md);
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), r.changed);
    try std.testing.expectEqual(@as(usize, 1), r.problems.len);
    try std.testing.expectEqual(Problem.Kind.open_fence, r.problems[0].kind);
    try std.testing.expectEqual(@as(usize, 6), r.problems[0].line);
}

test "only paths inside the root are read" {
    var fr: FileReader = .{ .io = std.testing.io, .root = std.Io.Dir.cwd() };
    try std.testing.expect(FileReader.read(&fr, std.testing.allocator, "../outside.zig") == null);
    try std.testing.expect(FileReader.read(&fr, std.testing.allocator, "/etc/passwd") == null);
}
