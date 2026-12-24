#!/bin/sh
# Runs a command next to a private, invisible compositor: headless Mutter or KWin, with its own
# session bus and runtime folder, and nothing of the real desktop visible. For trying an example
# on a real compositor without touching the session you are in.
#
# Usage: examples/sandbox.sh mutter|kwin OUT_DIR COMMAND [ARGS...]
#   The repo is read-only at /zui inside; OUT_DIR (on disk, created if missing) is /out, and the
#   compositor's log lands there. ZUI_MUTTER_MONITOR selects a mode such as 1280x800@144.
#   WAYLAND_DISPLAY is set for COMMAND. KWin runs without its lock
#   screen, as lull's sandbox runs it; ZUI_KWIN_LOCKSCREEN=1 keeps it.
#
# Inside: no GPU, no sound devices, no network, no real runtime folder, no real session bus.
# The runtime folder is OUT_DIR/run on disk, not /tmp and never /run/user/<uid>. A core limit of
# exactly 1 keeps a crash in here from reaching the desktop's crash reporter (lull's
# scripts/window-sandbox.sh, where this comes from).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo "usage: $0 mutter|kwin OUT_DIR COMMAND [ARGS...]" >&2; exit 2; }
[ $# -ge 3 ] || usage
which=$1
out=$2
shift 2
case $which in mutter | kwin) ;; *) usage ;; esac
mkdir -p "$out/run"
chmod 0700 "$out/run"
out=$(realpath "$out")
exec prlimit --core=1:1 -- bwrap --die-with-parent --unshare-all --new-session \
  --ro-bind /usr /usr --ro-bind /etc /etc \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var \
  --dir /sandbox --dir /sandbox/home \
  --ro-bind "$root" /zui --bind "$out" /out --bind "$out/run" /sandbox/run \
  --clearenv --setenv KDE_DEBUG 1 --setenv KWIN_COMPOSE "${KWIN_COMPOSE:-}" --setenv ZUI_KWIN_LOCKSCREEN "${ZUI_KWIN_LOCKSCREEN:-0}" --setenv PATH /usr/bin --setenv LANG C.UTF-8 --setenv HOME /sandbox/home \
  --setenv XDG_RUNTIME_DIR /sandbox/run --setenv ZUI_COMPOSITOR "$which" --chdir /sandbox \
  --setenv ZUI_MUTTER_MONITOR "${ZUI_MUTTER_MONITOR:-1280x800}" \
  /bin/sh /zui/examples/sandbox-init.sh "$@"
