//! Finding an icon file by name, as the freedesktop Icon Theme spec (0.13) says: the theme's
//! index.theme lists its folders with a size, scale and type; a theme inherits from others
//! (Inherits=), hicolor comes after all of them, and loose files in the base folders
//! (/usr/share/pixmaps too) come last.
//!
//! Base folders, in order: ~/.icons, $XDG_DATA_HOME/icons, then each $XDG_DATA_DIRS/icons.
//! Flatpak's exports are found because Flatpak puts them in XDG_DATA_DIRS
//! (/var/lib/flatpak/exports/share and ~/.local/share/flatpak/exports/share).
//!
//! An app's icon is ONE drawing, whatever size it is shown at. Themes and apps often bring another drawing for each size, with
//! other shapes in the small ones; an icon that changes when it grows, or that looks different in the dock and in the menu, is
//! taken for two. So a lookup gives the large drawing if nothing else is said, and that one is drawn at the size it is needed in
//! (paint.zig). Small symbols are another matter: themes draw them for one size, and `Want.near` asks for that.
//!
//! Folders that index.theme lists but that don't exist are dropped once, when the theme is loaded, so a lookup only looks for
//! files in folders that are really there.

const std = @import("std");
const os = @import("os");
const sys = os.sys;
const names = @import("names.zig");
const linux = sys.linux;

/// How a folder says which sizes it is for.
pub const DirKind = enum { fixed, scalable, threshold };

/// One of a theme's folders, from its own [section] in index.theme.
pub const Dir = struct {
    /// "48x48/apps", relative to the theme's folder.
    path: []const u8,
    size: u16,
    scale: u8 = 1,
    min: u16,
    max: u16,
    threshold: u16 = 2,
    kind: DirKind = .threshold,
    /// Context=Applications.
    apps: bool = false,

    /// How well this folder fits `px` buffer pixels: lower is better, 0 is exact.
    pub fn score(d: Dir, px: u32) u32 {
        const k: u32 = d.scale;
        switch (d.kind) {
            .scalable => {
                const lo = @as(u32, d.min) * k;
                const hi = @as(u32, d.max) * k;
                if (px >= lo and px <= hi) return if (@as(u32, d.size) * k == px) 0 else 1;
                // Outside its range: as far as the nearest end.
                return 2 + if (px < lo) lo - px else (px - hi) * 2;
            },
            .fixed, .threshold => {
                const have = @as(u32, d.size) * k;
                if (have == px) return 0;
                return 2 + if (have > px) have - px else (px - have) * 2;
            },
        }
    }
};

/// What index.theme says.
pub const Index = struct {
    /// Name=, for people.
    name: []const u8 = "",
    /// Inherits=, comma-separated theme ids.
    inherits: []const u8 = "",
    hidden: bool = false,
    dirs: []const Dir = &.{},

    /// Whether it has icons of apps.
    pub fn hasApps(ix: Index) bool {
        for (ix.dirs) |d| if (d.apps) return true;
        return false;
    }
};

/// The longest index.theme read (Papirus' is about 60 KB).
const max_index = 1024 * 1024;
/// Folders kept per theme.
const max_dirs = 4096;

/// Parses index.theme. The slices point into `text` and into memory from `arena`.
pub fn parseIndex(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Index {
    var ix: Index = .{};
    var listed: std.ArrayList([]const u8) = .empty;
    const Section = struct { size: ?u16 = null, scale: u8 = 1, min: ?u16 = null, max: ?u16 = null, threshold: u16 = 2, kind: DirKind = .threshold, apps: bool = false };
    var sections: std.StringHashMapUnmanaged(Section) = .empty;
    var group: []const u8 = "";
    var current: ?*Section = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') continue;
            group = line[1 .. line.len - 1];
            current = null;
            if (!std.mem.eql(u8, group, "Icon Theme")) {
                const got = try sections.getOrPut(arena, group);
                if (!got.found_existing) got.value_ptr.* = .{};
                current = got.value_ptr;
            }
            continue;
        }
        const kv = std.mem.cutScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, kv[0], " \t");
        const value = std.mem.trim(u8, kv[1], " \t");
        if (current) |s| {
            if (std.mem.eql(u8, key, "Size")) s.size = num(u16, value);
            if (std.mem.eql(u8, key, "Scale")) s.scale = num(u8, value) orelse 1;
            if (std.mem.eql(u8, key, "MinSize")) s.min = num(u16, value);
            if (std.mem.eql(u8, key, "MaxSize")) s.max = num(u16, value);
            if (std.mem.eql(u8, key, "Threshold")) s.threshold = num(u16, value) orelse 2;
            if (std.mem.eql(u8, key, "Context")) s.apps = std.mem.eql(u8, value, "Applications");
            if (std.mem.eql(u8, key, "Type")) {
                if (std.mem.eql(u8, value, "Fixed")) s.kind = .fixed;
                if (std.mem.eql(u8, value, "Scalable")) s.kind = .scalable;
                if (std.mem.eql(u8, value, "Threshold")) s.kind = .threshold;
            }
        } else if (std.mem.eql(u8, group, "Icon Theme")) {
            if (std.mem.eql(u8, key, "Name")) ix.name = value;
            if (std.mem.eql(u8, key, "Inherits")) ix.inherits = value;
            if (std.mem.eql(u8, key, "Hidden")) ix.hidden = std.mem.eql(u8, value, "true");
            if (std.mem.eql(u8, key, "Directories") or std.mem.eql(u8, key, "ScaledDirectories")) {
                var parts = std.mem.splitScalar(u8, value, ',');
                while (parts.next()) |part| {
                    const d = std.mem.trim(u8, part, " \t");
                    if (d.len > 0 and listed.items.len < max_dirs) try listed.append(arena, d);
                }
            }
        }
    }
    var dirs: std.ArrayList(Dir) = .empty;
    for (listed.items) |path| {
        // Listed in both Directories and ScaledDirectories: once is enough.
        var dup = false;
        for (dirs.items) |d| dup = dup or std.mem.eql(u8, d.path, path);
        if (dup) continue;
        // A folder must be a plain relative path: no "..", nothing absolute.
        if (!safeRelative(path)) continue;
        const s = sections.get(path) orelse continue;
        const size = s.size orelse continue;
        if (size == 0) continue;
        try dirs.append(arena, .{
            .path = path,
            .size = size,
            .scale = @max(s.scale, 1),
            .kind = s.kind,
            .min = s.min orelse size,
            .max = s.max orelse size,
            .threshold = s.threshold,
            .apps = s.apps,
        });
    }
    ix.dirs = dirs.items;
    return ix;
}

