//! Text that wraps: `Ui.paragraph`, `note` and `lines` in one look, and `Ui.richText` in several, with links in it and
//! with its lines at the left, in the middle or at the right.
//!
//! All of them are one thing here: the bytes, and runs that say which of them look how (`text.runs`). A plain paragraph has
//! one run. In a flexible region the text is kept until its box has a width (flex.zig), elsewhere it is placed and drawn at once.
//!
//! A link is a widget like a button: hover, press, Tab, Enter and Space. Where it goes on below, each line of it has a place of
//! its own that the pointer finds (`WidgetState.of`), and the keyboard stops once.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const feel_mod = @import("feel.zig");
const flex_mod = @import("flex.zig");
const ring_mod = @import("ring.zig");
const state_mod = @import("state.zig");
const layout = @import("layout.zig");

const Align = types.Align;
const Mixed = text.runs.Mixed;
const Region = flex_mod.Region;
const Span = flex_mod.Span;

/// The most lines a text shows.
pub const max_lines = 256;

/// A stretch of a text that looks one way (`Ui.richText`). What it doesn't say is as the text has it.
pub const Piece = struct {
    /// Its words, with the blanks between them and the pieces beside them.
    words: []const u8,
    /// 400 regular, 700 bold: the nearest face in the app's fonts (`text.Fonts.byWeight`).
    weight: ?u16 = null,
    /// A face of your own: another font for a name in code, say. Goes before `weight`.
    face: ?text.FaceId = null,
    /// The em size in logical pixels. All of them stand on one baseline, and a line is as high as the largest in it needs.
    size: ?f32 = null,
    /// Its colour.
    color: ?draw.Color = null,
    /// It is a link: `Ui.richText` gives this number when it is used. Pieces with one number are one link, so a bold word may be
    /// in it. In one scope each link needs a number of its own.
    link: ?u32 = null,
    /// A line under it. Null: under links.
    underline: ?bool = null,
};

/// How a text of several looks is set.
pub const Options = struct {
    /// Where each line lies: `.start` is at the left, for Arabic and Hebrew at the right. With another one the text takes all the
    /// width there is, as it lies in the middle or at the end of that.
    @"align": Align = .start,
    /// Its size and weight. Null: the theme's `body`.
    style: ?theme_mod.TextStyle = null,
    /// Its colour. Null: the theme's `text`.
    color: ?draw.Color = null,
};

/// How one run looks, beside its style.
pub const Look = struct {
    color: draw.Color,
    /// Its place in `Region.links`.
    link: ?u32 = null,
    underline: bool = false,
};

/// A link of a text, in one frame.
pub const Link = struct {
    number: u32,
    id: id_mod.Id,
    /// Its words, in the region's bytes.
    words: Span,
    /// Its index in `Ui.states`, or null when it is drawn without state.
    state: ?u32 = null,
    shown: feel_mod.Shown = .{},
    ring: bool = false,
    /// How many places it has so far.
    places: u32 = 0,
};

/// A text as a region keeps it: parts of `Region.bytes`, `runs` and `lines`.
pub const Text = struct {
    bytes: Span,
    runs: Span,
    lines: Span = .{},
    at: Align = .start,

    fn mixed(t: *const Text, ui: *const Ui) Mixed {
        return t.in(&ui.region, ui.fonts);
    }

    fn in(t: *const Text, r: *const Region, fonts: *const text.Fonts) Mixed {
        return .{ .fonts = fonts, .runs = r.runs.items[t.runs.start..][0..t.runs.len], .words = r.bytesOf(t.bytes) };
    }
};

/// How high a line is, and where its baseline lies in it.
const Height = struct {
    line: f32,
    ascent: f32,

    /// What `part` of the text needs. An empty line is as high as what it stands in.
    fn of(m: Mixed, part: []const u8) Height {
        if (m.runs.len == 1) return .ofStyle(m.fonts, m.runs[0].style);
        const from = part.ptr - m.words.ptr;
        var high: ?Height = null;
        var start: usize = 0;
        for (m.runs, 1..) |r, n| {
            const end = if (n == m.runs.len) m.words.len else r.end;
            defer start = end;
            if (end < from or (end == from and n < m.runs.len)) continue;
            if (start > from and start >= from + part.len) break;
            const more: Height = .ofStyle(m.fonts, r.style);
            // The first stays as its face says it, to the last bit.
            high = if (high) |h| .{
                .ascent = @max(h.ascent, more.ascent),
                .line = @max(h.ascent, more.ascent) + @max(h.line - h.ascent, more.line - more.ascent),
            } else more;
        }
        return high.?;
    }

    fn ofStyle(fonts: *const text.Fonts, style: text.Style) Height {
        const face = fonts.get(style.face);
        return .{ .line = face.lineHeight(style.size), .ascent = face.ascent(style.size) };
    }
};

