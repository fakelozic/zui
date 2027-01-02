# 0007: One painter has the card, and it is locked in

Status: accepted, 2026-12-24.

## Context

zui is to paint on the GPU where that helps. The [measurements](../archive/research-2026-12-24-gpu-ui.md) said to share one
GPU context between all apps, for memory's sake. The [security audit](../archive/research-2026-12-24-gpu-security.md) asked what one app
could then do to another, with apps on the internet in mind.

## Decision

- **An app never opens the card.** It sends plain records of numbers to `zui-painter`, a process of its own, and gets
  finished pictures to pass to the compositor. There is no other way to the GPU in zui.
- **The painter takes every app for hostile.** It copies, then checks the copy. It chooses every place, makes all the shared
  memory, and bounds an app's work and memory. What no working app says ends the conversation.
- **The painter is locked in** (`zui.os.confine`) before it reads the first foreign byte, or it doesn't run.
- **The processor's painter stays**, for windows without a card, for small changes, and for when the painter is gone. The two
  look the same, within 2 of 255.
- **The painter stays a process of its own under a desktop of our own too.** The compositor takes finished pictures. The first plan
  put the painter into it; then a hole in the painter would have been a hole in the desktop.
- **Apps on the internet get another painter** than offline ones.

## What it costs

- Icons, gradients and emoji can't have programs of their own. zui's canvas paints them, and they cross as pictures.
- A frame takes one more trip between processes: 0.31 ms there and back for a full 1080p page, painting included.
- Every change to how the canvas looks needs its twin in the shader. `zig build test-card` compares them.
