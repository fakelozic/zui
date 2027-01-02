//! The first character of some bytes that may not be UTF-8: a file's name, a paste, a message from another program.

const std = @import("std");

/// One character and how many bytes it has.
pub const First = struct { code: u21, len: u3 };

/// The character `bytes` begin with. Null when they are empty, or begin with something that isn't UTF-8: then go on a byte later.
pub fn first(bytes: []const u8) ?First {
    if (bytes.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    const code = switch (len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch return null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch return null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch return null,
        else => unreachable, // no first byte says so
    };
    return .{ .code = code, .len = len };
}

test "the first character of any bytes is what the standard library calls valid, and never more bytes than there are" {
    const t = std.testing;
    try t.expectEqual(null, first(""));
    try t.expectEqual(First{ .code = 'a', .len = 1 }, first("abc").?);
    try t.expectEqual(First{ .code = 0xe4, .len = 2 }, first("ä").?);
    try t.expectEqual(First{ .code = 0x20ac, .len = 3 }, first("€5").?);
    try t.expectEqual(First{ .code = 0x1f600, .len = 4 }, first("😀").?);
    // Cut off, a byte of the middle, written too long, half of a pair, and past the last character there is.
    for ([_][]const u8{ "\xe2\x82", "\x82", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xff" }) |bad| try t.expectEqual(null, first(bad));
    var prng: std.Random.DefaultPrng = .init(t.random_seed);
    const r = prng.random();
    for (0..20_000) |_| {
        var buf: [4]u8 = undefined;
        r.bytes(&buf);
        if (r.boolean()) buf[0] |= 0xc0;
        for (buf[1..]) |*b| if (r.uintLessThan(u8, 8) > 0) {
            b.* = b.* & 0x3f | 0x80;
        };
        const bytes = buf[0..r.uintAtMost(usize, 4)];
        if (first(bytes)) |one| {
            try t.expect(std.unicode.utf8ValidateSlice(bytes[0..one.len]));
            var back: [4]u8 = undefined;
            try t.expectEqualSlices(u8, bytes[0..one.len], back[0..try std.unicode.utf8Encode(one.code, &back)]);
        } else for (1..bytes.len + 1) |n| try t.expect(!std.unicode.utf8ValidateSlice(bytes[0..n]));
    }
}
