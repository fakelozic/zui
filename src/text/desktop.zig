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
const emoji_mod = @import("emoji.zig");
const fonts_mod = @import("fonts.zig");
const others_mod = @import("others.zig");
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
const most = fonts_mod.Fonts.max_faces;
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
pub fn load(fonts: *fonts_mod.Fonts, env: sys.Environ, roles: []const Role, limit: u64) Error!Loaded {
    var kept: kept_mod.Kept = undefined;
    kept.open(env, sys.wallNs());
    return loadWith(&kept, fonts, env, roles, limit);
}

fn loadWith(kept: *const kept_mod.Kept, fonts: *fonts_mod.Fonts, env: sys.Environ, roles: []const Role, limit: u64) Error!Loaded {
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

var emoji_font: emoji_mod.EmojiFont = .{ .data = null, .ask = findEmoji };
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
pub fn emoji(environ: sys.Environ) *emoji_mod.EmojiFont {
    emoji_font.lock.lock();
    defer emoji_font.lock.unlock();
    if (emoji_font.state.load(.monotonic) == .unread) emoji_environ = environ;
    return &emoji_font;
}

/// The longest the first emoji, or the first letter of a script, waits for fontconfig: a line of text is being laid out
/// meanwhile.
const emoji_limit_ns = 300 * std.time.ns_per_ms;

fn findEmoji() ?[]const u8 {
    var kept: kept_mod.Kept = undefined;
    kept.open(emoji_environ, sys.wallNs());
    return findEmojiWith(&kept, emoji_environ, emoji_limit_ns, &system.color);
}

fn findEmojiWith(kept: *const kept_mod.Kept, env: sys.Environ, limit: u64, common: []const [*:0]const u8) ?[]const u8 {
    // The generic family alone: the desktop's settings name no emoji font.
    const pat = "emoji";
    // Kept also when its pictures are of a kind this can't draw, so that it isn't asked for each time.
    if (askOne(kept, env, pat, .pictures, limit)) |f| {
        if (f.index == 0 and emoji_mod.EmojiFont.usable(f.mapped.data)) return f.mapped.data;
        f.mapped.unmap();
    }
    for (common) |path| {
        const mapped = system.map(path) orelse continue;
        if (emoji_mod.EmojiFont.usable(mapped.data)) return mapped.data;
        mapped.unmap();
    }
    return null;
}

/// The font fontconfig answers one pattern with, asked for unless its answer is kept.
fn askOne(kept: *const kept_mod.Kept, env: sys.Environ, pat: [:0]const u8, wanted: Wanted, limit: u64) ?Found {
    const question = kept.question(pat);
    return recall(kept, question, wanted) orelse takeOne(kept, question, .start(env, pat), wanted, limit);
}

/// The answer to one question, and keeps it.
fn takeOne(kept: *const kept_mod.Kept, question: u64, ask: Ask, wanted: Wanted, limit: u64) ?Found {
    var loaded: Loaded = .{};
    var room: [linux.PATH_MAX + 1]u8 = undefined;
    var paths: std.Io.Writer = .fixed(&room);
    const found = ask.finish(wanted, sys.monoNs() + limit, &loaded, &paths);
    remember(kept, &.{question}, &.{null}, &.{found});
    for (loaded.late.pids[0..loaded.late.count]) |pid| collect(pid);
    return found;
}

var other_fonts: others_mod.Others = .{ .ask = findOther };
var other_environ: sys.Environ = .empty;

/// The desktop's fonts, for `Fonts.others`: letters the app's font lacks then come from them, as in GTK and Qt. There
/// is one for the whole program.
///
/// ```zig
/// fonts.others = text.desktop.others(environ);
/// ```
///
/// This looks for nothing yet. The first letter of a script the app's font lacks does: some 10 ms for the first zui
/// app to ask, and less than one for the others, as the answers are kept with those of `load`. `environ` must last as
/// long as the program, as the one from `main` does.
pub fn others(environ: sys.Environ) *others_mod.Others {
    other_fonts.lock.lock();
    defer other_fonts.lock.unlock();
    if (other_fonts.number.load(.monotonic) == 0) other_environ = environ;
    return &other_fonts;
}

/// Scripts, and the language fontconfig knows each by. The best font for a script is the one it has for that language:
/// its list of all fonts has some first that have every script and none well.
const scripts = [_]struct { first: u21, last: u21, lang: []const u8 }{
    .{ .first = 0x530, .last = 0x58f, .lang = "hy" },
    .{ .first = 0x590, .last = 0x5ff, .lang = "he" },
    .{ .first = 0x600, .last = 0x6ff, .lang = "ar" },
    .{ .first = 0x700, .last = 0x74f, .lang = "syr" },
    .{ .first = 0x750, .last = 0x77f, .lang = "ar" },
    .{ .first = 0x780, .last = 0x7bf, .lang = "dv" },
    .{ .first = 0x8a0, .last = 0x8ff, .lang = "ar" },
    .{ .first = 0x900, .last = 0x97f, .lang = "hi" },
    .{ .first = 0x980, .last = 0x9ff, .lang = "bn" },
    .{ .first = 0xa00, .last = 0xa7f, .lang = "pa" },
    .{ .first = 0xa80, .last = 0xaff, .lang = "gu" },
    .{ .first = 0xb00, .last = 0xb7f, .lang = "or" },
    .{ .first = 0xb80, .last = 0xbff, .lang = "ta" },
    .{ .first = 0xc00, .last = 0xc7f, .lang = "te" },
    .{ .first = 0xc80, .last = 0xcff, .lang = "kn" },
    .{ .first = 0xd00, .last = 0xd7f, .lang = "ml" },
    .{ .first = 0xd80, .last = 0xdff, .lang = "si" },
    .{ .first = 0xe00, .last = 0xe7f, .lang = "th" },
    .{ .first = 0xe80, .last = 0xeff, .lang = "lo" },
    .{ .first = 0xf00, .last = 0xfff, .lang = "bo" },
    .{ .first = 0x1000, .last = 0x109f, .lang = "my" },
    .{ .first = 0x10a0, .last = 0x10ff, .lang = "ka" },
    .{ .first = 0x1100, .last = 0x11ff, .lang = "ko" },
    .{ .first = 0x1200, .last = 0x139f, .lang = "am" },
    .{ .first = 0x13a0, .last = 0x13ff, .lang = "chr" },
    .{ .first = 0x1780, .last = 0x17ff, .lang = "km" },
    .{ .first = 0x1800, .last = 0x18af, .lang = "mn-cn" },
    .{ .first = 0x1c90, .last = 0x1cbf, .lang = "ka" },
    .{ .first = 0x2e80, .last = 0x303f, .lang = han },
    .{ .first = 0x3040, .last = 0x30ff, .lang = "ja" },
    .{ .first = 0x3100, .last = 0x312f, .lang = "zh-tw" },
    .{ .first = 0x3130, .last = 0x318f, .lang = "ko" },
    .{ .first = 0x3190, .last = 0x31ef, .lang = han },
    .{ .first = 0x31f0, .last = 0x31ff, .lang = "ja" },
    .{ .first = 0x3200, .last = 0x9fff, .lang = han },
    .{ .first = 0xa960, .last = 0xa97f, .lang = "ko" },
    .{ .first = 0xac00, .last = 0xd7ff, .lang = "ko" },
    .{ .first = 0xf900, .last = 0xfaff, .lang = han },
    .{ .first = 0xfb13, .last = 0xfb17, .lang = "hy" },
    .{ .first = 0xfb1d, .last = 0xfb4f, .lang = "he" },
    .{ .first = 0xfb50, .last = 0xfdff, .lang = "ar" },
    .{ .first = 0xfe30, .last = 0xfe4f, .lang = han },
    .{ .first = 0xfe70, .last = 0xfefe, .lang = "ar" },
    .{ .first = 0xff00, .last = 0xffef, .lang = han },
    .{ .first = 0x20000, .last = 0x3ffff, .lang = han },
};

/// Chinese characters are written a little differently in China, Taiwan, Japan and Korea: as the person's own language
/// has them, or as in China.
const han = "han";

fn hanOf(env: sys.Environ) []const u8 {
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |variable| {
        const l = env.get(variable) orelse continue;
        if (l.len == 0) continue;
        if (std.mem.startsWith(u8, l, "ja")) return "ja";
        if (std.mem.startsWith(u8, l, "ko")) return "ko";
        if (std.mem.startsWith(u8, l, "zh_TW")) return "zh-tw";
        if (std.mem.startsWith(u8, l, "zh_HK") or std.mem.startsWith(u8, l, "zh_MO")) return "zh-hk";
        break;
    }
    return "zh-cn";
}

fn langOf(env: sys.Environ, code: u21) ?[]const u8 {
    for (scripts) |s| {
        if (code < s.first) return null;
        if (code <= s.last) return if (s.lang.ptr == han.ptr) hanOf(env) else s.lang;
    }
    return null;
}

/// What is known of the desktop's fonts, for text of one boldness. Only under `Others.lock`.
const Known = struct {
    /// The font for each script, by its place in `scripts`.
    best: [scripts.len]struct { question: Question = .{}, file: ?others_mod.File = null } = @splat(.{}),
    /// fontconfig's list of all of them, a line each.
    text: [kept_mod.max_long]u8 = undefined,
    listing: Question = .{},
    lines: [most_listed]Listed = undefined,
    count: usize = 0,
    /// What questions are asked with.
    env: sys.Environ = .empty,
    /// When to look again for an answer that isn't there yet, monotonic ns; 0 when none is missing.
    again: u64 = 0,
    /// An answer came that was missing before, or never will.
    came: bool = false,

    const most_listed = 160;
    const Listed = struct {
        /// The line, in `text`.
        from: u16,
        len: u16,
        /// Which blocks it has characters in; empty until it was looked at.
        blocks: std.StaticBitSet(768) = .empty,
        state: enum { unread, read, useless } = .unread,
        /// Set while it stays mapped: it had a character that was asked for.
        file: ?others_mod.File = null,
    };

    /// The font number `nth` that has `code`.
    fn find(k: *Known, code: u21, bold: bool, nth: usize) ?others_mod.File {
        var n: usize = 0;
        const best = k.bestFor(code, bold);
        if (best) |f| {
            if (nth == n) return f;
            n += 1;
        }
        k.list(bold);
        if (code >> 8 >= 768) return null;
        for (k.lines[0..k.count]) |*l| {
            const f = k.has(l, code) orelse continue;
            // The script's own font once more.
            if (best) |b| if (b.data.ptr == f.data.ptr and b.index == f.index) continue;
            if (nth == n) return f;
            n += 1;
        }
        return null;
    }

    fn bestFor(k: *Known, code: u21, bold: bool) ?others_mod.File {
        const at = for (scripts, 0..) |s, i| {
            if (code >= s.first and code <= s.last) break i;
        } else return null;
        const lang = langOf(k.env, code).?;
        // Several ranges may be of one script: the first of them knows.
        const one = &k.best[
            for (scripts, 0..) |s, i| {
                if (std.mem.eql(u8, s.lang, scripts[at].lang)) break i;
            } else unreachable
        ];
        if (one.question.state != .done) one.file = k.askBest(&one.question, lang, bold);
        const file = one.file orelse return null;
        const font: font_mod.Font = font_mod.Font.initFace(file.data, file.index) catch return null;
        return if (font.glyphIndex(code) != 0) file else null;
    }

    /// The font for a script, or null: there is none, or none yet.
    fn askBest(k: *Known, q: *Question, lang: []const u8, bold: bool) ?others_mod.File {
        var buf: [64]u8 = undefined;
        const pat = std.fmt.bufPrintSentinel(&buf, "sans-serif:lang={s}:weight={s}", .{ lang, weightOf(bold) }, 0) catch unreachable;
        var kept: kept_mod.Kept = undefined;
        if (q.state == .new) {
            kept.open(k.env, sys.wallNs());
            if (recall(&kept, kept.question(pat), .letters)) |f| {
                q.state = .done;
                return same(f.mapped, f.index);
            }
            q.ask = .start(k.env, pat);
        }
        if (!k.answered(q, 0)) return null;
        kept.open(k.env, sys.wallNs());
        const f = takeOne(&kept, kept.question(pat), q.ask, .letters, emoji_limit_ns) orelse return null;
        return same(f.mapped, f.index);
    }

    /// Whether the answer of `q` can be taken. The first time it is waited for a little, and never after that: a line of text is being
    /// laid out. `room` is how many bytes are enough, 0 for all of them.
    fn answered(k: *Known, q: *Question, room: usize) bool {
        const now = sys.monoNs();
        const first = q.state == .new;
        if (first) q.since = now;
        q.state = .done;
        if (q.ask.ready(room, if (first) now + emoji_limit_ns else now)) {
            k.came = k.came or !first;
            return true;
        }
        if (now - q.since > patience_ns) {
            q.ask.forget();
            k.came = true;
            return false;
        }
        q.state = .waits;
        // Seldomer, the longer it takes.
        const at = sys.monoNs() + std.math.clamp((now - q.since) / 4, 50 * std.time.ns_per_ms, 2 * std.time.ns_per_s);
        k.again = if (k.again == 0) at else @min(k.again, at);
        return false;
    }

    /// Ends every question. For tests.
    fn forgetAll(k: *Known) void {
        for (&k.best) |*one| if (one.question.state == .waits) one.question.ask.forget();
        if (k.listing.state == .waits) k.listing.ask.forget();
    }

    fn weightOf(bold: bool) []const u8 {
        return if (bold) "bold" else "regular";
    }

    /// Reads the list, once.
    fn list(k: *Known, bold: bool) void {
        if (k.listing.state == .done) return;
        var buf: [64]u8 = undefined;
        const pat = std.fmt.bufPrintSentinel(&buf, "sans-serif:weight={s}", .{weightOf(bold)}, 0) catch unreachable;
        const long = kept_mod.Long.of(k.env, if (bold) "fonts-bold" else "fonts-regular", sys.wallNs(), pat);
        const text = (if (long != null and k.listing.state == .new) long.?.read(&k.text) else null) orelse blk: {
            if (k.listing.state == .new) k.listing.ask = .startAll(k.env, pat);
            if (!k.answered(&k.listing, k.text.len)) return;
            var loaded: Loaded = .{};
            defer for (loaded.late.pids[0..loaded.late.count]) |pid| collect(pid);
            const said = k.listing.ask.answer(&k.text, sys.monoNs() + emoji_limit_ns, &loaded) orelse return;
            if (long) |*l| l.write(said);
            break :blk said;
        };
        k.listing.state = .done;
        const base = @intFromPtr(text.ptr) - @intFromPtr(&k.text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (k.count == most_listed) break;
            const from = base + (@intFromPtr(line.ptr) - @intFromPtr(text.ptr));
            k.lines[k.count] = .{ .from = @intCast(from), .len = @intCast(line.len) };
            k.count += 1;
        }
    }

    /// The font of a line of the list, if it has `code`. A font is mapped to look, and stays mapped if it does.
    fn has(k: *Known, l: *Listed, code: u21) ?others_mod.File {
        if (l.state == .useless or l.state == .read and !l.blocks.isSet(code >> 8)) return null;
        if (l.file) |f| {
            const font: font_mod.Font = font_mod.Font.initFace(f.data, f.index) catch return null;
            return if (font.glyphIndex(code) != 0) f else null;
        }
        const was = l.state;
        l.state = .useless;
        const answer = Answer.of(k.text[l.from..][0..l.len]) orelse return null;
        const path = sys.Path.from(answer.file) catch return null;
        const mapped = system.map(path.z()) orelse return null;
        const font = font_mod.Font.initFace(mapped.data, answer.face) catch {
            mapped.unmap();
            return null;
        };
        l.state = .read;
        if (was == .unread) for (font.blocks(), 0..) |yes, i| if (yes) l.blocks.set(i);
        if (font.glyphIndex(code) == 0) {
            mapped.unmap();
            return null;
        }
        l.file = same(mapped, answer.face);
        return l.file;
    }
};

/// A question to fontconfig. Without its cache, as on a new computer, it may take seconds for the first one.
const Question = struct {
    state: enum { new, waits, done } = .new,
    ask: Ask = .{},
    since: u64 = 0,
};

/// After this long there will be no answer.
const patience_ns = 60 * std.time.ns_per_s;

var known_fonts: [2]Known = .{ .{}, .{} };

fn findOther(code: u21, bold: bool, nth: usize) ?others_mod.File {
    const k = &known_fonts[@intFromBool(bold)];
    k.env = other_environ;
    k.again = 0;
    defer {
        if (k.came) {
            other_fonts.again.store(0, .monotonic);
            other_fonts.renew();
            k.came = false;
        }
        const before = other_fonts.again.load(.monotonic);
        if (k.again != 0) other_fonts.again.store(if (before == 0) k.again else @min(before, k.again), .monotonic);
    }
    return k.find(code, bold, nth);
}

/// Every file kept mapped for other fonts, once.
var mapped_files: [64]struct { data: []const u8, version: u64 } = undefined;
var mapped_count: usize = 0;

/// The file, or the same one if it was mapped before: several scripts may have one font. Told by its size and its
/// start, which holds sums of all its tables.
fn same(mapped: system.Mapped, index: u16) ?others_mod.File {
    const data = mapped.data;
    const version = std.hash.Wyhash.hash(data.len, data[0..@min(data.len, 512)]);
    for (mapped_files[0..mapped_count]) |m| if (m.version == version and m.data.len == data.len) {
        mapped.unmap();
        return .{ .data = m.data, .index = index };
    };
    if (mapped_count == mapped_files.len) {
        mapped.unmap();
        return null;
    }
    mapped_files[mapped_count] = .{ .data = data, .version = version };
    mapped_count += 1;
    return .{ .data = data, .index = index };
}

/// Collects a late `fc-match` when it ends, on a thread of its own that only waits: nobody asks for the emoji font
/// again, so nobody else would.
fn collect(pid: linux.pid_t) void {
    const wait = struct {
        fn wait(p: linux.pid_t) void {
            _ = spawn.wait(p) catch {};
        }
    }.wait;
    (os.signals.thread(.{}, wait, .{pid}) catch return).detach();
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
fn add(fonts: *fonts_mod.Fonts, data: []const u8, index: u16, weight: u16) !void {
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

    /// Asks for the best font.
    fn start(env: sys.Environ, pat: [:0]const u8) Ask {
        // The face's index and its file: an index above 0 is a face of a collection.
        return run(env, &.{ "fc-match", "-f", "%{index}:%{family[0]}:%{file}", pat });
    }

    /// Asks for all fonts, the best first, without those that add no character to the ones before.
    fn startAll(env: sys.Environ, pat: [:0]const u8) Ask {
        return run(env, &.{ "fc-match", "-s", "-f", "%{index}::%{file}\\n", pat });
    }

    fn run(env: sys.Environ, args: []const [*:0]const u8) Ask {
        const program = spawn.onPath(env, "fc-match") orelse return .{};
        var fds: [2]sys.fd_t = undefined;
        _ = sys.check(linux.pipe2(&fds, .{ .CLOEXEC = true })) catch return .{};
        defer sys.close(fds[1]);
        const pid = spawn.spawn(program.z(), args, .{ .environ = env, .stdout = fds[1] }) catch {
            sys.close(fds[0]);
            return .{};
        };
        return .{ .pid = pid, .out = fds[0], .exited = spawn.exitFd(pid) catch -1 };
    }

    /// The file, mapped and parsed, or null. One not done by `deadline` (its answer read and its
    /// exit seen) is left running and put in `loaded.late`. Its path goes to `paths`; without room
    /// there it isn't kept.
    fn finish(a: Ask, wanted: Wanted, deadline: u64, loaded: *Loaded, paths: *std.Io.Writer) ?Found {
        var buf: [4200]u8 = undefined;
        const answer_ = Answer.of(a.answer(&buf, deadline, loaded) orelse return null) orelse return null;
        const path = sys.Path.from(answer_.file) catch return null;
        var found: Found = .of(mapFont(path.z(), answer_.face, wanted) orelse return null, answer_.family);
        found.index = answer_.face;
        const at = paths.end;
        if (paths.print("{s}\x00", .{answer_.file})) found.path = paths.buffer[at .. paths.end - 1 :0] else |_| paths.end = at;
        return found;
    }

    /// Waits until it has ended, or `deadline`. True too when `room` bytes (if not 0) are there already: more isn't wanted, and with
    /// much more it would wait for somebody to take them. Nothing is read.
    fn ready(a: *const Ask, room: usize, deadline: u64) bool {
        if (a.pid == null) return true;
        while (true) {
            // It closes its end when it ends, so this works without a pidfd too.
            var fds = [_]linux.pollfd{.{ .fd = a.out, .events = 0, .revents = 0 }};
            sys.poll(&fds, deadline -| sys.monoNs()) catch return true;
            if (fds[0].revents != 0) return true;
            if (sys.monoNs() >= deadline) break;
        }
        var there: c_int = 0;
        return room > 0 and linux.errno(linux.ioctl(a.out, linux.T.FIONREAD, @intFromPtr(&there))) == .SUCCESS and there >= room;
    }

    /// Nobody wants its answer any more. It is left to end by itself.
    fn forget(a: *const Ask) void {
        if (a.out >= 0) sys.close(a.out);
        if (a.exited >= 0) sys.close(a.exited);
        if (a.pid) |pid| collect(pid);
    }

    /// What it wrote, in `buf`, or null: it failed, or isn't done by `deadline`. Of more than fits, the lines that are whole.
    fn answer(a: Ask, buf: []u8, deadline: u64, loaded: *Loaded) ?[]const u8 {
        const pid = a.pid orelse return null;
        // The reading end, until there is nothing more to read.
        var out = a.out;
        defer if (out >= 0) sys.close(out);
        defer if (a.exited >= 0) sys.close(a.exited);
        var len: usize = 0;
        var full = false;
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
                    full = n != 0;
                    sys.close(out);
                    out = -1;
                }
                continue;
            }
            if (!reading and fds[1].revents != 0) continue;
            if (sys.monoNs() >= deadline) return leave(pid, loaded);
        };
        // One that was hung up on didn't fail.
        if (full) return buf[0 .. std.mem.findScalarLast(u8, buf[0..len], '\n') orelse return null];
        if (exit) |e| if (!e.success()) return null;
        return std.mem.trim(u8, buf[0..len], " \n");
    }

    fn leave(pid: linux.pid_t, loaded: *Loaded) ?[]const u8 {
        loaded.late.add(pid);
        loaded.unsure = true;
        return null;
    }
};

