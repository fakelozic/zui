//! Notifications while Tempo is away: a session's end and reminders that come due.
//!
//! Android freezes a backgrounded app's process within seconds, so Tempo can't post these at
//! the right moment itself. When it goes to the background (`schedule`), it sets an exact alarm
//! for each one with AlarmManager. The alarm starts the `Alarm` receiver
//! (android/java/.../Alarm.java), which posts the notification. When Tempo comes back (`clear`),
//! the alarms are cancelled and its notifications removed: the app shows the same things itself.
//!
//! Everything here runs on the app's thread, through JNI, with the activity as the Context.

const std = @import("std");
const c = @import("c");
const jni = @import("jni.zig");
const log = @import("log.zig");
const state = @import("state.zig");
const State = state.State;

const Env = jni.Env;
const Error = jni.Error;

const permission = "android.permission.POST_NOTIFICATIONS";
const action = "io.github.fakelozic.tempo.ALARM";
const receiver = "io.github.fakelozic.tempo.Alarm";

/// Notification and alarm ids: the session's end, then one per reminder slot.
const timer_id = 1;
const reminder_base = 100;
const max_reminders = state.max_tasks;

// android.app.PendingIntent and AlarmManager constants.
const flag_immutable: i32 = 0x04000000;
const flag_update_current: i32 = 0x08000000;
const flag_no_create: i32 = 0x20000000;
const rtc_wakeup: i32 = 0;
const importance_high: i32 = 4;

/// Whether the user lets Tempo post notifications (asked for on Android 13 and later).
pub fn allowed(env: Env, activity: c.jobject) bool {
    return checkPermission(env, activity) catch false;
}

fn checkPermission(env: Env, activity: c.jobject) Error!bool {
    try env.push(4);
    defer env.pop();
    const m = try env.method(env.classOf(activity), "checkSelfPermission", "(Ljava/lang/String;)I");
    return try env.callInt(activity, m, &.{jni.ref(try env.string(permission))}) == 0;
}

/// Shows Android's "allow notifications?" prompt. Main thread.
pub fn ask(env: Env, activity: c.jobject) void {
    requestPermission(env, activity) catch log.warn("notify: couldn't ask for the notification permission", .{});
}

fn requestPermission(env: Env, activity: c.jobject) Error!void {
    try env.push(4);
    defer env.pop();
    const names = try env.objectArray(try env.class("java/lang/String"), &.{try env.string(permission)});
    const m = try env.method(env.classOf(activity), "requestPermissions", "([Ljava/lang/String;I)V");
    try env.callVoid(activity, m, &.{ jni.ref(names), jni.int(2) });
}

/// Creates the two channels (doing it again changes nothing). They're what Android's settings
/// list under Tempo's notifications.
pub fn channels(env: Env, activity: c.jobject) void {
    makeChannels(env, activity) catch log.warn("notify: couldn't create the channels", .{});
}

fn makeChannels(env: Env, activity: c.jobject) Error!void {
    try env.push(16);
    defer env.pop();
    const nm = try service(env, activity, "notification");
    const cls = try env.class("android/app/NotificationChannel");
    const ctor = try env.method(cls, "<init>", "(Ljava/lang/String;Ljava/lang/CharSequence;I)V");
    const describe = try env.method(cls, "setDescription", "(Ljava/lang/String;)V");
    const create = try env.method(env.classOf(nm), "createNotificationChannel", "(Landroid/app/NotificationChannel;)V");
    const list = [_][3][*:0]const u8{
        .{ "timer", "Timer", "When a focus session or a break ends" },
        .{ "reminders", "Reminders", "When a reminder comes due" },
    };
    for (list) |ch| {
        const channel = try env.new(cls, ctor, &.{ jni.ref(try env.string(ch[0])), jni.ref(try env.string(ch[1])), jni.int(importance_high) });
        try env.callVoid(channel, describe, &.{jni.ref(try env.string(ch[2]))});
        try env.callVoid(nm, create, &.{jni.ref(channel)});
    }
}

/// Sets an alarm for the running session's end and for each reminder still to come.
/// Returns how many were set.
pub fn schedule(env: Env, activity: c.jobject, st: *const State, now_ms: i64) usize {
    return scheduleAll(env, activity, st, now_ms) catch |e| {
        log.warn("notify: couldn't set the alarms: {t}", .{e});
        return 0;
    };
}

