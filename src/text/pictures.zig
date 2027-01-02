//! The picture cache: each emoji painted once per size, then copied. It is part of `GlyphCache`, and
//! costs nothing until the first emoji is drawn.
//!
//! Pictures are premultiplied pixels, cut to what they show, one behind the other in one block. The
//! block and the table of what is in it grow to what is drawn. When the block is full at its most
//! (`GlyphCache.Options.picture_bytes`), all of it is forgotten and what is on screen is painted again.
//!
//! A picture that can't be painted, being too big or not in the font, is remembered as that: it isn't
//! tried again, and threads that only look (`Pictures.find`) know that there is nothing to wait for.
//!
//! A picture is painted with its origin on a whole pixel, so it looks the same wherever it is.

const std = @import("std");
const draw = @import("draw");
const EmojiFont = @import("emoji.zig").EmojiFont;

/// An emoji as pixels: `w` × `h` of them, the top left one `left` and `top` device pixels from the
/// picture's origin on the baseline. Good until the next `Pictures.get`.
pub const Picture = struct { left: i32, top: i32, w: u32, h: u32, pixels: []const u32 };

/// Painted emoji, by font, size and glyph.
pub const Pictures = struct {
    entries: []Entry = &.{},
    count: usize = 0,
    /// The pixels, and how many are used.
    block: []u32 = &.{},
    used: usize = 0,
    /// How many were painted (not found): for tests and tuning.
    painted: u64 = 0,

    const Entry = struct {
        /// 0: free.
        key: u64 = 0,
        at: u32 = 0,
        w: u16 = 0,
        h: u16 = 0,
        left: i16 = 0,
        top: i16 = 0,
        /// The text colour it was painted for, or `any` when none of it takes that. `many`: it takes it, and
        /// each colour's picture has a place of its own in the table.
        ink: u32 = any,
    };
    const any = 0xffffffff;
    const many = 0xfffffffe;
    /// `Entry.at` of a picture that can't be painted.
    const refused = std.math.maxInt(u32);
    /// What `find` gives for one.
    const nothing: Picture = .{ .left = 0, .top = 0, .w = 0, .h = 0, .pixels = &.{} };

    const first_slots = 64;
    const most_slots = 16384;
    /// The least pixels the block grows by.
    const first_block = 16 * 1024;

    /// What a cache may use.
    pub const Limits = struct {
        gpa: std.mem.Allocator,
        /// The most bytes of pixels.
        bytes: usize,
        /// The most pixels a picture's side may have. Bigger ones aren't drawn.
        side: u32,
    };

    /// Frees the memory.
    pub fn deinit(p: *Pictures, gpa: std.mem.Allocator) void {
        gpa.free(p.entries);
        gpa.free(p.block);
        p.* = undefined;
    }

    /// Forgets every picture, and gives the memory back.
    pub fn rest(p: *Pictures, gpa: std.mem.Allocator) void {
        const painted = p.painted;
        p.deinit(gpa);
        p.* = .{ .painted = painted };
    }

    /// Forgets every picture, and keeps the memory.
    pub fn clear(p: *Pictures) void {
        @memset(p.entries, .{});
        p.count = 0;
        p.used = 0;
    }

    /// A picture's name: which font, which size (to 1/16 of a pixel) and which glyph.
    fn keyOf(font: *const EmojiFont, size: f32, glyph: u16) ?u64 {
        if (!(size > 0) or size > 4000) return null;
        const step: u64 = @trunc(@round(size * 16));
        if (step == 0) return null;
        return @as(u64, font.serial) << 32 | step << 16 | glyph;
    }

    fn slotOf(p: *const Pictures, key: u64, ink: u32) usize {
        const bits: u6 = @intCast(std.math.log2_int(usize, p.entries.len));
        // Colours apart: text that changed colour all the time had thousands in a row to look through
        // (zui review 2026-12-24, TX-3).
        const own = if (ink == any or ink == many) key else key ^ (@as(u64, ink) + 1) *% 0xD6E8FEB86659FD93;
        return @intCast((own *% 0x9E3779B97F4A7C15) >> @intCast(@as(u7, 64) - bits));
    }

    /// The picture of `glyph` at `size` device pixels an em, if it has been painted. Changes nothing, so
    /// several threads may ask at once. `ink` is the text's colour, for fonts that leave parts of a
    /// picture to it; its alpha doesn't count. An empty picture when it is known that it can't be painted.
    pub fn find(p: *const Pictures, font: *const EmojiFont, size: f32, glyph: u16, ink: draw.Color) ?Picture {
        const e = p.lookUp(keyOf(font, size, glyph) orelse return nothing, inkOf(ink)) orelse return null;
        return if (e.at == refused) nothing else p.pictureOf(e);
    }

    fn inkOf(c: draw.Color) u32 {
        return c.withAlpha(1).pixel() & 0xffffff;
    }

    fn lookUp(p: *const Pictures, key: u64, ink: u32) ?*const Entry {
        if (p.entries.len == 0) return null;
        const e = p.entry(key, null) orelse return null;
        return if (e.ink == many) p.entry(key, ink) else e;
    }

    /// The entry of `key` for one colour, or with null the one that says whether it has any.
    fn entry(p: *const Pictures, key: u64, ink: ?u32) ?*const Entry {
        var slot = p.slotOf(key, ink orelse any);
        for (0..p.entries.len) |_| {
            const e = &p.entries[slot];
            if (e.key == 0) return null;
            if (e.key == key and (if (ink) |i| e.ink == i else e.ink == any or e.ink == many)) return e;
            slot = (slot + 1) & (p.entries.len - 1);
        }
        return null;
    }

    fn pictureOf(p: *const Pictures, e: *const Entry) Picture {
        return .{ .left = e.left, .top = e.top, .w = e.w, .h = e.h, .pixels = p.block[e.at..][0 .. @as(usize, e.w) * e.h] };
    }

    /// `find`, painting the picture when it isn't there. Null when it is too big, or memory ran out.
    pub fn get(p: *Pictures, limits: Limits, font: *const EmojiFont, size: f32, glyph: u16, ink: draw.Color) ?Picture {
        const key = keyOf(font, size, glyph) orelse return null;
        const rgb = inkOf(ink);
        if (p.lookUp(key, rgb)) |e| return if (e.at == refused) null else p.pictureOf(e);
        // At the key's size, so every size in the step looks the same.
        const scale = @round(size * 16) / 16 / font.font.units_per_em;
        const box = font.box(glyph);
        const x0 = @floor(box.x0 * scale);
        const y0 = @floor(-box.y1 * scale);
        const wide = @ceil(box.x1 * scale) - x0;
        const high = @ceil(-box.y0 * scale) - y0;
        // Both are far below what an i16 holds, as `side` is at most this.
        const most: f32 = @floatFromInt(@min(limits.side, 8192));
        if (!(wide > 0 and wide <= most and high > 0 and high <= most and @abs(x0) < 16384 and @abs(y0) < 16384)) return p.refuse(limits, key);
        var job: @import("colr.zig").Colr.Job = .{
            .scale = scale,
            .left = @trunc(x0),
            .top = @trunc(y0),
            .w = @trunc(wide),
            .h = @trunc(high),
            .ink = .{ ink.r, ink.g, ink.b, 1 },
        };
        const need = @as(usize, job.w) * job.h;
        if (need > limits.bytes / @sizeOf(u32)) return p.refuse(limits, key);
        if (!p.room(limits, need)) return null;
        const px = p.block[p.used..][0..need];
        font.paint(limits.gpa, glyph, &job, px) catch |err| switch (err) {
            // There may be some next time.
            error.OutOfMemory => return null,
            error.BadFont => return p.refuse(limits, key),
        };
        p.painted += 1;
        var e = trim(px, job.w, job.h);
        e.left += @intCast(job.left);
        e.top += @intCast(job.top);
        e.key = key;
        e.at = @intCast(p.used);
        if (job.inked) {
            e.ink = rgb;
            if (p.entry(key, null) == null) {
                p.insert(.{ .key = key, .ink = many });
                p.count += 1;
            }
        }
        p.used += @as(usize, e.w) * e.h;
        p.insert(e);
        p.count += 1;
        return p.pictureOf(&e);
    }

    /// Puts `e` in the first free slot from its own.
    fn insert(p: *Pictures, e: Entry) void {
        var slot = p.slotOf(e.key, e.ink);
        while (p.entries[slot].key != 0) slot = (slot + 1) & (p.entries.len - 1);
        p.entries[slot] = e;
    }

    /// Remembers that a picture can't be painted, unless others would have to go for it. Always null.
    fn refuse(p: *Pictures, limits: Limits, key: u64) ?Picture {
        if (p.count >= p.entries.len * 3 / 4 and !p.grow(limits.gpa)) return null;
        p.insert(.{ .key = key, .at = refused });
        p.count += 1;
        return null;
    }

    /// Doubles the table. False when it is at its most, or memory ran out.
    fn grow(p: *Pictures, gpa: std.mem.Allocator) bool {
        if (p.entries.len >= most_slots) return false;
        const bigger = gpa.alloc(Entry, @max(p.entries.len * 2, first_slots)) catch return false;
        @memset(bigger, .{});
        const old = p.entries;
        p.entries = bigger;
        for (old) |e| if (e.key != 0) p.insert(e);
        gpa.free(old);
        return true;
    }

    /// Makes room for one more picture of `need` pixels, by growing or else by forgetting the others.
    fn room(p: *Pictures, limits: Limits, need: usize) bool {
        const most = limits.bytes / @sizeOf(u32);
        if (p.count >= p.entries.len * 3 / 4) {
            if (p.entries.len >= most_slots) p.clear() else if (!p.grow(limits.gpa)) return false;
        }
        if (p.used + need <= p.block.len) return true;
        if (p.used + need > most) p.clear();
        if (p.used + need <= p.block.len) return true;
        const grown = @min(most, @max(p.used + need, p.block.len * 2, first_block));
        p.block = limits.gpa.realloc(p.block, grown) catch return false;
        return true;
    }

    /// Cuts the clear edges off a picture, moving what is left to the front of `px`.
    fn trim(px: []u32, w: usize, h: usize) Entry {
        var x0 = w;
        var x1: usize = 0;
        var y0 = h;
        var y1: usize = 0;
        for (0..h) |y| {
            const row = px[y * w ..][0..w];
            const first = std.mem.findNone(u32, row, &.{0}) orelse continue;
            const last = std.mem.findLastNone(u32, row, &.{0}).?;
            x0 = @min(x0, first);
            x1 = @max(x1, last + 1);
            y0 = @min(y0, y);
            y1 = y + 1;
        }
        // Nothing to see: remembered as that.
        if (x1 == 0) return .{};
        const cut = x1 - x0;
        for (y0..y1, 0..) |y, i| @memmove(px[i * cut ..][0..cut], px[y * w + x0 ..][0..cut]);
        return .{ .w = @intCast(cut), .h = @intCast(y1 - y0), .left = @intCast(x0), .top = @intCast(y0) };
    }
};
