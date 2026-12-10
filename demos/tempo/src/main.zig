//! Tempo: a focus timer and intentions list, drawn entirely on the GPU from Zig.
//!
//! Android starts it as a NativeActivity: the system's own activity, which loads this library
//! and calls ANativeActivity_onCreate. Its callbacks come on Android's main thread and are
//! handed to the app's own thread (app.zig), which owns the window, input and drawing. The main
//! thread waits where Android needs it to: a window or input queue going away must be let go of
//! before the callback returns. (The glue is still's, simplified.)

const std = @import("std");
const c = @import("c");
const app = @import("app.zig");
const jni = @import("jni.zig");
const log = @import("log.zig");
const sync = @import("sync.zig");
const editor = @import("editor.zig");
const notify = @import("notify.zig");

pub const std_options: std.Options = .{ .logFn = log.stdLog };
pub const panic = std.debug.FullPanic(log.panic);

pub const Event = union(enum) {
    window_created: *c.ANativeWindow,
    window_destroyed,
    window_redraw,
    /// The content area changed (the soft keyboard came or went).
    insets_changed,
    /// The soft keyboard's editor holds new text (see editor.zig).
    text_changed,
    input_created: *c.AInputQueue,
    input_destroyed,
    resumed,
    paused,
    destroy,
};

pub const Glue = struct {
    activity: [*c]c.ANativeActivity,
    events: sync.Queue(Event, 32) = .{},
    bell: sync.Bell,
    posted: u32 = 0,
    handled: sync.Counter = .{},
    thread: ?std.Thread = null,
    /// Screen pixels per density-independent pixel.
    density: f32 = 1,
    /// The safe area's top and bottom, pixels (read on the main thread when the window comes).
    insets: [2]i32 = .{ -1, -1 },
    /// The display's maximum supported refresh rate at current resolution (Hz; 0 if unknown).
    max_hz: f32 = 0,
    /// The soft keyboard's height in pixels (written on the main thread, read on the app's).
    ime: i32 = 0,
    /// The text editor the soft keyboard types into (its Java side lives on the main thread).
    editor: editor.Editor = .{},
    /// Whether the status/nav bar icons should be dark (Paper theme = 1, Dark/Frosted = 0).
    bars_light: u8 = 0,
    /// The notification permission was asked for already, this time the app is open.
    asked_notify: bool = false,
    created_at: u64,

    fn post(self: *Glue, event: Event, wait: bool) void {
        if (!self.events.push(event)) {
            log.err("main: event queue full; dropped {t}", .{event});
            return;
        }
        self.posted += 1;
        self.bell.ring();
        if (wait) self.handled.waitFor(self.posted);
    }
};

export fn ANativeActivity_onCreate(activity: [*c]c.ANativeActivity, saved: ?*anyopaque, saved_size: usize) void {
    _ = saved;
    _ = saved_size;
    const created_at = log.now();
    const glue = std.heap.c_allocator.create(Glue) catch {
        c.ANativeActivity_finish(activity);
        return;
    };
    const bell = sync.Bell.open() catch {
        c.ANativeActivity_finish(activity);
        return;
    };
    glue.* = .{ .activity = activity, .bell = bell, .created_at = created_at, .density = density(activity) };
    activity.*.instance = glue;

    const cb = activity.*.callbacks;
    cb.*.onResume = onResume;
    cb.*.onPause = onPause;
    cb.*.onDestroy = onDestroy;
    cb.*.onNativeWindowCreated = onWindowCreated;
    cb.*.onNativeWindowDestroyed = onWindowDestroyed;
    cb.*.onNativeWindowRedrawNeeded = onWindowRedraw;
    cb.*.onNativeWindowResized = onWindowRedraw;
    cb.*.onInputQueueCreated = onInputCreated;
    cb.*.onInputQueueDestroyed = onInputDestroyed;
    cb.*.onContentRectChanged = onContentRectChanged;
    if (!glue.editor.open(onEditor, glue)) log.warn("main: no editor pipe; no soft keyboard", .{});

    glue.thread = std.Thread.spawn(.{}, app.run, .{glue}) catch {
        log.err("main: no app thread", .{});
        c.ANativeActivity_finish(activity);
        return;
    };
}

