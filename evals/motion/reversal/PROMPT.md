# A selection that changes its mind

Write `answer.zig` against zui's public API: `docs/concepts/motion.md`, and `docs/api/*.json` to look
names up.

A row of three buttons, "One", "Two" and "Three". A marker sits under the chosen one, 100 logical
pixels per item (0, 100, 200), and springs there with `Spring.snappy`. "One" is chosen at first.

```zig
pub const State = struct { ... };                     // .{} is the start
pub fn view(ui: *zui.Ui, s: *State) void              // draws the buttons and the marker
pub fn marker(s: *const State, now: u64) f32          // where the marker is at `now`
```

It must:

- turn round where it is and at the speed it has when another button is clicked on the way;
- be in the same place at the same time at 60 Hz, at 144 Hz and with frames missed;
- end exactly on the item, and then ask for no more frames;
- with reduced motion, be on the item at once.
