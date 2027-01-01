//! Memory for a password: it is never written to the disk, neither to the swap nor in a crash's dump, a child process gets it
//! empty, and it is wiped when it is given back.
//!
//! Whole pages, so for the few things that need it. The kernel lets a program lock only so much (8 MB as a rule). Beyond
//! that the memory still works and is still wiped, and may reach the swap.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

/// Gives such memory.
pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

const page = std.heap.page_size_min;

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > page) return null;
    const whole = std.mem.alignForward(usize, len, page);
    const at = sys.check(linux.mmap(null, whole, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0)) catch return null;
    const memory: [*]u8 = @ptrFromInt(at);
    _ = linux.mlock(memory, whole);
    _ = linux.madvise(memory, whole, linux.MADV.DONTDUMP);
    _ = linux.madvise(memory, whole, linux.MADV.WIPEONFORK);
    return memory;
}

fn resize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
    if (std.mem.alignForward(usize, len, page) != std.mem.alignForward(usize, memory.len, page)) return false;
    if (len < memory.len) std.crypto.secureZero(u8, memory[len..]);
    return true;
}

fn remap(o: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, from: usize) ?[*]u8 {
    return if (resize(o, memory, alignment, len, from)) memory.ptr else null;
}

fn free(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    std.crypto.secureZero(u8, memory);
    _ = linux.munmap(@alignCast(memory.ptr), std.mem.alignForward(usize, memory.len, page));
}

test "memory for a password is locked, left out of dumps, and a child finds it empty" {
    const testing = std.testing;
    const words = try allocator.dupe(u8, "correct horse");
    defer allocator.free(words);
    // What the kernel says about it.
    const file = try sys.open("/proc/self/smaps", .{ .CLOEXEC = true }, 0);
    defer sys.close(file);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    while (true) {
        try all.ensureUnusedCapacity(testing.allocator, 64 << 10);
        const n = try sys.read(file, all.unusedCapacitySlice());
        if (n == 0) break;
        all.items.len += n;
    }
    var start: [20]u8 = undefined;
    const from = std.mem.indexOf(u8, all.items, try std.fmt.bufPrint(&start, "{x}-", .{@intFromPtr(words.ptr)})).?;
    const at = std.mem.indexOfPos(u8, all.items, from, "VmFlags:").?;
    const flags = all.items[at..std.mem.indexOfScalarPos(u8, all.items, at, '\n').?];
    for ([_][]const u8{ " lo", " dd", " wf" }) |flag| try testing.expect(std.mem.indexOf(u8, flags, flag) != null);

    const child: i32 = @intCast(try sys.check(linux.fork()));
    if (child == 0) linux.exit_group(@intFromBool(!std.mem.allEqual(u8, words, 0)));
    var status: i32 = 0;
    _ = try sys.check(linux.waitpid(child, &status, 0));
    try testing.expectEqual(0, status);
    try testing.expectEqualStrings("correct horse", words);
}

test "it grows within its page, and is wiped where it shrinks" {
    const testing = std.testing;
    var words = try allocator.alloc(u8, 100);
    defer allocator.free(words);
    @memset(words, 'x');
    try testing.expect(allocator.resize(words, 40));
    try testing.expect(std.mem.allEqual(u8, words.ptr[40..100], 0));
    try testing.expect(!allocator.resize(words[0..40], page + 1));
    words = words[0..40];
}
