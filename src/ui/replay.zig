//! `Replay`: a view played headless from a script of timed events, on any schedule of frames, to an
//! exact instant, with a trace of what happened.
//!
//! ```zig
//! var r: Replay(State) = .{ .harness = &h, .state = &state, .view = view, .steps = &.{
//!     .{ .at = ms(0), .do = .{ .click = "Weeks" } },
//!     .{ .at = ms(95), .do = .{ .click = "Days" } },
//! } };
//! try r.run(ms(73)); // the frame 73 ms in, exactly
//! ```
//!
//! It does what `zui.run` does with the same `Ui`: frames only when something asks for one, the same
//! build limit, each event with its own time. Time starts at 0 with the first frame
//! already settled on screen.
//!
//! **The same script gives the same state, whatever the schedule**, as long as the view gives its
//! tracks `Ui.eventTime` (`Ui.animate` does). Two schedules that don't agree at an instant have found
//! a view that counts frames.
//!
//! **The trace** is one JSON object, chronological, with only what follows from the script: two runs
//! of one program give the same bytes. Each event and each frame is one line. How long it took isn't in it (time the call for that).
//! Tracing is opt-in and costs nothing without a `Trace`.

const std = @import("std");
const draw = @import("draw");
const motion = @import("motion");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const event = @import("event.zig");
const testing_mod = @import("testing.zig");

/// One event of a script.
pub const Step = struct {
    /// When, ns from the start of the replay. Steps must be in order.
    at: u64,
    /// What happens.
    do: Do,

    /// What a step can do.
    pub const Do = union(enum) {
        /// Moves to the middle of the button with this label in the frame on screen, presses and
        /// releases.
        click: []const u8,
        /// The left button goes down at this point.
        press: event.Point,
        /// The pointer moves to this point.
        move: event.Point,
        /// The left button comes up at this point.
        release: event.Point,
        /// The compositor takes the press away.
        cancel,
        /// A key goes down and up.
        key: event.Key,
        /// Motion is turned on, or off (reduced motion).
        motion: bool,
    };

    /// Reads a step written as `<ms> <what> [...]`: `95 click Days`, `10.5 press 120 40`,
    /// `20 move 130 40`, `30 release 130 40`, `40 cancel`, `50 key tab`, `60 motion off`. A label
    /// points into `line`.
    pub fn parse(line: []const u8) error{BadStep}!Step {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const at = parseMs(words.next() orelse return error.BadStep) orelse return error.BadStep;
        const what = std.meta.stringToEnum(std.meta.Tag(Do), words.next() orelse return error.BadStep) orelse return error.BadStep;
        const rest = std.mem.trim(u8, words.rest(), " ");
        const do: Do = switch (what) {
            .click => if (rest.len > 0) .{ .click = rest } else return error.BadStep,
            .cancel => if (rest.len == 0) .cancel else return error.BadStep,
            .key => .{ .key = std.meta.stringToEnum(event.Key, rest) orelse return error.BadStep },
            .motion => .{ .motion = if (std.mem.eql(u8, rest, "on")) true else if (std.mem.eql(u8, rest, "off")) false else return error.BadStep },
            inline .press, .move, .release => |tag| blk: {
                const x = std.fmt.parseFloat(f32, words.next() orelse return error.BadStep) catch return error.BadStep;
                const y = std.fmt.parseFloat(f32, words.next() orelse return error.BadStep) catch return error.BadStep;
                if (words.next() != null or !std.math.isFinite(x) or !std.math.isFinite(y)) return error.BadStep;
                break :blk @unionInit(Do, @tagName(tag), .{ .x = x, .y = y });
            },
        };
        return .{ .at = at, .do = do };
    }
};

/// Milliseconds written as `95` or `72.5`, in ns, exact to the ns. Null if it isn't one.
pub fn parseMs(text: []const u8) ?u64 {
    const whole, const part = std.mem.cutScalar(u8, text, '.') orelse .{ text, "" };
    if (whole.len == 0 or part.len > 6) return null;
    for (text) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    var ns = std.math.mul(u64, std.fmt.parseInt(u64, whole, 10) catch return null, std.time.ns_per_ms) catch return null;
    var unit: u64 = std.time.ns_per_ms / 10;
    for (part) |c| {
        if (c == '.') return null;
        ns = std.math.add(u64, ns, (c - '0') * unit) catch return null;
        unit /= 10;
    }
    return ns;
}

