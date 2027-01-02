//! The glyph cache: each glyph rasterised once per face, size and quarter-pixel offset, then
//! copied. From lull's canvas `Cache` and `lookup`; here it is owned by the caller.
//!
//! Its coverage arena and raster scratch grow to what is drawn, up to the sizes in `Options`, as
//! swash's `ScaleContext` and fontdue keep theirs: so a cache sized for big text costs only what
//! small text uses. Allocating up front isn't free here: in debug and safe builds `alloc` fills
//! the block, and every page of it becomes resident (2.2 MB at the default sizes, measured). Once
//! a window has drawn its text, later frames find their glyphs and allocate nothing.
//!
//! The slot table grows too: it doubles each time three quarters of it are used, up to
//! `Options.max_slots`, as a hash map does. Only when it is at its most, or the arena is full at
//! its most, does the cache empty and start again. A working set bigger than that misses on every
//! frame, so size the options for the text a window shows. v0.0.1 had a fixed 1024-slot table:
//! 960 glyphs (240 characters at four offsets) took 4.2 ms a pass, every one a miss; growing
//! from the same start, 3 µs, all found (safe build; zui review 2026-12-11, ZUI-14). A glyph that emptying can't help (bigger than
//! the whole arena, or an arena that can't grow for lack of memory) is skipped instead, and the
//! cache keeps what it has. One that can never be drawn is remembered as that, so that it isn't tried
//! again each frame, and `find` has an answer: without one, a repaint shared between threads was done
//! twice, every time.
//!
//! Two instances of a variable font are told apart by the face's variation as well as its number, so
//! a face that moves to another instance (`Fonts.vary`) finds nothing of the old one, and all of it
//! again when it moves back.
//!
//! A glyph is rasterised at its key's size, the size rounded to 1/16 px, so it looks the same
//! whichever size in that step drew it first (zui review 2026-12-11, ZUI-19).

