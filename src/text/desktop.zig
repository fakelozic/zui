//! The desktop's own fonts: the ones KDE's settings name (`font=` for text and `fixed=` for
//! monospace, in `kdeglobals`), found with fontconfig's `fc-match` and mapped read-only, so
//! nothing is embedded and the pages are shared with every other program using the same file.
//!
//! **What KDE's settings are.** KConfig reads `kdeglobals` from every folder of `$XDG_CONFIG_DIRS`
//! and then from `$XDG_CONFIG_HOME`, a later file's key replacing an earlier one's. A person who
//! never changed a font has no key in their own file; the distribution's file has it (Fedora:
//! Noto Sans and Noto Sans Mono). With no key anywhere, Plasma itself uses Noto Sans and Hack
//! (plasma-integration's defaults), so this does too when `$XDG_CURRENT_DESKTOP` says KDE. On
//! another desktop it asks fontconfig for `sans-serif` and `monospace`.
//!
//! **Time.** `fc-match` takes about 10 ms, nearly all of it its own start-up, so the lookups all
//! run at once, one for each face. They share one limit (`limit_ns`): a hung `fc-match` must not
//! keep a window from opening. One that is late is left running, not killed. It may be rebuilding
//! fontconfig's cache, and one killed part-way never finishes it: with no cache a rebuild took
//! 2.5 s here, and killed at 0.5 s it stopped at the same folder on every run, so every start
//! would be late. Left alone, it writes the cache and the next start is quick. `Loaded.late` has
//! it, to be collected with `Late.reap`.
//!
//! **Kept answers.** The next start doesn't ask again: the answers are kept in the person's cache
//! folder, for every zui app, as long as nothing they came from has changed (kept.zig). Then a
//! `load` takes 0.2 ms.
//!
//! From ryos's tally (roles, display cuts) and folio (the shared limit, families of the app's
//! own); buzz and glance had the same file.
//!
//! Tests and pictures shouldn't use this: embed a face, so they look the same on every machine.

const std = @import("std");
const os = @import("os");
const font_mod = @import("font.zig");
const layout = @import("layout.zig");
const name = @import("name.zig");
const system = @import("system.zig");
const kept_mod = @import("kept.zig");

const sys = os.sys;
const spawn = os.spawn;
const linux = std.os.linux;

/// How long all the lookups of one `load` may take together.
pub const limit_ns: u64 = std.time.ns_per_s;

/// Which of the desktop's two fonts.
pub const Kind = enum {
    /// The text font (KDE's `font=`).
    sans,
    /// The monospace font (KDE's `fixed=`).
    mono,

    /// The name fontconfig answers with whatever the machine has.
    fn generic(k: Kind) []const u8 {
        return switch (k) {
            .sans => "sans-serif",
            .mono => "monospace",
        };
    }
};

/// One face an app wants.
pub const Role = struct {
    /// The desktop's text or monospace font.
    kind: Kind = .sans,
    /// The weight, 100 to 900 as CSS counts; null for the desktop's own.
    weight: ?u16 = null,
    /// The family's display cut if it has one ("Inter Display" for Inter: tighter, for big sizes).
    display: bool = false,
    /// Families to use before the desktop's, the best first: for an app with a font of its own.
    families: []const []const u8 = &.{},
};

/// The most lookups at once: one for each face `Fonts` holds.
const most = layout.Fonts.max_faces;
/// The most of a family name kept.
const max_name = 64;

/// What `load` found.
pub const Loaded = struct {
    names: [most][max_name]u8 = undefined,
    lens: [most]u8 = @splat(0),
    /// Whether some lookup didn't answer in time, so its face is a common file and may not be the
    /// one the desktop would give. An app that only draws with it needs to do nothing; one that
    /// keeps something worked out from the font (a cache, a measured size) shouldn't keep it then.
    unsure: bool = false,
    /// The lookups still running.
    late: Late = .{},

    /// The family role `i` got, as fontconfig names it ("Inter"): to show, or to see which of
    /// `Role.families` it was.
    pub fn family(l: *const Loaded, i: usize) []const u8 {
        return l.names[i][0..l.lens[i]];
    }

    fn setName(l: *Loaded, i: usize, text: []const u8) void {
        const n = @min(text.len, max_name);
        @memcpy(l.names[i][0..n], text[0..n]);
        l.lens[i] = @intCast(n);
    }
};

/// The `fc-match` runs that didn't finish in time, still running.
pub const Late = struct {
    pids: [most]linux.pid_t = undefined,
    count: u8 = 0,

    fn add(l: *Late, pid: linux.pid_t) void {
        l.pids[l.count] = pid;
        l.count += 1;
    }

    /// Collects the ones that have finished, without waiting; true when none is left. Call it now
    /// and then, or never: one that isn't collected is a zombie until the app exits, which costs
    /// a process id and nothing else.
    pub fn reap(l: *Late) bool {
        var kept: u8 = 0;
        for (l.pids[0..l.count]) |pid| {
            const running = if (spawn.tryWait(pid)) |exit| exit == null else |_| false;
            if (!running) continue;
            l.pids[kept] = pid;
            kept += 1;
        }
        l.count = kept;
        return kept == 0;
    }
};

/// What `load` can fail with.
pub const Error = font_mod.Error || error{
    /// Nothing was found, not even a common file.
    NoFont,
    /// `fonts` has no room for every role.
    TooManyFaces,
};

/// Adds one face per role to `fonts`, in that order, from the desktop's fonts. A variable font is
/// set to the role's weight; of a family with a file per weight, the nearest file is taken. The
/// files stay mapped for the rest of the run, as `fonts` points into them. A role whose lookup
/// finds nothing usable gets a common file from the usual folders. `limit` is usually `limit_ns`.
pub fn load(fonts: *layout.Fonts, env: sys.Environ, roles: []const Role, limit: u64) Error!Loaded {
    var kept: kept_mod.Kept = undefined;
    kept.open(env, sys.wallNs());
    return loadWith(&kept, fonts, env, roles, limit);
}

