//! What the desktop looks like, for apps that should look like it: dark or light, still or moving, more contrast or
//! not, and a setting of the desktop's own. One `Follow`, one descriptor for the app's loop, whichever desktop it is:
//!
//! - **GNOME and the others** say it over the portal (`portal.zig`), in a moment and as it changes. Who chose
//!   neither dark nor light there gets light, as from their other apps.
//! - **KDE** writes it into `kdeglobals`: the window's background (`BackgroundNormal` under
//!   `[Colors:Window]`) says dark or light, and `AnimationDurationFactor=0` under `[KDE]` that nothing moves.
//!   The file is read at once and again whenever it is written or replaced. KDE has no switch for more contrast.
//!   Where the file names no colour (nobody has chosen one yet, or a Flatpak can't see it), KDE is asked over the portal too.
//!   The file is also what is read where there is no session bus. Without it, or without the colour in it, the desktop counts as dark.
//!
//! For a window that draws its own bar `Options.buttons` asks where the person has the buttons of windows: GNOME's `button-layout`,
//! or what KDE keeps in `kwinrc`.
//!
//! An app that belongs to one desktop can name it, with a setting that only that one has (`portal.Own`): see `Options.own`. KDE's
//! programs leave their file on other desktops too, so there it is never asked.
//!
//! From ryos's tally and buzz, which each had the KDE half as a file of its own, as had three more apps.

const std = @import("std");
const os = @import("os");
const portal = @import("portal.zig");
const conn_file = @import("conn.zig");
const Conn = conn_file.Conn;
const sys = os.sys;
const linux = std.os.linux;

/// What the desktop looks like.
pub const Look = struct {
    /// Dark until something says light.
    dark: bool = true,
    /// Nothing moves.
    still: bool = false,
    /// More contrast, for `ui.Theme.of`.
    strong: bool = false,
    /// The middle button pastes the words picked last in any app. Only GNOME's setting says no here: KDE then doesn't offer them.
    middle_paste: bool = true,
    /// Which buttons windows have, and where, as GNOME writes it, whoever said it: "close:minimize,maximize". For
    /// `ui.ButtonLayout.parse`. Null: nobody said, or `Options.buttons` didn't ask.
    buttons: ?portal.Words = null,
    /// What `Options.own` asked for; empty anywhere else.
    own: portal.Numbers = .{},
};

/// How a desktop's look is followed.
pub const Options = struct {
    /// A setting beside the standard ones, for apps that belong to the desktop that has it.
    own: ?portal.Own = null,
    /// Ask for `Look.buttons`.
    buttons: bool = false,
};

/// How long `settle` usually waits. The portal answers in a few ms; only the first app after the login may
/// have to wait for the portal itself to start, and turns over to the right look a moment later.
pub const limit_ns: u64 = 150 * std.time.ns_per_ms;

const file_name = "kdeglobals";
/// Where KDE's window program keeps its own settings.
const windows_file = "kwinrc";