/// When the display is ready for a frame.
pub const Schedule = struct {
    /// This many times a second.
    hz: u32 = 60,
    /// Except from the first time up to the second of each of these, ns from the start: missed
    /// frames.
    missed: []const [2]u64 = &.{},

    /// The first time after `after` (or from 0 on, with null) at which a frame can be shown.
    pub fn next(s: Schedule, after: ?u64) u64 {
        const hz = @max(s.hz, 1);
        var n: u64 = if (after) |a| @intCast(@as(u128, a) * hz / std.time.ns_per_s) else 0;
        while (true) : (n += 1) {
            const t: u64 = @intCast(@as(u128, n) * std.time.ns_per_s / hz);
            if (after) |a| if (t <= a) continue;
            for (s.missed) |gap| {
                if (t >= gap[0] and t < gap[1]) break;
            } else return t;
        }
    }
};

/// Something the trace writes down at every frame, under a name. It is only read.
pub const Watch = struct {
    /// What to call it.
    name: []const u8,
    /// Where to look.
    what: union(enum) {
        /// One of the app's tracks.
        track: *const motion.Track,
        /// A part of a timeline, and the app's record of when that started (null: it hasn't).
        part: struct { part: motion.Part, started: *const ?u64 },
    },
};

/// Writes the trace. Make it with `init`, give it to one `Replay`, then call `finish`.
pub const Trace = struct {
    json: std.json.Stringify,
    /// What to write at every frame.
    watch: []const Watch,

    /// The version of the trace's shape, in its `schema` field.
    pub const schema = 1;

    /// Starts a trace on `w`. Both `w` and `watch` are borrowed.
    pub fn init(w: *std.Io.Writer, watch: []const Watch) Trace {
        return .{ .json = .{ .writer = w }, .watch = watch };
    }

    /// Starts one entry of the log, on its own line; `ended` ends it.
    fn entry(t: *Trace) !std.json.Stringify {
        try t.json.beginWriteRaw();
        try t.json.writer.writeByte('\n');
        var j: std.json.Stringify = .{ .writer = t.json.writer };
        try j.beginObject();
        return j;
    }

    fn ended(t: *Trace, j: *std.json.Stringify) !void {
        try j.endObject();
        t.json.endWriteRaw();
    }

    fn begin(t: *Trace, h: *const testing_mod.Harness, schedule: Schedule) !void {
        const j = &t.json;
        try j.beginObject();
        try field(j, "schema", schema);
        try field(j, "size", h.size);
        try field(j, "scale", h.scale.factor());
        try field(j, "hz", schedule.hz);
        try field(j, "missed_ns", schedule.missed);
        try j.objectField("log");
        try j.beginArray();
    }

    fn step(t: *Trace, s: Step, target: ?types.Node) !void {
        var line = try t.entry();
        const j = &line;
        try field(j, "event", @tagName(s.do));
        try field(j, "t_ns", s.at);
        switch (s.do) {
            .click => |label| try field(j, "label", label),
            .press, .move, .release => |pt| try field(j, "point", [2]f32{ pt.x, pt.y }),
            .key => |k| try field(j, "key", @tagName(k)),
            .motion => |on| try field(j, "on", on),
            .cancel => {},
        }
        if (target) |n| {
            try j.objectField("widget");
            try j.beginObject();
            var buf: [16]u8 = undefined;
            try field(j, "id", std.fmt.bufPrint(&buf, "{x:0>16}", .{n.id}) catch unreachable); // 16 digits hold a u64
            try field(j, "role", @tagName(n.role));
            try field(j, "rect", [4]f32{ n.rect.x, n.rect.y, n.rect.w, n.rect.h });
            try j.endObject();
        }
        try t.ended(j);
    }

    fn frame(t: *Trace, at: u64, origin: u64, because: Because, builds: usize, next: motion.Next, damage: *const draw.Region) !void {
        var line = try t.entry();
        const j = &line;
        try field(j, "frame", because.n);
        try field(j, "t_ns", at);
        try j.objectField("because");
        try j.beginArray();
        inline for (.{ "input", "fade", "motion", "deadline", "asked" }) |name| if (@field(because, name)) try j.write(name);
        try j.endArray();
        try field(j, "builds", builds);
        try writeNext(j, next, origin);
        try j.objectField("motion");
        try j.beginArray();
        for (t.watch) |w| try watched(j, w, origin + at, origin);
        try j.endArray();
        try field(j, "damage_px", damage.area());
        try j.objectField("damage");
        try j.beginArray();
        for (damage.items()) |r| try j.write([4]i32{ r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0 });
        try j.endArray();
        try t.ended(j);
    }

    fn watched(j: *std.json.Stringify, w: Watch, now: u64, origin: u64) !void {
        try j.beginObject();
        try field(j, "name", w.name);
        const s: motion.Sample, const kind: []const u8, const target: f64, const ends: ?u64 = switch (w.what) {
            .track => |t| .{ t.sample(now), @tagName(t.segment), t.target, if (t.segment == .still) null else t.start +| t.length },
            .part => |p| if (p.started.*) |started|
                .{ p.part.sample(started, now), "part", 1, started +| p.part.end() }
            else
                .{ .{ .value = 0 }, "part", 0, null },
        };
        try field(j, "kind", kind);
        try field(j, "value", s.value);
        try field(j, "velocity", s.velocity);
        try field(j, "target", target);
        try writeNext(j, s.next, origin);
        // When it rests, while that is still to come.
        if (ends) |e| if (s.next != .rest) try field(j, "rests_ns", e -| origin);
        try j.endObject();
    }

    fn writeNext(j: *std.json.Stringify, next: motion.Next, origin: u64) !void {
        try field(j, "next", @tagName(next));
        if (next.deadline()) |at| try field(j, "next_ns", at -| origin);
    }

    fn field(j: *std.json.Stringify, name: []const u8, v: anytype) !void {
        try j.objectField(name);
        try j.write(v);
    }

    /// Ends the JSON with a summary and a newline. The writer still has to be flushed.
    pub fn finish(t: *Trace, r: anytype) !void {
        const j = &t.json;
        try j.writer.writeByte('\n');
        try j.endArray();
        try field(j, "frames", r.frames);
        try field(j, "ends_ns", r.now);
        try field(j, "idle", !r.harness.ui.needsFrame() and r.harness.ui.deadline() == null);
        try j.endObject();
        try j.writer.writeByte('\n');
    }
};

