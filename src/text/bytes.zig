//! Bounds-checked big-endian reads from a font's bytes, and finding its tables. Fonts are outside
//! input, so a read past the end is `error.BadFont`, never a trap. Shared by font.zig and
//! variable.zig.

const std = @import("std");

/// The one way a font can be wrong.
pub const Error = error{BadFont};

/// Where the table `tag` starts, in a file of one font, or for the first face of a collection.
pub fn table(data: []const u8, tag: *const [4]u8) Error!usize {
    return tableOf(data, try faceAt(data, 0), tag);
}

/// Where the list of tables is for face `index` of a file: a file of one font has it at the start, and a
/// collection (`.ttc`) one for each of its faces. A face the file doesn't have is an error.
pub fn faceAt(data: []const u8, index: u16) Error!usize {
    if (data.len < 4 or !std.mem.eql(u8, data[0..4], "ttcf")) return if (index == 0) 0 else error.BadFont;
    if (index >= try u32At(data, 8)) return error.BadFont;
    const at = try u32At(data, 12 + @as(usize, index) * 4);
    return if (at < data.len) at else error.BadFont;
}

/// Where the table `tag` starts, for the face whose list of tables is at `face` (`faceAt`). Tables are
/// counted from the start of the file, in a collection too, where faces may share them.
pub fn tableOf(data: []const u8, face: usize, tag: *const [4]u8) Error!usize {
    const count = try u16At(data, face + 4);
    for (0..count) |i| {
        const record = face + 12 + i * 16;
        if (record + 16 > data.len) return error.BadFont;
        if (std.mem.eql(u8, data[record..][0..4], tag)) {
            const offset = try u32At(data, record + 8);
            if (offset >= data.len) return error.BadFont;
            return offset;
        }
    }
    return error.BadFont;
}

/// The byte at `at`.
pub fn byteAt(d: []const u8, at: usize) Error!u8 {
    if (at >= d.len) return error.BadFont;
    return d[at];
}

/// An unsigned 16-bit number.
pub fn u16At(d: []const u8, at: usize) Error!u16 {
    if (at > d.len or d.len - at < 2) return error.BadFont;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

/// A signed 16-bit number.
pub fn i16At(d: []const u8, at: usize) Error!i16 {
    return @bitCast(try u16At(d, at));
}

/// An unsigned 32-bit number.
pub fn u32At(d: []const u8, at: usize) Error!u32 {
    if (at > d.len or d.len - at < 4) return error.BadFont;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

/// A 2.14 fixed-point number.
pub fn f2dot14(d: []const u8, at: usize) Error!f32 {
    return @as(f32, @floatFromInt(try i16At(d, at))) / 16384.0;
}

/// A 16.16 fixed-point number. An axis range fits f32's 24 bits only roughly, so this is f64.
pub fn fixedAt(d: []const u8, at: usize) Error!f64 {
    return @as(f64, @floatFromInt(@as(i32, @bitCast(try u32At(d, at))))) / 65536.0;
}

test "reads past the end are errors, at every width" {
    const d = [_]u8{ 0x80, 0, 0x40, 0 };
    try std.testing.expectEqual(@as(i16, -32768), try i16At(&d, 0));
    try std.testing.expectEqual(@as(f32, 1), try f2dot14(&d, 2));
    try std.testing.expectEqual(@as(f64, -32767.75), try fixedAt(&d, 0));
    try std.testing.expectError(error.BadFont, byteAt(&d, 4));
    try std.testing.expectError(error.BadFont, u16At(&d, 3));
    try std.testing.expectError(error.BadFont, u32At(&d, 1));
    try std.testing.expectError(error.BadFont, u32At(&d, std.math.maxInt(usize)));
    try std.testing.expectError(error.BadFont, table(&d, "head"));
}
