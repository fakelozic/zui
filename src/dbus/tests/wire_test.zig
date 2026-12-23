//! Tests of the wire format: lull's own (moved with the code), then round-trips of every type
//! in both byte orders, alignment and padding, the spec's limits, and a fuzz test of the decoder.

const std = @import("std");
const os = @import("os");
const wire = @import("../wire.zig");
const testing = std.testing;
const Writer = wire.Writer;
const Reader = wire.Reader;

// ---- lull's tests ----

test "a call round-trips, with its header fields" {
    var buf: [512]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 7, .{ .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "RequestName", .destination = "org.freedesktop.DBus", .signature = "su" });
    w.string("org.mpris.MediaPlayer2.lull");
    w.uint32(4);
    wire.finish(&w);
    try testing.expect(!w.overflow);
    try testing.expectEqual(w.len, try wire.messageLength(buf[0..16]));
    const m = try wire.parse(buf[0..w.len]);
    try testing.expectEqual(wire.Kind.call, m.kind);
    try testing.expectEqual(@as(u32, 7), m.serial);
    try testing.expectEqualStrings("RequestName", m.member);
    try testing.expectEqualStrings("su", m.signature);
    try testing.expectEqualStrings("org.freedesktop.DBus", m.destination);
    try testing.expect(m.wantsReply());
    try testing.expect(m.is("org.freedesktop.DBus", "RequestName"));
    var r = m.body();
    try testing.expectEqualStrings("org.mpris.MediaPlayer2.lull", try r.string());
    try testing.expectEqual(@as(u32, 4), try r.uint32());
}

test "nested values are skipped by their signature" {
    var buf: [256]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const a = w.beginArray(8);
    w.entry("mpris:length", "x", @as(i64, 5));
    w.entry("xesam:artist", "as", &[_][]const u8{"with thunder"});
    w.endArray(a);
    w.int32(42);
    var r: Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip("a{sv}");
    try testing.expectEqual(@as(i32, 42), try r.int32());
    try testing.expectEqual(@as(usize, 5), wire.singleLength("a{sv}i"));
    try testing.expectEqual(@as(usize, 0), wire.singleLength("a{sv"));
}

test "a wide struct's signature is measured once, not for each element of an array" {
    // Sixty structs side by side in one.
    const pairs: [60][4]u8 = @splat("(yy)".*);
    const sig = "a((y)" ++ std.mem.asBytes(&pairs) ++ ")";
    const gpa = testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"8", 1 << 20);
    defer gpa.free(buf);
    var w: Writer = .{ .buf = buf };
    const a = w.beginArray(8);
    for (0..1000) |_| {
        w.beginStruct();
        w.beginStruct();
        w.byte(1);
        for (0..60) |_| {
            w.beginStruct();
            w.byte(1);
            w.byte(2);
        }
    }
    w.endArray(a);
    w.int32(42);
    try testing.expect(!w.overflow);
    var r: Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip(sig);
    try testing.expectEqual(@as(i32, 42), try r.int32());
}

test "malformed messages are refused" {
    var buf: [64]u8 = @splat(0);
    buf[0] = 'B';
    try testing.expectError(error.BadMessage, wire.parse(&buf));
    var r: Reader = .{ .data = &[_]u8{ 0xff, 0xff, 0xff, 0x0f }, .pos = 0 };
    try testing.expectError(error.BadMessage, r.string());
}

test "empty structs are refused, so an array of them can't spin forever" {
    try testing.expectEqual(@as(usize, 0), wire.singleLength("()"));
    try testing.expectEqual(@as(usize, 0), wire.singleLength("a()"));
    try testing.expectEqual(@as(usize, 0), wire.singleLength("a{}"));
    try testing.expectEqual(@as(usize, 0), wire.singleLength("a{s}"));
    try testing.expectEqual(@as(usize, 0), wire.singleLength("a{sss}"));
    try testing.expectEqual(@as(usize, 5), wire.singleLength("a{sv}"));
    // The attack: a variant claiming "a()" with 8 bytes of array. It must fail, not loop.
    var buf: [64]u8 align(8) = @splat(0);
    buf[0] = 3;
    @memcpy(buf[1..5], "a()\x00");
    std.mem.writeInt(u32, buf[8..12], 8, .little);
    var r: Reader = .{ .data = &buf, .pos = 0 };
    try testing.expectError(error.BadMessage, r.skip("v"));
}

