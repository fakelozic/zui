# Motion: `zui.motion`

Use `zui.motion` to animate a selection, fling a list or stagger the parts of
a card. Run the [motion example](../../examples/motion/main.zig) to try these
interactions in a window, and [moves](../../examples/moves/main.zig) for what a whole
app needs: cards that come, go and change places, and one that opens into a page. The [curves example](../../examples/curves/main.zig)
uses the same calculations without the widget layer.

**A value depends only on its last edit and the time you ask for.** A late
frame samples the motion at the current time. A 60 Hz display and a 240 Hz
display show the same position at the same instant, and a test can jump
straight to that instant without rendering the preceding frames.

## What to use

| You want | Use |
|---|---|
| something to go to a place, and be able to change its mind | `Track.to`: a spring. In a view, `Ui.animate` |
| something to follow a drag, then fly on | `Track.jump`, `Grip`, `Track.fling`, `Track.keepWithin`. In a view, `Ui.handle`, `Ui.dragged`, `Ui.followWithin` |
| a colour or a rectangle that can change its mind | `Tracks`. In a view, `Ui.animateAll` |
| a part of the window that fades in or out with all that is in it | `.opacity` of `Ui.column`, `row`, `flex` and `columnAt` |
| parts that come one after the other, or overlap | `Part` with `after`, `with`, `overlap`, `stagger`. In a view, `Ui.progress` |
| a value through several points, with pauses | `Keyframes`. In a view, `Ui.show` |
| something that comes round again, such as a light over what is still loading | `round` for the origin of a `Part` or of `Keyframes`. In a view, `Ui.round` |
| to pause, seek or slow down a sequence | `Clock` |
| a curve from a design, as CSS writes it | `.{ .bezier = .{ 0.2, 0, 0, 1 } }` for a `Part`, a `Key` or a tween |
| a fixed time and an easing curve | `Track.tween`; prefer a spring for anything that can be interrupted |
| many properties from one value | `mix`, `Sample.map`; `Pose` for a turn, a scale or a slant |

