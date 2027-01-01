# The GPU painter

The graphics card can paint an app's window, through one process that does it for every app. It is **experimental**, an app has to ask
for it, and one that doesn't carries none of it:

```zig
try zui.run(init, State, &state, .{ .title = "Photos", .view = view, .card = &zui.runner.card.way });
```

[The plan](../gpu-plan.md) says what comes next, and [decision 0007](../decisions/0007-one-locked-painter.md) why it is one process.

## Is it for my app?

For a large window that scrolls, or in which much moves: there the app and the desktop need a quarter of the processor's time, as nobody has to copy
the picture, and the app needs no memory for it. Not for a small window, or one that mostly stands still: the processor is done sooner there, and
needs no painter beside it. [What it costs](#what-it-costs) has the numbers.

## Who paints

The app asks, and `run` decides (`src/run/card.zig`):

| | Who |
|---|---|
| The first pictures, until the painter and the compositor have both answered, and the card has memory for them and the photos on the page | the processor, so a window is there at once and nothing stands still |
| Every picture after that, small changes too | the card |
| Another card than the compositor's, or a compositor that takes no such pictures | the processor, for good |
| The painter isn't there, is gone, refuses, or says nothing for 150 ms | the processor, from the very next picture. The card is tried again after a second, then two, four, up to a minute |
| Pictures that are others each time, such as a film or a photo while it is zoomed, or more than fits | the same |

What was on the screen stays there until the next picture is done, so nothing flickers and no window goes blank. There is no switching back and forth by the size of a
change: with both painting, a window would need memory for both. While the card paints, the window's own buffers are given back.

Menus and tips are windows of their own to the compositor, small, and painted by the processor.

While a window is dragged larger, its pictures on the card are larger than it is, and the compositor shows a part of them: new memory takes longer to get than a picture
to paint. A window that is hidden gives its pictures on the card back (`reclaim_hidden_ns`).

```
an app                              zui-painter                          the compositor
draw.List ─► Maker                  Gate ─► Card
             shapes, new marks ───► copy, check, paint ───► a picture ─► shows it
             in shared memory       (no files, no network)  and its fence
```

An app never opens the card and never loads its driver.

## What crosses

- **Shapes**: 64 bytes each, a rectangle and how to fill it. There are five kinds: a box with its border, a shadow, a letter, a picture, and the cut that
  takes away what lies outside a window's own round corners.
- **Marks**: the pixels of a letter or a picture. Each crosses once, gets a number, and is named by it.
- **Pictures**: for each window up to three, as files (dmabufs) that a compositor can show without copying.

`Maker` turns a `draw.List` into shapes and marks. An icon is a mark like a letter: which part of each pixel it covers, once, and
its colour in the shape, so a hover sends nothing new. What these kinds can't show (gradients, emoji, images, dithered
light), zui's own canvas paints once, and it crosses as a picture. A line of text keeps its shapes, so scrolling makes few
new ones. When a frame has too much for all this, `make` says `cannot`, and the app paints it on the processor.

A large picture crosses in tiles of 1024 × 1024, and only those that show. 4 MB cross with a frame: where a page brings more, `make` says `more`, and frames that
paint nothing bring the rest first. While the processor still paints the window, `run` has each of them bring 1 MB only (`Frame.most`), so that no picture comes late. After that a
photo that scrolls costs nothing. The pages it lies on are emptied one by one, when nothing on them was shown for longest.

Edges [mix by light](drawing.md), for which one has to know what is under them. A shader can't read that, so each shape also says
what it lies on. `Maker` keeps track of the boxes, gradients and images it has drawn, and cuts a line or an icon in two where
one of them ends.

## The app's side, without `run`

`Link` never waits. Until it says `ready`, after `refused` and after `gone`, paint on the processor as before.

```zig
var link = zui.gpu.Link.connect(path) catch return paintHere(); // nobody there

// Poll link.fd, then:
while (link.next()) |event| switch (event) {
    .ready => _ = link.window(0, width, height, 2, layouts_the_compositor_shows),
    .buffers => |b| try useBuffers(b), // make wl_buffers of them: zui.surface.dmabuf
    .done => |frame| showWhenReadable(frame.fence),
    .refused => {
        maker.forget();
        paintHere();
    },
    .gone => {
        link.close();
        maker.forget();
        paintHere();
        break;
    },
};

// A frame. One at a time: there is no room while the painter still reads the last one.
if (link.room()) |room| switch (try maker.make(room, &list, &words, .{ .size = size, .scale = scale, .area = damage, .background = background })) {
    .yes => _ = link.frame(0, buffer, &maker, damage),
    .more => _ = link.frame(0, buffer, &maker, .{}), // brings pictures; make the frame again when it is done
    .cannot => paintHere(),
};
```

## The painter's side

