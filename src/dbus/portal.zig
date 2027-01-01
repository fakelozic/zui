//! The desktop's appearance from the freedesktop portal: `org.freedesktop.appearance`'s
//! `color-scheme`, `accent-color`, `contrast` and `reduced-motion`, read through
//! `org.freedesktop.portal.Settings` and followed through its `SettingChanged` signal
//! (PLAN.md §4.9).
//!
//! `ReadOne` (portal version 2) is asked first; a portal that doesn't have it gets the older
//! `Read`, whose answer some portals wrap in one more variant. `SettingChanged` is believed
//! only from the portal's current owner (anyone can send a signal to us), which comes from
//! `GetNameOwner` and `NameOwnerChanged`; when the portal restarts, everything is read again.
//! Answers count only from the current owner, and a restart forgets the calls still out, so an
//! old portal's late answer can't undo the new one's. A key the portal answers with an error
//! (`NotFound`) goes back to its default (zui review 2026-12-11, ZUI-10).
//!
//! A desktop can have a setting of its own beside these, for its own apps: `Own` names it, and `Numbers` is what it says.
//!
//! New in zui: ryos's Settings app was to have read the portal (its PLAN.md), but no app has
//! this code yet. Written from the portal's documentation (`org.freedesktop.portal.Settings`,
//! version 2) and tested against the fake bus.

const std = @import("std");
const wire = @import("wire.zig");
const bus = @import("bus.zig");
const Conn = @import("conn.zig").Conn;

/// The portal's well-known name.
pub const portal_name = "org.freedesktop.portal.Desktop";
/// The portal's object.
pub const portal_path = "/org/freedesktop/portal/desktop";
/// The settings interface.
pub const settings_interface = "org.freedesktop.portal.Settings";
/// The namespace the appearance settings live in.
pub const appearance_namespace = "org.freedesktop.appearance";
/// GNOME's own settings, which its portal and GTK's pass on under their own names: `enable-animations` and
/// `gtk-enable-primary-paste` are read here.
pub const gnome_namespace = "org.gnome.desktop.interface";
/// Where GNOME keeps `button-layout`.
pub const gnome_windows_namespace = "org.gnome.desktop.wm.preferences";
/// The portal's error for a setting it doesn't have.
pub const not_found = "org.freedesktop.portal.Error.NotFound";

/// Dark or light, as the user chose.
pub const ColorScheme = enum(u32) {
    /// No choice made: the app picks (usually light).
    no_preference = 0,
    /// Dark.
    prefer_dark = 1,
    /// Light.
    prefer_light = 2,
    _,
};

/// Whether the user asked for more contrast.
pub const Contrast = enum(u32) {
    /// No preference.
    normal = 0,
    /// Higher contrast.
    high = 1,
    _,
};

/// An accent colour: red, green and blue from 0 to 1, in sRGB.
pub const Rgb = struct {
    /// Red.
    r: f64,
    /// Green.
    g: f64,
    /// Blue.
    b: f64,
};

/// A setting that only one desktop has, for apps that belong to it: a list of numbers, `au` on the bus. What they mean is between
/// that desktop and its apps: colours, for instance.
pub const Own = struct {
    /// What the desktop calls itself in `$XDG_CURRENT_DESKTOP`. Nobody else is asked.
    desktop: []const u8,
    /// Where its portal keeps the setting, such as "org.example.appearance".
    namespace: []const u8,
    /// The setting's name there.
    key: []const u8,
};

/// What an `Own` setting says.
pub const Numbers = struct {
    all: [most]u32 = @splat(0),
    len: u8 = 0,

    /// As many as are kept; what comes behind them isn't read.
    pub const most = 16;

    /// The numbers; empty until the desktop has said some.
    pub fn slice(n: *const Numbers) []const u32 {
        return n.all[0..n.len];
    }

    /// Writes a value as the portal tells it, for the desktop's side and for tests.
    pub fn write(w: *wire.Writer, numbers: []const u32) void {
        w.variant("au");
        const all = w.beginArray(4);
        for (numbers) |v| w.uint32(v);
        w.endArray(all);
    }

    fn read(r: *wire.Reader) ?Numbers {
        const end = r.arrayEnd(4) catch return null;
        var n: Numbers = .{};
        while (r.pos < end and n.len < most) : (n.len += 1) n.all[n.len] = r.uint32() catch return null;
        return n;
    }
};

