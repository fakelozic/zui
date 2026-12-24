# The GPU painter

`zui.gpu` paints a draw list on the graphics card, through one process that does it for every app. It is **experimental**:
`zui.run` doesn't use it yet, and an app that doesn't name `zui.gpu` carries none of it. [The plan](../gpu-plan.md) says what
comes next, and [decision 0007](../decisions/0007-one-locked-painter.md) why it is one process.

```
an app                              zui-painter                          the compositor
draw.List ─► Maker                  Gate ─► Card
             shapes, new marks ───► copy, check, paint ───► a picture ─► shows it
             in shared memory       (no files, no network)  and its fence
```

An app never opens the card and never loads its driver.

## What crosses

- **Shapes**: 64 bytes each, a rectangle and how to fill it. There are four kinds: a box with its border, a shadow, a letter, a small picture.
- **Marks**: the pixels of a letter or a picture. Each crosses once, gets a number, and is named by it.
- **Pictures**: for each window up to three, as files (dmabufs) that a compositor can show without copying.

`Maker` turns a `draw.List` into shapes and marks. An icon is a mark like a letter: which part of each pixel it covers, once, and
its colour in the shape, so a hover sends nothing new. What the four kinds can't show (gradients, emoji, images, dithered
light), zui's own canvas paints once, and it crosses as a picture. A line of text keeps its shapes, so scrolling makes few
new ones. When a frame has something too big for all this, `make` says `cannot`, and the app paints it on the processor.

Edges [mix by light](drawing.md), for which one has to know what is under them. A shader can't read that, so each shape also says
what it lies on. `Maker` keeps track of the boxes, gradients and images it has drawn, and cuts a line or an icon in two where
one of them ends.

## The app's side

`Link` never waits. Until it says `ready`, after `refused` and after `gone`, paint on the processor as before.

```zig
var link = zui.gpu.Link.connect(path) catch return paintHere(); // nobody there

// Poll link.fd, then:
while (link.next()) |event| switch (event) {
    .ready => _ = link.window(0, width, height, 2, layouts_the_compositor_shows),
    .buffers => |b| try useBuffers(b), // make wl_buffers of them, then b.close()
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
if (link.room()) |room| {
    if (try maker.make(room, &list, scale, size, damage, &words, background) == .yes)
        _ = link.frame(0, buffer, &maker, damage);
}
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
| Letters and pictures at a time | 4,096, in 1 MB of letters and 4 MB of pictures |
| Work in a frame | the window painted over 40 times |
| Frames on the card | 1 from each app |
| Windows | 16, of up to 3 pictures, 512 MB together, and 2 GB for all apps |
| The painter's time | a quarter: after each ask an app waits three times as long as it took |
| Connections from one process | 4, of 64 in all |

A frame that is too much is `refused`, and the app may go on. Anything that no working app says ends the conversation.

## Locking a process in

`zui.os.confine.lock` is what the painter uses, and any program can. Afterwards it can open no file, reach no network, start no
program, and make only the kernel calls it named. What is open stays open. It can't be undone.

Lock before you start threads. Before Landlock's version 8 the lock on files holds for the thread that asks and what it starts,
not for threads that run already; `held.files` is false when that leaves a file open to them. Files a driver must open again are
named in `.files`: the painter names `/dev/nvidiactl`, and nothing else, when it runs on NVIDIA's own driver.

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

On an RTX 3060 (24 December 2026, ReleaseSafe), a 1080p page with 200 lines of text goes from the app's draw list to the finished
picture in 0.26 ms (p95 0.45), over the socket and back. One processor core paints the same page in 1.1 ms. For twenty cards with
shadows, icons and switches at 4K the card takes 0.6 ms and the processor 8.

The painter has 13 MB of its own for all apps together, nearly all of it the driver's, and is ready 60 ms after it was
started. The first time, and after an update of the driver, that is a quarter of a second: the driver compiles the shader,
and the painter starts itself once more so as not to keep the 50 MB that took. With NVIDIA's card it loads NVIDIA's driver only.

An app writes its frames straight into the memory it shares with the painter, and keeps 8 bytes for each letter on the page.
