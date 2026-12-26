//! ZON from a file that anybody may have written.
//!
//! `std.zon` calls itself for everything that lies inside of something else, without a limit: a small file of open
//! brackets uses up the stack and ends the program, at every start again. So text from a file goes through `readable`
//! first.

const std = @import("std");

/// More than any file of choices has inside of each other. The parser needs about a hundred thousand to fall.
pub const most_deep = 64;

/// Whether `text` holds only what ZON is made of, where it may stand, and nothing too deep: then `std.zon.parse` and `std.zig.Ast` may
/// have it. They still find every other mistake in it.
///
///     if (!zui.os.zon.readable(source)) return error.Bad;
pub fn readable(text: [:0]const u8) bool {
    var tokens: std.zig.Tokenizer = .init(text);
    var deep: usize = 0;
    var last: std.zig.Token.Tag = .comma;
    while (true) {
        const tag = tokens.next().tag;
        switch (tag) {
            .eof => return true,
            .l_brace => {
                deep += 1;
                if (deep > most_deep) return false;
            },
            .r_brace => deep -|= 1,
            // They begin a value. After one they are code, and the parser puts each such piece inside of the next.
            .minus, .period => switch (last) {
                .comma, .equal, .l_brace => {},
                else => return false,
            },
            .comma, .equal, .identifier, .string_literal, .multiline_string_literal_line, .char_literal, .number_literal => {},
            // A mistake, or code: that can lie inside of itself in many other ways.
            else => return false,
        }
        last = tag;
    }
}

const t = std.testing;

test "what ZON is made of is let through" {
    for ([_][:0]const u8{
        "",
        ".{}",
        \\.{ // a word
        \\    .mode = .dark, .size = -12.5e3, .names = .{ "a{{{{", "ü", 'x' }, .@"my name" = null,
        \\    .text =
        \\    \\two { lines
        \\    \\here
        \\    , .on = true, .far = -inf,
        \\}
        ,
        // The parser says what is wrong with these.
        ".{ .a = ",
        "}}}}",
    }) |text| try t.expect(readable(text));
    const deep = try times(".{", most_deep);
    defer t.allocator.free(deep);
    try t.expect(readable(deep));
}

fn times(piece: []const u8, n: usize) ![:0]const u8 {
    const text = try t.allocator.allocSentinel(u8, piece.len * n, 0);
    for (0..n) |i| @memcpy(text[i * piece.len ..][0..piece.len], piece);
    return text;
}

test "what would use up the stack isn't, however it is made" {
    const one_more = try times(".{", most_deep + 1);
    defer t.allocator.free(one_more);
    try t.expect(!readable(one_more));
    for ([_][]const u8{ ".{", ".{.a=", "{", "(", "[", "-", "- ", "!", "~", "&", "?", "*", "try ", "if(a)", "a(", "[_]", "for(a)|b|", "while(a)", "fn(", "switch(a){a=>", "comptime ", "//\n-", "a orelse ", "a and ", "a - -", "a-", "1 - ", ".a", "." }) |piece| {
        const text = try times(piece, 100_000);
        defer t.allocator.free(text);
        try t.expect(!readable(text));
    }
}

test "what is only long reaches the parser, and it survives that" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ ".a=", ".{},", ".a,", "-1,", "a", "a ", "1 ", "\"x\"", ",", "}", "\\\\x\n", "= " }) |piece| {
        const text = try times(piece, 100_000);
        defer t.allocator.free(text);
        try t.expect(readable(text));
        const ast = try std.zig.Ast.parse(arena.allocator(), text, .{ .mode = .zon });
        _ = try std.zig.ZonGen.generate(arena.allocator(), ast, .{});
    }
}

test "whatever it lets through, the parser survives" {
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    const pieces = [_][]const u8{ ".{", "}", ".a", "=", ",", "-", "1", "\"x\"", "'c'", "a", ".", "{", "\n\\\\x\n", " ", "//\n" };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (0..2000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 120)) |_| try text.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
        const source = try a.dupeSentinel(u8, text.items, 0);
        if (!readable(source)) continue;
        const ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
        _ = try std.zig.ZonGen.generate(a, ast, .{});
    }
}