fn num(comptime T: type, text: []const u8) ?T {
    if (text.len == 0 or text.len > 5) return null;
    for (text) |ch| if (ch < '0' or ch > '9') return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, "..") or std.mem.eql(u8, p, ".")) return false;
    return true;
}

/// A theme id or an icon name: one path component, nothing that walks out of its folder.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| if (ch == '/' or ch == 0 or ch == '\n') return false;
    return true;
}

const usual = "/usr/local/share:/usr/share";

/// Where icons are looked for.
pub const Bases = struct {
    /// Icon base folders in order; themes live in them as <base>/<theme>.
    dirs: []const []const u8,
    /// More folders for loose icons only, after `dirs` (/usr/share/pixmaps).
    pixmaps: []const []const u8 = &.{},

    /// From the environment, the spec's order. Copies into `arena`. Repeats are dropped.
    pub fn fromEnv(arena: std.mem.Allocator, home: ?[]const u8, data_home: ?[]const u8, data_dirs: ?[]const u8) error{OutOfMemory}!Bases {
        var list: std.ArrayList([]const u8) = .empty;
        if (home) |h| if (h.len > 0) try addUnique(arena, &list, try std.Io.Dir.path.join(arena, &.{ h, ".icons" }));
        if (data_home) |d| {
            if (d.len > 0) try addUnique(arena, &list, try std.Io.Dir.path.join(arena, &.{ d, "icons" }));
        } else if (home) |h| {
            if (h.len > 0) try addUnique(arena, &list, try std.Io.Dir.path.join(arena, &.{ h, ".local/share/icons" }));
        }
        var dirs = std.mem.splitScalar(u8, if (data_dirs) |d| (if (d.len > 0) d else usual) else usual, ':');
        while (dirs.next()) |d| if (d.len > 0 and d[0] == '/') try addUnique(arena, &list, try std.Io.Dir.path.join(arena, &.{ d, "icons" }));
        const pix = try arena.alloc([]const u8, 1);
        pix[0] = "/usr/share/pixmaps";
        return .{ .dirs = list.items, .pixmaps = pix };
    }

    /// From the app's environment.
    pub fn of(arena: std.mem.Allocator, env: sys.Environ) error{OutOfMemory}!Bases {
        return fromEnv(arena, env.folder("HOME"), env.folder("XDG_DATA_HOME"), env.get("XDG_DATA_DIRS"));
    }
};

fn addUnique(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), path: []const u8) error{OutOfMemory}!void {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    for (list.items) |p| if (std.mem.eql(u8, p, trimmed)) return;
    try list.append(arena, trimmed);
}

