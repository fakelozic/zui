# Motion and agent tooling

Design and acceptance plan for phase 3a, 2026-12-12. The starting point is commit
`2f60fb0` and Zig 0.17.1. This document describes the target. Published API names
and examples belong in the compiled guides.

## The test of the design

An app slides a selection across a row. After 95 ms the user chooses a different
item. A spring must start its new journey at the exact position and velocity it had
at the event. A dropped frame must not change the outcome. An agent must be able to
replay that interaction, inspect the frame at 73 ms, check the reversal and show
when the app goes idle, all without opening a window.

The same maths should drive a camera, a chart or a hand-drawn control. The caller
chooses what to draw, where to store state and how to run the loop. Keep the simple
button API and its existing pixels intact.

## Starting points

- [The current easing code](../src/ui/anim.zig) already samples a scalar at an
  absolute time. Preserve its timing, including immediate press and eased release.
- [Tempo's motion code](https://github.com/fakelozic/zroid-tools/blob/c0e74d55e2775a0bb47f471bc1ab83531bb00d2603d94f57726b90b8293958f0/apps/tempo/src/motion.zig)
  has analytic springs, flings and interruption tests. Bring over relevant maths,
  tests and source credit. Separate sampling from mutation. Tempo's active check
  latches the settled flag, which would make arbitrary inspection order matter.
- [The UI harness](../src/ui/testing.zig) has a fake clock and checks damage against
  a full redraw. [The runner](../src/run/root.zig) already waits for the compositor.
  Extend both in place. Keep the renderer, input and platform code out of the core.

## 1. Establish the contract and the independent layer

- Export `zui.motion` as a build layer with its own tests and only the Zig standard
  library. No ambient clock, global registry, worker, renderer or hidden heap.
  Public state is caller-owned. Document size, units, borrowed data and lifetimes.
- Use absolute monotonic nanoseconds at the boundary. Convert elapsed differences
  to seconds for maths. Velocities use value units per second. Give samples named
  fields for value, velocity and activity. Give a caller enough information to
  distinguish resting, waiting for a deadline and needing another frame.
- Sampling is a read. Starting, changing a target, jumping and cancelling are
  explicit operations. Repeating an unchanged target each view must do no work.
  A live track owns its current segment. To revisit earlier edits, replay timestamped
  events from initial state. Keep history out of the normal frame path.
- Define behaviour for pre-start samples, coincident events, zero durations, huge
  gaps, near-overflow timestamps, invalid parameters and non-finite values. Reject
  invalid configuration predictably. Never leave a failed edit half applied.

**Exit check.** Build and sample a standalone track without an OS or UI import.
Sample in order, out of order and repeatedly. The same state and time give the
same result. Verify the current button tests and goldens throughout development.

## 2. Build the motion primitives

| Piece | Required behaviour | Evidence |
|---|---|---|
| Curves and tweens | Linear, existing cubic ease-out and custom easing, with exact endpoints and a documented slope convention | Compare the compatibility path with the old function and check analytic slopes away from corners |
| Spring | Under, critical and overdamping, initial velocity, mid-flight retargeting, exact rest | Check continuity, near-critical stability, both directions and the first target crossing at speed |
| Decay | Exponential fling, projected rest and a handover to a spring | Check signed velocity, stopping and continuity at the handover |
| Clock | Play, pause, resume, seek and rate changes driven by supplied time | Scrub backwards, repeat a timestamp and resume without a jump |
| Keyframes and timeline | Validated borrowed tracks, delays, sequencing, parallel tracks, overlap and stagger using local time | Check exact boundaries, invalid order, completion and gaps where a deadline suffices |
| Mapping and transforms | Drive several properties from one sample. Support 2D translation, rotation, scale, skew, pivot and composition | Test a known point and the documented operation order, and draw a transformed shape |

Keep time-based composition separate from the decision to retarget a live spring.
Document how a finite timeline schedules a spring. Rest must be stable for all
later samples until an explicit edit, with exact endpoint and zero velocity.
A fast crossing or a turning point alone is insufficient. Specify tolerances
for position and speed and test that real tracks finish. Include custom drawing
and an example of sharing a progress value across different property types.

## 3. Connect to a real view

1. Adapt the existing fades to shared primitives where compatible. Keep existing
   public entry points. Prefer a small way for an app to report its next frame
   or deadline over a second scheduler. Combine simultaneous requests, retire
   finished work and respect compositor backpressure.
2. Read one frame timestamp. Redraw the old and new occupied area, including any
   effect bounds. A final settled frame must be presented even when motion stops.
   A removed control must not keep the loop alive. Honour reduced motion on entry
   and when it changes during a transition.
3. Ship an interactive motion example with a reversible selection, an inertial
   gesture or fling and a composed animation. Exercise the same state and view
   with scripted events headlessly. Make changing direction and reduced motion
   easy to try. Keep the sample self-contained and independent of user data.

**Exit check.** Reversals, interrupted drags, overlapping motions, cancellation,
invalidation, a late frame and the transition back to idle pass in the harness.
Include fractional scale. Every partial frame must match a full repaint. A
separate example should show how a custom renderer can use the maths alone.

## 4. Give agents a reliable way to work

An agent should be able to discover a primitive, compile a small use of it,
reproduce a failure and check the fix using local commands.

- **Discovery.** Generate a versioned machine-readable API index from actual
  declarations and doc comments. Cover the motion layer and its UI entry points
  first. Include public names, signatures, source locations and links to tested
  examples. Test the output for drift, invalid references and missing entries.
  Keep it local and reproducible. Reuse existing documentation tools.
- **Examples.** Provide a short starting guide, a recipe for adding a custom
  animation and a debugging recipe. Compile the source of every snippet and
  check it with `docsnip-check`. Document errors and units beside the relevant API.
- **Inspection.** Provide an offline command to replay the example to an exact
  offset, emit a PNG and produce a structured trace. Include event time, track
  or widget identity, values, velocity, target, activity, frame request reason,
  deadlines and damage where applicable. Separate deterministic state from
  elapsed CPU time and allocation counters. Tracing is opt-in.
- **Evaluation.** Supply repeatable tasks for a new consumer using only the
  documented API. Cover a reversal, a fling handover and a delayed sequence.
  Each task gets a short prompt, a buildable starting point and executable
  acceptance checks. Demonstrate the checks with working solutions and a
  deliberately broken case. Record build success, corrections, correctness and
  cost separately. Running model comparisons is a separate experiment.

**Exit check.** On a clean checkout, follow only the guide to produce a frame
and trace at 73 ms. Replay twice and compare the deterministic outputs. Diagnose
the failing evaluation case from the output. No model credentials or network
service are required to run these checks.

## 5. Measure and ship

| Check | Acceptance |
|---|---|
| Sampling | At common timestamps, 60, 90, 120, 144 and 240 Hz schedules and a schedule with missed frames agree within a stated tolerance |
| Allocation and idle | Zero allocations after warm-up in sampling and steady example frames. No recurring frame requests or timer work at rest |
| CPU cost | Measure 1, 100 and 1,000 active tracks plus resting tracks in ReleaseSafe. Consume results. Report warm-up, sample count, median, p95 and p99, environment and state size |
| Whole view | Measure a representative animated scene separately from pure sampling. Report misses against 6.94 ms at 144 Hz. Separate CPU time, compositor callbacks and actual presentation |
| Compatibility | Test the existing suite, examples, documentation and the new layer. Check the ARM64 Android build when the toolchain is available. A cross-build is not a device run |

Use a private headless KWin session first for a live window and idle check.
Record its actual refresh rate. A virtual display at a different rate is useful
for pacing tests. Leave unsupported display rates explicitly unverified. Keep
machine-dependent timings out of pass/fail tests and make deterministic failures
part of the normal check. Update the test floor to the real passing count.

Finish with `scripts/check.sh`, the ReleaseSafe examples, the benchmark, the
agent tasks and a clean diff check. Publish a concise results section with
reproduction commands, measured limits and any remaining gaps. Keep app
migrations, a visual editor, GPU work and new platform backends separate.
