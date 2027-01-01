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
//! RyOS has a setting of its own beside these, for its own apps: `Colors`, all it is drawn with.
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
/// The namespace RyOS tells its own apps the colours it is drawn with in (`Colors`). No other desktop has it.
pub const ryokenstein_namespace = "org.ryokenstein.appearance";
/// GNOME's own settings, which its portal and GTK's pass on under their own names. Only `enable-animations` is read here.
pub const gnome_namespace = "org.gnome.desktop.interface";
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

/// The colours RyOS is drawn with, each 0xRRGGBB, already the right ones for its dark or light. The accent
/// colour everybody is told is only `hot`. For `draw.glow.Accent`, which has the same names.
pub const Colors = struct {
    /// What is chosen or switched on, and letters on it.
    hot: u24,
    hot_ink: u24,
    /// Links, signs, and what is ready to be typed into.
    cool: u24,
    /// The light: its body, its depth, and the colour low in it.
    blue: u24,
    deep: u24,
    warm: u24,

    /// As the portal is told them: `au`, in the order above.
    pub fn write(c: Colors, w: *wire.Writer) void {
        w.variant("au");
        const all = w.beginArray(4);
        inline for (@typeInfo(Colors).@"struct".field_names) |name| w.uint32(@field(c, name));
        w.endArray(all);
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
    /// `colors` changed.
    colors: bool = false,

    /// True if anything changed: the app redraws with its new theme.
    pub fn any(c: Changed) bool {
        return c.color_scheme or c.accent or c.contrast or c.still or c.colors;
    }
};

/// The settings this reads.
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
    /// `colors`, RyOS's own.
    colors,

    /// The key's name in the portal.
    pub fn name(k: Key) []const u8 {
        return switch (k) {
            .color_scheme => "color-scheme",
            .accent => "accent-color",
            .contrast => "contrast",
            .still => "reduced-motion",
            .animations => "enable-animations",
            .colors => "colors",
        };
    }

    /// The namespace it lives in.
    pub fn namespace(k: Key) []const u8 {
        return switch (k) {
            .colors => ryokenstein_namespace,
            .animations => gnome_namespace,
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
    read_one: Key,
    read: Key,
};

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
    /// RyOS's own colours; null on any other desktop. Asked for only with `with_colors`.
    colors: ?Colors = null,
    /// Set it before `start` to ask for `colors` too.
    with_colors: bool = false,
    /// The portal answered at least one read: the values above are the desktop's, not defaults.
    known: bool = false,
    owner_buf: [255]u8 = undefined,
    owner_len: usize = 0,
    pending: bus.Pending(Ask, 12) = .{},

    /// Subscribes to changes and asks for the current values. False if a message didn't fit.
    pub fn start(a: *Appearance, c: *Conn) bool {
        var ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = appearance_namespace }) != null;
        ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = gnome_namespace }) != null and ok;
        if (a.with_colors) ok = bus.addMatch(c, .{ .sender = portal_name, .path = portal_path, .interface = settings_interface, .member = "SettingChanged", .arg0 = ryokenstein_namespace }) != null and ok;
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
        for (std.enums.values(Key)) |k| if (k != .colors or a.with_colors) {
            ok = a.ask(c, k, true) and ok;
        };
        return ok;
    }

    fn ask(a: *Appearance, c: *Conn, k: Key, one: bool) bool {
        const serial = c.call(portal_name, portal_path, settings_interface, if (one) "ReadOne" else "Read", "ss", .{ k.namespace(), k.name() });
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
            const k = Key.of(namespace, r.string() catch return .{}) orelse return .{};
            return a.take(k, &r, false);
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
    fn reset(a: *Appearance, k: Key) Changed {
        var changed: Changed = .{};
        switch (k) {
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
            .accent => {
                changed.accent = a.accent != null;
                a.accent = null;
            },
            .colors => {
                changed.colors = a.colors != null;
                a.colors = null;
            },
        }
        return changed;
    }

    /// Reads one value from `r` (at a variant) into the key's field.
    fn take(a: *Appearance, k: Key, r: *wire.Reader, unwrap: bool) Changed {
        var sig = r.variant() catch return .{};
        // `Read` answers `v`, and portals put the value in one more variant inside it.
        if (unwrap and std.mem.eql(u8, sig, "v")) sig = r.variant() catch return .{};
        var changed: Changed = .{};
        switch (k) {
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
            .colors => {
                if (!std.mem.eql(u8, sig, "au")) return .{};
                const next = readColors(r) orelse return .{};
                a.known = true;
                changed.colors = !std.meta.eql(@as(?Colors, next), a.colors);
                a.colors = next;
            },
        }
        return changed;
    }
};

/// The colours in their order. A later RyOS may have more behind them.
fn readColors(r: *wire.Reader) ?Colors {
    const end = r.arrayEnd(4) catch return null;
    var out: Colors = undefined;
    inline for (@typeInfo(Colors).@"struct".field_names) |name| {
        if (r.pos >= end) return null;
        @field(out, name) = std.math.cast(u24, r.uint32() catch return null) orelse return null;
    }
    return out;
}

/// A `u` (or an `i`, which some portals send) as a count; null for anything else.
fn readCount(r: *wire.Reader, sig: []const u8) ?u32 {
    if (std.mem.eql(u8, sig, "u")) return r.uint32() catch null;
    if (std.mem.eql(u8, sig, "i")) {
        const v = r.int32() catch return null;
        return if (v < 0) std.math.maxInt(u32) else @intCast(v);
    }
    return null;
}
