//! A tray icon with a menu: a StatusNotifierItem (`org.kde.StatusNotifierItem`) and its menu
//! (`com.canonical.dbusmenu`), registered with the desktop's StatusNotifierWatcher.
//!
//! The app fills a `Look` (title, icon pixmaps or an icon name, tooltip, menu items) and hands
//! it over; clicks, scrolls and menu choices come back as `Event`s from `nextEvent`. After a
//! change, `update` tells the tray what to fetch again. The two objects are served through a
//! `bus.Server`, so Properties and Introspect come from the tables below.
//!
//! From lull's `remote/bus.zig` (the tray item and its menu), with lull's own menu, icons and
//! asks left behind. Kept from lull: every method and property lull answers and how; the
//! activation-token ring (only the last 4 kept, a click takes the newest); the watcher's
//! generation, so a late answer from a watcher that went away can't mark the tray offline
//! (lull's fix); `ContextMenu` refused, since the host shows the dbusmenu itself; tooltip
//! text escaped, because Plasma reads it as markup; "assumed online until the watcher says
//! otherwise", as ksni did. New: nested menus, check and radio items, icon names, any
//! pixmaps, and the scroll accumulator as a helper (`Notches`). Added when lull moved onto
//! it: the watcher coming and going and the registration's answer as events, which lull logs
//! and acts on.

const std = @import("std");
const os = @import("os");
const wire = @import("wire.zig");
const bus = @import("bus.zig");
const Conn = @import("conn.zig").Conn;

/// The watcher's well-known name.
pub const watcher_name = "org.kde.StatusNotifierWatcher";
/// The watcher's object.
pub const watcher_path = "/StatusNotifierWatcher";
/// The item's interface.
pub const item_interface_name = "org.kde.StatusNotifierItem";
/// The menu's interface.
pub const menu_interface_name = "com.canonical.dbusmenu";
/// Where the item lives.
pub const item_path = "/StatusNotifierItem";
/// Where its menu lives.
pub const menu_path = "/MenuBar";

/// One size of an icon: `argb` holds `width * height` pixels, each 4 bytes A, R, G, B (ARGB32
/// in network byte order), not premultiplied, rows top to bottom.
pub const Pixmap = struct {
    /// Width in pixels.
    width: u32,
    /// Height in pixels.
    height: u32,
    /// The pixels. A pixmap whose length isn't `width * height * 4` is left out.
    argb: []const u8,

    fn valid(p: Pixmap) bool {
        return p.width > 0 and p.height > 0 and p.width <= 1024 and p.height <= 1024 and
            p.argb.len == @as(usize, p.width) * p.height * 4;
    }
};

/// Converts straight-alpha RGBA bytes to the ARGB order trays read. `dst.len` must equal
/// `src.len`, a multiple of 4.
pub fn argbFromRgba(dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len and src.len % 4 == 0);
    var i: usize = 0;
    while (i < src.len) : (i += 4) {
        dst[i] = src[i + 3];
        dst[i + 1] = src[i];
        dst[i + 2] = src[i + 1];
        dst[i + 3] = src[i + 2];
    }
}

/// What kind of thing the item stands for.
pub const Category = enum {
    /// An app's own status (the usual).
    application_status,
    /// Chat, mail and the like.
    communications,
    /// A system service.
    system_services,
    /// Hardware: battery, network.
    hardware,

    fn text(c: Category) []const u8 {
        return switch (c) {
            .application_status => "ApplicationStatus",
            .communications => "Communications",
            .system_services => "SystemServices",
            .hardware => "Hardware",
        };
    }
};

/// How much the item wants to be seen.
pub const Status = enum {
    /// Nothing to show; the tray may hide it.
    passive,
    /// Shown.
    active,
    /// Wants attention: the tray may show `attention_icon`.
    needs_attention,

    fn text(s: Status) []const u8 {
        return switch (s) {
            .passive => "Passive",
            .active => "Active",
            .needs_attention => "NeedsAttention",
        };
    }
};

/// One entry of the menu.
pub const MenuItem = struct {
    /// The item's id: positive and unique in the menu. Clicks come back with it.
    id: i32,
    /// The id of the item whose submenu this is in; 0 for the top level.
    parent: i32 = 0,
    /// The text. `_` marks the next letter as the access key, as dbusmenu says.
    label: []const u8 = "",
    /// What it is.
    kind: Kind = .normal,
    /// For `checkmark` and `radio`: ticked or not.
    checked: bool = false,
    /// Greyed out when false.
    enabled: bool = true,
    /// Left out when false.
    visible: bool = true,
    /// A theme icon shown beside the label; "" for none.
    icon_name: []const u8 = "",

    /// What a menu item is.
    pub const Kind = enum {
        /// A plain entry.
        normal,
        /// A line between groups.
        separator,
        /// A tick box.
        checkmark,
        /// One of a group of choices.
        radio,
    };
};