fn scheduleAll(env: Env, activity: c.jobject, st: *const State, now_ms: i64) Error!usize {
    try env.push(8);
    defer env.pop();
    const am = try service(env, activity, "alarm");
    const am_cls = env.classOf(am);
    // Exact when allowed (USE_EXACT_ALARM is granted to timer apps); otherwise Android may
    // deliver it a few minutes late.
    const exact = try env.callBoolean(am, try env.method(am_cls, "canScheduleExactAlarms", "()Z"), &.{});
    const set = try env.method(am_cls, if (exact) "setExactAndAllowWhileIdle" else "setAndAllowWhileIdle", "(IJLandroid/app/PendingIntent;)V");
    const alarm: Alarm = .{ .env = env, .activity = activity, .am = am, .set = set, .st = st };

    var count: usize = 0;
    if (st.run == .running and st.end_ms > now_ms) {
        const focus = st.mode == .focus;
        try alarm.at(st.end_ms, timer_id, "timer", if (focus) "Focus session done" else "Break's over", if (focus) "Time for a break." else "Ready for the next focus session?", -1);
        count += 1;
    }
    for (st.tasks[0..st.task_count], 0..) |*t, i| {
        if (t.done != 0 or t.alerted != 0 or t.due_ms <= now_ms) continue;
        try alarm.at(t.due_ms, reminder_base + @as(i32, @intCast(i)), "reminders", t.name(), "Reminder \u{00B7} now", @intCast(i));
        count += 1;
    }
    // `adb shell setprop debug.tempo.notify N`: a test notification N seconds after Tempo goes
    // away, to check the receiver without waiting for a real session or reminder.
    var buf: [c.PROP_VALUE_MAX]u8 = undefined;
    const len = c.__system_property_get("debug.tempo.notify", &buf);
    const secs = if (len > 0) std.fmt.parseInt(i64, buf[0..@intCast(len)], 10) catch 0 else 0;
    if (secs > 0) {
        // Shown as a reminder, with its buttons, for a task that doesn't exist (index 99): a
        // press goes all the way through (actions.txt, snooze alarm) and changes no real task.
        try alarm.at(now_ms + secs * 1000, timer_id + 1, "reminders", "Tempo test", "Reminder \u{00B7} now (test)", 99);
        count += 1;
    }
    if (!exact and count > 0) log.warn("notify: exact alarms not allowed; they may come late", .{});
    return count;
}

const Alarm = struct {
    env: Env,
    activity: c.jobject,
    am: c.jobject,
    set: c.jmethodID,
    st: *const State,

    fn dueOf(a: Alarm, index: i32, when_ms: i64) i64 {
        return if (index >= 0 and index < a.st.task_count) a.st.tasks[@intCast(index)].due_ms else when_ms;
    }

    /// `index` is the reminder's task (-1 for the timer). With `due_ms` (the reminder's due time,
    /// which a test alarm keeps even though it fires sooner) it tells Alarm.java's Done and
    /// Snooze buttons which task they act on.
    fn at(a: Alarm, when_ms: i64, id: i32, channel: [*:0]const u8, title: []const u8, text: []const u8, index: i32) Error!void {
        const env = a.env;
        try env.push(16);
        defer env.pop();
        const intent = try newIntent(env, a.activity);
        const icls = env.classOf(intent);
        const put_s = try env.method(icls, "putExtra", "(Ljava/lang/String;Ljava/lang/String;)Landroid/content/Intent;");
        const put_i = try env.method(icls, "putExtra", "(Ljava/lang/String;I)Landroid/content/Intent;");
        _ = try env.callObject(intent, put_s, &.{ jni.ref(try env.string("channel")), jni.ref(try env.string(channel)) });
        _ = try env.callObject(intent, put_s, &.{ jni.ref(try env.string("title")), jni.ref(try utf8(env, title)) });
        _ = try env.callObject(intent, put_s, &.{ jni.ref(try env.string("text")), jni.ref(try utf8(env, text)) });
        const put_j = try env.method(icls, "putExtra", "(Ljava/lang/String;J)Landroid/content/Intent;");
        _ = try env.callObject(intent, put_i, &.{ jni.ref(try env.string("id")), jni.int(id) });
        _ = try env.callObject(intent, put_i, &.{ jni.ref(try env.string("index")), jni.int(index) });
        _ = try env.callObject(intent, put_j, &.{ jni.ref(try env.string("due")), jni.long(a.dueOf(index, when_ms)) });
        const pi = try pending(env, a.activity, id, intent, flag_update_current) orelse return error.Java;
        try env.callVoid(a.am, a.set, &.{ jni.int(rtc_wakeup), jni.long(when_ms), jni.ref(pi) });
    }
};

