//! Tests of the tray item and its menu, against the in-process fake bus.

const std = @import("std");
const os = @import("os");
const wire = @import("../wire.zig");
const conn = @import("../conn.zig");
const bus = @import("../bus.zig");
const tray = @import("../tray.zig");
const fake_bus = @import("../testing.zig");
const testing = std.testing;
const Conn = conn.Conn;

var fake: fake_bus.FakeBus = .{};
var mem: fake_bus.TestBuffers = .{};

/// A 2×1 icon: one red pixel, one half-transparent blue one.
const red_blue = [_]u8{ 0xff, 0xff, 0, 0, 0x80, 0, 0, 0xff };

const menu = [_]tray.MenuItem{
    .{ .id = 1, .label = "_Play" },
    .{ .id = 2, .label = "Shuffle", .kind = .checkmark, .checked = true },
    .{ .id = 3, .label = "Sound" },
    .{ .id = 31, .parent = 3, .label = "Rain", .kind = .radio, .checked = true },
    .{ .id = 32, .parent = 3, .label = "Sea", .kind = .radio, .icon_name = "weather-showers" },
    .{ .id = 4, .kind = .separator },
    .{ .id = 5, .label = "Can't", .enabled = false },
    .{ .id = 6, .label = "Gone", .visible = false },
    .{ .id = 7, .label = "Quit" },
};

const look: tray.Look = .{
    .id = "example",
    .title = "Example",
    .icon = &.{
        .{ .width = 2, .height = 1, .argb = &red_blue },
        // The wrong length: left out.
        .{ .width = 3, .height = 1, .argb = &red_blue },
    },
    .tooltip_text = "a <b>&</b> file",
    .menu = &menu,
};

const App = struct {
    tray: tray.Tray = undefined,
    objects: [2]*const bus.Object = undefined,
    server: bus.Server = undefined,

    fn init(a: *App, l: tray.Look) void {
        a.tray.init(l, 1);
        a.objects = a.tray.objects();
        a.server = .{ .objects = &a.objects };
    }
};

var app: App = .{};

fn start(c: *Conn) !void {
    fake = .{};
    fake.setOwner(tray.watcher_name, ":1.30");
    try fake.start(c, mem.buffers());
    _ = try fake_bus.nextOf(c); // NameAcquired
    app.init(look);
}

/// Sends a call from the tray host, lets the app's server handle it, and returns the answer
/// (or null when none came).
fn ask(c: *Conn, path: []const u8, interface: ?[]const u8, member: []const u8, signature: []const u8, args: anytype) !?wire.Message {
    var serial: u32 = 0;
    var w = fake.callFrom(":1.20", path, interface, member, signature, &serial);
    inline for (args) |a| {
        switch (@TypeOf(a)) {
            i32 => w.int32(a),
            []const i32 => w.value("ai", a),
            []const []const u8 => w.value("as", a),
            else => w.string(a),
        }
    }
    fake.send(&w);
    const m = try fake_bus.nextOfKind(c, .call);
    try testing.expect(app.server.handle(c, &m));
    if (!try fake.pending()) return null;
    const got = try fake.receive();
    try testing.expectEqual(serial, got.reply_serial);
    return got;
}

fn item(c: *Conn, member: []const u8, signature: []const u8, args: anytype) !wire.Message {
    return (try ask(c, tray.item_path, tray.item_interface_name, member, signature, args)).?;
}

fn menuCall(c: *Conn, member: []const u8, signature: []const u8, args: anytype) !wire.Message {
    return (try ask(c, tray.menu_path, tray.menu_interface_name, member, signature, args)).?;
}

fn expectError(m: wire.Message, name: []const u8) !void {
    try testing.expectEqual(wire.Kind.failure, m.kind);
    try testing.expectEqualStrings(name, m.error_name);
}