/// One line of what `fc-match` writes.
const Answer = struct {
    face: u16,
    family: []const u8,
    file: []const u8,

    fn of(line: []const u8) ?Answer {
        const index, const rest = std.mem.cutScalar(u8, line, ':') orelse return null;
        // A family may hold a colon; the path starts at the root.
        const end = std.mem.find(u8, rest, ":/") orelse return null;
        // The low half is the face in a collection. The high half names a variable font's instance (its Bold,
        // say); the font is set to the role's weight in any case.
        return .{ .face = @truncate(std.fmt.parseInt(u32, index, 10) catch return null), .family = rest[0..end], .file = rest[end + 1 ..] };
    }
};

/// What a font is looked for: letters need outlines, and pictures may do without.
const Wanted = enum { letters, pictures };

/// The file mapped, if its face `index` is a font that can be read for that.
fn mapFont(path: [*:0]const u8, index: u16, wanted: Wanted) ?system.Mapped {
    const mapped = system.map(path) orelse return null;
    if (font_mod.Font.initFace(mapped.data, index)) |_| return mapped else |_| {}
    if (wanted == .pictures and index == 0 and emoji_mod.EmojiFont.usable(mapped.data)) return mapped;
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
    var fonts: fonts_mod.Fonts = .{};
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
    var fonts: fonts_mod.Fonts = .{};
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
            var fonts: fonts_mod.Fonts = .{};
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
    var fonts: fonts_mod.Fonts = .{};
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
        var fonts: fonts_mod.Fonts = .{};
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
    var fonts: fonts_mod.Fonts = .{};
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
        var fonts: fonts_mod.Fonts = .{};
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
    var fonts: fonts_mod.Fonts = .{};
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
        var fonts: fonts_mod.Fonts = .{};
        var loaded = try load(&fonts, f.env(), &.{.{}}, limit_ns);
        defer stopAll(&loaded.late);
        try testing.expectEqualStrings("Some", loaded.family(0));
    }
}

