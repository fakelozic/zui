//! The painter's hands: one GPU context, one small program, and each app's textures kept apart.
//!
//! `Card` takes only what has been through a `Gate`. An app's marks go into textures that are its own (`Guest`), and
//! its picture into one of its own (`Sheet`); a frame binds one app's textures and no others, so no shape can show
//! what another app sent. Memory for a sheet or an atlas is cleared before anything can show it.
//!
//! A sheet lies in memory that another process can be handed (`Sheet.handed`), in one of the layouts the card draws
//! into best. So the app gets its window's pictures as files to pass to the compositor, and nothing is copied.
//!
//! The context is asked to tell when the card had to be reset. After that `paint` says `error.Lost`, for good: open
//! another card.

const std = @import("std");
const os = @import("os");
const draw = @import("draw");
const gl_mod = @import("gl.zig");
const gate_mod = @import("gate.zig");
const shape_mod = @import("shape.zig");
const Handle = gl_mod.Handle;
const Shape = shape_mod.Shape;
const Limits = shape_mod.Limits;

/// `Lost`: the card was reset; everything on it is gone. `NoMemory`: the card has no room.
pub const Error = error{ Lost, NoMemory };

/// `NoCard`: no driver, or one without what is needed.
pub const OpenError = Error || error{NoCard};

/// The most layouts a card may list (`Card.layouts`): one bit each in what an app says its compositor can show.
pub const max_layouts = 64;

/// `ARGB8888` as the kernel's drivers and Wayland name it.
const argb8888 = 0x34325241;

const Egl = @typeInfo(@TypeOf(gl_mod.Egl.get)).@"fn".return_type.?;