test "pixels convert from RGBA, tokens are checked, scrolls add up to notches" {
    var out: [8]u8 = undefined;
    tray.argbFromRgba(&out, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try testing.expectEqualSlices(u8, &.{ 4, 1, 2, 3, 8, 5, 6, 7 }, &out);

    try testing.expectEqualStrings("abc-123", tray.Token.from("abc-123").get().?);
    try testing.expect(tray.Token.from("").get() == null);
    try testing.expect(tray.Token.from("has space").get() == null);
    try testing.expect(tray.Token.from("bad\x00").get() == null);
    try testing.expect(tray.Token.from("é").get() == null);
    try testing.expect(tray.Token.from(&@as([257]u8, @splat('a'))).get() == null);
    try testing.expectEqual(@as(usize, 256), tray.Token.from(&@as([256]u8, @splat('a'))).get().?.len);

    var n: tray.Notches = .{};
    // A touchpad: small steps add up.
    try testing.expectEqual(@as(i32, 0), n.add(50));
    try testing.expectEqual(@as(i32, 0), n.add(50));
    try testing.expectEqual(@as(i32, 1), n.add(50));
    try testing.expectEqual(@as(i32, 0), n.add(-20));
    // A wheel: whole notches, one delta counts at most 4.
    try testing.expectEqual(@as(i32, -1), n.add(-120));
    // Back the other way: the leftover -20 is dropped, so 100 isn't a notch yet.
    try testing.expectEqual(@as(i32, 0), n.add(100));
    try testing.expectEqual(@as(i32, 1), n.add(20));
    try testing.expectEqual(@as(i32, 4), n.add(std.math.maxInt(i32)));
    try testing.expectEqual(@as(i32, -4), n.add(std.math.minInt(i32)));
}

test "the item takes its name, follows the watcher and registers; offline when it fails" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var name_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&name_buf, "org.kde.StatusNotifierItem-{d}-1", .{std.os.linux.getpid()});
    try testing.expectEqualStrings(expected, app.tray.busName());
    try testing.expect(!app.tray.online());

    try testing.expect(app.tray.start(&c));
    try testing.expect(app.tray.online());
    const register = try fake.receiveOther();
    try testing.expect(register.is(tray.watcher_name, "RegisterStatusNotifierItem"));
    try testing.expectEqualStrings(tray.watcher_name, register.destination);
    try testing.expectEqualStrings(tray.watcher_path, register.path);
    var r = register.body();
    try testing.expectEqualStrings(app.tray.busName(), try r.string());
    try testing.expectEqualStrings(":1.7", fake.ownerOf(app.tray.busName()).?);
    try testing.expectEqualStrings(
        "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'",
        fake.match(0),
    );
    // The name's answer is the tray's, and changes nothing.
    const name_answer = try fake_bus.nextOfKind(&c, .reply);
    try testing.expect(app.tray.handle(&c, &name_answer));
    // So is the match rule's.
    const match_answer = try fake_bus.nextOf(&c);
    try testing.expectEqual(wire.Kind.reply, match_answer.kind);
    try testing.expect(app.tray.handle(&c, &match_answer));
    // And who the watcher is.
    const owner_answer = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &owner_answer));
    try testing.expect(app.tray.online());

    // No watcher: the bus fails the call.
    fake.failFrom(bus.bus_name, &register, bus.errors.service_unknown, "no watcher");
    const failed = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &failed));
    try testing.expect(!app.tray.online());
    try testing.expectEqual(false, app.tray.nextEvent().?.registered);

    // A watcher comes: registered again, and online.
    var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string("");
    w.string(":1.30");
    fake.send(&w);
    const came = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &came));
    try testing.expect(app.tray.online());
    try testing.expectEqual(true, app.tray.nextEvent().?.watcher);
    const again = try fake.receiveOther();
    try testing.expect(again.is(tray.watcher_name, "RegisterStatusNotifierItem"));
    var answer = fake.replyFrom(":1.30", &again, "");
    fake.send(&answer);
    const registered = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &registered));
    try testing.expect(app.tray.online());
    try testing.expectEqual(true, app.tray.nextEvent().?.registered);
    try testing.expect(app.tray.nextEvent() == null);

    // Someone else's name changing, or a forged change, isn't the tray's.
    w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string("org.example.Other");
    w.string("");
    w.string(":1.31");
    fake.send(&w);
    const other = try fake_bus.nextOf(&c);
    try testing.expect(!app.tray.handle(&c, &other));
    w = fake.signal(":1.66", bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string(":1.30");
    w.string("");
    fake.send(&w);
    const forged = try fake_bus.nextOf(&c);
    try testing.expect(!app.tray.handle(&c, &forged));
    try testing.expect(app.tray.online());
}

test "started again and again on new connections, the tray goes online each time" {
    for (0..12) |n| {
        var c: Conn = undefined;
        fake = .{};
        try fake.start(&c, mem.buffers());
        defer fake.stop(&c);
        _ = try fake_bus.nextOf(&c); // NameAcquired
        if (n == 0) app.init(look);
        // The bus goes away before it answers, so what was asked stays open.
        try testing.expect(app.tray.start(&c));
        try testing.expect(app.tray.online());
        const register = try fake.receiveOther();
        try testing.expect(register.is(tray.watcher_name, "RegisterStatusNotifierItem"));
    }
}

test "only the watcher answers a registration, from the first one on" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    // The longest unique name there may be.
    const long = ":1." ++ @as([252]u8, @splat('3'));
    fake.setOwner(tray.watcher_name, long);
    try testing.expect(app.tray.start(&c));
    const register = try fake.receiveOther();
    fake.failFrom(":1.66", &register, bus.errors.failed, "forged");
    var answer = fake.replyFrom(long, &register, "");
    fake.send(&answer);
    while (app.tray.nextEvent() == null) {
        const m = try fake_bus.nextOf(&c);
        const forged = std.mem.eql(u8, m.sender, ":1.66");
        try testing.expectEqual(!forged, app.tray.handle(&c, &m));
        try testing.expect(app.tray.online());
    }
}

test "a click that opens the menu is news, like everything else" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var l = look;
    l.item_is_menu = !look.item_is_menu;
    app.tray.update(&c, l);
    const m = try fake.receive();
    try testing.expect(m.is("org.freedesktop.DBus.Properties", "PropertiesChanged"));
    try testing.expectEqualStrings(tray.item_path, m.path);
    try testing.expectEqualStrings("sa{sv}as", m.signature);
    try testing.expect(std.mem.find(u8, m.data, "ItemIsMenu") != null);
    try testing.expect(!try fake.pending());
}