test "a family's name may hold a colon" {
    var f: Fake = undefined;
    try f.init("printf '0:Some: Sans:%s' \"$D/R.ttf\"");
    defer f.deinit();
    var fonts: fonts_mod.Fonts = .{};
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
        var fonts: fonts_mod.Fonts = .{};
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
        var fonts: fonts_mod.Fonts = .{};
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

test "letters from the desktop's fonts: the script's own first, then the list, and kept for the next start" {
    var f: Fake = undefined;
    // Every script but Japanese gets a font that has none of its letters.
    try f.init(
        \\echo "$*" >> "$D/asked"
        \\case "$*" in
        \\  "-s "*) printf '0::%s\n0::%s\n0::%s\n' "$D/none.ttf" "$D/L.ttf" "$D/han.otf";;
        \\  *lang=ja*) printf '0:Han:%s' "$D/han.otf";;
        \\  *) answer "$@";;
        \\esac
    );
    defer f.deinit();
    try f.setVar("XDG_CACHE_HOME", "/cache");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "han.otf", .data = @embedFile("testing/NotoHan-subset.otf") });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "L.ttf", .data = inter_bold });
    const first = mapped_count;
    defer for (mapped_files[first..mapped_count]) |m| (system.Mapped{ .data = @alignCast(m.data) }).unmap();
    defer mapped_count = first;
    for (0..2) |start| {
        // Each start is a program of its own, and maps the files again.
        const k = try testing.allocator.create(Known);
        defer testing.allocator.destroy(k);
        k.* = .{ .env = f.env() };
        // Japanese has a font, which the list has too: it comes once.
        const kana = k.find(0x3072, false, 0).?;
        try testing.expect((try font_mod.Font.init(kana.data)).glyphIndex(0x3072) != 0);
        try testing.expect(k.find(0x3072, false, 1) == null);
        // The best font of this script hasn't the letter, but one of the list does.
        const han_ = k.find(0x6f22, false, 0).?;
        try testing.expectEqual(kana.data.ptr, han_.data.ptr);
        // No script of its own, and nobody has it.
        try testing.expect(k.find(0x2603, false, 0) == null and k.find(0x905, false, 0) == null and k.find(0x3fffe, false, 0) == null);
        // A letter of the font that was only looked at: it is mapped again, and stays.
        try testing.expectEqual(0, try f.mappings("L.ttf"));
        try testing.expect(k.find('é', false, 0) != null);
        try testing.expectEqual(1, try f.mappings("L.ttf"));
        const asked = try f.tmp.dir.readFileAlloc(testing.io, "asked", testing.allocator, .unlimited);
        defer testing.allocator.free(asked);
        // Japanese, Chinese, all, and Hindi; and nothing more the second time.
        errdefer std.debug.print("start {d}: {s}\n", .{ start, asked });
        try testing.expectEqual(4, std.mem.count(u8, asked, "\n"));
        try testing.expect(std.mem.find(u8, asked, "lang=zh-cn") != null);
        for (mapped_files[first..mapped_count]) |m| (system.Mapped{ .data = @alignCast(m.data) }).unmap();
        mapped_count = first;
    }
}

