# Search

Use `zui.find` when a person looks for something by its name: a setting, a city, a file in a folder.
Use [`Ui.textField`](text-field.md) for the line they type in, or `zui.Field` if your app draws that itself.

`zui.find` isn't for the text inside a document or for all the files of a disk.

## Finding names

`Question.init` takes what was typed. `score` says how well one thing fits: 0 is not at all, and more is
better.

<!-- snippet: src/text/docs_test.zig#find -->
```zig
/// The rows to show for what was typed, the best first. Gives back how many it put into `out`.
fn search(typed: []const u8, rows: []const Row, out: []usize) usize {
    const q: text.find.Question = .init(typed);
    var points: [100]u32 = undefined;
    const most = @min(out.len, points.len);
    // Mistakes are forgiven only when nothing fits without them.
    for ([_]bool{ false, true }) |slips| {
        var n: usize = 0;
        for (rows, 0..) |row, i| {
            const p = q.score(&.{ row.name, row.other_words }, .{ .slips = slips });
            if (p == 0) continue;
            // Behind those that fit better, or as well: equals keep the list's order.
            var at = n;
            while (at > 0 and points[at - 1] < p) at -= 1;
            if (at == most) continue;
            n = @min(n + 1, most);
            std.mem.copyBackwards(usize, out[at + 1 .. n], out[at .. n - 1]);
            std.mem.copyBackwards(u32, points[at + 1 .. n], points[at .. n - 1]);
            out[at] = i;
            points[at] = p;
        }
        if (n > 0) return n;
    }
    return 0;
}
```

What fits:

| Typed | Finds | Why |
| --- | --- | --- |
| `wifi`, `darkmode` | Wi-Fi, Dark mode | Signs and blanks don't count |
| `sao paulo`, `STRASSE` | São Paulo, Straße | Neither do accents and capitals |
| `size font` | Font size | The words come in any order |
| `paris france` | Paris, with "France" as another word | Each word may be in another field |
| `dnd` | Do not disturb | First letters |
| `アニメ` | 東京アニメ | Chinese, Japanese and Thai need no blanks between words |
| `blutooth`, `msg` | Bluetooth, Messages | Only with `.slips = true` |

- **The first field is the name.** The others are other words for the same thing, and count less. Good
  ones matter as much as the search: give "Panel position" the word "taskbar".
- **Ask for mistakes last.** Ask without `slips` first, and with it only when nothing fitted. Leave it out
  for long lists of files, where something is always one letter away.
- **A list with its own order** (the biggest city first) uses `.shorter = false`, so equals stay as they were.
  A list that only hides what doesn't fit uses `q.fits(fields)`; all fields count the same there.
- **`q.begins(name)`** says whether a name begins with what was typed, for a list of files that shows those first.
- **Nothing typed fits everything.** `q.empty()` says so, also when only signs were typed.

It needs no memory. The first 8 words and 128 letters of what was typed count, and the first 512 of a name.
On an i5-12400F, 5,000 names take about 1 ms.

## The line people type in

This is the line without looks, for an app that draws its own. [`Ui.textField`](text-field.md) is finished.

`zui.Field` holds the words, the caret and what is selected. The caret goes by whole letters: a family emoji
or a letter with its accent is one step, and one Backspace.

<!-- snippet: src/text/docs_test.zig#field -->
```zig
const SearchBox = struct {
    field: text.Field = .{},
    open: bool = true,

    fn commit(b: *SearchBox, gpa: std.mem.Allocator, words: []const u8) void {
        b.field.put(gpa, words); // in place of what is selected
    }
    fn paste(b: *SearchBox, gpa: std.mem.Allocator, words: []const u8) void {
        b.field.paste(gpa, words); // as one line
    }
    /// The first Escape empties the box, the second closes it.
    fn escape(b: *SearchBox, gpa: std.mem.Allocator) void {
        if (b.field.text().len > 0) b.field.set(gpa, "", 0) else b.open = false;
    }
};
```

- **Keys**: `zui.runner.fieldKey(&field, gpa, &key)` knows the arrows, Home, End, Backspace and Delete, with Shift
  to select and Ctrl for words, and Ctrl+A, Ctrl+Z and Ctrl+Shift+Z. It returns false for a key that is the app's:
  Enter, Escape, Up, Down, Ctrl+C, Ctrl+V.
- **Searching again**: `field.changes` goes up when the words change, not when only the caret moves.
- **Drawing**: draw `field.text()`, a mark behind `field.range()` and a line at `field.caret`. All are in bytes, so
  measure `text()[0..caret]`.
- **The pointer**: `field.place(at, false)` puts the caret at a byte, `true` selects up to it. `zui.text.caret.near`
  says which byte is nearest to a point, and `field.wordAt` which word a double click picks.
- **Copying**: `field.picked()` is what is selected. To cut, `erase` it afterwards.
- **`set`** starts anew, with the first bytes selected: a file's name without its ending, to rename it.

Typing and pasting stop at 1,000 bytes. Input methods for Chinese and Japanese aren't supported
yet. For text that runs from right to left, `zui.text.caret.Stops` says where the caret is and `Marks` what to mark.