const meter = @import("metrics");
const std = @import("std");
const draw = @import("draw");
const emoji_mod = @import("emoji.zig");
const face_mod = @import("face.zig");
const fonts_mod = @import("fonts.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const pictures_mod = @import("pictures.zig");

/// A cached glyph's coverage: `w` × `h` bytes, its top-left `left`, `top` device pixels from the
/// pen's whole-pixel position on the baseline. `coverage` is good until the next `get`, which may
/// empty or move the arena.
pub const Glyph = struct {
    left: i32,
    top: i32,
    w: u32,
    h: u32,
    coverage: []const u8,
};

/// Rasterised glyphs, by face, size, glyph and quarter-pixel offset.
pub const GlyphCache = struct {
    /// How big a cache may get.
    pub const Options = struct {
        /// Slots the table starts with; rounded up to a power of two. Made by `init` (24 bytes
        /// each).
        slots: u32 = 1024,
        /// The most slots the table grows to; rounded up to a power of two, and never below
        /// `slots`. Three quarters of them hold glyphs. The default, 16,384, is 384 KiB.
        max_slots: u32 = 16384,
        /// The most bytes of coverage kept. The arena grows to it as glyphs are drawn. At 1 MB a page with 8 sizes
        /// of text at 300 % didn't fit, and each picture made all of its 1,431 letters again: 20 ms instead of 1.3.
        bytes: usize = 4 << 20,
        /// The biggest glyph box rasterised, in device pixels a side. Bigger glyphs aren't drawn.
        /// The scratch grows to the biggest box drawn so far (8 bytes a pixel), so a high limit
        /// costs nothing until big text is drawn. The box is the glyph's own, so 1024 takes Inter's
        /// widest letters up to about 900 device pixels an em. It was 384, which dropped a 78 px
        /// face from 3.1x up without a word (Tempo, a Galaxy S24 Ultra at 3.75x).
        max_side: u32 = 1024,
        /// The most bytes of emoji kept, four for each pixel. Nothing until the first is drawn, and then
        /// as much as is drawn: 200 at 14 px and 2x are 1 MB.
        picture_bytes: usize = 8 << 20,
        /// How letters are fitted to the pixel grid; `.off` draws them as the font has them.
        grid: Grid = .{},
    };

    /// The smallest step the arena grows by.
    const min_arena = 4096;
    /// `Entry.at` of a glyph that can't be drawn.
    const refused = std.math.maxInt(u32);
    /// What `find` gives for one.
    const nothing: Glyph = .{ .left = 0, .top = 0, .w = 0, .h = 0, .coverage = &.{} };

    const Entry = struct {
        key: u64 = 0,
        at: u32 = 0,
        /// The face's variation (`Face.variationKey`). It fits where padding was.
        variation: u32 = 0,
        w: u16 = 0,
        h: u16 = 0,
        left: i16 = 0,
        top: i16 = 0,
    };

    const Met = struct { face: face_mod.FaceId, variation: u32, zones: grid_mod.Zones };

    /// Where the arena and scratch come from, as they grow.
    gpa: std.mem.Allocator,
    entries: []Entry,
    /// The most slots the table grows to (`Options.max_slots`).
    max_slots: usize,
    arena: []u8 = &.{},
    arena_len: usize = 0,
    /// The most the arena grows to (`Options.bytes`).
    max_bytes: usize,
    count: usize = 0,
    mask: []f32 = &.{},
    acc: []f32 = &.{},
    max_side: u32,
    /// The emoji (pictures.zig).
    pictures: pictures_mod.Pictures = .{},
    max_picture_bytes: usize,
    /// How letters are fitted (`Options.grid`). Call `clear` after changing it.
    grid: Grid,
    /// The glyph being rasterised.
    outline: grid_mod.Outline,
    /// The faces met last, and how many there have been.
    faces: [8]Met = undefined,
    faces_met: usize = 0,
    /// How many glyphs were rasterised (not found): for tests and tuning.
    rasterised: u64 = 0,
    // Where the last `raster` put its trimmed box in the mask.
    raster_w: usize = 0,
    trim_x: usize = 0,
    trim_y: usize = 0,

    /// A cache whose memory comes from `gpa`: the slot table now, the rest as glyphs are drawn
    /// (see the module doc). `gpa` must outlive the cache.
    pub fn init(gpa: std.mem.Allocator, opts: Options) error{OutOfMemory}!GlyphCache {
        const slots = std.math.ceilPowerOfTwo(u32, @max(opts.slots, 16)) catch return error.OutOfMemory;
        const most = std.math.ceilPowerOfTwo(u32, @max(opts.max_slots, slots)) catch return error.OutOfMemory;
        const entries = try gpa.alloc(Entry, slots);
        @memset(entries, .{});
        return .{ .gpa = gpa, .entries = entries, .max_slots = most, .max_bytes = opts.bytes, .max_side = opts.max_side, .max_picture_bytes = opts.picture_bytes, .grid = opts.grid, .outline = .{ .gpa = gpa } };
    }

    /// Doubles the slot table, keeping every glyph (their coverage stays where it is). False at
    /// `max_slots`, or when memory ran out.
    fn grow(c: *GlyphCache) bool {
        if (c.entries.len >= c.max_slots) return false;
        const bigger = c.gpa.alloc(Entry, c.entries.len * 2) catch return false;
        @memset(bigger, .{});
        const old = c.entries;
        c.entries = bigger;
        for (old) |e| if (e.key != 0) {
            var slot = c.slotOf(e.key, e.variation);
            while (c.entries[slot].key != 0) slot = (slot + 1) & (c.entries.len - 1);
            c.entries[slot] = e;
        };
        c.gpa.free(old);
        return true;
    }

    /// Frees the memory.
    pub fn deinit(c: *GlyphCache) void {
        c.gpa.free(c.entries);
        c.gpa.free(c.arena);
        c.gpa.free(c.mask);
        c.gpa.free(c.acc);
        c.outline.deinit();
        c.pictures.deinit(c.gpa);
        c.* = undefined;
    }

    /// Whether `need` more bytes fit in the arena, growing it (doubling, up to `max_bytes`) when
    /// they don't. False when it is at its most, or memory ran out.
    fn room(c: *GlyphCache, need: usize) bool {
        const want = c.arena_len + need;
        if (want <= c.arena.len) return true;
        if (want > c.max_bytes) return false;
        const grown = @min(c.max_bytes, @max(want, c.arena.len * 2, min_arena));
        c.arena = c.gpa.realloc(c.arena, grown) catch return false;
        return true;
    }

    /// Makes the raster scratch big enough for a `w` × `h` box. False when memory ran out.
    fn scratch(c: *GlyphCache, w: usize, h: usize, cells: usize) bool {
        const most: usize = c.max_side;
        // Grown by half again past what is needed, so a run of growing sizes doesn't reallocate
        // each time; never past a `max_side` box.
        if (c.mask.len < w * h) {
            const grown = @min(most * most, w * h * 3 / 2);
            c.gpa.free(c.mask);
            c.mask = &.{};
            c.mask = c.gpa.alloc(f32, grown) catch return false;
        }
        if (c.acc.len < cells) {
            const grown = @max(cells, @min((most + 2) * most, cells * 3 / 2));
            c.gpa.free(c.acc);
            c.acc = &.{};
            c.acc = c.gpa.alloc(f32, grown) catch return false;
        }
        return true;
    }

    /// Forgets every glyph and emoji (after fonts change).
    pub fn clear(c: *GlyphCache) void {
        c.forget();
        c.faces_met = 0;
        c.pictures.clear();
    }

    /// `clear`, and gives the memory back: for a window nobody sees. Each letter is made again when it is drawn, as at the start.
    pub fn rest(c: *GlyphCache) void {
        c.clear();
        inline for (.{ &c.arena, &c.mask, &c.acc }) |memory| {
            c.gpa.free(memory.*);
            memory.* = &.{};
        }
        c.outline.steps.clearAndFree(c.gpa);
        c.pictures.rest(c.gpa);
    }

    fn forget(c: *GlyphCache) void {
        @memset(c.entries, .{});
        c.arena_len = 0;
        c.count = 0;
    }

    /// A face at a size, as the cache knows its glyphs: worked out once for a run of them.
    pub const Sized = struct {
        id: face_mod.FaceId,
        face: *const face_mod.Face,
        /// Device pixels an em, in sixteenths. 0: nothing is drawn at this size.
        size: u32,
        variation: u32,

        /// `face`, numbered `face_id`, at `px_size` device pixels an em.
        pub fn of(face_id: face_mod.FaceId, face: *const face_mod.Face, px_size: f32) Sized {
            const some = px_size > 0 and px_size <= 4096;
            return .{ .id = face_id, .face = face, .size = if (some) @trunc(@round(px_size * 16)) else 0, .variation = face.variationKey() };
        }

        /// What stands for glyph `id`, `quarter` quarters of a pixel right of a whole one. Never 0. Another
        /// `variation` of the same face has the same.
        pub fn key(s: *const Sized, id: u16, quarter: u2) u64 {
            return (1 << 63) | (@as(u64, s.id) << 42) | (@as(u64, s.size) << 18) | (@as(u64, id) << 2) | quarter;
        }
    };

    fn slotOf(c: *const GlyphCache, key: u64, variation: u32) usize {
        const bits: u6 = @intCast(std.math.log2_int(usize, c.entries.len));
        const mixed = key ^ @as(u64, variation) *% 0xD6E8FEB86659FD93;
        return @intCast((mixed *% 0x9E3779B97F4A7C15) >> @intCast(@as(u7, 64) - bits));
    }

    /// The picture of an emoji (`pictures.Pictures.get`).
    pub fn picture(c: *GlyphCache, font: *const emoji_mod.EmojiFont, size: f32, glyph: u16, ink: draw.Color) ?pictures_mod.Picture {
        return c.pictures.get(.{ .gpa = c.gpa, .bytes = c.max_picture_bytes, .side = c.max_side }, font, size, glyph, ink);
    }

    /// Looks a glyph up and changes nothing: `get` for threads that share a cache nobody is adding
    /// to. Null when it isn't there; an empty one when it is known that it can't be drawn.
    pub fn find(c: *const GlyphCache, face_id: face_mod.FaceId, face: *const face_mod.Face, px_size: f32, id: u16, quarter: u2) ?Glyph {
        return c.findIn(&.of(face_id, face, px_size), id, quarter);
    }

    /// `find` in a face at a size.
    pub fn findIn(c: *const GlyphCache, in: *const Sized, id: u16, quarter: u2) ?Glyph {
        if (in.size == 0) return nothing;
        const e = c.lookUp(in.key(id, quarter), in.variation) orelse return null;
        return if (e.at == refused) nothing else c.glyphOf(e.*);
    }

    inline fn lookUp(c: *const GlyphCache, key: u64, variation: u32) ?*const Entry {
        var slot = c.slotOf(key, variation);
        for (0..c.entries.len) |_| {
            const e = &c.entries[slot];
            if (e.key == 0) break;
            if (e.key == key and e.variation == variation) return e;
            slot = (slot + 1) & (c.entries.len - 1);
        }
        return null;
    }

    /// The glyph `id` of `face` (numbered `face_id`) at `px_size` device pixels per em, its origin
    /// `quarter` quarters of a pixel right of a whole pixel. Null if it can't be drawn (too big, or a
    /// broken outline).
    pub fn get(c: *GlyphCache, face_id: face_mod.FaceId, face: *const face_mod.Face, px_size: f32, id: u16, quarter: u2) ?Glyph {
        return c.getIn(&.of(face_id, face, px_size), id, quarter);
    }

    /// `get` in a face at a size.
    pub inline fn getIn(c: *GlyphCache, in: *const Sized, id: u16, quarter: u2) ?Glyph {
        meter.count(.glyph_requests, 1);
        if (in.size == 0) return null;
        if (c.lookUp(in.key(id, quarter), in.variation)) |e| return if (e.at == refused) null else c.glyphOf(e.*);
        // Field by field: one that was made comes in memory, and then every one would go through it, written in
        // pieces and read whole, which a processor waits for.
        const made = c.make(in, id, quarter) orelse return null;
        return .{ .left = made.left, .top = made.top, .w = made.w, .h = made.h, .coverage = made.coverage };
    }

    /// Rasterises a glyph that isn't there yet, and keeps it.
    noinline fn make(c: *GlyphCache, in: *const Sized, id: u16, quarter: u2) ?Glyph {
        const timer = meter.start();
        defer meter.finish(.glyph_make, timer);
        const key = in.key(id, quarter);
        const variation = in.variation;
        var slot = c.slotOf(key, variation);
        // Drawn at the key's size, so every size in the step looks the same (ZUI-19).
        const e = c.raster(in.id, in.face, @as(f32, @floatFromInt(in.size)) / 16, id, quarter) catch |err| switch (err) {
            // There may be some next time.
            error.OutOfMemory => return null,
            error.Refused => return c.refuse(key, variation),
        };
        const need = @as(usize, e.w) * e.h;
        // Emptied only when that makes room: the slots are full, or the arena is at its most.
        // A glyph bigger than the whole arena, or an arena that can't grow for lack of memory,
        // skips this glyph and keeps the warm ones (zui review 2026-12-09).
        if (need > c.max_bytes) return c.refuse(key, variation);
        var slots_full = c.count >= c.entries.len * 3 / 4;
        if (slots_full and c.grow()) {
            slots_full = false;
            slot = c.slotOf(key, variation);
        }
        if (slots_full or !c.room(need)) {
            if (!slots_full and c.arena_len + need <= c.max_bytes) return null;
            c.forget();
            if (!c.room(need)) return null;
            slot = c.slotOf(key, variation);
        }
        while (c.entries[slot].key != 0) slot = (slot + 1) & (c.entries.len - 1);
        var entry = e;
        entry.key = key;
        entry.variation = variation;
        entry.at = @intCast(c.arena_len);
        // Coverage as bytes, from the trimmed part of the mask.
        for (0..e.h) |y| _ = draw.canvas.coverBytes(c.arena[c.arena_len + y * e.w ..][0..e.w], c.mask[(c.trim_y + y) * c.raster_w + c.trim_x ..][0..e.w]);
        c.arena_len += @as(usize, e.w) * e.h;
        c.count += 1;
        c.entries[slot] = entry;
        return c.glyphOf(entry);
    }

    /// Remembers that a glyph can't be drawn, unless other glyphs would have to go for it. Always null.
    fn refuse(c: *GlyphCache, key: u64, variation: u32) ?Glyph {
        if (c.count >= c.entries.len * 3 / 4 and !c.grow()) return null;
        var slot = c.slotOf(key, variation);
        while (c.entries[slot].key != 0) slot = (slot + 1) & (c.entries.len - 1);
        c.entries[slot] = .{ .key = key, .variation = variation, .at = refused };
        c.count += 1;
        return null;
    }

    fn glyphOf(c: *const GlyphCache, e: Entry) Glyph {
        return .{
            .left = e.left,
            .top = e.top,
            .w = e.w,
            .h = e.h,
            .coverage = c.arena[e.at..][0 .. @as(usize, e.w) * e.h],
        };
    }

    /// How many cells a letter may take at once, if it has no more of its own: 64 KB of them.
    const fine_cells = 1 << 14;

    /// The least coverage that isn't rounded to none.
    const inked = 0.5 / 255.0;

    /// The shared heights of a face, measured at its first letter.
    fn zonesOf(c: *GlyphCache, face_id: face_mod.FaceId, face: *const face_mod.Face) error{OutOfMemory}!*const grid_mod.Zones {
        const variation = face.variationKey();
        for (c.faces[0..@min(c.faces_met, c.faces.len)]) |*m| if (m.face == face_id and m.variation == variation) return &m.zones;
        // The oldest makes room: a weight that glides passes many.
        const zones: grid_mod.Zones = try .of(&face.font, &c.outline);
        const m = &c.faces[c.faces_met % c.faces.len];
        c.faces_met += 1;
        m.* = .{ .face = face_id, .variation = variation, .zones = zones };
        return &m.zones;
    }

    /// Rasterises into a box the outline fits in, then keeps only the inked part. The box used to be
    /// guessed from the advance, which cut off accents: they have none, and lie left of the pen.
    fn raster(c: *GlyphCache, face_id: face_mod.FaceId, face: *const face_mod.Face, px_size: f32, id: u16, quarter: u2) error{ OutOfMemory, Refused }!Entry {
        c.rasterised += 1;
        const f = &face.font;
        const per_unit = px_size / f.units_per_em;
        const shift = @as(f32, @floatFromInt(quarter)) / 4;
        const zones = if (Grid.strength(px_size) > 0 and (c.grid.level or c.grid.sideways > 0)) try c.zonesOf(face_id, face) else null;
        const o = &c.outline;
        o.reset();
        f.outline(id, o, .identity) catch return error.Refused;
        if (o.short) return error.OutOfMemory;
        // No outline: a space.
        if (o.empty()) {
            c.raster_w = 0;
            c.trim_x = 0;
            c.trim_y = 0;
            return .{ .w = 0, .h = 0, .left = 0, .top = 0 };
        }
        const warps: grid_mod.Warps = if (zones) |z| c.grid.warps(z, o, per_unit, shift, f.advance(id)) else .{};
        // From the pen to the box's left and top, whole pixels, with one to spare for rounding.
        const lead_f = @ceil(-warps.across.at(o.lo[0] * per_unit) - shift) + 1;
        const above_f = @ceil(warps.up.at(o.hi[1] * per_unit)) + 1;
        const w_f = lead_f + @ceil(warps.across.at(o.hi[0] * per_unit) + shift) + 1;
        const h_f = above_f + @ceil(-warps.up.at(o.lo[1] * per_unit)) + 1;
        // Said so that a NaN is refused too.
        const most: f32 = @floatFromInt(c.max_side);
        if (!(w_f <= most and h_f <= most and @abs(lead_f) < 16384 and @abs(above_f) < 16384)) return error.Refused;
        const lead: i32 = @trunc(lead_f);
        const above: i32 = @trunc(above_f);
        const box_w: usize = @trunc(w_f);
        const box_h: usize = @trunc(h_f);
        // Counted finely: nearly every letter of a font whose weight can be changed is made of parts that lie over
        // each other. A big one is drawn some rows at a time, so that it needs no more memory for it.
        const cells = @max(fine_cells, (box_w + 2) * box_h);
        const rows = std.math.clamp(cells / draw.Raster.cellsFor(box_w, 1, true), 1, box_h);
        if (!c.scratch(box_w, box_h, draw.Raster.cellsFor(box_w, rows, true))) return error.OutOfMemory;
        const m = c.mask[0 .. box_w * box_h];
        @memset(m, 0);
        var inked_rows: [2]usize = .{ box_h, 0 };
        var from: usize = 0;
        while (from < box_h) : (from += rows) {
            const n = @min(rows, box_h - from);
            var r: draw.Raster = .initFine(c.acc, box_w, n);
            r.scale = per_unit;
            r.origin_x = lead_f + shift;
            r.origin_y = above_f - @as(f32, @floatFromInt(from));
            o.draw(&r, &warps);
            r.finish(m[from * box_w ..][0 .. n * box_w]);
            const of = r.inked();
            if (of[0] < of[1]) inked_rows = .{ @min(inked_rows[0], from + of[0]), @max(inked_rows[1], from + of[1]) };
        }
        var x0 = box_w;
        var x1: usize = 0;
        var y0 = box_h;
        var y1: usize = 0;
        for (@min(inked_rows[0], inked_rows[1])..inked_rows[1]) |y| {
            const row = m[y * box_w ..][0..box_w];
            const first = for (row, 0..) |v, x| {
                if (v >= inked) break x;
            } else continue;
            x0 = @min(x0, first);
            // Only what is right of the widest row so far can still widen the box.
            var x = box_w;
            while (x > @max(x1, first + 1) and row[x - 1] < inked) x -= 1;
            x1 = @max(x1, x);
            y0 = @min(y0, y);
            y1 = y + 1;
        }
        if (x1 <= x0) {
            x0 = 0;
            x1 = 0;
            y0 = 0;
            y1 = 0;
        }
        c.raster_w = box_w;
        c.trim_x = x0;
        c.trim_y = y0;
        return .{
            .w = @intCast(x1 - x0),
            .h = @intCast(y1 - y0),
            .left = @intCast(@as(i32, @intCast(x0)) - lead),
            .top = @intCast(@as(i32, @intCast(y0)) - above),
        };
    }
};

test "a glyph is rasterised once and then found" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: GlyphCache = try .init(gpa, .{ .slots = 64, .bytes = 64 * 1024, .max_side = 128 });
    defer cache.deinit();
    const face = fonts.get(0);
    const a = face.font.glyphIndex('a');
    const first = cache.get(0, face, 20, a, 0).?;
    try std.testing.expect(first.w > 4 and first.h > 4);
    try std.testing.expect(first.top < 0); // above the baseline
    const again = cache.get(0, face, 20, a, 0).?;
    try std.testing.expectEqual(first.coverage.ptr, again.coverage.ptr);
    try std.testing.expectEqual(@as(u64, 1), cache.rasterised);
    // A space has no ink: an empty glyph, still cached.
    const space = cache.get(0, face, 20, face.font.glyphIndex(' '), 0).?;
    try std.testing.expectEqual(@as(u32, 0), space.w);
    // Too big for the scratch: not drawn, no crash.
    try std.testing.expect(cache.get(0, face, 400, a, 0) == null);
}

