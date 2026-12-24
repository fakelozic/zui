//! `zui-painter`: paints for every app of one user, on the card, and can do nothing else (`zui.gpu.Painter`).
//!
//! systemd opens its door and starts it when the first app connects, so no app is its parent and none has to wait for
//! it at login. It leaves after half a minute with nobody there. docs/concepts/gpu.md has the two unit files.
//!
//! It opens the card, tries it, locks itself in, and only then looks at what anyone sent. If any of the locks doesn't
//! hold it won't start: apps then paint on the processor, as they do without a card.
//!
//! Exit codes: 0 nobody left, 2 no card it can use, 3 not locked in, 4 no door, 5 the card was reset.

const std = @import("std");
const zui = @import("zui");
const gpu = zui.gpu;
const os = zui.os;
const sys = os.sys;
const linux = sys.linux;

comptime {
    // Every index and every sum is checked in here, whatever else is built for speed.
    if (!std.debug.runtime_safety) @compileError("build zui-painter with -Doptimize=ReleaseSafe: it reads what other programs write");
}

pub const std_options: std.Options = .{ .signal_stack_size = os.signal_stack_size };

const idle_ns = 30 * std.time.ns_per_s;

/// Opens the card, locks the process in, and paints.
pub fn main(init: std.process.Init.Minimal) u8 {
    const env: os.Environ = .of(init.environ);
    const door = doorFrom(env) orelse {
        say("no door: start it from a systemd socket (LISTEN_FDS=1, a listening SOCK_SEQPACKET socket)\n");
        return 4;
    };
    var why: []const u8 = "";
    var card = gpu.Card.open(null, &why) catch {
        say("no card: ");
        say(why);
        say("\n");
        return 2;
    };
    // The driver finishes setting itself up with its first frame, and needs files for that.
    rehearse(&card) catch {
        say("the card can't paint\n");
        return 2;
    };
    var painter = gpu.Painter(gpu.Card).init(std.heap.smp_allocator, &card, door) catch {
        say("no memory\n");
        return 2;
    };
    const held = os.confine.lock(gpu.painter.rules());
    if (!held.all()) {
        say("not locked in: ");
        say(if (!held.calls) "no seccomp\n" else if (!held.files) "no Landlock\n" else "others can read its memory\n");
        return 3;
    }
    painter.run(idle_ns) catch {
        say("the card was reset\n");
        painter.deinit();
        return 5;
    };
    return 0;
}

/// The socket systemd listens on (sd_listen_fds): number 3, if it is meant for this process.
fn doorFrom(env: os.Environ) ?sys.fd_t {
    const pid = std.fmt.parseInt(linux.pid_t, env.get("LISTEN_PID") orelse return null, 10) catch return null;
    if (pid != linux.getpid() or !std.mem.eql(u8, env.get("LISTEN_FDS") orelse "", "1")) return null;
    const door = 3;
    // Not for the driver's helpers, should it start any.
    _ = sys.check(linux.fcntl(door, linux.F.SETFD, linux.FD_CLOEXEC)) catch return null;
    return door;
}

/// One of everything, small.
fn rehearse(card: *gpu.Card) gpu.card.Error!void {
    var sheet = try card.makeSheet(64, 64, std.math.maxInt(u64));
    defer card.dropSheet(&sheet);
    var guest = try card.makeGuest();
    defer card.dropGuest(&guest);
    const px: [16]u8 = @splat(255);
    try card.putMark(&guest, .{ .width = 2, .height = 2, .picture = true }, &px);
    try card.putMark(&guest, .{ .width = 4, .height = 4 }, &px);
    var shapes: [4]gpu.Shape = undefined;
    for (&shapes, 0..) |*s, kind| s.* = .{ .rect = .{ 1, 1, 2, 2 }, .clip = .{ 0, 0, 64, 64 }, .kind = @intCast(kind), .width = 1 };
    const fence = try card.paint(&sheet, &guest, &shapes, .whole(64, 64), .{ .color = @splat(255) });
    defer sys.close(fence);
    var wait = [_]linux.pollfd{.{ .fd = fence, .events = linux.POLL.IN, .revents = 0 }};
    sys.poll(&wait, 5 * std.time.ns_per_s) catch {};
}

fn say(text: []const u8) void {
    _ = linux.write(2, text.ptr, text.len);
}
