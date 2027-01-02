# Research, 2026-12-19: Chromium and Skia against zui (independent study)

Independent source-backed comparison of pinned Chromium and Skia against zui, covering CPU raster
and SIMD blending, compositor invalidation/damage/occlusion/scrolling, Viz presentation pacing,
native `ui/views` widgets and text editing, and a focused look at Blink text layout. Written to
guide M3 (presentation timing), M4 (scrolling), M5 (text editing), and future Buzz needs without
importing browser complexity or sacrificing zui's rules (exact cross-arch pixels, zero steady-frame
allocations, small memory, Linux Wayland and Android).

**Review note.** Helium ran this study independently. The copy here incorporates review
corrections to the experiment designs, links and arithmetic notation. The original measurements
are unchanged. The [companion study](research-2026-12-19-chromium-skia.md) tested compiled
blend kernels and buffer reuse. Section 2.1 below reconciles the rounding counts.

**Pinned revisions verified**

| Repo | Revision | How verified |
|---|---|---|
| zui | `83ad2065dd083f37d266461854a67bfb341236c73f14c58c3f77832fad084ffe` (`83ad206`) | Local `git rev-parse HEAD` |
| Chromium (`chromium/chromium`) | `70cd5c0c85b881165675295605d16399d9adfdca` | Fetched raw primary sources and tests via GitHub |
| Skia (`google/skia`) | `96b378e236a65388ab09a2db49d266142c6506ac` | Verified in Chromium [DEPS:340](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/DEPS#L340) and line 3105 |

**Scope and boundaries.** No Chromium or Skia checkout was cloned or built. No prior Chromium/Skia
analysis or external knowledge-bank findings about them were read. Buzz's own source lives in the
separate RyOS repo (noted in [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) §6), not in this checkout, so Buzz
connections here are limited to what [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) states (`chrome.zig`,
`desktop_fonts.zig`, and file-manager UI needs around scrolling, editing, and focus). Every upstream
claim below is tagged by what was directly inspected in source versus what remains a hypothesis or
target-specific trade-off.

---

## Executive summary

1. **No hand-written assembly is justified.** Pinned Skia has zero `.S` or `.asm` files in
   `src/opts/` (verified by listing the directory at `96b378e236a65388ab09a2db49d266142c6506ac`).
   Its hot pixel loops use compiler intrinsics, portable vector wrappers (`skvx::Vec`), and target
   pragmas. The only inline assembly found in the audited files is `cpuid` and `xgetbv` feature
   detection in `SkCpu.cpp`. zui's [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) already forbids hand-written
   assembly, and nothing in Skia argues for reversing that rule.
2. **Do not copy Skia's approximate x86 `srcover`.** Skia's `SkPMSrcOver_AVX2`, `SkPMSrcOver_SSE2`,
   and scalar `SkPMSrcOver` approximate division by 255 as `(d * (256 - srcA)) >> 8`. By contrast,
   Skia's `SkPMSrcOver_neon8` and `SkPMSrcOver_neon2` compute exact rounding via
   `vraddhn_u16(prod, vrshrq_n_u16(prod, 8))` (despite a stale `// 256 - alpha` comment on
   `vmvn_u8`). An exhaustive Zig check over all 65,536 `(srcA, dst)` pairs shows they disagree on
   **18,760 pairs (28.63%)**, and drift up to **3 levels** in a 100-step translucent stack.
   Copying that pattern would break zui's x86-64 vs ARM64 byte-identity contract
   ([CONTRIBUTING.md](../../CONTRIBUTING.md)).
3. **Skia's real CPU win worth testing is runtime ISA dispatch (keeping exact math), plus
   size-independent 9-patch shadow keying and hysteresis in glyph-cache eviction.** Generic
   x86-64 builds of zui compile `@Vector` at baseline SSE2 width (4 pixels), not AVX2 (8 pixels).
   Skia dispatches an AVX2 `blit_row` specialization at runtime via function pointers and target
   attributes. Separately, Skia keys 9-patch blurred rounded-rect masks on corner geometry and sigma
   rather than full box width/height, and purges strikes with 25% LRU hysteresis instead of an
   all-or-nothing clear.
4. **zui is already ahead of Chromium Ozone Wayland on damage encoding.** zui sends
   `wl_surface.damage_buffer` with up to 64 disjoint device-pixel rectangles; Chromium's
   `WaylandSurface` still calls surface-local `wl_surface_damage` with a single bounding rect and a
   TODO. What zui should borrow from `cc`, Viz, and Ozone Wayland is **inward-rounded opaque
   occlusion**, **scroll latching with explicit chaining rules**, **out-of-order discard handling
   for `wp_presentation_feedback`**, and **vblank-judder/runaway-feedback guards**.
5. **Chromium `ui/views` transfers clean state-machine rules, not its heap structures.** For M5
   editing, borrow `TextfieldModel`'s edit-merge boundaries, IME composition lifecycle (cancel on
   Backspace/Delete without pushing undo; confirm on move-cursor and non-user blur), and password
   kill-buffer/clipboard guards—implemented in a fixed ring buffer with zero keystroke allocations,
   not `std::list<std::unique_ptr<Edit>>`. For M4 scrolling and focus return, borrow
   `ScrollView::Viewport::ScrollRectToVisible` and `FocusManager`'s null-clobber guard.

---

## 1. Skia CPU raster, SIMD blending, and caches

Pinned revision: `google/skia` at `96b378e236a65388ab09a2db49d266142c6506ac`.

### 1.1 Exact vs approximate source-over: AVX2 vs SSE2 vs NEON vs `SkRasterPipeline`

Verified directly in Skia source:

