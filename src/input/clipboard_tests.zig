//! The clipboard against the scripted compositor: pasting another app's text and files in pieces,
//! slow, too long, from an app that dies or hangs; copying, to several readers at once, to one
//! that is slow, one that stops and one that closes early; replacing, clearing, KDE's cut; drags out
//! of the window and into it; and a compositor with no clipboard.

const std = @import("std");
const os = @import("os");
const wl = @import("wl");
const root = @import("root.zig");

const p = wl.protocol;
const sys = os.sys;
const linux = std.os.linux;
const testing = std.testing;
const gpa = testing.allocator;
const Clipboard = root.Clipboard;
const Compositor = root.testing.Compositor;
const Harness = root.testing.Harness;
const patience = root.clipboard.patience_ns;

const Bench = struct {
    h: Harness = .{},
    clip: Clipboard = undefined,

    fn init(b: *Bench, comp: Compositor) !void {
        b.* = .{ .h = .{ .comp = comp } };
        try b.h.start(.{ .xkb = false });
        errdefer b.h.finish() catch {};
        b.clip = try .init(gpa, &b.h.conn, &b.h.globals, b.h.seat.id);
        try b.pump();
    }

    fn deinit(b: *Bench) void {
        b.clip.deinit();
        b.h.finish() catch |err| std.debug.panic("the compositor stopped: {t}", .{err});
    }

    /// Everything sent so far answered, and every message handed to the clipboard.
    fn pump(b: *Bench) !void {
        for (0..2) |_| {
            try b.h.comp.sync(&b.h.conn);
            while (try b.h.conn.next()) |m| try b.clip.handle(m);
        }
        try testing.expectEqual(0, b.h.comp.problem_count);
    }

    fn send(b: *Bench, comptime what: anytype, args: anytype) !void {
        try b.h.send(what, args);
        try b.pump();
    }

    /// Starts a paste and returns it with the other app's writing end.
    fn begin(b: *Bench, kind: root.clipboard.Kind, most: usize) !struct { root.clipboard.Reading, sys.fd_t } {
        const pasted = try b.clip.paste(kind, most);
        try b.pump();
        return .{ pasted.reading, b.h.comp.takeAsked() orelse return error.NothingAsked };
    }

    /// Another app starts reading what we copied: its reading end.
    fn reader(b: *Bench, mime: []const u8, room: ?usize) !sys.fd_t {
        var ends: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
        if (room) |n| _ = try sys.check(linux.fcntl(ends[1], linux.F.SETPIPE_SZ, n));
        try b.send(Compositor.askSource, .{ mime, ends[1] });
        return ends[0];
    }

    fn ready(b: *Bench) !bool {
        var fds = [_]linux.pollfd{.{ .fd = b.clip.fd, .events = linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 0);
        return fds[0].revents != 0;
    }
};

/// Reads all there is until the end, which has to come: a test that waits for ever says nothing.
fn readAll(fd: sys.fd_t) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 10 * std.time.ns_per_s);
        if (fds[0].revents == 0) return error.NoEnd;
        try out.ensureUnusedCapacity(gpa, 4096);
        const n = try sys.read(fd, out.unusedCapacitySlice());
        if (n == 0) return out.toOwnedSlice(gpa);
        out.items.len += n;
    }
}

fn openFds() !usize {
    var d = try std.Io.Dir.openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

test "every MIME type leads to its kind" {
    const Kind = root.clipboard.Kind;
    try testing.expectEqual(Kind.text, Kind.of("UTF8_STRING").?);
    try testing.expectEqual(Kind.uris, Kind.of("text/uri-list").?);
    try testing.expectEqual(Kind.kde_cut, Kind.of("application/x-kde-cutselection").?);
    try testing.expectEqual(Kind.files, Kind.of("x-special/gnome-copied-files").?);
    try testing.expectEqual(Kind.transfer, Kind.of("application/vnd.portal.filetransfer").?);
    for ([_][]const u8{ "text/plain;charset=utf-8", "text/plain", "TEXT", "STRING" }) |mime| try testing.expectEqual(Kind.text, Kind.of(mime).?);
    try testing.expectEqual(Kind.png, Kind.of("image/png").?);
    try testing.expectEqual(Kind.jpeg, Kind.of("image/jpeg").?);
    try testing.expectEqual(null, Kind.of("image/webp"));
}

test "a paste is taken as it arrives, in the best form offered, and is whole at the end" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try testing.expect(!b.clip.has(.text));
    try testing.expectEqual(Clipboard.Pasted.none, try b.clip.paste(.text, 100));
    try b.send(Compositor.offerSelection, .{&[_][]const u8{ "STRING", "image/png", "text/plain;charset=utf-8", "text/plain" }});
    try testing.expect(b.clip.has(.text) and !b.clip.has(.uris));
    try testing.expectEqual(Clipboard.Pasted.none, try b.clip.paste(.uris, 100));
    const fds = try openFds();
    {
        var r, const other = try b.begin(.text, 100);
        defer r.deinit();
        try testing.expectEqualStrings("text/plain;charset=utf-8", b.h.comp.askedMime());
        // The other app's end waits for room, as it expects of a pipe.
        const flags = try sys.check(linux.fcntl(other, linux.F.GETFL, 0));
        try testing.expectEqual(0, flags & (1 << @bitOffsetOf(linux.O, "NONBLOCK")));
        try testing.expect(!try r.step(0));
        try sys.writeAll(other, "12+");
        try testing.expect(!try r.step(0));
        try sys.writeAll(other, "3");
        sys.close(other);
        try testing.expect(try r.step(1));
        try testing.expectEqualStrings("12+3", r.got.items);
    }
    try testing.expectEqual(fds, try openFds());
}

