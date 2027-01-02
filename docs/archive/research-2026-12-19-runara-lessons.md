# Lessons from runara

19 December 2026 · zui 0.2.0-dev at `83ad206`

**Source studied:** [cococry/runara at fba6df7](https://github.com/cococry/runara/tree/fba6df76fb2726e270548754d5e7886d892877fc) (18 December 2026),
MIT licence, by the author of the leif UI library. A shallow clone was read for its renderer, damage
tracking and text module. No runara code was copied into zui.

## What runara is

Runara is a C library that draws rectangles, images and text with Vulkan 1.0 or OpenGL 3.3. The app
owns the window and the swap. Runara batches the frame's quads, draws them with instancing, and
presents only the parts that changed if the app asks it to. An optional text module adds HarfBuzz
shaping, ICU for bidirectional text and line breaks, fallback fonts, colour emoji, caret and
selection queries, and a layout that keeps tabs and blank lines.

It is small next to zui: about 220 KB of Vulkan backend, 60 KB of OpenGL backend, 33 KB of
renderer, 15 KB of damage code and 88 KB of text engine. It draws only plain rectangles and
textures. It has no rounded corners, no strokes, no gradients and no shadows. Apps draw those as
images or with a custom fragment shader.

## Recommendations

In order of value to zui today.

1. **Share single-line caret and selection geometry for [M5](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md#m5--text-editing).**
   Buzz measures every prefix on a click. One pass through `text.Pen` can supply all the positions.
   Keep Folio's long-line and wrapping machinery in Folio for now (§3.1).
2. **Try selective splitting of damage.** The CPU replay probe found a win for a thin L and a
   loss for a nearly solid rectangle. Check real application traces before changing `Region.add` (§2.1).
3. **Keep the current shm buffer tracking.** If a GPU backend needs damage history, EGL can
   supply buffer age and Vulkan can track the last submission per image (§2.2).
4. **Cache shaped runs and fallback choices** when an application needs shaping (§3.2).
5. **Batch adjacent images in paint order** if a GPU tier becomes necessary. Budget texture
   storage separately for permanent icons and changing thumbnails (§4).

What not to copy is in §5.

## 1. Where zui is already ahead

These were checked so they don't get "adopted" by mistake.

- **Damage is automatic in zui.** In runara the app must work out which rectangles changed and pass
  them to `rn_set_frame_damage` (`examples/damage-gl.c:157`). zui gets damage from each element's
  fingerprint, with the old and new rect, paint bounds and paint-order swaps (PLAN.md §4.5).
- **zui's damage region degrades better when full.** Both keep 64 rectangles. When runara runs out
  it collapses the whole region to its bounding box (`src/damage.c:130`). zui merges only the pair
  whose join wastes least. That was measured to keep 256 random boxes at 35% of the frame where
  folding gave 90% (`src/draw/damage.zig:28`).
- **Drawing outside the damage is skipped in both.** Runara drops a quad that misses the repair
  region at submit time (`src/renderer.c:100`). zui's replay draws each command clipped to each
  dirty rectangle (`src/draw/replay.zig`), which also keeps alpha from building up.
- **No hard frame limit in zui.** Runara returns `RN_ERROR_OVERFLOW` past 16,384 quads in a frame
  (`src/renderer.h:30`) and draws nothing more. zui's lists grow with the frame and keep their
  capacity.
- **Shapes.** zui's CPU canvas draws squircles, strokes, gradients and shadows, and the planned GPU
  painter is tape's SDF painter. Runara's quad instance is rect, colour, UV and four parameters
  (`src/renderer.h:42`), with no shapes at all.

## 2. Damage and presentation

### 2.1 Exact regions

`_region_add` (`src/damage.c:86`) adds a box to a region of boxes that never overlap:

1. Cut the new box against every box already kept. Each cut leaves up to four strips: above,
   below, left and right of the overlap (`_box_subtract`, `src/damage.c:65`).
2. Join each remaining strip with any kept box that has the same span and touches it edge to edge
   (`_box_merge`, `src/damage.c:41`).
3. If the 64 slots run out, collapse to the bounding box.

At the end, `_region_coalesce` (`src/damage.c:136`) replaces the boxes with their bounding box when
they tile it exactly. That leaves one scissor instead of several.

**CPU replay probe.** A scratch variant of [bench_canvas](../../tools/bench_canvas.zig) used the
1920 × 1080 cards scene at 1×. Two strips start at (70, 60), one across the top and one down
the left. Compare the bounding box produced by [Region.add](../../src/draw/damage.zig) with the
top strip and the remainder of the left strip. Clearing the changed pixels and replaying either
region reproduced the entire reference buffer byte for byte.

| Strip geometry | Joined pixels | Split pixels | Joined median | Split median |
|---|---:|---:|---:|---:|
| 800 × 600, 20 px thick | 480,000 | 27,600 | 251.2 µs | 40.5 µs |
| 152 × 42, 40 px thick | 6,384 | 6,160 | 5.05 µs | 5.88 µs |

Zig 0.17.1 ReleaseSafe on Alder Lake, median of three run medians, each with 12 warmups and
120 timed replays. This isolates replay with precomputed regions. It excludes region construction,
presentation and compositor work. [Replay](../../src/draw/replay.zig) walks the commands for each
rectangle, so saving 224 pixels cost more than it saved in the second case. First try merging
touching strips with identical spans, which saves a walk at zero extra area. Test splitting
expensive joins against recorded frames and retain zui's cheapest-pair overflow policy.

### 2.2 Buffer age as history

Runara keeps one damage history per output, the "damage target" (`src/damage.h:18` to `:32`):

- A ring of the last 8 frames' regions, each tagged with a submission number.
- `rn_damage_history_repair_age`: with EGL buffer age `n`, the buffer missed the last `n − 1`
  frames, so their union is redrawn as well as this frame's damage. Age 0, or older than the ring,
  means redraw everything.
- `rn_damage_history_repair_submission`: the same, keyed by a submission number for Vulkan, where
  the app knows which frame last used an image.
- `rn_invalidate_damage`: forget the history when the contents become unknown. A size change clears
  it too.
- `rn_frame_skipped`: a frame the swapchain refused (out of date) records nothing.

The platform stays outside, behind three callbacks: `buffer_age`, `present(width, height,
damage)` and `destroy` (`include/runara/runara.h:189`). `rn_gl_egl_damage_target_create` supplies
them for an EGL surface.

**For zui.** [Surface.begin and present](../../src/surface/surface.zig) already separate the pixels
a reused shm buffer needs repaired from the changes sent to Wayland. Preserve that distinction
for GPU backends. Test age two by repairing the previous and current changes while presenting
only the current changes. Test an unknown age, resize and skipped submission too.

## 3. Text

### 3.1 The editor layout

`rn_text_preserved_layout` lays text out like HTML's `white-space: pre`. It keeps indentation, blank
lines, explicit breaks and tabs, and wraps long lines inside a width. Each row answers
(`include/runara/text.h:162` and `:258`):

| Question | Runara |
|---|---|
| Which source bytes this row shows, and the shown text with tabs expanded | `rn_text_preserved_line` → `source_start`, `source_end`, `display` |
| Which row holds a source byte | `rn_text_preserved_row_at`, a binary search over row starts (`text.c:2211`) |
| Source byte ↔ shown byte on a row | `rn_text_preserved_display_offset`, `rn_text_preserved_source_offset` |
| Caret x for a byte | `rn_text_caret_x` |
| Byte at a point, nearest caret stop or the character under it | `rn_text_caret_at_x`, `rn_text_preserved_caret_at(x, y)` |
| Selection as one span per visual run | `rn_text_selection_spans`, drawn by `rn_text_render_preserved_selection` |
| Draw visible rows, including partially clipped ones | `rn_text_render_preserved` uses the current clip. `rn_text_render_viewport` draws only complete rows of ordinary text |

Source and display offsets count UTF-8 bytes in their respective strings. A tab expands to four
spaces, so several display positions can correspond to the same source position.

**A smaller first step for zui.** At ryos `5b263bf`, Buzz's file chooser
(`apps/buzz/src/draw.zig`, `nameCaret`) measures every prefix to find the closest caret.
Its arrow and delete logic in `field.zig` moves by code point. Runara's
[hit test](https://github.com/cococry/runara/blob/fba6df76fb2726e270548754d5e7886d892877fc/src/modules/text/text.c#L1330-L1363)
uses grapheme boundaries within shaped clusters. zui already has a [grapheme breaker](../../src/text/unicode.zig)
and a [pen](../../src/text/layout.zig) that matches the drawing path.

In a scratch test with Inter Medium at 14 px, repeat `AVab` and truncate to 255 ASCII bytes.
Reset `placed_in_tests`, measure every prefix from 0 through 255, then reset and walk one
`Pen`. All prefix widths matched the corresponding pen positions exactly. The counter recorded
32,640 glyph placements versus 255. At the M5 field limit of 4,096 ASCII bytes it recorded
8,390,656 versus 4,096. These count layout operations in the search loop, excluding scroll
offset calculation. They do not measure elapsed time.

Give the field caller-owned storage for stops containing a source byte offset and logical x.
Build stops at grapheme boundaries, including both ends. Reuse them for clicks, selection,
arrows and deletion. Rebuild on text, font, size or spacing changes. Keep secret text out
of shared caches and map masked glyphs back to source boundaries. Test a decomposed accent,
a joined emoji and a flag. The existing breaker recognized each as one grapheme in the probe.
Folio's `LineLayout` is a useful reference for later multiline work.

### 3.2 The full text pipeline (for phase 7)

`text.c` runs text through these stages, each with a bounded LRU cache keyed by font, size,
direction, script and the string (`text.c:1872`):

| Cache | Size | Holds |
|---|---|---|
| `shapes` | 8,192 | HarfBuzz output for a run |
| `runs` | 2,048 | a string split into direction and script runs (ICU `ubidi`), each shaped |
| `tokens` | 2,048 | break opportunities (ICU `ubrk`) with widths |
| `choices` | 4,096 | which font covers a run |
| `layouts` | 1,024 | wrapped layouts |
| `preserved` | 256 | editor layouts |

Fallback works in two steps (`_text_fallback`, `text.c:560`). Shape with the primary font. For each
range that came out as the missing glyph, try each fallback font: check its coverage, then shape
the range with it and accept it only if nothing is missing. The answer, even "none", is cached under
`choices`, so the search runs once per string and font. A preferred emoji font is tried first for
emoji (`_text_emoji`). Colour glyphs keep their own colours. Ordinary glyphs take the text colour.

**For zui.** The [glyph cache](../../src/text/cache.zig) saves rasterisation work. A shaped-run
cache would save layout work, and a fallback cache would avoid repeated searches, including
failed searches. Bound both by bytes as well as entry count, invalidate on changes to fonts or
their variation coordinates, and measure cold and warm runs before adding further caches.

## 4. GPU batching and the atlas (for phase 7)

- **One quad type, instanced.** Each quad is 64 bytes: rect, colour, UV and four parameters. Six
  indices are drawn once per batch, with an instance offset and count (`src/renderer.c:766`).
- **Batches join while the pipeline stays the same.** All atlas quads share one texture, so they
  always join. A dedicated image joins the last batch if it is already bound there or a slot is
  free, up to 16 textures per draw (`src/renderer.c:116`). This keeps a grid of thumbnails, like
  Buzz's, to a few draw calls.
- **A layered atlas.** A 2D array texture of 16 layers of 1024 × 1024, packed with a skyline per
  layer, with 1 px padding. A full layer means trying the next. All full gives a clear
  `RN_ERROR_ATLAS_FULL`.
- **Big images get their own texture** (`rn_image_dedicated`). Both kinds can be updated in place
  by region (`rn_image_update`), which is what a video frame or a changing thumbnail needs.
- **Premultiplied alpha** is chosen per image. Images decoded as premultiplied skip a conversion.

Runara requests [16 layers](https://github.com/cococry/runara/blob/fba6df76fb2726e270548754d5e7886d892877fc/src/renderer.h#L32-L34)
of [RGBA8 storage](https://github.com/cococry/runara/blob/fba6df76fb2726e270548754d5e7886d892877fc/src/renderer.c#L412-L421),
64 MiB of raw texels before driver overhead. This is capacity, not a resident-memory measurement.
[Releasing an image](https://github.com/cococry/runara/blob/fba6df76fb2726e270548754d5e7886d892877fc/src/renderer.c#L977-L992)
frees dedicated textures but leaves atlas slots occupied until renderer teardown. For Buzz,
keep stable icons in small pages allocated on demand. Use reusable slots or evictable textures
for thumbnails. A scroll through many directories should reach a stable memory ceiling.

## 5. What not to copy

- **Linking C libraries at build time.** Runara links FreeType, HarfBuzz, ICU, shaderc and
  Vulkan when it is built (`meson.build`). zui's rule is no build-time C libraries: load them with
  `dlopen` only when used (PLAN.md §2).
- **Compiling shaders at run time.** The Vulkan backend compiles GLSL with shaderc each start
  (`src/vulkan/backend.c:3477`). The rune study measured large start-up savings from precompiled
  shaders. Compile SPIR-V at build time.
- **ICU for bidirectional text and breaks.** ICU is large and works in UTF-16, so runara converts
  every string and keeps a byte map (`text.c:828`). zui already has its own Unicode tables. When
  right-to-left text is needed, use a small UAX #9 implementation or SheenBidi over UTF-8.
- **One `malloc` per cache entry, keyed by a copied string** (`text.c:332`). This fragments memory
  and allocates on cache misses during a frame. zui's caches use arenas sized by `Options`.
- **A hard cap on quads per frame.** See §1.
- **App-computed damage.** See §1.

## 6. Smaller notes

- **Allocator and log hooks.** Runara takes alloc, realloc and free callbacks, and a log callback
  with level, subsystem, function and line. zui already passes allocators. A log hook with a
  subsystem name would help apps that keep their own log (tape, Folio).
- **Custom fragment shaders.** Runara lets the app replace the two fragment shaders against a fixed
  vertex shader. For zui's GPU tier this is a way to offer blur or glass without new draw commands.
  It is a later, opt-in idea.
- **`rn_text_measure_exact`.** Returns the inked bounds of text, with bearings and pixel snapping,
  not the advance box. zui has `text.ink` for the same need.
