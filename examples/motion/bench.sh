#!/bin/sh
# Called by zig build bench-motion-live with the pace program. Each compositor is private: its own
# sockets and session bus, no real desktop (examples/sandbox.sh). One that isn't installed is skipped
# and said so.
set -eu
mkdir -p .zig-cache
failed=0
try() {
  name=$1
  monitor=$2
  binary=$3
  if ! command -v "$binary" >/dev/null 2>&1; then
    echo "$name: not installed, not measured"
    return
  fi
  out=$(mktemp -d .zig-cache/motion-pace.XXXXXXXX)
  cp "$pace" "$out/pace"
  echo "== $name"
  ZUI_MUTTER_MONITOR=$monitor sh examples/sandbox.sh "$name" "$out" timeout 60s /out/pace || { echo "$name: failed"; failed=1; }
  rm -rf "$out"
}
pace=$1
try kwin "" kwin_wayland
try mutter 1280x800@144 mutter
exit $failed
