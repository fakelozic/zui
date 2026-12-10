#!/usr/bin/env bash
# Measures a still screen's steady cost: relaunches Tempo with debug.tempo.spin (a redraw every
# vsync, plus the biggest instances) and experiment ${2:-0}, waits ${1:-7} s, prints the perf
# lines, then switches both off. Navigate to the screen first.
set -euo pipefail
adb shell setprop debug.tempo.spin 1
adb shell setprop debug.tempo.exp ${2:-0}
adb shell am force-stop io.github.fakelozic.tempo
adb shell am start -W -n io.github.fakelozic.tempo/android.app.NativeActivity >/dev/null
sleep 1
adb logcat -c
sleep ${1:-7}
adb logcat -d -s tempo:V | grep -A15 "perf (steady)" | tail -16 | sed 's/^.*tempo *: //'
adb shell setprop debug.tempo.spin 0
adb shell setprop debug.tempo.exp 0
