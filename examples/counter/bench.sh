#!/bin/sh
# Called by zig build bench-counter. Each run gets its own private sockets.
set -eu
mkdir -p .zig-cache
out=$(mktemp -d .zig-cache/counter-pace.XXXXXXXX)
trap 'rm -rf "$out"' EXIT
cp "$1" "$out/pace"
ZUI_MUTTER_MONITOR=1280x800@144 sh examples/sandbox.sh mutter "$out" timeout 25s /out/pace
