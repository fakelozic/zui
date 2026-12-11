# Cross-Platform Architecture & High-Performance Rendering Research

Date: 2026-12-10 · Zig 0.17.1 · Target platforms: **Linux, Android, Windows, macOS, iOS**  
Status: **Research & architectural blueprint (no code built or changed).**

This report extends [docs/research-2026-12-08.md](research-2026-12-08.md), [docs/research-2026-12-09-widget-core.md](research-2026-12-09-widget-core.md), and [docs/research-2026-12-09-android.md](research-2026-12-09-android.md) to a unified five-platform design where **visual craft** and **raw performance** are first-class goals from day one—without losing `zui`'s defining properties (tiny binaries, zero steady-frame allocations, 0% idle CPU, and optional 2–3 MB CPU-only Linux windows).

---

## 1. Executive Summary & Core Architectural Decisions

Building one UI library that looks genuinely native-grade and runs at locked **120 Hz** across **Linux, Android, Windows, macOS, and iOS** fails when you either:
- wrap native widgets (Capy/GTK/SwiftUI — inconsistent visuals, lowest-common-denominator API, 30+ MB overhead, impossible to match custom glass/squircles), **or**
- force everything through a single heavy abstraction layer (SDL/GLFW + Skia/WebGPU — loses Wayland layer-shell/blur, pulls tens of MB of runtime, lags on platform IME/ProMotion/DirectComposition).

Instead, the architecture used by the fastest modern engines (**Zed GPUI**, **Ghostty**, **Flutter Impeller**, **Slint**, **Gio**) converges on a clean **four-part split** that fits `zui`'s existing layer discipline directly:

1. **One pure-Zig portable core (`core/`):** `ui` (immediate-mode layout, IDs, focus, spring animations, kinetic scroll, widgets), `draw` (plain-data `draw.List`, `Damage`, `Color`, `Rect`, `Scale`), `text` (layout, shaping interface, glyph atlas/cache), and `platform` (value-type window/event/frame/service contracts). **Zero OS headers, zero platform `#ifdef`s.**
2. **Dual renderers consuming the exact same `draw.List`:**
   - **GPU Instanced-SDF Tier (Primary for 90–120 Hz desktop & mobile — Android, iOS, macOS, Windows, and GPU Linux):** Renders boxes, G2 superellipse squircles, crisp borders, analytic Gaussian shadows, gradients, rounded images, and atlas glyphs in **1–3 instanced draw calls per frame** using native graphics APIs (**Metal** on macOS/iOS, **Direct3D 11** on Windows, **Vulkan with GLES 3.2 fallback** on Android, **GLES 3.2 / Vulkan** on Linux). No `wgpu` bloat, no C++ Skia dependency.
   - **SIMD-Accelerated CPU Tier (Primary for 2–3 MB Linux utilities/shells, fallback, and headless golden tests):** `zui`'s existing software `Canvas` + damage-only replay, upgraded with **Zig `@Vector` SIMD (ARM64 NEON / x86_64 AVX2 / SSE4.1)** for fills, premultiplied alpha blending, gradients, and byte-swizzles.
3. **Thin, strictly native platform adapters (`platform/<os>/`) using the OS's native language only at the thin shell boundary:**
   - **Linux:** Pure Zig (existing `wl`, `surface`, `input`, `dbus`, `os`).
   - **Windows:** Pure Zig Win32 + COM vtable bindings (`CreateSwapChainForComposition` + DirectComposition + Direct3D 11 + DirectWrite + TSF IME). Zero C/C++ required.
   - **Android:** Zig core + tiny, minimal Java host (~200–350 lines, compiled with `javac` + `d8`, no Gradle) **or** optional zero-Java `NativeActivity` mode for non-text apps. The tiny Java host is what unlocks real IME (`InputConnection`), predictive Back (`OnBackInvokedCallback`), typed `WindowInsets`, and `Choreographer` cleanly across all Android vendors.
   - **macOS & iOS:** Zig core + thin Objective-C (`.m`, ARC) host (~300–500 lines each) exposing a narrow C ABI to Zig (`NSView`/`UIView`, `CAMetalLayer`, `CAMetalDisplayLink`, `NSTextInputClient`/`UITextInput`, `CoreText`, `NSVisualEffectView`/`UIBlurEffect`). Compiled directly by `build.zig` via `addCSourceFile`—no Xcode project required for library builds.
