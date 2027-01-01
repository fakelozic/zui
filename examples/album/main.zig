//! album: opening and saving with the desktop's own file window. Pictures are added, a folder is chosen, and the list
//! of them is saved as a text file.
//!
//! `zig build examples` builds it into zig-out/bin/album. See docs/concepts/open-and-save.md.

const std = @import("std");
const zui = @import("zui");
const parts = zui.parts;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// What the app keeps.
pub const State = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    pictures: std.ArrayList([]const u8) = .empty,
    folder: ?[]const u8 = null,
    said: parts.Toast = .{},

    /// Frees what was chosen.
    pub fn deinit(s: *State) void {
        for (s.pictures.items) |p| s.gpa.free(p);
        s.pictures.deinit(s.gpa);
        if (s.folder) |f| s.gpa.free(f);
    }

    // The paths are good for one build only, so what stays is a copy.
    fn add(s: *State, paths: []const [:0]const u8) !void {
        for (paths) |path| {
            const own = try s.gpa.dupe(u8, path);
            errdefer s.gpa.free(own);
            try s.pictures.append(s.gpa, own);
        }
    }

    fn save(s: *State, path: []const u8) !void {
        const words = try std.mem.join(s.gpa, "\n", s.pictures.items);
        defer s.gpa.free(words);
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = words });
    }
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{ .gpa = init.gpa, .io = init.io };
    defer state.deinit();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.album",
        .title = "Album",
        .size = .{ 520, 260 },
        .view = view,
    });
}

// snippet: view
const pictures = [_]zui.ui.files.Type{
    .{ .name = "Pictures", .endings = &.{ "png", "jpg", "jpeg", "webp" } },
    .{ .name = "All files" },
};

/// The window: a row for each thing that can be chosen.
pub fn view(ui: *zui.Ui, s: *State) void {
    {
        ui.flex(.{ .w = .grow, .pad = 20, .lines = true });
        defer ui.end();
        // The window is open: the buttons wait for it.
        const free = !ui.choosing();
        var words: [600]u8 = undefined;
        {
            parts.setting(ui, "Pictures", .{ .note = switch (s.pictures.items.len) {
                0 => "None yet.",
                1 => s.pictures.items[0],
                else => |n| std.mem.print(&words, "{d}, the last one is {s}", .{ n, s.pictures.items[n - 1] }) catch "Many.",
            } });
            defer ui.end();
            if (ui.button("Add…", .{ .enabled = free })) ui.chooseFiles("add", .{ .what = .files, .title = "Add pictures", .types = &pictures });
        }
        {
            parts.setting(ui, "Folder for copies", .{ .note = s.folder orelse "Not chosen." });
            defer ui.end();
            if (ui.button("Choose…", .{ .enabled = free })) ui.chooseFiles("folder", .{ .what = .folder, .folder = s.folder orelse "" });
        }
        {
            parts.setting(ui, "List of the pictures", .{ .note = "As a text file." });
            defer ui.end();
            if (ui.button("Save as…", .{ .enabled = free and s.pictures.items.len > 0 })) ui.chooseFiles("save", .{ .what = .save, .name = "Album.txt" });
        }
    }
    _ = parts.toast(ui, &s.said);
    took(ui, s) catch s.said.say(ui, "That didn't work", .{});
}

/// Takes what was chosen, in every build, whether a button was pressed in it or not.
fn took(ui: *zui.Ui, s: *State) !void {
    for ([_][]const u8{ "add", "folder", "save" }, 0..) |key, i| switch (ui.chosenIn(key) orelse continue) {
        .files => |paths| switch (i) {
            0 => try s.add(paths),
            1 => {
                const own = try s.gpa.dupe(u8, paths[0]);
                if (s.folder) |old| s.gpa.free(old);
                s.folder = own;
            },
            else => {
                try s.save(paths[0]);
                s.said.say(ui, "Saved", .{});
            },
        },
        .none => {},
        .failed => s.said.say(ui, "This desktop has no window for files", .{}),
    };
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

// snippet: test
test "pictures are added, and the list of them is saved where the person says" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 520, 260 } });
    defer h.deinit();
    var s: State = .{ .gpa = testing.allocator, .io = testing.io };
    defer s.deinit();
    try h.calm(view, &s);

    try h.click("Add…");
    try h.calm(view, &s);
    try testing.expectEqualStrings("Pictures", h.asked.?.types[0].name);
    try h.chooseFiles(&.{ "/a/cat.png", "/a/dog.jpg" });
    try h.calm(view, &s);
    try testing.expectEqual(2, s.pictures.items.len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.path.joinZ(testing.allocator, &.{ path, "list.txt" });
    defer testing.allocator.free(file);
    try h.click("Save as…");
    try h.calm(view, &s);
    try h.chooseFiles(&.{file});
    try h.calm(view, &s);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/a/cat.png\n/a/dog.jpg", try tmp.dir.readFile(testing.io, "list.txt", &buf));
}
// end-snippet

test "a window that was closed changes nothing, and the buttons wait while it is open" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 520, 260 } });
    defer h.deinit();
    var s: State = .{ .gpa = testing.allocator, .io = testing.io };
    defer s.deinit();
    try h.calm(view, &s);
    try h.click("Choose…");
    try h.calm(view, &s);
    try testing.expect(!h.ui.find(.button, "Add…").?.enabled);
    try h.chooseFiles(&.{});
    try h.calm(view, &s);
    try testing.expect(s.folder == null and h.ui.find(.button, "Add…").?.enabled);
}
