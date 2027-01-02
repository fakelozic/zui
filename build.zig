//! zui's build. `zig build test` runs every test; `zig build test-<layer>` runs one layer's tests.
//!
//! Each layer is its own module, so a layer can import only the layers it is given here: the build
//! enforces "each layer works without the ones above it" (PLAN.md §4.1). Apps import one module, `zui`,
//! or only the layers they need.
//!
//! Each layer has its own section below. When several people (or agents) work at once, each edits
//! only its own section and re-reads this file right before every edit.

const std = @import("std");

/// Read the version of a Zig package from its manifest. An app can call
/// `@import("zui").packageVersion(b, @embedFile("build.zig.zon"))` in its own build.
pub fn packageVersion(b: *std.Build, manifest: [:0]const u8) []const u8 {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const info = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = manifest,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch @panic("cannot read the version in build.zig.zon");
    _ = std.SemanticVersion.parse(info.version) catch @panic("invalid version in build.zig.zon");
    return info.version;
}

pub fn build(b: *std.Build) void {
    const ctx: Ctx = .{
        .b = b,
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{},
        .test_all = b.step("test", "Run every test"),
        // For zui's own tests. Left unset (null), each module takes the setting of the module that
        // imports it, so an app built with ThreadSanitizer gets zui's code watched too. An explicit
        // false would take that away from zui's code (probe tsan-inherit, 2026-12-11).
        .sanitize_thread = b.option(bool, "sanitize-thread", "Build with ThreadSanitizer, to look for races"),
        // For a target whose C library Zig doesn't bring, such as Android's Bionic (from the NDK):
        // `zig build --libc` can't be used, because it applies to the build script too.
        .libc_file = b.option([]const u8, "libc-file", "A libc paths file for the test binaries (zig libc), e.g. for Android"),
        // `zig build device-tests`: the test binaries in zig-out/test/, to run on another machine
        // (scripts/android-tests.sh runs them on a phone over adb).
        .goldens = goldens(b),
        .device_tests = b.step("device-tests", "Install the test binaries in zig-out/test/, to run elsewhere"),
    };

    // ── os ───────────────────────────────────────────────────────────────────────────────────────
    const os_options = b.addOptions();
    os_options.addOption([]const u8, "version", packageVersion(b, @embedFile("build.zig.zon")));
    os_options.addOption(usize, "fuzz_rounds", b.option(usize, "fuzz-rounds", "Rounds per fuzz test (default 300)") orelse 300);
    // One module for the options: two `createModule()` calls on the same file break the zui test.
    const build_options = os_options.createModule();
    const os = ctx.layer("os", &.{.{ .name = "build_options", .module = build_options }});
    // Checks that need a process of their own (src/os/testing/): spawn with fds 0–2 closed (a test
    // can't close them: the test runner talks to the build over stdin and stdout), logging with
    // a stuck stderr or one whose reader has gone (they replace fd 2 and start the process-wide
    // logger), and a process that locks itself in. Part of `test-os` and `test`; exit 0 is a pass.
    inline for (.{ "closed_stdio", "stuck_stderr", "gone_stderr", "confined" }) |name| {
        const check = b.addRunArtifact(b.addExecutable(.{
            .name = name ++ "_check",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/os/testing/" ++ name ++ ".zig"),
                .target = ctx.target,
                .optimize = ctx.optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "os", .module = os }},
            }),
        }));
        if (comptime std.mem.endsWith(u8, name, "_stderr")) _ = check.addOutputDirectoryArg2("log", .{});
        check.expectExitCode(0);
        b.top_level_steps.get("test-os").?.step.dependOn(&check.step);
        ctx.test_all.dependOn(&check.step);
    }

    // ── dbus ─────────────────────────────────────────────────────────────────────────────────────
    const dbus = ctx.layer("dbus", &.{.{ .name = "os", .module = os }});

    // ── wl ───────────────────────────────────────────────────────────────────────────────────────
    const wl = ctx.layer("wl", &.{.{ .name = "os", .module = os }});
    wlLayer(ctx, wl);

    // ── draw, text ───────────────────────────────────────────────────────────────────────────────
    // Goldens (tests/golden/*.png): `-Dupdate-goldens=true` rewrites them from the current output.
    // A failed comparison leaves the actual picture in .zig-cache/golden-actual/. The text fuzz
    // test shares the os section's `-Dfuzz-rounds`.
    const draw_options = b.addOptions();
    draw_options.addOption(bool, "update_goldens", b.option(bool, "update-goldens", "Rewrite tests/golden/*.png from the current output") orelse false);
    // Absolute by default; a phone run (scripts/android-tests.sh) gives paths relative to where it
    // pushed the goldens.
    draw_options.addOption([]const u8, "golden_dir", b.option([]const u8, "golden-dir", "Where the goldens are read from (default: tests/golden in this repo)") orelse
        b.root.joinString(b.allocator, "tests/golden") catch @panic("OOM"));
    draw_options.addOption([]const u8, "golden_actual_dir", b.option([]const u8, "golden-actual-dir", "Where a failed golden's picture goes (default: .zig-cache/golden-actual)") orelse
        b.root.joinString(b.allocator, ".zig-cache/golden-actual") catch @panic("OOM"));
    const draw = ctx.layer("draw", &.{.{ .name = "draw_options", .module = draw_options.createModule() }});
    const text = ctx.layer("text", &.{
        .{ .name = "os", .module = os },
        .{ .name = "draw", .module = draw },
        .{ .name = "build_options", .module = build_options },
    });
    text.addAnonymousImport("inter_medium", .{ .root_source_file = b.path("assets/fonts/Inter-Medium.ttf") });
    text.addAnonymousImport("inter_bold", .{ .root_source_file = b.path("assets/fonts/Inter-Bold.ttf") });
    // For the variable-font tests only: an app embeds it by naming `ui.fonts.inter_variable`.
    text.addAnonymousImport("inter_variable", .{ .root_source_file = b.path("assets/fonts/InterVariable.ttf") });
    // `zig build fuzz-text --fuzz=1M`: the TrueType parser's coverage-guided fuzz test, on the
    // LLVM backend for the same reason as `fuzz-wl`.
    const fuzz_text = b.addTest(.{ .name = "fuzz-text", .root_module = text, .filters = &.{ "fuzz: TrueType parser", "fuzz: variable font tables", "fuzz: emoji font tables", "fuzz: PostScript outlines" }, .use_llvm = true });
    b.step("fuzz-text", "Fuzz the TrueType parser (add --fuzz=1M)").dependOn(&b.addRunArtifact(fuzz_text).step);

    // ── icon: icons from files ───────────────────────────────────────────────────────────────────
    // Beside `text`: an app that names none of it has none of it.
    const icon = ctx.layer("icon", &.{
        .{ .name = "os", .module = os },
        .{ .name = "draw", .module = draw },
    });

    // ── surface (and Loop) ───────────────────────────────────────────────────────────────────────
    // `Loop` lives in this layer: it routes frame callbacks and buffer releases to surfaces, and
    // nothing below `surface` needs it (docs/concepts/loop.md).
    const surface = ctx.layer("surface", &.{
        .{ .name = "os", .module = os },
        .{ .name = "wl", .module = wl },
        .{ .name = "draw", .module = draw },
    });

    // ── input ────────────────────────────────────────────────────────────────────────────────────
    // Below `surface` (PLAN.md §4.1): it takes the connection and the registry's globals, and
    // loads libxkbcommon at run time, so it needs only `os` and `wl` (src/input/root.zig says why).
    const input = ctx.layer("input", &.{
        .{ .name = "os", .module = os },
        .{ .name = "wl", .module = wl },
    });

    // ── gpu: painting on the card ────────────────────────────────────────────────────────────────
    // Beside `ui`, not below it: only an app or the painter that names `zui.gpu` gets any of it. Its tests
    // here need no card; `zig build test-card` runs the ones that do.
    const gpu = ctx.layer("gpu", &.{
        .{ .name = "os", .module = os },
        .{ .name = "draw", .module = draw },
        .{ .name = "text", .module = text },
    });
    // For its tests only.
    gpu.addAnonymousImport("inter_medium", .{ .root_source_file = b.path("assets/fonts/Inter-Medium.ttf") });

    // ── motion ───────────────────────────────────────────────────────────────────────────────────
    // Animation as maths: no imports at all, so any renderer and any loop can use it.
    const motion = ctx.layer("motion", &.{});

    // ── ui ───────────────────────────────────────────────────────────────────────────────────────
    // Portable: only `draw`, `text` and `motion`, no platform (docs/architecture.md). Its headless
    // harness draws with Inter; the faces are embedded only where the harness is used.
    const ui = ctx.layer("ui", &.{
        .{ .name = "draw", .module = draw },
        .{ .name = "text", .module = text },
        .{ .name = "motion", .module = motion },
    });
    ui.addAnonymousImport("inter_medium", .{ .root_source_file = b.path("assets/fonts/Inter-Medium.ttf") });
    ui.addAnonymousImport("inter_bold", .{ .root_source_file = b.path("assets/fonts/Inter-Bold.ttf") });
    ui.addAnonymousImport("inter_variable", .{ .root_source_file = b.path("assets/fonts/InterVariable.ttf") });

    // ── parts: ready parts ───────────────────────────────────────────────────────────────────────
    // Made from the bricks, and given no more than an app has of them: `ui`, `text`, `motion` and `draw`. Nothing below
    // may import it (docs/what-zui-is.md).
    const parts = ctx.layer("parts", &.{
        .{ .name = "draw", .module = draw },
        .{ .name = "motion", .module = motion },
        .{ .name = "text", .module = text },
        .{ .name = "ui", .module = ui },
    });

    // ── run: zui.run, the Wayland adapter ────────────────────────────────────────────────────────
    // The easy path: a window, the seat and `Loop`, driving a `ui.Ui`. Linux-only, like the
    // layers it joins; `ui` stays portable.
    const run_layer = ctx.layer("run", &.{
        .{ .name = "os", .module = os },
        .{ .name = "wl", .module = wl },
        .{ .name = "draw", .module = draw },
        .{ .name = "text", .module = text },
        .{ .name = "surface", .module = surface },
        .{ .name = "input", .module = input },
        .{ .name = "motion", .module = motion },
        .{ .name = "ui", .module = ui },
        .{ .name = "dbus", .module = dbus },
        // For src/run/card.zig alone, which only an app that names it gets.
        .{ .name = "gpu", .module = gpu },
    });

    // ── zui: the one module apps import ──────────────────────────────────────────────────────────
    const zui = b.addModule("zui", .{
        .root_source_file = b.path("src/zui.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
        .sanitize_thread = ctx.sanitize_thread,
        .imports = &.{
            .{ .name = "build_options", .module = build_options },
            .{ .name = "os", .module = os },
            .{ .name = "dbus", .module = dbus },
            .{ .name = "wl", .module = wl },
            .{ .name = "draw", .module = draw },
            .{ .name = "text", .module = text },
            .{ .name = "icon", .module = icon },
            .{ .name = "gpu", .module = gpu },
            .{ .name = "surface", .module = surface },
            .{ .name = "input", .module = input },
            .{ .name = "motion", .module = motion },
            .{ .name = "ui", .module = ui },
            .{ .name = "parts", .module = parts },
            .{ .name = "run", .module = run_layer },
        },
    });
    const metrics = b.createModule(.{ .root_source_file = b.path("src/metrics.zig"), .target = ctx.target, .optimize = ctx.optimize });
    inline for (.{ draw, text, ui, run_layer }) |layer| layer.addImport("metrics", metrics);
    ctx.addTests("zui", zui);

    // Only the measurement executable binds presentation feedback or includes a recorder.
    const self_dep = b.graph.arena.create(std.Build.Dependency) catch @panic("OOM");
    self_dep.* = .{ .builder = b };
    const feedback = protocols(b, self_dep, &.{b.path("tools/measure/presentation-time.xml")});
    const probe = b.addExecutable(.{ .name = "zui-measure", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/measure/main.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .imports = &.{ .{ .name = "zui", .module = zui }, .{ .name = "presentation", .module = feedback } },
    }) });
    const probe_options = b.addOptions();
    probe_options.addOption(bool, "detail", b.option(bool, "measure-detail", "Include per-stage clocks in the measurement probe") orelse true);
    probe.root_module.addOptions("probe_options", probe_options);
    b.step("measure-bin", "Install the ZUI measurement probe").dependOn(&b.addInstallArtifact(probe, .{}).step);
    const measure = b.addSystemCommand(&.{ "python3", "tools/measure/report.py" });
    measure.setCwd(b.path("."));
    measure.addArtifactArg2(probe, .{});
    measure.addPassthruArgs();
    measure.has_side_effects = true;
    b.step("measure", "Measure ZUI and save raw frames and percentiles (-Doptimize=safe -- --help)").dependOn(&measure.step);

    const test_measure = b.addSystemCommand(&.{ "python3", "-B", "tools/measure/test_report.py" });
    test_measure.setCwd(b.path("."));
    test_measure.addArtifactArg2(probe, .{});
    test_measure.has_side_effects = true;
    b.step("test-measure", "Check measurement accuracy and report comparisons headlessly").dependOn(&test_measure.step);

    // `zig build painter`: the program that has the card and paints for every app (docs/concepts/gpu.md). It
    // refuses to compile without its checks (`gpu.Painter`).
    const painter = b.addExecutable(.{ .name = "zui-painter", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/painter.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zui", .module = zui }},
    }) });
    b.step("painter", "Build zui-painter into zig-out/bin (with -Doptimize=safe: not without its checks)").dependOn(&b.addInstallArtifact(painter, .{}).step);

    // `zig build test-card`: the painter on this computer's GPU, against the canvas. Skips itself without one.
    const card_options = b.addOptions();
    card_options.addOptionPath("painter", painter.getEmittedBin());
    const test_card = b.addTest(.{ .name = "test-card", .filters = ctx.filters, .root_module = b.createModule(.{
        .root_source_file = b.path("tests/card.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "zui", .module = zui }, .{ .name = "options", .module = card_options.createModule() } },
    }) });
    const run_test_card = b.addRunArtifact(test_card);
    run_test_card.has_side_effects = true;
    b.step("test-card", "Test the GPU painter on this computer's card (not part of test)").dependOn(&run_test_card.step);

    // ── examples ─────────────────────────────────────────────────────────────────────────────────
    // `zig build examples` builds examples/<name>/main.zig into zig-out/bin/<name>; each one's
    // tests run in `zig build test-examples` and `zig build test`. They import `zui` as an app does.
    // Plain `zig build` builds them too: in Debug that costs about a second.
    const examples = b.step("examples", "Build the examples into zig-out/bin");
    b.getInstallStep().dependOn(examples);
    const test_examples = b.step("test-examples", "Run the examples' tests");
    inline for (.{ "about", "album", "cards", "hello", "probe", "counter", "typography", "motion", "curves", "layout", "controls", "list", "files", "form", "icons", "login", "menus", "moves", "names", "notes", "own", "settings", "strips" }) |name| {
        const module = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ "/main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        });
        examples.dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = name, .root_module = module }), .{}).step);
        const run = b.addRunArtifact(b.addTest(.{ .name = "test-" ++ name, .root_module = module, .filters = ctx.filters }));
        for (ctx.goldens) |golden| run.addFileInput(b.path(golden));
        test_examples.dependOn(&run.step);
        ctx.test_all.dependOn(&run.step);
    }

    // The engine by itself (docs/concepts/engine.md): this one gets `draw` and `text` and nothing else, so it stops building when
    // they need more than they say.
    const poster = b.createModule(.{
        .root_source_file = b.path("examples/poster/main.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .imports = &.{ .{ .name = "draw", .module = draw }, .{ .name = "text", .module = text } },
    });
    poster.addAnonymousImport("font", .{ .root_source_file = b.path("assets/fonts/Inter-Bold.ttf") });
    examples.dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = "poster", .root_module = poster }), .{}).step);
    const test_poster = b.addRunArtifact(b.addTest(.{ .name = "test-poster", .root_module = poster, .filters = ctx.filters }));
    test_examples.dependOn(&test_poster.step);
    ctx.test_all.dependOn(&test_poster.step);

    // `zig build motion-replay -- --help`: the motion example headless, at any instant.
    const replay = b.addRunArtifact(b.addExecutable(.{
        .name = "motion-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/motion/replay.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    }));
    replay.addPassthruArgs();
    replay.setCwd(b.path("."));
    replay.has_side_effects = true;
    b.step("motion-replay", "Play the motion example headless to an exact time (-- --help)").dependOn(&replay.step);

    // Opt in to real frame callbacks. The ordinary tests need no compositor.
    const pace = b.addExecutable(.{
        .name = "counter-pace",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/counter/pace.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    const bench = b.addSystemCommand(&.{ "sh", "examples/counter/bench.sh" });
    bench.addArtifactArg2(pace, .{});
    bench.setCwd(b.path("."));
    bench.has_side_effects = true;
    b.step("bench-counter", "Measure the counter on a private 144 Hz Mutter display").dependOn(&bench.step);

    // The same for motion: headless, and on private compositors.
    inline for (.{ "bench", "pace" }) |name| {
        const exe = b.addExecutable(.{
            .name = "motion-" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/motion/" ++ name ++ ".zig"),
                .target = ctx.target,
                .optimize = ctx.optimize,
                .imports = &.{.{ .name = "zui", .module = zui }},
            }),
        });
        const live = comptime std.mem.eql(u8, name, "pace");
        const run = if (live) b.addSystemCommand(&.{ "sh", "examples/motion/bench.sh" }) else b.addRunArtifact(exe);
        run.setCwd(b.path("."));
        if (live) run.addArtifactArg2(exe, .{});
        run.has_side_effects = true;
        const step = if (live)
            b.step("bench-motion-live", "Measure the motion example's pacing on a private KWin, then Mutter at 144 Hz")
        else
            b.step("bench-motion", "Measure what motion costs, headless (use -Doptimize=safe)");
        step.dependOn(&run.step);
    }

    // Headless: no compositor, no window.
    const bench_canvas = b.addRunArtifact(b.addExecutable(.{
        .name = "canvas-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench_canvas.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    }));
    bench_canvas.has_side_effects = true;
    b.step("bench-canvas", "Measure CPU fills and redraws (use -Doptimize=safe)").dependOn(&bench_canvas.step);

    const bench_typography = b.addRunArtifact(b.addExecutable(.{
        .name = "typography-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/typography/bench.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    }));
    bench_typography.has_side_effects = true;
    b.step("bench-typography", "Measure what variable fonts cost, headless").dependOn(&bench_typography.step);

    // ── evals ────────────────────────────────────────────────────────────────────────────────────
    // Small tasks for a new user of `zui.motion`, person or coding agent (evals/motion/README.md).
    // `zig build eval-motion` proves the checks: they pass the working answers, and fail the starting
    // points and the broken answers with the reason. `zig build eval-motion-<task> -Danswer=FILE`
    // checks one answer. No network, no model.
    const answer = b.option([]const u8, "answer", "The answer for zig build eval-motion-<task> (a .zig file)");
    const eval_motion = b.step("eval-motion", "Check the motion evaluations against known answers");
    ctx.test_all.dependOn(eval_motion);
    inline for (.{
        .{ "reversal", "the motion starts with a frame, not with the click" },
        .{ "fling", "the turn at the end depends on which frame sees it" },
        .{ "sequence", "frames were drawn in 1.5 s and nothing moved" },
    }) |task| {
        const dir = "evals/motion/" ++ task[0] ++ "/";
        inline for (.{ "solution", "start", "broken" }) |which| {
            const run = addEval(ctx, zui, task[0], which, b.path(dir ++ which ++ ".zig"));
            if (comptime std.mem.eql(u8, which, "solution")) run.expectExitCode(0) else {
                run.expectExitCode(1);
                run.addCheck(.{ .expect_stderr_match = if (comptime std.mem.eql(u8, which, "broken")) task[1] else ": wrong: " });
            }
            eval_motion.dependOn(&run.step);
        }
        const given = addEval(ctx, zui, task[0], "answer", if (answer) |path| .{ .cwd_relative = path } else b.path(dir ++ "start.zig"));
        given.has_side_effects = true;
        b.step("eval-motion-" ++ task[0], "Check -Danswer=FILE against evals/motion/" ++ task[0]).dependOn(&given.step);
    }

    // ── tools: docs, doccheck, docsnip, apidoc ───────────────────────────────────────────────────
    // `zig build docs`: the API reference from the doc comments, into zig-out/docs.
    const docs_lib = b.addLibrary(.{ .name = "zui", .linkage = .static, .root_module = zui });
    const docs = b.addInstallDirectory(.{ .source_dir = docs_lib.getEmittedDocs(), .install_dir = .prefix, .install_subdir = "docs" });
    b.step("docs", "Build the API reference into zig-out/docs").dependOn(&docs.step);

    // The tools run on the build machine, so they are built for it, whatever -Dtarget says.
    // Their arguments are paths under the build root; they read files the build can't track,
    // so they always run.
    const test_tools = b.step("test-tools", "Run the tests of the tools (doccheck, docsnip, apidoc)");
    const doccheck = addTool(ctx, test_tools, "doccheck");
    const doccheck_run = b.addRunArtifact(doccheck);
    doccheck_run.addDirectoryArg2(b.path("src"), .{});
    doccheck_run.addDirectoryArg2(b.path("examples"), .{});
    doccheck_run.has_side_effects = true;
    b.step("doccheck", "Fail on a pub declaration without a /// comment, or a file without //!").dependOn(&doccheck_run.step);

    const docsnip = addTool(ctx, test_tools, "docsnip");
    inline for (.{ .{ "docsnip", "Refresh the code blocks in docs/ from their examples/ regions", false }, .{ "docsnip-check", "Fail if a code block in docs/ differs from its examples/ region", true } }) |s| {
        const run = b.addRunArtifact(docsnip);
        if (s[2]) run.addArg("--check");
        run.addDirectoryArg2(b.path("."), .{});
        run.addArgs(&.{ "docs", "README.md" });
        run.has_side_effects = true;
        b.step(s[0], s[1]).dependOn(&run.step);
    }

    // `zig build api`: docs/api/*.json, every public name of the layers an app animates with, for
    // programs and coding agents. tests/api.zig compares it with the compiler's own list.
    const apidoc = addTool(ctx, test_tools, "apidoc");
    inline for (.{ .{ "api", "Write docs/api/*.json, the public API as data", false }, .{ "api-check", "Fail if docs/api/*.json differs from the source, or names something that isn't there", true } }) |s| {
        const run = b.addRunArtifact(apidoc);
        if (s[2]) run.addArg("--check");
        run.addDirectoryArg2(b.path("."), .{});
        run.has_side_effects = true;
        b.step(s[0], s[1]).dependOn(&run.step);
    }
    const api_module = b.createModule(.{
        .root_source_file = b.path("tests/api.zig"),
        .target = ctx.target,
        .optimize = ctx.optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
    inline for (.{ "motion", "ui", "parts", "run" }) |name| api_module.addAnonymousImport(name ++ ".json", .{ .root_source_file = b.path("docs/api/" ++ name ++ ".json") });
    const api_test = b.addRunArtifact(b.addTest(.{ .name = "test-api", .root_module = api_module, .filters = ctx.filters }));
    b.top_level_steps.get("api-check").?.step.dependOn(&api_test.step);
    ctx.test_all.dependOn(&api_test.step);

    // `-Dcheck-run=<id>`: scripts/check.sh passes a fresh id, so every test run step runs again
    // and prints its count instead of "cached" (only the run is redone, not the compile).
    if (b.option([]const u8, "check-run", "Rerun every test (scripts/check.sh sets a fresh id)")) |id| {
        for (ctx.test_all.dependencies.items) |dep| {
            if (dep.cast(std.Build.Step.Run)) |run| run.setEnvironmentVariable("ZUI_CHECK_RUN", id);
        }
    }
}

/// What every layer's module and test step share.
const Ctx = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    filters: []const []const u8,
    test_all: *std.Build.Step,
    sanitize_thread: ?bool,
    libc_file: ?[]const u8,
    device_tests: *std.Build.Step,
    /// The golden pictures: tests run again when one changes.
    goldens: []const []const u8,

    /// A layer's module, rooted at `src/<name>/root.zig`, with its own `test-<name>` step.
    fn layer(ctx: Ctx, comptime name: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
        const module = ctx.b.createModule(.{
            .root_source_file = ctx.b.path("src/" ++ name ++ "/root.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .sanitize_thread = ctx.sanitize_thread,
            .imports = imports,
        });
        ctx.addTests(name, module);
        // An app can take one layer without the rest: `zui_dep.module("motion")`.
        ctx.b.modules.put(ctx.b.graph.arena, name, module) catch @panic("OOM");
        return module;
    }

    /// `zig build test-<name>` runs this module's tests; `zig build test` runs them too.
    fn addTests(ctx: Ctx, comptime name: []const u8, module: *std.Build.Module) void {
        const tests = ctx.b.addTest(.{ .name = "test-" ++ name, .root_module = module, .filters = ctx.filters });
        if (ctx.libc_file) |file| tests.setLibCFile(.{ .cwd_relative = file });
        // The NDK has Bionic for dynamic linking only (no crtbegin_static.o for an API level).
        if (ctx.target.result.abi.isAndroid()) tests.linkage = .dynamic;
        const run = ctx.b.addRunArtifact(tests);
        for (ctx.goldens) |golden| run.addFileInput(ctx.b.path(golden));
        ctx.b.step("test-" ++ name, "Run the " ++ name ++ " tests").dependOn(&run.step);
        ctx.test_all.dependOn(&run.step);
        const install = ctx.b.addInstallArtifact(tests, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
        ctx.device_tests.dependOn(&install.step);
    }
};

/// The paths of tests/golden/*.png, in the same order each time. The folder is watched too, so a picture
/// added or removed is seen.
fn goldens(b: *std.Build) []const []const u8 {
    const folder = "tests/golden";
    const io = b.graph.io;
    // A package fetched as a dependency comes without its tests.
    var dir = b.root.openDir(io, folder, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path(folder));
    var found: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch @panic("cannot read tests/golden")) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".png")) found.append(b.allocator, b.pathJoin(&.{ folder, entry.name })) catch @panic("OOM");
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    return found.items;
}

/// Runs an evaluation's check on one answer.
fn addEval(ctx: Ctx, zui: *std.Build.Module, comptime task: []const u8, comptime which: []const u8, answer: std.Build.LazyPath) *std.Build.Step.Run {
    const b = ctx.b;
    const imports = [_]std.Build.Module.Import{
        .{ .name = "zui", .module = zui },
        .{ .name = "answer", .module = b.createModule(.{
            .root_source_file = answer,
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }) },
    };
    return b.addRunArtifact(b.addExecutable(.{
        .name = "eval-" ++ task ++ "-" ++ which,
        .root_module = b.createModule(.{
            .root_source_file = b.path("evals/motion/" ++ task ++ "/check.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .imports = &imports,
        }),
    }));
}

/// A tool in `tools/<name>.zig`, built for the build machine in Debug, with its tests in
/// `zig build test-tools` (and so in `zig build test`).
fn addTool(ctx: Ctx, test_tools: *std.Build.Step, comptime name: []const u8) *std.Build.Step.Compile {
    const b = ctx.b;
    const module = b.createModule(.{
        .root_source_file = b.path("tools/" ++ name ++ ".zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    const tests = b.addTest(.{ .name = "test-" ++ name, .root_module = module, .filters = ctx.filters });
    const run = b.addRunArtifact(tests);
    test_tools.dependOn(&run.step);
    ctx.test_all.dependOn(&run.step);
    return b.addExecutable(.{ .name = name, .root_module = module });
}

// ── wl: protocols, the scanner and the build helper ──────────────────────────────────────────────

/// zui's own protocols, in protocols/: the set every app gets (PLAN.md §4.11).
pub const protocol_files = [_][]const u8{
    "wayland",
    "xdg-shell",
    "xdg-decoration-unstable-v1",
    "xdg-activation-v1",
    "xdg-output-unstable-v1",
    "xdg-foreign-unstable-v2",
    "primary-selection-unstable-v1",
    "wlr-layer-shell-unstable-v1",
    "ext-session-lock-v1",
    "viewporter",
    "linux-dmabuf-v1",
    "fractional-scale-v1",
    "cursor-shape-v1",
    "ext-background-effect-v1",
};

/// Generates Zig bindings for an app's own Wayland protocol XMLs, as a module whose objects
/// share zui's `wl.Conn` with zui's protocols. Call it from the app's build.zig:
///
///     const zui_dep = b.dependency("zui", .{ .target = target, .optimize = optimize });
///     const shell = @import("zui").protocols(b, zui_dep, &.{b.path("protocols/my-protocol.xml")});
///     exe.root_module.addImport("shell_protocols", shell);
///
/// Pass the same `zui_dep` the app imports `zui` from: a second `b.dependency("zui", ...)` with
/// other options is a second copy of zui, whose `Conn` is another type. Interfaces of zui's own
/// protocols (`wl_surface`, `wl_seat`...) named in the XMLs are referred to, not generated again.
pub fn protocols(b: *std.Build, zui_dep: *std.Build.Dependency, xml_files: []const std.Build.LazyPath) *std.Build.Module {
    var refs: [protocol_files.len]std.Build.LazyPath = undefined;
    inline for (protocol_files, &refs) |name, *ref| ref.* = zui_dep.path("protocols/" ++ name ++ ".xml");
    return generateProtocols(b, zui_dep.namedLazyPath("zui-scanner"), zui_dep.module("wl"), &refs, xml_files);
}

/// Runs the scanner on `xml_files` and returns the generated module, importing `wl`. The
/// interfaces in `refs` are only named (`wl.protocol.<name>`), not generated.
fn generateProtocols(
    b: *std.Build,
    scanner: std.Build.LazyPath,
    wl: *std.Build.Module,
    refs: []const std.Build.LazyPath,
    xml_files: []const std.Build.LazyPath,
) *std.Build.Module {
    const scan = std.Build.Step.Run.create(b, "scan Wayland protocols");
    scan.addFileArg2(scanner, .{});
    const generated = scan.addOutputFileArg2("protocol.zig", .{});
    for (refs) |ref| {
        scan.addArg("--extern");
        scan.addFileArg2(ref, .{});
    }
    for (xml_files) |xml| scan.addFileArg2(xml, .{});
    return b.createModule(.{ .root_source_file = generated, .imports = &.{.{ .name = "wl", .module = wl }} });
}

/// The wl layer's build: the scanner, zui's generated protocols, the `wl` module export the
/// build helper needs, and a test of the helper with ryos's three shell-only protocols.
fn wlLayer(ctx: Ctx, wl: *std.Build.Module) void {
    const b = ctx.b;
    const scanner = b.addExecutable(.{
        .name = "zui-scanner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/scanner.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    // What `protocols` finds through the dependency: the scanner, and this very `wl` module (the
    // one `zui` imports), so app protocols and zui's share one `Conn` type.
    b.addNamedLazyPath("zui-scanner", scanner.getEmittedBin());

    var xmls: [protocol_files.len]std.Build.LazyPath = undefined;
    inline for (protocol_files, &xmls) |name, *xml| xml.* = b.path("protocols/" ++ name ++ ".xml");
    // The generated module imports `wl` back: a cycle, which Zig allows between modules.
    wl.addImport("protocol", generateProtocols(b, scanner.getEmittedBin(), wl, &.{}, &xmls));

    // The build helper, proven here through the same call an app makes: ryos's shell-only
    // protocols, generated apart from zui's, on one `Conn` with them. `zui_dep` is zui as an
    // app's build sees it through `b.dependency("zui", ...)`.
    const zui_dep = b.graph.arena.create(std.Build.Dependency) catch @panic("OOM");
    zui_dep.* = .{ .builder = b };
    // snippet: protocols
    const shell = protocols(b, zui_dep, &.{
        b.path("src/wl/testing/fixtures/wlr-foreign-toplevel-management-unstable-v1.xml"),
        b.path("src/wl/testing/fixtures/wlr-virtual-pointer-unstable-v1.xml"),
        b.path("src/wl/testing/fixtures/virtual-keyboard-unstable-v1.xml"),
    });
    // end-snippet
    const tests = b.addTest(.{
        .name = "test-wl-protocols",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wl/testing/protocols_test.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "wl", .module = wl }, .{ .name = "shell", .module = shell } },
        }),
        .filters = ctx.filters,
    });
    const run = b.addRunArtifact(tests);
    b.step("test-wl-protocols", "Run the build helper's test: app protocols beside zui's").dependOn(&run.step);
    b.top_level_steps.get("test-wl").?.step.dependOn(&run.step);
    ctx.test_all.dependOn(&run.step);

    // `zig build fuzz-wl --fuzz=1M`: the decoder's fuzz test. The LLVM backend, because the
    // self-hosted x86_64 one emits no coverage and the fuzzer stops at once ("pcs_len was zero").
    const fuzz = b.addTest(.{ .name = "fuzz-wl", .root_module = wl, .filters = &.{"fuzz: the event decoder"}, .use_llvm = true });
    b.step("fuzz-wl", "Fuzz the Wayland event decoder (add --fuzz=1M)").dependOn(&b.addRunArtifact(fuzz).step);
}
