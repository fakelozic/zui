# Protocols

zui talks to the compositor itself, over the Wayland socket, without libwayland
([decision 0002](../decisions/0002-own-wire-client.md)). This page says how that works, which
protocols zui ships, and how an app adds its own. The code is in `src/wl/` and
`tools/scanner.zig`.

## The pieces

- **`wl.Conn`** is one connection: the socket, a send buffer, a receive buffer, the fds in
  flight, and a table of objects. It is about 33 KB, all inline. It never allocates.
- **The scanner** (`tools/scanner.zig`) runs at build time. It reads protocol XML files and writes
  Zig: one struct per interface, with a function per request, an `Event` union, the enums as
  `u32` constants, and a **descriptor**.
- **A descriptor** (`wl.Interface`) is plain constant data, like libwayland's `wl_interface`. It
  lists the interface's requests and events in opcode order, each with its signature: which
  arguments are strings, objects, new objects or fds, and which interface an object argument
  is. `Conn` keeps a pointer to a descriptor for every object. That is how it knows which
  events carry fds, and which objects an event creates.

Because `Conn` only sees descriptors, bindings generated in separate runs work on the same
connection. zui generates its own set once, and an app generates its extras with the build
helper ([decision 0004](../decisions/0004-interface-descriptors.md)).

## Connecting

`wl.Conn.open(environ)` connects the way libwayland does:

1. `WAYLAND_SOCKET`: a socket the parent process passed down. It is used once per process.
2. `WAYLAND_DISPLAY`: a socket name in `XDG_RUNTIME_DIR`, or an absolute path.
3. Otherwise `wayland-0` in `XDG_RUNTIME_DIR`.

It takes a `zui.os.Environ`, as every zui call that reads the environment does: make one with
`.of(init.environ)` from `std.process.Init.Minimal` (or `.of(init.minimal.environ)` from
`std.process.Init`). Nothing in zui reads a global environment.

## Sending requests

Each request is a generated function. The first two arguments are always the connection and
the object: `p.wl_surface.attach(&conn, surface, buffer, 0, 0)`. Object arguments are plain ids
(`u32`, 0 for none).

- A request that creates an object returns the new id. The object gets its parent's version,
  as in libwayland. `wl_registry.bind` takes the interface and the version to bind at.
- A request newer than the object's version (its `since`) fails with `error.Unsupported` before
  anything is sent. Without this check the compositor would end the connection with a protocol
  error.
- A destructor request (`destroy`, `release`) marks the object gone. Its events are dropped until
  the compositor's `delete_id` frees the id. A destructor newer than the object (`wl_keyboard.release`
  is version 3) fails with `error.Unsupported`, and nothing is sent, so no `delete_id` will come:
  drop such an object with `conn.forget(id)`. Its events are ignored from then on, and its id isn't used again
  while the compositor still has it.
- **A request owns the fds you give it, on every path.** If it fails (an old object, no free id,
  a full buffer), it closes them. Never close an fd after passing it to a request.
- Requests wait in the send buffer. `flush` sends them; it returns `error.WouldBlock` when the
  socket is full. `roundtrip` and `wait` flush for you. If the buffer itself fills up, `send`
  waits up to two seconds for room. That only happens when the compositor stops reading.
- Requests a handler sends while `roundtrip` dispatches stay in the buffer until the next flush
  (the next `roundtrip`, `wait` or `flush`).

## Reading events

`conn.next()` returns the next event, or null. It never waits. It returns what is already in
the receive buffer first, and reads the socket only when the buffer holds no whole message.

