//! The keymap file the compositor sends with `wl_keyboard.keymap`: checked, then mapped
//! read-only and private (from `wl_keyboard` v7 a shared mapping may fail).
//!
//! From ryos's `kbd.setKeymap` (a size of 0 refused, the text bounded by `size`) and tape's
//! keymap handler (the format checked). New here: the file's real size is checked before
//! mapping. A map longer than its file maps fine, but touching a page past the end raises
//! SIGBUS and kills the app (probe `zui-2026-12/xkb-dlopen`), so a compositor that sends a
//! wrong size, or a short file, must be refused before the map is read. The text may lack its
//! NUL: it runs up to the first NUL or to `size`, never past.
//!
//! The descriptor stays the caller's: it closes it on every path (`Keyboard` does, right after).

const std = @import("std");
const os = @import("os");

const linux = std.os.linux;

/// `wl_keyboard.keymap_format.no_keymap`: no keymap; key codes only.
pub const format_none: u32 = 0;
/// `wl_keyboard.keymap_format.xkb_v1`: an xkb text keymap.
pub const format_xkb_v1: u32 = 1;
/// The largest keymap taken. A full one with several layouts is 60 to 200 KB.
pub const max_size: u32 = 4 << 20;

/// Why a keymap can't be read.
pub const Error = error{
    /// The compositor sent `no_keymap`: key codes only.
    NoKeymap,
    /// A format zui doesn't know.
    UnknownFormat,
    /// A size of 0, or text that is empty.
    Empty,
    /// Larger than `max_size`.
    TooBig,
    /// The file is shorter than the size the compositor gave (mapping it would crash on touch).
    Short,
    /// The file couldn't be looked at or mapped (`os.sys.last` says why).
    MapFailed,
};

/// Words for a keymap error, for `Keyboard.why` and logs.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoKeymap => "the compositor sent no keymap",
        error.UnknownFormat => "the keymap's format is unknown",
        error.Empty => "the keymap is empty",
        error.TooBig => "the keymap is too big",
        error.Short => "the keymap file is shorter than its size",
        error.MapFailed => "the keymap couldn't be mapped",
    };
}

/// A keymap mapped into memory. `unmap` it when done; the text is gone then.
pub const Mapped = struct {
    memory: []align(std.heap.page_size_min) const u8,
    /// The keymap's text, up to its first NUL.
    text: []const u8,

    /// Checks the format and size, then maps `size` bytes of `fd`. Doesn't close `fd`.
    pub fn map(format: u32, fd: os.sys.fd_t, size: u32) Error!Mapped {
        if (format == format_none) return error.NoKeymap;
        if (format != format_xkb_v1) return error.UnknownFormat;
        if (size == 0) return error.Empty;
        if (size > max_size) return error.TooBig;
        const stat = os.sys.fstat(fd) catch return error.MapFailed;
        // A compositor could still shrink the file between this check and the read (the fd is
        // its); compositors seal keymap files against that, and a compositor that wants to harm
        // the app has easier ways. This check catches the honest mistakes: a wrong size, a
        // short file.
        if (stat.size < size) return error.Short;
        const addr = os.sys.check(linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0)) catch return error.MapFailed;
        const memory = @as([*]align(std.heap.page_size_min) const u8, @ptrFromInt(addr))[0..size];
        const end = std.mem.findScalar(u8, memory, 0) orelse memory.len;
        if (end == 0) {
            _ = linux.munmap(memory.ptr, memory.len);
            return error.Empty;
        }
        return .{ .memory = memory, .text = memory[0..end] };
    }

    /// Gives the mapping back.
    pub fn unmap(m: *Mapped) void {
        if (m.memory.len > 0) _ = linux.munmap(m.memory.ptr, m.memory.len);
        m.* = .{ .memory = &.{}, .text = &.{} };
    }
};

/// A memfd holding `bytes`, for tests (and the scripted compositor). The caller closes it.
pub fn memfdWith(bytes: []const u8) os.sys.Error!os.sys.fd_t {
    const fd = try os.sys.sharedMemory("zui-keymap", bytes.len);
    errdefer os.sys.close(fd);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = try os.sys.check(linux.pwrite(fd, bytes[done..].ptr, bytes.len - done, @intCast(done)));
        if (n == 0) return error.Failed;
        done += n;
    }
    return fd;
}

test "a keymap is mapped and its text ends at the NUL, or at its size without one" {
    const fd = try memfdWith("xkb_keymap {};\x00");
    defer os.sys.close(fd);
    var m = try Mapped.map(format_xkb_v1, fd, 15);
    try std.testing.expectEqualStrings("xkb_keymap {};", m.text);
    m.unmap();
    try std.testing.expectEqual(@as(usize, 0), m.text.len);
    // No NUL: the text runs to the size given, not further.
    var cut = try Mapped.map(format_xkb_v1, fd, 6);
    defer cut.unmap();
    try std.testing.expectEqualStrings("xkb_ke", cut.text);
}

test "a keymap of the wrong format, size 0, too big, or empty text is refused" {
    const fd = try memfdWith("\x00rest");
    defer os.sys.close(fd);
    try std.testing.expectError(error.NoKeymap, Mapped.map(format_none, fd, 5));
    try std.testing.expectError(error.UnknownFormat, Mapped.map(7, fd, 5));
    try std.testing.expectError(error.Empty, Mapped.map(format_xkb_v1, fd, 0));
    try std.testing.expectError(error.TooBig, Mapped.map(format_xkb_v1, fd, max_size + 1));
    try std.testing.expectError(error.Empty, Mapped.map(format_xkb_v1, fd, 5));
    try std.testing.expectEqualStrings("the keymap is empty", describe(error.Empty));
}

test "a file shorter than the size given is refused before it is mapped" {
    const fd = try memfdWith("short");
    defer os.sys.close(fd);
    // Three pages claimed for 5 bytes: mapping would work, touching page 2 would be SIGBUS.
    try std.testing.expectError(error.Short, Mapped.map(format_xkb_v1, fd, 3 * 4096));
}

test "a descriptor that can't be mapped for reading fails cleanly" {
    const fd = try memfdWith("xkb_keymap {};\x00");
    defer os.sys.close(fd);
    // The same memfd opened write-only: fstat works, mmap for reading is EACCES.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/self/fd/{d}", .{fd}, 0);
    const write_only = try os.sys.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    defer os.sys.close(write_only);
    try std.testing.expectError(error.MapFailed, Mapped.map(format_xkb_v1, write_only, 15));
    // A pipe: fstat says size 0, so it is "short".
    var pipe: [2]i32 = undefined;
    _ = try os.sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer for (pipe) |p| os.sys.close(p);
    try std.testing.expectError(error.Short, Mapped.map(format_xkb_v1, pipe[0], 15));
    // A closed descriptor.
    try std.testing.expectError(error.MapFailed, Mapped.map(format_xkb_v1, -1, 15));
}