test "a big-endian call is read like any other (built by hand)" {
    // Header: 'B', call, no flags, version 1, body 4 bytes, serial 7, fields: path "/" (code 1),
    // member "Ping" (code 3), signature "u" (code 8). Body: u32 9, big-endian.
    var buf: [128]u8 align(8) = @splat(0);
    var at: usize = 16;
    const put = struct {
        fn field(b: []u8, pos: *usize, code: u8, sig: u8, text: []const u8) void {
            pos.* = std.mem.alignForward(usize, pos.*, 8);
            b[pos.*] = code;
            b[pos.* + 1] = 1;
            b[pos.* + 2] = sig;
            b[pos.* + 3] = 0;
            pos.* += 4;
            if (sig == 'g') {
                b[pos.*] = @intCast(text.len);
                pos.* += 1;
            } else {
                std.mem.writeInt(u32, b[pos.*..][0..4], @intCast(text.len), .big);
                pos.* += 4;
            }
            @memcpy(b[pos.*..][0..text.len], text);
            pos.* += text.len + 1;
        }
    };
    put.field(&buf, &at, 1, 'o', "/");
    put.field(&buf, &at, 3, 's', "Ping");
    put.field(&buf, &at, 8, 'g', "u");
    const fields_len = at - 16;
    at = std.mem.alignForward(usize, at, 8);
    std.mem.writeInt(u32, buf[at..][0..4], 9, .big);
    const total = at + 4;
    @memcpy(buf[0..4], &[_]u8{ 'B', 1, 0, 1 });
    std.mem.writeInt(u32, buf[4..8], 4, .big);
    std.mem.writeInt(u32, buf[8..12], 7, .big);
    std.mem.writeInt(u32, buf[12..16], @intCast(fields_len), .big);
    const m = try wire.parse(buf[0..total]);
    try testing.expectEqual(@as(u32, 7), m.serial);
    try testing.expectEqualStrings("Ping", m.member);
    try testing.expectEqual(std.lang.Endian.big, m.order);
    var r = m.body();
    try testing.expectEqual(@as(u32, 9), try r.uint32());
}

test "a header field of a broken type is refused, not walked" {
    // lull's fuzzer found it: header field 9 typed "(" or "()" reached skip unchecked and underflowed.
    for ([_][]const u8{ "(", "()", "a", "{s}", "(y", "aa" }) |bad| {
        var buf: [64]u8 align(8) = @splat(0);
        @memcpy(buf[0..4], &[_]u8{ 'l', 1, 0, 1 });
        buf[8] = 1; // serial 1
        // Header fields: one, code 9, then the type, padded to 8 with zeros.
        buf[16] = 9;
        buf[17] = @intCast(bad.len);
        @memcpy(buf[18..][0..bad.len], bad);
        const fields_len: u32 = 8;
        std.mem.writeInt(u32, buf[12..16], fields_len, .little);
        try testing.expectError(error.BadMessage, wire.parse(buf[0..try wire.messageLength(buf[0..16])]));
        var r: Reader = .{ .data = &buf, .pos = 24 };
        try testing.expectError(error.BadMessage, r.skip(bad));
    }
}