Decode an event with `m.decode(I)` (an error if the object isn't an `I`), or with `m.as(I)`,
which gives null for other interfaces. Then `switch` on it, as in this handler from zui's tests:

<!-- snippet: src/wl/testing/protocols_test.zig#handle -->
```zig
pub fn handle(a: *App, m: wl.Message) wl.Error!void {
    if (try a.globals.handle(m)) return;
    if (try m.as(manager)) |event| switch (event) {
        .toplevel => |e| a.window = e.toplevel,
        .finished => {},
    } else if (try m.as(handle_i)) |event| switch (event) {
        .app_id => |e| {
            @memcpy(a.app_id[0..e.app_id.len], e.app_id);
            a.app_id_len = e.app_id.len;
        },
        .state => |e| a.activated = std.mem.readInt(u32, e.state.bytes[0..4], .little) == handle_i.State.activated,
        .done => a.done = true,
        else => {},
    } else return error.BadMessage;
}
```

Some rules:

- **A message is valid until the next call to `next`.** Strings and arrays point into the receive
  buffer. Copy what you keep.
- **Decode it once.** Its fds go to the first decode, and you own them. If nobody decodes a
  message, `next` closes its fds, so they can't be mistaken for a later message's.
- **A null string comes out empty** in a typed event. `m.args` (decoding by signature alone)
  keeps the difference.
- `{f}` prints a message as `WAYLAND_DEBUG` would: `wl_registry#2.global(7, "wl_output", 4)`.

### Buffered events come first

A roundtrip returns as soon as its own `wl_callback.done` arrives. Events the compositor sent
right after it can already be in the receive buffer, with nothing left on the socket. A loop
that dispatches only when the fd is readable never sees them. That is how lull's timer once
missed a layer surface's first `configure` and never drew (lesson 2026-12-08).

So, before every update and before sleeping in `poll`, drain the connection:

<!-- snippet: src/wl/tests.zig#loop -->
```zig
try c.wait(null); // flushes; returns at once while a message is buffered
try c.dispatch(&h); // everything buffered or on the socket, without waiting
```

An app with its own `poll` loop uses `conn.fd`, `conn.pollEvents()` (POLLOUT too while a flush
is waiting), and `conn.pending()`: while it is true, poll with a zero timeout. A test in
`src/wl/tests.zig` makes the fake compositor send an event right behind a `done`, and checks
that the socket is quiet but `dispatch` still finds it.

## Objects

- **Client ids** run from 2 to 511 (1 is the display), so 510 objects at once.
- **Server ids** start at `0xff000000`. The compositor creates these objects itself, with a
  `new_id` in an event: a window handle from `zwlr_foreign_toplevel_manager_v1.toplevel`, or a
  clipboard offer from `wl_data_device.data_offer`. `next` takes them on before it returns the
  event, at the parent's version. ryos had to call `adopt` by hand at exactly the right moment,
  or the object's first events were lost. `conn.adopt` is still there for an untyped `new_id`.
- When you destroy a server-created object, its id is free at once: the compositor sends no
  `delete_id` for those.
- **Destroy every server-created object you don't keep.** A clipboard offer (`wl_data_offer`)
  arrives with every copy in any app. Each one you leave alive holds one of the 512 server slots,
  and the 513th ends the connection with `error.TooManyObjects` (libwayland would only leak
  memory). `input.Clipboard` destroys the ones it replaces; an app that binds its own
  `wl_data_device` must do it itself.
- Up to 510 client objects and 512 server objects at once; `error.TooManyObjects` after that.
- A message that breaks the protocol ends the connection with `error.BadMessage`, as libwayland's
  does: a message larger than 4,096 bytes, an opcode its interface doesn't have, a message whose
  fds didn't come with it, or more fds than one read can hold.

The registry helper, `wl.Globals`, keeps the globals the compositor announces (up to 96) and
binds one at the newest version both sides know: `try globals.bind(&conn, p.wl_compositor, 6)`.

## The protocols zui ships

zui generates 14 protocols from `protocols/` and exposes them as `zui.wl.protocol`:

| Protocol | For |
|---|---|
| `wayland` | the core: surfaces, buffers, seats, outputs, the clipboard |
| `xdg-shell` | ordinary windows and popups |
| `xdg-decoration-unstable-v1` | asking for server-side window borders (KWin) |
| `xdg-activation-v1` | handing focus to another window |
| `xdg-foreign-unstable-v2` | a name for a window, so another program can put its own in front of it |
| `primary-selection-unstable-v1` | the words picked last, for pasting with the middle button |
| `xdg-output-unstable-v1` | output names and logical sizes |
| `wlr-layer-shell-unstable-v1` | panels, overlays and wallpapers |
| `ext-session-lock-v1` | lock screens |
| `viewporter` | scaling a buffer to a surface size |
| `fractional-scale-v1` | scales like 1.25 and 1.5 |
| `linux-dmabuf-v1` | pictures that lie in the graphics card's memory, as [the painter](gpu.md) makes them |
| `cursor-shape-v1` | named cursors without a cursor theme |
| `ext-background-effect-v1` | blur behind a window (KWin) |

## Adding your own protocols

An app with protocols zui doesn't ship (ryos's shell needs three) generates them with the build
helper. In the app's `build.zig`, `protocols` is `@import("zui").protocols`, and `zui_dep` is the
app's `b.dependency("zui", .{ ... })`. zui's own build makes the same call to test it:

