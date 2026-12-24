//! zui.android: a zui app as an Android app. The same `view` a Linux window calls draws an
//! Android activity, on the CPU, into the window Android gives it.
//!
//! ```zig
//! var state: State = .{};
//! comptime {
//!     zui.android.exportActivity(State, &state, .{ .view = view });
//! }
//! ```
//!
//! The app is a native library behind a small Kotlin activity, `ZuiActivity`
//! (src/android/kotlin/), a `NativeActivity` that does what only Java can on Android 16 and
//! later: the window's insets and the system's gesture strips (edge-to-edge is enforced from
//! target SDK 36, and the NDK has no insets call), the back gesture (from target SDK 36 a back key is never delivered to the app,
//! and only an `OnBackInvokedCallback` hears it), haptics through the view, the status bar's
//! icon colour, turning the screen, the clipboard, the display's density and dark theme, and
//! whether animations are off. It tells
//! the library through a few `native*` calls, and the library asks it for things through a pipe
//! its main thread watches (`Host`): no JNI calls from native code at all.
//!
//! Threads. Android calls the activity's callbacks on its main thread; they are handed to the
//! app's own thread, which owns the window, input, the UI and drawing. The main thread waits
//! only where Android needs it to: a window or input queue that goes away must be let go of, and
//! a window that needs redrawing must be drawn, before the callback returns.
//!
//! Frames. Like `zui.run`, a frame is built only when something changed or moves, and drawn
//! only where it changed (`present.zig`). Frames are paced by the Choreographer, and the UI is
//! built for when the frame is expected on screen (Android 13+ frame timelines; before that,
//! vsync plus one refresh period).
//!
//! Size and scale. The window's pixels are fixed; the scale is the display's density (2.625 on
//! a 420 dpi phone, `per120` 315). The logical size is the pixel size divided by it, rounded up,
//! so the view always covers the window (the last fraction of a logical pixel is cut off).

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os");
const draw = @import("draw");
const text = @import("text");
const ui = @import("ui");

/// The NDK, declared by hand.
pub const ndk = @import("ndk.zig");
/// The back buffer and the copy into the window.
pub const present = @import("present.zig");
/// Touches as pointer events.
pub const touch = @import("touch.zig");

/// A haptic the view can ask for (`Host.feel`): the `HapticFeedbackConstants` value Android
/// plays, through the view, as the person's touch-feedback setting allows.
pub const Haptic = enum(u8) {
    /// A key went down (VIRTUAL_KEY).
    press = 1,
    /// A key came up (VIRTUAL_KEY_RELEASE).
    release = 8,
    /// A small tick, such as a picker passing a step (CLOCK_TICK).
    tick = 4,
    /// Something finished well (CONFIRM, Android 11+).
    confirm = 16,
    /// Something was refused (REJECT, Android 11+).
    reject = 17,
    /// A long press was recognised (LONG_PRESS).
    long_press = 0,
    /// A switch turned on (TOGGLE_ON, Android 14+).
    toggle_on = 21,
    /// A switch turned off (TOGGLE_OFF, Android 14+).
    toggle_off = 22,
};

/// Which way up the app is held (`Host.turn`): `ActivityInfo`'s SCREEN_ORIENTATION values.
pub const Turn = enum(u8) {
    /// Upright.
    portrait = 1,
    /// On its side, either way round, also with rotation locked (SENSOR_LANDSCAPE).
    landscape = 6,
    /// As the phone is held, if the person lets it turn (FULL_USER).
    free = 13,
};

/// The parts of the window the system draws over, in logical pixels: the status bar and a
/// camera cutout at the top, the gesture bar at the bottom, cutouts at the sides in landscape.
pub const Insets = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
};

/// Left, top, right, bottom in pixels, as logical pixels at `factor` pixels each.
fn insetsOf(px: [4]i32, factor: f32) Insets {
    return .{
        .left = @as(f32, @floatFromInt(px[0])) / factor,
        .top = @as(f32, @floatFromInt(px[1])) / factor,
        .right = @as(f32, @floatFromInt(px[2])) / factor,
        .bottom = @as(f32, @floatFromInt(px[3])) / factor,
    };
}

/// How `exportActivity` runs the app.
pub fn Options(comptime State: type) type {
    return struct {
        /// Draws the screen from the app's state, as `zui.run`'s `view` does.
        view: *const fn (*ui.Ui, *State) void,
        /// The look; null follows the system: `Theme.dark` in its dark theme, `Theme.light` in
        /// its light one. The view may also set `Ui.theme` itself (then call `Ui.invalidate`).
        theme: ?*const ui.Theme = null,
        /// Makes the app's fonts, once, on the app thread before `start` (an Android library has
        /// no `main` to make them in). Null uses the faces zui ships. `Fonts` holds no memory of
        /// its own: the font files it reads, usually `@embedFile`s, must outlive the activity.
        fonts: ?*const fn () text.Fonts = null,
        /// On the app thread, once the host is ready and before the first frame: read saved
        /// state from `Host.data_dir`, ask for the back gesture, set the bars.
        start: ?*const fn (*State, *Host) void = null,
        /// The activity is going to the background: save now, it may never come back.
        pause: ?*const fn (*State, *Host) void = null,
        /// The back gesture, while the app has asked for it (`Host.catchBack(true)`).
        back: ?*const fn (*State, *Host) void = null,
    };
}

