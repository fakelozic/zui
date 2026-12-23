//! Touches as the pointer events `ui.Ui` takes. A phone has no hover: a finger going down is the
//! pointer arriving there and pressing, lifting it is the release and then the pointer leaving,
//! so nothing stays lit under where the finger was. One finger is followed at a time: a new finger
//! going down lets go of the one before where it last was (a release, as if it lifted) and is
//! followed from then on. Two thumbs typing fast put the next one down before the last one is up;
//! each tap still counts, in order. The finger let go of is ignored until it lifts.

const std = @import("std");
const ui = @import("ui");

/// One touch sample, in logical pixels.
pub const Touch = struct {
    kind: Kind,
    /// The pointer's id (Android's, stable while the finger is down).
    id: i32 = 0,
    x: f32 = 0,
    y: f32 = 0,

    /// A finger going down, moving, lifting, or found not to be one (`reject`: a palm). `cancel` is
    /// the system taking all of them away, whatever `id` says.
    pub const Kind = enum { down, move, up, reject, cancel };
};

/// The most events one touch becomes.
pub const max_events = 4;

/// Follows the finger being tracked.
pub const Tracker = struct {
    /// The finger followed, or null.
    finger: ?i32 = null,
    /// Where it last was.
    x: f32 = 0,
    y: f32 = 0,

    /// What `t` means for the UI, written into `out`.
    pub fn feed(tr: *Tracker, t: Touch, out: *[max_events]ui.Event) []ui.Event {
        switch (t.kind) {
            .down => {
                var n: usize = 0;
                if (tr.finger != null) {
                    out[0] = .{ .pointer_release = .{ .x = tr.x, .y = tr.y } };
                    n = 1;
                }
                tr.follow(t);
                out[n] = .{ .pointer_move = .{ .x = t.x, .y = t.y } };
                out[n + 1] = .{ .pointer_press = .{ .x = t.x, .y = t.y } };
                return out[0 .. n + 2];
            },
            .move => {
                if (tr.finger != t.id) return out[0..0];
                tr.follow(t);
                out[0] = .{ .pointer_move = .{ .x = t.x, .y = t.y } };
                return out[0..1];
            },
            .up => {
                if (tr.finger != t.id) return out[0..0];
                tr.finger = null;
                out[0] = .{ .pointer_move = .{ .x = t.x, .y = t.y } };
                out[1] = .{ .pointer_release = .{ .x = t.x, .y = t.y } };
                out[2] = .pointer_leave;
                return out[0..3];
            },
            .reject, .cancel => {
                if (tr.finger == null or (t.kind == .reject and tr.finger != t.id)) return out[0..0];
                tr.finger = null;
                out[0] = .pointer_cancel;
                out[1] = .pointer_leave;
                return out[0..2];
            },
        }
    }

    fn follow(tr: *Tracker, t: Touch) void {
        tr.finger = t.id;
        tr.x = t.x;
        tr.y = t.y;
    }
};

test "a tap is arrive, press, release, leave" {
    var tr: Tracker = .{};
    var buf: [max_events]ui.Event = undefined;
    const down = tr.feed(.{ .kind = .down, .id = 3, .x = 10, .y = 20 }, &buf);
    try std.testing.expectEqual(@as(usize, 2), down.len);
    try std.testing.expect(down[1] == .pointer_press);
    const up = tr.feed(.{ .kind = .up, .id = 3, .x = 11, .y = 21 }, &buf);
    try std.testing.expectEqual(@as(usize, 3), up.len);
    try std.testing.expect(up[1] == .pointer_release and up[1].pointer_release.x == 11);
    try std.testing.expect(up[2] == .pointer_leave);
    try std.testing.expectEqual(@as(?i32, null), tr.finger);
}

test "a second finger down lets go of the first where it was, so rolled taps all count" {
    var tr: Tracker = .{};
    var buf: [max_events]ui.Event = undefined;
    _ = tr.feed(.{ .kind = .down, .id = 0, .x = 10, .y = 20 }, &buf);
    _ = tr.feed(.{ .kind = .move, .id = 0, .x = 12, .y = 22 }, &buf);
    const second = tr.feed(.{ .kind = .down, .id = 1, .x = 50, .y = 60 }, &buf);
    try std.testing.expectEqual(@as(usize, 3), second.len);
    try std.testing.expect(second[0] == .pointer_release and second[0].pointer_release.x == 12 and second[0].pointer_release.y == 22);
    try std.testing.expect(second[1] == .pointer_move and second[1].pointer_move.x == 50);
    try std.testing.expect(second[2] == .pointer_press);
    // The first finger is let go of: its moves and lift mean nothing now.
    try std.testing.expectEqual(@as(usize, 0), tr.feed(.{ .kind = .move, .id = 0, .x = 1 }, &buf).len);
    try std.testing.expectEqual(@as(usize, 0), tr.feed(.{ .kind = .up, .id = 0 }, &buf).len);
    const up = tr.feed(.{ .kind = .up, .id = 1, .x = 51, .y = 61 }, &buf);
    try std.testing.expect(up[1] == .pointer_release and up[1].pointer_release.x == 51);
    try std.testing.expectEqual(@as(?i32, null), tr.finger);
}

test "a cancel ends the press without a release, and only while a finger is down" {
    var tr: Tracker = .{};
    var buf: [max_events]ui.Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), tr.feed(.{ .kind = .cancel }, &buf).len);
    _ = tr.feed(.{ .kind = .down, .id = 0 }, &buf);
    const c = tr.feed(.{ .kind = .cancel }, &buf);
    try std.testing.expect(c[0] == .pointer_cancel and c[1] == .pointer_leave);
}

test "a palm found out beside a finger takes nothing from the finger" {
    var tr: Tracker = .{};
    var buf: [max_events]ui.Event = undefined;
    // The palm lands first, then the finger, which is followed.
    _ = tr.feed(.{ .kind = .down, .id = 0 }, &buf);
    _ = tr.feed(.{ .kind = .down, .id = 1, .x = 5, .y = 6 }, &buf);
    try std.testing.expectEqual(@as(usize, 0), tr.feed(.{ .kind = .reject, .id = 0 }, &buf).len);
    const up = tr.feed(.{ .kind = .up, .id = 1, .x = 5, .y = 6 }, &buf);
    try std.testing.expect(up.len == 3 and up[1] == .pointer_release);
    // One that is followed itself: its press isn't a tap.
    _ = tr.feed(.{ .kind = .down, .id = 2 }, &buf);
    const c = tr.feed(.{ .kind = .reject, .id = 2 }, &buf);
    try std.testing.expect(c.len == 2 and c[0] == .pointer_cancel);
}