test "a late failure from the watcher that went away leaves the new one's tray online" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    try testing.expect(app.tray.start(&c));
    const first = try fake.receiveOther();
    // The watcher restarts before it answers.
    var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string(":1.30");
    w.string(":1.31");
    fake.send(&w);
    // The name's answer comes first.
    while (true) {
        const m = try fake_bus.nextOf(&c);
        try testing.expect(app.tray.handle(&c, &m));
        if (m.kind == .signal) break;
    }
    const second = try fake.receiveOther();
    try testing.expect(second.is(tray.watcher_name, "RegisterStatusNotifierItem"));
    // Nor does an answer to the new one from anyone but the new watcher.
    fake.failFrom(":1.66", &second, bus.errors.failed, "forged");
    const forged = try fake_bus.nextOf(&c);
    try testing.expect(!app.tray.handle(&c, &forged));
    fake.failFrom(bus.bus_name, &first, "org.freedesktop.DBus.Error.NoReply", "the old one never answered");
    const late = try fake_bus.nextOf(&c);
    try testing.expect(!app.tray.handle(&c, &late));
    try testing.expect(app.tray.online());
    // The old watcher's answer says nothing, and a restart isn't a watcher coming or going.
    try testing.expect(app.tray.nextEvent() == null);
    // The new one's answer still counts.
    fake.failFrom(bus.bus_name, &second, bus.errors.service_unknown, "gone too");
    const now = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &now));
    try testing.expect(!app.tray.online());

    // The watcher goes away: offline at once.
    app.tray.is_online = true;
    w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string(":1.31");
    w.string("");
    fake.send(&w);
    const gone = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &gone));
    try testing.expect(!app.tray.online());
    try testing.expectEqual(false, app.tray.nextEvent().?.registered);
    try testing.expectEqual(false, app.tray.nextEvent().?.watcher);
}

test "a full send queue holds back a registration and changes; resend sends them" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    try testing.expect(app.tray.start(&c));
    const first = try fake.receiveOther();
    var answer = fake.replyFrom(":1.30", &first, "");
    fake.send(&answer);
    for (0..4) |_| {
        const m = try fake_bus.nextOf(&c);
        try testing.expect(app.tray.handle(&c, &m));
    }
    try testing.expect(app.tray.online() and !app.tray.behind());

    // The queue is full when the watcher restarts and when the title changes (zui review
    // 2026-12-11, ZUI-12).
    const room = c.out;
    c.out = c.out[0..c.out_len];
    var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string(":1.30");
    w.string(":1.31");
    fake.send(&w);
    const restarted = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &restarted));
    try testing.expect(!app.tray.online());
    var l = look;
    l.title = "Renamed";
    app.tray.update(&c, l);
    try testing.expect(app.tray.behind());
    // The same look again changes nothing, and sends nothing while the queue is full.
    app.tray.update(&c, l);
    try testing.expect(!try fake.pending());

    // Room again: both go.
    c.out = room;
    try testing.expect(app.tray.resend(&c));
    try testing.expect(!app.tray.behind() and app.tray.online());
    const again = try fake.receiveOther();
    try testing.expect(again.is(tray.watcher_name, "RegisterStatusNotifierItem"));
    const title = try fake.receive();
    try testing.expectEqualStrings("NewTitle", title.member);
    // The title is the tooltip's too: this look gives none of its own.
    try testing.expectEqualStrings("NewToolTip", (try fake.receive()).member);
    try testing.expect(!try fake.pending());
}

test "a registration held back during a handover goes out though the last one failed" {
    // From the review of the ZUI-12 fix: `resend` registered only while online, so after a
    // refused registration a held-back one waited for ever.
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    try testing.expect(app.tray.start(&c));
    const first = try fake.receiveOther();
    fake.failFrom(":1.30", &first, "org.example.Refused", "no");
    for (0..4) |_| {
        const m = try fake_bus.nextOf(&c);
        try testing.expect(app.tray.handle(&c, &m));
    }
    try testing.expect(!app.tray.online());

    const room = c.out;
    c.out = c.out[0..c.out_len];
    var w = fake.signal(bus.bus_name, bus.bus_path, bus.bus_name, "NameOwnerChanged", "sss");
    w.string(tray.watcher_name);
    w.string(":1.30");
    w.string(":1.31");
    fake.send(&w);
    const handover = try fake_bus.nextOf(&c);
    try testing.expect(app.tray.handle(&c, &handover));
    try testing.expect(app.tray.behind());

    c.out = room;
    try testing.expect(app.tray.resend(&c));
    try testing.expect(!app.tray.behind());
    const again = try fake.receiveOther();
    try testing.expect(again.is(tray.watcher_name, "RegisterStatusNotifierItem"));
}

test "pixmaps too big for the reply are left out, and GetAll still answers" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    // 16 to 128 px fit the default 192 KiB scratch; 256 px (256 KiB) can't (zui review
    // 2026-12-11, ZUI-22).
    const sizes = [_]u32{ 16, 32, 64, 128, 256 };
    var pixmaps: [sizes.len]tray.Pixmap = undefined;
    const pixels = try testing.allocator.alloc(u8, 256 * 256 * 4);
    defer testing.allocator.free(pixels);
    @memset(pixels, 0xff);
    for (&pixmaps, sizes) |*p, n| p.* = .{ .width = n, .height = n, .argb = pixels[0 .. n * n * 4] };
    var l = look;
    l.icon = &pixmaps;
    app.init(l);
    const all = (try ask(&c, tray.item_path, bus.properties_interface, "GetAll", "s", .{tray.item_interface_name})).?;
    try testing.expectEqual(wire.Kind.reply, all.kind);
    var r = all.body();
    const end = try r.arrayEnd(8);
    var title: ?[]const u8 = null;
    var widths: [8]i32 = undefined;
    var count: usize = 0;
    while (r.pos < end) {
        try r.alignTo(8);
        const name = try r.string();
        const sig = try r.variant();
        if (std.mem.eql(u8, name, "Title")) {
            title = try r.string();
        } else if (std.mem.eql(u8, name, "IconPixmap")) {
            const pend = try r.arrayEnd(8);
            while (r.pos < pend) {
                try r.alignTo(8);
                widths[count] = try r.int32();
                count += 1;
                _ = try r.int32();
                const bytes_end = try r.arrayEnd(1);
                r.pos = bytes_end;
            }
        } else try r.skip(sig);
    }
    try testing.expectEqualStrings("Example", title.?);
    try testing.expectEqualSlices(i32, &.{ 16, 32, 64, 128 }, widths[0..count]);
}

