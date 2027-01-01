//! Asking for files: what a view wants to open or save, and what the person chose, with no window of its own in it.
//! The desktop's file window is the platform's part (`zui.run`, or `run.FileWindow` in an app with its own loop), so a
//! view that asks for files is tested like any other (`testing.Harness.chooseFiles`).
//!
//! ```zig
//! if (ui.button("Open…", .{})) ui.chooseFiles("open", .{ .types = &.{.{ .name = "Pictures", .endings = &.{ "png", "jpg" } }} });
//! if (ui.chosenIn("open")) |chosen| switch (chosen) {
//!     .files => |paths| load(paths[0]),
//!     .none => {},
//!     .failed => state.note.say("This desktop has no file window.", .{}),
//! };
//! ```

const std = @import("std");
const Id = @import("id.zig").Id;

/// What is to be chosen.
pub const What = enum {
    /// One file that is there.
    file,
    /// One or more of them.
    files,
    /// A folder.
    folder,
    /// Where to save: the file may be there or not. The desktop asks before one is written over.
    save,
};

/// Files that belong together, for the list in the window that leaves out the others.
pub const Type = struct {
    /// What the list says: "Pictures".
    name: []const u8,
    /// How their names end, without the dot: "png". Large and small letters are the same. None: every file.
    endings: []const []const u8 = &.{},
};

/// How the window asks.
pub const Ask = struct {
    /// One file, several, a folder, or where to save.
    what: What = .file,
    /// Its title. Empty: plain English words for `what`, such as "Open a file".
    title: []const u8 = "",
    /// What the button says. Empty: the desktop's own word, in the person's language.
    button: []const u8 = "",
    /// What can be chosen of; the first is on. At most `max_types`. None: every file. The person may still come back
    /// with another kind of file.
    types: []const Type = &.{},
    /// For `.save`: the name that stands there already, with its ending.
    name: []const u8 = "",
    /// Where it opens, from "/" on. Empty: where the desktop likes, which is mostly where it was last.
    folder: []const u8 = "",
};

/// How it ended.
pub const Chosen = union(enum) {
    /// These, from "/" on: one, but for `.files`. A name to save as is what the person typed, with an ending or without.
    files: []const [:0]const u8,
    /// The person closed the window.
    none,
    /// This desktop has no such window, or it broke down.
    failed,
};

/// The most types one window can offer.
pub const max_types = 16;

/// The one question of a window, from `Ui.chooseFiles` to `Ui.chosenIn`.
pub const Desk = struct {
    state: enum { idle, wanted, out, answered, taken } = .idle,
    /// A frame has ended since the question, so the platform could have taken it.
    offered: bool = false,
    of: Id = 0,
    /// Holds the question, then the answer.
    arena: ?std.heap.ArenaAllocator = null,
    ask: Ask = .{},
    chosen: Chosen = .none,

    /// Frees its memory.
    pub fn deinit(d: *Desk) void {
        if (d.arena) |*a| a.deinit();
        d.* = .{};
    }

    /// Whether a question waits for its answer.
    pub fn busy(d: *const Desk) bool {
        return d.state != .idle and d.state != .taken;
    }

    /// Keeps a copy of `ask` for the platform. With a question out already it does nothing.
    pub fn put(d: *Desk, gpa: std.mem.Allocator, of: Id, ask: Ask) void {
        if (d.busy()) return;
        d.deinit();
        d.of = of;
        d.arena = .init(gpa);
        d.ask = copied(d.arena.?.allocator(), ask) catch return d.answer(.failed);
        d.state = .wanted;
    }

    fn copied(a: std.mem.Allocator, ask: Ask) error{OutOfMemory}!Ask {
        const types = try a.alloc(Type, @min(ask.types.len, max_types));
        for (types, ask.types[0..types.len]) |*to, from| {
            const endings = try a.alloc([]const u8, from.endings.len);
            for (endings, from.endings) |*e, f| e.* = try a.dupe(u8, f);
            to.* = .{ .name = try a.dupe(u8, from.name), .endings = endings };
        }
        return .{
            .what = ask.what,
            .title = try a.dupe(u8, ask.title),
            .button = try a.dupe(u8, ask.button),
            .types = types,
            .name = try a.dupe(u8, ask.name),
            .folder = try a.dupe(u8, ask.folder),
        };
    }

    /// See `Ui.takeFileAsk`.
    pub fn take(d: *Desk) ?*const Ask {
        if (d.state != .wanted) return null;
        d.state = .out;
        return &d.ask;
    }

    /// Keeps a copy of the answer for the view.
    pub fn bring(d: *Desk, chosen: Chosen) void {
        if (d.state != .out) return;
        d.answer(switch (chosen) {
            .files => |from| if (kept(d.arena.?.allocator(), from)) |files| .{ .files = files } else |_| .failed,
            else => chosen,
        });
    }

    fn kept(a: std.mem.Allocator, from: []const [:0]const u8) error{OutOfMemory}![]const [:0]const u8 {
        const files = try a.alloc([:0]const u8, from.len);
        for (files, from) |*to, f| to.* = try a.dupeSentinel(u8, f, 0);
        return files;
    }

    fn answer(d: *Desk, chosen: Chosen) void {
        d.chosen = chosen;
        d.state = .answered;
    }

    /// The answer for the one who asked, once.
    pub fn answerFor(d: *Desk, of: Id) ?Chosen {
        if (d.state != .answered or d.of != of) return null;
        d.state = .taken;
        return d.chosen;
    }

    /// A new frame: what was answered has been read. A question that the platform left lying won't be answered by
    /// anyone, which the view is told.
    pub fn begin(d: *Desk) void {
        switch (d.state) {
            .taken => d.deinit(),
            .wanted => if (d.offered) d.answer(.failed),
            else => {},
        }
    }

    /// A frame ends, in which nothing else happened (`quiet`). An answer nobody took is dropped then: the view that
    /// asked is gone. True: it waits for the next build.
    pub fn end(d: *Desk, quiet: bool) bool {
        d.offered = d.state == .wanted;
        if (d.state == .answered and quiet) d.deinit();
        return d.state == .answered;
    }
};
