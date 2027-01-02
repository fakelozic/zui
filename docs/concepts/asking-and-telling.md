# Asking and telling: dialogs, short messages, tabs, progress

What an app says to a person, and what it asks. `zig build examples`, then `./zig-out/bin/notes`: delete a note and take it back,
delete all of them, and start a backup.

| What happens | Use | Kind |
|---|---|---|
| something was done, and can be taken back | `zui.parts.toast` with "Undo" | ready part |
| something can't be taken back | `zui.parts.dialog` | ready part |
| something takes a while | `ui.progressBar` | brick |
| the window is to close, and something would be lost | `.may_close` in `zui.run` | |
| a window has a few pages | `ui.tabs` | brick |
| something of your own over the window | `ui.modal`, `ui.layer`, `Flex.surface` | bricks |

<!-- snippet: examples/notes/main.zig#view -->
```zig
const pages = [_]zui.ui.Choice{ .{ .label = "Notes" }, .{ .label = "Backup" } };

/// The window: its page, and over that what it says or asks.
pub fn view(ui: *zui.Ui, s: *State) void {
    {
        ui.flex(.{ .w = .grow, .pad = 20, .gap = 12 });
        defer ui.end();
        _ = ui.tabs("Pages", &s.page, &pages, .{});
        if (s.page == 0) notes(ui, s) else backup(ui, s);
    }
    // Last, as they lie over the page.
    if (parts.toast(ui, &s.said)) if (s.last) |i| {
        s.there[i] = true;
    };
    if (s.asking) switch (parts.dialog(ui, "Delete all notes?", .{
        .words = "They are deleted from this computer and from the backup. This can't be undone.",
        .yes = "Delete all",
        .loses = true,
    })) {
        .none => {},
        .no => s.asking = false,
        .yes => {
            s.there = @splat(false);
            s.asking = false;
            s.said.hide(ui);
        },
    };
    if (s.leaving) stopAndClose(ui, s);
}

fn notes(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .lines = true });
    for (names, 0..) |name, i| {
        if (!s.there[i]) continue;
        ui.scope(i);
        defer ui.end();
        parts.setting(ui, name, .{ .narrow = 0 });
        defer ui.end();
        // It can be taken back, so it isn't asked.
        if (ui.button("Delete", .{})) {
            s.there[i] = false;
            s.last = i;
            s.said.say(ui, "Note deleted", .{ .button = "Undo" });
        }
    }
    ui.end();
    const any = std.mem.findScalar(bool, &s.there, true) != null;
    if (ui.button("Delete all…", .{ .enabled = any })) s.asking = true;
}
```

## Do it, and let it be undone

Someone who is asked every time presses "Yes" without reading, also the one time it matters. So where something can be undone, do
it at once and offer that. `Toast` is the window's one message: `say` copies the words in, and `toast` shows them at the end of the view.

- It stays four seconds, or six with a button. While the pointer is on it or the keyboard is on its button it waits, and two
  seconds longer.
- The app sleeps meanwhile. It is woken once, when it is time to go.
- A new message takes the place of the old one. If what Undo would do is no longer possible, call `hide`.
- `toastWith` takes another look: how far from the edges, how wide and how high, its shadow, and how fast it comes and goes (`parts.ToastLook`).
- It is for what may be missed. What someone must know goes into the page, or into a dialog with one button (`.no = ""`).

## Ask only what can't be undone

`dialog` is there as long as the view calls it, and says once what was answered. Nothing behind it can be used.

| Option | What it is |
|---|---|
| `words` | what can't be seen from the title, such as that it is for good |
| `yes` | what the button does: "Delete all", not "OK" |
| `no` | "Cancel"; empty for a dialog that only tells |
| `loses` | something is lost for good: Enter and the accent are on Cancel |
| `width` | 360; in a narrow window it is as wide as there is room |
| `look` | its margins, gaps, corners, title and shadow, where they should be others than usual (`parts.DialogLook`) |

