//! The examples in docs/concepts/dbus.md, compiled and run against the fake bus. Each region
//! between `// snippet:` and `// end-snippet` is copied into the page by `zig build docsnip`.

const std = @import("std");
const os = @import("os");
const dbus = @import("../root.zig");
const testing = std.testing;
const linux = std.os.linux;

// snippet: object
/// An app's object: a counter other programs can read, add to and watch.
const Counter = struct {
    count: i32 = 0,

    fn add(ctx: *anyopaque, call: *dbus.bus.Call) dbus.bus.HandlerError!void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.count +%= try call.args.int32(); // the type was checked before this runs
        var w = call.reply("i");
        w.int32(self.count);
        _ = call.send(&w);
    }

    fn get(ctx: *anyopaque, index: usize, w: *dbus.Writer) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        switch (index) {
            0 => w.int32(self.count),
            else => unreachable,
        }
    }

    const interface: dbus.Interface = .{
        .name = "org.example.Counter",
        .methods = &.{.{ .name = "Add", .in = "i", .out = "i", .handler = add }},
        .properties = &.{.{ .name = "Count", .signature = "i" }},
        .get = get,
    };
};
// end-snippet

/// What the example app keeps.
const App = struct {
    conn: dbus.Conn,
    counter: Counter = .{},
    object: dbus.Object = undefined,
    objects: [1]*const dbus.Object = undefined,
    server: dbus.Server = undefined,
    appearance: dbus.portal.Appearance = .{},
    dark: bool = false,

    fn setUp(app: *App) void {
        // snippet: serve
        app.object = .{ .path = "/org/example/Counter", .interfaces = &.{&Counter.interface}, .ctx = &app.counter };
        app.objects = .{&app.object};
        app.server = .{ .objects = &app.objects };
        _ = dbus.bus.requestName(&app.conn, "org.example.Counter", dbus.bus.name_flags.do_not_queue);
        _ = app.appearance.start(&app.conn); // the desktop's dark or light, and its accent
        // end-snippet
    }

    /// One turn of the app's own loop: wait for the bus (or anything else the app polls), then
    /// handle every message that is already in. `timeout_ns` is the app's next deadline.
    fn turn(app: *App, timeout_ns: ?u64) !void {
        const c = &app.conn;
        // snippet: loop
        var fds = [_]linux.pollfd{
            c.pollfd(), // POLL.IN, plus POLL.OUT while bytes wait to go
            // ... the app's other fds: Wayland, a signalfd, a queue's wake_fd ...
        };
        try os.sys.poll(&fds, timeout_ns);
        try c.pump(fds[0].revents); // writes what waits, reads what came
        while (try c.next()) |m| { // every whole message already in, before sleeping again
            if (app.server.handle(c, &m)) continue; // a call to our objects: answered
            if (app.appearance.handle(c, &m).any()) app.dark = app.appearance.prefersDark();
        }
        // end-snippet
    }
};

var fake: dbus.testing.FakeBus = .{};
var mem: dbus.testing.TestBuffers = .{};
var the_app: App = undefined;

test "the docs' example: an app serves an object and follows the theme in its own loop" {
    // snippet: test
    // A fake bus on a socket pair: nothing here touches the real session bus.
    fake = .{};
    fake.setOwner(dbus.portal.portal_name, ":1.20");
    const app = &the_app;
    app.* = .{ .conn = undefined };
    try fake.start(&app.conn, mem.buffers()); // signs in, answers Hello
    defer fake.stop(&app.conn);
    app.setUp();

    // Play another program: call the counter's Add with 5.
    var serial: u32 = 0;
    var w = fake.callFrom(":1.50", "/org/example/Counter", "org.example.Counter", "Add", "i", &serial);
    w.int32(5);
    fake.send(&w);
    try app.turn(std.time.ns_per_s); // the app's loop answers it
    // end-snippet
    // What the app sent, in order: the portal's three reads, then the answer to Add. Reply to
    // the colour scheme read with "dark", and check the answer.
    var answered = false;
    var read_scheme = false;
    while (!answered or !read_scheme) {
        const m = try fake.receiveOther();
        if (m.kind == .reply) {
            try testing.expectEqual(serial, m.reply_serial);
            var r = m.body();
            try testing.expectEqual(@as(i32, 5), try r.int32());
            answered = true;
        } else if (m.is(dbus.portal.settings_interface, "ReadOne")) {
            var mr = m.body();
            _ = try mr.string();
            if (!std.mem.eql(u8, try mr.string(), "color-scheme")) continue;
            var pw = fake.replyFrom(":1.20", &m, "v");
            pw.variant("u");
            pw.uint32(1);
            fake.send(&pw);
            read_scheme = true;
        }
    }
    for (0..5) |_| {
        try app.turn(100 * std.time.ns_per_ms);
        if (app.dark) break;
    }
    try testing.expect(app.dark);
}

// snippet: tray
const tray_menu = [_]dbus.tray.MenuItem{
    .{ .id = 1, .label = "_Play" }, // `_`: P is the access key
    .{ .id = 2, .label = "Shuffle", .kind = .checkmark, .checked = true },
    .{ .id = 3, .kind = .separator },
    .{ .id = 4, .label = "Quit" },
};

const tray_look: dbus.tray.Look = .{
    .id = "player",
    .title = "Player",
    .icon_name = "media-playback-start", // or `.icon` with pixmaps at a few sizes
    .tooltip_text = "Nothing playing", // plain text: escaped for the tray
    .menu = &tray_menu,
};
// end-snippet

