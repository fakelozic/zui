//! EGL, OpenGL ES 3 and GBM, loaded when first asked for: only what `Card` calls. The libraries bring the maker's driver
//! into the process, tens of megabytes of it, so nothing else may open them.

const os = @import("os");

/// EGL's and GL's own names for a few types.
pub const Handle = ?*anyopaque;

/// libEGL.
pub const Egl = os.Library(struct {
    eglGetPlatformDisplay: *const fn (platform: u32, native: Handle, attributes: ?[*]const isize) callconv(.c) Handle,
    eglInitialize: *const fn (Handle, major: ?*c_int, minor: ?*c_int) callconv(.c) u32,
    eglTerminate: *const fn (Handle) callconv(.c) u32,
    eglBindAPI: *const fn (api: u32) callconv(.c) u32,
    eglCreateContext: *const fn (Handle, config: Handle, share: Handle, attributes: [*]const c_int) callconv(.c) Handle,
    eglDestroyContext: *const fn (Handle, context: Handle) callconv(.c) u32,
    eglMakeCurrent: *const fn (Handle, draw: Handle, read: Handle, context: Handle) callconv(.c) u32,
    eglQueryString: *const fn (Handle, name: c_int) callconv(.c) ?[*:0]const u8,
    eglCreateImage: *const fn (Handle, context: Handle, target: u32, buffer: Handle, attributes: [*]const isize) callconv(.c) Handle,
    eglDestroyImage: *const fn (Handle, image: Handle) callconv(.c) u32,
    eglGetProcAddress: *const fn (name: [*:0]const u8) callconv(.c) ?*const anyopaque,
}, "libEGL.so.1");

/// libGLESv2, which has GL ES 3 too.
pub const Gles = os.Library(struct {
    glGetString: *const fn (name: u32) callconv(.c) ?[*:0]const u8,
    glGetError: *const fn () callconv(.c) u32,
    glCreateShader: *const fn (kind: u32) callconv(.c) u32,
    glShaderSource: *const fn (u32, count: c_int, text: *const [*:0]const u8, len: ?*const c_int) callconv(.c) void,
    glCompileShader: *const fn (u32) callconv(.c) void,
    glDeleteShader: *const fn (u32) callconv(.c) void,
    glGetShaderiv: *const fn (u32, name: u32, out: *c_int) callconv(.c) void,
    glGetShaderInfoLog: *const fn (u32, room: c_int, len: *c_int, out: [*]u8) callconv(.c) void,
    glCreateProgram: *const fn () callconv(.c) u32,
    glAttachShader: *const fn (program: u32, shader: u32) callconv(.c) void,
    glLinkProgram: *const fn (u32) callconv(.c) void,
    glGetProgramiv: *const fn (u32, name: u32, out: *c_int) callconv(.c) void,
    glDeleteProgram: *const fn (u32) callconv(.c) void,
    glUseProgram: *const fn (u32) callconv(.c) void,
    glGetUniformLocation: *const fn (u32, name: [*:0]const u8) callconv(.c) c_int,
    glUniform1i: *const fn (c_int, c_int) callconv(.c) void,
    glUniform2f: *const fn (c_int, f32, f32) callconv(.c) void,
    glGenVertexArrays: *const fn (c_int, *u32) callconv(.c) void,
    glBindVertexArray: *const fn (u32) callconv(.c) void,
    glDeleteVertexArrays: *const fn (c_int, *const u32) callconv(.c) void,
    glGenBuffers: *const fn (c_int, *u32) callconv(.c) void,
    glBindBuffer: *const fn (target: u32, u32) callconv(.c) void,
    glBufferData: *const fn (target: u32, size: isize, data: ?*const anyopaque, usage: u32) callconv(.c) void,
    glBufferSubData: *const fn (target: u32, at: isize, size: isize, data: *const anyopaque) callconv(.c) void,
    glDeleteBuffers: *const fn (c_int, *const u32) callconv(.c) void,
    glEnableVertexAttribArray: *const fn (u32) callconv(.c) void,
    glVertexAttribPointer: *const fn (u32, count: c_int, kind: u32, normalised: u8, stride: c_int, at: usize) callconv(.c) void,
    glVertexAttribIPointer: *const fn (u32, count: c_int, kind: u32, stride: c_int, at: usize) callconv(.c) void,
    glVertexAttribDivisor: *const fn (u32, u32) callconv(.c) void,
    glDrawArraysInstanced: *const fn (mode: u32, first: c_int, count: c_int, instances: c_int) callconv(.c) void,
    glGenTextures: *const fn (c_int, *u32) callconv(.c) void,
    glBindTexture: *const fn (target: u32, u32) callconv(.c) void,
    glActiveTexture: *const fn (u32) callconv(.c) void,
    glTexStorage3D: *const fn (target: u32, levels: c_int, format: u32, c_int, c_int, layers: c_int) callconv(.c) void,
    glTexSubImage3D: *const fn (target: u32, level: c_int, x: c_int, y: c_int, layer: c_int, w: c_int, h: c_int, layers: c_int, format: u32, kind: u32, data: *const anyopaque) callconv(.c) void,
    glBlitFramebuffer: *const fn (x0: c_int, y0: c_int, x1: c_int, y1: c_int, to_x0: c_int, to_y0: c_int, to_x1: c_int, to_y1: c_int, mask: u32, filter: u32) callconv(.c) void,
    glTexParameteri: *const fn (target: u32, name: u32, value: c_int) callconv(.c) void,
    glDeleteTextures: *const fn (c_int, *const u32) callconv(.c) void,
    glPixelStorei: *const fn (name: u32, value: c_int) callconv(.c) void,
    glGenFramebuffers: *const fn (c_int, *u32) callconv(.c) void,
    glBindFramebuffer: *const fn (target: u32, u32) callconv(.c) void,
    glFramebufferTextureLayer: *const fn (target: u32, attachment: u32, texture: u32, level: c_int, layer: c_int) callconv(.c) void,
    glGenRenderbuffers: *const fn (c_int, *u32) callconv(.c) void,
    glBindRenderbuffer: *const fn (target: u32, u32) callconv(.c) void,
    glFramebufferRenderbuffer: *const fn (target: u32, attachment: u32, kind: u32, u32) callconv(.c) void,
    glDeleteRenderbuffers: *const fn (c_int, *const u32) callconv(.c) void,
    glCheckFramebufferStatus: *const fn (target: u32) callconv(.c) u32,
    glDeleteFramebuffers: *const fn (c_int, *const u32) callconv(.c) void,
    glViewport: *const fn (c_int, c_int, c_int, c_int) callconv(.c) void,
    glScissor: *const fn (c_int, c_int, c_int, c_int) callconv(.c) void,
    glEnable: *const fn (u32) callconv(.c) void,
    glBlendFunc: *const fn (u32, u32) callconv(.c) void,
    glClearColor: *const fn (f32, f32, f32, f32) callconv(.c) void,
    glClear: *const fn (u32) callconv(.c) void,
    glReadPixels: *const fn (c_int, c_int, c_int, c_int, format: u32, kind: u32, out: *anyopaque) callconv(.c) void,
    glFlush: *const fn () callconv(.c) void,
}, "libGLESv2.so.2");