/// Cancels every alarm `schedule` may have set and removes Tempo's notifications.
pub fn clear(env: Env, activity: c.jobject) void {
    clearAll(env, activity) catch log.warn("notify: couldn't clear the alarms", .{});
}

fn clearAll(env: Env, activity: c.jobject) Error!void {
    try env.push(8);
    defer env.pop();
    const am = try service(env, activity, "alarm");
    const cancel = try env.method(env.classOf(am), "cancel", "(Landroid/app/PendingIntent;)V");
    var ids: [2 + max_reminders]i32 = undefined;
    ids[0] = timer_id;
    ids[1] = timer_id + 1; // the debug.tempo.notify test
    for (ids[2..], 0..) |*id, i| id.* = reminder_base + @as(i32, @intCast(i));
    for (ids) |id| {
        try env.push(4);
        defer env.pop();
        // The alarm's intent matches on action and receiver, not extras; NO_CREATE gives null
        // when there's no such alarm.
        const intent = try newIntent(env, activity);
        if (try pending(env, activity, id, intent, flag_no_create)) |pi| try env.callVoid(am, cancel, &.{jni.ref(pi)});
    }
    const nm = try service(env, activity, "notification");
    try env.callVoid(nm, try env.method(env.classOf(nm), "cancelAll", "()V"), &.{});
}

/// Takes the lines Alarm.java appended to `<dir>/actions.txt` for each Done or Snooze pressed on a
/// notification (see `State.applyActions`). The file is renamed first, so a line written meanwhile
/// starts a new file and waits for next time. Returns what was read, at most `buf.len` bytes.
pub fn takeActions(dir: []const u8, buf: []u8) []const u8 {
    var from_buf: [512]u8 = undefined;
    var to_buf: [512]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&from_buf, "{s}/actions.txt", .{dir}, 0) catch return buf[0..0];
    const to = std.fmt.bufPrintSentinel(&to_buf, "{s}/actions.taking", .{dir}, 0) catch return buf[0..0];
    if (std.c.rename(from, to) != 0) return buf[0..0]; // usually: no file, nothing pressed
    defer _ = std.c.unlink(to);
    const f = std.c.fopen(to, "rb") orelse return buf[0..0];
    defer _ = std.c.fclose(f);
    return buf[0..std.c.fread(buf.ptr, 1, buf.len, f)];
}

fn service(env: Env, activity: c.jobject, name: [*:0]const u8) Error!c.jobject {
    const m = try env.method(env.classOf(activity), "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;");
    return try env.callObject(activity, m, &.{jni.ref(try env.string(name))}) orelse error.Java;
}

/// `new Intent(action).setClassName(package, receiver)`: an explicit broadcast to `Alarm`.
fn newIntent(env: Env, activity: c.jobject) Error!c.jobject {
    const cls = try env.class("android/content/Intent");
    const intent = try env.new(cls, try env.method(cls, "<init>", "(Ljava/lang/String;)V"), &.{jni.ref(try env.string(action))});
    const pkg = try env.callObject(activity, try env.method(env.classOf(activity), "getPackageName", "()Ljava/lang/String;"), &.{});
    const set_class = try env.method(cls, "setClassName", "(Ljava/lang/String;Ljava/lang/String;)Landroid/content/Intent;");
    _ = try env.callObject(intent, set_class, &.{ jni.ref(pkg), jni.ref(try env.string(receiver)) });
    return intent;
}

fn pending(env: Env, activity: c.jobject, id: i32, intent: c.jobject, flags: i32) Error!c.jobject {
    const cls = try env.class("android/app/PendingIntent");
    const get = try env.staticMethod(cls, "getBroadcast", "(Landroid/content/Context;ILandroid/content/Intent;I)Landroid/app/PendingIntent;");
    return try env.callStaticObject(cls, get, &.{ jni.ref(activity), jni.int(id), jni.ref(intent), jni.int(flag_immutable | flags) });
}

/// A Java String from UTF-8 (a task title may hold emoji, which `NewStringUTF`'s modified
/// UTF-8 doesn't take): `new String(bytes, "UTF-8")`.
fn utf8(env: Env, s: []const u8) Error!c.jobject {
    const t = env.t();
    const bytes = t.NewByteArray.?(env.e, @intCast(s.len)) orelse return error.Java;
    t.SetByteArrayRegion.?(env.e, bytes, 0, @intCast(s.len), @ptrCast(s.ptr));
    try env.check();
    const cls = try env.class("java/lang/String");
    return try env.new(cls, try env.method(cls, "<init>", "([BLjava/lang/String;)V"), &.{ jni.ref(bytes), jni.ref(try env.string("UTF-8")) });
}
