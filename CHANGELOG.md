# Changelog

Every change an app might notice, newest first. Breaking changes say how to migrate. Versions are
`v0.x.y` until 1.0; before 1.0 a minor version may break things, and each break is listed here.

## v0.5.0 (2027-01-02)

The first version to build apps with: widgets, motion, menus, text fields, scrolling, icons and `zui.run`. [What zui can do](docs/features.md)
lists all of it.

**Not tested yet:** AMD's processors, AMD's and Intel's graphics, and a real touchpad. Painting on the graphics card is experimental.

- **Removed: help for desktops from before 2024.** KDE 6, GNOME 46, wlroots 0.18, Weston 13 and COSMIC offer more than zui asks for, and so does what is newer; on an older desktop a
  window doesn't open, and the app says why ([the list](docs/compositors.md#desktops-that-are-too-old)). WSLg on Windows is such a one. What went: a pointer without `frame`, devices and screens that can't be given back, the
  first version of `wl_output`, clipboards that can't say how a drag ended, popups that can't move, and a layer shell below 4.
  **Migration:** a `switch` over `wl.Error` has to know `error.TooOld`. `input.seat.Options.max_version`, `input.seat.reserve_ids`, `Seat.out_of_ids`, `Keyboard.version`, and in the tests' compositors
  `data_version` (now `no_clipboard`) and `layer_shell_version` are gone.
- **Removed: four functions no desktop app called.** `Rail.fractionAt` in the slider's model, `inClass` of a drawing that was read from SVG, `dbus.bus.releaseName` (a name on the bus goes with the app that
  had it), and `os.sync.Queue.popNewest`. An Android camera app used the last one: taking back what was pushed last is six lines under the queue's lock.
- **The graphics card can paint a window:** `.card = &zui.runner.card.way` in `zui.run`, for a large window that scrolls or moves much. Experimental; an app that doesn't ask
  for it carries none of it. It needs `zui-painter` running ([how](docs/concepts/gpu.md)); without it, with another card, or when something goes wrong, the processor paints
  the next picture as before. Tested on KWin, Mutter and ryo-cage with an NVIDIA card, not yet on AMD's or Intel's.
  For an app with a loop of its own: `Surface.lend`, `show` and `takeBack`, `Toplevel.show`, `surface.dmabuf`.
  **Migration** — for users of `zui.gpu`: a large picture crosses in tiles, so `Maker.make` may also say `.more`, and a painter and its apps have to be of the same version.
  For tests: `surface.testing.Compositor.card` is a card of its own now, `.{}` instead of `true`.