/// A theme, as far as it has been read.
const Loaded = struct {
    id: []const u8,
    index: Index,
    /// <base>/<id> folders that exist, in base order.
    roots: []const []const u8,
    /// Its folders that exist: the one with the large drawing first. Empty until `known`.
    places: []const Place = &.{},
    /// For each root, which icon is where.
    has: []names.Names = &.{},
    known: bool = false,

    /// Finds out which folders there are and what is in them: when the first icon is looked for here, as most are found in the
    /// theme before.
    fn learn(t: *Loaded, a: std.mem.Allocator, temp: std.mem.Allocator) error{OutOfMemory}!void {
        t.known = true;
        const has = try a.alloc(names.Names, t.roots.len);
        @memset(has, .unknown);
        t.has = has;
        var places: std.ArrayList(Place) = .empty;
        var folders: std.ArrayList(names.Folder) = .empty;
        defer folders.deinit(temp);
        for (t.roots, has, 0..) |root, *h, ri| {
            if (ri > std.math.maxInt(u16)) break;
            const first = places.items.len;
            folders.clearRetainingCapacity();
            for (t.index.dirs, 0..) |d, di| {
                const path = sys.Path.join(&.{ root, d.path }) catch continue;
                const changed = folderChanged(path.z()) orelse continue;
                try places.append(a, .{ .root = @intCast(ri), .dir = @intCast(di), .folder = .{ .path = d.path, .changed = changed }, .at = @intCast(folders.items.len) });
                try folders.append(temp, places.items[places.items.len - 1].folder);
            }
            // Apps put their icons into hicolor, also such as no index has (.svgz), and not each says so. It has few.
            h.* = try .of(a, temp, root, folders.items, !std.mem.eql(u8, t.id, "hicolor"));
            for (places.items[first..], folders.items) |*p, f| p.folder = f;
        }
        // In index.theme's order first, as equal ones keep theirs.
        std.mem.sort(Place, places.items, {}, struct {
            fn less(_: void, x: Place, y: Place) bool {
                return x.dir < y.dir;
            }
        }.less);
        byFit(t.index, places.items, large);
        t.places = places.items;
    }
};

/// A folder of a theme that exists: in which root, and which one of index.theme's.
const Place = struct {
    root: u16,
    dir: u16,
    folder: names.Folder,
    /// Which of its root's.
    at: u32,
};

/// What a lookup found.
pub const Found = struct {
    path: sys.Path,
    format: Format,
};

/// What kind of file an icon is.
pub const Format = enum { png, svg, other };

/// The icon file extensions tried, in the spec's order (png, svg), plus KDE's svgz. XPM is
/// not drawn, so it is not looked for.
const extensions = [_][]const u8{ ".png", ".svg", ".svgz" };

/// The size, in pixels, whose drawing stands for all of them.
const large = 256;

/// What is looked for.
pub const Want = struct {
    /// How many pixels it will have, when the drawing made for that size is wanted: for small symbols.
    near: ?u32 = null,
    /// Only one made of pixels: when the one of lines can't be drawn.
    pixels: bool = false,
};

/// A theme with everything it inherits, ready for lookups. What is in its folders is read once: when a theme changes (`watched`), make
/// a new one.
pub const Lookup = struct {
    arena: std.heap.ArenaAllocator,
    bases: Bases,
    /// The theme, what it inherits (depth first, as the spec's FindIconHelper recurses), then
    /// hicolor. Each theme once.
    chain: []Loaded = &.{},
    scratch: std.ArrayList(Place) = .empty,

    /// `bases` must outlive the Lookup. An unknown theme leaves just hicolor.
    pub fn init(backing: std.mem.Allocator, bases: Bases, theme: []const u8) Lookup {
        var l: Lookup = .{ .arena = .init(backing), .bases = bases };
        var chain: std.ArrayList(Loaded) = .empty;
        const a = l.arena.allocator();
        l.visit(a, &chain, theme, 0) catch {};
        l.visit(a, &chain, "hicolor", 0) catch {};
        l.chain = chain.items;
        return l;
    }

    /// Frees it.
    pub fn deinit(l: *Lookup) void {
        for (l.chain) |t| for (t.has) |*h| h.close();
        l.arena.deinit();
    }

    /// The ids in lookup order (for tests and the log).
    pub fn themeIds(l: *const Lookup, out: [][]const u8) [][]const u8 {
        const n = @min(out.len, l.chain.len);
        for (l.chain[0..n], 0..) |t, i| out[i] = t.id;
        return out[0..n];
    }

    /// The paths that change when a theme or its icons do, each ended by a 0: the folders themes are
    /// in, and each theme's own folder, index.theme and icon-theme.cache.
    pub fn watched(l: *const Lookup, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for ([_][]const []const u8{ l.bases.dirs, l.bases.pixmaps }) |group| for (group) |dir| try out.print(a, "{s}\x00", .{dir});
        for (l.chain) |t| for (t.roots) |root| try out.print(a, "{0s}\x00{0s}/index.theme\x00{0s}/icon-theme.cache\x00", .{root});
        return out.items;
    }

    fn visit(l: *Lookup, a: std.mem.Allocator, chain: *std.ArrayList(Loaded), id: []const u8, depth: u8) error{OutOfMemory}!void {
        if (depth > 8 or chain.items.len >= 16 or !validName(id)) return;
        for (chain.items) |t| if (std.mem.eql(u8, t.id, id)) return;
        const loaded = (try load(a, l.bases, id)) orelse return;
        try chain.append(a, loaded);
        var parents = std.mem.splitScalar(u8, loaded.index.inherits, ',');
        while (parents.next()) |p| {
            const parent = std.mem.trim(u8, p, " \t");
            if (parent.len > 0) try l.visit(a, chain, parent, depth + 1);
        }
    }

    /// The file with the drawing of icon `name`, or null. `name` may be an absolute path (a .desktop file's
    /// Icon=/path/to/file.png).
    pub fn find(l: *Lookup, name_in: []const u8, want: Want) ?Found {
        if (name_in.len == 0) return null;
        if (name_in[0] == '/') {
            const path = sys.Path.from(name_in) catch return null;
            if (!isFile(path.z())) return null;
            const f = formatOf(name_in);
            return if (want.pixels and f != .png) null else .{ .path = path, .format = f };
        }
        // Icon=foo.png isn't what the spec allows, but apps write it.
        var name = name_in;
        for (extensions) |ext| if (std.mem.endsWith(u8, name, ext) and name.len > ext.len) {
            name = name[0 .. name.len - ext.len];
        };
        if (!validName(name)) return null;
        for (l.chain) |*t| if (l.findIn(t, name, want)) |f| return f;
        // Loose files in the base folders, then the pixmaps folders.
        for ([_][]const []const u8{ l.bases.dirs, l.bases.pixmaps }) |group| for (group) |base| {
            for (extensions) |ext| {
                if (want.pixels and formatOf(ext) != .png) continue;
                var path = sys.Path.join(&.{ base, name }) catch continue;
                if (!appendExt(&path, ext)) continue;
                if (isFile(path.z())) return .{ .path = path, .format = formatOf(ext) };
            }
        };
        return null;
    }

    fn findIn(l: *Lookup, t: *Loaded, name: []const u8, want: Want) ?Found {
        if (!t.known) t.learn(l.arena.allocator(), l.arena.child_allocator) catch {
            t.places = &.{};
        };
        if (t.places.len == 0) return null;
        // What each root knows about the name. More roots than this are asked for each file.
        var asked: [8]names.Names.Asked = undefined;
        const many = @min(t.has.len, asked.len);
        for (asked[0..many], t.has[0..many]) |*k, *h| k.* = h.look(name);
        var places = t.places;
        if (want.near) |px| {
            l.scratch.clearRetainingCapacity();
            l.scratch.appendSlice(l.arena.allocator(), places) catch return null;
            byFit(t.index, l.scratch.items, px);
            places = l.scratch.items;
        }
        // One made of lines is sharp at every size, one made of pixels only below its own.
        var pixels: ?Found = null;
        for (places) |*pl| {
            if (pl.root < many and !asked[pl.root].in(pl.at, pl.folder)) continue;
            for (extensions) |ext| {
                const format = formatOf(ext);
                if (format == .png and pixels != null or format != .png and want.pixels) continue;
                var path = sys.Path.join(&.{ t.roots[pl.root], t.index.dirs[pl.dir].path, name }) catch continue;
                if (!appendExt(&path, ext) or !isFile(path.z())) continue;
                const f: Found = .{ .path = path, .format = format };
                if (format == .svg or want.pixels) return f;
                pixels = f;
            }
        }
        return pixels;
    }
};

