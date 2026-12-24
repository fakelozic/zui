//! The NDK functions and types the Android runner uses, declared by hand from the NDK 30 headers
//! (`sysroot/usr/include/android/`: native_activity.h, native_window.h, rect.h, input.h,
//! looper.h, choreographer.h, log.h, window.h). zui has no translate-c step, and these few
//! dozen lines are easier to check against the headers than a generated module.
//!
//! The libraries: libandroid (activity, input, looper, choreographer), libnativewindow
//! (`ANativeWindow_*`), liblog. The app's build links them; the declarations name no library.

/// A window surface (`<android/native_window.h>`).
pub const ANativeWindow = opaque {};
/// The activity's input events (`<android/input.h>`).
pub const AInputQueue = opaque {};
/// One input event (`<android/input.h>`).
pub const AInputEvent = opaque {};
/// A thread's event loop (`<android/looper.h>`).
pub const ALooper = opaque {};
/// Vsync callbacks for a looper thread (`<android/choreographer.h>`).
pub const AChoreographer = opaque {};
/// What a vsync callback is told: its frame timelines (API 33).
pub const AChoreographerFrameCallbackData = opaque {};
/// The APK's assets (unused by zui; it is a field of `ANativeActivity`).
pub const AAssetManager = opaque {};

/// native_activity.h. Only `callbacks`, `clazz`, `instance` and `internalDataPath` are used; the
/// JNI pointers are kept opaque (the Kotlin host does the Java side). `clazz` is a reference to the
/// Java activity itself.
pub const ANativeActivity = extern struct {
    callbacks: *Callbacks,
    vm: ?*anyopaque,
    env: ?*anyopaque,
    clazz: ?*anyopaque,
    internalDataPath: ?[*:0]const u8,
    externalDataPath: ?[*:0]const u8,
    sdkVersion: i32,
    instance: ?*anyopaque,
    assetManager: ?*AAssetManager,
    obbPath: ?[*:0]const u8,
};

/// jni.h: a `JNIEnv*` points to a pointer to the table of its functions. Only one is used.
pub const JniEnv = *const *const JniTable;
/// `JNINativeInterface` up to the one that is used, after 4 reserved places and 20 functions.
pub const JniTable = extern struct {
    before: [24]?*const anyopaque,
    /// Whether two references are to the same object.
    IsSameObject: *const fn (JniEnv, ?*anyopaque, ?*anyopaque) callconv(.c) u8,
};

/// `ANativeActivityCallbacks`, in the header's order. All are called on the main thread.
pub const Callbacks = extern struct {
    onStart: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onResume: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onSaveInstanceState: ?*const fn (*ANativeActivity, *usize) callconv(.c) ?*anyopaque = null,
    onPause: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onStop: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onDestroy: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onWindowFocusChanged: ?*const fn (*ANativeActivity, c_int) callconv(.c) void = null,
    onNativeWindowCreated: ?*const fn (*ANativeActivity, *ANativeWindow) callconv(.c) void = null,
    onNativeWindowResized: ?*const fn (*ANativeActivity, *ANativeWindow) callconv(.c) void = null,
    onNativeWindowRedrawNeeded: ?*const fn (*ANativeActivity, *ANativeWindow) callconv(.c) void = null,
    onNativeWindowDestroyed: ?*const fn (*ANativeActivity, *ANativeWindow) callconv(.c) void = null,
    onInputQueueCreated: ?*const fn (*ANativeActivity, *AInputQueue) callconv(.c) void = null,
    onInputQueueDestroyed: ?*const fn (*ANativeActivity, *AInputQueue) callconv(.c) void = null,
    onContentRectChanged: ?*const fn (*ANativeActivity, *const ARect) callconv(.c) void = null,
    onConfigurationChanged: ?*const fn (*ANativeActivity) callconv(.c) void = null,
    onLowMemory: ?*const fn (*ANativeActivity) callconv(.c) void = null,
};

/// Asks the activity to finish.
pub extern fn ANativeActivity_finish(activity: *ANativeActivity) void;

// ── window (libnativewindow) ─────────────────────────────────────────────────────────────────

/// A rectangle in pixels, right and bottom exclusive (`<android/rect.h>`).
pub const ARect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

/// A locked window buffer: its size, stride and pixels.
pub const ANativeWindow_Buffer = extern struct {
    width: i32,
    height: i32,
    /// Pixels per row, not bytes.
    stride: i32,
    format: i32,
    bits: ?*anyopaque,
    reserved: [6]u32,
};

/// `AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM`: bytes R, G, B, A.
pub const format_rgba_8888: i32 = 1;
/// `AHARDWAREBUFFER_FORMAT_R8G8B8X8_UNORM` (`WINDOW_FORMAT_RGBX_8888`): bytes R, G, B, unused.
pub const format_rgbx_8888: i32 = 2;
/// `AHARDWAREBUFFER_FORMAT_R5G6B5_UNORM` (`WINDOW_FORMAT_RGB_565`): 16 bits a pixel.
pub const format_rgb_565: i32 = 4;

