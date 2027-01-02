# Scrolling

`Ui.scrollArea` makes a part of the window something the wheel and the touchpad scroll. `Ui.scrollBar` draws its
bar. Your app keeps a `Scroll`, which says how far it is scrolled, and draws its content that much higher.

<!-- snippet: examples/list/main.zig#list -->
```zig
fn lines(ui: *zui.Ui, s: *State, box: zui.draw.Rect) !void {
    const all = count * row_height;
    s.list.limit(all - box.h);
    ui.scrollArea("lines", box, .{ .down = &s.list }); // takes the wheel and the touchpad

    const rows = ui.handle("rows", box);
    while (ui.dragged(rows)) |d| if (d.phase == .grab) {
        s.picked = @trunc((d.y - box.y + s.list.exact) / row_height);
    };

    try ui.list.pushClip(box);
    const seen = s.list.rows(row_height, count, box.h);
    var y = box.y + seen.top;
    for (seen.first..seen.end) |i| { // only the lines in sight
        try ui.list.element(i);
        if (s.picked == i) try ui.list.box(.{ .x = 8, .y = y, .w = box.w - 28, .h = row_height }, .{ .radius = 6, .fill = ui.theme.track.fill }, null);
        var buf: [32]u8 = undefined;
        const words = std.mem.print(&buf, "Line {d}", .{i + 1}) catch unreachable; // 32 bytes hold it
        _ = try zui.text.render.addText(&ui.list, ui.fonts, .{ .face = ui.faces.body, .size = 14 }, 16, y + 5, ui.theme.text, words, null);
        y += row_height;
    }
    try ui.list.popClip();
    ui.scrollBar("bar", box, &s.list, all, .{});
}
```

[The list example](../../examples/list/main.zig) is the whole app.

## What it does

- **The wheel** glides `Scroll.notch` for each click, 60 logical pixels unless you say otherwise. More clicks add up.
  Turning round on the way loses nothing. Wheels that send parts of a click work too.
- **The touchpad** moves the content with the fingers, at once. Lifted while they move, the content rolls on from their
  speed and slows down. Fingers that lay still before throw nothing.
- **At an end** it stops. Nothing goes past it.
- A press in the area, the wheel, the bar or the next swipe stops what rolls. The press still counts as a click.
- **The bar** is dragged by its thumb, which doesn't jump when taken. A press beside the thumb brings it there. Escape
  puts it back.
- With reduced motion the wheel jumps and nothing rolls.
- At rest it asks for no frame: the app sleeps. At the slow end of a roll it wakes only for the next pixel.

## Order in a view

1. `Scroll.limit`, when you know how tall the content is. `scrollBar` says it as well, but only after the content.
2. `scrollArea`, which works out `offset` for this frame. What you draw before it shows the last frame's.
3. The content, in a clip of its own, `offset` higher.
4. `scrollBar`, over it.

Both take a `key` and a rectangle, take no room in the layout, and in a [flexible region](layout.md) belong into a
`custom`.

## Long lists

`Scroll.rows(height, count, room)` says which rows are in sight and where the first one starts. Build only those: a
list of a million costs what the window shows. Use its `top` rather than `offset`: an `f32` can't count single pixels
past 16 million, and `top` stays exact.