/// Follows the desktop's look.
///
/// ```zig
/// var look: zui.dbus.look.Follow = .init(gpa, environ, .{}); // early: it is answered while the app loads
/// defer look.deinit();
/// look.settle(zui.dbus.look.limit_ns); // before the first frame
/// const slot = if (look.fd >= 0) try loop.add(look.fd, std.os.linux.POLL.IN) else null;
/// // on every pass:
/// if (slot) |i| if (loop.ready(i) != 0 and look.again()) redraw();
/// ```
pub const Follow = struct {
    /// Readable when there may be news; the same one until `deinit`. -1: there never is any.
    fd: sys.fd_t = -1,
    now: Look = .{},
    /// The app runs on the desktop that `Options.own` names.
    ours: bool = false,
    /// `$XDG_CONFIG_HOME` or ~/.config, where `kdeglobals` is asked.
    folder: ?sys.Path = null,
    /// `kdeglobals` names the colour of windows.
    named: bool = false,
    /// `Options.buttons`, and what KDE's file said of them, for when all else comes over the portal.
    asks_buttons: bool = false,
    filed: ?portal.Words = null,
    line: ?*Line = null,

    /// Looks at the desktop. KDE's file is read at once; over the portal the answer comes with `settle`, or `again`.
    pub fn init(gpa: std.mem.Allocator, env: sys.Environ, options: Options) Follow {
        const own: ?portal.Own = if (options.own) |o| if (env.onDesktop(o.desktop)) o else null else null;
        const ours = own != null;
        var file: Follow = .{};
        if (env.onDesktop("KDE") and !ours) {
            file = inConfig(env, options.buttons);
            if (file.named) return file;
        }
        var f = overPortal(gpa, env, own, options.buttons);
        f.filed = file.now.buttons;
        // On a desktop of its own KDE's file was left by KDE's programs. Elsewhere it is better than nothing.
        if (ours or f.line != null) {
            file.deinit();
            return f;
        }
        return if (file.folder != null) file else inConfig(env, options.buttons);
    }

    fn inConfig(env: sys.Environ, buttons: bool) Follow {
        const folder: ?sys.Path = if (env.folder("XDG_CONFIG_HOME")) |c| sys.Path.join(&.{c}) catch null else if (env.folder("HOME")) |h| sys.Path.join(&.{ h, ".config" }) catch null else null;
        return in(folder orelse return .{}, buttons);
    }

    /// Reads and watches the `kdeglobals` in `folder`, and with `buttons` the `kwinrc`.
    pub fn in(folder: sys.Path, buttons: bool) Follow {
        var f: Follow = .{ .folder = folder, .asks_buttons = buttons };
        // Watched before it is read, so a change in between isn't missed.
        if (sys.check(linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC))) |fd| {
            f.fd = @intCast(fd);
            // KDE replaces the file (a rename into the folder); an editor may write it in place. A file
            // deleted or moved away counts too: without it the desktop is dark.
            _ = linux.inotify_add_watch(f.fd, f.folder.?.z(), linux.IN.MOVED_TO | linux.IN.CLOSE_WRITE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.ONLYDIR);
        } else |_| {}
        f.now = f.read();
        return f;
    }

    fn overPortal(gpa: std.mem.Allocator, env: sys.Environ, own: ?portal.Own, buttons: bool) Follow {
        var f: Follow = .{ .ours = own != null };
        const line = Line.open(gpa) catch return f;
        line.conn.connectSession(env) catch {
            line.close();
            return f;
        };
        line.appearance.asks = own;
        line.appearance.asks_buttons = buttons;
        f.take(line);
        return f;
    }

    /// Asks over `line`, which is connected.
    fn take(f: *Follow, line: *Line) void {
        // The socket goes behind a descriptor that stays: when the bus hangs up it is closed, and is then no
        // longer in there. The app's loop sleeps on instead of being woken for ever.
        const all = sys.check(linux.epoll_create1(linux.EPOLL.CLOEXEC)) catch return line.close();
        f.fd = @intCast(all);
        f.line = line;
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = line.conn.fd } };
        _ = sys.check(linux.epoll_ctl(f.fd, linux.EPOLL.CTL_ADD, line.conn.fd, &event)) catch return line.conn.close();
        _ = line.appearance.start(&line.conn);
        line.conn.flush() catch line.conn.close();
        f.listen();
    }

    /// Has `fd` wake the app for room on the socket too, while something waits to be written, and no longer than that.
    fn listen(f: *Follow) void {
        const l = f.line.?;
        const waits = l.conn.wantsWrite();
        if (l.conn.fd < 0 or l.waits == waits) return;
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN | (if (waits) @as(u32, linux.EPOLL.OUT) else 0), .data = .{ .fd = l.conn.fd } };
        _ = sys.check(linux.epoll_ctl(f.fd, linux.EPOLL.CTL_MOD, l.conn.fd, &event)) catch return l.conn.close();
        l.waits = waits;
    }

    /// Closes everything.
    pub fn deinit(f: *Follow) void {
        if (f.line) |l| l.close();
        if (f.fd >= 0) sys.close(f.fd);
        f.* = .{};
    }

    /// Waits until the desktop has said how it looks, for at most `limit`: before the first frame, which would
    /// otherwise be a dark one on a light desktop. Doesn't wait where the look is known already.
    pub fn settle(f: *Follow, limit: u64) void {
        const line = f.line orelse return;
        const deadline = sys.monoNs() +| limit;
        while (line.conn.fd >= 0 and !line.appearance.settled()) {
            const now = sys.monoNs();
            if (now >= deadline) return;
            var fds = [_]linux.pollfd{line.conn.pollfd()};
            sys.poll(&fds, deadline - now) catch return;
            if (fds[0].revents != 0) _ = f.again();
        }
    }

    /// `fd` was readable. True if the desktop looks different now.
    pub fn again(f: *Follow) bool {
        const was = f.now;
        if (f.line) |l| {
            l.hear() catch l.conn.close();
            f.listen();
            const a = &l.appearance;
            // A desktop of its own always says which. Where nobody answers it stays dark.
            const light = a.color_scheme == .prefer_light or (!f.ours and a.known and a.color_scheme == .no_preference);
            f.now = .{ .dark = !light, .still = a.still, .strong = a.contrast == .high, .middle_paste = a.middle_paste, .buttons = a.buttons orelse f.filed, .own = a.own };
        } else if (f.folder != null) {
            var buf: [4096]u8 align(8) = undefined;
            while ((sys.read(f.fd, &buf) catch 0) > 0) {}
            f.now = f.read();
        }
        return !std.meta.eql(f.now, was);
    }

    fn read(f: *Follow) Look {
        // 64 KiB is far more than they ever hold.
        var buf: [64 << 10]u8 = undefined;
        const said = parse(wordsIn(f.folder.?, file_name, &buf));
        f.named = said.dark != null;
        return .{
            .dark = said.dark orelse true,
            .still = said.still,
            .buttons = if (f.asks_buttons) kdeButtons(wordsIn(f.folder.?, windows_file, &buf)) else null,
        };
    }

    /// What a file holds; nothing if it isn't there.
    fn wordsIn(folder: sys.Path, name: []const u8, buf: []u8) []const u8 {
        const path = sys.Path.join(&.{ folder.slice(), name }) catch return "";
        const fd = sys.open(path.z(), .{ .CLOEXEC = true }, 0) catch return "";
        defer sys.close(fd);
        var n: usize = 0;
        while (n < buf.len) {
            const got = sys.read(fd, buf[n..]) catch return "";
            if (got == 0) break;
            n += got;
        }
        return buf[0..n];
    }
};