/// What the app sees of Android, on its own thread. `host()` gives it to a view.
pub const Host = struct {
    /// Where the system draws over the window.
    insets: Insets = .{},
    /// Where a swipe from the window's edge belongs to the system (Android's mandatory system
    /// gestures): the home swipe at the bottom, the notification shade at the top. They are
    /// there with the gesture bar hidden too, when `insets.bottom` is 0. A touch that starts in
    /// one may be taken away a moment later (a `cancel`, not a release): a control there should
    /// act when the finger lifts, not when it lands.
    gestures: Insets = .{},
    /// The system's dark theme is on.
    night: bool = false,
    /// Pixels per logical pixel (the display's density).
    density: f32 = 1,
    /// Animations are on (the system's "Remove animations" is off).
    motion: bool = true,
    /// The app's private files directory (`Context.getFilesDir`).
    data_dir: []const u8 = "",
    glue: *Glue,
    back_on: bool = false,
    bars: ?u8 = null,
    keep_on: bool = false,
    turned: ?Turn = null,

    /// Plays a haptic.
    pub fn feel(h: *Host, kind: Haptic) void {
        h.glue.command(.haptic, @backingInt(kind));
    }

    /// Takes the back gesture (true: `Options.back` hears it, and the system's back preview
    /// doesn't play) or gives it back to the system (false: back leaves the app). Ask only while
    /// back means something in the app, such as closing a sheet: Android 16 and later play the
    /// predictive back animation only while the app doesn't hold it.
    pub fn catchBack(h: *Host, on: bool) void {
        if (h.back_on == on) return;
        h.back_on = on;
        h.glue.command(.back, @intFromBool(on));
    }

    /// Dark icons on the status and gesture bars (true: for a light screen) or light ones.
    pub fn lightBars(h: *Host, light: bool) void {
        const v: u8 = @intFromBool(light);
        if (h.bars == v) return;
        h.bars = v;
        h.glue.command(.bars, v);
    }

    /// Keeps the screen on while `on`.
    pub fn keepScreenOn(h: *Host, on: bool) void {
        if (h.keep_on == on) return;
        h.keep_on = on;
        h.glue.command(.keep_on, @intFromBool(on));
    }

    /// Turns the app. The window gets its new size a moment later, so lay out by the size the
    /// view is given, not by what was asked for. Until the first call it is as the manifest says.
    /// The activity needs `orientation|screenSize` in its `configChanges`. Large screens and split
    /// windows may not turn at all.
    pub fn turn(h: *Host, way: Turn) void {
        if (h.turned == way) return;
        h.turned = way;
        h.glue.command(.turn, @backingInt(way));
    }

    /// Puts `words` (UTF-8, at most `most_copied` bytes) on the clipboard. False: they are too long,
    /// or there is no way to `ZuiActivity`. Android 13 and later show what was copied themselves.
    pub fn copy(h: *Host, words: []const u8) bool {
        var buf: [copy_room]u8 = undefined;
        return h.glue.send(copyMessage(&buf, words) orelse return false);
    }
};

/// The most bytes `Host.copy` takes: with its marks they go through the pipe in one write, whole or
/// not at all (PIPE_BUF).
pub const most_copied = 4000;
const copy_piece = 255;
const copy_room = most_copied + 2 * (most_copied / copy_piece + 2);
comptime {
    std.debug.assert(copy_room <= 4096);
}

/// `words` as `ZuiActivity` reads them: pieces of `copy` with their length and bytes, then `copied`.
fn copyMessage(buf: *[copy_room]u8, words: []const u8) ?[]const u8 {
    if (words.len > most_copied) return null;
    var n: usize = 0;
    var rest = words;
    while (rest.len > 0) {
        const piece = rest[0..@min(rest.len, copy_piece)];
        buf[n] = @backingInt(Op.copy);
        buf[n + 1] = @intCast(piece.len);
        @memcpy(buf[n + 2 ..][0..piece.len], piece);
        n += 2 + piece.len;
        rest = rest[piece.len..];
    }
    buf[n] = @backingInt(Op.copied);
    buf[n + 1] = 0;
    return buf[0 .. n + 2];
}

var host_now: ?*Host = null;

/// The host, on the app thread (in a view, `start`, `pause` or `back`).
pub fn host() *Host {
    return host_now.?;
}

/// Exports the app's `ANativeActivity_onCreate` and the calls `ZuiActivity` makes. Call it once,
/// in a `comptime` block of the library's root file.
pub fn exportActivity(comptime State: type, comptime state: *State, comptime options: Options(State)) void {
    const A = Activity(State, state, options);
    @export(&A.onCreate, .{ .name = "ANativeActivity_onCreate" });
    @export(&nativeConfig, .{ .name = jni_prefix ++ "nativeConfig" });
    @export(&nativeInsets, .{ .name = jni_prefix ++ "nativeInsets" });
    @export(&nativePanel, .{ .name = jni_prefix ++ "nativePanel" });
    @export(&nativeBack, .{ .name = jni_prefix ++ "nativeBack" });
    @export(&nativeCommands, .{ .name = jni_prefix ++ "nativeCommands" });
}

/// `io.github.fakelozic.zui.ZuiActivity`'s native methods, as JNI names them.
pub const jni_prefix = "Java_io_github_fakelozic_zui_ZuiActivity_";

// ── the main thread ──────────────────────────────────────────────────────────────────────────

const Event = union(enum) {
    window_created: *ndk.ANativeWindow,
    window_destroyed,
    window_redraw,
    input_created: *ndk.AInputQueue,
    input_destroyed,
    resumed,
    paused,
    config,
    back,
    destroy,
};

/// What the host asks `ZuiActivity` for, two bytes each through the pipe: the op and its value.
/// After `copy` come as many bytes of text as its value says; `copied` ends the text.
const Op = enum(u8) { haptic = 1, back = 2, bars = 3, keep_on = 4, turn = 5, copy = 6, copied = 7 };

/// What the main thread learns from `ZuiActivity`, for the app thread.
const Shared = struct {
    density: f32 = 0,
    night: bool = false,
    motion: bool = true,
    /// Left, top, right, bottom, in pixels, of the bars and then of the system's gesture
    /// strips; null until the first insets arrive.
    insets: ?[8]i32 = null,
    /// Which way the panel lies (`nativePanel`).
    quarter: present.Quarter = .none,
};

