#!/usr/bin/env bash
# Memory soak: rounds of interaction (themes, tabs, scrolling, the Quick-Add sheet with its
# keyboard, the 3D Touch menu, dial scrubbing, the perf panel) and HOME -> relaunch cycles.
# Run with Tempo in the foreground on the Focus tab. Args: rounds (default 5), cycles (default 6).
#
# Safety: blind input must never reach another app. Every step first checks that Tempo is the
# top resumed activity and stops the script if it is not. There is no BACK key (one BACK too
# many finishes the activity, and the taps after it land on the launcher): overlays are closed
# by tapping their scrim. Text is only typed after checking that the keyboard is up for Tempo.
set -euo pipefail
pkg=io.github.fakelozic.tempo
s() { sleep "$1"; }
guard() {
  if ! adb shell dumpsys activity activities | grep -m1 topResumedActivity | grep -q "$pkg/"; then
    echo "soak: Tempo is not in the foreground before '$1'; stopping" >&2
    exit 1
  fi
}
tap() { guard "$3"; adb shell input tap "$1" "$2"; }
swipe() { guard "$6"; adb shell input swipe "$1" "$2" "$3" "$4" "$5"; }
typed() {
  guard "text"
  if ! adb shell dumpsys input_method | grep -q "mInputShown=true"; then
    echo "soak: keyboard is not up, skipping text" >&2; return 0
  fi
  adb shell input text "$1"
}
for r in $(seq 1 ${1:-5}); do
  for _ in 1 2 3; do tap 975 200 theme; s 0.9; done                 # Paper -> Dark -> Frosted -> Paper
  tap 650 2240 tasks; s 0.9
  swipe 540 1800 540 700 250 scroll; s 0.8
  swipe 540 700 540 1900 250 scroll; s 0.8
  tap 850 2240 quick-add; s 1.5                                     # the sheet and its keyboard
  typed "soak%s$r"; s 0.5
  tap 540 300 sheet-scrim; s 1.0                                    # closes the sheet and keyboard
  swipe 480 865 480 865 700 menu; s 0.6                             # 3D Touch menu, lift = stays open
  tap 540 300 menu-scrim; s 0.8
  tap 340 2240 focus; s 0.9
  swipe 760 640 860 1100 400 dial; s 0.6
  swipe 860 1100 760 640 400 dial; s 0.6
  tap 800 200 panel; s 1.0; tap 800 200 panel; s 0.8
  echo "round $r done"
done
for c in $(seq 1 ${2:-6}); do
  guard home; adb shell input keyevent 3; s 1.2                     # HOME
  adb shell am start -n $pkg/android.app.NativeActivity >/dev/null; s 1.8
  guard relaunch
  echo "cycle $c done"
done