test "dict entries only inside arrays, keyed by a basic type" {
    try testing.expect(wire.wellFormed("a{sv}", false));
    try testing.expect(wire.wellFormed("a{oa{sv}}", false));
    try testing.expect(!wire.wellFormed("{sv}", false));
    try testing.expect(!wire.wellFormed("({sv})", false));
    try testing.expect(!wire.wellFormed("a{vs}", false));
    try testing.expect(!wire.wellFormed("a{(i)s}", false));
    try testing.expect(!wire.wellFormed("a{a{ss}s}", false));
}

test "a body that doesn't match its signature is refused whole" {
    var buf: [256]u8 align(8) = undefined;
    // An array claiming more than the body holds.
    var w: Writer = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "ai" });
    w.uint32(400);
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    // Bytes left over after the last value.
    w = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "u" });
    w.uint32(7);
    w.uint32(8);
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    // And a good one still passes.
    w = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "ua{sv}" });
    w.uint32(7);
    const a = w.beginArray(8);
    w.entry("k", "u", @as(u32, 1));
    w.endArray(a);
    wire.finish(&w);
    _ = try wire.parse(buf[0..w.len]);
}

// ---- every type, both byte orders ----

const orders = [_]std.lang.Endian{ .little, .big };

/// A message with one value of each basic type, then containers of them, read back.
fn everyTypeRoundTrip(order: std.lang.Endian) !void {
    const sig = "ybnqiuxtdsogv" ++ "ai" ++ "as" ++ "a{sv}" ++ "(yx)" ++ "a(ia{sv}av)" ++ "ay";
    var buf: [2048]u8 align(8) = undefined;
    var w: Writer = .{ .buf = &buf, .order = order };
    wire.begin(&w, .signal, 0, 0xdeadbeef, .{ .path = "/a/b_c/D9", .interface = "org.example.I", .member = "Everything", .sender = ":1.5", .destination = ":1.6", .signature = sig });
    w.byte(0xfe);
    w.boolean(true);
    w.int16(-12345);
    w.uint16(54321);
    w.int32(std.math.minInt(i32));
    w.uint32(std.math.maxInt(u32));
    w.int64(std.math.minInt(i64));
    w.uint64(std.math.maxInt(u64));
    w.double(-1.5e300);
    w.string("héllo, wörld");
    w.path("/org/example");
    w.signature("a{sv}");
    w.variant("(si)");
    w.beginStruct();
    w.string("inside");
    w.int32(-7);
    w.value("ai", &[_]i32{ 1, -2, 3 });
    w.value("as", &[_][]const u8{ "one", "", "three" });
    const dict = w.beginArray(8);
    w.entry("b", "b", false);
    w.entry("t", "t", @as(u64, 1 << 40));
    w.entry("ao", "ao", &[_][]const u8{ "/", "/x" });
    w.endArray(dict);
    w.beginStruct();
    w.byte(9);
    w.int64(-9);
    // a(ia{sv}av): one dbusmenu-like layout node with one child, the shape trays send.
    const nodes = w.beginArray(8);
    w.beginStruct();
    w.int32(0);
    const props = w.beginArray(8);
    w.entry("label", "s", "Quit");
    w.endArray(props);
    const children = w.beginArray(1);
    w.variant("(ia{sv}av)");
    w.beginStruct();
    w.int32(4);
    const no_props = w.beginArray(8);
    w.endArray(no_props);
    const no_children = w.beginArray(1);
    w.endArray(no_children);
    w.endArray(children);
    w.endArray(nodes);
    const bytes = w.beginArray(1);
    w.raw(&.{ 0, 1, 2, 255 });
    w.endArray(bytes);
    wire.finish(&w);
    try testing.expect(!w.overflow);

    const m = try wire.parse(buf[0..w.len]);
    try testing.expectEqual(order, m.order);
    try testing.expectEqual(wire.Kind.signal, m.kind);
    try testing.expectEqual(@as(u32, 0xdeadbeef), m.serial);
    try testing.expectEqualStrings("/a/b_c/D9", m.path);
    try testing.expectEqualStrings(":1.5", m.sender);
    try testing.expectEqualStrings(":1.6", m.destination);
    try testing.expectEqualStrings(sig, m.signature);
    try testing.expect(!m.wantsReply());
    var r = m.body();
    try testing.expectEqual(@as(u8, 0xfe), try r.byte());
    try testing.expectEqual(true, try r.boolean());
    try testing.expectEqual(@as(i16, -12345), try r.int16());
    try testing.expectEqual(@as(u16, 54321), try r.uint16());
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), try r.int32());
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), try r.uint32());
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try r.int64());
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try r.uint64());
    try testing.expectEqual(@as(f64, -1.5e300), try r.double());
    try testing.expectEqualStrings("héllo, wörld", try r.string());
    try testing.expectEqualStrings("/org/example", try r.objectPath());
    try testing.expectEqualStrings("a{sv}", try r.signatureValue());
    try testing.expectEqualStrings("(si)", try r.variant());
    try r.alignTo(8);
    try testing.expectEqualStrings("inside", try r.string());
    try testing.expectEqual(@as(i32, -7), try r.int32());
    var end = try r.arrayEnd(4);
    var ints: [3]i32 = undefined;
    var n: usize = 0;
    while (r.pos < end) : (n += 1) ints[n] = try r.int32();
    try testing.expectEqualSlices(i32, &.{ 1, -2, 3 }, ints[0..n]);
    end = try r.arrayEnd(4);
    try testing.expectEqualStrings("one", try r.string());
    try testing.expectEqualStrings("", try r.string());
    try testing.expectEqualStrings("three", try r.string());
    try testing.expectEqual(end, r.pos);
    end = try r.arrayEnd(8);
    try r.alignTo(8);
    try testing.expectEqualStrings("b", try r.string());
    try testing.expectEqualStrings("b", try r.variant());
    try testing.expectEqual(false, try r.boolean());
    try r.alignTo(8);
    try testing.expectEqualStrings("t", try r.string());
    try testing.expectEqualStrings("t", try r.variant());
    try testing.expectEqual(@as(u64, 1 << 40), try r.uint64());
    try r.alignTo(8);
    try testing.expectEqualStrings("ao", try r.string());
    try testing.expectEqualStrings("ao", try r.variant());
    try r.skip("ao");
    try testing.expectEqual(end, r.pos);
    try r.alignTo(8);
    try testing.expectEqual(@as(u8, 9), try r.byte());
    try testing.expectEqual(@as(i64, -9), try r.int64());
    try r.skip("a(ia{sv}av)");
    end = try r.arrayEnd(1);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, r.data[r.pos..end]);
    r.pos = end;
    try testing.expectEqual(m.data.len, r.pos);
}

