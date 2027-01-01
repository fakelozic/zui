# A settings page

`ui.setting` opens one row: its name and a note on the left, and what sets it on the right. Put one control in, and
close it with `ui.end()`.

`zig build examples`, then `./zig-out/bin/settings`. Make the window narrow: the controls go under the words, and the switch stays.

<!-- snippet: examples/settings/main.zig#view -->
```zig
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .pad = 24, .gap = 0 });
    defer ui.end();
    ui.heading("Text and sound");
    {
        ui.setting("System font", .{});
        defer ui.end();
        _ = ui.dropdown("System font", &s.font, &families, .{});
    }
    {
        ui.setting("Text size", .{ .note = "Of menus, windows and messages." });
        defer ui.end();
        _ = ui.segmented("Text size", &s.size, &sizes, .{ .show_label = false });
    }
    {
        // A switch is small: it stays on the right in a narrow window too.
        ui.setting("Animations", .{ .note = "Things move to their place. Without them they are there at once.", .narrow = 0 });
        defer ui.end();
        _ = ui.toggleWith("Animations", &s.animations, .{ .show_label = false });
    }
    {
        ui.setting("Volume", .{});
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

- Rows that follow each other are parted by a thin line. Anything in between, a heading for instance, begins a new
  group without one. Leave the page's `gap` at 0: the rows bring their own air.
- The row doesn't know which control is in it, so the control has the name too. It isn't drawn twice: give it
  `.show_label = false`. It is what tests find the control by, and its id.
- A row can hold any widget, or several side by side.

## A choice from a menu

`ui.dropdown` shows the one that is chosen and opens a menu with all of them. Use it for more choices than fit beside each
other; for two to four short ones a [segmented control](controls.md) shows them without a click.

```zig
if (ui.dropdown("System font", &s.font, &families, .{})) save(s);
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
