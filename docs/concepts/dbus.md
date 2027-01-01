# D-Bus

zui talks to the session bus itself, without libdbus, sd-bus or GLib. This page says what the
`dbus` layer does, how an app runs it inside its own loop, how to serve an object, how to follow
the desktop's dark or light theme, and how tests stay off the real bus. The code is in
`src/dbus/`.

## The pieces

- **`dbus.wire`** writes and reads the wire format. A `Writer` builds one message in a fixed
  buffer; a `Reader` reads values back. `wire.parse` checks a whole message before anyone reads
  it: every header field, and the whole body against its signature. So a handler can read its
  arguments without running past an end, and never acts on half of a broken message.
- **`dbus.Conn`** is one connection: the address, the sign-in, `Hello`, a send queue and a read
  buffer. It never blocks.
- **`dbus.bus`** has the bus's own methods (names, match rules), a small table that matches
  replies to calls, and a `Server` that dispatches method calls to the app's objects.
- **`dbus.look`** follows dark or light, less motion and more contrast on any desktop, for an app's loop.
- **`dbus.portal`** reads the desktop's colour scheme, accent colour, contrast and wish for less motion, and follows
  them as they change.
- **`dbus.tray`** is a tray icon with a menu: a StatusNotifierItem and its dbusmenu, as lull
  has them.
- **`dbus.files`** hands files to apps in a sandbox (Flatpak), which can't open their paths:
  `Share.key` asks the FileTransfer portal for a key, which goes along when they are copied or
  dragged (`input.clipboard.Content.transfer`). It waits for the answer, a few milliseconds and
  never more than a quarter of a second. The other app may only read the files (`.read`). Give
  `.change` when the person asked for more: with a setting of your app, or by cutting the files,
  not copying them. An app that has the folder anyway isn't held by either.
- **`dbus.choose`** opens the desktop's own window for choosing files. Apps take `Ui.chooseFiles`:
  [open and save](open-and-save.md).
- **`dbus.testing`** is a fake bus on a socket pair, for tests.

## Memory

Nothing in the layer allocates behind your back. A connection works in three buffers the app
passes in (`conn.Buffers`), or allocates once with its own allocator (`Buffers.alloc(gpa, .{})`):

| Buffer | Default | What it holds |
|---|---|---|
| `in` | 36 KiB | incoming bytes. A message longer than this is read and dropped, never kept (of an answer, an error is left) |
| `out` | 512 KiB | messages the socket hasn't taken yet |
| `scratch` | 192 KiB | the one message being built |

The read buffer is also the biggest message the app accepts. lull's 36 KiB is plenty for a tray
and media keys. A notification server wants more: a notification's picture can be hundreds of
KiB, and with a small buffer the whole notification is dropped (lesson 2026-12-08).

An answer to a call of the app's that is too big comes out of `next` as an error, `conn.too_big`, so that
whatever waits for it goes on.

## Connecting