/// See `Ui.richText`.
pub fn richText(ui: *Ui, pieces: []const Piece, options: Options) ?u32 {
    const t = ui.theme;
    const style = options.style orelse t.body;
    const face = if (options.style != null) ui.fonts.byWeight(style.weight) else ui.faces.body;
    const r = &ui.region;
    const kept: Kept = .of(r);
    defer kept.back(ui);
    var all: Text = .{ .bytes = .{ .start = @intCast(r.bytes.items.len) }, .runs = .{ .start = @intCast(r.runs.items.len) }, .at = options.@"align" };
    const first_link = r.links.items.len;
    for (pieces) |p| {
        const span = add(ui, p.words, types.max_paragraph - all.bytes.len) orelse return null;
        all.bytes.len += span.len;
        const link = if (p.link) |number| linkOf(ui, first_link, number, span) orelse return null else null;
        r.runs.append(ui.gpa, .{ .end = all.bytes.len, .style = .{
            .face = p.face orelse if (p.weight) |w| ui.fonts.byWeight(w) else face,
            .size = p.size orelse style.size,
        } }) catch return failed(ui);
        r.looks.append(ui.gpa, .{
            .color = p.color orelse if (link != null) t.link.color orelse t.plain.text else options.color orelse t.text,
            .link = link,
            .underline = p.underline orelse (link != null),
        }) catch return failed(ui);
        // Cut here: nothing of what follows.
        if (span.len < p.words.len) break;
    }
    if (r.runs.items.len == all.runs.start) return null;
    all.runs.len = @intCast(r.runs.items.len - all.runs.start);
    const used = useLinks(ui, first_link);
    show(ui, all);
    return used;
}

/// What `Ui.paragraph`, `note` and `lines` do: a text in one look.
pub fn plain(ui: *Ui, style: text.Style, color: draw.Color, comptime fmt: []const u8, args: anytype) void {
    const r = &ui.region;
    const kept: Kept = .of(r);
    defer kept.back(ui);
    const bytes = format(ui, types.max_paragraph, fmt, args) orelse return;
    const runs: Span = .{ .start = @intCast(r.runs.items.len), .len = 1 };
    r.runs.append(ui.gpa, .{ .end = bytes.len, .style = style }) catch return ui.fail(error.OutOfMemory);
    r.looks.append(ui.gpa, .{ .color = color }) catch return ui.fail(error.OutOfMemory);
    show(ui, .{ .bytes = bytes, .runs = runs });
}

/// What the region holds before a text. One that isn't kept there gives its room back once it is drawn.
const Kept = struct {
    bytes: usize,
    runs: usize,
    lines: usize,
    links: usize,

    fn of(r: *const Region) Kept {
        return .{ .bytes = r.bytes.items.len, .runs = r.runs.items.len, .lines = r.lines.items.len, .links = r.links.items.len };
    }

    fn back(k: Kept, ui: *Ui) void {
        if (ui.flexible()) return;
        const r = &ui.region;
        r.bytes.items.len = k.bytes;
        r.runs.items.len = k.runs;
        // One less when there was no memory for the last.
        r.looks.items.len = @min(r.looks.items.len, k.runs);
        r.lines.items.len = k.lines;
        r.links.items.len = k.links;
    }
};

fn failed(ui: *Ui) ?u32 {
    ui.fail(error.OutOfMemory);
    return null;
}

/// Copies `words` into the region, at most `limit` bytes in whole clusters.
fn add(ui: *Ui, words: []const u8, limit: usize) ?Span {
    return ui.region.copy(ui.gpa, if (words.len <= limit) words else text.graphemePrefix(words, limit)) orelse {
        ui.fail(error.OutOfMemory);
        return null;
    };
}

/// Formats into the region's bytes, at most `limit`, whole clusters.
fn format(ui: *Ui, limit: usize, comptime fmt: []const u8, args: anytype) ?Span {
    const r = &ui.region;
    // Four more bytes: the code point after the limit decides where the last cluster ends.
    r.bytes.ensureUnusedCapacity(ui.gpa, limit + 4) catch {
        ui.fail(error.OutOfMemory);
        return null;
    };
    var w: std.Io.Writer = .fixed(r.bytes.unusedCapacitySlice()[0 .. limit + 4]);
    w.print(fmt, args) catch {};
    const words = text.graphemePrefix(utf8Prefix(w.buffered()), limit);
    const start = r.bytes.items.len;
    r.bytes.items.len += words.len;
    return .{ .start = @intCast(start), .len = @intCast(words.len) };
}

