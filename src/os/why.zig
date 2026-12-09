//! Failures with their words. Zig errors carry no data, so the words of a failure travel beside
//! it in a `Why`: fixed size, so it can be copied into a queue without allocating.
//!
//! lull and tape each had a `why.zig` with the same shape and their own kinds and sentences.
//! Here the shape is generic: the app gives its own `Kind` enum, which may declare
//!
//! - `pub fn write(kind: Kind, detail: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void`:
//!   the sentence people read (without it, the detail alone);
//! - `pub const Error: type` and `pub fn err(kind: Kind) Error`: the Zig error for each kind
//!   (without them, `error.Failed`).
//!
//! ```zig
//! const Kind = enum {
//!     usage, state,
//!     pub const Error = error{ Usage, State };
//!     pub fn err(k: Kind) Error { return switch (k) { .usage => error.Usage, .state => error.State }; }
//!     pub fn write(k: Kind, d: []const u8, w: *std.Io.Writer) !void { ... }
//! };
//! const W = zui.os.Why(Kind);
//! return W.fail(.state, "can't write {s}", .{path});   // W.last holds the words
//! ```

const std = @import("std");

/// The longest detail kept. Longer ones are cut on a character boundary and end in "...".
pub const capacity = 480;

/// A failure of one of the app's `Kind`s, with its words. See the file comment for what `Kind`
/// may declare.
pub fn Why(comptime Kind: type) type {
    return struct {
        const Self = @This();

        /// The Zig error a failure returns: `Kind.Error`, or `error{Failed}`.
        pub const Error = if (@hasDecl(Kind, "Error")) Kind.Error else error{Failed};

        /// What kind of failure.
        kind: Kind,
        buf: [capacity]u8 = undefined,
        len: usize = 0,

        /// The words of this thread's last failure. Set just before returning the error, read
        /// right after. One per `Kind` and per thread.
        pub threadlocal var last: Self = .{ .kind = @field(Kind, @typeInfo(Kind).@"enum".field_names[0]) };

        /// A failure with `fmt` filled in as its detail.
        pub fn make(kind: Kind, comptime fmt: []const u8, args: anytype) Self {
            var why: Self = .{ .kind = kind };
            const text = std.fmt.bufPrint(&why.buf, fmt, args) catch blk: {
                // Too long: keep what fits, cut on a character boundary.
                var cut = why.buf.len - 3;
                while (cut > 0 and (why.buf[cut] & 0xc0) == 0x80) cut -= 1;
                @memcpy(why.buf[cut..][0..3], "...");
                break :blk why.buf[0 .. cut + 3];
            };
            why.len = text.len;
            return why;
        }

        /// The words alone.
        pub fn detail(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        /// The same kind and the same words.
        pub fn eql(a: *const Self, b: *const Self) bool {
            return a.kind == b.kind and std.mem.eql(u8, a.detail(), b.detail());
        }

        /// What people read: `Kind.write`'s sentence, or the detail alone.
        pub fn format(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (@hasDecl(Kind, "write")) return Kind.write(self.kind, self.detail(), w);
            try w.writeAll(self.detail());
        }

        /// The Zig error for this failure's kind.
        pub fn err(self: *const Self) Error {
            if (@hasDecl(Kind, "err")) return Kind.err(self.kind);
            return error.Failed;
        }

        /// Records a failure in `last` and returns its error, for `return W.fail(...)`.
        pub fn fail(kind: Kind, comptime fmt: []const u8, args: anytype) Error {
            last = make(kind, fmt, args);
            return last.err();
        }
    };
}

const TestKind = enum {
    usage,
    links,
    no_device,

    pub const Error = error{ Usage, Links, NoDevice };

    pub fn err(kind: TestKind) Error {
        return switch (kind) {
            .usage => error.Usage,
            .links => error.Links,
            .no_device => error.NoDevice,
        };
    }

    pub fn write(kind: TestKind, d: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (kind) {
            .usage => try w.writeAll(d),
            .links => try w.print("Can't read the links file: {s}", .{d}),
            .no_device => try w.writeAll("Can't reach the speakers: no sound device is connected"),
        }
    }
};

test "failures read as the app's sentences, and long ones are cut on a character" {
    const W = Why(TestKind);
    var buf: [600]u8 = undefined;
    const links = W.make(.links, "line {d}: {s}", .{ 3, "a comma is missing" });
    try std.testing.expectEqualStrings("Can't read the links file: line 3: a comma is missing", try std.fmt.bufPrint(&buf, "{f}", .{&links}));
    const no_device = W.make(.no_device, "", .{});
    try std.testing.expectEqualStrings("Can't reach the speakers: no sound device is connected", try std.fmt.bufPrint(&buf, "{f}", .{&no_device}));
    var long: [900]u8 = undefined;
    @memset(&long, 'x');
    // A Devanagari letter (3 bytes) across the cut.
    @memcpy(long[476..479], "\xe0\xa4\x95");
    const cut = W.make(.usage, "{s}", .{&long});
    try std.testing.expect(cut.len <= capacity);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.detail()));
    try std.testing.expect(std.mem.endsWith(u8, cut.detail(), "..."));
}

test "fail keeps the words per thread and returns the kind's error" {
    const W = Why(TestKind);
    try std.testing.expectEqual(W.Error.Links, W.fail(.links, "line {d}", .{9}));
    try std.testing.expectEqualStrings("line 9", W.last.detail());
    try std.testing.expect(W.last.eql(&W.make(.links, "line 9", .{})));
    try std.testing.expect(!W.last.eql(&W.make(.usage, "line 9", .{})));
}

test "a plain enum gives error.Failed and the detail alone" {
    const W = Why(enum { a, b });
    try std.testing.expectEqual(error.Failed, W.fail(.b, "{s}", .{"words"}));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("words", try std.fmt.bufPrint(&buf, "{f}", .{&W.last}));
}