`conn.connectSession(env)` finds the session bus the way libdbus does: each `unix:` entry of
`DBUS_SESSION_BUS_ADDRESS` with a `path=` or an `abstract=` name, in turn, until one connects
(the spec's list of addresses), or, with that unset or empty, `$XDG_RUNTIME_DIR/bus`. It takes an `os.Environ`, so it works from `std.process.Init.Minimal`.

It returns at once. The sign-in (`AUTH EXTERNAL`, which proves our user id through the socket)
and `Hello` finish as the app pumps the connection. Calls made before then wait in the buffer
and go out, in order, once the bus says OK. `conn.ready()` turns true when `Hello` is answered;
`conn.uniqueName()` is then our name on the bus (":1.42").

## Running it in your own loop

The connection has a file descriptor. Poll it beside your others, then pump it and take every
message that is already in. Take them all before sleeping again: a message already read into
the buffer won't wake `poll`.

<!-- snippet: src/dbus/tests/docs_test.zig#loop -->
```zig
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
```

- A message from `next` points into the read buffer. It holds until the next `next` or `fill`,
  so handle it (or copy what you need) before asking for the next one.
- `send` queues a message and writes what the socket takes. If the socket is full, the rest
  waits, and `pollfd()` asks for `POLL.OUT` until it has gone. `send` returns false when the
  queue is full: the message isn't sent, and nothing else is lost.
- `pump` returns `error.Closed` when the bus hangs up. Call `close()` then: until you do, `poll` returns at
  once every time, and the app uses a whole core. An app without a bus carries on without its tray and media
  keys.
- To keep a flood from starving the rest of the app, handle a fixed number of messages per wake
  (lull takes 16) and come straight back with a zero timeout while more are waiting.

A command-line tool that only wants one answer can block on purpose: `conn.waitReady(timeout)`
and `conn.waitReply(serial, timeout)`. `waitReply` drops every other message that comes
meanwhile, so it is not for an app with objects to serve. `waitReady` returns `error.Refused` if
the bus sends anything before answering `Hello` (a bus answers it first), and both return
`error.Closed` at once on a closed connection.

## Calling

`conn.call(destination, path, interface, member, signature, args)` calls a method whose
arguments are simple values (numbers, strings, arrays of them) and returns its serial.
`conn.beginCall` gives a `Writer` for any other arguments. Match the answer by serial
(`m.reply_serial`), or keep the calls in a `bus.Pending(Tag, n)` table, which also gives back
what each call was for:

- `pending.expect(serial, .register)` remembers a call;
- `pending.take(&m)` returns its tag when the reply or error comes;
- `expectFromBus` is for calls to the bus itself. Their answers count only if the bus sent
  them, since any program could send a reply-shaped message;
- `pending.takeFrom(&m, sender)` does the same for a call to another program whose unique name you
  know (`bus.getNameOwner`, `NameOwnerChanged`): dbus-daemon passes on answers from programs that
  weren't asked, and plain `take` would believe one that guessed the serial.

**Open files** go with a message through `conn.sendFiles(&w, files)`: set `conn.files = .ask` before
connecting, say how many in the header (`wire.Fields.files`), and write each `h` value as its place
in the list. They stay yours to close. Files that come *in* are not taken yet.

Signals reach you only if you ask: `bus.addMatch(&conn, .{ .interface = ..., .member = ... })`
writes the rule, quoted as the spec says. `bus.nameOwnerChanged(&m)` reads the bus's
`NameOwnerChanged`, and only when the bus itself sent it.

## Serving an object

An object is plain data: a path, a context pointer, and its interfaces. Each interface lists its
methods (each with a small handler), its signals and its properties (one `get`, and optionally
one `set`, for all of them):

<!-- snippet: src/dbus/tests/docs_test.zig#object -->
```zig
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
```

Then put the objects in a `Server`, ask for a name, and hand every message to `server.handle`
(as in the loop above):

<!-- snippet: src/dbus/tests/docs_test.zig#serve -->
```zig
app.object = .{ .path = "/org/example/Counter", .interfaces = &.{&Counter.interface}, .ctx = &app.counter };
app.objects = .{&app.object};
app.server = .{ .objects = &app.objects };
_ = dbus.bus.requestName(&app.conn, "org.example.Counter", dbus.bus.name_flags.do_not_queue);
_ = app.appearance.start(&app.conn); // the desktop's dark or light, and its accent
```

The server does the rest:

- A call with the wrong arguments gets `InvalidArgs` before the handler runs. A handler that
  returns `error.BadMessage` (a number out of range, say) gets the same.
- An unknown path, interface, method or property gets the standard error for it.
- A call that names no interface finds the method by name, as the spec allows.
- A handler that doesn't answer gets an empty reply sent for it, and one that starts an answer
  and never sends it an error. A caller never gets two answers. A handler that wants to answer
  later calls `call.later()`, keeps the `bus.Caller`, and answers with `caller.ok(&conn)` or
  `caller.fail(...)` when it knows.
- `org.freedesktop.DBus.Properties` (`Get`, `GetAll`, `Set`) comes from the interface's tables.
  After a change, `bus.propertiesChanged(&conn, &object, &interface, &.{index}, &.{})` sends
  the signal with the new values.
- `Introspect` is written from the same tables, with the paths below as child nodes, so it can't
  disagree with what the object really does. `Peer` (`Ping`, `GetMachineId`) is answered too.

## Following the desktop's theme

`dbus.portal.Appearance` reads `org.freedesktop.appearance` from the portal
(`org.freedesktop.portal.Settings`): `color-scheme` (no preference, dark or light),
`accent-color` (sRGB, 0 to 1), `contrast` and `reduced-motion` (`still`, which GNOME's own
`enable-animations` switches too). Call `start` once, then pass it every message; it
returns which values changed, so the app restyles only then.

- Hand the two to `ui.Theme.of` and `Ui.setTheme` ([Theme](ui.md#theme)): light when
  `color_scheme` is `.prefer_light`, strong when `contrast` is `.high`.
- It asks with `ReadOne`, and falls back to the older `Read` on a portal that lacks it
  (unwrapping the extra variant some portals put around the answer).
- It follows `SettingChanged`, but only from the portal's current owner: any program can send
  us a signal. When the portal restarts, it reads everything again, and forgets the reads still
  out: an answer counts only from the current owner, so the old portal's late answer can't undo
  the new one's.
- A setting the portal doesn't have is at its default, even if an earlier portal had it; if no
  read has been answered, `known` stays false. An accent colour out of range means "no accent",
  as the spec says.

### Looking like the desktop, whichever it is

An app that only wants to look right uses `dbus.look.Follow` instead. It has one descriptor for the
app's loop and one answer, `now`: `dark`, `still` (nothing moves), `strong` (more contrast) and `own`. Hand the first three to
`ui.Theme.of` and `Ui.setMotion`. `zui.run` does all this by itself.

- On **KDE** it reads and watches `kdeglobals`: that is there at once, and needs no bus. Where the file names no colour, because
  nobody has chosen one yet or a Flatpak can't see it, it asks the portal.
- **Everywhere else** it asks the portal. Who chose neither dark nor light gets light there, as from other apps. Without a session
  bus it reads `kdeglobals`, and without that file the desktop counts as dark.

**An app that belongs to one desktop** can ask for a setting that only this desktop has, such as all the colours it is drawn
with:

```zig
var look: dbus.look.Follow = .init(gpa, environ, .{ .own = .{
    .desktop = "Example", // as in XDG_CURRENT_DESKTOP; nobody else is asked
    .namespace = "org.example.appearance",
    .key = "colors",
} });
```

With `.buttons = true` it also reads where the person has the buttons of windows, in KDE or in GNOME: `look.now.buttons`, for
`ui.ButtonLayout.parse`.

`look.ours` says whether this is that desktop, and `look.now.own.slice()` has the setting's numbers (an `au`, up to 16). What they
mean is between the desktop and its apps. Where the look is chosen in the desktop's settings, leave the app's own switch for
light and dark away.

Call `init` early and `settle` right before the first frame: the portal answers while the app loads its
fonts, and the first frame has the right colours. It waits for 150 ms at most.

## A tray icon

`dbus.tray.Tray` puts an icon in the desktop's tray (a `StatusNotifierItem`) with a menu
(`com.canonical.dbusmenu`), registered with the `StatusNotifierWatcher`. The app describes what
the tray shows in a `Look`:

<!-- snippet: src/dbus/tests/docs_test.zig#tray -->
```zig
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
```

Set it up once, and serve its two objects through the app's `bus.Server`:

<!-- snippet: src/dbus/tests/docs_test.zig#tray-start -->
```zig
app.tray.init(tray_look, 1); // 1: the process's first tray; it must not move now
app.objects = app.tray.objects(); // the item and its menu
app.server = .{ .objects = &app.objects };
_ = app.tray.start(&app.conn); // takes its name, follows the watcher, registers
```

An app with objects of its own on the same connection (MPRIS, say) puts them in the same
`Server`:

<!-- snippet: src/dbus/tests/docs_test.zig#tray-and-own -->
```zig
// One server for everything the connection serves. `handle` answers every call (with
// UnknownObject for a path it doesn't have), so a second dispatcher after it never runs.
const tray_objects = app.tray.objects();
app.all = .{ tray_objects[0], tray_objects[1], &app.object };
app.server = .{ .objects = &app.all };
```

In the loop, give the tray every message the server didn't take, then read what the user did:

<!-- snippet: src/dbus/tests/docs_test.zig#tray-loop -->
```zig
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
```

- **Changing it.** `update(conn, new_look)` swaps the look and tells the tray only what changed
  (`NewTitle`, `NewIcon`, `NewAttentionIcon`, `NewToolTip`, `NewStatus`, `NewMenu`, a new menu
  revision, and `PropertiesChanged` for `ItemIsMenu`), so it fetches only that. The look's slices
  are the app's: they must stay valid until the next `update`. If the send queue is full, what couldn't go is kept (`behind()` says so) and sent by `resend`, the
  next `update` or the next `handle`: call `resend` once the connection has flushed.
- **Icons.** An `icon_name` from the theme, or `icon` pixmaps (ARGB, not premultiplied; see
  `argbFromRgba`) at every size you have, so the tray never scales one into a blur. A pixmap
  whose length doesn't match its size, or bigger than 1024 px, is left out. So is one that
  doesn't fit the reply: each pixmap must leave `pixmap_reserve` (16 KiB) of the connection's
  `scratch` free (192 KiB by default), so the rest of the item still answers. Sizes 16 to 128
  px take 87 KiB; a 256 px pixmap alone takes 256 KiB, so to send one, make `scratch` bigger
  (`Buffers.alloc(gpa, .{ .scratch = ... })`).
- **The menu** is a flat list: `parent` puts an item in another's submenu. Items can be
  `checkmark` or `radio` (with `checked`), `separator`s, greyed out (`enabled = false`) or
  hidden. A click on an item that can't be clicked is dropped. Menu choices come back as
  `.menu` events with the item's `id`.
- **Focus.** On Wayland an app can't raise its window without an activation token. The tray
  sends one just before a click; the click's event carries it (`click.token.get()`), for
  `xdg_activation_v1.activate`. Only the last four tokens are kept, since any program can send
  them.
- **Scrolling.** Touchpads send many small deltas, wheels send 120 per notch. `Notches` adds
  them up into whole notches, at most 4 per delta; turning back drops what was left over.
- **Online or not.** `online()` is true from `start` until the watcher says otherwise (no
  watcher, or it went away), and true again when a watcher comes and the tray registers with
  it. It is false while a registration waits for room in a full send queue. An answer from a watcher that has since restarted doesn't count. Each change also comes
  as an event, to log or act on: `.registered` (the watcher's answer) and `.watcher` (one came
  or went; a restart says nothing).
- **Text is made safe.** The tooltip is escaped (`&`, `<`, `>`) because Plasma reads it as
  markup, unless `tooltip_markup` says it already is. Every string the app gives is cut where
  it stops being UTF-8: the bus drops a sender of bad UTF-8, and a file name mustn't take the
  whole connection down.
- **One tray per connection.** The item and its menu live at fixed paths (`/StatusNotifierItem`,
  `/MenuBar`), which is where trays look, so two trays on one connection would answer for each
  other. A second tray needs a connection of its own, with `instance` 2 for its bus name.
- **Left out.** `ContextMenu` is refused, since the tray shows the dbusmenu itself. Overlay
  icons and attention movies are always empty. Events beyond 16 waiting are dropped.

## Tests never touch the real bus

`dbus.testing.FakeBus` is the bus's end of a socket pair, in the same process. It signs a
connection in, answers the bus's own methods (`Hello`, `RequestName`, `AddMatch`,
`GetNameOwner`...), and lets the test play any other program: call the app's objects, answer
its calls, send it signals.

<!-- snippet: src/dbus/tests/docs_test.zig#test -->
```zig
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
```

Then `fake.receive()` (or `receiveOther()`, which answers the bus's own calls on the way) gives
what the app sent. The fake waits at most a second for anything, so a test whose message never
comes fails instead of hanging.

For a real bus, `dbus.testing.PrivateDaemon` starts `dbus-daemon` with its own config file and
socket in a fresh folder under `.zig-cache/tmp`, through `prlimit --core=1:1` (`--core=0:0` when
the caller's hard core limit is 0 already, which `prlimit` couldn't raise), with an
environment of only `PATH` and that folder. zui's own test signs in, takes a name and calls
itself through it. Where `dbus-daemon` isn't installed, that test is skipped, not passed.

No test reads the inherited `DBUS_SESSION_BUS_ADDRESS`, uses `/run/user/1000`, or runs
`dbus-run-session`.

## What it doesn't do

- **Files that come in** (`h` values). A message that carries one can be read, but the file itself isn't
  received. Sending them works: `conn.sendFiles`.
- **Other sign-ins and transports.** Only `EXTERNAL` on a Unix socket, which is what every
  Linux session bus offers.
- **Writing big-endian.** zui writes little-endian and reads both. The writer's `.order = .big`
  exists to test readers.