test "clicks and scrolls become events, with the newest activation token" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    try testing.expect(app.tray.nextEvent() == null);

    // Five tokens: the oldest falls out; the click takes the newest and the rest are dropped.
    for ([_][]const u8{ "t1", "t2", "t3", "t4", "t5" }) |t| {
        try testing.expectEqual(wire.Kind.reply, (try item(&c, "ProvideXdgActivationToken", "s", .{t})).kind);
    }
    _ = try item(&c, "ProvideXdgActivationToken", "s", .{"not a token"});
    try testing.expectEqual(@as(usize, 4), app.tray.token_count);
    _ = try item(&c, "Activate", "ii", .{ @as(i32, 10), @as(i32, 20) });
    const a = app.tray.nextEvent().?.activate;
    try testing.expectEqual(@as(i32, 10), a.x);
    try testing.expectEqual(@as(i32, 20), a.y);
    try testing.expectEqualStrings("t5", a.token.get().?);

    _ = try item(&c, "SecondaryActivate", "ii", .{ @as(i32, 1), @as(i32, 2) });
    try testing.expect(app.tray.nextEvent().?.secondary_activate.token.get() == null);

    _ = try item(&c, "Scroll", "is", .{ @as(i32, -120), "Vertical" });
    _ = try item(&c, "Scroll", "is", .{ @as(i32, 30), "horizontal" });
    _ = try item(&c, "Scroll", "is", .{ @as(i32, 30), "sideways" });
    const s1 = app.tray.nextEvent().?.scroll;
    try testing.expectEqual(@as(i32, -120), s1.delta);
    try testing.expect(s1.orientation == .vertical);
    try testing.expect(app.tray.nextEvent().?.scroll.orientation == .horizontal);
    try testing.expect(app.tray.nextEvent() == null);

    // The host shows the menu itself.
    try expectError(try item(&c, "ContextMenu", "ii", .{ @as(i32, 0), @as(i32, 0) }), bus.errors.unknown_method);
    // The wrong arguments never reach the tray.
    try expectError(try item(&c, "Activate", "s", .{"x"}), bus.errors.invalid_args);

    // A flood is cut at 16, oldest kept.
    for (0..20) |i| _ = try item(&c, "Activate", "ii", .{ @as(i32, @intCast(i)), @as(i32, 0) });
    var count: usize = 0;
    while (app.tray.nextEvent()) |e| : (count += 1) try testing.expectEqual(@as(i32, @intCast(count)), e.activate.x);
    try testing.expectEqual(@as(usize, 16), count);
}

/// Reads an `a{sv}` and returns the reader at the value of `key`, or null.
fn find(r: *wire.Reader, key: []const u8) !?wire.Reader {
    const end = try r.arrayEnd(8);
    var found: ?wire.Reader = null;
    while (r.pos < end) {
        try r.alignTo(8);
        const name = try r.string();
        const sig = try r.variant();
        if (std.mem.eql(u8, name, key)) found = r.*;
        try r.skip(sig);
    }
    return found;
}

test "the item's properties: names, pixmaps (bad ones left out) and an escaped tooltip" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    const all = try ask(&c, tray.item_path, bus.properties_interface, "GetAll", "s", .{tray.item_interface_name});
    var r = all.?.body();
    var v = (try find(&r, "Id")).?;
    try testing.expectEqualStrings("example", try v.string());
    r = all.?.body();
    v = (try find(&r, "Status")).?;
    try testing.expectEqualStrings("Active", try v.string());
    r = all.?.body();
    v = (try find(&r, "Category")).?;
    try testing.expectEqualStrings("ApplicationStatus", try v.string());
    r = all.?.body();
    v = (try find(&r, "Menu")).?;
    try testing.expectEqualStrings(tray.menu_path, try v.objectPath());
    r = all.?.body();
    v = (try find(&r, "IconPixmap")).?;
    const end = try v.arrayEnd(8);
    try v.alignTo(8);
    try testing.expectEqual(@as(i32, 2), try v.int32());
    try testing.expectEqual(@as(i32, 1), try v.int32());
    const bytes_end = try v.arrayEnd(1);
    try testing.expectEqualSlices(u8, &red_blue, v.data[v.pos..bytes_end]);
    v.pos = bytes_end;
    try testing.expectEqual(end, v.pos);

    const tip = (try ask(&c, tray.item_path, bus.properties_interface, "Get", "ss", .{ tray.item_interface_name, "ToolTip" })).?;
    r = tip.body();
    try testing.expectEqualStrings("(sa(iiay)ss)", try r.variant());
    try r.alignTo(8);
    try testing.expectEqualStrings("", try r.string());
    try r.skip("a(iiay)");
    try testing.expectEqualStrings("Example", try r.string());
    try testing.expectEqualStrings("a &lt;b&gt;&amp;&lt;/b&gt; file", try r.string());

    // Markup the app means is kept; invalid UTF-8 is cut where it starts.
    var l = look;
    l.tooltip_markup = true;
    l.tooltip_title = "ok\xffnot";
    app.tray.look = l;
    const tip2 = (try ask(&c, tray.item_path, bus.properties_interface, "Get", "ss", .{ tray.item_interface_name, "ToolTip" })).?;
    r = tip2.body();
    _ = try r.variant();
    try r.alignTo(8);
    _ = try r.string();
    try r.skip("a(iiay)");
    try testing.expectEqualStrings("ok", try r.string());
    try testing.expectEqualStrings("a <b>&</b> file", try r.string());

    // No menu: the spec's "no menu" path.
    l.menu = &.{};
    app.tray.look = l;
    const no_menu = (try ask(&c, tray.item_path, bus.properties_interface, "Get", "ss", .{ tray.item_interface_name, "Menu" })).?;
    r = no_menu.body();
    _ = try r.variant();
    try testing.expectEqualStrings("/NO_DBUSMENU", try r.objectPath());

    // The app's other text is cut the same way: the bus would drop a sender of bad UTF-8.
    l.title = "Song \xc3";
    l.icon_name = "\x00icon";
    app.tray.look = l;
    const title = (try ask(&c, tray.item_path, bus.properties_interface, "Get", "ss", .{ tray.item_interface_name, "Title" })).?;
    r = title.body();
    _ = try r.variant();
    try testing.expectEqualStrings("Song ", try r.string());
    const icon = (try ask(&c, tray.item_path, bus.properties_interface, "Get", "ss", .{ tray.item_interface_name, "IconName" })).?;
    r = icon.body();
    _ = try r.variant();
    try testing.expectEqualStrings("", try r.string());
}

