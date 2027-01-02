# Five UI libraries worth studying for zui

19 December 2026 · Source review for zui `83ad206`. Each section describes one idea to try
and a test for it. These experiments fit the [current plan](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) without introducing
new runtime dependencies. The [widget survey](research-2026-12-09-widget-core.md) covers the
earlier layout, focus, input and rendering decisions.

## 1. KDE Kirigami · Let the content decide when a form stacks

**Start here for M2.** Kirigami's [FormLayout](https://github.com/KDE/kirigami/blob/3201dc6027c200920a7f6c15868ab0f43d15dacb/src/layouts/FormLayout.qml#L61-L84)
switches between two columns and one using the width needed by the wide layout. Related forms
can align their label columns. The [width calculation](https://github.com/KDE/kirigami/blob/3201dc6027c200920a7f6c15868ab0f43d15dacb/src/layouts/FormLayout.qml#L167-L217)
considers visible labels and the constraints on controls.

For zui's settings page, measure the title and control widths for a section. Include the gap
and padding. When they fit, align controls across rows. When they do not, put the control below
the label. Let descriptive text wrap. Keep the same widget keys and reading order in either
layout. Compute the threshold from the two-column requirements even when currently stacked,
so resizing by a pixel cannot cause oscillation.

**Try it.** Resize through the threshold in both directions with a slider focused. Repeat with
larger fonts and translated labels. Check focus, Tab order, clipping and the 260, 420, 640 and
1600 px goldens. Implement the first version by composing [existing UI helpers](../../src/ui/ui.zig).

## 2. Masonry in Xilem · Test semantic updates independently of paint

Masonry [tracks accessibility work by subtree](https://github.com/linebender/xilem/blob/1d3c28180377af3482bfabdd34382b91c20b40da/masonry_core/src/passes/accessibility.rs#L16-L47).
Its [test harness](https://github.com/linebender/xilem/blob/1d3c28180377af3482bfabdd34382b91c20b40da/masonry/src/tests/accessibility.rs#L13-L43)
checks that an explicit update reaches the child, skips an unchanged parent and produces no
repeat work on the next render.

For M2, first compare the public meaning of controls across [headless frames](../../src/ui/testing.zig).
Use stable IDs, role, accessible label, enabled state, focus, checked or selected state and value.
Keep hover tint and animation progress out of this comparison. A future AT-SPI adapter can
consume these differences once the data is complete.

**Try it.** Hover over a toggle and expect no change in its accessible value. Toggle it and
expect one checked-state change even if the knob takes several frames to move. Then rename
its accessible label without changing its visible icon and verify that the update is observed.

## 3. Gio · Restore each directory's position on Back

The [Gio deep dive](research-2026-12-19-gio.md) tests large jumps and explains how focus
and nested scrolling work at the viewport boundary.

Gio's [List.Position](https://github.com/gioui/gio/blob/140e82ce989e2014d860b7c00546b0298e67e7f3/layout/list.go#L41-L82)
lets the caller save the first visible index and the distance scrolled into the item.
For M4, combine this small value with [Rune's stable row key](research-2026-12-19-rune-interaction.md).
The app owns navigation history. zui needs only the current viewport state and an operation to
restore it. Keep the index for when the list is unchanged or the key disappears.

**Try it.** In Buzz, enter a folder from halfway down a long list, add a file above the old
position and go Back. The same row should be the same distance from the top. Restore keyboard
focus separately. A saved index alone would point at the wrong file after the insertion.

## 4. Parley · Preserve which end of a text selection moves

Parley's [selection](https://github.com/linebender/parley/blob/72c81852240145492b47a1e3e26d4717bc616920/parley/src/editing/selection.rs#L10-L74)
keeps an anchor and a moving end. Its [cursor](https://github.com/linebender/parley/blob/72c81852240145492b47a1e3e26d4717bc616920/parley/src/editing/cursor.rs#L107-L172)
also records which side of a text boundary it belongs to. One byte offset can have two visual
positions at a soft wrap or a change of writing direction.

For M5, store the two ends in their original order. Derive a sorted byte range only when
reading or editing the selected slice. Use the [Runara caret proposal](research-2026-12-19-runara-lessons.md)
for grapheme boundaries and geometry. Defer visual affinity until wrapping or bidirectional
text needs it.

**Try it.** Shift-select left, then right past the starting point. The anchor must stay fixed.
Repeat with a decomposed accent, a flag and a masked field. Dragging back across the anchor
should give the same result as the keyboard.

## 5. LVGL · Estimate pixel waste before merging damage

The [LVGL deep dive](research-2026-12-19-lvgl.md) checks this rule and the overflow case
against zui, then examines coverage, refresh scheduling, buffer repair and thumbnail storage.

LVGL's [refresh logic](https://github.com/lvgl/lvgl/blob/0e7f96a7fdee996827def88d5c4c7dab92905703/src/core/lv_refr.c#L695-L738)
merges overlapping rectangles when the enclosing box costs fewer pixels than drawing the two
original areas separately. After a merge it reconsiders other pairs.

In zui, [Region](../../src/draw/damage.zig) promises non-overlapping rectangles. Simply declining
a merge could break that guarantee. Compare a bounding box with the disjoint strips from
[Runara's subtraction method](research-2026-12-19-runara-lessons.md). Include the extra
[command walks](../../src/draw/replay.zig) in the decision. Preserve the current bounded fallback.

**Try it.** Extend [bench_canvas](../../tools/bench_canvas.zig) with thin L shapes, nearly solid
overlaps and adjacent rows, then replay recorded app damage. Include region construction in
the time. Check final pixels against a full redraw, enforce the rectangle cap and verify that
no output pair overlaps. The existing Runara probe timed only the replay step.
