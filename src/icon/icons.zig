//! The icons an app shows: by name and size, each found and painted once.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const svg = @import("svg.zig");
const paint = @import("paint.zig");
const theme = @import("theme.zig");
const Symbol = @import("symbol.zig").Symbol;

const Image = draw.canvas.Image;

/// The icons of one theme, kept as long as this is: `get` in every frame costs a look into a table.
///
/// ```
/// var icons: zui.icon.Icons = .init(gpa, environ, .{});
/// defer icons.deinit();
/// // In a frame, 24 wide:
/// if (icons.get(&.{ "folder-music", "folder" }, ui.px(24), .{})) |image| ui.image(image, .{});
/// ```
///
/// Finding one takes longer the more folders a theme has, and painting one about a tenth of a millisecond. For many at once, and
/// for files that may lie on a slow disk, give a thread of your own its own `Icons`.
pub const Icons = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    env: os.sys.Environ,
    name: ?[]const u8,
    /// Read when the first icon is asked for.
    lookup: ?theme.Lookup = null,
    have: std.StringHashMapUnmanaged(?Image) = .empty,
    /// Counts the pictures: each gets an `id` of its own, never used again.
    count: u64 = 0,

    /// Which theme.
    pub const Which = struct {
        /// Its id, as the folder is called. Null: what the desktop's settings name.
        theme: ?[]const u8 = null,
    };

    /// How one is shown.
    pub const Look = struct {
        /// Colours, for icons that leave them open.
        paint: paint.Options = .{},
        /// The drawing made for this size, not the large one: for small symbols.
        symbol: bool = false,
    };

    /// Reads nothing yet.
    pub fn init(gpa: std.mem.Allocator, env: os.sys.Environ, which: Which) Icons {
        return .{ .gpa = gpa, .arena = .init(gpa), .env = env, .name = which.theme };
    }

    /// Frees all pictures: none of them may be on the screen any more.
    pub fn deinit(s: *Icons) void {
        s.forget();
        s.have.deinit(s.gpa);
        s.arena.deinit();
    }

    /// Lets go of every picture and of the theme, for when the theme changed, or the size of everything. Call it between two frames,
    /// and ask for the pictures again in the next one.
    pub fn forget(s: *Icons) void {
        var all = s.have.iterator();
        while (all.next()) |e| {
            if (e.value_ptr.*) |i| s.gpa.free(i.pixels);
            s.gpa.free(e.key_ptr.*);
        }
        s.have.clearRetainingCapacity();
        if (s.lookup) |*l| l.deinit();
        s.lookup = null;
        _ = s.arena.reset(.free_all);
    }

    /// The first of `names` there is, `px` × `px` pixels. A name may be a path that starts with `/`. Null when there is none of them,
    /// or its file can't be drawn.
    pub fn get(s: *Icons, names: []const []const u8, px: u32, look: Look) ?Image {
        if (px == 0 or px > 2048) return null;
        for (names) |n| if (n.len > 0 and n.len < 1024) if (s.one(n, px, look)) |i| return i;
        return null;
    }

    /// An SVG the app brings itself (`@embedFile`), `px` × `px` pixels. `name` is what it is kept under, and no icon's name. Null when
    /// it is no SVG.
    pub fn own(s: *Icons, name: []const u8, bytes: []const u8, px: u32, look: Look) ?Image {
        if (px == 0 or px > 2048 or name.len >= 1000) return null;
        var buf: [1100]u8 = undefined;
        return s.kept(std.fmt.bufPrint(&buf, "\x00{s}", .{name}) catch return null, bytes, px, look);
    }

    /// A small symbol, `px` × `px` pixels. It is black; `ui.Image.ink` shows it in any colour, `ui.ButtonOptions.symbol` in that of a
    /// button's words. Null only without memory.
    pub fn symbol(s: *Icons, which: Symbol, px: u32) ?Image {
        var buf: [Symbol.room]u8 = undefined;
        var name: [64]u8 = undefined;
        // What an app brings never has this name: a zero byte more.
        return s.own(std.fmt.bufPrint(&name, "\x00{t}", .{which}) catch return null, which.svg(px, &buf), px, .{});
    }

    fn one(s: *Icons, name: []const u8, px: u32, look: Look) ?Image {
        return s.kept(name, null, px, look);
    }

    fn kept(s: *Icons, name: []const u8, bytes: ?[]const u8, px: u32, look: Look) ?Image {
        var buf: [1100]u8 = undefined;
        var h: std.hash.Wyhash = .init(px);
        std.hash.autoHash(&h, look.symbol);
        colours(&h, look.paint);
        const key = std.fmt.bufPrint(&buf, "{x:0>16}{s}", .{ h.final(), name }) catch return null;
        if (s.have.get(key)) |i| return i;
        const i = (if (bytes) |b| s.brought(b, px, look) else s.make(name, px, look)) catch return null;
        const held = s.gpa.dupe(u8, key) catch return s.drop(i);
        s.have.put(s.gpa, held, i) catch {
            s.gpa.free(held);
            return s.drop(i);
        };
        return i;
    }

    fn drop(s: *Icons, i: ?Image) ?Image {
        if (i) |p| s.gpa.free(p.pixels);
        return null;
    }

    fn colours(h: *std.hash.Wyhash, o: paint.Options) void {
        const some = [_]?draw.Color{ o.color, o.ink } ++ if (o.scheme) |c| [_]?draw.Color{ c.text, c.background, c.highlight, c.positive, c.neutral, c.negative } else @as([6]?draw.Color, @splat(null));
        for (some) |c| h.update(std.mem.asBytes(&if (c) |v| [4]f32{ v.r, v.g, v.b, v.a } else [4]f32{ -1, -1, -1, -1 }));
        std.hash.autoHash(h, o.sharp);
    }

    /// The theme, read now if it wasn't.
    pub fn themes(s: *Icons) *theme.Lookup {
        if (s.lookup == null) {
            const a = s.arena.allocator();
            const bases = theme.Bases.of(a, s.env) catch theme.Bases{ .dirs = &.{} };
            s.lookup = .init(s.gpa, bases, s.name orelse theme.named(a, s.env, bases) orelse theme.usualTheme(s.env, bases));
        }
        return &s.lookup.?;
    }

    fn brought(s: *Icons, bytes: []const u8, px: u32, look: Look) error{OutOfMemory}!?Image {
        const pixels = try s.gpa.alloc(u32, @as(usize, px) * px);
        errdefer s.gpa.free(pixels);
        if (!try s.lines(bytes, px, look, pixels, true)) {
            s.gpa.free(pixels);
            return null;
        }
        s.count += 1;
        return .{ .pixels = pixels, .width = px, .height = px, .id = s.count };
    }

    fn lines(s: *Icons, data: []const u8, px: u32, look: Look, out: []u32, anyway: bool) error{OutOfMemory}!bool {
        var d = svg.Drawing.read(s.gpa, data) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
        defer d.deinit();
        if (d.lacks and !anyway) return false;
        paint.paint(s.gpa, &d, out, px, px, look.paint) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
        return true;
    }

    /// Only a lack of memory is an error: what isn't there, or is no icon, is kept as null and not looked for again.
    fn make(s: *Icons, name: []const u8, px: u32, look: Look) error{OutOfMemory}!?Image {
        const near: ?u32 = if (look.symbol) px else null;
        const found = s.themes().find(name, .{ .near = near }) orelse return null;
        const pixels = try s.gpa.alloc(u32, @as(usize, px) * px);
        errdefer s.gpa.free(pixels);
        var good = try s.file(&found, px, look, pixels, false);
        // Lines we can't draw all of: then pixels, and if there are none, what we have.
        if (!good) {
            if (s.themes().find(name, .{ .near = near, .pixels = true })) |other| good = try s.file(&other, px, look, pixels, true);
            if (!good) good = try s.file(&found, px, look, pixels, true);
        }
        if (!good) {
            s.gpa.free(pixels);
            return null;
        }
        s.count += 1;
        return .{ .pixels = pixels, .width = px, .height = px, .id = s.count };
    }

    /// False when it can't be drawn; or, if not `anyway`, when something would be missing.
    fn file(s: *Icons, found: *const theme.Found, px: u32, look: Look, out: []u32, anyway: bool) error{OutOfMemory}!bool {
        const data = os.private_file.readAlloc(s.gpa, found.path.z(), 16 << 20, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
        defer s.gpa.free(data);
        switch (found.format) {
            .svg => return s.lines(data, px, look, out, anyway),
            .png => {
                var p = draw.png.decodeUpTo(s.gpa, data, 2048) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
                defer p.deinit(s.gpa);
                try pixelsInto(s.gpa, &p, out, px);
                if (look.paint.ink) |ink| for (out) |*v| {
                    v.* = ink.premultiplied().scale(@intCast(v.* >> 24)).pixel();
                };
            },
            .other => return false,
        }
        return true;
    }
};

