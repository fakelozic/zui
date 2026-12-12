#!/bin/sh
# Runs inside examples/sandbox.sh only: checks it is sandboxed, starts a private session bus and the
# compositor, waits for its socket, then runs the command.
set -eu
grep -q "^Max core file size *1 *1 " /proc/self/limits || { echo "refusing: crash dumps would reach the desktop" >&2; exit 1; }
[ ! -e /dev/dri ] && [ ! -e /dev/snd ] || { echo "refusing: real devices are visible" >&2; exit 1; }
[ "$XDG_RUNTIME_DIR" = /sandbox/run ] || { echo "refusing: not in the sandbox" >&2; exit 1; }
# OUT_DIR/run outlives each run: a compositor killed with the sandbox leaves its socket behind,
# and the wait below would take it for the new one. Start clean, as lull's sandbox does.
rm -f /sandbox/run/zui-wl /sandbox/run/zui-wl.lock /sandbox/run/bus
# No service folders, so this bus can't start portals or anything else.
cat > /tmp/bus.conf <<'CONF'
<busconfig>
  <type>session</type>
  <listen>unix:path=/sandbox/run/bus</listen>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/><allow user="*"/></policy>
</busconfig>
CONF
dbus-daemon --config-file=/tmp/bus.conf --fork > /out/dbus.log 2>&1
export DBUS_SESSION_BUS_ADDRESS=unix:path=/sandbox/run/bus
case $ZUI_COMPOSITOR in
  mutter) mutter --headless --wayland --no-x11 --wayland-display zui-wl --virtual-monitor "$ZUI_MUTTER_MONITOR" > /out/mutter.log 2>&1 & ;;
  # No lock screen (unless ZUI_KWIN_LOCKSCREEN=1) and no global shortcuts, as lull's glass
  # sandbox runs it.
  kwin)
    lockscreen=--no-lockscreen
    [ "${ZUI_KWIN_LOCKSCREEN:-0}" = 1 ] && lockscreen=
    kwin_wayland --virtual --width 1280 --height 800 --socket zui-wl $lockscreen --no-global-shortcuts > /out/kwin.log 2>&1 & ;;
esac
tries=0
until [ -S "$XDG_RUNTIME_DIR/zui-wl" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || { echo "the private compositor did not start" >&2; cat /out/*.log >&2; exit 1; }
  sleep 0.2
done
sleep 1
export WAYLAND_DISPLAY=zui-wl
exec "$@"
