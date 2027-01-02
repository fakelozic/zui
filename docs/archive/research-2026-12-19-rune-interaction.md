# Rune interaction lessons for zui

19 December 2026 · [Rune at 2fc234b2](https://github.com/anomalyco/rune/tree/2fc234b29179c090b566f073af57c3a159b096d2)
and zui at `83ad206`. This updates the [earlier renderer study](research-2026-12-10-rune-lessons.md)
for the [current milestones](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md). The recommendations below are proposals.
The two probes ran in a temporary checkout with Zig 0.17.1. Neither changed the library.

## Keep a file in place when the directory changes (M4)

Rune's [scroll anchor](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-el/src/el/virtual_list/anchor.rs#L16-L46)
stores a row key and the viewport's offset within that row. Its
[row selection](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-el/src/el/virtual_list/anchoring.rs#L53-L66)
can skip headers and other ineligible rows.

For Buzz, remember the first visible file's stable key and how far its top sits above the
viewport. After a refresh, resolve its new index and restore that displacement. If it vanished,
try the next surviving visible file, then clamp to the new range. Let an explicit jump or a
folder change override restoration. A key supplied by the app can survive a rename or reorder.

**Precision probe.** Start at row 9,000 with 36 logical pixels per row. Add 256 separate
increments of 3/256 px. A single absolute `f32` accumulator stayed at 324,000 px. An `f64`
accumulator reached 324,003 px. At this magnitude adjacent `f32` values are 1/32 px apart.
Each increment rounds away before the next arrives. This is a synthetic arithmetic case.
zui has [input deltas](../../src/input/pointer.zig) but has yet to implement the M4 viewport.
Keep the accumulated position in `f64`, subtract the viewport origin at that precision, then
convert the small on-screen positions to `f32`.

**Test.** Prepend 50 rows while the first file is partially visible. Check its screen position,
focus and selection, then delete it and check the fallback. Run with 100 and 10,000 entries.
Count key lookups and row builds separately. A full scan for unchanged keys can erase the
benefit of building only visible rows. Rune's [streaming benchmark](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/perf/streaming-commit.md)
exercises a changing row alongside stable content. Try the same with Tape's playback progress.

## Clear a cancelled touch promptly (M6)

Rune [resets press effects when a pan takes over](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-runtime/src/runtime/input/hover/interaction.rs#L50-L68).
Today [Ui.take](../../src/ui/ui.zig) clears the active press on cancellation and
[Feel.update](../../src/ui/feel.zig) plays the usual release fade.

**Headless probe.** Use the counter view in [the UI tests](../../src/ui/tests.zig), default dark
theme and motion enabled. Settle, press the centre of Add one, build a frame, advance 32 ms,
send `pointer_cancel`, then call [Harness.settle](../../src/ui/testing.zig) with its 16 ms animation
steps. The baseline took 11 builds including the first one after cancellation. In a second run,
immediately setting both the button's press and hover tracks to zero after the event took one
build. Both runs produced zero activations and matched a full redraw on every frame.

This simulates a cancelled pointer on one button. It measures neither Android touch latency nor
displayed frames. When M6 gains gesture handling, distinguish a scroll takeover from a normal
release. Clear the cancelled touch's effects, preserve genuine mouse hover, and test cancellation
during a drag with a second finger present.

## Audit motion and frame delivery separately (M2–M3)

Rune's [motion audit](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/scripts/motion-audit/analyze.py#L1-L35)
checks traces for jumps, delayed responses, work outside the viewport and motion that never
settles. [zui's replay](../../src/ui/replay.zig) already records event targets, frame reasons,
watched tracks, deadlines and damage. Start with three scripted expectations.

- A slider follows the pointer on the first build after each move.
- A reduced-motion transition reaches its target immediately and stops scheduling itself.
- A settled view stops requesting frames. Flag repeated zero-damage animation frames for
  inspection. One unchanged frame can be legitimate after pixel snapping.

Add per-frame bounds and effective clips for watched widgets before testing invisible work.
Keep elapsed performance measurements outside the deterministic trace.

Rune's [delivery analysis](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-present/src/timing/stall.rs#L95-L149)
distinguishes animation samples, draw attempts and presentation feedback. For M3, associate
input, build, commit and presentation with a sequence number. Record discarded commits and
missing feedback separately. A frame committed before a stall can appear during it. Count it
separately when asking whether the app responded to input during the stall.

## Reuse a hit within an event (measure first)

Rune [limits hover and press work to relevant nodes](https://github.com/anomalyco/rune/commit/a3ee6e60f9da099e7ece4c3818b48068deb6b7d6).
In [zui's input path](../../src/ui/ui.zig), a left press first updates hover and then performs
another hit test at the same point. A normal release can also search twice. Try passing the
first result through that event. Benchmark a dense list and a small settings page before adding
an index. Keep clips, topmost order, disabled controls and capture in the tests. Recompute
hover after layout moves even when the pointer stays still.

## Keep password behavior separate from visibility (M5)

Rune's [editing model](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-edit/src/secure.rs#L435-L462)
distinguishes a password field from whether it is currently revealed. Its
[mask mapping](https://github.com/anomalyco/rune/blob/2fc234b29179c090b566f073af57c3a159b096d2/crates/rune-edit/src/secure.rs#L519-L571)
uses one bullet per Unicode scalar for a hidden single line.

For zui, use one stop per grapheme, as in the [Runara proposal](research-2026-12-19-runara-lessons.md).
Map bullets back to source byte boundaries. Test a decomposed accent and a joined emoji.
Revealing the field should leave its clipboard, undo, trace and accessibility policies intact.
Use a synthetic password in a test and check that replay output never contains it.
