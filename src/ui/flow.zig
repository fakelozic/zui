//! Columns, rows, layers and scopes: each child gets its place at once, after the one before it. What is sized together is in flex.zig.

const std = @import("std");
const draw = @import("draw");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const flex_mod = @import("flex.zig");

const Id = id_mod.Id;
const Container = types.Container;
const ColumnAt = types.ColumnAt;

/// What is drawn in a layer without an id has the layer's id mixed with this.
const layer_domain: u64 = 0x6c61_7965_7200_0001;

/// A container or a scope that is open.
pub const Open = struct {
    /// `flex`: a box of the region being recorded. `cell`: a `custom` leaf being painted, which
    /// places its children as a column from its top-left. `layer`: a column as big as the window.
    kind: enum { column, row, scope, flex, cell, layer },
    /// The id scope inside.
    scope: Id,
    /// The paint-key scope of children with no id.
    key: u64,
    /// The content box's top-left (inside the padding).
    x: f32 = 0,
    y: f32 = 0,
    /// The content width available.
    avail: f32 = 0,
    /// Used along the main axis so far, gaps included.
    main: f32 = 0,
    /// The largest extent across.
    cross: f32 = 0,
    count: u32 = 0,
    style: Container = .{},
    /// How far down it goes in the window, if it has a place of its own. Without one, to the window's bottom.
    bottom: ?f32 = null,
    /// For `layer`: its end takes the clip away that it came with.
    clip: bool = false,
    /// What the list's opacity was before it, if it has one of its own: its end sets it back.
    faded: ?f32 = null,
    /// For `flex`: its node in the region's tree, and whether it is the region's outermost box.
    node: u32 = 0,
    root: bool = false,
};

/// See `Ui.column`.
pub fn column(ui: *Ui, style: Container) void {
    if (ui.flexible()) {
        const nodes = ui.region.tree.nodes.items;
        const parent = ui.container().node;
        const in_row = parent < nodes.len and nodes[parent].dir == .row;
        return ui.flex(.{ .dir = .column, .w = if (in_row) .fit else .grow, .pad = style.pad, .gap = style.gap, .align_x = style.@"align", .opacity = style.opacity });
    }
    open(ui, .column, style);
}

/// See `Ui.row`.
pub fn row(ui: *Ui, style: Container) void {
    if (ui.flexible()) return ui.flex(.{ .dir = .row, .pad = style.pad, .gap = style.gap, .opacity = style.opacity });
    open(ui, .row, style);
}

/// See `Ui.layer`.
pub fn layer(ui: *Ui, key: []const u8) void {
    if (ui.region.recording or ui.region.painting) {
        // A scope keeps `end` balanced.
        ui.fail(error.BadLayout);
        return ui.scope(key);
    }
    if (!push(ui)) return;
    const id = id_mod.of(ui.stack[ui.depth - 2].scope, key);
    ui.stack[ui.depth - 1] = .{ .kind = .layer, .scope = id, .key = id ^ layer_domain, .avail = @floatFromInt(ui.info.size[0]) };
}

/// See `Ui.columnAt`.
pub fn columnAt(ui: *Ui, key: anytype, rect: draw.Rect, style: ColumnAt) void {
    if (ui.region.recording) {
        // A scope keeps `end` balanced.
        ui.fail(error.BadLayout);
        return ui.scope(key);
    }
    if (!push(ui)) return;
    const id = id_mod.ofValue(ui.stack[ui.depth - 2].scope, key);
    const pad = @max(style.pad, 0);
    const clip = style.clip and if (ui.list.pushClip(rect)) |_| true else |e| blk: {
        ui.fail(e);
        break :blk false;
    };
    ui.stack[ui.depth - 1] = .{
        .kind = .layer,
        .scope = id,
        .key = id ^ layer_domain,
        .x = rect.x + pad,
        .y = rect.y + pad,
        .avail = @max(rect.w - 2 * pad, 0),
        .bottom = rect.bottom() - pad,
        .clip = clip,
        .faded = fade(ui, style.opacity),
        .style = .{ .gap = @max(style.gap, 0), .@"align" = style.@"align" },
    };
}

