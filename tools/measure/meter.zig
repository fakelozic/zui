//! Profile one UI thread. Samples are captured in memory and printed after the run.
const std = @import("std");
const z = @import("zui");
pub const enabled = @import("probe_options").detail;
pub const now = z.os.sys.monoNs;
const Phase = enum {
    init,
    input,
    begin,
    view,
    flex,
    text_measure,
    end,
    damage,
    replay,
    clear,
    box,
    gradient,
    image,
    path,
    dither,
    text,
    text_paint,
    glyph_make,
    shadow,
    blur_alpha,
    resize,
    update,
    acquire,
    commit,
    dispatch,
    wait,
    display,
    runner,
    gpu_open,
    gpu_encode,
    gpu_upload,
    gpu_gate,
    gpu_submit,
    gpu_wait,
    gpu_readback,
    work,
    teardown,
    flush,
};
pub const Count = enum {
    commands,
    elements,
    text_bytes,
    points,
    widgets,
    glyph_requests,
    builds,
    width_px,
    height_px,
    damage_pixels,
    redraw_pixels,
    redraw_rects,
    moves,
    allocs_or_resizes,
    allocated_bytes,
    freed_bytes,
    outstanding_bytes,
    click_count,
    messages,
    configures,
    bare_commits,
    feedback_timeout,
    feedback_skipped,
    first_presented_index,
    clock_id,
    presentation_available,
    animating,
    detail,
    launch_to_main_us,
    user_cpu_us,
    system_cpu_us,
    peak_rss_kib,
    rss_kib,
    private_anon_kib,
    minor_faults,
    major_faults,
    voluntary_switches,
    involuntary_switches,
    discarded,
    presentation_flags,
    gpu_shapes,
    gpu_marks,
    gpu_bytes,
};
pub const Stamp = enum {
    work_start,
    first_presented,
    last_bare_commit,
    first_row,
    first_paint,
    pixels_ready,
    committed,
    callback,
    feedback,
    presented,
    input_to_pixels,
    input_to_commit,
    input_to_present,
    commit_to_present,
    callback_gap,
    presentation_gap,
    refresh_period,
    configure,
    gpu_ready,
};
const Timer = struct { total: u64 = 0, calls: u64 = 0 };
pub const Sample = struct {
    timers: [@typeInfo(Phase).@"enum".field_names.len]Timer = @splat(.{}),
    counts: [@typeInfo(Count).@"enum".field_names.len]?u64 = @splat(null),
    stamps: [@typeInfo(Stamp).@"enum".field_names.len]?u64 = @splat(null),
    origin: u64 = 0,
    commit_at: u64 = 0,
    input_at: ?u64 = null,
    pub fn activate(s: *Sample, origin: u64) void {
        s.origin = origin;
        active = s;
    }
    pub fn put(s: *Sample, key: Stamp, elapsed: u64) void {
        s.stamps[@backingInt(key)] = elapsed;
    }
    pub fn stamp(s: *Sample, key: Stamp, at: u64) void {
        if (at >= s.origin) s.put(key, at - s.origin);
    }
    pub fn output(s: *const Sample, index: usize, origin: u64) !void {
        var buf: [8192]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.print("{{\"sample\":{d},\"offset_us\":{d:.3}", .{ index, us(s.origin - origin) });
        inline for (@typeInfo(Phase).@"enum".field_names, s.timers) |field, t| if (t.calls != 0) {
            try w.print(",\"" ++ field ++ "_us\":{d:.3},\"" ++ field ++ "_calls\":{d}", .{ us(t.total), t.calls });
        };
        inline for (@typeInfo(Count).@"enum".field_names, s.counts) |field, n| if (n) |v| {
            try w.print(",\"" ++ field ++ "\":{d}", .{v});
        };
        inline for (@typeInfo(Stamp).@"enum".field_names, s.stamps) |field, n| if (n) |v| {
            try w.print(",\"" ++ field ++ "_us\":{d:.3}", .{us(v)});
        };
        try w.writeAll("}\n");
        try z.os.sys.writeAll(1, w.buffered());
    }
};
fn us(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / 1000;
}
pub threadlocal var active: ?*Sample = null;
pub fn start() u64 {
    return if (active != null) now() else 0;
}
pub fn finish(phase: Phase, since: u64) void {
    if (active) |s| {
        const end = now();
        const t = &s.timers[@backingInt(phase)];
        t.total += end - since;
        t.calls += 1;
        if (phase == .work) s.stamp(.work_start, since);
        if (phase == .replay and s.stamps[@backingInt(Stamp.first_paint)] != null) s.stamp(.pixels_ready, end);
        if (phase == .commit) s.stamp(.committed, end);
    }
}
pub fn count(key: Count, n: u64) void {
    if (active) |s| {
        const v = &s.counts[@backingInt(key)];
        v.* = (v.* orelse 0) + n;
    }
}
pub fn firstRow() void {
    if (active) |s| if (s.stamps[@backingInt(Stamp.first_row)] == null) {
        s.stamp(.first_row, now());
    };
}
pub fn painted() void {
    if (active) |s| if (s.stamps[@backingInt(Stamp.first_paint)] == null) {
        s.stamp(.first_paint, now());
    };
}
pub fn command(kind: @typeInfo(z.draw.list.Command).@"union".tag_type.?, since: u64) void {
    switch (kind) {
        inline .box, .gradient, .text, .image, .path, .dither => |tag| finish(@field(Phase, @tagName(tag)), since),
        else => {},
    }
}
pub fn describe(ui: *z.Ui, w: usize, h: usize, builds: u64) void {
    count(.builds, builds);
    count(.animating, @intFromBool(ui.animating));
    count(.width_px, w);
    count(.height_px, h);
    count(.commands, ui.list.commands.items.len);
    count(.elements, ui.list.elements.items.len);
    count(.text_bytes, ui.list.bytes.items.len);
    count(.points, ui.list.points.items.len);
    count(.widgets, ui.states.items.len);
}
