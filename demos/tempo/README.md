# Tempo (Android demo)

A focus timer and task list for Android, written in Zig 0.17.1 and drawn entirely on the GPU.

It is a **standalone spike, not built on zui**. zui doesn't run on Android yet. Tempo exists to
try out, on real phones, what zui's Android backend and GPU painter will need. What it taught is
written up in §10 of [docs/research-2026-12-10-cross-platform.md](../../docs/research-2026-12-10-cross-platform.md).
The text code started from zui's `font.zig`.

## What it shows

- **Almost no Java, and no Gradle.** It's a `NativeActivity` app. The soft keyboard, system
  bars, haptics and refresh rate go through JNI. The only Java is two small classes for
  notifications (see below).
- **Notifications while it's away:** when a session ends and when a reminder comes due. Android
  freezes a backgrounded app within seconds, so when Tempo goes to the background it sets exact
  alarms (`src/notify.zig`). An alarm starts the `Alarm` receiver, which posts the notification.
  When Tempo comes back, it cancels the alarms and clears its notifications.
  - A reminder's notification has the in-app banner's buttons, **+15 min** and **Done**. The
    receiver doesn't touch the SQLite database (two copies of SQLite in one process can corrupt
    it): it writes each press as a line to `files/actions.txt`, which Tempo applies when it comes
    back (`State.applyActions`). +15 min also sets the next alarm straight away.
  - When the phone is locked or asleep, the alert opens Tempo itself over the lock screen, with
    the reminder's real banner. `TempoActivity` (NativeActivity plus this) shows over the lock
    screen only when an alert opened it, and stops when it leaves the screen. With the phone
    in use, the alert is a normal pop-up notification.
- **One instanced draw call per frame** with OpenGL ES 3.2: rounded boxes, shadows, rings and
  text as signed-distance shapes, plus a frosted-glass blur.
- **Text and icons rasterised in Zig** from TrueType fonts and vector paths, into one atlas.
- **Gestures:** press-hold-slide menus, swipe to complete or delete, drag to reorder,
  hold-to-confirm, and springs for motion.
- **Storage:** SQLite in WAL mode.
- **Frame pacing:** Choreographer vsync. It only draws when something changed or is moving, and
  asks for the display's highest refresh rate.

## Tested on

| Phone | GPU | Refresh | Steady GPU time per frame |
| --- | --- | --- | --- |
| Moto G52 | Adreno 610 | 90 Hz | 6–9 ms |
| Nothing Phone (2a) | Mali-G610 MC4 | 120 Hz | under 1 ms |

These come from the app's own perf panel. They aren't a controlled benchmark.

## Building

You need:

- Zig 0.17.1;
- the Android SDK, with `platforms;android-37.0`, `build-tools;37.0.0` and `ndk;30.0.16248370`,
  in `~/Android/Sdk` or `$ANDROID_HOME`;
- a JDK, for `keytool`, `apksigner` and compiling the receiver. A runtime that includes the
  `jdk.compiler` module is enough: the script runs `java -m jdk.compiler/...` and needs no
  `javac` command.

```sh
scripts/apk.sh            # zig-out/tempo.apk, release-safe build
scripts/apk.sh install    # ... and install it over adb
zig build test            # the parts that don't need a phone, run on the PC
```

The APK is signed with the standard Android debug key. The script creates the key if it's
missing. The app needs Android 12 (API 31) or later and a 64-bit ARM phone. Its permissions are
`VIBRATE`, `POST_NOTIFICATIONS` (asked for on first start), exact alarms (`USE_EXACT_ALARM`,
which Android grants to timer apps without asking) and full-screen alerts
(`USE_FULL_SCREEN_INTENT`). On Android 14 and later, the last one may need switching on by
hand for an app installed outside the Play Store: Settings, Apps, Tempo, "Full screen
notifications", or `adb shell appops set io.github.fakelozic.tempo USE_FULL_SCREEN_INTENT allow`.

Alarms don't survive a reboot: open Tempo once after restarting the phone.

To check notifications without waiting for a session to end:
`adb shell setprop debug.tempo.notify 8`, then send Tempo to the background. A test reminder
arrives 8 seconds later, with working buttons, for a task that doesn't exist, so pressing them
changes nothing real. Lock the phone first to see the lock-screen alert. Set it back to `0`
afterwards.

To read the app's log: `adb logcat -s tempo`.

## Measuring scripts

Each one stops unless Tempo is the app in front, so blind taps never reach another app. The tap
positions are for a 1080×2400 screen.

| Script | What it does |
| --- | --- |
| `scripts/hold.sh` | opens the perf panel, holds the top refresh rate for a few seconds, prints the timings |
| `scripts/spin.sh` | redraws a still screen every vsync and prints its steady cost |
| `scripts/measure.sh` | restarts Tempo with a numbered shader experiment and prints the timings |
| `scripts/soak.sh` | taps and swipes through the app and leaves and reopens it, to check memory stays flat (`dumpsys meminfo`) |

## Layout

| File | What it is |
| --- | --- |
| `src/main.zig` | Android's callbacks, handed to the app's thread |
| `src/app.zig` | the app's thread: looper, touch, keys, vsync |
| `src/ui.zig` | the Focus and Tasks screens, immediate mode |
| `src/gpu.zig` | EGL and OpenGL ES 3.2: the instanced shape shader and the blur |
| `src/glass_upgrade.zig` | frosted-glass shaders, material tokens and the sharpness fixes |
| `src/text.zig`, `src/font.zig`, `src/raster.zig` | fonts, glyph rasterising and the text atlas |
| `src/icons.zig` | vector icons, rasterised into the atlas at startup |
| `src/theme.zig`, `src/color.zig` | the three themes (Paper, Dark, Frosted) and OKLab colour mixing |
| `src/motion.zig` | springs, rubber-band scrolling and velocity tracking |
| `src/intent.zig` | gesture state machines and reminder times |
| `src/editor.zig` | the soft keyboard, through a hidden Android `EditText` |
| `src/jni.zig` | JNI calls: insets, system bars, haptics, refresh rate |
| `src/notify.zig` | notification channels and permission, and the alarms set while Tempo is away |
| `android/java/.../Alarm.java` | the receiver: posts a notification when an alarm goes off, and handles its buttons |
| `android/java/.../TempoActivity.java` | NativeActivity, plus showing over the lock screen for an alert |
| `src/state.zig`, `src/db.zig` | what Tempo remembers, saved in SQLite |
| `src/perf.zig` | per-frame CPU and GPU timing |
| `src/sync.zig`, `src/log.zig` | a small futex mutex, and logging to logcat |
| `src/pure_tests.zig` | the tests that run on the PC |

## Third-party code

- `src/raster.zig`: a Zig port of font-rs's rasteriser, under the Apache License 2.0 (the notice
  is in the file; the full text is in zui's [THIRD_PARTY.md](../../THIRD_PARTY.md)).
- `third_party/sqlite3.c`, `sqlite3.h`: the SQLite 3.55.0 amalgamation, in the public domain.
- `src/fonts/Inter-*.ttf`, `InterDisplay-Light.ttf`: Inter, under the SIL Open Font License
  (`src/fonts/LICENSE-Inter.txt`).
- `src/fonts/NotoSerif-Italic.ttf`: Noto Serif, under the SIL Open Font License
  (`src/fonts/LICENSE-NotoSerif.txt`).

Everything else is under zui's [license](../../LICENSE).