/// The best for `px` pixels first. Equal ones keep index.theme's order.
fn byFit(index: Index, places: []Place, px: u32) void {
    const Order = struct {
        dirs: []const Dir,
        px: u32,
        fn less(o: @This(), x: Place, y: Place) bool {
            return o.dirs[x.dir].score(o.px) < o.dirs[y.dir].score(o.px);
        }
    };
    std.mem.sort(Place, places, Order{ .dirs = index.dirs, .px = px }, Order.less);
}

fn appendExt(p: *sys.Path, ext: []const u8) bool {
    if (p.len + ext.len >= p.buf.len) return false;
    @memcpy(p.buf[p.len..][0..ext.len], ext);
    p.len += ext.len;
    p.buf[p.len] = 0;
    return true;
}

fn formatOf(path: []const u8) Format {
    if (std.ascii.endsWithIgnoreCase(path, ".png")) return .png;
    if (std.ascii.endsWithIgnoreCase(path, ".svg") or std.ascii.endsWithIgnoreCase(path, ".svgz")) return .svg;
    return .other;
}

fn isFile(path: [*:0]const u8) bool {
    const s = sys.stat(path, true) catch return false;
    return s.kind == .file;
}

/// When something was last put in this folder, in seconds. Null when it is none.
fn folderChanged(path: [*:0]const u8) ?i64 {
    const s, const f = sys.statFingerprint(path) catch return null;
    return if (s.kind == .directory) @divFloor(f.mtime_ns, std.time.ns_per_s) else null;
}

fn isDir(path: [*:0]const u8) bool {
    const s = sys.stat(path, true) catch return false;
    return s.kind == .directory;
}

/// Loads theme `id`: the first index.theme found in the base folders, and every base where
/// the theme has a folder (hicolor is spread over many). Null if no index.theme.
fn load(a: std.mem.Allocator, bases: Bases, id: []const u8) error{OutOfMemory}!?Loaded {
    var index: ?Index = null;
    var roots: std.ArrayList([]const u8) = .empty;
    for (bases.dirs) |base| {
        const root = sys.Path.join(&.{ base, id }) catch continue;
        if (!isDir(root.z())) continue;
        try roots.append(a, try a.dupe(u8, root.slice()));
        if (index == null) {
            const file = sys.Path.join(&.{ root.slice(), "index.theme" }) catch continue;
            if (readAlloc(a, file.z(), max_index)) |text| index = try parseIndex(a, text);
        }
    }
    const ix = index orelse return null;
    return .{ .id = try a.dupe(u8, id), .index = ix, .roots = roots.items };
}