test "a paste too long is given up, and one from an app that stops; one that keeps coming isn't" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    {
        var r, const other = try b.begin(.text, 4096);
        defer r.deinit();
        defer sys.close(other);
        try sys.writeAll(other, &@as([4097]u8, @splat('1')));
        try testing.expectError(error.TooBig, r.step(0));
    }
    {
        var r, const other = try b.begin(.text, 4096);
        defer r.deinit();
        defer sys.close(other);
        const start = r.until - patience;
        try testing.expect(!try r.step(r.until - 1));
        // Each piece gives it its whole time again.
        for (1..5) |i| {
            try sys.writeAll(other, "1");
            try testing.expect(!try r.step(start + i * (patience - 1)));
        }
        const last = r.until;
        try testing.expect(!try r.step(last - 1));
        try testing.expectError(error.TimedOut, r.step(last));
    }
    // Exactly the most is whole.
    {
        var r, const other = try b.begin(.text, 4);
        defer r.deinit();
        try sys.writeAll(other, "1234");
        sys.close(other);
        try testing.expect(try r.step(0));
    }
}

test "copied text: what is offered, its serial, and any reader gets all of it" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "3.14" }, 42);
    try b.pump();
    const mimes = "text/plain;charset=utf-8\nUTF8_STRING\ntext/plain\nTEXT\nSTRING\n";
    try testing.expectStringStartsWith(b.h.comp.sourceMimes(), mimes);
    // And what we know our own by.
    try testing.expectEqualStrings(&b.clip.mark, std.mem.trimEnd(u8, b.h.comp.sourceMimes()[mimes.len..], "\n"));
    try testing.expectEqual(42, b.h.comp.selected_serial);
    try testing.expect(b.h.comp.selected != 0);
    for ([_][]const u8{ "text/plain", "UTF8_STRING", "text/uri-list", "image/png" }, [_][]const u8{ "3.14", "3.14", "", "" }) |mime, want| {
        const fd = try b.reader(mime, null);
        defer sys.close(fd);
        const got = try readAll(fd);
        defer gpa.free(got);
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqual(0, b.clip.sending());
    try testing.expect(!try b.ready());
}

test "a picture is copied and pasted as the file it is, beside its address" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    // Zeros, and more than a pipe holds at once.
    const picture = try gpa.alloc(u8, 300_000);
    defer gpa.free(picture);
    for (picture, 0..) |*v, i| v.* = @truncate(i *% 31 >> 3);
    try b.clip.copy(.{ .png = picture, .uris = "file:///a.png\r\n" }, 7);
    try b.pump();
    try testing.expectStringStartsWith(b.h.comp.sourceMimes(), "text/uri-list\napplication/x-kde-cutselection\nimage/png\n");
    try testing.expect(b.clip.has(.png) and !b.clip.has(.jpeg) and !b.clip.has(.text));
    const own = (try b.clip.paste(.png, 1)).now;
    defer gpa.free(own);
    try testing.expectEqualSlices(u8, picture, own);
    // A browser offers what it makes of any picture.
    try b.send(Compositor.offerSelection, .{&[_][]const u8{ "text/html", "image/png" }});
    try testing.expect(b.clip.has(.png) and !b.clip.has(.text));
    var r, const other = try b.begin(.png, 1 << 20);
    defer r.deinit();
    try testing.expectEqualStrings("image/png", b.h.comp.askedMime());
    var sent: usize = 0;
    while (sent < picture.len) {
        const part = @min(30_000, picture.len - sent);
        try sys.writeAll(other, picture[sent..][0..part]);
        sent += part;
        try testing.expect(!try r.step(sent));
    }
    sys.close(other);
    try testing.expect(try r.step(sent));
    try testing.expectEqualSlices(u8, picture, r.got.items);
}

test "our own comes back at once, without asking anyone" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "mine" }, 1);
    try testing.expect(b.clip.has(.text) and !b.clip.has(.files));
    // As a compositor does, our own is also offered to us: still ours, not read from the pipe.
    try b.send(struct {
        fn go(comp: *Compositor, mark: []const u8) anyerror!void {
            const keep = comp.selected;
            comp.selected = 0;
            try comp.offerSelection(&.{ "text/plain", mark });
            comp.selected = keep;
        }
    }.go, .{&b.clip.mark});
    const s = (try b.clip.paste(.text, 1)).now;
    defer gpa.free(s);
    try testing.expectEqualStrings("mine", s);
    try testing.expectEqual(Clipboard.Pasted.none, try b.clip.paste(.files, 100));
    // Another app copies: ours is gone, theirs is asked for.
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    var r, const other = try b.begin(.text, 100);
    defer r.deinit();
    sys.close(other);
    try testing.expect(try r.step(0));
}

test "an older copy of ours that a clipboard manager offers again is read from it" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "first" }, 1);
    const older = b.clip.mark;
    try b.clip.copy(.{ .text = "second" }, 2);
    try b.pump();
    try testing.expect(!std.mem.eql(u8, &older, &b.clip.mark));
    b.h.comp.selected = 0;
    try b.send(Compositor.offerSelection, .{&[_][]const u8{ "text/plain", &older }});
    var r, const manager = try b.begin(.text, 100);
    defer r.deinit();
    _ = try sys.check(linux.write(manager, "first", 5));
    sys.close(manager);
    try testing.expect(try r.step(0));
    try testing.expectEqualStrings("first", r.got.items);
}

