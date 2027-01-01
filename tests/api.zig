//! docs/api/*.json against the compiler: every name in the files is a declaration that exists, and
//! every public declaration of what they list is in them. `tools/apidoc.zig` reads the syntax tree;
//! this asks `@typeInfo`, so neither can be wrong alone.

const std = @import("std");
const zui = @import("zui");
const testing = std.testing;

const files = [_][]const u8{ @embedFile("motion.json"), @embedFile("ui.json"), @embedFile("parts.json"), @embedFile("run.json") };

/// Where to start, and what to give the generic ones to have something to look at.
const roots = .{
    .{ "zui.motion", zui.motion },
    .{ "zui.ui", zui.ui },
    .{ "zui.Ui", zui.Ui },
    .{ "zui.parts", zui.parts },
    .{ "zui.runner", zui.runner },
    .{ "zui.motion.Tracks()", zui.motion.Tracks([2]f32) },
    .{ "zui.ui.testing.Replay()", zui.ui.testing.Replay(struct {}) },
    .{ "zui.runner.Runner()", zui.runner.Runner(struct {}) },
    .{ "zui.runner.Options()", zui.runner.Options(struct {}) },
};

/// The compiler's names, each with the container it is in.
const Real = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,
    containers: std.StringHashMapUnmanaged(void) = .empty,
    arena: std.mem.Allocator,

    /// Everything public in `T`, and in what that holds, down to `depth` more.
    fn collect(r: *Real, comptime T: type, comptime name: []const u8, comptime depth: usize) !void {
        @setEvalBranchQuota(100_000);
        try r.containers.put(r.arena, name, {});
        inline for (comptime std.meta.declarations(T)) |decl| {
            const inner = name ++ "." ++ decl;
            try r.names.put(r.arena, inner, {});
            if (depth > 0 and @TypeOf(@field(T, decl)) == type) switch (@typeInfo(@field(T, decl))) {
                .@"struct", .@"union", .@"enum" => try r.collect(@field(T, decl), inner, depth - 1),
                else => {},
            };
        }
    }
};

test "the API index and the compiler agree, name by name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var real: Real = .{ .arena = arena };
    inline for (roots) |root| try real.collect(root[1], root[0], 3);

    var listed: std.StringHashMapUnmanaged(void) = .empty;
    var wrong: usize = 0;
    var entries: usize = 0;
    var examples: usize = 0;
    for (files) |bytes| {
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
        try testing.expectEqual(@as(i64, 1), doc.object.get("schema").?.integer);
        for (doc.object.get("entries").?.array.items) |entry| {
            entries += 1;
            const e = entry.object;
            if (e.get("examples")) |list| examples += list.array.items.len;
            try listed.put(arena, e.get("name").?.string, {});
            if (e.get("aliases")) |list| for (list.array.items) |a| try listed.put(arena, a.string, {});
            // An entry without a word about it is no use to anyone.
            if (e.get("doc") == null) {
                std.debug.print("{s} has no doc\n", .{e.get("name").?.string});
                wrong += 1;
            }
        }
    }
    // Every name is real. zui's own top level isn't walked (it imports everything).
    var it = listed.keyIterator();
    while (it.next()) |name| {
        if (std.mem.countScalar(u8, name.*, '.') < 2) continue;
        if (!real.names.contains(name.*)) {
            std.debug.print("docs/api lists {s}, which the compiler doesn't have\n", .{name.*});
            wrong += 1;
        }
    }
    // Nothing of what is listed is missing. A container under a longer name has its members under
    // the shorter one.
    var all = real.names.keyIterator();
    while (all.next()) |name| {
        const parent = name.*[0..std.mem.findScalarLast(u8, name.*, '.').?];
        const walked = for (roots_names) |root| {
            if (std.mem.eql(u8, parent, root)) break true;
        } else canonical(files, parent);
        if (walked and !listed.contains(name.*)) {
            std.debug.print("docs/api has no {s}\n", .{name.*});
            wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    try testing.expect(entries > 200 and examples > 30);
}

const roots_names = blk: {
    var names: [roots.len][]const u8 = undefined;
    for (roots, &names) |root, *name| name.* = root[0];
    break :blk names;
};

/// Whether `name` is an entry's own name, and so has its members listed under it.
fn canonical(all: [files.len][]const u8, name: []const u8) bool {
    var buf: [256]u8 = undefined;
    const start = std.mem.print(&buf, "\n{{\"name\":\"{s}\",", .{name}) catch return false;
    for (all) |bytes| if (std.mem.find(u8, bytes, start) != null) return true;
    return false;
}