/// The tray example's app.
const TrayApp = struct {
    conn: dbus.Conn,
    tray: dbus.tray.Tray = undefined,
    objects: [2]*const dbus.Object = undefined,
    server: dbus.Server = undefined,
    notches: dbus.tray.Notches = .{},
    volume: i32 = 50,
    shown: bool = false,
    quit: bool = false,
    /// Closing the window hides it in the tray (true while a tray shows the icon) or quits.
    hides: bool = false,

    fn setUp(app: *TrayApp) void {
        // snippet: tray-start
        app.tray.init(tray_look, 1); // 1: the process's first tray; it must not move now
        app.objects = app.tray.objects(); // the item and its menu
        app.server = .{ .objects = &app.objects };
        _ = app.tray.start(&app.conn); // takes its name, follows the watcher, registers
        // end-snippet
    }

    fn turn(app: *TrayApp, timeout_ns: ?u64) !void {
        const c = &app.conn;
        var fds = [_]linux.pollfd{c.pollfd()};
        try os.sys.poll(&fds, timeout_ns);
        try c.pump(fds[0].revents);
        // snippet: tray-loop
        while (try c.next()) |m| {
            if (app.server.handle(c, &m)) continue; // the tray calling the item or its menu
            if (app.tray.handle(c, &m)) continue; // the watcher, and answers to the tray's calls
        }
        while (app.tray.nextEvent()) |e| switch (e) {
            .activate => app.shown = !app.shown, // a left click
            .scroll => |s| if (s.orientation == .vertical) {
                app.volume += 5 * app.notches.add(s.delta); // whole notches, touchpad or wheel
            },
            .menu => |item| if (item.id == 4) {
                app.quit = true;
            },
            .secondary_activate => {},
            // The icon shown (or refused), and the watcher coming and going: an app that hides
            // in the tray quits on close while there is no tray.
            .registered => |shown| app.hides = shown,
            .watcher => |here| if (!here) {
                app.hides = false;
            },
        };
        // end-snippet
    }
};

var tray_app: TrayApp = undefined;

test "the docs' tray example: registers, then a scroll and a menu click come back as events" {
    fake = .{};
    const app = &tray_app;
    app.* = .{ .conn = undefined };
    try fake.start(&app.conn, mem.buffers());
    defer fake.stop(&app.conn);
    app.setUp();

    // Play the watcher: take the registration and answer it.
    const register = try fake.receiveOther();
    try testing.expect(register.is(dbus.tray.watcher_name, "RegisterStatusNotifierItem"));
    var ok = fake.replyFrom(":1.30", &register, "");
    fake.send(&ok);

    // Play the tray: two wheel notches up, then Quit from the menu.
    var serial: u32 = 0;
    var w = fake.callFrom(":1.30", dbus.tray.item_path, dbus.tray.item_interface_name, "Scroll", "is", &serial);
    w.int32(240);
    w.string("vertical");
    fake.send(&w);
    w = fake.callFrom(":1.30", dbus.tray.menu_path, dbus.tray.menu_interface_name, "Event", "isvu", &serial);
    w.int32(4);
    w.string("clicked");
    w.variant("i");
    w.int32(0);
    w.uint32(0);
    fake.send(&w);
    for (0..10) |_| {
        try app.turn(100 * std.time.ns_per_ms);
        if (app.quit) break;
    }
    try testing.expect(app.quit);
    try testing.expectEqual(@as(i32, 60), app.volume);
    try testing.expect(app.tray.online());
}

/// The app of the example with the tray and an object of its own on one connection.
const BothApp = struct {
    tray: dbus.tray.Tray = undefined,
    counter: Counter = .{},
    object: dbus.Object = undefined,
    all: [3]*const dbus.Object = undefined,
    server: dbus.Server = undefined,

    fn setUp(app: *BothApp) void {
        app.tray.init(tray_look, 1);
        app.object = .{ .path = "/org/example/Counter", .interfaces = &.{&Counter.interface}, .ctx = &app.counter };
        // snippet: tray-and-own
        // One server for everything the connection serves. `handle` answers every call (with
        // UnknownObject for a path it doesn't have), so a second dispatcher after it never runs.
        const tray_objects = app.tray.objects();
        app.all = .{ tray_objects[0], tray_objects[1], &app.object };
        app.server = .{ .objects = &app.all };
        // end-snippet
    }
};

var both_app: BothApp = .{};

test "the docs' example: the tray and the app's own object served by one server" {
    fake = .{};
    var c: dbus.Conn = undefined;
    try fake.start(&c, mem.buffers());
    defer fake.stop(&c);
    _ = try dbus.testing.nextOf(&c); // NameAcquired
    const app = &both_app;
    app.* = .{};
    app.setUp();
    // A call to the app's own object, then one to the tray's item: both answered.
    var serial: u32 = 0;
    var w = fake.callFrom(":1.30", "/org/example/Counter", "org.example.Counter", "Add", "i", &serial);
    w.int32(3);
    fake.send(&w);
    var m = try dbus.testing.nextOfKind(&c, .call);
    try testing.expect(app.server.handle(&c, &m));
    var got = try fake.receive();
    try testing.expectEqual(dbus.wire.Kind.reply, got.kind);
    w = fake.callFrom(":1.30", dbus.tray.item_path, dbus.bus.properties_interface, "Get", "ss", &serial);
    w.string(dbus.tray.item_interface_name);
    w.string("Title");
    fake.send(&w);
    m = try dbus.testing.nextOfKind(&c, .call);
    try testing.expect(app.server.handle(&c, &m));
    got = try fake.receive();
    try testing.expectEqual(dbus.wire.Kind.reply, got.kind);
    try testing.expectEqual(@as(i32, 3), app.counter.count);
}