fn loadWith(kept: *const kept_mod.Kept, fonts: *layout.Fonts, env: sys.Environ, roles: []const Role, limit: u64) Error!Loaded {
    if (roles.len > most - fonts.count) return error.TooManyFaces;
    const deadline = sys.monoNs() +| limit;
    const settings: Settings = .read(env);
    var asks: [most]Ask = undefined;
    var questions: [most]u64 = undefined;
    var known: [most]?Found = undefined;
    for (roles, asks[0..roles.len], questions[0..roles.len], known[0..roles.len]) |r, *a, *q, *k| {
        a.* = .{};
        k.* = null;
        var buf: [1024]u8 = undefined;
        const pat = pattern(r, &settings, &buf) orelse continue;
        q.* = kept.question(pat);
        k.* = recall(kept, q.*, .letters);
        if (k.* == null) a.* = .start(env, pat);
    }
    var loaded: Loaded = .{};
    // Every one is finished before any error is returned: an answer left unread would leave its
    // pipe open and its process uncollected.
    var found: [most]?Found = undefined;
    var room: [2 * linux.PATH_MAX]u8 = undefined;
    var paths: std.Io.Writer = .fixed(&room);
    for (asks[0..roles.len], known[0..roles.len], found[0..roles.len]) |a, k, *f| f.* = k orelse a.finish(.letters, deadline, &loaded, &paths);
    remember(kept, questions[0..roles.len], known[0..roles.len], found[0..roles.len]);
    for (roles, found[0..roles.len], 0..) |r, f, i| {
        errdefer for (found[i + 1 .. roles.len]) |rest| if (rest) |g| g.mapped.unmap();
        const got = f orelse fallback(r.kind) orelse return error.NoFont;
        errdefer got.mapped.unmap();
        try add(fonts, got.mapped.data, got.index, r.weight orelse settings.of(r.kind).weight);
        loaded.setName(i, got.family());
    }
    return loaded;
}

var emoji_font: layout.EmojiFont = .{ .data = null, .ask = findEmoji };
var emoji_environ: sys.Environ = .empty;

/// The desktop's emoji font, for `Fonts.emoji`: the one fontconfig answers `emoji` with, or else a
/// colour font from the usual folders. There is one for the whole program.
///
/// ```zig
/// fonts.emoji = text.desktop.emoji(environ);
/// ```
///
/// This looks for nothing yet. The first emoji does: some 10 ms for the first zui app to ask, and less
/// than one for the others, as the answer is kept with those of `load`. Without a font that can be used
/// (see docs/concepts/text.md) emoji stay what they are without one. `environ` must last as long as the
/// program, as the one from `main` does.
pub fn emoji(environ: sys.Environ) *layout.EmojiFont {
    emoji_font.lock.lock();
    defer emoji_font.lock.unlock();
    if (emoji_font.state.load(.monotonic) == .unread) emoji_environ = environ;
    return &emoji_font;
}

/// The longest the first emoji waits for fontconfig: a line of text is being laid out meanwhile.
const emoji_limit_ns = 300 * std.time.ns_per_ms;

fn findEmoji() ?[]const u8 {
    var kept: kept_mod.Kept = undefined;
    kept.open(emoji_environ, sys.wallNs());
    return findEmojiWith(&kept, emoji_environ, emoji_limit_ns, &system.color);
}

fn findEmojiWith(kept: *const kept_mod.Kept, env: sys.Environ, limit: u64, common: []const [*:0]const u8) ?[]const u8 {
    // The generic family alone: the desktop's settings name no emoji font.
    const pat = "emoji";
    const question = kept.question(pat);
    var found: ?Found = recall(kept, question, .pictures);
    if (found == null) {
        var loaded: Loaded = .{};
        var room: [linux.PATH_MAX + 1]u8 = undefined;
        var paths: std.Io.Writer = .fixed(&room);
        found = Ask.start(env, pat).finish(.pictures, sys.monoNs() + limit, &loaded, &paths);
        // Kept also when its pictures are of a kind this can't draw, so that it isn't asked for each time.
        remember(kept, &.{question}, &.{null}, &.{found});
        for (loaded.late.pids[0..loaded.late.count]) |pid| collect(pid);
    }
    if (found) |f| {
        if (f.index == 0 and layout.EmojiFont.usable(f.mapped.data)) return f.mapped.data;
        f.mapped.unmap();
    }
    for (common) |path| {
        const mapped = system.map(path) orelse continue;
        if (layout.EmojiFont.usable(mapped.data)) return mapped.data;
        mapped.unmap();
    }
    return null;
}

/// Collects a late `fc-match` when it ends, on a thread of its own that only waits: nobody asks for the emoji font
/// again, so nobody else would.
fn collect(pid: linux.pid_t) void {
    const wait = struct {
        fn wait(p: linux.pid_t) void {
            _ = spawn.wait(p) catch {};
        }
    }.wait;
    (std.Thread.spawn(.{}, wait, .{pid}) catch return).detach();
}

/// The font a kept answer names, if its file is still the one it was.
fn recall(kept: *const kept_mod.Kept, question: u64, wanted: Wanted) ?Found {
    const a = kept.find(question) orelse return null;
    const path = sys.Path.from(a.path) catch return null;
    if (kept_mod.versionOf(path.z()) != a.version) return null;
    var found: Found = .of(mapFont(path.z(), a.index, wanted) orelse return null, a.family);
    found.index = a.index;
    return found;
}

/// Keeps the answers that were asked for and came.
fn remember(kept: *const kept_mod.Kept, questions: []const u64, known: []const ?Found, found: []const ?Found) void {
    var fresh: [most]kept_mod.Answer = undefined;
    var n: usize = 0;
    next: for (questions, known, found) |q, k, *f| {
        if (k != null or f.* == null) continue;
        // Two roles may ask the same.
        for (fresh[0..n]) |a| if (a.question == q) continue :next;
        const got = &f.*.?;
        const path = got.path orelse continue;
        const version = kept_mod.versionOf(path) orelse continue;
        fresh[n] = .{ .question = q, .path = path, .index = got.index, .family = got.family(), .version = version };
        n += 1;
    }
    if (n > 0) kept.add(fresh[0..n]);
}

/// A face from a mapped file: a variable font at the asked weight, a static one as it is. A collection
/// has a face for each weight, and fontconfig named the one.
fn add(fonts: *layout.Fonts, data: []const u8, index: u16, weight: u16) !void {
    if (index > 0) {
        _ = try fonts.addFace(data, index);
        return;
    }
    if (fonts.addVariable(data, &.{.wght(@floatFromInt(weight))})) |_| return else |_| {}
    _ = try fonts.add(data);
}

/// A family and a weight (100 to 900, as CSS and OpenType count).
pub const Want = struct {
    /// The family's name; empty when the settings don't name one.
    family: []const u8 = "",
    /// The weight.
    weight: u16 = 400,
};

