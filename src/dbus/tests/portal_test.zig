//! Tests of the portal appearance reader against the fake bus, which plays the bus and the
//! portal (owner ":1.20").

const std = @import("std");
const wire = @import("../wire.zig");
const conn = @import("../conn.zig");
const bus = @import("../bus.zig");
const portal = @import("../portal.zig");
const fake_bus = @import("../testing.zig");
const testing = std.testing;
const Conn = conn.Conn;

var fake: fake_bus.FakeBus = .{};
var mem: fake_bus.TestBuffers = .{};
const portal_owner = ":1.20";

fn start(c: *Conn) !void {
    fake = .{};
    fake.setOwner(portal.portal_name, portal_owner);
    try fake.start(c, mem.buffers());
    _ = try fake_bus.nextOf(c); // NameAcquired
}

/// Lets the app handle everything that came, as its loop would. Returns what changed.
fn pump(c: *Conn, a: *portal.Appearance) !portal.Changed {
    var all: portal.Changed = .{};
    // Give the client a moment to read what the fake sent.
    var fds = [_]std.os.linux.pollfd{c.pollfd()};
    try @import("os").sys.poll(&fds, 50 * std.time.ns_per_ms);
    try c.pump(fds[0].revents);
    while (try c.next()) |m| {
        const ch = a.handle(c, &m);
        all.color_scheme = all.color_scheme or ch.color_scheme;
        all.accent = all.accent or ch.accent;
        all.contrast = all.contrast or ch.contrast;
        all.still = all.still or ch.still;
        all.middle_paste = all.middle_paste or ch.middle_paste;
    }
    return all;
}

/// Reads the app's next portal read (answering the bus's own calls on the way) and checks it.
fn expectRead(member: []const u8, key: []const u8) !wire.Message {
    const m = try fake.receiveOther();
    try testing.expect(m.is(portal.settings_interface, member));
    try testing.expectEqualStrings(portal.portal_name, m.destination);
    try testing.expectEqualStrings(portal.portal_path, m.path);
    var r = m.body();
    const gnome = std.mem.eql(u8, key, "enable-animations") or std.mem.eql(u8, key, "gtk-enable-primary-paste");
    try testing.expectEqualStrings(if (gnome) portal.gnome_namespace else portal.appearance_namespace, try r.string());
    try testing.expectEqualStrings(key, try r.string());
    return m;
}

fn replyCount(m: *const wire.Message, value: u32, wrapped: bool) void {
    var w = fake.replyFrom(portal_owner, m, "v");
    if (wrapped) w.variant("v");
    w.variant("u");
    w.uint32(value);
    fake.send(&w);
}

fn replyAnimations(m: *const wire.Message, on: bool, wrapped: bool) void {
    var w = fake.replyFrom(portal_owner, m, "v");
    if (wrapped) w.variant("v");
    w.variant("b");
    w.boolean(on);
    fake.send(&w);
}

fn replyAccent(m: *const wire.Message, rgb: [3]f64, wrapped: bool) void {
    var w = fake.replyFrom(portal_owner, m, "v");
    if (wrapped) w.variant("v");
    w.variant("(ddd)");
    w.beginStruct();
    for (rgb) |v| w.double(v);
    fake.send(&w);
}

