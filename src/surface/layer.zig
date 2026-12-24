//! Layer surfaces (`wlr-layer-shell`): panels, wallpapers, overlays, notifications, and lull's
//! invisible "catcher". A layer surface sits on one output, in one of four layers, anchored to
//! its edges, and gets its size from the compositor's configure.
//!
//! - `LayerSurface`: one layer surface: layer, anchors, margins, exclusive zone, keyboard focus,
//!   input region, the size from each configure, and `closed`.
//! - `Set`: one layer surface per output (every output, or only the one with a given name), that
//!   follows hot-plug: an output that comes gets one, an output that goes takes its one with it.
//! - `Catcher`: a transparent surface over a whole output that only takes input, where the app
//!   says (lull's glass catches drags only where its pill is; ryos's launcher catches every click
//!   outside it, to close).
//!
//! Merged from lull's glass (`timer/glass.zig`) and ryos's shell (`shell.zig`). Kept from each:
//! - lull: the "dock" namespace so KWin's Show Desktop keeps the surface (an app's choice of
//!   `namespace`; see docs/compositors.md); an empty input region so clicks pass through; an
//!   exclusive zone of -1 for overlays; a configure's size checked before use (a size of 0 with
//!   none asked for, or one past `surface.max_side`, is acked and otherwise ignored: the surface
//!   waits for a real one); the output a surface lands on learned from `wl_surface.enter`; an
//!   output that goes takes its surface with it; `closed` drops the surface, and it comes back
//!   no sooner than `come_back_ns` (lull's `come_back`: a compositor that closes surfaces on an
//!   output it is about to remove would otherwise get one made again at once); the catcher: one
//!   see-through pixel stretched by a viewport over the whole output (a full-size buffer costs 8
//!   MB at 1080p), catching nothing until it is told where, attached once and committed bare
//!   after that.
//! - ryos: every configure is answered with a commit, even one that keeps the size (a pop-up
//!   moved by its margins still needs one; one that changes nothing gets a bare commit at once);
//!   a size of 0 on an axis needs anchors on both of its edges (checked here, so the app gets
//!   `error.BadSize` instead of a protocol error that ends the connection; checked as the
//!   protocol does, on the pair the commit sends, so a top bar can become a left bar whichever
//!   setter runs first); re-placing a surface that is already up (size and margins, then a commit);
//!   the catcher anchored to every edge with no size of its own; `exclusive` keyboard focus for
//!   pop-ups on Hyprland (an `on_demand` one loses focus at once there).
//! - New here: `on_demand` refused with `error.Unsupported` on a layer shell older than version 4
//!   (it would be a protocol error); `set_layer` likewise before version 2 (the generated request
//!   checks); the catcher without a viewporter falls back to a full-size buffer it never writes
//!   (memfd pages it never touches stay zero, so transparent; they take memory only once the
//!   compositor reads them); a `Set` keeps its own copies of the namespace, the input region and the output name, since it makes surfaces
//!   long after `init` (hot-plug, coming back).

const std = @import("std");
const wl = @import("wl");
const shm = @import("shm.zig");
const surface_mod = @import("surface.zig");
const display_mod = @import("display.zig");

const os = @import("os");

const p = wl.protocol;
const Display = display_mod.Display;
const Output = display_mod.Output;
const Surface = surface_mod.Surface;
const Event = surface_mod.Event;
const Frame = surface_mod.Frame;

/// What making or changing a layer surface can fail with.
pub const Error = surface_mod.Error || error{
    /// The compositor has no `zwlr_layer_shell_v1` (Mutter).
    NoLayerShell,
    /// Every slot of a `Set` is in use, or a `Set`'s input region has more than
    /// `max_input_rects` rectangles.
    TooMany,
    /// A `Set`'s namespace or output name is longer than it keeps (`max_name`).
    NameTooLong,
};

/// How long a `Set` waits before it puts a surface back on an output whose surface the
/// compositor closed (lull's glass: `come_back`, one second). A compositor that removes an
/// output may close its surfaces first; coming back at once would make one on an output that is
/// going away.
pub const come_back_ns: u64 = std.time.ns_per_s;

/// The longest namespace and output name a `Set` keeps.
pub const max_name = 64;

/// The most rectangles a `Set`'s input region keeps.
pub const max_input_rects = 16;