/// The fonts the desktop's settings name.
pub const Settings = struct {
    /// The families' names, by `Kind`.
    names: [2][max_name]u8 = undefined,
    /// How long each name is; 0 when the settings don't have one.
    lens: [2]u8 = @splat(0),
    /// The weights, by `Kind`.
    weights: [2]u16 = @splat(400),

    /// KDE's choices from every `kdeglobals`, as the top of this file says.
    pub fn read(env: sys.Environ) Settings {
        var s: Settings = .{};
        if (env.onDesktop("KDE")) {
            s.set(.sans, .{ .family = "Noto Sans" });
            s.set(.mono, .{ .family = "Hack" });
        }
        // The first folder of the list counts most, so the last is read first.
        const dirs = env.get("XDG_CONFIG_DIRS") orelse "";
        var it = std.mem.splitBackwardsScalar(u8, if (dirs.len > 0) dirs else "/etc/xdg", ':');
        while (it.next()) |dir| if (dir.len > 0 and dir[0] == '/') s.readFile(&.{ dir, "kdeglobals" });
        if (env.folder("XDG_CONFIG_HOME")) |dir| {
            s.readFile(&.{ dir, "kdeglobals" });
        } else if (env.folder("HOME")) |home| s.readFile(&.{ home, ".config/kdeglobals" });
        return s;
    }

    /// The font of `kind`. Its name points into `s`.
    pub fn of(s: *const Settings, kind: Kind) Want {
        const i = @backingInt(kind);
        return .{ .family = s.names[i][0..s.lens[i]], .weight = s.weights[i] };
    }

    /// Makes `want` the font of `kind`. A name too long to keep changes nothing.
    fn set(s: *Settings, kind: Kind, want: Want) void {
        if (want.family.len > max_name) return;
        const i = @backingInt(kind);
        @memcpy(s.names[i][0..want.family.len], want.family);
        s.lens[i] = @intCast(want.family.len);
        s.weights[i] = want.weight;
    }

    fn readFile(s: *Settings, parts: []const []const u8) void {
        const path = sys.Path.join(parts) catch return;
        // `[General]` is near the top, and the whole file is a few KB.
        var buf: [64 * 1024]u8 = undefined;
        s.apply(readWhole(path.z(), &buf));
    }

    /// Takes the `font=` and `fixed=` keys of the `[General]` group in `config`, a `kdeglobals`
    /// file's text; a key that isn't there, or can't be read, leaves what was.
    pub fn apply(s: *Settings, config: []const u8) void {
        var in_general = false;
        var lines = std.mem.splitScalar(u8, config, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                in_general = std.mem.eql(u8, line, "[General]");
                continue;
            }
            if (!in_general) continue;
            const eq = std.mem.findScalar(u8, line, '=') orelse continue;
            // A key may carry flags, as in `font[$e]=`. `font[de]=` is for one language, which a font never is.
            var key = std.mem.trim(u8, line[0..eq], " \t");
            if (std.mem.find(u8, key, "[$")) |b| key = key[0..b];
            const kind: Kind = if (std.mem.eql(u8, key, "font")) .sans else if (std.mem.eql(u8, key, "fixed")) .mono else continue;
            s.set(kind, qtFont(line[eq + 1 ..]) orelse continue);
        }
    }
};

/// As much of the file as `buf` holds; empty when it can't be read.
fn readWhole(path: [*:0]const u8, buf: []u8) []const u8 {
    // Not blocking: a pipe put in the file's place must not hold the app up.
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return "";
    defer sys.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = sys.read(fd, buf[len..]) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return "",
        };
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

/// A font as Qt writes it: `Family,size,pixels,hint,weight,...`. Qt 6 counts the weight 1 to
/// 1000 as CSS does and writes 16 fields or more; Qt 5 counted it 0 to 99 (50 regular, 75 bold)
/// in 10 or 11 fields.
fn qtFont(value: []const u8) ?Want {
    var fields = std.mem.splitScalar(u8, value, ',');
    const family = std.mem.trim(u8, fields.next() orelse return null, " \t");
    if (family.len == 0) return null;
    var count: usize = 1;
    var raw_weight: ?u16 = null;
    while (fields.next()) |field| : (count += 1) {
        if (count == 4) raw_weight = std.fmt.parseInt(u16, std.mem.trim(u8, field, " "), 10) catch null;
    }
    var want: Want = .{ .family = family };
    if (raw_weight) |w| want.weight = if (count >= 16) std.math.clamp(w, 100, 900) else qt5Weight(w);
    return want;
}

/// Qt 5's weights (QFont::Weight before Qt 6) to CSS's.
fn qt5Weight(w: u16) u16 {
    const steps = [_][2]u16{ .{ 0, 100 }, .{ 12, 200 }, .{ 25, 300 }, .{ 50, 400 }, .{ 57, 500 }, .{ 63, 600 }, .{ 75, 700 }, .{ 81, 800 }, .{ 87, 900 } };
    var best = steps[0];
    for (steps) |s| {
        if (@abs(@as(i32, s[0]) - w) < @abs(@as(i32, best[0]) - w)) best = s;
    }
    return best[1];
}

/// fontconfig's name for a weight, for a pattern.
fn weightName(w: u16) []const u8 {
    return switch (w) {
        0...149 => "thin",
        150...249 => "extralight",
        250...349 => "light",
        350...449 => "regular",
        450...549 => "medium",
        550...649 => "semibold",
        650...749 => "bold",
        750...849 => "extrabold",
        else => "black",
    };
}

/// What to ask fontconfig for: the role's own families, the desktop's (its display cut first, if
/// asked for) and the generic name, in that order, and the weight. fontconfig takes the first
/// family it has, so one question does for all of them. Null when it doesn't fit.
fn pattern(r: Role, settings: *const Settings, buf: []u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const want = settings.of(r.kind);
    writePattern(&w, r, want) catch return null;
    w.writeByte(0) catch return null;
    const out = w.buffered();
    return out[0 .. out.len - 1 :0];
}

fn writePattern(w: *std.Io.Writer, r: Role, want: Want) std.Io.Writer.Error!void {
    for (r.families) |f| {
        try writeName(w, f);
        try w.writeByte(',');
    }
    if (want.family.len > 0) {
        if (r.display) {
            try writeName(w, want.family);
            try w.writeAll(" Display,");
        }
        try writeName(w, want.family);
        try w.writeByte(',');
    }
    try w.print("{s}:weight={s}", .{ r.kind.generic(), weightName(r.weight orelse want.weight) });
}

