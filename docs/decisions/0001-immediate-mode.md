# 0001: The widget layer is immediate mode

Status: accepted, 2026-12-09 (PLAN.md §4.3, §11 decision 3).

## Context

lull, tape and ryos each have their own widget code. tape's `gui/ui.zig` is already immediate
mode: hit rects by an id hash, hover and press fades, tooltips, smooth scroll. ryos's Settings app
rebuilds a list of items on each layout. lull places things by hand. The apps keep their state in
plain structs, and all three redraw from that state.

The other choice is a retained widget tree (GTK, Qt): objects that live between frames and are
kept in step with the app's state. That means two copies of the state and code to sync them.

## Decision

`zui.ui` is immediate mode. The app describes the screen from its own state every frame:
`if (ui.button("Add one", .{})) s.count += 1;`. zui keeps only small per-widget state (hover,
press, focus, fades, scroll offset, text cursor), keyed by an id.

- Only widgets with state get ids. Text that only shows something has none.
- An id is a hash of the parent's id and the label, or an explicit key: `ui.scope(...)` in loops,
  `.{ .key = ... }` when two widgets share a label or a label changes. Debug builds and tests fail
  on a duplicate id in one frame. (`@src()` ids were the alternative; to be confirmed in the phase
  3a spike.)
- Input is matched against the previous frame's rects. If the layout moved under the pointer, zui
  runs one more frame.

## Consequences

- App code stays short: the 40-line counter in PLAN.md §4.2 is the target.
- Every frame rebuilds the element tree, so redraws must be cheap. Automatic damage (PLAN.md §4.5)
  repaints only what changed, and frame memory reaches a high-water mark and is reused.
- Idle must still be free: nothing changing means no frame and `poll` with no timeout.
- Accessibility needs a stable tree, so every element carries a role and a label from the start.
