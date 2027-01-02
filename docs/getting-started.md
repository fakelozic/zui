# Getting started

Choose one of two starting points. [Run an example](#run-an-example) from the development
checkout to explore the widgets, or [add zui to an app](#adding-zui-to-an-app) to build a
standalone counter.

## What it runs on

Use **Zig 0.17.1** (`zig version`), Linux 7.0 or newer and glibc. Building and running the
headless tests work without a display. Opening a window requires a Wayland session.
See [Compositors](compositors.md) for what was tested on KWin and Mutter.

The runner handles keys by position by default. If you need typed text, enable
`.text = true` and install libxkbcommon at run time. See [text targets](concepts/ui.md#typing-into-a-text-target).

### Android

zui is made for Linux, and this guide is about that. For an Android app, start with
[zui-roid](https://github.com/fakelozic/zui-roid) instead: it shows the same `view` in an Android app.
Depend on zui-roid alone and take the `zui` module from it, as its
[example](https://github.com/fakelozic/zui-roid/tree/main/examples/hello) does. Don't also add zui with the steps
below: its types wouldn't fit those of the zui that zui-roid was built with.

## Run an example

From the root of the [zui checkout](../README.md#run-the-counter), build the examples
and run their headless tests. These commands use the development version.

```sh
zig build examples
zig build test-ui test-run test-examples
```

In a Wayland session, run `./zig-out/bin/counter`. Click **Add one** or press Tab and
then Enter. The count should increase by one. Set `ZUI_THEME=light` before the command
to try the light theme.

The [counter source](../examples/counter/main.zig) has three parts. `State` holds the
count, `main` passes it to `zui.run`, and `view` reads the count and updates it when
the button returns `true`. The [widget guide](concepts/ui.md) walks through the code
and shows how to test a click without a display.

`.size` is how large the window opens, and `.min_size` how small it can be pulled. Without the second it can be pulled until nothing but its bar is left.

Try `./zig-out/bin/layout` and `./zig-out/bin/controls` for the new widgets, or
`./zig-out/bin/motion` to drag and throw a puck. To inspect a specific frame of the
[motion example](concepts/motion.md) without a display, run this from the checkout.

```sh
zig build motion-replay -- --script reversal --at 73 --png .zig-cache/73.png --trace -
```

The image goes to `.zig-cache/73.png` and the trace goes to standard output.

## Adding zui to an app

For a new app, run `zig init` in an empty directory. For an existing app, start in
the directory containing `build.zig.zon`.

### Pin a commit

Until 0.5.0 is released, an app names the commit it was built with. Put the full
64-character ID of a [commit on GitHub](https://github.com/fakelozic/zui/commits/main) after the `#`;
a short one can cause a “ref not found” error.

```sh
zig fetch --save "git+https://github.com/fakelozic/zui#COMMIT"
```

Zig adds a `.zui` dependency with a URL and package hash to `build.zig.zon`.
It unpacks dependencies into `zig-pkg/`. Add that directory to `.gitignore` and
keep the manifest in version control.

### Use a local checkout

Put the app and zui side by side. Add `.zui = .{ .path = "../zui" },` inside `.dependencies`
in `build.zig.zon`. If `.zui` already exists, replace that entire entry.

To switch back to a commit, run `zig fetch <url>` to get the package hash, then replace the path
entry with `.url` and `.hash` fields. Zig 0.17.1 can write the URL into the existing `.path`
field if you run `zig fetch --save` over it.

### Configure the build

For a fresh app, replace `build.zig` with the following file. For an existing app, add the
dependency and the import to your executable's module. zui links libc for `dlopen`.

<!-- snippet: tests/consumer.zig#consumer -->
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "counter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui.module("zui") }},
        }),
    });
    b.installArtifact(exe);
}
```

### Build and run

For a new project, copy the [counter](../examples/counter/main.zig) into `src/main.zig`, from the same
commit as your dependency.

Run `zig build`, then `./zig-out/bin/counter` in a Wayland session. The executable name
comes from `.name` in the build file above. To check which library your app linked,
read `zui.version`.

To give the program to others, say which processors it is for: `zig build -Doptimize=safe -Dcpu=x86_64_v3`. That is every PC from
Intel since 2013 and from AMD since 2015, but for a few small ones. Plain `zig build` makes it for the processor of your own computer, and it
may not start on another. With `-Dtarget` and no `-Dcpu` it runs on all, and draws slower.

### Troubleshooting

| Symptom | What to check |
|---|---|
| Missing `zui.os.signal_stack_size` | Copy the counter from the same revision as your dependency. |
| Zig cannot find the `zui` module | Check both the `.zui` dependency in `build.zig.zon` and the executable's `.imports` in `build.zig`. |
| The build succeeds but the window cannot connect | Run from a terminal inside your Wayland session. Check `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`. On a headless machine, run the example tests from the zui checkout. |

## The environment

Pass the environment from `main` to code that launches processes or locates user
files. To construct a `zui.os.Environ`, use `.of(init.environ)` with
`std.process.Init.Minimal` or `.of(init.minimal.environ)` with `std.process.Init`.

[Memory](concepts/memory.md) says why.