test "a full cache empties and keeps working" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: GlyphCache = try .init(gpa, .{ .slots = 16, .max_slots = 16, .bytes = 4096, .max_side = 96 });
    defer cache.deinit();
    const face = fonts.get(0);
    for ("abcdefghijklmnopqrstuvwxyzABCDEFGHIJ") |ch| {
        const g = cache.get(0, face, 18, face.font.glyphIndex(ch), 1) orelse return error.Missing;
        try std.testing.expect(g.coverage.len == @as(usize, g.w) * g.h);
    }
    try std.testing.expect(cache.count <= 12);
}

test "the slot table grows past its start, so a big working set stays warm" {
    // zui review 2026-12-11, ZUI-14: 960 keys in a fixed 1024-slot table missed on every pass.
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    // What `Options` says a slot costs.
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(GlyphCache.Entry));
    var cache: GlyphCache = try .init(gpa, .{ .slots = 64, .max_slots = 1024 });
    defer cache.deinit();
    const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const sizes = [_]f32{ 12, 14, 16 };
    for (0..2) |pass| {
        const before = cache.rasterised;
        for (sizes) |size| for (chars) |ch| for (0..4) |q| {
            _ = cache.get(0, face, size, face.font.glyphIndex(ch), @intCast(q)) orelse return error.Missing;
        };
        // 744 keys: the first pass draws each once, the second finds them all.
        const drawn = cache.rasterised - before;
        try std.testing.expectEqual(@as(u64, if (pass == 0) sizes.len * chars.len * 4 else 0), drawn);
    }
    try std.testing.expectEqual(@as(usize, 1024), cache.entries.len);
    try std.testing.expectEqual(@as(usize, sizes.len * chars.len * 4), cache.count);
}