/// Takes a reference to a window.
pub extern fn ANativeWindow_acquire(window: *ANativeWindow) void;
/// Drops a reference taken with `ANativeWindow_acquire`.
pub extern fn ANativeWindow_release(window: *ANativeWindow) void;
/// The window's width in pixels (or the buffers' set by `setBuffersGeometry`).
pub extern fn ANativeWindow_getWidth(window: *ANativeWindow) i32;
/// The window's height in pixels (or the buffers').
pub extern fn ANativeWindow_getHeight(window: *ANativeWindow) i32;
/// Sets the size and format of the buffers `lock` gives; 0 × 0 is the window's own size.
pub extern fn ANativeWindow_setBuffersGeometry(window: *ANativeWindow, width: i32, height: i32, format: i32) i32;
/// Takes the next buffer to write with the CPU; `dirty` is widened to what must be redrawn.
pub extern fn ANativeWindow_lock(window: *ANativeWindow, out: *ANativeWindow_Buffer, dirty: ?*ARect) i32;
/// Shows the buffer taken by `lock`.
pub extern fn ANativeWindow_unlockAndPost(window: *ANativeWindow) i32;

// ── input ────────────────────────────────────────────────────────────────────────────────────

/// `AINPUT_EVENT_TYPE_KEY`.
pub const input_event_type_key: i32 = 1;
/// `AINPUT_EVENT_TYPE_MOTION`: a touch, mouse or stylus.
pub const input_event_type_motion: i32 = 2;

/// `AMOTION_EVENT_ACTION_MASK`: the action's kind.
pub const motion_action_mask: i32 = 0xff;
/// `AMOTION_EVENT_ACTION_POINTER_INDEX_MASK`: which pointer went down or up.
pub const motion_action_pointer_index_mask: i32 = 0xff00;
/// `AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT`.
pub const motion_action_pointer_index_shift: u5 = 8;
/// `AMOTION_EVENT_ACTION_DOWN`: the first finger.
pub const motion_action_down: i32 = 0;
/// `AMOTION_EVENT_ACTION_UP`: the last finger.
pub const motion_action_up: i32 = 1;
/// `AMOTION_EVENT_ACTION_MOVE`.
pub const motion_action_move: i32 = 2;
/// `AMOTION_EVENT_ACTION_CANCEL`: the gesture was taken away.
pub const motion_action_cancel: i32 = 3;
/// `AMOTION_EVENT_ACTION_POINTER_DOWN`: another finger.
pub const motion_action_pointer_down: i32 = 5;
/// `AMOTION_EVENT_ACTION_POINTER_UP`: a finger, not the last.
pub const motion_action_pointer_up: i32 = 6;
/// Java's `MotionEvent.FLAG_CANCELED` (Android 13+: a rejected touch, such as a palm). The NDK
/// header has no name for it.
pub const motion_flag_canceled: i32 = 0x20;

/// Key or motion.
pub extern fn AInputEvent_getType(event: *const AInputEvent) i32;
/// The action and, for pointer down and up, the pointer's index.
pub extern fn AMotionEvent_getAction(event: *const AInputEvent) i32;
/// `AMOTION_EVENT_FLAG_*`.
pub extern fn AMotionEvent_getFlags(event: *const AInputEvent) i32;
/// When it happened, `CLOCK_MONOTONIC` ns.
pub extern fn AMotionEvent_getEventTime(event: *const AInputEvent) i64;
/// How many pointers are down.
pub extern fn AMotionEvent_getPointerCount(event: *const AInputEvent) usize;
/// A pointer's id, the same through its gesture.
pub extern fn AMotionEvent_getPointerId(event: *const AInputEvent, index: usize) i32;
/// A pointer's x in window pixels.
pub extern fn AMotionEvent_getX(event: *const AInputEvent, index: usize) f32;
/// A pointer's y in window pixels.
pub extern fn AMotionEvent_getY(event: *const AInputEvent, index: usize) f32;
/// How many older positions a move batched.
pub extern fn AMotionEvent_getHistorySize(event: *const AInputEvent) usize;
/// A batched x.
pub extern fn AMotionEvent_getHistoricalX(event: *const AInputEvent, index: usize, pos: usize) f32;
/// A batched y.
pub extern fn AMotionEvent_getHistoricalY(event: *const AInputEvent, index: usize, pos: usize) f32;
/// A batched position's time.
pub extern fn AMotionEvent_getHistoricalEventTime(event: *const AInputEvent, pos: usize) i64;

