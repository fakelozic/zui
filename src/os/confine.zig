//! Locks this process in, for good: after `lock` it can open no file, reach no network, start no program and make
//! only the kernel calls it named. What it has open already keeps working.
//!
//! For a program that takes data from others and holds something they want: the GPU painter, or an app on the
//! internet. Do first what needs files (fonts, drivers, settings), then lock, then look at the first foreign byte.
//! A mistake in the code after that gives an attacker very little.
//!
//! Name `write`, `rt_sigaction`, `rt_sigprocmask`, `gettid` and `tgkill` too, or a panic ends the process without
//! saying why.
//!
//! Two locks, one behind the other. Landlock takes away files, the network, signals to others and their abstract
//! sockets. seccomp refuses every call that isn't named, and memory that can be run. Neither needs root.
//!
//! ```zig
//! const held = zui.os.confine.lock(.{ .calls = &.{ .read, .write, .ppoll, .close, .exit_group } });
//! if (!held.all()) return error.NotLockedIn;
//! ```

const std = @import("std");
const sys = @import("sys.zig");
const linux = std.os.linux;

/// What a process may still do.
pub const Rules = struct {
    /// The kernel calls that go on working. All others fail with EPERM. `mmap` and `mprotect` never give memory that
    /// can be run, named or not.
    calls: []const linux.SYS,
    /// Which devices `ioctl` may speak to, by the letter of their requests (`_IOC_TYPE`: 'd' for DRM). Needs
    /// `.ioctl` in `calls`.
    devices: []const u8 = &.{},
    /// Files that can still be opened, to read and write; no others can. Needs `.openat` in `calls`, and then Landlock
    /// alone keeps the rest shut: look at `Held.files`. For a driver that opens its own device again, say.
    files: []const [*:0]const u8 = &.{},
};

/// Which locks hold. A kernel older than 5.13, or one built without them, has less.
pub const Held = struct {
    /// Files are out of reach, and with a newer kernel so are TCP (version 4), other programs' signals and abstract
    /// sockets (6) and UDP (10): Landlock. Before its version 8 it locks in the calling thread and its children only. If
    /// there are other threads then, and `Rules.files` leaves the opening of files to it, this is false.
    files: bool,
    /// Only the named calls work, on every thread (seccomp).
    calls: bool,
    /// Other programs of the same user can't read this one's memory or attach to it.
    hidden: bool,

    /// All three.
    pub fn all(h: Held) bool {
        return h.files and h.calls and h.hidden;
    }
};

/// The most a list of calls and devices may hold.
pub const max_calls = 64;

/// Locks this process in. It can't be undone, and every child has it too, and every thread as `Held` says. Look at what `Held` says before
/// going on.
pub fn lock(rules: Rules) Held {
    std.debug.assert(rules.calls.len <= max_calls and rules.devices.len <= max_calls);
    const hidden = linux.errno(linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0)) == .SUCCESS;
    // Both locks ask for this: a program started from here can't gain rights (none can be started anyway).
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS)
        return .{ .files = false, .calls = false, .hidden = hidden };
    const files = shutFiles(rules.files);
    return .{ .files = files, .calls = shutCalls(rules), .hidden = hidden };
}

/// `struct landlock_ruleset_attr`, as far as version 6.
const Ruleset = extern struct { files: u64, net: u64, scoped: u64 };

/// Landlock, with no exceptions but these files.
fn shutFiles(except: []const [*:0]const u8) bool {
    const only_version = 1;
    const version = linux.syscall3(.landlock_create_ruleset, 0, 0, only_version);
    if (linux.errno(version) != .SUCCESS or version == 0) return false;
    // Each version knows more rights, and refuses a name it doesn't know.
    const file_rights: u6 = switch (version) {
        1 => 13,
        2 => 14, // moving between folders
        3, 4 => 15, // cutting files short
        5...8 => 16, // speaking to devices opened later
        else => 17, // connecting to sockets that have a path
    };
    const set: Ruleset = .{
        .files = (@as(u64, 1) << file_rights) - 1,
        // TCP, then UDP too: bind and connect.
        .net = if (version >= 10) 0b1111 else if (version >= 4) 0b11 else 0,
        .scoped = if (version >= 6) 0b11 else 0, // abstract sockets, signals
    };
    const size: usize = if (version >= 6) 24 else if (version >= 4) 16 else 8;
    const made = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&set), size, 0);
    if (linux.errno(made) != .SUCCESS) return false;
    const fd: sys.fd_t = @intCast(made);
    defer sys.close(fd);
    for (except) |path| if (!leaveOpen(fd, set.files, path)) return false;
    const every_thread = 1 << 3;
    if (!enough(version, except.len, otherThreads())) return false;
    return linux.errno(linux.syscall2(.landlock_restrict_self, made, if (version >= 8) every_thread else 0)) == .SUCCESS;
}

/// Whether Landlock can do what is asked of it. Where seccomp refuses to open any file, on every thread, it is the second
/// lock, and may be missing on some. Where files may be opened it is the only one.
fn enough(version: usize, exceptions: usize, others: bool) bool {
    return version >= 8 or exceptions == 0 or !others;
}