/// Everything the tray shows. The slices are the app's; they must stay valid until the next
/// `update` (or for as long as the tray runs).
pub const Look = struct {
    /// A short id for the app ("lull"). Doesn't change.
    id: []const u8,
    /// The app's name, for the tray's lists.
    title: []const u8,
    /// What kind of item this is.
    category: Category = .application_status,
    /// Shown, hidden, or wanting attention.
    status: Status = .active,
    /// A theme icon name; pixmaps are used when it's "" (or the tray can't find it).
    icon_name: []const u8 = "",
    /// The icon at as many sizes as you have (lull draws 8, 16 to 96 px), so the tray never
    /// scales one into a blur.
    icon: []const Pixmap = &.{},
    /// Shown while `status` is `needs_attention`.
    attention_icon_name: []const u8 = "",
    /// Shown while `status` is `needs_attention`.
    attention_icon: []const Pixmap = &.{},
    /// A folder the tray looks for `icon_name` in, besides the theme; "" for none.
    icon_theme_path: []const u8 = "",
    /// The tooltip's bold first line.
    tooltip_title: []const u8 = "",
    /// The tooltip's text.
    tooltip_text: []const u8 = "",
    /// False: the tooltip is plain text, escaped here (Plasma reads it as markup, and file
    /// names aren't markup). True: the app's text is markup already.
    tooltip_markup: bool = false,
    /// The menu, in order. Empty: no menu.
    menu: []const MenuItem = &.{},
    /// True: a click opens the menu instead of sending `activate`.
    item_is_menu: bool = false,
};

/// Wayland's permission to take focus, sent by the tray just before a click. From lull.
pub const Token = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    /// The token, if one came.
    pub fn get(t: *const Token) ?[]const u8 {
        return if (t.len == 0) null else t.buf[0..t.len];
    }

    /// Takes a token from outside, if it looks like one: 1 to 256 visible ASCII characters.
    pub fn from(text: []const u8) Token {
        var t: Token = .{};
        if (text.len == 0 or text.len > t.buf.len) return t;
        for (text) |c| if (c <= 0x20 or c >= 0x7f) return t;
        @memcpy(t.buf[0..text.len], text);
        t.len = text.len;
        return t;
    }
};

/// Where a click happened (screen coordinates, as the tray says; often 0) and the activation
/// token that came with it, if any.
pub const Click = struct {
    /// Horizontal position.
    x: i32,
    /// Vertical position.
    y: i32,
    /// Pass it to `xdg_activation_v1.activate` to bring a window up with focus.
    token: Token,
};

/// What the user did to the tray icon.
pub const Event = union(enum) {
    /// A left click (`Activate`).
    activate: Click,
    /// A middle click (`SecondaryActivate`).
    secondary_activate: Click,
    /// The wheel or a touchpad. 120 is one notch on a wheel; see `Notches`.
    scroll: struct {
        /// How far: positive is up (or left).
        delta: i32,
        /// Which way.
        orientation: enum { vertical, horizontal },
    },
    /// A menu item was chosen.
    menu: struct {
        /// The item's `MenuItem.id`.
        id: i32,
        /// The activation token, if one came.
        token: Token,
    },
    /// The watcher answered the item's registration: true, it shows the icon; false, it refused
    /// or there is none (the bus failed the call). An app that hides its window in the tray
    /// should quit on close while there is no tray (lull).
    registered: bool,
    /// A watcher came (true: the item registers with it at once, and `registered` follows) or
    /// went (false: the icon is gone until one comes). A watcher that restarts says nothing
    /// here; the item registers with the new one.
    watcher: bool,
};

/// Turns scroll deltas into whole wheel notches: touchpads send many small deltas, wheels send
/// 120 per notch. Each delta counts at most 4 notches and at most 8 wait, as in lull. Turning
/// back drops what was left over the other way, so one notch back always counts (lull kept it,
/// and a notch back after a small touchpad motion did nothing).
pub const Notches = struct {
    /// One notch.
    pub const notch: i32 = 120;
    left: i32 = 0,

    /// Adds a delta; returns the whole notches it makes (with the sign of the motion).
    pub fn add(n: *Notches, delta: i32) i32 {
        if ((delta < 0 and n.left > 0) or (delta > 0 and n.left < 0)) n.left = 0;
        n.left = std.math.clamp(n.left +| std.math.clamp(delta, -4 * notch, 4 * notch), -8 * notch, 8 * notch);
        const whole = @divTrunc(n.left, notch);
        n.left -= whole * notch;
        return whole;
    }
};

/// Activation tokens kept: a click uses one, so only the last few can ever matter.
const most_tokens = 4;
/// Events waiting for the app; more are dropped.
const most_events = 16;

const Ask = struct { what: enum { name, match, owner, register }, watcher: u32 };

/// What a full send queue kept from going out.
const Unsent = struct {
    register: bool = false,
    title: bool = false,
    icon: bool = false,
    attention_icon: bool = false,
    tooltip: bool = false,
    status: bool = false,
    menu: bool = false,
    click: bool = false,
    layout: bool = false,

    fn any(u: Unsent) bool {
        return u.register or u.title or u.icon or u.attention_icon or u.tooltip or u.status or u.menu or u.click or u.layout;
    }
};