/// Puts a picture in the middle of `px` × `px`, as large as fits, as sharp as it can be.
fn pixelsInto(gpa: std.mem.Allocator, p: *const draw.png.Picture, out: []u32, px: u32) error{OutOfMemory}!void {
    @memset(out, 0);
    if (p.width == 0 or p.height == 0) return;
    const from = try gpa.alloc(u32, @as(usize, p.width) * p.height);
    defer gpa.free(from);
    for (from, 0..) |*o, i| {
        const c = p.rgba[i * 4 ..][0..4];
        const a: u32 = c[3];
        o.* = a << 24 | (c[0] * a + 127) / 255 << 16 | (c[1] * a + 127) / 255 << 8 | (c[2] * a + 127) / 255;
    }
    const long: u64 = @max(p.width, p.height);
    const wide: u32 = @intCast(@max(1, (@as(u64, p.width) * px + long / 2) / long));
    const tall: u32 = @intCast(@max(1, (@as(u64, p.height) * px + long / 2) / long));
    const fitted = try gpa.alloc(u32, @as(usize, wide) * tall);
    defer gpa.free(fitted);
    if (wide == p.width and tall == p.height) @memcpy(fitted, from) else try draw.resize.resize(gpa, fitted, wide, tall, .{ .pixels = from, .width = p.width, .height = p.height }, draw.resize.crisp);
    const left = (px - wide) / 2;
    const top = (px - tall) / 2;
    for (0..tall) |y| @memcpy(out[(y + top) * px + left ..][0..wide], fitted[y * wide ..][0..wide]);
}

