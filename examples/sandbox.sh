#!/bin/sh
# Runs a command next to a private, invisible compositor: headless Mutter or KWin, or ryo-cage, with its own
# session bus and runtime folder, and nothing of the real desktop visible. For trying an example
# on a real compositor without touching the session you are in.
#
# Usage: examples/sandbox.sh mutter|kwin|ryo-cage OUT_DIR COMMAND [ARGS...]
#   The repo is read-only at /zui inside; OUT_DIR (on disk, created if missing) is /out, and the
#   compositor's log lands there. ZUI_MUTTER_MONITOR selects a mode such as 1280x800@144. KWin takes the size only.
#   ryo-cage is RyOS's own window program (github.com/fakelozic/ryokenstein). RYO_CAGE says where it is; without it
#   the one built in a `ryokenstein` folder beside this repo is taken.
#   WAYLAND_DISPLAY is set for COMMAND. KWin runs without its lock
#   screen, as lull's sandbox runs it; ZUI_KWIN_LOCKSCREEN=1 keeps it.
#
# CARD=1 lets the compositor draw with the graphics card. It gets the part of it that draws, not the part that
# has the screens. Without it KWin never says that a picture was shown, so nothing can be timed there.
#
# Inside: no GPU without CARD=1, no sound devices, no network, no real runtime folder, no real session bus.
# The runtime folder is OUT_DIR/run on disk, not /tmp and never /run/user/<uid>. A core limit of
# exactly 1 keeps a crash in here from reaching the desktop's crash reporter (lull's
# scripts/window-sandbox.sh, where this comes from).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo "usage: $0 mutter|kwin|ryo-cage OUT_DIR COMMAND [ARGS...]" >&2; exit 2; }
[ $# -ge 3 ] || usage
which=$1
out=$2
shift 2
cage=${RYO_CAGE:-$root/../ryokenstein/ryo-cage/zig-out/bin/ryo-cage}
case $which in
  mutter | kwin) cage=/dev/null ;;
  ryo-cage) [ -x "$cage" ] || { echo "no ryo-cage at $cage: build it, or say where it is with RYO_CAGE" >&2; exit 1; } ;;
  *) usage ;;
esac
mkdir -p "$out/run"
chmod 0700 "$out/run"
out=$(realpath "$out")
card=
if [ "${CARD:-0}" = 1 ]; then
  for d in /dev/dri/renderD* /dev/nvidia0 /dev/nvidiactl /dev/nvidia-modeset /dev/nvidia-uvm; do
    [ ! -e "$d" ] || card="$card --dev-bind $d $d"
  done
  card="$card --ro-bind /sys /sys"
fi
exec prlimit --core=1:1 -- bwrap --die-with-parent --unshare-all --new-session \
  --ro-bind /usr /usr --ro-bind /etc /etc \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --proc /proc --dev /dev $card --tmpfs /tmp --tmpfs /run --tmpfs /var \
  --dir /sandbox --dir /sandbox/home \
  --ro-bind "$root" /zui --ro-bind "$cage" /sandbox/ryo-cage --bind "$out" /out --bind "$out/run" /sandbox/run \
  --clearenv --setenv CARD "${CARD:-0}" --setenv KDE_DEBUG 1 --setenv KWIN_COMPOSE "${KWIN_COMPOSE:-}" --setenv ZUI_KWIN_LOCKSCREEN "${ZUI_KWIN_LOCKSCREEN:-0}" --setenv PATH /usr/bin --setenv LANG C.UTF-8 --setenv HOME /sandbox/home \
  --setenv XDG_RUNTIME_DIR /sandbox/run --setenv ZUI_COMPOSITOR "$which" --chdir /sandbox \
  --setenv ZUI_MUTTER_MONITOR "${ZUI_MUTTER_MONITOR:-1280x800}" \
  /bin/sh /zui/examples/sandbox-init.sh "$@"