/// See `Ui.end`.
pub fn end(ui: *Ui) void {
    if (ui.overflow > 0) {
        ui.overflow -= 1;
        return;
    }
    if (ui.depth <= 1) return ui.fail(error.Unbalanced);
    const done = ui.stack[ui.depth - 1];
    // A `custom` painting closed more than it opened: its box stays open until it returns.
    if (done.kind == .cell) return ui.fail(error.Unbalanced);
    ui.depth -= 1;
    if (done.faded) |before| ui.list.opacity = before;
    switch (done.kind) {
        .scope => return,
        .layer => {
            if (done.clip) ui.list.popClip() catch ui.fail(error.OutOfMemory);
            return;
        },
        .flex => {
            ui.region.close(done.node);
            if (done.root) flex_mod.finishRegion(ui);
            return;
        },
        else => {},
    }
    const parent = ui.container();
    const pad = done.style.pad;
    // A column fills its parent column's width (so its own children can centre in it); in
    // a row it is as wide as its widest child.
    const outer: [2]f32 = switch (done.kind) {
        .column => .{ (if (parent.kind == .row) done.cross else done.avail) + 2 * pad, done.main + 2 * pad },
        else => .{ done.main + 2 * pad, done.cross + 2 * pad },
    };
    _ = advance(ui, parent, outer[0], outer[1], false);
}

fn open(ui: *Ui, kind: @FieldType(Open, "kind"), style: Container) void {
    const parent = ui.container();
    const at = peek(ui, parent);
    const index = parent.count;
    if (!push(ui)) return;
    const pad = @max(style.pad, 0);
    ui.stack[ui.depth - 1] = .{
        .kind = kind,
        .scope = ui.stack[ui.depth - 2].scope,
        .key = std.hash.Wyhash.hash(parent.key, std.mem.asBytes(&index)),
        .x = at[0] + pad,
        .y = at[1] + pad,
        .avail = @max(at[2] - 2 * pad, 0),
        .bottom = if (parent.bottom) |b| b - pad else null,
        .faded = fade(ui, style.opacity),
        .style = .{ .pad = pad, .gap = @max(style.gap, 0), .@"align" = style.@"align" },
    };
}

fn fade(ui: *Ui, opacity: f32) ?f32 {
    return if (opacity == 1) null else ui.list.fade(opacity);
}

/// Makes room for one more on the stack. False when they lie too deep: then `end` counts it off again.
pub fn push(ui: *Ui) bool {
    if (ui.depth == types.max_depth) {
        ui.overflow += 1;
        ui.fail(error.TooDeep);
        return false;
    }
    ui.depth += 1;
    return true;
}

/// Where the next child of `c` starts, and the width it may take.
pub fn peek(ui: *Ui, c: *const Open) [3]f32 {
    _ = ui;
    const gap: f32 = if (c.count > 0) c.style.gap else 0;
    return switch (c.kind) {
        .row => .{ c.x + c.main + gap, c.y, @max(c.avail - c.main - gap, 0) },
        else => .{ c.x, c.y + c.main + gap, c.avail },
    };
}

/// Places a child of `w` × `h` in `c` and returns its rectangle.
pub fn advance(ui: *Ui, c: *Open, w: f32, h: f32, aligned: bool) draw.Rect {
    const at = peek(ui, c);
    const gap: f32 = if (c.count > 0) c.style.gap else 0;
    var x = at[0];
    if (aligned and c.kind == .column) switch (c.style.@"align") {
        .start => {},
        .center => x += @max(c.avail - w, 0) / 2,
        .end => x += @max(c.avail - w, 0),
    };
    c.count += 1;
    switch (c.kind) {
        .row => {
            c.main += gap + w;
            c.cross = @max(c.cross, h);
        },
        else => {
            c.main += gap + h;
            c.cross = @max(c.cross, w);
        },
    }
    return .{ .x = x, .y = at[1], .w = w, .h = h };
}

/// The paint key of the next child of `c`.
pub fn childKey(ui: *Ui, c: *const Open) u64 {
    _ = ui;
    return std.hash.Wyhash.hash(c.key ^ 0x7465_7874, std.mem.asBytes(&c.count));
}