/// A tray icon. It holds pointers to itself (its objects' context), so it must not move after
/// `init`.
pub const Tray = struct {
    look: Look,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    /// The connection's unique name, once the bus has refused the name above. Empty before.
    unique_buf: [255]u8 = undefined,
    unique_len: usize = 0,
    /// Goes up with each menu change; trays ask for the layout again when it does.
    menu_revision: u32 = 1,
    tokens: [most_tokens]Token = undefined,
    token_count: usize = 0,
    events: [most_events]Event = undefined,
    event_start: usize = 0,
    event_count: usize = 0,
    pending: bus.Pending(Ask, 8) = .{},
    /// What couldn't be sent for a full queue, sent again by `resend` (and so by `update` and
    /// `handle`).
    unsent: Unsent = .{},
    /// Goes up each time the watcher comes or goes. An answer from an earlier one says nothing
    /// about the watcher there is now.
    watcher: u32 = 0,
    /// The watcher's unique name, once the bus has told it. Only it and the bus are believed.
    watcher_buf: [255]u8 = undefined,
    watcher_len: usize = 0,
    is_online: bool = false,
    /// The item's object, served by the app's `bus.Server` (see `objects`).
    item: bus.Object = undefined,
    /// The menu's object.
    menu: bus.Object = undefined,

    /// Sets the tray up with what it shows. `instance` tells apart several trays of one
    /// process (1 for the first) in their bus names. Each tray needs a connection of its own:
    /// the item and menu live at fixed paths (`item_path`, `menu_path`), which is where hosts
    /// look for them, so two trays on one connection would answer for each other (zui review
    /// 2026-12-11, ZUI-11). Nothing is sent until `start`.
    pub fn init(t: *Tray, look: Look, instance: u32) void {
        t.* = .{ .look = look };
        t.name_len = (std.fmt.bufPrint(&t.name_buf, "org.kde.StatusNotifierItem-{d}-{d}", .{ std.os.linux.getpid(), instance }) catch unreachable).len;
        t.item = .{ .path = item_path, .interfaces = &.{&item_interface}, .ctx = t };
        t.menu = .{ .path = menu_path, .interfaces = &.{&menu_interface}, .ctx = t };
    }

    /// The two objects, for the app's `bus.Server`.
    pub fn objects(t: *const Tray) [2]*const bus.Object {
        return .{ &t.item, &t.menu };
    }

    /// The bus name the item registers under: `org.kde.StatusNotifierItem-<pid>-<instance>`, or the
    /// connection's unique name once the bus has refused that one.
    pub fn busName(t: *const Tray) []const u8 {
        return if (t.unique_len > 0) t.unique_buf[0..t.unique_len] else t.name_buf[0..t.name_len];
    }

    /// True while a watcher shows the icon, as far as the tray knows. False while a
    /// registration waits for room in a full send queue.
    pub fn online(t: *const Tray) bool {
        return t.is_online and !t.unsent.register;
    }

    /// Whether something waits for room in a full send queue: call `resend` once the
    /// connection has flushed.
    pub fn behind(t: *const Tray) bool {
        return t.unsent.any();
    }

    /// Takes the item's name, follows the watcher, and registers. False if a message didn't fit.
    pub fn start(t: *Tray, c: *Conn) bool {
        // On a new connection the name may be free, and the watcher another. The old one's answers never
        // come, and its serials are used again; what waited for room is asked for afresh by the watcher.
        t.unique_len = 0;
        t.watcher_len = 0;
        t.pending.clear();
        t.unsent = .{};
        var ok = t.pending.expectFromBus(bus.requestName(c, t.busName(), bus.name_flags.do_not_queue), .{ .what = .name, .watcher = t.watcher });
        ok = t.pending.expectFromBus(bus.addMatch(c, .{ .sender = bus.bus_name, .interface = bus.bus_name, .member = "NameOwnerChanged", .arg0 = watcher_name }), .{ .what = .match, .watcher = t.watcher }) and ok;
        // Asked before the registration, so that it is known before the watcher can answer that.
        ok = t.pending.expectFromBus(bus.getNameOwner(c, watcher_name), .{ .what = .owner, .watcher = t.watcher }) and ok;
        // Assumed online until the watcher says otherwise, as ksni did.
        t.is_online = true;
        return t.register(c) and ok;
    }

    /// Answers to registrations made so far no longer count.
    fn dropAnswers(t: *Tray) void {
        t.pending.forget(.{ .what = .register, .watcher = t.watcher });
        t.watcher +%= 1;
    }

    fn register(t: *Tray, c: *Conn) bool {
        const serial = c.call(watcher_name, watcher_path, watcher_name, "RegisterStatusNotifierItem", "s", .{t.busName()});
        // Not sent (a full queue): kept for `resend` (zui review 2026-12-11, ZUI-12).
        t.unsent.register = serial == null;
        return t.pending.expect(serial, .{ .what = .register, .watcher = t.watcher });
    }

    /// Looks at a message that isn't a call (calls go through the `bus.Server`): answers to the
    /// tray's own calls (its name, its match rule, its registrations), and the watcher coming or
    /// going. True if it was the tray's.
    pub fn handle(t: *Tray, c: *Conn, m: *const wire.Message) bool {
        if (t.unsent.any()) _ = t.resend(c);
        if (t.pending.takeFrom(m, t.watcher_buf[0..t.watcher_len])) |ask| {
            switch (ask.what) {
                .match => {},
                // The bus answers in order: a change that came before this is older.
                .owner => {
                    var r = m.body();
                    t.setWatcher(if (m.kind == .reply and std.mem.eql(u8, m.signature, "s")) r.string() catch "" else "");
                },
                .name => if (!granted(m)) {
                    // Someone else has the name (another PID namespace with our pid), or the bus
                    // allows none like it (a sandbox): the watcher would look for the item
                    // there. The unique name serves as well.
                    const own = c.uniqueName() orelse return true;
                    if (own.len > t.unique_buf.len) return true;
                    @memcpy(t.unique_buf[0..own.len], own);
                    t.unique_len = own.len;
                    // The answer to the first registration says nothing about this one.
                    t.dropAnswers();
                    _ = t.register(c);
                },
                .register => if (ask.watcher == t.watcher) {
                    t.is_online = m.kind == .reply;
                    t.push(.{ .registered = t.is_online });
                },
            }
            return true;
        }
        const change = bus.nameOwnerChanged(m) orelse return false;
        if (!std.mem.eql(u8, change.name, watcher_name)) return false;
        t.dropAnswers();
        t.setWatcher(change.new);
        if (change.new.len == 0) {
            t.is_online = false;
            t.unsent.register = false; // no watcher to register with: the next one asks again
            t.push(.{ .watcher = false });
            return true;
        }
        if (change.old.len == 0) {
            t.is_online = true;
            t.push(.{ .watcher = true });
        }
        _ = t.register(c);
        return true;
    }

    fn setWatcher(t: *Tray, name: []const u8) void {
        t.watcher_len = if (name.len <= t.watcher_buf.len) name.len else 0;
        @memcpy(t.watcher_buf[0..t.watcher_len], name[0..t.watcher_len]);
    }

    /// The next thing the user did, oldest first.
    pub fn nextEvent(t: *Tray) ?Event {
        if (t.event_count == 0) return null;
        const e = t.events[t.event_start];
        t.event_start = (t.event_start + 1) % most_events;
        t.event_count -= 1;
        return e;
    }

    fn push(t: *Tray, e: Event) void {
        // A flood of clicks is dropped, not queued without end.
        if (t.event_count == most_events) return;
        t.events[(t.event_start + t.event_count) % most_events] = e;
        t.event_count += 1;
    }

    /// The token sent for this click: the tray sends it just before it reports the click.
    fn takeToken(t: *Tray) Token {
        if (t.token_count == 0) return .{};
        const token = t.tokens[t.token_count - 1];
        t.token_count = 0;
        return token;
    }

    /// Shows a new look and tells the tray what changed, so it fetches only that. The old
    /// look's slices may be freed after this returns. A change whose signal finds the send
    /// queue full is kept and sent by the next `resend`, `update` or `handle`.
    pub fn update(t: *Tray, c: *Conn, look: Look) void {
        const old = t.look;
        t.look = look;
        const eq = std.mem.eql;
        const u = &t.unsent;
        if (!eq(u8, old.title, look.title)) {
            u.title = true;
            // It stands in for a tooltip's title that isn't there.
            if (look.tooltip_title.len == 0) u.tooltip = true;
        }
        if (!eq(u8, old.icon_name, look.icon_name) or !samePixmaps(old.icon, look.icon) or !eq(u8, old.icon_theme_path, look.icon_theme_path)) u.icon = true;
        if (!eq(u8, old.attention_icon_name, look.attention_icon_name) or !samePixmaps(old.attention_icon, look.attention_icon)) u.attention_icon = true;
        if (!eq(u8, old.tooltip_title, look.tooltip_title) or !eq(u8, old.tooltip_text, look.tooltip_text) or old.tooltip_markup != look.tooltip_markup) u.tooltip = true;
        if (old.status != look.status) u.status = true;
        // The `Menu` property is a path, or none.
        if ((old.menu.len > 0) != (look.menu.len > 0)) u.menu = true;
        if (old.item_is_menu != look.item_is_menu) u.click = true;
        if (!sameMenu(old.menu, look.menu)) {
            t.menu_revision +%= 1;
            u.layout = true;
        }
        _ = t.resend(c);
    }

    /// Sends what a full send queue held back before: a registration with the watcher, and the
    /// signals of changes `update` couldn't send. True when nothing is left.
    pub fn resend(t: *Tray, c: *Conn) bool {
        const u = &t.unsent;
        // A watcher is there whenever this is set (its leaving clears it), online or not: a
        // handover while offline must still register, or this would wait for ever.
        if (u.register) _ = t.register(c);
        if (u.title) u.title = !signal(c, "NewTitle");
        if (u.icon) u.icon = !signal(c, "NewIcon");
        if (u.attention_icon) u.attention_icon = !signal(c, "NewAttentionIcon");
        if (u.tooltip) u.tooltip = !signal(c, "NewToolTip");
        if (u.menu) u.menu = !signal(c, "NewMenu");
        if (u.click) {
            // The item's own interface has no signal for it.
            var w = c.signal(item_path, "org.freedesktop.DBus.Properties", "PropertiesChanged", "sa{sv}as");
            w.string(item_interface_name);
            w.endArray(w.beginArray(8));
            const names = w.beginArray(4);
            w.string("ItemIsMenu");
            w.endArray(names);
            u.click = !c.send(&w);
        }
        if (u.status) {
            var w = c.signal(item_path, item_interface_name, "NewStatus", "s");
            w.string(t.look.status.text());
            u.status = !c.send(&w);
        }
        if (u.layout) {
            var w = c.signal(menu_path, menu_interface_name, "LayoutUpdated", "ui");
            w.uint32(t.menu_revision);
            w.int32(0);
            u.layout = !c.send(&w);
        }
        return !u.any();
    }

    fn signal(c: *Conn, member: []const u8) bool {
        var w = c.signal(item_path, item_interface_name, member, "");
        return c.send(&w);
    }

    fn find(t: *const Tray, id: i32) ?*const MenuItem {
        for (t.look.menu) |*item| if (item.id == id) return item;
        return null;
    }

    fn hasChildren(t: *const Tray, id: i32) bool {
        for (t.look.menu) |item| if (item.parent == id and item.visible) return true;
        return false;
    }

    fn known(t: *const Tray, id: i32) bool {
        return id == 0 or t.find(id) != null;
    }

    /// A click on menu item `id`: an event for the app, if the item can be clicked.
    fn clicked(t: *Tray, id: i32) void {
        const item = t.find(id) orelse return;
        if (!item.enabled or !item.visible or item.kind == .separator) return;
        t.push(.{ .menu = .{ .id = id, .token = t.takeToken() } });
    }
};

