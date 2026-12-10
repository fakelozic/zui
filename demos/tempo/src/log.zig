//! Android's log (`adb logcat -s tempo`): where std.log, panics and timings go, since an app's
//! stderr goes nowhere.

const std = @import("std");
const c = @import("c");

pub fn info(comptime fmt: []const u8, args: anytype) void {
    write(c.ANDROID_LOG_INFO, fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    write(c.ANDROID_LOG_WARN, fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    write(c.ANDROID_LOG_ERROR, fmt, args);
}

fn write(priority: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.mem.printSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    _ = c.__android_log_write(priority, "tempo", text.ptr);
}

/// For `std_options.logFn`.
pub fn stdLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = if (scope == .default) "" else @tagName(scope) ++ ": ";
    write(switch (level) {
        .err => c.ANDROID_LOG_ERROR,
        .warn => c.ANDROID_LOG_WARN,
        .info => c.ANDROID_LOG_INFO,
        .debug => c.ANDROID_LOG_DEBUG,
    }, prefix ++ format, args);
}

/// For the root's `panic`: the message reaches logcat before the app stops.
pub fn panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = first_trace_addr;
    err("panic: {s}", .{msg});
    std.process.abort();
}

/// Monotonic time in nanoseconds, for timings.
pub fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// This thread's CPU time, ns: work done, without the time spent blocked (on the GPU, on a
/// free swapchain buffer).
pub fn threadCpu() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.THREAD_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Milliseconds between two `now()`s.
pub fn ms(from: u64, to: u64) f64 {
    return @as(f64, @floatFromInt(to -| from)) / std.time.ns_per_ms;
}