test "a hung fc-match costs one wait for a script, and one for the list" {
    var f: Fake = undefined;
    try f.init("exec sleep 5");
    defer f.deinit();
    const k = try testing.allocator.create(Known);
    defer testing.allocator.destroy(k);
    k.* = .{ .env = f.env() };
    defer k.forgetAll();
    const start = sys.monoNs();
    for (0..50) |i| try testing.expect(k.find(@intCast(0x4e00 + i), false, 0) == null);
    const took = sys.monoNs() - start;
    try testing.expect(took >= 2 * emoji_limit_ns and took < 2 * emoji_limit_ns + 2 * std.time.ns_per_s);
}

test "an answer that takes long is taken when it comes, and only the first look waits for it" {
    var f: Fake = undefined;
    // As when fontconfig makes its cache anew: the first of each kind takes longer than anyone waits.
    try f.init(
        \\sleep 1
        \\case "$*" in
        \\  "-s "*) printf '0::%s\n' "$D/han.otf";;
        \\  *) printf '0:Han:%s' "$D/han.otf";;
        \\esac
    );
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "han.otf", .data = @embedFile("testing/NotoHan-subset.otf") });
    const first = mapped_count;
    defer {
        for (mapped_files[first..mapped_count]) |m| (system.Mapped{ .data = @alignCast(m.data) }).unmap();
        mapped_count = first;
    }
    const k = try testing.allocator.create(Known);
    defer testing.allocator.destroy(k);
    k.* = .{ .env = f.env() };
    defer k.forgetAll();
    try testing.expect(k.find(0x6f22, false, 0) == null);
    try testing.expect(k.again != 0 and !k.came);
    var longest: u64 = 0;
    const until = sys.monoNs() + 20 * std.time.ns_per_s;
    while (true) {
        const at = sys.monoNs();
        const found = k.find(0x6f22, false, 0);
        longest = @max(longest, sys.monoNs() - at);
        if (found != null) break;
        try testing.expect(sys.monoNs() < until);
        sys.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expect(k.came);
    try testing.expect(longest < emoji_limit_ns / 2);
}

