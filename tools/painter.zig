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
    onlyItsDriver(env);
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
    if (env.get(again) == null and ownMemory() > 32 << 20) startAgain(door);
    var painter = gpu.Painter(gpu.Card).init(std.heap.smp_allocator, &card, door) catch {
        say("no memory\n");
        return 2;
    };
    const held = os.confine.lock(gpu.painter.rules(card.device));
    if (!held.all()) {
        say("not locked in: ");
        say(if (!held.calls) "no seccomp\n" else if (!held.files) "no Landlock\n" else "others can read its memory\n");
        return 3;
    }
    painter.run(idle_ns) catch |err| {
        say(if (err == error.Lost) "the card was reset\n" else "can't wait for anyone\n");
        painter.deinit();
        return if (err == error.Lost) 5 else 2;
    };
    return 0;
}

/// The socket systemd listens on (sd_listen_fds): number 3, if it is meant for this process.
fn doorFrom(env: os.Environ) ?sys.fd_t {
    const pid = std.fmt.parseInt(linux.pid_t, env.get("LISTEN_PID") orelse return null, 10) catch return null;
    if (pid != linux.getpid() or !std.mem.eql(u8, env.get("LISTEN_FDS") orelse "", "1")) return null;
    const door = 3;
    // Anything else would ring for ever, with nobody there to let in.
    for ([_]struct { u32, u32 }{ .{ linux.SO.DOMAIN, linux.AF.UNIX }, .{ linux.SO.TYPE, linux.SOCK.SEQPACKET }, .{ linux.SO.ACCEPTCONN, 1 } }) |need| {
        var is: u32 = 0;
        var len: linux.socklen_t = @sizeOf(u32);
        _ = sys.check(linux.getsockopt(door, linux.SOL.SOCKET, need[0], std.mem.asBytes(&is), &len)) catch return null;
        if (is != need[1]) return null;
    }
    // Not for the driver's helpers, should it start any.
    _ = sys.check(linux.fcntl(door, linux.F.SETFD, linux.FD_CLOEXEC)) catch return null;
    return door;
}

/// Set in the environment of a painter that has started itself anew.
const again = "ZUI_PAINTER_AGAIN";

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" var environ: [*:null]?[*:0]const u8;

/// The first time, and after each update of the driver, its cache hasn't got the shader. Then the driver compiles it in
/// this very process and never gives back what that took: NVIDIA's kept 54 to 68 MB instead of 12 (620, 2026-12-24). So
/// the painter starts itself once more, as the same process with the same door, and finds the shader in the cache. That
/// takes some 60 ms. Returns only if it couldn't.
fn startAgain(door: sys.fd_t) void {
    if (setenv(again, "1", 1) != 0) return;
    // Nothing the driver opened goes along, and the door does.
    const close_on_exec = 4;
    _ = linux.syscall3(.close_range, @intCast(door + 1), std.math.maxInt(u32), close_on_exec);
    _ = linux.fcntl(door, linux.F.SETFD, 0);
    const argv = [_:null]?[*:0]const u8{"zui-painter"};
    _ = linux.execve("/proc/self/exe", &argv, environ);
    _ = linux.fcntl(door, linux.F.SETFD, linux.FD_CLOEXEC);
}

/// How much memory only this process has, in bytes. 0 if the kernel doesn't say.
fn ownMemory() u64 {
    const fd = sys.open("/proc/self/statm", .{ .CLOEXEC = true }, 0) catch return 0;
    defer sys.close(fd);
    var buf: [128]u8 = undefined;
    var words = std.mem.tokenizeAny(u8, buf[0 .. sys.read(fd, &buf) catch 0], " \n");
    _ = words.next();
    const here = std.fmt.parseInt(u64, words.next() orelse "", 10) catch return 0;
    const shared = std.fmt.parseInt(u64, words.next() orelse "", 10) catch return 0;
    return (here -| shared) * std.heap.pageSize();
}

/// libEGL loads the driver of every maker it finds, and asks each whether the card is its. With NVIDIA's card that brings
/// Mesa and LLVM in too: 4 MB of this process's own and 28 MB of code that it has no use for once locked in. So it is
/// told which one to load, unless somebody has told it already.
fn onlyItsDriver(env: os.Environ) void {
    const which = "__EGL_VENDOR_LIBRARY_FILENAMES";
    if (env.get(which) != null) return;
    var buf: [64]u8 = undefined;
    for (128..192) |i| {
        // The card `Card.open` takes: the first that opens.
        const node = std.fmt.bufPrintSentinel(&buf, "/dev/dri/renderD{d}", .{i}, 0) catch unreachable;
        sys.close(sys.open(node, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch continue);
        const link = std.fmt.bufPrintSentinel(&buf, "/sys/class/drm/renderD{d}/device/driver", .{i}, 0) catch unreachable;
        var to: [256]u8 = undefined;
        const len = sys.check(linux.readlink(link, &to, to.len)) catch return;
        if (!std.mem.endsWith(u8, to[0..len], "/nvidia")) return;
        for ([_][*:0]const u8{ "/etc/glvnd/egl_vendor.d/10_nvidia.json", "/usr/share/glvnd/egl_vendor.d/10_nvidia.json" }) |file| {
            _ = sys.stat(file, true) catch continue;
            _ = setenv(which, file, 0);
            return;
        }
        return;
    }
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
    for (&shapes, 0..) |*s, kind| s.* = .{ .rect = .{ 1, 1, 2, 2 }, .clip = .{ 0, 0, 64, 64 }, .kind = @intCast(kind), .width = 0.5 };
    const fence = try card.paint(&sheet, &guest, &shapes, .whole(64, 64), .{ .color = @splat(255) });
    defer sys.close(fence);
    var wait = [_]linux.pollfd{.{ .fd = fence, .events = linux.POLL.IN, .revents = 0 }};
    sys.poll(&wait, 5 * std.time.ns_per_s) catch {};
}

fn say(text: []const u8) void {
    _ = linux.write(2, text.ptr, text.len);
}