/// The two threads' meeting point.
pub const Glue = struct {
    activity: *ndk.ANativeActivity,
    /// The next in `glues`.
    next: ?*Glue = null,
    /// Between `onResume` and `onPause`.
    resumed: bool = false,
    events: os.Queue(Event, 32) = .{},
    posted: u32 = 0,
    handled: os.sync.Counter = .{},
    /// The app thread has ended: nothing will be handled any more.
    ended: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    lock: os.Mutex = .{},
    shared: Shared = .{},
    /// The pipe to `ZuiActivity`: it reads `commands[0]`, the app thread writes `commands[1]`.
    commands: [2]os.sys.fd_t = .{ -1, -1 },

    fn post(g: *Glue, event: Event, wait: bool) void {
        // The app thread never started: no one would take the event, or say that it was handled.
        if (g.thread == null) return;
        while (!g.events.push(event)) {
            if (g.ended.load(.acquire)) return;
            // Android waits for these, and frees the window or the queue afterwards: they must get through.
            // The app thread is only slow, so there will be room.
            if (!wait) {
                log(.err, "zui: event queue full; dropped {t}", .{event});
                return;
            }
            os.sys.sleepNs(std.time.ns_per_ms);
        }
        g.posted +%= 1;
        if (wait) _ = g.handled.waitUnless(g.posted, &g.ended);
    }

    /// Ends the app thread, after it has paused if it hadn't. Then nothing more is posted.
    fn stop(g: *Glue) void {
        const thread = g.thread orelse return;
        if (g.resumed) g.post(.paused, true);
        g.post(.destroy, true);
        thread.join();
        g.thread = null;
    }

    /// The app thread's last word: whoever waits for it, now or later, goes on.
    fn over(g: *Glue) void {
        g.ended.store(true, .release);
        g.handled.add();
    }

    fn update(g: *Glue, comptime field: []const u8, value: anytype) void {
        g.lock.lock();
        @field(g.shared, field) = value;
        g.lock.unlock();
    }

    fn read(g: *Glue) Shared {
        g.lock.lock();
        defer g.lock.unlock();
        return g.shared;
    }

    /// Never blocks: if `ZuiActivity` has fallen 32 KiB of commands behind, this one is dropped.
    fn command(g: *Glue, op: Op, value: u8) void {
        _ = g.send(&.{ @backingInt(op), value });
    }

    /// `bytes` whole or not at all: at most PIPE_BUF (4096) of them.
    fn send(g: *Glue, bytes: []const u8) bool {
        if (g.commands[1] < 0) return false;
        return (os.sys.write(g.commands[1], bytes) catch return false) == bytes.len;
    }
};

/// The activities between `onCreate` and `onDestroy`, newest first. For a while there may be two: one
/// that closes is destroyed only after the next has been made. JNI calls come on the main thread too,
/// so they need no lock to read it.
var glues: ?*Glue = null;

/// The activity a JNI call comes from: `this` is the Java object itself.
fn glueFrom(env: ndk.JniEnv, this: JObject) ?*Glue {
    var at = glues;
    while (at) |g| : (at = g.next) {
        if (env.*.IsSameObject(env, g.activity.clazz, this) != 0) return g;
    }
    return null;
}

fn forget(gone: *Glue) void {
    var at = &glues;
    while (at.*) |g| : (at = &g.next) if (g == gone) {
        at.* = g.next;
        return;
    };
}

fn glueOf(activity: *ndk.ANativeActivity) *Glue {
    return @ptrCast(@alignCast(activity.instance.?));
}

fn Activity(comptime State: type, comptime state: *State, comptime options: Options(State)) type {
    return struct {
        fn onCreate(activity: *ndk.ANativeActivity, saved: ?*anyopaque, saved_size: usize) callconv(.c) void {
            _ = saved;
            _ = saved_size;
            const gpa = std.heap.c_allocator;
            const g = gpa.create(Glue) catch return ndk.ANativeActivity_finish(activity);
            g.* = .{ .activity = activity };
            g.events.openWake() catch {
                gpa.destroy(g);
                return ndk.ANativeActivity_finish(activity);
            };
            const linux = std.os.linux;
            var fds: [2]i32 = undefined;
            if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) == .SUCCESS) {
                g.commands = fds;
                os.sys.setNonblocking(fds[1], true) catch {};
            } else log(.warn, "zui: no command pipe; haptics, back and the bars won't work", .{});
            activity.instance = g;
            // There is one `state`, and the app thread of an older activity may still be at it: that one
            // ends first, and what is left of its activity closes.
            var older = glues;
            while (older) |o| : (older = o.next) if (o.thread != null) {
                o.stop();
                ndk.ANativeActivity_finish(o.activity);
            };
            g.next = glues;
            glues = g;

            const cb = activity.callbacks;
            cb.onResume = onResume;
            cb.onPause = onPause;
            cb.onDestroy = onDestroy;
            cb.onNativeWindowCreated = onWindowCreated;
            cb.onNativeWindowDestroyed = onWindowDestroyed;
            cb.onNativeWindowRedrawNeeded = onWindowRedraw;
            cb.onNativeWindowResized = onWindowRedraw;
            cb.onInputQueueCreated = onInputCreated;
            cb.onInputQueueDestroyed = onInputDestroyed;
            cb.onConfigurationChanged = onConfigurationChanged;

            g.thread = std.Thread.spawn(.{}, Runner(State, state, options).run, .{g}) catch {
                log(.err, "zui: no app thread", .{});
                return ndk.ANativeActivity_finish(activity);
            };
        }

        fn onResume(activity: *ndk.ANativeActivity) callconv(.c) void {
            const g = glueOf(activity);
            g.resumed = true;
            g.post(.resumed, false);
        }

        fn onPause(activity: *ndk.ANativeActivity) callconv(.c) void {
            // Waits, so the app has saved before the activity can be killed.
            const g = glueOf(activity);
            g.resumed = false;
            g.post(.paused, true);
        }

        fn onDestroy(activity: *ndk.ANativeActivity) callconv(.c) void {
            const g = glueOf(activity);
            g.resumed = false;
            g.stop();
            g.events.closeWake();
            // The read end is ZuiActivity's: it closes it after this returns.
            if (g.commands[1] >= 0) os.sys.close(g.commands[1]);
            activity.instance = null;
            forget(g);
            std.heap.c_allocator.destroy(g);
        }

        fn onConfigurationChanged(activity: *ndk.ANativeActivity) callconv(.c) void {
            // ZuiActivity sends the new density and theme first (nativeConfig); this only wakes
            // the app thread in case nothing it reads changed but the layout should be redone.
            glueOf(activity).post(.config, false);
        }

        fn onWindowCreated(activity: *ndk.ANativeActivity, window: *ndk.ANativeWindow) callconv(.c) void {
            glueOf(activity).post(.{ .window_created = window }, true);
        }

        fn onWindowDestroyed(activity: *ndk.ANativeActivity, window: *ndk.ANativeWindow) callconv(.c) void {
            _ = window;
            glueOf(activity).post(.window_destroyed, true);
        }

        fn onWindowRedraw(activity: *ndk.ANativeActivity, window: *ndk.ANativeWindow) callconv(.c) void {
            _ = window;
            glueOf(activity).post(.window_redraw, true);
        }

        fn onInputCreated(activity: *ndk.ANativeActivity, queue: *ndk.AInputQueue) callconv(.c) void {
            glueOf(activity).post(.{ .input_created = queue }, true);
        }

        fn onInputDestroyed(activity: *ndk.ANativeActivity, queue: *ndk.AInputQueue) callconv(.c) void {
            _ = queue;
            glueOf(activity).post(.input_destroyed, true);
        }
    };
}

