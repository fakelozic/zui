# A list that is flung past its end

Write `answer.zig` against zui's public API: `docs/concepts/motion.md`, and `docs/api/*.json` to look
names up. No window and no `Ui` here: the caller has its own loop and renderer.

```zig
pub const Scroll = struct {
    pub fn init(end: f32) Scroll                          // rests at 0; may go from 0 to `end`
    pub fn drag(s: *Scroll, to: f32, at: u64) void        // the finger has it at `to`, at time `at`
    pub fn release(s: *Scroll, at: u64) void              // the finger lets go
    pub fn frame(s: *Scroll, now: u64) zui.motion.Sample  // where it is for a frame at `now`
};
```

Values are logical pixels, times absolute ns. It must:

- keep going with the speed of the drag when it is let go, and slow down;
- stay where it is when the finger had stopped before letting go;
- pass `0` or `end` when it is thrown past it, then spring back and rest exactly on it;
- give the same sample at the same time whatever frames came before;
- say it is at rest once it is.
