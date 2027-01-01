# Measure ZUI

Run from the repository root with Zig 0.17.1 and Python 3 on Linux. No Python packages are needed. Each command creates a fresh directory. Keep the baseline outside disposable build outputs if you want to reuse it after cleaning.

```sh
# Headless CPU suite, private Mutter presentation and the local offscreen GPU
zig build measure -Doptimize=ReleaseSafe -- --all --scales 120,150,240 --trace --out zig-out/measure/reference

# Real Wayland desktop. Opens and closes one short-lived window per run
zig build measure -Doptimize=ReleaseSafe -- --cases desktop --require-presentation --out zig-out/measure/real

# Isolate the first commit with no follow-up input or warm-up
zig build measure -Doptimize=ReleaseSafe -- --cases desktop,mutter --startup-only --trace

# Large windows (the second at scale 240 is 4K), and a long list with all its rows built
zig build measure -Doptimize=ReleaseSafe -Dmeasure-detail=false -- --cases scroll,long,full --sizes 480x460,1920x1080 --scales 120,240

# A 4K window at 144 Hz, out of sight: clicked at any moment, and its list dragged
zig build measure -Doptimize=ReleaseSafe -- --cases ryo-cage --hz 144 --sizes 3840x2160 --do anytime,drag

# Regression experiment, with internal timing hooks compiled out
zig build measure -Doptimize=ReleaseSafe -Dmeasure-detail=false -- --cases click,full --out zig-out/measure/before
# Repeat after the change, keeping the same machine and build settings
zig build measure -Doptimize=ReleaseSafe -Dmeasure-detail=false -- --cases click,full --compare zig-out/measure/before/summary.json --fail-over 10 --out zig-out/measure/after

zig build test-measure -Doptimize=ReleaseSafe
zig build measure -Doptimize=ReleaseSafe -- --help
```

**Choose the mode first.** Detailed is the default for finding where time goes. Per-call clocks are expensive on short operations, particularly text measurement. Use the low-overhead mode to judge a change. It retains the outer workload timer, allocation accounting, process statistics and any Wayland feedback or GPU fence timing. Internal phase clocks and paint milestones disappear. Never subtract a fixed allowance for instrumentation. Never combine results across these two modes.

## The engine and the UI part, each by itself

```sh
zig build measure-bin -Doptimize=ReleaseSafe -Dmeasure-detail=false -p .zig-cache/measure-now
python3 tools/measure/halves.py .zig-cache/measure-now/bin/zui-measure --cases click,scroll --top 10
```