/// Whether the answer to `RequestName` gives us the name.
fn granted(m: *const wire.Message) bool {
    if (m.kind != .reply) return false;
    var r = m.body();
    // 1: ours now. 4: ours already.
    return switch (r.uint32() catch return false) {
        1, 4 => true,
        else => false,
    };
}

fn samePixmaps(a: []const Pixmap, b: []const Pixmap) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.width != y.width or x.height != y.height or !std.mem.eql(u8, x.argb, y.argb)) return false;
    }
    return true;
}

fn sameMenu(a: []const MenuItem, b: []const MenuItem) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.id != y.id or x.parent != y.parent or x.kind != y.kind or x.checked != y.checked or
            x.enabled != y.enabled or x.visible != y.visible or
            !std.mem.eql(u8, x.label, y.label) or !std.mem.eql(u8, x.icon_name, y.icon_name)) return false;
    }
    return true;
}

fn trayOf(ctx: *anyopaque) *Tray {
    return @ptrCast(@alignCast(ctx));
}

// ---- the item ----

fn activate(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const x = try call.args.int32();
    const y = try call.args.int32();
    t.push(.{ .activate = .{ .x = x, .y = y, .token = t.takeToken() } });
}

fn secondaryActivate(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const x = try call.args.int32();
    const y = try call.args.int32();
    t.push(.{ .secondary_activate = .{ .x = x, .y = y, .token = t.takeToken() } });
}