test "sizes in one step of the key look the same, whichever came first" {
    // zui review 2026-12-11, ZUI-19: a miss drew the exact size, so the first size to come set
    // what the whole step looked like.
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    var kept: [4096]u8 = undefined;
    const sizes = [_][2]f32{ .{ 15.99, 16.02 }, .{ 23.44, 23.41 }, .{ 9.7, 9.68 } };
    for (sizes) |pair| for ("aWg@") |ch| {
        const id = face.font.glyphIndex(ch);
        var one: GlyphCache = try .init(gpa, .{});
        defer one.deinit();
        const a = one.get(0, face, pair[0], id, 1) orelse return error.Missing;
        @memcpy(kept[0..a.coverage.len], a.coverage);
        const a_box = [4]i64{ a.left, a.top, a.w, a.h };
        var two: GlyphCache = try .init(gpa, .{});
        defer two.deinit();
        const b = two.get(0, face, pair[1], id, 1) orelse return error.Missing;
        try std.testing.expectEqual(a_box, [4]i64{ b.left, b.top, b.w, b.h });
        try std.testing.expectEqualSlices(u8, kept[0..a.coverage.len], b.coverage);
    };
}

test "the cache starts with only its slots, and grows to what it draws" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    var cache: GlyphCache = try .init(gpa, .{});
    defer cache.deinit();
    try std.testing.expectEqual(@as(usize, 0), cache.arena.len);
    try std.testing.expectEqual(@as(usize, 0), cache.mask.len + cache.acc.len);
    const face = fonts.get(0);
    _ = cache.get(0, face, 14, face.font.glyphIndex('a'), 0) orelse return error.Missing;
    // One small glyph: the smallest arena step, and scratch for a 14 px box, not a 384 px one.
    try std.testing.expectEqual(@as(usize, GlyphCache.min_arena), cache.arena.len);
    try std.testing.expect(cache.mask.len < 40 * 40);

    // Past the first step: the arena moves, and the glyphs already in it are still found, with
    // the same coverage.
    const first = cache.get(0, face, 14, face.font.glyphIndex('a'), 0).?;
    var kept: [4096]u8 = undefined;
    @memcpy(kept[0..first.coverage.len], first.coverage);
    const len = first.coverage.len;
    for ("bcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") |ch| {
        _ = cache.get(0, face, 24, face.font.glyphIndex(ch), 2) orelse return error.Missing;
    }
    try std.testing.expect(cache.arena.len > GlyphCache.min_arena);
    const before = cache.rasterised;
    const again = cache.get(0, face, 14, face.font.glyphIndex('a'), 0).?;
    try std.testing.expectEqual(before, cache.rasterised);
    try std.testing.expectEqualSlices(u8, kept[0..len], again.coverage);
}