Hover and press need nothing: the widgets fade by themselves ([ui](ui.md#the-button)).

## In a view

In the [motion example](../../examples/motion/main.zig), choose **Smooth**, **Snappy** or **Bouncy**
to try that spring on the moving highlight. Change the selection mid-flight to feel how the next
spring picks up the current position and velocity. The app keeps one `Track` for the highlight.

<!-- snippet: examples/motion/main.zig#selection -->
```zig
/// Each choice demonstrates its spring on the way to the new position.
fn selection(ui: *zui.Ui, s: *State) void {
    const row = ui.place(@min(ui.available(), 496), 46);
    const inside = row.inset(5);
    const width = inside.w / presets.len;
    const chosen = s.item;
    s.selection.spring = presets[chosen].spring;
    const x = ui.animate(&s.selection, @as(f32, @floatFromInt(chosen)) * width);
    highlight(ui, row, inside, width, x);
    for (presets, 0..) |preset, i| {
        const left = inside.x + @as(f32, @floatFromInt(i)) * width;
        const slot: draw.Rect = .{ .x = left, .y = inside.y, .w = width, .h = inside.h };
        if (presetButton(ui, preset, slot, i == chosen)) s.item = i;
    }
}
```

`Ui.animate` asks for frames until the track rests, then stops asking. A window with nothing
moving sleeps. Two things that move independently need two tracks.

| Call | What it does |
|---|---|
| `animate(&track, target)` | springs to `target`; returns the value now |
| `animateAll(&tracks, target)` | the same for a colour, a rectangle, a point |
| `follow(&track)` | where a track you set going yourself is now |
| `followWithin(&track, min, max)` | the same for a fling, which springs back at either end |
| `progress(part, origin)` | how far a part of a sequence has got, 0 to 1 |
| `round(origin, every)` | when the round that runs now began, for what comes again |
| `show(sample)` | the value of any sample, such as a keyframe's |
| `request(next)` | asks for the next frame, or for one at a time |
| `time()` | this frame's time |
| `eventTime()` | when the click or drag this build reacts to happened |

**Give edits the event's time.** `animate` does. When you edit a track yourself, or note when a sequence
started, use `ui.eventTime()` and not `ui.time()`. A click at 95 ms that is first seen by a frame at
100 ms then starts its motion at 95 ms, at every frame rate. This is the one mistake that looks right
and isn't; a replay at two rates finds it ([below](#when-a-motion-is-wrong)).

**Waiting costs nothing.** A sample says what it needs next: `.rest`, `.frame`, or `.at` a time. A notice
that stays for two seconds asks to be woken once, at the end of them. `Ui` takes the soonest need of the
frame, and only of this frame: something you stop drawing keeps nothing awake.

**Reduced motion.** With `zui.run`'s `.motion = false`, or after `ui.setMotion(false)`, `animate`,
`follow`, `followWithin` and `progress` give the end at once, also for what is half way. `show` takes
your sample as it is, because only you know what the end means: a notice should still stay its two
seconds.

**Pictures are made for even times.** An app wakes a little sooner or later for each picture than the screen shows them, and what moves
would be that much off its place. So while something moves, `ui.time()` goes on by whole steps of the screen and only slowly follows the
clock ([the loop of your own](surfaces.md#when-a-picture-is-for) has `Surface.pictureTime` for it).

## Things that come, go and change places

In the [moves example](../../examples/moves/main.zig) each card keeps a `Tracks(draw.Rect)`: four tracks, each with a speed of its own.
Shuffle the cards twice quickly: they turn round in the middle and nothing jumps.

<!-- snippet: examples/moves/main.zig#list -->
```zig
/// Every card glides to its place. One that leaves is kept until nothing of it is seen any more.
fn list(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = pad, .gap = 12 });
    defer ui.end();
    buttons(ui, s);

    const wide: f32 = @floatFromInt(ui.info.size[0]);
    var slot: draw.Rect = .{ .x = pad, .y = ui.place(0, 0).y, .w = wide - 2 * pad, .h = high };
    // While the window is resized the cards go with its edge, and don't glide after it.
    const resized = s.wide != ui.info.size[0];
    s.wide = ui.info.size[0];

    for (s.cards[0..s.len]) |*c| {
        if (c.place == null) c.place = motion.Tracks(draw.Rect).init(slot, .{ .tolerance = .pixels }) catch unreachable; // finite
        const place = &c.place.?;
        // The others close the gap at once: one that leaves has no slot.
        if (c.leaving) {
            card(ui, s, c, ui.animateAll(place, place.end()));
            continue;
        }
        if (resized) place.jump(slot) catch unreachable; // finite
        card(ui, s, c, ui.animateAll(place, slot));
        slot.y += high + gap;
    }

    var kept: usize = 0;
    for (s.cards[0..s.len]) |c| {
        if (c.leaving and c.here.target == 0 and c.here.sample(ui.time()).next == .rest) continue;
        s.cards[kept] = c;
        kept += 1;
    }
    s.len = kept;
}
```

Three things are easy to get wrong:

- **What leaves has to be kept.** Something that isn't built isn't there. So mark it, let it fade, and take it out of the list once its track rests.
  It takes presses until then, as `opacity` is only for the eye: switch its controls off.
- **Give each its own id** (`columnAt(card.id, …)`), not its number in the list. Otherwise two cards that change places change their buttons too.
- **Tell a resize from a move.** What sits at the window's edge has to go with it and not after it: `jump`.

## There and back again

A page that opens in parts should close the same way backwards, also when it is turned round in the middle, and also by hand. Give the parts a
clock that can go back: a `Track`. How far the page is open says how far the sequence is.

<!-- snippet: examples/moves/main.zig#page -->
```zig
/// The parts of the page, on the way from closed to open. The same way is gone back when it closes, by itself or under the hand.
const way = ms(400);
const grown: motion.Part = .{ .length = ms(360), .curve = .linear }; // the spring has the curve already
const filled: motion.Part = .{ .start = ms(160), .length = ms(240), .curve = .linear };

/// The page of a card: it grows out of the card, and goes back into it.
fn page(ui: *zui.Ui, s: *State) void {
    const c = s.find(s.opened orelse return) orelse return;
    // Closed, and back in its card: asked before it is built, so that it isn't there in the last picture.
    if (s.open.target == 0 and s.open.sample(ui.time()).next == .rest) {
        s.opened = null;
        return;
    }
    const m = ui.modal("page", .{});
    defer ui.end();
    if (m.left) s.open.to(0, ui.eventTime()) catch unreachable; // Escape
    const wide: f32 = @floatFromInt(ui.info.size[0]);
    const tall: f32 = @floatFromInt(ui.info.size[1]);

    // Pulled down by its upper edge it closes as far as the hand goes, and goes on with the hand's speed.
    const hold = ui.handle("pull", .{ .w = wide, .h = 64 });
    while (ui.dragged(hold)) |d| switch (d.phase) {
        .grab => {
            s.open.stop(ui.eventTime());
            s.held_from = s.open.value(ui.eventTime());
        },
        .move => s.open.jump(motion.unit(s.held_from - d.dy / tall)) catch unreachable, // finite
        .release => {
            const speed = -d.velocity[1] / tall;
            const close = speed < -0.5 or (speed < 0.5 and s.open.value(ui.eventTime()) < 0.5);
            s.open.throwTo(if (close) 0 else 1, speed, ui.eventTime()) catch unreachable; // finite
        },
        .cancel => s.open.to(1, ui.eventTime()) catch unreachable, // 1 is a number
    };

    const open = ui.follow(&s.open);
    // How far the page is open is the clock of its parts.
    const at: u64 = @round(motion.unit(open.value) * @as(f32, @floatFromInt(way)));
    const r = motion.mix(c.place.?.value(ui.time()), draw.Rect{ .w = wide, .h = tall }, grown.sample(0, at).value);
    const shown = filled.sample(0, at).value;
    box(ui, "sheet", r, .{ .radius = 12, .exponent = ui.theme.exponent, .fill = motion.mix(ui.theme.normal.fill, ui.theme.background, shown) }, .{ .dy = 6, .blur = 24, .color = .hexAlpha(0x000000, 0.35) });
    inside(ui, s, c, r, shown);
}
```

Ask whether it is over **before** you build it, as here. Asked afterwards, the page is still in the last picture, and as nothing moves any more there is no
next one: it would lie over the window, unseen, until something else happens.

The hand moves the track with `jump`, and `throwTo` goes on with the hand's speed. The parts know nothing of it. The same works for what goes along with
scrolling: the offset is the clock.

## The maths alone

No `Ui` is needed. `Track` is 112 bytes of plain data; keep it, copy it, compare it:

<!-- snippet: src/motion/docs_test.zig#reversal -->
```zig
test "a selection that changes its mind" {
    // In logical pixels, so it rests once it is within a twentieth of one.
    var x: motion.Track = try .init(0, .{ .spring = .snappy, .tolerance = .pixels });

    const pressed = ms(1000); // any monotonic time
    try x.to(240, pressed);

    // 95 ms later the user picks another item. The frame that shows it may come later: give the
    // time of the click, not of the frame.
    const changed = pressed + ms(95);
    const before = x.sample(changed);
    try x.to(80, changed);
    const after = x.sample(changed);
    try testing.expectEqual(before.value, after.value); // it doesn't jump
    try testing.expectEqual(before.velocity, after.velocity); // nor does its speed

    // At any later time, in any order, as often as you like:
    switch (x.sample(changed + ms(73)).next) {
        .frame => {}, // moving: draw again at the next frame
        .at => unreachable, // waiting: sleep until then
        .rest => unreachable, // there: sleep until something happens
    }
    const end = x.sample(changed + ms(2000));
    try testing.expectEqual(@as(f32, 80), end.value); // exactly
    try testing.expectEqual(motion.Next.rest, end.next);
}
```

Any renderer will do. This one draws with characters:

<!-- snippet: examples/curves/main.zig#own-renderer -->
```zig
/// Anything that can draw can use a track: this renderer knows characters, not pixels.
const Plot = struct {
    out: *std.Io.Writer,
    from: f32,
    to: f32,

    const width = 56;

    /// One line per `step` of time until the track rests. Samples are only read, so the same track
    /// can be drawn again, at other times, or by someone else at once.
    fn track(p: Plot, t: motion.Track, start: u64, step: u64) !void {
        var now = start;
        while (true) : (now += step) {
            const s = t.sample(now);
            var line: [width]u8 = @splat(' ');
            line[0] = '|';
            line[width - 1] = '|';
            const x = motion.unit(motion.unmix(p.from, p.to, s.value)) * (width - 1);
            line[@round(x)] = 'o';
            try p.out.print("{d: >5} ms  {s}  {d: >7.1}  {d: >8.1}/s\n", .{ (now - start) / std.time.ns_per_ms, &line, s.value, s.velocity });
            if (s.next == .rest) return;
        }
    }
};
```

The rules, for every part of the layer:

- **Times** are absolute `u64` nanoseconds of one monotonic clock you choose. `ms(95)` writes them.
- **Velocities** are per second, in the value's own units.
- **Reading never changes anything.** `sample` any time, in any order, as often as you like.
- **Edits** are `to`, `throwTo`, `fling`, `tween`, `jump`, `stop`, `finish` and `keepWithin`. Each starts
  from the exact value the track had at the time you give, and `to` and `fling` from its velocity too.
  Giving `to` the target it already has changes nothing, so call it every frame.
- **A track knows only its last edit.** Asked about a time before it, it answers with where that edit
  started. To see earlier, play the events again.
- **Rest is for good.** A spring rests once it is within its `Tolerance` of the target, in place and in
  speed, for all later time; then it is exactly on the target. `.pixels` is a twentieth of a pixel,
  `.unit` a thousandth, for values from 0 to 1. Pick the one your values are in.
- **Errors** come from values that can't be used (not a number, a bounce of 1). The track is then as it
  was. In a view the frame fails with `error.BadMotion`, in debug and safe builds.
- **No memory** is allocated, no clock is read, and no state is kept outside what you pass.

Springs are described by how long they seem to take and how much they bounce: `.smooth`, `.snappy`,
`.bouncy`, or `.{ .duration = ms(300), .bounce = 0.1 }`. `Spring.physical` takes mass, stiffness and
damping.

## Dragging and throwing

A handle is an area that can be dragged. It draws nothing. Take what happened to it in a loop:

<!-- snippet: examples/motion/main.zig#drag -->
```zig
/// A puck on a rail: drag it, throw it, catch it.
fn rail(ui: *zui.Ui, s: *State) void {
    const at = ui.place(rail_length + puck, puck);
    box(ui, "rail", .{ .x = at.x, .y = at.y + puck / 2 - 2, .w = at.w, .h = 4 }, .{ .radius = 2, .fill = ui.theme.normal.border }, null);

    const knob = ui.handle("puck", .{ .x = at.x + s.puck.value(ui.time()), .y = at.y, .w = puck, .h = puck });
    while (ui.dragged(knob)) |d| switch (d.phase) {
        // Caught: it stops where it was at that moment.
        .grab => {
            s.puck.stop(ui.eventTime());
            s.held_from = s.puck.value(ui.eventTime());
        },
        .move => s.puck.jump(std.math.clamp(s.held_from + d.dx, 0, rail_length)) catch unreachable, // finite
        // Thrown with the hand's speed.
        .release => s.puck.fling(d.velocity[0], .{}, ui.eventTime()) catch unreachable, // finite
        // Taken away (Escape, or the compositor): back to where it was.
        .cancel => s.puck.to(s.held_from, ui.eventTime()) catch unreachable, // finite
    };
    // Slowing down, or past an end and on its way back.
    const x = ui.followWithin(&s.puck, 0, rail_length).value;
    box(ui, "puck", .{ .x = at.x + x, .y = at.y, .w = puck, .h = puck }, .{
        .radius = puck / 2,
        .exponent = 2,
        .fill = if (knob.held) ui.theme.primary.pressed else if (knob.hovered) ui.theme.primary.hover else ui.theme.primary.fill,
    }, .{ .dy = 3, .blur = 10, .color = .hexAlpha(0x000000, 0.4) });
}
```

If the release carries a new position, the view receives a final `.move` before `.release`.
The speed at release comes from the pointer's own events. Repeating the last position adds no
speed sample. A puck held still before release has no speed. Clicks and drag updates arrive in
input order even if they share a timestamp or the widgets appear in a different order.
Consecutive moves can merge, but a click between two moves
keeps them separate.

Ask with `dragged` in every build that has the handle. What a build doesn't ask for is thrown away, so that it
holds up nothing else, and the drag is over. A view that had taken its beginning gets a `.cancel` when it asks
again.

Past an end, the fling becomes a spring from the exact moment and speed it passed it, even if no frame
was there to see it. When an end moves (a list gets shorter), what rests outside or is on its way there is brought back too. What the hand holds
stays where it is: a track that was put to its place with `jump` or `stop`, until it is given somewhere to go. The same without a `Ui`:

<!-- snippet: src/motion/docs_test.zig#fling -->
```zig
/// A list's offset after the finger lets go, kept between its ends.
const Scroll = struct {
    offset: motion.Track = .{ .tolerance = .pixels },
    grip: motion.Grip = .{},
    end: f32 = 900,

    fn dragged(s: *Scroll, to: f32, at: u64) !void {
        s.grip.add(at, to);
        try s.offset.jump(to);
    }

    fn released(s: *Scroll, at: u64) !void {
        try s.offset.fling(s.grip.velocity(at), .{}, at);
        s.grip.reset();
    }

    fn frame(s: *Scroll, now: u64) !motion.Sample {
        // Past an end it springs back, from the moment and speed it passed it.
        _ = try s.offset.keepWithin(0, s.end, now);
        return s.offset.sample(now);
    }
};
```

## One thing after another

A `Part` has a start, a length and a curve. Make the next one from the last:

<!-- snippet: examples/motion/main.zig#timeline -->
```zig
/// The card rises, the title follows before it is there, then the bars grow one after the other.
pub const rise: motion.Part = .{ .length = ms(260) };
const title = rise.overlap(ms(120), ms(200));
const bar = title.overlap(ms(80), ms(300));
const bar_step = ms(45);
/// A second after the last bar, the star pops in. Until then nothing moves and nothing is drawn.
pub const star: motion.Part = .{ .start = bar.stagger(rain.len - 1, bar_step).end() + ms(1000), .length = ms(320), .curve = back };

/// How far a part has got: all the way, for a card that was never played.
fn progress(ui: *zui.Ui, part: motion.Part, played: ?u64) f32 {
    return if (played) |origin| ui.progress(part, origin) else 1;
}
```

The app keeps one number, when the sequence started, and samples each part with it. Starting over is
setting that number again. `Timeline` checks a list of parts and says when all of them are done;
`Keyframes` is one value through several points:

<!-- snippet: src/motion/docs_test.zig#keyframes -->
```zig
/// A notice that drops in, stays for two seconds, and fades: nothing is drawn while it stays.
const notice = [_]motion.Key{
    .{ .at = 0, .value = 0 },
    .{ .at = ms(200), .value = 1, .curve = .ease_out },
    .{ .at = ms(2200), .value = 1 },
    .{ .at = ms(2500), .value = 0, .curve = .ease_in },
};
```

Something that goes on until it is done is a round that begins again. `Ui.round` says when this one began, and with reduced motion there is
none:

<!-- snippet: examples/moves/main.zig#waiting -->
```zig
/// Long enough to see that something is being fetched.
pub const fetched = ms(1800);
/// Brighter, and back.
const breath: motion.Keyframes = motion.Keyframes.init(&.{
    .{ .at = 0, .value = 0.35 },
    .{ .at = ms(450), .value = 0.8, .curve = .ease_in_out },
    .{ .at = ms(900), .value = 0.35, .curve = .ease_in_out },
}) catch unreachable;

/// The card's words, or a bar that breathes until they are there.
fn words(ui: *zui.Ui, c: *Card) void {
    const there = c.added +| fetched;
    if (c.added == 0 or ui.time() >= there) return ui.label("{s}", .{names[c.id % names.len]});
    ui.request(.{ .at = there });
    c.light = if (ui.motion) ui.show(breath.sample(ui.round(c.added, breath.length()), ui.time())) else 0.5;
    ui.custom(.{ .natural = .{ 120, 10 } }, c, bar);
}

fn bar(c: *Card, ui: *zui.Ui, area: zui.ui.Area) void {
    box(ui, "bar", area.rect, .{ .radius = 5, .fill = ui.theme.dim.fade(c.light) }, null);
}
```

A round may be longer than what moves in it: between the two the window sleeps.

A spring has no fixed length, so it isn't a part. To start one from a sequence, give it the time of the
moment that starts it, once a frame finds that moment has passed. A frame that comes late shows the
spring already on its way:

<!-- snippet: src/ui/docs_test.zig#part-then-spring -->
```zig
const card = ui.progress(saved_card, opened);
// The badge springs from the moment the card is there, whenever a frame finds that out.
const pop_at = opened + saved_card.end();
if (ui.time() < pop_at) {
    ui.request(.{ .at = pop_at });
} else s.badge.to(1, pop_at) catch unreachable; // 1 is a number
const badge = ui.follow(&s.badge).value;
```

## One value, many properties

`mix` goes between two values of any type made of floats, so what belongs together stays together, also
when the spring turns round:

<!-- snippet: src/motion/docs_test.zig#share -->
```zig
/// Everything about a tile, from one progress value.
const Look = struct { opacity: f32, width: f32, pose: motion.Pose };

fn look(progress: motion.Sample) Look {
    const hidden: Look = .{ .opacity = 0, .width = 80, .pose = .{ .y = 24, .angle = -0.2 } };
    const shown: Look = .{ .opacity = 1, .width = 120, .pose = .{} };
    var l = motion.mix(hidden, shown, progress.value);
    l.opacity = motion.unit(l.opacity); // a bouncy spring passes 1
    return l;
}
```

A bouncing spring passes 1. That is right for a place, and wrong for an opacity: `unit` cuts it.

`Pose` is a move, a turn, a scale and a slant around a pivot. Its `transform` does them in this order:
scale, slant, turn, all around the pivot, then the move. Positive angles turn clockwise. `mix` two poses,
not two matrices. A shape is drawn by moving its points:

<!-- snippet: examples/motion/main.zig#transform -->
```zig
/// A star around (`x`, `y`) that turns and grows into place: `p` goes from 0 to 1, and past it.
fn pop(ui: *zui.Ui, p: f32, x: f32, y: f32) void {
    if (p <= 0) return;
    const hidden: motion.Pose = .{ .x = x, .y = y, .angle = -2.4, .scale_x = 0, .scale_y = 0 };
    const placed: motion.Pose = .{ .x = x, .y = y };
    const t = motion.mix(hidden, placed, p).transform();
    var points: [10][2]f32 = undefined;
    for (&points, 0..) |*point, i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 5.0;
        const out: f32 = if (i % 2 == 0) 34 else 15;
        point.* = t.apply(.{ @sin(angle) * out, -@cos(angle) * out });
    }
    // A path is drawn in a box, and the box is what is redrawn: the smallest around its points.
    const b = motion.bounds(&points);
    for (&points) |*point| point.* = .{ point[0] - b[0], point[1] - b[1] };
    element(ui, "star");
    ui.list.path(.{ .x = b[0], .y = b[1], .w = b[2], .h = b[3] }, .{ b[2], b[3] }, &.{&points}, .{ .fill = .hex(0xf2b63c) }) catch |e| ui.fail(e);
}
```

Text and images can't be turned or scaled this way yet.

## Recipe: add your own animation

1. **Name what moves**, and put a `Track` for it in your state. If its course is known when it starts,
   keep only `started: ?u64` and write its `Part`s.
2. **Say where it should be** in the view: `const x = ui.animate(&s.x, target)`.
3. **Draw it as its own element**: `ui.list.element(key)` and then its boxes. Use a key that doesn't
   change. zui then redraws where it was and where it is, shadow included, and nothing else.
4. **Want another curve?** A curve is two functions, the value and its slope, from 0 to 1:

<!-- snippet: src/motion/docs_test.zig#custom-curve -->
```zig
/// Goes a little too far, then comes back.
const back: motion.Curve = .{ .custom = .{ .value = backValue, .slope = backSlope } };

fn backValue(t: f64) f64 {
    const u = t - 1;
    return 1 + 2.7 * u * u * u + 1.7 * u * u;
}

fn backSlope(t: f64) f64 {
    const u = t - 1;
    return 8.1 * u * u + 3.4 * u;
}
```

5. **Test it at two frame rates** (next section).
6. **Reduce motion** and look again: it should be at the end, at once.

## Look at one instant

`motion-replay` plays `examples/motion` without a window, from a script, and stops wherever you say:

```sh
zig build motion-replay -- --script reversal --at 73 --png .zig-cache/73.png --trace .zig-cache/73.json
```

The picture is the frame 73 ms after the first click. The trace is one JSON object with one line per
event and per frame: which widget was hit and where it is, why each frame was drawn, what it needs next,
every track's value, velocity and target and when it will rest, and the rectangles that were redrawn.
All times are ns from the start. The same command writes the same bytes every time, so `cmp` two runs, or
two versions. What differs from run to run, time and allocations, is only printed with `--cost`, on
stderr.

`--help` lists the scripts. Or write your own steps: `--step "0 click Bouncy" --step "40 click Snappy"`.
`--fps 60`, `--missed 20-90`, `--scale 1.5`, `--light` and `--reduced` change how it is played.

**For your own app**, `zui.ui.testing.Replay` does the same with your view and state. In a test:

<!-- snippet: examples/motion/tests.zig#reversal-test -->
```zig
/// Chooses Bouncy, changes to Smooth 95 ms later, and looks `at` ns in, on a display of `hz`.
fn reversed(h: *Harness, state: *app.State, hz: u32, at: u64) !void {
    var r: zui.ui.testing.Replay(app.State) = .{
        .harness = h,
        .state = state,
        .view = app.view,
        .steps = &.{
            .{ .at = 0, .do = .{ .click = "Bouncy" } },
            .{ .at = ms(95), .do = .{ .click = "Smooth" } },
        },
        .schedule = .{ .hz = hz },
    };
    try r.run(at);
}

test "the selection is at the same place at any frame rate" {
    var want: ?motion.Track = null;
    for ([_]u32{ 60, 144, 240 }) |hz| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = app.size });
        defer h.deinit();
        var state: app.State = .{};
        try reversed(&h, &state, hz, ms(168)); // 73 ms after it changed its mind
        try testing.expectEqual(want orelse state.selection, state.selection);
        want = state.selection;
    }
}
```

With a trace, name the tracks you want to see (`examples/motion/replay.zig` is a whole program):

<!-- snippet: examples/motion/replay.zig#replay -->
```zig
var state: app.State = .{};
var r: zui.ui.testing.Replay(app.State) = .{
    .harness = &h,
    .state = &state,
    .view = app.view,
    .steps = a.steps(),
    .schedule = .{ .hz = a.hz, .missed = a.missed[0..a.missed_len] },
};
// What the trace follows, by name. Without one, nothing is looked at or written.
const watch = [_]replay.Watch{
    .{ .name = "selection", .what = .{ .track = &state.selection } },
    .{ .name = "puck", .what = .{ .track = &state.puck } },
    .{ .name = "card", .what = .{ .part = .{ .part = app.rise, .started = &state.played } } },
    .{ .name = "star", .what = .{ .part = .{ .part = app.star, .started = &state.played } } },
};
var writing: replay.Trace = if (trace) |w| .init(w, &watch) else undefined;
if (trace != null) r.trace = &writing;
```

## When a motion is wrong

Replay it to just after the trouble, at 144 Hz and at 60 Hz, with traces. Then:

| What you see | Look for |
|---|---|
| the two rates disagree at the same time | an edit timed with `ui.time()` instead of `ui.eventTime()`, or something counted per frame |
| it jumps when the target changes | `tween` or `jump` where `to` belongs; a track made anew every frame |
| it stops dead at the second click | the new motion started from a value, without its velocity: use `to`, or `throwTo` |
| it goes on asking for frames | a track whose target changes a little every frame; the trace's `motion` list says which one isn't at `rest` |
| frames while nothing moves | `request(.frame)` where a time will do: `request(.{ .at = t })`, or `show` the sample |
| it stops half way | the value is drawn without `animate`, `follow`, `progress` or `show`, so nobody asked for a frame |
| it leaves something behind | it is drawn outside its own element, or the element's key changes; the harness fails with `error.DamageMissed` |
| it takes a moment too long to end | the tolerance doesn't fit the units: `.pixels` for pixels |
| `error.BadMotion` | a target that isn't a number |

## For coding agents

- `docs/api/motion.json`, `ui.json` and `run.json` list every public name with its signature, errors,
  fields, doc comment, source line and examples, one entry per line: `grep '"zui.motion.Track\.' docs/api/motion.json`.
  They are made from the source (`zig build api`) and checked against the compiler (`zig build api-check`).
- The examples they name (`path#region`) are compiled and run by `zig build test`.
- `evals/motion/` has three small tasks with checks that say what is wrong: see its README.

## Results

Measured on 2026-12-12 on an i5-12400F, safe build, Zig 0.17.1. Every number below is from a command you can
run; yours will differ.

**The same at any rate.** `zig build test-motion test-ui` plays the same events at 60, 90, 120, 144 and
240 Hz, at 3 Hz, and with frames missed. At the same instant the tracks are equal bit for bit, and so are
the pictures. This is tested with the same program on one machine; another CPU or compiler may round the
last bit of a sine differently.

**CPU time**, `zig build bench-motion -Doptimize=safe`, 3,000 samples after 300 to warm up, ns for
one track:

| | median | p95 | p99 |
|---|---|---|---|
| moving on a spring | 17–24 | 18–24 | 18–27 |
| flung | 13–19 | 13–20 | 14–21 |
| on a curve | 16–21 | 16–21 | 17–22 |
| at rest | 0.8–0.9 | 0.8–0.9 | 0.8–0.9 |
| a spring turned round (an edit) | 163–164 | 164–165 | 174–175 |
| `to` with the target it already has | 1.6–1.7 | 1.7 | 1.8 |

The ranges cover three runs with 1, 100 and 1,000 tracks: the cost per track doesn't depend on how many
there are. A thousand springs take about 0.02 ms, 0.3% of a frame at 144 Hz. A `Track` is 112 bytes and a
`Sample` 24. `animate` with an unchanged target costs a comparison.

**A whole frame** of `examples/motion` with the spring selector, puck and card moving.
The headless test builds the view, finds the damage and paints the changed areas. Measured again on 2026-12-24.

| Window | median | p95 | p99 | over 6.94 ms |
|---|---|---|---|---|
| 560×420 (1×) | 0.18 ms | 0.34 ms | 0.58 ms | 0 of 3,000 |
| 840×630 (1.5×) | 0.33 ms | 0.66 ms | 1.14 ms | 0 of 3,000 |
| 1120×840 (2×) | 0.52 ms | 1.09 ms | 1.91 ms | 0 of 3,000 |

6.94 ms is a frame at 144 Hz. After the warm-up these frames allocate nothing, which is also a test.

**Against a compositor**, `zig build bench-motion-live -Doptimize=safe`, in a private sandbox:

- **Mutter 51.2 on a virtual 144 Hz monitor** delivered 143.77 callbacks per second. Two of the 1,000
  intervals exceeded 1.5 times the median. The runner took 1.52 ms at the median, 3.28 ms at p95
  and 4.39 ms at p99 to build, find damage, paint and submit. One update exceeded 6.94 ms.
  The CPU sleeps between frames, and each buffer also redraws what changed while another was shown.
- **A real drag there**, with the compositor's own virtual pointer: 16 of 16 event times read as our clock,
  at most 1.3 ms old on arrival. Let go at 912 px/s, the box flew on and stopped 410 px further, as
  912 × 0.45 s says. This was a one-off program, not kept in the repo.
- **At rest** for 5 s the example had no wake-ups or builds and used 0.01 ms of CPU.
- **KWin 6.8.4, virtual and without a graphics card**: it answers no frame callback, so there is no pace to measure. With motion
  waiting for 5 s and no callback, the window had no builds or wake-ups and used 0.03 ms of CPU.

The 2026-12-13 rerun on private Mutter delivered 143.93 callbacks per second. All 1,000
runner updates took less than 6.94 ms, with a median of 1.66 ms and p99 of 4.16 ms.
The window had no wake-ups or builds during five seconds at rest. Private KWin again
reported that compositing was inactive and sent no callbacks.

**On a real screen**, KWin 6.8.4 at 60 Hz with an NVIDIA card, 2 January 2027. `wp_presentation` says when each picture was shown. The step from one picture
to the next, in the time it was made for and in the time it was shown, should be the same; the table has by how much it wasn't. Before and after took turns.
In ms, lower is better.

| | median | p95 | p99 | worst |
|---|---|---|---|---|
| quiet, made for the time the app woke | 0.098 | 0.514 | 1.381 | 4.894 |
| quiet, made for even times | 0.021 | 0.103 | 0.158 | 0.243 |
| all 12 threads busy, made for the time the app woke | 0.042 | 0.215 | 1.282 | 14.323 |
| all 12 threads busy, made for even times | 0.015 | 0.052 | 0.098 | 0.139 |

**What this doesn't say.**

- Frame callbacks say when a compositor is ready for the next frame. When KWin showed it was measured on a real display at 60 Hz (above); with
  other compositors, and at any other rate, it wasn't. Neither was the delay from a click to light.
- 90, 120 and 240 Hz have only been played in the replay.
- The pacing on an Android phone isn't measured here either.
- The click queue holds 32 clicks. The runner and replay take one per build, in order, and show the
  result in the same presented frame. Each click keeps its own time. Further clicks arriving while
  the queue is full are dropped.
- An event's time is the compositor's, in whole ms, when it reads as within the last 250 ms of our own
  clock, else the time it arrived (`zui.runner.stamp`).
