//! zui.ui: the immediate-mode widget layer. Ids and state, immediate and flexible layout, the theme,
//! focus and keyboard, fades, automatic damage, and the first widgets.
//!
//! - `Ui`: one window's UI. `beginFrame`, the app's view, `endFrame` (ui.zig).
//! - `Event`: what a platform tells it: pointer, keys, window focus (event.zig).
//! - `Theme`: colours, sizes, text styles and motion, dark and light (theme.zig).
//! - Widgets: `heading`, `label`, `paragraph`, `richText` (rich.zig), `button` (button.zig), `toggle` (toggle.zig),
//!   `segmented` and `tabs` (segmented.zig), `slider` (slider.zig), `progressBar` (progress.zig) `textField` (text_field.zig) and `textArea`, which has several lines (text_area.zig); containers `column`, `row`, and `scope` for ids in loops.
//! - Flexible layout: `Ui.flex` opens a region whose boxes are sized together when it ends
//!   (`Flex`, `Size`), with wrapped paragraphs and `Ui.custom` for the app's own drawing in the
//!   box it gets (`Leaf`, `Area`). See docs/concepts/layout.md.
//! - `feel.Feel`, `button.shade`: the button's behaviour and colours alone, for an app that draws
//!   with its own renderer (feel.zig).
//! - `fonts.inter()`: the faces zui ships, Inter Medium and Bold.
//! - `testing.Harness`: the app's real view with scripted input, a fake clock and the CPU
//!   canvas, without a window.
//!
//! - Motion: `Ui.animate`, `follow`, `progress` and `request` show `zui.motion`'s tracks and
//!   timelines in a view; `Ui.handle` and `dragged` are for dragging (drag.zig).
//! - Scrolling: `Ui.scrollArea` and `scrollBar` with a `Scroll` the app keeps (scroll.zig).
//! - For what the app draws itself: `Ui.handle`, `Ui.pressArea`, `Ui.keyArea`, `Ui.textTarget`, and `Ui.columnAt` for a column at a
//!   place of its own (areas.zig).
//! - Over the rest: `Ui.layer`, and `Ui.modal` for one that has the window to itself until it goes.
//! - Menus: `Ui.menuButton` and `contextMenu` open one, `Ui.tip` says what a widget is for (menu.zig).
//! - Typing: `Ui.textTarget` and `typed` take text and editing keys for a field the app draws,
//!   `Ui.inputText` what the platform committed (typing.zig).
//!
//! **Portable.** This layer imports only `draw`, `text` and `motion`: no Wayland, no system calls. A
//! platform adapter feeds it events and shows its draw list: `zui.run` does that on Wayland,
//! the harness in tests (docs/architecture.md).
//!
//! See docs/concepts/ui.md.

const std = @import("std");

/// `Ui` itself.
pub const ui = @import("ui.zig");
/// What an app says to a `Ui` and hears from it: sizes, places, roles, what a frame gives.
pub const types = @import("types.zig");
/// Widget ids.
pub const id = @import("id.zig");
/// The theme.
pub const theme = @import("theme.zig");
/// Input events.
pub const event = @import("event.zig");
/// Fades on the frame clock.
pub const anim = @import("anim.zig");
/// Drags of a `Ui.handle`.
pub const drag = @import("drag.zig");
/// Typing into text targets: what waits, and what one take gives.
pub const typing = @import("typing.zig");
/// How a button feels, without drawing it: for apps with their own renderer.
pub const feel = @import("feel.zig");
/// The button.
pub const button = @import("button.zig");
/// The toggle switch.
pub const toggle = @import("toggle.zig");
/// The segmented control.
pub const segmented = @import("segmented.zig");
/// The slider.
pub const slider = @import("slider.zig");
/// The progress bar.
pub const progress = @import("progress.zig");
/// Text that wraps, in one look or several, with links.
pub const rich = @import("rich.zig");
/// The text field.
pub const text_field = @import("text_field.zig");
/// The text field with several lines.
pub const text_area = @import("text_area.zig");
/// Places an app draws itself: one that is pressed, one that has the arrow keys.
pub const areas = @import("areas.zig");
/// Menus and tips.
pub const menu = @import("menu.zig");
/// Scrolling with the wheel, the touchpad and a bar.
pub const scroll = @import("scroll.zig");
/// Asking for files: what is to be chosen, and what was.
pub const files = @import("files.zig");
/// Minimize, maximize and close, for an app that draws its own title bar without a `Ui`.
pub const window_buttons = @import("window_buttons.zig");
/// The window as its own content sees it, for an app that draws the bar of its window itself.
pub const window = @import("window.zig");
/// The faces zui ships (Inter).
pub const fonts = @import("fonts.zig");
/// The headless harness.
pub const testing = @import("testing.zig");