<!-- snippet: build.zig#protocols -->
```zig
const shell = protocols(b, zui_dep, &.{
    b.path("src/wl/testing/fixtures/wlr-foreign-toplevel-management-unstable-v1.xml"),
    b.path("src/wl/testing/fixtures/wlr-virtual-pointer-unstable-v1.xml"),
    b.path("src/wl/testing/fixtures/virtual-keyboard-unstable-v1.xml"),
});
```

Then import the module (`exe.root_module.addImport("shell", shell)`) and use it beside
`zui.wl.protocol`, on the same `Conn`. The handler above is exactly that: `manager` and
`handle_i` come from the app's module, `a.globals` is zui's.

- Pass the **same** `zui_dep` the app imports `zui` from. A second `b.dependency("zui", ...)` with
  other options builds a second copy of zui, and its `Conn` is a different type.
- Interfaces of zui's protocols that your XML names (`wl_surface`, `wl_seat`) are not generated
  again: the descriptors point at zui's.
- An object argument of an interface no XML defines gets no descriptor. A request or event that
  creates one is a build error, because `Conn` couldn't know what the new object is.
- Defining an interface zui already ships (vendoring `xdg-shell.xml`, say) is a build error too: it
  would get a second descriptor, and `m.is` would tell the two copies apart.
- Put all of an app's XMLs in **one** `protocols` call. Two calls make two modules, and an
  interface in one can't name an interface in the other.

## Testing without a compositor

`zui.wl.testing.Fake` is an in-process fake compositor: zui's own wire code as the server end of
a socketpair, on its own thread. It answers `sync` and `get_registry`, advertises the globals you
give it (any descriptor, an app's own too), takes binds, pings on an `xdg_wm_base` bind and
counts the pongs. Tests add behaviour with hooks (`on_bind`, `on_request`, `after_sync`) and send
events with `post`. What windows meet (sizes, scales, late frame callbacks) is played by
[`surface.testing.Compositor`](surfaces.md#testing-without-a-compositor).

The decoder has a fuzz test. `zig build test-wl` runs its corpus and 4,000 mutated inputs from a
fixed seed, and checks that no fd leaks. `zig build fuzz-wl --fuzz=1M` fuzzes in earnest (it
uses the LLVM backend, because the default backend of a debug build emits no coverage for the fuzzer).

## Limits

| Limit | Value | When it's reached |
|---|---|---|
| A message, sent or received | 4,096 bytes | `error.BadMessage` |
| Fds in one send | 28 | the send buffer is flushed first |
| Client objects | 510 | `error.TooManyObjects` |
| Server objects | 512 | `error.TooManyObjects` |
| Waiting for room to send | 2 s | `error.Timeout` |
| A roundtrip (`roundtrip_limit_ns`) | 5 s, even while events keep coming | `error.Timeout`; the sync is forgotten, so a late answer is dropped |

## Where the code came from

- `wire.zig`: lull's `wayland/wire.zig`, with its roundtrip fixes (wait for opcode 0 of the
  callback; check the deadline while events keep coming, too), plus ryos's server-created ids and `adopt`.
- `tools/scanner.zig`: lull's scanner (identical in ryos), changed to emit descriptors, doc
  comments and formatted code.
- `sys.zig`: the few calls the wire needs, from lull's `sys.zig`. The ones that are the same in
  `zui.os` (`close`, `monoNs`, the socket address) are now `os.sys`'s; the ones that can fail keep
  `wl`'s own error set and errno.
- `protocols/`: byte-identical copies from lull and ryos.