/// Whether this process has more threads than the calling one: a graphics driver starts some. True if nobody says.
fn otherThreads() bool {
    var about: linux.Statx = undefined;
    // A folder for each, and two links more.
    if (linux.errno(linux.statx(linux.AT.FDCWD, "/proc/self/task", 0, .{ .NLINK = true }, &about)) != .SUCCESS) return true;
    return about.nlink != 3;
}

/// Takes one file out of the lock. A file that isn't there needs no exception. A folder gets none: all in it would have it.
fn leaveOpen(set: sys.fd_t, handled: u64, path: [*:0]const u8) bool {
    const file = sys.open(path, .{ .PATH = true, .CLOEXEC = true }, 0) catch |err| return err == error.NotFound;
    defer sys.close(file);
    if ((sys.fstat(file) catch return false).kind == .directory) return false;
    // `struct landlock_path_beneath_attr`, which has no padding.
    const Rule = extern struct { rights: u64 align(4), file: i32 };
    comptime std.debug.assert(@sizeOf(Rule) == 12);
    const write_read_ioctl = 1 << 1 | 1 << 2 | 1 << 15;
    const rule: Rule = .{ .rights = write_read_ioctl & handled, .file = file };
    const path_beneath = 1;
    return linux.errno(linux.syscall4(.landlock_add_rule, @intCast(set), path_beneath, @intFromPtr(&rule), 0)) == .SUCCESS;
}

/// This machine as the kernel names it to a filter (`AUDIT_ARCH_*`). Zig 0.17.1's `linux.AUDIT` doesn't compile.
/// Null where nobody has tried: `calls` is then never held.
const machine_here: ?u32 = switch (@import("builtin").cpu.arch) {
    .x86_64 => 0xC000003E,
    .aarch64 => 0xC00000B7,
    else => null,
};

/// One step of a seccomp program (`struct sock_filter`).
const Step = extern struct { code: u16, yes: u8 = 0, no: u8 = 0, value: u32 };

/// The filter: which calls pass.
const Program = struct {
    steps: [4 * max_calls + 32]Step = undefined,
    len: usize = 0,

    // Classic BPF: load a word of `seccomp_data`, keep some bits, compare, answer.
    const load = 0x20;
    const mask = 0x54;
    const equal = 0x15;
    const any_bit = 0x45;
    const answer = 0x06;

    // Where `seccomp_data` has them.
    const number = 0;
    const machine = 4;
    fn argument(n: u32) u32 {
        const low: u32 = if (@import("builtin").cpu.arch.endian() == .little) 0 else 4;
        return 16 + 8 * n + low;
    }

    const refuse: u32 = linux.SECCOMP.RET.ERRNO | @as(u32, @backingInt(linux.E.PERM));

    fn add(p: *Program, step: Step) void {
        p.steps[p.len] = step;
        p.len += 1;
    }

    fn of(rules: Rules, here: u32) Program {
        var p: Program = .{};
        // Another machine's calls have other numbers: a 32-bit program's, on x86-64.
        p.add(.{ .code = load, .value = machine });
        p.add(.{ .code = equal, .yes = 1, .value = here });
        p.add(.{ .code = answer, .value = linux.SECCOMP.RET.KILL_PROCESS });
        p.add(.{ .code = load, .value = number });
        for (rules.calls) |call| switch (call) {
            // Never memory that can be run.
            .mmap, .mprotect => {
                p.add(.{ .code = equal, .no = 4, .value = @intCast(@backingInt(call)) });
                p.add(.{ .code = load, .value = argument(2) });
                p.add(.{ .code = any_bit, .no = 1, .value = 4 }); // PROT_EXEC
                p.add(.{ .code = answer, .value = refuse });
                p.add(.{ .code = answer, .value = linux.SECCOMP.RET.ALLOW });
            },
            .ioctl => {
                p.add(.{ .code = equal, .no = @intCast(3 + 2 * rules.devices.len), .value = @intCast(@backingInt(call)) });
                p.add(.{ .code = load, .value = argument(1) });
                p.add(.{ .code = mask, .value = 0xff00 });
                for (rules.devices) |letter| {
                    p.add(.{ .code = equal, .no = 1, .value = @as(u32, letter) << 8 });
                    p.add(.{ .code = answer, .value = linux.SECCOMP.RET.ALLOW });
                }
                p.add(.{ .code = answer, .value = refuse });
            },
            else => {
                p.add(.{ .code = equal, .no = 1, .value = @intCast(@backingInt(call)) });
                p.add(.{ .code = answer, .value = linux.SECCOMP.RET.ALLOW });
            },
        };
        p.add(.{ .code = answer, .value = refuse });
        return p;
    }
};

/// seccomp, on every thread at once.
fn shutCalls(rules: Rules) bool {
    const program: Program = .of(rules, machine_here orelse return false);
    const Fprog = extern struct { len: u16, steps: [*]const Step };
    const given: Fprog = .{ .len = @intCast(program.len), .steps = &program.steps };
    // More than 0 names a thread that couldn't take it.
    return linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, linux.SECCOMP.FILTER_FLAG.TSYNC, &given) == 0;
}