/// Why a frame was built.
const Because = struct {
    n: usize = 0,
    /// An event changed what is shown.
    input: bool = false,
    /// A button fades.
    fade: bool = false,
    /// A view asked for the next frame.
    motion: bool = false,
    /// A time a view asked for has come.
    deadline: bool = false,
    /// The replay stops here, so it is drawn whether anything asked for it or not.
    asked: bool = false,
};

/// What a replay can fail with besides the frame's own errors.
pub const Error = error{
    /// A step is earlier than the one before it.
    BadOrder,
};

/// A view with its state and script. Fill in the fields and call `run`.
pub fn Replay(comptime State: type) type {
    return struct {
        const Self = @This();

        /// The window. Set up, with nothing sent to it yet.
        harness: *testing_mod.Harness,
        /// The app's state.
        state: *State,
        /// The app's view.
        view: *const fn (*Ui, *State) void,
        /// What happens, in order of time.
        steps: []const Step,
        /// When frames can be shown.
        schedule: Schedule = .{},
        /// Where to write down what happens.
        trace: ?*Trace = null,

        /// Frames shown since the first one.
        frames: usize = 0,
        /// Where it has got to, ns from the start.
        now: u64 = 0,
        /// The harness's time at the start.
        origin: ?u64 = null,
        next_step: usize = 0,
        /// The last time a frame could have been shown.
        slot: ?u64 = null,

        /// Plays on to `until` (ns from the start) and draws the frame of that exact instant, asked
        /// for or not. Events at `until` are in it. Call it again with a later time to go on.
        pub fn run(r: *Self, until: u64) !void {
            for (r.steps[0..r.steps.len -| 1], r.steps[@min(1, r.steps.len)..]) |a, b| if (b.at < a.at) return error.BadOrder;
            const h = r.harness;
            if (r.origin == null) {
                _ = try h.settle(r.view, r.state);
                r.origin = h.now;
                if (r.trace) |t| try t.begin(h, r.schedule);
            }
            while (true) {
                const slot = r.schedule.next(r.slot);
                if (slot >= until) break;
                r.slot = slot;
                try r.to(slot, false);
            }
            try r.to(until, true);
        }

        /// The events up to `at`, then a frame if one is due.
        fn to(r: *Self, at: u64, asked: bool) !void {
            const h = r.harness;
            const origin = r.origin.?;
            while (r.next_step < r.steps.len and r.steps[r.next_step].at <= at) : (r.next_step += 1) try r.step(r.steps[r.next_step]);
            h.now = origin + at;
            r.now = at;
            const because: Because = .{
                .n = r.frames + 1,
                .input = h.ui.needs,
                .fade = h.ui.animating and h.ui.fading,
                .motion = h.ui.animating and h.ui.asked == .frame,
                .deadline = if (h.ui.deadline()) |d| h.now >= d else false,
                .asked = asked,
            };
            if (!asked and !h.ui.needsFrameAt(h.now)) return;
            h.forget();
            var builds: usize = 0;
            var next: motion.Next = .rest;
            for (0..h.ui.buildLimit()) |_| {
                next = (try h.frame(r.view, r.state)).next;
                builds += 1;
                if (!h.ui.needs) break;
            }
            r.frames += 1;
            if (r.trace) |t| try t.frame(at, origin, because, builds, next, &h.damage_total);
        }

        fn step(r: *Self, s: Step) !void {
            const h = r.harness;
            h.now = r.origin.? + s.at;
            var target: ?types.Node = null;
            switch (s.do) {
                .click => |label| {
                    target = try h.button(label);
                    try h.click(label);
                },
                .press => |pt| {
                    h.press(pt.x, pt.y);
                    target = h.ui.held();
                },
                .move => |pt| h.move(pt.x, pt.y),
                .release => |pt| {
                    target = h.ui.held();
                    h.release(pt.x, pt.y);
                },
                .cancel => _ = h.send(.pointer_cancel),
                .key => |k| {
                    h.tap(k, .{});
                    target = h.ui.focused();
                },
                .motion => |on| h.ui.setMotion(on),
            }
            if (r.trace) |t| try t.step(s, target);
        }
    };
}