/// A family with fontconfig's special characters escaped.
fn writeName(w: *std.Io.Writer, family: []const u8) std.Io.Writer.Error!void {
    for (family) |c| {
        if (c == '\\' or c == '-' or c == ':' or c == ',') try w.writeByte('\\');
        try w.writeByte(c);
    }
}

/// A font file, mapped, and its family's name.
const Found = struct {
    mapped: system.Mapped,
    /// Which face of the file: above 0 in a collection.
    index: u16 = 0,
    /// Where it is, for one that was asked for and is to be kept.
    path: ?[:0]const u8 = null,
    name_buf: [max_name]u8 = undefined,
    name_len: u8 = 0,

    fn of(mapped: system.Mapped, text: []const u8) Found {
        var f: Found = .{ .mapped = mapped };
        const n = @min(text.len, max_name);
        @memcpy(f.name_buf[0..n], text[0..n]);
        f.name_len = @intCast(n);
        return f;
    }

    fn family(f: *const Found) []const u8 {
        return f.name_buf[0..f.name_len];
    }
};

/// One `fc-match` under way.
const Ask = struct {
    pid: ?linux.pid_t = null,
    out: sys.fd_t = -1,
    /// Readable once it has exited; -1 where pidfds are refused (a seccomp filter).
    exited: sys.fd_t = -1,

    fn start(env: sys.Environ, pat: [:0]const u8) Ask {
        const program = spawn.onPath(env, "fc-match") orelse return .{};
        var fds: [2]sys.fd_t = undefined;
        _ = sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true })) catch return .{};
        defer sys.close(fds[1]);
        // The face's index and its file: an index above 0 is a face of a collection.
        const pid = spawn.spawn(program.z(), &.{ "fc-match", "-f", "%{index}:%{family[0]}:%{file}", pat }, .{ .environ = env, .stdout = fds[1] }) catch {
            sys.close(fds[0]);
            return .{};
        };
        return .{ .pid = pid, .out = fds[0], .exited = spawn.exitFd(pid) catch -1 };
    }

    /// The file, mapped and parsed, or null. One not done by `deadline` (its answer read and its
    /// exit seen) is left running and put in `loaded.late`. Its path goes to `paths`; without room
    /// there it isn't kept.
    fn finish(a: Ask, wanted: Wanted, deadline: u64, loaded: *Loaded, paths: *std.Io.Writer) ?Found {
        const pid = a.pid orelse return null;
        // The reading end, until there is nothing more to read.
        var out = a.out;
        defer if (out >= 0) sys.close(out);
        defer if (a.exited >= 0) sys.close(a.exited);
        var buf: [4200]u8 = undefined;
        var len: usize = 0;
        const exit: ?spawn.Exit = while (true) {
            const reading = out >= 0;
            // A program started with SIGCHLD ignored (`execve` keeps that) can't wait for its
            // children: the kernel collects them itself. Then the answer alone decides.
            if (!reading) if (spawn.tryWait(pid) catch break null) |e| break e;
            // Past the deadline the poll doesn't wait, but what is already there is still taken:
            // the lookups are read one after another, and a later one has often answered by then.
            const remaining = deadline -| sys.monoNs();
            var fds = [2]linux.pollfd{
                .{ .fd = out, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (reading) -1 else a.exited, .events = linux.POLL.IN, .revents = 0 },
            };
            // Its exit wakes the poll; without a pidfd, a 1 ms poll instead.
            const wait = if (!reading and a.exited < 0) @min(remaining, std.time.ns_per_ms) else remaining;
            sys.poll(&fds, wait) catch return leave(pid, loaded);
            if (reading and fds[0].revents != 0) {
                const n = sys.read(out, buf[len..]) catch |err| switch (err) {
                    error.Interrupted => continue,
                    else => 0,
                };
                len += n;
                // The end, or more than an answer holds: either way, nothing more is read. Closed
                // at once, so a program that goes on writing ends instead of waiting for room.
                if (n == 0 or len == buf.len) {
                    sys.close(out);
                    out = -1;
                }
                continue;
            }
            if (!reading and fds[1].revents != 0) continue;
            if (sys.monoNs() >= deadline) return leave(pid, loaded);
        };
        if (exit) |e| if (!e.success()) return null;
        const line = std.mem.trim(u8, buf[0..len], " \n");
        const index, const rest = std.mem.cutScalar(u8, line, ':') orelse return null;
        // The low half is the face in a collection. The high half names a variable font's instance (its Bold,
        // say); the font is set to the role's weight in any case.
        const face: u16 = @truncate(std.fmt.parseInt(u32, index, 10) catch return null);
        // A family may hold a colon; the path starts at the root.
        const end = std.mem.find(u8, rest, ":/") orelse return null;
        const got = rest[0..end];
        const file = rest[end + 1 ..];
        const path = sys.Path.from(file) catch return null;
        var found: Found = .of(mapFont(path.z(), face, wanted) orelse return null, got);
        found.index = face;
        const at = paths.end;
        if (paths.print("{s}\x00", .{file})) found.path = paths.buffer[at .. paths.end - 1 :0] else |_| paths.end = at;
        return found;
    }

    fn leave(pid: linux.pid_t, loaded: *Loaded) ?Found {
        loaded.late.add(pid);
        loaded.unsure = true;
        return null;
    }
};

/// What a font is looked for: letters need outlines, and pictures may do without.
const Wanted = enum { letters, pictures };

/// The file mapped, if its face `index` is a font that can be read for that.
fn mapFont(path: [*:0]const u8, index: u16, wanted: Wanted) ?system.Mapped {
    const mapped = system.map(path) orelse return null;
    if (font_mod.Font.initFace(mapped.data, index)) |_| return mapped else |_| {}
    if (wanted == .pictures and index == 0 and layout.EmojiFont.usable(mapped.data)) return mapped;
    mapped.unmap();
    return null;
}

/// Without fontconfig: a common file, and for monospace the text font rather than nothing.
fn fallback(kind: Kind) ?Found {
    const found = switch (kind) {
        .sans => system.first(&system.sans),
        .mono => system.first(&system.mono) orelse system.first(&system.sans),
    } orelse return null;
    // Nothing else names the file here.
    var buf: [max_name]u8 = undefined;
    return .of(found.mapped, name.family(found.mapped.data, &buf) orelse kind.generic());
}