test "a glyph that can't be kept is skipped without emptying the cache" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    const a = face.font.glyphIndex('a');

    // Bigger than the whole arena may ever be: emptying it can't make room (zui review 2026-12-09).
    var small: GlyphCache = try .init(std.testing.allocator, .{ .bytes = 4096 });
    defer small.deinit();
    _ = small.get(0, face, 14, a, 0) orelse return error.Missing;
    try std.testing.expect(small.get(0, face, 120, face.font.glyphIndex('W'), 0) == null);
    // The "a", and that "W" can't be drawn.
    try std.testing.expectEqual(@as(usize, 2), small.count);
    const before = small.rasterised;
    _ = small.get(0, face, 14, a, 0) orelse return error.Missing;
    try std.testing.expect(small.get(0, face, 120, face.font.glyphIndex('W'), 0) == null);
    try std.testing.expectEqual(before, small.rasterised);

    // The arena can't grow (out of memory) though it is far from its most: the glyphs already in
    // it stay, and only the new ones are skipped.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var cache: GlyphCache = try .init(failing.allocator(), .{});
    defer cache.deinit();
    // The widest glyphs first, so the scratch is big enough for the rest.
    for ("WMa") |ch| _ = cache.get(0, face, 24, face.font.glyphIndex(ch), 0) orelse return error.Missing;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var skipped: usize = 0;
    for ("bcdefghijklmnopqrstuvwxyzABCDEFGHIJKLNOPQRSTUVXYZ0123456789") |ch| {
        if (cache.get(0, face, 24, face.font.glyphIndex(ch), 0) == null) skipped += 1;
    }
    try std.testing.expect(skipped > 0);
    const warm = cache.rasterised;
    for ("WMa") |ch| _ = cache.get(0, face, 24, face.font.glyphIndex(ch), 0) orelse return error.Missing;
    try std.testing.expectEqual(warm, cache.rasterised);
}