/// The connection to the bus, and what was heard over it. It stays where it is: `conn` works in the buffers.
const Line = struct {
    gpa: std.mem.Allocator,
    conn: Conn,
    appearance: portal.Appearance = .{},
    /// Something waits for room on the socket (`Follow.listen`).
    waits: bool = false,
    in: [4 << 10]u8 = undefined,
    out: [4 << 10]u8 = undefined,
    scratch: [1 << 10]u8 = undefined,

    fn open(gpa: std.mem.Allocator) error{OutOfMemory}!*Line {
        const l = try gpa.create(Line);
        l.* = .{ .gpa = gpa, .conn = undefined };
        l.conn = .init(l.buffers());
        return l;
    }

    fn buffers(l: *Line) conn_file.Buffers {
        return .{ .in = &l.in, .out = &l.out, .scratch = &l.scratch };
    }

    fn close(l: *Line) void {
        l.conn.close();
        l.gpa.destroy(l);
    }

    fn hear(l: *Line) conn_file.Error!void {
        // The app's loop may wake us for nothing, so this reads without having been told that there is something.
        if (l.conn.fd < 0) return;
        while (try l.conn.fill()) while (try l.conn.next()) |m| {
            _ = l.appearance.handle(&l.conn, &m);
        };
        try l.conn.flush();
    }
};