/// The four layers, bottom-most first. Normal windows sit between `bottom` and `top`.
pub const Layer = enum(u32) {
    /// Below everything: a wallpaper.
    background = 0,
    /// Below windows: desktop widgets.
    bottom = 1,
    /// Above windows: a panel.
    top = 2,
    /// Above everything, full-screen windows too: an overlay, a notification, a catcher.
    overlay = 3,
};

/// The output edges a surface is anchored to. Two opposite edges stretch it across.
pub const Anchor = struct {
    /// The top edge.
    top: bool = false,
    /// The bottom edge.
    bottom: bool = false,
    /// The left edge.
    left: bool = false,
    /// The right edge.
    right: bool = false,

    /// Every edge: the whole output.
    pub const all: Anchor = .{ .top = true, .bottom = true, .left = true, .right = true };

    /// The protocol's bit mask.
    pub fn bits(a: Anchor) u32 {
        const A = p.zwlr_layer_surface_v1.Anchor;
        var out: u32 = 0;
        if (a.top) out |= A.top;
        if (a.bottom) out |= A.bottom;
        if (a.left) out |= A.left;
        if (a.right) out |= A.right;
        return out;
    }
};

/// The distance from each anchored edge, in logical pixels. Edges not anchored ignore theirs.
pub const Margin = struct {
    /// From the top edge.
    top: i32 = 0,
    /// From the right edge.
    right: i32 = 0,
    /// From the bottom edge.
    bottom: i32 = 0,
    /// From the left edge.
    left: i32 = 0,
};

/// Who gets keyboard focus.
pub const Keyboard = enum(u32) {
    /// Never this surface (the default).
    none = 0,
    /// Always this surface while it is in the top or overlay layer: a password prompt, a launcher.
    exclusive = 1,
    /// Focused and unfocused like a window (layer shell version 4). Hyprland takes it away at
    /// once; see docs/compositors.md.
    on_demand = 2,
};

/// How a layer surface starts.
pub const Options = struct {
    /// Which layer.
    layer: Layer = .top,
    /// What the surface is for ("panel", "notification"). Compositors match rules on it; KWin
    /// keeps "dock" surfaces up during Show Desktop and hides the rest.
    namespace: []const u8 = "",
    /// The `wl_output` to put it on (`Output.id`), or 0 to let the compositor pick (usually the
    /// one last used).
    output: u32 = 0,
    /// The logical size. 0 on an axis takes the compositor's, and then needs anchors on both
    /// edges of that axis.
    size: [2]u32 = .{ 0, 0 },
    /// The edges it is anchored to; none centres it.
    anchor: Anchor = .{},
    /// The distance from each anchored edge.
    margin: Margin = .{},
    /// Positive: keep this much of the anchored edge clear of windows (a panel). 0: move to keep
    /// clear of other surfaces' zones. -1: stay put, over other zones (an overlay, a wallpaper).
    exclusive_zone: i32 = 0,
    /// Keyboard focus.
    keyboard: Keyboard = .none,
    /// The input region (logical surface pixels): null takes input everywhere; an empty slice
    /// takes none, so every click goes to what is below.
    input: ?[]const [4]i32 = null,
    /// Pixels, buffers and scale.
    surface: surface_mod.Options = .{},
};

/// `error.BadSize` when a size of 0 on an axis isn't anchored on both edges of it (the
/// compositor would end the connection with a protocol error).
pub fn checkSize(size: [2]u32, anchor: Anchor) Error!void {
    if (size[0] == 0 and !(anchor.left and anchor.right)) return error.BadSize;
    if (size[1] == 0 and !(anchor.top and anchor.bottom)) return error.BadSize;
    if (size[0] > std.math.maxInt(i32) or size[1] > std.math.maxInt(i32)) return error.BadSize;
}

