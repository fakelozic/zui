//! The small symbols most apps need, all of one kind: lines 2 wide with round ends, on a field of 24.

const std = @import("std");

/// A small symbol in one colour, for a button, a row or a field. `Icons.symbol` paints one. Meant for 14 to 32 pixels or so; its
/// lines go onto whole pixels at each size. What they mean is what people know from other apps; an app that means
/// something else brings its own (`Icons.own`).
pub const Symbol = enum {
    /// Closes, or takes away.
    close,
    /// Done, or chosen.
    check,
    /// Adds.
    plus,
    /// Takes one away.
    minus,
    /// Opens upwards, or one step up.
    up,
    /// Opens downwards, or one step down.
    down,
    /// One step back.
    left,
    /// One step on, or goes deeper.
    right,
    /// Moves up.
    arrow_up,
    /// Moves down.
    arrow_down,
    /// Goes back.
    arrow_left,
    /// Goes on.
    arrow_right,
    /// Opens what else there is.
    more,
    /// Opens the menu.
    menu,
    /// Searches.
    search,
    /// Settings.
    gear,
    /// Sets a few things right here.
    sliders,
    /// Shows only some.
    filter,
    /// Deletes.
    trash,
    /// Changes the words.
    pencil,
    /// Copies.
    copy,
    /// Cuts out.
    cut,
    /// Pastes.
    paste,
    /// Takes back the last step.
    undo,
    /// Does it again.
    redo,
    /// Loads again.
    refresh,
    /// Brings it here.
    download,
    /// Sends it there.
    upload,
    /// Opens in another app.
    outside,
    /// A link.
    link,
    /// A folder.
    folder,
    /// A file.
    file,
    /// The first page, or the own folder.
    home,
    /// Mail.
    mail,
    /// A day.
    calendar,
    /// A time, or what was.
    clock,
    /// A person.
    person,
    /// Likes it. Filled it is `star_on`.
    star,
    /// Liked.
    star_on,
    /// Keeps it in place.
    pin,
    /// Locked.
    lock,
    /// Not locked.
    unlock,
    /// Shows what is hidden.
    eye,
    /// Hides it.
    eye_off,
    /// Says more.
    info,
    /// Helps.
    question,
    /// Be careful.
    warning,
    /// Messages.
    bell,
    /// Light.
    sun,
    /// Dark.
    moon,
    /// Plays.
    play,
    /// Pauses.
    pause,
    /// Stops.
    stop,
    /// The next one.
    next,
    /// The one before.
    previous,
    /// Sound.
    sound,
    /// No sound.
    sound_off,
    /// Fills the screen.
    full_screen,
    /// Leaves the full screen.
    small_screen,
    /// Shows or hides the side.
    sidebar,
    /// As a list.
    list,
    /// As tiles.
    grid,

    /// The most bytes `svg` writes.
    pub const room = 1024;

    /// Its drawing, a whole SVG file, black. `px` is how wide it will be: from 18 pixels on, its lines are a whole number of them
    /// wide, or those of a circle would look thinner than those of a box.
    pub fn svg(s: Symbol, px: u32, buf: *[room]u8) []const u8 {
        const size: f32 = @floatFromInt(@max(px, 1));
        const line = if (px < 18) 2 else @round(size / 12) * 24 / size;
        return std.fmt.bufPrint(buf, "<svg viewBox='0 0 24 24' fill='none' stroke='#000' stroke-width='{d:.3}' stroke-linecap='round' stroke-linejoin='round'>{s}</svg>", .{ line, s.lines() }) catch unreachable;
    }

    fn lines(s: Symbol) []const u8 {
        return switch (s) {
            .close => "<path d='M6 6l12 12M18 6L6 18'/>",
            .check => "<path d='M5 12.5l4.5 4.5L19 7.5'/>",
            .plus => "<path d='M12 5v14M5 12h14'/>",
            .minus => "<path d='M5 12h14'/>",
            .up => "<path d='M6 15l6-6 6 6'/>",
            .down => "<path d='M6 9l6 6 6-6'/>",
            .left => "<path d='M15 6l-6 6 6 6'/>",
            .right => "<path d='M9 6l6 6-6 6'/>",
            .arrow_up => "<path d='M12 19V5M6 11l6-6 6 6'/>",
            .arrow_down => "<path d='M12 5v14M6 13l6 6 6-6'/>",
            .arrow_left => "<path d='M19 12H5M11 6l-6 6 6 6'/>",
            .arrow_right => "<path d='M5 12h14M13 6l6 6-6 6'/>",
            .more => "<g fill='#000' stroke='none'><circle cx='5' cy='12' r='1.75'/><circle cx='12' cy='12' r='1.75'/><circle cx='19' cy='12' r='1.75'/></g>",
            .menu => "<path d='M4 6h16M4 12h16M4 18h16'/>",
            .search => "<circle cx='10.5' cy='10.5' r='6.5'/><path d='M15.25 15.25L20.5 20.5'/>",
            .gear => "<path d='M10.11 5.16L10.38 2.54L13.62 2.54L13.89 5.16L15.50 5.82L17.54 4.16L19.84 6.46L18.18 8.50L18.84 10.11L21.46 10.38L21.46 13.62L18.84 13.89L18.18 15.50L19.84 17.54L17.54 19.84L15.50 18.18L13.89 18.84L13.62 21.46L10.38 21.46L10.11 18.84L8.50 18.18L6.46 19.84L4.16 17.54L5.82 15.50L5.16 13.89L2.54 13.62L2.54 10.38L5.16 10.11L5.82 8.50L4.16 6.46L6.46 4.16L8.50 5.82z'/><circle cx='12' cy='12' r='2.75'/>",
            .sliders => "<path d='M4 7h8M18 7h2M4 17h2M12 17h8'/><circle cx='15' cy='7' r='3'/><circle cx='9' cy='17' r='3'/>",
            .filter => "<path d='M4 5h16l-6 7.5V18l-4 2v-7.5z'/>",
            .trash => "<path d='M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13M10 11v5M14 11v5'/>",
            .pencil => "<path d='M4 20l1-5L16 4l4 4L9 19zM13 7l4 4'/>",
            .copy => "<rect x='9' y='9' width='11' height='11' rx='2'/><path d='M15 9V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v7a2 2 0 0 0 2 2h3'/>",
            .cut => "<circle cx='6' cy='6.5' r='2.5'/><circle cx='6' cy='17.5' r='2.5'/><path d='M8.2 7.9L20 17M8.2 16.1L20 7'/>",
            .paste => "<rect x='5' y='5' width='14' height='16' rx='2'/><rect fill='#000' x='9' y='3' width='6' height='4' rx='1'/>",
            .undo => "<path d='M9 14L4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11'/>",
            .redo => "<path d='M15 14l5-5-5-5M20 9H9.5a5.5 5.5 0 0 0 0 11H13'/>",
            .refresh => "<path d='M20 12a8 8 0 1 1-2.34-5.66L20 8.5M20 4v4.5h-4.5'/>",
            .download => "<path d='M12 4v11M7 10.5l5 5 5-5M4 20h16'/>",
            .upload => "<path d='M12 15.5V4M7 9l5-5 5 5M4 20h16'/>",
            .outside => "<path d='M14 4h6v6M20 4l-9 9M18 14v4a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h4'/>",
            .link => "<path d='M10 14a4 4 0 0 0 5.7 0l3.3-3.3a4 4 0 0 0-5.7-5.7L12 6.3M14 10a4 4 0 0 0-5.7 0L5 13.3A4 4 0 0 0 10.7 19L12 17.7'/>",
            .folder => "<path d='M3 18V6a2 2 0 0 1 2-2h4l2.5 3H19a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z'/>",
            .file => "<path d='M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8zM14 3v5h5'/>",
            .home => "<path d='M3 11.5L12 4l9 7.5M5.5 10v10h13V10M9.5 20v-6h5v6'/>",
            .mail => "<rect x='3' y='5' width='18' height='14' rx='2'/><path d='M3.5 7l8.5 6 8.5-6'/>",
            .calendar => "<rect x='4' y='5' width='16' height='16' rx='2'/><path d='M4 10h16M8 3v4M16 3v4'/>",
            .clock => "<circle cx='12' cy='12' r='9'/><path d='M12 7v5l3.5 2'/>",
            .person => "<circle cx='12' cy='8' r='4'/><path d='M4 20.5a8 6.5 0 0 1 16 0'/>",
            .star => "<path d='M12.00 3.30L14.41 9.28L20.84 9.73L15.90 13.87L17.47 20.12L12.00 16.70L6.53 20.12L8.10 13.87L3.16 9.73L9.59 9.28z'/>",
            .star_on => "<path fill='#000' d='M12.00 3.30L14.41 9.28L20.84 9.73L15.90 13.87L17.47 20.12L12.00 16.70L6.53 20.12L8.10 13.87L3.16 9.73L9.59 9.28z'/>",
            .pin => "<path d='M8 3h8l-1 7 3.5 4h-13L9 10zM12 14v7'/>",
            .lock => "<rect x='5' y='11' width='14' height='10' rx='2'/><path d='M8 11V8a4 4 0 0 1 8 0v3'/>",
            .unlock => "<rect x='5' y='11' width='14' height='10' rx='2'/><path d='M8 11V7a4 4 0 0 1 7.6-1.7'/>",
            .eye => "<path d='M2.5 12C5 7.5 8 5.5 12 5.5s7 2 9.5 6.5c-2.5 4.5-5.5 6.5-9.5 6.5S5 16.5 2.5 12z'/><circle cx='12' cy='12' r='3'/>",
            .eye_off => "<path d='M2.5 12C5 7.5 8 5.5 12 5.5s7 2 9.5 6.5c-2.5 4.5-5.5 6.5-9.5 6.5S5 16.5 2.5 12z'/><path d='M4 3.5l16 17'/>",
            .info => "<circle cx='12' cy='12' r='9'/><path d='M12 11.5v5'/><g fill='#000' stroke='none'><circle cx='12' cy='7.75' r='1.25'/></g>",
            .question => "<circle cx='12' cy='12' r='9'/><path d='M9.5 9.75a2.5 2.5 0 1 1 3.7 2.2c-.8.45-1.2.9-1.2 1.8'/><g fill='#000' stroke='none'><circle cx='12' cy='16.75' r='1.25'/></g>",
            .warning => "<path d='M12 4l9 16H3zM12 10v4'/><g fill='#000' stroke='none'><circle cx='12' cy='16.75' r='1.25'/></g>",
            .bell => "<path d='M4 17h16M6 17v-6a6 6 0 0 1 12 0v6M10 20.5h4'/>",
            .sun => "<circle cx='12' cy='12' r='4'/><path d='M12 2.5v2M12 19.5v2M2.5 12h2M19.5 12h2M5.3 5.3l1.4 1.4M17.3 17.3l1.4 1.4M5.3 18.7l1.4-1.4M17.3 6.7l1.4-1.4'/>",
            .moon => "<path d='M20.5 14A8.75 8.75 0 1 1 10 3.5 7 7 0 0 0 20.5 14z'/>",
            .play => "<g fill='#000' stroke='none'><path d='M7 4.9v14.2a1 1 0 0 0 1.5.85l11.6-7.1a1 1 0 0 0 0-1.7L8.5 4.05A1 1 0 0 0 7 4.9z'/></g>",
            .pause => "<g fill='#000' stroke='none'><rect x='6' y='5' width='4' height='14' rx='1'/><rect x='14' y='5' width='4' height='14' rx='1'/></g>",
            .stop => "<g fill='#000' stroke='none'><rect x='6' y='6' width='12' height='12' rx='2'/></g>",
            .next => "<g fill='#000' stroke='none'><path d='M5 5.5v13a.8.8 0 0 0 1.25.65L15.5 12.65a.8.8 0 0 0 0-1.3L6.25 4.85A.8.8 0 0 0 5 5.5z'/><rect x='17' y='5' width='2' height='14' rx='0.5'/></g>",
            .previous => "<g fill='#000' stroke='none'><path d='M19 5.5v13a.8.8 0 0 1-1.25.65L8.5 12.65a.8.8 0 0 1 0-1.3l9.25-6.5A.8.8 0 0 1 19 5.5z'/><rect x='5' y='5' width='2' height='14' rx='0.5'/></g>",
            .sound => "<path fill='#000' d='M4 9.5h3.5L12 5.5v13l-4.5-4H4z'/><path d='M15.5 9.5a4 4 0 0 1 0 5M18.2 7a8 8 0 0 1 0 10'/>",
            .sound_off => "<path fill='#000' d='M4 9.5h3.5L12 5.5v13l-4.5-4H4z'/><path d='M16 9.5l5 5M21 9.5l-5 5'/>",
            .full_screen => "<path d='M4 9V4h5M15 4h5v5M20 15v5h-5M9 20H4v-5'/>",
            .small_screen => "<path d='M9 4v5H4M20 9h-5V4M15 20v-5h5M4 15h5v5'/>",
            .sidebar => "<rect x='3' y='4' width='18' height='16' rx='2'/><path d='M9 4v16'/>",
            .list => "<path d='M9 6h11M9 12h11M9 18h11'/><g fill='#000' stroke='none'><circle cx='4.5' cy='6' r='1.25'/><circle cx='4.5' cy='12' r='1.25'/><circle cx='4.5' cy='18' r='1.25'/></g>",
            .grid => "<rect x='4' y='4' width='6' height='6' rx='1'/><rect x='14' y='4' width='6' height='6' rx='1'/><rect x='4' y='14' width='6' height='6' rx='1'/><rect x='14' y='14' width='6' height='6' rx='1'/>",
        };
    }
};

test "every symbol is a drawing with nothing missing, and has room" {
    const svg_ = @import("svg.zig");
    for (std.enums.values(Symbol)) |s| for ([_]u32{ 0, 16, 20, 2000 }) |px| {
        var buf: [Symbol.room]u8 = undefined;
        var d: svg_.Drawing = try .read(std.testing.allocator, s.svg(px, &buf));
        defer d.deinit();
        try std.testing.expect(!d.lacks);
    };
}
