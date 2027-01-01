# Text fields

`Ui.textField` is one line people type in. It does what they expect of one on any Linux desktop: picking words with the
pointer, the clipboard, undo, and long text that moves along. Your app keeps the words in a `TextField`.

<!-- snippet: examples/form/main.zig#form -->
```zig
/// What the app keeps: the two lines, and the city taken last.
pub const State = struct {
    gpa: std.mem.Allocator,
    city: zui.ui.TextField = .{},
    note: zui.ui.TextField = .{},
    taken: ?[]const u8 = null,

    /// Gives the lines' memory back.
    pub fn deinit(s: *State) void {
        s.city.deinit(s.gpa);
        s.note.deinit(s.gpa);
    }
};

/// The two lines, and what the first one finds.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 10 });
    defer ui.end();
    const city = ui.textField("City", &s.city, .{ .hint = "Search a city", .autofocus = true, .width = .grow });

    const question: zui.find.Question = .init(s.city.text());
    var shown: usize = 0;
    for (cities) |name| {
        if (!question.fits(&.{name})) continue;
        if (shown == 0 and city.entered()) s.taken = name;
        if (shown < 4) ui.label("{s}", .{name});
        shown += 1;
    }
    if (shown == 0) ui.label("No city like that", .{});
    if (city.pressed(.escape)) s.city.set(s.gpa, "");

    _ = ui.textField("Note", &s.note, .{ .hint = "A note, as long as you like", .width = .grow });
    if (s.taken) |name| ui.label("Taken: {s}", .{name});
}
```

[The form example](../../examples/form/main.zig) is the whole app. Two things are easy to forget:

- `zui.run` needs `.text = true`. Without it nothing can be typed, and there is no clipboard.
- `deinit` takes the allocator of the `Ui`: `init.gpa` with `zui.run`.

## What the person can do

| With | It does |
|---|---|
| A click | the caret goes between the two nearest letters |
| A drag, or Shift and a click | picks from there to here |
| A double click | picks a word; a drag from it goes on by whole words |
| A third click, Ctrl+A | picks everything |
| The pointer held beyond an end | the text comes along, faster the further away it is |
| Tab | comes to the field, everything picked, and goes on to the next |
| Arrows, Home, End | move; with Ctrl by words, with Shift they pick |
| Backspace, Delete | take away a letter, with Ctrl a word |
| Ctrl+C, X, V | copy, cut, paste; Ctrl+Insert, Shift+Delete and Shift+Insert too |
| Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y | undo and redo |

The letters of the shortcuts go by the person's keyboard layout. What is pasted becomes one line, of 1000 bytes at most.

A letter is what people see as one: an emoji or an accent is never cut in two. The caret stays in sight, and a field
nobody types in shows its start. The caret doesn't blink, so an app nobody uses sleeps.

## What it tells the app

`textField` returns a `Said` for this build:

- `changed`: the words are others now.
- `focused`: typing goes there.
- `key`: a key the field has no use for, such as Enter, Escape, Up or Down. `entered()` and `pressed(.escape)` ask for
  one that was pressed and not held. One comes at a time: what was typed after Enter waits for the next build, so the app sees
  the words as they were at Enter.

Change the words yourself with `TextField.set`. For a name with only a part picked, use `field.set` with the number
of bytes: `s.name.field.set(gpa, "trip.jpg", 4)`.

## Options

| Option | |
|---|---|
| `hint` | words shown while it is empty |
| `autofocus` | typing goes there as soon as it appears |
| `enabled` | false: faded, and nothing changes the words |
| `width` | `.fit` (`Theme.field_width`, less where there is no room), `.grow`, `.fixed(300)` |
| `style`, `pad` | the font and size of the words, and the space beside them |
| `look` | colours, edge and corners |
| `key` | its id, when two fields have the same name |

The first argument is the field's name. It isn't drawn: put a `label` above it, or give it a `hint`.

**Your own look.** Start from the theme's and change what you like:

```zig
var look: zui.ui.text_field.Look = .of(ui.theme);
look.radius = 5;
_ = ui.textField("Name", &s.name, .{ .look = look });
```

A `Look` with a transparent `fill` and no `edge` draws only the words, what is picked and the caret. With
`ui.textFieldAt(name, rect, &s.name, options)` they go into a place of your own.

## An app with its own loop

`zui.run` connects the field to the desktop. An app that has a `Ui` in a loop of its own does the same with these:

1. Give the `Ui` the seat's events (`runner.translate`) and what the seat commits as typed (`Ui.inputText`).
2. Keep a `runner.FieldClipboard`. It has `handle`, `update`, `serve` and `wait`, for the four places in the loop.
3. Show a caret as the pointer while `Ui.overText()`: `seat.setCursor(.text)`.

An app without a `Ui` uses [`zui.Field`](find.md#the-line-people-type-in), the line alone. `zui.text.caret` says where
the letters are in it, for a click.

## Testing

<!-- snippet: examples/form/main.zig#form-test -->
```zig
var h: Harness = undefined;
try h.init(testing.allocator, .{ .size = .{ 360, 280 } });
defer h.deinit();
var s: State = .{ .gpa = testing.allocator };
defer s.deinit();
_ = try h.settle(view, &s);

_ = h.typeText("sao"); // it has the keys from the start
h.tap(.enter, .{});
_ = try h.settle(view, &s);
try testing.expectEqualStrings("São Paulo", s.taken.?);

h.tap(.select_all, .{ .ctrl = true });
h.tap(.copy, .{ .ctrl = true });
_ = try h.settle(view, &s);
h.clickNode(try h.textTarget("Note"));
h.tap(.paste, .{ .ctrl = true });
_ = try h.settle(view, &s);
try testing.expectEqualStrings("sao", s.note.text());
```

`h.typeText` types, `h.tap(.copy, …)` and the others are the shortcuts, and `h.hold(.{ .shift = true })` holds Shift for
a click. `h.clipboard` is the clipboard; `h.setClipboard` puts something there, as another app would.

## Not yet

- Typing Chinese, Japanese and Korean: that needs an input method (`text-input-v3`).
- Text that runs from the right starts at the field's left edge all the same.
- Pasting with the middle button.
- Password fields, and text of several lines.