fn readAlloc(a: std.mem.Allocator, path: [*:0]const u8, max: usize) ?[]u8 {
    return os.private_file.readAlloc(a, path, max, null) catch null;
}

/// An installed theme, for a list to choose from.
pub const Info = struct {
    /// The folder name, what settings store ("Papirus-Dark").
    id: []const u8,
    /// Name= ("Papirus-Dark", "Breeze Dark").
    name: []const u8,
};

/// Installed themes that have app icons (a folder with Context=Applications), not Hidden,
/// sorted by name; hicolor always (it is the fallback every lookup ends in). Into `arena`.
pub fn listThemes(arena: std.mem.Allocator, bases: Bases) error{OutOfMemory}![]Info {
    var out: std.ArrayList(Info) = .empty;
    for (bases.dirs) |base| {
        const bz = sys.Path.from(base) catch continue;
        const dir = sys.open(bz.z(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch continue;
        defer sys.close(dir);
        var buf: [8192]u8 align(8) = undefined;
        while (true) {
            const n = sys.check(linux.getdents64(dir, &buf, buf.len)) catch break;
            if (n == 0) break;
            var at: usize = 0;
            while (at < n) {
                const entry: *align(1) linux.dirent64 = @ptrCast(&buf[at]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")])), 0);
                at += entry.reclen;
                if (name.len == 0 or name[0] == '.' or !validName(name)) continue;
                var seen = false;
                for (out.items) |o| seen = seen or std.mem.eql(u8, o.id, name);
                if (seen) continue;
                // The first index.theme decides, as in a lookup.
                if (firstIndex(arena, bases, name)) |text| {
                    const ix = try parseIndex(arena, text);
                    const is_hicolor = std.mem.eql(u8, name, "hicolor");
                    if (!is_hicolor and (ix.hidden or !ix.hasApps())) continue;
                    const id = try arena.dupe(u8, name);
                    const shown = if (is_hicolor) "Hicolor (no theme)" else if (ix.name.len > 0) try arena.dupe(u8, ix.name) else id;
                    try out.append(arena, .{ .id = id, .name = shown });
                }
            }
        }
    }
    std.mem.sort(Info, out.items, {}, struct {
        fn less(_: void, x: Info, y: Info) bool {
            // hicolor last: it is the "no theme" choice.
            const xh = std.mem.eql(u8, x.id, "hicolor");
            const yh = std.mem.eql(u8, y.id, "hicolor");
            if (xh != yh) return yh;
            return std.ascii.lessThanIgnoreCase(x.id, y.id);
        }
    }.less);
    return out.items;
}

fn firstIndex(arena: std.mem.Allocator, bases: Bases, id: []const u8) ?[]u8 {
    for (bases.dirs) |base| {
        const file = sys.Path.join(&.{ base, id, "index.theme" }) catch continue;
        if (readAlloc(arena, file.z(), max_index)) |text| return text;
    }
    return null;
}

/// Whether theme `id` has an index.theme in a base folder.
pub fn installed(bases: Bases, id: []const u8) bool {
    if (!validName(id)) return false;
    for (bases.dirs) |base| {
        const file = sys.Path.join(&.{ base, id, "index.theme" }) catch continue;
        if (isFile(file.z())) return true;
    }
    return false;
}

/// The theme the person's desktop names: in GTK's settings (KDE and others write them too), then in KDE's own. Only one that is
/// installed. Null when none is named: then `usualTheme`.
pub fn named(a: std.mem.Allocator, env: sys.Environ, bases: Bases) ?[]const u8 {
    const folders = configFolders(a, env) catch return null;
    for (folders) |f| for ([_][]const u8{ "gtk-4.0/settings.ini", "gtk-3.0/settings.ini" }) |file| {
        if (valueIn(a, f, file, "Settings", "gtk-icon-theme-name")) |n| if (installed(bases, n)) return n;
    };
    for (folders) |f| for ([_][]const u8{ "kdeglobals", "kdedefaults/kdeglobals" }) |file| {
        if (valueIn(a, f, file, "Icons", "Theme")) |n| if (installed(bases, n)) return n;
    };
    return null;
}

/// A theme for when none is named: the first of the well-known ones that is there, the desktop's own before others'.
pub fn usualTheme(env: sys.Environ, bases: Bases) []const u8 {
    const kde = env.onDesktop("KDE");
    for (if (kde) [_][]const u8{ "breeze", "Adwaita" } else [_][]const u8{ "Adwaita", "breeze" }) |n| if (installed(bases, n)) return n;
    return "hicolor";
}

fn valueIn(a: std.mem.Allocator, folder: []const u8, file: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    const path = sys.Path.join(&.{ folder, file }) catch return null;
    var lines = std.mem.tokenizeAny(u8, readAlloc(a, path.z(), 1 << 20) orelse return null, "\r\n");
    var here = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            here = std.mem.eql(u8, std.mem.trim(u8, line, "[]"), group);
        } else if (here) if (std.mem.cutScalar(u8, line, '=')) |kv| {
            if (std.mem.eql(u8, std.mem.trim(u8, kv[0], " \t"), key)) return std.mem.trim(u8, kv[1], " \t\"");
        };
    }
    return null;
}

/// The folders for settings, the person's first.
fn configFolders(a: std.mem.Allocator, env: sys.Environ) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (env.folder("XDG_CONFIG_HOME")) |c| try out.append(a, c) else if (env.folder("HOME")) |h| try out.append(a, try a.print("{s}/.config", .{h}));
    const all = env.get("XDG_CONFIG_DIRS") orelse "";
    var parts = std.mem.tokenizeScalar(u8, if (all.len > 0) all else "/etc/xdg", ':');
    while (parts.next()) |p| if (p[0] == '/') try out.append(a, p);
    return out.items;
}