const testing = std.testing;
const ms = std.time.ns_per_ms;
const inter_medium = @embedFile("inter_medium");
const inter_bold = @embedFile("inter_bold");

/// A machine of its own: a folder with a fake `fc-match` alone on PATH, two fonts beside it
/// (`R.ttf`, `B.ttf`) and the desktop's configuration folders. In `body` (shell), `$3` is the
/// pattern, `$D` the folder, and `answer` prints a match for the pattern's first family.
const Fake = struct {
    tmp: testing.TmpDir,
    dir_buf: [4096]u8 = undefined,
    dir_len: usize = 0,
    vars: [6][4200]u8 = undefined,
    block: [6:null]?[*:0]const u8 = @splat(null),
    count: usize = 0,

    fn init(f: *Fake, body: []const u8) !void {
        const io = testing.io;
        f.* = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
        errdefer f.tmp.cleanup();
        f.dir_len = try f.tmp.dir.realPath(io, &f.dir_buf);
        try f.tmp.dir.writeFile(io, .{ .sub_path = "R.ttf", .data = inter_medium });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "B.ttf", .data = inter_bold });
        var script_buf: [6000]u8 = undefined;
        const script = try std.fmt.bufPrint(&script_buf,
            \\#!/bin/sh
            \\PATH=/usr/bin:/bin
            \\D='{s}'
            \\answer() {{ case "$3" in *bold) f=B;; *) f=R;; esac; n="${{3%%[,:]*}}"; printf '0:%s:%s' "$n" "$D/$f.ttf"; }}
            \\{s}
            \\
        , .{ f.dir(), body });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "fc-match", .data = script });
        var path_buf: [4200]u8 = undefined;
        const program = try std.fmt.bufPrintSentinel(&path_buf, "{s}/fc-match", .{f.dir()}, 0);
        _ = try sys.check(linux.chmod(program, 0o755));
        try f.setVar("PATH", "");
        try f.setVar("XDG_CONFIG_HOME", "/home");
        try f.setVar("XDG_CONFIG_DIRS", "/none");
    }

    fn dir(f: *const Fake) []const u8 {
        return f.dir_buf[0..f.dir_len];
    }

    /// `name` set to the folder with `rest` after it.
    fn setVar(f: *Fake, key: []const u8, rest: []const u8) !void {
        const text = try std.fmt.bufPrintSentinel(&f.vars[f.count], "{s}={s}{s}", .{ key, f.dir(), rest }, 0);
        f.block[f.count] = text.ptr;
        f.count += 1;
    }

    fn write(f: *Fake, folder: []const u8, text: []const u8) !void {
        try f.tmp.dir.createDirPath(testing.io, folder);
        var buf: [64]u8 = undefined;
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/kdeglobals", .{folder}), .data = text });
    }

    fn env(f: *const Fake) sys.Environ {
        return .{ .block = &f.block };
    }

    fn deinit(f: *Fake) void {
        f.tmp.cleanup();
    }

    /// How many mappings of `file` in the folder this process has.
    fn mappings(f: *const Fake, file: []const u8) !usize {
        var buf: [256 * 1024]u8 = undefined;
        const maps = readWhole("/proc/self/maps", &buf);
        var path_buf: [4200]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ f.dir(), file });
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, maps, '\n');
        while (lines.next()) |l| n += @intFromBool(std.mem.endsWith(u8, l, path));
        return n;
    }
};

/// Ends and collects every `fc-match` still running: the tests mustn't leave any.
fn stopAll(late: *Late) void {
    for (late.pids[0..late.count]) |pid| {
        spawn.kill(pid);
        _ = spawn.wait(pid) catch {};
    }
    late.count = 0;
}