/// The link `number` of a text whose first is at `first`, made if new. `words` are of it.
fn linkOf(ui: *Ui, first: usize, number: u32, words: Span) ?u32 {
    const links = &ui.region.links;
    for (links.items[first..], first..) |*l, i| if (l.number == number) {
        // Its name is all of it, if that is in one place.
        if (l.words.start + l.words.len == words.start) l.words.len += words.len;
        return @intCast(i);
    };
    links.append(ui.gpa, .{ .number = number, .id = id_mod.ofValue(id_mod.of(ui.scopeId(), "link"), number), .words = words }) catch return failed(ui);
    return @intCast(links.items.len - 1);
}

/// Claims the links from `first` on. The number of the one that was used.
fn useLinks(ui: *Ui, first: usize) ?u32 {
    const now = ui.info.now;
    var used: ?u32 = null;
    for (ui.region.links.items[first..]) |*l| {
        const st = ui.claim(l.id, .link, ui.region.bytesOf(l.words)) orelse continue;
        l.id = st.id;
        l.state = ui.indexOf(st);
        st.enabled = !st.shared;
        st.focusable = st.enabled;
        if (ui.clicked(l.id)) used = l.number;
        st.feel.update(ui.holds().on(l.id, st.enabled), .of(ui.theme, ui.motion), now);
        l.shown = st.feel.shown(now);
        l.ring = ui.focus == l.id and ui.focus_visible and ui.window_focused;
    }
    return used;
}

/// Gives the text to the region, or places and draws it.
fn show(ui: *Ui, words: Text) void {
    var t = words;
    const m = t.mixed(ui);
    if (ui.flexible()) {
        const e = extent(m);
        const high: Height = .of(m, m.words);
        const box: layout.Node = .{ .w = .grow, .content = .{ .w = e[0], .min_w = e[1], .h = high.line, .baseline = high.ascent } };
        return flex_mod.record(ui, box, .{ .paragraph = t });
    }
    const most = ui.available();
    const size = wrap(&ui.region, ui.gpa, ui.fonts, &t, most) catch return ui.fail(error.OutOfMemory);
    const key = ui.placeKey();
    const rect = ui.place(if (t.at == .start) @min(size[0], most) else most, size[1]);
    paint(ui, rect, key, &t);
}

/// Breaks `t` into lines at most `width` wide, which it finds in the region from then on. How wide the widest is, and how high
/// they are together.
fn wrap(r: *Region, gpa: std.mem.Allocator, fonts: *const text.Fonts, t: *Text, width: f32) error{OutOfMemory}![2]f32 {
    const m = t.in(r, fonts);
    const n = wrapLines(m, width, &r.wrapped);
    try r.lines.ensureUnusedCapacity(gpa, n);
    t.lines = .{ .start = @intCast(r.lines.items.len), .len = @intCast(n) };
    var widest: f32 = 0;
    var all: f32 = 0;
    // One look: every line is as high, and they are counted and not added up.
    const same: ?Height = if (m.runs.len == 1) .of(m, m.words) else null;
    const turns = text.bidi.any(m.words);
    for (r.wrapped[0..n]) |line| {
        const wide = widthOf(m, line);
        const high = same orelse Height.of(m, line);
        all += high.line;
        widest = @max(widest, wide);
        r.lines.appendAssumeCapacity(.{
            .bytes = .{ .start = @intCast(line.ptr - m.words.ptr), .len = @intCast(line.len) },
            .width = wide,
            .high = high.line,
            .ascent = high.ascent,
            .rtl = turns and runsLeft(m.words, line),
        });
    }
    return .{ widest, if (same) |high| @as(f32, @floatFromInt(@max(n, 1))) * high.line else all };
}

/// For the region: wraps `t` at the `width` its box got. How high it is then, and where its first baseline lies.
pub fn solve(r: *Region, gpa: std.mem.Allocator, fonts: *const text.Fonts, t: *Text, width: f32) error{OutOfMemory}![2]f32 {
    const size = try wrap(r, gpa, fonts, t, width);
    return .{ size[1], if (t.lines.len > 0) r.lines.items[t.lines.start].ascent else 0 };
}