test "a step is read from a line, and nonsense isn't" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    try t.expectEqual(Step{ .at = 10_500_000, .do = .{ .press = .{ .x = 120, .y = 40.5 } } }, try Step.parse("10.5 press 120 40.5"));
    const click = try Step.parse("95 click Two words");
    try t.expectEqual(95 * ms, click.at);
    try t.expectEqualStrings("Two words", click.do.click);
    try t.expectEqual(Step{ .at = 1, .do = .{ .motion = false } }, try Step.parse("0.000001 motion off"));
    try t.expectEqual(Step{ .at = 0, .do = .{ .key = .tab } }, try Step.parse("0 key tab"));
    for ([_][]const u8{ "", "95", "95 fly", "-5 cancel", "5 click", "5 press 1", "5 press 1 nan", "5 press 1 2 3", "5 key q", "5 motion maybe", "1.2.3 cancel", "1.1234567 cancel", "99999999999999999999 cancel", "5 cancel now" }) |bad| {
        try t.expectError(error.BadStep, Step.parse(bad));
    }
}

test "a schedule gives each frame once, and leaves out the missed ones" {
    const t = std.testing;
    const ms = std.time.ns_per_ms;
    const s: Schedule = .{ .hz = 100, .missed = &.{.{ 20 * ms, 45 * ms }} };
    var at: ?u64 = null;
    for ([_]u64{ 0, 10, 50, 60, 70 }) |want| {
        at = s.next(at);
        try t.expectEqual(want * ms, at.?);
    }
    // No drift and none twice at a rate that doesn't divide a second.
    var n: usize = 0;
    var last: ?u64 = null;
    while (true) : (n += 1) {
        const next = (Schedule{ .hz = 144 }).next(last);
        if (last) |l| try t.expect(next > l);
        last = next;
        if (next == std.time.ns_per_s) break;
    }
    try t.expectEqual(@as(usize, 144), n);
}
