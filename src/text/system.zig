//! Fonts from the system: a font file mapped read-only, so its pages are shared with every other
//! program that maps it and only the parts glyphs are read from become resident. An embedded face
//! (`@embedFile`) costs its whole size in the binary; a mapped one costs nothing until it is used.
//!
//! From lull's `window/fonts.zig`, which takes the system's Inter for its body text this way.
//!
//! ```zig
//! const found = zui.text.system.first(&zui.text.system.sans) orelse return; // or embed a fallback
//! defer found.mapped.unmap();
//! const body = try fonts.add(found.mapped.data);
//! ```

const std = @import("std");
const os = @import("os");
const font_mod = @import("font.zig");

const linux = std.os.linux;

/// The most a font file may be. A bigger one is not a font anyone ships (Noto CJK is 20 MB as an
/// OTF collection, which this parser doesn't read anyway).
pub const max_bytes: usize = 16 * 1024 * 1024;

/// Where the common sans-serif faces live on Fedora, Debian, Arch and openSUSE, best first: Inter,
/// then Noto Sans, then DejaVu Sans. Regular weight.
pub const sans = [_][*:0]const u8{
    "/usr/share/fonts/rsms-inter-fonts/Inter-Regular.ttf",
    "/usr/share/fonts/inter/Inter-Regular.ttf",
    "/usr/share/fonts/TTF/Inter-Regular.ttf",
    "/usr/share/fonts/truetype/inter/Inter-Regular.ttf",
    "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
};

/// Where the common monospace faces live, best first: JetBrains Mono, Noto Sans Mono, Hack, then
/// DejaVu Sans Mono. Regular weight.
pub const mono = [_][*:0]const u8{
    "/usr/share/fonts/jetbrains-mono-fonts/JetBrainsMono-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
    "/usr/share/fonts/google-noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/source-foundry-hack-fonts/Hack-Regular.ttf",
    "/usr/share/fonts/TTF/Hack-Regular.ttf",
    "/usr/share/fonts/truetype/hack/Hack-Regular.ttf",
    "/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
};

/// Where fonts of colour pictures that zui can draw (`COLR`) are found, best first. Many systems have
/// Noto's emoji in another form at a path like these, which is then passed over.
pub const color = [_][*:0]const u8{
    "/usr/share/fonts/google-noto-color-emoji-fonts/Noto-COLRv1.ttf",
    "/usr/share/fonts/noto/Noto-COLRv1.ttf",
    "/usr/share/fonts/truetype/noto/Noto-COLRv1.ttf",
    "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
};

/// A file mapped read-only. Keep it mapped while any face reads from it.
pub const Mapped = struct {
    data: []const u8,

    /// Gives the mapping back. Faces made from it must not be used afterwards.
    pub fn unmap(m: Mapped) void {
        _ = linux.munmap(m.data.ptr, m.data.len);
    }
};

/// Maps the file at `path` read-only, or null when it can't be opened or isn't a plain file of
/// 12 bytes (a font's smallest header) to `max_bytes`. Nothing here checks that it is a font.
pub fn map(path: [*:0]const u8) ?Mapped {
    const fd = os.sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return null;
    defer os.sys.close(fd);
    const st = os.sys.fstat(fd) catch return null;
    if (st.kind != .file or st.size < 12 or st.size > max_bytes) return null;
    const size: usize = @intCast(st.size);
    const rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return .{ .data = @as([*]const u8, @ptrFromInt(rc))[0..size] };
}

/// The first of `paths` that maps and parses as a TrueType font, with the path it came from.
pub fn first(paths: []const [*:0]const u8) ?struct { mapped: Mapped, path: [:0]const u8 } {
    for (paths) |path| {
        const mapped = map(path) orelse continue;
        _ = font_mod.Font.init(mapped.data) catch {
            mapped.unmap();
            continue;
        };
        return .{ .mapped = mapped, .path = std.mem.span(path) };
    }
    return null;
}

test "a missing, empty or non-font file is skipped; a font file is mapped and parses" {
    try std.testing.expect(map("/nonexistent/zui-font.ttf") == null);
    // A folder is not a plain file.
    try std.testing.expect(map("/") == null);
    // /dev/null is not a plain file either; /etc/hostname-like small files fail the font check.
    try std.testing.expect(map("/dev/null") == null);
    try std.testing.expect(first(&.{ "/nonexistent/a.ttf", "/proc/self/status" }) == null);
    // Whatever fonts this machine has (none on a bare CI box: then there is nothing to check).
    for ([_][]const [*:0]const u8{ &sans, &mono }) |paths| if (first(paths)) |found| {
        defer found.mapped.unmap();
        const f = try font_mod.Font.init(found.mapped.data);
        try std.testing.expect(f.glyphIndex('a') != 0);
    };
}
