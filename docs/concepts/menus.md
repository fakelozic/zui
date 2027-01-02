# Menus and tips

A menu is a window of its own. So it goes past the edge of the window it belongs to, and the desktop turns or moves it
where the screen ends. The same is true of a tip: the words that come when the pointer rests on something.

<!-- snippet: examples/menus/main.zig#view -->
```zig
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    const with = [_]Item{ row("Text Editor", .open_text), row("Picture viewer", .open_picture) };
    const sizes = [_]Item{ row("Small", .small), row("Large", .large) };
    var sorts = [_]Item{ row("Name", .name), row("Date", .date), row("Size", .size), .line, .{ .words = "Icons", .items = &sizes } };
    for (sorts[0..3]) |*i| i.chosen = i.id == @backingInt(s.sort);
    const items = [_]Item{
        .{ .words = "Open", .hint = "Enter", .symbol = folder, .id = @backingInt(Do.open) },
        .{ .words = "Open with", .items = &with },
        .line,
        .{ .words = "Copy", .hint = "Ctrl+C", .symbol = sheets, .id = @backingInt(Do.copy) },
        .{ .words = "Cut", .hint = "Ctrl+X", .enabled = false, .id = @backingInt(Do.cut) },
        .{ .words = "Sort by", .items = &sorts },
        .line,
        .{ .words = "Delete", .hint = "Del", .symbol = cross, .id = @backingInt(Do.delete) },
    };

    ui.column(.{ .pad = 16, .gap = 12 });
    ui.row(.{ .gap = 8 });
    if (ui.menuButton("File", &items, .{})) |id| s.do(id);
    ui.tip("Everything one does with a file");
    if (ui.menuButton("Sort", &sorts, .{})) |id| s.do(id);
    ui.tip("The order of the list");
    if (ui.button("Again", .{ .enabled = s.last != null })) s.count += 1;
    ui.tip("Do the last thing once more");
    ui.end();
    ui.label("Picked: {s}", .{if (s.last) |l| @tagName(l) else "nothing"});
    ui.label("{d} times. Try the right button too.", .{s.count});
    ui.end();

    const page: draw.Rect = .{ .w = @floatFromInt(ui.info.size[0]), .h = @floatFromInt(ui.info.size[1]) };
    if (ui.contextMenu("page", page, &items)) |id| s.do(id);
}
```

[The menus example](../../examples/menus/main.zig) is the whole app. With `zui.run` there is nothing else to do.

## The calls

