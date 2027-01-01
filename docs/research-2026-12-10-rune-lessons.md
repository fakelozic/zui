# Architectural & Performance Lessons from `anomalyco/rune`

> Historical study. The [current plan](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) targets Linux and Android with CPU
> rendering by default. Its milestone numbers supersede the ones below. See also the
> [19 December follow-up](research-2026-12-19-rune-interaction.md) for the interaction tests.

**Date:** 2026-12-10
**Source studied:** `github.com/anomalyco/rune` @ `feb0797` (MIT license; shallow clone inspected for architecture, shaders, benchmarks, and mobile/desktop platform notes).
**Companion doc:** [research-2026-12-10-cross-platform.md](research-2026-12-10-cross-platform.md)

This note distills what `zui` should **adopt**, **improve upon in Zig**, and **avoid** from Rune — one of the most thoroughly profiled GPU-rendered cross-platform UI frameworks targeting the exact same 5 platforms as `zui` (Linux, Android, Windows, macOS, iOS, plus Web).

---

## 1. Executive Summary: The 10 Highest-Leverage Takeaways for `zui`

| # | Rune Discovery / Pattern | Measured Impact in Rune | Action for `zui` |
|---|---|---|---|
| 1 | **Kind-pinned shaders sharing one uber layout** (`image_fast.wgsl`, `PINNED_KIND`) | Cuts fragment VGPR pressure & boosts wave occupancy on mobile TBDR GPUs (Adreno/Mali) with **zero** bind-group or vertex-buffer switches | **Adopt in M2:** Keep one `GpuInstance` buffer + one bind group, compile specialized pipelines (`Rect`, `Glyph`, `ImageFast`, `Shadow`) alongside the full uber fallback |
| 2 | **Vertex-shader pre-clipping + band-split big shadows/borders** (`shader.wgsl`) | Zero fragment rasterization for clipped-out regions and interior pixels of large shadows/borders without breaking instanced batching | **Adopt in M2:** Clip quads against `clip` (±1 px AA apron) in VS, use `@builtin(position)` in FS (fixes D3D12 ULP drift & glyph texel boundary bugs), band-split big shadows/borders |
| 3 | **Direct native GPU APIs vs `wgpu` overhead** (`research/34`, `35`) | Native Metal cut overlay CPU `9.4% → 6.7%`, allocs `65 → 7`, cmd buffers `6 → 1`, completion handlers `2 → 0`; native Vulkan/DX12 floor is `0` allocs & `1` submit vs `wgpu`'s `81–91` allocs & `2` submits | **Validates `zui`'s plan:** Own thin native Metal, D3D11/12, Vulkan, and GLES 3.2 backends directly in Zig with persistently mapped upload rings (no `wgpu` layer) |
| 4 | **Precompiled shaders / zero runtime shader compile** (`research/34`) | Precompiled `.metallib` cut cold blur init `727 ms → 45 ms` (macOS) and full pipeline set `6,631 ms → 440 ms` (iOS sim) | **Adopt in M2:** Precompile SPIR-V / DXBC / `.metallib` at build time; keep total pipeline count tiny (<10) |
| 5 | **Android 120 Hz stack: `PresentWorker` + ADPF + `Surface.setFrameRate` + `Mailbox`** (`ANDROID.md`) | Keeps UI thread free of `vkQueuePresentKHR` stalls; wakes CPU/GPU clocks cleanly after idle (`notifyWorkloadReset`); steps LTPO down at rest | **Adopt in M4 (Android):** Offload Vulkan `queueSubmit`/`queuePresent` to a display-priority `PresentWorker`, wire `APerformanceHintSession` (API 33+) via `dlopen("libandroid.so")`, vote `Surface.setFrameRate` |
| 6 | **Don't let `Node`/`El` bloat — split hot/cold from day one** (`research/37`, `38`) | Rune's `Node` grew to **1.7 KB** (`El` 1.15 KB); `memmove`/`clone` became 15–20% of commit CPU | **Do better in Zig (M3):** Design `NodeHot` (~64–128 B SoA) + optional `cold_idx` from the start; pass slices/indices, never clone 1.7 KB structs |
| 7 | **Lazy virtual lists + partial window remount + cached glyph quads** (`research/33`, `37`, `38`) | Eager `virtualize` made chat typing take `14.8 ms`; lazy `virtual_rows` + partial remount + cached glyph quads dropped chat typing p95 `13.0 → 2.36 ms`, resize `17.6 → 2.79 ms`, glyph iteration `26% → 1.4%` | **Adopt in M3:** Virtual lists must be lazy-by-default (`row(index)` callback), shifting the scroll window must only build newly entering rows, and text nodes must cache flat glyph quads translated on scroll |
| 8 | **Analytic springs sampled at `target_present_ns`, never running `view()` to animate** (`rune-motion`, `research/15`) | 0% view/layout cost during animations; immune to frame-time jitter (`|x_rendered - x_ideal(t_present)| ≈ 0`); exact settle times stop redraws cleanly | **Adopt in M3:** Build closed-form springs/decay/OKLab color tracks in `src/core/motion/` sampled at compositor `target_present_ns` |
| 9 | **Windfoil GPU outline text + CoreGraphics-matched raster** (`outline.wgsl`, `research/23`) | Sharp text at any zoom/DPI without atlas thrashing; optional dual-source RGB subpixel; SSIM `.985–.991` vs CoreText | **Adopt in M2/M3:** Ship R8 atlas glyphs first (fast & simple), keep the `Instance` ABI ready to add Windfoil banded-quadratic outline glyphs as a second mode |
| 10 | **Differential CPU↔GPU oracle + Agent-first headless tooling + Wall-vs-CPU stall log** (`rune-ref`, `tooling.rs`, `research/24`, `33`) | Caught an 83-level glyph texel-boundary bug immediately; zero-outlier ≤ 2 LSB gate across Metal/DX12/WARP; wall-vs-CPU log exposed a 540 ms blocking socket read hiding in a 3 ms CPU frame | **Adopt in M1/M2:** Use `zui`'s existing CPU `Canvas` as a zero-outlier differential oracle for GPU shaders + add headless `--snap`/`--tree`/`--script` + log wall vs thread-CPU time per frame |

