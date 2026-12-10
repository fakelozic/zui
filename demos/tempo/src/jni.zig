//! Calling into Android's Java side through JNI (system bar insets, hiding the status bar,
//! haptics), with the errors a Java exception means turned into Zig errors. From still.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");

pub const Error = error{Java};

pub const Env = struct {
    e: [*c]c.JNIEnv,

    pub fn t(self: Env) *const c.struct_JNINativeInterface {
        return self.e.*;
    }

    /// A Java exception, if one is pending: logged, cleared, and an error.
    pub fn check(self: Env) Error!void {
        if (self.t().ExceptionCheck.?(self.e) == 0) return;
        self.t().ExceptionDescribe.?(self.e);
        self.t().ExceptionClear.?(self.e);
        return error.Java;
    }

    pub fn class(self: Env, name: [*:0]const u8) Error!c.jclass {
        const cls = self.t().FindClass.?(self.e, name);
        try self.check();
        return cls orelse error.Java;
    }

    pub fn classOf(self: Env, obj: c.jobject) c.jclass {
        return self.t().GetObjectClass.?(self.e, obj);
    }

    pub fn method(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jmethodID {
        const m = self.t().GetMethodID.?(self.e, cls, name, sig);
        try self.check();
        return m orelse error.Java;
    }

    pub fn staticMethod(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jmethodID {
        const m = self.t().GetStaticMethodID.?(self.e, cls, name, sig);
        try self.check();
        return m orelse error.Java;
    }

    pub fn string(self: Env, s: [*:0]const u8) Error!c.jstring {
        const js = self.t().NewStringUTF.?(self.e, s);
        try self.check();
        return js orelse error.Java;
    }

    pub fn new(self: Env, cls: c.jclass, ctor: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const obj = self.t().NewObjectA.?(self.e, cls, ctor, args.ptr);
        try self.check();
        return obj orelse error.Java;
    }

    pub fn objectArray(self: Env, cls: c.jclass, items: []const c.jobject) Error!c.jobjectArray {
        const arr = self.t().NewObjectArray.?(self.e, @intCast(items.len), cls, null);
        try self.check();
        for (items, 0..) |item, i| self.t().SetObjectArrayElement.?(self.e, arr, @intCast(i), item);
        try self.check();
        return arr orelse error.Java;
    }

    /// `obj.m(args)` returning an object (null is a valid answer).
    pub fn callObject(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const r = self.t().CallObjectMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn callInt(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!i32 {
        const r = self.t().CallIntMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn callVoid(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!void {
        self.t().CallVoidMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
    }

    pub fn callBoolean(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!bool {
        const r = self.t().CallBooleanMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r != 0;
    }

    pub fn callFloat(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!f32 {
        const r = self.t().CallFloatMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn intArray(self: Env, items: []const c.jint) Error!c.jintArray {
        const arr = self.t().NewIntArray.?(self.e, @intCast(items.len));
        try self.check();
        if (arr == null) return error.Java;
        self.t().SetIntArrayRegion.?(self.e, arr, 0, @intCast(items.len), items.ptr);
        try self.check();
        return arr;
    }

    pub fn longArray(self: Env, items: []const c.jlong) Error!c.jlongArray {
        const arr = self.t().NewLongArray.?(self.e, @intCast(items.len));
        try self.check();
        if (arr == null) return error.Java;
        self.t().SetLongArrayRegion.?(self.e, arr, 0, @intCast(items.len), items.ptr);
        try self.check();
        return arr;
    }

    pub fn deleteGlobal(self: Env, obj: c.jobject) void {
        if (obj != null) self.t().DeleteGlobalRef.?(self.e, obj);
    }

    pub fn staticObjectField(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jobject {
        const f = self.t().GetStaticFieldID.?(self.e, cls, name, sig);
        try self.check();
        const o = self.t().GetStaticObjectField.?(self.e, cls, f);
        try self.check();
        return o;
    }

    pub fn callStaticObject(self: Env, cls: c.jclass, m: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const r = self.t().CallStaticObjectMethodA.?(self.e, cls, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn global(self: Env, obj: c.jobject) c.jobject {
        return self.t().NewGlobalRef.?(self.e, obj);
    }

    /// Local references made between `push` and `pop` are freed at `pop`: for threads that
    /// stay in native code and would otherwise pile them up.
    pub fn push(self: Env, capacity: i32) Error!void {
        if (self.t().PushLocalFrame.?(self.e, capacity) != 0) return error.Java;
    }

    pub fn pop(self: Env) void {
        _ = self.t().PopLocalFrame.?(self.e, null);
    }
};

/// This thread's JNI environment, attaching the thread to the Java VM if it isn't yet.
pub fn attach(vm: [*c]c.JavaVM) Error!Env {
    var env: [*c]c.JNIEnv = null;
    if (vm.*.*.AttachCurrentThread.?(vm, &env, null) != c.JNI_OK) return error.Java;
    return .{ .e = env };
}

pub fn detach(vm: [*c]c.JavaVM) void {
    _ = vm.*.*.DetachCurrentThread.?(vm);
}

pub fn ref(o: c.jobject) c.jvalue {
    return .{ .l = o };
}

pub fn int(i: i32) c.jvalue {
    return .{ .i = i };
}

pub fn long(j: i64) c.jvalue {
    return .{ .j = j };
}

pub fn float(f: f32) c.jvalue {
    return .{ .f = f };
}

pub fn boolean(b: bool) c.jvalue {
    return .{ .z = if (b) 1 else 0 };
}

// ---------------------------------------------------------------------------------------------
// The window, on the main thread.

/// Keeps the status bar visible edge-to-edge over Tempo's canvas, with dark icons on Paper
/// (`light_bg = true`) and light icons on Dark / Frosted (`light_bg = false`).
pub fn showStatusBar(env: Env, activity: c.jobject, light_bg: bool) void {
    configureBars(env, activity, light_bg) catch log.warn("couldn't configure system bars", .{});
}

fn configureBars(env: Env, activity: c.jobject, light_bg: bool) Error!void {
    try env.push(12);
    defer env.pop();
    const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
    const win_cls = env.classOf(window);
    try env.callVoid(window, try env.method(win_cls, "setDecorFitsSystemWindows", "(Z)V"), &.{boolean(false)});
    try env.callVoid(window, try env.method(win_cls, "setStatusBarColor", "(I)V"), &.{int(0)});
    try env.callVoid(window, try env.method(win_cls, "setNavigationBarColor", "(I)V"), &.{int(0)});
    try env.callVoid(window, try env.method(win_cls, "setStatusBarContrastEnforced", "(Z)V"), &.{boolean(false)});
    try env.callVoid(window, try env.method(win_cls, "setNavigationBarContrastEnforced", "(Z)V"), &.{boolean(false)});
    const controller = try env.callObject(window, try env.method(win_cls, "getInsetsController", "()Landroid/view/WindowInsetsController;"), &.{}) orelse return error.Java;
    const types = try env.class("android/view/WindowInsets$Type");
    const status_bars = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "statusBars", "()I"), null);
    try env.check();
    const controller_class = env.classOf(controller);
    try env.callVoid(controller, try env.method(controller_class, "show", "(I)V"), &.{int(status_bars)});
    // APPEARANCE_LIGHT_STATUS_BARS (8) | APPEARANCE_LIGHT_NAVIGATION_BARS (16)
    const mask: i32 = 8 | 16;
    const appearance: i32 = if (light_bg) mask else 0;
    try env.callVoid(controller, try env.method(controller_class, "setSystemBarsAppearance", "(II)V"), &.{ int(appearance), int(mask) });
}

// ---------------------------------------------------------------------------------------------
// Safe area: how much of the window's top and bottom the status bar, camera cutout and gesture
// bar cover (even while hidden), in pixels. Main thread, once the window is attached.

pub fn safeInsets(env: Env, activity: c.jobject) ?[2]i32 {
    return readInsets(env, activity) catch null;
}

fn readInsets(env: Env, activity: c.jobject) Error![2]i32 {
    try env.push(16);
    defer env.pop();
    const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
    const decor = try env.callObject(window, try env.method(env.classOf(window), "getDecorView", "()Landroid/view/View;"), &.{}) orelse return error.Java;
    const wi = try env.callObject(decor, try env.method(try env.class("android/view/View"), "getRootWindowInsets", "()Landroid/view/WindowInsets;"), &.{}) orelse return error.Java;
    const types = try env.class("android/view/WindowInsets$Type");
    const bars = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "systemBars", "()I"), null);
    try env.check();
    const cutout = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "displayCutout", "()I"), null);
    try env.check();
    const insets = try env.callObject(wi, try env.method(env.classOf(wi), "getInsetsIgnoringVisibility", "(I)Landroid/graphics/Insets;"), &.{int(bars | cutout)}) orelse return error.Java;
    const cls = env.classOf(insets);
    const top_f = env.t().GetFieldID.?(env.e, cls, "top", "I");
    try env.check();
    const bottom_f = env.t().GetFieldID.?(env.e, cls, "bottom", "I");
    try env.check();
    return .{ env.t().GetIntField.?(env.e, insets, top_f), env.t().GetIntField.?(env.e, insets, bottom_f) };
}

// ---------------------------------------------------------------------------------------------
// Display refresh rate: ask Android for the highest refresh rate at the current resolution
// (e.g. 90 Hz on Moto G52, 120 Hz on Nothing Phone, 144 Hz on gaming panels). Never cap at 90.

pub fn maxRefreshRate(env: Env, activity: c.jobject) f32 {
    return readMaxHz(env, activity) catch 0;
}

fn readMaxHz(env: Env, activity: c.jobject) Error!f32 {
    try env.push(24);
    defer env.pop();
    const display = try env.callObject(activity, try env.method(env.classOf(activity), "getDisplay", "()Landroid/view/Display;"), &.{}) orelse return error.Java;
    const d_cls = env.classOf(display);
    var best = try env.callFloat(display, try env.method(d_cls, "getRefreshRate", "()F"), &.{});
    const cur_mode = try env.callObject(display, try env.method(d_cls, "getMode", "()Landroid/view/Display$Mode;"), &.{}) orelse return best;
    const m_cls = env.classOf(cur_mode);
    const get_w = try env.method(m_cls, "getPhysicalWidth", "()I");
    const get_h = try env.method(m_cls, "getPhysicalHeight", "()I");
    const get_hz = try env.method(m_cls, "getRefreshRate", "()F");
    const cur_w = try env.callInt(cur_mode, get_w, &.{});
    const cur_h = try env.callInt(cur_mode, get_h, &.{});
    const modes_obj = try env.callObject(display, try env.method(d_cls, "getSupportedModes", "()[Landroid/view/Display$Mode;"), &.{}) orelse return best;
    const modes: c.jobjectArray = @ptrCast(modes_obj);
    const n: usize = @intCast(env.t().GetArrayLength.?(env.e, modes));
    for (0..n) |i| {
        const mode = env.t().GetObjectArrayElement.?(env.e, modes, @intCast(i)) orelse continue;
        try env.check();
        const mw = try env.callInt(mode, get_w, &.{});
        const mh = try env.callInt(mode, get_h, &.{});
        if (mw == cur_w and mh == cur_h) {
            const hz = try env.callFloat(mode, get_hz, &.{});
            if (hz > best) best = hz;
        }
    }
    return best;
}

// ---------------------------------------------------------------------------------------------
// The soft keyboard's height: the root view's IME insets (pixels; 0 while hidden).

pub fn imeInset(env: Env, activity: c.jobject) ?i32 {
    return readIme(env, activity) catch null;
}

fn readIme(env: Env, activity: c.jobject) Error!i32 {
    try env.push(16);
    defer env.pop();
    const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
    const decor = try env.callObject(window, try env.method(env.classOf(window), "getDecorView", "()Landroid/view/View;"), &.{}) orelse return error.Java;
    const wi = try env.callObject(decor, try env.method(try env.class("android/view/View"), "getRootWindowInsets", "()Landroid/view/WindowInsets;"), &.{}) orelse return 0;
    const types = try env.class("android/view/WindowInsets$Type");
    const ime = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "ime", "()I"), null);
    try env.check();
    const insets = try env.callObject(wi, try env.method(env.classOf(wi), "getInsets", "(I)Landroid/graphics/Insets;"), &.{int(ime)}) orelse return 0;
    const bottom_f = env.t().GetFieldID.?(env.e, env.classOf(insets), "bottom", "I");
    try env.check();
    return env.t().GetIntField.?(env.e, insets, bottom_f);
}

// ---------------------------------------------------------------------------------------------
// Tuned haptics: probes VibratorManager capabilities (composition primitives vs amplitude vs
// short ERM impulses) and caches VibrationEffect objects so Moto and Nothing motors feel crisp
// and tight instead of buzzy. Rate-limits rapid micro-detents so scrubbing never smears.

pub const Haptic = enum(u8) {
    detent = 0,
    tick = 1,
    click = 2,
    pop = 3,
    rise = 4,
    confirm = 5,
};

pub const Haptics = struct {
    const count = @typeInfo(Haptic).@"enum".field_names.len;

    vibrator: c.jobject = null,
    vibrate_m: c.jmethodID = null,
    vibrate_attrs_m: c.jmethodID = null,
    attrs: c.jobject = null,
    effects: [count]c.jobject = @splat(null),

    /// Fallback if Vibrator service is unavailable.
    view: c.jobject = null,
    perform: c.jmethodID = null,

    inited: bool = false,
    broken: bool = false,
    last_micro_ns: u64 = 0,

    pub fn feel(self: *Haptics, env: Env, activity: c.jobject, kind: Haptic) void {
        if (self.broken) return;
        // Rate-limit high-frequency micro-ticks (dial scrub, 3D Touch hover, drag reorder)
        // so cheap ERM / loose LRA motors never smear into a muddy buzz.
        if (kind == .detent or kind == .rise) {
            const now = log.now();
            if (now -| self.last_micro_ns < 24 * std.time.ns_per_ms) return;
            self.last_micro_ns = now;
        }
        if (!self.inited) {
            self.inited = true;
            self.initVibrator(env, activity) catch |e| {
                log.warn("haptics: vibrator setup failed ({t}), falling back to View", .{e});
                self.initView(env, activity) catch {
                    self.broken = true;
                    return;
                };
            };
        }
        if (self.vibrator != null) {
            const eff = self.effects[@intFromEnum(kind)] orelse return;
            if (self.vibrate_attrs_m != null and self.attrs != null) {
                env.callVoid(self.vibrator, self.vibrate_attrs_m, &.{ ref(eff), ref(self.attrs) }) catch {
                    self.broken = true;
                };
            } else if (self.vibrate_m != null) {
                env.callVoid(self.vibrator, self.vibrate_m, &.{ref(eff)}) catch {
                    self.broken = true;
                };
            }
            return;
        }
        if (self.view != null and self.perform != null) {
            const code: i32 = switch (kind) {
                .detent, .tick, .rise => 4, // CLOCK_TICK
                .click => 1, // VIRTUAL_KEY
                .pop => 23, // GESTURE_THRESHOLD_ACTIVATE
                .confirm => 16, // CONFIRM
            };
            _ = env.t().CallBooleanMethodA.?(env.e, self.view, self.perform, &[_]c.jvalue{int(code)});
            env.check() catch {
                self.broken = true;
            };
        }
    }

    pub fn deinit(self: *Haptics, env: Env) void {
        for (&self.effects) |*e| {
            env.deleteGlobal(e.*);
            e.* = null;
        }
        env.deleteGlobal(self.attrs);
        self.attrs = null;
        env.deleteGlobal(self.vibrator);
        self.vibrator = null;
        env.deleteGlobal(self.view);
        self.view = null;
        self.inited = false;
    }

    fn initVibrator(self: *Haptics, env: Env, activity: c.jobject) Error!void {
        try env.push(48);
        defer env.pop();
        const svc_name = try env.string("vibrator_manager");
        const vm = try env.callObject(activity, try env.method(env.classOf(activity), "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;"), &.{ref(svc_name)}) orelse return error.Java;
        const vib = try env.callObject(vm, try env.method(env.classOf(vm), "getDefaultVibrator", "()Landroid/os/Vibrator;"), &.{}) orelse return error.Java;
        const v_cls = env.classOf(vib);
        if (!try env.callBoolean(vib, try env.method(v_cls, "hasVibrator", "()Z"), &.{})) return error.Java;

        const has_amp = env.callBoolean(vib, try env.method(v_cls, "hasAmplitudeControl", "()Z"), &.{}) catch false;

        // Check HAL primitive support: CLICK=1, QUICK_RISE=4, TICK=7, LOW_TICK=8.
        const are_prim_m = env.method(v_cls, "areAllPrimitivesSupported", "([I)Z") catch null;
        const has_click = self.probePrim(env, vib, are_prim_m, &.{ 1, 7 });
        const has_low_tick = self.probePrim(env, vib, are_prim_m, &.{8});
        const has_rise = self.probePrim(env, vib, are_prim_m, &.{4});

        const ve_cls = try env.class("android/os/VibrationEffect");
        if (has_click) {
            const comp_start = try env.staticMethod(ve_cls, "startComposition", "()Landroid/os/VibrationEffect$Composition;");
            const comp_cls = try env.class("android/os/VibrationEffect$Composition");
            const add2 = try env.method(comp_cls, "addPrimitive", "(IF)Landroid/os/VibrationEffect$Composition;");
            const add3 = try env.method(comp_cls, "addPrimitive", "(IFI)Landroid/os/VibrationEffect$Composition;");
            const compose = try env.method(comp_cls, "compose", "()Landroid/os/VibrationEffect;");

            // Scaled gently (0.22..0.62) so LRA motors (Nothing, Pixel, etc.) feel crisp, never buzzy.
            self.effects[@intFromEnum(Haptic.detent)] = try buildPrim1(env, ve_cls, comp_start, add2, compose, if (has_low_tick) 8 else 7, if (has_low_tick) 0.24 else 0.18);
            self.effects[@intFromEnum(Haptic.tick)] = try buildPrim1(env, ve_cls, comp_start, add2, compose, 7, 0.36);
            self.effects[@intFromEnum(Haptic.click)] = try buildPrim1(env, ve_cls, comp_start, add2, compose, 1, 0.46);
            self.effects[@intFromEnum(Haptic.pop)] = try buildPrim1(env, ve_cls, comp_start, add2, compose, 1, 0.62);
            self.effects[@intFromEnum(Haptic.rise)] = try buildPrim1(env, ve_cls, comp_start, add2, compose, if (has_rise) 4 else 7, 0.38);
            // Confirm: crisp double-tap composition.
            const comp = try env.callStaticObject(ve_cls, comp_start, &.{}) orelse return error.Java;
            _ = try env.callObject(comp, add2, &.{ int(if (has_low_tick) 8 else 7), float(0.35) });
            _ = try env.callObject(comp, add3, &.{ int(1), float(0.58), int(34) });
            const eff = try env.callObject(comp, compose, &.{}) orelse return error.Java;
            self.effects[@intFromEnum(Haptic.confirm)] = env.global(eff);
        } else {
            // Short razor-clean impulses for Moto ERM / amplitude-only motors (never 30-50ms buzzes).
            const one_shot = try env.staticMethod(ve_cls, "createOneShot", "(JI)Landroid/os/VibrationEffect;");
            if (has_amp) {
                const wave = try env.staticMethod(ve_cls, "createWaveform", "([J[II)Landroid/os/VibrationEffect;");
                self.effects[@intFromEnum(Haptic.detent)] = try buildShot(env, ve_cls, one_shot, 7, 72);
                self.effects[@intFromEnum(Haptic.tick)] = try buildShot(env, ve_cls, one_shot, 10, 118);
                self.effects[@intFromEnum(Haptic.click)] = try buildShot(env, ve_cls, one_shot, 12, 152);
                self.effects[@intFromEnum(Haptic.pop)] = try buildShot(env, ve_cls, one_shot, 15, 196);
                self.effects[@intFromEnum(Haptic.rise)] = try buildShot(env, ve_cls, one_shot, 9, 108);
                const times = try env.longArray(&.{ 0, 8, 30, 12 });
                const amps = try env.intArray(&.{ 0, 115, 0, 185 });
                const eff = try env.callStaticObject(ve_cls, wave, &.{ ref(times), ref(amps), int(-1) }) orelse return error.Java;
                self.effects[@intFromEnum(Haptic.confirm)] = env.global(eff);
            } else {
                const wave = try env.staticMethod(ve_cls, "createWaveform", "([JI)Landroid/os/VibrationEffect;");
                self.effects[@intFromEnum(Haptic.detent)] = try buildShot(env, ve_cls, one_shot, 8, -1);
                self.effects[@intFromEnum(Haptic.tick)] = try buildShot(env, ve_cls, one_shot, 11, -1);
                self.effects[@intFromEnum(Haptic.click)] = try buildShot(env, ve_cls, one_shot, 13, -1);
                self.effects[@intFromEnum(Haptic.pop)] = try buildShot(env, ve_cls, one_shot, 17, -1);
                self.effects[@intFromEnum(Haptic.rise)] = try buildShot(env, ve_cls, one_shot, 9, -1);
                const times = try env.longArray(&.{ 0, 9, 36, 13 });
                const eff = try env.callStaticObject(ve_cls, wave, &.{ ref(times), int(-1) }) orelse return error.Java;
                self.effects[@intFromEnum(Haptic.confirm)] = env.global(eff);
            }
        }

        // Route through USAGE_TOUCH (18) on API 33+ for low-latency touch feedback path.
        self.vibrate_m = try env.method(v_cls, "vibrate", "(Landroid/os/VibrationEffect;)V");
        if (env.method(v_cls, "vibrate", "(Landroid/os/VibrationEffect;Landroid/os/VibrationAttributes;)V")) |va_m| {
            if (buildTouchAttrs(env)) |attrs| {
                self.vibrate_attrs_m = va_m;
                self.attrs = attrs;
            } else |_| {}
        } else |_| {}

        self.vibrator = env.global(vib);
        log.info("haptics: ready (primitives={}, low_tick={}, amp={}, touch_attrs={})", .{
            has_click, has_low_tick, has_amp, self.attrs != null,
        });
    }

    fn probePrim(_: *Haptics, env: Env, vib: c.jobject, m: ?c.jmethodID, ids: []const c.jint) bool {
        const meth = m orelse return false;
        const arr = env.intArray(ids) catch return false;
        return env.callBoolean(vib, meth, &.{ref(arr)}) catch false;
    }

    fn initView(self: *Haptics, env: Env, activity: c.jobject) Error!void {
        try env.push(8);
        defer env.pop();
        const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
        const decor = try env.callObject(window, try env.method(env.classOf(window), "getDecorView", "()Landroid/view/View;"), &.{}) orelse return error.Java;
        self.perform = try env.method(try env.class("android/view/View"), "performHapticFeedback", "(I)Z");
        self.view = env.global(decor);
    }
};

fn buildPrim1(env: Env, ve_cls: c.jclass, comp_start: c.jmethodID, add2: c.jmethodID, compose: c.jmethodID, id: i32, scale: f32) Error!c.jobject {
    const comp = try env.callStaticObject(ve_cls, comp_start, &.{}) orelse return error.Java;
    _ = try env.callObject(comp, add2, &.{ int(id), float(scale) });
    const eff = try env.callObject(comp, compose, &.{}) orelse return error.Java;
    return env.global(eff);
}

fn buildShot(env: Env, ve_cls: c.jclass, one_shot: c.jmethodID, dur_ms: i64, amp: i32) Error!c.jobject {
    const eff = try env.callStaticObject(ve_cls, one_shot, &.{ long(dur_ms), int(amp) }) orelse return error.Java;
    return env.global(eff);
}

fn buildTouchAttrs(env: Env) Error!c.jobject {
    const b_cls = try env.class("android/os/VibrationAttributes$Builder");
    const ctor = try env.method(b_cls, "<init>", "()V");
    const b = try env.new(b_cls, ctor, &.{});
    _ = try env.callObject(b, try env.method(b_cls, "setUsage", "(I)Landroid/os/VibrationAttributes$Builder;"), &.{int(18)});
    const attrs = try env.callObject(b, try env.method(b_cls, "build", "()Landroid/os/VibrationAttributes;"), &.{}) orelse return error.Java;
    return env.global(attrs);
}
