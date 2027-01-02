# A list the desktop scrolls

31 December 2026 · Zig 0.17.1 · one computer, NVIDIA RTX 3060 · `examples/strips`

**Can a 4K window scroll at 120 and 144 Hz? Yes, when the desktop moves the content instead of getting a new picture of the
whole window for each step.** It also takes less memory. It is an example, not a part of zui: no app needs it yet, and it
only pays in large windows.

## What was in the way

A picture of a 4K window is 33 MB. zui draws only the new rows, but it copies the rest within its memory, and the desktop
copies the picture once more, to the graphics card. That is 11 to 13 ms for each step in ryo-cage, RyOS's window program. A
120 Hz screen gives 8.3 ms, a 144 Hz one 6.9.

## What the example does

The list is cut into strips of about 128 rows, each a surface of its own. For a step, the strips get other places; no pixel
is drawn or sent but for a strip that comes into view. The header and the scroll bar are pictures of their own. The head of
[strips.zig](../../examples/strips/strips.zig) says how it is put together.

## What it costs and saves

A 4K window, a private desktop with the graphics card, 180 to 240 pictures, ReleaseSafe. Processor time for each picture,
desktop and app together:

| Desktop | Pixels a step | One picture | Strips |
|---|---:|---:|---:|
| ryo-cage, 120 Hz | 10 | not measured | 0.9 ms |
| ryo-cage, 120 Hz | 45 (one picture: 50) | 11 to 13 ms, half the speed | 2.3 ms |
| ryo-cage, 144 Hz | 45 | not measured | 2.3 ms |
| KWin, 60 Hz | 45 | 10.3 ms | 2.3 ms |
| Mutter, 60 Hz | 45 | 8.8 to 10.6 ms | 2.6 ms |

Late with strips: 1 to 4 pictures in each run, the ones while the window opens. With one picture ryo-cage showed every second
one only.

| Memory at rest, desktop and app | One picture | Strips |
|---|---:|---:|
| KWin | 116 MB | 65 to 77 MB |
| Mutter | 148 MB | 29 to 37 MB |
| ryo-cage, the app alone | 64 MB | 7 MB |

In an earlier trial of the same design, ryo-cage took 4 MB more of the card's memory for one window, and 22 MB more for five.

**Without a graphics card it is slower**: at full HD, Mutter needed 116 ms for a picture instead of 61. `present` says `.flat`
there, and the window is drawn as always.

## Is it the same picture?

The tests put the window together from its surfaces and compare every pixel with one whole picture, at 100 to 200 %, in odd
sizes, with changing rows, after resizing. On real desktops, the whole 3840 × 2160 screen after a scroll:

| Desktop | Scales | Different pixels |
|---|---|---|
| ryo-cage | 100, 125, 150, 170, 200 % | 0 |
| KWin 6.8.4 | 100, 125, 150, 170 % | 0 |
| KWin 6.8.4 | 200 % | 1, by one shade of 255 |

## What went wrong on the way

- **The light under the pointer** went from row to row while the list ran, and each change was a new picture of one or two
  strips. ryo-cage takes 3 ms for each, so 38 of 240 pictures came late. The light waits for the end of the scroll now.
- **Soft text at half pixels.** At 125 %, a window 1001 high ends within a pixel. The desktop shows it on a whole one, and a
  picture of any other size is stretched. All sizes are rounded as `Surface.bufferSize` does it.
- **KWin's lower corners** stuck out square: see [Compositors](../compositors.md#kwin-rounds-no-surface-under-the-windows-own).
- **Memory goes back in whole pages.** A strip's memory that ended within a page took 512 bytes of its neighbour along.

## Not checked

A real 4K screen at 120 or 144 Hz, AMD and Intel cards, Hyprland, power, and what Mutter's screen looks like pixel by pixel.
A window with glass or its own shadow is drawn as always.

## Again

`zig build examples -Doptimize=ReleaseSafe`, then for example:

```sh
cp zig-out/bin/strips ~/strips-try/
CARD=1 ZUI_MUTTER_MONITOR=3840x2160@120 examples/sandbox.sh ryo-cage ~/strips-try \
  timeout 10 /out/strips --size 3840 2160 --scroll 45 240
```

`--flat` does the same with one picture.
