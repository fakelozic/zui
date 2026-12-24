# Working at scale: zui on Linux, Android, Windows and iOS

How zui stays workable as it grows from one platform to four, for the people and the agents who
change it. [PLAN.md](../PLAN.md) says what zui is and in which phases it gets built. The
[cross-platform research](research-2026-12-10-cross-platform.md) has the target folder layout
(§3), the event-loop problem (§4), the order of platforms (§8) and the risks (§9). This page is
about how the work is done so that the code, the tests and the docs stay manageable. Written
2026-12-11 as a proposal.

**Status, 2026-12-13.** Much of §1 to §3 is not built: there are no `platform/` folders, no
`zig build map` or `zig build check-targets`, no platform-`if` check in `scripts/check.sh` and no
contract tests. Those passages say what would be done, not what exists. The platform order is
decided in [PLAN.md](../PLAN.md) §13 (Linux 6.x, so 6.0 or newer, then Android, and Windows once
stable), KDE Plasma is the first desktop, and the current next steps are in
[NEXT_PLAN.md](../NEXT_PLAN.md).

**Since 2026-12-24** zui is for Linux, and Android is a package of its own,
[zui-roid](https://github.com/fakelozic/zui-roid) ([decision 0006](decisions/0006-android-in-its-own-package.md)).
Where this page puts an Android backend inside zui, read zui-roid.

## Where zui was on 2026-12-11

- 80 Zig files, about 28,000 lines, 371 tests. Linux (Wayland) only.
- The build keeps the layers apart: each layer is a module and can import only the layers below it.
- `scripts/check.sh` runs formatting, every test (with a minimum count), a ReleaseSafe build and the
  doc checks.
- Tempo (in zroid-tools) is the Android experiment. Its lessons are in §10 of the research doc.
  tape and lull, Linux apps, move onto zui next.

By 2026-12-13: 133 Zig files in `src/`, about 57,000 lines with their tests, 876 tests, still
Linux (Wayland) only; the layers below the window also pass their tests on an Android phone. lull
runs on zui, and tape uses zui's OS layer, keyboard and PNG code; both moved before the
core/backend split.

At four platforms, zui could reach 100,000+ lines. Nobody (and no agent) keeps that in their head.
The rules below are there so that nobody has to.

## 1. Shape: one portable core, one backend per platform

- **Portable code** (draw, text, ui, layout, animation, the platform contract) has no OS imports.
  Each **backend** (`platform/linux`, `platform/android`, `platform/windows`, `platform/apple/ios`)
  implements the same contract: events in (pointer, touch, keys, IME, insets, lifecycle, theme),
  commands out (title, cursor, clipboard, haptics, frame rate), and `onEvent`/`onFrame` called by
  whoever owns the main thread (research §4).
- **Platform code lives only under `platform/<os>/`.** Outside those folders and the one dispatch
  file, no `builtin.os.tag` checks. A check in `scripts/check.sh` (not built yet) would fail on any
  it finds, so platform `if`s can't creep into portable code.
- **The contract changes in one commit.** A change to the contract updates every backend and the
  headless test platform together. The cross-target check (§3) catches a backend left behind.
- **Order:** do the core/backend split (research §7, items 4–6) *before* tape and lull move onto
  zui. Moving apps onto a layout that's about to change means doing the work twice.

## 2. Make the code easy to find

An agent has a limited context window, and so does a person reading code. These rules mean a change
starts from a map and opens only the files it needs.

- **A code map** (not built). `zig build map` would write `docs/map.md`: every file with the first
  line of its `//!` comment, grouped by layer, and `check.sh` would fail if the map were stale. A
  session would start by reading the map, not by opening folders.
- **Files stay under about 1,000 lines**, split by what they do; test files may run longer. On
  2026-12-11 the largest source file was `draw/canvas.zig` at 1,055 lines; by 2026-12-13 it is
  2,226 with its inline tests, and `ui/ui.zig` 1,909. Tempo shows what happens without
  this rule: its `ui.zig` grew past 2,600 lines and every change to it costs a long read.
- **Each layer's `root.zig` lists its files** with one line each, and each layer has its own test
  step (`zig build test-<layer>`), so a change runs only the tests it touches.
- **Names say the platform.** `platform/android/insets.zig`, not `insets2.zig`. A search for a
  feature finds every platform's version of it.

## 3. Testing four platforms from one PC

Most of zui can be tested on this PC; only the last step of each backend needs its own machine.

| When | Where | What |
|---|---|---|
| Every commit | this PC, seconds | formatting, unit tests, headless UI tests with CPU goldens, doc checks, and the **cross-target check** |
| Linux backend | this PC, sandboxed | real compositors (KWin, Mutter, Hyprland) under `prlimit` with a private runtime dir |
| Android backend | the phone, over adb | tests on the device, plus the frame-budget scripts from Tempo (`budget.sh`, `bench.sh`) |
| Windows backend | CI (GitHub's Windows runners), then a real machine | tests on CI; how it looks and feels on hardware |
| iOS backend | CI (GitHub's macOS runners, simulator), then a real iPhone | tests in the simulator; 120 Hz and touch on a device |

- **The cross-target check** (`zig build check-targets`, not built yet) would compile every portable layer's tests for
  `x86_64-linux`, `aarch64-linux-android`, `x86_64-windows` and `aarch64-ios`. Zig cross-compiles
  without the other systems' SDKs as long as nothing is linked. Two traps were measured on
  2026-12-11:
  - Zig only analyses code that something uses. `zig build-lib -fno-emit-bin` on a `root.zig`
    "passed" for every target because it analysed almost nothing. Compiling the *tests* does the
    real work.
  - The check has to be a build step, not a hand-typed command, so that layers get their build
    options (`draw` needs `draw_options`).

  Compiling the tests this way showed that `os` doesn't build for Windows, iOS or Android yet,
  which is expected for Linux-only code, and is what the core/backend split fixes.
- **Contract tests.** One test suite drives the platform contract (open a window, resize, touch,
  type with an IME, go to the background, come back). It runs against the headless platform on
  every commit, and against each real backend on its own machine. Every backend passes the same
  suite.
- **Goldens across backends.** The CPU renderer is the reference. Each GPU backend's frames must
  match its goldens within a small tolerance, so the look doesn't drift between platforms
  (research §9).
- **Performance is a test.** Every backend has the frame log that Tempo has: each frame's stages
  against the 6 ms budget, and its ready time from the platform's own timestamps. Size, start time
  and memory budgets stay checked as they are now (`scripts/min-tests`, the RSS tests).

## 4. One platform at a time, each led by a real app

Building four backends at once stalls all four. Each step has an app that uses it for real, and
that app's needs decide what gets built (research §8 has the milestones):

1. **Linux:** the core/backend split, then tape and lull move onto zui. They find what the widget
   layer is missing. (In the event, lull and tape moved first.)
2. **Android:** Tempo's code (frame pacing, performance hints, IME, insets, haptics) becomes zui's
   Android backend. Tempo then moves onto it.
3. **Windows:** a small app, ported once the Android backend has shown the contract holds on a
   second platform.
4. **iOS** (and macOS, which shares most of the Apple code): last, because it needs Apple hardware
   to sign and run.

Each app move follows PLAN.md §6: the app's own tests pass with the count checked, its memory figure
stays within noise, and the docs for what it needed get written.

## 5. How the work is done across sessions

- **Small commits that pass `check.sh`.** Each commit does one thing and says what was measured.
- **Knowledge has one home each:**
  - why something was chosen: `docs/decisions/`, one page per decision;
  - what was measured: the research docs, with dates;
  - Zig traps: the knowledge bank's `lessons.md`, proved with a probe;
  - what's next: PLAN.md's phase table and the session memory.
- **Parallel work goes in separate places.** Research, or a backend no other change touches, can go
  to a helper agent in its own git worktree. Two agents never edit the same files, and contract
  changes are never made in parallel.
- **Measure before and after.** Every performance change needs numbers from both builds, as in
  Tempo's work. A change that doesn't show a difference is removed.
- **Apps pin a zui version.** Breaking changes are listed in the CHANGELOG with how to update, and
  the apps are updated in the same change.

## Open questions for the owner

- **Apple hardware.** iOS needs a Mac to sign builds (or CI's macOS runners for the simulator) and an
  iPhone for real-device checks. What's available?
- **Windows hardware.** Is there a Windows machine, or is CI plus a VM the plan?
- **macOS.** It shares most of its code with iOS. Include it, or iOS only?
- **CI.** GitHub Actions is free for public repos and has Linux, Windows and macOS runners. Use it?
  (PLAN.md §11: later, after phase 3b.)

## Next steps, as proposed on 2026-12-11

1. Add `zig build map`, `zig build check-targets` and the platform-`if` check to `scripts/check.sh`.
2. Do the core/backend split (research §7, items 4–6). The cross-target check then shows the core
   building for all four targets.
3. Move tape and lull onto zui.
4. Then the Android backend, from Tempo.

By 2026-12-13 only step 3 has happened. [NEXT_PLAN.md](../NEXT_PLAN.md) has the current order.