/// What a `kdeglobals` says.
pub const Said = struct {
    /// Null: it names no colour, or none that can be read.
    dark: ?bool = null,
    /// Nothing moves.
    still: bool = false,
};

/// The settings of one of KDE's files, in order.
const Settings = struct {
    lines: std.mem.TokenIterator(u8, .scalar),
    section: []const u8 = "",

    const One = struct { section: []const u8, key: []const u8, value: []const u8 };

    fn of(words: []const u8) Settings {
        return .{ .lines = std.mem.tokenizeScalar(u8, words, '\n') };
    }

    fn next(s: *Settings) ?One {
        while (s.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') {
                s.section = line[1 .. line.len - 1];
                continue;
            }
            const key, const value = std.mem.cutScalar(u8, line, '=') orelse continue;
            return .{ .section = s.section, .key = std.mem.trim(u8, key, " \t"), .value = std.mem.trim(u8, value, " \t") };
        }
        return null;
    }
};

/// What a `kdeglobals`'s text asks for.
pub fn parse(words: []const u8) Said {
    var l: Said = .{};
    var all: Settings = .of(words);
    while (all.next()) |s| {
        if (std.mem.eql(u8, s.section, "Colors:Window") and std.mem.eql(u8, s.key, "BackgroundNormal")) l.dark = isDark(s.value);
        if (std.mem.eql(u8, s.section, "KDE") and std.mem.eql(u8, s.key, "AnimationDurationFactor")) l.still = (std.fmt.parseFloat(f32, s.value) catch 1) == 0;
    }
    return l;
}

/// Where a `kwinrc`'s text has the buttons of windows, as GNOME would write it. Null: nobody has moved them, which is minimize, maximize,
/// close at the right. KDE has a letter for each; those zui has no button for are left out.
pub fn kdeButtons(words: []const u8) ?portal.Words {
    var left: ?[]const u8 = null;
    var right: ?[]const u8 = null;
    var all: Settings = .of(words);
    while (all.next()) |s| if (std.mem.eql(u8, s.section, "org.kde.kdecoration2")) {
        if (std.mem.eql(u8, s.key, "ButtonsOnLeft")) left = s.value;
        if (std.mem.eql(u8, s.key, "ButtonsOnRight")) right = s.value;
    };
    if (left == null and right == null) return null;
    var buf: [portal.Words.most]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // Only one side is written where the other is as it comes.
    for ([_][]const u8{ left orelse "MS", right orelse "HIAX" }, 0..) |letters, i| {
        if (i == 1) w.writeByte(':') catch {};
        for (letters) |c| w.writeAll(switch (c) {
            'I' => "minimize,",
            'A' => "maximize,",
            'X' => "close,",
            else => continue,
        }) catch {};
    }
    return .of(w.buffered());
}

/// Whether "21,21,21" is a dark colour.
fn isDark(value: []const u8) ?bool {
    var parts = std.mem.splitScalar(u8, value, ',');
    // WCAG's relative luminance: below the middle grey's is dark.
    var l: f32 = 0;
    for ([3]f32{ 0.2126, 0.7152, 0.0722 }) |w| {
        const n = std.fmt.parseInt(u8, std.mem.trim(u8, parts.next() orelse return null, " "), 10) catch return null;
        const c = @as(f32, @floatFromInt(n)) / 255;
        l += w * (if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4));
    }
    return l < 0.18;
}