fn scroll(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const delta = try call.args.int32();
    const orientation = try call.args.string();
    const vertical = std.ascii.eqlIgnoreCase(orientation, "vertical");
    // Anything else is ignored, as lull did.
    if (!vertical and !std.ascii.eqlIgnoreCase(orientation, "horizontal")) return;
    t.push(.{ .scroll = .{ .delta = delta, .orientation = if (vertical) .vertical else .horizontal } });
}

fn contextMenu(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    _ = ctx;
    // The host shows the dbusmenu itself; an item drawing its own menu is the old way.
    call.fail(bus.errors.unknown_method, "use the menu");
}

fn provideToken(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const token = Token.from(try call.args.string());
    // Any program can call this, as often as it likes: only the last few are kept.
    if (token.len == 0) return;
    if (t.token_count == most_tokens) {
        std.mem.copyForwards(Token, t.tokens[0 .. most_tokens - 1], t.tokens[1..]);
        t.token_count -= 1;
    }
    t.tokens[t.token_count] = token;
    t.token_count += 1;
}

const item_properties = [_]bus.Property{
    .{ .name = "Category", .signature = "s" },
    .{ .name = "Id", .signature = "s" },
    .{ .name = "Title", .signature = "s" },
    .{ .name = "Status", .signature = "s" },
    .{ .name = "WindowId", .signature = "i" },
    .{ .name = "IconThemePath", .signature = "s" },
    .{ .name = "Menu", .signature = "o" },
    .{ .name = "ItemIsMenu", .signature = "b" },
    .{ .name = "IconName", .signature = "s" },
    .{ .name = "IconPixmap", .signature = "a(iiay)" },
    .{ .name = "OverlayIconName", .signature = "s" },
    .{ .name = "OverlayIconPixmap", .signature = "a(iiay)" },
    .{ .name = "AttentionIconName", .signature = "s" },
    .{ .name = "AttentionIconPixmap", .signature = "a(iiay)" },
    .{ .name = "AttentionMovieName", .signature = "s" },
    .{ .name = "ToolTip", .signature = "(sa(iiay)ss)" },
};

