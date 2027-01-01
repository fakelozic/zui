//! doccheck: fails when a public name has no `///` doc comment or a file has no `//!` header.
//!
//! `zig build doccheck` runs it on `src/`. Usage: `doccheck <folder-or-file>...`; it prints one
//! line per problem (`path:line:column: ...`) and exits with 1 if there were any.
//!
//! What counts as public: a `pub` declaration at a file's top level, a `pub` declaration inside
//! a public container (`pub const X = struct { pub fn f ... }`), and any `pub` declaration inside
//! a public function's body (the members of a type it returns, like `Queue(T)`). A `pub` member
//! of a private container is not checked: nothing outside the file can reach it. Fields and
//! tests need no doc comment. The syntax tree comes from `std.zig.Ast`, so comments and strings
//! can't fool it.

const std = @import("std");
const Ast = std.zig.Ast;

/// One missing comment.
pub const Problem = struct {
    /// What is missing.
    kind: enum { file_comment, doc_comment, parse_error },
    /// 1-based line.
    line: usize,
    /// 1-based column.
    column: usize,
    /// The declaration's name (empty for a file comment or a parse error). Points into the source.
    name: []const u8,

    /// `line:column: words`, without the path.
    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}: ", .{ p.line, p.column });
        switch (p.kind) {
            .file_comment => try w.writeAll("the file has no //! comment at the top"),
            .doc_comment => try w.print("pub declaration '{s}' has no /// doc comment", .{p.name}),
            .parse_error => try w.writeAll("the file doesn't parse"),
        }
    }
};

/// Checks one file's source. Problems are appended in source order.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8, problems: *std.ArrayList(Problem)) error{OutOfMemory}!void {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        return problems.append(gpa, .{ .kind = .parse_error, .line = loc.line + 1, .column = loc.column + 1, .name = "" });
    }
    if (tree.tokens.len == 0 or tree.tokenTag(0) != .container_doc_comment) {
        try problems.append(gpa, .{ .kind = .file_comment, .line = 1, .column = 1, .name = "" });
    }
    var c: Checker = .{ .gpa = gpa, .tree = &tree, .problems = problems };
    try c.members(tree.rootDecls());
}

const Checker = struct {
    gpa: std.mem.Allocator,
    tree: *const Ast,
    problems: *std.ArrayList(Problem),

    fn members(c: *Checker, list: []const Ast.Node.Index) error{OutOfMemory}!void {
        for (list) |node| try c.member(node);
    }

    fn member(c: *Checker, node: Ast.Node.Index) error{OutOfMemory}!void {
        const tree = c.tree;
        if (tree.fullVarDecl(node)) |v| {
            const visib = v.visib_token orelse return;
            try c.needDoc(visib, tree.tokenSlice(v.ast.mut_token + 1));
            const init = v.ast.init_node.unwrap() orelse return;
            var buf: [2]Ast.Node.Index = undefined;
            if (tree.fullContainerDecl(&buf, init)) |inner| try c.members(inner.ast.members);
            return;
        }
        var buf: [1]Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buf, node)) |f| {
            const visib = f.visib_token orelse return;
            try c.needDoc(visib, if (f.name_token) |t| tree.tokenSlice(t) else "fn");
            if (tree.nodeTag(node) == .fn_decl) {
                // A public function's body: the members of a type it builds and returns.
                const body = tree.nodeData(node).node_and_node[1];
                var t = tree.firstToken(body);
                const last = tree.lastToken(body);
                while (t <= last) : (t += 1) {
                    if (tree.tokenTag(t) == .keyword_pub) try c.needDoc(t, nameAfter(tree, t));
                }
            }
        }
    }

    /// A `pub` at `visib` must have a doc comment right before it.
    fn needDoc(c: *Checker, visib: Ast.TokenIndex, name: []const u8) error{OutOfMemory}!void {
        if (visib > 0 and c.tree.tokenTag(visib - 1) == .doc_comment) return;
        const loc = c.tree.tokenLocation(0, visib);
        try c.problems.append(c.gpa, .{ .kind = .doc_comment, .line = loc.line + 1, .column = loc.column + 1, .name = name });
    }
};

/// The first identifier after `pub` (`pub inline fn name`, `pub threadlocal var name`).
fn nameAfter(tree: *const Ast, pub_token: Ast.TokenIndex) []const u8 {
    var t = pub_token + 1;
    while (t < tree.tokens.len and t < pub_token + 6) : (t += 1) {
        if (tree.tokenTag(t) == .identifier) return tree.tokenSlice(t);
    }
    return "?";
}