test "kdeglobals says dark or light, and still" {
    const eq = std.testing.expectEqual;
    try eq(Said{ .dark = true }, parse("[General]\nfont=Inter,10\n\n[Colors:Window]\nBackgroundAlternate=250,250,250\nBackgroundNormal=21,21,21\n"));
    try eq(Said{ .dark = false }, parse("[Colors:Window]\r\nBackgroundNormal = 239,240,241\r\n"));
    // Only the window's own; a value it can't read, or none: nothing said.
    try eq(Said{}, parse("[Colors:View]\nBackgroundNormal=255,255,255\n"));
    try eq(Said{}, parse("[Colors:Window]\nBackgroundNormal=212,oops,4\n"));
    try eq(Said{}, parse(""));
    try eq(Said{ .still = true }, parse("[KDE]\nAnimationDurationFactor=0\n"));
    try eq(Said{}, parse("[KDE]\nAnimationDurationFactor=0.5\n"));
}

test "KDE's letters for the buttons of windows" {
    const say_ = struct {
        fn it(want: ?[]const u8, words: []const u8) !void {
            const got = kdeButtons(words);
            if (want) |w| try std.testing.expectEqualStrings(w, got.?.slice()) else try std.testing.expect(got == null);
        }
    }.it;
    try say_("close,minimize,maximize,:", "[org.kde.kdecoration2]\nButtonsOnLeft=XIA\nButtonsOnRight=\n");
    try say_(":close,", "[org.kde.kdecoration2]\nButtonsOnRight=_X\n");
    try say_("close,:minimize,maximize,close,", "[org.kde.kdecoration2]\nButtonsOnLeft=X\n");
    try say_(null, "[org.kde.kdecoration2]\nBorderSize=None\n[Other]\nButtonsOnLeft=X\n");
    try say_(null, "");
}

test "kdeglobals is followed as it is replaced, changed and deleted" {
    const testing_dir = os.private_file.testing_dir;
    const dir = try testing_dir.make("zui-look");
    defer testing_dir.removeTree(dir.slice()) catch {};
    const path = try sys.Path.join(&.{ dir.slice(), file_name });
    const replace = os.private_file.replace;
    var f: Follow = .in(dir, true);
    defer f.deinit();
    try std.testing.expect(f.fd >= 0 and f.now.dark and !f.ours);
    f.settle(limit_ns);
    try replace(path.slice(), "[Colors:Window]\nBackgroundNormal=239,240,241\n");
    try std.testing.expect(f.again() and !f.now.dark);
    try std.testing.expect(!f.again());
    // The key goes: dark, as without the file.
    try replace(path.slice(), "[General]\n");
    try std.testing.expect(f.again() and f.now.dark);
    try replace(path.slice(), "[Colors:Window]\nBackgroundNormal=239,240,241\n");
    try std.testing.expect(f.again() and !f.now.dark);
    try sys.unlink(path.z());
    try std.testing.expect(f.again() and f.now.dark);
    // The buttons of windows, in the file beside it.
    try std.testing.expect(f.now.buttons == null);
    const windows = try sys.Path.join(&.{ dir.slice(), windows_file });
    try replace(windows.slice(), "[org.kde.kdecoration2]\nButtonsOnLeft=X\nButtonsOnRight=IA\n");
    try std.testing.expect(f.again());
    try std.testing.expectEqualStrings("close,:minimize,maximize,", f.now.buttons.?.slice());
}

/// A desktop with a setting that only its own apps know.
const example: portal.Own = .{ .desktop = "Example", .namespace = "org.example.appearance", .key = "colors" };

const fake_bus = @import("testing.zig");
var fake: fake_bus.FakeBus = .{};