fn openFds() !usize {
    var d = try std.Io.Dir.openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

test "KDE's font and fixed keys, Qt 6 and Qt 5 weights, only in [General]" {
    var s: Settings = .{};
    s.apply(
        \\[Colors:View]
        \\font=Wrong,10,-1,5,700,0,0,0,0,0,0,0,0,0,0,1
        \\
        \\[General]
        \\fixed=JetBrainsMono Nerd Font,12,-1,5,400,0,0,0,0,0,0,0,0,0,0,1
        \\font[$e]=Inter,10,-1,5,57,0,0,0,0,0
        \\font[de]=Wrong,10,-1,5,700,0,0,0,0,0
        \\
        \\[KDE]
        \\fixed=Also Wrong,9
    );
    try testing.expectEqualStrings("Inter", s.of(.sans).family);
    try testing.expectEqual(500, s.of(.sans).weight);
    try testing.expectEqualStrings("JetBrainsMono Nerd Font", s.of(.mono).family);
    try testing.expectEqual(400, s.of(.mono).weight);
    // An empty value and a name too long to keep leave what was.
    s.apply("[General]\nfont=\nfixed=" ++ @as([max_name + 1]u8, @splat('x')) ++ ",10\n");
    try testing.expectEqualStrings("Inter", s.of(.sans).family);
    try testing.expectEqualStrings("JetBrainsMono Nerd Font", s.of(.mono).family);
}

test "the settings cascade: the person's file over XDG_CONFIG_DIRS, whose first folder counts most" {
    var f: Fake = undefined;
    try f.init("answer \"$@\"");
    defer f.deinit();
    // No file anywhere, and not KDE: fontconfig decides.
    try testing.expectEqualStrings("", Settings.read(f.env()).of(.sans).family);
    var buf: [9000]u8 = undefined;
    // Undo the default folders for two of our own.
    f.count = 2;
    try f.setVar("XDG_CONFIG_DIRS", try std.fmt.bufPrint(&buf, "/first:relative:{s}/last", .{f.dir()}));
    try f.write("last", "[General]\nfont=Last Sans,10\nfixed=Last Mono,10\n");
    try testing.expectEqualStrings("Last Sans", Settings.read(f.env()).of(.sans).family);
    try f.write("first", "[General]\nfont=First Sans,10\n");
    try testing.expectEqualStrings("First Sans", Settings.read(f.env()).of(.sans).family);
    try testing.expectEqualStrings("Last Mono", Settings.read(f.env()).of(.mono).family);
    try f.write("home", "[General]\nfixed=My Mono,10\n");
    try testing.expectEqualStrings("First Sans", Settings.read(f.env()).of(.sans).family);
    try testing.expectEqualStrings("My Mono", Settings.read(f.env()).of(.mono).family);
}

test "Plasma's own defaults stand when no file names a font, on KDE only" {
    const kde = [_:null]?[*:0]const u8{ "XDG_CURRENT_DESKTOP=KDE", "XDG_CONFIG_DIRS=/nonexistent", "HOME=/nonexistent" };
    const s: Settings = .read(.{ .block = &kde });
    try testing.expectEqualStrings("Noto Sans", s.of(.sans).family);
    try testing.expectEqualStrings("Hack", s.of(.mono).family);
    const gnome = [_:null]?[*:0]const u8{ "XDG_CURRENT_DESKTOP=ubuntu:GNOME", "XDG_CONFIG_DIRS=/nonexistent", "HOME=/nonexistent" };
    try testing.expectEqualStrings("", Settings.read(.{ .block = &gnome }).of(.mono).family);
}

test "a pattern lists the role's families, the display cut, the desktop's and the generic one, escaped" {
    var buf: [256]u8 = undefined;
    var s: Settings = .{};
    try testing.expectEqualStrings("sans-serif:weight=regular", pattern(.{}, &s, &buf).?);
    s.apply("[General]\nfont=A-B:C\\D,10,-1,5,500,0,0,0,0,0,0,0,0,0,0,1\n");
    try testing.expectEqualStrings("A\\-B\\:C\\\\D,sans-serif:weight=medium", pattern(.{}, &s, &buf).?);
    try testing.expectEqualStrings("A\\-B\\:C\\\\D Display,A\\-B\\:C\\\\D,sans-serif:weight=light", pattern(.{ .display = true, .weight = 300 }, &s, &buf).?);
    try testing.expectEqualStrings("JetBrains Mono,Other,monospace:weight=bold", pattern(.{ .kind = .mono, .weight = 700, .families = &.{ "JetBrains Mono", "Other" } }, &s, &buf).?);
    var small: [8]u8 = undefined;
    try testing.expect(pattern(.{}, &s, &small) == null);
}

test "this machine's desktop fonts load, or there are none to load" {
    var fonts: layout.Fonts = .{};
    // Nothing is kept: a test leaves the person's folders alone.
    var loaded = loadWith(&.{}, &fonts, .of(testing.environ), &.{
        .{ .weight = 300, .display = true },
        .{ .weight = 600 },
        .{ .kind = .mono },
    }, limit_ns) catch |err| {
        try testing.expectEqual(error.NoFont, err);
        return;
    };
    defer stopAll(&loaded.late);
    try testing.expectEqual(3, fonts.count);
    for (fonts.faces[0..3], 0..) |f, i| {
        try testing.expect(f.font.glyphIndex('7') != 0);
        try testing.expect(loaded.family(i).len > 0);
    }
}

test "a quick fc-match is used: a face per role, nothing left running, no fd kept" {
    var f: Fake = undefined;
    try f.init("answer \"$@\"");
    defer f.deinit();
    const fds = try openFds();
    var fonts: layout.Fonts = .{};
    const start = sys.monoNs();
    var loaded = try load(&fonts, f.env(), &.{ .{ .families = &.{"Mine"} }, .{ .kind = .mono, .weight = 700 } }, limit_ns);
    try testing.expect(sys.monoNs() - start < limit_ns / 2);
    try testing.expectEqualStrings("Mine", loaded.family(0));
    try testing.expectEqualStrings("monospace", loaded.family(1));
    try testing.expect(!loaded.unsure and loaded.late.reap());
    try testing.expectEqual(2, fonts.count);
    try testing.expectEqualSlices(u8, inter_medium, fonts.faces[0].font.data);
    try testing.expectEqualSlices(u8, inter_bold, fonts.faces[1].font.data);
    try testing.expectEqual(fds, try openFds());
}

test "the second start asks nothing, until a font, the settings or the question changes" {
    var f: Fake = undefined;
    try f.init("echo x >> \"$D/asked\"; answer \"$@\"");
    defer f.deinit();
    try f.setVar("XDG_CACHE_HOME", "/cache");
    const roles = [_]Role{ .{ .families = &.{"Mine"} }, .{ .kind = .mono, .weight = 700 }, .{ .families = &.{"Mine"} } };
    const Try = struct {
        fn asks(fake: *Fake, want: []const Role) !usize {
            fake.tmp.dir.deleteFile(testing.io, "asked") catch {};
            var fonts: layout.Fonts = .{};
            const loaded = try load(&fonts, fake.env(), want, limit_ns);
            try testing.expectEqual(want.len, fonts.count);
            try testing.expect(!loaded.unsure);
            for (want, 0..) |r, i| {
                try testing.expectEqualStrings(if (r.families.len > 0) r.families[0] else r.kind.generic(), loaded.family(i));
                try testing.expectEqualSlices(u8, if (r.weight == 700) inter_bold else inter_medium, fonts.faces[i].font.data);
            }
            var buf: [64]u8 = undefined;
            const got = fake.tmp.dir.readFile(testing.io, "asked", &buf) catch return 0;
            return got.len / 2;
        }
    };
    const fds = try openFds();
    try testing.expectEqual(3, try Try.asks(&f, &roles));
    try testing.expectEqual(0, try Try.asks(&f, &roles));
    try testing.expectEqual(fds, try openFds());
    // Only what isn't known yet is asked, and both are known afterwards.
    try testing.expectEqual(1, try Try.asks(&f, &.{ roles[0], .{ .families = &.{"Other"} } }));
    try testing.expectEqual(0, try Try.asks(&f, &.{ roles[0], .{ .families = &.{"Other"} }, roles[1] }));
    // A font file written anew, the same size.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "B.ttf", .data = inter_bold });
    try testing.expectEqual(1, try Try.asks(&f, &roles));
    try testing.expectEqual(0, try Try.asks(&f, &roles));
    // Another font chosen on the desktop; and back.
    try f.write("home", "[General]\nfixed=My Mono,10\n");
    var fonts: layout.Fonts = .{};
    const loaded = try load(&fonts, f.env(), &roles, limit_ns);
    try testing.expectEqualStrings("My Mono", loaded.family(1));
    // fontconfig wrote its cache: something was installed.
    try f.tmp.dir.createDirPath(testing.io, "cache/fontconfig");
    try f.write("home", "");
    try testing.expectEqual(3, try Try.asks(&f, &roles));
}

test "an answer that was late or no use isn't kept" {
    for ([_][]const u8{ "exec sleep 30", "exit 1", "printf '0:Some:%s' \"$D/fc-match\"" }) |body| {
        var f: Fake = undefined;
        try f.init(body);
        defer f.deinit();
        try f.setVar("XDG_CACHE_HOME", "/cache");
        var fonts: layout.Fonts = .{};
        var loaded = load(&fonts, f.env(), &.{.{}}, 50 * ms) catch |err| {
            try testing.expectEqual(error.NoFont, err);
            continue;
        };
        defer stopAll(&loaded.late);
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "cache/zui/fonts", .{}));
    }
}

