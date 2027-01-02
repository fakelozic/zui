# Gio lessons for zui

19 December 2026 · [Gio e415f053](https://github.com/gioui/gio/tree/e415f0533582b3945f5fe8503a6a941adf5467e4)
and zui `83ad206`. This follows up the [five-library survey](research-2026-12-19-ui-libraries.md)
with current source and headless tests. The proposals use the [current milestones](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md).

**First choice for M4.** Calculate the visible rows directly, even when the user drags a thumb
from one end of the list to the other. Let keyboard focus reach just beyond that range without
building the whole list. Keep each folder's scroll position in the app. These three choices
solve different problems and can be tested independently.

## What the list actually builds

Gio's [List.Layout](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L95-L140) asks the app for one row at a time.
It records the row's operations while measuring it. Once the list knows the positions, it
[replays those operations under offsets and a clip](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L270-L376).
The app does not have to run a second time to draw the row. The list estimates total length
from the measured rows and the gap. That estimate can change as different heights enter view.

[nextDir](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L212-L245) also requests a neighbour beyond each edge
where possible. This lets focus move into an invisible control and trigger a reveal. The first
callback can be for a higher index than the last. Near the end, the list works backwards to
fill the remaining viewport. Code that consumes a stream of rows in callback order would
produce the wrong result.

### Headless probe

I ran a temporary test in Gio's layout package with Go 1.27.5 on Linux amd64. Both lists used
an exact 320 × 360 px viewport, vertical axis, 320 × 36 px rows, no gaps and default alignment.
The row callback incremented a counter and returned the fixed size. I reset the operations
between layouts and kept the same list. The rows below follow the order of the calls.

| Operation | Visible rows | Calls with 100 items | Calls with 10,000 items |
|---|---:|---:|---:|
| Start at the top | 10 | 11 | 11 |
| Set the first index to the midpoint with ScrollTo | 10 | 12 | 12 |
| Add one pixel to the offset | 11 | 13 | 13 |
| ScrollTo the final item, allowing backfill | 10 | 11 | 11 |
| ScrollTo zero, then set Offset to half the list height before layout | 10 | 61 | 5,011 |

The last case deliberately supplies a very large **local** offset. It is a stress case for
the representation. [Gio's ScrollBy and ScrollTo](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L384-L409) already
move whole rows through the index. Feeding the same displacement entirely through the offset
forces measurement of the skipped rows. These numbers count callbacks, not time or allocations.

### The fixed-height version for zui

1. For a positive row height and nonnegative gap, compute the stride and the total extent
   without a trailing gap. Handle an empty list before subtracting one. Reject a zero stride.
2. Clamp the accumulated offset after a resize or data change. Divide by stride to find the
   first candidate directly. Skip that row if the viewport starts in its following gap.
   Stop before the first row whose top is at or beyond the viewport bottom.
3. Subtract the scroll origin in `f64` before converting the local coordinates to `f32`.
   [Rune's precision probe](research-2026-12-19-rune-interaction.md) shows why small deltas
   disappear when added to a large absolute `f32` position.
4. Build visible rows in reading order with [stable widget scopes](../../src/ui/id.zig). Keep
   side effects tied to consumed input. Do not retain an app callback or borrow a row after
   the call. An index is a position, a stable key is the item's identity.

The M4 plan calls for visible rows only. For a fixed-height list, first try resolving the
adjacent focus target from the model on a navigation event, scrolling it into view, then
building it on the next pass. Only consider a bounded extra row when discovering a focusable
descendant actually requires building it. Count extra rows separately. An invisible neighbour
must never intercept a pointer press.

**Back in Buzz.** [Gio's Position](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L41-L86) is small enough to save per
navigation entry. Keep the first visible key, its offset and the last known index. Restore
the index directly for an unchanged directory. After a refresh, resolve the key through the
app's existing data and fall back to a surviving neighbour or a clamped index. Restore the
focused file separately. A new sort order or an explicit jump can override restoration.

**Check.** Repeat the table on zui with a long thumb jump, a resize while at the bottom, a
viewport starting inside a gap, a deleted anchor and a partially visible final row. For the
same viewport, row builds and scratch capacity must stay independent of jump distance and
total count. Keep M4's time gate and compare every partial redraw with a full one.

## Route only the unused part of a scroll

Gio [derives legal travel from the visible ends](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/layout/list.go#L151-L182).
The router [splits each axis](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/pointer.go#L338-L351) and
[passes the residual to the next matching handler](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/pointer.go#L809-L845).
Its [priority test](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/pointer_test.go#L366-L449) sends 50 units to a
nested target with only 20 available. The child gets 20 and the parent gets 30.

This supports the [existing scroll decision](research-2026-12-09-widget-core.md#7-scroll-areas).
The important detail for zui is **when** to subtract the distance.

- [Pointer frames](../../src/input/pointer.zig) can contain both `steps120` and pixels for the
  same movement. Choose one per axis. Retain fractional travel and the stop flags even if
  the last frame carries no movement.
- Route from the deepest eligible viewport in the last successful frame, respecting clips.
  For eased wheel movement calculate remaining travel from the already requested target.
  For direct touchpad movement use the current position.
- Apply queued deltas in order. If a child has 20 px left and receives two 15 px events
  before a draw, it consumes 15 then 5. The parent receives 10. Reusing the initial range
  for both events loses the last 10. A horizontal component can go to a different ancestor.
- [RevealFocus](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/router.go#L650-L693) compares the focused bounds with
  the clipped viewport and routes the correction through its ancestors. Test a partially
  clipped slider, an oversized control and a stationary pointer while content moves beneath it.
  A fully visible target should cause zero scroll.

The [runner](../../src/run/root.zig) currently drops scroll in translation. Add the event to
[UI input](../../src/ui/event.zig) and [scripted replay](../../src/ui/replay.zig) together so a
real pointer frame and a headless test exercise the same clipping and remainder rules.

## Hand a touch from a button to its scroll area

Gio's [gesture recognizer](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/gesture/gesture.go#L265-L346) remembers the pointer ID,
stops a previous fling on press, accumulates fractional wheel distance and requests exclusive
control once movement crosses a density-scaled threshold. The [grab path](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/pointer.go#L258-L283)
checks that the claimant participated in the press and cancels competing handlers.

For M6, start with a pending tap. Once a vertical gesture wins, cancel the child once,
clear its touch feedback and keep the same pointer in control until release or system
cancellation. Preserve the normal fade for a completed tap. For a horizontal slider inside
a vertical list, test both directions and a diagonal move. A second finger must not complete
the first finger's click. The [Rune cancellation probe](research-2026-12-19-rune-interaction.md)
measured the cost of playing a release fade for a cancelled touch.

Gio's [velocity estimator](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/internal/fling/extrapolation.go#L45-L114) keeps 20 samples,
looks back less than 100 ms and stops across a gap of 40 ms or more. Treat those as reference
values. If a real screen needs inertia, compare the existing [motion code](../../src/motion/root.zig)
against traces with a pause before release. A fast movement followed by a hold must not fling
using stale samples.

## Keep a frame coherent when input changes the layout

[Router.Frame](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/router.go#L357-L410) collects the new operations, removes
inactive handlers and replays deferred events. [Command processing](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/router.go#L512-L542)
can postpone a command when a receiver already processed the affected event class.
This matters when an action changes focus during the build.

zui already [serializes interactions and limits follow-up builds](../../src/ui/ui.zig). Keep
that smaller mechanism. Test a click that opens a search field followed immediately by text
input, a row removed while held, and a failed build followed by a release. Verify the
intended recipient, exactly one delivery, and that hit testing still uses the last successful
geometry. Gio's [recorded operations expire on reset](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/op/op.go#L141-L179).
Frame-local row recording would require the same clear lifetime for text and images.

## Text editing and sleep

Gio's [text index](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/widget/index.go#L302-L350) searches for the line by y, then checks
x positions on that line. Logical order can differ from visual order in bidirectional text.
Its [text view](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/widget/text.go#L177-L211) separately chooses a nearby grapheme boundary.
For M5, use the [Runara single-pass stops](research-2026-12-19-runara-lessons.md) and keep
UTF-8 byte offsets throughout. Only binary-search x when the positions are monotonic.

Gio's [editor](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/widget/editor.go#L784-L799) schedules the next blink boundary while
focused. Its [ten-second limit](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/widget/editor.go#L193-L197) leaves the caret visible
after inactivity. The router keeps the [earliest invalidation](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/router.go#L583-L592)
and [wakes immediately for queued input](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/io/input/router.go#L920-L931).
Try a finite blink period in zui using the existing deadline path. Check focus loss during
the hidden phase, refocus, typing after the cutoff, delayed callbacks and reduced motion.
An unfocused field contributes no deadline. Count actual wakeups separately from builds.

For later shaping, Gio's [glyph cache](https://github.com/gioui/gio/blob/e415f0533582b3945f5fe8503a6a941adf5467e4/text/lru.go#L98-L141) uses x offsets relative
to the first glyph and verifies the sequence on a hash hit. This lets a translated line
reuse geometry. Keep zui's [raster cache](../../src/text/cache.zig) sensitive to device size,
font variation and subpixel phase. Translation reuse applies at a different stage.

## Verification and limits

The upstream Go tests passed for layout, input, gesture, operations, widgets, text and
internal fling. The extra list probe was a temporary test in the pinned checkout. It used
no display, GPU, real touch input or wall-clock benchmark. The keyboard and gesture cases
above are proposed zui tests. No Go code or dependency was added to zui.