- **Enter** presses the button with the accent, **Escape** is Cancel, **Tab** goes between the two. After it the keyboard is back where it was.
- For 0.3 seconds it takes no press and no Enter: a double click on what opened it is no answer.
- The title is the whole question: "Delete 3 files?". People read the title and the buttons, and often nothing else.
- Buttons whose words are too long to stand side by side go one above the other.

## Before the window closes

With `.may_close` in `zui.run` a window asks the app first, whoever wants it closed: the desktop, the bar, or the view. Say no only while something would be lost.

<!-- snippet: examples/notes/main.zig#close -->
```zig
/// Not while a backup runs: `view` asks then, and closes the window itself.
fn mayClose(s: *State) bool {
    s.leaving = s.began != null;
    return !s.leaving;
}

fn stopAndClose(ui: *zui.Ui, s: *State) void {
    const over = if (seconds(ui, s)) |gone| gone >= 8 else true;
    switch (if (over) .yes else parts.dialog(ui, "Stop the backup?", .{ .words = "What was copied so far is kept.", .yes = "Stop and close", .no = "Go on" })) {
        .none => return,
        .no => {},
        .yes => {
            s.began = null;
            ui.askWindow(.close);
        },
    }
    s.leaving = false;
}
```

## How far something is

<!-- snippet: examples/notes/main.zig#backup -->
```zig
fn backup(ui: *zui.Ui, s: *State) void {
    const gone = seconds(ui, s) orelse {
        ui.paragraph("Last backup: yesterday.", .{});
        if (ui.button("Back up now", .{ .kind = .primary })) s.began = ui.eventTime();
        return;
    };
    if (gone < 2) {
        ui.label("Looking for what is new…", .{});
        return ui.progressBar("Backup", null, .{});
    }
    const done = @min((gone - 2) / 6, 1);
    if (done < 1) {
        ui.label("Copying: {d:.0}%", .{@floor(done * 100)});
        ui.request(.frame); // here the clock does the work; a real one asks for a frame when there is news
        return ui.progressBar("Backup", done, .{});
    }
    ui.label("All is backed up.", .{});
    if (ui.button("Back up again", .{})) s.began = ui.eventTime();
}
```

`ui.progressBar(name, done, .{})` takes 0 to 1, or null while nobody knows. Say beside it what is going on. Without a value it moves
and asks for every frame, so take it away when the work is done. With one it only draws when the value changes.

## Pages

`ui.tabs(name, &page, &choices, .{})` is a [segmented control](controls.md) in another look: each tab is as wide as its words, over a
thin line across the window. The keyboard, the queries and `Choice.enabled` are the same. Take tabs for the pages of a window, and a
segmented control for a setting. For more than about six, a list at the side is easier to read.

## Something of your own over the window

`ui.layer(key)` opens a column as big as the window, over all that was built before it. `ui.modal(key, .{})` is a layer that has the
window to itself. Both are called after the last `end` of the page, and closed with `ui.end()`.

```zig
if (s.renaming) {
    const m = ui.modal("rename", .{});
    defer ui.end();
    if (m.fresh) ui.focusOn("New name"); // once, when it comes
    if (m.left) s.renaming = false; // Escape
    ui.flex(.{ .w = .grow, .h = .grow, .align_x = .center, .align_y = .center, .surface = .{ .style = .{ .fill = ui.theme.shade } } });
    defer ui.end();
    ui.flex(.{ .pad = 20, .gap = 10, .surface = .{ .style = .{ .radius = 14, .fill = ui.theme.menu.colors.fill } } });
    defer ui.end();
    if (ui.textField("New name", &s.name, .{}).entered()) rename(s);
}
```

`src/parts/dialog.zig` is made like this, with nothing an app can't do. Copy it if yours has to be different.

An app with a loop of its own that takes keys from the seat still gets them while a modal is open: look at your own state there.