/// One layout node read back: its id, label and children's ids.
const Node = struct {
    id: i32,
    label: []const u8 = "",
    children: [16]i32 = undefined,
    child_count: usize = 0,
};

fn readNode(r: *wire.Reader) !Node {
    try r.alignTo(8);
    var n: Node = .{ .id = try r.int32() };
    var props = r.*;
    if (try find(&props, "label")) |v| {
        var lv = v;
        n.label = try lv.string();
    }
    try r.skip("a{sv}");
    const end = try r.arrayEnd(1);
    while (r.pos < end) {
        try testing.expectEqualStrings("(ia{sv}av)", try r.variant());
        const child = try readNode(r);
        n.children[n.child_count] = child.id;
        n.child_count += 1;
    }
    return n;
}

test "the menu's layout: nested submenus, depth, and unknown parents" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    const no_names: []const []const u8 = &.{};
    var got = try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 0), @as(i32, -1), no_names });
    var r = got.body();
    try testing.expectEqual(@as(u32, 1), try r.uint32());
    const root = try readNode(&r);
    try testing.expectEqual(@as(i32, 0), root.id);
    try testing.expectEqualSlices(i32, &.{ 1, 2, 3, 4, 5, 6, 7 }, root.children[0..root.child_count]);
    try testing.expectEqual(r.data.len, r.pos);

    // Only the submenu, one level.
    got = try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 3), @as(i32, 1), no_names });
    r = got.body();
    _ = try r.uint32();
    const sound = try readNode(&r);
    try testing.expectEqualStrings("Sound", sound.label);
    try testing.expectEqualSlices(i32, &.{ 31, 32 }, sound.children[0..sound.child_count]);

    // Depth 0: the node alone.
    got = try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 0), @as(i32, 0), no_names });
    r = got.body();
    _ = try r.uint32();
    try testing.expectEqual(@as(usize, 0), (try readNode(&r)).child_count);

    try expectError(try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 99), @as(i32, -1), no_names }), bus.errors.invalid_args);

    // A cycle of parents ends.
    const loop = [_]tray.MenuItem{ .{ .id = 1, .parent = 2, .label = "a" }, .{ .id = 2, .parent = 1, .label = "b" } };
    var l = look;
    l.menu = &loop;
    app.tray.look = l;
    got = try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 1), @as(i32, -1), no_names });
    try testing.expectEqual(wire.Kind.reply, got.kind);
}

test "the menu's item properties: all, some, one; toggles and submenus" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    const ids: []const i32 = &.{ 2, 3, 4, 99 };
    const names: []const []const u8 = &.{ "label", "toggle-type", "toggle-state", "children-display", "type" };
    var got = try menuCall(&c, "GetGroupProperties", "aias", .{ ids, names });
    var r = got.body();
    const end = try r.arrayEnd(8);
    var seen: usize = 0;
    while (r.pos < end) : (seen += 1) {
        try r.alignTo(8);
        const id = try r.int32();
        var props = r;
        switch (id) {
            2 => {
                var v = (try find(&props, "toggle-type")).?;
                try testing.expectEqualStrings("checkmark", try v.string());
                props = r;
                v = (try find(&props, "toggle-state")).?;
                try testing.expectEqual(@as(i32, 1), try v.int32());
                props = r;
                try testing.expect(try find(&props, "enabled") == null);
            },
            3 => {
                var v = (try find(&props, "children-display")).?;
                try testing.expectEqualStrings("submenu", try v.string());
            },
            4 => {
                var v = (try find(&props, "type")).?;
                try testing.expectEqualStrings("separator", try v.string());
                props = r;
                try testing.expect(try find(&props, "label") == null);
            },
            else => return error.TestUnexpectedResult,
        }
        try r.skip("a{sv}");
    }
    // 99 isn't there, so it's left out.
    try testing.expectEqual(@as(usize, 3), seen);

    // No ids: every item, and the root.
    got = try menuCall(&c, "GetGroupProperties", "aias", .{ @as([]const i32, &.{}), @as([]const []const u8, &.{}) });
    r = got.body();
    const all_end = try r.arrayEnd(8);
    seen = 0;
    while (r.pos < all_end) : (seen += 1) try r.skip("(ia{sv})");
    try testing.expectEqual(menu.len + 1, seen);

    got = try menuCall(&c, "GetProperty", "is", .{ @as(i32, 5), "enabled" });
    r = got.body();
    try testing.expectEqualStrings("b", try r.variant());
    try testing.expect(!try r.boolean());
    got = try menuCall(&c, "GetProperty", "is", .{ @as(i32, 32), "icon-name" });
    r = got.body();
    try testing.expectEqualStrings("s", try r.variant());
    try testing.expectEqualStrings("weather-showers", try r.string());
    try expectError(try menuCall(&c, "GetProperty", "is", .{ @as(i32, 1), "icon-name" }), bus.errors.invalid_args);
    try expectError(try menuCall(&c, "GetProperty", "is", .{ @as(i32, 99), "label" }), bus.errors.invalid_args);

    got = try menuCall(&c, "AboutToShow", "i", .{@as(i32, 3)});
    r = got.body();
    try testing.expect(!try r.boolean());
    try expectError(try menuCall(&c, "AboutToShow", "i", .{@as(i32, 99)}), bus.errors.invalid_args);
    got = try menuCall(&c, "AboutToShowGroup", "ai", .{ids});
    try testing.expectEqualStrings("aiai", got.signature);

    const version = (try ask(&c, tray.menu_path, bus.properties_interface, "Get", "ss", .{ tray.menu_interface_name, "Version" })).?;
    r = version.body();
    _ = try r.variant();
    try testing.expectEqual(@as(u32, 3), try r.uint32());
}

