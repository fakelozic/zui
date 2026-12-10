//! The soft keyboard, through a real text editor. Android (11 and later, and firmly by 17)
//! shows the IME only for a "served" view: a focused view that is a text editor. NativeActivity's
//! own content view is not one, so `ANativeActivity_showSoftInput` is ignored ("view ... is not
//! served"). With no Java code of our own, the app makes a stock `EditText` through JNI, adds it
//! to the window (1x1 px, invisible), focuses it and asks for the keyboard for it. The IME then
//! types into that editor, and its text is read back (polled while the Quick-Add sheet is open:
//! a TextWatcher would need a Java class) and mirrored into the sheet's own field, which is what
//! is drawn. Text the app changes itself (quick-fill chips, keys from a hardware keyboard) is
//! written into the editor, so the two stay one.
//!
//! Every Java call must happen on the main (UI) thread: the app thread raises command bits and
//! writes a byte into a pipe that the main thread's looper watches.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const sync = @import("sync.zig");
const linux = std.os.linux;

pub const cap = 56;

pub const Cmd = struct {
    pub const show: u32 = 1;
    pub const hide: u32 = 2;
    pub const set: u32 = 4;
    pub const poll: u32 = 8;
    pub const bars_light: u32 = 16;
    pub const bars_dark: u32 = 32;
};