/// libgbm, which gives out memory that other processes can show.
pub const Gbm = os.Library(struct {
    gbm_create_device: *const fn (file: c_int) callconv(.c) Handle,
    gbm_device_destroy: *const fn (Handle) callconv(.c) void,
    gbm_device_get_format_modifier_plane_count: *const fn (Handle, format: u32, layout: u64) callconv(.c) c_int,
    gbm_bo_create_with_modifiers2: *const fn (Handle, width: u32, height: u32, format: u32, layouts: [*]const u64, count: c_uint, use: u32) callconv(.c) Handle,
    gbm_bo_destroy: *const fn (Handle) callconv(.c) void,
    gbm_bo_get_fd: *const fn (Handle) callconv(.c) c_int,
    gbm_bo_get_stride: *const fn (Handle) callconv(.c) u32,
    gbm_bo_get_offset: *const fn (Handle, plane: c_int) callconv(.c) u32,
    gbm_bo_get_modifier: *const fn (Handle) callconv(.c) u64,
    gbm_bo_get_plane_count: *const fn (Handle) callconv(.c) c_int,
}, "libgbm.so.1");

/// `eglCreateSyncKHR` and the rest: extensions, asked of `eglGetProcAddress`.
pub const Extra = struct {
    eglCreateSyncKHR: *const fn (Handle, kind: u32, attributes: ?[*]const c_int) callconv(.c) Handle,
    eglDestroySyncKHR: *const fn (Handle, sync: Handle) callconv(.c) u32,
    eglDupNativeFenceFDANDROID: *const fn (Handle, sync: Handle) callconv(.c) c_int,
    eglQueryDmaBufModifiersEXT: *const fn (Handle, format: c_int, room: c_int, layouts: [*]u64, only_to_read: [*]u32, found: *c_int) callconv(.c) u32,
    glEGLImageTargetRenderbufferStorageOES: *const fn (target: u32, image: Handle) callconv(.c) void,
    glGetGraphicsResetStatusEXT: *const fn () callconv(.c) u32,
};
