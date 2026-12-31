#!/bin/sh
# Runs inside examples/sandbox.sh only: checks it is sandboxed, starts a private session bus and the
# compositor, waits for its socket, then runs the command.
set -eu
grep -q "^Max core file size *1 *1 " /proc/self/limits || { echo "refusing: crash dumps would reach the desktop" >&2; exit 1; }
{ [ "$CARD" = 1 ] || [ ! -e /dev/dri ]; } && [ -z "$(ls -d /dev/dri/card* 2>/dev/null)" ] && [ ! -e /dev/snd ] || { echo "refusing: real devices are visible" >&2; exit 1; }
[ "$XDG_RUNTIME_DIR" = /sandbox/run ] || { echo "refusing: not in the sandbox" >&2; exit 1; }
# OUT_DIR/run outlives each run: a compositor killed with the sandbox leaves its socket behind,
# and the wait below would take it for the new one. Start clean, as lull's sandbox does.
name=zui-wl
[ "$ZUI_COMPOSITOR" = ryo-cage ] && name=ryo-0
rm -f "/sandbox/run/$name" "/sandbox/run/$name.lock" /sandbox/run/bus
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
    mode=${ZUI_MUTTER_MONITOR%@*}
    kwin_wayland --virtual --width "${mode%x*}" --height "${mode#*x}" --socket zui-wl $lockscreen --no-global-shortcuts > /out/kwin.log 2>&1 & ;;
  # It ends with its last app, so it is given one that never ends.
  ryo-cage)
    mode=$ZUI_MUTTER_MONITOR
    hz=60
    case $mode in *@*) hz=${mode#*@} ;; esac
    draw=processor
    [ "$CARD" = 1 ] && draw=card
    /sandbox/ryo-cage --size "${mode%@*}" --hz "$hz" --draw $draw -- sleep infinity > /out/ryo-cage.log 2>&1 & ;;
esac
tries=0
until [ -S "$XDG_RUNTIME_DIR/$name" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || { echo "the private compositor did not start" >&2; cat /out/*.log >&2; exit 1; }
  sleep 0.2
done
sleep 1
export WAYLAND_DISPLAY=$name
exec "$@"
