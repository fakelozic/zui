//! Widget ids: 64-bit hashes of the parent scope's id and the widget's label, or of an explicit
//! key (docs/decisions/0005-widget-ids.md).
//!
//! Only widgets with state get an id (a button's hover, press and focus). Text that only shows
//! something has none; the damage tracker knows it by its place in its parent.

const std = @import("std");

/// A widget's identity from frame to frame.
pub const Id = u64;

/// The scope every frame starts in.
pub const root: Id = 0x7a75_695f_726f_6f74; // "zui_root"

/// The id of `label` (or a key) inside the scope `parent`.
pub fn of(parent: Id, label: []const u8) Id {
    return std.hash.Wyhash.hash(parent, label);
}

/// The id of any plain value (an integer row id, an enum) inside `parent`: for `Ui.scope`.
/// A byte slice hashes its bytes, as `of` does; anything else hashes its in-memory bytes, so pass
/// values without padding (integers, enums, arrays of them).
pub fn ofValue(parent: Id, key: anytype) Id {
    const T = @TypeOf(key);
    if (comptime isBytes(T)) return of(parent, key);
    return std.hash.Wyhash.hash(parent ^ 0x9e37_79b9_7f4a_7c15, std.mem.asBytes(&key));
}

fn isBytes(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |info| switch (info.size) {
            .slice => info.child == u8,
            .one => switch (@typeInfo(info.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

test "an id follows its scope and its label" {
    const a = of(root, "Save");
    try std.testing.expectEqual(a, of(root, "Save"));
    try std.testing.expect(a != of(root, "Cancel"));
    try std.testing.expect(a != of(of(root, "row 1"), "Save"));
}

test "a scope key can be a string or an integer" {
    try std.testing.expectEqual(of(root, "abc"), ofValue(root, "abc"));
    const s: []const u8 = "abc";
    try std.testing.expectEqual(of(root, "abc"), ofValue(root, s));
    try std.testing.expect(ofValue(root, @as(u32, 1)) != ofValue(root, @as(u32, 2)));
    try std.testing.expectEqual(ofValue(root, @as(u64, 7)), ofValue(root, @as(u64, 7)));
}