const testing = std.testing;

test "icons by name: painted once, from lines or from pixels, and none for what isn't there" {
    var fx = try theme.Fixture.create("icon-store");
    defer fx.destroy();
    const gpa = testing.allocator;
    try fx.file("share/icons/T/index.theme", "[Icon Theme]\nName=T\nDirectories=32/apps\n[32/apps]\nSize=32\nContext=Applications\n");
    try fx.file("share/icons/T/32/apps/red.svg", "<svg viewBox='0 0 2 2'><path fill='red' d='M0 0h2v1h-2z'/></svg>");
    try fx.file("share/icons/T/32/apps/open.svg", "<svg viewBox='0 0 2 2'><path fill='currentColor' d='M0 0h2v2h-2z'/></svg>");
    try fx.file("share/icons/T/32/apps/broken.svg", "<svg");
    try fx.file("share/icons/T/32/apps/words.svg", "<svg viewBox='0 0 2 2'><text>a</text></svg>");
    const blue = try draw.png.encode(gpa, 2, 1, &.{ 0, 0, 255, 255, 0, 0, 255, 255 });
    defer gpa.free(blue);
    try fx.file("share/icons/T/32/apps/words.png", blue);
    const data = fx.abs("share");
    defer gpa.free(data);
    const var1 = try gpa.printSentinel("XDG_DATA_HOME={s}", .{data}, 0);
    defer gpa.free(var1);
    const block = [_:null]?[*:0]const u8{ var1, "XDG_DATA_DIRS=/nowhere" };
    var icons: Icons = .init(gpa, .{ .block = &block }, .{ .theme = "T" });
    defer icons.deinit();

    const red = icons.get(&.{ "missing", "red" }, 4, .{}).?;
    try testing.expectEqual(@as(u32, 0xffff0000), red.pixels[0]);
    try testing.expectEqual(@as(u32, 0), red.pixels[15]);
    try testing.expectEqual(red.pixels.ptr, icons.get(&.{"red"}, 4, .{}).?.pixels.ptr);
    try testing.expect(red.pixels.ptr != icons.get(&.{"red"}, 5, .{}).?.pixels.ptr);
    // Two colours are two pictures.
    const white = icons.get(&.{"open"}, 4, .{ .paint = .{ .color = .white } }).?;
    const black = icons.get(&.{"open"}, 4, .{}).?;
    try testing.expectEqual(@as(u32, 0xffffffff), white.pixels[0]);
    try testing.expectEqual(@as(u32, 0xff000000), black.pixels[0]);
    try testing.expect(white.id != black.id);
    // Its letters can't be drawn, so its pixels are: wide, in the middle.
    const words = icons.get(&.{"words"}, 4, .{}).?;
    try testing.expectEqual(@as(u32, 0), words.pixels[0]);
    try testing.expectEqual(@as(u32, 0xff0000ff), words.pixels[6]);
    try testing.expectEqual(null, icons.get(&.{ "broken", "missing", "" }, 4, .{}));
    const mine = icons.own("red", "<svg viewBox='0 0 2 2'><path d='M0 0h2v2h-2z'/></svg>", 4, .{}).?;
    try testing.expectEqual(@as(u32, 0xff000000), mine.pixels[0]);
    try testing.expectEqual(mine.id, icons.own("red", "", 4, .{}).?.id);
    try testing.expectEqual(null, icons.own("none", "no", 4, .{}));
    const close = icons.symbol(.close, 16).?;
    try testing.expectEqual(close.id, icons.symbol(.close, 16).?.id);
    try testing.expect(close.id != icons.symbol(.check, 16).?.id);
    icons.forget();
    try testing.expectEqual(@as(u32, 0xffff0000), icons.get(&.{"red"}, 4, .{}).?.pixels[0]);
}
