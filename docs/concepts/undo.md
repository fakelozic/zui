# Undo

Use `zui.UndoTree` when people can take back what they did in your app. `zui.Field` has its own undo and doesn't
need it.

In most apps, what was undone is thrown away as soon as something new is done. Here it stays, as a branch beside
the new one:

```
start ── a ── b ── c          c was undone, then b, then d was done
          └── d ── e          the app is in e; b and c are still there
```

Ctrl+Z and Ctrl+Shift+Z work as everybody knows them. Back is towards the start; on is the branch that was in use
last.

## What the app does, and what the tree does

The tree keeps the steps and knows which state the app is in. It doesn't know what a step does: your app takes it
back or makes it again, and then says so.

<!-- snippet: src/text/docs_test.zig#undo -->
```zig
/// Numbers a person can change, and every state they were ever in.
const Sheet = struct {
    cells: [3]i32 = @splat(0),
    undo: text.UndoTree(Change) = .{ .limit = 1 << 20 },

    /// One step: what a cell was before it, and after.
    const Change = struct {
        cell: usize,
        was: i32,
        now: i32,

        pub fn deinit(_: *Change, _: std.mem.Allocator) void {}
    };

    fn set(s: *Sheet, gpa: std.mem.Allocator, cell: usize, to: i32, time: i64) !void {
        // First the room, then the change: out of memory leaves both as they were.
        try s.undo.reserve(gpa);
        const step: Change = .{ .cell = cell, .was = s.cells[cell], .now = to };
        s.cells[cell] = to;
        _ = s.undo.add(gpa, step, @sizeOf(Change), time);
    }

    fn back(s: *Sheet) void {
        const step = s.undo.undoStep() orelse return;
        s.cells[step.cell] = step.was;
        s.undo.wentBack();
    }

    fn on(s: *Sheet) void {
        const step = s.undo.redoStep() orelse return;
        s.cells[step.cell] = step.now;
        s.undo.wentOn();
    }

    /// To any state, on whatever branch.
    fn goTo(s: *Sheet, id: text.undo.Id) void {
        const way = s.undo.aim(id) orelse return;
        for (0..way.back) |_| s.back();
        for (0..way.on) |_| s.on();
    }
};
```

- **`undoStep` and `redoStep`** change nothing. `wentBack` and `wentOn` do: call them after your app really changed.
- **`current()`** names the state the app is in. Keep it when you save: the text is changed when it isn't that any more.
- **`aim(id)`** points redo at another state and says how many steps to go back and then on. When memory runs out
  halfway, the app is in a state on the way, and the tree knows which.
- **`inTime(-1)` and `inTime(1)`** name the state made just before and just after this one, whatever branch it is on.
  Vim has them as `g-` and `g+`.
- **`takeLast`** takes the newest step out, for more to be put into it (a word being typed). The next `add` gives it
  its name again.
- **`count` and `entry(i)`** go through all steps, the oldest first, to draw the tree. `from` is the state a step
  was made in.

## How much it keeps

`limit` is in bytes, counted by the `cost` you give each step. Over it, `add` frees a quarter of the limit: first whole
branches the app isn't in, those unused the longest before others, then the oldest steps. So undo never reaches
less far back than in a line with the same limit. The newest step always stays.

The tree is in memory only. It is gone when the app closes.