/// One layer surface. Make it in place with `init` and don't move it.
pub const LayerSurface = struct {
    /// The `wl_surface` part: buffers, scale, frames.
    surface: Surface,
    /// The `zwlr_layer_surface_v1`.
    role: u32 = 0,
    /// The `wl_output` it was put on, or 0 when the compositor picked.
    output: u32 = 0,
    /// The output it is shown on, from `wl_surface.enter` (useful when the compositor picked); 0
    /// until known.
    entered: u32 = 0,
    /// The compositor took it away for good (`closed`): destroy it, and make a new one to come
    /// back.
    closed: bool = false,
    /// The size last sent (0 on an axis: the compositor's).
    requested: [2]u32,
    /// The anchors last sent.
    anchor: Anchor,
    /// A size set with `setSize` and not yet sent (see `apply`).
    next_size: ?[2]u32 = null,
    /// Anchors set with `setAnchor` and not yet sent (see `apply`).
    next_anchor: ?Anchor = null,
    /// The margins last set.
    margin: Margin,
    /// The exclusive zone last set.
    exclusive_zone: i32,
    /// The keyboard focus last set.
    keyboard: Keyboard,
    /// The layer last set.
    layer: Layer,

    /// Makes the layer surface, sets it up and commits it without a buffer; the compositor
    /// answers with the first configure. Nothing shows until the first `present`.
    pub fn init(l: *LayerSurface, d: *Display, options: Options) Error!void {
        if (d.layer_shell == 0) return error.NoLayerShell;
        try checkSize(options.size, options.anchor);
        const c = &d.conn;
        if (options.keyboard == .on_demand and c.version(d.layer_shell) < 4) return error.Unsupported;
        l.* = .{
            .surface = undefined,
            .output = options.output,
            .requested = options.size,
            .anchor = options.anchor,
            .margin = options.margin,
            .exclusive_zone = options.exclusive_zone,
            .keyboard = options.keyboard,
            .layer = options.layer,
        };
        try l.surface.init(d, options.surface);
        // The role goes before the wl_surface (`deinit` does both, in that order).
        errdefer l.deinit();
        const ls = p.zwlr_layer_surface_v1;
        l.role = try p.zwlr_layer_shell_v1.get_layer_surface(c, d.layer_shell, l.surface.id, options.output, @backingInt(options.layer), options.namespace);
        try ls.set_size(c, l.role, options.size[0], options.size[1]);
        try ls.set_anchor(c, l.role, options.anchor.bits());
        const m = options.margin;
        try ls.set_margin(c, l.role, m.top, m.right, m.bottom, m.left);
        try ls.set_exclusive_zone(c, l.role, options.exclusive_zone);
        try ls.set_keyboard_interactivity(c, l.role, @backingInt(options.keyboard));
        if (options.input) |rects| try l.surface.setInputRegion(rects);
        // The first commit has no buffer: the compositor answers with the first configure.
        try p.wl_surface.commit(c, l.surface.id);
    }

    /// Destroys it. Its last frame leaves the screen at once.
    pub fn deinit(l: *LayerSurface) void {
        const c = &l.surface.display.conn;
        if (l.role != 0) p.zwlr_layer_surface_v1.destroy(c, l.role) catch {};
        l.role = 0;
        l.surface.deinit();
    }

    /// Takes this surface's messages: its configures (acked here; the size is taken, and a
    /// configure that changes nothing is answered at once with a bare commit), `closed`, which
    /// output it entered, then the `Surface`'s own. Null for anything else, and for a configure
    /// whose size can't be used (lull's glass): 0 with no size asked for and none yet, or past
    /// `surface.max_side`. Such a configure is acked, and the surface keeps its size, or stays
    /// unconfigured until a real one comes.
    pub fn handle(l: *LayerSurface, m: wl.Message) Error!?Event {
        const c = &l.surface.display.conn;
        if (l.role != 0 and m.id == l.role and m.is(p.zwlr_layer_surface_v1)) {
            switch (try m.decode(p.zwlr_layer_surface_v1)) {
                .configure => |e| {
                    try p.zwlr_layer_surface_v1.ack_configure(c, l.role, e.serial);
                    if (l.closed) return null;
                    const given = [2]u32{ pick(e.width, l.requested[0], l.surface.size[0]), pick(e.height, l.requested[1], l.surface.size[1]) };
                    if (!surface_mod.usable(given)) return null;
                    l.surface.configure(given[0], given[1]);
                    try l.surface.answer();
                    return .configure;
                },
                .closed => {
                    if (l.closed) return null;
                    l.closed = true;
                    return .closed;
                },
            }
        }
        if (l.surface.id != 0 and m.id == l.surface.id and m.is(p.wl_surface)) {
            switch (try m.decode(p.wl_surface)) {
                // Taken note of, then passed on: the surface's scale may follow its outputs.
                .enter => |e| l.entered = e.output,
                .leave => |e| if (l.entered == e.output) {
                    l.entered = 0;
                },
                else => {},
            }
        }
        // Gone, perhaps without a `leave`: its id may be another output's next.
        if (l.entered != 0 and m.id == l.surface.display.globals.registry and l.surface.display.output(l.entered) == null) l.entered = 0;
        return l.surface.handle(m);
    }

    /// The size a configure gives on one axis: its own when not 0, else the size asked for, else
    /// the current one (0 before the first configure: see `handle`).
    fn pick(given: u32, asked: u32, current: u32) u32 {
        if (given > 0) return given;
        if (asked > 0) return asked;
        return current;
    }

    /// The logical size from the last configure; 0 until the first.
    pub fn size(l: *const LayerSurface) [2]u32 {
        return l.surface.size;
    }

    /// Whether it is on output `id`: put there, or (when the compositor picked) entered.
    pub fn isOn(l: *const LayerSurface, id: u32) bool {
        return id != 0 and (l.output == id or (l.output == 0 and l.entered == id));
    }

    /// Whether drawing a frame now would be shown (see `Surface.wantsFrame`). Never once closed.
    pub fn wantsFrame(l: *const LayerSurface) bool {
        return !l.closed and l.surface.wantsFrame();
    }

    /// A buffer to draw the next frame into (see `Surface.begin`); null once closed.
    pub fn begin(l: *LayerSurface) Error!?Frame {
        if (l.closed) return null;
        return l.surface.begin();
    }

    /// Shows a frame from `begin`, with any settings changed since the last commit (a staged
    /// size and anchors too: `error.BadSize` as `apply`, and nothing is shown).
    pub fn present(l: *LayerSurface, f: *const Frame) Error!void {
        if (l.closed) return;
        try l.sendPlacement();
        try l.surface.present(f);
    }

    /// Commits changed settings without a new frame (moving a surface that is already up). A
    /// staged size and anchors are checked together first, as the compositor checks them at the
    /// commit: `error.BadSize` when a size of 0 isn't anchored on both edges of its axis. Then
    /// nothing is sent, the staged pair is dropped, and the surface keeps its last good size and
    /// anchors. A new size brings a configure, and the frame that answers it.
    pub fn apply(l: *LayerSurface) Error!void {
        if (l.closed) return;
        try l.sendPlacement();
        try l.surface.commit(false);
    }

    /// Sends a staged size and anchors, checked as a pair (see `apply`).
    fn sendPlacement(l: *LayerSurface) Error!void {
        if (l.next_size == null and l.next_anchor == null) return;
        const want = l.next_size orelse l.requested;
        const anchor = l.next_anchor orelse l.anchor;
        l.next_size = null;
        l.next_anchor = null;
        try checkSize(want, anchor);
        const c = &l.surface.display.conn;
        if (want[0] != l.requested[0] or want[1] != l.requested[1]) try p.zwlr_layer_surface_v1.set_size(c, l.role, want[0], want[1]);
        l.requested = want;
        if (anchor.bits() != l.anchor.bits()) try p.zwlr_layer_surface_v1.set_anchor(c, l.role, anchor.bits());
        l.anchor = anchor;
    }

    /// Stages a new size (0 on an axis: the compositor's; see `Options.size`). Sent, with the
    /// anchors, by the next `apply` or `present`, which check the pair; the compositor answers
    /// with a configure. `error.BadSize` here only for a size past `i32`.
    pub fn setSize(l: *LayerSurface, new: [2]u32) Error!void {
        if (new[0] > std.math.maxInt(i32) or new[1] > std.math.maxInt(i32)) return error.BadSize;
        l.next_size = new;
    }

    /// Stages new anchors. Sent, with the size, by the next `apply` or `present`, which check
    /// the pair; so the two can be changed in either order (a top bar `{0, 32}` into a left bar
    /// `{32, 0}`). Never fails; the error union keeps it in step with the other setters.
    pub fn setAnchor(l: *LayerSurface, anchor: Anchor) Error!void {
        l.next_anchor = anchor;
    }

    /// Sets the margins (lull's glass is placed by its top and left margins). Applies at the next
    /// commit.
    pub fn setMargin(l: *LayerSurface, margin: Margin) Error!void {
        try p.zwlr_layer_surface_v1.set_margin(&l.surface.display.conn, l.role, margin.top, margin.right, margin.bottom, margin.left);
        l.margin = margin;
    }

    /// Sets the exclusive zone (see `Options.exclusive_zone`). Applies at the next commit.
    pub fn setExclusiveZone(l: *LayerSurface, zone: i32) Error!void {
        try p.zwlr_layer_surface_v1.set_exclusive_zone(&l.surface.display.conn, l.role, zone);
        l.exclusive_zone = zone;
    }

    /// Sets keyboard focus. `on_demand` needs layer shell version 4 (`error.Unsupported`).
    /// Applies at the next commit.
    pub fn setKeyboard(l: *LayerSurface, keyboard: Keyboard) Error!void {
        const d = l.surface.display;
        if (keyboard == .on_demand and d.conn.version(d.layer_shell) < 4) return error.Unsupported;
        try p.zwlr_layer_surface_v1.set_keyboard_interactivity(&d.conn, l.role, @backingInt(keyboard));
        l.keyboard = keyboard;
    }

    /// Moves it to another layer (layer shell version 2, else `error.Unsupported`). Applies at
    /// the next commit.
    pub fn setLayer(l: *LayerSurface, layer: Layer) Error!void {
        try p.zwlr_layer_surface_v1.set_layer(&l.surface.display.conn, l.role, @backingInt(layer));
        l.layer = layer;
    }
};