test "of a list longer than there is room for, the lines that fit are taken" {
    var f: Fake = undefined;
    try f.init(
        \\case "$*" in
        \\  "-s "*) printf '0::%s\n' "$D/han.otf"; i=0; while [ $i -lt 2500 ]; do echo "0::$D/none$i.ttf"; i=$((i+1)); done;;
        \\  *) exit 1;;
        \\esac
    );
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "han.otf", .data = @embedFile("testing/NotoHan-subset.otf") });
    const first = mapped_count;
    defer {
        for (mapped_files[first..mapped_count]) |m| (system.Mapped{ .data = @alignCast(m.data) }).unmap();
        mapped_count = first;
    }
    const k = try testing.allocator.create(Known);
    defer testing.allocator.destroy(k);
    k.* = .{ .env = f.env() };
    defer k.forgetAll();
    try testing.expect(k.find(0x6f22, false, 0) != null);
}

test "Chinese characters are written as the person's language has them" {
    var block: [1:null]?[*:0]const u8 = .{null};
    const env: sys.Environ = .{ .block = &block };
    for ([_][2][:0]const u8{ .{ "LANG=en_US.UTF-8", "zh-cn" }, .{ "LANG=ja_JP.UTF-8", "ja" }, .{ "LC_ALL=zh_TW.UTF-8", "zh-tw" }, .{ "LANG=zh_HK", "zh-hk" }, .{ "LC_CTYPE=ko_KR", "ko" }, .{ "LANG=zh_CN", "zh-cn" } }) |case| {
        block[0] = case[0].ptr;
        try testing.expectEqualStrings(case[1], langOf(env, 0x6f22).?);
    }
    try testing.expectEqualStrings("hi", langOf(env, 0x928).?);
    try testing.expectEqualStrings("ar", langOf(env, 0xfefc).?);
    try testing.expect(langOf(env, 'a') == null and langOf(env, 0x2192) == null and langOf(env, 0xfeff) == null);
    for (scripts[0 .. scripts.len - 1], scripts[1..]) |a, b| try testing.expect(a.first <= a.last and a.last < b.first);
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
    var fonts: fonts_mod.Fonts = .{};
    fonts.count = fonts_mod.Fonts.max_faces - 1;
    try testing.expectError(error.TooManyFaces, load(&fonts, f.env(), &.{ .{}, .{} }, limit_ns));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "started", .{}));
    try testing.expectEqual(0, try f.mappings("R.ttf"));
    // Room for one: it stays mapped, as `fonts` uses it.
    _ = try load(&fonts, f.env(), &.{.{}}, limit_ns);
    try testing.expectEqual(1, try f.mappings("R.ttf"));
}
