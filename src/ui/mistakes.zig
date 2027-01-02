//! Mistakes of a view that only its author can mend, and that the person in front of it must not pay for. In debug builds and tests
//! (`Ui.Options.strict`) the frame fails. In an app that is used it goes on, and whoever runs the loop is told once (`Ui.takeMistake`).

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const id_mod = @import("id.zig");

/// What `Ui` knows of them.
pub const Mistakes = struct {
    /// Those that were told. When there is no more room nothing new is: by then the log says enough.
    told: [16]u64 = undefined,
    told_len: usize = 0,
    /// The words of the last one, and whether they still have to be told.
    words: [192]u8 = undefined,
    words_len: usize = 0,
    fresh: bool = false,
    /// The label of the last id that was taken twice (cut to fit).
    label: [64]u8 = undefined,
    label_len: usize = 0,
};

/// Something that isn't a widget's id, for the other mistake.
const motion_key: u64 = 0x6d6f_7469_6f6e_0001;

/// Two widgets were claimed with `id`; `known` from the last build.
pub fn sameId(ui: *Ui, id: id_mod.Id, label: []const u8, known: bool) void {
    if (known and !ui.strict) return;
    const m = &ui.mistakes;
    // A letter isn't cut in two.
    var n = @min(label.len, m.label.len);
    while (n > 0 and n < label.len and label[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(m.label[0..n], label[0..n]);
    m.label_len = n;
    if (ui.strict) ui.fail(error.DuplicateId);
    note(m, id, "two widgets have the id of \"{s}\", so none of them can be used; give one a .key, or put each in a ui.scope", .{m.label[0..n]});
}

/// Something was to move to what isn't a number.
pub fn badMotion(ui: *Ui) void {
    if (ui.strict) ui.fail(error.BadMotion);
    note(&ui.mistakes, motion_key, "something was to move to what isn't a number (Ui.animate); it stays where it was", .{});
}

fn note(m: *Mistakes, key: u64, comptime words: []const u8, args: anytype) void {
    if (m.fresh or m.told_len == m.told.len or std.mem.findScalar(u64, m.told[0..m.told_len], key) != null) return;
    m.told[m.told_len] = key;
    m.told_len += 1;
    m.words_len = (std.fmt.bufPrint(&m.words, words, args) catch return).len;
    m.fresh = true;
}

/// See `Ui.takeMistake`.
pub fn take(ui: *Ui) ?[]const u8 {
    const m = &ui.mistakes;
    if (!m.fresh) return null;
    m.fresh = false;
    return m.words[0..m.words_len];
}
