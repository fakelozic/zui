//! Offscreen card path. The end of submission and completion of the fence are separate.
const std = @import("std");
const z = @import("zui");
const gpu = z.gpu;
const m = @import("meter.zig");
const now = m.now;
const sys = z.os.sys;
const Storage = struct {
    shapes: [gpu.Limits.shapes]gpu.Shape,
    checked: [gpu.Limits.shapes]gpu.Shape,
    marks: [gpu.Limits.marks]gpu.Mark,
    bytes: [gpu.Limits.bytes]u8,
};
pub fn run(gpa: std.mem.Allocator, rows: []m.Sample, origin: u64) !void {
    const t = now();
    rows[0].activate(origin);
    var why: []const u8 = "";
    var card = gpu.Card.open(null, &why) catch |err| {
        std.debug.print("Card unavailable {s}\n", .{why});
        return err;
    };
    defer card.close();
    m.finish(.gpu_open, t);
    var sheet = try card.makeSheet(480, 460, std.math.maxInt(u64));
    defer card.dropSheet(&sheet);
    var guest = try card.makeGuest();
    defer card.dropGuest(&guest);
    var maker = gpu.Maker.init(gpa);
    defer maker.deinit();
    var gate: gpu.Gate = .{};
    const store = try gpa.create(Storage);
    defer gpa.destroy(store);
    const fonts = z.ui.fonts.inter();
    var cache = try z.text.GlyphCache.init(gpa, .{});
    defer cache.deinit();
    var words: z.text.Renderer = .{ .fonts = &fonts, .cache = &cache };
    var list = z.draw.List.init(gpa);
    defer list.deinit();
    for (0..120) |j| {
        try list.box(.{ .x = 8 + @as(f32, @floatFromInt(j % 12)) * 39, .y = 10 + @as(f32, @floatFromInt(j / 12)) * 44, .w = 32, .h = 32 }, .{ .fill = .hex(0x359dee), .radius = 8 }, null);
    }
    _ = try z.text.addText(&list, &fonts, .{ .face = 0, .size = 13 }, 10, 440, .white, "ZUI 0123456789", 450);
    const area: z.draw.DeviceRect = .whole(480, 460);
    const bg: z.draw.Color = .hex(0x13161a);
    m.finish(.init, t);
    for (rows, 0..) |*row, i| {
        if (i != 0) row.* = .{};
        const before = now();
        row.activate(if (i == 0) origin else before);
        if (try maker.make(.{ .shapes = &store.shapes, .marks = &store.marks, .bytes = &store.bytes }, &list, &words, .{ .scale = .one, .size = .{ 480, 460 }, .area = area, .background = bg }) != .yes) return error.UnsupportedScene;
        m.finish(.gpu_encode, before);
        var at: usize = 0;
        const upload = now();
        if (maker.afresh) gate.forget();
        for (maker.marks.items) |mark| {
            const place = try gate.admit(mark);
            if (place.picture and guest.pages == 0) try card.grow(&guest, 1);
            try card.putMark(&guest, place, maker.bytes.items[at..][0..mark.size()]);
            at += mark.size();
        }
        m.finish(.gpu_upload, upload);
        const check = now();
        _ = try gate.pass(maker.shapes.items, &store.checked, 480, 460);
        m.finish(.gpu_gate, check);
        const submit = now();
        const fence = try card.paint(&sheet, &guest, store.checked[0..maker.shapes.items.len], area, maker.base);
        defer sys.close(fence);
        m.finish(.gpu_submit, submit);
        const wait = now();
        var fds = [_]sys.linux.pollfd{.{ .fd = fence, .events = sys.linux.POLL.IN, .revents = 0 }};
        try sys.poll(&fds, 5 * std.time.ns_per_s);
        if (fds[0].revents & sys.linux.POLL.IN == 0) return error.FenceIncomplete;
        m.finish(.gpu_wait, wait);
        row.stamp(.gpu_ready, now());
        m.finish(.work, before);
        m.count(.width_px, 480);
        m.count(.height_px, 460);
        m.count(.gpu_marks, maker.marks.items.len);
        m.count(.gpu_shapes, maker.shapes.items.len);
        m.count(.gpu_bytes, at);
    }
    const pixels = try gpa.alloc(u32, 480 * 460);
    defer gpa.free(pixels);
    const read = now();
    try card.read(&sheet, pixels);
    m.finish(.gpu_readback, read);
    if (pixels[0] == pixels[26 * 480 + 24]) return error.EmptyGpuFrame;
}