pub const Editor = struct {
    pipe: [2]i32 = .{ -1, -1 },
    /// Commands waiting for the main thread (bits of `Cmd`).
    want: u32 = 0,
    lock: sync.Mutex = .{},
    /// App to main: the text to put in the editor (under `lock`).
    out: [cap]u8 = undefined,
    out_len: usize = 0,
    /// Main to app: the editor's text when it last changed (under `lock`).
    in: [cap]u8 = undefined,
    in_len: usize = 0,

    // The main thread's own.
    edit: c.jobject = null,
    imm: c.jobject = null,
    last: [cap]u8 = undefined,
    last_len: usize = 0,
    shown: bool = false,
    want_shown: bool = false,

    /// Opens the pipe and watches it from the calling (main) thread's looper.
    pub fn open(e: *Editor, callback: c.ALooper_callbackFunc, data: ?*anyopaque) bool {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return false;
        e.pipe = fds;
        const looper = c.ALooper_forThread() orelse return false;
        _ = c.ALooper_addFd(looper, fds[0], 0, c.ALOOPER_EVENT_INPUT, callback, data);
        return true;
    }

    pub fn close(e: *Editor, env: jni.Env) void {
        if (e.pipe[0] >= 0) {
            if (c.ALooper_forThread()) |looper| _ = c.ALooper_removeFd(looper, e.pipe[0]);
            _ = linux.close(e.pipe[0]);
            _ = linux.close(e.pipe[1]);
        }
        e.pipe = .{ -1, -1 };
        env.deleteGlobal(e.edit);
        env.deleteGlobal(e.imm);
        e.edit = null;
        e.imm = null;
    }

    /// App thread: asks the main thread for `cmd`; with `Cmd.set`, `text` goes into the editor.
    pub fn send(e: *Editor, cmd: u32, text: []const u8) void {
        if (cmd & Cmd.set != 0) {
            e.lock.lock();
            const n = @min(text.len, cap);
            @memcpy(e.out[0..n], text[0..n]);
            e.out_len = n;
            e.lock.unlock();
        }
        _ = @atomicRmw(u32, &e.want, .Or, cmd, .acq_rel);
        if (e.pipe[1] >= 0) {
            const b = [1]u8{1};
            _ = linux.write(e.pipe[1], &b, 1);
        }
    }

    /// App thread: the editor's latest text into `dst` (returns its length).
    pub fn take(e: *Editor, dst: []u8) usize {
        e.lock.lock();
        defer e.lock.unlock();
        const n = @min(e.in_len, dst.len);
        @memcpy(dst[0..n], e.in[0..n]);
        return n;
    }

    /// Main thread: carries out what was asked. True when the editor's text changed.
    pub fn serve(e: *Editor, env: jni.Env, activity: c.jobject) bool {
        var drain: [64]u8 = undefined;
        while (true) {
            const r = linux.read(e.pipe[0], &drain, drain.len);
            if (linux.errno(r) != .SUCCESS or r == 0) break;
        }
        const cmd = @atomicRmw(u32, &e.want, .Xchg, 0, .acq_rel);
        if (cmd == 0) return false;
        return e.run(env, activity, cmd) catch |err| {
            log.warn("editor: {t}", .{err});
            return false;
        };
    }

    fn run(e: *Editor, env: jni.Env, activity: c.jobject, cmd: u32) jni.Error!bool {
        try env.push(32);
        defer env.pop();
        if (cmd & (Cmd.bars_light | Cmd.bars_dark) != 0) {
            jni.showStatusBar(env, activity, (cmd & Cmd.bars_light) != 0);
        }
        if (cmd & (Cmd.show | Cmd.set) != 0) try e.ensure(env, activity);
        if (e.edit == null) return false;
        const view = try env.class("android/view/View");
        if (cmd & Cmd.set != 0) {
            var buf: [cap + 1]u8 = undefined;
            e.lock.lock();
            const n = e.out_len;
            @memcpy(buf[0..n], e.out[0..n]);
            e.lock.unlock();
            buf[n] = 0;
            const s = try env.string(@ptrCast(&buf));
            const tv = try env.class("android/widget/TextView");
            try env.callVoid(e.edit, try env.method(tv, "setText", "(Ljava/lang/CharSequence;)V"), &.{jni.ref(s)});
            const units = env.t().GetStringLength.?(env.e, s);
            try env.callVoid(e.edit, try env.method(try env.class("android/widget/EditText"), "setSelection", "(I)V"), &.{jni.int(units)});
            @memcpy(e.last[0..n], buf[0..n]);
            e.last_len = n;
        }
        if (cmd & Cmd.hide != 0) {
            e.want_shown = false;
            const token = try env.callObject(e.edit, try env.method(view, "getWindowToken", "()Landroid/os/IBinder;"), &.{});
            if (token != null) _ = try env.callBoolean(e.imm, try env.method(env.classOf(e.imm), "hideSoftInputFromWindow", "(Landroid/os/IBinder;I)Z"), &.{ jni.ref(token), jni.int(0) });
            try env.callVoid(e.edit, try env.method(view, "clearFocus", "()V"), &.{});
            e.shown = false;
        }
        if (cmd & Cmd.show != 0) e.want_shown = true;
        // Shown when asked, and again on polls until the IME takes it (a just-added view is
        // served only once focus has gone through a layout pass).
        if (e.want_shown and !e.shown and cmd & (Cmd.show | Cmd.poll) != 0) {
            _ = try env.callBoolean(e.edit, try env.method(view, "requestFocus", "()Z"), &.{});
            e.shown = try env.callBoolean(e.imm, try env.method(env.classOf(e.imm), "showSoftInput", "(Landroid/view/View;I)Z"), &.{ jni.ref(e.edit), jni.int(0) });
            if (!e.shown) {
                // Android 11+: the insets controller shows it once the view is served.
                const ctl = try env.callObject(e.edit, try env.method(view, "getWindowInsetsController", "()Landroid/view/WindowInsetsController;"), &.{});
                if (ctl != null) {
                    const types = try env.class("android/view/WindowInsets$Type");
                    const ime = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "ime", "()I"), null);
                    try env.check();
                    try env.callVoid(ctl, try env.method(env.classOf(ctl), "show", "(I)V"), &.{jni.int(ime)});
                }
            }
            log.info("editor: keyboard {s}", .{if (e.shown) "shown" else "requested"});
        }
        if (cmd & Cmd.poll != 0) {
            const tv = try env.class("android/widget/TextView");
            const editable = try env.callObject(e.edit, try env.method(tv, "getText", "()Ljava/lang/CharSequence;"), &.{}) orelse return false;
            const str = try env.callObject(editable, try env.method(try env.class("java/lang/Object"), "toString", "()Ljava/lang/String;"), &.{}) orelse return false;
            const chars = env.t().GetStringUTFChars.?(env.e, str, null) orelse return false;
            defer env.t().ReleaseStringUTFChars.?(env.e, str, chars);
            const full = std.mem.span(chars);
            // Whole characters only: cut on a UTF-8 boundary.
            var n = @min(full.len, cap);
            while (n > 0 and n < full.len and full[n] & 0xC0 == 0x80) n -= 1;
            if (n == e.last_len and std.mem.eql(u8, full[0..n], e.last[0..n])) return false;
            @memcpy(e.last[0..n], full[0..n]);
            e.last_len = n;
            e.lock.lock();
            @memcpy(e.in[0..n], full[0..n]);
            e.in_len = n;
            e.lock.unlock();
            return true;
        }
        return false;
    }

    /// Makes the editor once: a single-line, sentence-case EditText of `cap` characters at
    /// most, 1x1 px and invisible, in the activity's window (which keeps its size when the
    /// keyboard comes: the app reads the keyboard's height and moves the sheet itself).
    fn ensure(e: *Editor, env: jni.Env, activity: c.jobject) jni.Error!void {
        if (e.edit != null) return;
        const ctx_name = try env.string("input_method");
        const imm = try env.callObject(activity, try env.method(env.classOf(activity), "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;"), &.{jni.ref(ctx_name)}) orelse return error.Java;
        const et = try env.class("android/widget/EditText");
        const edit = try env.new(et, try env.method(et, "<init>", "(Landroid/content/Context;)V"), &.{jni.ref(activity)});
        const tv = try env.class("android/widget/TextView");
        const view = try env.class("android/view/View");
        try env.callVoid(edit, try env.method(tv, "setSingleLine", "(Z)V"), &.{.{ .z = 1 }});
        // TYPE_CLASS_TEXT | TYPE_TEXT_FLAG_CAP_SENTENCES
        try env.callVoid(edit, try env.method(tv, "setInputType", "(I)V"), &.{jni.int(0x4001)});
        // IME_ACTION_DONE | IME_FLAG_NO_EXTRACT_UI (no full-screen editor in landscape)
        try env.callVoid(edit, try env.method(tv, "setImeOptions", "(I)V"), &.{jni.int(0x10000006)});
        const lf = try env.class("android/text/InputFilter$LengthFilter");
        const filter = try env.new(lf, try env.method(lf, "<init>", "(I)V"), &.{jni.int(cap)});
        const filters = try env.objectArray(try env.class("android/text/InputFilter"), &.{filter});
        try env.callVoid(edit, try env.method(tv, "setFilters", "([Landroid/text/InputFilter;)V"), &.{jni.ref(filters)});
        try env.callVoid(edit, try env.method(view, "setAlpha", "(F)V"), &.{jni.float(0)});
        try env.callVoid(edit, try env.method(tv, "setCursorVisible", "(Z)V"), &.{.{ .z = 0 }});
        try env.callVoid(edit, try env.method(view, "setFocusableInTouchMode", "(Z)V"), &.{.{ .z = 1 }});
        const lp = try env.class("android/view/ViewGroup$LayoutParams");
        const params = try env.new(lp, try env.method(lp, "<init>", "(II)V"), &.{ jni.int(1), jni.int(1) });
        try env.callVoid(activity, try env.method(env.classOf(activity), "addContentView", "(Landroid/view/View;Landroid/view/ViewGroup$LayoutParams;)V"), &.{ jni.ref(edit), jni.ref(params) });
        const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
        // SOFT_INPUT_ADJUST_NOTHING
        try env.callVoid(window, try env.method(env.classOf(window), "setSoftInputMode", "(I)V"), &.{jni.int(0x30)});
        e.edit = env.global(edit);
        e.imm = env.global(imm);
        e.last_len = 0;
        log.info("editor: made the text editor for the soft keyboard", .{});
    }
};
