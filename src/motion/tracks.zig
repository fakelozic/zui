//! `Tracks(T)`: a value of several numbers, each of them a `Track`: a colour, a rectangle, a point.
//!
//! One `Track` from 0 to 1 with `mix` does for two ends that stay the same. Where the end itself may change half way, as for a row that
//! gets another place while it is on its way to one, each number has to keep a speed of its own, and that is this.

const std = @import("std");
const time = @import("time.zig");
const track_mod = @import("track.zig");

const Error = time.Error;
const Next = time.Next;
const Track = track_mod.Track;

/// How many numbers are in a `T`.
fn count(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .float => 1,
        .array => |a| a.len * count(a.child),
        .@"struct" => |s| blk: {
            var n: usize = 0;
            for (s.field_types) |F| n += count(F);
            break :blk n;
        },
        else => @compileError("Tracks needs floats, or arrays and structs of them, not " ++ @typeName(T)),
    };
}

/// A value of type `T` that the app animates: floats, or arrays and structs of them (a `draw.Rect`, a `draw.Color`, a `[2]f32`). It is plain
/// data, 112 bytes for each number.
pub fn Tracks(comptime T: type) type {
    return struct {
        const Self = @This();
        /// How many numbers it has.
        pub const len = count(T);

        /// One for each number, in the order they have in `T`.
        each: [len]Track,

        /// At rest at `place`, all with the same spring and tolerance. Fails with `BadValue` or `BadSpring`.
        pub fn init(place: T, options: Track.Options) Error!Self {
            var t: Self = undefined;
            for (&t.each, flat(place)) |*one, v| one.* = try .init(v, options);
            return t;
        }

        /// Springs to `target` from where it is at `at`, each number with the speed it has. The target it already has changes nothing.
        /// On an error nothing has changed.
        pub fn to(t: *Self, target: T, at: u64) Error!void {
            var new = t.*;
            for (&new.each, flat(target)) |*one, v| try one.to(v, at);
            t.* = new;
        }

        /// Puts it at `place` at once, at rest.
        pub fn jump(t: *Self, place: T) Error!void {
            var new = t.*;
            for (&new.each, flat(place)) |*one, v| try one.jump(v);
            t.* = new;
        }

        /// Cancels the motion: it rests where it is at `at`.
        pub fn stop(t: *Self, at: u64) void {
            for (&t.each) |*one| one.stop(at);
        }

        /// Puts it where it was heading, at once.
        pub fn finish(t: *Self) void {
            for (&t.each) |*one| one.finish();
        }

        /// Where it is at `now`.
        pub fn value(t: *const Self, now: u64) T {
            var all: [len]f32 = undefined;
            for (&all, &t.each) |*v, *one| v.* = one.value(now);
            return whole(all);
        }

        /// Where it is heading, or rests.
        pub fn end(t: *const Self) T {
            var all: [len]f32 = undefined;
            for (&all, &t.each) |*v, *one| v.* = time.narrow(one.target);
            return whole(all);
        }

        /// What it needs after `now`: a picture while any of it moves.
        pub fn next(t: *const Self, now: u64) Next {
            var n: Next = .rest;
            for (&t.each) |*one| n = n.sooner(one.sample(now).next);
            return n;
        }

        fn flat(v: T) [len]f32 {
            var all: [len]f32 = undefined;
            var n: usize = 0;
            put(T, v, &all, &n);
            return all;
        }

        fn put(comptime V: type, v: V, all: *[len]f32, n: *usize) void {
            switch (@typeInfo(V)) {
                .float => {
                    all[n.*] = @floatCast(v);
                    n.* += 1;
                },
                .array => |a| for (v) |one| put(a.child, one, all, n),
                .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| put(F, @field(v, name), all, n),
                else => comptime unreachable,
            }
        }

        fn whole(all: [len]f32) T {
            var n: usize = 0;
            return take(T, &all, &n);
        }

        fn take(comptime V: type, all: *const [len]f32, n: *usize) V {
            switch (@typeInfo(V)) {
                .float => {
                    defer n.* += 1;
                    return all[n.*];
                },
                .array => |a| {
                    var out: V = undefined;
                    for (&out) |*one| one.* = take(a.child, all, n);
                    return out;
                },
                .@"struct" => |s| {
                    var out: V = undefined;
                    inline for (s.field_names, s.field_types) |name, F| @field(out, name) = take(F, all, n);
                    return out;
                },
                else => comptime unreachable,
            }
        }
    };
}