`zig build painter -Doptimize=ReleaseSafe` builds `zui-painter`. It won't compile without safety checks. systemd holds its door and starts
it when the first app connects:

```ini
# ~/.config/systemd/user/zui-painter.socket
[Socket]
ListenSequentialPacket=%t/zui-painter
SocketMode=0600
AcceptFileDescriptors=no

[Install]
WantedBy=sockets.target
```

```ini
# ~/.config/systemd/user/zui-painter.service
[Service]
ExecStart=%h/.local/bin/zui-painter
LimitCORE=0
```

It opens the card, paints one small picture, locks itself in and only then looks at what an app sent. It leaves half a minute after the last app.
Should it fail again and again, systemd stops starting it, and apps stay on the processor.

A window that is refused other pictures has none: ask again for fewer or smaller ones, or paint on the processor.

## What an app may do

The painter takes each app for hostile. [The audit](../research-2026-12-24-gpu-security.md) has the attacks and the tests.

| | At most |
|---|---|
| Shapes in a frame | 16,384 |
| Letters and pictures at a time | 4,096, in 1 MB of letters and up to 16 pages of pictures, 4 MB each, that come as they are needed |
| Work in a frame | the window painted over 40 times |
| Frames on the card | 1 from each app |
| Windows | 16, of up to 3 pictures, 512 MB together with the pages, and 2 GB for all apps |
| The painter's time | a quarter, while another app is at work too: after each ask an app waits three times as long as it took |
| Connections from one process | 4, of 64 in all |

A frame that is too much is `refused`, and the app may go on. Anything that no working app says ends the conversation.

## Locking a process in

`zui.os.confine.lock` is what the painter uses, and any program can. Afterwards it can open no file, reach no network, start no
program, and make only the kernel calls it named. What is open stays open. It can't be undone.

It holds for every thread, also those that run already. Files a driver must open again are named in `.files`: the painter names
`/dev/nvidiactl`, and nothing else, when it runs on NVIDIA's own driver.

```zig
const held = zui.os.confine.lock(.{ .calls = &.{ .read, .write, .ppoll, .close, .exit_group } });
if (!held.all()) return error.NotLockedIn;
```

## Does it look the same?

Within 2 of 255 in every channel (3 in a pixel or two), for boxes, shadows, letters, icons, gradients and pictures, at rest and
moving by parts of a pixel, at 100, 125, 133, 150 and 200%, on glass and on a solid window. `zig build test-card` compares each
pixel with the canvas's. It needs a card and shows nothing on the screen; without one it skips itself.

One case is further off: ink on ink, such as a word that crosses another. The shape says which box it lies on, not which word, so
the pixels where both have an edge are up to 18 of 255 lighter or darker.

## What it costs

In a real window on KWin, 120 pictures a second, RTX 3060 and i5-12400F (1 January 2027, ReleaseSafe, three runs in turns). Lower is better everywhere. "Done" counts from
the desktop's beat until the picture was sent:

| Window | What happens | Who paints | Done, usually | 95 of 100 under | Processor time: app | desktop and painter | The app's own memory |
|---|---|---|---:|---:|---:|---:|---:|
| 3840 × 2160 | a list scrolls | processor | 3.9 ms | 4.7 ms | 4.1 ms | 7.1 ms | 68 MB |
| | | card | 2.0 | 3.4 | 0.9 | 1.7 | 4 |
| | photos scroll | processor | 3.9 | 5.7 | 5.0 | 7.0 | 82 |
| | | card | 2.7 | 6.8 | 2.8 | 1.9 | 14 |
| | a row lights up | processor | 1.0 | 1.1 | 1.1 | 1.3 | 68 |
| | | card | 1.3 | 2.0 | 0.7 | 1.5 | 4 |
| 800 × 500 | a list scrolls | processor | 0.35 | 0.4 | 0.5 | 1.3 | 7 |
| | | card | 0.9 | 1.6 | 0.4 | 1.5 | 4 |

The card's memory for the pictures comes on top: 33 MB for each at 4K, two or three of them. The slowest pictures are those with a new photo, up to 40 ms by either.

Without a window, on an RTX 3060 (24 December 2026, ReleaseSafe), a 1080p page with 200 lines of text goes from the app's draw list to the finished
picture in 0.26 ms (p95 0.45), over the socket and back. One processor core paints the same page in 1.1 ms. For twenty cards with
shadows, icons and switches at 4K the card takes 0.6 ms and the processor 8.

The painter has 13 MB of its own for all apps together, nearly all of it the driver's, and is ready 60 ms after it was
started. The first time, and after an update of the driver, that is a quarter of a second: the driver compiles the shader,
and the painter starts itself once more so as not to keep the 50 MB that took. With NVIDIA's card it loads NVIDIA's driver only.

An app writes its frames straight into the memory it shares with the painter, and keeps 8 bytes for each letter on the page.
