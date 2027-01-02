# What zui is, and what it is not

zui is a box of building blocks for Linux apps, like Lego: small pieces that are tested, that hold, and that you can trust. You
take the ones you need and build what you like. Nothing in zui says what that has to be.

It is not a desktop, a window program (compositor), a shell or a style. It is no copy of GTK or Qt either, and doesn't try to
have everything they have.

## The question before anything goes in

> Could an app that has nothing to do with RyOS use this, on KDE or on GNOME?

If not, it belongs somewhere else. [AGENTS.md](../AGENTS.md) has the map: what each repository is, and where a wish goes. A wish
that needs two places is split: zui gets the block, the desktop or the app gets the rest.

## Two boxes

| | **Bricks** | **Ready parts** |
|---|---|---|
| Where | `src/ui` and all layers below it | `src/parts`, `zui.parts` |
| What | windows, drawing, letters, motion; a button, a switch, a slider, a text field, a menu, tabs, a progress bar, a list that scrolls | a dropdown, a row of a settings page, a dialog, a short message with Undo, cards side by side, the bar of a window |
| How one is used | `ui.button("Save", .{})` | `zui.parts.dropdown(ui, "Font", &s.font, &fonts, .{})` |
| Made from | nothing above it | bricks that every app can use too |
| If it doesn't fit | give the brick an option, if others need it as well | copy the file into your app and change it |

**How they are kept apart:**

1. Parts are a module of their own. `build.zig` gives it `ui`, `text`, `draw` and `motion`, and nothing else. It can't reach into a brick.
2. No brick imports a part. That doesn't compile.
3. If a part needs something that isn't public, the brick is what is missing. Make that first, for everyone, with its own test.
4. An app that names no part has none in its program.

**Is a new thing a brick or a part?** Can it be made from what is there, by an app, without tricks? Then it is a part. If not,
find the smallest piece that is missing. That is the brick.

*Example.* A dropdown was first written inside the bricks, with a few doors only it could use. Taken apart, three small
things were missing: a button that shows other words than its name (`ButtonOptions.shows`), a menu that begins at the chosen row
(`menu.At.choice`), and thin lines between the children of a box (`Flex.lines`, for the settings rows). Now every app has those.
In the same way the dialog brought `Ui.modal` (the window belongs to one thing until it goes) and `Flex.surface` (a box with a ground).

## zui helps, and doesn't make you

An app looks the way its makers want. zui brings a look that is good when nothing is said, and no look that has to be kept. So:

1. **A look is a value that can be changed:** colours, corners, sizes, shadows, motion, in `Theme` or in the call. Fixed today are only
   small things: the signs (an arrow, the eye in a password field) and the round ends of knobs, rails and progress bars.
2. **Zero is a value too.** No shadow, no thumb on a slider, no motion, sharp corners: all of these work.
3. **What a brick does is there without how it looks.** Something that is dragged (`Ui.handle`), pressed (`Ui.pressArea`), typed into
   (`Ui.textTarget`) or has the arrow keys (`Ui.keyArea`), and the drawing beside it. So an app makes its own slider and it still works as
   people expect: [a control of your own](concepts/controls.md#a-control-of-your-own).
4. **Nobody is told off.** zui can say that two colours are hard to tell apart (`Theme.faults`), when asked. It never changes them.

Something an app wants and can't do because zui decided it is a fault in zui.

## One brick alone

Each layer is a module that an app can take without the others. It brings only what it stands on:

```zig
const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("motion", zui.module("motion")); // animation, and nothing else
exe.root_module.addImport("draw", zui.module("draw")); // the canvas
```

`os`, `dbus`, `wl`, `draw`, `text`, `icon`, `surface`, `input`, `motion`, `ui`, `parts`, `gpu` and `run` are there. `zui` is all of them
under one name. They are the same modules, so an app can use both and their types fit. What each has in it:
[the module map](architecture.md#module-map).

`draw` and `text` together are the engine: [what it does without the UI part](concepts/engine.md#the-engine-alone).

## zui and the desktop

zui knows the standards every desktop speaks, and the few differences between desktops that an app would trip over
([compositors](compositors.md)). It follows what the person chose: dark or light, more contrast, less motion. An app can read the
desktop's accent colour too (`dbus.portal`); the widgets don't take it by themselves.

A desktop with something of its own is not named in zui. It gets a brick to say so itself:

- **Its own colours:** an app gives `dbus.look.Options.own` the desktop's name and the setting to read, and gets plain numbers back.
  What they mean is the app's or the desktop's business.
- **Its own window edges:** it starts its apps with `ZUI_EDGES=desktop`, and zui then draws no corners and no shadow.

`scripts/check.sh` fails when code in `src` names our own desktop. Comments that say where a piece of code came from may.