test "every type round-trips, in both byte orders" {
    for (orders) |order| try everyTypeRoundTrip(order);
}

test "each kind of message round-trips with the header fields it must have" {
    for (orders) |order| {
        var buf: [256]u8 align(8) = undefined;
        var w: Writer = .{ .buf = &buf, .order = order };
        wire.begin(&w, .reply, wire.no_reply, 2, .{ .reply_serial = 1, .signature = "s" });
        w.string("answer");
        wire.finish(&w);
        var m = try wire.parse(buf[0..w.len]);
        try testing.expectEqual(wire.Kind.reply, m.kind);
        try testing.expectEqual(@as(u32, 1), m.reply_serial);
        try testing.expectEqual(wire.no_reply, m.flags);

        w = .{ .buf = &buf, .order = order };
        wire.begin(&w, .failure, wire.no_reply, 3, .{ .reply_serial = 1, .error_name = "org.example.Error.Nope", .signature = "s" });
        w.string("no");
        wire.finish(&w);
        m = try wire.parse(buf[0..w.len]);
        try testing.expectEqual(wire.Kind.failure, m.kind);
        try testing.expectEqualStrings("org.example.Error.Nope", m.error_name);

        // A message of a kind the spec doesn't know is read, for the caller to ignore.
        w = .{ .buf = &buf, .order = order };
        wire.begin(&w, @fromBackingInt(9), 0, 4, .{});
        wire.finish(&w);
        m = try wire.parse(buf[0..w.len]);
        try testing.expectEqual(@as(u8, 9), @backingInt(m.kind));
    }
}

