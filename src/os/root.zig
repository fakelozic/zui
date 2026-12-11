//! zui.os: the operating-system layer. Linux system calls without libc (libc is linked only for
//! `dlopen`), signals as a descriptor, starting programs, private files, a futex lock and a queue
//! that wakes `poll`, error words, a run-time library loader, and a JSON-lines logger.
//!
//! Nothing here allocates unless the caller passes an allocator, and nothing reads a global
//! environment: get an `Environ` from `main` and pass it down (see `Environ`).
//! A command-line tool can use this layer alone; every other zui layer builds on it.

const std = @import("std");

/// Thin wrappers over Linux system calls, `Path`, `Environ`, file versions, clocks, `poll`.
pub const sys = @import("sys.zig");
/// Stop signals as a readable descriptor (signalfd).
pub const signals = @import("signals.zig");
/// Starting programs with fork and exec, and collecting them.
pub const spawn = @import("spawn.zig");
/// Small files of the app's own: safe reads, atomic replaces, lock files.
pub const private_file = @import("private_file.zig");
/// A futex `Mutex`, a fixed-size `Queue` that wakes `poll`, a `Bell` and a `Counter`.
pub const sync = @import("sync.zig");
/// Failures with their words: `Why(Kind)`, fixed size.
pub const why = @import("why.zig");
/// `Library`: load a C library at run time with `dlopen`.
pub const load = @import("load.zig");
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
    std.testing.refAllDecls(sync);
    std.testing.refAllDecls(why);
    std.testing.refAllDecls(load);
    std.testing.refAllDecls(log);
    std.testing.refAllDecls(fuzz);
    _ = @import("log/files.zig");
    _ = @import("log/limit.zig");
    _ = @import("log/record.zig");
}