// ── what ZuiActivity calls (main thread) ─────────────────────────────────────────────────────

const JObject = ?*anyopaque;

fn nativeConfig(env: ndk.JniEnv, this: JObject, density: f32, night: u8, motion: u8) callconv(.c) void {
    const g = glueFrom(env, this) orelse return;
    g.lock.lock();
    g.shared.density = density;
    g.shared.night = night != 0;
    g.shared.motion = motion != 0;
    g.lock.unlock();
    g.post(.config, false);
}

fn nativeInsets(env: ndk.JniEnv, this: JObject, left: i32, top: i32, right: i32, bottom: i32, g_left: i32, g_top: i32, g_right: i32, g_bottom: i32) callconv(.c) void {
    const g = glueFrom(env, this) orelse return;
    g.update("insets", @as(?[8]i32, .{ left, top, right, bottom, g_left, g_top, g_right, g_bottom }));
    g.post(.config, false);
}

/// The turn the display makes to show this window (`AttachedSurfaceControl.getBufferTransformHint`).
fn nativePanel(env: ndk.JniEnv, this: JObject, hint: i32) callconv(.c) void {
    const g = glueFrom(env, this) orelse return;
    // Read at the next present; a frame in between is right all the same, only slower to show.
    g.update("quarter", present.Quarter.fromHint(hint));
}

fn nativeBack(env: ndk.JniEnv, this: JObject) callconv(.c) void {
    const g = glueFrom(env, this) orelse return;
    g.post(.back, false);
}

/// The pipe's read end, for ZuiActivity to watch; it owns it from then on. -1: none.
fn nativeCommands(env: ndk.JniEnv, this: JObject) callconv(.c) i32 {
    const g = glueFrom(env, this) orelse return -1;
    const fd = g.commands[0];
    g.commands[0] = -1;
    return fd;
}

// ── the app thread ───────────────────────────────────────────────────────────────────────────

const id_events = 1;
const id_input = 2;

/// Android 13's frame timelines, looked up at run time (the apps start at Android 12): when a
/// frame is expected on screen, which is the time its motion should show (choreographer.h).
const Timelines = struct {
    post: *const fn (*ndk.AChoreographer, ndk.VsyncCallback, ?*anyopaque) callconv(.c) void,
    preferred: *const fn (?*const ndk.AChoreographerFrameCallbackData) callconv(.c) usize,
    expected: *const fn (?*const ndk.AChoreographerFrameCallbackData, usize) callconv(.c) i64,
    frame_time: *const fn (?*const ndk.AChoreographerFrameCallbackData) callconv(.c) i64,
    vsync_id: *const fn (?*const ndk.AChoreographerFrameCallbackData, usize) callconv(.c) i64,
    length: *const fn (?*const ndk.AChoreographerFrameCallbackData) callconv(.c) usize,
    deadline: *const fn (?*const ndk.AChoreographerFrameCallbackData, usize) callconv(.c) i64,

    fn load() ?Timelines {
        const lib = std.c.dlopen("libandroid.so", .{ .NOW = true }) orelse return null;
        return .{
            .post = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographer_postVsyncCallback") orelse return null)),
            .preferred = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getPreferredFrameTimelineIndex") orelse return null)),
            .expected = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimelineExpectedPresentationTimeNanos") orelse return null)),
            .frame_time = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimeNanos") orelse return null)),
            .vsync_id = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimelineVsyncId") orelse return null)),
            .length = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimelinesLength") orelse return null)),
            .deadline = @ptrCast(@alignCast(std.c.dlsym(lib, "AChoreographerFrameCallbackData_getFrameTimelineDeadlineNanos") orelse return null)),
        };
    }
};

/// The scale for a density: 2.625 is 315/120.
pub fn scaleOf(density: f32) draw.Scale {
    if (!(density > 0)) return .one;
    return .{ .per120 = @intFromFloat(@round(density * 120)) };
}

/// The logical size that covers `px` device pixels at `scale`: rounded up.
pub fn logicalOf(px: u32, scale: draw.Scale) u32 {
    return (px * 120 + scale.per120 - 1) / scale.per120;
}