fn itemGet(ctx: *anyopaque, index: usize, w: *wire.Writer) void {
    const t = trayOf(ctx);
    const look = &t.look;
    switch (index) {
        0 => w.string(look.category.text()),
        // The app's text is cut where it stops being UTF-8: the bus drops a sender whose
        // strings aren't, so a stray file name mustn't take the whole connection down.
        1 => w.string(validPrefix(look.id)),
        2 => w.string(validPrefix(look.title)),
        3 => w.string(look.status.text()),
        4 => w.int32(0),
        5 => w.string(validPrefix(look.icon_theme_path)),
        6 => w.path(if (look.menu.len > 0) menu_path else "/NO_DBUSMENU"),
        7 => w.boolean(look.item_is_menu),
        8 => w.string(validPrefix(look.icon_name)),
        9 => writePixmaps(w, look.icon),
        10, 12, 14 => w.string(if (index == 12) validPrefix(look.attention_icon_name) else ""),
        11 => writePixmaps(w, &.{}),
        13 => writePixmaps(w, look.attention_icon),
        15 => {
            w.beginStruct();
            w.string("");
            writePixmaps(w, &.{});
            writeText(w, if (look.tooltip_title.len > 0) look.tooltip_title else look.title, !look.tooltip_markup);
            writeText(w, look.tooltip_text, !look.tooltip_markup);
        },
        else => unreachable,
    }
}

/// Room a pixmap must leave in the message for what follows it (the rest of `GetAll`: the other
/// properties, the tooltip's text).
pub const pixmap_reserve = 16 * 1024;

/// Writes the pixmaps that fit, leaving `pixmap_reserve` bytes of the message free: one that
/// doesn't fit is left out, so the rest of the reply (the title, the menu) still goes. v0.0.1
/// failed the whole `GetAll` for one 256 px icon (zui review 2026-12-11, ZUI-22).
fn writePixmaps(w: *wire.Writer, pixmaps: []const Pixmap) void {
    const a = w.beginArray(8);
    for (pixmaps) |p| {
        if (!p.valid()) continue;
        // The struct's padding, two ints and the length, then the pixels.
        if (w.len + 16 + p.argb.len + pixmap_reserve > w.buf.len) continue;
        w.beginStruct();
        w.int32(@intCast(p.width));
        w.int32(@intCast(p.height));
        const bytes = w.beginArray(1);
        w.raw(p.argb);
        w.endArray(bytes);
    }
    w.endArray(a);
}

/// Writes `text` as a string, with `&`, `<` and `>` escaped when `escape` is set. Invalid UTF-8
/// is cut where it starts, so the message stays valid.
fn writeText(w: *wire.Writer, text: []const u8, escape: bool) void {
    const valid = validPrefix(text);
    if (!escape) return w.string(valid);
    w.uint32(0);
    const length_at = w.len -| 4;
    const start = w.len;
    for (valid) |ch| switch (ch) {
        '&' => w.raw("&amp;"),
        '<' => w.raw("&lt;"),
        '>' => w.raw("&gt;"),
        else => w.byte(ch),
    };
    if (w.overflow) return;
    std.mem.writeInt(u32, w.buf[length_at..][0..4], @intCast(w.len - start), w.order);
    w.byte(0);
}

/// The longest start of `text` that is valid UTF-8 with no NUL.
fn validPrefix(text: []const u8) []const u8 {
    if (std.unicode.utf8ValidateSlice(text) and std.mem.findScalar(u8, text, 0) == null) return text;
    var end: usize = 0;
    while (end < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
        if (end + n > text.len) break;
        _ = std.unicode.utf8Decode(text[end..][0..n]) catch break;
        if (text[end] == 0) break;
        end += n;
    }
    return text[0..end];
}