test "messages missing a field their kind needs, or with serial 0, are refused" {
    const cases = [_]struct { kind: wire.Kind, serial: u32, fields: wire.Fields }{
        .{ .kind = .call, .serial = 1, .fields = .{ .path = "/" } }, // no member
        .{ .kind = .call, .serial = 1, .fields = .{ .member = "M" } }, // no path
        .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/", .member = "M" } }, // no interface
        .{ .kind = .reply, .serial = 1, .fields = .{} }, // no reply serial
        .{ .kind = .failure, .serial = 1, .fields = .{ .reply_serial = 1 } }, // no error name
        .{ .kind = .call, .serial = 0, .fields = .{ .path = "/", .member = "M" } },
    };
    for (cases) |case| {
        var buf: [256]u8 align(8) = undefined;
        var w: Writer = .{ .buf = &buf };
        wire.begin(&w, case.kind, 0, case.serial, case.fields);
        wire.finish(&w);
        try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    }
}

test "object paths and signatures inside messages are checked" {
    for ([_][]const u8{ "/", "/a", "/a/b", "/A_9/x" }) |good| try testing.expect(wire.validPath(good));
    for ([_][]const u8{ "", "a", "//", "/a/", "/a//b", "/a-b", "/a.b", "/é" }) |bad| try testing.expect(!wire.validPath(bad));
    for ([_][]const u8{ "", "s", "a{sv}as", "(i(ii))v" }) |good| try testing.expect(wire.validSignature(good));
    for ([_][]const u8{ "a", "z", "(", "a{sv", "{sv}", "()" }) |bad| try testing.expect(!wire.validSignature(bad));

    var buf: [128]u8 align(8) = undefined;
    // A body value of type `o` that isn't a path.
    var w: Writer = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "o" });
    w.path("not/a/path");
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    // A body value of type `g` that isn't a signature.
    w = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "g" });
    w.signature("a{");
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    // A header path that isn't one.
    w = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "x", .member = "M" });
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    // Strings must be UTF-8 without NULs.
    for ([_][]const u8{ "a\x00b", "\xff" }) |bad| {
        w = .{ .buf = &buf };
        wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "s" });
        w.string(bad);
        wire.finish(&w);
        try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
    }
    // A boolean that is neither 0 nor 1.
    w = .{ .buf = &buf };
    wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "b" });
    w.uint32(2);
    wire.finish(&w);
    try testing.expectError(error.BadMessage, wire.parse(buf[0..w.len]));
}

// ---- alignment and padding ----