/// A few words of a setting.
pub const Words = struct {
    all: [most]u8 = @splat(0),
    len: u8 = 0,

    /// As many bytes as are kept; what comes behind them is cut.
    pub const most = 96;

    /// Keeps `words`.
    pub fn of(words: []const u8) Words {
        var w: Words = .{};
        w.len = @intCast(@min(words.len, most));
        @memcpy(w.all[0..w.len], words[0..w.len]);
        return w;
    }

    /// Them.
    pub fn slice(w: *const Words) []const u8 {
        return w.all[0..w.len];
    }
};

/// Which settings an update changed.
pub const Changed = struct {
    /// `color_scheme` changed.
    color_scheme: bool = false,
    /// `accent` changed.
    accent: bool = false,
    /// `contrast` changed.
    contrast: bool = false,
    /// `still` changed.
    still: bool = false,
    /// `middle_paste` changed.
    middle_paste: bool = false,
    /// `buttons` changed.
    buttons: bool = false,
    /// `own` changed.
    own: bool = false,

    /// True if anything changed: the app redraws with its new theme.
    pub fn any(c: Changed) bool {
        return c.color_scheme or c.accent or c.contrast or c.still or c.middle_paste or c.buttons or c.own;
    }
};

/// The standard settings this reads.
pub const Key = enum {
    /// `color-scheme`.
    color_scheme,
    /// `accent-color`.
    accent,
    /// `contrast`.
    contrast,
    /// `reduced-motion`.
    still,
    /// GNOME's `enable-animations`, which says the same the other way round. Where only GTK's portal answers, nothing else does.
    animations,
    /// GNOME's `gtk-enable-primary-paste`: the middle button pastes.
    middle_paste,
    /// GNOME's `button-layout`: which buttons windows have, and where.
    buttons,

    /// The key's name in the portal.
    pub fn name(k: Key) []const u8 {
        return switch (k) {
            .color_scheme => "color-scheme",
            .accent => "accent-color",
            .contrast => "contrast",
            .still => "reduced-motion",
            .animations => "enable-animations",
            .middle_paste => "gtk-enable-primary-paste",
            .buttons => "button-layout",
        };
    }

    /// The namespace it lives in.
    pub fn namespace(k: Key) []const u8 {
        return switch (k) {
            .animations, .middle_paste => gnome_namespace,
            .buttons => gnome_windows_namespace,
            else => appearance_namespace,
        };
    }

    fn of(space: []const u8, text: []const u8) ?Key {
        for (std.enums.values(Key)) |k| {
            if (std.mem.eql(u8, text, k.name()) and std.mem.eql(u8, space, k.namespace())) return k;
        }
        return null;
    }
};

const Ask = union(enum) {
    owner,
    read_one: What,
    read: What,
};

/// A standard setting, or the desktop's own.
const What = union(enum) { key: Key, own };