test "ReadOne gives the scheme, accent, contrast and less motion; the rules ask only for the portal" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    try testing.expect(!a.known);
    var m = try expectRead("ReadOne", "color-scheme");
    replyCount(&m, 1, false);
    m = try expectRead("ReadOne", "accent-color");
    replyAccent(&m, .{ 0.2, 0.4, 0.8 }, false);
    m = try expectRead("ReadOne", "contrast");
    replyCount(&m, 1, false);
    m = try expectRead("ReadOne", "reduced-motion");
    replyCount(&m, 1, false);
    m = try expectRead("ReadOne", "enable-animations");
    replyAnimations(&m, true, false);
    _ = try expectRead("ReadOne", "gtk-enable-primary-paste");
    const changed = try pump(&c, &a);
    try testing.expect(changed.color_scheme and changed.accent and changed.contrast and changed.any() and a.still);
    try testing.expect(a.known);
    try testing.expect(a.prefersDark());
    try testing.expectEqual(portal.Contrast.high, a.contrast);
    try testing.expectEqual(@as(f64, 0.4), a.accent.?.g);
    try testing.expectEqualStrings(portal_owner, a.owner().?);
    try testing.expectEqualStrings("type='signal',sender='org.freedesktop.portal.Desktop',interface='org.freedesktop.portal.Settings',member='SettingChanged',path='/org/freedesktop/portal/desktop',arg0='org.freedesktop.appearance'", fake.match(0));
    try testing.expectEqualStrings("type='signal',sender='org.freedesktop.portal.Desktop',interface='org.freedesktop.portal.Settings',member='SettingChanged',path='/org/freedesktop/portal/desktop',arg0='org.gnome.desktop.interface'", fake.match(1));
    try testing.expectEqualStrings("type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.freedesktop.portal.Desktop'", fake.match(2));
}

test "an answer that comes before the portal is known isn't believed" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    var m = try expectRead("ReadOne", "color-scheme");
    // The bus has said who the portal is by now, but the app hasn't read it yet.
    var forged = fake.replyFrom(":1.66", &m, "v");
    forged.variant("u");
    forged.uint32(1);
    fake.send(&forged);
    var seen = false;
    for (0..5) |_| {
        const got = try fake_bus.nextOf(&c);
        if (std.mem.eql(u8, got.sender, ":1.66")) seen = true;
        if (got.kind == .reply and std.mem.eql(u8, got.sender, bus.bus_name) and std.mem.eql(u8, got.signature, "s")) continue; // held back
        try testing.expect(!a.handle(&c, &got).any());
    }
    try testing.expect(seen and !a.known);
    // The real one still counts, once the owner is known.
    @memcpy(a.owner_buf[0..portal_owner.len], portal_owner);
    a.owner_len = portal_owner.len;
    replyCount(&m, 2, false);
    try testing.expect((try pump(&c, &a)).color_scheme);
    try testing.expectEqual(portal.ColorScheme.prefer_light, a.color_scheme);
}

test "an older portal without ReadOne is read with Read, whose value comes wrapped" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    var asks: [6]wire.Message = undefined;
    for (&asks, [_][]const u8{ "color-scheme", "accent-color", "contrast", "reduced-motion", "enable-animations", "gtk-enable-primary-paste" }) |*ask, key| ask.* = try expectRead("ReadOne", key);
    // The reads are kept in the fake's buffer; answer each with UnknownMethod.
    for (&asks) |*ask| fake.failFrom(portal_owner, ask, bus.errors.unknown_method, "no ReadOne here");
    _ = try pump(&c, &a);
    var m = try expectRead("Read", "color-scheme");
    replyCount(&m, 2, true);
    m = try expectRead("Read", "accent-color");
    replyAccent(&m, .{ 1, 0, 0 }, true);
    m = try expectRead("Read", "contrast");
    replyCount(&m, 0, false); // unwrapped answers work too
    m = try expectRead("Read", "reduced-motion");
    replyCount(&m, 0, true);
    m = try expectRead("Read", "enable-animations");
    replyAnimations(&m, false, true);
    m = try expectRead("Read", "gtk-enable-primary-paste");
    replyAnimations(&m, false, true); // a yes or no too
    const changed = try pump(&c, &a);
    try testing.expect(changed.color_scheme and changed.accent and !changed.contrast and a.still);
    try testing.expect(changed.middle_paste and !a.middle_paste);
    try testing.expectEqual(portal.ColorScheme.prefer_light, a.color_scheme);
    try testing.expectEqual(@as(f64, 1), a.accent.?.r);
}