test "started with SIGCHLD ignored, the answers are still used" {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, &ignore, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);
    var f: Fake = undefined;
    try f.init("answer \"$@\"");
    defer f.deinit();
    var fonts: layout.Fonts = .{};
    const loaded = try load(&fonts, f.env(), &.{ .{ .families = &.{"Mine"} }, .{} }, 10 * std.time.ns_per_s);
    try testing.expectEqual(2, fonts.count);
    try testing.expect(!loaded.unsure and loaded.late.count == 0);
    try testing.expectEqualStrings("Mine", loaded.family(0));
    try testing.expectEqualStrings("sans-serif", loaded.family(1));
}

test "a hung fc-match costs the limit and no more, and one that answers but doesn't exit is late too" {
    for ([_][]const u8{ "exec sleep 30", "answer \"$@\"; exec >&-; exec sleep 30" }) |body| {
        var f: Fake = undefined;
        try f.init(body);
        defer f.deinit();
        const fds = try openFds();
        var fonts: layout.Fonts = .{};
        const start = sys.monoNs();
        // Six roles: they share the limit.
        const result = load(&fonts, f.env(), &@as([6]Role, @splat(.{})), 200 * ms);
        const took = sys.monoNs() - start;
        try testing.expect(took >= 200 * ms and took < 600 * ms);
        try testing.expectEqual(fds, try openFds());
        // On a machine with none of the common files there is no font at all.
        var loaded = result catch |err| return testing.expectEqual(error.NoFont, err);
        defer stopAll(&loaded.late);
        try testing.expect(loaded.unsure);
        try testing.expectEqual(6, loaded.late.count);
        try testing.expect(!loaded.late.reap());
        try testing.expectEqual(6, loaded.late.count);
        try testing.expectEqual(6, fonts.count);
        // Nothing asked fontconfig for its name: the file's own is used.
        try testing.expect(loaded.family(0).len > 0);
    }
}

test "a late fc-match is left to finish, as one rebuilding the cache must be, and then reaped" {
    var f: Fake = undefined;
    // As fontconfig writes its cache before it answers.
    try f.init("sleep 0.3; : > \"$D/done.$$\"; answer \"$@\"");
    defer f.deinit();
    var fonts: layout.Fonts = .{};
    var loaded = load(&fonts, f.env(), &.{ .{}, .{ .kind = .mono } }, 100 * ms) catch |err| return testing.expectEqual(error.NoFont, err);
    defer stopAll(&loaded.late);
    try testing.expect(loaded.unsure);
    const until = sys.monoNs() + 5000 * ms;
    while (!loaded.late.reap() and sys.monoNs() < until) sys.sleepNs(10 * ms);
    try testing.expectEqual(0, loaded.late.count);
    var done: usize = 0;
    var it = f.tmp.dir.iterate();
    while (try it.next(testing.io)) |e| done += @intFromBool(std.mem.startsWith(u8, e.name, "done."));
    try testing.expectEqual(2, done);
}

test "without a pidfd, the exit is still seen, and a hung one is still late" {
    var f: Fake = undefined;
    try f.init("case \"$3\" in *bold) exec >&-; exec sleep 30;; *) answer \"$@\";; esac");
    defer f.deinit();
    const s: Settings = .{};
    var pat: [2][64]u8 = undefined;
    var quick = Ask.start(f.env(), pattern(.{}, &s, &pat[0]).?);
    var hung = Ask.start(f.env(), pattern(.{ .weight = 700 }, &s, &pat[1]).?);
    for ([_]*Ask{ &quick, &hung }) |a| {
        try testing.expect(a.exited >= 0);
        sys.close(a.exited);
        a.exited = -1;
    }
    var loaded: Loaded = .{};
    defer stopAll(&loaded.late);
    const deadline = sys.monoNs() + 300 * ms;
    var paths: std.Io.Writer = .fixed(&.{});
    const found = quick.finish(.letters, deadline, &loaded, &paths) orelse return error.TestExpectedFound;
    defer found.mapped.unmap();
    try testing.expect(sys.monoNs() < deadline);
    try testing.expectEqual(0, loaded.late.count);
    try testing.expect(hung.finish(.letters, deadline, &loaded, &paths) == null);
    try testing.expect(sys.monoNs() >= deadline);
    try testing.expectEqual(1, loaded.late.count);
}

test "a named instance of a variable font is taken: its number is in the high half" {
    for ([_][]const u8{ "0", "65536", "589824" }) |index| {
        var body: [64]u8 = undefined;
        var f: Fake = undefined;
        try f.init(try std.fmt.bufPrint(&body, "printf '{s}:Some:%s' \"$D/R.ttf\"", .{index}));
        defer f.deinit();
        var fonts: layout.Fonts = .{};
        var loaded = try load(&fonts, f.env(), &.{.{}}, limit_ns);
        defer stopAll(&loaded.late);
        try testing.expectEqualStrings("Some", loaded.family(0));
    }
}

test "a family's name may hold a colon" {
    var f: Fake = undefined;
    try f.init("printf '0:Some: Sans:%s' \"$D/R.ttf\"");
    defer f.deinit();
    var fonts: layout.Fonts = .{};
    var loaded = try load(&fonts, f.env(), &.{.{}}, limit_ns);
    defer stopAll(&loaded.late);
    try testing.expectEqualStrings("Some: Sans", loaded.family(0));
}

