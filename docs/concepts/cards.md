# Cards side by side

`zui.parts.grid` is for what people look through rather than read: the apps of a store, pictures, albums. As many cards stand in a row
as the window has room for, all equally wide. Your app keeps a `Grid`, and builds only the cards in sight.

<!-- snippet: examples/cards/main.zig#shelf -->
```zig
fn shelf(ui: *zui.Ui, s: *State, box: draw.Rect) void {
    // Square covers, with a line of words under each.
    parts.grid(ui, "albums", box, &s.shelf, .{ .count = s.len, .least = 130, .shape = 1, .high = 18 });
    defer ui.end();
    for (s.shelf.first..s.shelf.end) |i| { // only those in sight
        const album = s.found[i];
        const card = parts.card(ui, &s.shelf, i, album, .{ .kind = .plain, .pad = 8, .chosen = s.chosen == album });
        defer ui.end();
        if (card.clicked) s.chosen = album;

        cover(ui, album);
        ui.flex(.{ .w = .grow });
        defer ui.end();
        var buf: [32]u8 = undefined;
        ui.label("{s}", .{title(&buf, album)});
    }
}
```

[The cards example](../../examples/cards/main.zig) is the whole app.

![A shelf of albums, four in a row, with the keyboard on the second](../../tests/golden/example-cards-light-1x.png)

## What it does

- **The width decides.** A card is `least` wide or more, and the cards fill the row. When the window changes and another number of them
  fits, the card at the top stays at the top.
- **It scrolls** with the wheel, the touchpad and its bar. Ten thousand cards cost what the window shows.
- **The keyboard:** the grid is one stop for Tab. The arrows, Home, End, Page Up and Page Down go from card to card and bring it into
  sight, and Enter and Space click it. A click brings the keyboard there too.
- **A card is known by its key**, the third argument of `card`: the id of what it shows, never its place. When another one comes in
  before it, a click and the keyboard stay with it.

## The grid

| Option | |
|---|---|
| `count` | how many cards there are in all |
| `least` | as wide as a card is at least: 160 |
| `high` | how high it is |
| `shape` | how high it is for its width, besides `high`: 1 for a square picture, with `high` for the words under it |
| `gap`, `pad` | between the cards, and around them all |

`Grid.at` is the card the keyboard is on, `Grid.show(ui, i)` brings one into sight, and `Grid.place(i)` says where it is.

The grid takes a rectangle and not a place in the layout, as every [scroll area](scrolling.md). In a [flexible region](layout.md) it
goes into a `custom`; a card can't have a `flex` in it there.

## A card

`card` opens a column in the card's place. Put labels, a picture or a button in it, or a `flex` that fills it; what sticks out is cut
away. It returns whether it was `clicked`, and whether the pointer is over it or the keyboard on it.

| Option | |
|---|---|
| `kind` | `.normal` looks like a button, `.plain` has only the pointer's tint |
| `chosen` | it is tinted in the theme's colour |
| `enabled` | false: it can't be clicked |
| `pad`, `gap` | within the card |
| `radius` | its corners; null for the theme's |
| `name` | what tests find it by |

## The bricks under it

Where a grid isn't what you need, such as a board or a calendar, make it from the same ones:

| Brick | |
|---|---|
| `Ui.pressArea(key, rect, .{})` | something that is pressed as a button is, and that your app draws. `.shown` is for `ui.button.shade` |
| `Ui.keyArea(key, rect)` | something the keyboard can be on that isn't typed into: `Ui.typed` gives its arrows, Enter and Space |
| `Ui.columnAt(key, rect, .{})` | a column in a place of your own, with ids of its own. A `flex` in it can be as high as it is |

## Testing

<!-- snippet: examples/cards/main.zig#test -->
```zig
var h: Harness = undefined;
try h.init(testing.allocator, .{ .size = .{ 640, 480 } });
defer h.deinit();
var s: State = .init(testing.allocator);
defer s.deinit();
_ = try h.settle(view, &s);
try testing.expectEqual(4, s.shelf.columns());

h.tap(.tab, .{});
_ = h.typeText("paper hours");
_ = try h.settle(view, &s);
try testing.expectEqual(10, s.len);
h.tap(.tab, .{}); // to the shelf
h.tap(.down, .{});
h.tap(.enter, .{});
_ = try h.settle(view, &s);
try testing.expectEqual(s.found[4], s.chosen.?);
```
