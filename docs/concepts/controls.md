# Controls: toggles, segmented choices, dropdowns and sliders

Use a **toggle** for a Boolean setting, a **segmented control** to select
one option from a short list, a **dropdown** for a longer one, and a **slider** for a number between two ends. Your app owns the
value. Pass a pointer to the Boolean, selected index or number so the control can update it.

```zig
_ = ui.toggle("Blur behind", &s.blur);
```

The return value answers **“Did the user change this setting?”** It is `true`
when a user turns a switch off as well as when they turn it on. Read `s.blur`
to get the current setting. Redrawing or assigning a value in app code does
not trigger a change event.

## A settings page

Run `zig build examples`, then open `./zig-out/bin/controls` in a Wayland session.
In the [panel example](../../examples/controls/main.zig), select **Left** and
watch **Focus follows the mouse** become disabled. Choose **Bottom** to enable
it again. **Top** stays disabled because its choice sets `.enabled = false`.

The first toggle and position control use immediate layout. A flexible region
below them contains a toggle, a wrapping description, a segmented control
with its label hidden and a slider. The slider is off while the corners are **Square**.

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
    if (ui.toggle("Blur behind", &s.blur)) s.saves += 1;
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
    // Dragged, it is true again and again: the page is drawn with the new size each time.
    const size: zui.ui.SliderOptions = .{ .max = 24, .step = 1, .show = zui.ui.slider.whole, .enabled = s.corner == 0 };
    if (ui.slider("Corner size", &s.radius, size)) s.saves += 1;
}
```

## The calls

| Call | Value | Options |
|---|---|---|
| `toggle(label, &on)` | `*bool` | none |
| `toggleWith(label, &on, .{ .key, .enabled, .show_label })` | `*bool` | a key for a label that changes or repeats; disabled; hide its label |
| `segmented(label, &index, &choices, .{ .key, .enabled, .show_label })` | `*usize` | a key; the whole control disabled; hide its own label |
| `zui.parts.dropdown(ui, name, &index, &choices, .{ .key, .enabled, .width, .none })` | `*usize` | a key; disabled; how wide it is; what it shows when nothing is chosen |
| `slider(label, &number, .{ .min, .max, .step, .show, .width, .key, .enabled, .show_label })` | `*f32` | its two ends (0 and 1); the distance between its values; the value in words; how wide it is |

A `Choice` has a `label`, an optional `key` (its id instead of the label: for translations, or
two choices with one label) and `enabled`.

Tabs for the pages of a window (`ui.tabs`) are a segmented control in another look, and there is a progress bar:
[Asking and telling](asking-and-telling.md).

A row with a name, a note and a control, and more about dropdowns: [A settings page](settings-page.md).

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

## Sliders

```zig
_ = ui.slider("Volume", &s.volume, .{ .show = zui.ui.slider.percent });
_ = ui.slider("Corner size", &s.corner, .{ .max = 24, .step = 1, .show = zui.ui.slider.whole });
```

- A press on the rail brings the thumb there, and the drag goes on from it. A press on the thumb moves nothing.
- The drag goes on wherever the pointer goes. Escape, a cancel, or the slider being disabled puts back the value from
  before the press.
- Left and Down make it less, Right and Up more: one `step`, or a hundredth of the range. Home and End go to the ends.
- `show` writes the value after the rail: `slider.percent`, `slider.whole`, or a function of your own that turns a
  number into words. The rail keeps its place while the number changes.
- `width` is how wide all of it is: `.grow` for all there is, `.fixed(300)`. Without it the rail is `theme.slider_width`.
- A value outside the range shows at the nearer end, and stays as it is until the person moves the slider.

While it is dragged the call is true again and again. Show the new value each time, but wait with what is dear, such as
writing a file, until `ui.find(.slider, "Volume").?.pressed` is false.

In a narrow place the rail gives way first, down to half, then the label is cut with "…".

## Keys and pointer

Toggles and segmented controls follow the button's rules. A press and release over the same control activate
it. Enter activates it when the key goes down and ignores repeats. Space holds it down and
activates it on release. A press dragged off, Escape, a cancel or the window losing focus
activates nothing.

A segmented control is **one Tab stop**. Left and Right move focus and selection together to
the next choice that can take focus. They skip disabled choices and choices hidden by a clip,
and stop at the ends without wrapping, so a held arrow never cycles the setting. Home and End
go to the first and last available choices. Up and Down are left for moving between rows.
With `zui.run`, all these keys work without `.text`: the seat reads them by position.

States stay distinct. The picked choice and an on switch use the accent, with an edge of its own
where the accent is as dark as the track (`theme.chosen_edge`), so they are told apart without
colour. Hover and held tint the control like a button. Focus draws a ring, and a disabled control is
faded. The knob and selection slide in `theme.slide_ns`. With reduced motion they move at once. A
change during a slide reverses from the current position.

Both can be read all the way. A word that the selection is halfway over is drawn in two inks, cut
along its edge. A switch whose knob is darker than the track when off and lighter when on (the light
theme's) changes its colours at once, halfway: mixed, knob and track would be the same grey for a moment.

## Layout

The controls work in either layout and take input in the box where they are drawn,
under their clips. In a narrow window, a segmented control's own label is shortened with "…"
first. Next, its choices lose padding. Its label disappears after that, and choice labels are
shortened only last. Choices are always equal in width. In a flexible region, the control asks
for at least its own label cut to "…" and every choice label whole. If it gets less, it
shrinks in the same order. A toggle shortens its label before its switch.

## Look

They use theme tokens:

- `track`: off switch and segmented track colours, plus labels on the track
- `thumb`: the knob of an off switch
- `primary`: the on switch, the picked choice and the part of a rail up to the thumb
- `track.border`: the rest of a rail
- `chosen_edge`: their edge; transparent for none
- `focus`, `focus_width`, `disabled_text`, `disabled_fill`
- Sizes: `switch_size`, `track_inset`, `segment_pad`, `label_gap`, `control_height`, `slider_width`, `slider_rail`,
  `slider_thumb`, `slider_glow`, `tab_line`, `border_width`, `symbol_line`, `symbol_gap`
- Motion: `slide_ns`

`toggle.look` and `button.shade` give the same colours to an app that draws its own controls.

**A slider's look.** `slider_rail` is how thick the rail is, `slider_thumb` how big the knob. A thick rail and a thumb of 0 make a bar that fills
up, with everything else as before.

**A corner in a corner.** Where something round lies in something round, the space between them is as wide round the corner as along the
sides. `draw.corner.inside(radius, gap, exponent)` gives the inner radius, `draw.corner.around` the outer one. Only for circles is it
"radius less gap". In zui's own curve (exponent 5) each pixel of gap takes 2.26 from the radius, so a small outer corner leaves a sharp one
inside. That is why menus have a radius of 18, and why the track of a segmented control is a little rounder than a button. Your own
cards and rows can use the same two.

## A control of your own

Where the look isn't enough, make the control: the parts that take the pointer and the keys are public, and they draw nothing. These are nine
bars that are a volume ([the example](../../examples/own/main.zig)):

<!-- snippet: examples/own/main.zig#bars -->
```zig
/// Nine bars, `value` of them lit. True when the person changed it.
fn bars(ui: *zui.Ui, name: []const u8, value: *u8) bool {
    ui.scope(name);
    defer ui.end();
    const at = ui.place(count * step - (step - wide), high);
    const before = value.*;

    // The keyboard: Tab stops here, and the arrows come as `typed`.
    const keys = ui.keyArea("keys", at);
    while (ui.typed(keys)) |typed| switch (typed) {
        .key => |k| switch (k.key) {
            .left, .down => value.* -|= 1,
            .right, .up => value.* = @min(value.* + 1, count),
            .home => value.* = 0,
            .end => value.* = count,
            else => {},
        },
        .text => {},
    };
    // The pointer: a press anywhere on it, and then wherever it goes.
    const hand = ui.handle("hand", at);
    while (ui.dragged(hand)) |d| {
        if (d.phase == .grab) ui.focusOn("keys");
        const along = (d.x - at.x + step / 2) / step;
        if (d.phase != .cancel) value.* = @trunc(std.math.clamp(along, 0, count));
    }

    // The look is all the app's.
    const t = ui.theme;
    ui.list.element(hand.id) catch |e| ui.fail(e);
    for (0..count) |i| {
        const n: f32 = @floatFromInt(i);
        const h = 12 + n * (high - 12) / (count - 1);
        const fill = if (i >= value.*) t.track.fill else if (hand.held) t.primary.pressed else if (hand.hovered) t.primary.hover else t.primary.fill;
        ui.list.box(.{ .x = at.x + n * step, .y = at.bottom() - h, .w = wide, .h = h }, .{ .radius = 5, .exponent = t.exponent, .fill = fill }, null) catch |e| ui.fail(e);
    }
    if (keys.ring) ui.focusRing(at, t.radius);
    return value.* != before;
}
```

Drag them, or press Tab and use the arrows. The drag goes on outside the bars and the keyboard goes to what was pressed, as with every
control of zui.

## Testing

The headless harness finds controls by role and label:

- `h.toggle("Blur behind")` returns a node with `.checked`.
- `h.choice("Panel position", "Right")` returns a node with `.selected`, `.group` and `.tab_stop`.
- `h.picked("Panel position")` returns the picked choice.
- `h.clickToggle(...)` and `h.clickChoice(...)` click the visible part of a control.
- `h.slider("Volume")` returns a node with `.value` and `.fraction`, and `h.slide("Volume", 0.8)` drags it there.
- `h.repeat(.right, .{})` sends a key repeat.