/// Whether a walk should skip this path (build output, caches, the checker's own fixtures).
fn skipped(path: []const u8) bool {
    var parts = std.mem.splitAny(u8, path, "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".zig-cache") or std.mem.eql(u8, part, "zig-out")) return true;
    }
    return false;
}

/// Checks the folders and files named on the command line.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stderr(), io, &out_buf);
    const w = &out.interface;
    if (args.len < 2) {
        try w.writeAll("usage: doccheck <folder-or-file>...\n");
        try w.flush();
        std.process.exit(2);
    }

    var files: std.ArrayList([]const u8) = .empty;
    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    for (args[1..]) |arg| {
        var dir = cwd.openDir(io, arg, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try files.append(arena, arg);
                continue;
            },
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig") or skipped(entry.path)) continue;
            try files.append(arena, try std.Io.Dir.path.join(arena, &.{ arg, entry.path }));
        }
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(gpa);
    var total: usize = 0;
    for (files.items) |path| {
        const source = try cwd.readFileAllocOptions(io, path, gpa, .limited(16 << 20), .of(u8), 0);
        defer gpa.free(source);
        problems.clearRetainingCapacity();
        try check(gpa, source, &problems);
        for (problems.items) |p| try w.print("{s}:{f}\n", .{ path, p });
        total += problems.items.len;
    }
    if (total > 0) {
        try w.print("doccheck: {d} problem(s) in {d} file(s) checked\n", .{ total, files.items.len });
        try w.flush();
        std.process.exit(1);
    }
    try w.flush();
}

fn expectProblems(source: [:0]const u8, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(gpa);
    try check(gpa, source, &problems);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    for (problems.items) |p| try got.print(gpa, "{f}\n", .{p});
    for (expected) |e| try want.print(gpa, "{s}\n", .{e});
    try std.testing.expectEqualStrings(want.items, got.items);
}

test "a documented file passes" {
    try expectProblems(
        \\//! A file.
        \\
        \\/// A constant.
        \\pub const a = 1;
        \\/// A function.
        \\pub inline fn f() void {}
        \\/// A thread's own.
        \\pub threadlocal var t: u8 = 0;
        \\const private = 2;
        \\fn helper() void {}
        \\test "tests need no comment" {}
    , &.{});
}

test "a missing file comment and missing doc comments are reported with their places" {
    try expectProblems(
        \\// An ordinary comment is not a file comment.
        \\pub const a = 1;
        \\// Nor is it a doc comment.
        \\pub fn f() void {}
        \\/// Documented.
        \\pub var v: u8 = 0;
    , &.{
        "1:1: the file has no //! comment at the top",
        "2:1: pub declaration 'a' has no /// doc comment",
        "4:1: pub declaration 'f' has no /// doc comment",
    });
}

test "members of public containers count, members of private ones don't" {
    try expectProblems(
        \\//! Containers.
        \\/// Public.
        \\pub const S = struct {
        \\    field: u8,
        \\    pub fn undocumented() void {}
        \\    /// Documented.
        \\    pub const Inner = union(enum) {
        \\        a,
        \\        pub fn deep() void {}
        \\    };
        \\};
        \\const Private = struct {
        \\    pub fn reachableFromNowhere() void {}
        \\};
    , &.{
        "5:5: pub declaration 'undocumented' has no /// doc comment",
        "9:9: pub declaration 'deep' has no /// doc comment",
    });
}

test "the members of a type a public function returns count" {
    try expectProblems(
        \\//! Generics.
        \\/// A queue.
        \\pub fn Queue(comptime T: type) type {
        \\    return struct {
        \\        items: []T,
        \\        /// Documented.
        \\        pub fn push() void {}
        \\        pub fn pop() void {}
        \\    };
        \\}
    , &.{"8:9: pub declaration 'pop' has no /// doc comment"});
}

test "comments and strings that look like code don't count, and a broken file says so" {
    try expectProblems(
        \\//! Strings.
        \\/// Text.
        \\pub const text = "pub fn fake() void {}";
        \\// pub fn commented() void {}
    , &.{});
    try expectProblems("//! Broken.\npub const = ;\n", &.{"2:11: the file doesn't parse"});
    try expectProblems("", &.{"1:1: the file has no //! comment at the top"});
}

test "build output is skipped" {
    try std.testing.expect(skipped("a/.zig-cache/b.zig"));
    try std.testing.expect(skipped("zig-out/x.zig"));
    try std.testing.expect(!skipped("src/os/sys.zig"));
}