/// One window's immediate-mode UI.
pub const Ui = ui.Ui;
/// How a `Ui` starts.
pub const Options = types.Options;
/// The frame being built: size, scale, time.
pub const FrameInfo = types.FrameInfo;
/// What a finished frame gives the platform.
pub const Output = types.Output;
/// What a frame can fail with.
pub const Error = types.Error;
/// How a column or row places its children.
pub const Container = types.Container;
/// How a column in a place of the app's own is made (`Ui.columnAt`).
pub const ColumnAt = types.ColumnAt;
/// An area that is pressed, as `Ui.pressArea` made it this frame.
pub const Pressed = areas.Pressed;
/// A box of a flexible region (`Ui.flex`).
pub const Flex = types.Flex;
/// How one axis of a flexible box or a `custom` leaf is sized.
pub const Size = types.Size;
/// What a box is drawn on (`Flex.surface`).
pub const Surface = types.Surface;
/// How `Ui.modal` takes the window.
pub const ModalOptions = types.ModalOptions;
/// What `Ui.modal` says in each build.
pub const Modal = types.Modal;
/// How a picture is shown (`Ui.image`).
pub const Image = types.Image;
/// How big something the app draws itself (`Ui.custom`) is.
pub const Leaf = types.Leaf;
/// Where a `custom` leaf ended up.
pub const Area = types.Area;
/// A stateful widget found by a query.
pub const Node = types.Node;
/// What a stateful widget is.
pub const Role = types.Role;
/// A widget id.
pub const Id = id.Id;
/// The look.
pub const Theme = theme.Theme;
/// An input event.
pub const Event = event.Event;
/// One control's hover and press between frames.
pub const Feel = feel.Feel;
/// Something that can be dragged, as `Ui.handle` made it this frame.
pub const Handle = drag.Handle;
/// One thing that happened to a drag (`Ui.dragged`).
pub const Drag = drag.Drag;
/// Something typed into, as `Ui.textTarget` made it this frame.
pub const TextTarget = typing.Target;
/// One thing typed into a text target (`Ui.typed`): text or an editing key.
pub const Typed = typing.Typed;
/// A stretch of a text that looks one way (`Ui.richText`).
pub const TextPiece = rich.Piece;
/// How a text of several looks is set.
pub const RichText = rich.Options;
/// How a button is made.
pub const ButtonOptions = button.Options;
/// A button's look: primary, normal, plain.
pub const ButtonKind = button.Kind;
/// How a toggle is made (`Ui.toggleWith`).
pub const ToggleOptions = toggle.Options;
/// What the desktop's file window is to ask for (`Ui.chooseFiles`).
pub const FileAsk = files.Ask;
/// What was chosen in it (`Ui.chosenIn`).
pub const Chosen = files.Chosen;
/// One choice of a segmented control.
pub const Choice = segmented.Choice;
/// Minimize, maximize and close in an app's own title bar: where they are.
pub const WindowButtons = window_buttons.WindowButtons;
/// Where the person has the buttons of windows (`WindowButtons.layout`).
pub const ButtonLayout = window_buttons.Layout;
/// How the window is now (`Ui.window`).
pub const Window = window.Window;
/// What the window is asked to do (`Ui.askWindow`).
pub const WindowAsk = window.Ask;
/// How a segmented control is made.
pub const SegmentedOptions = segmented.Options;
/// What a segmented control looks like.
pub const SegmentedLook = segmented.Look;
/// How tabs are made (`Ui.tabs`).
pub const TabsOptions = segmented.TabsOptions;
/// How a progress bar is made.
pub const ProgressOptions = progress.Options;
/// How a slider is made.
pub const SliderOptions = slider.Options;
/// A line of text people type in, as the app keeps it (`Ui.textField`).
pub const TextField = text_field.TextField;
/// How a text field is made.
pub const TextFieldOptions = text_field.Options;
/// The lines people type in, as the app keeps them (`Ui.textArea`).
pub const TextArea = text_area.TextArea;
/// How a text field with several lines is made.
pub const TextAreaOptions = text_area.Options;
/// Makes a text field one for a password (`TextFieldOptions.secret`).
pub const Secret = text_field.Secret;
/// How far one direction of something is scrolled (`Ui.scrollArea`).
pub const Scroll = scroll.Scroll;
/// A row of a menu (`Ui.menuButton`, `Ui.contextMenu`).
pub const MenuItem = menu.Item;
/// How a scroll bar looks (`Ui.scrollBar`).
pub const ScrollBar = scroll.Bar;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Ui);
    std.testing.refAllDecls(testing.Harness);
    _ = @import("tests.zig");
    _ = @import("twins_test.zig");
    _ = @import("docs_test.zig");
    _ = @import("motion_test.zig");
    _ = @import("typing_test.zig");
    _ = @import("layout.zig");
    _ = @import("layout_compat.zig");
    _ = @import("flex_test.zig");
    _ = @import("controls_test.zig");
    _ = @import("contrast_test.zig");
    _ = @import("slider_model.zig");
    _ = @import("slider_test.zig");
    _ = @import("files_test.zig");
    _ = @import("layer_test.zig");
    _ = @import("progress_test.zig");
    _ = @import("scroll_test.zig");
    _ = @import("rich_test.zig");
    _ = @import("text_field_test.zig");
    _ = @import("text_area_test.zig");
    _ = @import("menu_test.zig");
    _ = window_buttons;
}
