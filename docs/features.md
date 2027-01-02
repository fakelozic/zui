# What zui 0.5.0 can do

The whole list, so that no later version loses something without anyone noticing.

**Before every release, this list is gone through row by row.** What is missing then was either told in the
[changelog](../CHANGELOG.md) under "Removed", with its reason and what takes its place, or it is a fault. Every public name of four
layers is in [`docs/api`](api) too, so this shows each name that went since 0.5.0:

```sh
git diff v0.5.0 -- docs/api | grep '^-'
```

A new version adds its rows here. What zui can't do yet is in [what is missing](missing.md).

## Bricks

| What | Since | Read |
|---|---|---|
| Buttons: primary, normal, plain, with a symbol or an arrow, acting when pressed or when let go, off | 0.5.0 | [Widgets](concepts/ui.md#the-button) |
| Switches, segmented choices, sliders (also as a bar) | 0.5.0 | [Controls](concepts/controls.md) |
| Labels, headings, paragraphs; text in several looks with links; lines at the left, in the middle, at the right | 0.5.0 | [Text](concepts/text.md#several-looks-and-links) |
| A text field of one line: picking with the pointer, clipboard, undo, moving by word, long text | 0.5.0 | [Text fields](concepts/text-field.md) |
| A text field of several lines that wraps, grows, then scrolls | 0.5.0 | [Several lines](concepts/text-field.md#several-lines) |
| A password field: dots, an eye, no copying, a word about Caps Lock | 0.5.0 | [Passwords](concepts/text-field.md#passwords) |
| The middle button pastes | 0.5.0 | [Input](concepts/input.md#what-the-middle-button-pastes) |
| Menus, menus in menus, the right button, tips, each past the window's edge | 0.5.0 | [Menus and tips](concepts/menus.md) |
| Tabs, progress bars | 0.5.0 | [Asking and telling](concepts/asking-and-telling.md) |
| Scrolling by wheel, touchpad, bar and keyboard; areas in areas; the page moves on at a list's end | 0.5.0 | [Scrolling](concepts/scrolling.md) |
| Long lists, and rows that come in above without a jump | 0.5.0 | [Long lists](concepts/scrolling.md#long-lists) |
| Layers of the app's own over the window, and a window that belongs to one thing until it goes | 0.5.0 | [Something of your own](concepts/asking-and-telling.md#something-of-your-own-over-the-window) |
| Layout: placed at once or flexible, smallest and largest sizes, alignment, baselines, stacks, clips | 0.5.0 | [Layout](concepts/layout.md) |
| Parts for a control of your own: drag, press, type and arrow keys without a look | 0.5.0 | [A control of your own](concepts/controls.md#a-control-of-your-own) |
| The keyboard everywhere: Tab, arrows, Enter, Escape, a visible focus ring | 0.5.0 | [Keys and pointer](concepts/controls.md#keys-and-pointer) |
| Two things with one name don't end the app | 0.5.0 | [Ids and state](concepts/ui.md#ids-and-state) |
| The window's buttons for an app that draws its own bar | 0.5.0 | [A window without a title bar](concepts/surfaces.md#a-window-without-a-title-bar) |

## Ready parts

Made only from bricks, so an app can copy one and change it.

| What | Since | Read |
|---|---|---|
| Dropdown | 0.5.0 | [A choice from a menu](concepts/settings-page.md#a-choice-from-a-menu) |
| A row of a settings page, wide and narrow | 0.5.0 | [A settings page](concepts/settings-page.md) |
| Dialog | 0.5.0 | [Ask only what can't be undone](concepts/asking-and-telling.md#ask-only-what-cant-be-undone) |
| A short message with Undo | 0.5.0 | [Do it, and let it be undone](concepts/asking-and-telling.md#do-it-and-let-it-be-undone) |
| Cards side by side, as many as fit, with the keyboard | 0.5.0 | [Cards](concepts/cards.md) |
| A bar for the window | 0.5.0 | [A bar drawn by the app](concepts/surfaces.md#a-bar-drawn-by-the-app) |

## Looks

| What | Since | Read |
|---|---|---|
| A light and a dark theme; every colour, size, corner, edge, shadow and motion can be changed | 0.5.0 | [Theme](concepts/ui.md#theme) |
| Following the desktop: dark or light, more contrast, less motion, also while the app is open; its accent colour can be read, and the app decides what to do with it | 0.5.0 | [Looking like the desktop](concepts/dbus.md#looking-like-the-desktop-whichever-it-is) |
| Words and controls that are hard to see are found, when asked | 0.5.0 | [Contrast](concepts/drawing.md#contrast) |
| Windows of glass, where the desktop blurs what lies behind | 0.0.1 | [Glass and blur](concepts/surfaces.md#glass-and-blur) |

## Motion

| What | Since | Read |
|---|---|---|
| Springs that turn round, tweens, flings, sequences, keyframes, curves of your own | 0.5.0 | [Motion](concepts/motion.md) |
| Things that come, go and change places; a card that opens into a page and is pulled closed | 0.5.0 | [There and back again](concepts/motion.md#there-and-back-again) |
| Colours and rectangles that move; whole parts that fade | 0.5.0 | [In a view](concepts/motion.md#in-a-view) |
| Dragging and throwing | 0.5.0 | [Dragging and throwing](concepts/motion.md#dragging-and-throwing) |
| One instant looked at again, for finding a fault | 0.5.0 | [Look at one instant](concepts/motion.md#look-at-one-instant) |

## Letters and icons

| What | Since | Read |
|---|---|---|
| Sharp text at every scale; TrueType and PostScript fonts, collections, weights and optical sizes | 0.5.0 | [Fonts and faces](concepts/text.md#fonts-and-faces) |
| Letters the app's font lacks, from the desktop's fonts, Chinese, Japanese and Korean too | 0.5.0 | [Letters from other fonts](concepts/text.md#letters-from-other-fonts) |
| Arabic, Hebrew, Hindi and some 50 other scripts, joined and from right to left | 0.5.0 | [Arabic, Hebrew, Hindi](concepts/text.md#arabic-hebrew-hindi-and-others) |
| Colour emoji | 0.5.0 | [Emoji](concepts/text.md#emoji) |
| 62 small symbols, icons from SVG and PNG files, and those of the desktop's theme | 0.5.0 | [Icons](concepts/icons.md) |

## Drawing

| What | Since | Read |
|---|---|---|
| Boxes with smooth or round corners, edges, gradients, soft shadows, curves, symbols, pictures, dots, blur | 0.5.0 | [Drawing](concepts/drawing.md) |
| Only what changed is painted | 0.0.1 | [Damage](concepts/drawing.md#damage) |
| Large windows are shared between threads when pictures come late | 0.5.0 | [Several threads](concepts/drawing.md#several-threads) |
| PNG read and written | 0.5.0 | [Drawing](concepts/drawing.md#goldens) |
| *Experimental:* the graphics card paints a window | 0.5.0 | [The GPU painter](concepts/gpu.md) |

## Windows and the desktop

| What | Since | Read |
|---|---|---|
| One call runs an app: `zui.run` | 0.5.0 | [Widgets](concepts/ui.md) |
| Windows, popups, panels and overlays, lock screens, several screens, fractional scales | 0.5.0 | [Surfaces](concepts/surfaces.md) |
| One picture per picture of the screen while an edge is dragged | 0.5.0 | [Interactive resizing](concepts/surfaces.md#interactive-resizing) |
| A hidden window gives memory back; at rest an app does nothing at all | 0.5.0 | [A hidden window](concepts/surfaces.md#a-hidden-window-gives-memory-back) |
| A window can refuse to close while something isn't saved | 0.5.0 | [Before the window closes](concepts/asking-and-telling.md#before-the-window-closes) |
| Keyboard layouts, dead keys, Compose, key repeat, cursor shapes | 0.5.0 | [Input](concepts/input.md) |
| Clipboard with text and pictures; files and text dragged in and out | 0.5.0 | [The clipboard](concepts/input.md#the-clipboard) |
| Open and save with the desktop's own window | 0.5.0 | [Open and save](concepts/open-and-save.md) |
| A tray icon with a menu, D-Bus calls and objects of the app's own | 0.0.1 | [D-Bus](concepts/dbus.md) |
| Protocols of the app's own on zui's connection | 0.0.1 | [Protocols](concepts/protocols.md) |

## For the people who build

| What | Since | Read |
|---|---|---|
| A view is tested without a window, with the pointer and the keyboard | 0.5.0 | [Testing a view](concepts/ui.md#testing-a-view-without-a-window) |
| Compositors, a seat and a bus made for tests | 0.5.0 | [Testing without a compositor](concepts/surfaces.md#testing-without-a-compositor) |
| One layer alone, without the others | 0.5.0 | [One brick alone](what-zui-is.md#one-brick-alone) |
| Undo that keeps every branch | 0.5.0 | [Undo](concepts/undo.md) |
| Search that forgives typing mistakes | 0.5.0 | [Search](concepts/find.md) |
| A process locked in for good | 0.5.0 | [Locking a process in](concepts/gpu.md#locking-a-process-in) |
| How long zui's own work takes, and two versions compared | 0.5.0 | [Measuring](measuring.md) |