/// The appearance settings, kept up to date. Start it once the connection is made (it may
/// still be signing in), then hand it every message.
pub const Appearance = struct {
    /// Dark, light, or no preference. `no_preference` until the portal says otherwise.
    color_scheme: ColorScheme = .no_preference,
    /// The accent colour, or null when the portal has none (or none in range).
    accent: ?Rgb = null,
    /// The contrast preference.
    contrast: Contrast = .normal,
    /// The user asked for less motion, or switched animations off.
    still: bool = false,
    less_motion: bool = false,
    no_animations: bool = false,
    /// The middle button pastes the words picked last. True unless the person switched it off.
    middle_paste: bool = true,
    /// Which buttons windows have, and where, as GNOME writes it: "icon:minimize,maximize,close". Null: nobody said.
    buttons: ?Words = null,
    /// Ask for `buttons` too. Set it before `start`.
    asks_buttons: bool = false,
    /// What the desktop's own setting says; none until it has said something.
    own: Numbers = .{},
    /// That setting. Name it before `start`, and it is asked for too.
    asks: ?Own = null,
    /// The portal answered at least one read: the values above are the desktop's, not defaults.
    known: bool = false,
    owner_buf: [255]u8 = undefined,
    owner_len: usize = 0,
    pending: bus.Pending(Ask, 12) = .{},

    /// Subscribes to changes and asks for the current values. False if a message didn't fit.
    pub fn start(a: *Appearance, c: *Conn) bool {
        var ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = appearance_namespace }) != null;
        ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = gnome_namespace }) != null and ok;
        if (a.asks_buttons) ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = gnome_windows_namespace }) != null and ok;
        if (a.asks) |o| ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = o.namespace }) != null and ok;
        ok = bus.addMatch(c, .{ .sender = bus.bus_name, .interface = bus.bus_name, .member = "NameOwnerChanged", .arg0 = portal_name }) != null and ok;
        ok = a.pending.expectFromBus(bus.getNameOwner(c, portal_name), .owner) and ok;
        return a.readAll(c) and ok;
    }

    /// Whether every question that was asked is answered (or can't be any more).
    pub fn settled(a: *const Appearance) bool {
        return a.pending.count == 0;
    }

    /// The portal's current unique name, once known.
    pub fn owner(a: *const Appearance) ?[]const u8 {
        return if (a.owner_len == 0) null else a.owner_buf[0..a.owner_len];
    }

    /// True for a dark theme.
    pub fn prefersDark(a: *const Appearance) bool {
        return a.color_scheme == .prefer_dark;
    }

    fn readAll(a: *Appearance, c: *Conn) bool {
        var ok = true;
        for (std.enums.values(Key)) |k| if (k != .buttons or a.asks_buttons) {
            ok = a.ask(c, .{ .key = k }, true) and ok;
        };
        if (a.asks != null) ok = a.ask(c, .own, true) and ok;
        return ok;
    }

    fn ask(a: *Appearance, c: *Conn, k: What, one: bool) bool {
        const space, const name = switch (k) {
            .key => |x| .{ x.namespace(), x.name() },
            .own => .{ a.asks.?.namespace, a.asks.?.key },
        };
        const serial = c.call(portal_name, portal_path, settings_interface, if (one) "ReadOne" else "Read", "ss", .{ space, name });
        return a.pending.expect(serial, if (one) .{ .read_one = k } else .{ .read = k });
    }

    /// Looks at `m`: an answer to one of its calls, `SettingChanged`, or the portal coming or
    /// going. Returns what changed (nothing for messages that aren't its own).
    pub fn handle(a: *Appearance, c: *Conn, m: *const wire.Message) Changed {
        // The bus says who the portal is before it passes the first question on, so an answer from someone before that
        // is nobody's.
        if (a.pending.takeFrom(m, a.owner() orelse "")) |what| {
            // The bus saying that the portal is gone says nothing about the setting.
            if (what != .owner) if (a.owner()) |from| if (!std.mem.eql(u8, m.sender, from)) return .{};
            return a.answered(c, m, what);
        }
        if (bus.nameOwnerChanged(m)) |change| {
            if (!std.mem.eql(u8, change.name, portal_name)) return .{};
            a.setOwner(change.new);
            // A new portal: what the old one said may not hold, and its calls still out (the
            // owner asked for at start too) are answered by the old one, or never.
            a.pending.clear();
            if (change.new.len > 0) _ = a.readAll(c);
            return .{};
        }
        if (m.kind == .signal and m.is(settings_interface, "SettingChanged") and std.mem.eql(u8, m.signature, "ssv")) {
            const from = a.owner() orelse return .{};
            if (!std.mem.eql(u8, m.sender, from)) return .{};
            var r = m.body();
            const namespace = r.string() catch return .{};
            const name = r.string() catch return .{};
            if (a.asks) |o| if (std.mem.eql(u8, namespace, o.namespace) and std.mem.eql(u8, name, o.key)) return a.take(.own, &r, false);
            return a.take(.{ .key = Key.of(namespace, name) orelse return .{} }, &r, false);
        }
        return .{};
    }

    fn answered(a: *Appearance, c: *Conn, m: *const wire.Message, what: Ask) Changed {
        switch (what) {
            .owner => {
                if (m.kind == .reply and std.mem.eql(u8, m.signature, "s")) {
                    var r = m.body();
                    a.setOwner(r.string() catch "");
                }
                return .{};
            },
            .read_one, .read => |k| {
                if (m.kind == .failure) {
                    // An older portal (version 1) has only Read.
                    if (what == .read_one and std.mem.eql(u8, m.error_name, bus.errors.unknown_method)) {
                        _ = a.ask(c, k, false);
                        return .{};
                    }
                    // It doesn't have the key (`NotFound`, or anything else): the default, even
                    // if an earlier portal said otherwise.
                    return a.reset(k);
                }
                if (!std.mem.eql(u8, m.signature, "v")) return .{};
                var r = m.body();
                return a.take(k, &r, what == .read);
            },
        }
    }

    fn setOwner(a: *Appearance, name: []const u8) void {
        const n = @min(name.len, a.owner_buf.len);
        @memcpy(a.owner_buf[0..n], name[0..n]);
        a.owner_len = n;
    }

    /// Keeps the two ways to ask for less motion. True if `still` changed.
    fn calm(a: *Appearance, less_motion: bool, no_animations: bool) bool {
        a.less_motion = less_motion;
        a.no_animations = no_animations;
        const was = a.still;
        a.still = less_motion or no_animations;
        return was != a.still;
    }

    /// Puts the key back to its default.
    fn reset(a: *Appearance, what: What) Changed {
        var changed: Changed = .{};
        switch (what) {
            .own => {
                changed.own = a.own.len > 0;
                a.own = .{};
            },
            .key => |k| switch (k) {
                .color_scheme => {
                    changed.color_scheme = a.color_scheme != .no_preference;
                    a.color_scheme = .no_preference;
                },
                .contrast => {
                    changed.contrast = a.contrast != .normal;
                    a.contrast = .normal;
                },
                .still => changed.still = a.calm(false, a.no_animations),
                .animations => changed.still = a.calm(a.less_motion, false),
                .middle_paste => {
                    changed.middle_paste = !a.middle_paste;
                    a.middle_paste = true;
                },
                .buttons => {
                    changed.buttons = a.buttons != null;
                    a.buttons = null;
                },
                .accent => {
                    changed.accent = a.accent != null;
                    a.accent = null;
                },
            },
        }
        return changed;
    }

    /// Reads one value from `r` (at a variant) into the key's field.
    fn take(a: *Appearance, what: What, r: *wire.Reader, unwrap: bool) Changed {
        var sig = r.variant() catch return .{};
        // `Read` answers `v`, and portals put the value in one more variant inside it.
        if (unwrap and std.mem.eql(u8, sig, "v")) sig = r.variant() catch return .{};
        var changed: Changed = .{};
        switch (what) {
            .own => {
                if (!std.mem.eql(u8, sig, "au")) return .{};
                const next = Numbers.read(r) orelse return .{};
                a.known = true;
                changed.own = !std.meta.eql(next, a.own);
                a.own = next;
            },
            .key => |k| switch (k) {
                .color_scheme => {
                    const raw = readCount(r, sig) orelse return .{};
                    a.known = true;
                    // Values the spec doesn't name are "no preference".
                    const next: ColorScheme = if (raw <= 2) @fromBackingInt(raw) else .no_preference;
                    changed.color_scheme = next != a.color_scheme;
                    a.color_scheme = next;
                },
                .contrast => {
                    const raw = readCount(r, sig) orelse return .{};
                    a.known = true;
                    const next: Contrast = if (raw <= 1) @fromBackingInt(raw) else .normal;
                    changed.contrast = next != a.contrast;
                    a.contrast = next;
                },
                .still => {
                    const raw = readCount(r, sig) orelse return .{};
                    a.known = true;
                    changed.still = a.calm(raw == 1, a.no_animations);
                },
                .animations => {
                    if (!std.mem.eql(u8, sig, "b")) return .{};
                    const on = r.boolean() catch return .{};
                    changed.still = a.calm(a.less_motion, !on);
                },
                .middle_paste => {
                    if (!std.mem.eql(u8, sig, "b")) return .{};
                    const on = r.boolean() catch return .{};
                    changed.middle_paste = on != a.middle_paste;
                    a.middle_paste = on;
                },
                .buttons => {
                    if (!std.mem.eql(u8, sig, "s")) return .{};
                    const next: Words = .of(r.string() catch return .{});
                    changed.buttons = !std.meta.eql(@as(?Words, next), a.buttons);
                    a.buttons = next;
                },
                .accent => {
                    if (!std.mem.eql(u8, sig, "(ddd)")) return .{};
                    r.alignTo(8) catch return .{};
                    const rgb: Rgb = .{ .r = r.double() catch return .{}, .g = r.double() catch return .{}, .b = r.double() catch return .{} };
                    a.known = true;
                    // Out of range (or not a number) means "no accent", as the spec says.
                    const in_range = for ([_]f64{ rgb.r, rgb.g, rgb.b }) |v| {
                        if (!(v >= 0 and v <= 1)) break false;
                    } else true;
                    const next: ?Rgb = if (in_range) rgb else null;
                    changed.accent = !std.meta.eql(next, a.accent);
                    a.accent = next;
                },
            },
        }
        return changed;
    }
};

/// A `u` (or an `i`, which some portals send) as a count; null for anything else.
fn readCount(r: *wire.Reader, sig: []const u8) ?u32 {
    if (std.mem.eql(u8, sig, "u")) return r.uint32() catch null;
    if (std.mem.eql(u8, sig, "i")) {
        const v = r.int32() catch return null;
        return if (v < 0) std.math.maxInt(u32) else @intCast(v);
    }
    return null;
}