/// What `Set.handle` tells the app: which slot's surface, on which output, and its event.
pub const SetEvent = struct {
    /// The slot (`Set.get`). On `.closed` the surface is already destroyed and the slot free.
    slot: usize,
    /// The output it was on.
    output: u32,
    /// What happened.
    event: Event,
};

/// What `Set.displayEvent` did.
pub const Change = union(enum) {
    /// A new output got a surface, in this slot.
    added: usize,
    /// An output went, and its surface (in this slot) with it.
    removed: usize,
};

/// One layer surface per output: on every output, or only on the one named `only` (lull's glass
/// stays on the monitor it was left on). It follows outputs that come and go, and outputs whose
/// name arrives late (`output_changed`). Make it in place with `init` and don't move it: its
/// surfaces, and its copies of the namespace, input region and name, live inside it.
pub const Set = struct {
    /// The display.
    display: *Display,
    /// How each surface starts (`output` is set per surface). Its `namespace` and `input` point
    /// at the set's own copies.
    options: Options,
    /// Only on the output with this name ("DP-1"), or on every output when null. Points at the
    /// set's own copy.
    only: ?[]const u8 = null,
    /// The surfaces; `used` says which slots hold one.
    slots: [display_mod.max_outputs]LayerSurface = undefined,
    /// See `slots`.
    used: [display_mod.max_outputs]bool = @splat(false),
    /// Outputs whose surface the compositor closed, and when each may have one again (see
    /// `come_back_ns`); output 0 marks a free entry.
    back: [display_mod.max_outputs]Back = @splat(.{}),
    namespace_buf: [max_name]u8 = undefined,
    only_buf: [max_name]u8 = undefined,
    input_buf: [max_input_rects][4]i32 = undefined,

    /// An output that may have a surface again from `at` (monotonic ns).
    pub const Back = struct {
        /// Its `wl_output`; 0 for a free entry.
        output: u32 = 0,
        /// When.
        at: u64 = 0,
    };

    /// Copies what it keeps (`error.NameTooLong`, or `error.TooMany` for more than
    /// `max_input_rects` input rectangles), then puts a surface on every output that matches
    /// (see `fill`).
    pub fn init(set: *Set, d: *Display, options: Options, only: ?[]const u8) Error!void {
        set.* = .{ .display = d, .options = options };
        if (options.namespace.len > max_name) return error.NameTooLong;
        @memcpy(set.namespace_buf[0..options.namespace.len], options.namespace);
        set.options.namespace = set.namespace_buf[0..options.namespace.len];
        if (options.input) |rects| {
            if (rects.len > max_input_rects) return error.TooMany;
            @memcpy(set.input_buf[0..rects.len], rects);
            set.options.input = set.input_buf[0..rects.len];
        }
        if (only) |name| {
            if (name.len > max_name) return error.NameTooLong;
            @memcpy(set.only_buf[0..name.len], name);
            set.only = set.only_buf[0..name.len];
        }
        errdefer set.deinit();
        _ = try set.fill();
    }

    /// Destroys every surface.
    pub fn deinit(set: *Set) void {
        for (&set.slots, &set.used) |*l, *used| if (used.*) {
            l.deinit();
            used.* = false;
        };
    }

    /// Puts a surface on every matching output that has none: at start, and to come back after
    /// `closed`, once `come_back_ns` has passed (`deadline` says when). Returns how many it made.
    /// Call it from the app's update while `deadline` is set: once that time has passed,
    /// `deadline` keeps returning it until `fill` runs, so a loop that waits on it without
    /// calling `fill` never sleeps.
    pub fn fill(set: *Set) Error!usize {
        return set.fillAt(os.sys.monoNs());
    }

    /// `fill` as at time `now` (monotonic ns), for tests.
    pub fn fillAt(set: *Set, now: u64) Error!usize {
        // Every entry whose time has come goes, even one for an output that is gone or no longer
        // matches: `deadline` reports past times, so one left here would keep the loop awake.
        for (&set.back) |*b| if (b.output != 0 and b.at <= now) {
            b.* = .{};
        };
        var made: usize = 0;
        for (set.display.outputs()) |*o| {
            if (!set.wants(o) or set.on(o.id) != null or set.waiting(o.id, now)) continue;
            _ = try set.add(o.id);
            made += 1;
        }
        return made;
    }

    /// When a closed surface may come back (monotonic ns): pass it to `Loop.wakeAt`, and call
    /// `fill` then. Null when none waits. A time that has already passed is still given (the
    /// loop then doesn't sleep), until `fill` clears it: hiding it would let a loop sleep with no
    /// wake-up when the clock crosses it between the update's `fill` and this call, as
    /// `Surface.deadline` also gives a past time (zui review 2026-12-09).
    pub fn deadline(set: *const Set) ?u64 {
        var first: ?u64 = null;
        for (set.back) |b| {
            if (b.output == 0) continue;
            first = if (first) |f| @min(f, b.at) else b.at;
        }
        return first;
    }

    /// Whether output `id` must still wait before it gets a surface again; forgets it once not.
    fn waiting(set: *Set, id: u32, now: u64) bool {
        for (&set.back) |*b| if (b.output == id) {
            if (now < b.at) return true;
            b.* = .{};
        };
        return false;
    }

    fn remember(set: *Set, id: u32, at: u64) void {
        var free: ?*Back = null;
        for (&set.back) |*b| {
            if (b.output == id) {
                b.at = at;
                return;
            }
            if (b.output == 0 and free == null) free = b;
        }
        // One entry per output the display knows: never full while outputs are forgotten on removal.
        if (free) |b| b.* = .{ .output = id, .at = at };
    }

    fn forget(set: *Set, id: u32) void {
        for (&set.back) |*b| if (b.output == id) {
            b.* = .{};
        };
    }

    fn wants(set: *const Set, o: *const Output) bool {
        const name = set.only orelse return true;
        return std.mem.eql(u8, o.name(), name);
    }

    fn add(set: *Set, output: u32) Error!usize {
        for (&set.used, 0..) |used, i| if (!used) {
            var options = set.options;
            options.output = output;
            try set.slots[i].init(set.display, options);
            set.used[i] = true;
            return i;
        };
        return error.TooMany;
    }

    fn drop(set: *Set, i: usize) void {
        set.slots[i].deinit();
        set.used[i] = false;
    }

    /// The surface in slot `i`, if there is one.
    pub fn get(set: *Set, i: usize) ?*LayerSurface {
        if (i >= set.slots.len or !set.used[i]) return null;
        return &set.slots[i];
    }

    /// The surface on output `id` (`Output.id`), if any.
    pub fn on(set: *Set, id: u32) ?*LayerSurface {
        for (&set.slots, set.used) |*l, used| if (used and l.output == id) return l;
        return null;
    }

    /// How many surfaces there are.
    pub fn count(set: *const Set) usize {
        var n: usize = 0;
        for (set.used) |used| n += @intFromBool(used);
        return n;
    }

    /// Takes a message for any of the surfaces. A surface the compositor closed is destroyed
    /// here and its slot freed; `fill` brings it back after `come_back_ns`. Null for anything
    /// else.
    pub fn handle(set: *Set, m: wl.Message) Error!?SetEvent {
        for (&set.slots, set.used, 0..) |*l, used, i| {
            if (!used) continue;
            const event = try l.handle(m) orelse continue;
            const out: SetEvent = .{ .slot = i, .output = l.output, .event = event };
            if (event == .closed) {
                set.remember(l.output, os.sys.monoNs() + come_back_ns);
                set.drop(i);
            }
            return out;
        }
        return null;
    }

    /// Follows the outputs: pass every event `Display.handle` returns. A new matching output
    /// gets a surface, and so does one whose name arrives later and matches (`output_changed`);
    /// an output that goes takes its surface with it.
    pub fn displayEvent(set: *Set, event: display_mod.Event) Error!?Change {
        switch (event) {
            .output_added, .output_changed => |id| {
                const o = set.display.output(id) orelse return null;
                if (!set.wants(o) or set.on(id) != null or set.waiting(id, os.sys.monoNs())) return null;
                return .{ .added = try set.add(id) };
            },
            .output_removed => |gone| {
                set.forget(gone.id);
                for (&set.slots, set.used, 0..) |*l, used, i| {
                    if (!used or l.output != gone.id) continue;
                    set.drop(i);
                    return .{ .removed = i };
                }
                return null;
            },
            // Bound but not described yet: its name may decide whether it matches.
            .output_bound, .blur => return null,
        }
    }
};

