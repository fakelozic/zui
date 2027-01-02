# What is missing

What zui doesn't do yet, so that nobody has to find out by trying. What it will never do is in [what zui is](what-zui-is.md).

| Missing | Until then |
|---|---|
| Typing Chinese, Japanese and Korean (`text-input-v3`) | They are shown right. The keyboard, Compose and dead keys work |
| Screen readers (AT-SPI) | Widgets already have the roles and names one would need |
| Touch screens | The pointer and the touchpad |
| Widgets in the desktop's accent colour by themselves | The app reads it with [`dbus.portal`](concepts/dbus.md) and puts it into its `Theme` |
| HDR, and more than 8 bits for a colour | sRGB |
| Painting with the graphics card on AMD's and Intel's graphics, and by itself where it is better | [An experiment](concepts/gpu.md), tried with NVIDIA's only, that an app asks for. The processor paints, and the card of the desktop puts the windows together |
| When a picture was really on the screen (`wp_presentation`) | `zui.run` paints when the desktop asks for a picture, and [for even times](concepts/motion.md#in-a-view) |
| A scroll area that lays out widgets by itself | [Scrolling](concepts/scrolling.md) for content the app places |
| Text, pictures and widgets that are turned or made larger while they move | They move, fade and change their size in the layout. Shapes can do [all of it](concepts/motion.md#one-value-many-properties) |
| Movement along a drawn path | Two values from one progress |
| Several styles in one text field | One style. An editor draws its own with `Ui.textTarget` and `text.Breaks` |
| Ligatures in European text | Kerning. Joined scripts such as Arabic and Hindi are [laid out right](concepts/text.md#letters-from-other-fonts) |
| Other systems than Linux | Android, with [zui-roid](https://github.com/fakelozic/zui-roid) |

Each page of the [concepts](README.md#concepts) has its own limits at the end.