`offset` is always on a whole device pixel. So every row moves by the same, and `zui.run` moves the pixels it has
instead of drawing them again ([Drawing](drawing.md#scrolling)).

## Rows that change places

A file comes in, the list is sorted anew, a row goes away. Two things can go wrong then. A press came while the old picture
was on the screen, and the view works out its row from the new order: another file is opened. And the list jumps under
the reader's eyes.

<!-- snippet: examples/files/main.zig#files -->
```zig
fn rows(ui: *zui.Ui, s: *State, box: zui.draw.Rect) !void {
    const all = row_height * @as(f32, @floatFromInt(s.len));
    s.list.limit(all - box.h);
    ui.scrollArea("files", box, .{ .down = &s.list });
    const seen = s.list.rows(row_height, s.len, box.h);
    const files = s.files[seen.first..seen.end];
    try ui.list.pushClip(box);

    // Each row is known by its file, never by its place: a press belongs to what was under it on the screen.
    for (files, 0..) |f, i| {
        ui.scope(f.id);
        defer ui.end();
        const row = ui.handle("row", .{ .y = box.y + seen.top + row_height * @as(f32, @floatFromInt(i)), .w = box.w, .h = row_height });
        while (ui.dragged(row)) |d| if (d.phase == .grab) {
            s.picked = f.id; // the file, not the row
        };
    }
    for (files, 0..) |f, i| {
        const y = box.y + seen.top + row_height * @as(f32, @floatFromInt(i));
        try ui.list.element(f.id); // moved, it is only drawn again where it was and is
        if (s.picked == f.id) try ui.list.box(.{ .x = 8, .y = y, .w = box.w - 28, .h = row_height }, .{ .radius = 6, .fill = ui.theme.track.fill }, null);
        var buf: [32]u8 = undefined;
        const words = std.mem.print(&buf, "File {d}.txt", .{f.id}) catch unreachable; // 32 bytes hold it
        _ = try zui.text.render.addText(&ui.list, ui.fonts, .{ .face = ui.faces.body, .size = 14 }, 16, y + 5, ui.theme.text, words, null);
    }
    try ui.list.popClip();
    ui.scrollBar("bar", box, &s.list, all, .{});
}
```

- **Know a row by what it shows**, never by its number: `ui.scope(file.id)` around it, and the same id for
  what the app keeps as picked. A press is then given to the file that was under it on the screen. If that file is gone or out
  of sight by the next picture, nothing happens.
- **Say what came in above:** `list.shift(height)`, or less than 0 for what went away. The rows in sight don't move, also while
  the list glides. At the very start it does nothing, so new files show there.
- The [list example](../../examples/list/main.zig) works its row out from the pointer's place. That is only right because its
  lines never change places.

[The files example](../../examples/files/main.zig) is the whole app.

## From the keyboard and from code

| Call | What it does |
|---|---|
| `by(distance, at)` | glides on from where it is heading: Page Down |
| `to(place, at)` | glides there: Home and End |
| `show(top, bottom, room, at)` | the smallest glide that shows a row |
| `jump(place)` | is there at once: another folder |
| `shift(distance)` | goes on as it was, with so much more above |
| `stop(at)` | stops where it is |

`at` is when it happened: `ui.eventTime()`. With reduced motion a glide ends at once by itself.

## Sideways, and areas in areas

`.across` scrolls left and right, with or without `.down`. A wheel over an area that only goes sideways scrolls it too.

The topmost area under the pointer takes the wheel. It keeps the whole swipe, or all clicks that follow each other, also when a list
comes under the pointer on the way: a page that moves isn't stopped by what is on it. Half a second after the page came to rest and the
fingers were lifted or the wheel clicked last, what is under the pointer then is next; at once after a press, or when the pointer goes elsewhere.

**At the end of a list the page around it moves**, with the next swipe or, for the wheel, after half a second of rest. Never in the middle of a swipe, so nothing
jumps under the eyes of somebody who only wanted to reach the end. The same goes for a list that fits and has nothing to scroll, and for a text field with several lines. `.hands_on = false`
keeps it all in the area: use it for what you draw over a page and what doesn't belong to it. While one of zui's [menus](menus.md) is open the wheel is the menu's. A menu the app draws itself over an area
doesn't hide it from the wheel: give the area `.enabled = false` meanwhile.

## Testing

<!-- snippet: examples/list/main.zig#list-test -->
```zig
var h: Harness = undefined;
try h.init(testing.allocator, .{ .size = .{ 360, 480 } });
defer h.deinit();
var s: State = .{};
_ = try h.settle(view, &s);

h.move(100, 200);
h.wheel(3);
_ = try h.settle(view, &s);
try testing.expectEqual(@as(f32, 180), s.list.offset);

h.swipe(100); // the fingers move the list at once
_ = try h.settle(view, &s);
try testing.expectEqual(@as(f32, 280), s.list.offset);
```

`h.wheel`, `h.swipe` and `h.lift` act where the pointer is. `h.scrollArea(key)` returns a node with `.value` (how far)
and `.fraction` (0 to 1).

## Not yet

- Fingers put down on the touchpad don't stop what rolls before they move. Compositors say so in a protocol of its own.
- No dragging by touch screen.
- Arrow keys and Page Down do nothing by themselves: the app decides what they mean.
