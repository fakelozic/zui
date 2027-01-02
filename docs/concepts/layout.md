# Layout: placed at once, or flexible

Use **immediate layout** when a control can take its position as soon as you
describe it. Use **flexible layout** when siblings need to share the available
space, for example a button beside a paragraph that wraps. You can mix both
approaches in the same view.

- `column` and `row` place children in order, with padding and a gap. Use
  `place`, `available` and `placeKey` when custom drawing needs a rectangle
  immediately.
- `ui.flex` records each child's sizing requirements. When the outermost flexible
  region ends, fixed children keep their size, growing children share the
  remaining space and paragraphs wrap to their assigned width. Use
  [custom drawing](#drawing-your-own-thing-in-a-box) for content that needs
  the final rectangle.

A flexible widget handles its click during the view call. Drawing waits until
layout is complete. Measuring the region requires no second call to the view.

## A region

`examples/layout/main.zig` is a settings page. Its heading and its last button are placed at once;
the region between them sizes a row with a button and a paragraph, a row of controls, and a meter
the app draws itself:

<!-- snippet: examples/layout/main.zig#view -->
```zig
/// The page: placed at once above and below, flexible in between.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 12 });
    defer ui.end();
    ui.heading("Display"); // placed at once, as before

    {
        // Sized together when it ends: each row gets the window's width.
        ui.flex(.{ .w = .grow, .gap = 10 });
        defer ui.end();
        {
            ui.flex(.{ .dir = .row, .w = .grow, .gap = 12, .align_y = .center });
            defer ui.end();
            if (ui.button("Apply", .{ .kind = .primary })) s.applied = s.scale;
            // Takes what the button leaves, and wraps there.
            ui.paragraph("The current scale is {d}%. Adjust the preview below, then apply it.", .{s.applied});
        }
        {
            ui.flex(.{ .dir = .row, .gap = 8, .baseline = true });
            defer ui.end();
            if (ui.available() >= 280) ui.label("Scale", .{});
            if (ui.button("Smaller", .{}) and s.scale > 50) s.scale -= 25;
            ui.label("{d}%", .{s.scale});
            if (ui.button("Larger", .{}) and s.scale < 300) s.scale += 25;
        }
        // Anything else: drawn by the app in the box it gets.
        ui.custom(.{ .w = .grow, .h = .fixed(12) }, s, meter);
    }

    if (ui.button("Reset", .{ .kind = .plain })) { // placed at once, under the region
        s.scale = 100;
        s.applied = 100;
        s.resets += 1;
    }
}
```

The outermost `flex` is a box in the place its parent would give its next child, sized inside
the width left there and the height down to the window's bottom. When it ends, the parent moves
on by the region's size, so what follows ("Reset") goes under it as under any child.

Inside a region:

| Call | Is | Width | Shrinks to |
|---|---|---|---|
| `flex(style)` | a box: `.dir` `.column`, `.row` or `.stack` | `style.w` | its children's floors |
| `column(style)` | a column box | `.grow` (`.fit` inside a row) | its children's floors |
| `row(style)` | a row box | `.fit` | its children's floors |
| `label`, `heading` | one line | its text | "…" (the rest is cut with an ellipsis) |
| `button` | a button | its label plus padding, at least 64 | its label plus padding |
| `paragraph(fmt, args)` | wrapped text | `.grow` | its widest word |
| `richText(pieces, options)` | wrapped text in [several looks](text.md#several-looks-and-links), with links | `.grow` | its widest word |
| `custom(leaf, ctx, paint)` | anything the app draws | `leaf.w` | `leaf.natural`, or `leaf.w.min` |
| `scope(key)` | ids only: no box | | |

## Sizes

Each axis of a box or a `custom` leaf has a `Size`:

- `.fit`: its content (the default).
- `.grow`: its content, then a share of what its parent has left along the parent's direction
  (or the whole span across it).
- `.fixed(px)`: that many logical pixels.
- `.percent(f)`: that fraction of the parent's inner span.

Each is then clamped to `.min` and `.max`: `.{ .rule = .grow, .max = 320 }` grows to at most 320.
When a row is too narrow, its widest `.fit` and `.grow` children shrink together, none below
its floor (the table above); `.fixed` and `.percent` children never shrink. Spare room goes to
the smallest `.grow` children first, raising them together towards the next. What is still too wide
overflows: it is drawn past the edge, or cut there if the box has `.clip = true`.

Heights come from widths: a paragraph knows how many lines it needs only once it has its width,
so heights are worked out after every width is known, from the inside out.

## Alignment, baselines and stacks

- `.align_x` and `.align_y` (`.start`, `.center`, `.end`): across a column each child sits on its
  own; along a row or column the whole group moves.
- `.baseline = true` on a row lines up its children's first text baselines (labels, buttons,
  paragraphs, and `custom` leaves that give `leaf.baseline`). The line's group is centred in the
  row, and children without a baseline are centred; `.align_y` is not used.
- `.dir = .stack` puts children on top of each other, each aligned on its own, the last drawn
  last: a badge over a picture, a label over a meter.
- `.pad` is the space inside all four edges; `.pad_x` and `.pad_y` change it for the sides, or for top and bottom.
- `.lines = true` draws a thin line (`Theme.rule`) between the children of a column or row, in the middle of the gap. None
  before the first, and none after the last.

## Clips and input

`.clip = true` cuts a box's children to it, for drawing and for input alike: the part of a
button, a `handle` or a `textTarget` that is cut away doesn't take a press. A press on the shown
part still holds the pointer when it moves past the edge, as a drag should. Tab skips controls
that are entirely clipped. Hiding a focused button cancels a pending Space press.

This holds everywhere, not only in regions: hits are tested against the clips a widget was
drawn under (`draw.List.pushClip` too), in device pixels after snapping, as the pixels are.

## Drawing your own thing in a box

`custom` gives the app a box to draw in. `ctx` must be a pointer that stays valid until the
region ends (the app's state, usually); `paint` gets it back with its type:

<!-- snippet: examples/layout/main.zig#custom -->
```zig
/// A level meter, drawn into the box the region gave it.
fn meter(s: *State, ui: *zui.Ui, area: zui.ui.Area) void {
    const r = area.rect;
    const level = @as(f32, @floatFromInt(s.scale - 50)) / 250;
    ui.list.element(area.key) catch |e| return ui.fail(e); // its own damage key
    ui.list.box(r, .{ .radius = r.h / 2, .fill = ui.theme.normal.fill }, null) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = r.x, .y = r.y, .w = r.w * level, .h = r.h }, .{ .radius = r.h / 2, .fill = ui.theme.primary.fill }, null) catch |e| return ui.fail(e);
}
```

The rules:

- **Once a frame.** `paint` is called once, when the region is placed, in its order among the
  rest. It is never called to measure: say how big the thing is in `Leaf` (`natural`, `w`, `h`,
  `baseline`).
- **Its own element.** Start its drawing with `ui.list.element(area.key)`: the key stays the same
  from frame to frame, so only what changed is redrawn.
- **A column inside.** While `paint` runs, the box is a column from its top-left: `available` is
  its width, and `place`, `handle`, `textTarget` and the widgets go inside it, under its region's
  clips. Ids are in the scope `custom` was called in.
- **No region inside.** `paint` can't open another `flex` (`error.BadLayout`).
- **Outside a region** `custom` works too: it is placed at once (`.grow` takes `available`) and
  painted straight away, so one control can be used in either kind of layout.

## Mistakes, and what happens

The frame fails, `endFrame` returns the error, and the frame after is drawn whole. Until a frame
succeeds, input goes to what the last good frame showed: the same buttons, handles, focus and
hold.

- Calling `place`, `handle`, `textTarget` or `drawn` before a flexible region has resolved
  its rectangles returns `error.BadLayout` at frame end. Use them inside the paint callback
  of `custom`, where the position and clip are known.
- A size that is infinite or not a number, a negative margin or gap, `min` over `max`, or more than 16,384 boxes in a
  region: `error.BadLayout`. `.fixed(v)` below nothing is nothing: what a small window has left can be that.
- One `end` too many, or a container left open: `error.Unbalanced`.

## What it costs

Measured with `.zig-cache/layout-c/bench` on an i5-12400F (420×1200 window, ReleaseSafe, one
core, 1×; median µs per frame over 7 rounds of 400 frames after 60 warm-up frames):

| Frame | Placed at once | In a region |
|---|---|---|
| 32 rows of a label and a button, nothing changed | 114 | 122 |
| the same, one label changed | 130 | 139 |
| the same, everything redrawn (`invalidate`) | 544 | 555 |
| 8 rows of a button and a 3-line paragraph, nothing changed | 336 | 531 |
| the same, every paragraph changed | | 767 |
| the same, the region 400 and 260 wide in turn | | 835 |

A region adds a few percent to a view: it records its boxes, solves them and paints in a second
walk. A paragraph in a region costs more than one placed at once (about 25 µs more for 115
bytes) because it is measured whole and word by word for its size and floor before it is
wrapped. Both wrap every frame; nothing is cached between frames yet.

Steady frames allocate nothing in either layout. The region keeps its storage between frames:
41 KiB for the 32 rows (about 400 bytes a box, 97 boxes), 20 KiB for the paragraphs.

## Limits

- One region at a time; a region can't start inside `custom`'s `paint`.
- `paragraph` and `richText` wrap at spaces and preserve explicit line breaks (LF or CRLF), including
  empty lines. They display up to 4096 bytes and 256 lines. An overlong word
  in an immediate one breaks at a grapheme boundary. In a flexible region the
  widest word sets the minimum width.
- Inside a region, `available()` is the region's width: an upper bound, not the box's.
- A label is as wide as its text. Buttons, sliders, text fields and progress bars have a `.width`.
- No grid in a region ([cards](cards.md) have a place of their own). No scrolling in one ([scrolling](scrolling.md) is for content you place): `overflow` is visible or clip.