fn event(c: *Conn, id: i32, name: []const u8) !wire.Message {
    var serial: u32 = 0;
    var w = fake.callFrom(":1.20", tray.menu_path, tray.menu_interface_name, "Event", "isvu", &serial);
    w.int32(id);
    w.string(name);
    w.variant("i");
    w.int32(0);
    w.uint32(0);
    fake.send(&w);
    const m = try fake_bus.nextOfKind(c, .call);
    try testing.expect(app.server.handle(c, &m));
    return fake.receive();
}

test "GetGroupProperties answers every id asked for, past 64" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var many: [80]tray.MenuItem = undefined;
    var ids: [80]i32 = undefined;
    for (&many, &ids, 0..) |*m, *id, i| {
        id.* = @intCast(i + 1);
        m.* = .{ .id = id.*, .label = "item" };
    }
    var l = look;
    l.menu = &many;
    app.init(l);
    // zui review 2026-12-11, ZUI-24: v0.0.1 answered the first 64.
    const got = try menuCall(&c, "GetGroupProperties", "aias", .{ @as([]const i32, &ids), @as([]const []const u8, &.{"label"}) });
    try testing.expectEqual(wire.Kind.reply, got.kind);
    var r = got.body();
    const end = try r.arrayEnd(8);
    var n: i32 = 0;
    while (r.pos < end) {
        try r.alignTo(8);
        n += 1;
        try testing.expectEqual(n, try r.int32());
        try r.skip("a{sv}");
    }
    try testing.expectEqual(@as(i32, 80), n);
}

test "menu clicks become events; disabled, hidden and separators don't" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    _ = try item(&c, "ProvideXdgActivationToken", "s", .{"tok"});
    try testing.expectEqual(wire.Kind.reply, (try event(&c, 7, "clicked")).kind);
    const e = app.tray.nextEvent().?.menu;
    try testing.expectEqual(@as(i32, 7), e.id);
    try testing.expectEqualStrings("tok", e.token.get().?);
    for ([_]i32{ 4, 5, 6 }) |id| _ = try event(&c, id, "clicked");
    _ = try event(&c, 1, "hovered");
    try testing.expect(app.tray.nextEvent() == null);
    try expectError(try event(&c, 99, "clicked"), bus.errors.invalid_args);

    // A group: the missing ids come back; all missing is an error.
    var serial: u32 = 0;
    var w = fake.callFrom(":1.20", tray.menu_path, tray.menu_interface_name, "EventGroup", "a(isvu)", &serial);
    const a = w.beginArray(8);
    for ([_]i32{ 31, 99, 1 }) |id| {
        w.beginStruct();
        w.int32(id);
        w.string("clicked");
        w.variant("s");
        w.string("");
        w.uint32(0);
    }
    w.endArray(a);
    fake.send(&w);
    var m = try fake_bus.nextOfKind(&c, .call);
    try testing.expect(app.server.handle(&c, &m));
    const got = try fake.receive();
    var r = got.body();
    const end = try r.arrayEnd(4);
    try testing.expectEqual(@as(i32, 99), try r.int32());
    try testing.expectEqual(end, r.pos);
    try testing.expectEqual(@as(i32, 31), app.tray.nextEvent().?.menu.id);
    try testing.expectEqual(@as(i32, 1), app.tray.nextEvent().?.menu.id);

    w = fake.callFrom(":1.20", tray.menu_path, tray.menu_interface_name, "EventGroup", "a(isvu)", &serial);
    const b = w.beginArray(8);
    w.beginStruct();
    w.int32(99);
    w.string("clicked");
    w.variant("i");
    w.int32(0);
    w.uint32(0);
    w.endArray(b);
    fake.send(&w);
    m = try fake_bus.nextOfKind(&c, .call);
    try testing.expect(app.server.handle(&c, &m));
    try expectError(try fake.receive(), bus.errors.invalid_args);
}

