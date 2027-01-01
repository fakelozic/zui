//! Characters of UTF-8, one after the other. Bytes that aren't valid are read as U+FFFD one at a time (tape's lesson), so bad text
//! still lays out instead of vanishing.

const std = @import("std");
const unicode = @import("unicode.zig");

/// One character of a string: its code point and where it sits in the bytes.
pub const Char = struct { code: u21, start: usize, end: usize };

/// Walks UTF-8, reading each bad byte as U+FFFD.
pub const Chars = struct {
    bytes: []const u8,
    at: usize = 0,

    /// The next character, or null at the end.
    ///
    /// Part of the loop it is called in, and put together here even for a character of more bytes: from a call, a
    /// `Char` comes back through memory, written in other pieces than it is read in, and the processor waits for
    /// that, also for the characters that never took the call. It was a third of what measuring a line took.
    pub inline fn next(it: *Chars) ?Char {
        const start = it.at;
        if (start >= it.bytes.len) return null;
        const first = it.bytes[start];
        if (first >= 0x80) {
            const code = it.wide(start);
            return .{ .code = code, .start = start, .end = it.at };
        }
        it.at = start + 1;
        return .{ .code = first, .start = start, .end = start + 1 };
    }

    /// The code point of one of more than one byte, stepping past it.
    noinline fn wide(it: *Chars, start: usize) u21 {
        const len = std.unicode.utf8ByteSequenceLength(it.bytes[start]) catch return it.bad(start);
        if (len > it.bytes.len - start) return it.bad(start);
        const code = std.unicode.utf8Decode(it.bytes[start..][0..len]) catch return it.bad(start);
        it.at = start + len;
        return code;
    }

    fn bad(it: *Chars, start: usize) u21 {
        it.at = start + 1;
        return 0xfffd;
    }
};

/// Where the cluster that starts at `start` ends: the next place a cut may go.
pub fn clusterEnd(words: []const u8, start: usize) usize {
    if (start + 1 >= words.len) return words.len;
    // Two ASCII characters are never one cluster, but for CR LF.
    if (words[start] < 0x80 and words[start + 1] < 0x80 and words[start] != '\r') return start + 1;
    var breaker: unicode.Breaker = .{};
    var chars: Chars = .{ .bytes = words, .at = start };
    while (chars.next()) |c| {
        if (breaker.next(c.code) and c.start != start) return c.start;
    }
    return words.len;
}