test "files: every form, and KDE's mark says whether they were cut" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    for ([_]bool{ true, false }) |cut| {
        try b.clip.copy(.{ .files = "cut\nfile:///a", .uris = "file:///a\r\n", .text = "/a", .cut = cut }, 1);
        try b.pump();
        try testing.expect(std.mem.indexOf(u8, b.h.comp.sourceMimes(), "application/x-kde-cutselection\n") != null);
        const fd = try b.reader("application/x-kde-cutselection", null);
        defer sys.close(fd);
        const got = try readAll(fd);
        defer gpa.free(got);
        try testing.expectEqualStrings(if (cut) "1" else "0", got);
    }
    // Text alone has no mark, even if it says cut.
    try b.clip.copy(.{ .text = "a", .cut = true }, 1);
    try testing.expect(!b.clip.has(.kde_cut));
    // Dolphin's cut.
    try b.send(Compositor.offerSelection, .{&[_][]const u8{ "text/uri-list", "application/x-kde-cutselection" }});
    try testing.expect(b.clip.has(.uris) and b.clip.has(.kde_cut) and !b.clip.has(.files));
}

test "a reader slower than we are gets all of it, a piece at a time, and nothing waits" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const big = try gpa.alloc(u8, 300_000);
    defer gpa.free(big);
    for (big, 0..) |*c, i| c.* = @truncate(i *% 31);
    try b.clip.copy(.{ .text = big }, 1);
    try b.pump();
    const fds = try openFds();
    // Two at once, on small pipes.
    const start = sys.monoNs();
    const readers = [2]sys.fd_t{ try b.reader("text/plain", 4096), try b.reader("UTF8_STRING", 4096) };
    try testing.expect(sys.monoNs() - start < patience / 2);
    try testing.expect(b.clip.sending() > 0);
    try testing.expect(!try b.ready());
    // What was copied is replaced meanwhile: they still get the old text, whole.
    try b.clip.copy(.{ .text = "new" }, 2);
    try b.pump();
    var got: [2]std.ArrayList(u8) = @splat(.empty);
    defer for (&got) |*g| g.deinit(gpa);
    var open: usize = 2;
    var done: [2]bool = @splat(false);
    while (open > 0) {
        for (readers, &got, &done) |fd, *g, *d| if (!d.*) {
            var buf: [4096]u8 = undefined;
            const n = try sys.read(fd, &buf);
            try g.appendSlice(gpa, buf[0..n]);
            if (n == 0) {
                d.* = true;
                open -= 1;
                sys.close(fd);
            }
        };
        if (open > 0 and b.clip.sending() > 0) try testing.expect(try b.ready());
        b.clip.step(sys.monoNs());
    }
    for (got) |g| try testing.expectEqualSlices(u8, big, g.items);
    try testing.expectEqual(0, b.clip.sending());
    try testing.expectEqual(fds, try openFds());
}

test "a reader that closes early doesn't end us, and one that stops reading keeps its place" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'x');
    try b.clip.copy(.{ .text = big }, 1);
    try b.pump();
    const fds = try openFds();
    // Closed half-way: the write fails (EPIPE) instead of ending the test with SIGPIPE.
    const quitter = try b.reader("text/plain", 4096);
    try testing.expect(b.clip.sending() > 0);
    sys.close(quitter);
    try testing.expect(try b.ready());
    b.clip.step(sys.monoNs());
    try testing.expectEqual(0, b.clip.sending());
    // Closed before anything was written.
    var ends: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
    sys.close(ends[0]);
    try b.send(Compositor.askSource, .{ "text/plain", ends[1] });
    try testing.expectEqual(0, b.clip.sending());
    // One that pauses, longer than any patience, and then reads on: it gets all of it.
    const slow = try b.reader("text/plain", 4096);
    b.clip.step(sys.monoNs() + 100 * patience);
    try testing.expectEqual(1, b.clip.sending());
    try testing.expect(!try b.ready());
    try testing.expectEqual(fds + 2, try openFds());
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    while (true) {
        try got.ensureUnusedCapacity(gpa, 4096);
        const n = try sys.read(slow, got.unusedCapacitySlice());
        if (n == 0) break;
        got.items.len += n;
        b.clip.step(sys.monoNs());
    }
    sys.close(slow);
    try testing.expectEqualStrings(big, got.items);
    try testing.expectEqual(fds, try openFds());
}

test "with every place taken, one more reader waits its turn, or takes that of one that hangs" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const big = try gpa.alloc(u8, 20_000);
    defer gpa.free(big);
    @memset(big, 'x');
    try b.clip.copy(.{ .text = big }, 1);
    try b.pump();
    var readers: [b.clip.reads.sends.len]sys.fd_t = undefined;
    for (&readers) |*r| r.* = try b.reader("text/plain", 4096);
    defer for (readers) |r| sys.close(r);
    try testing.expectEqual(readers.len, b.clip.sending());
    // They all read lately, however slow this machine is: the next one gets nothing.
    for (&b.clip.reads.sends) |*s| s.moved = sys.monoNs();
    const early = try b.reader("text/plain", 4096);
    defer sys.close(early);
    const none = try readAll(early);
    defer gpa.free(none);
    try testing.expectEqual(0, none.len);
    // One of them has hung for long.
    b.clip.reads.sends[5].moved -|= 2 * patience;
    const next = try b.reader("text/plain", null);
    defer sys.close(next);
    const whole = try readAll(next);
    defer gpa.free(whole);
    try testing.expectEqualStrings(big, whole);
    try testing.expectEqual(readers.len - 1, b.clip.sending());
}

