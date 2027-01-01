//! The code shown in docs/concepts/text.md that no example holds, compiled and run here
//! (`zig build docsnip` copies it).

const std = @import("std");
const os = @import("os");
const text = @import("root.zig");

// snippet: axes
/// Adds a font at its heaviest: a variable one at the end of its weight axis, a static one as is.
fn addHeaviest(fonts: *text.Fonts, bytes: []const u8) !text.FaceId {
    const axes = text.axes(bytes) catch |err| switch (err) {
        error.NotVariable => return fonts.add(bytes),
        else => |e| return e,
    };
    const weight = axes.find("wght") orelse return fonts.addVariable(bytes, &.{});
    return fonts.addVariable(bytes, &.{.wght(weight.max)});
}
// end-snippet

test "docs: a font at its heaviest, whichever kind it is" {
    var fonts: text.Fonts = .{};
    const variable = try addHeaviest(&fonts, @embedFile("inter_variable"));
    const static = try addHeaviest(&fonts, @embedFile("inter_bold"));
    try std.testing.expectEqual(@as(u16, 900), fonts.get(variable).font.weight);
    try std.testing.expectEqual(@as(u16, 700), fonts.get(static).font.weight);
}

// snippet: desktop
/// The desktop's text font at two weights, and its monospace font.
fn desktopFonts(fonts: *text.Fonts, environ: os.Environ) !text.desktop.Loaded {
    return text.desktop.load(fonts, environ, &.{
        .{ .kind = .sans }, // face 0, at the desktop's weight
        .{ .kind = .sans, .weight = 700 }, // face 1
        .{ .kind = .mono }, // face 2
    }, text.desktop.limit_ns);
}
// end-snippet

comptime {
    // Compiled, never run: it would ask this machine's fontconfig.
    _ = &desktopFonts;
}

// snippet: emoji
/// The app's fonts, with the desktop's emoji.
fn withEmoji(bytes: []const u8, environ: os.Environ) !text.Fonts {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(bytes);
    fonts.emoji = text.desktop.emoji(environ);
    return fonts;
}
// end-snippet

// snippet: others
/// The app's fonts, with the desktop's for letters they lack.
fn withOthers(bytes: []const u8, environ: os.Environ) !text.Fonts {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(bytes);
    fonts.others = text.desktop.others(environ);
    return fonts;
}
// end-snippet

comptime {
    // Compiled, never run: the letters of this machine's fonts would then be known to every other test.
    _ = &withOthers;
}

// snippet: direction
/// Where a line of a longer text goes: at the left edge, or at the right one in Hebrew and Arabic.
fn placeLine(fonts: *const text.Fonts, whole: []const u8, line: []const u8, width: f32) struct { text.Style, f32 } {
    const style: text.Style = .{ .size = 14, .direction = text.direction(whole) };
    const free = width - text.measure(fonts, style, line);
    return .{ style, if (style.direction == .rtl) free else 0 };
}
// end-snippet

test "docs: a line that starts in English still belongs to its Hebrew text" {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const hebrew, const from_right = placeLine(&fonts, "\u{5d0}\u{5d1} Google", "Google", 200);
    try std.testing.expectEqual(.rtl, hebrew.direction);
    try std.testing.expect(from_right > 100);
    const english, const from_left = placeLine(&fonts, "Google", "Google", 200);
    try std.testing.expect(english.direction != .rtl);
    try std.testing.expectEqual(@as(f32, 0), from_left);
}

test "docs: the desktop's emoji in one line" {
    const fonts = try withEmoji(@embedFile("inter_medium"), .empty);
    // No emoji, so no font is looked for.
    try std.testing.expect(text.measure(&fonts, .{ .size = 13 }, "Pizza at 8") > 0);
    try std.testing.expectEqual(null, fonts.emoji.?.data);
}

// snippet: find
/// The rows to show for what was typed, the best first. Gives back how many it put into `out`.
fn search(typed: []const u8, rows: []const Row, out: []usize) usize {
    const q: text.find.Question = .init(typed);
    var points: [100]u32 = undefined;
    const most = @min(out.len, points.len);
    // Mistakes are forgiven only when nothing fits without them.
    for ([_]bool{ false, true }) |slips| {
        var n: usize = 0;
        for (rows, 0..) |row, i| {
            const p = q.score(&.{ row.name, row.other_words }, .{ .slips = slips });
            if (p == 0) continue;
            // Behind those that fit better, or as well: equals keep the list's order.
            var at = n;
            while (at > 0 and points[at - 1] < p) at -= 1;
            if (at == most) continue;
            n = @min(n + 1, most);
            std.mem.copyBackwards(usize, out[at + 1 .. n], out[at .. n - 1]);
            std.mem.copyBackwards(u32, points[at + 1 .. n], points[at .. n - 1]);
            out[at] = i;
            points[at] = p;
        }
        if (n > 0) return n;
    }
    return 0;
}
// end-snippet