/// One GPU context, used from one thread.
pub const Card = struct {
    egl: *const EglApi,
    gl: *const GlApi,
    extra: gl_mod.Extra,
    gbm: *const GbmApi,
    /// The device's file, open for as long as the card is.
    node: os.sys.fd_t,
    /// The device's number, as `stat` gives it, for an app to compare with the compositor's.
    device: u64,
    /// GBM's idea of the device.
    maker: Handle,
    display: Handle,
    context: Handle,
    layout_list: [max_layouts]u64 = undefined,
    layout_count: usize = 0,
    program: u32 = 0,
    size_at: c_int = 0,
    tone_at: c_int = 0,
    array: u32 = 0,
    shapes: u32 = 0,
    room: usize = 0,
    lost: bool = false,

    const EglApi = @typeInfo(@typeInfo(Egl).error_union.payload).pointer.child;
    const GlApi = @typeInfo(@typeInfo(@typeInfo(@TypeOf(gl_mod.Gles.get)).@"fn".return_type.?).error_union.payload).pointer.child;
    const GbmApi = @typeInfo(@typeInfo(@typeInfo(@TypeOf(gl_mod.Gbm.get)).@"fn".return_type.?).error_union.payload).pointer.child;

    /// One window's picture on the card.
    pub const Sheet = struct {
        /// The renderbuffer over its memory, and the framebuffer that draws into it.
        pixels: u32,
        buffer: u32,
        width: u32,
        height: u32,
        handed: Handed,

        /// Closes the file once whoever needs it has it. The picture stays.
        pub fn closeFile(s: *Sheet) void {
            if (s.handed.file >= 0) os.sys.close(s.handed.file);
            s.handed.file = -1;
        }
    };

    /// One app's marks on the card: a page of letters, and as many pages of pictures as it has needed (`grow`).
    pub const Guest = struct { letters: u32, pictures: u32 = 0, pages: u32 = 0 };

    /// Opens a card: the render node at `path`, or the first one there is. Compiles the program unless the driver kept
    /// it, so do it once and before `os.confine.lock`. `why`, when given, is told what was missing.
    pub fn open(path: ?[*:0]const u8, why: ?*[]const u8) OpenError!Card {
        const linux = os.sys.linux;
        const egl = gl_mod.Egl.get() catch return no(why, "libEGL.so.1 isn't here");
        const gl = gl_mod.Gles.get() catch return no(why, "libGLESv2.so.2 isn't here");
        const gbm = gl_mod.Gbm.get() catch return no(why, "libgbm.so.1 isn't here");
        const node = nodeAt(path) orelse return no(why, "no render node can be opened (/dev/dri/renderD128)");
        errdefer os.sys.close(node);
        var about: linux.Statx = undefined;
        _ = os.sys.check(linux.statx(node, "", linux.AT.EMPTY_PATH, .{}, &about)) catch return no(why, "the render node has no number");
        const maker = gbm.gbm_create_device(node) orelse return no(why, "GBM doesn't know the device");
        errdefer gbm.gbm_device_destroy(maker);
        const display = egl.eglGetPlatformDisplay(0x31D7, maker, null) orelse return no(why, "EGL has no display for the device");
        if (egl.eglInitialize(display, null, null) == 0) return no(why, "EGL doesn't start");
        errdefer _ = egl.eglTerminate(display);
        const has = std.mem.span(egl.eglQueryString(display, 0x3055) orelse "");
        for ([_][]const u8{
            "EGL_EXT_create_context_robustness",
            "EGL_ANDROID_native_fence_sync",
            "EGL_KHR_surfaceless_context",
            "EGL_KHR_no_config_context",
            "EGL_EXT_image_dma_buf_import_modifiers",
        }) |needed| if (std.mem.find(u8, has, needed) == null) return no(why, needed);
        const gles_api = 0x30A0;
        if (egl.eglBindAPI(gles_api) == 0) return no(why, "EGL has no OpenGL ES");
        // GL ES 3, bounds checked by the driver, and a reset is told rather than survived in an unknown state.
        const context = egl.eglCreateContext(display, null, null, &.{ 0x3098, 3, 0x30BF, 1, 0x3138, 0x31BF, 0x3038 }) orelse
            return no(why, "no robust GL ES 3 context");
        errdefer _ = egl.eglDestroyContext(display, context);
        if (egl.eglMakeCurrent(display, null, null, context) == 0) return no(why, "the context can't be used without a surface");
        errdefer _ = egl.eglMakeCurrent(display, null, null, null);
        var extra: gl_mod.Extra = undefined;
        inline for (@typeInfo(gl_mod.Extra).@"struct".field_names) |needed| {
            @field(extra, needed) = @ptrCast(egl.eglGetProcAddress(needed) orelse return no(why, needed));
        }
        var card: Card = .{ .egl = egl, .gl = gl, .extra = extra, .gbm = gbm, .node = node, .device = number(about.rdev_major, about.rdev_minor), .maker = maker, .display = display, .context = context };
        var all: [max_layouts]u64 = undefined;
        var only_to_read: [max_layouts]u32 = undefined;
        var found: c_int = 0;
        if (extra.eglQueryDmaBufModifiersEXT(display, argb8888, max_layouts, &all, &only_to_read, &found) == 0) found = 0;
        const listed: usize = @intCast(std.math.clamp(found, 0, max_layouts));
        for (all[0..listed], only_to_read[0..listed]) |layout, read_only| {
            // One plane, so one file: a second would hold what a compressed layout keeps beside the pixels.
            if (read_only != 0 or gbm.gbm_device_get_format_modifier_plane_count(maker, argb8888, layout) != 1) continue;
            card.layout_list[card.layout_count] = layout;
            card.layout_count += 1;
        }
        if (card.layout_count == 0) return no(why, "no layout to draw into that others can show");
        try card.build(why);
        return card;
    }

    fn nodeAt(path: ?[*:0]const u8) ?os.sys.fd_t {
        const how: os.sys.linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
        if (path) |p| return os.sys.open(p, how, 0) catch null;
        var name_buf: [32]u8 = undefined;
        for (128..192) |i| {
            const at = std.fmt.bufPrintSentinel(&name_buf, "/dev/dri/renderD{d}", .{i}, 0) catch unreachable;
            return os.sys.open(at, how, 0) catch continue;
        }
        return null;
    }

    /// `makedev`, as the C library and Wayland's `main_device` have it.
    fn number(major: u32, minor: u32) u64 {
        const a: u64 = major;
        const b: u64 = minor;
        return (a & 0xfff) << 8 | (a & ~@as(u64, 0xfff)) << 32 | (b & 0xff) | (b & ~@as(u64, 0xff)) << 12;
    }

    /// The layouts a sheet can have, best first as the driver lists them. At most `max_layouts`.
    pub fn layouts(card: *const Card) []const u64 {
        return card.layout_list[0..card.layout_count];
    }

    fn no(why: ?*[]const u8, what: []const u8) OpenError {
        if (why) |w| w.* = what;
        return error.NoCard;
    }

    /// Gives everything back.
    pub fn close(card: *Card) void {
        const gl = card.gl;
        if (card.program != 0) gl.glDeleteProgram(card.program);
        if (card.shapes != 0) gl.glDeleteBuffers(1, &card.shapes);
        if (card.array != 0) gl.glDeleteVertexArrays(1, &card.array);
        _ = card.egl.eglMakeCurrent(card.display, null, null, null);
        _ = card.egl.eglDestroyContext(card.display, card.context);
        _ = card.egl.eglTerminate(card.display);
        card.gbm.gbm_device_destroy(card.maker);
        os.sys.close(card.node);
        card.* = undefined;
    }

    /// The card's name, as its driver gives it.
    pub fn name(card: *const Card) []const u8 {
        return std.mem.span(card.gl.glGetString(0x1F01) orelse "");
    }

    fn build(card: *Card, why: ?*[]const u8) OpenError!void {
        const gl = card.gl;
        // Two numbers a channel for what a pixel gets, and how much of what is there goes: Mesa has it for all but the
        // oldest cards, and so has NVIDIA.
        const two = "GL_EXT_blend_func_extended";
        if (std.mem.find(u8, std.mem.span(gl.glGetString(0x1F03) orelse ""), two) == null) return no(why, two);
        card.program = gl.glCreateProgram();
        for ([_]u32{ 0x8B31, 0x8B30 }, [_][*:0]const u8{ @embedFile("shape.vert"), @embedFile("shape.frag") }) |kind, text| {
            const s = gl.glCreateShader(kind);
            defer gl.glDeleteShader(s);
            gl.glShaderSource(s, 1, &text, null);
            gl.glCompileShader(s);
            var ok: c_int = 0;
            gl.glGetShaderiv(s, 0x8B81, &ok);
            if (ok == 0) {
                var len: c_int = 0;
                gl.glGetShaderInfoLog(s, complaint.len, &len, &complaint);
                return no(why, complaint[0..@intCast(@max(len, 0))]);
            }
            gl.glAttachShader(card.program, s);
        }
        gl.glLinkProgram(card.program);
        var ok: c_int = 0;
        gl.glGetProgramiv(card.program, 0x8B82, &ok);
        if (ok == 0) return no(why, "the program doesn't link");
        gl.glUseProgram(card.program);
        card.size_at = gl.glGetUniformLocation(card.program, "u_size");
        card.tone_at = gl.glGetUniformLocation(card.program, "u_tone");
        gl.glUniform1i(gl.glGetUniformLocation(card.program, "u_letters"), 0);
        gl.glUniform1i(gl.glGetUniformLocation(card.program, "u_pictures"), 1);
        gl.glGenVertexArrays(1, &card.array);
        gl.glBindVertexArray(card.array);
        gl.glGenBuffers(1, &card.shapes);
        gl.glBindBuffer(array_buffer, card.shapes);
        const step = @sizeOf(Shape);
        gl.glVertexAttribPointer(0, 4, float, 0, step, @offsetOf(Shape, "rect"));
        gl.glVertexAttribPointer(1, 4, 0x1402, 0, step, @offsetOf(Shape, "clip"));
        gl.glVertexAttribPointer(2, 4, bytes, 1, step, @offsetOf(Shape, "fill"));
        gl.glVertexAttribPointer(3, 4, bytes, 1, step, @offsetOf(Shape, "edge"));
        gl.glVertexAttribPointer(4, 4, bytes, 1, step, @offsetOf(Shape, "low"));
        gl.glVertexAttribPointer(5, 4, bytes, 1, step, @offsetOf(Shape, "ground"));
        gl.glVertexAttribPointer(6, 4, 0x1402, 0, step, @offsetOf(Shape, "own"));
        gl.glVertexAttribPointer(7, 3, float, 0, step, @offsetOf(Shape, "radius"));
        gl.glVertexAttribIPointer(8, 1, bytes, step, @offsetOf(Shape, "kind"));
        for (0..9) |i| {
            gl.glEnableVertexAttribArray(@intCast(i));
            gl.glVertexAttribDivisor(@intCast(i), 1);
        }
        gl.glEnable(0x0BE2); // blending: what is there stays by what the shader's second colour leaves of it
        gl.glBlendFunc(1, 0x88FA);
        gl.glEnable(0x0C11); // scissor
        gl.glPixelStorei(0x0CF5, 1); // rows lie close together
        gl.glPixelStorei(0x0D05, 1);
        try card.settled();
    }

    /// What the compiler said, if it said something.
    var complaint: [1024]u8 = undefined;

    const array_buffer = 0x8892;
    const texture_array = 0x8C1A;
    const framebuffer = 0x8D40;
    const read_from = 0x8CA8;
    const renderbuffer = 0x8D41;
    const float = 0x1406;
    const bytes = 0x1401;

    /// Whether the card still stands and took what it was given.
    fn settled(card: *Card) Error!void {
        if (card.lost or card.extra.glGetGraphicsResetStatusEXT() != 0) {
            card.lost = true;
            return error.Lost;
        }
        var bad = false;
        // Bounded: a lost context may say "error" for ever.
        for (0..16) |_| {
            const e = card.gl.glGetError();
            if (e == 0) break;
            bad = true;
        }
        if (bad) return error.NoMemory;
    }

    /// Makes a window's picture, clear all over, in one of the layouts whose bit is set in `mask` (`layouts`).
    /// `NoMemory` too when none of them will do.
    pub fn makeSheet(card: *Card, width: u32, height: u32, mask: u64) Error!Sheet {
        if (width == 0 or height == 0 or width > Limits.window or height > Limits.window) return error.NoMemory;
        var wanted: [max_layouts]u64 = undefined;
        var count: usize = 0;
        for (card.layouts(), 0..) |layout, i| if (mask >> @intCast(i) & 1 != 0) {
            wanted[count] = layout;
            count += 1;
        };
        if (count == 0) return error.NoMemory;
        const for_drawing = 1 << 2;
        const bo = card.gbm.gbm_bo_create_with_modifiers2(card.maker, width, height, argb8888, &wanted, @intCast(count), for_drawing) orelse return error.NoMemory;
        // The image below keeps the memory.
        defer card.gbm.gbm_bo_destroy(bo);
        const layout = card.gbm.gbm_bo_get_modifier(bo);
        if (card.gbm.gbm_bo_get_plane_count(bo) != 1) return error.NoMemory;
        const file = card.gbm.gbm_bo_get_fd(bo);
        if (file < 0) return error.NoMemory;
        var s = card.adopt(width, height, .{
            .file = file,
            .stride = card.gbm.gbm_bo_get_stride(bo),
            .offset = card.gbm.gbm_bo_get_offset(bo, 0),
            .layout = layout,
        }) catch |err| {
            os.sys.close(file);
            return err;
        };
        errdefer card.dropSheet(&s);
        card.gl.glBindFramebuffer(framebuffer, s.buffer);
        try card.clear(width, height);
        return s;
    }

    /// Makes a sheet of memory that lies as `handed` says. The painter does it with its own; a test with what it was
    /// handed. Never do it with a file from an app. The sheet owns the file; after an error it is still the caller's.
    pub fn adopt(card: *Card, width: u32, height: u32, handed: Handed) Error!Sheet {
        const image = card.egl.eglCreateImage(card.display, null, 0x3270, null, &.{
            0x3057, width, 0x3056, height, 0x3271, argb8888, // size, format
            0x3272, handed.file, 0x3273, handed.offset, 0x3274, handed.stride, // file, offset, bytes a row
            0x3443, @as(u32, @truncate(handed.layout)), 0x3444, @as(u32, @intCast(handed.layout >> 32)), // layout
            0x3038,
        }) orelse return error.NoMemory;
        defer _ = card.egl.eglDestroyImage(card.display, image);
        const gl = card.gl;
        var r: u32 = 0;
        gl.glGenRenderbuffers(1, &r);
        errdefer gl.glDeleteRenderbuffers(1, &r);
        gl.glBindRenderbuffer(renderbuffer, r);
        card.extra.glEGLImageTargetRenderbufferStorageOES(renderbuffer, image);
        var f: u32 = 0;
        gl.glGenFramebuffers(1, &f);
        errdefer gl.glDeleteFramebuffers(1, &f);
        gl.glBindFramebuffer(framebuffer, f);
        gl.glFramebufferRenderbuffer(framebuffer, 0x8CE0, renderbuffer, r);
        if (gl.glCheckFramebufferStatus(framebuffer) != 0x8CD5) return error.NoMemory;
        try card.settled();
        return .{ .pixels = r, .buffer = f, .width = width, .height = height, .handed = handed };
    }

    /// Clears what the bound framebuffer has: old memory may hold another program's pixels.
    fn clear(card: *Card, width: u32, height: u32) Error!void {
        const gl = card.gl;
        if (gl.glCheckFramebufferStatus(framebuffer) != 0x8CD5) return error.NoMemory;
        gl.glScissor(0, 0, @intCast(width), @intCast(height));
        gl.glClearColor(0, 0, 0, 0);
        gl.glClear(0x4000);
        try card.settled();
    }

    /// Gives a window's picture back. Who was handed its file keeps the memory for as long as they hold on to it.
    pub fn dropSheet(card: *Card, s: *Sheet) void {
        card.gl.glDeleteFramebuffers(1, &s.buffer);
        card.gl.glDeleteRenderbuffers(1, &s.pixels);
        s.closeFile();
        s.* = undefined;
    }

    /// Makes room for an app's letters. Its pictures have none yet (`grow`).
    pub fn makeGuest(card: *Card) Error!Guest {
        return .{ .letters = try card.atlases(letters_at, 0x8229, 1, 0, 0) };
    }

    /// Makes `pages` pages for an app's pictures, and keeps what is on those it has.
    pub fn grow(card: *Card, g: *Guest, pages: u32) Error!void {
        std.debug.assert(pages > g.pages and pages <= Limits.pages);
        const new = try card.atlases(pictures_at, 0x8058, pages, g.pictures, g.pages);
        card.dropPictures(g);
        g.pictures = new;
        g.pages = pages;
    }

    /// Gives back what an app's pictures lie on.
    pub fn dropPictures(card: *Card, g: *Guest) void {
        if (g.pictures != 0) card.gl.glDeleteTextures(1, &g.pictures);
        g.pictures = 0;
        g.pages = 0;
    }

    /// Where the program looks for them: a texture unit each.
    const letters_at = 0x84C0;
    const pictures_at = 0x84C1;

    /// `pages` atlases: the first `kept` as in `old`, the others clear.
    fn atlases(card: *Card, unit: u32, format: u32, pages: u32, old: u32, kept: u32) Error!u32 {
        const gl = card.gl;
        var t: u32 = 0;
        gl.glActiveTexture(unit);
        gl.glGenTextures(1, &t);
        errdefer gl.glDeleteTextures(1, &t);
        gl.glBindTexture(texture_array, t);
        gl.glTexStorage3D(texture_array, 1, format, Limits.atlas, Limits.atlas, @intCast(pages));
        gl.glTexParameteri(texture_array, 0x2801, 0x2600); // nearest: the shader names the very texel
        gl.glTexParameteri(texture_array, 0x2800, 0x2600);
        try card.settled();
        var f: [2]u32 = @splat(0);
        gl.glGenFramebuffers(2, &f[0]);
        defer gl.glDeleteFramebuffers(2, &f[0]);
        gl.glBindFramebuffer(framebuffer, f[0]);
        for (0..pages) |i| {
            const page: c_int = @intCast(i);
            gl.glFramebufferTextureLayer(framebuffer, 0x8CE0, t, 0, page);
            // The gate already keeps a shape to marks that were sent. This is the second lock.
            try card.clear(Limits.atlas, Limits.atlas);
            if (i >= kept) continue;
            // The card copies this by itself. `glCopyTexSubImage` went through the processor with NVIDIA's driver: 3 ms a page.
            gl.glBindFramebuffer(read_from, f[1]);
            gl.glFramebufferTextureLayer(read_from, 0x8CE0, old, 0, page);
            gl.glBlitFramebuffer(0, 0, Limits.atlas, Limits.atlas, 0, 0, Limits.atlas, Limits.atlas, 0x4000, 0x2600);
            gl.glBindFramebuffer(read_from, f[0]);
        }
        try card.settled();
        return t;
    }

    /// Gives an app's textures back.
    pub fn dropGuest(card: *Card, g: *Guest) void {
        card.gl.glDeleteTextures(1, &g.letters);
        card.dropPictures(g);
        g.* = undefined;
    }

    /// Puts a mark's pixels where the gate said (`Gate.admit`), on a page that is there.
    pub fn putMark(card: *Card, g: *Guest, at: gate_mod.Gate.Place, pixels: []const u8) Error!void {
        std.debug.assert(pixels.len == @as(usize, at.width) * at.height * @as(usize, if (at.picture) 4 else 1));
        std.debug.assert(at.page < @as(u32, if (at.picture) g.pages else 1));
        const gl = card.gl;
        gl.glActiveTexture(if (at.picture) pictures_at else letters_at);
        gl.glBindTexture(texture_array, if (at.picture) g.pictures else g.letters);
        gl.glTexSubImage3D(texture_array, 0, at.x, at.y, at.page, at.width, at.height, 1, if (at.picture) 0x1908 else 0x1903, bytes, pixels.ptr);
    }

    /// Paints `shapes`, which a gate has passed for this window and this app, over `base` inside `area`. Returns
    /// a file that turns readable when the card is done; close it.
    pub fn paint(card: *Card, s: *const Sheet, g: *const Guest, shapes: []const Shape, area: draw.DeviceRect, base: shape_mod.Base) Error!os.sys.fd_t {
        const gl = card.gl;
        const inside = area.meet(.whole(s.width, s.height));
        gl.glBindFramebuffer(framebuffer, s.buffer);
        gl.glViewport(0, 0, @intCast(s.width), @intCast(s.height));
        gl.glUniform2f(card.size_at, @floatFromInt(s.width), @floatFromInt(s.height));
        gl.glUniform2f(card.tone_at, part(base.light), part(base.dark));
        if (!inside.isEmpty()) {
            gl.glScissor(inside.x0, inside.y0, @intCast(inside.width()), @intCast(inside.height()));
            const under = base.color;
            gl.glClearColor(part(under[0]), part(under[1]), part(under[2]), part(under[3]));
            gl.glClear(0x4000);
            if (shapes.len > 0) {
                const data = std.mem.sliceAsBytes(shapes);
                // New memory each time: the card may still read the last frame's.
                if (data.len > card.room) card.room = @max(data.len * 2, 64 * 1024);
                gl.glBufferData(array_buffer, @intCast(card.room), null, 0x88E0);
                gl.glBufferSubData(array_buffer, 0, @intCast(data.len), data.ptr);
                gl.glActiveTexture(letters_at);
                gl.glBindTexture(texture_array, g.letters);
                gl.glActiveTexture(pictures_at);
                gl.glBindTexture(texture_array, g.pictures);
                const strip = 5;
                gl.glDrawArraysInstanced(strip, 0, 4, @intCast(shapes.len));
            }
        }
        const native_fence = 0x3144;
        const sync = card.extra.eglCreateSyncKHR(card.display, native_fence, null) orelse return error.Lost;
        defer _ = card.extra.eglDestroySyncKHR(card.display, sync);
        gl.glFlush();
        const fd = card.extra.eglDupNativeFenceFDANDROID(card.display, sync);
        errdefer if (fd >= 0) os.sys.close(fd);
        try card.settled();
        // Whether the driver did that isn't written anywhere.
        if (fd >= 0) _ = os.sys.linux.fcntl(fd, os.sys.linux.F.SETFD, os.sys.linux.FD_CLOEXEC);
        return if (fd >= 0) fd else error.Lost;
    }

    fn part(byte: u8) f32 {
        return @as(f32, @floatFromInt(byte)) / 255;
    }

    /// Copies a window's picture out as `0xAARRGGBB`, waiting for the card: for tests and screenshots.
    pub fn read(card: *Card, s: *const Sheet, out: []u32) Error!void {
        std.debug.assert(out.len == @as(usize, s.width) * s.height);
        card.gl.glBindFramebuffer(framebuffer, s.buffer);
        card.gl.glReadPixels(0, 0, @intCast(s.width), @intCast(s.height), 0x1908, bytes, out.ptr);
        for (out) |*v| v.* = (v.* & 0xff00ff00) | ((v.* & 0xff) << 16) | ((v.* >> 16) & 0xff);
        try card.settled();
    }
};

/// Where a picture's memory is, in the words of `zwp_linux_dmabuf_v1`: ARGB8888, premultiplied, one plane.
pub const Handed = struct {
    /// The dmabuf.
    file: os.sys.fd_t,
    /// Bytes from the file's start.
    offset: u32,
    /// Bytes a row.
    stride: u32,
    /// The format modifier.
    layout: u64,
};
