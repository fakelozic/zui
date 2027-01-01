//! Typing into a text target (`Ui.textTarget`): what waits to be taken, and what one take gives.
//!
//! Text comes as the platform commits it (`Ui.inputText`: a key's letters, a dead key's é, a
//! Compose result), and editing keys (Backspace, arrows, Enter...) come as keys. Both go to the
//! text target that had focus in the frame on screen when they came, in one queue, so a field sees
//! "a", Backspace, "b" in that order. The queue is bounded and its bytes are its own; it allocates
//! nothing.

const std = @import("std");
const id_mod = @import("id.zig");
const event = @import("event.zig");

const Id = id_mod.Id;

/// A text target in this frame (`Ui.textTarget`).
pub const Target = struct {
    /// Its id.
    id: Id,
    /// It has keyboard focus: typing goes to it. Draw a caret.
    focused: bool,
    /// The keyboard was used since the last click (draw a focus ring, as buttons do), and the
    /// window has keyboard focus.
    ring: bool,
    /// The pointer is over it (an I-beam cursor would show).
    hovered: bool,
};

/// One thing typed into a target, oldest first.
pub const Typed = union(enum) {
    /// Text to insert at the caret: UTF-8, never empty, no control characters. Valid until the
    /// next `Ui.beginFrame` or `Ui.inputText`.
    text: []const u8,
    /// An editing key going down, or repeating: Backspace, Delete, the arrows, Home, End, Enter
    /// (a single-line field submits), Escape. Space, letters and Tab never come here: Space types
    /// " " as text, and Tab moves focus.
    key: event.KeyEvent,
};

/// What waits, for every text target.
pub const Queue = struct {
    items: [capacity]Waiting = undefined,
    len: usize = 0,
    /// The text of the waiting items, back to back.
    bytes: [max_bytes]u8 = undefined,
    /// Bytes in use, including those of items already taken (reclaimed by `compact`).
    used: usize = 0,

    /// Items that can wait at once; more are dropped.
    pub const capacity = 64;
    /// Bytes of text that can wait at once: 16 of the longest commits. More is dropped.
    pub const max_bytes = 4096;

    const Waiting = struct {
        id: Id,
        /// The click count when it came (see `drag.Drags.last_click`): clicks numbered up to
        /// this came before it.
        after_click: u64,
        at: ?u64,
        what: union(enum) { text: struct { start: u32, len: u32 }, key: event.KeyEvent },
    };

    /// Text typed into `id`. False when it was dropped: empty, or the queue is full.
    pub fn addText(q: *Queue, id: Id, bytes: []const u8, after_click: u64, at: ?u64) bool {
        if (bytes.len == 0 or q.used + bytes.len > max_bytes) return false;
        // Text after text for the same target with nothing between is one insertion. Its time is
        // the later one's: what it shows, it shows from then.
        if (q.len > 0) {
            const last = &q.items[q.len - 1];
            if (last.id == id and last.after_click == after_click and last.what == .text and
                last.what.text.start + last.what.text.len == q.used)
            {
                @memcpy(q.bytes[q.used..][0..bytes.len], bytes);
                q.used += bytes.len;
                last.what.text.len += @intCast(bytes.len);
                last.at = at;
                return true;
            }
        }
        if (q.len == capacity) return false;
        @memcpy(q.bytes[q.used..][0..bytes.len], bytes);
        q.items[q.len] = .{ .id = id, .after_click = after_click, .at = at, .what = .{ .text = .{ .start = @intCast(q.used), .len = @intCast(bytes.len) } } };
        q.used += bytes.len;
        q.len += 1;
        return true;
    }

    /// An editing key for `id`. False when the queue is full.
    pub fn addKey(q: *Queue, id: Id, k: event.KeyEvent, after_click: u64, at: ?u64) bool {
        if (q.len == capacity) return false;
        q.items[q.len] = .{ .id = id, .after_click = after_click, .at = at, .what = .{ .key = k } };
        q.len += 1;
        return true;
    }

    /// Something waits.
    pub fn waiting(q: *const Queue) bool {
        return q.len > 0;
    }

    /// The target the oldest item is for.
    pub fn first(q: *const Queue) ?Id {
        return if (q.len > 0) q.items[0].id else null;
    }

    /// The oldest item's click count (see `Waiting.after_click`).
    pub fn firstAfterClick(q: *const Queue) u64 {
        return q.items[0].after_click;
    }

    /// Takes the oldest item if it is for `id`, with its time.
    pub fn next(q: *Queue, id: Id) ?struct { typed: Typed, at: ?u64 } {
        if (q.len == 0 or q.items[0].id != id) return null;
        const w = q.items[0];
        q.len -= 1;
        std.mem.copyForwards(Waiting, q.items[0..q.len], q.items[1..][0..q.len]);
        return .{ .at = w.at, .typed = switch (w.what) {
            .text => |t| .{ .text = q.bytes[t.start..][0..t.len] },
            .key => |k| .{ .key = k },
        } };
    }

    /// Drops everything waiting for `id`: it is gone.
    pub fn drop(q: *Queue, id: Id) void {
        var kept: usize = 0;
        for (q.items[0..q.len]) |w| if (w.id != id) {
            q.items[kept] = w;
            kept += 1;
        };
        q.len = kept;
    }

    /// Gives back the bytes of the items taken. Text handed out before is no longer valid.
    pub fn compact(q: *Queue) void {
        var to: usize = 0;
        for (q.items[0..q.len]) |*w| if (w.what == .text) {
            const t = &w.what.text;
            std.mem.copyForwards(u8, q.bytes[to..][0..t.len], q.bytes[t.start..][0..t.len]);
            t.start = @intCast(to);
            to += t.len;
        };
        // What was typed may have been a password.
        std.crypto.secureZero(u8, q.bytes[to..q.used]);
        q.used = to;
    }
};

test "text and keys come out in order, joined text as one, and taken bytes come back" {
    const t = std.testing;
    var q: Queue = .{};
    const a: Id = 1;
    const b: Id = 2;
    try t.expect(q.addText(a, "h", 0, 10));
    try t.expect(q.addText(a, "é", 0, 20));
    try t.expect(q.addKey(a, .{ .key = .backspace, .down = true }, 0, 30));
    try t.expect(q.addText(a, "x", 0, 40));
    try t.expect(q.addText(b, "y", 0, 50));
    try t.expectEqual(@as(usize, 4), q.len);
    try t.expect(q.next(b) == null); // not its turn
    const first = q.next(a).?;
    try t.expectEqualStrings("hé", first.typed.text);
    try t.expectEqual(@as(?u64, 20), first.at);
    try t.expectEqual(event.Key.backspace, q.next(a).?.typed.key.key);
    q.compact();
    try t.expectEqual(@as(usize, 2), q.used);
    try t.expectEqualStrings("x", q.next(a).?.typed.text);
    q.drop(b);
    try t.expect(!q.waiting());
    q.compact();
    try t.expectEqual(@as(usize, 0), q.used);
}

test "a full queue drops what comes after, and says so" {
    const t = std.testing;
    var q: Queue = .{};
    const long: [255]u8 = @splat('x');
    var n: usize = 0;
    while (q.addText(@intCast(n % 2 + 1), &long, 0, null)) n += 1;
    try t.expectEqual(Queue.max_bytes / long.len, n);
    try t.expect(!q.addText(1, "", 0, null));
    var keys: usize = 0;
    while (q.addKey(1, .{ .key = .left, .down = true }, 0, null)) keys += 1;
    try t.expectEqual(Queue.capacity, q.len);
}