- **Fixed: while a list scrolled, single texts, boxes, pictures and sharp symbols in it hopped by a pixel against the page** and caught up a moment later, at most scales but 100% and 200%
  ([#4](https://github.com/fakelozic/zui/issues/4)). What lies exactly half way between two pixels now always goes the same way: to the right or down. At rest, things that lay there
  may be a pixel lower than before, so pictures an app keeps for its tests may differ.
- **At the end of a list the page around it moves**, with the next swipe, or with the wheel after half a second of rest; before, nothing moved. Never in the middle of a swipe. A list or a text field with
  nothing to scroll lets the page move at once ([how](docs/concepts/scrolling.md#sideways-and-areas-in-areas)).
  **Migration:** a list in something you draw over a page, and that doesn't belong to the page, says `.hands_on = false` in `Ui.scrollArea`. In `Ui.modal` and menus nothing is to do.
- **Painting a whole large window takes less time**, from 1600 × 900 device pixels on: a list at 4K 1.3 ms instead of 2.9, at 1080p 0.42 instead of 0.73; a page of cards with shadows at least 5 %
  less. In a window on KWin the app needs 37 % less processor time at 4K and 21 % less at 1080p, and the desktop no more. Smaller windows, small changes and the pixels are as before
  ([how](docs/concepts/drawing.md#pictures-of-the-whole-window)). Measured on Intel's 12th generation only. Simple pages were painted in strips for this; that is gone, as the new way is quicker.
- **Fixed: a list that came under the pointer while a page was scrolled took over the swipe**, and the page stopped halfway
  ([#6](https://github.com/fakelozic/zui/issues/6)). A swipe, or clicks of the wheel that follow each other, now stay with the area they began in. Half a second after
  all is at rest and the fingers are lifted, after a press, or when the pointer goes elsewhere, what lies under the pointer is next.
  For an app with a loop of its own: say `.fingers = true` in `ui.event.Scroll` when a touchpad did it (`wl_pointer.axis_source`).
- **New: text in several looks, with links, and lines in the middle or at the right.** `Ui.richText` takes pieces of a text, each with its own weight, size, colour or
  face, and breaks them into lines as one. A piece can be a link: it has hover, a hand for a pointer and the keyboard, also where it goes on in the next line
  ([how](docs/concepts/text.md#several-looks-and-links), [example](examples/about/main.zig)). `Ui.overLink` is for an app with a loop of its own. For what an app draws itself: `text.runs`.
  How links look is in `Theme.link`, and the line under them is where the font's maker put it (`Face.underline`).
  **Migration:** a `switch` over `ui.Role` or `theme.Fault.What` has to know `.link`.
- **Wrapped text in a flexible region takes about half the time**, 0.7 µs instead of 1.3 for two to three lines: the widest word is remembered too (`text.widestWord`), and what an answer
  is remembered under is worked out faster. Elsewhere it is a tenth faster.
- **More of how things look can be chosen.** In `Theme`: `border_width` for all edges, `symbol_line` and `symbol_gap`, `slider_glow`, `tab_line`, and `tip` for
  the corners and the space of tips. `DialogOptions.look`, `parts.toastWith`, and more in `SettingOptions`, `WindowBarOptions` and `window_buttons.Style`. All have the values that were
  written in before, so nothing looks different.
- **The shadow of something that moves costs 3 to 5 times less.** A menu that opens, cards that change places, a card that is dragged or grows to a page: the whole picture
  takes half to a third of the time (a menu at 200%: 0.65 ms, now 0.19; six cards: 1.63, now 0.54). A shadow at rest costs what it did. All soft shadows are
  nearer to the exact blur, at most 2.5 of 255 off in a black one (was up to 5), so pictures an app keeps for its tests may differ
  by a step ([how](docs/concepts/drawing.md#shadows)). On the graphics card they look the same and cost about what they did
  (a 4K window full of usual shadow: 0.42 ms, now 0.45), and the painter now counts what a large round one really costs it, so an app can't hold up the card with those.
- **What a large solid box hides isn't painted any more**, also when the box covers only a part of the window. A window with a side bar, a head and a page takes about half the time (0.47 ms at
  1920 × 1080, now 0.26), twenty cards with shadows a sixth less (0.72, now 0.60). The pixels are the same.
- **Two widgets with one name don't end an app any more.** It happened with what people have, such as two files called `notes.txt` in one list, and what wasn't saved was lost.
  In an app that is handed out (safe, fast, small) none of them can be used until only one is left, they are drawn as disabled, and the log hears of it once. In debug builds and tests it stays an
  error ([why none](docs/concepts/ui.md#ids-and-state)). The same goes for `Ui.animate` toward what isn't a number. In fast and small builds the second widget used to work by half: a second handle was held with
  the first, a second field showed a caret, and a click on a second button went to what lay behind it. **Migration** — an app with a loop of its own writes `Ui.takeMistake` to its log
  after each `endFrame`. A widget of your own goes on with the `id` of the state `Ui.claim` gives, and draws itself disabled when it is `shared`.
- **Dragging a window's edge costs an eighth of the work on KDE.** KWin sends a size for every report of the mouse, and zui painted each: 629 to 766 pictures a second on a
  screen of 60, a third to half of a processor core. Now it paints one for each picture of the screen (`pace_resize` is on). The edge may be one picture of the screen behind the hand.
  On GNOME nothing changes. **Migration** — `.pace_resize = false` paints each size at once, as before.
- Memory shared with the desktop keeps its size for good (`os.sys.sharedMemory` seals it), so no mistake of an app can end whoever reads it.
- **Fixed: while something was dragged, everything else that moved jerked.** At 144 Hz a row that made room stood still in 30 of 107 pictures. Very slow movement, under a 64th of
  a pixel a picture, hopped from pixel to pixel; it glides too now. **Migration** — `draw.Glide.mark` is told the time of the picture.
- **Fixed:** some shadows ended the app on a processor with AVX-512, when it was built for that one.
- **Fixed:** what rested at the end of a rail, or sprang there, stayed outside when the rail got shorter (`Track.keepWithin`). A list that gets shorter while it moves goes on to
  where it was going, if that is still there. **Migration** — `keepWithin` leaves alone only what `jump` or `stop` put somewhere; a track that is to rest outside needs one of them.
- **Fixed:** a toast that got new words while it went away began again from nothing. It comes back from where it is.
- **A page where little changes costs 2 to 6 % less for each picture, text that glides 9 % less, a picture in its own size 29 % less.** What changed between two pictures is found
  without sorting. A list whose order changed costs less too.
- **Less memory:** the buffers of a bus connection take only what is used (a tray's: 20 KB, were 18 MB, in a build with checks). A window that rests gives back its letters as well
  (`GlyphCache.rest`).
- Turning a spring round costs a fifth less: 0.14 µs, was 0.18. `Track.sample`, `value`, `state` and `crossing` take the track's address; a call is written as before.
- **Blur in icons is nearer to the real one** (at most 4 of 255 off, was up to 9) and takes a fifth to two fifths less time. It comes from the same place as the glow's.
- New: `os.utf8.first`, the first character of bytes that may not be UTF-8, such as a file's name.
- **What moves is smoother.** A picture is made for an even time now and not for the moment the app woke. On a real KWin at 60 Hz the steps were off by 1.4 ms for
  one in a hundred and by 4.9 at worst, now by 0.16 and 0.24; with the processor busy the worst was 14.3 and is 0.14. `zui.run` does it by itself. New for a loop of your own:
  `Surface.pictureTime` ([when a picture is for](docs/concepts/surfaces.md#when-a-picture-is-for)).
- **Motion for whole parts of an app:** `.opacity` of `Ui.column`, `row`, `flex` and `columnAt` fades everything in them. `motion.Tracks` and `Ui.animateAll` move a colour or a rectangle
  that may change its mind on the way. `motion.round` and `Ui.round` are for what comes round again. `.bezier` is a curve as CSS writes it. `examples/moves` shows them
  together, and how a page closes the way it opened, also by hand ([how](docs/concepts/motion.md#things-that-come-go-and-change-places)).
  **Migration** — a `switch` over every `motion.Curve` has one more, `.bezier`.
- **A window can stay open when it is to close:** `.may_close` in `zui.run` is asked first, for an app with something that isn't saved.
- **Fixed:** a dialog in a window narrower than about 72 pixels ended the app, with `error.BadLayout`. A size less than nothing, as `.fixed(-32)`, now counts as
  nothing; what isn't a number stays an error.
- **Fixed:** a press that came while another was still held (a release that got lost, or two mice) left a text field pulling its words along by itself, a picture after
  another and never at rest. What was held is told now that it is over, whatever it is. A field narrower than its own margins comes to rest too.
- **Fixed:** letters from other fonts stayed boxes until the app was started again when fontconfig took longer than 0.3 s once, as it does on a new computer
  or after fonts were installed. Its answer is taken now whenever it comes, without waiting for it, and the window draws itself again. New:
  `text.Others.again` and `renew`, for a finder of your own, and `Fonts.othersNumber`. And a list of fonts longer than 16 KB is cut where it was lost.
- **Fixed:** an icon file made to do harm could end the app (`url()` two hundred thousand times), hold it up for minutes, or take gigabytes. Everything that is gone through
  again is paid for again now (`src/icon/work.zig`), and such a file is refused. **Icons with soft shadows are painted faster**: a filter works on its own part of the
  picture and not on all of it.
  At 512 pixels Kiten's takes 0.6 s (4.2 before, and was then refused), KFind's 0.5 (2.8), htop's 0.06 (1.1); 5,280 of 5,288 real icons
  look the same to the last bit, the others differ where nobody sees it. **Migration** — `Outline.done` and `Cover.rows` may say `TooMuch` besides `OutOfMemory`.
- **Fixed:** `os.spawn.onPath` looks only in the folders of `$PATH` that are whole paths. With `.` in it, `fc-match` could have been a file in the folder the app was started from.
- **Fixed:** a pasted text longer than 4 KB left copies in memory that was given back, a password's too. They are wiped now.
- **Fixed:** a damaged PostScript font could make every letter slow, by saying megabytes about itself. It is refused.
- **A corner inside a corner has the same space all the way round.** A menu and its lit row, a segmented control and its choice, a control and its focus ring.
  New for your own: `draw.corner.inside` and `draw.corner.around`. Only for circles is the inner radius "the outer one less the gap", as it was here for
  every curve. For this, menus and dialogs are rounder (`Menu.radius` 18, was 11), and so are the track of a segmented control and the focus ring.
  **Migration** — a theme with another `exponent` than 5 wants a smaller `menu.radius`: 13 for 3.3, 11 for circles.
- **A menu's shadow is softer and wider** (`shadow_dy` 7, was 4; `shadow_blur` 22, was 14), one shadow as before. The window of a menu is 10 pixels larger on each side for it, and while it
  opens it is more to paint. A picture of an opening menu at 200% still takes less time than before, 0.29 ms and not 0.47, as shadows that move got cheaper.
- **The shadow of a box is used again for other sizes sooner**, from 3.3 sigmas inside its edge, was 5.7: a menu or a small card that grows needs fewer of its own.
- **More of the look is the app's:** `shadow_dy` and `shadow_blur` for buttons, `knob_shadow` for switches and sliders, `radius` and `exponent` for the window buttons'
  plate; the eye of a password field has the theme's corners. A slider with `slider_thumb` 0 is a bar that fills up (it drew nothing before), and its rail may be thicker than its thumb.
  `examples/own` is a control made by the app: [how](docs/concepts/controls.md#a-control-of-your-own).
- **Words that were measured are remembered.** How wide a text is and where its lines end is asked several times for every picture, mostly for the same
  words. A click costs half of what it did (405 to 193 thousand instructions), one changed label 219 to 113. A text of 12 bytes or more that was
  never there before costs about 20 ns more, and a list with more different texts than are remembered (some hundred) up to 3 % more. It needs 16 KB
  for the whole program.
- **The engine by itself:** [the engine and the UI part](docs/concepts/engine.md) says what the two halves of zui are, where they meet, and what each
  costs for a click or a scroll. `examples/poster` uses `draw` and `text` and nothing else. New: `tools/measure/halves.py`.
- **Fixed:** a picture made for its box could be stretched by one pixel, and was blurry then: where the box isn't a whole number of the screen's pixels, such as
  16 at 110 % or 17 at 125 %, in 20 to 50 of 100 places. `Ui.image` went round it; whoever drew with `List.image` or `Canvas.image` had it. Now the canvas puts it on whole pixels (`draw.Image.place`), and `Ui` has no rule of its own for it.
- **`draw.png.of`** makes a PNG file of what a canvas shows. **Migration** — `draw.golden.toRgba` is `draw.png.toRgba`: it was among the helpers for tests, and apps
  needed it. Followed by `png.encode`, both are now `draw.png.of`.
- Every buffer of a window begins at a memory page of its own, so giving memory back leaves nothing of it behind.
- **The first click after a resize is quick.** Where the compositor keeps the picture it shows (KWin), the first change after a new size painted
  the whole window again: 6.9 ms for full HD and 13 at 4K, now 0.1 and 0.2. The second picture is copied once nothing was drawn for a tenth
  of a second, in `Surface.check`.
- **Hidden windows give memory back.** Minimised or on another workspace for five seconds, a window keeps one picture instead of two on
  KWin: 9.6 MB instead of 17.4 for full HD, 33 instead of 65 at 4K. Back again, its first change is painted as small as it is. `Event.resting`
  says when to let go of more; `draw.Smaller.clear` and `draw.rest` (what drawing itself keeps) are new.
  **Migration** — a `switch` over every `surface.Event` has one more, `.resting`. `reclaim_hidden_ns = null` keeps everything, as before.
- **Inside, each thing has a file of its own.** `ui.zig` and `text/layout.zig` are split, and the layers have two circles of files left instead
  of five, both on purpose (docs/architecture.md). What an app calls is the same. **Migration** — only for names reached through a file:
  `zui.ui.ui.max_pending` is `zui.ui.types.max_pending`, and `zui.text.layout.Face` is `zui.text.Face` (so are `Fonts`, `Style` and `Pen`; `Chars` is `zui.text.chars.Chars`).
- **Large windows come in time at 120 Hz and more.** When a window is painted whole and that took too long, `zui.run` shares the next
  pictures between two or three threads, and goes back to one when it is quiet. See docs/concepts/drawing.md, "Several threads".
  New: `zui.runner.Sharing`, `Surface.beat`, `Output.refresh`, `os.Crew.ended`, `draw.replay_mod.giveBack`.
- **Fixed:** with helpers, large shapes and very long lists were slower than without (20 ms instead of 11, now 5). Partly redrawn large
  shapes are cheaper on one thread too.
- **Fixed:** words in Arabic, Hindi and such took a lock for every letter, and while a font was looked for, every other thread waited.
- **Fixed:** a thread zui starts itself could take the signal that asks the app to end, if it was started before `os.signals.block`.
  `os.signals.thread` starts one that never does. An `os.Crew` in a copy of the process made with `fork` no longer waits for ever, and
  its settings may be changed while helpers live. `log.setApp` and `log.start` take the log's lock.
- **Cards side by side:** `zui.parts.grid` and `zui.parts.card`, as many in a row as the window has room for, with the keyboard, and only
  those in sight are built. The bricks under it: `Ui.pressArea` is something the app draws that is pressed as a button is, `Ui.keyArea`
  has the arrow keys without being typed into, and `Ui.columnAt` is a column at a place of your own. See docs/concepts/cards.md and the
  `cards` example. **Migration** — a `switch` over every `ui.Role` has one more, `.keys`.
- **A text field with several lines:** `Ui.textArea`, for a note, a message or a comment. Long lines go on below, Enter begins a new one or
  sends, it grows as more is written and then scrolls. Under it: `text.Field.lines`, and `text.Breaks` says where text that is being written
  breaks. Undo in every text field keeps what changed instead of whole copies, so it goes back 200 steps and not 32. See
  docs/concepts/text-field.md and the `form` example. **Migration** — a `switch` over every `ui.event.Key` has two more, `.page_up` and
  `.page_down`, and `run.fieldKey` leaves those to the app.
- **A bar for the window**, for GNOME, which draws none, or to look the same everywhere: `.bar = zui.parts.windowBar` in `zui.run`. It
  moves the window, has the desktop's own menu, and its buttons are where the person has them in KDE or GNOME. The bricks under it:
  `Ui.window`, `Ui.askWindow`, `Ui.windowGrip`, `Ui.keepUsable`, and `WindowButtons.layout`. `run.Options.frame` says who draws the frame. See
  docs/concepts/surfaces.md and the `notes` example. **Migration** — `look.Follow.in` has a second argument, `false`, and a `switch` over
  `portal.Key` has one more, `.buttons`.
- **The middle button pastes** what was picked last in any app into a text field, and what is picked there can be pasted elsewhere.
  Never a password, and only where the person has it switched on. An app that draws its own text has `Clipboard.pick` and
  `Clipboard.pastePicked`, and `dbus.look.Look.middle_paste` is the desktop's switch. `run.Options.middle_paste` decides it for one app.
  **Migration** — a `switch` over what `Ui.takeClip` gives has two more, `.pick` and `.paste_picked`, and one over `portal.Key` has
  `.middle_paste`. `run.Wish.whole` is false until `middle_paste` is settled too.
- **Open and save with the desktop's own window.** `Ui.chooseFiles` opens KDE's, GNOME's or whichever there is, in front of the app's, and
  `Ui.chosenIn` has what was chosen. `run.FileWindow` does it for an app with its own loop. Under them: `dbus.choose`, and
  `surface.Toplevel.exportHandle`, a name for a window that other programs can use. Needs `xdg-desktop-portal`, which every desktop
  brings. See docs/concepts/open-and-save.md and the `album` example.
- **Dialogs, short messages, tabs and progress bars.** `zui.parts.dialog` asks over the whole window, `zui.parts.toast` says what was done
  and offers to undo it, `Ui.tabs` are the pages of a window and `Ui.progressBar` shows how far something is, or that nobody knows.
  The bricks under them are there for every app: `Ui.layer` lies over the window, `Ui.modal` has it to itself and gives the keyboard
  back, `Ui.focusOn` puts the keyboard on a widget, `Flex.surface` is the ground a box is drawn on, and `Ui.lines` wraps words in
  any style. `Theme.shade` is what lies over a window that waits for an answer. See docs/concepts/asking-and-telling.md and the `notes`
  example. **Migration** — a `switch` over every `ui.Role` has one more, `.progress`.
- **zui paints icons itself**, sharp at every size: `zui.icon.Icons` has 62 small symbols, shows an SVG the app brings, and finds icons in
  the theme of the desktop. No librsvg or cairo is needed. For this `Ui.image` shows a picture, `Ui.px` says how large to make one, and
  a button takes a `.symbol`. `draw.canvas.Image.ink` draws a picture in one colour. See [icons](docs/concepts/icons.md) and the `icons` example.
- **zui is building blocks, and only that.** [What zui is](docs/what-zui-is.md) says what goes in and what doesn't. For this:
  - **Ready parts have a box of their own**, `zui.parts`, made only from what every app can use. The dropdown and the settings row are
    there. **Migration** — `ui.dropdown(…)` is `zui.parts.dropdown(ui, …)`, and `ui.setting(…)` is `zui.parts.setting(ui, …)`. The thin
    lines between the rows come from the box around them: `ui.flex(.{ .w = .grow, .lines = true })`.
  - **New bricks for it:** `Flex.lines` draws thin lines between a box's children, and `Flex.pad_x` and `pad_y` pad two sides alone. A
    button can show other words than its name (`.shows`, `.room`, `.width`, `.role`, `.value`). `Ui.openMenu` takes `.{ .choice = rect }` for a
    menu that is as wide as its button and begins at the chosen row. A menu opened with the keyboard below something begins with a row
    lit. **Migration** — a `switch` over `ui.menu.At` has one more.
  - **Each layer can be taken alone:** `zui_dep.module("motion")`, `"draw"`, `"text"` and so on.
  - **The Glow look is gone from `zui.draw`.** It is the style of RyOS. **Migration** — take the module `look` from
    [ryokenstein](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look).
  - **No desktop of ours is named in the code.** `dbus.look.Follow.init` has a third argument, `.{}`; with `.own` it also reads the
    setting of a desktop that has colours of its own, and `Look.own` has them as plain numbers. **Migration** — `portal.Colors` is now
    `portal.Own` (what to ask) and `portal.Numbers` (the answer), and `os.sys.onRyos` is `os.sys.onDesktop("Ryokenstein")`. A desktop that
    draws the edges of its windows itself starts apps with `ZUI_EDGES=desktop`.
- Settings pages: `parts.setting` is a row with a name, a note and a control, and `parts.dropdown` a choice from a menu. See
  docs/concepts/settings-page.md and the `settings` example. `Ui.note` writes quieter words, a toggle can hide its label
  (`.show_label = false`), and `ButtonOptions.arrow` gives a button that opens a menu its arrow. `Theme` has `note` and `rule`.
  **Migration** — a `switch` over every `ui.Role` has one more, `.dropdown`.
- The oldest Linux zui promises to run on is 7.0, the one Ubuntu 26.04 came with. It was 6.0. Its tests pass on 7.0.2, and what
  was there for older ones is gone: `os.confine` needs Landlock's version 8 and then holds for every thread, and memory handed to the
  compositor can never be made a program. **Migration** — on Debian 13, take the newer kernel from its backports.
- A text field for passwords: `Ui.textField` with `.secret = .{}`. Dots, an eye to show the letters, no copying, a word about Caps
  Lock, and memory that never reaches the disk (`zui.Field.hide`, `os.secret`). See docs/concepts/text-field.md, "Passwords", and the
  `login` example. `ui.event.Mods` has `caps`.
- Apps look as the desktop does, also while they are open: `zui.run` follows dark or light, less motion and more contrast on KDE,
  GNOME, RyOS and others. `dbus.look.Follow`, for an app's own loop, now asks any desktop but KDE over the portal, and has `strong`.
  `portal.Appearance` has `still`. A KDE that names no colour in its file is asked over the portal too; `dbus.look.parse` returns
  a `Said`, whose `dark` is null then. **Migration** — an app that should stay dark says `.theme = &zui.ui.Theme.dark`, and one that
  always moves `.motion = true`. On GNOME and others `Follow` said dark on a light desktop; it says light now. A `switch` over every
  `portal.Key` has two more, `.still` and `.animations`.
- `Scroll.shift` keeps what is in sight where it is when rows come in above, and `motion.Track.shift` moves a track with what it
  is counted from. The `files` example shows a list whose rows change places, and how a click always gets the right one. See
  docs/concepts/scrolling.md, "Rows that change places".
- Arabic, Hebrew, Hindi and some 50 other scripts are written as they should be: letters join and change places, and Arabic and
  Hebrew run from right to left, with English words and numbers inside. Everything does it: labels, paragraphs, text
  fields with their caret and selection, `fit` and `wrap`. Apps need nothing but `fonts.others`. The system's HarfBuzz is opened when
  the first such word appears; English text costs what it did. See docs/concepts/text.md, "Arabic, Hebrew, Hindi and others".
- An accent on a letter that has no ready one in the font, as "ọ̀" in Yoruba, stands above it. It stood beside it.
- `text.Line` gives a line's glyphs where they are seen, `Style.direction` and `text.direction` say which way a line runs, and
  `text.caret.Marks` what to mark behind selected text. **Migration** — an app that draws the glyphs of a `text.Pen` itself uses
  `text.Line` instead (`line.start(fonts, style, words)`), takes the face of those with `Placed.other` above 0 from
  `line.pen.faceOf(p.other)`, no longer from `Others.face`, and lifts them by `Placed.y`. Several glyphs may now be of the same bytes.
- Menus and tips, each in a window of its own, so that they go past the edges of the app's window. `Ui.menuButton`,
  `Ui.contextMenu` and `Ui.tip` are all most apps need; `Ui.menuArea`, `openMenu`, `pickedIn` and `menuOpen` are for menus that
  depend on what is there. Rows have symbols, shortcuts and menus of their own; the pointer, the keys and first letters work.
  A menu grows out of its button or row, and is one shape with the menu it came from (`Theme.menu.join`), or two that touch.
  `Harness.pick` is for tests. `zui.run` shows them; an app with its own loop has `runner.Popups`. See docs/concepts/menus.md
  and the `menus` example. **Migration** — an app with a light theme of its own sets `Theme.menu.colors`, whose default is for a
  dark one. One that switches over every `ui.Role` or `Theme.Fault.What` has more of them: `.menu_area`, `.item` and `.menu_label`.
- `surface.Popup`: a small window that belongs to another (`xdg_popup`), placed by the compositor. See docs/concepts/surfaces.md.
- `ButtonOptions.at_press` lets a button act when it is pressed instead of when it is let go, and `held` shows it pressed.
- `List.circle`: a dot drawn exactly where it is, not on the nearest whole pixels. Dots around one point sit in each other's
  middle now. `Canvas.circle` does the same. See docs/concepts/drawing.md. **Migration** — an app that draws dots as a `box` with
  `circle_exponent` changes them to `List.circle`; round buttons stay boxes.
- Corners with any exponent are worked out many pixels at a time, not only those with 2, 4 and 5: a button with 3.3 that moves
  takes 5 µs instead of 16. A few edge pixels may differ by one step.
- The round corners of pictures and gradients too: a picture of 200 × 150 with corners of 11 takes 25 µs instead of 33.
- Letters the app's font doesn't have come from the desktop's fonts, with one line:
  `fonts.others = zui.text.desktop.others(environ)`. Chinese, Japanese, Korean, Thai, symbols and more are drawn instead of boxes,
  bold where the text is bold; `text.Others` takes fonts of the app's own. Without the line all is as before. See docs/concepts/text.md and the `names` example.
- Fonts with PostScript outlines (`.otf`, and `CFF2` ones with weights) work wherever a font does.
- `text.wrap`, and with it `Ui`'s labels, also breaks lines between Chinese and Japanese characters.
- **Migration** — `text.Placed` has one more field, `other`: an app that draws the glyphs of a `text.Pen` itself takes those above 0 from
  `Pen.faceOf(other)`. A font file may be 128 MB now, not 16.
- Drawing text is 1% faster.
- `Ui.textField` and `TextField`: one line people type in, with what they expect of one. Clicks, drags, double and triple clicks,
  Shift with a click, the clipboard, undo, and long text that moves along with the caret. `Ui.textFieldAt` puts one in a place of
  the app's, `Options.look` gives it other colours. `zui.run` brings the clipboard and shows a caret as the pointer with
  `.text = true`; an app with its own loop has `runner.FieldClipboard` and `Ui.overText` for that. `text.caret` says where the
  letters of a line are, and `Field.wordAt` which word a byte is in. See docs/concepts/text-field.md and the `form` example.
  **Migration** — an app that switches over every `ui.Event` or `ui.event.Key` has more of them: `.modifiers`, and
  `.select_all`, `.copy`, `.cut`, `.paste`, `.undo`, `.redo`. `run.translate` gives those too.
- `Ui.scrollArea`, `Ui.scrollBar` and `Scroll`: a list or a page scrolls the same way in every app. The wheel glides, the touchpad
  moves the content with the fingers and lets it roll on, and the bar is dragged. `Scroll.rows` says which rows of a long list
  are in sight. `Harness.wheel`, `swipe` and `lift` are for tests. See docs/concepts/scrolling.md and the `list` example.
  **Migration** — an app that switches over every `ui.Event` or `ui.Role` has one more: `.scroll`. One that hands `run.translate`
  a buffer of its own keeps it `run.max_events` long, which is one more.
- `Ui.slider`: a number between two ends, dragged along a rail or set with the arrows, Home and End. The app keeps the number;
  steps, the value in words and the width are options. `Harness.slider` and `Harness.slide` are for tests, `Node.value` and
  `Node.fraction` say where it is, and a theme has `slider_width`, `slider_rail` and `slider_thumb`. See
  docs/concepts/controls.md. **Migration** — an app that switches over every `ui.Role` has one more: `.slider`.
- The round corners of the blur behind a window are worked out about ten times faster while it is resized: 0.13 ms instead
  of 1.7 for corners of 13 at 150%, and far more for bigger ones. The region is the same.
- After `Clipboard.clear` there is nothing to paste at once; for a moment it still said that there was text.
- `text.Field` takes its own words back (`put`, `set` with a part of `text`). They could come out as garbage.
- A font file with several fonts in it says its name and its axes, and its first font takes a weight (`Fonts.addVariable`).
  Before it had neither.
- The program that looks for the emoji font is collected when it was too slow to be waited for.
- A list that loses 64 rows or more at once glides on; before it stood on whole pixels for one picture.
- A window one or a few pixels wide no longer claims that its cut corners are solid.
- `WindowButtons.at` and `reach` give null in a bar of 4 pixels or less, where a button had no or a negative height.
- A smallest window size above the largest no longer ends the app: the smallest counts (`Toplevel.setMinSize`, `setMaxSize`).
- `zig build painter` refuses to build without its checks in every part, not only in its own file. **Migration** — build it
  with `-Doptimize=safe`; `fast` is an error now.
- The `strips` example: a list that the desktop scrolls, for large windows. At 4K a step takes 2.3 ms of processor time instead
  of 11 to 13 in ryo-cage, and less memory. zui itself is as before. See docs/concepts/strips.md.
- `surface.testing.Compositor` knows subsurfaces: with `screens` it puts a window together from them, so that a test can
  compare every pixel.
- On a desktop that rounds every window and draws its edge itself (it says so with `ZUI_EDGES=desktop`), `surface.Chrome` cuts no
  corners and draws no outline: the two curves never quite met. **Migration** — none for apps that use `Chrome`. One that cuts its own corners asks
  `Display.frames`.
- `os.Environ.onDesktop`: whether the app runs on a desktop, by its name.
- `dbus.files.Share`: a key for files, so that an app in a sandbox can take them when they are copied or dragged. It may
  only read them, unless `Share.key` is told `.change`.
- A list or a knob held still past its end and then let go comes back (`Track.keepWithin`, `Ui.followWithin`). It stayed out
  there before.
- A tween that holds its value (`.hold`) lets the app sleep until its time is up, instead of building a frame every time the
  screen is ready.
- `draw.png.decodeUpTo` reads pictures up to a size and refuses larger ones before there is room for them. The small pictures
  in an emoji font go through it: a broken font could ask for half a gigabyte.
- `dbus.look.Follow` finishes its questions when the bus was busy at first, so that dark or light isn't late.
- Redrawing finds what changed with less work where many things change their order or scroll. The pictures are the same.
- A box's soft shadow is kept without its straight middle, so a window that is resized, by any side or corner, uses the
  same one all along (0.27 ms instead of 1.3 for a large one at 200%), and cards of many sizes share one. At most a pixel in
  a million is a 255th lighter or darker than before.
- PNG pictures are read a row at a time: about half the memory while one opens, and a fifth to a third less time for icons
  and pictures, up to four times as fast where the rows only repeat what is above them.
- A window keeps its memory while it is resized: a step of a large one (1800 × 1000) takes about 1 ms instead of 4 to 7. What
  it no longer needs goes back once the size stays.
- The first change after a window opened is as quick as the later ones, also where the desktop keeps the picture it shows
  (KDE: 11 ms before for a large window). For that the window takes its second buffer right after its first picture, not
  at the first change.
- `os.spawn` starts a program as fast from a large app as from a small one (100 MB: 0.06 ms, before 1.7), and the app
  isn't slowed down afterwards.
- Text in many sizes at 300% and more isn't made anew for every picture (`GlyphCache` keeps up to 4 MB, before 1).
- `os.sys.monoNs` and `wallNs` no longer enter the kernel.
- `zig build measure`: how long zui's own work takes, frame by frame, with a report to compare two versions. Also in a
  private Mutter, KWin and ryo-cage, RyOS's own window program; `examples/sandbox.sh` has ryo-cage too. An app carries
  nothing of it. See tools/measure/README.md.
- `dbus.look.Follow`: whether the desktop is dark or light and whether things may move, now and whenever it changes. See
  docs/concepts/dbus.md.
- `dbus.portal` can read a setting of a desktop's own (`portal.Own`). **Migration** — a `switch` over `Key`, or a `Changed` written out
  in full, has one more.
- `input.Clipboard` copies and pastes pictures: `Content.png` and `.jpeg`, and the same two in `clipboard.Kind`.
  **Migration** — a `switch` over all kinds needs them.
- Emoji from fonts of small pictures (`CBDT`) are drawn: `NotoColorEmoji.ttf`, which Arch, Debian and Ubuntu install. There
  every emoji was a box before. `draw.png.decode` reads pictures with a palette.
- Fonts in a collection (`.ttc`) are read: `Fonts.addFace`, `Font.initFace`. `text.desktop.load` uses them by itself: on
  Arch, where Inter is one, apps had Noto Sans instead of the desktop's font.
- `Ui.windowButtons`: minimize, maximize and close for an app with a title bar of its own, in the same place and of the same
  size in every app. Without a `Ui`: `ui.WindowButtons` and `ui.window_buttons.draw`.
- `os.spawn.openMore` lets a program that serves many others have as many files open as the system allows. What it starts
  gets the usual number back.
- `Theme.of(.{ .glass = chrome.glassy(&window) })` has the themes for a window that shows what is behind it, and the plain ones
  where that can't be: without blur, in an opaque window, or with more contrast. `Chrome.glassy` is false for an `xrgb8888`
  window now. `Canvas.clear` paints a see-through background solid there; before, a pale one came out grey.
- `Theme.faults` finds the words that can't be read and the controls that can't be found in a theme of your own. `Color.on` is
  what is seen of a see-through colour over another.
- `zui.UndoTree` keeps every step of an app's undo, also what was undone before something new was done: that stays as a
  branch. It goes to any state (`aim`), or through them by time (`inTime`). See docs/concepts/undo.md.
- **Migration** — `zui.android` is a package of its own, [zui-roid](https://github.com/fakelozic/zui-roid), so that zui
  can put Linux first. Depend on `zui_roid` and take three things from it: `module("zui_roid")` for what was
  `zui.android`, `module("zui")` for the zui it was built with, and `path("kotlin")` for what was
  `src/android/kotlin`. In the code, `zui.android.X` is now `@import("zui_roid").X`. Names, JNI symbols and
  `ZuiActivity` are the same.
- Fixed: in a `zui.UndoTree` over its limit, redo stopped short when `aim` had pointed it at a branch that was then
  forgotten. It leads along the branch the app was in last.
- `os.confine.lock` locks a process in for good: no files, no network, no new programs, and only the kernel calls it named
  (Landlock and seccomp). See docs/concepts/gpu.md.
- Experimental: `zui.gpu` paints a draw list on the graphics card, and `zig build painter` builds the locked process that does
  it for every app. See docs/gpu-plan.md.
- Everything is drawn better, and looks a little different without a change in your app:
  - Letters are fitted to the pixel grid, up to 72 device pixels an em: level strokes lie on whole pixels, and
    letters are as tall as in a browser on Linux (FreeType's light hinting). No width changes. `text.Grid`,
    `run.Options.grid`, `GlyphCache.Options.grid`; `.off` has them as before.
  - Edges are mixed a little by light, so light words on a dark window are no longer too thin. `draw.Tone`,
    `run.Options.tone`, `Canvas.tone`; `.plain` has them as before.
  - The edges of round corners, circles and lines cover what they really cover of each pixel, not half a pixel less the
    distance. They are smoother where they slant, and hairlines as light as they are thin.
  - Curves in letters and emoji are cut finer: big ones no longer show corners.
- `List.svg` draws an SVG's path data and `List.pen` a shape with curves from code, both cut for the size they are drawn
  at: no corners when an icon is big. `draw.Pen`, `draw.svgOk`. Paths of over 512 device pixels are drawn now.
  - Letters are counted in sixteenths of a pixel where their strokes overlap (Inter Variable does that a lot), and lines
    of a symbol that cross cover together what they really cover: no blots where they meet.
  - Round symbols are as clear as square ones: `PathStyle.sharp` puts a circle's four outermost points on whole pixels
    also when it is made of few pieces, and wherever its line begins.
  - Shadows meet their boxes without a seam or a dark rim, see-through boxes that move no longer show theirs along the
    edges, and `Shadow.spread` treats corners as CSS does. `Canvas.shadowOf`, `draw.canvas.Cast`.
- A page of cards with shadows that scrolls at a scale such as 133% paints them six times as fast: cards of one size share
  one. A panel's big shadow is kept at 150 and 200% too: 0.08 and 0.15 ms when it is painted again, not 0.6 and 1.
- `draw.replay_mod.blurRegion` cuts the blur to the clips around it, and like `surface.surface.rectsOf` (also
  `surface.rectsOf` now) returns `error.NoSpaceLeft` where it left rectangles out. **Migration**: put `try` before both.
  `Toplevel.setBlur` takes any number of rectangles; on KWin with a shadow margin it stopped at 256.
- `Chrome.blur` asks again when a request failed, when someone else cleared the region, on a new window, and when the
  compositor's blur comes back. `Chrome.glass` turns it off and on, `Chrome.glassy` says whether to paint see-through.
  A window fixed in one direction only still resizes in the other.
- Tab, Enter, Space and Escape reach widgets by what the key types, not by where it is: a Caps Lock swapped with Escape works.
- `text.Field` steps by word (Ctrl with an arrow, Backspace or Delete) as every language parts them: it stops at a no-break
  space, a dash, curly quotes and Chinese punctuation. Pasted control characters and line breaks of every kind become spaces.
- A drag ends (`pointer_cancel`) also when the window under it was destroyed.
- `os.sys.Path.from` and `join` refuse a path with a NUL in it, with `error.NameTooLong`: system calls stop reading there.
- `scripts/pins` lists projects that use zui from a folder too.
- `draw.dither.blurAlpha` follows sigma without steps: below 1.5 pixels every sigma gave the same blur, up to 238 of 255
  off. It takes any sigma, infinite too.
- Drawing takes less time and gives the same pictures: a page of text a third less, one with icons and boxes that move
  about half, round boxes 40 to 65%, new letters 20 to 50%. The corners kept from one frame to the next take 33 KB at
  most, not 221, and are kept for any radius up to 32 device pixels.
- The shadow of a box that moves or grows takes a third of the time, a big soft one a fifth: a frame of the motion example
  0.52 ms, not 0.93. `draw.canvas.erf` is gone, and with it a table of 16 KB in every program.
- What an opaque box or gradient hides isn't painted: a caret that blinks in a field no longer paints the page and the card
  under it first. `draw.covers`.
- A frame is built in a third to a half less time and compared with the last one in a fifth to a quarter less. **Migration** —
  `draw.list.hashCommand` takes a seed and returns the number, instead of feeding a `Wyhash`.
- **Migration** — `draw.canvas.coverage` is gone, and `Shape.solidSpan` counts from the edge, not from half a pixel in
  (pass 0 for 0.5). `Shape.near(x, y, 0).cover(0)` is a pixel's coverage.
- Edges from faint to sharp: `Border.on(fill, strength)` and `Border.lit`, one device pixel wide, by their contrast with
  the box they are on. `Border.over`, `Border.bottom`, `Border.hairline`. See docs/concepts/drawing.md.
- Sharp symbols: `PathStyle.sharp` puts a symbol's straight lines on whole pixels at every scale. `Canvas.symbol`.
- Pictures drawn smaller than they are have no jagged edges any more, and lose nothing thin. That takes longer: a
  12-megapixel photo 16 ms instead of 4. So `zui.run` keeps what came out, for pictures with an `id`, and copies it from
  the second redraw on (`draw.Smaller`, `ReplayOptions.smaller`). `draw.Fitted` makes each once, sharper, and keeps it:
  call `begin` before each build, and `trim` after drawing if you like; `draw.resize`.
- A line of more than 64 segments (a chart) is drawn in under a millisecond, not in 70 to 650.
- `draw.color.contrast` and `luminance`, which `ui.theme` still has too.
- A page whose widgets are all other ones, or come in another order, is built as fast as the same page again: 1.3 ms for
  5000 buttons, not 13.
- Fixed: an offer nobody asked for could take the clipboard's place, a drag refused by the app's own window ended as
  `dropped`, and a window resized while hidden answered with a frame of the old size.
- Fixed: the tray and the settings portal believe only the program that owns their name, from the first answer on.
- `draw.png.decode` checks each chunk's sum, their order, and the size against the bytes there are.
- Fixed: a D-Bus answer that doesn't fit leaves the caller with an error, not waiting; a call never gets two answers.
  A tray started again on a new connection forgets what it asked on the old one, so it goes online there.
- Fixed: a D-Bus call that had its answer and is then given another with `Call.reply` and `send` keeps the first: `send`
  says false. A handler that starts its answer and never sends it leaves the caller with an error, not waiting.
- Fixed: with `DBUS_SESSION_BUS_ADDRESS` set but empty, `Conn.connectSession` uses `$XDG_RUNTIME_DIR/bus`, as with it
  unset. It failed with `NoBus`; only `Address.session` had been put right.
- Fixed: an app's own Wayland XML files may quote with `'` (`protocols` in build.zig).
- Fixed: a D-Bus answer too big for the app's own read buffer comes out as an error, `dbus.conn.too_big`. It was dropped,
  and what waited for it waited for ever.
- Fixed: a view that leaves out `ui.dragged` for one build, while something waits, is told by a `.cancel` that the drag
  is over. It heard no more of it.
- Fixed: letters and emoji that can't be drawn, being too big or broken, are tried once, not again each frame. With
  `helpers`, `draw.replay` did the whole repaint twice because of one. `GlyphCache.find` gives an empty glyph for them.
- Fixed: a colour font whose pictures run in circles took ten times the time a picture may take: 160 ms, now 1.
- Fixed: a screen pulled out without a word to its windows (older compositors) no longer decides their scale, and
  neither does the next one with its number.
- Fixed: a line with points that are no numbers, begun 16 million pixels left of the canvas, stopped the app.
- Fixed on Android: when an app's activity is made again before the old one is gone, each hears its own insets, theme and
  back, and the old one's thread ends before the new one starts: both used the app's one state.
- Fixed: a file whose name is longer than 234 bytes can be saved (`os.private_file`).
- Fixed: a big symbol with `sharp` lost its fill a little sooner than a soft one.
- Fixed: Ctrl+Right stays no longer in front of a sign that joins what follows it (Arabic's number sign).
- Fixed: an older copy of the app's own, offered again by a clipboard manager, is pasted as it was, not as the newest one.
- Fixed: a window frame left out because the size changed sends no window geometry, and a size the app picked doesn't
  count as shown by it.
- Fixed on Android: closing the app no longer waits for ever when its own thread has ended before.
- Fixed: the logger shows control characters above U+007F and broken bytes as "?" too, and a line break inside a message
  can't pass for a line of its own.
- Fixed: `Field.set` stopped the app when given a file's name that isn't UTF-8; such a byte is now one letter, as
  it is drawn. Undoing Backspace no longer leaves the letter selected, so typing goes on after it.
- Fixed: accents drawn as a glyph of their own were cut off, in many fonts entirely (Noto Sans, Hack). A glyph's
  box is now its outline's, so very big letters are drawn too: Inter's widest up to about 900 device pixels an em.
- Fixed: in a `flex`, words with room to spare could end in "…" or wrap, with some fonts, sizes and pads.
- Fixed: an emoji font may move a picture's part out of the picture; drawing it stopped the app.
- Fixed: an app that paused for 2 s while reading a big copy of ours got a part of it that looked whole. It may now
  take as long as it likes. A copy the compositor ignored no longer hides what other apps copy.
- **Migration** — `Clipboard.deadline` is gone, since nothing waits for a time: delete
  `loop.wakeAt(clipboard.deadline())`. `step` stays.
- Fixed on Android: the app should start on Android 12 again, and gets back there; a palm no longer cancels the
  finger beside it; `zui.android.host()` works in `pause` and `back`; a view that waits for a time no longer
  keeps a core busy; "Remove animations" is noticed when the app comes back.
- Fixed: a bold or semibold variable font from the desktop is used; zui fell back to its own Inter.
- Fixed: a frame drawn before a resize or a new scale, and shown after it, no longer counts as the answer: it isn't
  shown, and the next frame has the new size. On a lock screen it could end the connection. `zui.run` never did it.
- Fixed: `Lock.init` checks its options before it asks for the lock, and a lock that fails after that can still be
  unlocked. An output whose surface can't be made stays blank instead of failing the whole lock.
- Fixed: a window title with a NUL byte in it (from a song's tags, say) made the compositor end the connection. A string
  sent to it now stops there.
- Fixed: the logger ended the app when stderr's reader had gone. A warning the log file can't take now goes to stderr,
  and the log's folder is made again if it was deleted.
- Fixed: two sandboxed copies of an app, each with the same process id, could mix up a file both were saving.
- Fixed in the tray: a bus name that is refused is replaced by the connection's own; a new title reaches a tooltip that
  shows it.
- D-Bus: `Pending.takeFrom` takes an answer only from the program that was asked. dbus-daemon passes on forged ones.
  Skipping a large value of a complicated type is some thirty times faster.
- Fixed: when several widgets go in one build, focus goes to the one after them, not further down.
- Fixed: a maximized or full-screen window takes the size it is given, whatever its least and most are. `animate(true)`
  on a surface without frame callbacks no longer draws without end.
- Fixed: what the compositor said before it hung up is kept (`problemText`) when the app was sending, and when it is
  long.
- Search folds the capitals of Ukrainian, Kazakh, Azerbaijani, Armenian and Maltese, and wide and no-break blanks
  part words. A paste cut for length ends with a whole letter, and a step by word never stops inside one.
- D-Bus: a property can be asked for without naming its interface, a method that fails after starting its answer
  answers with the error, and an empty `DBUS_SESSION_BUS_ADDRESS` counts as unset. The tray says when its menu comes or
  goes.
- The logger shows control characters as "?" on stderr, so a file's name can't drive the terminal.
- Fixed on Android: pausing and closing get through when the app is far behind, and a frame that the window refused is
  drawn again.
- [Search by name](docs/concepts/find.md): `zui.find.Question` finds "Wi-Fi" for "wifi" and "São Paulo" for
  "sao paulo", takes the words in any order, and forgives small mistakes when asked. `zui.Field` is the line
  people type in: whole letters, selection, paste and undo. `zui.runner.fieldKey` gives it keys.
- [Scrolling](docs/concepts/drawing.md#scrolling) a page of text takes about half the time: pixels
  that only go up or down are moved, not drawn again. `zui.run` does it. In a window of your own, call
  `surface.damageChange(&out.change, chrome.edges(&window))` instead of `damageRegion`, and scroll by
  whole device pixels.
- **Migration** — `draw.BufferAge.frame` takes, and `take` returns, a `draw.Todo`: a move, then what
  to redraw. If you use it yourself with `Damage.compute`, pass `&.{ .redraw = changed }` and read
  `todo.redraw`. `shm.Pool.needs` is now `record` and `ready`.
- [Gradients show no stripes](docs/concepts/drawing.md#gradients): each pixel's rounding follows a
  fixed 8 × 8 pattern. Every pixel is within one step (of 255) of what it was, so an app's own
  reference pictures may need updating. The strong and see-through ones take a third of the time.
- [What moves glides](docs/concepts/drawing.md#gliding): while something animates, text and round
  boxes are drawn between pixels instead of jumping from one to the next, and are sharp again when
  they stop. `Ui` finds them by itself (`draw.Glide`). `ui.Options.glide = false` turns it off, and
  so does the test harness's option of that name.
- A frame in which little changes takes 12 to 27% less time in our apps: finding what changed takes less than
  half as long, and replay works out once where each command lands.
- **Migration** — `draw.list.Box` and `draw.list.Text` have a new field `moving`; an app that calls
  `Ui.endFrame` leaves it alone. `draw.list.hashValue` is gone; `hashCommand` stays.
- [Colour emoji](docs/concepts/text.md#emoji): `fonts.emoji = text.desktop.emoji(environ);` draws them
  from the desktop's font, with skin tones, families, flags and keycaps, in every call that measures
  or draws text. It needs a font with `COLR` pictures, as Fedora's Noto is. Text without emoji is as it
  was. `text.Pen` gives one glyph for a whole emoji (`Placed.emoji`).
- Drawing is faster, with the same pixels. On an i5-12400F at 2560 × 1440, a full repaint of cards
  and text went from 5.2 to 2.6 ms, and from 12.3 to 2.7 at 4/3 scale; a scaled picture takes a
  tenth of the time, and 200 lines of text a sixth. Building a view is 3 to 12 times faster: what
  a font file was asked before is remembered. See [Speed](docs/concepts/drawing.md#speed).
- `draw.replay` can share a large repaint between up to three threads: `.helpers = .of(&crew)`
  with an `os.Crew`. `zui.run` does it when pictures come too late
  ([how](docs/concepts/drawing.md#several-threads)). A
  `draw.TextRenderer` of your own joins in by adding `drawKnown`; without it nothing changes.
- [`text.desktop.load`](docs/concepts/text.md#the-desktops-own-fonts) keeps fontconfig's answers
  in `~/.cache/zui/fonts`: 0.2 ms instead of 9 at every start after the first. New fonts and
  changed settings are noticed.
- `input.Options.keymap = .on_focus` reads the keyboard layout when a window of ours gets the
  keyboard, not before its first picture: 0.6 ms sooner on screen. `zui.run` does.
- `os.signal_stack_size` for an app's `std_options` saves 128 to 256 KB in every thread of a
  release build, and `os.crew.releaseStack` gives back what a stack no longer uses: by itself at a
  window's first picture, some 100 KB. See [Threads](docs/concepts/memory.md#threads).
- `os.private_file.replaceQuick` replaces a file without waiting for the disk, for one that can be
  made again.
- [`Clipboard.takeIncoming`](docs/concepts/input.md#files-and-text-dragged-in) takes files and text
  that other apps drag in: `readIncoming` reads them while they are over the window,
  `acceptIncoming` says whether they are taken there, and `finishIncoming` ends it. An app that
  doesn't ask still turns everything down. `input.testing.Compositor.dragIn` scripts it.
- [`Clipboard.drag`](docs/concepts/input.md#dragging-files-and-text-into-other-apps) drags files and
  text into other apps: the compositor carries them, and `takeDrag` says where they are over the
  app's own windows and how it ended. `Content.transfer` is for apps in a sandbox.
- `dbus.Conn.sendFiles` sends open files with a message, on a connection that asked for it
  (`Conn.files`).
- **Migration** — `input.clipboard.Kind` has a new value, `transfer`: a `switch` over all of them
  needs it.
- [`input.Clipboard`](docs/concepts/input.md#the-clipboard) copies and pastes text and files, and
  never holds up a frame: a paste is a `Reading` the loop carries on with, and what another app
  reads from us goes out as fast as it takes it. It marks and reads cut files as KDE and GNOME
  do. `input.testing.Compositor` scripts the other app.
- [`surface.Chrome`](docs/concepts/surfaces.md#a-window-without-a-title-bar) is the frame of a
  window without a title bar: round corners, blur and opaque regions that follow them, an
  outline, and edges that resize. `input.Shape.forEdge` gives the cursor over an edge, and
  `draw.corner` measures how a round box sits in the window's corner.
- [`text.desktop.load`](docs/concepts/text.md#the-desktops-own-fonts) takes the fonts the person
  chose for their desktop (KDE's settings, else fontconfig's), within a time limit.
  `text.system.mono` lists the usual monospace files.
- `scripts/pins DIR...` lists the zui commit each app is pinned to, and fails when they differ.
- **Migration** — Three public names that nothing used are gone: `surface.layer.max_catch_rects`
  (never enforced), `draw.List.capacityBytes` and `os.signals.defaultChildSignal`. A program
  that waits for its children and may be started with SIGCHLD ignored sets that signal back to
  its default itself.
- Snapping is exact at every scale the fractional-scale protocol can send. At 7/6 (140/120,
  1.1666666 as a float) and 47 other scales between 0.5× and 4×, a window's snapped box came out
  one device pixel short of its buffer at some sizes (603×405 at 7/6), leaving an uncut last row
  or column and the outline a pixel in. `Scale.device` works on the 120ths in 64 bits;
  `Scale.snap`, `line`, `Rect.snap`, `snapped`, `cover`, text baselines and the UI's clip checks
  all go through it. `Scale.fromDevice` turns whole device pixels back into logical ones.
- `zui.android` (now [zui-roid](https://github.com/fakelozic/zui-roid)) runs a zui app as an
  Android app (Android 12+). `exportActivity` builds the
  library behind `ZuiActivity`, a NativeActivity with a small Kotlin host in
  `src/android/kotlin/`. It draws on the CPU, presents through SurfaceControl on Android 16+,
  aims each frame at Android's frame timelines, and passes touches, insets, the back gesture and
  haptics. A new finger releases the one before it, so rolled taps all count.
- `draw.dither` adds ordered-dither light effects: a press burst, a glow around a label and a
  clearing wipe.
- `text.ink` gives the box a string's glyph outlines cover, to centre symbols by what shows.
- `motion.rubber` and `motion.unrubber` let a drag go past an end against growing resistance.
- `Ui.refresh` builds again next frame after app state changes outside the UI's own input.
- Round shapes draw about 3× faster: `Canvas.box` works out one quarter and mirrors it. Strokes
  work out each segment once, not per pixel; one-colour gradient rows fill as one span; the
  press burst draws by rows. Pixels are unchanged. A full redraw of a 1600×1000 calculator
  window in the Dot look went from 1.8 to 0.75 ms at 1× and from 6.2 to 3.3 ms at 2×.
- After `resizeTo`, a configure that Mutter or KWin sent before seeing the new size no longer
  sets the old size back.
- `Rect.snapped` gives where a box drawn at a rectangle shows, its edges on whole device
  pixels, in logical pixels. Centre labels on it: a 48 px circle at x = 219.5 shows from 220,
  and text centred on the unsnapped middle sat half a pixel off at 1×.
- `testing.Harness.resize` gives a headless window a new size, as a compositor does. Use it to
  test an app that resizes its own window; the next frame is built at the new size and drawn
  whole.
- [Toggles and segmented controls](docs/concepts/controls.md) work in both layouts.
  Use `Ui.toggle` or `Ui.toggleWith` for a boolean and `Ui.segmented` for a choice.
  The app owns each value. See `examples/controls` for keyboard and pointer input.
- **Migration** — Exhaustive switches on `ui.Role` must also handle `.toggle`,
  `.segmented` and `.segment`. Custom themes can set `track` and `thumb` to
  override the dark defaults.
- `text.measure` now lets the compiler skip unused glyph positions while measuring width.
- [Flexible layout](docs/concepts/layout.md) shares space between rows, columns and
  stacks. Use `Ui.flex` to start a region, `Ui.paragraph` for wrapping text and
  `Ui.custom` to paint into the assigned rectangle. See `examples/layout`.
- Pointer presses respect the clips used for drawing. A drag that starts inside a
  clip still follows the pointer outside it. Tab skips fully clipped controls.
  A failed frame preserves hit areas, focus and held presses from the last
  successful frame without repeating actions.
- **Migration** — Exhaustive switches on `ui.Error` must handle `error.BadLayout`.
  Inside a flexible region call immediate placement and input helpers from
  `Ui.custom` after the region has determined its geometry.
- The scripted Wayland compositor now reads the correct pixels after a resize
  when the client reuses a shared-memory pool ID.

### Until 13 December 2026

This has the 25 fixes from the review of v0.0.1. The new `zui.version`
constant gives the package version linked into an app.

#### Text layout and rendering

- `text.wrap` avoids rescanning the remaining paragraph for every line when a combining
  accent or a zero-width space leaves the pen in place. A font or spacing setting that can
  move the pen backwards still uses the conservative path.
- `text.fit` and `text.wrap` keep grapheme clusters together. The 256-byte limit on a formatted
  `Ui.label` also respects these boundaries. Use `text.graphemePrefix` for a byte limit of your own.
- Common decomposed accents use the combined glyph when the font supplies it. Selectors and
  joiners no longer produce missing-glyph boxes. This can change widths and line breaks.
  See [Text](docs/concepts/text.md) for the limits of the built-in renderer.
- Labels, headings and buttons reuse the width they measured for layout. Custom widgets can use
  `text.render.addMeasured` with the result of `text.measure` from the same font instance, style
  and text. Clipped lines still use the usual ellipsis and kerning rules.
- The Zig package now includes [third-party notices](THIRD_PARTY.md), with the Unicode data notice.

#### Typing (opt-in)

`zui.run` handles keys by position unless you enable typing. The lower-level `input.Seat`
continues to load libxkbcommon for keyboard layouts by default. Both APIs leave Compose
tables unloaded until requested.

- `input.Options.compose` (`.of(environ)` for the person's locale, or `.named("C")`) turns on dead
  keys and Compose. Typed text then comes as an `input.Commit` from `Seat.takeCommit`, after every
  `handle` and every `repeat`, and `KeyEvent.text()` is always empty, so nothing is typed twice.
  `Keyboard.composeWhy` says in a few words why Compose is off. Also `input.compose` and
  `input.typing`. See [Input](docs/concepts/input.md#typed-text-dead-keys-and-compose).
- `Ui.textTarget(key, rect)` makes a field the app draws itself: a press or Tab focuses it, and
  `Ui.typed` hands out its text and editing keys (Backspace, Delete, arrows, Home, End, Enter,
  Escape) once each, in the order they came and in order with clicks. `Ui.inputText` takes what the
  platform committed. The queue is bounded (`ui.typing.Queue`: 64 items, 4 kB of text) and
  allocates nothing; what doesn't fit is dropped and `inputText` says so. Also `ui.TextTarget`,
  `ui.Typed`, `ui.typing`, `Harness.textTarget` and `Harness.typeText`.
- `zui.run`: `Options.text = true` loads libxkbcommon for the person's layout, Compose and dead keys,
  and passes commits to `Ui.inputText` right after the key that typed them. `Options.compose` picks
  whose sequences (the environment's locale in `run`, "C" in `runOn`). `runner.stampMs` times a
  commit as `stamp` times an event.

#### Wayland

- A surface has at most one frame callback out. A configure answered before the callback came keeps
  the one still out instead of asking for another (KWin, Mutter and wlroots answer them all together
  at their next repaint anyway). Asking for a new one each time cost one of the connection's 512 ids
  per frame: virtual KWin, which answers none and sends a configure for every pointer event of a
  resize, ran zui out of ids (`error.TooManyObjects`) within a second.
- `surface.Options.pace_resize` (experimental, off by default: sizes of an interactive resize wait for the frame callback, one
  frame per refresh) and `reclaim_hidden_ns` (a window hidden that long gives back its spare buffers' memory; on by default
  now, see above). `zui.run` passes both on from its own `Options`. Also `Surface.waiting`, `Surface.setSuspended`, `shm.Pool.reclaim` and
  `Pool.reclaimable`. See [Surfaces](docs/concepts/surfaces.md#interactive-resizing).

#### Breaking

- `ui.Ui` hands out clicks in the order they came, one per build across all widgets. It used to count
  them per widget, so "Years, Days" between two frames could arrive as "Days, Years". `ui.ui.max_pending`
  is now how many clicks can wait (32), not how many widgets. A widget of your own that calls `claim`
  must ask `clicked` in the same build, as `button` does. A click nobody asks for is dropped.
  Clicks and drag updates keep their arrival order, including when timestamps match. The runner
  and replay use `Ui.buildLimit()` to process a burst of queued input before presenting.
- Update exhaustive switches for the new members of `ui.Error` (`BadMotion`), `ui.Role`
  (`handle` and `text`) and `ui.event.Key` (`backspace`, `delete`, `left`, `right`, `up`, `down`,
  `home` and `end`). If you construct `ui.Output` directly, set its new `next` field.
- An app with its own loop must call `surface.check(now)` before it passes `surface.deadline()` to
  `Loop.wakeAt`, on every pass. The deadline stays in the past until `check` has run, so a loop that
  only wakes for it spins a core once a window is hidden. `zui.run` always did;
  `examples/hello` didn't, and does now.
- `ui.anim.Anim.set` with a duration of 0 ends a fade that is already on its way to the same value. It
  left it running, so turning on reduced motion half way didn't take hold.
- `ui.testing.Harness.settle` also waits for the times a view asked for, and gives up after 500 frames, not
  100. Input sent through the harness carries its fake clock's time.

- `Toplevel.setGeometry` is gone. A window drawn with room for its shadow gives it as a margin
  instead: `Options.margin` or `Toplevel.setMargin(.all(20))` (a `surface.Margin`). The
  compositor's sizes are the window's, as xdg-shell says, and the surface grows by the margin
  while the window floats; maximized, tiled or fullscreen, it has none. `windowSize`,
  `marginNow` and `windowRect` say which is which. Before, a margin made the window smaller by
  its width, and min/max sizes held the shadow too. A window that started maximized floats at
  its starting size when restored, as in GTK4.
- `surface.Options.buffers` must be 2 or more (`error.BadSize`): KWin holds a committed buffer
  until the next commit, so one buffer froze a window on every other frame.
- `os.sync.Bell.wait` returns `sys.Error!void`: `try bell.wait()`. It waits again after a caught
  signal, and fails on a closed bell.
- `text.Fit` has `dots` (a "…" follows) and `total` (the width with it). When even "…" doesn't
  fit, nothing is drawn: `cut` is true, `dots` false and `text` empty. Code that builds a `Fit`
  itself must give both.

#### Added

- `zig build bench-canvas -Doptimize=safe` times clears, full redraws and small updates
  at 1080p and 4K. Opaque fills use the target's vector width. Large redraws of boxes and
  gradients can finish in strips, and partial redraws reuse cached shadow masks.
- **`zui.motion`: animation as maths**, a layer of its own that imports nothing. `Track` is one animated
  number: a spring that turns round half way with its place and speed (`to`, `throwTo`), a fling
  (`fling`, `keepWithin`, which turns it round at the exact moment it passes an end), a `tween`. Also
  `Part`, `Timeline` and `Keyframes`, `Clock` (pause, seek, rate), `mix`, `Transform` and `Pose`, and
  `Grip` for the speed of a drag. Values depend only on the last edit and the time asked for, so every
  frame rate gives the same motion. The spring maths and `Grip` come from Tempo. See
  [docs/concepts/motion.md](docs/concepts/motion.md).
- **Motion in a view:** `Ui.animate`, `follow`, `followWithin`, `progress`, `show`, `request`, `time` and
  `eventTime`; `Ui.handle` and `dragged` for dragging; `Ui.setMotion` to reduce motion at any time;
  `Ui.inputAt` for events with their time; `needsFrameAt` and `deadline` for an app with its own loop.
  `zui.run` uses all of it: it wakes at the time a view asked for, builds nothing while the compositor
  isn't ready, and times events with `runner.stamp`.
- **`ui.testing.Replay`:** a script of timed events played at any frame rate, with missed frames if you
  like, to an exact instant, and a JSON trace of every event, frame, track and damaged rectangle.
  `Harness.png` and `Harness.handle`.
- `examples/motion`, with `zig build motion-replay -- --script reversal --at 73 --png FILE --trace -`, and
  `examples/curves`, which draws motion with a terminal's characters and no `Ui`.
- `docs/api/*.json`: every public name of `motion`, `ui` and `run` as data (`zig build api`), checked against
  the compiler (`zig build api-check`).
- `evals/motion`: three small tasks for someone new to the API, with checks that say what is wrong
  (`zig build eval-motion`).
- `zig build bench-motion` (headless) and `zig build bench-motion-live` (a private KWin, then Mutter at 144 Hz).
- `ui.button.widthOf`: how wide a button will be.
- **The first widgets, and `zui.run`** (phase 3a begins). `zui.ui` is the immediate-mode core:
  `Ui` with frames, input, focus (Tab, Shift+Tab, a focus-visible ring), ids with `.key` and
  `scope`, one-pass `column` and `row`, automatic damage, and fades. `ui.button` comes in
  `.primary`, `.normal` and `.plain`, with hover, press, disabled, mouse and keyboard activation
  (Enter, Space) and cancelling (drag off, Escape). Also `heading` and `label`, `Theme.dark` and
  `Theme.light` (contrast tested), and the embedded Inter fonts. `zui.ui.testing.Harness` runs a
  view headless with goldens. `zui.run(init, State, &state, .{ .view = view, ... })` opens a
  Wayland window for it. `examples/counter` is PLAN.md §4.2's app; see
  [docs/concepts/ui.md](docs/concepts/ui.md).
- **Variable fonts.** `text.Fonts.addVariable(bytes, &.{ .wght(437), .opsz(28) })` makes a face
  from any point of a TrueType variable font: real outlines, advances and kerning, at weights
  between the named ones too. `Fonts.vary` moves a face, `text.axes` lists what a font offers, and
  any number of instances share the same bytes. Opt-in: static fonts work and look as before. See
  [docs/concepts/text.md](docs/concepts/text.md#variable-fonts).
- `ui.fonts.inter_variable`: Inter Variable, in the program only when you name it.
- `examples/typography`: a specimen with buttons for weight and optical size, and
  `zig build bench-typography -Doptimize=safe`, which measures variable fonts headless.
- `zui.run` borrows `Options.fonts` (it copied them), so a view can `vary` its own faces. Keep the
  fonts as long as the window. `ui.testing.Harness` borrows its `fonts` too.
- `ui.feel` (`Feel`, `Holds`, `Reaction`, `Timing`) and `ui.button.shade`: the button's behaviour,
  timing and colours without a `Ui`, for an app with its own renderer. `Ui.button` uses them too,
  and looks and behaves as before. `Ui.holds()` gives a widget built outside zui the same.
  See [docs/concepts/ui.md](docs/concepts/ui.md#a-button-in-your-own-renderer).
- `zig build bench-counter -Doptimize=safe` measures callback intervals and update
  times on a private 144 Hz Mutter display.
- The CPU canvas reuses soft shadow masks and rounded corner distances. Gentle gradients fill
  runs of identical pixels together. An opaque rectangular gradient at the start of a frame
  can replace the background clear. Set `Canvas.cache` to `null` to disable the shared cache
  or point it at a private `draw.canvas.PaintCache`.
- `surface.Margin`, `Toplevel.setMargin`, `windowSize`, `marginNow`, `windowRect`;
  `Surface.resize`, `Surface.sendScale`, `Surface.saysScale`.
- `input.Button.x` and `y`: where the press was. A press and a move in one frame no longer
  report the press at the moved-to place.
- `dbus.Tray.resend` and `Tray.behind`: a full send queue no longer loses a registration or a
  change; `handle` resends them, or call `resend` once the queue drains. `Tray.online` is false
  until the registration has gone out.
- `dbus.tray.pixmap_reserve`: icons too big for the reply are left out, and GetAll still answers.
- `dbus.conn.Address.List`; `connectSession` tries each address in a `;` list in turn, as the
  D-Bus spec says.
- `dbus.bus.Pending(...).clear`: forget every call in flight.
- `wl.Conn.roundtrip_limit_ns` (5 s).
- `os.log.setApp`: the app's name on stderr for lines before `log.start`.
- `os.sync.Counter.reached`; `text.Pen.kern`; `text.GlyphCache.Options.max_slots`.

#### Fixed

- A drag now reaches the release point even if the final coordinates arrive only on button up.
  Repeating the last position no longer changes the speed of a fling.
- `examples/hello` no longer spins a core while its window is hidden (its frame callbacks withheld):
  it calls `surface.check` before it wakes for `surface.deadline`.
- A button made exactly as wide as its label could cut it ("Res…" for "Reset") when the label's
  width wasn't a round number. Static Inter at whole sizes never did.
- Damage: two unchanged elements that swap paint order now damage where they overlap. Raising
  a panel without moving it left the old order on screen.
- Damage: a `Region` keeps 64 rectangles, and past that merges the closest pair. 64 small
  changes over a 2880×1800 frame redrew 87% of it (20.9 ms); now 40,724 px (0.82 ms).
- Buffer age: a frame given up on before `present` no longer counts as shown, so its buffer
  catches up next time.
- `shm.Pool.resize` leaves no pool on the connection when it fails.
- Without `wl_compositor` v6, the whole scale follows the outputs the surface is on (their
  largest scale), as the protocol intends. Layer surfaces track their outputs too, and the
  catcher draws at its scale.
- An output past the most tracked is taken on once a tracked one goes.
- `WAYLAND_SOCKET` is taken once per process even when threads connect at once (it was a race).
- Portal: a late reply from a portal that has restarted can't undo the new one's values, and a
  key the new portal lacks goes back to its default.
- Tray: `GetGroupProperties` answers every id asked for (it stopped at 64).
- `wl.Conn.roundtrip` runs out of time even while the compositor never stops sending, and
  forgets its sync then, so a late answer is dropped.
- `log`: an echo thread that can't start leaves no eventfd open, and is tried 3 times at most.
- `Counter` compares as tickets do, so a waiter whose target is near the top of the 32-bit
  count wakes once it wraps.
- `text.fit` measures the "…" kerned against the character before it, as it is drawn.
- The glyph cache's slot table grows (to 16,384 by default) instead of emptying at 768 glyphs:
  960 glyphs took 4.2 ms a pass, every one a miss; now 3 µs. Glyphs are drawn at their key's
  size, so close sizes look the same whichever came first.

- Shortcuts: where Greek, Hebrew or Bulgarian have punctuation on a letter key, it is that letter
  (Ctrl+Q did nothing on Greek). With a US layout as well, AltGr+L typing "ł" was taken for L, the
  arrows Neo has on letter keys for those letters, and Turkish "ı" for I. `KeyEvent.label` and
  `Xkb.label` now give Enter, Esc, arrows and the keypad their own keysym, not 0.
- `log` hides the home folder wherever its name ends (`'/home/someone'`, `/home/someone: ...`),
  not only before a "/" or at the end of the line.

#### Docs

- One tray per D-Bus connection; serve the tray and the app's own objects with one `Server`
  (docs/porting.md).
- porting.md: moving an app that draws on the GPU, from moving tape: `zui.os`, the keyboard parts
  with libwayland, and zui's protocol files in your own generator.
- getting-started no longer claims Hyprland was tested; protocols.md no longer claims
  `zui.input` destroys clipboard offers (it binds no data device yet); drawing.md says what
  `BufferAge` keeps (per buffer, however many frames ago).

## v0.0.1 (2026-12-11)

The first preview, to try out and experiment with. Phases 0 to 2: the layers below the widgets
(`os`, `wl`, `draw`, `text`, `surface`, `input`, `dbus`), with docs and 391 tests. There are no
widgets yet, and the API will change before 1.0.

### Added

- Phase 0: the build (one module per layer, `zig build test-<layer>`), `scripts/check.sh` (format,
  tests with a minimum count, ReleaseSafe, doc check, snippet check, docs build), `zig build docs`,
  `zig build doccheck`, `zig build docsnip` and `docsnip-check`, the docs skeleton, MIT licence.
- `zui.os`, merged from lull and tape: `sys`, `signals`, `spawn`, `private_file`, `sync`
  (`Mutex`, `Queue`), `why`, `load` (`Library`), `log`, `fuzz`.
- `zui.input`, merged from lull, ryos and tape: `Seat` (follows the compositor's devices), pointer
  frames with drags and scrolling, keys by position (`Key`, `Mods`) or through libxkbcommon loaded
  with `dlopen` (keysyms and text), key repeat on the app's loop (`deadline`, `repeat`), cursor
  shapes, and `input.testing` (a scripted seat compositor). See docs/concepts/input.md.
- `zui.input` after its review: `Seat.lastSerial()` (the latest key or button press's serial, for
  the clipboard and popups), `Seat.canShapeCursor()`, `KeyEvent.label` and `KeyEvent.isKey`;
  `input.testing.Compositor.movePointer`, `enter_mods`, `problems`, and `Harness.strict`.
- `zui.surface`, merged from lull, ryos and tape: `Display` (globals and outputs, following
  hot-plug), `Toplevel`, `Surface` (scale, damage, frame pacing, the unseen rule, blur, input
  regions), `shm.Pool` with buffer age, `Loop`, layer surfaces (`LayerSurface`, `layer.Set` with
  one per output, `Catcher`), the session lock (`Lock`, `LockSurface`), and
  `surface.testing.Compositor` (a scripted compositor that checks the client). See
  docs/concepts/surfaces.md, docs/concepts/loop.md and docs/compositors.md.
- `examples/hello` (a themed window with text), `examples/probe` (a smoke test for a real
  compositor) and `examples/sandbox.sh` (headless Mutter or KWin, private and isolated);
  `zig build examples`, and plain `zig build`, build them.
- `wl.testing.Fake`: `call` returns `error.Closed` once the fake has stopped instead of waiting
  for ever; the fake stops after `idle_ns` without a message, or at `watchdog_ns`, and shuts its
  socket down, so a test sees the hang-up at once.

- From porting lull (2026-12-11): `Surface.setMaxScale` (a lower finest scale applies at once),
  `surface.Options.frame_callbacks` (off: frames wait only for a free buffer, for a surface that
  must wake rarely), `text.system` (the system's fonts by name), `Renderer.drawText` (one line
  straight into a canvas), the tray's `.registered` and `.watcher` events, `docs/porting.md`.
- `text.Fit.width`: the width of the part `fit` keeps, exactly what `measure` gives for it. Code
  that builds a `Fit` itself must now give it.
- `-Dsanitize-thread=true` runs zui's own tests under ThreadSanitizer, and `scripts/check.sh` now
  does, failing on any race. An app needn't pass it: left unset, zui's modules take the app's
  setting. The Wayland socket and the fake compositor's control socket tell ThreadSanitizer the
  order they give (`wl/sys.zig`'s `order`; nothing in other builds), which took the tests from
  835 false races to none. `zig build fuzz-text --fuzz=1M` runs the
  coverage-guided fuzzer on the TrueType parser, as `fuzz-wl` does on the Wayland decoder (the
  text docs used to point at `zig build test-text --fuzz`, which has no coverage to steer by).

- Android: every layer builds for 64-bit ARM Android (API 31) and passes its tests on a phone, in
  Debug and ReleaseSafe: `scripts/android-tests.sh`, `zig build device-tests`, `-Dlibc-file` (a libc
  paths file for the test binaries, such as the NDK's Bionic), `-Dgolden-dir` and
  `-Dgolden-actual-dir`. The goldens match on the phone, so the NEON canvas draws the PC's bytes.
- `os.sync`, from still (the Android camera): `Queue.popNewest` (take the item pushed last), `Bell`
  (an eventfd one thread rings and another polls or waits on) and `Counter` (wait until a number
  reaches a value).

### Faster (2026-12-11)

Every change here draws the same bytes as before, checked pixel by pixel against the old
per-pixel code (also on ARM64 under qemu). A full 1920×1200 frame at 1.5× went from 66 ms to
17.5 ms; a 42-character line of text from 78 µs to 14 µs.

- The canvas blends 8 pixels at a time with AVX2, 4 with SSE2 or NEON (`@Vector`): spans, images,
  glyph masks, path masks, shadows, and the middle of gradients.
- Rounded boxes are drawn in spans: the part of a row that is surely inside needs no distance
  maths (boxes did this already; gradients and shadows now do too). On a box's top and bottom
  edges the pixels between the corners share one colour and are blended as a span
  (`Shape.flatSpan`). A shadow skips the corner
  maths for pixels a whole pixel clear of its box, and rows where its blur is whole.
- Kerning searches the font's class and coverage ranges by halves, as HarfBuzz does. `drawText`
  and `addText` measure a line once instead of again after fitting it.
- A shadow leaves pixels whose share rounds to 0 untouched. Before, it blended a zero colour
  there, which changed only an XRGB pixel's unused alpha byte.

### Fixed (2026-12-11)

- `Shape.distance` overflowed f32 far from a corner with a high exponent (20) and said 0: a
  shadow's box showed at half strength pixels away. It now falls back to `hypot` only then, so
  every other distance is unchanged.

### Fixed (zui review, 2026-12-09)

- **Frame callback ids.** A callback still out when its surface is destroyed, or replaced by a
  configure's frame, is now forgotten, so its id comes back with the compositor's `delete_id`.
  Before, each such id was lost for good (512 per connection). A failed `present` or
  `commit(true)` forgets only the callback it asked for and keeps one already out.
- **`Display.Event.output_removed`** now comes for every output that was bound, also one pulled
  out before its description arrived (only `output_bound` came): a lock surface made on
  `output_bound` was left behind. Such an output's `ready` is false and its name may be empty.
- **`layer.Set.deadline`** gives a time that has already passed, until `fill` runs, as
  `Surface.deadline` does. Before, a loop that asked just after the time passed (between the
  update's `fill` and its sleep) slept with no wake-up. `fill` now clears every entry whose time
  has come.
- **Window geometry.** After `setGeometry(x)` then `setGeometry(null)`, a frame of a new size
  sends the new surface size; xdg-shell keeps a geometry until it is sent again, so it went
  stale.
- **`Toplevel.requestToken`** clears the old token before asking for a new one, so a failure
  can't leave a destroyed id to destroy again.
- **`spawn`** checks every `keep` descriptor in the parent before making its own: a closed
  number in `keep` could be handed to its error pipe, and a failed start then waited for the
  child to exit and looked like a start. It returns `error.NotStarted` with `sys.last` (EBADF).
- **Pointer loss.** A pointer that goes before its `frame` still reports the leave and the
  ended drag in that frame (`Devices.pointer_left`, `cancelled`); new `Pointer.lose()`.
- **Rounded boxes with a border** no longer let the background through where the fill meets the
  border (up to 25%): both shares are added and blended once (`Premul.plus`). The box, glass and
  shadow goldens were rewritten: only pixels on the fill/border seam changed, by at most 18
  levels (boxes at 2x), shadows by at most 1.
- **`Color.premultiplied`** gives `Premul.zero` for a NaN or non-positive alpha (NaN drew opaque)
  and keeps r, g and b within 0 to 1, so no channel exceeds alpha; gradients too. `isClear` is
  true for NaN. New `draw.color.unit`.
- **GPOS kerning:** a pair subtable without an x advance no longer hides later subtables for
  pairs it doesn't list.
- **`GlyphCache.get`** no longer empties a warm cache when that can't help (a glyph bigger than
  the whole arena, or an arena that can't grow for lack of memory); it skips the glyph.
- **`dbus.Conn.waitReady`** returns `error.Refused` when the bus sends anything before `Hello`'s
  answer (it hit `unreachable`), and `waitReady` and `waitReply` return `error.Closed` at once on
  a closed connection instead of sleeping out the timeout.
- **`text.wrap`** walks each line once: 13 ms instead of 784 ms for 10,000 characters
  (ReleaseSafe, measured); the lines are the same (a test compares it with the old one on 3,000
  random texts). A NaN `max` now fits nothing, as in `fit`; it used to fit everything.
- **`wl.Conn.open`** no longer closes the socket twice when `fromFd` fails.
- **`dbus.testing.PrivateDaemon`** works under a hard core limit of 0 (`prlimit --core=0:0`
  then; `--core=1:1` failed with EPERM), and passes `--` before the daemon's path.

### Moving an app's OS code onto `zui.os`

These differ from the apps' copies:

- **No global environment.** `sys.environ = init.environ.block.slice` and `sys.getenv(name)` are
  gone. Make an `os.Environ` in `main` (`.of(init.environ)`, or `.of(init.minimal.environ)` from
  `std.process.Init`) and pass it: `env.get(name)`, `spawn.Options.environ`,
  `spawn.onPath(env, name)`. `env.folder(name)` and `sys.appFolder(env, ...)` replace the apps'
  own XDG-path helpers for the common case.
- **`sys.poll` takes `?u64`.** Pass `null` to wait with no timeout (an idle loop then costs
  nothing); a number works as before.
- **`why`** is generic: `os.Why(Kind)` with the app's own `Kind` enum, which declares its
  sentences (`write`) and errors (`Error`, `err`). `why.fail(kind, ...)` becomes
  `W.fail(kind, ...)` and `why.last` becomes `W.last`, where `const W = os.Why(Kind)`.
- **`load.Library(Api, soname).get()`** returns `error.LibraryUnavailable`; the words come from
  `failure(&buf)` instead of the app's `why.last`.
- **`log.start`** takes `log.Options`: `.app` (the file-name prefix and stderr's `<app>:`),
  `.process` (any name, not an enum), `.run`, `.folder`, `.home`, `.echo` (`.always` for lull's
  sound process, `.on_failure` for tape and lull's window) and `.stderr_logged` (lull's window).
- **`log/record`**: `fileName` and `isExpired` take the app's name as `prefix`; the name buffer
  is `record.FileName`.
- **`log/files`**: `Files.open(folder, prefix)`.
- **`spawn`** copies the child's stdin, stdout and stderr above fd 2 before putting them in
  place, so a parent started with fd 0, 1 or 2 closed can't lose or cross them; the child starts
  with no signal blocked (not only the three stop signals). New: `spawn.exitFd(pid)` (a pidfd to
  `poll`) and `signals.defaultChildSignal()`.
- **`spawn` closes every other descriptor in the child**, as GLib's `g_spawn` and CPython's
  `subprocess` do: only 0–2 and the new `Options.keep` reach it, even descriptors opened without
  close-on-exec. A child that relied on inheriting one (lull's window child gets a socket in phase 6)
  must list it in `keep`. New error `KeptStdio`; a kept descriptor that isn't open fails with
  `NotStarted` (`sys.last` is `BADF`).
- **`log`**: with all 96 event slots in use, a new event takes the slot seen least recently, as
  journald drops its oldest group, so it is still limited. In lull and tape it went unlimited.
- **`private_file`**: a folder `fsync` that fails with EINVAL no longer fails a replace (the
  rename has already happened). `testing_dir` folders are under `.zig-cache/tmp`, not `/tmp`.
- **`sync.Queue`** gains `openWake`, `closeWake` and `drainWake` around its `wake_fd`.

### Moving an app's input code onto `zui.input`

These differ from the apps' copies:

- **One event per message.** `seat.handle(m)` returns at most one `input.Event`; losing both
  devices at once is one `.devices` event.
- **Pointer frames.** Events between `wl_pointer.frame`s come as one `Frame`; lull summed wheel
  steps the same way. A drag cut short by a leave or a lost pointer says `cancelled`. A frame
  has one owner (`target()`): a leave and an enter in one `wl_pointer.frame` come out as two
  frames, and a release before them as a third, the pressed surface's. So a move between
  surfaces is a leave frame, then an enter frame; `Frame.left` and `entered` are never both set.
- **Repeat** runs from `seat.deadline()` and `seat.repeat(now)`, not the app's own timer. A late
  wake-up gives one repeat, not a burst. Keys the compositor repeats itself (`wl_keyboard` v10)
  are never repeated twice.
- **Keymaps** are size-checked against the file before they are mapped (a short file could
  crash the apps with SIGBUS), and libxkbcommon reads them with no include paths and its log
  quietened.
- **Shortcuts.** `KeyEvent.is` matches a letter by the key's label in xkb mode, as GTK and Qt
  do: on a German keyboard `.z` is the key marked Z (lull and tape matched by position). With a
  non-Latin layout the label comes from a Latin layout on the same key; with none, by position.
  Other keys still go by position.
- **Modifiers** count when held, latched or locked, in both key modes (tape's xkb mode did this;
  lull's positional mode ignored a locked Shift). Caps Lock and Num Lock are ignored by shortcuts.
- **Cursor.** `setCursor` returns a `bool` (`canShapeCursor()`): write `_ = try
  seat.setCursor(...)`. Without `wp_cursor_shape_v1` it sends nothing, not even `.hidden` (tape
  hid the cursor and could never show it again there).
- **Repeat** rates are clamped to 200 a second and delays to 5000 ms (KDE's settings range;
  ryos clamped the rate to 100).
- **Text** drops C1 control characters (U+0080 to U+009F) and invalid UTF-8, not only C0 and DEL.

### Moving an app's window code onto `zui.surface`

These differ from the apps' copies:

- **Every message goes to everyone.** `display.handle(m)` and each surface's `handle(m)` take
  every message and ignore what isn't theirs; `Set.displayEvent` and `Lock.displayEvent` take
  what `display.handle` returns.
- **A toplevel's configure is applied on `xdg_surface.configure`**, not on
  `xdg_toplevel.configure` (lull acked at once and applied nothing).
- **`Loop` hands out buffered messages before every update**, so a configure that arrived with
  a roundtrip's answer is not left waiting (lull's glass never drew on KWin because of it).
- **Layer surfaces.** A size of 0 without anchors on both edges of that axis is
  `error.BadSize`, not a protocol error; `on_demand` focus and `setLayer` on a shell too old for
  them are `error.Unsupported`. `setSize` and `setAnchor` only stage: `apply` or the next
  `present` sends them as a pair and checks it there (`error.BadSize` sends nothing), so a top
  bar can become a left bar. A configure that changes nothing is answered with a bare commit. A
  configure of 0 with no size asked, or past `surface.max_side`, is acked and ignored (lull).
- **A `Set` destroys a surface the compositor closed, and `fill` brings it back only after
  `layer.come_back_ns`** (one second, lull's `come_back`); `deadline()` says when. A `Set` named
  for one output also follows `output_changed`, for an output whose name comes late. It copies
  its `namespace` and input rectangles.
- **The catcher without a viewporter** answers later changes with bare commits (it used to stop
  committing after its first frame).
- **The lock.** `Lock.deinit` on a locked lock leaves the session locked; only `unlock` unlocks,
  and `error.NotLocked` before `locked`. `deinit` before the answer withdraws the lock only when
  the compositor's `finished` is already in the read buffer. A hot-plugged output is covered on
  the new `Display.Event.output_bound`, before its description (ryos); a `switch` on
  `Display.Event` needs that case. Lock surfaces draw at the output's scale (ryos drew at 1).
- **`surface.testing.Compositor`** applies double-buffered state at the commit, as a real
  compositor does, so a test can see a missing commit.

### Text

- **`GlyphCache` grows to what is drawn**, up to its `Options`, instead of allocating all of it
  in `init`: its defaults cost 92 kB instead of 2.28 MB in ReleaseSafe (measured), where `alloc`
  writes every byte. `deinit()` takes no allocator now; `init` keeps the one it is given. A
  `Glyph`'s coverage is good until the next `get`. Running out of memory skips the glyph.
- `GlyphCache.Options.max_side` defaults to 1024 (was 384), so lull's 78 px digits draw at 5×.

### Examples

- `examples/hello` uses a 128 KiB signal stack (`std_options`), half std's default, and the
  glyph cache's defaults: 3.17–3.22 MB resident on headless Mutter and KWin, from 3.3–3.7 MB.
- `examples/probe` prints the version it bound each global at. `examples/sandbox.sh` removes a
  stale compositor socket before it waits, and keeps KWin's lock screen with
  `ZUI_KWIN_LOCKSCREEN=1`.
