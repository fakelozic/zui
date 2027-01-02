# LVGL lessons for zui

19 December 2026 · [LVGL 0e7f96a7](https://github.com/lvgl/lvgl/tree/0e7f96a7fdee996827def88d5c4c7dab92905703)
and zui `83ad206`. This follows up the [five-library survey](research-2026-12-19-ui-libraries.md).
The experiments below used the actual LVGL refresh path and zui's existing region code.
Recommendations are candidates for measurement, with no changes to the renderer.

**Start with two small experiments.** Merge touching rectangles when their union is already
rectangular. Then try skipping earlier paint when a later opaque command covers the entire
dirty area. Both can reduce CPU work without adding pixels. Keep zui's automatic damage,
bounded region and per-buffer history.

## 1. What happens between a change and a flush

LVGL retains a tree of objects. A change [invalidates the object and its drawing extensions](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_obj_pos.c#L1003-L1041).
The display [clips the request, removes contained requests and asks for refresh](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L288-L361).
After layout, LVGL [invalidates the new position](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L1610-L1628).
The [refresh sequence](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L461-L499) then expands damage for relevant effects, joins
areas, synchronizes buffers and renders the remaining areas. The driver can receive several
flush calls for one frame.

zui already [compares draw-list fingerprints](../../src/draw/damage.zig) across frames. A move
damages the old and new paint bounds. Reordering overlapping elements can change pixels
even when their individual commands are unchanged. Preserve that automatic behavior. Asking
every app to invalidate its own rows would spread this responsibility into Buzz, Tape and Tally.

### Headless refresh probe

I built LVGL's static library with CMake and Ninja, default settings through `LV_CONF_SKIP`,
examples, demos and ThorVG disabled. A temporary C harness created an 800 × 600 XRGB8888
display, one full-sized direct buffer and a flush callback that counted rectangles, summed
their areas, recorded the final flag and immediately signalled completion. After the initial
refresh, it called `lv_inv_area` for each input and forced a refresh with `lv_refr_now`.
A separate Zig 0.17.1 test passed the same boxes to [Region.add](../../src/draw/damage.zig).

Coordinates below give sizes. Start both overlapping strips at the origin. Stack the two
adjacent strips vertically. For sparse marks, place 4 × 4 boxes at x = 8i, y = 0.
LVGL includes the last pixel in its rectangle coordinates. zui excludes the upper bounds.

| Input | Unique changed pixels | LVGL flushes | LVGL pixels sent | zui rectangles | zui pixels covered |
|---|---:|---:|---:|---:|---:|
| 800 × 20 plus 20 × 600 | 27,600 | 2 | 28,000 | 1 | 480,000 |
| 152 × 40 plus 40 × 42 | 6,160 | 1 | 6,384 | 1 | 6,384 |
| Two adjacent 200 × 20 strips | 8,000 | 2 | 8,000 | 2 | 8,000 |
| 32 scattered marks | 512 | 32 | 512 | 32 | 512 |
| 33 scattered marks | 528 | 1 | 480,000 | 33 | 528 |

The LVGL column counts the callback areas, including repeated pixels. The zui column counts
region area before replay or buffer repair. These results describe geometry only. They cannot
establish which toolkit renders faster. No GPU, physical display or compositor was involved.

## 2. A merge policy for zui

LVGL's [join pass](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L695-L738) considers overlapping areas and accepts a bounding box
when its area is smaller than the sum of the individual areas. It repeats until no join
helps. This explains both overlapping cases. In the thin L, the shared 20 × 20 corner is
sent twice. In the nearly solid case one box costs less than the two original strips.

The default [invalidation buffer](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/display/lv_display_private.h#L26-L28) holds
32 areas. [Overflow](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L340-L356) falls back to the screen **before** the join pass.
The 33rd mark in the probe triggered that path. zui holds 64 rectangles and merges the
cheapest pair on overflow. Adding a 65th mark in the Zig probe left 64 rectangles covering
1,056 pixels, only 16 more than the exact union.

**Proposed order of experiments**

1. Merge neighbours that share a complete edge and identical perpendicular span. Repeat
   locally after a join. The adjacent case would require one command walk with no extra area.
   Test both orientations, insertion orders, a chain of strips and a near miss with a gap.
2. For overlaps with large empty corners, compare the bounding box to the disjoint pieces
   produced by [Runara's subtraction approach](research-2026-12-19-runara-lessons.md).
   zui relies on disjoint output. Leaving overlapping inputs untouched would double count
   area and violate assumptions in the overflow calculation.
3. Bound split work and scratch space. If a split would exceed the budget, fall back to a
   conservative join and the current cheapest-pair rule. Verify coverage and disjointness
   again after the fallback. An expanded join can overlap a previously processed rectangle.

For the thin L, subtraction leaves 800 × 20 plus 20 × 580. For the nearly solid case it
saves just 224 pixels at the price of a second command walk. The [earlier CPU replay probe](research-2026-12-19-runara-lessons.md#21-exact-regions)
found opposite timing outcomes on these shapes. A rule based only on area misses this cost.

**Decision test.** Extend [bench_canvas](../../tools/bench_canvas.zig) to time region construction
and replay separately and together. Include unchanged frames, a caret, adjacent rows, the two
overlaps, sparse overflow, diagonal movement, clips and translucent edges. Replay actual
settings and list traces when available. Compare every result with a full redraw. Check
random small regions against a pixel mask for missed pixels and overlapping output. Track
rectangle count, painted area, command visits, steady allocations and p95/p99 time using
the [measurement protocol](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md#2-budgets-evidence-and-measuring).

## 3. Find where painting can safely start

[lv_refr_get_top_obj](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L522-L560) searches from the front of the scene for an object
that fully covers the dirty rectangle. It checks containment, visibility, layer type,
opacity and the object's own coverage answer. A rounded box can cover an interior patch
without covering a patch at its corner.

I repeated the [upstream rounded-corner scenario](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/tests/src/test_cases/refr/test_refr_top_obj.c#L91-L107)
in the headless display. A 40 × 40 opaque box at (10, 10) with radius 15 covered a 10 × 10
center patch at (25, 25). The 5 × 5 patch at (10, 10) failed the cover test. Changing the
background to 50% opacity also rejected the center.

zui's [covers and paintArea](../../src/draw/replay.zig) already skip the initial clear if the
first command overwrites the dirty area. A later opaque panel can also hide a costly
background. Try the simplest extension on a settings pane over a gradient.

- First restrict the experiment to an opaque square-corner fill with no border or shadow.
  Require the effective clip and snapped fill to contain every dirty pixel. Paint bounds
  alone include effects and cannot prove coverage.
- Preserve the clip stack at the chosen command. A first prototype can restrict itself to
  commands at clip depth zero. Keep the existing path for unknown or destination-dependent
  effects. Avoid skipping callbacks with observable work.
- Compare a pane covering many earlier commands with a scene where no command qualifies.
  Count search work as well as saved paint. Reject a general prepass if the common miss
  costs more than it saves. Test ARGB, XRGB, fractional scales and nested clips.

## 4. Treat effects that sample neighbouring pixels separately

LVGL [expands invalidations for blur and drop-shadow objects](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_obj_pos.c#L979-L1016)
and can repeat the walk when another affected area appears. This models effects whose
output depends on pixels outside the original change.

zui's current [blur region](../../src/draw/replay.zig) describes a compositor region. It does
not read neighbouring pixels from the CPU canvas. Keep normal paint bounds for today's
shadows. If zui later samples a backdrop itself, draw a moving line under two overlapping
blur panels and compare partial and full frames. Propagate dependency damage through the
affected panels in paint order, with a whole-surface fallback if work exceeds a fixed budget.

## 5. Separate redraw, synchronization and buffer lifetime

In direct double-buffered mode LVGL [stores the updated areas](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L486-L498).
On the next render it [subtracts the new redraw from those pending copies](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L743-L831).
There is no reason to copy pixels the renderer will overwrite. Its [sync tests](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/tests/src/test_cases/refr/test_refr_sync.c)
cover total replacement, partial intersections, skipped renders and multiple buffers.

zui's [shm pool](../../src/surface/shm.zig) chooses a free buffer with little work outstanding.
`needs` calculates the repair region without consuming it. `shown` advances history after
commit. [Surface.present](../../src/surface/surface.zig) sends the compositor the current changes.
Keep that ownership model. A Wayland buffer may remain busy after a frame callback.

**Test to borrow.** Alternate two buffers, partially overlap yesterday's change, abandon a
begun frame, then retry after a resize. Check the final pixels and the rectangles sent to
Wayland separately. Consider copying stale regions only if profiling identifies expensive
repair and a suitable up-to-date, released source buffer is available. Never block waiting
for a source just to avoid replay.

LVGL's [partial mode](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L883-L929) can render a large region through a small buffer.
With a 16-row buffer, the probe flushed an 800 × 37 region in three pieces totalling
29,600 pixels. Exactly one callback had the final flag. [Flush completion](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/display/lv_display.c#L686-L698)
and [buffer switching](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L1458-L1499) have separate roles. A flush callback is not proof
of display presentation. Wayland still needs a complete surface buffer. zui already uses
cache-friendly bands for eligible large CPU redraws.

## 6. Sleep until there is work

With performance monitoring disabled, LVGL [pauses the refresh timer before drawing](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L415-L428).
The first pending invalidation [requests refresh](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L346-L360) and the
[display handler resumes the timer](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/display/lv_display.c#L1587-L1600).
The [timer scheduler](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/misc/lv_timer.c#L135-L151) chooses the shortest remaining
delay among active timers. Other timers may still exist while display refresh is paused.

In the probe the timer was still active after the initial refresh. The next forced refresh
flushed nothing and left it paused. Invalidating a 3 × 4 patch resumed it. One refresh sent
12 pixels and left it paused again. This checks state transitions only.

For zui, keep [frame callbacks and absolute deadlines](../../src/surface/loop.zig).
Test an invalidation raised during a build, a deadline while the compositor is withholding a
callback and a final transition into idle. Check that pending work survives, repeated requests
coalesce, and the process sleeps after the last frame. Measure idle wakeups independently.

## 7. Budget thumbnail metadata and pixels separately

LVGL has a [count-limited image header cache](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/misc/cache/instance/lv_image_header_cache.c#L49-L92)
and a [size-limited decoded image cache](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/misc/cache/instance/lv_image_cache.c#L55-L99).
Its [LRU eviction search](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/misc/cache/class/lv_cache_lru_rb.c#L414-L433) skips
entries with outstanding references. Dropping an image also invalidates its header.

For Buzz and Tape, keep cheap dimensions longer than decoded thumbnails. Charge pixel memory
by stride times height times bytes per pixel. Keep pixels alive while a replayable draw list
references them. On replacement update the [image generation](../../src/draw/canvas.zig) even
when the allocation is reused. If every slot is in use, defer decoding or show a placeholder.
Test a directory larger than the budget, rapid scrolling back, replacement at the same path
and a failed frame that leaves the previous list visible. Measure peak bytes and repeated
decodes before deciding where the cache belongs.

## Verification boundaries

The probes used a native LVGL build, a synchronous headless flush callback and a standalone
Zig region test. The full LVGL test suite and hardware display paths were not run. The
[Gio study](research-2026-12-19-gio.md) covers list input and scheduling on the UI side.
No LVGL sources or runtime dependencies were added to zui.