// ---- tests ----

test "the person's own theme counts, then the system's, and only one that is there" {
    var f: Fixture = try .create("icon-named");
    defer f.destroy();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try f.file("icons/Ember/index.theme", "[Icon Theme]\nName=Ember\n");
    try f.file("icons/Other/index.theme", "[Icon Theme]\nName=Other\n");
    const root = f.root.slice();
    const bases: Bases = .{ .dirs = &.{try a.print("{s}/icons", .{root})} };
    const block = [_:null]?[*:0]const u8{ try a.printSentinel("XDG_CONFIG_HOME={s}/mine", .{root}, 0), try a.printSentinel("XDG_CONFIG_DIRS={s}/system", .{root}, 0) };
    const env: sys.Environ = .{ .block = &block };
    try std.testing.expectEqual(null, named(a, env, bases));
    try f.file("system/gtk-3.0/settings.ini", "[Settings]\ngtk-font-name=Inter 11\ngtk-icon-theme-name=Ember\n");
    try std.testing.expectEqualStrings("Ember", named(a, env, bases).?);
    try f.file("mine/gtk-3.0/settings.ini", "[Settings]\ngtk-icon-theme-name=Gone\n");
    try std.testing.expectEqualStrings("Ember", named(a, env, bases).?);
    try f.file("mine/gtk-4.0/settings.ini", "[Settings]\ngtk-icon-theme-name = Other\r\n");
    try std.testing.expectEqualStrings("Other", named(a, env, bases).?);
    try std.testing.expectEqualStrings("hicolor", usualTheme(env, bases));
}

test "KDE's own file counts when GTK's say nothing" {
    var f: Fixture = try .create("icon-kde");
    defer f.destroy();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try f.file("icons/breeze-dark/index.theme", "[Icon Theme]\nName=Breeze\n");
    try f.file("icons/breeze/index.theme", "[Icon Theme]\nName=Breeze\n");
    try f.file("mine/kdeglobals", "[KDE]\nTheme=breeze\n\n[Icons]\nTheme=breeze-dark\n");
    const root = f.root.slice();
    const bases: Bases = .{ .dirs = &.{try a.print("{s}/icons", .{root})} };
    const block = [_:null]?[*:0]const u8{ try a.printSentinel("XDG_CONFIG_HOME={s}/mine", .{root}, 0), "XDG_CONFIG_DIRS=/nowhere" };
    const env: sys.Environ = .{ .block = &block };
    try std.testing.expectEqualStrings("breeze-dark", named(a, env, bases).?);
    try std.testing.expectEqualStrings("breeze", usualTheme(env, bases));
}

test "index.theme: folders in listed order, defaults from the spec, unsafe ones dropped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ix = try parseIndex(arena.allocator(),
        \\[Icon Theme]
        \\Name=Test Theme
        \\Name[de]=Testthema
        \\Inherits=Parent,hicolor
        \\Directories=16x16/apps,scalable/apps,../evil,missing-section,48x48/apps
        \\ScaledDirectories=16x16@2/apps,16x16/apps
        \\
        \\[16x16/apps]
        \\Size=16
        \\Context=Applications
        \\Type=Fixed
        \\
        \\[16x16@2/apps]
        \\Size=16
        \\Scale=2
        \\Context=Applications
        \\
        \\[scalable/apps]
        \\Size=128
        \\MinSize=8
        \\MaxSize=512
        \\Type=Scalable
        \\Context=Applications
        \\
        \\[../evil]
        \\Size=16
        \\
        \\[48x48/apps]
        \\Size=48
        \\Context=Status
    );
    try std.testing.expectEqualStrings("Test Theme", ix.name);
    try std.testing.expectEqualStrings("Parent,hicolor", ix.inherits);
    try std.testing.expectEqual(@as(usize, 4), ix.dirs.len);
    try std.testing.expectEqualStrings("16x16/apps", ix.dirs[0].path);
    try std.testing.expectEqual(DirKind.fixed, ix.dirs[0].kind);
    try std.testing.expectEqual(DirKind.scalable, ix.dirs[1].kind);
    try std.testing.expectEqual(@as(u16, 8), ix.dirs[1].min);
    try std.testing.expectEqual(@as(u16, 512), ix.dirs[1].max);
    try std.testing.expectEqual(DirKind.threshold, ix.dirs[2].kind); // the default type
    try std.testing.expect(!ix.dirs[2].apps);
    try std.testing.expectEqual(@as(u8, 2), ix.dirs[3].scale);
    try std.testing.expect(ix.hasApps());
}

