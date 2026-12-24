# 0006: Android is a package of its own, zui-roid

Status: accepted, 2026-12-24.

## Context

zui is for Linux first, and Android second. The Android adapter (`zui.android`, 2,110 lines of Zig and
220 of Kotlin) used only `os`, `draw`, `text` and `ui`, all public, and nothing in zui used it. One app does:
the calculator in zroid-tools.

## Decision

The adapter is [zui-roid](https://github.com/fakelozic/zui-roid), with its history. It depends on zui; zui knows
nothing of it. An app takes the adapter, zui and the Kotlin from that one package, so an app can't end up with two
versions of zui whose types don't fit.

zui keeps what lets its own layers run on Android: Bionic's libc name in `os.load`, `-Dlibc-file`,
`zig build device-tests` and `scripts/android-tests.sh`. The phone is also where the ARM code is tested.

## What it costs

- A change to `os`, `draw`, `text` or `ui` can break zui-roid without zui's own check noticing. Its check takes
  another zui with `ZUI=path`.
- A fix that touches both is two commits, zui's first.

A rehearsal on 2026-12-24 built the calculator both ways: its Android library was the same to the byte.