/// Wakes `looper` with `ident` when events come.
pub extern fn AInputQueue_attachLooper(queue: *AInputQueue, looper: *ALooper, ident: c_int, callback: ?LooperCallback, data: ?*anyopaque) void;
/// Stops waking the looper.
pub extern fn AInputQueue_detachLooper(queue: *AInputQueue) void;
/// The next event, or a negative number when there is none.
pub extern fn AInputQueue_getEvent(queue: *AInputQueue, out: *?*AInputEvent) i32;
/// Gives the IME the event first; non-zero means it took it.
pub extern fn AInputQueue_preDispatchEvent(queue: *AInputQueue, event: *AInputEvent) i32;
/// Says the event was handled (or not).
pub extern fn AInputQueue_finishEvent(queue: *AInputQueue, event: *AInputEvent, handled: c_int) void;

// ── looper ───────────────────────────────────────────────────────────────────────────────────

/// Called by `ALooper_pollOnce` for an fd added with a callback.
pub const LooperCallback = *const fn (fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int;

/// `ALOOPER_PREPARE_ALLOW_NON_CALLBACKS`: fds may be added without a callback.
pub const looper_prepare_allow_non_callbacks: c_int = 1;
/// `ALOOPER_POLL_WAKE`: woken by `ALooper_wake`.
pub const looper_poll_wake: c_int = -1;
/// `ALOOPER_POLL_CALLBACK`: callbacks ran.
pub const looper_poll_callback: c_int = -2;
/// `ALOOPER_POLL_TIMEOUT`.
pub const looper_poll_timeout: c_int = -3;
/// `ALOOPER_POLL_ERROR`: the poll failed.
pub const looper_poll_error: c_int = -4;
/// `ALOOPER_EVENT_INPUT`: the fd can be read.
pub const looper_event_input: c_int = 1;

/// The calling thread's looper, made if it has none.
pub extern fn ALooper_prepare(opts: c_int) ?*ALooper;
/// Waits up to `timeout` ms for one fd or callback; returns its ident or a `looper_poll_*`.
pub extern fn ALooper_pollOnce(timeout_ms: c_int, out_fd: ?*c_int, out_events: ?*c_int, out_data: ?*?*anyopaque) c_int;
/// Watches an fd: `ident` is what `pollOnce` returns for it when there is no callback.
pub extern fn ALooper_addFd(looper: *ALooper, fd: c_int, ident: c_int, events: c_int, callback: ?LooperCallback, data: ?*anyopaque) c_int;
/// Stops watching an fd.
pub extern fn ALooper_removeFd(looper: *ALooper, fd: c_int) c_int;

// ── choreographer ────────────────────────────────────────────────────────────────────────────

/// `AChoreographer_postFrameCallback64`'s callback: the vsync's time in ns.
pub const FrameCallback64 = *const fn (frame_ns: i64, data: ?*anyopaque) callconv(.c) void;
/// `AChoreographer_postVsyncCallback`'s callback (API 33): the frame timelines.
pub const VsyncCallback = *const fn (data: ?*const AChoreographerFrameCallbackData, user: ?*anyopaque) callconv(.c) void;
/// The display's new vsync period in ns (API 30).
pub const RefreshRateCallback = *const fn (period_ns: i64, data: ?*anyopaque) callconv(.c) void;

/// API 24: one per looper thread; call on the thread that will receive the callbacks.
pub extern fn AChoreographer_getInstance() ?*AChoreographer;
/// API 29.
pub extern fn AChoreographer_postFrameCallback64(ch: *AChoreographer, callback: FrameCallback64, data: ?*anyopaque) void;
/// API 30.
pub extern fn AChoreographer_registerRefreshRateCallback(ch: *AChoreographer, callback: RefreshRateCallback, data: ?*anyopaque) void;
/// API 30.
pub extern fn AChoreographer_unregisterRefreshRateCallback(ch: *AChoreographer, callback: RefreshRateCallback, data: ?*anyopaque) void;

// ── log ──────────────────────────────────────────────────────────────────────────────────────

/// `ANDROID_LOG_INFO`.
pub const log_info: c_int = 4;
/// `ANDROID_LOG_WARN`.
pub const log_warn: c_int = 5;
/// `ANDROID_LOG_ERROR`.
pub const log_error: c_int = 6;

/// Writes one line to logcat (`<android/log.h>`).
pub extern fn __android_log_write(priority: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

// ── hardware buffers and surface controls (surface_control.h, hardware_buffer.h) ─────────────

/// A graphics buffer (`<android/hardware_buffer.h>`).
pub const AHardwareBuffer = opaque {};
/// A layer in SurfaceFlinger (`<android/surface_control.h>`, API 29).
pub const ASurfaceControl = opaque {};
/// Changes to layers, applied together.
pub const ASurfaceTransaction = opaque {};

/// What `AHardwareBuffer_allocate` makes; `describe` fills in the stride.
pub const AHardwareBuffer_Desc = extern struct {
    width: u32,
    height: u32,
    layers: u32,
    format: u32,
    usage: u64,
    /// Pixels per row; ignored by `AHardwareBuffer_allocate`.
    stride: u32 = 0,
    rfu0: u32 = 0,
    rfu1: u64 = 0,
};

/// `AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN`.
pub const hardware_buffer_usage_cpu_write_often: u64 = 3 << 4;
/// `AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE`: the compositor may draw it with the GPU.
pub const hardware_buffer_usage_gpu_sampled_image: u64 = 1 << 8;
/// `AHARDWAREBUFFER_USAGE_COMPOSER_OVERLAY`: the display may scan it out directly.
pub const hardware_buffer_usage_composer_overlay: u64 = 1 << 11;

/// API 26.
pub extern fn AHardwareBuffer_allocate(desc: *const AHardwareBuffer_Desc, out: *?*AHardwareBuffer) c_int;
/// API 26.
pub extern fn AHardwareBuffer_release(buffer: *AHardwareBuffer) void;
/// API 26.
pub extern fn AHardwareBuffer_describe(buffer: *const AHardwareBuffer, out: *AHardwareBuffer_Desc) void;
/// API 26. `fence` -1: the caller has made sure nothing still uses the buffer.
pub extern fn AHardwareBuffer_lock(buffer: *AHardwareBuffer, usage: u64, fence: i32, rect: ?*const ARect, out: *?*anyopaque) c_int;
/// API 26. `fence` gets a fence that signals when the writes are done, or -1 (done already).
pub extern fn AHardwareBuffer_unlock(buffer: *AHardwareBuffer, fence: ?*i32) c_int;

/// `ASurfaceTransactionTransparency`.
pub const transparency_opaque: i8 = 2;
/// `ANATIVEWINDOW_TRANSFORM_ROTATE_90`: shown a quarter turn clockwise.
pub const transform_rotate_90: i32 = 4;
/// `ANATIVEWINDOW_TRANSFORM_ROTATE_270`: shown a quarter turn anticlockwise.
pub const transform_rotate_270: i32 = 7;

/// API 29.
pub extern fn ASurfaceControl_createFromWindow(parent: *ANativeWindow, debug_name: [*:0]const u8) ?*ASurfaceControl;
/// API 29.
pub extern fn ASurfaceControl_release(sc: *ASurfaceControl) void;
/// API 29.
pub extern fn ASurfaceTransaction_create() ?*ASurfaceTransaction;
/// API 29.
pub extern fn ASurfaceTransaction_delete(t: ?*ASurfaceTransaction) void;
/// API 29.
pub extern fn ASurfaceTransaction_apply(t: *ASurfaceTransaction) void;
/// API 29.
pub extern fn ASurfaceTransaction_reparent(t: *ASurfaceTransaction, sc: *ASurfaceControl, parent: ?*ASurfaceControl) void;
/// API 29.
pub extern fn ASurfaceTransaction_setDamageRegion(t: *ASurfaceTransaction, sc: *ASurfaceControl, rects: ?[*]const ARect, count: u32) void;
/// API 31. How the buffer is turned to show it: 0, `transform_rotate_90` or `transform_rotate_270`.
pub extern fn ASurfaceTransaction_setBufferTransform(t: *ASurfaceTransaction, sc: *ASurfaceControl, transform: i32) void;
/// API 29.
pub extern fn ASurfaceTransaction_setBufferTransparency(t: *ASurfaceTransaction, sc: *ASurfaceControl, transparency: i8) void;

/// `ASurfaceTransaction_OnBufferRelease`: the buffer may be written again once `fence` (owned by
/// the callee; -1 for none) signals. Called on any thread.
pub const BufferRelease = *const fn (context: ?*anyopaque, fence: c_int) callconv(.c) void;
/// API 36, so looked up at run time: `ASurfaceTransaction_setBufferWithRelease`.
pub const SetBufferWithRelease = *const fn (t: *ASurfaceTransaction, sc: *ASurfaceControl, buffer: *AHardwareBuffer, acquire_fence: c_int, context: ?*anyopaque, release: BufferRelease) callconv(.c) void;
/// API 33, looked up at run time: `ASurfaceTransaction_setFrameTimeline`.
pub const SetFrameTimeline = *const fn (t: *ASurfaceTransaction, vsync_id: i64) callconv(.c) void;
/// API 33, looked up at run time: `AChoreographerFrameCallbackData_getFrameTimelineVsyncId`.
pub const GetFrameTimelineVsyncId = *const fn (data: ?*const AChoreographerFrameCallbackData, index: usize) callconv(.c) i64;