test "SettingChanged is followed only from the portal, and only for appearance" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    // Settings the portal doesn't have: defaults stay, nothing changes.
    for ([_][]const u8{ "color-scheme", "accent-color", "contrast", "reduced-motion", "enable-animations", "gtk-enable-primary-paste" }) |key| {
        const m = try expectRead("ReadOne", key);
        fake.failFrom(portal_owner, &m, portal.not_found, "not set");
    }
    try testing.expect(!(try pump(&c, &a)).any());
    try testing.expect(!a.known);
    try testing.expect(a.accent == null);

    const Case = struct { sender: []const u8, namespace: []const u8, key: []const u8, value: u32, counts: bool };
    for ([_]Case{
        .{ .sender = ":1.66", .namespace = portal.appearance_namespace, .key = "color-scheme", .value = 1, .counts = false },
        .{ .sender = portal_owner, .namespace = "org.gnome.desktop.interface", .key = "color-scheme", .value = 1, .counts = false },
        .{ .sender = portal_owner, .namespace = portal.appearance_namespace, .key = "text-size", .value = 1, .counts = false },
        .{ .sender = portal_owner, .namespace = portal.appearance_namespace, .key = "color-scheme", .value = 1, .counts = true },
        .{ .sender = portal_owner, .namespace = portal.appearance_namespace, .key = "color-scheme", .value = 1, .counts = false }, // the same again
        .{ .sender = portal_owner, .namespace = portal.appearance_namespace, .key = "color-scheme", .value = 7, .counts = true }, // unknown: no preference
    }) |case| {
        var s = fake.signal(case.sender, portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(case.namespace);
        s.string(case.key);
        s.variant("u");
        s.uint32(case.value);
        fake.send(&s);
        const changed = try pump(&c, &a);
        try testing.expectEqual(case.counts, changed.color_scheme);
    }
    try testing.expectEqual(portal.ColorScheme.no_preference, a.color_scheme);

    // An accent out of range is "no accent"; one in range is kept.
    for ([_][3]f64{ .{ 0.5, 0.5, 0.5 }, .{ -1, 0.5, 0.5 }, .{ 0.1, std.math.nan(f64), 0.1 } }, [_]bool{ true, false, false }) |rgb, kept| {
        var s = fake.signal(portal_owner, portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(portal.appearance_namespace);
        s.string("accent-color");
        s.variant("(ddd)");
        s.beginStruct();
        for (rgb) |v| s.double(v);
        fake.send(&s);
        _ = try pump(&c, &a);
        try testing.expectEqual(kept, a.accent != null);
    }
    // A value of the wrong type is ignored.
    var s = fake.signal(portal_owner, portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
    s.string(portal.appearance_namespace);
    s.string("contrast");
    s.variant("s");
    s.string("high");
    fake.send(&s);
    try testing.expect(!(try pump(&c, &a)).any());
}

test "either way to ask for less motion counts, and both have to be over" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    for ([_][]const u8{ "color-scheme", "accent-color", "contrast", "reduced-motion", "enable-animations", "gtk-enable-primary-paste" }) |key| {
        fake.failFrom(portal_owner, &(try expectRead("ReadOne", key)), portal.not_found, "not set");
    }
    _ = try pump(&c, &a);
    for ([_]struct { portal.Key, bool, bool, bool }{
        .{ .animations, true, true, true },
        .{ .still, true, true, false },
        .{ .animations, false, true, false },
        .{ .still, false, false, true },
    }) |case| {
        const key, const less, const still, const news = case;
        var s = fake.signal(portal_owner, portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
        s.string(key.namespace());
        s.string(key.name());
        if (key == .still) {
            s.variant("u");
            s.uint32(@intFromBool(less));
        } else {
            s.variant("b");
            s.boolean(!less);
        }
        fake.send(&s);
        try testing.expectEqual(news, (try pump(&c, &a)).still);
        try testing.expectEqual(still, a.still);
    }
}

test "a restarted portal is believed under its new name, and read again" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    for ([_][]const u8{ "color-scheme", "accent-color", "contrast", "reduced-motion", "enable-animations", "gtk-enable-primary-paste" }) |key| {
        const m = try expectRead("ReadOne", key);
        replyCount(&m, 0, false);
    }
    _ = try pump(&c, &a);
    // The portal goes, and comes back as :1.21. The old name's signals no longer count.
    var gone = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    gone.string(portal.portal_name);
    gone.string(portal_owner);
    gone.string(":1.21");
    fake.send(&gone);
    _ = try pump(&c, &a);
    try testing.expectEqualStrings(":1.21", a.owner().?);
    const m = try expectRead("ReadOne", "color-scheme");
    var w = fake.replyFrom(":1.21", &m, "v");
    w.variant("u");
    w.uint32(1);
    fake.send(&w);
    try testing.expect((try pump(&c, &a)).color_scheme);
    var s = fake.signal(portal_owner, portal.portal_path, portal.settings_interface, "SettingChanged", "ssv");
    s.string(portal.appearance_namespace);
    s.string("color-scheme");
    s.variant("u");
    s.uint32(2);
    fake.send(&s);
    try testing.expect(!(try pump(&c, &a)).any());
    try testing.expect(a.prefersDark());
    // A NameOwnerChanged someone else sent changes nothing.
    var forged = fake.signal(":1.66", bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    forged.string(portal.portal_name);
    forged.string(":1.21");
    forged.string(":1.66");
    fake.send(&forged);
    _ = try pump(&c, &a);
    try testing.expectEqualStrings(":1.21", a.owner().?);
}

test "an old portal's late answer can't undo the new one's, and keys it lacks go back to their defaults" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var a: portal.Appearance = .{};
    try testing.expect(a.start(&c));
    const scheme = try expectRead("ReadOne", "color-scheme");
    const accent = try expectRead("ReadOne", "accent-color");
    replyAccent(&accent, .{ 0.2, 0.4, 0.8 }, false);
    const contrast = try expectRead("ReadOne", "contrast");
    replyCount(&contrast, 1, false);
    replyCount(&(try expectRead("ReadOne", "reduced-motion")), 1, false);
    replyAnimations(&(try expectRead("ReadOne", "enable-animations")), false, false);
    replyAnimations(&(try expectRead("ReadOne", "gtk-enable-primary-paste")), false, false);
    _ = try pump(&c, &a);
    try testing.expect(a.accent != null and a.contrast == .high and a.still);
    // The portal restarts while its answer about the scheme is still on its way (zui review
    // 2026-12-11, ZUI-10).
    var gone = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    gone.string(portal.portal_name);
    gone.string(portal_owner);
    gone.string(":1.21");
    fake.send(&gone);
    _ = try pump(&c, &a);
    const new_scheme = try expectRead("ReadOne", "color-scheme");
    var w = fake.replyFrom(":1.21", &new_scheme, "v");
    w.variant("u");
    w.uint32(2);
    fake.send(&w);
    // The new portal has nothing else.
    fake.failFrom(":1.21", &(try expectRead("ReadOne", "accent-color")), portal.not_found, "no such key");
    fake.failFrom(":1.21", &(try expectRead("ReadOne", "contrast")), portal.not_found, "no such key");
    fake.failFrom(":1.21", &(try expectRead("ReadOne", "reduced-motion")), portal.not_found, "no such key");
    fake.failFrom(":1.21", &(try expectRead("ReadOne", "enable-animations")), portal.not_found, "no such key");
    fake.failFrom(":1.21", &(try expectRead("ReadOne", "gtk-enable-primary-paste")), portal.not_found, "no such key");
    const changed = try pump(&c, &a);
    try testing.expect(changed.color_scheme and changed.accent and changed.contrast and changed.still and changed.middle_paste and a.middle_paste);
    try testing.expectEqual(portal.ColorScheme.prefer_light, a.color_scheme);
    try testing.expect(a.accent == null);
    try testing.expect(a.contrast == .normal and !a.still);
    // The old portal's answer arrives late: it changes nothing.
    replyCount(&scheme, 1, false);
    try testing.expect(!(try pump(&c, &a)).any());
    try testing.expect(!a.prefersDark());
}

test "keys have their portal names" {
    try testing.expectEqualStrings("color-scheme", portal.Key.color_scheme.name());
    try testing.expectEqualStrings("accent-color", portal.Key.accent.name());
    try testing.expectEqualStrings("contrast", portal.Key.contrast.name());
    try testing.expectEqualStrings("reduced-motion", portal.Key.still.name());
}