/// What a filter answers to a call, worked out here: the tests can't lock their own process in.
fn answerTo(p: *const Program, number: u32, machine: u32, args: [6]u64) u32 {
    var data: [64]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], number, .native);
    std.mem.writeInt(u32, data[4..8], machine, .native);
    std.mem.writeInt(u64, data[8..16], 0, .native);
    for (args, 0..) |a, i| std.mem.writeInt(u64, data[16 + 8 * i ..][0..8], a, .native);
    var word: u32 = 0;
    var at: usize = 0;
    while (true) {
        const step = p.steps[at];
        at += 1;
        switch (step.code) {
            Program.load => word = std.mem.readInt(u32, data[step.value..][0..4], .native),
            Program.mask => word &= step.value,
            Program.equal => at += if (word == step.value) step.yes else step.no,
            Program.any_bit => at += if (word & step.value != 0) step.yes else step.no,
            Program.answer => return step.value,
            else => unreachable,
        }
    }
}

test "a filter lets through the calls it names, and nothing else" {
    const RET = linux.SECCOMP.RET;
    const here = machine_here orelse return error.SkipZigTest;
    const none: [6]u64 = @splat(0);
    const p: Program = .of(.{ .calls = &.{ .read, .mmap, .ioctl, .mprotect, .close }, .devices = "dF" }, here);
    const answers = struct {
        fn to(q: *const Program, call: linux.SYS, args: [6]u64) u32 {
            return answerTo(q, @intCast(@backingInt(call)), here, args);
        }
    }.to;
    for ([_]linux.SYS{ .read, .close }) |call| try std.testing.expectEqual(RET.ALLOW, answers(&p, call, none));
    for ([_]linux.SYS{ .write, .openat, .socket, .execve, .ptrace, .process_vm_readv, .clone, .memfd_create, .io_uring_setup }) |call|
        try std.testing.expectEqual(Program.refuse, answers(&p, call, none));
    // Memory to read and write, not to run.
    for ([_]linux.SYS{ .mmap, .mprotect }) |call| {
        try std.testing.expectEqual(RET.ALLOW, answers(&p, call, .{ 0, 4096, 1 | 2, 0, 0, 0 }));
        for ([_]u64{ 4, 5, 7 }) |how| try std.testing.expectEqual(Program.refuse, answers(&p, call, .{ 0, 4096, how, 0, 0, 0 }));
    }
    // Devices by their letter: TIOCSTI (0x5412) types into a terminal.
    try std.testing.expectEqual(RET.ALLOW, answers(&p, .ioctl, .{ 3, 0xc0106442, 0, 0, 0, 0 }));
    try std.testing.expectEqual(RET.ALLOW, answers(&p, .ioctl, .{ 3, 0xc020462a, 0, 0, 0, 0 }));
    try std.testing.expectEqual(Program.refuse, answers(&p, .ioctl, .{ 3, 0x5412, 0, 0, 0, 0 }));
    // Another machine's numbers end the process, and so would x86-64's other table: its numbers are no call here.
    try std.testing.expectEqual(RET.KILL_PROCESS, answerTo(&p, 0, here ^ 1, none));
    try std.testing.expectEqual(Program.refuse, answerTo(&p, 0x4000_0000 | @as(u32, @intCast(@backingInt(linux.SYS.read))), here, none));
}

test "Landlock is enough only where it holds" {
    // Files that may be opened, by a thread it doesn't reach.
    try std.testing.expect(!enough(7, 1, true));
    try std.testing.expect(enough(7, 1, false) and enough(7, 0, true) and enough(8, 1, true));
    var go: std.atomic.Value(u32) = .init(0);
    const thread = try std.Thread.spawn(.{}, struct {
        fn wait(g: *std.atomic.Value(u32)) void {
            while (g.load(.acquire) == 0) std.atomic.spinLoopHint();
        }
    }.wait, .{&go});
    const others = otherThreads();
    go.store(1, .release);
    thread.join();
    try std.testing.expect(others);
}

test "a folder is no file to leave open" {
    const set: Ruleset = .{ .files = 1 << 13, .net = 0, .scoped = 0 };
    const made = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&set), 8, 0);
    if (linux.errno(made) != .SUCCESS) return error.SkipZigTest;
    const fd: sys.fd_t = @intCast(made);
    defer sys.close(fd);
    const rights = 1 << 1 | 1 << 2;
    try std.testing.expect(!leaveOpen(fd, rights, "/dev"));
    try std.testing.expect(leaveOpen(fd, 1 << 13, "/dev/no such thing"));
}

test "the longest list of rules still fits" {
    const calls: [max_calls]linux.SYS = @splat(.read);
    const p: Program = .of(.{ .calls = &calls }, 0);
    try std.testing.expect(p.len < p.steps.len);
    const with_devices = calls[1..].* ++ [_]linux.SYS{.ioctl};
    const q: Program = .of(.{ .calls = &with_devices, .devices = &@as([max_calls]u8, @splat('d')) }, 0);
    try std.testing.expect(q.len <= q.steps.len);
}