/// Answers what the app has asked so far as a portal with a setting of its own does, and nothing else.
fn answer(light: bool, numbers: []const u32) !void {
    while (try fake.pending()) {
        const m = try fake.receive();
        if (fake.serveBus(&m)) continue;
        try std.testing.expect(m.is(portal.settings_interface, "ReadOne"));
        var r = m.body();
        const space = try r.string();
        const key = try r.string();
        var w = fake.replyFrom(":1.20", &m, "v");
        if (std.mem.eql(u8, key, "colors")) {
            try std.testing.expectEqualStrings(example.namespace, space);
            portal.Numbers.write(&w, numbers);
        } else if (std.mem.eql(u8, key, "accent-color")) {
            fake.failFrom(":1.20", &m, portal.not_found, "");
            continue;
        } else {
            w.variant("u");
            w.uint32(if (std.mem.eql(u8, key, "color-scheme")) (if (light) 2 else 1) else 0);
        }
        fake.send(&w);
    }
}

test "a desktop's own setting is there before the first frame, is followed, and survives the bus" {
    const eq = std.testing.expectEqual;
    fake = .{};
    fake.setOwner(portal.portal_name, ":1.20");
    const line: *Line = try .open(std.testing.allocator);
    try fake.start(&line.conn, line.buffers());
    var f: Follow = .{ .ours = true };
    defer f.deinit();
    line.appearance.asks = example;
    f.take(line);
    const pond = [_]u32{ 0x2a679f, 0xffffff, 0x2a679f };
    try answer(true, &pond);
    f.settle(std.time.ns_per_s);
    try std.testing.expect(f.ours and !f.now.dark);
    try std.testing.expectEqualSlices(u32, &pond, f.now.own.slice());

    // Somebody chooses another colour, and dark.
    const pink = [_]u32{ 0xff7ab8, 0xffffff, 0x2a679f };
    var s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
    s.string(example.namespace);
    s.string(example.key);
    portal.Numbers.write(&s, &pink);
    fake.send(&s);
    try std.testing.expect(f.again() and !f.now.dark);
    try std.testing.expectEqualSlices(u32, &pink, f.now.own.slice());
    s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
    s.string(portal.appearance_namespace);
    s.string("color-scheme");
    s.variant("u");
    s.uint32(1);
    fake.send(&s);
    try std.testing.expect(f.again() and f.now.dark);
    try std.testing.expectEqualSlices(u32, &pink, f.now.own.slice());
    try std.testing.expect(!f.again());

    // More than are kept: the first of them. Another kind of value, or another namespace: nothing.
    var many: [40]u32 = undefined;
    for (&many, 0..) |*v, k| v.* = @intCast(k);
    for ([_][]const u8{ "org.example.other", example.namespace, example.namespace }, 0..) |space, i| {
        s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(space);
        s.string(example.key);
        if (i == 1) {
            s.variant("u");
            s.uint32(7);
        } else portal.Numbers.write(&s, &many);
        fake.send(&s);
        try eq(i == 2, f.again());
    }
    try std.testing.expectEqualSlices(u32, many[0..portal.Numbers.most], f.now.own.slice());

    // The bus goes: the look stays, and the loop is woken once, not for ever.
    sys.close(fake.fd);
    fake.fd = -1;
    var fds = [_]linux.pollfd{.{ .fd = f.fd, .events = linux.POLL.IN, .revents = 0 }};
    try sys.poll(&fds, std.time.ns_per_s);
    try std.testing.expect(fds[0].revents != 0);
    try std.testing.expect(!f.again());
    try eq(portal.Numbers.most, f.now.own.len);
    try sys.poll(&fds, 20 * std.time.ns_per_ms);
    try eq(@as(i16, 0), fds[0].revents);
}

/// Another desktop's portal says `value` for `key`, as an answer or as news.
fn say(w: *@import("wire.zig").Writer, value: u32) void {
    w.variant("u");
    w.uint32(value);
    fake.send(w);
}