test "a name the bus refuses: the item registers its unique name instead" {
    for ([_]?u32{ null, 3 }) |answer| {
        var c: Conn = undefined;
        try start(&c);
        defer fake.stop(&c);
        try testing.expect(app.tray.start(&c));
        const first = try fake.receiveOther();
        try testing.expect(first.is(tray.watcher_name, "RegisterStatusNotifierItem"));
        // An error (a sandbox's rules), or "exists" (someone else has it).
        const ask_serial = for (app.tray.pending.entries[0..app.tray.pending.len()]) |e| {
            if (e.tag.what == .name) break e.serial;
        } else return error.NoNameAsked;
        // The fake bus gave the name: that answer is set aside for the refusal.
        _ = try fake_bus.nextOfKind(&c, .reply);
        const asked: wire.Message = .{ .kind = .call, .flags = 0, .serial = ask_serial, .sender = ":1.7", .data = "", .body_start = 0 };
        if (answer) |code| {
            var w = fake.replyFrom(bus.bus_name, &asked, "u");
            w.uint32(code);
            fake.send(&w);
        } else fake.failFrom(bus.bus_name, &asked, "org.freedesktop.DBus.Error.AccessDenied", "no");
        var refused = try fake_bus.nextOf(&c);
        while (refused.reply_serial != ask_serial) : (refused = try fake_bus.nextOf(&c)) try testing.expect(app.tray.handle(&c, &refused));
        try testing.expect(app.tray.handle(&c, &refused));
        try testing.expectEqualStrings(":1.7", app.tray.busName());
        const second = try fake.receiveOther();
        try testing.expect(second.is(tray.watcher_name, "RegisterStatusNotifierItem"));
        var r = second.body();
        try testing.expectEqualStrings(":1.7", try r.string());

        // The first registration's answer says nothing about the second.
        fake.failFrom(":1.30", &first, bus.errors.failed, "no such item");
        const stale = try fake_bus.nextOf(&c);
        try testing.expect(!app.tray.handle(&c, &stale));
        try testing.expect(app.tray.nextEvent() == null and app.tray.online());
        var w = fake.replyFrom(":1.30", &second, "");
        fake.send(&w);
        const taken = try fake_bus.nextOf(&c);
        try testing.expect(app.tray.handle(&c, &taken));
        try testing.expectEqual(true, app.tray.nextEvent().?.registered);
    }
}

test "a new title is a new tooltip too, when the title stands in for it" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var l = look;
    l.tooltip_title = "";
    app.tray.update(&c, l);
    while (try fake.pending()) _ = try fake.receive();
    l.title = "Another song";
    app.tray.update(&c, l);
    try testing.expectEqualStrings("NewTitle", (try fake.receive()).member);
    try testing.expectEqualStrings("NewToolTip", (try fake.receive()).member);
    try testing.expect(!try fake.pending());
    // Its last menu item goes: there is no menu to ask for any more.
    l.menu = &.{};
    app.tray.update(&c, l);
    try testing.expectEqualStrings("NewMenu", (try fake.receive()).member);
    try testing.expectEqualStrings("LayoutUpdated", (try fake.receive()).member);
    try testing.expect(!try fake.pending());
}

test "update signals only what changed, and the menu's revision goes up" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    app.tray.update(&c, look);
    try testing.expect(!try fake.pending());

    var l = look;
    l.title = "Renamed";
    l.status = .needs_attention;
    l.icon_name = "media-playback-start";
    l.tooltip_text = "new";
    const items = [_]tray.MenuItem{ .{ .id = 1, .label = "_Pause" }, .{ .id = 7, .label = "Quit" } };
    l.menu = &items;
    app.tray.update(&c, l);
    var members: [5][]const u8 = undefined;
    var n: usize = 0;
    while (try fake.pending()) : (n += 1) {
        const m = try fake.receive();
        try testing.expectEqual(wire.Kind.signal, m.kind);
        members[n] = m.member;
        if (std.mem.eql(u8, m.member, "NewStatus")) {
            var r = m.body();
            try testing.expectEqualStrings("NeedsAttention", try r.string());
        }
        if (std.mem.eql(u8, m.member, "LayoutUpdated")) {
            try testing.expectEqualStrings(tray.menu_path, m.path);
            var r = m.body();
            try testing.expectEqual(@as(u32, 2), try r.uint32());
            try testing.expectEqual(@as(i32, 0), try r.int32());
        }
    }
    try testing.expectEqual(@as(usize, 5), n);
    for ([_][]const u8{ "NewTitle", "NewIcon", "NewToolTip", "NewStatus", "LayoutUpdated" }, members) |want, got| try testing.expectEqualStrings(want, got);
    const layout = try menuCall(&c, "GetLayout", "iias", .{ @as(i32, 0), @as(i32, -1), @as([]const []const u8, &.{}) });
    var r = layout.body();
    try testing.expectEqual(@as(u32, 2), try r.uint32());

    // A checkmark ticked is a menu change too.
    var ticked = menu;
    ticked[1].checked = false;
    l = look;
    l.menu = &ticked;
    app.tray.update(&c, look);
    _ = try fake.receive(); // back to the first look: everything again
    while (try fake.pending()) _ = try fake.receive();
    app.tray.update(&c, l);
    const m = try fake.receive();
    try testing.expectEqualStrings("LayoutUpdated", m.member);
    try testing.expect(!try fake.pending());
}

