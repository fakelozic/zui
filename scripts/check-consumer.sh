#!/usr/bin/env bash
# Build the guide's counter against a fresh package, offline and without a display.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .zig-cache
dir=$(mktemp -d "$PWD/.zig-cache/consumer.XXXXXXXX")
trap 'rm -rf -- "$dir"' EXIT
# Fetching an archive makes Zig apply build.zig.zon's .paths, just as for a public pin.
tar -cf "$dir/zui.tar" build.zig build.zig.zon src protocols tools assets LICENSE THIRD_PARTY.md README.md
mkdir "$dir/counter"
root=$PWD
cd "$dir/counter"
zig init
zig fetch --save ../zui.tar
# Check the distributed copy after Zig filters the archive through the package manifest.
for notice in LICENSE THIRD_PARTY.md assets/fonts/OFL-Inter.txt; do
    cmp "$root/$notice" zig-pkg/zui-*/"$notice"
done
cp "$root/tests/consumer.zig" build.zig
cp "$root/examples/counter/main.zig" src/main.zig
zig build --summary line
test -x zig-out/bin/counter