4. **Where assembly / SIMD / other languages actually pay off (and where they don't):**
   - **100× win:** Moving full-screen gradients, shadows, backdrop blur, and 90–120 Hz mobile scrolling onto **GPU SDF shaders** (MSL / HLSL / GLSL-SPIR-V). No amount of hand-written CPU assembly beats an Adreno/Apple/NVIDIA fragment pipeline filling 3M pixels at 120 Hz.
   - **4–16× win:** **Zig `@Vector` portable SIMD** (emitting NEON on ARM64 and AVX2/SSE4.1 on x86_64) in the CPU canvas (vertical/angled gradient spans, premultiplied source-over blending, RGBA↔BGRA swizzle, analytic shadow row spans, coverage mask blitting). Keeps readable, safe Zig while compiling to near-optimal vector instructions; inline assembly only if profiling a specific inner loop shows LLVM missed an instruction (`vqtbl1q` / `vpmulhuw` / `pmulhuw`).
   - **Native platform glue languages (Obj-C `.m`, minimal Java, shaders):** Used strictly for OS boundaries that are broken or impossible in pure C/Zig (Apple Obj-C protocols, Android `InputConnection`, GPU shaders)—never for app/UI logic.

---

## 2. Why This Matters Now (Before Phase 3a)

Right now `zui` has completed Phases 0–2 on Linux (`os`, `wl`, `dbus`, `draw`, `text`, `surface`, `input`), totaling ~29k lines of Zig with 371 passing tests. Crucially, **`ui` and `zui.run` (Phase 3a) have not been written yet.**

Two facts make restructuring the module boundaries **now** 10× cheaper than doing it after Phase 3:

1. **Today's `draw` and `text` are already 100% portable.** Neither imports `os`, `wl`, `surface`, `input`, or `dbus`. They cross-compile to `aarch64-linux-android`, `x86_64-windows-gnu`, `aarch64-macos`, and `aarch64-ios` without touching a single line of platform code.
2. **Everything else currently assumes Linux desktop:**
   - `os/sys.zig` uses raw Linux syscalls (`statx`, `pidfd_open`, `signalfd`, `eventfd`, `memfd_create`). Even on **Android 17 (SDK 37)** running on real hardware, devices with older SoCs still run **Linux 4.19 kernels** (where `pidfd_open` and `close_range` return `ENOSYS`), and Android 10–11 seccomp traps `statx` with `SIGSYS`. Windows, macOS, and iOS have completely different OS primitives.
   - `surface/loop.zig` assumes a Unix poll loop driven by a Wayland socket fd. On **macOS and iOS**, the OS **owns the main run loop** (`NSApplication.run` / `UIApplicationMain`)—blocking the main thread in `poll()` freezes the app and triggers the iOS watchdog kill. On **Windows**, the main thread must pump the Win32 message queue (`MsgWaitForMultipleObjectsEx` / `PeekMessageW`). On **Android**, the Java `Looper` owns the Activity main thread while native code runs on a dedicated UI thread (or callbacks).
   - `input/event.zig` is coupled to Linux evdev keycodes and Wayland serials/surfaces, and lacks touch pointers, gesture phases, pinch/magnify, pen/stylus, and IME preedit/composition ranges.
   - `draw/canvas.zig` is CPU-only (`0xAARRGGBB` BGRA-LE) and `draw/geom.zig` encodes `Scale` in Wayland 120ths (`per120: u32`)—which cannot represent exact Android `density` (`2.625`, `2.75`, `3.5`) or arbitrary Windows/macOS DPI ratios without rounding drift.

Fixing those four contracts **before** writing Phase 3a guarantees that every widget, layout pass, animation, and app built on `zui.ui` works identically across all five OSes.

---

## 3. Codebase Structure for All 5 Platforms

`zui`'s best structural invariant today is that **`build.zig` enforces the layer DAG** via separate Zig modules—an upper or portable layer physically cannot `@import` a platform-specific module. Extending that invariant to 5 platforms yields a clean tree:

```text
zui/
├── build.zig                      # Module DAG, target selection, shader/Obj-C/Java build helpers
├── build.zig.zon                  # Zig 0.17.1, zero mandatory C -devel deps
├── src/
│   ├── zui.zig                    # Public facade: re-exports portable layers + active platform extras
│   │
│   ├── core/                      # 100% PORTABLE PURE ZIG (compiles on all 5 OSes + freestanding tests)
│   │   ├── os/                    # Portable OS subset: Time (monotonic/wall), Sync (Mutex, Cond/Futex,
│   │   │                          #   SPSC/MPSC Queue, Wakeup), Path, Log, Memory/Arena
│   │   │   ├── root.zig
│   │   │   ├── time.zig           # comptime switch on builtin.os.tag
│   │   │   ├── sync.zig           # futex (Linux/Android), WaitOnAddress (Win), os_unfair_lock/ulock (Apple)
│   │   │   ├── wake.zig           # eventfd (Linux/Android), CreateEventW (Win), CFRunLoopSource (Apple)
│   │   │   └── log.zig            # stderr/file (desktop), __android_log_write (Android), os_log (Apple)
│   │   │
│   │   ├── draw/                  # Renderer-agnostic scene IR + damage + color + geometry
│   │   │   ├── root.zig
│   │   │   ├── color.zig          # Color (sRGB + linear + OKLCH), Premul, wide-gamut P3 ready
│   │   │   ├── geom.zig           # Rect, DeviceRect, Insets, Scale (exact f32 or rational num/den)
│   │   │   ├── list.zig           # Plain-data Command list (Box, Gradient, Shadow, Text, Image, Path,
│   │   │   │                      #   Blur, Clip, Layer/Opacity, Transform) + element keys
│   │   │   ├── damage.zig         # Fingerprint diffing, Z-order tracking, Region, BufferAge
│   │   │   ├── atlas.zig          # Portable shelf/guillotine rectangle packer (used by ALL GPU backends)
│   │   │   ├── raster.zig         # Signed-area analytic coverage rasterizer (paths & fallback glyphs)
│   │   │   ├── png.zig            # Pure-Zig PNG encode/decode
│   │   │   └── golden.zig         # Deterministic pixel-diff harness
│   │   │
│   │   ├── text/                  # Portable text layout & pluggable shaping/font backend
│   │   │   ├── root.zig
│   │   │   ├── layout.zig         # Line breaking, bidi/wrap hook, ellipsis, caret/selection hit-testing
│   │   │   ├── cache.zig          # Growing CPU GlyphCache + GPU Atlas upload adapter
│   │   │   ├── font_ttf.zig       # Pure-Zig TrueType/GPOS (default lightweight tier)
│   │   │   ├── shaper.zig         # Backend-selected shaper: CoreText / DirectWrite / HarfBuzz / TTF
│   │   │   └── render.zig         # Emits draw.List text runs
│   │   │
│   │   ├── platform/              # THE CROSS-PLATFORM CONTRACT (value types, zero OS imports)
│   │   │   ├── root.zig
│   │   │   ├── event.zig          # Unified Event: Pointer, Touch, Scroll, Key, Text/IME, Back,
│   │   │   │                      #   Metrics/Insets, Lifecycle, Focus, Theme, Frame, ClipboardReply
│   │   │   ├── window.zig         # WindowOptions, Capabilities, SurfaceState, FrameInfo, CursorShape
│   │   │   ├── command.zig        # PlatformCmd: SetTitle, SetCursor, ImeState, Clipboard, Haptic, OpenUrl,
│   │   │   │                      #   BackdropMaterial, FrameRateHint, RequestFrame
│   │   │   ├── loop.zig           # AppHost / Pump interface (supports BOTH app-owned poll & OS-owned runloop!)
│   │   │   └── headless.zig       # Deterministic virtual platform for cross-platform UI unit tests
│   │   │
│   │   └── ui/                    # Immediate-mode widget kit & zui.run (Phase 3a+)
│   │       ├── root.zig
│   │       ├── tree.zig           # Element arena + Clay-style 2-pass layout + safe-area insets
│   │       ├── id.zig             # 64-bit scope+label/key IDs & persistent widget state store
│   │       ├── input.zig          # Unified hit-test, pointer+touch capture, focus ring, gestures, IME state
│   │       ├── anim.zig           # Spring physics + eased transitions + reduced motion
│   │       ├── scroll.zig         # Wheel smoothing + mobile touch kinetic inertia + rubber-banding
│   │       ├── theme.zig          # Design tokens (dark/light/high-contrast, system accent, materials)
│   │       ├── widgets/           # Button, Toggle, Slider, Segment, TextInput, Scroll, List, Modal, Menu...
│   │       └── run.zig            # High-level `zui.run` entry point (works on all 5 platforms!)
│   │
│   ├── render/                    # RENDERING BACKENDS (all consume `core/draw.List`!)
│   │   ├── cpu/                   # SIMD-accelerated software renderer (BGRA & RGBA output)
│   │   │   ├── root.zig
│   │   │   ├── canvas.zig         # Boxes, G2 squircles, shadows, gradients, paths, masks
│   │   │   ├── simd.zig           # @Vector SIMD kernels (NEON + AVX2/SSE4.1): blend, gradient, swizzle
│   │   │   └── replay.zig         # Dirty-rect clipped replay
│   │   │
│   │   ├── gpu/                   # Shared GPU SDF batching & scene compiler (platform-independent!)
│   │   │   ├── root.zig
│   │   │   ├── batch.zig          # Converts draw.List -> flat Instance buffers (Quads, Shadows, Glyphs,
│   │   │   │                      #   Gradients, Blur passes) + draw calls with scissor/clip stacks
│   │   │   ├── shaders/           # Single source of truth for SDF math (G2 exponent, shadow formula)
│   │   │   │   ├── sdf.wgsl       # Optional canonical shader or shared math constants
│   │   │   │   ├── sdf.metal      # Precompiled to .metallib or runtime-compiled MSL (macOS/iOS)
│   │   │   │   ├── sdf.hlsl       # Compiled to DXBC/DXIL (Windows D3D11/12)
│   │   │   │   └── sdf.glsl       # GLES 3.2 / Vulkan SPIR-V (Android/Linux)
│   │   │   ├── metal/             # Metal backend (macOS + iOS share 95%+ of this code!)
│   │   │   ├── d3d11/             # Direct3D 11 + DXGI Flip-Model backend (Windows; optional D3D12 later)
│   │   │   ├── vulkan/            # Vulkan 1.1+ backend (Android primary + Linux GPU; dlopen libvulkan)
│   │   │   └── gles/              # OpenGL ES 3.2 backend (Android fallback + Linux GPU; dlopen EGL/GLES)
│   │   └── root.zig
│   │
│   └── platform/                  # OS BACKENDS (only the active target OS is compiled!)
│       ├── linux/                 # Existing Linux desktop stack (stays 100% intact for lull/ryos/tape!)
│       │   ├── os/                # Full Linux desktop OS (spawn, signals, private_file, load, split)
│       │   ├── wl/                # Own Wayland wire client + scanner + protocols
│       │   ├── surface/           # Toplevel, LayerSurface, Catcher, Lock, Popup, Blur, shm, Loop
│       │   ├── input/             # Seat, pointer, keyboard, xkbcommon (dlopen), clipboard
│       │   ├── dbus/              # Wire, conn, tray, portal, notifications, MPRIS, AT-SPI
│       │   └── adapter.zig        # Implements `core/platform` on top of Wayland
│       │
│       ├── android/               # Android backend (API 29+ minSdk, targetSdk 36+)
│       │   ├── adapter.zig        # Implements `core/platform` (bridge thread, eventfd, generation tracking)
│       │   ├── jni.zig            # Typed JNI bridge (Activity, Insets, IME, Clipboard, Haptics, Theme)
│       │   ├── native_activity.zig# Optional zero-Java NativeActivity mode (like `still`)
│       │   ├── presenter_cpu.zig  # ANativeWindow_lock worker + NEON swizzle / direct RGBA
│       │   ├── presenter_gpu.zig  # Vulkan / GLES 3.2 surface + Choreographer pacing
│       │   ├── fonts.zig          # ASystemFontIterator / AFontMatcher + HarfBuzz (optional)
│       │   └── java/              # Tiny Gradle-free Java shim (~250 lines: ZuiActivity, ZuiView, IME)
│       │
│       ├── windows/               # Windows 10/11 backend (pure Zig Win32 + COM, zero C glue!)
│       │   ├── adapter.zig        # Implements `core/platform` (MsgWaitForMultipleObjectsEx)
│       │   ├── win32.zig          # HWND, DPIv2, WM_POINTER, dark mode, DWM Mica/Acrylic/corners
│       │   ├── dcomp.zig          # DirectComposition + DXGI Flip-Discard + WaitableObject
│       │   ├── tsf.zig            # Text Services Framework (IME composition + caret rect)
│       │   ├── dwrite.zig         # DirectWrite text shaping + ClearType/grayscale glyph raster
│       │   └── uia.zig            # UI Automation accessibility bridge (later)
│       │
│       ├── apple/                 # Shared Apple core (macOS + iOS share Metal, CoreText, CV/CADisplayLink!)
│       │   ├── coretext.zig       # CoreText shaping + CoreGraphics subpixel glyph rasterizer
│       │   ├── metal_host.m       # CAMetalLayer + CAMetalDisplayLink + resize transaction sync
│       │   ├── macos/             # AppKit NSApplication, NSWindow, NSView, NSTextInputClient,
│       │   │                      #   NSVisualEffectView/NSGlassEffectView, NSMenu, NSPasteboard
│       │   │   ├── adapter.zig
│       │   │   └── host.m         # ~350 lines Objective-C (ARC), C ABI to Zig
│       │   └── ios/               # UIKit UIApplication, UIWindow, UIView, UITextInput,
│       │                          #   UITextInteraction, UIBlurEffect, UIImpactFeedbackGenerator
│       │       ├── adapter.zig
│       │       └── host.m         # ~350 lines Objective-C (ARC), C ABI to Zig
│       └── root.zig               # Comptime dispatch on `builtin.os.tag` / `builtin.abi`
│
├── protocols/                     # Wayland XMLs (Linux only)
├── tools/                         # scanner.zig, doccheck.zig, docsnip.zig, shader compile helper
├── examples/                      # Portable examples (counter, settings, gallery) + Linux-only (probe)
└── docs/
```

### Why this structure scales cleanly to all 5 platforms
- **Existing Linux apps (`lull`, `ryos`, `tape`) lose nothing:** `zui.linux.wl`, `zui.linux.surface`, `zui.linux.dbus` (or backward-compatible aliases `zui.wl`, `zui.surface`, `zui.dbus` on Linux targets) remain first-class, exposing Wayland layer-shell, session-lock, KWin blur, D-Bus trays, and app-owned `poll` loops.
- **macOS and iOS share ~70% of their Apple code:** Metal rendering, `CAMetalLayer`, `CAMetalDisplayLink`, `CoreText` shaping/rasterization, `CoreFoundation` runloop wakeup, and `os_unfair_lock` live once in `render/gpu/metal/` and `platform/apple/`.
- **All 4 GPU backends share 100% of scene batching & atlas management:** `render/gpu/batch.zig` and `core/draw/atlas.zig` turn `draw.List` into one flat `[]const Instance` array (64 bytes per primitive). Each backend (`metal`, `d3d11`, `vulkan`, `gles`) is only ~600–1,000 lines of swapchain + buffer upload + pipeline + `drawInstanced` code—not a separate renderer!
- **Cross-platform tests run everywhere in milliseconds:** `core/platform/headless.zig` + `render/cpu/` lets `zig build test` test the entire widget tree, layout, touch/mouse/IME input, animations, and pixel goldens on Linux CI with zero display server or device.

---

## 4. The Single Most Important Architectural Problem: Inverted Event Loops

This is the #1 trap that breaks cross-platform UI libraries when desktop Linux is built first:

| Platform | Who owns the main thread & event loop? | What happens if Zig blocks in `poll()` on main thread? |
|---|---|---|
| **Linux (Wayland)** | **App / Zig owns it** (`ppoll` on Wayland fd + app fds + deadline) | Normal & ideal. |
| **Windows (Win32)** | **App / Zig owns it** (`MsgWaitForMultipleObjectsEx` on Win32 messages + swapchain waitable handle + app handles + deadline), **EXCEPT** during modal window resize/move (`WM_ENTERSIZEMOVE` enters an OS-owned modal loop where only `WM_TIMER` / `WM_PAINT` fire!). | Stalls during window drag/resize unless rendering is also callable from a re-entrant `onTick()` callback! |
| **Android** | **OS Java Looper owns the main thread.** Native code runs on its own thread (with `ALooper` or `poll` on an `eventfd`), while Java callbacks (`surfaceDestroyed`, `onPause`, `InputConnection`) run on the Android main thread. | Blocking main thread causes **ANR (5 s kill)**; `surfaceDestroyed` requires fast teardown quiescence. |
| **macOS (AppKit)** | **OS owns the main thread** (`[NSApp run]`). Callbacks arrive via `NSView`, `CAMetalDisplayLink`, `CFRunLoopTimer`, and `CFRunLoopSource` wakeup. | **Impossible** to own the main loop cleanly without breaking menus, live resize, sheets, and IME. |
| **iOS (UIKit)** | **OS owns the main thread** (`UIApplicationMain`). Callbacks arrive via `UIView`, `CADisplayLink`/`CAMetalDisplayLink`, and `CFRunLoop`. | **Impossible**—iOS kills any app that doesn't return control to `UIApplicationMain`. |

### The Solution: Pull-Free Reactive Callback Core (`App` / `Step`) + Optional `Loop`

Instead of making `zui.ui` or `zui.run` assume "I own a `while (poll())` loop", split the platform execution contract into **two layers**:

1. **Core Reactive Engine (works on ALL 5 platforms):**
   The platform adapter calls into the app/UI via a tiny, non-blocking, single-threaded state machine:
   - `onEvent(ev: PlatformEvent)` — input, metrics/insets, resize, lifecycle, IME, clipboard reply, custom wakeup.
   - `onFrame(info: FrameInfo) -> FrameResult` — builds/updates `ui`, emits `draw.List`, returns `{ .damaged, .want_next_frame, .next_deadline_ns, .commands }`.
   On **macOS & iOS**, `CAMetalDisplayLink` / `NSView` / `CFRunLoopTimer` calls `onEvent` & `onFrame` directly on the main thread (and `wake()` signals a `CFRunLoopSource` from worker threads).
   On **Windows**, the outer Win32 loop calls `onEvent` & `onFrame`, *and* during `WM_ENTERSIZEMOVE` live resize a `WM_PAINT` / timer hook calls `onFrame` so resizing is buttery 120 Hz with zero black edges.
   On **Android**, the dedicated native UI thread runs `poll(wake_fd, app_fds, deadline)` and calls `onEvent` & `onFrame` (matching Linux's exact loop!), while the thin Java host pushes events into a lock-free/mutex ring buffer + rings `eventfd`.
   On **Linux**, `zui.run` drives `onEvent` & `onFrame` from `surface.Loop`, **and** power-user apps (`lull`, `ryos`) can still bypass `zui.run` and call `wl`/`surface`/`ui` directly in their own `poll` loop!

**Zero friction on any platform, 0% idle CPU everywhere (no timers or display links armed when `want_next_frame == false` and `next_deadline_ns == null`), and live-resize stays Tear-Free on all 3 desktops.**

---

## 5. Five-Platform Deep Dive Matrix

| Layer | Linux (Wayland) | Android (API 29+, target 36+) | Windows (10 1903+ / 11) | macOS (14+ Sonoma / 15+) | iOS (17+ / 18+) |
|---|---|---|---|---|---|
| **Window / Host** | Own Wayland wire (`xdg-shell`, `layer-shell`, `session-lock`, `xdg-popup`) | Tiny Java `Activity` + `SurfaceView` (~250 LOC, `javac`+`d8`, no Gradle); optional zero-Java `NativeActivity` mode | Win32 `HWND` (`CreateWindowExW`), Per-Monitor DPI v2 (`SetProcessDpiAwarenessContext`), custom titlebar via `WM_NCCALCSIZE` | AppKit `NSWindow` + `NSView` (`.m` ARC shim, ~350 LOC), full-size content view for unified titlebar | UIKit `UIWindow` + `UIView` (`.m` ARC shim, ~350 LOC), edge-to-edge full screen |
| **Primary GPU API** | **GLES 3.2** or **Vulkan 1.1+** (`dlopen`ed — zero `-devel` deps) | **Vulkan 1.1+** (primary) with automatic **GLES 3.2** fallback (for denylisted MediaTek/Mali drivers, per Impeller 2026 findings) | **Direct3D 11** + **DXGI Flip-Discard** (`IDCompositionVisual`) — ubiquitous, zero shader-compile stutter, tiny code (~800 LOC); optional D3D12 later | **Metal 3** (`CAMetalLayer`, precompiled `.metallib` — zero runtime shader jank!) | **Metal 3** (`CAMetalLayer`, precompiled `.metallib`) |
| **CPU Tier / Fallback** | **Default for small apps** (2–3 MB RSS, `wl_shm` + damage + NEON/AVX2 SIMD) | `ANativeWindow_lock` worker + NEON swizzle (fallback / headless testing; too bandwidth-heavy for 120 Hz full-screen gradients) | GDI `BitBlt` / `DIBSection` (only for headless/VM fallback; D3D11 + WARP software rasterizer already ships on every Windows box) | `CGContext` / `IOSurface` (unnecessary—every Mac has Metal; use CPU renderer only for headless tests) | Unnecessary—every iOS device has Metal; use CPU renderer only for headless tests |
| **Frame Pacing (60–120+ Hz)** | `wl_surface.frame` + `wp_presentation` (optional) | `Choreographer.postFrameCallback` (Java) / `AChoreographer_postFrameCallback64` (NDK); `Surface.setFrameRate` for 90/120 Hz VRR | `DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT` (`SetMaximumFrameLatency(1)`) + `DwmFlush` / `Present(1, 0)` | **`CAMetalDisplayLink`** (macOS 14+ ProMotion 120 Hz VRR) + `presentsWithTransaction = true` *only during live resize* | **`CAMetalDisplayLink`** (iOS 17+ ProMotion 120 Hz VRR) with `preferredFrameRateRange` (boost to 120 Hz while scrolling/animating, drop to 0 Hz idle!) |
| **Native Glass / Backdrop Blur** | `ext-background-effect-v1` (KWin/Hyprland) + GPU Dual-Kawase fallback | GPU Dual-Kawase in-app blur; Android 12+ `Window.setBackgroundBlurRadius` (optional for dialogs/sheets) | Windows 11 `DwmSetWindowAttribute(DWMWA_SYSTEMBACKDROP_TYPE)` (**Mica / Mica Alt / Acrylic**) + `DWMWA_WINDOW_CORNER_PREFERENCE` + DirectComposition | `NSVisualEffectView` (macOS 14–15) / `NSGlassEffectView` (macOS 26+ Liquid Glass) layered behind transparent `CAMetalLayer` | `UIVisualEffectView` (`UIBlurEffect` / `UIGlassEffect`) + GPU Dual-Kawase for in-app glass cards |
| **Text Shaping & Fonts** | Pure-Zig TTF (default lightweight) + `dlopen` **HarfBuzz + Fontconfig** (full Unicode/RTL/Indic/emoji) | `ASystemFontIterator`/`AFontMatcher` (API 29+) + **HarfBuzz** (bundled or pure-Zig TTF for simple Latin) | **DirectWrite** (`IDWriteFactory`, `IDWriteTextAnalyzer` — native shaping, ClearType/grayscale, system fallback, color COLRv1/emoji, zero extra binary size!) | **CoreText** (`CTLine`/`CTRun`, `CTFontCopyDefaultCascadeListForLanguages` — native Apple font shaping, fallback, color emoji, optical sizing, zero binary size!) | **CoreText** (shared 100% with macOS!) |
| **Keyboard & IME** | `wl_keyboard` + `dlopen` `libxkbcommon` + `zwp_text_input_v3` (Phase 4+) | Java `View.onCreateInputConnection` + `InputConnection` (UTF-16↔UTF-8 bridge, composing span, surrounding text) | Win32 `WM_KEYDOWN` + **TSF (`ITfTextStoreACP`)** (modern IME + emoji panel + touch keyboard + caret rect) | AppKit `NSTextInputClient` protocol (`setMarkedText`, `insertText`, `firstRectForCharacterRange`) | UIKit `UITextInput` + `UITextInteraction` (native selection loupe, handles, predictive bar, swipe typing, dictation) |
| **Touch / Gestures / Back** | `wl_pointer` + `wl_touch` + `zwp_pointer_gestures_v1` (pinch/hold) | `MotionEvent` (pointer IDs + historical batches) + `OnBackInvokedDispatcher` (API 33+ predictive Back) | `WM_POINTER*` (unified mouse/touch/pen + pressure/tilt) + `WM_MOUSEHWHEEL` + precision touchpad | `NSEvent` (mouse, trackpad momentum scroll phases, `magnifyWithEvent`, Force Touch) | `UITouch` (coalesced + predicted touches for ultra-low-latency drawing/scroll!) + system swipe-back edge |
| **Safe Areas & Metrics** | Logical size + `wp_fractional_scale_v1` (`scale: f32`), zero insets | `WindowInsets.Type` (`statusBars`, `navigationBars`, `displayCutout`, `ime`) + `DisplayMetrics.density` & `fontScale` | `GetDpiForWindow` / `WM_DPICHANGED` + system text scale factor (`UISettings.TextScaleFactor`) | `backingScaleFactor` (`1.0`/`2.0`), titlebar inset (`safeAreaInsets` around MacBook notch) | `UIView.safeAreaInsets` (Dynamic Island, Home Indicator, keyboard layout guide) + `UIScreen.scale` (`2.0`/`3.0`) + Dynamic Type |
| **Accessibility (Later)** | AT-SPI over `zui.dbus` | `AccessibilityNodeProvider` (Java shim) | UI Automation (`IRawElementProviderSimple`) | `NSAccessibility` protocol | `UIAccessibilityElement` |
| **Packaging / Toolchain** | `zig build` (zero `-devel` deps) | `zig build` (`aarch64`/`x86_64` NDK r30, 16 KiB pages) + `javac`/`d8`/`aapt2`/`zipalign`/`apksigner` (no Gradle) | `zig build -Dtarget=x86_64-windows-gnu` (100% cross-compilable from Linux! Zero MSVC needed!) | `zig build` on macOS (or cross-compile with Apple SDK sysroot) + `.m` ARC + `xcrun metal` | `zig build` + Xcode / `xcrun` signing for `.ipa` (Apple code-signing & SDK require macOS host for App Store) |

### Key Platform Findings Worth Highlighting

1. **Android OS version ≠ Linux kernel version (verified live on real hardware):**
   Inspecting a real Android 17 (SDK 37, LineageOS 24) phone showed **Linux kernel 4.19.325** alongside a **1080×2400 @ 90 Hz (11.11 ms budget)** display, **400 DPI (2.5×)**, a **126 px top punch-hole cutout**, and **95 px rounded screen corners**.
   - **Implication 1:** Never assume Android phones run Linux 6.x kernels. `core/os` on Android must stick to POSIX/Bionic + `eventfd2`/`futex`/`ppoll`/`clock_gettime` (which work on every kernel since 3.x and every Android API 29+ seccomp filter).
   - **Implication 2:** Android's display reality (90–120 Hz, 2.6M+ pixels, edge-to-edge cutouts, rounded corners) makes **GPU SDF rendering** essential for smooth scrolling, full-screen gradients, and shadows—while keeping the CPU renderer for 2–3 MB Linux desktop tools and deterministic tests.
2. **Android: Vulkan primary + GLES 3.2 fallback:**
   Flutter Impeller's 2025–2026 production roll-out proved two things: (a) **Vulkan** gives faster cold start and far more predictable frame pacing than GLES on modern Android (especially avoiding GLES runtime shader compilation stalls), **but** (b) older MediaTek/Mali drivers still have Vulkan bugs requiring a **GLES 3.2 fallback**. Because `zui`'s GPU renderer only needs **one uber-SDF pipeline + one blur pipeline** (2 shaders total!), maintaining both Vulkan and GLES 3.2 backends over the shared `render/gpu/batch.zig` is tiny (~800 LOC each) and avoids driver traps.
3. **Android Host: Tiny Java Activity vs. Pure `NativeActivity`:**
   `still` proved pure `NativeActivity` (`hasCode="false"`) produces a ~300 KB APK with zero `javac`. However, `still` has no text fields. Every serious cross-platform UI toolkit (Gio, Slint, SDL3, Flutter) uses a **~200–350 line plain Java `Activity` + `SurfaceView`** (still zero Gradle, zero AndroidX/Jetpack, zero Kotlin bloat!) because `InputConnection` (soft keyboard composition, swipe typing, predictive text, Unicode/emoji, backspace), `OnBackInvokedCallback` (Android 16/17 predictive Back), and `WindowInsets` listeners are Java-only framework callbacks.
   - **Best of both worlds:** Support the tiny plain Java shim as the default `zui` Android host (adds ~8–15 KB of `classes.dex`, zero Gradle—compiled directly by `javac` + `d8` in `build.zig`), and keep a zero-Java `NativeActivity` option for display-only/camera/overlay apps that don't need IME.
4. **Windows is 100% cross-compilable from Linux with Zig 0.17.1:**
   Unlike macOS/iOS, Zig ships complete MinGW/Win32 import libraries (`user32`, `gdi32`, `dwmapi`, `d3d11`, `dxgi`, `dcomp`, `dwrite`, `ole32`) out of the box. You can compile and link a native Windows `.exe` with Direct3D 11 + DirectComposition + DirectWrite + Mica directly from Fedora Linux!
5. **macOS & iOS share almost everything:**
   Writing ~350 lines of clean Objective-C (`.m`, ARC) per Apple OS (AppKit for macOS, UIKit for iOS) exposing a plain C header to Zig is dramatically cleaner, safer, and faster to maintain than raw `objc_msgSend` runtime wrappers for protocols like `NSTextInputClient` and `UITextInput`. Metal shaders (`.metal`) compile offline to `.metallib` with zero runtime shader-compile stutter.

---

## 6. Visual Craft & Highest-Performance Rendering Architecture

To make `zui` genuinely **"the most good looking, highest performance Zig UI library"**, we have to design **visual fidelity** and **performance** together. Ugly toolkits aren't slow—they cut visual corners (circular arcs instead of G2 squircles, linear-RGB mushy gradients, jagged 1px borders at 1.25×, ugly box-blur shadows, non-gamma-corrected text). Slow toolkits (Electron, unoptimized CPU canvases, naive triangle tessellators) waste 95% of their budget per pixel.

### 6.1 One Unified Visual Language (Matching CPU & GPU Pixel-for-Pixel)

Every platform renders the **same `draw.List`**, with mathematical parity between CPU and GPU:

1. **True G2 Superellipse Corners (`|x|^n + |y|^n = r^n`, default `n = 5`):**
   Apple's iconic "continuous corners" (iOS/macOS) and `ryos`/`tape`'s look come from curvature-continuous squircles, not circular `border-radius` arcs. Evaluated analytically in both the CPU canvas and the GPU SDF fragment shader with a comptime-shared exponent constant.
2. **Analytic Gaussian Drop Shadows (Zero Blur Pass Cost):**
   Instead of allocating an offscreen shadow texture and running a two-pass Gaussian blur for every card (slow and memory-hungry), both CPU (`canvas.zig` `Blurred`) and GPU (`sdf` shader using `erf` / fast rational `tanh` approximation) evaluate the **exact closed-form 2D Gaussian integral of a rounded box** per pixel in a single quad! Supports multi-layer ambient + key shadows (for realistic depth) at negligible cost.
3. **Seam-Free Premultiplied Borders & Edges:**
   Combine disjoint fill coverage and border ring coverage analytically before a single premultiplied blend (fixing the classic 25% bleed-through seam), with device-pixel edge snapping for crisp 1px hairlines at 1.25×, 1.5×, 2.5×, and 3×.
4. **Perceptually Uniform Color & Linear-Light Blending:**
   - Support **OKLCH** color derivation (theme hover/active/disabled tones, harmonious dark/light ramps, readable contrast auto-generation) in `core/draw/color.zig`.
   - Perform alpha blending and gradient interpolation in **linear light** (or sRGB-encoded framebuffer on GPU, `VK_FORMAT_B8G8R8A8_SRGB` / `MTLPixelFormatBGRA8Unorm_sRGB` / `DXGI_FORMAT_B8G8R8A8_UNORM_SRGB`), eliminating dark muddy fringes on colored text and gradients!
   - Support **Display P3** wide gamut on macOS, iOS, and wide-color Android/Windows displays.
5. **Real Frosted Glass & Backdrop Materials:**
   - **Window-level glass:** Native OS compositor blur wherever available (Wayland `ext-background-effect-v1`, Windows 11 Mica/Acrylic, macOS `NSVisualEffectView`/`NSGlassEffectView`, iOS `UIVisualEffectView`).
   - **In-app floating glass (popovers, floating bars, bottom sheets, media controls):** A **Dual-Kawase** downsample/upsample GPU blur pass (3–4 tiny mip passes at 1/2→1/4→1/8 res: <0.4 ms on mobile GPUs!) plus subtle noise dithering (eliminates 8-bit gradient banding!) and a 1px specular top-edge highlight (the `ryos` frost sheen).
6. **Razor-Sharp Text Across All DPIs & Scripts:**
   - **Subpixel-positioned glyph atlas** (4× horizontal quarter-pixel phases, snapped device-pixel baselines, gamma-corrected coverage blending—prevents thin white-on-black text from looking overly bold or dim).
   - **Tiered text shaping:**
     - Native OS shapers where free & superior: **CoreText** (macOS/iOS) and **DirectWrite** (Windows) give perfect Unicode, BiDi, Arabic/Indic, font fallback, variable fonts, and color emoji at **0 KB binary cost**.
     - **Linux & Android:** Lightweight pure-Zig TrueType (`font_ttf.zig`) as the default zero-dep tier, plus optional **HarfBuzz** (+ `fontconfig` on Linux / `ASystemFontIterator` on Android) for complex scripts, RTL, ligatures, and color emoji.
   - **Color emoji & icons:** Dual-plane atlas (R8 alpha atlas for monochrome glyphs + RGBA8 premultiplied atlas for color emoji and raster images), plus SDF/analytic vector paths for resolution-independent UI icons.
7. **120 Hz Physical Motion:**
   - **Damped harmonic spring physics** (`stiffness`, `damping`, `initial_velocity`) alongside eased curves—so interrupted gestures (flicking a sheet or reversing a hover) preserve velocity instead of snapping awkwardly.
   - **Kinetic scrolling with platform-idiomatic feel:** Desktop wheel smoothing + trackpad momentum, mobile touch inertia with velocity decay and optional edge rubber-banding, automatically respecting OS "Reduce Motion" settings.

### 6.2 GPU Instanced-SDF Architecture (Why It Hits 120 Hz Effortlessly)

Inspired by **Zed GPUI** and `tape/src/gui/gfx.zig`, the entire UI frame compiles down to a **tiny flat array of 64-byte instances** uploaded once per frame to a ring-buffered GPU buffer and drawn in **1–3 `drawInstanced` calls**:

```zig
/// 64-byte aligned GPU primitive (1 cache line). Handles 95% of all UI elements in one draw call.
pub const GpuInstance = extern struct {
    rect: [4]f32,          // device px: x, y, w, h
    clip: [4]f32,          // device px scissor/clip rect: x0, y0, x1, y1 (no draw-call split on clip!)
    color0: [4]f32,        // linear premul RGBA (fill, or gradient start, or text tint)
    color1: [4]f32,        // linear premul RGBA (border, or gradient end)
    uv_or_radii: [4]f32,   // atlas UV rect (glyph/image) OR per-corner radii (tl, tr, br, bl)
    params: [4]f32,        // border_w / blur_sigma, squircle_exp, grad_angle, flags_and_kind
};
```

**Why this destroys traditional triangle-tessellated UI engines (dvui/ImGui/Skia CPU):**
- **Per-instance clip rect inside the shader:** Nested scroll containers and clipped cards **do NOT break GPU batching**! A 300-widget settings screen with 6 scroll clips and 50 text labels still draws in **1 single instanced draw call** (or 2 if there's an in-app glass blur layer).
- **Zero vertex/index tessellation on CPU:** Submitting 500 UI primitives copies `500 × 64 B = 32 KB` to a mapped GPU buffer (~5 µs on CPU!).
- **Sub-millisecond GPU time at 4K & 1080×2400@120 Hz:** Even on mid-range mobile GPUs (like Adreno 610) or integrated laptop GPUs, evaluating one simple SDF fragment shader with a single instanced draw call takes **~1–3 ms**—comfortably inside the **8.33 ms (120 Hz)** budget, with **no full-frame CPU bottleneck on gradients or shadows**.
- **Single-digit MB binary impact:** No Skia (10+ MB), no WebGPU/Dawn (15+ MB), no shader compiler shipped at runtime (MSL/DXBC/SPIR-V compiled offline at build time).

### 6.3 SIMD & Assembly Strategy (Where Low-Level Optimization Actually Wins)

You asked whether going to **assembly or another language** makes `zui` faster. Here is the honest, hardware-grounded breakdown of where every optimization actually moves the needle:

| Hot Path | Best Technique | Expected Speedup | Language / Tool |
|---|---|---|---|
| **Full-screen gradients, shadows, blur, 120 Hz scrolling** | **GPU Instanced-SDF Shaders** | **30–100×** vs CPU | MSL / HLSL / GLSL→SPIR-V |
| **CPU Canvas vertical/angled gradients** (`canvas.zig:320`) | Interior span fast-path + precomputed LUT + **`@Vector` SIMD** (`blendSpan` 4–8 px/iter) | **30–80×** (vertical), **8–15×** (angled) | Pure Zig + `@Vector` |
| **CPU Canvas premultiplied source-over blend** (`blendSpan`, `mask`) | **`@Vector(16, u8)` / `@Vector(8, u16)`** fixed-point `(dst * (255 - a) + 128) >> 8` (4–8 pixels per instruction: ARM64 NEON `umull`/`rshrnb`, x86_64 AVX2 `vpmulhuw`/`vpackuswb`) | **6–12×** over scalar `over()` | Pure Zig `@Vector` (verify asm with `llvm-objdump`; inline asm only if LLVM misses `vpmulhuw`/`sqrdmulh`) |
| **CPU BGRA ↔ RGBA channel swizzle** (Android `ANativeWindow` / PNG) | **`@Vector(16, u8)` `@shuffle`** (compiles to 1-cycle NEON `tbl` / x86 `pshufb`) | **8–12×** over scalar bitshifts | Pure Zig `@Vector` |
| **CPU analytic box shadow** (`canvas.zig:268`) | Vectorize 4-wide/8-wide `f32` `erf` approximation + skip interior opaque box rect completely | **4–8×** | Pure Zig `@Vector(4, f32)` / `@Vector(8, f32)` |
| **Glyph rasterization** (`draw/raster.zig`) | Keep font-rs signed-area prefix sum, vectorize horizontal accumulate + clamp to `u8` (`@Vector(8, f32)` → `u8`) | **2–4×** on cache misses | Pure Zig `@Vector` |
| **Layout & damage diffing** | SoA (Struct-of-Arrays) flat slices in frame arena, cache-friendly indices, O(N) text wrap, hash-table or radix sort for >128 elements | **3–5×** | Pure Zig (data-oriented design) |
| **OS platform shims** (AppKit/UIKit/Android IME) | Thin native host shims (Obj-C `.m`, minimal Java) | Correctness & native latency (not CPU-bound) | Objective-C (ARC), Java (no Gradle) |

**Key takeaway on assembly:** Zig 0.17's built-in `@Vector` SIMD types compile through LLVM directly to **ARM64 NEON** and **x86_64 AVX2/SSE4.1** with full bounds-checking in Debug/ReleaseSafe and zero portability loss. You get 95–100% of hand-written assembly speed in portable Zig, and you only drop to `asm volatile` in the rare case where inspecting `llvm-objdump -d` reveals LLVM failed to emit a specific instruction (e.g., `vpshufb` / `tbl` or saturating narrow). Never write hand-tuned CPU assembly for something that belongs on the GPU!

---

## 7. Concrete Changes Needed in `zui` Before Starting Phase 3a

To avoid rewriting code later, **six surgical foundational updates** should land *before* (or at the very start of) Phase 3a:

1. **Generalize `draw.Scale` ([src/draw/geom.zig](../src/draw/geom.zig:15)):**
   Replace `per120: u32` (Wayland-only) with a general rational or `f32` scale factor (e.g. `Scale { factor: f32 = 1.0 }` with `Scale.fromPer120(u32)` for Wayland and `Scale.fromDpi(f32)` for Android/Windows/Apple), plus add `Insets { left, top, right, bottom: f32 }` to `geom.zig`.
2. **Add `rgba8888` / `rgbx8888` destination formats + SIMD fast-paths to `draw.Canvas`:**
   Allows direct zero-copy rendering into Android `ANativeWindow` (`RGBA_8888`), fixes the 18.3 ms gradient hotspot via span + SIMD, and keeps Wayland `xrgb8888`/`argb8888` untouched.
3. **Add `draw.atlas` and extend `draw.List` minimally for GPU parity:**
   Ensure `draw.List` commands map 1-to-1 to `GpuInstance` (per-corner radii optional, opacity layer push/pop, clip push/pop, blur region, Z-order aware `Damage`). Keep `draw.List` plain data—no GPU handles inside `draw.List`.
4. **Split `src/os/` into portable `core/os` + Linux-specific `platform/linux/os`:**
   - Portable (`core/os`): `time`, `sync` (`Mutex`, `Queue`), `wake`, `log`, `why`.
   - Linux-desktop-only (`platform/linux/os`): `spawn`, `signals`, `private_file` (or cross-platform atomic replace later), `load` (`dlopen`), `sys` raw Linux syscalls.
5. **Define `core/platform` (`Event`, `Window`, `FrameInfo`, `PlatformCmd`, `Host`):**
   - Include **touch (`TouchEvent` with pointer ID + phase + history)**, **IME (`ImeEvent`: preedit/commit/delete/selection)**, **Back (`BackEvent`: started/progress/cancelled/committed)**, **safe-area `Insets`**, **lifecycle (`active`/`paused`/`stopped`/`low_memory`/`surface_lost`)**, and **theme (`dark`/`light`/`accent`/`reduced_motion`/`font_scale`)** in the event union from day one—so Phase 3a widgets never bake in mouse-only or zero-inset assumptions.
   - Implement `platform/linux/adapter.zig` wrapping the existing `surface` + `input` + `dbus.portal` layers, and `core/platform/headless.zig` for tests.
6. **Keep `zui`'s `build.zig` layer enforcement strict across targets:**
   - `core/*` modules compile with `link_libc = false` (or optional) and zero OS-specific imports.
   - `build.zig` selects `platform/linux`, `platform/android`, `platform/windows`, or `platform/apple/{macos,ios}` automatically from `target.result.os.tag` / `abi`.

---

## 8. Recommended Rollout Roadmap (5 Platforms Without Thrashing)

Trying to build all 5 platforms simultaneously will stall everything. The disciplined order that validates the cross-platform boundary early while shipping real apps:

| Milestone | Scope | What It Proves |
|---|---|---|
| **M1 — Speed & Portable Boundary (Linux)** | Fix `Canvas.gradient` + SIMD `blendSpan`, fix `damage.Region` & Z-order, generalize `Scale` + `Insets`, split `core/os` vs `platform/linux/os`, define `core/platform` + `platform/linux/adapter.zig` + `headless.zig`. | Existing 371 Linux tests stay green; large-frame CPU time drops dramatically; `core/` compiles cleanly for `aarch64-linux-android` & `x86_64-windows-gnu` in CI! |
| **M2 — GPU SDF Renderer Core (`render/gpu/batch.zig` + GLES 3.2 / Vulkan)** | Extract/generalize `tape`'s instanced-quad SDF shader + `draw/atlas.zig` + Dual-Kawase blur pass over `draw.List`, verified pixel-for-pixel against CPU goldens on Linux first. | Proves one `draw.List` drives both 2 MB CPU and 120 Hz GPU with identical G2 squircles, shadows, and text. |
| **M3 — Phase 3a Widget Core & `zui.run` (Linux + Headless)** | Immediate-mode layout, IDs, focus, spring animations, scroll, core widgets, `zui.run`, tested via `headless.zig` (pointer + touch + insets) and proven on `ryos` Settings. | Proves the UI API is ergonomic and zero-alloc before porting across OSes. |
| **M4 — Android Backend (First Non-Linux Target)** | `platform/android/` (tiny Gradle-free Java host + optional zero-Java NativeActivity), **Vulkan + GLES 3.2** GPU SDF presenter (plus CPU fallback), `Choreographer` 90/120 Hz pacing, `WindowInsets`, `InputConnection` IME, predictive Back. Tested on real LineageOS/Android hardware via `adb`. | Proves the `core/platform` abstraction across desktop + mobile (touch, cutouts, IME, lifecycle, 90/120 Hz, 16 KiB pages). |
| **M5 — Windows Backend** | `platform/windows/` (pure Zig Win32 + DirectComposition + Direct3D 11 Flip-Discard + WaitableObject + DirectWrite + TSF IME + Mica/Acrylic). Cross-compiled from Linux. | Proves desktop portability, native DirectWrite shaping, and 120 Hz tear-free resize on Windows. |
| **M6 — macOS & iOS Backends (Shared Apple Core)** | `render/gpu/metal/` + `platform/apple/coretext.zig` + thin Obj-C `.m` hosts for AppKit (macOS) and UIKit (iOS) with `CAMetalDisplayLink` ProMotion 120 Hz, `NSTextInputClient`/`UITextInput`, and native Glass/Vibrancy. | Completes all 5 platforms with native-grade Apple feel and shared Metal/CoreText core. |

---

## 9. Key Architectural Risks & Mitigations

| Risk | Mitigation |
|---|---|
| **CPU vs. GPU visual drift** (borders, shadows, gamma, squircle corners look slightly different across backends) | One `draw.List`, comptime-shared G2 exponent & shadow formulas, shared pixel golden suite comparing CPU vs. GLES/Vulkan/D3D11/Metal renders (within tight 1–2/255 tolerance for GPU interpolation). |
| **Android GPU driver fragmentation (MediaTek/Mali Vulkan bugs)** | Keep the GPU shader set minimal (2 pipelines: SDF + Dual-Kawase blur), ship Vulkan primary + GLES 3.2 fallback (like Impeller), and keep the CPU `ANativeWindow` fallback for diagnostics. |
| **Inverted runloop deadlocks / live-resize flicker (macOS, iOS, Windows)** | Reactive `onEvent`/`onFrame` core instead of hard-coding an app-owned `poll` loop; use `presentsWithTransaction` during macOS resize and `WM_PAINT` callback during Windows modal resize. |
| **IME & international text complexity** | Never fake IME through raw keycodes. Wire native IME protocols early (`InputConnection` on Android, `TSF` on Windows, `NSTextInputClient`/`UITextInput` on Apple, `text-input-v3` on Wayland) with strict UTF-16 ↔ UTF-8 index conversion tests. |
| **Binary size / RAM creep on Linux** | Strictly guard Linux desktop's 2–3 MB CPU tier: GPU, HarfBuzz, and desktop services stay optional/`dlopen`ed modules, and `zui`'s existing RSS + zero-allocation tests stay hard gates. |
| **Apple cross-compilation friction on a Linux dev machine** | Keep all UI, layout, batching, and Metal shader logic testable on Linux; keep Obj-C hosts tiny (~350 LOC each) so macOS/iOS CI runners (or a Mac) only compile and sign the thin shell. |

---

## Companion Research

- **[research-2026-12-10-rune-lessons.md](research-2026-12-10-rune-lessons.md)** — Deep dive into `anomalyco/rune` (`feb0797`): kind-pinned mobile shaders, 128-byte instance ABI, vertex-shader pre-clipping, Windfoil GPU outline text, Android `PresentWorker` + ADPF + LTPO voting, analytic springs at `target_present_ns`, real-app bottleneck measurements, CPU↔GPU differential oracle, and headless agent tooling.

---

## 10. Measured Hardware Spike Findings (Moto G52 + Nothing Phone (2a), Zig 0.17.1)

Validated in a standalone pure-Zig GLES 3.2 Android app (`zui-android-demo` / Tempo, zero Gradle, 16 KiB aligned APK, `0` steady-frame heap allocations, `0` GL errors) across **two real Android phones**:
- **Moto G52** (Snapdragon 680 / **Adreno 610**, 1080×2400 @ **90 Hz**, Android 17 / API 37): **6.0–8.8 ms** steady GPU, `90.0 fps`, `0` late frames.
- **Nothing Phone (2a)** (`A142`, Dimensity 7200 Pro / **Mali-G610 MC4**, 1084×2412 @ **120 Hz**): **0.87 ms** steady GPU (`>9×` headroom inside the `8.33 ms` 120 Hz budget), `99 ms` warm first frame.

1. **Mobile TBDR GPU bottlenecks & GLES 3.2 architecture (measured on Adreno 610 & Mali-G610):**
   - **Varying bandwidth dominates:** packing vertex→fragment payloads down to `vec2 + flat vec4 + flat uvec4` (packed `unorm4x8` colors & normalized radii) saved **9.5 ms/frame** on Adreno 610 vs. six flat `vec4` varyings.
   - **Precision traps (`highp int` & `fp16`):** GLSL ES 3.00+ fragment shaders default to `mediump int` (§4.5.3), and Adreno strictly enforces 16 bits, silently corrupting upper bytes of packed `flat uvec4`s — always declare `precision highp int;` and `flat in highp uvec4`. Likewise, `mediump float` (`fp16`, max `65504`) overflows when squaring distances `|v| > 256` (turned a round dial shadow into a solid box); compute SDF distances in `highp`, keep `erf2` / blur color math in `mediump`. Never pass reversed bounds to GLSL ES `smoothstep(hi, lo, x)` (undefined behavior; use `1.0 - smoothstep(lo, hi, x)`).
   - **Persistent-mapped instance ring & zero-`base_instance` slicing:** `GL_EXT_buffer_storage` (`glBufferStorageEXT`, `MAP_PERSISTENT | MAP_COHERENT`, 3-slot fenced ring, `1344 KiB`, 1 `memcpy`/frame) works on **both** Adreno 610 and Mali-G610 MC4. Without `EXT_base_instance`, draw sub-ranges using `glVertexAttribFormat` + `glVertexAttribBinding(loc, 1)` + `glVertexBindingDivisor(1, 1)` once, then `glBindVertexBuffer(1, vbo, first * stride, stride)` per slice.
   - **Cut shaded pixels, don't split trivial programs:** on Adreno 610 an instanced uber-shader costs ~`4–4.6 ms` per full screen of shaded pixels, and switching `glUseProgram` per card (`27–53` draws) hurt both CPU and GPU (`8.66 → 12.12 ms`). Keeping `Kind.fill` inside the uber shader (`~6–12` draws) while reducing overdraw won cleanly: nine-patch flat cores + edge strips, horizontal slabs for discs/rings, 4-band shadows outside opaque covers, hollow boxes with no core fill, and skipping occluded draws + sheet interiors behind opaque full-strength scrims (`15.7 ms → 8.1 ms` with Quick-Add sheet open).
   - **Dual-Kawase Frosted Glass on mobile:** never run `exp2()` per full-screen pixel on Adreno 610 (`+2–3 ms/frame`). Render architectural backdrops once at `1/4` res (cached by content hash) and blit with a 1-tap dithered pass; use a `1/4 → 1/8 → 1/16 → 1/32 → 1/16 → 1/8 → 1/4` pyramid for floating chrome, split glass into two semantic tiers (`surface` vs. denser `chrome`) with a directional top-bevel specular rim (`SRC_OVER` composited in-shader), and latch telemetry readouts (e.g., `ms` pill) at `4 Hz` so content-hashed blur caches stay hot instead of thrashing every frame.
   - **Zero-stall GPU & CPU profiling:** `EXT_disjoint_timer_query` (`0x88BF` `TIME_ELAPSED`, `0x8FBB` `GPU_DISJOINT_EXT`) works via core `glBeginQuery`/`glEndQuery`/`glGetQueryObjectuiv` on a 4-query non-blocking ring on both Adreno & Mali; pair with `clock_gettime(.THREAD_CPUTIME_ID)` to separate app build time from GL driver wait.
2. **Apple G2 corners, crisp text, curves, and icons:**
   - Core Animation continuous corners (`CONTINUOUS_K = 1.52866483` polynomial, clamped `r_eff <= min(hs) / K` so capsules/pills never crease) compile fast with zero `pow()` calls.
   - **Glyph blur & bidirectional sRGB jaggies root causes:** even when `Text.draw` rounds glyph pens, `Batch.mapRect` adding fractional scroll/slide offsets smears atlas texels under `GL_LINEAR`. Integer-snapping glyph quads at `scale == 1`, adding 4× horizontal subpixel glyph phases (`0 / 0.25 / 0.5 / 0.75 px`), tightening quadratic glyph curve flattening (`tolerance = 14.0`, halving worst error `0.144 → 0.067 px` at startup only), and baking optically centered vector icons via `raster.zig` with `@max` stroke union (avoiding translucent stroke double-blending) eliminates softness & spacing jitter. Equally critical: blending anti-aliased edges in raw **sRGB** fails in **both** polarities — it crushes **light-on-dark** edges (`25%` coverage drops to `12%` physical light) AND bloats/crunches **dark-on-bright** edges (e.g. dark text on bright coral/paper pills), while `smoothstep` S-curves steepen the center ramp (`1.5×` slope) and accentuate stair-steps on high-chroma curved pills. Using a constant-slope SDF filter (`clamp(0.5 - d * 0.75, 0.0, 1.0)`) with bidirectional linear-light coverage compensation (`gamma ≈ 0.58` bright-on-dark / `gamma ≈ 1.45` dark-on-bright for text, `0.70 / 1.35` for SDF shapes) — or rendering into a true linear-light `GL_SRGB8_ALPHA8` / Vulkan `SRGB` swapchain in `zui` M2 — produces crisp, butter-smooth curves and typography in every theme.
3. **Android platform plumbing (`NativeActivity` API 31–37):**
   - **Dynamic max refresh rate:** link `libnativewindow` (where `ANativeWindow_setFrameRate` lives, not `libandroid`), never hardcode `90 Hz` — query `Display.getSupportedModes()` max Hz at current physical resolution (`90 Hz` on Moto G52, `120 Hz` on Nothing Phone (2a)) and accept `3..25 ms` `AChoreographer` intervals.
   - **Edge-to-edge visible system bars & theme-synced icons:** never ship `Theme.*.Fullscreen` or `AWINDOW_FLAG_FULLSCREEN` for normal UI apps (hides the user's status bar). Use `Theme.Black.NoTitleBar`, `window.setDecorFitsSystemWindows(false)`, transparent status/nav bars with `setStatusBarContrastEnforced(false)` / `setNavigationBarContrastEnforced(false)`, `WindowInsetsController.show(statusBars)`, and dynamically toggle `APPEARANCE_LIGHT_STATUS_BARS (8) | APPEARANCE_LIGHT_NAVIGATION_BARS (16)` whenever switching between light and dark themes.
   - **Android 11–17 soft keyboard (`IME`) without Java glue:** neither `ANativeActivity_showSoftInput` nor `InputMethodManager.showSoftInput(decorView)` works on API 37 (`view NativeContentView is not served`). Attach a hidden `1×1` transparent `EditText` via `addContentView` on the UI thread, bridge commands from the app thread over a `pipe2(CLOEXEC | NONBLOCK)` watched by the main thread's `ALooper_addFd`, use `ADJUST_NOTHING (0x30)` + `getRootWindowInsets().getInsets(ime())`, and mirror/poll `getText()` (or add an optional tiny Java `TextWatcher` helper later).
   - **Haptics portability:** probe `VibratorManager` (`areAllPrimitivesSupported`, `hasAmplitudeControl`) at startup and cache `VibrationEffect` GlobalRefs: scaled composition primitives (`0.22–0.62`) on modern LRAs, ultra-short `7–17 ms` impulses on budget ERMs (Moto G52 reported `primitives=false, amp=false, touch_attrs=true`), `USAGE_TOUCH`, and `24 ms` rate-limiting for scrub/hover micro-detents.
4. **Animation loop, native lifecycle, SQLite & leak discipline:**
   - **Mid-frame spring activation invariant:** an event-driven loop that keeps drawing while `build()` returns "still moving" must check `springsActive(now)` **both** before and after `build()`, otherwise any spring started mid-layout stops on frame 1.
   - **Zero-leak lifecycle:** full `gpu.deinit()` + `haptics.deinit()` + `db.close()` on `.destroy` kept `EGL mtrack` (`41,104 KB`) and `GL mtrack` (`576 KB`) completely flat (`0 KB` growth) across repeated `HOME` → relaunch (`surfaceDestroyed`/`surfaceCreated`) memory soaks.
   - **Bundled SQLite 3.55.0:** compiles with **0 warnings** (`zig cc -Wall -Wextra`, note `zig build-lib` suppresses clang warnings so verify with `zig cc`) for `aarch64-linux-android.31` using `-DSQLITE_TEMP_STORE=3` (Android apps cannot write `/tmp`), WAL + `synchronous=NORMAL`, `~144 µs` atomic saves, verified across 5× `SIGKILL` crash tests. Note `@cImport` is removed in Zig 0.17.1 — use `translate-c` modules or direct `extern fn`.
5. **Frame pacing at 120 Hz while in use (measured 2026-12-11 on the Nothing Phone (2a); Tempo now lives in [zroid-tools](https://github.com/fakelozic/zroid-tools/tree/main/apps/tempo)):**
   - **Nothing that can block on another process runs on the frame thread.** A haptic tick (`Vibrator.vibrate` through JNI, a binder call) blocked its caller 2–9 ms; made from the frame thread after a tap, it made the next frame's callback start 5–9 ms late and miss the 8.33 ms budget about once per tab switch. Haptics moved to their own thread (a queue and an eventfd): 15–19 → 8 misses per 20 switches. zui's equivalents are D-Bus and portal calls, IME and clipboard requests, and Wayland roundtrips: the frame path only queues them.
   - **The animation clock is when the frame reaches the screen, from the platform.** Android's `choreographer.h` says not to advance animations with the vsync time but with the frame timeline's expected presentation time (API 33; vsync + ~24 ms on this phone). Tempo had used vsync plus a refresh period learned as a running average of frame gaps: one miss pulled it from 8.33 to ~9.4 ms, so the next dozen frames were up to 1 ms off the screen's timing. With the platform's time: worst step 2.1–3.6 → 0.6–0.9 ms per 16 flings. The exact refresh period comes from `AChoreographer_registerRefreshRateCallback`. On Wayland the thing to check is the presentation-time protocol's feedback (when a frame was shown, and the refresh interval).
   - **Budget for the slow cores.** The same frame cost 1.5–3 ms of CPU on a Cortex-A78 and 9–12 ms on an A55, and the scheduler sometimes ran Tempo's frame thread on the A55s for whole seconds; most remaining misses (0–5% of frames in a fling, varying from run to run) came from those periods. Android's performance-hint API made no measurable difference in A/B runs. A frame's CPU work needs to fit the budget on the small cores, not just the big ones.
   - **Count misses honestly, and have the loop explain them.** A frame is late only if the previous frame asked for it: a touch after a pause just had nothing to draw. Tempo's opt-in late-frame log (`src/pacing.zig`) logs each miss with the frame before it: callback delay, work per stage, swap wait, and which core it ran on. That's how the haptics and the clock were found. zui's frame loop should have the same built in.
6. **A touch stops a moving list only where it lands on that list (found 2026-12-11 in Tempo):**
   - Tempo's scroller "caught" any touch while the list was flinging or springing back, and a caught touch is not a tap. That held for the whole screen, so after a quick up-and-down scroll a tap on the tab bar, the + button or the header did nothing for as long as the list kept moving (on the phone, every tab tap within about a second of the scroll). Android and iOS do it this way: only touches that land on the moving list stop it. Controls that float over the list, or sit outside it, take their taps as normal. The fix hit-tests first: the touch must land on the list's viewport and not on a control floating over it. The set of floating controls is now one function, also used to decide what a drag may scroll.
   - **A caught list must be let go.** The catch left the scroller idle wherever it stopped. If that was during the spring-back past an edge, the list stayed stretched (a gap above its first item) until the next scroll. Now lifting a finger that stopped the list without dragging it releases the list with zero velocity, so a stretched list springs back from where it was stopped.
   - For zui's scroll views: hit-test before any gesture state changes. Treat "the finger stopped me" as a scroll-view event that always ends in a release (on lift or cancel).
7. **A frame budget, and making the platform keep to it (measured 2026-12-11 in Tempo, Nothing Phone (2a)):**
   - **One budget, two numbers.** Tempo's budget is 6 ms for a 120 Hz frame. It covers the CPU (everything the frame thread does, the swap included) and "ready" (frame start until the GPU has finished drawing it). Each frame logs its stages (build, upload, blur, clear, draws, swap), its offscreen passes and its core. That's how each problem below was found. zui's frame loop should have this built in.
   - **Light frames get slow clocks.** Energy-aware schedulers keep a UI thread that is busy a third of the time on slow, down-clocked cores. During flings the phone's small cores sat at 480 MHz of 2 GHz, and frames that take 2.9 ms at full clock ran up to 12 ms. The fix is to tell the OS the deadline through its own API. Android: a performance-hint session with target = the budget (not the vsync period: the system works towards the target, so a loose one slows frames down), a graphics-pipeline session reporting start-to-GPU-done, and a workload notice when a touch starts after rest. CPU p99 went from 4–5 to 3.2 ms. Linux: an unprivileged thread can raise its own `uclamp_min` (`sched_setattr`). It matters under schedutil (ARM laptops); intel_pstate/HWP desktops pick their own clocks. zui's platform layer needs a "frame deadline" hook with one backend per OS.
   - **Don't trust GPU timer queries; ask the platform when the frame was ready.** On a Mali-G610 almost every `GL_EXT_disjoint_timer_query` result is flagged disjoint (GPU clock changes), so none can be used. Android's EGL frame timestamps give when the GPU finished each frame. On Wayland the counterpart is presentation feedback (when it was shown); for GPU time on Mesa, timer queries are fine.
   - **Driver cost is per render pass.** On this Mali the frame thread's time was mostly driver work at pass boundaries (`glBindFramebuffer`, `glClear`, `eglSwapBuffers`). Draw calls cost ~3.5% in total. A 7-pass frosted-glass chain costs ~1–3.5 ms of CPU, depending on clocks. zui's blur design should count passes, not only pixels.
   - **What's left is GPU work.** With the CPU at ~2 ms, frames are ready ~5.5 ms (median) to 8.6 ms (p95) after they start, so the GPU's share of the full-screen pass and the blur is the next thing to cut.
