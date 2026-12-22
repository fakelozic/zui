# The loop

A zui app runs on one thread that sleeps in `poll` until something happens: a message from the
compositor, one of the app's own descriptors, or a deadline. This page says how that loop runs,
the two ways to run it, and the rules that keep it from missing a message or burning power.
The code is `surface.Loop`, in `src/surface/loop.zig`.

## Two ways to run

**Let `Loop` run it.** The app is any struct with two methods: `handle(m)` for every Wayland
message, and `update(loop)` once all of them are handled. The app on the
[Surfaces](surfaces.md) page is one:

<!-- snippet: src/surface/docs_test.zig#run -->
```zig
try loop.run(&app); // dispatch, update, wait; until `stop`
```

`run` repeats three steps until `update` calls `loop.stop()`:

1. **Dispatch**: every message already read, then what the socket has, to `app.handle(m)`.
2. **Update**: the app draws its frames, reads its own descriptors and calls `wakeAt` for
   anything it needs later.
3. **Wait**: flush what was sent, then sleep in `poll` until the socket, a descriptor or the
   deadline wakes it.

**Keep your own loop.** An app that already has a `poll` loop (lull's window process does)
keeps it. Every layer below the loop exposes its descriptors and deadlines and never blocks, so
the app puts the Wayland socket into its own `poll`:

<!-- snippet: src/surface/docs_test.zig#own-loop -->
```zig
// 1. Every message already read, then what the socket has (a bounded number of reads).
try loop.dispatch(&app);
if (app.closing) break;
// 2. Draw, if a frame is wanted (`update` without a `Loop` would do the same).
if (app.window.wantsFrame()) if (try app.window.begin()) |frame| {
    var canvas = frame.canvas();
    for (frame.redraw.items()) |dirty| canvas.clear(dirty, app.accent);
    try app.window.present(&frame);
};
// 3. Send, then sleep until the socket, the app's own fd or the next deadline.
display.flush() catch |err| if (err != error.WouldBlock) return err;
var fds = [_]linux.pollfd{
    .{ .fd = display.conn.fd, .events = display.conn.pollEvents(), .revents = 0 },
    .{ .fd = own, .events = linux.POLL.IN, .revents = 0 },
};
// Never sleep while a whole message waits in the buffer: the socket may stay quiet.
const deadline = app.window.surface.deadline(); // null: nothing to check later
const timeout: ?u64 = if (display.conn.pending()) 0 else if (deadline) |d| d -| os.sys.monoNs() else null;
try os.sys.poll(&fds, timeout);
_ = app.window.surface.check(os.sys.monoNs()); // `.visible = false` once frames stop
```

What the app needs from zui for this:

| What | Where |
|---|---|
| the socket | `display.conn.fd` |
| what to poll it for | `display.conn.pollEvents()`: `POLL.IN`, plus `POLL.OUT` while a send waits for room |
| "don't sleep now" | `display.conn.pending()`: a whole message is already in the buffer |
| the next deadline | each surface's `deadline()` (null: none) |
| sending | `display.flush()`; `error.WouldBlock` means poll for `POLL.OUT` and flush again |
| bounded reading | `loop.dispatch(&app)` works without `run`; so do `conn.nextBuffered()` and `conn.fill()` |

## Buffered messages first

Always hand out every message already in the read buffer before an update, not only when the
socket is readable. A roundtrip stops at its own answer and leaves whatever came after it in
the buffer; the socket then stays quiet. lull's glass lost a layer surface's first configure
this way: the surface waited for a configure that had already arrived, and never drew (lesson
2026-12-08).

So `dispatch` takes the buffered messages first, and `wait` never sleeps while one is there
(`conn.pending()`): it still polls, with a timeout of 0.

## Bounded reads

`dispatch` reads the socket at most `max_reads` (8) times per pass, taking every whole message
after each read. A compositor that never stops sending can't keep the app's other descriptors
waiting: the next pass comes after an update and a look at every descriptor. Every read counts,
even one that brings only the connection's own bookkeeping (a `delete_id`), or the bound isn't
one (lesson 2026-12-09).

## Idle costs nothing

With nothing buffered and no deadline, `wait` calls `poll` with no timeout. An app with nothing
changing doesn't wake at all: no timer ticks, no "check every 16 ms". Animation doesn't need a
timer either. A surface asks for a frame callback with each frame, and the callback arrives as
a message, which wakes the loop.

`loop.sleeps` counts the times `wait` really slept, and `loop.endless_sleeps` those with no
timeout. Tests use them; so can an app that wants to measure itself.

## Deadlines

`loop.wakeAt(t)` wakes the loop at `t` (monotonic nanoseconds, `os.sys.monoNs()`) at the
latest: a tooltip in 500 ms, the next second of a clock, a key repeat. The earliest one wins.
A deadline lasts one wait, so `update` sets the ones still needed every time. `wakeAt(null)`
does nothing, so a surface's `deadline()` can be passed straight in.

A time that has passed makes the next `wait` return at once, so ask for it only once what was due
has been done. A surface's `deadline()` stays in the past until its `check(now)` has run: call
`check` first. And a time that only a frame deals with (a note that a paint clears) means nothing
while the window is hidden, as no frame comes; asked again on every pass, it keeps a core busy.
`zui.run` asks only for times still ahead.

`wait` uses `ppoll`, so the timeout has nanosecond resolution; the kernel decides how late the
wake really is.

## The app's own descriptors

`loop.add(fd, events)` waits on a descriptor of the app's (a socket to another process, a
pidfd, an inotify watch) and returns its slot. After a wait, `loop.ready(slot)` says what
`poll` saw. Remove a source once it hangs up (`POLL.HUP`): `poll` keeps waking for it, and the
loop would never sleep. The loop holds 16.

## Workers

The UI runs on one thread (`zui.run` has others help it paint a large area, and waits for them:
[Several threads](drawing.md#several-threads)). A worker thread (a download, a decoder) hands results over through
an `os.Queue`: it pushes, and the push wakes the loop through the queue's eventfd.

<!-- snippet: src/surface/docs_test.zig#queue -->
```zig
const Results = struct {
    display: *surface.Display,
    queue: os.Queue(u32, 8) = .{},
    slot: usize = 0,
    sum: u32 = 0,

    pub fn handle(r: *@This(), m: wl.Message) !void {
        _ = try r.display.handle(m);
    }

    pub fn update(r: *@This(), loop: *surface.Loop) !void {
        // The loop already drained the wake: just pop until null.
        while (r.queue.pop()) |n| r.sum += n;
        if (r.sum == 6) loop.stop();
    }
};
var results: Results = .{ .display = &display };
var loop = surface.Loop.init(&display.conn);
results.slot = try loop.addQueue(&results.queue); // its eventfd joins the poll
defer results.queue.closeWake();
const worker = try std.Thread.spawn(.{}, Worker.run, .{&results.queue});
try loop.run(&results); // sleeps until a push wakes it
worker.join();
```

`addQueue` opens the queue's wake descriptor and adds it. The loop drains the wake before the
update, so the app only pops until null. This is tape's pattern.

## Where the code came from

lull's window `serve` (one `poll` for Wayland, its socket and the frame clock; a bounded read),
tape's worker queue that wakes the UI's `poll` through an eventfd, and lull's glass `due` (the
next deadline, or none).