/// What frames cost, logged when the activity pauses (`adb logcat -s zui`).
pub const Stats = struct {
    frames: u32 = 0,
    /// Building (the view and the diff), drawing into the back buffer, and copying to the
    /// window, in ns: the sum and the worst.
    build: [2]u64 = .{ 0, 0 },
    draw: [2]u64 = .{ 0, 0 },
    copy: [2]u64 = .{ 0, 0 },
    /// Pixels drawn and copied.
    drawn: u64 = 0,
    copied: u64 = 0,

    fn add(part: *[2]u64, ns: u64) void {
        part[0] += ns;
        part[1] = @max(part[1], ns);
    }

    fn report(st: *const Stats) void {
        if (st.frames == 0) return;
        const n: f64 = @floatFromInt(st.frames);
        const ms = std.time.ns_per_ms;
        log(.info, "zui: {d} frames; build {d:.2}/{d:.2} ms, draw {d:.2}/{d:.2} ms, copy {d:.2}/{d:.2} ms (mean/worst); {d:.0} px drawn and {d:.0} copied a frame", .{
            st.frames,
            @as(f64, @floatFromInt(st.build[0])) / n / ms,
            @as(f64, @floatFromInt(st.build[1])) / ms,
            @as(f64, @floatFromInt(st.draw[0])) / n / ms,
            @as(f64, @floatFromInt(st.draw[1])) / ms,
            @as(f64, @floatFromInt(st.copy[0])) / n / ms,
            @as(f64, @floatFromInt(st.copy[1])) / ms,
            @as(f64, @floatFromInt(st.drawn)) / n,
            @as(f64, @floatFromInt(st.copied)) / n,
        });
    }
};