test "a copy the compositor ignores doesn't hide what another app copied" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "ours" }, 0);
    try b.pump();
    // It never became the selection, so nothing says it was replaced.
    b.h.comp.selected = 0;
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/uri-list"}});
    try testing.expect(b.clip.has(.uris) and !b.clip.has(.text));
    try testing.expectEqual(Clipboard.Pasted.none, try b.clip.paste(.text, 100));
    var r, const other = try b.begin(.uris, 100);
    defer r.deinit();
    sys.close(other);
    try testing.expect(try r.step(0));
    // Nor does clearing ours clear theirs.
    b.h.comp.selected_serial = 7;
    try b.clip.clear(9);
    try b.pump();
    try testing.expectEqual(7, b.h.comp.selected_serial);
    // Ours again, once the compositor says so.
    try b.send(Compositor.offerSelection, .{&[_][]const u8{ "text/plain", &b.clip.mark }});
    const s2 = (try b.clip.paste(.text, 100)).now;
    defer gpa.free(s2);
    try testing.expectEqualStrings("ours", s2);
}

test "a writing end the other app keeps open leaves nothing behind in the loop" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'x');
    try b.clip.copy(.{ .text = big }, 1);
    try b.pump();
    var ends: [2]sys.fd_t = undefined;
    _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
    const kept: sys.fd_t = @intCast(try sys.check(linux.fcntl(ends[1], linux.F.DUPFD_CLOEXEC, 3)));
    defer sys.close(kept);
    try b.send(Compositor.askSource, .{ "text/plain", ends[1] });
    try testing.expect(b.clip.sending() > 0);
    sys.close(ends[0]);
    b.clip.step(sys.monoNs());
    try testing.expectEqual(0, b.clip.sending());
    try testing.expect(!try b.ready());
}

test "more readers than there is room for: the last gets nothing, not a part" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'x');
    try b.clip.copy(.{ .text = big }, 1);
    try b.pump();
    var readers: [b.clip.reads.sends.len + 1]sys.fd_t = undefined;
    for (&readers) |*fd| fd.* = try b.reader("text/plain", 4096);
    defer for (readers) |fd| sys.close(fd);
    const last = try readAll(readers[readers.len - 1]);
    defer gpa.free(last);
    try testing.expectEqual(0, last.len);
}

test "clear empties only our own; sources and offers are destroyed, the device released" {
    var b: Bench = undefined;
    try b.init(.{});
    try b.clip.clear(1);
    try b.clip.copy(.{ .text = "a" }, 1);
    try b.clip.copy(.{ .text = "b" }, 2);
    try b.pump();
    try testing.expectEqual(1, b.h.comp.sources_destroyed);
    try testing.expect(b.h.comp.selected != 0);
    try b.clip.clear(3);
    try b.pump();
    try testing.expectEqual(2, b.h.comp.sources_destroyed);
    try testing.expectEqual(0, b.h.comp.selected);
    try testing.expectEqual(3, b.h.comp.selected_serial);
    try testing.expect(!b.clip.has(.text));
    // Twenty changes of another app's clipboard: each old offer goes.
    for (0..20) |_| try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    try testing.expectEqual(19, b.h.comp.offers_destroyed);
    try b.send(Compositor.clearSelection, .{});
    try testing.expectEqual(20, b.h.comp.offers_destroyed);
    try testing.expect(!b.clip.has(.text));
    b.clip.deinit();
    try b.h.comp.sync(&b.h.conn);
    try testing.expect(b.h.comp.data_device_released);
    try b.h.finish();
}

test "something dragged over the window is turned down, and the clipboard stays" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    for ([_]bool{ true, false }) |dropped| try b.send(Compositor.dragOver, .{ s, &[_][]const u8{"text/uri-list"}, dropped });
    try testing.expect(!b.h.comp.offer_accepted);
    try testing.expectEqual(2, b.h.comp.offers_destroyed);
    try testing.expect(b.clip.has(.text) and !b.clip.has(.uris));
}

const Event = root.clipboard.DragEvent;
const Action = p.wl_data_device_manager.DndAction;

/// The compositor does this, and the clipboard says that of our drag.
fn says(b: *Bench, want: ?Event, comptime what: anytype, args: anytype) !void {
    try b.send(what, args);
    try testing.expectEqualDeep(want, b.clip.takeDrag());
    try testing.expectEqual(null, b.clip.takeDrag());
}