test "values align to their size, padding is zeros, and arrays count from their first element" {
    var buf: [128]u8 = @splat(0xaa);
    var w: Writer = .{ .buf = &buf };
    w.byte(1); // 0
    w.uint32(2); // padded to 4
    try testing.expectEqual(@as(usize, 8), w.len);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 2, 0, 0, 0 }, buf[0..8]);
    w.byte(3); // 8
    w.int64(4); // padded to 16
    try testing.expectEqual(@as(usize, 24), w.len);
    try testing.expectEqualSlices(u8, &.{ 3, 0, 0, 0, 0, 0, 0, 0 }, buf[8..16]);
    w.byte(5); // 24
    w.uint16(6); // padded to 26
    try testing.expectEqual(@as(usize, 28), w.len);
    w.signature("i"); // no padding: 28..31
    try testing.expectEqual(@as(usize, 31), w.len);
    w.beginStruct(); // padded to 32
    try testing.expectEqual(@as(usize, 32), w.len);
    // An array of int64 after a byte: the length at 36, padding to 40, elements from 40. The
    // length counts only the elements, not the padding before the first.
    w.byte(7); // 32
    const a = w.beginArray(8);
    try testing.expectEqual(@as(usize, 36), a.length_at);
    try testing.expectEqual(@as(usize, 40), a.start);
    w.int64(-1);
    w.endArray(a);
    try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, buf[36..40], .little));
    // An empty array of structs still pads to its element's alignment.
    w.byte(8); // 48
    const empty = w.beginArray(8);
    w.endArray(empty);
    try testing.expectEqual(@as(usize, 56), w.len);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[52..56], .little));

    var r: Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try testing.expectEqual(@as(u8, 1), try r.byte());
    try testing.expectEqual(@as(u32, 2), try r.uint32());
    try testing.expectEqual(@as(u8, 3), try r.byte());
    try testing.expectEqual(@as(i64, 4), try r.int64());
    try testing.expectEqual(@as(u8, 5), try r.byte());
    try testing.expectEqual(@as(u16, 6), try r.uint16());
    try testing.expectEqualStrings("i", try r.signature());
    try r.alignTo(8);
    try testing.expectEqual(@as(u8, 7), try r.byte());
    try r.skip("ax");
    try testing.expectEqual(@as(u8, 8), try r.byte());
    try r.skip("a(i)");
    try testing.expectEqual(w.len, r.pos);
    try testing.expectEqual(@as(usize, 1), wire.alignOf("y"));
    try testing.expectEqual(@as(usize, 2), wire.alignOf("n"));
    try testing.expectEqual(@as(usize, 4), wire.alignOf("as"));
    try testing.expectEqual(@as(usize, 8), wire.alignOf("{sv}"));
    try testing.expectEqual(@as(usize, 1), wire.alignOf("v"));
}

test "the body starts on 8 whatever the header's length" {
    for (0..9) |n| {
        var name_buf: [16]u8 = @splat('M');
        var buf: [256]u8 align(8) = undefined;
        var w: Writer = .{ .buf = &buf };
        wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = name_buf[0 .. n + 1], .signature = "y" });
        try testing.expectEqual(@as(usize, 0), w.len % 8);
        w.byte(42);
        wire.finish(&w);
        const m = try wire.parse(buf[0..w.len]);
        try testing.expectEqual(@as(usize, 0), m.body_start % 8);
        var r = m.body();
        try testing.expectEqual(@as(u8, 42), try r.byte());
    }
}

// ---- limits ----

test "the spec's limits: message and array sizes, signature length, nesting" {
    // A header claiming a body over 128 MiB, or header fields over 64 MiB.
    var head: [16]u8 = .{ 'l', 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, head[4..8], wire.max_message + 1, .little);
    try testing.expectError(error.BadMessage, wire.messageLength(&head));
    std.mem.writeInt(u32, head[4..8], wire.max_message - 8, .little);
    std.mem.writeInt(u32, head[12..16], 64, .little);
    try testing.expectError(error.BadMessage, wire.messageLength(&head));
    std.mem.writeInt(u32, head[4..8], 0, .little);
    std.mem.writeInt(u32, head[12..16], wire.max_array + 1, .little);
    try testing.expectError(error.BadMessage, wire.messageLength(&head));
    std.mem.writeInt(u32, head[12..16], 3, .little);
    try testing.expectEqual(@as(usize, 24), try wire.messageLength(&head));
    head[3] = 2; // protocol version
    try testing.expectError(error.BadMessage, wire.messageLength(&head));
    head[3] = 1;
    head[0] = 'x';
    try testing.expectError(error.BadMessage, wire.messageLength(&head));

    // An array claiming over 64 MiB, even with that many bytes "there".
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], wire.max_array + 1, .little);
    var r: Reader = .{ .data = &bytes, .pos = 0 };
    try testing.expectError(error.BadMessage, r.arrayEnd(1));

    // Signatures: 255 bytes at most.
    var buf: [600]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const long: [256]u8 = @splat('y');
    w.signature(long[0..255]);
    try testing.expect(!w.overflow);
    w.signature(&long);
    try testing.expect(w.overflow);

    // Nesting: 32 arrays, or 32 structs, and no more.
    var sig: [80]u8 = undefined;
    @memset(sig[0..32], 'a');
    sig[32] = 'i';
    try testing.expect(wire.wellFormed(sig[0..33], false));
    @memset(sig[0..33], 'a');
    sig[33] = 'i';
    try testing.expect(!wire.wellFormed(sig[0..34], false));
    @memset(sig[0..32], '(');
    sig[32] = 'i';
    @memset(sig[33..65], ')');
    try testing.expect(wire.wellFormed(sig[0..65], false));
    @memset(sig[0..33], '(');
    sig[33] = 'i';
    @memset(sig[34..67], ')');
    try testing.expect(!wire.wellFormed(sig[0..67], false));
}

