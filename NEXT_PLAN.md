# zui: the next plan

The forward plan from zui main `c4a9aae` (0.2.0-dev) and the 2026-12-13 cleanup. The design and
phases are in [PLAN.md](PLAN.md). What the cleanup removed, and how to bring each part back, is in
the ledger [docs/cleanup-2026-12-13.md](docs/cleanup-2026-12-13.md).

**Goal.** Beautiful UI whose look the app fully controls, lean enough to stay smooth at 144 Hz
with the least CPU, memory, battery and idle cost, and written and checked reliably by people and
coding agents.

**Platforms.** Linux 6.0 and later: KDE Plasma on Wayland (KWin) first. Android comes second, in
[zui-roid](https://github.com/fakelozic/zui-roid). No code for older kernels, X11, Windows or iOS.

**Never.** No unconditional GPU, no hand-written assembly, no new framework or platform, no app
pointer kept by zui past the call that lent it, and no architecture without an app that needs it.

**First action.** Run `scripts/check.sh` and confirm it passes at the floor in `scripts/min-tests`.
Then do M1 step 1.

---

## 1. Where zui is now

| Layer | Path | What exists | Limits that matter next |
|---|---|---|---|
| os | `src/os/` | Raw syscalls, `spawn`, `signals`, `load` | `os.sys.fstat` is raw `statx` |
| wl | `src/wl/` | Own wire client from `protocols/*.xml` | `wl/sys.zig` stays separate (§6) |
| surface | `src/surface/` | `Display`, `Toplevel`, `LayerSurface`, lock, `shm`, `Loop` | Frame callbacks only; no `wp_presentation`, no `xdg_popup`. `pace_resize`, `reclaim_hidden_ns` opt-in, unmeasured on a compositing KWin |
| input | `src/input/` | `Seat`, pointer frames with `Scroll`, xkb by `dlopen`, Compose, repeat | Clipboard, and dragging in and out: text and files. Touch is a capability bit only |
| draw, text | `src/draw/`, `src/text/` | CPU `Canvas`, damage, `replay`, goldens; TrueType, variable fonts, graphemes | Emoji from a `COLR` font. No shaping, fallback or RTL ([text.md](docs/concepts/text.md)) |
| motion | `src/motion/` | Time-pure `Track`, springs, timelines, `Grip` | — |
| ui | `src/ui/` | `Ui`; `button`, `toggle`, `segmented`, `flex`, `custom`, `handle`, `textTarget`; queries `find`, `focused`, `held`; `testing.Harness` | `Event` has no scroll or touch id. No scroll region. Segmented has no Up/Down |
| ui, private | `src/ui/slider.zig`, `slider_test.zig` | Reviewed model: `Model`, `Rail`, `Gesture` (16 bytes), `key` | Reached only from the `ui` test block |
| run | `src/run/root.zig` | `run`, `Runner(State)`, `translate`, `stamp` | `translate` drops scroll. One clock read per update. `stamp`'s time base checked on Mutter 51.2 only |

### Measured so far

None of these was measured on the tree after the cleanup, so rerun before comparing. None is from
a physical display, a compositing KWin or an Android app process.

| What | Result | Source and method | Caveat |
|---|---|---|---|
| Test floor | 876, before the cleanup | `scripts/min-tests` | The file holds the current floor; the ledger gives the count after the cleanup |
| CPU canvas, 20 shadowed cards | 1920×1080: 1.085 ms median, 0/480 over 6.944 ms. 3840×2160: 5.475 ms, 21/480 | [drawing.md](docs/concepts/drawing.md#frame-times), 2026-12-13, i5-12400F, Zig 0.17.1, `bench-canvas`; 4 runs of 12 warm-up and 120 timed frames, median of run medians | Draws into memory only: no layout, compositor or display |
| Runner, virtual Mutter 51.2 at 144 Hz | 2026-12-12: 143.77 callbacks/s; update p50 1.52, p95 3.28, p99 4.39 ms; 1/1,000 over 6.94 ms. 2026-12-13: 143.93/s; median 1.66, p99 4.16 ms; 0/1,000 over | [motion.md](docs/concepts/motion.md#results) lines 499 and 510, `bench-motion-live`, 1,000 intervals | Callbacks, not presents. Two separate runs; the docs don't name their commits |
| KWin interactive resize | 1,994 sizes from 2,000 pointer moves at 1,000/s | [compositors.md](docs/compositors.md), 2026-12-13, virtual KWin 6.8.4 | No render device, so no callbacks |
| Android | A142: kernel 6.18, API 37 (read-only device query, 2026-12-13). `scripts/android-tests.sh` links against API 31 Bionic | — | API 31 is a build target, not the phone's OS. No display, refresh or frame-rate figure |

---

## 2. Budgets, evidence and measuring

The budgets are proposals, not observations. One changes only with a new dated measurement,
never to make a gate pass.

| Budget (proposal) | Linux reference PC | Android first device |
|---|---|---|
| App time: wake or input to commit | p95 ≤ 2.0 ms, p99 ≤ 3.5 ms. At 144 Hz a period is 6.944 ms; the rest is headroom, not a guaranteed compositor or scanout budget | Measure first, then the same fraction of the device's period |
| Missed presents while animating | ≤ 1 per 1,000 (interval > 1.5 periods, or discarded), from presentation feedback | Same, from the platform's frame timing |
| Input to present | p95 ≤ 2 periods, physical only | Same |
| Steady allocations | 0 in frames 10–20 of the workload under test | Same |
| Idle | 20 s with nothing moving: 0 wakeups, 0 CPU ticks | 0 frame requests while paused |
| Memory | `hello` ≤ 3 MB RSS (PLAN §2). A window ≤ 2 × w × h × 4 bytes of buffers + 2 MB | Buffers and staging at the first device size, then capped |
| GPU | None opened by zui's own path | Same |

**Evidence kinds.** Label every number with one, and report active (animating or input) and idle
separately.

- **Headless:** harness or bench, synthetic clock, CPU only.
- **Virtual:** a private Mutter or KWin from `examples/sandbox.sh`.
- **Callback:** a real KDE session or phone, timed by frame callbacks: the compositor will take a
  frame, not that one was shown.
- **Presented:** presentation feedback: when the compositor says the frame reached the display.
- **Light:** a camera or photodiode on the panel. Not planned.

A 144 Hz claim needs Presented evidence on a 144 Hz panel.

**Measuring protocol.** Every performance number follows it, and its report lists each item.

1. Commit (and whether the tree is dirty), Zig version, ReleaseSafe, CPU, kernel, compositor and
   version, refresh, scale, window size, evidence kind.
2. A quiet machine with no builds running; one core (`taskset -c N`) where the benchmark allows.
3. At least 100 warm-up frames, then at least 1,000 samples, three runs. Alternate the two builds
   when comparing.
4. p50, p95 and p99 per run and the median across runs; samples over one period.
5. Memory: `VmRSS` and `VmHWM` from `/proc/<pid>/status` after warm-up and at the end.
6. Power, over 20 s idle and 20 s active: CPU time and voluntary context switches from
   `/proc/<pid>/stat` and `status`, and package energy with `perf stat -e power/energy-pkg/` where
   the CPU exposes it. On Android, the device's own counters, named in the report.
7. A difference counts only when it exceeds both 5% and the spread between runs. Otherwise it is
   "no change".

**When a gate fails.** It blocks only the milestone and workload it measures. Report the command,
the numbers, the evidence kind and the last passing commit. Profile before optimising; don't widen
scope. A gate that needs hardware that isn't there (a 144 Hz panel, a phone) is recorded as "not
measured": it blocks the claim, not unrelated work.

---

## 3. M1: the public slider (first slice)

The workflow is Settings "Corner size", and Lull's and Tape's volume (PLAN §6.1). One owner.

**Steps.**

1. Move the reviewed model to `src/ui/slider_model.zig` unchanged (it imports only `std`);
   `slider_test.zig` follows. Proof: the same test names pass before and after, and the diff is a
   rename plus import paths.
2. The widget in `src/ui/slider.zig`, as `toggle.zig` is built:
   `Ui.slider(words, value: *f32, options: SliderOptions) bool`, `Role.slider`, and a
   `SliderOptions` alias in `src/ui/root.zig`. Proposed options: `min`, `max`, `step`, `enabled`,
   `key`, and whether the value is shown. `Node` gains the value and its fraction.
3. `Harness.slider(label) Error!Node`, like `Harness.toggle`, and a drag to a fraction that presses
   where a user would: on the rail of the frame on screen.
4. Example, eval, docs and goldens (below).

**Ownership and state.**

- The `*f32` is read and written only inside the `slider` call that lends it.
- Drag state lives with the capture, not in every `WidgetState`: one slot in `Ui`, as `drags` is,
  holding the `Gesture` and the pointer events queued for the captured slider. Release, cancel or
  disappearance clears it. If a rail must be kept between frames, report `WidgetState`'s size and
  the state table's bytes before and after.
- Geometry. A press is hit-tested when it arrives, against the frame on screen
  (`WidgetState.hit`: its rect and clip, visible part only). Moves and the release are mapped later,
  in the `slider` call, by the rail of the build in progress, so a resize mid-drag uses the
  current rail.
- Cancel while the slider is still built: Escape while captured (consumed), `pointer_cancel`, the
  window losing focus, or disabled mid-drag. The next `slider` call applies it through its fresh
  `*f32` with `Gesture.cancel`, which restores the value from before the press unless the app has
  changed it since.
- Disappearance. A successful build without the slider drops its capture and gesture. Nothing is
  written later. An app that wants to undo the drag saves the original value before the slider
  processes the press and restores it when removing the slider. Document that pattern without
  adding an API.
- A failed build. Input the slider took in a build that then fails is already applied and isn't
  applied again. Input not yet taken stays queued, in order, for the next build. A failed build
  ends no capture, as `endFrame` behaves today.

**Behaviour**, each tested through `ui.testing.Harness`:

| Rule | Test |
|---|---|
| Hit | A press on the rail on screen, through nested clips, on the visible part only. Capture holds outside until release or cancel |
| Keys | One Tab stop, kept by id across resize and reorder. Left/Down decrease, Right/Up increase, Home/End. A repeat acts like a press. Keys at an end are still consumed |
| Cancel, failed build | Each case under Ownership, including disappearance writing nothing |
| Order | Press, moves and release between two frames apply once, in order |
| Resize | A press held through a resize maps moves by the current rail and the release by its final position |
| Look | Both themes at scale 1, 1.25, 1.5 and 2, and reduced motion. Restyled only through `Theme`, `feel` and `button.shade` |

**Example and eval.** Add the slider to `examples/controls/main.zig` beside the toggle, the
segmented control and a `custom` element, resizable from 260 to 1600 px. Add
`evals/controls/slider/` with the same files as `evals/motion/fling/`, run by new `eval-controls`
and `eval-controls-slider -Danswer=FILE` steps built like the motion ones.

**Gates.**

- `scripts/check.sh` passes with `scripts/min-tests` raised to the new count.
- `zig build api`, then `zig build api-check`, clean. Every new golden looked at; existing goldens
  unchanged.
- No allocations in drag frames 10–20.
- A focused slider on virtual Mutter: 0 wakeups in 20 idle seconds.
- Damage from a value change stays inside the slider and matches a full redraw
  (`expectFullRedraw`).
- Keyboard-only use. The scripted compositor in `src/surface/testing.zig` has no seat keyboard, so
  keys go through `input.testing.Harness` with a real keymap, then `run.translate`, then
  `ui.testing.Harness`.

**Stop** if the slider needs a change to `ui.Event`, or to the runner beyond key mapping, and report.

---

## 4. After M1

One owner per milestone. M3 steps 1–3 touch only `src/surface/` and the runner, so they may run
beside M2. M3 and M4 both change `src/run/root.zig`, so they don't run together.

### M2 · Settings page and accessible styling

- **Workflow.** `examples/settings`: a resizable page of sections and rows (title, note, a control
  on the right) using all four controls.
- **Build.** A row helper that is composition only, with no new layout engine. Theme roles so an app
  restyles every control without forking it. A short recipe for a fully custom look through
  `custom` and `feel`.
  A window without a title bar: G2 corners cut by the app, blur cut to them, resize from the
  edges and a zoom for the whole window. **Done 2026-12-22 but for the zoom:** `surface.Chrome`
  replaces `chrome.zig`, copied in Buzz, Glance and Tally until then.
  The desktop's own fonts in `text.system`: KDE's `font=` and `fixed=` from `kdeglobals`, found
  with `fc-match` and mapped, else fontconfig's `sans-serif` and `monospace`. **Done 2026-12-22:**
  `text.desktop`, which replaces `desktop_fonts.zig`, copied in Buzz, Glance and Tally until then.
- **Accessible design.** A visible focus ring on every control. Extend the existing contrast tests
  (labels 4.5:1, focus ring 3:1) to every control part at 3:1 in both default themes, and fix what
  fails; the dark accent against the background is the suspect. Reduced motion everywhere. Queries
  give role, label, state and value for every control, and Tab order follows reading order. AT-SPI
  export waits, but the data it needs is complete and tested.
- **Gates.** Keyboard traversal of the whole page through the M1 keyboard chain. Goldens at 260,
  420, 640 and 1600 px, both themes, scale 1 and 2. Headless app time within the §2 p95, reported
  in µs. No steady allocations; 0 idle wakeups. `hello` and the settings page RSS measured by the
  §2 protocol against the §2 memory budget.

### M3 · KDE presentation timing, measured first

1. **Opt-in feedback.** Add `protocols/presentation-time.xml` behind an option that is off by
   default. Per commit, record the presented time, refresh (0 means unknown or variable), flags and
   discards in a small per-surface ring. Use it only when the announced clock is
   `CLOCK_MONOTONIC`; with another clock, no global or no feedback, keep today's path. Nothing
   drawn changes.
2. **Measure** on a real KDE Plasma session, panel and refresh stated, active and idle apart, by
   the §2 protocol: callback-to-presented time, presented intervals, discarded and missing
   feedback, behaviour under variable refresh, runner p50/p95/p99, input to present for a real
   drag, and `pace_resize` on and off while resizing. At 1× and at the session's fractional scale.
3. **Estimate the gain before building prediction.** Motion is time-pure, so for a reference
   spring compare its sample at the callback time with its sample at the presented time recorded
   in step 2. That difference, in pixels, is the most prediction could fix.
4. **Prediction only if the gain is visible** (proposal: at least 0.5 px at p50), behind an option
   that is off by default, so rollback is switching it off. It adds a separate target time for
   sampling motion. `now`, event stamps, timers and deadlines stay on the monotonic read; input
   keeps its order; the target time never goes backwards. The event clock as a whole never moves
   ahead.
5. **`stamp` on KWin.** If KWin's event times aren't on the monotonic clock, fall back to arrival
   time, with a test on the fakes.
6. **Decide** the `pace_resize` default from step 2. `reclaim_hidden_ns` stays opt-in unless a
   hidden 2880×1800 window with text shows the saving with no wrong frame.

**Gates.** Surface tests cover the fallbacks: no global, another clock, discarded feedback,
refresh 0. No 144 Hz claim without Presented evidence on a 144 Hz panel. Prediction ships only
with its measured gain and its off switch.

### Kernel 6.0 floor test

Boot a 6.0.y kernel under QEMU (x86_64, and aarch64 for Android's ABI), run the test binaries from
`zig build device-tests`, and fix or document every syscall that fails. Repeat before each
release. One owner; it touches no milestone's files.

### M4 · Scrolling and visible lists

- **Workflow.** Tape's list (220 synthetic titles, then 10,000) and a settings page longer than
  the window.
- **Build.** `ui.Event.scroll` from `input.pointer.Scroll` (value120, smooth, stop), mapped in
  `run.translate`. A clipped scroll region with an offset that brings the focused control into
  view; its thumb drags under M1's capture rules. A visible-range list with fixed row height that
  calls the view only for visible rows. Rows hold text and controls; images wait (§6).
- **Gates.** 100 and 10,000 rows in one viewport build the same number of rows, in ≤ 1.2× the time,
  with allocated bytes independent of the row count. Fractional wheel steps add up exactly. Nested
  areas stop at their edges. A press held through a resize stays. Partial redraws match full ones
  while scrolling. Headless p99 within the §2 app budget at 1080p; Presented on KDE once M3 lands.

### M5 · Text editing

- **Workflow.** A search field and a password field.
- **Build.** A single-line field on `textTarget`, `typed` and `inputText`, with Compose. Caret and
  selection by grapheme, drag to select, bounded undo, password masking, focus returned where it
  was. The clipboard is there since 2026-12-22 (`input.Clipboard`); the field wires it up. Found
  while porting Buzz: nothing says when the clipboard's contents change (Buzz compares
  `Clipboard.selection` round each message), and `surface.testing.Compositor` has no seat or
  clipboard, so a test of a window and a paste together needs a second compositor.
- **Gates.** Replayed typing, selection and paste through the harness, with the 4096-byte cap
  tested. No allocations per keystroke. No caret wakeups while unfocused; focused wakeups counted.
  Copy and paste on the scripted compositor.

### M6 · Android: touch, lifecycle and frame pacing in a real app

Since 2026-12-24 the Android adapter is a repo of its own, [zui-roid](https://github.com/fakelozic/zui-roid). What is
portable below (step 1, and the syscalls) stays here; the rest is work for zui-roid.

- **Workflow.** One Tempo screen in zroid-tools uses `zui.ui`. Still and Tempo share one zui pin
  (`zroid-tools/build.zig.zon`, now `33e0f25`), and both declare minSdk 31, targetSdk 37
  (`apps/{still,tempo}/android/AndroidManifest.xml`). Moving the pin to a commit with M1 and M4
  means building and testing both apps.
- **Build, smallest first.**
  1. Portable, headless-testable work in `ui`: touch events with a pointer id (the first finger
     acts as the pointer, a system gesture becomes `pointer_cancel`), and density as a ratio.
  2. A thin Android runner matching `Runner(State)`: a frame request only while invalid or
     animating, none while paused, a surface generation that rejects stale frames, IME commits into
     `Ui.inputText`.
  3. Painting: Tempo's own painter if it can replay a `draw.List`, otherwise `draw.replay` into its
     surface. Find out before writing code.
- **Syscalls.** The app's seccomp filter comes from the device's Android release, not from minSdk
  or targetSdk ([research](docs/research-2026-12-09-android.md)). That research checked API 29 and
  API 36–37 only; don't guess the levels between. Follow its advice instead: on Android, file
  metadata goes through Bionic `fstat`/`fstatat`, and `statx`, `pidfd_open`, `close_range` and
  `clone3` stay off the Android path. minSdk 31 then needs no change. `text/system.zig` reaches
  `os.sys.fstat` (raw `statx`) today; route it. `scripts/android-tests.sh` runs as the adb shell
  user, not under the app's filter, so it doesn't gate this.
- **Gates**, from an app process on a physical device, with the device, Android version, kernel
  and refresh stated: touch to present p50, p95 and p99; frame intervals and missed frames; pause,
  resume, rotation and surface loss with no leaked buffers or callbacks; 0 frames while paused; no
  steady allocations; RSS and graphics memory at the device size. The A142 is evidence for itself
  only, not for kernel 6.0 or any other device.

### After M6

Take each from an app that is blocked, in this order. Each follows M1's pattern: harness tests,
goldens in both themes, an eval, docs, and the §2 gates.

1. **Images and icons.** Image sizing that keeps the aspect ratio and clips. Built-in path icons.
   Icon and round button variants on the existing button behaviour, each with an accessible label.
   No desktop icon theme needed. M4's list rows gain thumbnails (Tape).
2. **Navigation and collections.** Sidebar navigation and tabs (one Tab stop, arrows move), a card
   grid with selection, a progress bar, a badge and a key chip. `examples/gallery` shows every
   widget in both themes, with goldens.
3. **Popups.** Menus, dropdowns, tooltips and dialogs through `xdg_popup`, and toasts. Focus returns
   where it was. Tested on the scripted compositor.
4. **Desktop**, each only when an app needs it: the KDE theme, icon themes and `.desktop` files, a
   notifications client, MPRIS and dbusmenu. The portal's colour scheme is already in
   `src/dbus/portal.zig`.
5. **A zui release for Lull and Tape.**
6. **Toward 1.0.** An API review across every app that uses zui, a written stability promise,
   tagged releases, migration notes for each breaking change, a full pass over the docs, and each
   supported platform checked from a clean public package.

---

## 5. Workflow for contributors and coding agents

1. **Read before writing.** Names and signatures: `grep '"zui.ui.Ui\.' docs/api/ui.json` (also
   `motion.json`, `run.json`). Rules: `docs/concepts/<layer>.md`. Working code: `examples/` and
   `evals/motion/*/solution.zig`. Zig 0.17.1 is pinned in `build.zig.zon`; the repo's code beats
   memory.
2. **Write the view against `ui.testing.Harness`.** Drive it with `frame`, `settle`, `advance`,
   `click`, `tap`, `press`, `move`, `release`, `key`, `repeat`, `clickToggle`, `clickChoice` and
   `typeText`. Check state by query, not only pixels: `button`, `toggle`, `segmented`, `choice` and
   `picked` on the harness, and `h.ui.find`, `h.ui.focused` and `h.ui.held` on its `Ui`. Pictures:
   `expectGolden`, `expectFullRedraw`.
3. **Focused runs.**
   ```sh
   zig build test-ui --summary all
   zig build test-ui -Dtest-filter=slider
   zig build test-run
   zig build test-examples
   ```
4. **Goldens.** A failure writes the actual picture to `.zig-cache/golden-actual/`. Look at it,
   then `zig build test-ui -Dupdate-goldens=true`, and look at every rewritten picture.
5. **Motion.**
   ```sh
   zig build motion-replay -- --script reversal --at 73 --png a.png --trace a.json
   zig build eval-motion
   zig build eval-motion-fling -Danswer=path/to/answer.zig
   ```
6. **Generated files.** `zig build api` and `zig build docsnip`, then
   `zig build api-check docsnip-check doccheck`.
7. **Before handing back.** Run `scripts/check.sh` (fmt, every test against `scripts/min-tests`,
   ReleaseSafe, ThreadSanitizer, the generated checks, a replay run twice, a fresh consumer).
   Return the changed files, the test count, the commands run and what is still unverified.
8. **Measure** by the §2 protocol.
   ```sh
   # Headless
   zig build bench-canvas -Doptimize=ReleaseSafe
   zig build bench-motion -Doptimize=ReleaseSafe
   zig build bench-typography -Doptimize=ReleaseSafe
   # Virtual: needs Mutter, KWin, bubblewrap and D-Bus
   zig build bench-counter -Doptimize=ReleaseSafe
   zig build bench-motion-live -Doptimize=ReleaseSafe
   # Phone over adb (all layers, or name some)
   scripts/android-tests.sh
   scripts/android-tests.sh draw text
   ```

Each new public widget adds one deterministic eval like the motion ones: a working answer, a
starting point, and a broken answer that fails with its reason.

---

## 6. Boundaries

- **Downstream.** Lull and Tape pin zui 0.1.0 (`012bb93`); Still and Tempo share `33e0f25` in
  zroid-tools. Buzz (files), Glance (pictures) and Tally (calculator) are in RyOS's repo under
  `apps/`, pinned to `037b6e0`. A pin moves only after a milestone that app needs has passed its gates,
  in that app's repo, with its own tests.
- **Publishing.** Commit, push, tag and install only when the user asks. zui goes first; an app is
  pushed only after its pin is verified. App tests run offline with generated fixtures.
- **API.** Public changes go through `api-check`. Changes to error sets or errno reporting wait for
  a deliberate breaking release. That is why merging `wl/sys.zig` into `os.sys` was rejected: it
  added `AlreadyExists` to `wl.Error` and `input.Error`.

**Deferred on purpose**, each with what brings it back:

| Item | Brought back when |
|---|---|
| GPU tier | Started 2026-12-24 as a module nothing uses yet: [the GPU plan](docs/gpu-plan.md). `zui.run` stays on the processor unless asked |
| HarfBuzz, font fallback, RTL | A physical measurement, after profiling, shows the CPU path missing §2, or an app ships text that needs them. Opt-in either way |
| AT-SPI export | M2's semantic data is complete; then a separate spike |
| Popups, menus, dropdowns, dialogs, tooltips, toasts | An app workflow is blocked on one |
| Images and icons | Tape rows are the next downstream move |
| Kinetic scrolling | M4's wheel and touchpad gates pass and an app asks for it |
| `MFD_NOEXEC_SEAL`, with a fallback on EINVAL for 6.0–6.2 | A target system sets `vm.memfd_noexec=2` |
| D-Bus additions, process split (PLAN phases 5–6) | A migrating app needs them |

---

## 7. Unknowns

- The KDE panel's refresh rate, whether the session offers `wp_presentation`, and its clock. Check
  before M3 step 2.
- KWin's input event time base, and how many resize sizes a compositing KWin sends per callback.
- Whether zui passes on a 6.0.y kernel (the floor test).
- The A142's refresh rate and graphics memory accounting.
- Whether Tempo's painter can replay a `draw.List` (decides M6 step 3).
- `hello`'s RSS on the cleaned tree against the 3 MB goal. Measure before M2 adds an example.
- How long a hidden window takes to show its first new frame when it comes back (restore,
  Alt+Tab, another workspace), and whether memory pushed out while idle slows it. Ideas and how to
  measure: [surfaces, coming back to a hidden window](docs/concepts/surfaces.md#coming-back-to-a-hidden-window-and-what-to-look-into).
