# Text fields

`Ui.textField` is one line people type in, and [`Ui.textArea`](#several-lines) has several. It does what they expect of one on any Linux desktop: picking words with the
pointer, the clipboard, undo, and long text that moves along. Your app keeps the words in a `TextField`.

<!-- snippet: examples/form/main.zig#form -->
```zig
/// What the app keeps: the line, the note, and the city taken last.
pub const State = struct {
    gpa: std.mem.Allocator,
    city: zui.ui.TextField = .{},
    note: zui.ui.TextArea = .{},
    taken: ?[]const u8 = null,

    /// Gives their memory back.
    pub fn deinit(s: *State) void {
        s.city.deinit(s.gpa);
        s.note.deinit(s.gpa);
    }
};

/// The line, what it finds, and the note.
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

    _ = ui.textArea("Note", &s.note, .{ .hint = "A note, as long as you like", .width = .grow, .rows = 3, .most_rows = 6 });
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

**The middle button** pastes what was picked last, in any app, where it is pressed, and leaves the clipboard as it is. What is picked
in a field is handed on for the other apps once the button or Shift is let go; a password never is. The desktop says whether the
person wants this: KDE and GNOME have a switch for it. `.middle_paste` in `zui.run` decides it for one app.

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
| `secret` | `.{}`: for a [password](#passwords) |

The first argument is the field's name. It isn't drawn: put a `label` above it, or give it a `hint`.

**Your own look.** Start from the theme's and change what you like:

```zig
var look: zui.ui.text_field.Look = .of(ui.theme);
look.radius = 5;
_ = ui.textField("Name", &s.name, .{ .look = look });
```

A `Look` with a transparent `fill` and no `edge` draws only the words, what is picked and the caret. With
`ui.textFieldAt(name, rect, &s.name, options)` they go into a place of your own.

## Several lines

`Ui.textArea` is for a note, a message or a comment. Your app keeps the words in a `TextArea`, and a line ends with `\n`.

```zig
_ = ui.textArea("Note", &s.note, .{ .rows = 3, .most_rows = 8, .width = .grow });
```

It does all that a text field does, and:

| With | It does |
|---|---|
| Enter | begins a new line; with Ctrl it is the app's |
| Up and Down | go by lines as they are seen, and keep to their place across |
| Page Up and Page Down | go by what is in sight |
| Home and End | go to the ends of the line, with Ctrl to those of everything |
| A third click | picks the line up to its break; a drag from it goes on by lines |
| The wheel, the touchpad, the bar | look elsewhere; writing brings the caret back |

Long lines go on below, broken between words, and nothing is added to the words for it. What is pasted keeps its lines; a tab in it
becomes four blanks. Tab goes on to the next control, as everywhere.

| Option | |
|---|---|
| `rows` | how many lines it has room for: 4 |
| `most_rows` | it grows up to so many as more is written, and scrolls beyond |
| `height` | `.grow` fills what is left of a page, in a `flex` |
| `enter` | `.app` for a chat: Enter sends (`entered()`), and with Shift it begins a new line |

`hint`, `autofocus`, `enabled`, `width`, `style`, `pad`, `look` and `key` are those of a text field. `textAreaAt` puts it into a place of
your own.

**It isn't an editor.** All is in one style, there are no line numbers, and 64 KB is the most that can be written. An editor draws
its own text.

## Passwords

With `.secret = .{}` the field shows dots. The eye at its end shows the letters, for the pointer and with Tab and Space.

<!-- snippet: examples/login/main.zig#login -->
```zig
/// What the app keeps.
pub const State = struct {
    gpa: std.mem.Allocator,
    name: zui.ui.TextField = .{},
    password: zui.ui.TextField = .{},
    answer: enum { none, wrong, right } = .none,

    /// Gives the lines' memory back; the password's is wiped.
    pub fn deinit(s: *State) void {
        s.name.deinit(s.gpa);
        s.password.deinit(s.gpa);
    }
};

/// The two lines and the button.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 10 });
    defer ui.end();
    _ = ui.textField("Name", &s.name, .{ .hint = "Name", .width = .grow });
    const password = ui.textField("Password", &s.password, .{ .secret = .{}, .hint = "Password", .width = .grow });
    if (password.changed) s.answer = .none;
    if (ui.button("Log in", .{ .kind = .primary }) or password.entered()) {
        s.answer = if (std.mem.eql(u8, s.password.text(), "zui")) .right else .wrong;
        // Nobody needs it any longer.
        if (s.answer == .right) s.password.set(s.gpa, "");
    }
    switch (s.answer) {
        .none => {},
        .wrong => ui.label("Wrong password", .{}),
        .right => ui.label("Welcome", .{}),
    }
}
```

- The letters are dots again after Enter, and when typing goes elsewhere. A press on the eye changes neither the words nor
  where typing goes.
- Nothing is copied or cut out of it. Pasting works.
- While Caps Lock is on, a sign stands before the eye, and an empty field says it in words.
- It doesn't tell where a word ends: Ctrl with an arrow goes to the end, and a double click picks everything.
- **The words never reach the disk.** They are in memory that stays out of the swap and of crash dumps, and which a child process
  doesn't get. Every change wipes what was there before, and nothing is kept to undo. `set(gpa, "")` wipes all of it, and so does
  `deinit`. Use `text()` right where you need it, and don't copy it.
- While the letters are shown they are also in the picture and in what it is drawn from. A single letter may stay in the
  keyboard's memory until the next one. What was pasted is wiped on its way, but the clipboard of the desktop still has it.

`.secret = .{ .show = "Passwort zeigen", ... }` has the words for another language.

An app that draws its own line calls `hide` on its `zui.Field`. An app with its own loop hands on Caps Lock: `runner.translate`
does.

## An app with its own loop

`zui.run` connects the field to the desktop. An app that has a `Ui` in a loop of its own does the same with these:

1. Give the `Ui` the seat's events (`runner.translate`) and what the seat commits as typed (`Ui.inputText`).
2. Keep a `runner.FieldClipboard`. It has `handle`, `update`, `serve` and `wait`, for the four places in the loop.
3. Call `Ui.setMiddlePaste` with what the desktop says (`dbus.look.Look.middle_paste`), when it changes.
4. Show a caret as the pointer while `Ui.overText()`: `seat.setCursor(.text)`.

An app without a `Ui` uses [`zui.Field`](find.md#the-line-people-type-in), the line alone. `zui.text.caret` says where
the letters are in it, for a click.

## Testing

<!-- snippet: examples/form/main.zig#form-test -->
```zig
var h: Harness = undefined;
try h.init(testing.allocator, .{ .size = .{ 360, 380 } });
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
`h.setPicked` and `h.middleClick` do the same for the middle button, and `h.picked_words` is what it would paste.

## Not yet

- Typing Chinese, Japanese and Korean: that needs an input method (`text-input-v3`).
- Text that runs from the right starts at the field's left edge all the same.
- Password fields, and text of several lines.