fn Runner(comptime State: type, comptime state: *State, comptime options: Options(State)) type {
    return struct {
        const R = @This();

        glue: *Glue,
        looper: *ndk.ALooper,
        gpa: std.mem.Allocator,
        host: Host,
        ui: ui.Ui,
        fonts: *const text.Fonts,
        /// The app's fonts (`Options.fonts`) or zui's; `fonts` points here.
        font_set: text.Fonts,
        cache: text.GlyphCache,
        renderer: text.Renderer,
        /// Big pictures at the small size they are shown at.
        smaller: draw.Smaller,
        window: present.Window = .{},
        input: ?*ndk.AInputQueue = null,
        choreographer: ?*ndk.AChoreographer = null,
        timelines: ?Timelines = null,
        tracker: touch.Tracker = .{},
        period_ns: u64 = 16_666_667,
        /// What the last frame took to build and draw.
        cost_ns: u64 = 0,
        scale: draw.Scale = .one,
        /// The size and scale the last build was for.
        built: [3]u32 = .{ 0, 0, 0 },
        /// The back buffer must be drawn whole, and the window's buffer filled whole.
        redraw_all: bool = true,
        /// The last frame couldn't be shown yet (every buffer was busy): show it next vsync.
        present_pending: bool = false,
        /// The frame timeline the frame being built is for (Android 13+).
        vsync_id: ?i64 = null,
        /// When the frame being built is expected on screen (Android 13+).
        aimed_at: u64 = 0,
        /// When the last frame shown was expected on screen, while frames run back to back.
        shown_at: ?u64 = null,
        frame_pending: bool = false,
        /// The time the view was last built for.
        built_at: u64 = 0,
        resumed: bool = false,
        started: bool = false,
        quit: bool = false,
        stats: Stats = .{},

        fn visible(r: *const R) bool {
            return r.resumed and r.window.window != null;
        }

        /// Calls one of the app's own functions, with `host()` there for all it calls.
        fn hook(r: *R, f: *const fn (*State, *Host) void) void {
            host_now = &r.host;
            defer host_now = null;
            f(state, &r.host);
        }

        fn requestFrame(r: *R) void {
            if (r.frame_pending or !r.visible()) return;
            const ch = r.choreographer orelse return;
            if (r.timelines) |t| t.post(ch, onVsync, r) else ndk.AChoreographer_postFrameCallback64(ch, onFrame, r);
            r.frame_pending = true;
        }

        fn onFrame(frame_ns: i64, data: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(data.?));
            r.arrive(@as(u64, @intCast(@max(frame_ns, 0))) + r.period_ns);
        }

        fn onVsync(data: ?*const ndk.AChoreographerFrameCallbackData, user: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(user.?));
            const t = r.timelines.?;
            const pick = r.timeline(t, data);
            const vsync: u64 = @intCast(@max(t.frame_time(data), 0));
            const expected: u64 = @intCast(@max(t.expected(data, pick), 0));
            r.vsync_id = t.vsync_id(data, pick);
            r.aimed_at = @intCast(@max(t.expected(data, pick), 0));
            r.arrive(@max(expected, vsync));
        }

        /// The frame timeline to build for. Frames back to back go to the vsync after the last one
        /// shown, as long as there is time for it: a frame aimed a vsync earlier than the last would
        /// land on the same vsync (one of the two is dropped), and one aimed later leaves a vsync with
        /// no new frame. Measured on a 120 Hz phone dragging a list: choosing each frame afresh
        /// flipped between two timelines a vsync apart and the drag stuttered.
        ///
        /// Otherwise it is the soonest timeline whose deadline leaves room for a frame like the
        /// last one and a margin, and never a later one than Android prefers. The preferred one is
        /// a whole vsync later than need be for a light frame (its deadline 10.8 ms off and the
        /// first one's 2.5 ms; a frame there took 1.5 ms), which costs a vsync of latency and keeps
        /// two buffers in flight, so writing the third waits for the screen to let go.
        fn timeline(r: *const R, t: Timelines, data: ?*const ndk.AChoreographerFrameCallbackData) usize {
            const preferred = t.preferred(data);
            const count = @min(t.length(data), preferred + 1);
            // Drawing, and as much again for the copy and the transaction, and a margin.
            const need: i64 = @intCast(r.cost_ns + r.cost_ns / 2 + 2 * std.time.ns_per_ms);
            const now: i64 = @intCast(os.sys.monoNs());
            const half: i64 = @intCast(r.period_ns / 2);
            if (r.shown_at) |last| {
                const next: i64 = @intCast(last + r.period_ns);
                for (0..count) |i| {
                    const at = t.expected(data, i);
                    if (at < next - half) continue;
                    // The deadlines only grow: if this one is too close, so are the ones before.
                    if (at <= next + half and t.deadline(data, i) - now >= need) return i;
                    break;
                }
            }
            // A quarter vsync more than a frame back to back needs, so the frames after it, which
            // keep to it, still make their deadlines.
            const fresh = need + @divTrunc(half, 2);
            for (0..count) |i| {
                if (t.deadline(data, i) - now >= fresh) return i;
            }
            return preferred;
        }

        fn onRefreshRate(period_ns: i64, data: ?*anyopaque) callconv(.c) void {
            const r: *R = @ptrCast(@alignCast(data.?));
            if (period_ns > 0) r.period_ns = @intCast(period_ns);
        }

        fn arrive(r: *R, at: u64) void {
            r.frame_pending = false;
            if (!r.visible()) return;
            r.frame(at);
        }

        /// Reads what ZuiActivity last said: scale, theme, motion, insets.
        fn configure(r: *R) void {
            const s = r.glue.read();
            if (s.density > 0) {
                r.host.density = s.density;
                r.scale = scaleOf(s.density);
            }
            if (s.night != r.host.night) {
                r.host.night = s.night;
                r.ui.refresh(); // the view may ask, whatever the theme is
            }
            if (s.motion != r.host.motion) {
                r.host.motion = s.motion;
                r.ui.setMotion(s.motion);
            }
            if (s.insets) |px| {
                const f = r.scale.factor();
                const ins = insetsOf(px[0..4].*, f);
                const ges = insetsOf(px[4..8].*, f);
                if (!std.meta.eql(ins, r.host.insets) or !std.meta.eql(ges, r.host.gestures)) {
                    r.host.insets = ins;
                    r.host.gestures = ges;
                    r.ui.refresh();
                }
            }
            if (options.theme == null) {
                const theme: *const ui.Theme = if (s.night) &ui.Theme.dark else &ui.Theme.light;
                if (r.ui.theme != theme) {
                    r.ui.theme = theme;
                    r.ui.invalidate();
                }
            }
        }

        fn handle(r: *R, event: Event) void {
            switch (event) {
                .window_created => |w| {
                    r.window.attach(r.gpa, w) catch |e| log(.err, "zui: no back buffer: {t}", .{e});
                    r.redraw_all = true;
                    log(.info, "zui: window {d}x{d}, scale {d}/120, drawn through the {s}", .{ r.window.width, r.window.height, r.scale.per120, r.window.way() });
                    r.requestFrame();
                },
                .window_destroyed => {
                    r.window.detach(r.gpa);
                    r.present_pending = false;
                },
                .window_redraw => {
                    // Android waits for this frame: draw it now, whole, not at the next vsync.
                    if (r.window.window == null) return;
                    _ = r.window.refreshSize(r.gpa) catch |e| log(.err, "zui: no back buffer: {t}", .{e});
                    r.redraw_all = true;
                    r.vsync_id = null;
                    r.frame(os.sys.monoNs());
                },
                .input_created => |q| {
                    ndk.AInputQueue_attachLooper(q, r.looper, id_input, null, null);
                    r.input = q;
                },
                .input_destroyed => {
                    if (r.input) |q| ndk.AInputQueue_detachLooper(q);
                    r.input = null;
                },
                .resumed => {
                    r.resumed = true;
                    r.requestFrame();
                },
                .paused => {
                    r.resumed = false;
                    // A finger still down when the app goes away never lifts here.
                    r.feedTouch(.{ .kind = .cancel }, os.sys.monoNs());
                    if (options.pause) |f| r.hook(f);
                    r.stats.report();
                    r.stats = .{};
                },
                .config => {
                    r.configure();
                    r.requestFrame();
                },
                .back => {
                    if (options.back) |f| if (r.host.back_on) {
                        r.hook(f);
                        r.ui.refresh();
                        r.requestFrame();
                    };
                },
                .destroy => {
                    if (r.input) |q| ndk.AInputQueue_detachLooper(q);
                    r.input = null;
                    r.window.detach(r.gpa);
                    r.quit = true;
                },
            }
        }

        fn handleInput(r: *R) void {
            const q = r.input orelse return;
            var event: ?*ndk.AInputEvent = null;
            while (ndk.AInputQueue_getEvent(q, &event) >= 0) {
                const e = event orelse continue;
                if (ndk.AInputQueue_preDispatchEvent(q, e) != 0) continue;
                var handled: c_int = 0;
                if (ndk.AInputEvent_getType(e) == ndk.input_event_type_motion) {
                    r.motion(e);
                    handled = 1;
                }
                ndk.AInputQueue_finishEvent(q, e, handled);
            }
            if (r.ui.needsFrame()) r.requestFrame();
        }

        fn motion(r: *R, e: *ndk.AInputEvent) void {
            const action = ndk.AMotionEvent_getAction(e);
            const kind = action & ndk.motion_action_mask;
            const index: usize = @intCast((action & ndk.motion_action_pointer_index_mask) >> ndk.motion_action_pointer_index_shift);
            const t: u64 = @intCast(@max(ndk.AMotionEvent_getEventTime(e), 0));
            const f = r.scale.factor();
            switch (kind) {
                ndk.motion_action_down, ndk.motion_action_pointer_down => {
                    const i = if (kind == ndk.motion_action_down) 0 else index;
                    r.feedTouch(.{ .kind = .down, .id = ndk.AMotionEvent_getPointerId(e, i), .x = ndk.AMotionEvent_getX(e, i) / f, .y = ndk.AMotionEvent_getY(e, i) / f }, t);
                },
                ndk.motion_action_move => {
                    const finger = r.tracker.finger orelse return;
                    const n = ndk.AMotionEvent_getPointerCount(e);
                    const i = for (0..n) |i| {
                        if (ndk.AMotionEvent_getPointerId(e, i) == finger) break i;
                    } else return;
                    for (0..ndk.AMotionEvent_getHistorySize(e)) |h| {
                        const ht: u64 = @intCast(@max(ndk.AMotionEvent_getHistoricalEventTime(e, h), 0));
                        r.feedTouch(.{ .kind = .move, .id = finger, .x = ndk.AMotionEvent_getHistoricalX(e, i, h) / f, .y = ndk.AMotionEvent_getHistoricalY(e, i, h) / f }, ht);
                    }
                    r.feedTouch(.{ .kind = .move, .id = finger, .x = ndk.AMotionEvent_getX(e, i) / f, .y = ndk.AMotionEvent_getY(e, i) / f }, t);
                },
                ndk.motion_action_up, ndk.motion_action_pointer_up => {
                    const i = if (kind == ndk.motion_action_up) 0 else index;
                    // Android 13+ marks a rejected touch (a palm) canceled: not a tap.
                    const canceled = ndk.AMotionEvent_getFlags(e) & ndk.motion_flag_canceled != 0;
                    r.feedTouch(.{ .kind = if (canceled) .reject else .up, .id = ndk.AMotionEvent_getPointerId(e, i), .x = ndk.AMotionEvent_getX(e, i) / f, .y = ndk.AMotionEvent_getY(e, i) / f }, t);
                },
                ndk.motion_action_cancel => r.feedTouch(.{ .kind = .cancel }, t),
                else => {},
            }
        }

        fn feedTouch(r: *R, t: touch.Touch, at: u64) void {
            var buf: [touch.max_events]ui.Event = undefined;
            for (r.tracker.feed(t, &buf)) |ev| _ = r.ui.inputAt(ev, at);
        }

        /// Builds what changed for `at` (when the frame should reach the screen), draws it into the
        /// back buffer and copies it to the window.
        fn frame(r: *R, at: u64) void {
            const size: [2]u32 = .{ logicalOf(r.window.width, r.scale), logicalOf(r.window.height, r.scale) };
            if (size[0] == 0 or size[1] == 0) return;
            const fresh = size[0] != r.built[0] or size[1] != r.built[1] or r.scale.per120 != r.built[2];
            if (fresh) r.redraw_all = true;
            var changed: draw.Region = .{};
            const t0 = os.sys.monoNs();
            if (fresh or r.redraw_all or r.ui.needsFrameAt(at)) {
                host_now = &r.host;
                defer host_now = null;
                r.built_at = at;
                for (0..r.ui.buildLimit()) |_| {
                    r.ui.beginFrame(.{ .size = size, .scale = r.scale, .now = at });
                    options.view(&r.ui, state);
                    const out = r.ui.endFrame() catch |err| {
                        if (err == error.DuplicateId) {
                            log(.err, "zui: two widgets have the id of \"{s}\"; give one a .key, or put each in a ui.scope", .{r.ui.duplicate()});
                        } else log(.err, "zui: the frame failed: {t}", .{err});
                        return;
                    };
                    for (out.damage.items()) |d| changed.add(d);
                    if (!r.ui.needs) break;
                }
                r.built = .{ size[0], size[1], r.scale.per120 };
            }
            const t1 = os.sys.monoNs();
            const whole: draw.DeviceRect = .whole(r.window.width, r.window.height);
            var canvas = r.window.canvas(r.scale);
            const opts: draw.ReplayOptions = .{ .background = r.ui.theme.background, .text = r.renderer.textRenderer(), .smaller = &r.smaller };
            var drawn: u64 = 0;
            const dirty: []const draw.DeviceRect = if (r.redraw_all) &.{whole} else changed.items();
            draw.replay(&canvas, &r.ui.list, dirty, opts);
            for (dirty) |d| drawn += d.meet(whole).area();
            r.redraw_all = false;
            const t2 = os.sys.monoNs();
            r.cost_ns = t2 - t0;
            const copied_before = r.window.copied;
            r.window.quarter = r.glue.read().quarter;
            if (dirty.len > 0 or r.present_pending) switch (r.window.present(r.gpa, dirty, r.vsync_id)) {
                .shown => {
                    r.present_pending = false;
                    r.shown_at = if (r.vsync_id != null) r.aimed_at else null;
                },
                .busy => r.present_pending = true,
                // The window wouldn't take it: keep the whole frame for the next one.
                .failed => r.redraw_all = true,
            };
            const t3 = os.sys.monoNs();
            r.stats.frames += 1;
            Stats.add(&r.stats.build, t1 - t0);
            Stats.add(&r.stats.draw, t2 - t1);
            Stats.add(&r.stats.copy, t3 - t2);
            r.stats.drawn += drawn;
            r.stats.copied += r.window.copied - copied_before;
            if (r.ui.animating or r.ui.needs or r.present_pending or r.redraw_all) r.requestFrame();
        }

        fn run(g: *Glue) void {
            defer g.over();
            // It couldn't start: the activity closes, instead of staying there with nothing in it.
            if (!live(g)) ndk.ANativeActivity_finish(g.activity);
        }

        /// The app, from its first event to its last. False if it couldn't start.
        fn live(g: *Glue) bool {
            const gpa = std.heap.c_allocator;
            const looper = ndk.ALooper_prepare(ndk.looper_prepare_allow_non_callbacks) orelse return failed("no looper");
            const r = gpa.create(R) catch return failed("out of memory");
            defer gpa.destroy(r);
            r.* = .{
                .glue = g,
                .looper = looper,
                .gpa = gpa,
                .host = .{ .glue = g },
                .ui = undefined,
                .fonts = &r.font_set,
                .font_set = if (options.fonts) |make| make() else ui.fonts.inter(),
                .cache = text.GlyphCache.init(gpa, .{}) catch return failed("out of memory"),
                .renderer = undefined,
                .smaller = .{ .gpa = gpa },
            };
            defer r.cache.deinit();
            defer r.smaller.deinit();
            r.renderer = .{ .fonts = r.fonts, .cache = &r.cache };
            r.ui = .init(gpa, .{ .fonts = r.fonts, .theme = options.theme orelse &ui.Theme.dark });
            defer r.ui.deinit();
            defer r.window.deinit(gpa);
            if (g.activity.internalDataPath) |dir| r.host.data_dir = std.mem.span(dir);
            r.configure();

            r.choreographer = ndk.AChoreographer_getInstance();
            r.timelines = Timelines.load();
            if (r.choreographer) |ch| ndk.AChoreographer_registerRefreshRateCallback(ch, onRefreshRate, r);
            defer if (r.choreographer) |ch| ndk.AChoreographer_unregisterRefreshRateCallback(ch, onRefreshRate, r);
            _ = ndk.ALooper_addFd(looper, g.events.wake_fd, id_events, ndk.looper_event_input, null, null);
            defer _ = ndk.ALooper_removeFd(looper, g.events.wake_fd);

            if (options.start) |f| r.hook(f);

            while (!r.quit) {
                // A time the view waits for. Once it has passed, a frame is asked for and its vsync is
                // what to wait for: waiting for the time too would keep the thread spinning until then.
                // One the view was already built for (it asked for a time gone by) means nothing more.
                var timeout: c_int = -1;
                if (r.visible() and !r.frame_pending) if (r.ui.deadline()) |t| if (t > r.built_at) {
                    const now = os.sys.monoNs();
                    if (t <= now) r.requestFrame() else timeout = @intCast(@min((t - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms, std.math.maxInt(c_int)));
                };
                switch (ndk.ALooper_pollOnce(timeout, null, null, null)) {
                    id_events => {
                        g.events.drainWake();
                        while (g.events.pop()) |event| {
                            r.handle(event);
                            g.handled.add();
                            if (r.quit) break;
                        }
                    },
                    id_input => r.handleInput(),
                    ndk.looper_poll_timeout => r.requestFrame(),
                    else => {},
                }
            }
            return true;
        }

        fn failed(comptime why: []const u8) bool {
            log(.err, "zui: " ++ why, .{});
            return false;
        }
    };
}

