//! `zig build` builds lib/libtempo.so for 64-bit ARM Android; scripts/apk.sh wraps it in an APK.
//! The C side (Android's native activity, choreographer, EGL, GLES, JNI) comes from the Android
//! NDK: its headers are translated to Zig here, its stub libraries are linked against.
//! The build pipeline is the one from still (github.com/fakelozic/still).

const std = @import("std");

const ndk_version = "30.0.16248370";
const min_api = 31;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const home = b.graph.environ_map.get("HOME") orelse "/";
    const sdk = b.option([]const u8, "sdk", "The Android SDK (default: $ANDROID_HOME or ~/Android/Sdk)") orelse
        b.graph.environ_map.get("ANDROID_HOME") orelse b.fmt("{s}/Android/Sdk", .{home});
    const sysroot = b.fmt("{s}/ndk/{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ sdk, ndk_version });
    const include = b.fmt("{s}/usr/include", .{sysroot});
    const arch_include = b.fmt("{s}/usr/include/aarch64-linux-android", .{sysroot});
    const libs = b.fmt("{s}/usr/lib/aarch64-linux-android/{d}", .{ sysroot, min_api });

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
        .android_api_level = min_api,
    });

    // Where Android's C library is, for Zig (it brings no Bionic of its own).
    const libc_file = b.addWriteFiles().add("libc.txt", b.fmt(
        \\include_dir={s}
        \\sys_include_dir={s}
        \\cc_dir={s}
        \\crt_dir={s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\darwin_sdk_dir=
        \\
    , .{ include, arch_include, libs, libs }));

    // Declarations only, so built as for debug: a safe build would turn on Bionic's
    // _FORTIFY_SOURCE wrappers, which use a clang extension (overloading) translate-c lacks.
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = .debug,
        .link_libc = false,
    });
    c.defineCMacro("__ANDROID_MIN_SDK_VERSION__", b.fmt("{d}", .{min_api}));
    c.defineCMacro("__STDC_HOSTED__", "0");
    c.addSystemIncludePath(.{ .cwd_relative = include });
    c.addSystemIncludePath(.{ .cwd_relative = arch_include });

    const sqlite_flags = [_][]const u8{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_TEMP_STORE=3",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        "-DSQLITE_OMIT_DEPRECATED=1",
        "-DSQLITE_OMIT_SHARED_CACHE=1",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1",
        "-DSQLITE_USE_ALLOCA=1",
        "-DHAVE_USLEEP=1",
    };

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
    });
    module.addImport("c", c.createModule());
    module.addIncludePath(b.path("third_party"));
    module.addCSourceFile(.{ .file = b.path("third_party/sqlite3.c"), .flags = &sqlite_flags });
    module.addLibraryPath(.{ .cwd_relative = libs });
    for ([_][]const u8{ "android", "nativewindow", "log", "EGL", "GLESv3" }) |name|
        module.linkSystemLibrary(name, .{});

    const lib = b.addLibrary(.{ .name = "tempo", .linkage = .dynamic, .root_module = module });
    lib.setLibCFile(libc_file);
    // Loadable on phones with 16 KB memory pages too.
    lib.link_z_max_page_size = 16384;
    b.installArtifact(lib);

    // The pure parts (springs, colour, layout maths, SQLite DB, glass tokens) run on this PC: `zig build test`.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/pure_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addIncludePath(b.path("third_party"));
    test_mod.addCSourceFile(.{ .file = b.path("third_party/sqlite3.c"), .flags = &sqlite_flags });
    const tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Run the host-side tests").dependOn(&b.addRunArtifact(tests).step);
}