const Row = struct { name: []const u8, other_words: []const u8 = "" };

test "docs: a search over a short list" {
    const rows = [_]Row{
        .{ .name = "Clock format", .other_words = "24 hours time" },
        .{ .name = "Dark mode", .other_words = "theme night black" },
        .{ .name = "Do not disturb", .other_words = "mute notifications" },
        .{ .name = "Wi-Fi", .other_words = "wireless network" },
        .{ .name = "Night light", .other_words = "blue warm" },
    };
    var out: [3]usize = undefined;
    const first = struct {
        fn it(typed: []const u8, list: []const Row, into: []usize) []const u8 {
            return if (search(typed, list, into) > 0) list[into[0]].name else "";
        }
    }.it;
    for ([_][2][]const u8{ .{ "wifi", "Wi-Fi" }, .{ "dnd", "Do not disturb" }, .{ "night", "Night light" }, .{ "mode dark", "Dark mode" }, .{ "clok", "Clock format" }, .{ "zzz", "" } }) |c|
        try std.testing.expectEqualStrings(c[1], first(c[0], &rows, &out));
    try std.testing.expectEqual(@as(usize, 2), search("night", &rows, &out));
    try std.testing.expectEqual(@as(usize, 3), search("", &rows, &out));
}

// snippet: field
const SearchBox = struct {
    field: text.Field = .{},
    open: bool = true,

    fn commit(b: *SearchBox, gpa: std.mem.Allocator, words: []const u8) void {
        b.field.put(gpa, words); // in place of what is selected
    }
    fn paste(b: *SearchBox, gpa: std.mem.Allocator, words: []const u8) void {
        b.field.paste(gpa, words); // as one line
    }
    /// The first Escape empties the box, the second closes it.
    fn escape(b: *SearchBox, gpa: std.mem.Allocator) void {
        if (b.field.text().len > 0) b.field.set(gpa, "", 0) else b.open = false;
    }
};
// end-snippet

test "docs: a search box" {
    const gpa = std.testing.allocator;
    var b: SearchBox = .{};
    defer b.field.deinit(gpa);
    b.commit(gpa, "sao ");
    b.paste(gpa, "paulo\n");
    try std.testing.expectEqualStrings("sao paulo", b.field.text());
    b.escape(gpa);
    try std.testing.expect(b.open and b.field.text().len == 0);
    b.escape(gpa);
    try std.testing.expect(!b.open);
}

// snippet: undo
/// Numbers a person can change, and every state they were ever in.
const Sheet = struct {
    cells: [3]i32 = @splat(0),
    undo: text.UndoTree(Change) = .{ .limit = 1 << 20 },

    /// One step: what a cell was before it, and after.
    const Change = struct {
        cell: usize,
        was: i32,
        now: i32,

        pub fn deinit(_: *Change, _: std.mem.Allocator) void {}
    };

    fn set(s: *Sheet, gpa: std.mem.Allocator, cell: usize, to: i32, time: i64) !void {
        // First the room, then the change: out of memory leaves both as they were.
        try s.undo.reserve(gpa);
        const step: Change = .{ .cell = cell, .was = s.cells[cell], .now = to };
        s.cells[cell] = to;
        _ = s.undo.add(gpa, step, @sizeOf(Change), time);
    }

    fn back(s: *Sheet) void {
        const step = s.undo.undoStep() orelse return;
        s.cells[step.cell] = step.was;
        s.undo.wentBack();
    }

    fn on(s: *Sheet) void {
        const step = s.undo.redoStep() orelse return;
        s.cells[step.cell] = step.now;
        s.undo.wentOn();
    }

    /// To any state, on whatever branch.
    fn goTo(s: *Sheet, id: text.undo.Id) void {
        const way = s.undo.aim(id) orelse return;
        for (0..way.back) |_| s.back();
        for (0..way.on) |_| s.on();
    }
};
// end-snippet

test "docs: a sheet of numbers with an undo tree" {
    const gpa = std.testing.allocator;
    var s: Sheet = .{};
    defer s.undo.deinit(gpa);
    try s.set(gpa, 0, 5, 100);
    const five = s.undo.current();
    s.back();
    try std.testing.expectEqual(0, s.cells[0]);
    try s.set(gpa, 1, 7, 160);
    s.on(); // Nothing: this branch ends here.
    try std.testing.expectEqual([3]i32{ 0, 7, 0 }, s.cells);
    s.goTo(five);
    try std.testing.expectEqual([3]i32{ 5, 0, 0 }, s.cells);
    s.goTo(s.undo.inTime(1));
    try std.testing.expectEqual([3]i32{ 0, 7, 0 }, s.cells);
}
