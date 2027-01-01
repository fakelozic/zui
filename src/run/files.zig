//! The desktop's file window for a window of ours: what the view asks for with `Ui.chooseFiles` goes to the desktop
//! (`dbus.choose`), and what was chosen back to the view. `zui.run` has one; an app with its own loop can.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const surface = @import("surface");
const ui = @import("ui");
const choose = @import("dbus").choose;

/// One file window at a time, for one window.
///
/// After `surface.Toplevel` has had its messages, call `update` before building, `serve` after each `Ui.endFrame`, and
/// `wait` last. Until a view asks for files nothing is opened, and nothing stays open after the answer.
pub const FileWindow = struct {
    /// For the connection while the window is open.
    gpa: std.mem.Allocator,
    /// Where the session bus is. Null: views are told that there is no file window.
    env: ?os.Environ = null,
    /// What is asked for, until the window's name has come and the desktop has been asked.
    ask: ?*const ui.FileAsk = null,
    open: ?*choose.Choose = null,
    slot: ?usize = null,
    types: [ui.files.max_types]choose.Type = undefined,

    /// Closes the file window, if it is open.
    pub fn deinit(f: *FileWindow) void {
        if (f.open) |c| c.close();
        f.open = null;
        f.ask = null;
    }

    /// Takes what the view asked for in the build that just ended, and names `window`, so that the file window stays in front of it.
    pub fn serve(f: *FileWindow, u: *ui.Ui, window: *surface.Toplevel) wl.Error!void {
        f.ask = u.takeFileAsk() orelse return;
        try window.exportHandle();
        f.start(u, window);
    }

    /// Goes on with the one that is open, and gives the view what was chosen.
    pub fn update(f: *FileWindow, u: *ui.Ui, loop: *surface.Loop, window: *const surface.Toplevel) void {
        f.start(u, window);
        const i = f.slot orelse return;
        if (loop.ready(i) == 0) return;
        const c = f.open.?;
        u.filesChosen(switch (c.step() orelse return) {
            .files => |files| .{ .files = files },
            .none => .none,
            .failed => .failed,
        });
        loop.remove(i);
        f.slot = null;
        c.close();
        f.open = null;
    }

    /// Has the loop wait for the desktop: last in an update.
    pub fn wait(f: *FileWindow, loop: *surface.Loop) surface.loop.Error!void {
        const c = f.open orelse return;
        if (f.slot == null) f.slot = try loop.add(c.conn.fd, 0);
        loop.sources[f.slot.?].events = c.conn.pollEvents();
    }

    /// Asks the desktop, once the window has its name.
    fn start(f: *FileWindow, u: *ui.Ui, window: *const surface.Toplevel) void {
        const ask = f.ask orelse return;
        const parent = window.exportedHandle() orelse return;
        f.ask = null;
        const types = f.types[0..ask.types.len];
        for (types, ask.types) |*to, from| to.* = .{ .name = from.name, .endings = from.endings };
        const env = f.env orelse return u.filesChosen(.failed);
        f.open = choose.Choose.open(f.gpa, env, .{
            .what = switch (ask.what) {
                inline else => |w| @field(choose.What, @tagName(w)),
            },
            .title = ask.title,
            .button = ask.button,
            .types = types,
            .name = ask.name,
            .folder = ask.folder,
        }, parent) catch return u.filesChosen(.failed);
    }
};