---

## 2. GPU Renderer & Shader Architecture (`rune-paint`, `shaders/`, `rune-staging`)

### 2.1 The 128-byte `Instance` ABI (`crates/rune-paint/src/instance.rs`)
Rune uses a **128-byte** (`8 × vec4`) `#[repr(C)]` `Instance` in device pixels, compared to our initial 64-byte sketch in [research-2026-12-10-cross-platform.md](research-2026-12-10-cross-platform.md):

```text
0..16   rect:   vec4<f32>   // x, y, w, h (device px)
16..32  radii:  vec4<f32>   // per-corner TL, TR, BR, BL (negative = Apple continuous squircle!)
32..48  fill:   vec4<f32>   // premultiplied linear RGBA
48..64  border: vec4<f32>   // premultiplied border RGBA (or kind-specific payload)
64..80  params: vec4<f32>   // [border_w, kind, shadow_sigma/soft, opacity/gamma]
80..96  uv:     vec4<f32>   // atlas rect, gradient end color, per-side borders, or band window
96..112 clip:   vec4<f32>   // x0, y0, x1, y1 hard clip rect
112..128 fade:  vec4<u32>   // packed f16 soft scroll-fade widths + rounded-clip radii
```

**Why 128 bytes vs 64 bytes is worth evaluating carefully for `zui`:**
- **Pro 128 B (Rune's choice):** Supports **per-corner radii**, **continuous corners via sign bit**, **full linear f32 premultiplied HDR/P3 colors** (no 8-bit banding in linear light or Display P3!), **separate fill + border in ONE quad** (cutting draw instances in half for bordered cards/inputs), **soft scroll-edge fades**, and **rounded clips** (`fade.w`) with zero extra masks or passes. At 1,000 instances, 128 B is still only **128 KB/frame** (~0.01 ms PCIe/UMA upload).
- **Pro 64 B:** Half the vertex bandwidth on ultra-low-end mobile GPUs; easily fits if colors are packed `f16x4` (`u64`) and radii are `f16x4` (`u64`).
- **Best-of-both design for `zui`:** Consider **96 B or 128 B** (or 64 B with `f16x4` colors + `f16x4` radii + `f16x4` clip — note that `f16` covers ±65,504 with exact integers up to 2,048 and 0.5 px precision up to 4,096, though `rect` & `clip` should stay `f32` for 4K/8K subpixel precision!). Specifically, **96 B (6 × vec4)** with `f32` `rect`/`clip`, `f16x4` linear HDR colors (fill + border in 16 B!), and packed `radii`/`params`/`fade` gets **all** of Rune's visual power at 25% less bandwidth than 128 B.

### 2.2 Shader Tricks Worth Stealing Verbatim

1. **Vertex-shader quad clipping (`shader.wgsl:79-96`):**
   - For non-rotated quads, clamp `[lo, hi]` against `[clip.xy - 1, clip.zw + 1]` in the vertex shader. If `hi <= lo`, emit a degenerate quad (`hi = lo`) so the GPU rasterizer discards the instance before fragment shading — zero scissor state changes, zero wasted fill rate.
2. **Use `@builtin(position).xy + projection.xy` in the fragment shader (`shader.wgsl:579-582`, `research/24`):**
   - Interpolated vertex `p` drifts by subpixel ULPs on D3D12 (and between GPUs), causing `floor(p)` on glyph atlas lookups to jump to an adjacent texel column (**83-level error** caught by `rune-ref`!). Deriving coordinates from exact rasterizer pixel center `@builtin(position)` fixes this completely across Metal, Vulkan, D3D, and GLES.
3. **Band-splitting large shadows & borders (`shader.wgsl:73-78`):**
   - A 1200×800 modal shadow or 1 px border ring around a huge card doesn't rasterize the 960,000 interior pixels — split it into 4 narrow edge bands using a band window (`uv.z < 0`), plus a 6σ interior shortcut (`SHADOW_INSIDE`) for shadows.
4. **Evan Wallace analytic rounded-rect shadow (`shader.wgsl:130-174`):**
   - Exact `erf2` horizontal integral + 4 Gaussian vertical samples. Single pass, zero FBOs, zero tile flushes on mobile TBDR GPUs.
   - Bonus detail (`shader.wgsl:617-622`): shadows under translucent OS glass materials (`NSGlassEffectView` / Wayland blur) punch out the interior hole analytically so the shadow doesn't darken the translucent glass!
5. **Apple continuous corners (squircles) via negative radius (`clip.wgsl:10-19`):**
   - `r < 0` selects Core Animation's continuous corner (`CONTINUOUS_K = 1.52866483` + 4-term even polynomial in `u`), matching Apple's curvature within **0.32%** using zero extra bytes in the instance struct.
6. **Border-over-fill bleed avoidance (`shader.wgsl:475-487`):**
   - On a rounded box with an opaque border, pull the inner fill coverage inward by `bw * 0.5` (Chromium's bleed avoidance) so the fill color never fringes the anti-aliased outer edge of the border.
7. **Single-tap clamped image atlas sampling (`shader.wgsl:287-295`, `ANDROID.md:153`):**
   - Hardware bilinear `textureSampleLevel` clamped to `[lo + 0.5, hi + 0.5]` texel centers prevents neighboring atlas slots from bleeding with **zero wasted atlas gutter** and only **1 texture tap** instead of 4 manual `textureLoad`s.
8. **Kind-pinned mobile pipelines (`image_fast.wgsl`, `variant.rs:64-101`):**
   - One uber-shader has high register (VGPR) pressure on mobile tile GPUs (Adreno, Mali), hurting wave occupancy.
   - Rune keeps the **exact same bind group and vertex buffer** across specialized pipelines (`PinnedRect`, `PinnedShadow`, `PinnedGlyphAtlas`, `PinnedImageFast`) that compile with `const PINNED_KIND = k` (letting the shader compiler dead-code-eliminate all other kinds). Mid-pass pipeline switches cost zero resource rebinds while maximizing mobile GPU throughput.
9. **Pure-integer `unpack_f16` (`clip.wgsl:110-125`) & scalar fallback on Android `x86_64` (`instance.rs:342-345`):**
   - Bit-twiddling `f16` decode in the shader avoids needing `SHADER_FLOAT16` extensions on GLES 3.0 / older Android drivers.
   - On CPU, Android `x86_64` QEMU emulators falsely advertise `F16C` and crash with `SIGILL` on `vcvtps2ph` — good gotcha to remember when running CI on Android emulators!
10. **Dual-filter backdrop blur pyramid (`backdrop_blur.wgsl`):**
    - 13-tap Jimenez downsample + 9-tap tent upsample with continuous crossfade (`u.w.x`) between adjacent pyramid levels (so animated blur radius never "pops" between discrete mip levels!) and clamped region bounds (so edges repeat instead of darkening).
11. **Zero-alloc GPU upload staging ring (`crates/rune-staging`):**
    - Never allocate a staging buffer per upload. Keep a ring of persistently mapped 128 KB–4 MB chunks recycled on GPU completion, with a **direct write bypass** on UMA targets (Apple Silicon Metal `MTLStorageModeShared` and mobile unified memory) where CPU writes directly into shared memory (+3 kinstr vs +347 kinstr for staged blit!).
    - On idle (`trim`), release oversized burst chunks down to 2 small chunks (≤ 1 MB) so idle RSS stays low.

### 2.3 Real Driver Bugs Rune Hit (Saved Us Weeks of Debugging)
From Rune's `Cargo.toml` vendored patches and `research/24`, `34`, `35`:
- **NVIDIA DX12 ROP blending quantization (`research/24:120-128`):** NVIDIA pre-quantizes linear fragment output to 8-bit sRGB before blending into `Rgba8UnormSrgb`, causing up to 3 LSB drift on 4–5 overlapping translucent draws (vs ≤ 2 LSB on Metal/AMD/WARP).
- **DX12 `ID3D12CommandAllocator` memory slabs (`Cargo.toml:129`):** Resetting an allocator after a peak-size frame doesn't release driver peak slabs — recreate the allocator after 32 cooled-down frames to drop RSS back down.
- **Vulkan NVIDIA command pool bloat (`Cargo.toml:129`):** Destroy/recreate transient command pools (or `vkTrimCommandPool`) when frame command count drops so NVIDIA releases peak host memory.
- **GLES shader compile stalls (`Cargo.toml:129`):** Never query `GL_COMPILE_STATUS` synchronously after each shader compile (forces pipeline flush); defer checks to link failure and use `KHR_parallel_shader_compile` when present.
- **Windows `winit` TaskbarList COM tax (`Cargo.toml:142-145`):** Touching `ITaskbarList` at window creation costs **7.8 ms** and loads **9 shell DLLs** before frame 1. Skip it and load system DLLs with `LOAD_LIBRARY_SEARCH_SYSTEM32`.
- **Windows `CreateWindow` display scale (`Cargo.toml:144-145`):** Always create windows at their target monitor position so they are born at the right DPI instead of spawning at 1× and triggering an immediate resize/rescale flash.
- **Metal fast-math `atan2(x, -0.0)` (`shader.wgsl:647-649`):** Metal's fast-math can flip the sign of `atan2(q.x, -0.0)` in conic gradients; guard `q.y == 0.0` explicitly.

---

## 3. Text Quality & GPU Outlines (`outline.wgsl`, `research/23`)

1. **Windfoil GPU outline glyphs (`outline.wgsl`, DesLauriers 2026):**
   - Stores xy-monotone quadratic Bezier outlines in horizontal bands inside a `u32` texture (`texture_2d<u32>`).
   - Evaluates exact closed-form box-filtered winding coverage per pixel in the fragment shader — plus CoreGraphics-style vertical autohint (`outline_hint`) and stem dilation (`outline_move`) right in the shader!
   - Supports optional dual-source RGB subpixel (`OUTLINE_SUBPIXEL` + `@blend_src(0/1)`) on desktop LCD displays without pre-rasterizing 3× wide bitmaps.
   - **Why this matters for `zui`:** In M2, start with `zui`'s existing R8 glyph atlas (fast, tiny, works on GLES 3.0). In M3+, Windfoil is an awesome upgrade for crisp arbitrary-scale zoom, pinch-to-zoom on mobile, and eliminating glyph-atlas memory bloat for CJK/multi-size text.
2. **Text under motion (`research/15`, `23`):**
   - Whole-pixel baselines + **quarter-pixel horizontal phases** (4 cached phases) + grayscale while animating, snapping cleanly to rest at the spring's exact analytic settle time (zero atlas churn at rest).
3. **CoreGraphics parity on macOS (`research/23`):**
   - Uncalibrated grayscale coverage looks noticeably too thin on macOS light-on-dark / dark-on-light text (up to **30% ink weight error**!). Polarity- and scale-aware luminance gamma / slight stem dilation brings weight error from **30% → 2.7–4.0%** and SSIM to **0.98–0.99**.
4. **In-place re-break & elision cache (`research/38`):**
   - Cache `truncate` / `max_lines` ellipsis cuts so live resize doesn't re-run binary-search shaping probes on unchanged strings.
   - Keep shaped runs separated from line-break geometry so changing container width only re-breaks lines without re-shaping glyphs.

---

## 4. Runtime, Virtualization, Layout & Motion (`research/15`, `33`, `37`, `38`, `rune-motion`)

Rune's empirical profiling of **four real apps** (1,200-message AI coding client, 895-task Kanban board, team chat, 601-note reader) revealed where CPU time *actually* goes — and debunked several common myths:

### 4.1 What Actually Bottlenecks Real UI Apps (and What Doesn't)
- **NOT the bottleneck:** Flexbox layout (1–4% steady, 6–14% resize) and text shaping (0–3.5% steady).
- **THE REAL bottlenecks:**
  1. **Rebuilding eager lists:** An eager `virtualize(all_rows)` that constructs all 1,200 rows and discards offscreen ones caused **14.8 ms keystroke latency** and **18–44 ms resize frames**. Switching to lazy `virtual_rows` + partial remount on scroll window shift (`CommitWhy::VIRTUAL`) cut team chat typing p95 from **13.0 ms → 2.36 ms** and resize p50 from **17.6 ms → 2.79 ms** (0 frames over 8.3 ms!).
  2. **Fat `Node` / `El` structs:** Rune's `Node` hit **1.7 KB** (`El` 1,152 B). Moving and cloning `Node`s consumed **15–20% of commit CPU** in `memmove`!
     - **`zui` advantage in Zig:** Design **SoA / hot-cold node storage** from day 1 (`NodeHot` ≤ 96–128 bytes: bounds, parent/child/sibling indices, flags, style/cold handle; rare fields like shadows, gradients, a11y labels, tooltip, drag callbacks live in compact side tables indexed only when the bitflag is set).
  3. **Re-iterating shaped glyphs every paint frame:** Walking shaped runs per frame took **15–26% of scroll CPU**. Caching flat glyph quads per text node (keyed by layout + scale + color) and translating on scroll dropped glyph emit from **26% → 0–1.4%**.
  4. **Hidden per-frame `O(N)` scans & ancestor walks:** Walking up to root per hit-testable node (`subtree_exiting`) or rebuilding key maps (`Keyed::new`) every frame cost **15–20%** on large trees. Precompute bitflags in a single forward pass per commit.
  5. **App-side main-thread blocking I/O:** A blocking Unix socket read caused **263–540 ms wall hitches** while thread-CPU stayed at **3 ms**. Logging both `wall_ns` and `thread_cpu_ns` per frame immediately flags `wall >> cpu` stalls during development!

### 4.2 Analytic Motion (`crates/rune-motion`, `research/15`)
- **View never runs just to animate:** App commits declare *target* styles/layout; a dedicated SoA `AnimationStore` + `Scene` advances analytic springs (`Spring(duration, bounce)` closed form for under/critically/over-damped regimes), decay flings (`x(t)` closed form matching iOS `0.998/ms` & Android spline), and **premultiplied OKLab color interpolation** (no muddy gray midpoints!) with **zero per-frame allocations**.
- **Sample at `target_present_ns`, never `now()`:** Every spring evaluates at the compositor's predicted scanout timestamp (`CAMetalDisplayLink.targetPresentationTimestamp`, `AChoreographer` frame time, `wp_presentation_time`, DXGI stats). A late frame shows the exact position for when photons actually hit the eye — zero velocity hiccup.
- **Exact settle times:** Analytic springs know mathematically when `|x - target| < ε && |v| < ε_v`, so the runtime schedules zero extra frames once settled (0% idle CPU).
- **Spatial vs. Effects springs (Material 3 Expressive):** Spatial channels (position, size, scale) may overshoot/bounce; effect channels (opacity, color, blur) are always critically damped (never overshoot).
- **Gesture velocity & input resampling (`research/15 §3–4`):**
  - Use Android's **impulse velocity tracker** (`v = sqrt(2 * Σ Δv|v|)` over 100 ms horizon, 40 ms stopped rule) using full-rate hardware coalesced touch timestamps — far less noisy at release than least-squares.
  - Resample pointer/touch position to `t_present - 5 ms` (interpolating between events or clamping extrapolation to ≤ 8 ms) + **late-latch** active drag transforms right before GPU uniform upload.

---

## 5. Mobile & Desktop Platform Shell Tricks (`ANDROID.md`, `IOS.md`, `research/26`)

### 5.1 Android (`ANDROID.md`) — Validates & Upgrades Our M4 Design
Rune made the exact same core decision we reached in [research-2026-12-10-cross-platform.md](research-2026-12-10-cross-platform.md): **do NOT use `winit`/`NativeActivity` for Android apps** — use a thin JVM/Kotlin `Activity` + `SurfaceView` + `Choreographer` + `InputConnection` driving a native `LayerHost` over `ANativeWindow` via JNI, packaged **without Gradle** (`aapt2`, `d8`, `zipalign`, `apksigner`).

Specific upgrades to pull into `zui`'s M4 Android plan:
1. **`LayerHost` detach/reattach across `surfaceDestroyed`/`surfaceCreated`:** App state, widget tree, and GPU device survive Home/Recents/screen-off without recreating the runtime or losing scroll/text state.
2. **Dedicated `PresentWorker` thread on Vulkan:** Hands `encoder.finish()` + `vkQueueSubmit` + `vkQueuePresentKHR` off to a `THREAD_PRIORITY_URGENT_DISPLAY` worker thread (drained before next acquire/resize) so the Android UI thread returns to `Choreographer` and touch dispatch immediately instead of blocking inside `vkQueuePresentKHR`.
3. **ADPF (`APerformanceHintSession`, API 33+):** Dynamically loaded from `libandroid.so`, tracking both UI thread and `PresentWorker`, reporting combined frame CPU/present time against the active refresh budget, and calling `notifyWorkloadReset(cpu=true, gpu=true)` (API 36+) after ≥ 500 ms idle so the SoC governor ramps clocks *before* the first touch-scroll frame drops!
4. **LTPO refresh-rate voting (`Surface.setFrameRate`, API 30+/31+):** Vote highest supported refresh rate at current resolution when animating (`CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS`), and **clear the vote** on pause/idle so LTPO OLEDs drop to 1–10 Hz and save battery.
5. **Swapchain present mode:** Prefer `VK_PRESENT_MODE_MAILBOX_KHR` on Android Vulkan (falling back to `FIFO`, never `IMMEDIATE`).
6. **Separate `safe_area` vs `keyboard_inset`:** Hardware cutouts/system bars stay in `safe_area`; soft keyboard height lives in `keyboard_inset` (`SOFT_INPUT_ADJUST_NOTHING` so Android doesn't jank-resize the SurfaceView!) so views pad with `max(safe_area.bottom, keyboard_inset)` and scroll focused inputs smoothly with the keyboard animation.
7. **Sync Escape-first Back handling:** Route Android Back as `Key.escape` through a synchronous zero-dt pass; if consumed (closes modal/drawer/blurs text), stay open; if unconsumed, move task to back (`moveTaskToBack`) so state survives launcher re-entry.
8. **Pure lifecycle state machine (`machine.rs`):** Model surface attach/detach, pause/resume, resize, Choreographer dedup, and `Attempt` fencing tokens as a pure, host-testable Zig state machine that runs in `zig build test` on Linux!

### 5.2 iOS & macOS (`IOS.md`, `research/26`)
1. **iOS `RuneView` (`UIView` + `CAMetalLayer` + `CADisplayLink`):**
   - `Info.plist` **must** include `CADisableMinimumFrameDurationOnPhone = true` or iOS caps `CADisplayLink` at 60 Hz on ProMotion 120 Hz iPhones!
   - Transparent `scrollsToTop` sentinel `UIScrollView` so tapping the iOS status bar scrolls the primary `zui` list back to top natively.
   - Trim GPU staging chunks and glyph/image atlases on backgrounding and `didReceiveMemoryWarning`; pause `CADisplayLink` before Metal forbids background drawables.
   - Dynamic `RuneView` `UIView` + `UITextInput` shadow document gives native autocorrect, dictation, floating trackpad cursor, and three-finger undo.
2. **macOS `NSGlassEffectView` / `NSVisualEffectView` synchronization (`research/26`):**
   - Syncing native backdrop glass with Metal frames requires `presentsWithTransaction = YES` in the same `CATransaction` AND waiting for GPU scheduling/completion (otherwise glass leads Metal content by 1 frame on ~29% of moving frames).
   - **Gotcha measured by Rune:** Moving `NSGlassEffectView` triggers an internal SwiftUI layout pass costing **0.8–2.0 ms/frame** (vs 0.2 ms for `NSVisualEffectView`), and AppKit must keep glass views parked at `alpha = 0` rather than `hidden = YES` (hiding causes a 1-frame unrefracted flash when re-shown).

---

## 6. Testing, Verification & Agent-First Tooling (`rune-ref`, `tooling.rs`, `research/14`, `24`)

Three verification patterns from Rune that fit `zui`'s culture (`scripts/check.sh`, `zui-stress`, golden PNG tests) like a glove:

1. **Headless Agent Mode built into every `zui` app (`tooling.rs`):**
   - Any `zui` app can be launched headlessly on a deterministic virtual clock with CLI flags:
     - `--snap <out.png>` (render exact frame to PNG)
     - `--tree` (dump JSON element/layout/a11y tree with bounds, keys, text, focus)
     - `--script <events.json>` (drive pointer/touch/key/scroll/resize events at exact virtual timestamps)
     - `--trace` (dump per-frame `wall_ns`, `cpu_ns`, phase breakdown, allocs, hitch ratio, position error)
   - Lets developers and coding agents verify visual craft, layout, animations, and 120/144 Hz frame budgets deterministically in CI without a live display server.
2. **CPU↔GPU Differential Testing with Zero Outliers (`rune-ref`, `research/24`):**
   - `zui` *already has* a high-craft CPU `Canvas`! Instead of only static golden PNGs, run a seeded + randomized scene corpus through **both** CPU and GPU renderers and assert:
     - **≤ 2 LSB** per channel on Metal / Vulkan / D3D11 / AMD / WARP (≤ 3 LSB on NVIDIA DX12 composites), and **zero outlier pixels**.
     - Optional pixel-provenance buffer (`frame.blame(x, y)`) that prints the exact draw command / widget ID responsible for any differing pixel.
     - Metamorphic tests: integer translation invariance, opacity-0 identity, full-viewport clip identity, and disjoint-group reorder invariance.
3. **Instruction-count & smoothness gates (`research/15`, `24`):**
   - Track deterministic **instruction counts** (Linux `perf` / Valgrind Callgrind) alongside wall/CPU time so micro-regressions (+0.5% instructions) show up even on noisy machines.
   - Inject synthetic jitter (0 / 4 / 12 ms) on the virtual clock and assert that analytic springs maintain `|x_rendered - x_ideal(t_present)| ≤ ε` and velocity continuity `|v_after - v_before| ≈ 0` on mid-flight retargets.

---

## 7. What `zui` Should Do Differently (and Better) Than Rune

| Area | Rune's Tradeoff | `zui`'s Advantage in Zig |
|---|---|---|
| **GPU abstraction** | Built on `wgpu` + 9 vendored crate patches (`wgpu-hal`, `naga`, `winit`, `sctk-adwaita`, `parley`, `accesskit_*`), then had to write a custom Metal backend to cut overhead | `zui` writes thin, direct native backends (**Metal**, **D3D11/12**, **Vulkan + GLES 3.2**) from the start: **0 per-frame driver-wrapper allocs**, 1 submit, 1 command buffer, zero `wgpu` crate bloat |
| **Linux lightweight tier** | GPU-only (even small utilities pay ~33–74 MB GPU/driver footprint) | `zui` keeps its **2–3 MB RSS CPU-only Wayland tier** for small tools (`lull`, `ryos`, `tape`) while sharing the exact same `draw.List` with the GPU tier |
| **Node/Tree memory layout** | `Node` grew to 1.7 KB (`El` 1.15 KB), causing 15–20% commit CPU in `memmove` | Zig's explicit `MultiArrayList` / hot-cold split keeps `NodeHot` ≤ 128 B and zero-copy arena/slice passing from day 1 |
| **Steady-frame allocations** | Chat typing still did ~2.4 MB/frame of Rust heap allocs during commits (`research/37:79`) | Zig's explicit `Allocator` + arena scratch + pre-sized pools let `zui` enforce **0 allocations on non-committing frames** and **near-zero OS allocations on commit frames** (arena reset) |
| **Build-time dependencies** | Heavy Rust workspace + 9 patched crates + Gradle-free Kotlin (`kotlinc`) | Zig `0.17.1` single-tool cross-compilation + zero `-devel` C deps on Linux + tiny plain-Java Android shim (`javac` + `d8`, no Kotlin compiler needed) |
| **Explicit state machines** | `rune::machine` (`State` + `Event` → `Effects` + `Attempt` token) | **Copy this exact pattern in Zig!** Tagged unions + fixed-capacity `Effects` arrays make lifecycle/focus/surface-recovery bugs impossible and 100% unit-testable on Linux |

---

## 8. Concrete Adjustments to Fold Into `zui`'s M1–M6 Roadmap (When We Build)

1. **M1 (CPU + Portable Boundary):**
   - Add wall-time vs. thread-CPU-time reporting to `zui-stress` and `core/platform` frame traces (stall detector).
   - Model `core/platform` surface/lifecycle transitions as pure tagged-union state machines with `Attempt` fencing tokens.
2. **M2 (Shared GPU Instanced-SDF Core):**
   - Upgrade `GpuInstance` design from 64 B to **96 B or 128 B** so linear HDR/P3 colors, per-corner continuous corners (negative radius), fill+border combined quad, rounded clips, and soft scroll-edge fades all fit in 1 quad.
   - Implement **vertex-shader pre-clipping**, **`@builtin(position)` fragment coords**, **band-splitting** for large shadows/borders, **single-tap clamped image atlas sampling**, and **kind-pinned fast pipelines** (`Rect`, `Glyph`, `ImageFast`, `Shadow`) sharing one bind group.
   - Precompile shaders at build time (SPIR-V / DXBC / `.metallib`) and use a persistently mapped staging ring with UMA direct-write bypass.
   - Add a **CPU↔GPU differential test harness** (`≤ 2 LSB`, zero outliers, with pixel blame) using `zui`'s existing CPU `Canvas`.
3. **M3 (Widget Core, Motion & Headless Agent Tooling):**
   - Build `src/core/motion/` with closed-form `Spring(duration, bounce)`, analytic decay flings, OKLab color tracks, impulse `VelocityTracker`, and `target_present_ns` sampling (view never runs to animate).
   - Design `NodeHot` (≤ 128 B) + cold side-tables from day 1; make virtual lists **lazy-by-default** with partial window remount; cache flat glyph quads per text node.
   - Ship built-in headless agent flags (`--snap`, `--tree`, `--script`, `--trace`) on the deterministic virtual clock.
4. **M4 (Android):**
   - Include `LayerHost` surface detach/reattach, Vulkan `PresentWorker` thread, dynamic `dlopen("libandroid.so")` ADPF `APerformanceHintSession`, `Surface.setFrameRate` LTPO voting, `VK_PRESENT_MODE_MAILBOX_KHR`, and separate `safe_area` vs `keyboard_inset`.
5. **M5 & M6 (Windows & Apple):**
   - Windows: create windows at target monitor position, avoid `ITaskbarList` at startup, use `LOAD_LIBRARY_SEARCH_SYSTEM32`, and handle D3D allocator slab cooldown.
   - Apple: set `CADisableMinimumFrameDurationOnPhone`, use `CAMetalDisplayLink` / `CADisplayLink` target timestamps, park `NSGlassEffectView` at `alpha = 0` synced in `CATransaction`, and calibrate macOS text luminance/dilation against CoreText.