test "a writer that runs out of room says so and never writes past its buffer" {
    var buf: [20]u8 = @splat(0x55);
    var w: Writer = .{ .buf = buf[0..16] };
    w.string("0123456789"); // 4 + 10 + 1 = 15
    try testing.expect(!w.overflow);
    w.uint32(1); // would need 16..20
    try testing.expect(w.overflow);
    try testing.expectEqualSlices(u8, &.{ 0x55, 0x55, 0x55, 0x55 }, buf[16..20]);
    // A message whose writer overflowed is never finished into something sendable.
    var small: [24]u8 = undefined;
    var m: Writer = .{ .buf = &small };
    wire.begin(&m, .call, 0, 1, .{ .path = "/a/long/path/that/does/not/fit", .member = "M" });
    try testing.expect(m.overflow);
}

test "variants inside variants end, however deep they claim to go" {
    // 70 variants, each holding the next: deeper than the reader allows.
    var buf: [512]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    for (0..70) |_| w.variant("v");
    w.variant("y");
    w.byte(1);
    var r: Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try testing.expectError(error.BadMessage, r.skip("v"));
    // 10 deep is fine.
    w = .{ .buf = &buf };
    for (0..10) |_| w.variant("v");
    w.variant("y");
    w.byte(1);
    r = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip("v");
    try testing.expectEqual(w.len, r.pos);
}

// ---- fuzzing the decoder ----

const fuzz_signatures = [_][]const u8{
    "",            "y",             "b",   "n",    "q",             "i",       "u",            "x", "t", "d", "s", "o", "g", "v", "ai", "as", "a{sv}", "(ii)",
    "a(ia{sv}av)", "a{oa{sa{sv}}}", "aay", "(yv)", "susssasa{sv}i", "a(iiay)", "(sa(iiay)ss)", "h",
};

/// One complete type each: what a variant may hold.
const single_types = [_][]const u8{ "y", "b", "n", "q", "i", "u", "x", "t", "d", "s", "o", "g", "v", "ai", "as", "a{sv}", "(ii)", "a(ia{sv}av)", "aay", "(yv)", "a(iiay)", "(sa(iiay)ss)" };