test "dragging out: what is offered, over ourselves and away, and another app reads it after" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    const icon = try b.h.surface();
    try b.clip.copy(.{ .text = "copied" }, 1);
    try b.clip.drag(.{ .text = "/a", .files = "copy\nfile:///a", .uris = "file:///a\r\n", .transfer = "key" }, .{ .origin = s, .serial = 9, .icon = icon, .move = true });
    try b.pump();
    const d = &b.h.comp.drag;
    try testing.expectEqualDeep(Compositor.Drag{ .source = b.h.comp.data_source, .origin = s, .icon = icon, .serial = 9, .actions = Action.copy | Action.move, .count = 1 }, d.*);
    // Nothing that is the clipboard's alone, and the clipboard as it was.
    const mimes = "text/uri-list\ntext/plain;charset=utf-8\nUTF8_STRING\ntext/plain\nTEXT\nSTRING\napplication/vnd.portal.filetransfer\napplication/vnd.portal.files\n";
    try testing.expectEqualStrings(mimes, b.h.comp.sourceMimes());
    try testing.expect(b.clip.dragging() and b.clip.has(.text) and !b.clip.has(.uris));

    try says(&b, .{ .over = .{ .surface = s, .x = 5, .y = 7 } }, Compositor.dragEnter, .{ s, 5, 7 });
    try testing.expect(!b.h.comp.offer_accepted);
    try b.clip.acceptDrag(true);
    try says(&b, .{ .action = .move }, Compositor.dragSource, .{p.wl_data_source.Event{ .action = .{ .dnd_action = Action.move } }});
    try testing.expect(d.accepted);
    try says(&b, .{ .over = .{ .surface = s, .x = 6, .y = -2 } }, Compositor.dragEvent, .{p.wl_data_device.Event{ .motion = .{ .time = 1, .x = .fromInt(6), .y = .fromInt(-2) } }});
    try b.clip.acceptDrag(false);
    try says(&b, .{ .action = .copy }, Compositor.dragSource, .{p.wl_data_source.Event{ .action = .{ .dnd_action = Action.copy } }});
    try testing.expect(!d.accepted);
    try says(&b, .out, Compositor.dragEvent, .{p.wl_data_device.Event{ .leave = .{} }});
    try testing.expectEqual(1, b.h.comp.offers_destroyed);

    try says(&b, .ended, Compositor.dragSource, .{p.wl_data_source.Event{ .dnd_drop_performed = .{} }});
    try testing.expect(!b.clip.dragging());
    for ([_][]const u8{ "text/uri-list", "application/vnd.portal.filetransfer", "x-special/gnome-copied-files" }, [_][]const u8{ "file:///a\r\n", "key", "" }) |mime, want| {
        const fd = try b.reader(mime, null);
        defer sys.close(fd);
        const got = try readAll(fd);
        defer gpa.free(got);
        try testing.expectEqualStrings(want, got);
    }
    try says(&b, null, Compositor.dragSource, .{p.wl_data_source.Event{ .dnd_finished = .{} }});
    try testing.expectEqual(1, b.h.comp.sources_destroyed);
    try testing.expect(b.clip.has(.text));
}

test "dragging out: dropped on ourselves, refused, given up, and replaced" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    const performed: p.wl_data_source.Event = .{ .dnd_drop_performed = .{} };
    const drop: p.wl_data_device.Event = .{ .drop = .{} };
    // A compositor may say either first.
    for ([_]bool{ true, false }) |before| {
        try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 });
        try b.pump();
        try testing.expectEqual(Action.copy, b.h.comp.drag.actions);
        try says(&b, .{ .over = .{ .surface = s, .x = 1, .y = 1 } }, Compositor.dragEnter, .{ s, 1, 1 });
        try b.clip.acceptDrag(true);
        if (before) try says(&b, null, Compositor.dragSource, .{performed});
        try says(&b, .dropped, Compositor.dragEvent, .{drop});
        try testing.expect(!b.clip.dragging());
    }
    try testing.expectEqual(2, b.h.comp.sources_destroyed);
    // Let go where it isn't taken, by a compositor that says `drop` all the same, or that hadn't
    // heard (zui review 2026-12-24, IS-3).
    for ([_]?bool{ null, false }) |answer| {
        try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 });
        try b.pump();
        try says(&b, .{ .over = .{ .surface = s, .x = 1, .y = 1 } }, Compositor.dragEnter, .{ s, 1, 1 });
        if (answer) |yes| {
            try b.clip.acceptDrag(!yes);
            try b.clip.acceptDrag(yes);
        }
        try says(&b, .ended, Compositor.dragEvent, .{drop});
        try testing.expect(!b.clip.dragging());
    }
    // Refused or given up over ourselves: it is over, and the leave after it says nothing.
    try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 });
    try b.pump();
    try says(&b, .{ .over = .{ .surface = s, .x = 1, .y = 1 } }, Compositor.dragEnter, .{ s, 1, 1 });
    try says(&b, .ended, Compositor.dragSource, .{p.wl_data_source.Event{ .cancelled = .{} }});
    try says(&b, null, Compositor.dragEvent, .{p.wl_data_device.Event{ .leave = .{} }});
    // By the app.
    try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 });
    b.clip.endDrag();
    b.clip.endDrag();
    try b.pump();
    try testing.expect(!b.clip.dragging());
    try testing.expectEqual(6, b.h.comp.sources_destroyed);
    // One that another app has yet to read goes when the next begins.
    try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 });
    try b.pump();
    try says(&b, .ended, Compositor.dragSource, .{performed});
    try b.clip.drag(.{ .uris = "file:///b\r\n" }, .{ .origin = s, .serial = 1 });
    try b.pump();
    try testing.expectEqual(7, b.h.comp.sources_destroyed);
    // What another app drags over the window meanwhile isn't possible, and after it is refused.
    b.clip.endDrag();
    try says(&b, null, Compositor.dragOver, .{ s, &[_][]const u8{"text/uri-list"}, true });
}

test "dragging out needs version 3, and leaves nothing behind without memory" {
    var old: Bench = undefined;
    try old.init(.{ .data_version = 2 });
    try testing.expectError(error.Unsupported, old.clip.drag(.{ .text = "a" }, .{ .origin = 1, .serial = 1 }));
    old.deinit();
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        b.clip.gpa = failing.allocator();
        defer b.clip.gpa = gpa;
        b.clip.drag(.{ .text = "a", .uris = "file:///a\r\n" }, .{ .origin = s, .serial = 1 }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(!b.clip.dragging());
            continue;
        };
        break;
    }
    try testing.expectEqual(4, i);
    try b.pump();
}

const Incoming = root.clipboard.Incoming;
const list = &[_][]const u8{ "text/uri-list", "text/plain" };