const item_interface: bus.Interface = .{
    .name = item_interface_name,
    .methods = &.{
        .{ .name = "ContextMenu", .in = "ii", .handler = contextMenu },
        .{ .name = "Activate", .in = "ii", .handler = activate },
        .{ .name = "SecondaryActivate", .in = "ii", .handler = secondaryActivate },
        .{ .name = "Scroll", .in = "is", .handler = scroll },
        .{ .name = "ProvideXdgActivationToken", .in = "s", .handler = provideToken },
    },
    .signals = &.{
        .{ .name = "NewTitle" },
        .{ .name = "NewIcon" },
        .{ .name = "NewAttentionIcon" },
        .{ .name = "NewMenu" },
        .{ .name = "NewOverlayIcon" },
        .{ .name = "NewToolTip" },
        .{ .name = "NewStatus", .args = "s" },
    },
    .properties = &item_properties,
    .get = itemGet,
};

// ---- the menu ----

/// Property names a menu item can have, as dbusmenu calls them, in the order they're written.
pub const menu_item_property_names = [_][]const u8{ "type", "label", "icon-name", "toggle-type", "toggle-state", "children-display", "enabled", "visible" };

/// One property value of a menu item.
const Value = union(enum) { s: []const u8, b: bool, i: i32 };

fn wanted(names: []const []const u8, name: []const u8) bool {
    if (names.len == 0) return true;
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Item `id`'s (0: the root's) property `name`, or null if it has none or it's the default,
/// which dbusmenu lets us leave out.
fn itemProperty(t: *const Tray, id: i32, name: []const u8) ?Value {
    const eq = std.mem.eql;
    if (id == 0) return if (eq(u8, name, "children-display")) .{ .s = "submenu" } else null;
    const item = t.find(id) orelse return null;
    if (eq(u8, name, "enabled")) return .{ .b = item.enabled };
    if (eq(u8, name, "visible")) return .{ .b = item.visible };
    if (item.kind == .separator) return if (eq(u8, name, "type")) .{ .s = "separator" } else null;
    if (eq(u8, name, "label")) return .{ .s = validPrefix(item.label) };
    if (eq(u8, name, "icon-name")) return if (item.icon_name.len > 0) .{ .s = validPrefix(item.icon_name) } else null;
    const toggles = item.kind == .checkmark or item.kind == .radio;
    if (eq(u8, name, "toggle-type")) return if (toggles) .{ .s = if (item.kind == .checkmark) "checkmark" else "radio" } else null;
    if (eq(u8, name, "toggle-state")) return if (toggles) .{ .i = @intFromBool(item.checked) } else null;
    if (eq(u8, name, "children-display")) return if (t.hasChildren(id)) .{ .s = "submenu" } else null;
    return null;
}

fn writeValue(w: *wire.Writer, v: Value) void {
    switch (v) {
        .s => |s| {
            w.variant("s");
            w.string(s);
        },
        .b => |b| {
            w.variant("b");
            w.boolean(b);
        },
        .i => |i| {
            w.variant("i");
            w.int32(i);
        },
    }
}

/// Writes `a{sv}` of item `id`'s properties (0 is the root), only those in `names` (all if
/// `names` is empty).
fn itemProperties(w: *wire.Writer, t: *const Tray, id: i32, names: []const []const u8) void {
    const a = w.beginArray(8);
    for (menu_item_property_names) |name| {
        if (!wanted(names, name)) continue;
        const v = itemProperty(t, id, name) orelse continue;
        w.beginStruct();
        w.string(name);
        writeValue(w, v);
    }
    w.endArray(a);
}

/// Writes one `(ia{sv}av)` layout node and, `depth` levels down (-1: all), its children.
fn layout(w: *wire.Writer, t: *const Tray, id: i32, depth: i32, names: []const []const u8, nesting: u8) void {
    w.beginStruct();
    w.int32(id);
    itemProperties(w, t, id, names);
    const children = w.beginArray(1);
    // A menu nests a few levels at most; a cycle of parents stops here too.
    if (depth != 0 and nesting < 8) {
        for (t.look.menu) |item| if (item.parent == id and item.id != id) {
            w.variant("(ia{sv}av)");
            layout(w, t, item.id, if (depth > 0) depth - 1 else -1, names, nesting + 1);
        };
    }
    w.endArray(children);
}

fn readNames(r: *wire.Reader, out: *[16][]const u8) wire.Error![]const []const u8 {
    const end = try r.arrayEnd(4);
    var n: usize = 0;
    while (r.pos < end) {
        const name = try r.string();
        if (n < out.len) {
            out[n] = name;
            n += 1;
        }
    }
    return out[0..n];
}

fn getLayout(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const parent = try call.args.int32();
    const depth = try call.args.int32();
    var names_buf: [16][]const u8 = undefined;
    const names = try readNames(&call.args, &names_buf);
    if (!t.known(parent)) return call.fail(bus.errors.invalid_args, "parentId not found");
    var w = call.reply("u(ia{sv}av)");
    w.uint32(t.menu_revision);
    layout(&w, t, parent, depth, names, 0);
    if (!call.send(&w)) call.fail(bus.errors.failed, "the menu didn't fit");
}