test "GNOME and the others are asked over the portal too: light unless they say dark, less motion, more contrast" {
    const eq = std.testing.expectEqual;
    fake = .{};
    fake.setOwner(portal.portal_name, ":1.20");
    const line: *Line = try .open(std.testing.allocator);
    try fake.start(&line.conn, line.buffers());
    var f: Follow = .{};
    defer f.deinit();
    line.appearance.asks_buttons = true;
    f.take(line);
    try eq(Look{}, f.now);
    var asked: usize = 0;
    while (try fake.pending()) {
        const m = try fake.receive();
        if (fake.serveBus(&m)) continue;
        asked += 1;
        var r = m.body();
        const space = try r.string();
        const key = try r.string();
        if (std.mem.eql(u8, key, "button-layout")) {
            try std.testing.expectEqualStrings(portal.gnome_windows_namespace, space);
            fake.failFrom(":1.20", &m, portal.not_found, "");
            continue;
        }
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, key, "enable-animations") or std.mem.eql(u8, key, "gtk-enable-primary-paste")) portal.gnome_namespace else portal.appearance_namespace, space);
        if (std.mem.eql(u8, key, "accent-color") or std.mem.eql(u8, key, "enable-animations")) {
            fake.failFrom(":1.20", &m, portal.not_found, "");
            continue;
        }
        var w = fake.replyFrom(":1.20", &m, "v");
        if (std.mem.eql(u8, key, "gtk-enable-primary-paste")) {
            w.variant("b");
            w.boolean(true);
            fake.send(&w);
        } else say(&w, 0);
    }
    try eq(7, asked);
    f.settle(std.time.ns_per_s);
    try eq(Look{ .dark = false }, f.now);
    for ([_]struct { []const u8, u32, Look }{
        .{ "color-scheme", 1, .{} },
        .{ "reduced-motion", 1, .{ .still = true } },
        .{ "contrast", 1, .{ .still = true, .strong = true } },
        .{ "color-scheme", 2, .{ .dark = false, .still = true, .strong = true } },
        // What nobody has named yet is no wish.
        .{ "reduced-motion", 7, .{ .dark = false, .strong = true } },
    }) |case| {
        var s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(portal.appearance_namespace);
        s.string(case[0]);
        say(&s, case[1]);
        try std.testing.expect(f.again());
        try eq(case[2], f.now);
    }
    // The middle button, while the app runs.
    for ([_]bool{ false, true }) |on| {
        var s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(portal.gnome_namespace);
        s.string("gtk-enable-primary-paste");
        s.variant("b");
        s.boolean(on);
        fake.send(&s);
        try std.testing.expect(f.again());
        try eq(on, f.now.middle_paste);
    }
    // And which buttons windows have.
    for ([_][]const u8{ "appmenu:close", "close,minimize,maximize:" }) |layout| {
        var s = fake.signal(":1.20", portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(portal.gnome_windows_namespace);
        s.string("button-layout");
        s.variant("s");
        s.string(layout);
        fake.send(&s);
        try std.testing.expect(f.again());
        try std.testing.expectEqualStrings(layout, f.now.buttons.?.slice());
        try std.testing.expect(!f.again());
    }
}

test "without a bus the app's own desktop counts as dark, and nothing waits" {
    const block = [_:null]?[*:0]const u8{ "XDG_CURRENT_DESKTOP=Example", "DBUS_SESSION_BUS_ADDRESS=unix:path=/nowhere" };
    var f: Follow = .init(std.testing.allocator, .{ .block = &block }, .{ .own = example });
    defer f.deinit();
    f.settle(std.time.ns_per_s);
    try std.testing.expect(f.ours and f.fd == -1 and f.now.dark and f.now.own.len == 0);
}