| Call | What it does |
|---|---|
| `ui.menuButton(words, items, options)` | a button that opens a menu below it when it is pressed; `.arrow = true` gives it a small arrow |
| `zui.parts.dropdown(ui, name, &index, choices, options)` | one of several, chosen from a menu: see [A settings page](settings-page.md#a-choice-from-a-menu) |
| `ui.contextMenu(key, rect, items)` | opens one where the right button is pressed in `rect` |
| `ui.menuArea(key, rect)` | says where the right button was pressed, for a menu that depends on what is there |
| `ui.openMenu(key, at, items)` | opens one from code, below a rectangle or at a point |
| `ui.pickedIn(key)` | what was picked in the menu that `openMenu` opened |
| `ui.menuOpen(key)` | whether that menu is open |
| `ui.tip(words)` | a tip for the widget made just before |

`menuButton`, `contextMenu` and `pickedIn` give the `id` of the row that was picked, once, and null otherwise.

A menu keeps a copy of its items. The view may build them anew each time, and they may change while the menu is open:
that shows the next time it opens.

## What a row can have

| Field | What it is |
|---|---|
| `words` | what it says; too long for the widest menu, it ends in "…" |
| `id` | what the app gets |
| `hint` | its shortcut, at the right end. Only shown: the app sees to the keys |
| `symbol` | a small picture the app draws |
| `enabled` | false makes it pale, and it can't be picked |
| `chosen` | it is what is on now: a short line in the accent colour in front of it |
| `items` | a menu of its own, which opens beside it, up to six deep |

`Item.line` is a thin line between two groups, and `Item.heading("Sort by")` quiet words over one.

A symbol is a function that draws into a box, in the colours it is given:

<!-- snippet: examples/menus/main.zig#symbol -->
```zig
/// A symbol from a path as an SVG has it, on a field of 24.
fn symbol(comptime d: []const u8) zui.ui.menu.Symbol {
    return .{ .paint = struct {
        fn paint(_: ?*const anyopaque, list: *draw.List, box: draw.Rect, inks: zui.ui.menu.Inks) error{OutOfMemory}!void {
            try list.svg(box, .{ 24, 24 }, d, .{ .stroke = inks.line, .stroke_width = 1, .sharp = 1 });
        }
    }.paint };
}
```

## How it answers

- **The pointer.** The row under it is lit. A row with a menu of its own opens it after 0.1 s, or at once when pressed. On
  the way over to that menu the pointer may cross other rows. A menu can also be used in one go: press, drag to a row, let go.
- **The keys.** Up, Down, Home and End move, Enter and Space pick, Right and Left go into a row's menu and out of it, Escape
  goes back. With `.text = true` the first letters of a row go to it.
- **Elsewhere.** A press outside closes the menu and does nothing else. One of the right button opens the next menu there.
- **The window behind** gets no pointer and no keys while a menu is open.
- **Too long for the screen**, a menu is as high as there is room, and scrolls.
- **A tip** comes when the pointer has rested for half a second, and sooner when another tip was there a moment ago. It
  goes when the pointer leaves or something is pressed. It takes no clicks and no keys.

## How it moves

A menu grows out of its button or its row in 0.15 s (`open_ns`), and a row's menu goes back into the row in 0.09 s (`close_ns`).
It is there from the first picture, and takes the pointer and the keys from the first moment. With reduced motion, or 0, it is
there at once. A whole menu that closes is gone at once; some desktops fade it out themselves (KDE's does).

## Look

`Theme.menu.join` says how a menu and the one that opened from it belong together:

- **`.joined`**, the default: one shape, with a curve where their edges meet. The curve is the menus' own corner, turned inside
  out. It needs a `fill` that isn't see-through. A menu that had to turn back over the one before it is drawn as `.apart`.
- **`.apart`**: two menus that touch. The lit row runs into the one it opened.

```zig
theme.menu.join = .apart;
```

Each menu is a window of its own in both. The second one draws the curves, in the room it has for its shadow.

`Theme.menu` has the colours, the corners, the height of a row and the shadow. Its default is for a dark theme: **an app
with a light theme of its own sets `menu.colors` too**. `Theme.tip` has the corners of a tip and the space beside its words. `Theme.faults` tells when the words can't be read on it.

## What it costs

A closed menu costs nothing: no window and no memory. An open one has its own buffers, which are freed when it closes.
The example on three private desktops that drew with the graphics card (2027-01-01; KWin and Mutter at 1280 × 800,
ryo-cage at 2560 × 1440):

| | KWin 6.8.4 | Mutter 51.1 | ryo-cage |
|---|---|---|---|
| From the press until it is drawn | 0.4–1.7 ms | 1.6–12 ms | 1.4–3.3 ms |
| From the press until it is on the screen | 4–12 ms | 10–17 ms | 9–12 ms |

On KWin a press came once while a picture of the window was still on its way: 12.6 ms and 28.8 ms then.

A menu takes 150 to 260 kB of the app's memory while it is open. An app's program is about 90 kB larger with all of this. While
a menu grows, each picture takes about 0.3 ms of work at 200 % (2 January 2027): 18 pictures at 120 Hz, none of them late.

## In an app with its own loop

`zui.runner.Popups` shows what the `Ui` wants open. It needs four calls, which its own page of
[the code](../../src/run/popups.zig) shows in order: `handle`, `feed`, `update` and `show`. An app that draws without a
`Ui` opens a menu with `Popups.open` and asks `takeResult`.

Below that is `surface.Popup`, a plain window that belongs to another: see [Surfaces](surfaces.md#popups).

## Testing

`Harness.pick` picks a row by its words, also one that opens a menu, and `Harness.endMenu` closes what is open:

<!-- snippet: examples/menus/main.zig#test -->
```zig
test "a menu's row does what it says, also from the right button" {
    var state: State = .{};
    var h: zui.ui.testing.Harness = undefined;
    try h.init(std.testing.allocator, .{ .size = .{ 340, 180 } });
    defer h.deinit();
    _ = try h.settle(view, &state);

    try h.click("File");
    _ = try h.settle(view, &state);
    try h.pick("Sort by");
    try h.pick("Date");
    _ = try h.settle(view, &state);
    try std.testing.expectEqual(Do.date, state.sort);
```

## Not yet

- The Menu key and Shift+F10 don't open a `contextMenu`.
- A menu bar, where the pointer goes from one open menu to the next.
- Screen readers: zui tells them nothing yet, of menus or anything else.