/// Writes a random value of the complete type at the start of `sig`; returns its length.
fn randomValue(w: *Writer, sig: []const u8, rng: *os.fuzz.Rng, depth: usize) usize {
    if (sig.len == 0) return 0;
    switch (sig[0]) {
        'y' => w.byte(rng.random().int(u8)),
        'b' => w.boolean(rng.boolean()),
        'n' => w.int16(rng.edgy(i16)),
        'q' => w.uint16(rng.edgy(u16)),
        'i' => w.int32(rng.edgy(i32)),
        'u', 'h' => w.uint32(rng.edgy(u32)),
        'x' => w.int64(rng.edgy(i64)),
        't' => w.uint64(rng.edgy(u64)),
        'd' => w.double(@bitCast(rng.random().int(u64))),
        's' => w.string(rng.pick([]const u8, &.{ "", "a", "héllo", "org.example.Name" })),
        'o' => w.path(rng.pick([]const u8, &.{ "/", "/a", "/org/example/Thing_1" })),
        'g' => w.signature(rng.pick([]const u8, &fuzz_signatures)),
        'v' => {
            const inner = if (depth > 4) "i" else rng.pick([]const u8, &single_types);
            w.variant(inner);
            _ = randomValue(w, inner, rng, depth + 1);
        },
        'a' => {
            const element = sig[1..][0..wire.singleLength(sig[1..])];
            const a = w.beginArray(wire.alignOf(element));
            const count = if (depth > 4) 0 else rng.below(4);
            for (0..count) |_| _ = randomValue(w, element, rng, depth + 1);
            w.endArray(a);
            return 1 + element.len;
        },
        '(', '{' => {
            w.beginStruct();
            const len = wire.singleLength(sig);
            var rest = sig[1 .. len - 1];
            while (rest.len > 0) {
                const used = randomValue(w, rest, rng, depth + 1);
                rest = rest[used..];
            }
            return len;
        },
        else => unreachable,
    }
    return 1;
}

test "fuzz: the decoder never crashes, reads out of bounds or loops on any bytes" {
    var rng = os.fuzz.Rng.init(0x64627573);
    var buf: [8192]u8 align(8) = undefined;
    var good: usize = 0;
    for (0..os.fuzz.rounds * 30) |_| {
        // A well-formed message of random values in either order, then damaged or not.
        var w: Writer = .{ .buf = &buf, .order = rng.pick(std.lang.Endian, &orders) };
        const kind = rng.pick(wire.Kind, &.{ .call, .reply, .failure, .signal });
        const sig = rng.pick([]const u8, &fuzz_signatures);
        wire.begin(&w, kind, 0, 1 + @as(u32, @intCast(rng.below(1000))), .{
            .path = "/p",
            .interface = "org.example.I",
            .member = "M",
            .reply_serial = 1,
            .error_name = "org.example.Error",
            .sender = ":1.1",
            .signature = sig,
        });
        var rest = sig;
        while (rest.len > 0) rest = rest[randomValue(&w, rest, &rng, 0)..];
        if (w.overflow) continue;
        wire.finish(&w);
        var original: [8192]u8 = undefined;
        @memcpy(original[0..w.len], buf[0..w.len]);
        const bytes = rng.damage(&buf, w.len);
        if (std.mem.eql(u8, bytes, original[0..w.len])) {
            // Not damaged: it must parse, and skipping the body must land on the end.
            const m = try wire.parse(bytes);
            var r = m.body();
            var each = m.signature;
            while (each.len > 0) {
                const one = wire.singleLength(each);
                try r.skip(each[0..one]);
                each = each[one..];
            }
            try testing.expectEqual(bytes.len, r.pos);
            good += 1;
        } else if (wire.parse(bytes)) |m| {
            // A damaged message that still parses is walked like a handler would.
            var r = m.body();
            _ = r.string() catch {};
            _ = r.variant() catch {};
            r = m.body();
            r.skip(if (m.signature.len > 0) m.signature[0..wire.singleLength(m.signature)] else "y") catch {};
        } else |_| {}
        // Raw noise and random signatures straight at the reader.
        var noise: [256]u8 = undefined;
        rng.random().bytes(&noise);
        var r: Reader = .{ .data = &noise, .pos = rng.below(noise.len), .order = rng.pick(std.lang.Endian, &orders) };
        var sig_buf: [32]u8 = undefined;
        const random_sig = rng.text(&sig_buf, &fuzz_signatures);
        r.skip(random_sig) catch {};
        try testing.expect(r.pos <= noise.len);
        _ = wire.validSignature(random_sig);
    }
    // Most rounds are left undamaged, so the good path really ran.
    try testing.expect(good > os.fuzz.rounds);
}
