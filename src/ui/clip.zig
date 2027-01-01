//! The clipboard as the text fields of a window see it: what one wants of it, and what came. The platform takes the wish with
//! `Ui.takeClip` and brings the words with `Ui.paste`.

const std = @import("std");
const Id = @import("id.zig").Id;

/// What the clipboard is asked for, and what came of it.
pub const Clip = struct {
    /// What a field wants.
    pub const Wish = union(enum) {
        /// These words are to be on the clipboard.
        copy: []const u8,
        /// Bring what is there (`Ui.paste`).
        paste,
        /// These words were picked: they are to be what the middle button pastes, in every app.
        pick: []const u8,
        /// Bring the words picked last, in any app (`Ui.paste`).
        paste_picked,
    };

    wants: enum { nothing, copy, paste, pick, paste_picked } = .nothing,
    /// The middle button pastes, and what is picked is handed on for it (`Ui.setMiddlePaste`).
    middle: bool = true,
    /// A field has picked words to hand on when Shift goes up.
    later: bool = false,
    /// Where it went down, until that field has its turn.
    press: ?struct { of: Id, at: [2]f32 } = null,
    /// Who asked to paste.
    field: Id = 0,
    words: std.ArrayList(u8) = .empty,
    /// What was pasted is in `pasted`.
    arrived: bool = false,
    pasted: std.ArrayList(u8) = .empty,

    /// Frees its memory.
    pub fn deinit(c: *Clip, gpa: std.mem.Allocator) void {
        c.words.deinit(gpa);
        c.pasted.deinit(gpa);
        c.* = undefined;
    }

    /// A new frame: a wish nobody took is forgotten, and so is what a field has pasted.
    pub fn begin(c: *Clip, gpa: std.mem.Allocator) void {
        c.wants = .nothing;
        c.later = false;
        if (c.words.capacity > 0) c.words.clearAndFree(gpa);
        if (!c.arrived and c.pasted.capacity > 0) c.pasted.clearAndFree(gpa);
    }

    /// See `Ui.takeClip`.
    pub fn take(c: *Clip) ?Wish {
        defer c.wants = .nothing;
        return switch (c.wants) {
            .nothing => null,
            .copy => .{ .copy = c.words.items },
            .paste => .paste,
            .pick => .{ .pick = c.words.items },
            .paste_picked => .paste_picked,
        };
    }

    /// See `Ui.paste`.
    pub fn bring(c: *Clip, gpa: std.mem.Allocator, words: []const u8) error{OutOfMemory}!void {
        c.pasted.clearRetainingCapacity();
        try c.pasted.appendSlice(gpa, words);
        c.arrived = true;
    }

    /// See `Ui.takePasted`.
    pub fn pastedInto(c: *Clip, id: Id) ?[]const u8 {
        if (!c.arrived or c.field != id) return null;
        c.arrived = false;
        return c.pasted.items;
    }

    /// The field that asked is gone.
    pub fn drop(c: *Clip) void {
        c.arrived = false;
    }

    /// Puts `words` there for the platform to take: what a field wants.
    pub fn copy(c: *Clip, gpa: std.mem.Allocator, words: []const u8, as: @FieldType(Clip, "wants")) bool {
        c.words.clearRetainingCapacity();
        c.words.appendSlice(gpa, words) catch return false;
        c.wants = as;
        return true;
    }
};