fn density(activity: [*c]c.ANativeActivity) f32 {
    const config = c.AConfiguration_new() orelse return 1;
    defer c.AConfiguration_delete(config);
    c.AConfiguration_fromAssetManager(config, activity.*.assetManager);
    const dpi = c.AConfiguration_getDensity(config);
    return if (dpi > 0) @as(f32, @floatFromInt(dpi)) / 160.0 else 1;
}

fn glueOf(activity: [*c]c.ANativeActivity) *Glue {
    return @ptrCast(@alignCast(activity.*.instance.?));
}

fn onResume(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    const env = jni.Env{ .e = activity.*.env };
    jni.showStatusBar(env, activity.*.clazz, @atomicLoad(u8, &glue.bars_light, .acquire) != 0);
    // For a session's end and reminders while Tempo is away (notify.zig). Asked once per run;
    // Android itself stops asking after the user says no twice.
    if (!glue.asked_notify and !notify.allowed(env, activity.*.clazz)) {
        glue.asked_notify = true;
        notify.ask(env, activity.*.clazz);
    }
    glue.post(.resumed, false);
}

fn onPause(activity: [*c]c.ANativeActivity) callconv(.c) void {
    glueOf(activity).post(.paused, true);
}

fn onDestroy(activity: [*c]c.ANativeActivity) callconv(.c) void {
    const glue = glueOf(activity);
    glue.post(.destroy, true);
    if (glue.thread) |t| t.join();
    glue.editor.close(.{ .e = activity.*.env });
    glue.bell.close();
    activity.*.instance = null;
    std.heap.c_allocator.destroy(glue);
}

fn onWindowCreated(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    const glue = glueOf(activity);
    const env: jni.Env = .{ .e = activity.*.env };
    if (jni.safeInsets(env, activity.*.clazz)) |i| glue.insets = i;
    const hz = jni.maxRefreshRate(env, activity.*.clazz);
    if (hz >= 30) glue.max_hz = hz;
    glue.post(.{ .window_created = window.? }, true);
}

fn onWindowDestroyed(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    _ = window;
    glueOf(activity).post(.window_destroyed, true);
}

fn onWindowRedraw(activity: [*c]c.ANativeActivity, window: ?*c.ANativeWindow) callconv(.c) void {
    _ = window;
    const glue = glueOf(activity);
    if (jni.safeInsets(.{ .e = activity.*.env }, activity.*.clazz)) |i| glue.insets = i;
    glue.post(.window_redraw, true);
}

fn onContentRectChanged(activity: [*c]c.ANativeActivity, rect: [*c]const c.ARect) callconv(.c) void {
    _ = rect;
    const glue = glueOf(activity);
    if (jni.imeInset(.{ .e = activity.*.env }, activity.*.clazz)) |px| @atomicStore(i32, &glue.ime, px, .release);
    glue.post(.insets_changed, false);
}

/// The editor's commands, on the main thread (see editor.zig); then the keyboard's height,
/// which with the window's size fixed arrives with no content-rect change.
fn onEditor(fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = events;
    const glue: *Glue = @ptrCast(@alignCast(data.?));
    const env: jni.Env = .{ .e = glue.activity.*.env };
    if (glue.editor.serve(env, glue.activity.*.clazz)) glue.post(.text_changed, false);
    if (jni.imeInset(env, glue.activity.*.clazz)) |px| {
        if (px != @atomicLoad(i32, &glue.ime, .acquire)) {
            @atomicStore(i32, &glue.ime, px, .release);
            glue.post(.insets_changed, false);
        }
    }
    return 1;
}

fn onInputCreated(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    glueOf(activity).post(.{ .input_created = queue.? }, true);
}

fn onInputDestroyed(activity: [*c]c.ANativeActivity, queue: ?*c.AInputQueue) callconv(.c) void {
    _ = queue;
    glueOf(activity).post(.input_destroyed, true);
}
