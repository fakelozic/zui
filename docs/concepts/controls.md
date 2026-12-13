# Controls: toggles and segmented choices

A **toggle** is a switch for a `bool`, and a **segmented control** picks one of a few choices
for an index. Both keep no copy of the value: the app owns it, the control reads it every
build, and only the person changes it.

```zig
_ = ui.toggle("Blur behind", &s.blur);
```

Each call returns true only in the build where the person changed the value. A redraw never
writes it. If the app changes the value itself, the control shows the new value at once and
returns false.

## A settings page

`examples/controls/main.zig` is a panel settings page. It shows a toggle and the panel position
placed at once, then a flexible region with a disabled-when-irrelevant toggle beside a wrapping
paragraph, and a segmented control without its label:

<!-- snippet: examples/controls/main.zig#choices -->
```zig
/// Where the panel can go. "Top" isn't ready yet: shown, but it can't be picked.
pub const sides = [_]zui.ui.Choice{
    .{ .label = "Left" },
    .{ .label = "Bottom" },
    .{ .label = "Right" },
    .{ .label = "Top", .enabled = false },
};
```

<!-- snippet: examples/controls/main.zig#view -->
```zig
/// The page: placed at once above, flexible below.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 12 });
    defer ui.end();
    ui.heading("Panel");
    _ = ui.toggle("Blur behind", &s.blur);
    // True only in the build where the person picked another side.
    if (ui.segmented("Panel position", &s.panel, &sides, .{})) s.saves += 1;

    ui.flex(.{ .w = .grow, .gap = 12 });
    defer ui.end();
    {
        ui.flex(.{ .dir = .row, .w = .grow, .gap = 12, .align_y = .center });
        defer ui.end();
        // Off while the panel is on the left, where focus-follows-mouse fights the dock.
        const options: zui.ui.ToggleOptions = .{ .key = "follows", .enabled = s.panel != 0 };
        if (ui.toggleWith("Focus follows the mouse", &s.follows, options)) s.saves += 1;
        ui.paragraph("Windows take focus when the pointer enters them.", .{});
    }
    if (ui.segmented("Corners", &s.corner, &corners, .{ .show_label = false })) s.saves += 1;
}
```

## The calls

| Call | Value | Options |
|---|---|---|
| `toggle(label, &on)` | `*bool` | none |
| `toggleWith(label, &on, .{ .key, .enabled })` | `*bool` | a key for a label that changes or repeats; disabled |
| `segmented(label, &index, &choices, .{ .key, .enabled, .show_label })` | `*usize` | a key; the whole control disabled; hide its own label |

A `Choice` has a `label`, an optional `key` (its id instead of the label: for translations, or
two choices with one label) and `enabled`.

## What a segmented control shows for any index

| `index.*` | Shown | Tab stop |
|---|---|---|
| a choice's place | that choice picked | that choice |
| past the end (`std.math.maxInt(usize)` for "not set yet", or a list that got shorter) | nothing picked | the first enabled choice |
| a disabled choice | that choice picked, faded | the first enabled choice |
| anything, with no choices | an empty, faded track | none |

None of these writes the index. It is a place in the list: after a choice is removed it names
whatever is there now. Focus and hover follow each choice's id, so they stay on the same
choice when others come and go. Focus moves to the control's stop when the focused choice is
removed.

## Keys and pointer

Both controls follow the button's rules. A press and release over the same control activate
it. Enter activates it when the key goes down and ignores repeats. Space holds it down and
activates it on release. A press dragged off, Escape, a cancel or the window losing focus
activates nothing.

A segmented control is **one Tab stop**. Left and Right move focus and selection together to
the next choice that can take focus. They skip disabled choices and choices hidden by a clip,
and stop at the ends without wrapping, so a held arrow never cycles the setting. Home and End
go to the first and last available choices. Up and Down are left for moving between rows.
With `zui.run`, all these keys work without `.text`: the seat reads them by position.

States stay distinct. The picked choice and an on switch use the accent. Hover and held tint
the control like a button. Focus draws a ring, and a disabled control is faded. The knob and
selection slide in `theme.slide_ns`. With reduced motion they move at once. A change during
a slide reverses from the current position.

## Layout

The two controls work in either layout and take input in the box where they are drawn,
under their clips. In a narrow window, a segmented control's own label is shortened with "…"
first. Next, its choices lose padding. Its label disappears after that, and choice labels are
shortened only last. Choices are always equal in width. In a flexible region, the control asks
for at least its own label cut to "…" and every choice label whole. If it gets less, it
shrinks in the same order. A toggle shortens its label before its switch.

## Look

Both use theme tokens:

- `track`: off switch and segmented track colours, plus labels on the track
- `thumb`: the knob of an off switch
- `primary`: the on switch and the picked choice
- `focus`, `focus_width`, `disabled_text`, `disabled_fill`
- Sizes: `switch_size`, `track_inset`, `segment_pad`, `label_gap`, `control_height`
- Motion: `slide_ns`

`toggle.look` and `button.shade` give the same colours to an app that draws its own controls.

## Testing

The headless harness finds controls by role and label:

- `h.toggle("Blur behind")` returns a node with `.checked`.
- `h.choice("Panel position", "Right")` returns a node with `.selected`, `.group` and `.tab_stop`.
- `h.picked("Panel position")` returns the picked choice.
- `h.clickToggle(...)` and `h.clickChoice(...)` click the visible part of a control.
- `h.repeat(.right, .{})` sends a key repeat.