// ── logging ──────────────────────────────────────────────────────────────────────────────────

/// Writes to logcat under the tag "zui".
pub fn log(comptime level: enum { info, warn, err }, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    // A line too long is cut, not lost.
    const room: []u8 = buf[0 .. buf.len - 1];
    const n = (std.fmt.bufPrint(room, fmt, args) catch room).len;
    buf[n] = 0;
    const line = buf[0..n :0];
    const prio = switch (level) {
        .info => ndk.log_info,
        .warn => ndk.log_warn,
        .err => ndk.log_error,
    };
    _ = ndk.__android_log_write(prio, "zui", line.ptr);
}

test "the logical size covers the window" {
    const s = scaleOf(2.625);
    try std.testing.expectEqual(@as(u32, 315), s.per120);
    try std.testing.expectEqual(@as(u32, 412), logicalOf(1080, s));
    try std.testing.expect(s.bufferSize(logicalOf(1080, s), 1)[0] >= 1080);
    try std.testing.expectEqual(@as(u32, 360), logicalOf(1080, scaleOf(3)));
    try std.testing.expectEqual(@as(u32, 120), scaleOf(0).per120);
}

test "text for the clipboard goes in pieces, read back whole" {
    var words: [most_copied + 1]u8 = undefined;
    for (&words, 0..) |*b, i| b.* = @truncate(i *% 7);
    var buf: [copy_room]u8 = undefined;
    for ([_]usize{ 0, 1, 254, 255, 256, 510, 511, most_copied }) |len| {
        const m = copyMessage(&buf, words[0..len]).?;
        var got: [most_copied]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (m[i] == @backingInt(Op.copy)) {
            const piece = m[i + 1];
            @memcpy(got[n..][0..piece], m[i + 2 ..][0..piece]);
            n += piece;
            i += 2 + @as(usize, piece);
        }
        try std.testing.expectEqualSlices(u8, &.{ @backingInt(Op.copied), 0 }, m[i..]);
        try std.testing.expectEqualSlices(u8, words[0..len], got[0..n]);
    }
    try std.testing.expect(copyMessage(&buf, &words) == null);
}

