# A notice that comes, stays and goes

Write `answer.zig` against zui's public API: `docs/concepts/motion.md`, and `docs/api/*.json` to look
names up.

A button "Save". When it is clicked a notice comes in over 200 ms, stays for 2 seconds, and goes over
300 ms: 2.5 seconds in all. Clicking again starts it over.

```zig
pub const State = struct { ... };                     // .{} is the start: no notice
pub fn view(ui: *zui.Ui, s: *State) void              // draws the button, and the notice while it is there
pub fn shown(s: *const State, now: u64) f32           // 0 when gone, 1 when there, between on the way
```

It must:

- ask for **no frames while it stays**: the app sleeps until it is time to go;
- start with the click, not with the frame that shows it;
- ask for nothing once it is gone.
