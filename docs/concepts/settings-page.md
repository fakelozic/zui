# A settings page

`zui.parts.setting` opens one row: its name and a note on the left, and what sets it on the right. Put one control in, and
close it with `ui.end()`. It and the dropdown are [ready parts](../what-zui-is.md#two-boxes), made from bricks your app has too.

`zig build examples`, then `./zig-out/bin/settings`. Make the window narrow: the controls go under the words, and the switch stays.

<!-- snippet: examples/settings/main.zig#view -->
```zig
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .pad = 24 });
    defer ui.end();
    ui.heading("Text and sound");
    ui.flex(.{ .w = .grow, .lines = true }); // the rows, with a thin line between them
    defer ui.end();
    {
        parts.setting(ui, "System font", .{});
        defer ui.end();
        _ = parts.dropdown(ui, "System font", &s.font, &families, .{});
    }
    {
        parts.setting(ui, "Text size", .{ .note = "Of menus, windows and messages." });
        defer ui.end();
        _ = ui.segmented("Text size", &s.size, &sizes, .{ .show_label = false });
    }
    {
        // A switch is small: it stays on the right in a narrow window too.
        parts.setting(ui, "Animations", .{ .note = "Things move to their place. Without them they are there at once.", .narrow = 0 });
        defer ui.end();
        _ = ui.toggleWith("Animations", &s.animations, .{ .show_label = false });
    }
    {
        parts.setting(ui, "Volume", .{});
        defer ui.end();
        _ = ui.slider("Volume", &s.volume, .{ .show_label = false, .show = zui.ui.slider.percent });
    }
}
```

## Rows

| Option | What it is |
|---|---|
| `note` | what it does, in quiet words under the name; it wraps |
| `enabled` | false makes the name pale. Turn the control off too. The note stays clear, so it can say why |
| `narrow` | where the page is narrower than this (420), the control goes under the words; 0 for a switch, which is small enough to stay |
| `gap`, `gap_y`, `pad_y`, `least` | the air between the words and the control, above and below the row, and how high it is at least |

- The box around the rows draws the thin lines between them (`.lines = true`). Give each group its own box, with its heading
  before it. Leave its `gap` at 0: the rows bring their own air.
- The row doesn't know which control is in it, so the control has the name too. It isn't drawn twice: give it
  `.show_label = false`. It is what tests find the control by, and its id.
- A row can hold any widget, or several side by side.

## A choice from a menu

`zui.parts.dropdown` shows the one that is chosen and opens a menu with all of them. Use it for more choices than fit beside each
other; for two to four short ones a [segmented control](controls.md) shows them without a click.

```zig
if (zui.parts.dropdown(ui, "System font", &s.font, &families, .{})) save(s);
```

It is `true` in the build in which the person picked another one. The value is your app's: an index into the choices.

| Option | What it is |
|---|---|
| `key` | its id instead of its name, for a name that changes or repeats |
| `enabled` | false: faded, and it doesn't open |
| `width` | `.fit`, as wide as the widest choice, so that it never changes; `.grow`; or `.fixed(232)` |
| `none` | what it shows while `index.*` is past the end: nothing is chosen |

It opens when it is pressed, or with Enter, Space or Down. The menu has the chosen row lit, and in sight in a long list. The
arrows, Home, End and first letters go from there; Escape closes it and changes nothing. See [Menus](menus.md).

With `.fit` every choice is measured in each build. With hundreds of them, fonts for instance, give it a fixed width.

## Look

`Theme.note` is the size of the quiet words, `Theme.dim` their colour, and `Theme.rule` the line between rows. With more
contrast (`Theme.stronger`) the line is as clear as an edge.

## Testing

`h.ui.find(.dropdown, "System font")` gives a node with `.value`, the chosen place. Click it with `h.clickNode`, then
`h.pick("Noto Sans")` picks from the menu that opened.