| Path | Upstream location | Formula (premul `s` over `d`, `k = 255 - sA`) | Exact rounded `/255`? | Branch on zero alpha? |
|---|---|---|---|---|
| `SkPMSrcOver_AVX2` | [SkBlitRow_opts.h:25-68](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L25-L68) | `s +\| ((d * (256 - sA)) >> 8)` | **No** (approx, biased down) | No (explicit timing-attack rule, lines 19-20) |
| `SkPMSrcOver_SSE2` | [SkBlitRow_opts.h:73-88](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L73-L88) | `s +\| ((d * (256 - sA)) >> 8)` | **No** (same as AVX2) | No |
| Scalar `SkPMSrcOver` | [SkColorPriv.h:145-160](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkColorPriv.h#L145-L160) | `s +\| ((d * (256 - sA)) >> 8)` | **No** (same as AVX2) | No |
| `SkPMSrcOver_neon8` / `neon2` | [SkBlitRow_opts.h:94-114](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L94-L114) | `s +\| ((p + ((p + 128) >> 8) + 128) >> 8)` where `p = d * (255 - sA)` | **Yes** (0/65,536 diffs) | No |
| `blit_row_color32` (`skvx`) | [SkBlitRow_opts.h:240-275](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L240-L275) | `((d * (256 - sA)) >> 8) + s` (no sat.) | **No** (same shift as AVX2) | No (caller handles 0/255) |
| `blit_mask_d32_a8` (NEON) | [SkBlitMask_opts.h:49-120](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitMask_opts.h#L49-L120) | `SkAlphaMul_neon8`: `(c * (a + 1)) >> 8` | **No** (approx, biased down) | No |
| `blit_mask_d32_a8` (x86 `Sk4px`) | [SkBlitMask_opts.h:357-405](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitMask_opts.h#L357-L405) + [SkVx.h:825-830](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkVx.h#L825-L830) | `approx_scale(x, y)`: `(x * y + x) >> 8` | **No** (algebraically equal to NEON mask path) | No |
| `SkRasterPipeline` lowp `div255` (NEON) | [SkRasterPipeline_opts.h:5850-5854](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L5850-L5854) | `vrshrq_n_u16(vrsraq_n_u16(v, v, 8), 8)` | **Yes** | No |
| `SkRasterPipeline` lowp `div255` (non-NEON) | [SkRasterPipeline_opts.h:5856-5858](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L5856-L5858) | `(v + 255) >> 8` | **No** (28.63% diff, biased up) | No |
| `SkRasterPipeline` lowp `srcover` | [SkRasterPipeline_opts.h:6429-6458](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L6429-L6458) | Uses `div255_accurate` unless `SK_USE_INACCURATE_DIV255_IN_BLEND` is defined | **Yes** in Chromium config | No |
| **zui `mul255` / `overWords`** | [src/draw/color.zig:155-158](../../src/draw/color.zig#L155-L158), [src/draw/canvas.zig:913-923](../../src/draw/canvas.zig#L913-L923) | `t = d * k + 128; (t + (t >> 8)) >> 8` (saturating add) | **Yes** (0/65,536 diffs) | Yes in `maskRow` / `coverRow` (`@reduce`) |

**Key subtle findings verified in primary source:**

- **Stale comment in `SkPMSrcOver_neon8`:** line 100 writes `vmvn_u8(src.val[3]); // 256 - alpha`.
  On ARM NEON, `vmvn_u8` is bitwise NOT (`255 - alpha`), which is the *correct* input for
  `SkMulDiv255Round_neon8`. The comment is wrong, and the implementation is exact.
- **Skia's `SkPMSrcOver` is not cross-arch byte-identical:** AVX2/SSE2/scalar use
  `(d * (256 - sA)) >> 8` while NEON uses `SkMulDiv255Round_neon8`.
- **Skia's `div255` comment understates error rate:**
  [SkRasterPipeline_opts.h:5840](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L5840)
  says `(v + 255) >> 8` is "wrong (+-1) ~25% of the time". Exhaustively across `[0..255]^2`, it is
  **28.63%** (`18,760 / 65,536`).
- **Chromium's config does not enable `SK_USE_INACCURATE_DIV255_IN_BLEND`:** grepping Chromium
  `skia/config/SkUserConfig.h` and `skia/BUILD.gn` found no definition of that macro, so lowp
  `SkRasterPipeline` `srcover` uses `div255_accurate` (same exact formula as zui's `mul255`).
- **Security vs UI trade-off:**
  [SkBlitRow_opts.h:19-20](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L19-L20)
  explicitly forbids branching on pixel alpha (e.g., `ptest`/`pmovmskb`) to avoid timing attacks on
  cross-origin web pixels. zui draws trusted local UI surfaces, so `maskRow`
  ([src/draw/canvas.zig:973-986](../../src/draw/canvas.zig#L973-L986)) and `coverRow`
  ([src/draw/canvas.zig:991-1005](../../src/draw/canvas.zig#L991-L1005)) legitimately skip all-zero
  coverage chunks. Keep that optimization for zui; do not copy Skia's branchless restriction.
- **NEON exact-rounding instruction pair (hypothesis to inspect, not a claim):** Skia's
  `SkMulDiv255Round_neon8` uses `vmull_u8` + `vrshrq_n_u16` + `vraddhn_u16`, which is exact for all
  65,536 byte pairs. On ARM64, checking what Zig 0.17.1 actually emits for `mul255Bytes`
  ([src/draw/canvas.zig:913-916](../../src/draw/canvas.zig#L913-L916)) against that 2-instruction
  rounding sequence is cheap before ever considering intrinsics.

### 1.2 Actual dispatch and runtime specialization vs Zig `@Vector`

Verified dispatch chain in Skia:

- `SkBlitRow::Factory32` ([SkBlitRow_D32.cpp:541-553](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitRow_D32.cpp#L541-L553))
  routes `kSrcPixelAlpha_Flag32` to the function pointer `SkOpts::blit_row_s32a_opaque`;
  `SkBlitRow::Color32` calls `SkOpts::blit_row_color32`.
- Real call sites exist in `Sprite_D32_S32` ([SkSpriteBlitter_ARGB32.cpp:35](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkSpriteBlitter_ARGB32.cpp#L35)),
  `SkARGB32_Blit32` and `SkARGB32_Shader_Blitter` ([SkBlitter_ARGB32.cpp:1431,1756-1758](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitter_ARGB32.cpp#L1431)),
  and `SkOpts::blit_mask_d32_a8` ([SkBlitter_ARGB32.cpp:1392](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitter_ARGB32.cpp#L1392)).
- `SkOpts::Init()` ([SkOpts.cpp:57-90](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkOpts.cpp#L57-L90))
  calls `Init_BlitRow()` ([SkBlitRow_opts.cpp:27-44](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitRow_opts.cpp#L27-L44)),
  which checks `SkCpu::Supports(SkX64::ML3)` (x86-64-v3: AVX2/BMI/BMI2/F16C/FMA) and replaces the
  pointers with `ml3::blit_row_color32` and `ml3::blit_row_s32a_opaque`
  ([SkBlitRow_opts_ml3.cpp:26-31](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitRow_opts_ml3.cpp#L26-L31)).
- Notably, `SkBlitRow_opts_ml3.cpp` is in `gn/core.gni:256`, **not** in `gn/opts.gni`'s
  separately flagged `ml3` list. It gets AVX2 flags per-file via
  `#pragma clang attribute push(__attribute__((target(...))), apply_to=function)` (or GCC pragma)
  in [SkOpts_SetTarget.h:115-120](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkOpts_SetTarget.h#L115-L120).
  `SkOpts_ml3.cpp` / `SkOpts_ml4.cpp` (for `SkRasterPipeline_opts.h`) remain in Chromium's
  `skia_opts_ml3` / `skia_opts_ml4` source sets
  ([skia/BUILD.gn:1082-1126](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/skia/BUILD.gn#L1082-L1126)).
- `SkBlitMask_opts.cpp:26-34` only specializes up to SSSE3 (`Init_BlitMask_ssse3`); it does not
  have an AVX2 override.
- `SkCpu::read_cpu_features()` ([SkCpu.cpp:142-220](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkCpu.cpp#L142-L220))
  checks `XSAVE | OSXSAVE`, calls `xgetbv(0)` for YMM state before trusting AVX2, and gates AVX-512
  to AMD or Intel Ice Lake+ (`VBMI2`) to avoid Skylake/Cascade Lake throttling.
- When `SK_ENABLE_OPTIMIZE_SIZE` is defined, all runtime `Init_*` overrides are omitted.

**Comparison with zui:** `src/draw/canvas.zig:875` sets
`const lanes = std.simd.suggestVectorLength(u32) orelse 4;` at **compile time**. A native build on
Alder Lake compiles 8-lane AVX2; a distributable baseline x86-64 binary (`-Dcpu=baseline`) compiles
4-lane SSE2 and never uses AVX2 even on modern CPUs. Android ARM64 always has NEON baseline (4
`u32` lanes). To test runtime dispatch, compile the same Zig `@Vector` source in separate baseline and AVX2
units, then select the appropriate version of the **exact**
`overSpan`, `overRow`, `maskRow`, and `coverRow` kernels on x86-64—without touching ARM64, without
changing a single output bit, and without adding assembly. Note that `overWords` uses
`@Vector(lanes * 4, u16)` (for 8 lanes, 32×`u16` = two YMM registers, matching AVX2's natural pair).

### 1.3 Is any hand assembly justified?

**No.** Verified at `96b378e236a65388ab09a2db49d266142c6506ac`:

- `src/opts/` contains 12 files, **zero** `.S` or `.asm` files (only headers, `.inc`, `.cpp`, and
  `BUILD.bazel`).
- Grepping `SkBlitRow_opts.h`, `SkBlitMask_opts.h`, `SkRasterPipeline_opts.h`, and
  `SkSwizzler_opts.inc` found **zero** inline assembly statements.
- The only inline `asm` in the audited files is `cpuid` and `xgetbv` in `SkCpu.cpp:71,92`.
- Even `blit_row_color32` is written in portable `skvx::Vec` (`SkBlitRow_opts.h:240-275`), and
  `SkBlitMask_opts.h` x86 is written in `Sk4px` (`skvx::byte16`).
- Combined with zui's [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) ban on hand-written assembly and its
  exact-pixel cross-arch guarantee, the only realistic low-level investment is runtime-dispatched
  exact `@Vector` kernels (measured first) and verifying ARM64 codegen for `mul255Bytes`.

### 1.4 Glyph/mask caching, gradients, shadows, and rounded shapes

| Area | Skia `96b378e2` (verified) | zui `83ad206` (verified) | Actionable gap |
|---|---|---|---|
| Glyph cache eviction | `SkStrikeCache::internalPurge` ([SkStrikeCache.cpp:206-256](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkStrikeCache.cpp#L206-L256)): LRU list with **25% hysteresis** (`max(needed, used >> 2)`) and pinning | `GlyphCache.clear` ([src/text/cache.zig:163-167,199-204](../../src/text/cache.zig#L163-L167)): drops **100%** of entries and resets arena when full | High value once M4/Buzz displays large lists or mixed sizes: avoids whole-cache thrash spikes. Note: growing the table is already fixed (ZUI-14). |
| Glyph subpixel quantization | `SkGlyphPositionRoundingSpec` ([SkGlyph.h:225-233](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkGlyph.h#L225-L233)): rounds with `+ 1/8` before quarter-pixel binning (`floor((pos + 1/8) * 4)`) | `Renderer.runWidth` ([src/text/render.zig:135-138](../../src/text/render.zig#L135-L138)): truncates via `floor((at - whole) * 4)` | Small visual-accuracy note (up to 1/4 px systematic leftward bias vs nearest quarter pixel). Changing it updates text goldens—only do deliberately. |
| Shadow / rounded-rect mask cache | `SkBlurMaskFilterImpl::filterRRectToNine` ([SkBlurMaskFilterImpl.cpp:281-455](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlurMaskFilterImpl.cpp#L281-L455)) + `SkMaskCache::RRectBlurKey` ([SkMaskCache.cpp:36-52](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkMaskCache.cpp#L36-L52)): shrinks rect to minimal 9-patch (`smallRR`) keyed on sigma, style, radii (independent of full box `w`, `h`) | `ShadowTiles` ([src/draw/canvas.zig:1360-1460](../../src/draw/canvas.zig#L1360-L1460)): 4-slot round-robin, 128 KiB each; already stores only corners + 1 repeated middle sample, **but `Key` includes `w`, `h`, `owner.hw/hh`, `blur.hw/hh`** | **Best canvas-cache win.** Cards of different sizes with identical `(r, exponent, sigma, spread, dx/dy subpixel)` currently miss and evict each other from the 4 slots. |
| Gradients | `SkGradientBaseShader::AppendGradientFillStages` ([SkGradientBaseShader.cpp:392-456](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/shaders/gradients/SkGradientBaseShader.cpp#L392-L456)): special-cases 2-stop `0..1`, precomputes `factor * t + bias` per stop gap | `Canvas.gradient` ([src/draw/canvas.zig:553-658,1507-1565](../../src/draw/canvas.zig#L553-L658)): `Bands` collapses gentle gradients to flat spans; `gradientSpan` vectorizes constant-segment runs | Low priority. `Bands` already wins on subtle UI gradients; precomputing `factor, bias` per gap would only affect steeper multi-stop gradients (and must preserve exact rounding). |
| Rounded shapes (G2 vs circular) | `SkRRect` in `filterRRectToNine` handles circular/elliptical corner arcs (and skips ovals at line 295) | `Shape` + `boxQuarters` + `Corner` cache ([src/draw/canvas.zig:285-380,1336-1356](../../src/draw/canvas.zig#L285-L380)): superellipse exponent 5 mirrored 4-ways, G2 corner distance cache up to `r = 24` | zui's symmetric `boxQuarters` + G2 corner cache is already tailored to its exact aesthetic. Skip importing `SkRRect` geometry machinery. |

---

## 2. Quantitative check: exhaustive rounding and single-run `bench-canvas`

### 2.1 Exhaustive rounding and invariant check (reproducible)

A standalone Zig 0.17.1 probe (kept temporarily in `.zig-cache/research-check.zig`, compiled with
`zig run -O ReleaseFast`, then cleaned) exhaustively tested exact rounding
`exact(x, y) = (x * y * 2 + 255) / 510` against zui's `mul255` and every Skia formula audited in
§1.1.

**All 65,536 `(x, y)` pairs in `[0..255]^2`:**

| Formula | Diffs vs exact | `+1` | `-1` | Max abs err | Diff when input 0 or 255 | Non-monotone `(x, y)` | Example `(x, y) -> got (want)` |
|---|---:|---:|---:|---:|---:|---|---:|
| Skia comment `(x*y + 127) / 255` | 0 (0.00%) | 0 | 0 | 0 | 0 | `(0, 0)` | — |
| zui `mul255` / Skia `div255_accurate` | 0 (0.00%) | 0 | 0 | 0 | 0 | `(0, 0)` | — |
| Skia NEON `SkMulDiv255Round_neon8` | 0 (0.00%) | 0 | 0 | 0 | 0 | `(0, 0)` | — |
| Skia lowp `div255` non-NEON `(x*y + 255) >> 8` | 18,760 (28.63%) | 17,284 | 1,476 | 1 | 0 | `(0, 0)` | `(1, 1) -> 1 (0)` |
| Skia `Sk4px::approx_scale` `(x*y + x) >> 8` | 18,760 (28.63%) | 1,476 | 17,284 | 1 | 0 | `(0, 0)` | `(1, 128) -> 0 (1)` |
| Skia AVX2/SSE2/scalar `(d * (k + 1)) >> 8` (`k = 255 - sA`) | 18,760 (28.63%) | 1,476 | 17,284 | 1 | 0 | `(0, 0)` | `(1, 128) -> 0 (1)` |

**Why the companion study reports 23.7%.** Each pair here counts once. For a given
source alpha `sa`, there are `sa + 1` legal premultiplied source values per colour channel.
Adding that source value to both results preserves the error. Weighting each pair by
`3 × (sa + 1)` for RGB gives [5,981,238 differences in 25,264,128 results](research-2026-12-19-chromium-skia.md#rounding-what-each-kernel-computes).
Neither percentage estimates how many pixels change in an application.

**Additional exhaustive checks (same probe):**

- **Skia `SkPMSrcOver` x86 vs NEON disagreement:** `18,760 / 65,536 (28.63%)` single-channel
  `(srcA, dst)` pairs disagree between AVX2/SSE2/scalar and NEON. **zui `mul255` vs Skia NEON:**
  `0 / 65,536` disagreements.
- **Premultiplied & opacity invariants:** across all `8,421,376` `(sa, da, d <= da)` triples with
  `s = sa`, both Skia AVX2 approx and NEON exact produced `0` premultiplied violations and `0`
  overflows above `255`. Opaque destination (`da = 255`) stayed `255` for all `256/256` `srcA`
  values in AVX2 approx.
- **Repeated translucent overdraw (`s = 16, sa = 32` over `dst = 0`, 100 steps):** exact = `124`,
  NEON = `124`, AVX2/SSE2/scalar = `121` (max `|drift|` = **3** at step 26), lowp non-NEON = `125`
  (max `|drift|` = **2**), `approx_scale` = `121` (max `|drift|` = **3**). Note: the exact real-number
  fixed point is `16 * 255 / 32 = 127.5`, so even exact integer rounding settles below the float
  limit (124); approximate blending adds a further 3-level downward bias on top.
- **Alpha-mask blend (`blit_mask_d32_a8_general`, all `16,777,216` `(sa, cov, da)` triples):**
  both Skia NEON (`SkAlphaMul_neon8`) and x86 (`Sk4px::approx_scale`) disagree with exact zui
  `maskRow` on **7,747,634 triples (46.18%)**, with `0` overflows above `255`. (Algebraically,
  `(sa * (cov + 1)) >> 8 == (sa * cov + sa) >> 8` and `(d * (256 - la)) >> 8 == (d * (255 - la) + d) >> 8`,
  so both paths match each other.)

**How to reproduce:** evaluate the six formulas above across nested loops `0..256` in Zig 0.17.1
(`ReleaseFast`) for `(x, y)`, `(sa, da, d <= da)`, the 100-step loop starting at `0`, and
`(sa, cov, da)` for `maskRow`. All arithmetic is integer-only and deterministic.

### 2.2 Single-run `bench-canvas` baseline context (not a speedup claim)

Measured on this checkout (`83ad206`, clean tree), Zig `0.17.1`, `ReleaseSafe`, 12th Gen Intel
Core i5-12400F (12 threads, unpinned single run, 12 warm-up + 120 timed frames — **Headless CPU-only**,
does **not** satisfy the full [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) §2 3-run pinned alternating protocol,
and is recorded solely as baseline context for Experiment 1):

| Scene | Native (`alderlake`, 8-lane) median / p95 / >6.94 ms | Baseline (`x86_64`, 4-lane) median / p95 / >6.94 ms | Output hash (matched) |
|---|---|---|---|
| 1920×1080 clear | 0.208 ms / 0.217 ms / 0/120 | 0.224 ms / 0.231 ms / 0/120 | `9a40f0885bf09ef9` |
| 1920×1080 cards | 0.811 ms / 1.016 ms / 0/120 | 1.045 ms / 1.099 ms / 0/120 | `4124d4ca5c32752` |
| 1920×1080 partial | 0.005 ms / 0.005 ms / 0/120 | 0.007 ms / 0.007 ms / 0/120 | `4124d4ca5c32752` |
| 3840×2160 clear | 2.079 ms / 3.318 ms / 0/120 | 2.033 ms / 3.103 ms / 0/120 | `8b23eb0e01209712` |
| 3840×2160 cards | 4.981 ms / 5.881 ms / 0/120 | 5.945 ms / 8.303 ms / 22/120 | `41b2b64429c602d5` |
| 3840×2160 partial | 0.014 ms / 0.014 ms / 0/120 | 0.017 ms / 0.018 ms / 0/120 | `41b2b64429c602d5` |

Interpretation (careful not to over-claim): `clear` is memory-bandwidth bound (roughly equal),
`partial` is single-digit to low-double-digit µs in both builds, and the widest gap in this single
run is on full-screen 4K `cards` where baseline p95 exceeded 6.94 ms. This does **not** measure
runtime function-pointer dispatch overhead; Experiment 1 must measure that directly under §2 rules.

---

## 3. Chromium `cc` compositor, Viz pacing, and Ozone Wayland

Pinned revision: `chromium/chromium` at `70cd5c0c85b881165675295605d16399d9adfdca`.

### 3.1 Invalidation vs damage, opaque occlusion, tile reuse, and scroll latching

| Concept | Chromium `cc` mechanism (verified) | zui `83ad206` status (verified) | Transferable lesson |
|---|---|---|---|
| **Invalidation vs damage** | `DamageTracker` ([damage_tracker.h:67-115](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.h#L67-L115), [damage_tracker.cc:186-265,385-490](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.cc#L385-L490)): tracks `LayerRectMapData` history for removed/moved layers ("leftover rects"); property change damages whole old+new rect; content repaint (`update_rect`) clips to `visible_layer_rect()`; backdrop filter expands damage to full surface rect when intersecting damage under it ([damage_tracker.cc:520-530](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.cc#L520-L530)). Uses a **single bounding rect** `DamageAccumulator`. Tracks `DamageReason` enum ([damage_reason.h:16-24](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_reason.h#L16-L24)). | `draw.Damage` ([src/draw/damage.zig:143-260](../../src/draw/damage.zig#L143-L260)): hashes each element + clip + paint bounds, diffs old vs new by key, tracks paint-order swaps via patience-sorting LIS (`reordered`, line 231), keeps up to **64 disjoint rectangles** (`Region.capacity`, line 39). | zui's multi-rect disjoint `Region` is **better** than `cc`'s single bounding rect for scattered small UI edits (avoids snowballing). Borrow `DamageReason` (conceptually: distinguish scroll-only damage from content edits) and backdrop-filter/blur invalidation awareness when adding scrolling overlays. |
| **Opaque occlusion** | `OcclusionTracker` ([occlusion_tracker.cc:400-467](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/occlusion_tracker.cc#L400-L467)): front-to-back walk; rejects `draw_opacity() < 1`, 3D-sorted layers, gradient masks, non-occluding blend modes, and non-axis-aligned transforms. Trims rounded corners inward (`ClipRectWithRoundedCornersToEnclosedRect`), maps transforms **inward** (`MapEnclosedRectWith2dAxisAlignedTransform`), drops occluders below `minimum_tracking_size_`, stores in `SimpleEnclosedRegion` ([simple_enclosed_region.h:19-86](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/base/simple_enclosed_region.h#L19-L86)) (no false positives, false negatives allowed). | `replay.covers` ([src/draw/replay.zig:37-53](../../src/draw/replay.zig#L37-L53)): **only** checks `commands.items[0]` to skip the initial clear (opaque square box or opaque radius-0 gradient covering `area`). No occlusion culling of commands underneath later opaque panels. | **Directly transferable** for stacked/scrolled panels and opaque list rows: walk a dirty rect back-to-front or find the topmost opaque axis-aligned rectangle enclosing `area` (rounding **inward**!) to skip earlier commands and the clear. |
| **Partial raster & tile reuse** | `OneCopyRasterBufferProvider` ([one_copy_raster_buffer_provider.cc:129-145,263-270](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/raster/one_copy_raster_buffer_provider.cc#L129-L145)) + `RasterSource::PlaybackToCanvas` ([raster_source.cc:68-120](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/raster/raster_source.cc#L68-L120)): reuses buffer matching `previous_content_id_`, clears only the playback rect (plus `ClearForOpaqueRaster` edge guard for fractional scale/translation!). | `BufferAge` + `shm.Pool` ([src/draw/damage.zig:308-334](../../src/draw/damage.zig#L308-L334), [src/surface/shm.zig:119-160](../../src/surface/shm.zig#L119-L160)) tracks per-buffer catch-up damage; no scroll-blit/shift reuse inside a buffer yet, so scrolling redraws the whole viewport. | For M4 scrolling, full-viewport repaint can be measured first; only add **in-buffer integer-pixel scroll copy (blit) + exposed-strip redraw** if M4's p99 misses budget (see §3.3). Do **not** build a full multi-tree tile pool! |
| **Tile prioritization** | `TilePriority` ([tile_priority.h:35-77](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/tile_priority.h#L35-L77)) + `PictureLayerTiling::ComputeTilePriorityRects` ([picture_layer_tiling.cc:466-535](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/picture_layer_tiling.cc#L466-L535)): `NOW`/`SOON`/`EVENTUALLY` bins, `skewport`, `TileMemoryLimitPolicy` (`ALLOW_NOTHING` when hidden). | Single-buffer immediate replay + `Surface.options.reclaim_hidden_ns` ([src/surface/surface.zig:127-134](../../src/surface/surface.zig#L127-L134), [src/surface/shm.zig:175-186](../../src/surface/shm.zig#L175-L186)). | Skip Chromium's tile pyramid (`NOW`/`SOON`/`EVENTUALLY`, dual active/pending trees). Keep `reclaim_hidden_ns` (equivalent to `ALLOW_NOTHING` for spare buffers) and virtualize visible rows directly in M4. |
| **Scroll latching** | `InputHandler::ScrollBegin` / `FindNodeToLatch` ([input_handler.cc:136-217,2357-2435](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/input/input_handler.cc#L2357-L2435)): latches one scroll target per gesture sequence (`CurrentlyScrollingNode`); re-latches during snap animations; stops chaining when `overscroll_behavior` disallows propagation even if at the edge (lines 2393-2425). | `input.pointer.Scroll` ([src/input/pointer.zig:101-125](../../src/input/pointer.zig#L101-L125)) already delivers `dx`, `dy`, `steps120`, `source`, `stopped`, `inverted`, **but `ui.Event` has no scroll variant and `run.translate` drops it** ([src/run/root.zig:298-346](../../src/run/root.zig#L298-L346)). | **Directly transferable to M4.** Add one `latched_scroll: ?Id` slot in `Ui` (like `active`/`drags`), latch on gesture begin until `axis_stop` or wheel timeout/pointer move to another target, and default nested scroll areas to **no chaining** (`overscroll_behavior: contain`/`none`) to satisfy M4's "Nested areas stop at their edges" gate. |

### 3.2 Viz pacing and Chromium Ozone Wayland lessons for M3

Verified directly in Chromium `70cd5c0c85b881165675295605d16399d9adfdca`:

- **Out-of-order `wp_presentation_feedback` discard:**
  [wayland_frame_manager.cc:770-795](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_frame_manager.cc#L770-L795)
  explicitly documents that while `presented` feedbacks arrive in order, `discarded` for frame
  `f[2]` can arrive before `f[0]`/`f[1]`, so **a discard must not mark earlier pending feedbacks
  as failed**. At the [submitted-frame threshold](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_frame_manager.cc#L803-L826),
  Chromium drops older pending requests under specific conditions. In zui, stop issuing new
  feedback requests at the cap until the compositor releases IDs. See experiment 4.
- **Vblank judder guard:**
  [delay_based_time_source.cc:161-169](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/components/viz/common/frame_sinks/delay_based_time_source.cc#L161-L169)
  applies `kMaxJudderAllowed = 500 us`: if `now + 500 us >= next_tick_time`, advance by one
  interval instead of firing a spurious double tick (references `crbug.com/398090404`). Relevant if
  M3 ever adds predictive sampling or timer-assisted pacing.
- **Damage encoding comparison:**
  [wayland_surface.cc:827-835](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_surface.cc#L827-L835)
  still calls `wl_surface_damage` with a single scaled rect (TODO notes Ash compatibility). zui
  already uses `wl_surface.damage_buffer` with disjoint rectangles
  ([src/surface/surface.zig:523-528](../../src/surface/surface.zig#L523-L528)), which avoids
  surface-coordinate rounding drift on fractional scale. Keep zui's approach.
- **Root-surface fractional-scale clamp:**
  [wayland_surface.cc:662-699](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_surface.cc#L662-L699)
  notes rounding UI DIP bounds up can make `buffer_size_px` 1–2 px larger than the latched Wayland
  surface size, and clamps it. zui already enforces exact `f64` agreement between `Scale.bufferSize`
  and `Rect.snap` across all `per120` in `60..480` ([src/draw/geom.zig:27-68,269-297](../../src/draw/geom.zig#L27-L68)),
  which avoids this class of mismatch.
- **Explicit browser complexity to skip:** `SurfaceAggregator` multi-client surface graphs,
  `OneCopyRasterBufferProvider` GPU staging pools and `SyncToken` barriers,
  `wp_linux_drm_syncobj_surface_v1` timelines ([wayland_surface.cc:438-489](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_surface.cc#L438-L489)),
  and dual active/pending layer trees. zui is a single-process CPU `wl_shm` client (and on Android,
  uses `ASurfaceTransaction_setBufferWithRelease` in [present.zig](https://github.com/fakelozic/zui-roid/blob/main/src/present.zig)).

### 3.3 Concrete small CPU/Wayland design for M4 scrolling and failure modes

**Design (zero extra buffers, zero allocations in steady frames):**

1. **Logical scroll event and latching:** add `scroll` to `ui.Event` carrying `x`, `y`, `dx`, `dy`,
   `steps120: [2]i32`, `source: ?Source`, `stopped: [2]bool`, and `inverted: [2]bool`, mapped in
   `run.translate` from `input.pointer.Scroll`. Keep **one** `latched_scroll: ?Id` slot in `Ui`
   (matching `active` and `drags`). On a wheel tick with no active latch (or after `stopped` /
   target disappearance), hit-test topmost clipped scroll region that can move in that direction and latch it.
   A finger gesture has an axis stop. A wheel needs a separate [gesture timeout](research-2026-12-19-chromium-skia.md#a-small-cpu-and-wayland-design-for-m4)
   and re-targeting rules so the pointer can move to another list. Accumulate `steps120`
   in `i32` remainder (exact integer 120ths, never float accumulation!). A scroll area that cannot
   move in the requested direction stops at its edge (no implicit chaining).
2. **Optional in-place scroll blit (only if M4 p99 misses budget after virtualization):** for a
   single axis-aligned opaque scroll viewport whose clip rect `V` did not resize and whose previous
   frame in the **same** buffer `i` matches the prior scroll state (same generation, no overlay
   crossing `V`):
   - Snap scroll delta in device pixels (`dy_px = @round(new_offset * s) - @round(old_offset * s)`).
     If fractional scale makes `dy_px` non-integral relative to content (subpixel glyph offset or
     non-snapped borders), **fall back to normal damage replay of `V`** instead of copying!
   - Otherwise, `memmove` (`std.mem.copyForwards`/`copyBackwards`) the surviving interior rows
     inside `V` within buffer `i` (only valid if buffer `i` is caught up on `V`, i.e.,
     `age.pending[i]` does not intersect `V`!), and mark only the newly exposed strip(s) plus any
     changed rows (scrollbar thumb, newly visible row edges) as dirty to `replay`.
   - Submit the full `V` rectangle to `wl_surface.damage_buffer` (because the compositor needs to
     re-upload/re-compose the moved pixels of `V`, even though zui only *rasterized* the new strip).
3. **Topmost-opaque skip in `replay.paintArea`:** extend `covers`
   ([src/draw/replay.zig:37-53](../../src/draw/replay.zig#L37-L53)) to scan backwards from the last
   command intersecting `area` (bounded scan, e.g., at most 64 commands) for an opaque axis-aligned
   command whose **inward-snapped** rect after clipping holds `area`. Skip earlier painting only
   if the active clip stack can be reconstructed at the candidate and no skipped callback must
   run. Otherwise use normal replay.

**Failure modes and exact guards:**

| Failure mode | How it happens | Required guard |
|---|---|---|
| **Alternating / stale buffers** | KWin holds buffer 0 while zui draws buffer 1; buffer 0 is 2 frames behind when returned (`shm.Pool.acquire`, [src/surface/shm.zig:119-131](../../src/surface/shm.zig#L119-L131)). In-place scroll copy using stale pixels corrupts `V`. | Allow scroll-copy only when `age.pending[i]` does not overlap `V` and `!age.fresh[i]`; record `V` (not just the new strip!) in `changed` for **other** buffers and for `wl_surface.damage_buffer`. |
| **Nested clips & sticky headers** | Fixed header or scrollbar thumb drawn *after* scrolled content inside `V` would be dragged into the copied rows. | Exclude any overlay/sticky/thumb rect from the blit region (or disable blit whenever a post-scroll command overlaps `V`), and verify clip-stack identity before copying. |
| **Shadows & translucency** | Card shadows spill outside layout rects; translucent frost/glass shows pixels underneath. Copying or treating a translucent box as opaque leaves ghost trails or double-blends alpha. | Only opaque (`a == 1`), radius-0, borderless (or inward-shrunk interior), non-shadowed rects qualify as occluders. Damage always uses `paintBounds` (already done in [src/draw/list.zig:371-387](../../src/draw/list.zig#L371-L387)). Keep Wayland `setOpaqueRegion` strictly inside opaque pixels. |
| **Fractional scale** | At 1.25× or 1.5×, a 1 px logical scroll is 1.25 or 1.5 device pixels; shifting copied rows by rounded `1` or `2` drifts glyph subpixel positions and border thicknesses. | Scroll-copy only when logical delta maps to an exact whole device pixel *and* all snapped content edges move by the same integer `dy_px` (or round scroll offset to `1 / scale` device pixels—measure whether snapping scroll offset feels acceptable on 1.25×/1.5×). Occlusion rounds **inward**; damage rounds **outward**. |
| **Memory** | Chromium's tile pool holds multiple viewport heights plus staging buffers. zui's [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) §2 budget is `2 × w × h × 4 + 2 MB`. | Zero extra offscreen scroll backing buffers! Keep in-buffer `memmove` (0 extra bytes) or plain virtualized `replay` into the existing `wl_shm` pool. Keep `reclaim_hidden_ns` opt-in until measured on KWin. |

---

## 4. Native `ui/views`, textfield/IME/undo, and Blink text

Pinned revision: `chromium/chromium` at `70cd5c0c85b881165675295605d16399d9adfdca`.

### 4.1 Focus, capture, and scrolling (`ui/views`)

| Area | Chromium `ui/views` behaviour (verified) | zui `83ad206` status | Transfer to M4 / M5 / Buzz |
|---|---|---|---|
| **Pointer capture** | `RootView::OnMousePressed` / `OnMouseDragged` / `OnMouseReleased` ([root_view.cc:521-615](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/widget/root_view.cc#L521-L615)) locks events to `mouse_pressed_handler_`, checking for null if a callback destroyed the view mid-dispatch (line 569). | `Ui.active` + `drag.Drags` ([src/ui/ui.zig:624-635](../../src/ui/ui.zig#L624-L635), [src/ui/drag.zig:77-120](../../src/ui/drag.zig#L77-L120)) already captures to press owner and clears on disappearance in `endFrame`. | M4 scrollbar thumb drag and M5 drag-to-select reuse `Ui.active` and M1's capture rules (keep press held through resize; release/cancel/disappearance drops capture without dangling writes). |
| **Focus save/restore** | `FocusManager::StoreFocusedView` / `RestoreFocusedView` ([focus_manager.cc:440-489](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/focus/focus_manager.cc#L440-L489)): refuses to overwrite stored view with `nullptr` during nested deactivation (line 443); validates liveness via `ViewTracker` before restoring; calls `AdvanceFocusIfNecessary()` if mode changed. | `Ui.focus` + `nextFocusAfter` ([src/ui/ui.zig:1025-1040](../../src/ui/ui.zig#L1025-L1040)). No saved-focus slot yet for modal/search/popup return. | For M5 (search field Escape/submit returning focus where it was) and Buzz dialogs: store `saved_focus: ?Id`, never overwrite with `null`, and validate via `shown(id)` + `enabled` + `focusable` before restoring; otherwise fall back to `nextFocusAfter`. |
| **Scroll-into-view & wheel fallback** | `ScrollView::Viewport::ScrollRectToVisible` ([scroll_view.cc:183-210](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/scroll_view.cc#L183-L210)): offsets by content origin (non-layer mode) and delegates upward if scrolling is disabled. `ScrollView::OnMouseWheel` ([scroll_view.cc:1226-1244](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/scroll_view.cc#L1226-L1244)): vertical wheel drives horizontal scrollbar when vertical scrolling is disabled. | Not yet in `zui.ui`. | M4: bring focused control into view when focus moves by Tab/arrows (adjusting offset only if outside viewport clip, minimal scroll). Consider vertical-to-horizontal fallback only on single-axis horizontal strips, not vertical lists. |

### 4.2 Textfield editing, grapheme clusters, IME composition, and undo

Verified in `TextfieldModel` ([textfield_model.cc](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc)) and `Textfield` ([textfield.cc](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield.cc)):

- **Grapheme-safe deletion and caret:** `TextfieldModel::Delete` (lines 466-475) uses
  `IndexOfAdjacentGrapheme(cursor_position, gfx::CURSOR_FORWARD)`; `Backspace` (lines 500-505)
  calls `PlatformStyle::RangeToDeleteBackwards`. zui **already has** a Unicode 18 UAX #29 grapheme
  `Breaker` tested against `GraphemeBreakTest.txt` in [src/text/unicode.zig:38-84](../../src/text/unicode.zig#L38-L84)!
  Expose a bidirectional/previous-cluster helper over `unicode.Breaker` so M5 caret movement,
  selection, Backspace, and Delete never split combining marks, flags, or ZWJ emoji.
- **IME composition lifecycle:**
  - `SetCompositionText` (lines 792-832): cancels existing composition or deletes selection first;
    empty composition exits after cancelling.
  - `Delete` / `Backspace` while composing (lines 453-457, 485-489): calls `CancelCompositionText()`,
    records **no** undo entry.
  - `MoveCursor` while composing (lines 518-520): confirms composition first.
  - `ConfirmCompositionText` (lines 844-858): records `InsertEdit` with `mergeable = false` so the
    committed IME phrase undoes as one unit.
  - `ModifyText` (undo/redo, line 1039): clears active composition first.
  - `Textfield::OnBlur` ([textfield.cc:1277-1290](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield.cc#L1277-L1290)):
    on Linux/Mac, IMEs can end a session on blur without committing; `OnBlur` explicitly confirms
    stale composition when `!performing_user_action_ && HasCompositionText()`.
  - Note: zui's Wayland client currently uses libxkbcommon Compose ([src/input/typing.zig:113-130](../../src/input/typing.zig#L113-L130)),
    not `zwp_text_input_v3`. Keeping an explicit optional `composition_range` in M5's field model
    prepares cleanly for Android IME commits (`NEXT_PLAN.md` M6) and future `zwp_text_input_v3`
    without changing the keystroke fast path.
- **Bounded undo with zero per-keystroke allocations:** Chromium stores
  `std::list<std::unique_ptr<internal::Edit>> edit_history_` ([textfield_model.h:355-356](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.h#L355-L356))—**unbounded heap allocations**,
  unacceptable for zui. Instead, copy **only the merge contract**:
  - `InsertEdit::DoMerge` ([textfield_model.cc:227-236](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L227-L236)):
    merge contiguous forward inserts only when both are `mergeable`; clear redo branch on new edit.
  - Non-mergeable boundary (`Commit()`) on paste, IME confirm, focus loss, cursor jump, or
    switching between insert and delete.
  - Store entries in a caller-owned fixed ring buffer (matching `typing.Queue`'s 4096-byte model in
    [src/ui/typing.zig:51-53](../../src/ui/typing.zig#L51-L53)): oldest entry drops when full, 0
    allocations per keystroke.
- **Password / obscured invariants:** `CutOrCopyAllowed()` ([textfield_model.cc:1065-1068](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L1065-L1068))
  forbids cut/copy when `obscured()`, composing, or selection is empty. `Delete`/`Backspace`
  (lines 450, 482) assert `!add_to_kill_buffer || !obscured()`. Copy both checks verbatim for M5
  password fields (and disable undo history or wipe it on blur if the app requests sensitive mode).
- **Caret blinking wakeups:** `Textfield::OnBlur` calls `StopBlinkingCursor()`
  ([textfield.cc:1291](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield.cc#L1291));
  `ShouldBlinkCursor` ([textfield.cc:3341-3345](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield.cc#L3341-L3345))
  disables blinking when system blink interval is zero. Maps straight to M5's gate ("No caret
  wakeups while unfocused; focused wakeups counted") and `reduced motion`.

### 4.3 Specific upstream tests that transfer to M4, M5, and Buzz

| Upstream test | Upstream file | zui target | Behaviour to port into `ui.testing.Harness` |
|---|---|---|---|
| `VerifyDamageForAddingAndRemovingLayer`, `VerifyDamageForPropertyChanges`, `VerifyDamageForBlurredSurface` | [damage_tracker_unittest.cc:633,989,1230](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker_unittest.cc#L633) | M4 / Buzz | Moving/removing scrolled or overlapping elements damages both old and new paint bounds; shadow/blur spill never clips short. |
| `OcclusionTrackerTest` (opaque layers & paints macros) | [occlusion_tracker_unittest.cc:341-347](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/occlusion_tracker_unittest.cc#L341-L347) | M4 / canvas | Translucent boxes, rounded corners, and partial clips never falsely occlude content underneath at 1×, 1.25×, 1.5×, 2×. |
| `ScrollChildToVisibleOnFocus`, `ScrollRectToVisible`, `ScrollViewToVisibleOnContentsRootFocus`, `GetScrollViewForContentsDuringRemoval` | [scroll_view_unittest.cc:692,1156,1290,1318](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/scroll_view_unittest.cc#L1290) | M4 / Settings / Buzz | Tabbing to an offscreen control scrolls just enough to expose it; removing scrolled content mid-frame does not crash or leave bogus offset. |
| `CompositionTextTest`, `UndoRedo_BasicTest`, `UndoRedo_CompositionText`, `UndoRedo_BackspaceThenSetText` | [textfield_model_unittest.cc:1259,1463,1627,1939](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L1259) | M5 / Buzz | Contiguous inserts merge into one undo; contiguous backspaces merge; Backspace during composition cancels with no undo; confirm commits one non-mergeable undo; extra Backspace at 0 does not push history. |
| `Clipboard_WhiteSpaceStringTest`, `CopyWithCustomClipboardWriter` | [textfield_model_unittest.cc:2314,2581](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L2314) | M5 | Obscured password field blocks cut/copy; empty selection copies nothing. |

### 4.4 Focused look at Blink layout and text (separating browser complexity)

Verified in `third_party/blink/renderer/core/layout/inline/inline_node.cc` (note: the old `ng/`
directory prefix is gone at `70cd5c0c`) and
`third_party/blink/renderer/platform/fonts/shaping/shape_result_bloberizer.cc`:

- **What Blink does:** `InlineNode::Shape` ([inline_node.cc:167-189](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/core/layout/inline/inline_node.cc#L167-L189))
  caches word-level `ShapeResult`s in `ShapeCache` keyed by text/font/direction, and
  `GetFirstSafeToReuse` / `GetLastSafeToReuse` ([inline_node.cc:888-942](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/core/layout/inline/inline_node.cc#L888-L942))
  tracks `CachedNextSafeToBreakOffset` so line breaking and edits avoid re-shaping unchanged runs.
  `ShapeResultBloberizer` ([shape_result_bloberizer.cc:201-240,348,528-580](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/platform/fonts/shaping/shape_result_bloberizer.cc#L201-L240))
  batches glyphs, positions, and UTF-8 cluster indexes into text-blob buffers before submission.
- **Transferable vs browser complexity:**
  - *Skip now:* `ShapeCache`, safe-to-break run slicing, `InlineItem` bidi/inline-box layout trees,
    and `TextBlob` batching. zui's default text tier does not shape (no HarfBuzz, bidi, or complex
    scripts—[docs/concepts/text.md](../concepts/text.md)), and `Pen` + `GlyphCache` handles Latin runs
    directly with zero heap allocation per frame.
  - *Keep in mind for M5:* Blink's cluster-index mapping (never splitting a grapheme when mapping
    pointer x to caret offset) and **future Phase 7 HarfBuzz**: if HarfBuzz shaping is added later,
    a tiny bounded per-line/word shape cache beats per-frame re-shaping during scrolling.

---

## 5. Cross-check matrix against zui `83ad206`

| Constraint / area | zui files & lines | Already exists | Smallest incremental change |
|---|---|---|---|
| Exact pixels & SIMD | [src/draw/color.zig:155-158](../../src/draw/color.zig#L155-L158), [src/draw/canvas.zig:875,913-1005](../../src/draw/canvas.zig#L875) | Exact `mul255`, compile-time `@Vector` (`lanes = suggestVectorLength`), byte-exact tests vs plain loops | Test optional runtime AVX2 dispatch for exact kernels on x86-64 baseline builds; inspect ARM64 `mul255Bytes` asm |
| Shadow cache | [src/draw/canvas.zig:1360-1460](../../src/draw/canvas.zig#L1360-L1460) | 4-slot 9-patch mask cache (~512 KiB) avoiding full-panel storage | Key on corner geometry + sigma + spread + subpixel offset (not full `w`, `h`) |
| Glyph cache | [src/text/cache.zig:163-204](../../src/text/cache.zig#L163-L204), [src/text/render.zig:135-138](../../src/text/render.zig#L135-L138) | Growing slot table & arena, 0 steady allocs, quarter-px bins | Replace full `clear()` with LRU/clock 25% purge hysteresis when M4/Buzz hits working-set churn |
| Replay & occlusion | [src/draw/replay.zig:37-105](../../src/draw/replay.zig#L37-L105), [src/draw/damage.zig:37-260](../../src/draw/damage.zig#L37-L260) | 64-rect disjoint `Region`, LIS order check, `covers` on `commands[0]`, banding for `>= 4M px` | Extend `covers` to bounded backwards scan for topmost inward-snapped opaque rect |
| Wayland buffers & M3 | [src/surface/surface.zig:513-535](../../src/surface/surface.zig#L513-L535), [src/surface/shm.zig:119-186](../../src/surface/shm.zig#L119-L186), [src/draw/geom.zig:27-68](../../src/draw/geom.zig#L27-L68) | `damage_buffer`, `BufferAge`, exact `f64` `Scale.device`, opt-in `pace_resize` / `reclaim_hidden_ns` | M3 `wp_presentation` ring: keep earlier feedback pending on out-of-order `discarded`, cap in-flight count |
| M4 scrolling | [src/input/pointer.zig:101-125](../../src/input/pointer.zig#L101-L125), [src/ui/event.zig:91-109](../../src/ui/event.zig#L91-L109), [src/run/root.zig:298-346](../../src/run/root.zig#L298-L346) | Wayland `Scroll` (`value120`, smooth, stop, inverted) decoded cleanly | Add `ui.Event.scroll`, map in `run.translate`, add `latched_scroll` + `i32` remainder + no-chain default + visible-range list |
| M5 editing & focus | [src/ui/typing.zig:51-130](../../src/ui/typing.zig#L51-L130), [src/ui/ui.zig:637-755,1025-1040,1147-1185](../../src/ui/ui.zig#L637-L755), [src/text/unicode.zig:38-84](../../src/text/unicode.zig#L38-L84) | Bounded 4096-byte `typing.Queue`, `textTarget`/`typed`, Unicode 18 grapheme `Breaker` | Fixed-ring undo with `TextfieldModel` merge rules, bidirectional grapheme step, `saved_focus` liveness guard, password rules, stop caret timer on blur |
| Android | [present.zig](https://github.com/fakelozic/zui-roid/blob/main/src/present.zig), [touch.zig](https://github.com/fakelozic/zui-roid/blob/main/src/touch.zig) | 3-buffer `AHardwareBuffer` layer with per-buffer `stale` damage and release fence | Keep exact `mul255` so Android NEON matches Linux x86-64 goldens byte for byte |

---

## 6. Prioritized experiments (and what to skip)

Run each under the [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) §2 protocol (pinned core, 3 alternating runs,
≥ 100 warm-up, ≥ 1,000 samples, `VmRSS`/`VmHWM` recorded). Do not claim speedups before measuring.

### Experiment 1 · Runtime AVX2 dispatch for exact pixel kernels (x86-64 baseline builds)

- **Why:** Distributable `-Dcpu=baseline` x86-64 builds currently use 4-lane SSE2 even on AVX2 CPUs.
- **Change:** Keep `mul255Bytes` exact. Add an optional x86-64 runtime probe (`cpuid` + `xgetbv`
  checking `XSAVE`/`OSXSAVE`/YMM state through existing feature detection) dispatching `overSpan`, `overRow`, `maskRow`, and
  `coverRow` to an 8-lane AVX2 specialization while keeping 4-lane SSE2 as default.
- **Reference test:** Exact byte-for-byte match against `over` across all existing `canvas.zig`
  vector tests and `tests/golden/`, plus a test verifying fallback when dispatch is disabled.
- **Acceptance gate:** On an AVX2 machine, the baseline build with dispatch must take over 5%
  less time than the same build without dispatch, outside run spread. Measure an image-heavy
  scene that reaches `overRow`, the existing card scene and an M4 scroll replay. Report binary
  size growth, require zero steady-frame allocations and keep Android unchanged.
- **Pitfalls:** Unaligned/short tails, AVX-to-SSE transition penalty if mixing legacy SSE (avoid by
  targeting consistent VEX encoding in the AVX2 unit), forgetting `OSXSAVE`/`XCR0` check (crashes
  with `#UD` in VMs that mask AVX).

### Experiment 2 · Size-independent 9-patch shadow mask keying

- **Why:** `ShadowTiles` currently includes full `w`, `h`, `owner.hw/hh`, `blur.hw/hh` in its key
  and holds only 4 round-robin slots, so heterogeneously sized cards/panels thrash even when they
  share radius, exponent, sigma, and spread.
- **Change:** Key cache entries on `(r, e, sigma, spread, dx_frac, dy_frac)` plus a small minimum
  card-size predicate (`w >= 2*(r+margin)`), computing the shrunk 9-patch mask once and replaying
  corners + stretched straight edges.
- **Reference test:** Fuzz test (matching `canvas.zig:2590-2620`) comparing varied card widths,
  heights, fractional scales (`1.25×`, `1.5×`, `2×`), offsets, and clips byte-for-byte against
  `shadowPlain`.
- **Acceptance gate:** Hit rate improves on a multi-sized card/settings scene (e.g., `examples/settings`
  once built) with 0 extra resident bytes over the existing 512 KiB budget and 0 steady allocations.
- **Pitfalls:** Fractional `cx`/`cy` shifts change corner-to-edge rounding; must preserve `relative`
  exactness check and reject boxes too small for the 9-patch flat middle.

### Experiment 3 · M4 scroll latching + bounded opaque occlusion skip

- **Why:** M4 needs crisp nested scrolling with zero overdraw waste, within `2 × w × h × 4 + 2 MB`.
- **Change:** Add `ui.Event.scroll` + `latched_scroll` + `i32` `steps120` remainder + no-chain
  default, and extend `replay.covers` to a bounded backwards scan (inward-snapped opaque rect) to
  skip covered clears and background commands. Only add in-buffer `memmove` scroll-copy if M4 p99
  on 10,000 virtualized rows misses the 2.0 ms app budget at 1080p (or 1.5× fractional scale).
- **Reference test:** `ui.testing.Harness` tests porting `ScrollChildToVisibleOnFocus`,
  `ScrollRectToVisible`, fractional wheel sum exactness, edge-stop (no chaining), resize-mid-drag
  preservation, and `expectFullRedraw` pixel match under both full and partial redraws.
- **Acceptance gate:** 100 vs 10,000 rows build the same row count in ≤ 1.2× time, allocations
  independent of row count, partial redraws match full redraws byte-for-byte at 1×/1.25×/1.5×/2×.
- **Pitfalls:** Floating-point wheel accumulation drift; sticky headers/overlays corrupting a
  scroll blit; stale `BufferAge` entries; outward-rounded occlusion leaking background pixels.

### Experiment 4 · M3 `wp_presentation` ring with Chromium's discard & runaway guards

- **Why:** M3 needs trustworthy Presented timing on real KWin before considering motion prediction.
- **Change:** Opt-in `wp_presentation` per-surface ring matching `NEXT_PLAN.md` M3, incorporating
  `WaylandFrameManager`'s out-of-order `discarded` rule and fixed ring cap (e.g., 16 in-flight
  feedback objects). At the cap, pause requests and keep rendering via the usual frame callbacks.
  Count outstanding client IDs until `delete_id`, even when the local timing record has expired.
- **Reference test:** Scripted-compositor tests covering: no global, non-`CLOCK_MONOTONIC` clock,
  `refresh == 0`, out-of-order `discarded` arriving before an earlier `presented`, and a silent
  server hitting the in-flight cap without leaking Wayland ids.
- **Acceptance gate:** Zero memory growth over 10,000 simulated silent commits; fallback matches
  existing callback path identically; no 144 Hz claim without real Presented evidence.
- **Pitfall.** [Conn.forget](../../src/wl/wire.zig#L329-L334) marks a client ID as gone.
  Only [delete_id](../../src/wl/wire.zig#L657-L666) makes the slot reusable. Dropping the oldest
  record and requesting a new ID on every commit can exhaust the 512-slot table. Test recovery
  after late replies and after delayed ID releases.

### Experiment 5 · Glyph cache 25% hysteresis eviction (trigger: M4/Buzz churn)

- **Why:** Full `clear()` on overflow creates cold-frame spikes when a large list or font-size sweep
  barely exceeds `max_slots` or `max_bytes`.
- **Change:** Replace `GlyphCache.clear()` on capacity overflow with a lightweight LRU/clock sweep
  evicting ~25% of bytes/slots (following `SkStrikeCache::internalPurge`) and compacting the arena
  only when fragmented, keeping `0` allocations on warm frames.
- **Reference test:** Synthetic working-set test exceeding `max_bytes` by 10% over 100 frames; verify
  rasterized glyph count per frame drops sharply versus full-clear baseline, and pixels match goldens
  identically.
- **Acceptance gate:** Zero allocations in steady warm frames; tail-frame spike (p99 raster time on
  overflow frame) reduced beyond §2 noise floor; memory strictly capped at `Options.bytes`.
- **Pitfalls:** Dangling `Glyph.coverage` slices after compaction (must document/keep valid until
  next `get`, matching [src/text/cache.zig:32-34](../../src/text/cache.zig#L32-L34)); extra metadata
  bytes per `Entry` (currently 24 bytes — test `@sizeOf(Entry)` stays small).

### What to skip

- **Hand-written assembly** (not even used in Skia `src/opts/`; forbidden by `NEXT_PLAN.md`).
- **Skia's approximate x86 `SkPMSrcOver` or `SkBlitMask_opts` math** (breaks cross-arch exactness and
  drifts under repeated translucent compositing).
- **Skia's branchless timing-attack pixel loops** (unnecessary overhead for local trusted UI).
- **Full Chromium tile pyramid / active+pending trees / `NOW`/`SOON`/`EVENTUALLY` scheduler**
  (massive memory and complexity overhead; zui virtualizes rows and keeps one CPU `wl_shm` pool).
- **Blink `ShapeCache` / safe-to-break inline layout** (only relevant if/when Phase 7 HarfBuzz
  shaping lands).
- **Unbounded heap-allocated `Edit` history lists** (violates zui's zero-keystroke-allocation rule).
- **AVX-512 runtime specialization** (unneeded for 4K 144 Hz UI with partial damage; adds code-size
  and thermal-throttle gating complexity like `SkCpu.cpp:195-210`).
- **Multi-threaded CPU rasterization** (high synchronization/scratch-duplication cost for small
  partial damages; revisit only if real profiling shows single-core saturation after damage and
  caching).

---

## 7. Limitations and unverified items

- **No Chromium/Skia build or runtime benchmark:** upstream behaviour was verified by reading
  primary source and unit tests at the pinned commits, not by executing Chromium or Skia.
- **No ARM64/Android hardware run in this session:** exact NEON rounding was verified
  mathematically and exhaustively in x86-64 Zig, not by disassembling Zig 0.17.1 ARM64 codegen or
  timing on a phone.
- **No compositing KWin or `wp_presentation` run:** M3 behaviour and `pace_resize` /
  `reclaim_hidden_ns` remain unmeasured on a physical display.
- **Single-run `bench-canvas`:** numbers in §2.2 are smoke context only, not a formal §2 3-run
  pinned comparison.
- **Buzz repo absent:** Buzz requirements were inferred only from [NEXT_PLAN.md](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md)
  (file manager UI, shared `chrome.zig`/`desktop_fonts.zig`, scrolling, editing, focus).
- **Partial-file inspection on very large files:** `layer_tree_host_impl.cc` (6,605 lines),
  `textfield.cc` (3,669 lines), `scroll_view.cc` (1,818 lines), `SkRasterPipeline_opts.h`
  (7,680 lines), and `inline_node.cc` (2,487 lines) were inspected at the specific functions cited
  above rather than read cover-to-cover.
