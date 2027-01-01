# The engine and the UI part

zui has two halves. They are in one repository and one build, and each can be used, measured and repaired by itself.

| | The engine | The UI part |
|---|---|---|
| Layers | `draw`, `text`, `icon`, `gpu` | `ui`, `parts`, `motion` |
| Its question | How does this look, pixel for pixel? | What is where, and what happens when it is clicked? |
| It knows | boxes, letters, pictures, colours, which part of the picture changed | buttons, rows, the keyboard, menus, springs |
| It doesn't know | that there are buttons, or a window | how a letter or a round corner is painted |

`text` also has what a text field needs without showing one: the caret, editing, undo and search by name. They draw nothing, and what an app doesn't use isn't
in its program.

`surface`, `input` and `run` are neither: they bring the picture to the window, and the mouse and keys from it.

## Where they meet

In two places, and nowhere else:

1. **The draw list.** The UI part writes down what is to be seen: "a box here, these words there". The engine reads it and paints.
2. **Measuring.** To place a button, the UI part has to know how wide its words are. It asks the engine (`text.measure`, `text.wrap`).

The UI part uses the engine, never the other way round. The build holds it: an `@import("ui")` in `draw` or `text` doesn't compile.

## The engine alone

An app can take the engine and leave the rest. This is all it needs in `build.zig`:

```zig
const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("draw", zui.module("draw"));
exe.root_module.addImport("text", zui.module("text"));
```

[`examples/poster`](../../examples/poster/main.zig) makes a picture with words in it and gives it back as a PNG file. There is no
window and no widget:

<!-- snippet: examples/poster/main.zig#poster -->
```zig
pub fn poster(gpa: std.mem.Allocator, words: []const u8, scale: draw.Scale) ![]u8 {
    var fonts: text.Fonts = .{};
    const face = try fonts.add(@embedFile("font"));
    var glyphs: text.GlyphCache = try .init(gpa, .{});
    defer glyphs.deinit();
    var letters: text.Renderer = .{ .fonts = &fonts, .cache = &glyphs };

    // What is to be drawn, in logical pixels.
    var list: draw.List = .init(gpa);
    defer list.deinit();
    try list.box(.{ .x = 24, .y = 24, .w = wide - 48, .h = high - 48 }, .{ .radius = 20, .fill = .hex(0x262a33) }, .{ .dy = 8, .blur = 24, .color = .hexAlpha(0x000000, 0.5) });
    const style: text.Style = .{ .face = face, .size = 40 };
    var lines: [most_lines][]const u8 = undefined;
    const count = text.wrap(&fonts, style, words, wide - 2 * margin, &lines);
    const step = fonts.get(face).lineHeight(style.size);
    var top = (high - step * @as(f32, @floatFromInt(count))) / 2;
    for (lines[0..count]) |line| {
        _ = try text.addText(&list, &fonts, style, margin, top, .hex(0xf2f4f8), line, wide - 2 * margin);
        top += step;
    }

    // And the pixels of it.
    const size = scale.bufferSize(wide, high);
    const pixels = try gpa.alloc(u32, @as(usize, size[0]) * size[1]);
    defer gpa.free(pixels);
    var canvas: draw.Canvas = .init(pixels, size[0], size[1], .xrgb8888, scale);
    draw.replayAll(&canvas, &list, .{ .background = .hex(0x15171c), .text = letters.textRenderer() });
    return draw.png.of(gpa, &canvas);
}
```

The list and the cache of letters can be kept for the next picture: then painting needs no new memory. In a window,
`draw.replay` paints only the parts that changed ([drawing](drawing.md)). The examples `probe` and `strips` have a window and draw it with the
engine, without `Ui`.

## A fault belongs to the half where it starts

What is seen in a button may come from the engine, and then every button, list and app has it. So first find the half:

| Ask | If yes |
|---|---|
| Is it still wrong in a picture made with the engine alone, as above? | The engine |
| Is the draw list already wrong: the wrong place, size, words or order? | The UI part |
| Are list and picture right, and the window wrong or late? | `surface`, `input` or `run` |

It is repaired there, with a test in that layer. A way round it in the other half isn't a repair: it hides the fault from one app and leaves it in
all others.

## What each half costs

`tools/measure/halves.py` counts the processor's instructions for one picture, and says in which half they were spent:

```sh
zig build measure-bin -Doptimize=ReleaseSafe -Dmeasure-detail=false -p /somewhere
python3 tools/measure/halves.py /somewhere/bin/zui-measure --cases click,partial,scroll --top 10
```

Thousands of instructions for one picture, lower is better. 1 January 2027, i5-12400F, a window of 900 × 620 at 150 %, without a
desktop:

| What happens | UI | Engine: words measured | Engine: orders | Engine: painting | Together | UI's share |
|---|---:|---:|---:|---:|---:|---:|
| A click on a button | 49 | 68 | 20 | 56 | 193 | 26 % |
| One label changes | 20 | 39 | 8 | 47 | 113 | 17 % |
| A list scrolls | 7 | 38 | 45 | 880 | 969 | 1 % |

The harness that stands in for the window is in "Together" and has no column here. "Orders" is writing the draw list and comparing it with the last
one. So a list scrolls faster only when painting does, and a click gets cheaper in both halves.