/// The part of Android that the test below needs, where there is none.
const mock = struct {
    fn write(_: c_int, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) c_int {
        return 0;
    }

    fn same(_: ndk.JniEnv, a: ?*anyopaque, b: ?*anyopaque) callconv(.c) u8 {
        return @intFromBool(a == b);
    }

    comptime {
        if (builtin.is_test and !builtin.abi.isAndroid()) @export(&write, .{ .name = "__android_log_write" });
    }
};

test "with two activities, each hears its own Java side, and the older one's thread can end first" {
    const App = struct {
        var got: [8]std.meta.Tag(Event) = undefined;
        var len: usize = 0;

        fn run(g: *Glue) void {
            defer g.over();
            while (true) {
                const e = g.events.pop() orelse {
                    os.sys.sleepNs(std.time.ns_per_ms);
                    continue;
                };
                got[len] = e;
                len += 1;
                g.handled.add();
                if (e == .destroy) return;
            }
        }
    };
    const table: ndk.JniTable = .{ .before = @splat(null), .IsSameObject = &mock.same };
    const env: ndk.JniEnv = &&table;
    var java: [3]u8 = undefined;
    var activities: [2]ndk.ANativeActivity = undefined;
    var both: [2]Glue = undefined;
    for (&activities, &both, java[0..2]) |*a, *g, *object| {
        a.clazz = object;
        g.* = .{ .activity = a, .next = glues };
        glues = g;
    }
    defer glues = null;
    nativePanel(env, &java[0], 4);
    nativeInsets(env, &java[0], 1, 2, 3, 4, 5, 6, 7, 8);
    nativeConfig(env, &java[1], 2, 1, 0);
    nativeConfig(env, &java[2], 9, 0, 0); // one that has gone
    try std.testing.expectEqual(present.Quarter.fromHint(4), both[0].read().quarter);
    try std.testing.expectEqual(8, both[0].read().insets.?[7]);
    try std.testing.expectEqual(0, both[0].read().density);
    try std.testing.expectEqual(null, both[1].read().insets);
    try std.testing.expectEqual(2, both[1].read().density);

    // The older one, still resumed: it pauses, so that the app saves, and then nothing reaches it.
    both[0].resumed = true;
    both[0].thread = try std.Thread.spawn(.{}, App.run, .{&both[0]});
    both[0].stop();
    both[0].post(.paused, true);
    both[0].stop();
    try std.testing.expectEqualSlices(std.meta.Tag(Event), &.{ .paused, .destroy }, App.got[0..App.len]);
    forget(&both[0]);
    try std.testing.expectEqual(null, glueFrom(env, &java[0]));
    try std.testing.expectEqual(&both[1], glueFrom(env, &java[1]).?);
    forget(&both[1]);
    try std.testing.expectEqual(null, glues);
}

test {
    _ = present;
    _ = touch;
}
