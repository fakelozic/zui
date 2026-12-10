#!/usr/bin/env bash
# Opens the perf panel, holds the display's max refresh rate for a few seconds, prints the app's
# steady perf lines from logcat, then closes the panel. Run with Tempo in the foreground.
# Args: seconds to hold (default 11), and optionally a path for a screenshot of the open panel.
set -euo pipefail
# Blind taps must never reach another app: stop unless Tempo is the top resumed activity.
guard() {
  adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "io.github.fakelozic.tempo/" ||
    { echo "hold: Tempo is not in the foreground; stopping" >&2; exit 1; }
}
guard
adb shell input tap 800 200   # perf chip
sleep 0.8
guard
adb shell input tap 945 331   # Hold <max> Hz
sleep 1
adb logcat -c
sleep ${1:-11}
if [ -n "${2:-}" ]; then adb exec-out screencap -p > "$2"; fi
adb logcat -d -s tempo:V | grep -A4 "perf (steady)" | tail -5 | sed 's/^.*tempo *: //'
guard
adb shell input tap 945 331
sleep 0.3
guard
adb shell input tap 800 200