test "folder scores: exact, then scalable in range, then nearest with bigger preferred" {
    const fixed24: Dir = .{ .path = "", .size = 24, .min = 24, .max = 24, .kind = .fixed };
    const fixed32: Dir = .{ .path = "", .size = 32, .min = 32, .max = 32, .kind = .fixed };
    const at2: Dir = .{ .path = "", .size = 24, .scale = 2, .min = 24, .max = 24, .kind = .fixed };
    const svg: Dir = .{ .path = "", .size = 128, .min = 8, .max = 512, .kind = .scalable };
    try std.testing.expectEqual(@as(u32, 0), fixed24.score(24));
    try std.testing.expectEqual(@as(u32, 0), at2.score(48)); // HiDPI: 24@2 is 48 pixels
    try std.testing.expectEqual(@as(u32, 1), svg.score(26));
    // For 26: 32 is 6 bigger (8), 24 is 2 smaller (6): still the closer one wins.
    try std.testing.expect(fixed24.score(26) < fixed32.score(26));
    // For 28: 32 is 4 bigger (6), 24 is 4 smaller (10): bigger wins a tie in distance.
    try std.testing.expect(fixed32.score(28) < fixed24.score(28));
}

/// A tree of files that is gone afterwards. Other files' tests use it.
pub const Fixture = struct {
    root: sys.Path,

    /// Makes an empty one.
    pub fn create(tag: []const u8) !Fixture {
        var cwd: [4096]u8 = undefined;
        const here = try std.Io.Dir.cwd().realPath(std.testing.io, &cwd);
        var buf: [64]u8 = undefined;
        const leaf = try std.mem.print(&buf, "{s}-{d}", .{ tag, linux.getpid() });
        const root = try sys.Path.join(&.{ cwd[0..here], ".zig-cache/tmp", leaf });
        std.Io.Dir.cwd().deleteTree(std.testing.io, root.slice()) catch {};
        try sys.makePath(root.slice(), 0o700);
        return .{ .root = root };
    }

    /// Writes one.
    pub fn file(f: *const Fixture, rel: []const u8, data: []const u8) !void {
        const path = try sys.Path.join(&.{ f.root.slice(), rel });
        try sys.makePath(path.parent().?, 0o700);
        const fd = try sys.open(path.z(), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, data);
    }

    /// The absolute path of `rel`, allocated with std.testing.allocator.
    pub fn abs(f: *const Fixture, rel: []const u8) []const u8 {
        const p = sys.Path.join(&.{ f.root.slice(), rel }) catch unreachable;
        return std.testing.allocator.dupe(u8, p.slice()) catch unreachable;
    }

    /// Takes it away.
    pub fn destroy(f: *Fixture) void {
        std.Io.Dir.cwd().deleteTree(std.testing.io, f.root.slice()) catch {};
    }
};

const test_index =
    \\[Icon Theme]
    \\Name=Test
    \\Inherits=Parent
    \\Directories=16x16/apps,32x32/apps,scalable/apps,24x24@2/apps,empty/apps
    \\
    \\[16x16/apps]
    \\Size=16
    \\Type=Fixed
    \\Context=Applications
    \\[32x32/apps]
    \\Size=32
    \\Type=Fixed
    \\Context=Applications
    \\[scalable/apps]
    \\Size=64
    \\MinSize=48
    \\MaxSize=256
    \\Type=Scalable
    \\Context=Applications
    \\[24x24@2/apps]
    \\Size=24
    \\Scale=2
    \\Type=Fixed
    \\Context=Applications
    \\[empty/apps]
    \\Size=16
;

