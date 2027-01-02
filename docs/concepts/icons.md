# Icons

`zui.icon.Icons` holds the icons of an app: it finds each one, paints it once for the size it is shown at, and keeps it. There are
three kinds: small symbols that come with zui, icons the app brings with it, and icons of the theme the person chose for the desktop.

`zig build examples`, then `./zig-out/bin/icons`.

<!-- snippet: examples/icons/main.zig#state -->
```zig
/// What the app keeps: its icons, each painted once.
pub const State = struct {
    icons: zui.icon.Icons,
    likes: bool = false,
};
```

Start it with `.init(gpa, .of(init.minimal.environ), .{})`. It reads nothing until the first icon of a theme is asked for. **Ask for an icon in every frame**;
when it is there already, that is one look into a table. Ask for it in pixels of the screen: `ui.px(24)` is 24 on a usual
screen and 36 at 150 %. A picture that is as large as it is shown is never blurred.

## Small symbols

<!-- snippet: examples/icons/main.zig#symbols -->
```zig
/// Small symbols: in a button, and alone in any colour.
fn symbols(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 8, .align_y = .center });
    defer ui.end();
    const small = ui.px(16);
    _ = ui.button("Save", .{ .kind = .primary, .symbol = s.icons.symbol(.download, small) });
    // Only the symbol. Its name is for tests, and for who can't see it.
    _ = ui.button("Settings", .{ .symbol = s.icons.symbol(.gear, small), .shows = "" });
    const star: zui.icon.Symbol = if (s.likes) .star_on else .star;
    if (ui.button("Like", .{ .kind = .plain, .symbol = s.icons.symbol(star, small), .shows = "" })) s.likes = !s.likes;
    if (s.icons.symbol(.info, small)) |image| ui.image(image, .{ .ink = ui.theme.dim });
    ui.label("Saved a minute ago", .{});
}
```

[`zui.icon.Symbol`](../../src/icon/symbol.zig) has 62 of them, all of one kind. They are meant for 14 to 32 pixels. A symbol is painted once, in
black, and takes its colour when it is drawn. So it can fade with the button it is in, and that costs nothing more.

They have no style of their own, like a font without serifs. A desktop or an app with a look of its own brings its own.

## Icons the app brings

<!-- snippet: examples/icons/main.zig#own -->
```zig
/// An icon the app brings with it, at five sizes.
fn app(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 12, .align_y = .end });
    defer ui.end();
    for ([_]f32{ 16, 24, 32, 48, 96 }) |size| {
        if (s.icons.own("brick", brick, ui.px(size), .{})) |image| ui.image(image, .{});
    }
}
```

Any SVG works, also one with gradients, masks, blurs and pictures in it. Only text in an SVG is left out: turn it into outlines first.

## Icons of the theme

<!-- snippet: examples/icons/main.zig#theme -->
```zig
/// Icons of the theme the person chose for the desktop. Not every theme has every name.
fn fromTheme(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .dir = .row, .gap = 12 });
    defer ui.end();
    for ([_][]const u8{ "folder-music", "folder-pictures", "folder-download" }) |name| {
        if (s.icons.get(&.{ name, "folder" }, ui.px(48), .{})) |image| ui.image(image, .{});
    }
}
```

The names are those of the [freedesktop icon naming specification](https://specifications.freedesktop.org/icon-naming-spec/latest/). Give more
than one, the exact one first. The theme comes from the settings of GNOME or KDE and then from what is installed; `.{ .theme = "Breeze" }` sets
one. When the theme changes, call `forget` between two frames.

For a small symbol out of a theme, say `.{ .symbol = true }`: then the drawing made for that size is taken, where otherwise the largest is. An icon that leaves
its colour open gets `.paint = .{ .color = … }`, or with `.ink` all of it gets one colour.

## Why they are sharp

An icon drawn for 64 pixels and shown at 24 has its edges between the pixels, and each such edge is a grey line. So before zui paints
an icon of up to 256 pixels, it looks for the long straight edges and moves each to the nearest line between two pixels, never by more than about one
pixel. Lines that were as thick as each other stay so, circles stay round, and what was the same on both sides stays so too. `.paint = .{ .sharp = false }` turns it
off, for a drawing that has to lie exactly where it was.

Three squares that don't fit onto whole pixels are not solved by this: one gap between them is then a pixel wider.

## What it costs

On an i5-12400F, safe build, 2 January 2027, in milliseconds (lower is better; a screen with 120 pictures a second has 8.3 for each picture). "Usual" is the middle of the icons tried:

| What | Ember (RyOS's) | breeze-dark (KDE's) | Adwaita (GNOME's) |
|---|---:|---:|---:|
| The first icon, which reads the theme | 1.3 to 3.9 | 0.9 to 1.7 | 0.7 to 0.9 |
| Find a name in it | 0.02 | 0.2 | 0.2 |
| Find one that is only in the very last folder (`firefox`) | 0.25 | 3.7 | 3.7 |
| Read and paint 16 pixels: usual, most | 0.04, 0.19 | 0.10, 0.67 | 0.14, 0.33 |
| 48 pixels | 0.14, 0.31 | 0.16, 0.45 | 0.21, 0.63 |
| 128 pixels | 0.45, 0.98 | 0.53, 1.15 | 0.65, 3.4 |

Just after the computer was started the first icon takes longer, as the files aren't in memory yet.

For hundreds at once, such as all installed apps, give a thread of your own its own `Icons`, and show each as it comes.

A file isn't trusted, because somebody else made it. What is broken in it is left out. And each picture has a budget of work: a file that wants more, as one
made to do harm does, is no icon (`error.TooMuch`). It is refused after 0.25 s at the longest up to 64 pixels, and after 3 s at 512. The dearest of 5,288 real icons needs half of it.