/// Draws a text that is wrapped, in the box it got.
pub fn paint(ui: *Ui, rect: draw.Rect, key: u64, t: *const Text) void {
    ui.list.element(key) catch return ui.fail(error.OutOfMemory);
    const m = t.mixed(ui);
    var down: f32 = 0;
    for (ui.region.lines.items[t.lines.start..][0..t.lines.len], 0..) |line, k| {
        const top = rect.y + if (m.runs.len == 1) @as(f32, @floatFromInt(k)) * line.high else down;
        down += line.high;
        const over = @max(rect.w - line.width, 0);
        const x = rect.x + switch (t.at) {
            .start => if (line.rtl) over else 0,
            .center => over / 2,
            .end => if (line.rtl) 0 else over,
        };
        const words = m.words[line.bytes.start..][0..line.bytes.len];
        const most = Region.most(line.width, rect.w);
        // Most texts have one look and nothing under it.
        if (m.runs.len == 1 and !ui.region.looks.items[t.runs.start].underline) {
            var style = m.runs[0].style;
            style.direction = if (line.rtl) .rtl else .ltr;
            _ = text.render.addMeasured(&ui.list, ui.fonts, style, x, top, ui.region.looks.items[t.runs.start].color, words, line.width, most) catch return ui.fail(error.OutOfMemory);
        } else paintParts(ui, t, m, words, line, .{ .x = x, .y = top, .w = rect.w - (x - rect.x), .h = line.high }) catch return ui.fail(error.OutOfMemory);
    }
    // Over all of it: a ring reaches into the lines beside it.
    for (ui.region.looks.items[t.runs.start..][0..t.runs.len]) |look| {
        const link = &ui.region.links.items[look.link orelse continue];
        if (!link.ring) continue;
        link.ring = false;
        ringOf(ui, link) catch return ui.fail(error.OutOfMemory);
    }
}

/// Draws one line part by part, from `box`'s left end on.
fn paintParts(ui: *Ui, t: *const Text, m: Mixed, words: []const u8, line: flex_mod.Line, box: draw.Rect) error{OutOfMemory}!void {
    var parts: text.runs.Parts = undefined;
    parts.start(m, words, line.width, line.rtl);
    var under: Under = .{};
    while (parts.next()) |p| {
        const look = ui.region.looks.items[t.runs.start + p.run];
        var style = m.runs[p.run].style;
        style.direction = if (p.rtl) .rtl else .ltr;
        const face = ui.fonts.get(style.face);
        const top = box.y + line.ascent - face.ascent(style.size);
        const at: draw.Rect = .{ .x = box.x + p.x, .y = top, .w = p.width, .h = face.lineHeight(style.size) };
        // Only a last line that holds all the rest, or a single letter in no room, is too wide.
        const room = box.w - p.x;
        if (room <= 0) break;
        const shown: feel_mod.Shown = if (look.link) |l| ui.region.links.items[l].shown else .{};
        const ink = look.color.fade(1 - (1 - ui.theme.link.pressed) * shown.press);
        _ = try text.render.addMeasured(&ui.list, ui.fonts, style, at.x, top, ink, m.words[p.start..p.end], p.width, Region.most(p.width, room));
        if (look.underline) {
            const s = ui.info.scale;
            const says = face.underline(style.size);
            const thick = s.line(says.thick) / s.factor();
            // From the baseline's own pixel, so it is as far off under every line.
            const y = s.onPixel(box.y + line.ascent) + s.line(says.down) / s.factor();
            // Quiet until the pointer is on it.
            const strong = if (look.link == null) 1 else std.math.lerp(ui.theme.link.line, ui.theme.link.line_hover, shown.hover);
            try ui.list.box(.{ .x = at.x, .y = y, .w = @min(at.w, room), .h = thick }, .{ .fill = ink.fade(strong) }, null);
        }
        if (look.link) |l| {
            if (under.add(l, at)) |done| placeLink(ui, done);
        } else if (under.end()) |done| placeLink(ui, done);
    }
    if (under.end()) |done| placeLink(ui, done);
}

