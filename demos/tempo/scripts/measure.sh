#!/usr/bin/env bash
# Restarts Tempo with experiment $1 (see gpu.zig `exp`), opens the perf panel, holds 90 Hz for a
# few seconds and prints the app's perf line from logcat.
set -euo pipefail
# Blind taps must never reach another app: stop unless Tempo is the top resumed activity.
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "io.github.fakelozic.tempo/" ||
    { echo "measure: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
adb shell setprop debug.tempo.exp "${1:-0}"
adb shell am force-stop io.github.fakelozic.tempo
sleep 0.5
adb logcat -c
adb shell am start -W -n io.github.fakelozic.tempo/android.app.NativeActivity >/dev/null
sleep 1.5
guard
adb shell input tap 795 200   # perf chip
sleep 0.8
guard
adb shell input tap 945 330   # Hold 90 Hz
sleep 6.5
adb logcat -d -s tempo:V | grep "perf (steady)" | tail -1