test "a family in one file: each role gets its own face of the collection, also from a kept answer" {
    const both = try @import("collection_tests.zig").make(testing.allocator, &.{ inter_medium, inter_bold });
    defer testing.allocator.free(both);
    var f: Fake = undefined;
    try f.init("echo x >> \"$D/asked\"; case \"$3\" in *bold) i=1;; *) i=0;; esac; printf \"$i:Inter:%s\" \"$D/I.ttc\"");
    defer f.deinit();
    try f.setVar("XDG_CACHE_HOME", "/cache");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "I.ttc", .data = both });
    for (0..2) |_| {
        var fonts: layout.Fonts = .{};
        var loaded = try load(&fonts, f.env(), &.{ .{ .weight = 700 }, .{ .weight = 500 } }, limit_ns);
        defer stopAll(&loaded.late);
        try testing.expectEqualStrings("Inter", loaded.family(0));
        try testing.expectEqual(700, fonts.get(0).font.weight);
        try testing.expectEqual(500, fonts.get(1).font.weight);
    }
    // Asked for once each.
    var buf: [64]u8 = undefined;
    try testing.expectEqual(4, (try f.tmp.dir.readFile(testing.io, "asked", &buf)).len);
}

test "answers that can't be used: a failure, a face the file doesn't have, a file that isn't a font, no file" {
    for ([_][]const u8{
        "exit 1",
        "printf '1:Some:%s' \"$D/R.ttf\"",
        // The same face, as an instance.
        "printf '65537:Some:%s' \"$D/R.ttf\"",
        "printf '0:Some:%s' \"$D/fc-match\"",
        "printf '0:Some:/nonexistent.ttf'",
        "printf 'nonsense'",
        ":",
        "head -c 100000 /dev/zero",
    }) |body| {
        var f: Fake = undefined;
        try f.init(body);
        defer f.deinit();
        var fonts: layout.Fonts = .{};
        var loaded = load(&fonts, f.env(), &.{.{}}, limit_ns) catch |err| {
            try testing.expectEqual(error.NoFont, err);
            continue;
        };
        defer stopAll(&loaded.late);
        // A common file instead, and it is sure: the lookup did answer.
        try testing.expect(!loaded.unsure);
        try testing.expectEqual(0, try f.mappings("R.ttf"));
    }
}

test "the emoji font: fontconfig's answer, kept, or else a common file with pictures that can be drawn" {
    const noto = @embedFile("testing/NotoEmoji-subset.ttf");
    var f: Fake = undefined;
    // It answers Inter, which has no pictures, until there is an "E.ttf".
    try f.init("echo x >> \"$D/asked\"; [ \"$3\" = emoji ] || exit 1; e=R; [ -f \"$D/E.ttf\" ] && e=E; printf '0:Emoji:%s' \"$D/$e.ttf\"");
    defer f.deinit();
    try f.setVar("XDG_CACHE_HOME", "/cache");
    const find = struct {
        fn find(fake: *Fake, common: []const [*:0]const u8) ?[]const u8 {
            var kept: kept_mod.Kept = undefined;
            kept.open(fake.env(), sys.wallNs());
            return findEmojiWith(&kept, fake.env(), 10 * std.time.ns_per_s, common);
        }
    }.find;
    const fds = try openFds();
    try testing.expectEqual(null, find(&f, &.{}));
    try testing.expectEqual(0, try f.mappings("R.ttf"));
    // Of the common files the first that can be used.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "C.ttf", .data = noto });
    var common: [2][4200]u8 = undefined;
    const bold = try std.fmt.bufPrintSentinel(&common[0], "{s}/B.ttf", .{f.dir()}, 0);
    const colour = try std.fmt.bufPrintSentinel(&common[1], "{s}/C.ttf", .{f.dir()}, 0);
    try testing.expectEqualSlices(u8, noto, find(&f, &.{ "/none", bold, colour }).?);
    try testing.expectEqual(0, try f.mappings("B.ttf"));
    var buf: [64]u8 = undefined;
    // The useless answer was kept, so it was asked for once.
    try testing.expectEqual(2, (try f.tmp.dir.readFile(testing.io, "asked", &buf)).len);
    // Fonts were installed: it is asked again, and once more only.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "E.ttf", .data = noto });
    try f.tmp.dir.createDirPath(testing.io, "cache/fontconfig");
    for (0..2) |_| {
        try testing.expectEqualSlices(u8, noto, find(&f, &.{}).?);
        try testing.expectEqual(4, (try f.tmp.dir.readFile(testing.io, "asked", &buf)).len);
    }
    try testing.expectEqual(2, try f.mappings("E.ttf"));
    // One without outlines, as Arch has it, is an answer too, asked for and remembered.
    const strikes = @embedFile("testing/NotoStrikes-subset.ttf");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "E.ttf", .data = strikes });
    for (0..2) |_| try testing.expectEqualSlices(u8, strikes, find(&f, &.{}).?);
    try testing.expectEqual(fds, try openFds());
}

test "a late answer for the emoji font is collected when it comes" {
    var f: Fake = undefined;
    try f.init("echo $$ > \"$D/pid\"; sleep 0.3; answer \"$@\"");
    defer f.deinit();
    try testing.expectEqual(null, findEmojiWith(&.{}, f.env(), 100 * ms, &.{}));
    var buf: [32]u8 = undefined;
    const pid = try std.fmt.parseInt(linux.pid_t, std.mem.trim(u8, try f.tmp.dir.readFile(testing.io, "pid", &buf), " \n"), 10);
    // One that ended and wasn't collected can still be sent signal 0.
    const until = sys.monoNs() + 5000 * ms;
    while (linux.errno(linux.syscall2(.kill, @intCast(pid), 0)) != .SRCH) {
        try testing.expect(sys.monoNs() < until);
        sys.sleepNs(10 * ms);
    }
}

test "the program has one emoji font, and asking for it looks for nothing" {
    const font = emoji(.empty);
    try testing.expectEqual(font, emoji(.empty));
    try testing.expectEqual(null, font.data);
}

test "no room for the roles: nothing is started, and nothing stays mapped" {
    var f: Fake = undefined;
    try f.init(": > \"$D/started\"; answer \"$@\"");
    defer f.deinit();
    var fonts: layout.Fonts = .{};
    fonts.count = layout.Fonts.max_faces - 1;
    try testing.expectError(error.TooManyFaces, load(&fonts, f.env(), &.{ .{}, .{} }, limit_ns));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "started", .{}));
    try testing.expectEqual(0, try f.mappings("R.ttf"));
    // Room for one: it stays mapped, as `fonts` uses it.
    _ = try load(&fonts, f.env(), &.{.{}}, limit_ns);
    try testing.expectEqual(1, try f.mappings("R.ttf"));
}