test "introspection lists both objects' interfaces" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    const got = (try ask(&c, tray.item_path, bus.introspectable_interface, "Introspect", "", .{})).?;
    var r = got.body();
    const xml = try r.string();
    try testing.expect(std.mem.indexOf(u8, xml, "<interface name=\"org.kde.StatusNotifierItem\">") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "<property name=\"ToolTip\" type=\"(sa(iiay)ss)\" access=\"read\"/>") != null);
    const m = (try ask(&c, tray.menu_path, bus.introspectable_interface, "Introspect", "", .{})).?;
    r = m.body();
    try testing.expect(std.mem.indexOf(u8, try r.string(), "<method name=\"GetLayout\">") != null);
}

// ---- fuzzing: anything any program on the bus can send ----

const fuzz_words = [_][]const u8{
    "",                       "vertical", "horizontal", "clicked", "hovered", "opened", "label", "enabled",  "visible", "toggle-state",
    "children-display",       "type",     "icon-name",  "Id",      "ToolTip", "Menu",   "tok",   "\x00\xff", "a b",     "org.kde.StatusNotifierItem",
    "com.canonical.dbusmenu",
};

const fuzz_members = [_][3][]const u8{
    .{ tray.item_path, tray.item_interface_name, "ContextMenu" },
    .{ tray.item_path, tray.item_interface_name, "Activate" },
    .{ tray.item_path, tray.item_interface_name, "SecondaryActivate" },
    .{ tray.item_path, tray.item_interface_name, "Scroll" },
    .{ tray.item_path, tray.item_interface_name, "ProvideXdgActivationToken" },
    .{ tray.item_path, bus.properties_interface, "Get" },
    .{ tray.item_path, bus.properties_interface, "GetAll" },
    .{ tray.item_path, bus.properties_interface, "Set" },
    .{ tray.item_path, bus.introspectable_interface, "Introspect" },
    .{ tray.menu_path, tray.menu_interface_name, "GetLayout" },
    .{ tray.menu_path, tray.menu_interface_name, "GetGroupProperties" },
    .{ tray.menu_path, tray.menu_interface_name, "GetProperty" },
    .{ tray.menu_path, tray.menu_interface_name, "Event" },
    .{ tray.menu_path, tray.menu_interface_name, "EventGroup" },
    .{ tray.menu_path, tray.menu_interface_name, "AboutToShow" },
    .{ tray.menu_path, tray.menu_interface_name, "AboutToShowGroup" },
    .{ tray.menu_path, bus.properties_interface, "GetAll" },
    .{ "/nowhere", "org.example.Nothing", "Nothing" },
};

const fuzz_signatures = [_][]const u8{ "", "ii", "is", "s", "ss", "ssv", "iias", "aias", "isvu", "a(isvu)", "i", "ai", "u", "v", "a{sv}" };

/// Writes one random value of the first complete type in `sig`; returns how long that type is.
fn fuzzValue(w: *wire.Writer, sig: []const u8, rng: *os.fuzz.Rng, depth: u8) usize {
    const len = wire.singleLength(sig);
    if (len == 0 or depth > 4) return 0;
    var text_buf: [64]u8 = undefined;
    switch (sig[0]) {
        'i' => w.int32(if (rng.chance(70)) @as(i32, @intCast(rng.below(40))) - 3 else rng.edgy(i32)),
        'u' => w.uint32(rng.edgy(u32)),
        'b' => w.boolean(rng.boolean()),
        's' => w.string(rng.text(&text_buf, &fuzz_words)),
        'v' => {
            const inner = rng.pick([]const u8, &.{ "i", "s", "b", "ai" });
            w.variant(inner);
            _ = fuzzValue(w, inner, rng, depth + 1);
        },
        'a' => {
            const element = sig[1..len];
            const a = w.beginArray(wire.alignOf(element));
            for (0..rng.below(5)) |_| _ = fuzzValue(w, element, rng, depth + 1);
            w.endArray(a);
        },
        '(', '{' => {
            w.beginStruct();
            var at: usize = 1;
            while (at < len - 1) {
                const used = fuzzValue(w, sig[at .. len - 1], rng, depth + 1);
                if (used == 0) return 0;
                at += used;
            }
        },
        else => return 0,
    }
    return len;
}

test "fuzz: nothing a peer sends can crash the tray or break its answers" {
    var c: Conn = undefined;
    try start(&c);
    defer fake.stop(&c);
    var rng = os.fuzz.Rng.init(0x7472_6179);
    var message: [8 * 1024]u8 align(8) = undefined;
    for (0..os.fuzz.rounds * 10) |round| {
        var w: wire.Writer = .{ .buf = &message };
        const target = rng.pick([3][]const u8, &fuzz_members);
        const sig = rng.pick([]const u8, &fuzz_signatures);
        wire.begin(&w, .call, if (rng.chance(20)) wire.no_reply else 0, @intCast(1 + rng.below(1000)), .{
            .sender = ":1.20",
            .path = target[0],
            .interface = if (rng.chance(95)) target[1] else null,
            .member = target[2],
            .signature = sig,
        });
        var at: usize = 0;
        while (at < sig.len) {
            const used = fuzzValue(&w, sig[at..], &rng, 0);
            if (used == 0) break;
            at += used;
        }
        if (w.overflow) continue;
        wire.finish(&w);
        const bytes = rng.damage(&message, w.len);
        if (wire.parse(bytes)) |m| _ = app.server.handle(&c, &m) else |_| {}
        while (app.tray.nextEvent()) |_| {}
        if (round % 32 == 0) {
            var l = look;
            l.status = rng.pick(tray.Status, &.{ .passive, .active, .needs_attention });
            l.menu = menu[0..rng.below(menu.len + 1)];
            app.tray.update(&c, l);
        }
        // Every answer the tray sends parses.
        while (try fake.pending()) _ = try fake.receive();
    }
}