/// The compositor does this, and the clipboard says that of what another app drags in.
fn hears(b: *Bench, want: []const Incoming, comptime what: anytype, args: anytype) !void {
    try b.h.send(what, args);
    try tells(b, want);
}
fn tells(b: *Bench, want: []const Incoming) !void {
    var n: usize = 0;
    for (0..2) |_| {
        try b.h.comp.sync(&b.h.conn);
        while (try b.h.conn.next()) |m| {
            try b.clip.handle(m);
            try testing.expectEqual(null, b.clip.takeDrag());
            const e = b.clip.takeIncoming() orelse continue;
            try testing.expect(n < want.len);
            try testing.expectEqualDeep(want[n], e);
            n += 1;
        }
    }
    try testing.expectEqual(want.len, n);
    try testing.expectEqual(0, b.h.comp.problem_count);
}

test "dragging in: read while it is over, taken as the keys say, and the other app told" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    const in = &b.h.comp.incoming;
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    try hears(&b, &.{.{ .over = .{ .surface = s, .x = 5, .y = 7 } }}, Compositor.dragIn, .{ s, 5, 7, list, Action.copy | Action.move });
    try testing.expect(b.clip.incomingHas(.uris) and !b.clip.incomingHas(.files));
    try testing.expectEqual(null, try b.clip.readIncoming(.files, 100));
    // The clipboard is another thing.
    try testing.expect(b.clip.has(.text) and !b.clip.has(.uris));

    var reading = (try b.clip.readIncoming(.uris, 100)).?;
    defer reading.deinit();
    try tells(&b, &.{});
    try testing.expectEqualStrings("text/uri-list", b.h.comp.askedMime());
    const theirs = b.h.comp.takeAsked().?;
    try testing.expect(!try reading.step(1));
    try sys.writeAll(theirs, "file:///a\r\n");
    sys.close(theirs);
    try testing.expect(try reading.step(2));
    try testing.expectEqualStrings("file:///a\r\n", reading.got.items);
    // Reading isn't taking.
    try testing.expect(!in.accepted and in.takes == 0);

    try b.clip.acceptIncoming(.{ .kind = .uris, .move = true });
    try b.clip.acceptIncoming(.{ .kind = .uris, .move = true });
    try tells(&b, &.{.{ .action = .move }});
    try testing.expectEqual(1, in.answers);
    try testing.expect(in.accepted and in.takes == Action.copy | Action.move and in.prefers == Action.move);
    try hears(&b, &.{.{ .action = .copy }}, Compositor.dragInKeys, .{Action.copy});
    try hears(&b, &.{.{ .action = .move }}, Compositor.dragInKeys, .{0});
    try hears(&b, &.{.{ .over = .{ .surface = s, .x = 6, .y = -2 } }}, Compositor.dragEvent, .{p.wl_data_device.Event{ .motion = .{ .time = 1, .x = .fromInt(6), .y = .fromInt(-2) } }});
    // Refused here, then taken again, as a copy alone.
    try b.clip.acceptIncoming(null);
    try tells(&b, &.{.{ .action = .none }});
    try testing.expect(!in.accepted);
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});

    // Nothing is finished before it is dropped.
    try b.clip.finishIncoming(true);
    try hears(&b, &.{.dropped}, Compositor.dragInLetGo, .{});
    // Too late to say otherwise, but it can still be read.
    try b.clip.acceptIncoming(null);
    var again = (try b.clip.readIncoming(.text, 100)).?;
    again.deinit();
    // Some compositors say that it left as well.
    try hears(&b, &.{}, Compositor.dragEvent, .{p.wl_data_device.Event{ .leave = .{} }});
    try testing.expectEqual(.dropped, in.state);
    try b.clip.finishIncoming(true);
    try b.clip.finishIncoming(true);
    try tells(&b, &.{});
    try testing.expectEqual(.finished, in.state);
    try testing.expectEqual(1, b.h.comp.offers_destroyed);
    try testing.expect(!b.clip.incomingHas(.uris) and b.clip.has(.text));
}

test "dragging in: not taken, left, not wanted after all, and what the other app doesn't allow" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    const in = &b.h.comp.incoming;
    const over: Incoming = .{ .over = .{ .surface = s, .x = 1, .y = 1 } };
    const both = Action.copy | Action.move;
    // Never answered.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try hears(&b, &.{.out}, Compositor.dragInLetGo, .{});
    try testing.expect(!b.clip.incomingHas(.uris));
    // A compositor that drops what was refused: it is not ours.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    try b.clip.acceptIncoming(null);
    try hears(&b, &.{ .{ .action = .none }, .out }, Compositor.dragEvent, .{p.wl_data_device.Event{ .drop = .{} }});
    // The same, dropped before it hears the refusal.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    try b.clip.acceptIncoming(null);
    try b.h.comp.fake.call(struct {
        fn drop(_: *wl.testing.Fake, context: ?*anyopaque) anyerror!void {
            const comp: *Compositor = @ptrCast(@alignCast(context.?));
            try comp.dragEvent(.{ .drop = .{} });
        }
    }.drop, &b.h.comp);
    while (try b.h.conn.next()) |m| {
        try b.clip.handle(m);
        try testing.expectEqualDeep(Incoming.out, b.clip.takeIncoming().?);
    }
    try b.pump();
    // It leaves, and the answer given there doesn't hold for the next.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    try hears(&b, &.{.out}, Compositor.dragEvent, .{p.wl_data_device.Event{ .leave = .{} }});
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try testing.expect(!in.accepted);
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    // Dropped, and then not wanted: the other app hears that nothing came of it.
    try hears(&b, &.{.dropped}, Compositor.dragInLetGo, .{});
    try b.clip.finishIncoming(false);
    try tells(&b, &.{});
    try testing.expectEqual(.cancelled, in.state);
    // It may only be copied, whatever is asked; or not at all.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, Action.copy });
    try b.clip.acceptIncoming(.{ .kind = .uris, .move = true });
    try tells(&b, &.{.{ .action = .copy }});
    try b.clip.acceptIncoming(.{ .kind = .uris, .copy = false, .move = true });
    try tells(&b, &.{.{ .action = .none }});
    try hears(&b, &.{.out}, Compositor.dragEvent, .{p.wl_data_device.Event{ .drop = .{} }});
    // A kind it doesn't have is turned down.
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, &[_][]const u8{"text/plain"}, Action.copy });
    try b.clip.acceptIncoming(.{ .kind = .text });
    try tells(&b, &.{.{ .action = .copy }});
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .none }});
    try testing.expect(!in.accepted);
    // Another comes before the end of one that was dropped: that one is let go.
    try b.clip.acceptIncoming(.{ .kind = .text });
    try tells(&b, &.{.{ .action = .copy }});
    try hears(&b, &.{.dropped}, Compositor.dragInLetGo, .{});
    const gone = b.h.comp.offers_destroyed;
    try hears(&b, &.{over}, Compositor.dragIn, .{ s, 1, 1, list, both });
    try testing.expectEqual(gone + 1, b.h.comp.offers_destroyed);
    try b.clip.finishIncoming(true);
    try tells(&b, &.{});
    try testing.expectEqual(.over, in.state);
    // The next one is another app's own affair, and has nothing to offer.
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    try hears(&b, &.{.dropped}, Compositor.dragInLetGo, .{});
    try hears(&b, &.{}, Compositor.dragEvent, .{p.wl_data_device.Event{ .enter = .{ .serial = 1, .surface = s, .x = .fromInt(1), .y = .fromInt(1), .id = 0 } }});
    try b.clip.finishIncoming(true);
    try tells(&b, &.{});
    try testing.expectEqual(.cancelled, in.state);
}