/// How a catcher starts.
pub const CatcherOptions = struct {
    /// Which layer: above the surface it catches for.
    layer: Layer = .overlay,
    /// See `Options.namespace`.
    namespace: []const u8 = "",
    /// The `wl_output`, or 0 for the compositor's choice.
    output: u32 = 0,
    /// Keyboard focus (ryos's launcher catcher takes none; the launcher above it does).
    keyboard: Keyboard = .none,
    /// Where it catches input at first (logical pixels): empty catches nothing (lull: until it
    /// knows where the pill is), null catches everywhere (ryos: any click outside a pop-up).
    region: ?[]const [4]i32 = &.{},
};

/// An invisible surface over a whole output that only takes input, where `setRegion` says. It
/// draws one see-through pixel, stretched over the output by a viewport. Make it in place with
/// `init` and don't move it.
pub const Catcher = struct {
    /// The layer surface: anchored to every edge, exclusive zone -1.
    layer: LayerSurface,
    /// Its own `wp_viewport` when its surface has none (no fractional scaling), else 0.
    viewport: u32 = 0,
    /// Its one buffer: one pixel stretched by a viewport, or without a viewporter a full-size
    /// buffer never written. The surface's own pool stays empty.
    pool: shm.Pool = .{},
    /// The pixel is attached (later commits keep it).
    attached: bool = false,
    /// The size its viewport was last given.
    stretched: [2]u32 = .{ 0, 0 },
    /// Something changed since the last commit (a configure, the region).
    dirty: bool = true,

    /// Makes the catcher and commits it without a buffer.
    pub fn init(k: *Catcher, d: *Display, options: CatcherOptions) Error!void {
        k.* = .{ .layer = undefined };
        try k.layer.init(d, .{
            .layer = options.layer,
            .namespace = options.namespace,
            .output = options.output,
            .anchor = .all,
            .exclusive_zone = -1,
            .keyboard = options.keyboard,
            .input = options.region,
            .surface = .{ .format = .argb8888 },
        });
        errdefer k.layer.deinit();
        if (k.layer.surface.viewport == 0 and d.viewporter != 0) {
            k.viewport = try p.wp_viewporter.get_viewport(&d.conn, d.viewporter, k.layer.surface.id);
        }
    }

    /// Destroys it.
    pub fn deinit(k: *Catcher) void {
        const c = &k.layer.surface.display.conn;
        k.pool.deinit(c);
        if (k.viewport != 0) p.wp_viewport.destroy(c, k.viewport) catch {};
        k.viewport = 0;
        k.layer.deinit();
    }

    /// Takes its messages (see `LayerSurface.handle`).
    pub fn handle(k: *Catcher, m: wl.Message) Error!?Event {
        if (k.pool.handle(m)) return null;
        const event = try k.layer.handle(m) orelse return null;
        // A configure the surface answered itself (nothing changed) needs no commit from here.
        if (event == .configure and k.layer.surface.must_commit) k.dirty = true;
        // Without a viewporter the buffer is sized at the whole scale: a new one is needed.
        if (event == .scale) k.dirty = true;
        return event;
    }

    /// Catches input only in `rects` (logical pixels of the output): empty catches nothing, null
    /// everywhere. Shown with the next `present`.
    pub fn setRegion(k: *Catcher, rects: ?[]const [4]i32) Error!void {
        try k.layer.surface.setInputRegion(rects);
        k.dirty = true;
    }

    /// Whether `present` has something to commit.
    pub fn wantsCommit(k: *const Catcher) bool {
        const s = &k.layer.surface;
        return k.dirty and !k.layer.closed and s.configured and s.size[0] > 0 and s.size[1] > 0;
    }

    /// Commits what changed: the pixel stretched to the configured size, the region, and the
    /// answer to a configure. Does nothing when nothing changed. A buffer is attached only the
    /// first time and when the size or scale changes; everything else goes with a bare commit.
    pub fn present(k: *Catcher) Error!void {
        if (!k.wantsCommit()) return;
        const s = &k.layer.surface;
        const d = s.display;
        const c = &d.conn;
        const viewport = if (s.viewport != 0) s.viewport else k.viewport;
        if (viewport == 0) {
            // No viewporter: a full-size buffer of its own, never written, so its pages stay zero
            // (clear) and are never allocated. It is attached only when the size or scale
            // changes, and then it is a new one, so one buffer is enough: everything else goes
            // with a bare commit (review 2026-12-09: the catcher went silent).
            s.scale = s.wanted();
            const size = try s.bufferSize();
            // A new scale with the same pixels (640×480 at 1, then 320×240 at 2) needs a new
            // buffer too: the scale goes out with an attach, and the shown buffer can't be
            // attached again.
            const rescaled = s.sent_buffer_scale != s.scale.per120 / 120;
            if (rescaled or !k.pool.fits(size[0], size[1], .argb8888)) {
                try k.pool.resize(c, d.shm, size[0], size[1], .argb8888, 1);
                k.attached = false;
            }
            if (!k.attached) {
                try s.sendScale();
                try p.wl_surface.attach(c, s.id, k.pool.buffers[0].id, 0, 0);
                try p.wl_surface.damage_buffer(c, s.id, 0, 0, @intCast(size[0]), @intCast(size[1]));
                k.pool.markBusy(0);
                k.attached = true;
            }
            try p.wl_surface.commit(c, s.id);
            s.must_commit = false;
            s.damage_all = false;
            k.dirty = false;
            return;
        }
        if (!k.attached) {
            if (k.pool.count == 0) try k.pool.resize(c, d.shm, 1, 1, .argb8888, 1);
            k.pool.pixels(0)[0] = 0;
            try p.wl_surface.attach(c, s.id, k.pool.buffers[0].id, 0, 0);
            try p.wl_surface.damage_buffer(c, s.id, 0, 0, 1, 1);
            k.pool.markBusy(0);
            k.attached = true;
        }
        if (k.stretched[0] != s.size[0] or k.stretched[1] != s.size[1]) {
            try p.wp_viewport.set_destination(c, viewport, @intCast(s.size[0]), @intCast(s.size[1]));
            k.stretched = s.size;
            // The surface's own viewport (fractional mode) must not be set again by it.
            s.sent_destination = s.size;
        }
        try p.wl_surface.commit(c, s.id);
        s.must_commit = false;
        s.damage_all = false;
        k.dirty = false;
    }
};

