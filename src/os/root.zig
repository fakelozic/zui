//! zui.os: the operating-system layer. Linux system calls without libc (libc is linked only for
//! `dlopen`), signals as a descriptor, starting programs, private files, a futex lock and a queue
//! that wakes `poll`, error words, a run-time library loader, and a JSON-lines logger.
//!
//! Nothing here allocates unless the caller passes an allocator, and nothing reads a global
//! environment: get an `Environ` from `main` and pass it down (see `Environ`).
//! A command-line tool can use this layer alone; every other zui layer builds on it.

const std = @import("std");
const builtin = @import("builtin");

/// Thin wrappers over Linux system calls, `Path`, `Environ`, file versions, clocks, `poll`.
pub const sys = @import("sys.zig");
/// Stop signals as a readable descriptor (signalfd).
pub const signals = @import("signals.zig");
/// Starting programs with fork and exec, and collecting them.
pub const spawn = @import("spawn.zig");
/// Locks a process in: no files, no network, only the kernel calls it named.
pub const confine = @import("confine.zig");
/// Small files of the app's own: safe reads, atomic replaces, lock files.
pub const private_file = @import("private_file.zig");
/// Memory for a password.
pub const secret = @import("secret.zig");
/// `readable`: whether ZON from a file may go to the parser of `std`, which has no limit of its own.
pub const zon = @import("zon.zig");
/// A futex `Mutex`, a fixed-size `Queue` that wakes `poll`, a `Bell` and a `Counter`.
pub const sync = @import("sync.zig");
/// A few helper threads for one large piece of work now and then.
pub const crew = @import("crew.zig");
/// Failures with their words: `Why(Kind)`, fixed size.
pub const why = @import("why.zig");
/// `Library`: load a C library at run time with `dlopen`.
pub const load = @import("load.zig");
/// `first`: the first character of bytes that may not be UTF-8.
pub const utf8 = @import("utf8.zig");
/// The logger: JSON lines, one file a day, 7 days kept, capped.
pub const log = @import("log.zig");
/// Random and damaged inputs for fuzz tests, and the round count from `-Dfuzz-rounds`.
pub const fuzz = @import("fuzz.zig");

/// The raw environment, passed down from `main` (see `sys.Environ`).
pub const Environ = sys.Environ;
/// A NUL-terminated path in a fixed buffer (see `sys.Path`).
pub const Path = sys.Path;
/// A futex lock that needs no `std.Io` (see `sync.Mutex`).
pub const Mutex = sync.Mutex;
/// A fixed-size queue whose pushes wake a `poll` (see `sync.Queue`).
pub const Queue = sync.Queue;
/// The calling thread and helpers that come and go (see `crew.Crew`).
pub const Crew = crew.Crew;
/// For an app's `std_options`: how large a stack std keeps in every thread, the main one too, to
/// print a trace on when the thread's own stack runs out.
///
/// ```zig
/// pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };
/// ```
///
/// std's 256 KiB are thread-local, which glibc fills with zeros: all of it is real memory, in every
/// thread, from its start. A debug build gets 128 KiB, the least that still prints the whole trace.
/// A release build gets none: there it only ever printed the address, and the system's crash log
/// has that too. Panics and other faults still print as before.
pub const signal_stack_size: ?u64 = if (builtin.mode == .debug) 1 << 17 else null;

/// A failure's words, carried beside its error (see `why.Why`).
pub const Why = why.Why;
/// A C library loaded at run time into a struct of function pointers (see `load.Library`).
pub const Library = load.Library;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(sys);
    std.testing.refAllDecls(signals);
    std.testing.refAllDecls(spawn);
    std.testing.refAllDecls(private_file);
    std.testing.refAllDecls(zon);
    std.testing.refAllDecls(sync);
    std.testing.refAllDecls(crew);
    std.testing.refAllDecls(why);
    std.testing.refAllDecls(load);
    std.testing.refAllDecls(log);
    std.testing.refAllDecls(utf8);
    std.testing.refAllDecls(fuzz);
    _ = @import("log/files.zig");
    _ = @import("log/limit.zig");
    _ = @import("log/record.zig");
}