/// Offers nobody says what for: no `selection`, no `enter`.
fn offerIdly(comp: *Compositor, count: usize) anyerror!void {
    for (0..count) |_| {
        const id = try comp.fake.conn.create(&p.wl_data_offer.interface, comp.fake.conn.version(comp.data_device));
        try comp.fake.post(p.wl_data_device, comp.data_device, .{ .data_offer = .{ .id = id } });
    }
}

test "offers without a use never push out the clipboard, or what was dropped" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    try b.send(Compositor.offerSelection, .{&[_][]const u8{"text/plain"}});
    try b.send(Compositor.dragIn, .{ s, 1, 1, list, Action.copy });
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try b.pump();
    try b.send(Compositor.dragInLetGo, .{});
    // zui review 2026-12-24, IS-1: the first of the four went, whatever it was.
    try b.send(offerIdly, .{9});
    try testing.expect(b.clip.has(.text) and b.clip.incomingHas(.uris));
    try b.clip.finishIncoming(true);
    try b.pump();
    try testing.expectEqual(.finished, b.h.comp.incoming.state);
}

test "a take that neither copies nor moves is a refusal" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const s = try b.h.surface();
    try b.send(Compositor.dragIn, .{ s, 1, 1, list, Action.copy });
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try tells(&b, &.{.{ .action = .copy }});
    try b.clip.acceptIncoming(.{ .kind = .uris, .copy = false });
    // Let go before the compositor heard of it (zui review 2026-12-24, IS-4).
    try b.h.comp.fake.call(struct {
        fn drop(_: *wl.testing.Fake, context: ?*anyopaque) anyerror!void {
            const comp: *Compositor = @ptrCast(@alignCast(context.?));
            try comp.dragEvent(.{ .drop = .{} });
        }
    }.drop, &b.h.comp);
    try tells(&b, &.{.out});
    try testing.expect(!b.h.comp.incoming.accepted);
}

test "dragging in: not before version 3, and never mixed up with a drag of ours" {
    var old: Bench = undefined;
    try old.init(.{ .data_version = 2 });
    const s = try old.h.surface();
    try hears(&old, &.{}, Compositor.dragOver, .{ s, list, true });
    try testing.expectEqual(1, old.h.comp.offers_destroyed);
    old.deinit();
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const own = try b.h.surface();
    try b.clip.drag(.{ .uris = "file:///a\r\n" }, .{ .origin = own, .serial = 1 });
    try b.pump();
    try says(&b, .{ .over = .{ .surface = own, .x = 1, .y = 1 } }, Compositor.dragEnter, .{ own, 1, 1 });
    try testing.expectEqual(null, b.clip.takeIncoming());
    try testing.expect(!b.clip.incomingHas(.uris));
    try b.clip.acceptIncoming(.{ .kind = .uris });
    try b.pump();
    try testing.expect(!b.h.comp.drag.accepted);
}

test "without a clipboard, or a seat, it is empty and copying says so" {
    for ([_]Compositor{ .{ .data_version = 0 }, .{ .no_seat = true } }) |comp| {
        var b: Bench = undefined;
        try b.init(comp);
        defer b.deinit();
        try testing.expectError(error.Unsupported, b.clip.copy(.{ .text = "a" }, 1));
        try testing.expect(!b.clip.has(.text));
        try testing.expectEqual(Clipboard.Pasted.none, try b.clip.paste(.text, 10));
        try b.clip.clear(1);
        b.clip.step(0);
    }
    // Version 1 has no release.
    var b: Bench = undefined;
    try b.init(.{ .data_version = 1 });
    try b.clip.copy(.{ .text = "a" }, 1);
    try b.pump();
    b.deinit();
}