test "lookup in a fake theme tree: sizes, HiDPI, scalable, Inherits, hicolor, pixmaps, paths" {
    const gpa = std.testing.allocator;
    var fx = try Fixture.create("icon-lookup");
    defer fx.destroy();
    // Base 1 has Test; base 2 has Parent and hicolor; pixmaps last.
    try fx.file("icons/Test/index.theme", test_index);
    try fx.file("icons/Test/16x16/apps/a.png", "x");
    try fx.file("icons/Test/32x32/apps/a.png", "x");
    try fx.file("icons/Test/scalable/apps/a.svg", "x");
    try fx.file("icons/Test/24x24@2/apps/a.png", "x");
    try fx.file("share/icons/Parent/index.theme", "[Icon Theme]\nName=Parent\nDirectories=22x22/apps\n[22x22/apps]\nSize=22\n");
    try fx.file("share/icons/Parent/22x22/apps/b.svg", "x");
    try fx.file("share/icons/hicolor/index.theme", "[Icon Theme]\nName=Hicolor\nHidden=true\nDirectories=48x48/apps\n[48x48/apps]\nSize=48\nContext=Applications\n");
    try fx.file("share/icons/hicolor/48x48/apps/c.png", "x");
    // hicolor's folders in another base count too (as ~/.local/share/icons/hicolor does).
    try fx.file("icons/hicolor/48x48/apps/c2.png", "x");
    try fx.file("icons/loose.png", "x");
    try fx.file("pixmaps/d.png", "x");
    try fx.file("pixmaps/b.png", "x");

    const dirs = [_][]const u8{ fx.abs("icons"), fx.abs("share/icons") };
    defer for (dirs) |d| gpa.free(d);
    const pix = [_][]const u8{fx.abs("pixmaps")};
    defer gpa.free(pix[0]);
    const bases: Bases = .{ .dirs = &dirs, .pixmaps = &pix };

    var l: Lookup = .init(gpa, bases, "Test");
    defer l.deinit();
    var ids: [8][]const u8 = undefined;
    const chain = l.themeIds(&ids);
    try std.testing.expectEqual(@as(usize, 3), chain.len);
    try std.testing.expectEqualStrings("Parent", chain[1]);
    try std.testing.expectEqualStrings("hicolor", chain[2]);

    // There are pictures of 16, 32 and 48 pixels too. The one of lines stands for them all.
    const big = l.find("a", .{}).?;
    try std.testing.expect(std.mem.endsWith(u8, big.path.slice(), "/scalable/apps/a.svg"));
    try std.testing.expectEqual(Format.svg, big.format);
    // For a symbol, the one made for its size; and one of pixels when asked.
    try std.testing.expect(std.mem.endsWith(u8, l.find("a", .{ .near = 16, .pixels = true }).?.path.slice(), "/16x16/apps/a.png"));
    try std.testing.expect(std.mem.endsWith(u8, l.find("a", .{ .pixels = true }).?.path.slice(), ".png"));
    // Not in Test: from Parent (before pixmaps' b.png), then from hicolor in either base.
    try std.testing.expect(std.mem.endsWith(u8, l.find("b", .{}).?.path.slice(), "/Parent/22x22/apps/b.svg"));
    try std.testing.expect(std.mem.endsWith(u8, l.find("c", .{}).?.path.slice(), "share/icons/hicolor/48x48/apps/c.png"));
    try std.testing.expect(std.mem.endsWith(u8, l.find("c2", .{}).?.path.slice(), "/icons/hicolor/48x48/apps/c2.png"));
    // Loose files: a base folder's, then pixmaps'.
    try std.testing.expect(std.mem.endsWith(u8, l.find("loose", .{}).?.path.slice(), "/icons/loose.png"));
    try std.testing.expect(std.mem.endsWith(u8, l.find("d", .{}).?.path.slice(), "/pixmaps/d.png"));
    try std.testing.expect(std.mem.endsWith(u8, l.find("d.png", .{}).?.path.slice(), "/pixmaps/d.png"));
    // Missing, and names that try to leave their folder.
    try std.testing.expect(l.find("nothing", .{}) == null);
    try std.testing.expect(l.find("../Test/16x16/apps/a", .{}) == null);
    try std.testing.expect(l.find("", .{}) == null);
    // An absolute path is used as it is, when it is a file.
    const abs = fx.abs("pixmaps/d.png");
    defer gpa.free(abs);
    try std.testing.expectEqualStrings(abs, l.find(abs, .{}).?.path.slice());
    try std.testing.expect(l.find("/nonexistent/x.png", .{}) == null);

    // An unknown theme still finds hicolor's icons.
    var u: Lookup = .init(gpa, bases, "NoSuchTheme");
    defer u.deinit();
    try std.testing.expect(u.find("c", .{}) != null);
    try std.testing.expect(u.find("a", .{}) == null);

    // A cycle in Inherits ends.
    try fx.file("icons/Loop/index.theme", "[Icon Theme]\nName=Loop\nInherits=Loop,Test\nDirectories=\n");
    var cyc: Lookup = .init(gpa, bases, "Loop");
    defer cyc.deinit();
    try std.testing.expectEqual(@as(usize, 4), cyc.themeIds(&ids).len);

    // The Settings list: themes with app icons, not hidden; hicolor last.
    try fx.file("icons/Hide/index.theme", "[Icon Theme]\nName=Hide\nHidden=true\nDirectories=a\n[a]\nSize=16\nContext=Applications\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const themes = try listThemes(arena.allocator(), bases);
    try std.testing.expectEqual(@as(usize, 2), themes.len);
    try std.testing.expectEqualStrings("Test", themes[0].id);
    try std.testing.expectEqualStrings("hicolor", themes[1].id);
    try std.testing.expect(installed(bases, "Parent"));
}

test "base folders come from the environment in the spec's order, once each" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const b = try Bases.fromEnv(arena.allocator(), "/home/u", null, "/home/u/.local/share:/var/lib/flatpak/exports/share:/usr/share/:relative");
    try std.testing.expectEqual(@as(usize, 4), b.dirs.len);
    try std.testing.expectEqualStrings("/home/u/.icons", b.dirs[0]);
    try std.testing.expectEqualStrings("/home/u/.local/share/icons", b.dirs[1]);
    try std.testing.expectEqualStrings("/var/lib/flatpak/exports/share/icons", b.dirs[2]);
    try std.testing.expectEqualStrings("/usr/share/icons", b.dirs[3]);
    try std.testing.expectEqualStrings("/usr/share/pixmaps", b.pixmaps[0]);
}