test "a glyph that can't be drawn is tried once, and looking it up gives an empty one" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    var cache: GlyphCache = try .init(gpa, .{ .slots = 16, .max_slots = 16, .max_side = 64 });
    defer cache.deinit();
    const w = face.font.glyphIndex('W');
    try std.testing.expectEqual(null, cache.find(0, face, 200, w, 0));
    for (0..3) |_| try std.testing.expectEqual(null, cache.get(0, face, 200, w, 0));
    try std.testing.expectEqual(1, cache.rasterised);
    try std.testing.expectEqual(0, cache.find(0, face, 200, w, 0).?.w);
    // A size nothing is drawn at needs no trying.
    for ([_]f32{ 0, -1, 5000, std.math.nan(f32) }) |size| {
        try std.testing.expectEqual(null, cache.get(0, face, size, w, 0));
        try std.testing.expectEqual(0, cache.find(0, face, size, w, 0).?.w);
    }
    try std.testing.expectEqual(1, cache.rasterised);
    // The slots are full: the glyphs that can be drawn stay, and this one is tried again.
    for ("abcdefghijk") |ch| _ = cache.get(0, face, 14, face.font.glyphIndex(ch), 0).?;
    const kept = cache.count;
    try std.testing.expectEqual(null, cache.get(0, face, 201, w, 0));
    try std.testing.expectEqual(kept, cache.count);
    try std.testing.expectEqual(null, cache.find(0, face, 201, w, 0));
    // Other fonts may have one.
    cache.clear();
    try std.testing.expectEqual(null, cache.find(0, face, 200, w, 0));
}

