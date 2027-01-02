# 0005: Widget ids are 64-bit hashes of the label in a scope

Status: accepted, 2026-12-09 (PLAN.md §4.3 left it to the phase 3a spike), and built: [the widgets](../concepts/ui.md).

## Context

In immediate mode the app describes the screen again every frame, so zui has to recognise "the
same button as last frame" to keep its hover, press, focus, fade and scroll state. Only widgets
with state need an id (PLAN.md §4.3). PLAN.md named two ways to make one:

1. **Hash the label in a scope.** The id is a hash of the parent's id and the label. Loops add a
   scope (`ui.scope(row.id)`); an explicit `.key` replaces the label when two widgets share one or
   when a label changes.
2. **`@src()`.** The id is a hash of the call's source location. Loops still add an index.

We read how five immediate-mode libraries do it (their sources, fetched 2026-12-09):

| Library | Id from | Loops | Label changes | Duplicates | Id width |
|---|---|---|---|---|---|
| Dear ImGui | hash of the label on an id stack (`imgui.h`, FAQ "same label") | `PushID(i)` / `PushID(name)` | `"Text###key"` keeps the id | warns in debug | 32-bit (`ImGuiID`) |
| microui | FNV-1a hash of the label on an id stack (`mu_get_id`, `microui.c:230`) | `mu_push_id` | (id follows the label) | none | 32-bit (`mu_Id`) |
| Clay | hash of a string, `CLAY_ID` / `CLAY_ID_LOCAL` (parent-scoped) (`clay.h:79`) | `CLAY_IDI(label, i)` | the string is the key | `CLAY_ERROR_TYPE_DUPLICATE_ID` | 32-bit |
| egui | parent scope + a salt (label or `id_salt`); widgets without memory get an auto id by position (`ui.rs`, `id.rs`) | `push_id` / `id_salt` | the salt is the key | warns on a clash | 64-bit (`NonZeroU64`) |
| dvui (Zig) | parent + `@src()` (`dvui.zig` `extendId`) | `.id_extra = i` ("use when @src() is not unique (like in a loop)", `Options.zig:15`) | (label isn't in the id) | logs "duplicate", says to pass `id_extra` | 64-bit |

Four of the five hash a string in a scope. The one that uses `@src()` still needs an extra key in
every loop, and also when one helper function draws a widget twice (one source location). Each
way needs an explicit key somewhere: the label way when a label changes, the `@src()` way when a
location repeats.

How wide the hash must be is arithmetic, not taste. With `n` ids alive in one frame, the chance
that two different ids hash alike is about `1 - exp(-n²/2^(b+1))`:

| Live ids | 32-bit | 64-bit |
|---|---|---|
| 1,000 | 1.2 × 10⁻⁴ | 2.7 × 10⁻¹⁴ |
| 10,000 | 0.012 | 2.7 × 10⁻¹² |
| 100,000 | 0.69 | 2.7 × 10⁻¹⁰ |

A long list with a button per row reaches 10,000 ids. At 32 bits that is a 1-in-86 chance that two
different rows share hover and press state, silently in a release build.

## Decision

- An id is a **64-bit** hash of the parent scope's id and the widget's label (egui's width,
  ImGui's model).
- `ui.scope(key)` pushes a scope for loops and repeated sections, like `PushID` and
  `CLAY_ID_LOCAL`.
- `.key = ...` on a widget replaces its label in the hash: for two widgets with one label, and for a
  label that changes but should keep its state (ImGui's `###`). This is an option, not a magic
  suffix inside the label, so a label can contain any text.
- Widgets without state (labels, headings, dividers) get no id. The damage fingerprint knows them
  by their place in the parent (PLAN.md §4.5).
- Debug builds and tests fail on a duplicate id in one frame, naming the label, as
  Clay and dvui report theirs. Release builds keep going.
  *(2 January 2027: until then the safe build, which apps are handed out in, ended too. Now it goes on, and none of the widgets with
  that id can be used: the first of them would otherwise take a click that was meant for another once the list changes. Three
  models were asked, each by itself, and all said so. They also proposed that the compiler ask for a key when a name isn't fixed in the code.
  That isn't done: it changes many calls, and has to be tried in an app first.)*
- State for an id not seen for a few frames is dropped (PLAN.md §4.3).

## Consequences

- Call sites stay short: `ui.button("Save", .{})`, with no `@src()` on every call.
- A loop must use `ui.scope(item.id)` (or `.key`); the duplicate check finds a forgotten one the
  first time the test suite runs that screen.
- A label that changes ("Play" to "Pause") needs a `.key`, or the widget's hover and press state
  starts over. The widget docs and the counter example show it.
- The phase 3a frame-time and zero-allocation tests cover the cost of hashing, as they cover the
  rest of a frame.