`halves.py` counts instructions with `perf` and looks up where they were spent: the UI part, the engine measuring words, the engine's drawing orders, or
painting. Give it two programs to see before and after. Build without detail, or the clocks inside are counted too. `perf` throws samples away
when they come too fast; the tool stops then instead of showing numbers that are too low. What came of it:
[the engine and the UI part](../../docs/concepts/engine.md#what-each-half-costs).

## Reading a report

- `summary.json` has schema version 1, build and machine metadata, failures and a dictionary of cases. Each case separates `first`, `steady` and `process`. Times end in `_us` and use microseconds. Divide by 1,000 for milliseconds. For example, look up `cases["partial@120"].steady.work_us.p95`. The `n` on each metric counts observations that actually exist. Missing means unavailable or inapplicable. A reported zero is an observation.
- `frames.jsonl` has one record per sample, including warm-up. Match by scene, scale, run and sample. The process totals are on the last row. `metrics.csv` is the same statistical summary in long form. Percentiles use nearest rank. All steady frames from all repetitions are pooled. Three launches give a useful smoke test and a very weak tail estimate. Increase `--runs` for startup investigation.
- `--trace` creates `trace.json` in Trace Event format. Open locally with a compatible viewer. Each process has its own time origin. The work spans and observed markers share that clock. Nested operation totals stay in the raw data since aggregates cannot reconstruct an event timeline.
- `--compare FILE` writes `comparison.json`. The comparison checks build mode, detail, CPU model, affinity, Zig, refresh budget and sample counts. Keep compositor, monitor mode, power, load and temperature comparable as well. A 10 percent gate above is illustrative. Choose a limit from repeated runs on unchanged code. The gate tests steady p95 **work** for requested cases. Other timings, memory and missing metrics remain available to inspect. Require presentation separately. A requested case that fails returns a nonzero status even if other scenes complete.
- The default suite is CPU only. Each case gets 3 fresh processes, each with one first sample, 20 warm-ups and 120 measured samples. Use `--runs`, `--warmup`, `--frames` and `--hz`. Scale units are 120 per 1×. Desktop uses its actual compositor scale. GPU has fixed dimensions. `--hz` sets a client work budget and the private Mutter monitor request. It never changes the user's desktop refresh rate. `over_budget` counts long work intervals. For presentation cadence use actual reported periods and gaps. A long gap alone cannot identify a dropped frame.

## What is measured

`--sizes` gives the window's size: what a scene shows grows with it, except the panel of `partial`, `click`, `motion` and `full`. `late` in a report counts the frames that took longer than one refresh at 60, 120 and 144 Hz.

In a live window `--do` says what happens. `click` clicks right after each picture was shown, which is the longest wait there is. `anytime` lets the window rest, then clicks at each part of a refresh equally often, as a person does: its gaps between pictures mean nothing. `drag` pulls the list by 1,200 pixels a second and draws at every refresh: a gap over one and a half refreshes is a picture that came late.

| Cases | Work included |
|---|---|
| `unchanged`, `partial`, `full` | A 480 × 460 panel, rebuilt with identical content, one changing label, or forced full invalidation. Unchanged checks damage. A sleeping window would skip this build. |
| `click`, `motion`, `resize` | Complete synthetic button click and follow-up builds, timed hover transitions, or alternating width between 480 and 380. Headless time advances 16 ms per sample. |
| `scroll` | A file manager's list of 4,096 rows, of which only those that show are built. One step of the wheel now and then, then a quick spin, each step over 130 ms. |
| `long` | The same list with every row built. Not in the default suite. |
| `text`, `icons`, `pictures`, `shadows` | Full repaint of labels, 60 vector paths, a gradient and scaled image, or 60 shadowed rounded boxes. These include the panel header. |
| `blur` | The standalone alpha blur kernel on a synthetic mask scaled from 240 × 240. Compositor backdrop filtering is outside this kernel. |
| `gpu` | Opens the real card, makes an offscreen sheet, encodes 120 rounded boxes and text, uploads marks, checks commands, submits, and waits for the completion fence. One final readback checks that a box differs from the background. |
| `mutter` | Actual ZUI Runner with CPU shared-memory buffers in the existing private compositor sandbox. Requires Mutter, bubblewrap, D-Bus and the dependencies of [sandbox.sh](../../examples/sandbox.sh). |
| `kwin`, `ryo-cage` | The same in a private KWin, and in RyOS's own [ryo-cage](https://github.com/fakelozic/ryokenstein) (`RYO_CAGE` says where it is; without it, a `ryokenstein` folder beside this one). The three time things differently: compare a scene only with itself. KWin's private screen is always 60 Hz, and Mutter draws with the processor. These two draw with the graphics card, out of sight. |
| `desktop` | Same instrumented runner on the active Wayland session. Synthetic input goes directly to this test window's UI. Only request this when a window appearing is acceptable. |

The GPU case measures client elapsed time through completion, including driver and scheduling costs. GPU work can overlap submission. There are no shader timestamp queries or shared-painter IPC measurements in this case. Run `zig build test-card -Doptimize=ReleaseSafe` for the separate painter tests. The CPU tests use the headless harness and its single buffer. Live runs use the real runner and surface buffer rotation. A worker, application-specific data load or another app's custom event loop needs its own scenario.

### First pixel and presentation

1. The launcher starts its monotonic clock immediately before starting the process. Private Mutter starts before this timer. `launch_to_main_us` includes launch, loader and Zig startup. This is a fresh process with the existing OS page cache. First-sample setup also includes probe allocation. Keep frame counts fixed.
2. `launch_to_first_row_us` is the completion of the first cleared CPU scanline, an upper bound for the first pixel write. The instrumentation preserves the vectorized row fill. `first_paint_us` is the first completed clear or draw operation. Neither implies that content is visible. `pixels_ready_us` marks the end of the final CPU replay that produced paint in the sample. A fully covered region may skip a clear. The first-row metric is then absent or later.
3. `committed_us` is the return from the runner's present call. Socket flush is timed separately. `callback_us` is when the client receives permission to draw again. A callback is insufficient evidence of presentation.
4. The live runner requests [Wayland presentation feedback](presentation-time.xml) before each commit. It matches feedback by protocol object, keeps up to 32 pending reports and paces drawing by frame callbacks. It waits at most 250 ms for trailing feedback. A frame callback timeout fails the case. The trace retains discarded, skipped and timed-out feedback. Only timestamps on the same monotonic clock are comparable. `feedback_us` is receipt time, while `presented_us` comes from the compositor. Keep flags and clock ID with the measurement.
5. `launch_to_first_presented_us` uses the first timed presentation and records `first_presented_index` starting at zero. An earlier discarded commit stays recorded. `--require-presentation` requires a first timed presentation per launch and timing for every steady sample. The live workload clicks on each callback after the initial commit. It may supersede the opening frame. Use `--startup-only` to test a single commit with no clicks. Its work columns summarize the first sample only. Warm-up and steady sample counts become zero. A surface may receive additional configure requests. The `configures`, `bare_commits` and `last_bare_commit_us` fields record when ZUI replies without attaching another buffer. A discard describes the feedback request for that commit. Missing feedback does not establish when, or whether, the buffer reached the screen. Only a suitable physical sensor can measure actual panel light emission.
6. Each steady live input starts just before injecting pointer motion, press and release. `input_to_pixels_us`, `input_to_commit_us` and `input_to_present_us` follow that same interaction where available. This omits device polling and seat dispatch. Presentation may occur several refresh cycles later even when throughput is smooth. Headless click timing ends on return from the final build and replay.

### Phase, memory and correctness checks

- `offset_us` is relative to entry into the probe's main function. Stamps inside a sample are relative to its offset. The first live and panel sample starts at main entry. `work_us` measures the outer sample, including setup for the first headless panel. Live work runs from before synthetic input through runner update. It excludes dispatch, flush and wait. GPU work covers encoding through fence completion. First GPU setup is separate.
- Phase totals are **inclusive**. Do not add them. A click can trigger two views. Inspect `builds` and the matching `*_calls`. Flex solving and text measurement can be inside view. Damage is inside end. Clear, box, gradient, path, image, dither and text commands are inside replay. Text paint and glyph generation nest further. A single command may paint more than once due to clipping or multiple dirty rectangles. `glyph_requests` counts cache get requests and `glyph_make_calls` counts creation attempts.
- Commands, elements, bytes, points and widget storage describe the last built list or state array. Damage and redraw area count work in device pixels, including repeated areas across builds. Surface redraw can exceed current damage due to buffer age.
- Headless allocator metrics count successful allocations, resizes or remaps, growth, releases and outstanding requested bytes. Teardown requires balance. The last frame is checked against a full redraw outside the work timer. `peak_rss_kib`, `rss_kib` and `private_anon_kib` come from Linux VmHWM, VmRSS and RssAnon when available. They include the recorder. Process CPU, faults and context switches cover startup through the end of the run before serializing output. They include warm-up and correctness checks. They exclude the separate compositor and GPU memory. A balanced allocator does not prove the absence of leaks elsewhere.
- `test-measure` exercises all CPU scenes, fractional scale, input counts, missing measurements, timing order, grouping, the regression threshold and timeline parsing. The real display and card are explicit tests. To extend coverage, add a scene to [main.zig](main.zig) and [report.py](report.py), describe what changes and add a correctness check. The sink in [meter.zig](meter.zig) records only the active thread. [The hooks](../../src/metrics.zig) compile out for ordinary roots. Avoid per-pixel clock reads and keep I/O out of timed loops.
