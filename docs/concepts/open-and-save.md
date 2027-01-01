# Open and save

The desktop has a window for choosing files: KDE's in KDE, GNOME's in GNOME, with the places and bookmarks the person knows. zui asks
it to open in front of yours, and brings back what was chosen. Nothing waits meanwhile, and an app in a sandbox (Flatpak) gets to the
files that were chosen and to no others. `zig build examples`, then `./zig-out/bin/album`.

It is two calls in a view. One asks, the other has the answer, once, in a later build:

<!-- snippet: examples/album/main.zig#view -->
```zig
const pictures = [_]zui.ui.files.Type{
    .{ .name = "Pictures", .endings = &.{ "png", "jpg", "jpeg", "webp" } },
    .{ .name = "All files" },
};

/// The window: a row for each thing that can be chosen.
pub fn view(ui: *zui.Ui, s: *State) void {
    {
        ui.flex(.{ .w = .grow, .pad = 20, .lines = true });
        defer ui.end();
        // The window is open: the buttons wait for it.
        const free = !ui.choosing();
        var words: [600]u8 = undefined;
        {
            parts.setting(ui, "Pictures", .{ .note = switch (s.pictures.items.len) {
                0 => "None yet.",
                1 => s.pictures.items[0],
                else => |n| std.mem.print(&words, "{d}, the last one is {s}", .{ n, s.pictures.items[n - 1] }) catch "Many.",
            } });
            defer ui.end();
            if (ui.button("Add…", .{ .enabled = free })) ui.chooseFiles("add", .{ .what = .files, .title = "Add pictures", .types = &pictures });
        }
        {
            parts.setting(ui, "Folder for copies", .{ .note = s.folder orelse "Not chosen." });
            defer ui.end();
            if (ui.button("Choose…", .{ .enabled = free })) ui.chooseFiles("folder", .{ .what = .folder, .folder = s.folder orelse "" });
        }
        {
            parts.setting(ui, "List of the pictures", .{ .note = "As a text file." });
            defer ui.end();
            if (ui.button("Save as…", .{ .enabled = free and s.pictures.items.len > 0 })) ui.chooseFiles("save", .{ .what = .save, .name = "Album.txt" });
        }
    }
    _ = parts.toast(ui, &s.said);
    took(ui, s) catch s.said.say(ui, "That didn't work", .{});
}

/// Takes what was chosen, in every build, whether a button was pressed in it or not.
fn took(ui: *zui.Ui, s: *State) !void {
    for ([_][]const u8{ "add", "folder", "save" }, 0..) |key, i| switch (ui.chosenIn(key) orelse continue) {
        .files => |paths| switch (i) {
            0 => try s.add(paths),
            1 => {
                const own = try s.gpa.dupe(u8, paths[0]);
                if (s.folder) |old| s.gpa.free(old);
                s.folder = own;
            },
            else => {
                try s.save(paths[0]);
                s.said.say(ui, "Saved", .{});
            },
        },
        .none => {},
        .failed => s.said.say(ui, "This desktop has no window for files", .{}),
    };
}
```

- `chooseFiles(key, ask)` opens it. There is one at a time: while one is open another call does nothing. `ui.choosing()` says so, for
  the buttons.
- `chosenIn(key)` goes outside the `if` of the button: the answer comes seconds or minutes after the click. Ask in every build. If a build
  doesn't, because the view shows another page by then, the answer is dropped.
- **Copy the paths** if you keep them: they are good until the next build. They begin with "/".
- Words you give (`name`, `types`, …) are copied at once.

| `what` | The person chooses | `.files` has |
|---|---|---|
| `.file` | one file that is there | 1 path |
| `.files` | one or more | 1 or more |
| `.folder` | a folder | 1 path |
| `.save` | a name and a folder; the desktop asks before something is written over | 1 path |

Give a `title` that says what it is for: "Add pictures". Empty, it is "Open a file" or the like, in English. Leave `button` empty for the
desktop's own word, in the person's language.

## What to be ready for

- **Another kind of file.** `types` shortens the list, but a name can still be typed. Look at what is in the file, not at its name.
- **No ending.** For `.save` you get what was typed. Add ".png" yourself if it must be there, and look whether *that* file exists then:
  the desktop asked about the other name.
- **`.failed`.** A small desktop may have no such window. Say so, and give another way, such as a text field for the path.
- **A file that can't be read.** It may be gone by the time you open it, or belong to someone else. Say which one.
- Reading a big file in a view stops the window. Do it in a thread ([the loop](loop.md)).

## Testing it

In a test nothing opens. `h.asked` is what the window is to ask for, and `h.chooseFiles` is the person: with no paths they close it.

<!-- snippet: examples/album/main.zig#test -->
```zig
test "pictures are added, and the list of them is saved where the person says" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 520, 260 } });
    defer h.deinit();
    var s: State = .{ .gpa = testing.allocator, .io = testing.io };
    defer s.deinit();
    try h.calm(view, &s);

    try h.click("Add…");
    try h.calm(view, &s);
    try testing.expectEqualStrings("Pictures", h.asked.?.types[0].name);
    try h.chooseFiles(&.{ "/a/cat.png", "/a/dog.jpg" });
    try h.calm(view, &s);
    try testing.expectEqual(2, s.pictures.items.len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.path.joinZ(testing.allocator, &.{ path, "list.txt" });
    defer testing.allocator.free(file);
    try h.click("Save as…");
    try h.calm(view, &s);
    try h.chooseFiles(&.{file});
    try h.calm(view, &s);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/a/cat.png\n/a/dog.jpg", try tmp.dir.readFile(testing.io, "list.txt", &buf));
}
```

## With a loop of your own

`zui.run` has it built in. Otherwise keep a `run.FileWindow` beside your window and give it the environment. After the window has had its
messages call `update` before building, `serve` after each `endFrame`, and `wait` last. Without one, views get `.failed`.

`FileWindow` is made of bricks you can use without `ui`: `surface.Toplevel.exportHandle` gives a window a name that other programs can
put theirs in front of, and `dbus.choose.Choose` is one question to the desktop
([`org.freedesktop.portal.FileChooser`](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.FileChooser.html)).
It has its own connection to the session bus, only while the window is open. Closing it closes the window.
