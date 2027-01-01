//! Letters the app's font doesn't have, from other fonts: a Chinese file name in an app that writes with Inter.
//!
//! What a reader sees as one character comes whole from one font, its marks included: a letter of one font with an
//! accent of another never fits. So a font is chosen for the character, not for each code point.
//!
//! Which font it is depends only on the character and on how bold the app's face is, never on what was drawn before:
//! the same words have the same width each time. Text the app's own font can write never comes here.
//!
//! The desktop's fonts are found by desktop.zig (`text.desktop.others`). An app that brings its own gives them in the
//! order they are to be tried (`Others.init`).

const std = @import("std");
const os = @import("os");
const face_mod = @import("face.zig");
const memo = @import("memo.zig");
const variable = @import("variable.zig");

const Face = face_mod.Face;

/// A font file's bytes, and which of its faces.
pub const File = struct { data: []const u8, index: u16 = 0 };

/// The most faces in use at once: one for each script and weight on the screen.
pub const most_faces = 32;
/// What a face of these is numbered from in the glyph cache, above any of `Fonts`.
const first_id = 128;
/// The most of a character's code points that choose its font.
const most_codes = 8;

var given: std.atomic.Value(u32) = .init(0);

/// Other fonts, for what the app's own lacks. Set `Fonts.others` to one. It must outlive the `Fonts` and stay where
/// it is. Any thread may use it.
pub const Others = struct {
    /// Fonts of the app's own, tried in order.
    files: []const []const u8 = &.{},
    /// Finds more: the font number `nth` that has the character, the best first, for text as bold as `bold` says.
    /// Null when there are no more. Called by one thread at a time, and once for each character. One that can't say yet
    /// gives null and sets `again`, and when it can it calls `renew`.
    ask: ?*const fn (code: u21, bold: bool, nth: usize) ?File = null,
    lock: os.Mutex = .{},
    /// Tells its answers from those of others in memo.zig. 0 until the first question.
    number: std.atomic.Value(u32) = .init(0),
    /// When to ask for a character again that is still looked for, monotonic ns; 0 when none is. `Ui` draws again then, so an
    /// app with one has nothing to do.
    again: std.atomic.Value(u64) = .init(0),
    faces: [most_faces]Face = undefined,
    keys: [most_faces]Key = undefined,
    count: usize = 0,

    const Key = struct { data: [*]const u8, index: u16, weight: u16 };

    /// Fonts from bytes that must outlive this, in the order they are to be tried.
    pub fn init(files: []const []const u8) Others {
        return .{ .files = files };
    }

    /// A font for a character, and the glyph for its first code point.
    pub const Found = struct { slot: u8, letter: memo.Letter };

    /// The face of a `Placed.other`, or of `Found.slot`.
    pub fn face(o: *const Others, slot: u8) *const Face {
        // A slot is written before anyone is told of it, and never again.
        return &o.faces[slot - 1];
    }

    /// What `slot`'s face is numbered in the glyph cache.
    pub fn id(slot: u8) face_mod.FaceId {
        return first_id + slot;
    }

    /// The first font that has all of `codes` (one character with its marks), for text beside `own`. Null when none
    /// has.
    pub fn find(o: *Others, own: *const Face, codes: []const u21) ?Found {
        const all = codes[0..@min(codes.len, most_codes)];
        const weight = weightOf(own);
        const key = o.keyOf(weight, all);
        const v = memo.other(key) orelse blk: {
            const found = o.search(weight, all);
            // Not a no, only not yet.
            if (found == null and o.again.load(.monotonic) != 0) return null;
            const v: u64 = if (found) |f| @as(u64, f.slot) << 48 | @as(u64, f.letter.glyph) << 32 | @as(u32, @bitCast(f.letter.advance)) else 0;
            memo.putOther(key, v);
            break :blk v;
        };
        const slot: u8 = @truncate(v >> 48);
        if (slot == 0) return null;
        return .{ .slot = slot, .letter = .{ .glyph = @truncate(v >> 32), .advance = @bitCast(@as(u32, @truncate(v))) } };
    }

    /// Weights in steps, as each step is a face of its own: 100 to 900.
    fn weightOf(own: *const Face) u16 {
        return std.math.clamp((own.font.weight + 50) / 100, 1, 9) * 100;
    }

    /// Its number, given the first time it is asked for.
    pub fn numbered(o: *Others) u32 {
        const number = o.number.load(.monotonic);
        if (number != 0) return number;
        const mine = given.fetchAdd(1, .monotonic) + 1;
        return o.number.cmpxchgStrong(0, mine, .monotonic, .monotonic) orelse mine;
    }

    /// What was said before may be wrong now: another number, so nothing that was remembered under the last one counts.
    pub fn renew(o: *Others) void {
        o.number.store(given.fetchAdd(1, .monotonic) + 1, .monotonic);
    }

    fn keyOf(o: *Others, weight: u16, codes: []const u21) u64 {
        const number = o.numbered();
        const step: u64 = weight / 100;
        if (codes.len == 1) return @as(u64, number & 0xffff) << 32 | step << 24 | codes[0];
        return std.hash.Wyhash.hash(@as(u64, number) << 8 | step, std.mem.sliceAsBytes(codes)) | 1 << 63;
    }

    noinline fn search(o: *Others, weight: u16, codes: []const u21) ?Found {
        o.lock.lock();
        defer o.lock.unlock();
        for (o.files) |data| if (o.use(.{ .data = data }, weight, codes)) |f| return f;
        const ask = o.ask orelse return null;
        // A desktop has a few dozen fonts in its list.
        for (0..256) |nth| {
            const file = ask(codes[0], weight >= 600, nth) orelse return null;
            if (o.use(file, weight, codes)) |f| return f;
        }
        return null;
    }

    /// The face of `file` at `weight`, if it has all of `codes`.
    fn use(o: *Others, file: File, weight: u16, codes: []const u21) ?Found {
        const key: Key = .{ .data = file.data.ptr, .index = file.index, .weight = weight };
        const slot = for (o.keys[0..o.count], 0..) |k, i| {
            if (std.meta.eql(k, key)) break i;
        } else blk: {
            if (o.count == most_faces) return null;
            o.faces[o.count] = open(file, weight) catch return null;
            break :blk o.count;
        };
        const f = &o.faces[slot];
        for (codes) |c| if (f.font.glyphIndex(c) == 0) return null;
        if (slot == o.count) {
            o.keys[slot] = key;
            o.count += 1;
        }
        return .{ .slot = @intCast(slot + 1), .letter = f.letter(codes[0]) };
    }

    fn open(file: File, weight: u16) !Face {
        const wght: []const variable.Coordinate = &.{.wght(@floatFromInt(weight))};
        return Face.initFaceVariable(file.data, file.index, wght) catch try Face.initFace(file.data, file.index);
    }
};