test "a warm cache allocates nothing, and one out of memory skips the glyph" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    // Every allocation after the slot table fails: nothing is drawn, nothing crashes.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    var cache: GlyphCache = try .init(failing.allocator(), .{});
    defer cache.deinit();
    for ("Hello") |ch| try std.testing.expect(cache.get(0, face, 16, face.font.glyphIndex(ch), 0) == null);

    // With memory: once each glyph is in, drawing them again allocates nothing.
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var warm: GlyphCache = try .init(counting.allocator(), .{});
    defer warm.deinit();
    for ("Hello, zui") |ch| _ = warm.get(0, face, 16, face.font.glyphIndex(ch), 0);
    const allocations = counting.allocations;
    for (0..3) |_| for ("Hello, zui") |ch| {
        _ = warm.get(0, face, 16, face.font.glyphIndex(ch), 0);
    };
    try std.testing.expectEqual(allocations, counting.allocations);
}

test "a letter made of parts that lie over each other is as dark as one that isn't" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_variable"));
    var cache: GlyphCache = try .init(gpa, .{ .grid = .off });
    defer cache.deinit();
    // Each pixel against the same outline drawn 16 times as large, where a wrong pixel is a 256th of one.
    const k = 16;
    const side = 48;
    const acc = try gpa.alloc(f32, draw.Raster.cellsFor(side * k, side * k, false));
    defer gpa.free(acc);
    const mask = try gpa.alloc(f32, side * side * k * k);
    defer gpa.free(mask);
    for ([_]f32{ 450, 650 }) |wght| {
        try fonts.vary(0, &.{.wght(wght)});
        const face = fonts.get(0);
        // The last one is drawn some rows at a time.
        for ([_]f32{ 13, 14, 38 }) |px| for ("#$&+4ADKPQRXYZefktwx{}") |code| {
            const glyph = face.font.glyphIndex(code);
            const got = cache.get(0, face, px, glyph, 0).?;
            @memset(mask, 0);
            var r: draw.Raster = .init(acc, side * k, side * k);
            r.scale = px * k / face.font.units_per_em;
            r.origin_x = 4 * k;
            r.origin_y = 36 * k;
            try face.font.outline(glyph, &r, .identity);
            r.finish(mask);
            for (0..got.h) |y| for (0..got.w) |x| {
                const row: usize = @intCast(@as(i32, @intCast(y)) + got.top + 36);
                const col: usize = @intCast(@as(i32, @intCast(x)) + got.left + 4);
                var sum: f32 = 0;
                for (0..k) |v| for (mask[(row * k + v) * side * k + col * k ..][0..k]) |m| {
                    sum += m;
                };
                // Counted plainly it was 128 at the worst.
                try std.testing.expectApproxEqAbs(sum * 255 / (k * k), @as(f32, @floatFromInt(got.coverage[y * got.w + x])), 36);
            };
        };
    }
}