test "anchors make the protocol's mask, and a size of 0 needs both edges" {
    const A = p.zwlr_layer_surface_v1.Anchor;
    try std.testing.expectEqual(A.top | A.left, (Anchor{ .top = true, .left = true }).bits());
    try std.testing.expectEqual(@as(u32, 15), Anchor.all.bits());
    try std.testing.expectEqual(@as(u32, 0), (Anchor{}).bits());
    try checkSize(.{ 10, 10 }, .{});
    try checkSize(.{ 0, 44 }, .{ .left = true, .right = true, .top = true });
    try std.testing.expectError(error.BadSize, checkSize(.{ 0, 44 }, .{ .left = true, .top = true }));
    try std.testing.expectError(error.BadSize, checkSize(.{ 10, 0 }, .{ .top = true }));
    try std.testing.expectError(error.BadSize, checkSize(.{ 1 << 31, 10 }, .{}));
    try checkSize(.{ 0, 0 }, .all);
}

test "a configure's size: its own, else the one asked for, else the current one" {
    try std.testing.expectEqual(@as(u32, 300), LayerSurface.pick(300, 10, 5));
    try std.testing.expectEqual(@as(u32, 10), LayerSurface.pick(0, 10, 5));
    try std.testing.expectEqual(@as(u32, 5), LayerSurface.pick(0, 0, 5));
    // Nothing at all: 0, and `handle` ignores the configure (lull waited for a real size).
    try std.testing.expectEqual(@as(u32, 0), LayerSurface.pick(0, 0, 0));
    // Too big to use: passed on, and `handle` ignores it (`surface.usable`).
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), LayerSurface.pick(std.math.maxInt(u32), 0, 0));
    try std.testing.expect(!surface_mod.usable(.{ surface_mod.max_side + 1, 10 }));
    try std.testing.expect(!surface_mod.usable(.{ 10, 0 }));
    try std.testing.expect(surface_mod.usable(.{ surface_mod.max_side, 1 }));
}