test "out of memory: a copy that fails leaves the clipboard as it was" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "old" }, 1);
    try b.pump();
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        // Freed through the same allocator underneath.
        b.clip.gpa = failing.allocator();
        defer b.clip.gpa = gpa;
        b.clip.copy(.{ .text = "new", .uris = "file:///a" }, 2) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            const s = (try blk: {
                b.clip.gpa = gpa;
                break :blk b.clip.paste(.text, 10);
            }).now;
            defer gpa.free(s);
            try testing.expectEqualStrings("old", s);
            continue;
        };
        break;
    }
    try testing.expect(i > 3);
    try b.pump();
    try testing.expect(b.clip.has(.uris));
}

test "after `clear` there is nothing, also before the compositor says so, and what another app copied is left" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.clip.copy(.{ .text = "mine" }, 1);
    // As a compositor does, our own is offered to us too.
    try b.send(struct {
        fn go(comp: *Compositor, mark: []const u8) anyerror!void {
            const keep = comp.selected;
            comp.selected = 0;
            try comp.offerSelection(&.{ "text/plain", mark });
            comp.selected = keep;
        }
    }.go, .{&b.clip.mark});
    try testing.expect(b.clip.has(.text));
    try b.clip.clear(3);
    try testing.expect(!b.clip.has(.text));
    try testing.expectEqual(.none, std.meta.activeTag(try b.clip.paste(.text, 64)));
    try b.pump();
    try testing.expect(!b.clip.has(.text));
}

test "what is picked in another app is pasted in the best form, and the clipboard stays as it is" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try testing.expect(!b.clip.picked.has());
    try testing.expectEqual(null, try b.clip.pastePicked(100));
    try b.send(Compositor.offerPicked, .{&[_][]const u8{"image/png"}});
    try testing.expect(!b.clip.picked.has());
    try b.send(Compositor.offerPicked, .{&[_][]const u8{ "STRING", "text/plain", "UTF8_STRING" }});
    try testing.expect(b.clip.picked.has() and !b.clip.has(.text));
    var r = (try b.clip.pastePicked(100)).?;
    defer r.deinit();
    try b.pump();
    try testing.expectEqualStrings("UTF8_STRING", b.h.comp.askedMime());
    const other = b.h.comp.takeAsked() orelse return error.NothingAsked;
    _ = try sys.write(other, "Grüße");
    try testing.expect(!try r.step(sys.monoNs()));
    sys.close(other);
    try testing.expect(try r.step(sys.monoNs()));
    try testing.expectEqualStrings("Grüße", r.got.items);
    try b.send(Compositor.offerPicked, .{&[_][]const u8{}});
    try testing.expect(!b.clip.picked.has());
}

test "what is picked here goes to every app that asks, this one too, until another app picks something" {
    const before = try openFds();
    {
        var b: Bench = undefined;
        try b.init(.{});
        defer b.deinit();
        try b.clip.pick("", 7);
        try b.pump();
        try testing.expectEqual(0, b.h.comp.picked_count);
        const long = try gpa.alloc(u8, 300_000);
        defer gpa.free(long);
        for (long, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
        try b.clip.pick("first", 7);
        try b.clip.pick(long, 8);
        try b.pump();
        try testing.expectEqual(2, b.h.comp.picked_count);
        try testing.expectEqual(root.picked.text_types.len, b.h.comp.picked_types);
        try testing.expect(b.clip.picked.has());
        // More than a pipe holds at once, and both ends are ours.
        var r = (try b.clip.pastePicked(1 << 20)).?;
        defer r.deinit();
        try b.pump();
        for (0..1000) |_| {
            b.clip.step(sys.monoNs());
            if (try r.step(sys.monoNs())) break;
        } else return error.NoEnd;
        try testing.expectEqualStrings(long, r.got.items);
        try testing.expectEqual(0, b.clip.sending());
        // A type that isn't text gets nothing, and an end.
        var ends: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&ends, .{ .CLOEXEC = true }));
        defer sys.close(ends[0]);
        try b.send(Compositor.askPicked, .{ "image/png", ends[1] });
        const nothing = try readAll(ends[0]);
        defer gpa.free(nothing);
        try testing.expectEqualStrings("", nothing);
        // Somebody reads slowly while another app picks: it gets all of it still.
        var slow: [2]sys.fd_t = undefined;
        _ = try sys.check(linux.pipe2(&slow, .{ .CLOEXEC = true }));
        defer sys.close(slow[0]);
        try b.send(Compositor.askPicked, .{ "text/plain", slow[1] });
        try testing.expectEqual(1, b.clip.sending());
        try b.send(Compositor.offerPicked, .{&[_][]const u8{"text/plain"}});
        try testing.expect(b.clip.picked.words == null and b.clip.picked.source == 0);
        try sys.setNonblocking(slow[0], true);
        var got: usize = 0;
        var buf: [32 << 10]u8 = undefined;
        for (0..1000) |_| {
            const n = sys.read(slow[0], &buf) catch |err| if (err == error.WouldBlock) {
                b.clip.step(sys.monoNs());
                continue;
            } else return err;
            if (n == 0) break;
            got += n;
        } else return error.NoEnd;
        try testing.expectEqual(long.len, got);
    }
    try testing.expectEqual(before, try openFds());
}

test "where the desktop has it switched off nothing is picked and nothing comes, and the clipboard works" {
    var b: Bench = undefined;
    try b.init(.{ .picks = false });
    defer b.deinit();
    try b.clip.pick("words", 7);
    try testing.expectEqual(null, try b.clip.pastePicked(100));
    try b.clip.copy(.{ .text = "copied" }, 7);
    try b.pump();
    try testing.expect(b.clip.has(.text) and b.h.comp.picked_count == 0);
}