test "KDE is asked in its file, and so is any desktop without a bus" {
    const testing_dir = os.private_file.testing_dir;
    const dir = try testing_dir.make("zui-look");
    defer testing_dir.removeTree(dir.slice()) catch {};
    const path = try sys.Path.join(&.{ dir.slice(), file_name });
    try os.private_file.replace(path.slice(), "[Colors:Window]\nBackgroundNormal=239,240,241\n[KDE]\nAnimationDurationFactor=0\n");
    var buf: [300]u8 = undefined;
    const config = try std.fmt.bufPrintSentinel(&buf, "XDG_CONFIG_HOME={s}", .{dir.slice()}, 0);
    for ([_][*:0]const u8{ "XDG_CURRENT_DESKTOP=KDE", "XDG_CURRENT_DESKTOP=GNOME", "XDG_CURRENT_DESKTOP=" }) |desktop| {
        const block = [_:null]?[*:0]const u8{ desktop, "DBUS_SESSION_BUS_ADDRESS=unix:path=/nowhere", config };
        var f: Follow = .init(std.testing.allocator, .{ .block = &block }, .{});
        defer f.deinit();
        try std.testing.expectEqual(Look{ .dark = false, .still = true }, f.now);
        try std.testing.expect(f.line == null and f.fd >= 0);
    }
}

test "a KDE whose file names no colour is asked over the portal" {
    const testing_dir = os.private_file.testing_dir;
    const dir = try testing_dir.make("zui-look");
    defer testing_dir.removeTree(dir.slice()) catch {};
    const path = try sys.Path.join(&.{ dir.slice(), file_name });
    // A bus that only takes the connection.
    const bus_path = try sys.Path.join(&.{ dir.slice(), "bus" });
    var at: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(at.path[0..bus_path.slice().len], bus_path.slice());
    const ear: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(ear);
    _ = try sys.check(linux.bind(ear, @ptrCast(&at), @sizeOf(linux.sockaddr.un)));
    _ = try sys.check(linux.listen(ear, 4));
    var buf: [2][300]u8 = undefined;
    const block = [_:null]?[*:0]const u8{
        "XDG_CURRENT_DESKTOP=KDE",
        try std.fmt.bufPrintSentinel(&buf[0], "XDG_CONFIG_HOME={s}", .{dir.slice()}, 0),
        try std.fmt.bufPrintSentinel(&buf[1], "DBUS_SESSION_BUS_ADDRESS=unix:path={s}", .{bus_path.slice()}, 0),
    };
    for ([_]?[]const u8{ null, "[General]\n", "[Colors:Window]\nBackgroundNormal=239,240,241\n" }, [_]bool{ true, true, false }) |words, asked| {
        if (words) |w| try os.private_file.replace(path.slice(), w);
        var f: Follow = .init(std.testing.allocator, .{ .block = &block }, .{});
        defer f.deinit();
        try std.testing.expectEqual(asked, f.line != null);
        try std.testing.expectEqual(asked, f.now.dark);
    }
}

test "questions that had to wait for a full socket go out as soon as there is room" {
    fake = .{};
    const line: *Line = try .open(std.testing.allocator);
    try fake.start(&line.conn, line.buffers());
    defer sys.close(fake.fd);
    var buf: [4096]u8 = @splat(0);
    while (sys.write(line.conn.fd, &buf)) |_| {} else |err| try std.testing.expectEqual(error.WouldBlock, err);
    var f: Follow = .{ .ours = true };
    defer f.deinit();
    f.take(line);
    try std.testing.expect(line.conn.wantsWrite());
    // The bus reads on. It says nothing itself: only the room wakes the app.
    try sys.setNonblocking(fake.fd, true);
    while (sys.read(fake.fd, &buf)) |n| try std.testing.expect(n > 0) else |err| try std.testing.expectEqual(error.WouldBlock, err);
    var fds = [_]linux.pollfd{.{ .fd = f.fd, .events = linux.POLL.IN, .revents = 0 }};
    try sys.poll(&fds, 10 * std.time.ns_per_ms);
    try std.testing.expect(fds[0].revents & linux.POLL.IN != 0);
    _ = f.again();
    try std.testing.expect(!line.conn.wantsWrite());
    // Room alone is no news after that: the app sleeps.
    fds[0].revents = 0;
    try sys.poll(&fds, 0);
    try std.testing.expectEqual(0, fds[0].revents);
}