fn getGroupProperties(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    // The ids are read twice: past them first for the names, then one by one into the reply,
    // so any number of them is answered (v0.0.1 kept 64; zui review 2026-12-11, ZUI-24).
    var ids = call.args;
    const end = try call.args.arrayEnd(4);
    const asked_for_all = call.args.pos == end;
    while (call.args.pos < end) _ = try call.args.int32();
    var names_buf: [16][]const u8 = undefined;
    const names = try readNames(&call.args, &names_buf);
    var w = call.reply("a(ia{sv})");
    const a = w.beginArray(8);
    if (asked_for_all) {
        w.beginStruct();
        w.int32(0);
        itemProperties(&w, t, 0, names);
        for (t.look.menu) |item| {
            w.beginStruct();
            w.int32(item.id);
            itemProperties(&w, t, item.id, names);
        }
    } else {
        const ids_end = try ids.arrayEnd(4);
        while (ids.pos < ids_end) {
            const id = try ids.int32();
            if (!t.known(id)) continue;
            w.beginStruct();
            w.int32(id);
            itemProperties(&w, t, id, names);
        }
    }
    w.endArray(a);
    if (!call.send(&w)) call.fail(bus.errors.failed, "the properties didn't fit");
}

fn getProperty(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const id = try call.args.int32();
    const name = try call.args.string();
    if (!t.known(id)) return call.fail(bus.errors.invalid_args, "id not found");
    const v = itemProperty(t, id, name) orelse return call.fail(bus.errors.invalid_args, "property not found");
    var w = call.reply("v");
    writeValue(&w, v);
    _ = call.send(&w);
}

fn menuEvent(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const id = try call.args.int32();
    const event = try call.args.string();
    if (!t.known(id)) return call.fail(bus.errors.invalid_args, "id not found");
    if (std.mem.eql(u8, event, "clicked")) t.clicked(id);
}

fn menuEventGroup(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    const r = &call.args;
    const end = try r.arrayEnd(8);
    var missing: [16]i32 = undefined;
    var missing_count: usize = 0;
    var found: usize = 0;
    while (r.pos < end) {
        try r.alignTo(8);
        const id = try r.int32();
        const event = try r.string();
        try r.skip("v");
        _ = try r.uint32();
        if (!t.known(id)) {
            if (missing_count < missing.len) {
                missing[missing_count] = id;
                missing_count += 1;
            }
            continue;
        }
        found += 1;
        if (std.mem.eql(u8, event, "clicked")) t.clicked(id);
    }
    if (found == 0) return call.fail(bus.errors.invalid_args, "none of the ids can be found");
    var w = call.reply("ai");
    const a = w.beginArray(4);
    for (missing[0..missing_count]) |id| w.int32(id);
    w.endArray(a);
    _ = call.send(&w);
}

fn aboutToShow(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    const t = trayOf(ctx);
    if (!t.known(try call.args.int32())) return call.fail(bus.errors.invalid_args, "id not found");
    // False: the menu is already up to date.
    var w = call.reply("b");
    w.boolean(false);
    _ = call.send(&w);
}

fn aboutToShowGroup(ctx: *anyopaque, call: *bus.Call) bus.HandlerError!void {
    _ = ctx;
    try call.args.skip("ai");
    var w = call.reply("aiai");
    const updates = w.beginArray(4);
    w.endArray(updates);
    const errors_ = w.beginArray(4);
    w.endArray(errors_);
    _ = call.send(&w);
}

fn menuGet(ctx: *anyopaque, index: usize, w: *wire.Writer) void {
    _ = ctx;
    switch (index) {
        0 => w.uint32(3),
        1 => w.string("ltr"),
        2 => w.string("normal"),
        3 => w.value("as", &[_][]const u8{}),
        else => unreachable,
    }
}

const menu_interface: bus.Interface = .{
    .name = menu_interface_name,
    .methods = &.{
        .{ .name = "GetLayout", .in = "iias", .out = "u(ia{sv}av)", .handler = getLayout },
        .{ .name = "GetGroupProperties", .in = "aias", .out = "a(ia{sv})", .handler = getGroupProperties },
        .{ .name = "GetProperty", .in = "is", .out = "v", .handler = getProperty },
        .{ .name = "Event", .in = "isvu", .handler = menuEvent },
        .{ .name = "EventGroup", .in = "a(isvu)", .out = "ai", .handler = menuEventGroup },
        .{ .name = "AboutToShow", .in = "i", .out = "b", .handler = aboutToShow },
        .{ .name = "AboutToShowGroup", .in = "ai", .out = "aiai", .handler = aboutToShowGroup },
    },
    .signals = &.{
        .{ .name = "ItemsPropertiesUpdated", .args = "a(ia{sv})a(ias)" },
        .{ .name = "LayoutUpdated", .args = "ui" },
        .{ .name = "ItemActivationRequested", .args = "iu" },
    },
    .properties = &.{
        .{ .name = "Version", .signature = "u" },
        .{ .name = "TextDirection", .signature = "s" },
        .{ .name = "Status", .signature = "s" },
        .{ .name = "IconThemePath", .signature = "as" },
    },
    .get = menuGet,
};
