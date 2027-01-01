//! Loads a system C library at run time and fills a struct of function pointers by field name,
//! so building needs no -devel packages and no sudo. From lull's `ffi/load.zig`, with tape's
//! `unload`. New in zui: the failure's words are kept here (not in an app's `why`), and a library
//! missing a symbol is closed again instead of staying loaded.
//!
//! ```zig
//! const Xkb = zui.os.Library(struct {
//!     xkb_context_new: *const fn (flags: c_int) callconv(.c) ?*anyopaque,
//! }, "libxkbcommon.so.0");
//! const api = Xkb.get() catch { log.warn("xkb.missing", Xkb.failure(&buf)); ... };
//! ```

const std = @import("std");
const sync = @import("sync.zig");

/// The library or one of its symbols couldn't be loaded; `failure` says which and why.
pub const Error = error{LibraryUnavailable};

/// Loads `soname` once into an `Api` (a struct of `*const fn` fields named like the C symbols).
/// Every thread sees the same result; a failure is remembered and repeated. `unload` gives it
/// back, for a library used now and then.
pub fn Library(comptime Api: type, comptime soname: [:0]const u8) type {
    return struct {
        var mutex: sync.Mutex = .{};
        var tried = false;
        var api: Api = undefined;
        var failed: [256]u8 = undefined;
        var failed_len: usize = 0;
        var handle: ?*anyopaque = null;

        /// The library's functions, loading it on first use.
        pub fn get() Error!*const Api {
            mutex.lock();
            defer mutex.unlock();
            if (!tried) {
                tried = true;
                load();
            }
            if (failed_len > 0) return error.LibraryUnavailable;
            return &api;
        }

        /// Why the last `get` failed, copied into `buf` (empty if it didn't).
        pub fn failure(buf: []u8) []const u8 {
            mutex.lock();
            defer mutex.unlock();
            const n = @min(buf.len, failed_len);
            @memcpy(buf[0..n], failed[0..n]);
            return buf[0..n];
        }

        /// Unloads it: every pointer `get` gave is gone then, and the next `get` loads it again.
        /// (glibc keeps what can't go: a library with threads or thread-local destructors.)
        pub fn unload() void {
            mutex.lock();
            defer mutex.unlock();
            if (handle) |h| _ = std.c.dlclose(h);
            handle = null;
            tried = false;
            failed_len = 0;
        }

        fn say(comptime fmt: []const u8, args: anytype) void {
            var w: std.Io.Writer = .fixed(&failed);
            w.print(fmt, args) catch {};
            failed_len = @max(w.buffered().len, 1);
        }

        fn load() void {
            const h = std.c.dlopen(soname, .{ .NOW = true }) orelse {
                const text = if (std.c.dlerror()) |e| std.mem.span(e) else "not found";
                return say("{s} ({s})", .{ soname, text });
            };
            const info = @typeInfo(Api).@"struct";
            inline for (info.field_names) |name| {
                // `never_tail`: glibc's dlsym looks at its caller's address.
                const symbol = @call(.never_tail, std.c.dlsym, .{ h, name }) orelse {
                    _ = std.c.dlclose(h);
                    return say("{s} ({s} is missing)", .{ soname, name });
                };
                @field(api, name) = @ptrCast(@alignCast(symbol));
            }
            handle = h;
        }
    };
}

/// libc's file name: glibc's is versioned, Bionic's (Android) is not.
const libc_name = if (@import("builtin").target.abi.isAndroid()) "libc.so" else "libc.so.6";

test "a library is loaded by name and its functions called; a missing one says why" {
    // libc itself is always there when zui links libc.
    const C = Library(struct {
        strlen: *const fn ([*:0]const u8) callconv(.c) usize,
    }, libc_name);
    const c = try C.get();
    try std.testing.expectEqual(@as(usize, 3), c.strlen("zui"));
    C.unload();
    try std.testing.expectEqual(@as(usize, 2), (try C.get()).strlen("ok"));

    var buf: [256]u8 = undefined;
    const Missing = Library(struct { f: *const fn () callconv(.c) void }, "libzui-no-such-library.so.0");
    try std.testing.expectError(error.LibraryUnavailable, Missing.get());
    try std.testing.expect(std.mem.startsWith(u8, Missing.failure(&buf), "libzui-no-such-library.so.0 ("));

    const NoSymbol = Library(struct { zui_no_such_symbol: *const fn () callconv(.c) void }, libc_name);
    try std.testing.expectError(error.LibraryUnavailable, NoSymbol.get());
    try std.testing.expectEqualStrings(libc_name ++ " (zui_no_such_symbol is missing)", NoSymbol.failure(&buf));
}
