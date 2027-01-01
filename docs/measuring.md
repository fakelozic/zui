# Measuring

A number about zui says nothing alone. Written down like this, two of them can be compared.

## What kind of number it is

Say which one it is, and keep "something moves" and "nothing happens" apart.

| Kind | What was there | What it can't say |
|---|---|---|
| Headless | The test harness or a bench: only the processor, and a clock of its own | How a real desktop behaves |
| Virtual | A private KWin, Mutter or other desktop, from `examples/sandbox.sh` | What a real screen does |
| Callback | A real desktop, timed by when it asks for the next picture | That the picture was shown |
| Presented | A real desktop that says when each picture reached the screen | How long the screen itself takes |

"It is smooth at 144 Hz" needs the last one, on a screen with 144 Hz.

## How

1. Write down the commit, Zig's version, the build mode (ReleaseSafe), the processor, the kernel, the desktop with its version, the
   screen's rate, the scale, the size of the window, and the kind of number.
2. The computer is in use as it always is, but no build runs beside it. Keep to one core (`taskset -c N`) where the bench allows it.
3. At least 100 pictures to warm up, then at least 1,000, three times. When two builds are compared, let them take turns.
4. Give the middle and the slow end (p50, p95, p99) and the longest of each run, and how many took longer than one picture of the screen. Never only the
   best, and no sum of numbers from different runs.
5. Memory: what is private to the app (`Private_*` in `/proc/<pid>/smaps_rollup`) after warming up and at the end. Pictures shared with
   the desktop are counted apart.
6. At rest and busy for 20 seconds each: processor time and wake-ups, from `/proc/<pid>/stat` and `status`.
7. It is a difference when it is more than 5% and more than the runs differ among themselves. Otherwise it is none.

Say in every table whether lower or higher is better, and what was not measured.

## With what

```sh
# Headless
zig build bench-canvas -Doptimize=ReleaseSafe
zig build bench-motion -Doptimize=ReleaseSafe
zig build bench-typography -Doptimize=ReleaseSafe
# Virtual: needs Mutter, KWin, bubblewrap and D-Bus
zig build bench-counter -Doptimize=ReleaseSafe
zig build bench-motion-live -Doptimize=ReleaseSafe
# What a picture costs, part by part
zig build measure -Doptimize=ReleaseSafe -- --all --trace
# How much of it is the engine and how much the UI part: needs perf and addr2line
zig build measure-bin -Doptimize=ReleaseSafe -Dmeasure-detail=false -p DIR
python3 tools/measure/halves.py DIR/bin/zui-measure
```

More about the last two is in the [measurement guide](../tools/measure/README.md).
