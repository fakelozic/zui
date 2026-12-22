# Memory

zui aims for windows that cost a few MB and frames that allocate nothing. This page says who
allocates, when, and how the rules are checked.

## No hidden allocations

- **The caller passes the allocator.** A zui function that needs heap memory takes a
  `std.mem.Allocator` argument. Nothing allocates behind your back, and nothing keeps a global
  allocator.
- **Steady paths allocate nothing.** Once an app is running, a frame, a log line, a queue push or
  a spawned program uses memory that already exists. Frame memory reaches a high-water mark and
  is reused. Allocation tests assert that steady frames allocate nothing: in `draw`, in the `ui`
  suites (most on frames 10 to 20, while clicking, typing or animating) and in
  `examples/controls`. The other examples don't have one yet.
- **Large scratch memory lives in statics.** The kernel maps a static's pages only when they are
  touched, so a big buffer that is never used costs nothing.

## Fixed buffers in `zui.os`

The OS layer uses fixed-size values instead of heap memory, so it can't fail for lack of memory
and can run where allocating is unsafe (a signal path, the child after `fork`, a logger that must
never stop the app):

| Value | Size | When it's too small |
|---|---|---|
| `os.Path` | 4 KiB on the stack | `error.NameTooLong` |
| `os.Why(Kind)` | 480 bytes of words | cut on a character boundary, ending in "..." |
| `os.Queue(T, n)` | `n` items | `push` returns false; the caller decides |
| `spawn` arguments and environment | 64 arguments, 512 variables, 4 KiB of set variables | `error.TooBig` |
| a log line | 8 KiB of detail | cut, ending in " [cut]" |

`private_file.readAlloc` is the exception that proves the rule: it reads a whole file, so it takes
an allocator and a size limit, and sizes its buffer from the open file.

## The environment

zui keeps no global environment. Zig 0.17 gives `main` the environment (`std.process.Init` or
`Init.Minimal`), and zui takes it from there as a `zui.os.Environ`: the raw block the kernel
gave, borrowed, never copied. Functions that need a variable take it as an argument. This keeps
tests honest (a test passes the environment it means), and it works from `Init.Minimal`, which
costs 0.14 MB less than `Init` in a ReleaseSafe build (PLAN.md §4.2).

## Threads

One log call uses about 60 KB of stack (a 50 KB line buffer, the detail and the formatted text):
fine on the stacks below, but don't log from a thread with a tiny stack.

A thread's stack must be at least 512 KiB: Zig 0.17 keeps each thread's 256 KiB signal stack in
its thread-local storage, which glibc takes from the thread's stack, and a smaller stack fails to
start (lesson 2026-12-06). The logger's stderr thread uses 512 KiB.

All of that signal stack is real memory, in every thread and the main one, and in a release build
it buys one line of text when a stack runs out. `os.signal_stack_size` leaves it out there. Buzz,
with five threads, went from 5.1 to 4.1 MB, mostly by this:

```zig
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };
```

A stack keeps the memory that was ever written to it, even glibc's stacks of threads that ended.
`os.crew.releaseStack()` gives the unused part back. A window's first picture does that for the
thread that shows it, and an `os.Crew`'s helpers do. Call it last in threads of your own that go
deep and end while the app runs on.

`os.Crew` is a few helper threads for one large piece of work now and then, such as repainting a
whole window. `crew.each(parts, ctx, work)` does the parts on the caller's thread and up to two
others, and returns when all are done. They start at the first call that needs them, sleep in
between, and end after a second without work, so an idle app has none. Each has a stack of 1 MiB,
of which only the pages it touches cost memory. Don't move a crew once it has been used, and call
`deinit` before its memory goes.

## Measuring

Measure memory in the build mode you ship (ReleaseSafe), not Debug: Debug's safe allocator and
layouts make the numbers several MB larger. RSS comes from `/proc/<pid>/status` (VmRSS).