test "no ink is cut off: accents, which lie left of the pen, wide letters and big ones" {
    const gpa = std.testing.allocator;
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    _ = try fonts.add(@embedFile("inter_variable"));
    try fonts.vary(1, &.{.{ .tag = "wght".*, .value = 650 }});
    var cache: GlyphCache = try .init(gpa, .{ .grid = .off });
    defer cache.deinit();
    var fitted: GlyphCache = try .init(gpa, .{});
    defer fitted.deinit();
    const side = 1600;
    const acc = try gpa.alloc(f32, (side + 2) * side);
    defer gpa.free(acc);
    const mask = try gpa.alloc(f32, side * side);
    defer gpa.free(mask);
    // Combining marks with no letter before them, from both ends of what Inter has.
    const marks = [_]u21{ 0x300, 0x301, 0x302, 0x308, 0x315, 0x321, 0x323, 0x327, 0x335, 0x338, 0x342, 0x35c, 0x361, 'j', 'W', '@', 0x2014, 0x2030 };
    for (0..2) |id| for ([_]f32{ 14, 33, 640 }) |px| for (marks) |code| {
        const face = fonts.get(@intCast(id));
        const glyph = face.font.glyphIndex(code);
        if (glyph == 0) continue;
        // The same outline with room on every side, as it is and moved.
        for ([_]*GlyphCache{ &cache, &fitted }) |c| {
            const got = c.get(@intCast(id), face, px, glyph, 1).?;
            var have: f64 = 0;
            for (got.coverage) |v| have += @as(f64, @floatFromInt(v)) / 255;
            @memset(mask, 0);
            var r: draw.Raster = .init(acc, side, side);
            r.scale = px / face.font.units_per_em;
            r.origin_x = 700.25;
            r.origin_y = 1000;
            if (c == &cache) {
                try face.font.outline(glyph, &r, .identity);
            } else {
                var o: grid_mod.Outline = .{ .gpa = gpa };
                defer o.deinit();
                const zones: grid_mod.Zones = try .of(&face.font, &o);
                o.reset();
                try face.font.outline(glyph, &o, .identity);
                const warps = c.grid.warps(&zones, &o, r.scale, 0.25, face.font.advance(glyph));
                o.draw(&r, &warps);
            }
            r.finish(mask);
            var want: f64 = 0;
            for (mask) |v| want += v;
            try std.testing.expect(want > 0);
            try std.testing.expectApproxEqRel(want, have, 0.03);
        }
    };
}

test "a face whose heights couldn't be measured for lack of memory is measured when there is some" {
    var fonts: fonts_mod.Fonts = .{};
    _ = try fonts.add(@embedFile("inter_medium"));
    const face = fonts.get(0);
    const glyph = face.font.glyphIndex('x');
    var whole: GlyphCache = try .init(std.testing.allocator, .{});
    defer whole.deinit();
    const want = whole.get(0, face, 14, glyph, 0).?;
    for (1..8) |allowed| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        var cache: GlyphCache = try .init(failing.allocator(), .{});
        defer cache.deinit();
        failing.fail_index = failing.alloc_index + allowed - 1;
        failing.resize_fail_index = failing.resize_index;
        const first = cache.get(0, face, 14, glyph, 0);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        const got = first orelse cache.get(0, face, 14, glyph, 0).?;
        try std.testing.expectEqualSlices(u8, want.coverage, got.coverage);
    }
}