/// The parts of one link that lie side by side in a line.
const Under = struct {
    /// Their places are added up: how far apart two that touch may come out, in logical pixels.
    const rounding = 0.05;

    link: u32 = 0,
    rect: ?draw.Rect = null,

    /// One more part. What was there before, if this isn't more of it.
    fn add(u: *Under, link: u32, at: draw.Rect) ?Under {
        if (u.rect) |*r| if (u.link == link and (@abs(at.x - r.right()) < rounding or @abs(at.right() - r.x) < rounding)) {
            const more: draw.Rect = .fromCorners(@min(r.x, at.x), @min(r.y, at.y), @max(r.right(), at.right()), @max(r.bottom(), at.bottom()));
            r.* = more;
            return null;
        };
        const before = u.end();
        u.* = .{ .link = link, .rect = at };
        return before;
    }

    fn end(u: *Under) ?Under {
        defer u.rect = null;
        return if (u.rect != null) u.* else null;
    }
};

/// From here on the pointer finds the link at this place too.
fn placeLink(ui: *Ui, at: Under) void {
    const link = &ui.region.links.items[at.link];
    const main = link.state orelse return;
    defer link.places += 1;
    if (link.places == 0) return ui.placeState(main, at.rect.?);
    const st = ui.claim(placeId(link, link.places), .link, "") orelse return;
    st.of = link.id;
    st.enabled = true;
    st.focusable = false;
    st.rect = at.rect.?;
    ui.drawn(st);
}

fn placeId(link: *const Link, place: u32) id_mod.Id {
    return id_mod.ofValue(link.id, place);
}

/// The ring of a link that has the keyboard, round each of its places.
fn ringOf(ui: *Ui, link: *const Link) error{OutOfMemory}!void {
    const t = ui.theme;
    for (0..link.places) |k| {
        const id = if (k == 0) link.id else placeId(link, @intCast(k));
        for (ui.states.items) |*st| if (st.id == id) {
            // Between the lines, so that it cuts no letter of the one above or below: a line has room over its letters and little under.
            const over = t.focus_gap + t.focus_width;
            const r = st.rect;
            try ring_mod.paint(ui, .{ .x = r.x, .y = r.y + over, .w = r.w, .h = @max(r.h - over - t.focus_gap, 0) }, t.radius, t.exponent);
            break;
        };
    }
}

/// Wrap each explicit line independently. Even an empty line takes one line height.
/// Every slice, including an empty one, points into the text.
fn wrapLines(m: Mixed, width: f32, lines: [][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, m.words, '\n');
    while (it.next()) |raw| {
        if (n == lines.len) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const count = if (m.runs.len == 1) text.wrap(m.fonts, m.runs[0].style, line, width, lines[n..]) else m.wrap(line, width, lines[n..]);
        if (count == 0) lines[n] = line[0..0];
        n += @max(count, 1);
    }
    return n;
}

/// Preferred width of the longest explicit line and the widest unbroken word.
fn extent(m: Mixed) [2]f32 {
    var widest: f32 = 0;
    var full: f32 = 0;
    var it = std.mem.splitScalar(u8, m.words, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        full = @max(full, widthOf(m, line));
        widest = @max(widest, if (m.runs.len == 1) text.widestWord(m.fonts, m.runs[0].style, line) else m.widestWord(line));
    }
    return .{ full, @min(widest, full) };
}

fn widthOf(m: Mixed, part: []const u8) f32 {
    return if (m.runs.len == 1) text.measure(m.fonts, m.runs[0].style, part) else m.width(part);
}

/// Whether `line`, a part of `words`, is of a text that runs from the right: as the first letter of its explicit line
/// does, so that all its wrapped lines do the same.
pub fn runsLeft(words: []const u8, line: []const u8) bool {
    if (!text.bidi.any(words)) return false;
    const at = line.ptr - words.ptr;
    const start = if (std.mem.findScalarLast(u8, words[0..at], '\n')) |n| n + 1 else 0;
    const end = std.mem.findScalarPos(u8, words, at, '\n') orelse words.len;
    return text.direction(words[start..end]) == .rtl;
}

/// The longest prefix of `bytes` that doesn't end inside a UTF-8 character.
pub fn utf8Prefix(bytes: []const u8) []const u8 {
    var end = bytes.len;
    var back: usize = 0;
    while (end > 0 and back < 4) : (back += 1) {
        const b = bytes[end - 1];
        if (b & 0x80 == 0) return bytes[0..end]; // ASCII: complete
        if (b & 0xc0 == 0xc0) {
            // A lead byte: complete only if all its continuation bytes are there.
            const need: usize = if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else 4;
            return if (bytes.len - (end - 1) >= need) bytes else bytes[0 .. end - 1];
        }
        end -= 1;
    }
    return bytes[0..end];
}

test "a formatted label cut at its buffer stays whole UTF-8" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3"));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xe2\x80"));
    try std.testing.expectEqualStrings("", utf8Prefix(""));
}
