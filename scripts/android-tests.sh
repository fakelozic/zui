#!/usr/bin/env bash
# zui's tests on an Android phone, over adb: every layer's test binary is built for 64-bit ARM
# Android against the NDK's Bionic, pushed with the goldens to /data/local/tmp/zui-test, and run
# there as the adb shell user. The phone's own CPU runs the NEON paths, so this is the check that
# the canvas draws the same bytes on ARM as on the PC. Nothing is installed; the folder is removed
# afterwards.
#
# Usage: scripts/android-tests.sh [layer ...]     (default: every layer; e.g. draw text os)
#        OPTIMIZE=ReleaseSafe scripts/android-tests.sh   (default Debug)
# The Android adapter, zui-roid, is a repo of its own with a script of its own like this one.
# Needs: adb with one phone attached, and the NDK in $ANDROID_HOME (or ~/Android/Sdk). The NDK
# version is the newest installed, or $ANDROID_NDK_VERSION.
# Build caches stay in the repo's .zig-cache; nothing is written to /tmp.
set -euo pipefail
cd "$(dirname "$0")/.."

sdk=${ANDROID_HOME:-$HOME/Android/Sdk}
ndk=${ANDROID_NDK_VERSION:-$(ls "$sdk/ndk" 2>/dev/null | sort -V | tail -n 1 || true)}
[ -n "$ndk" ] || { echo "No NDK in $sdk/ndk" >&2; exit 1; }
api=31
sysroot=$sdk/ndk/$ndk/toolchains/llvm/prebuilt/linux-x86_64/sysroot
libs=$sysroot/usr/lib/aarch64-linux-android/$api
[ -d "$libs" ] || { echo "No Bionic for API $api in $sysroot" >&2; exit 1; }

# Zig brings no Bionic: a libc paths file points it at the NDK's headers and stubs.
mkdir -p .zig-cache/android
libc=.zig-cache/android/libc.txt
cat > "$libc" <<EOF
include_dir=$sysroot/usr/include
sys_include_dir=$sysroot/usr/include/aarch64-linux-android
cc_dir=$libs
crt_dir=$libs
msvc_lib_dir=
kernel32_lib_dir=
darwin_sdk_dir=
EOF

layers=("$@")
[ ${#layers[@]} -gt 0 ] || layers=(os wl draw text surface input dbus motion ui run zui)

optimize=${OPTIMIZE:-Debug}
echo "== building for aarch64-linux-android.$api (NDK $ndk), $optimize"
zig build device-tests -Dtarget=aarch64-linux-android.$api -Doptimize="$optimize" -Dlibc-file="$PWD/$libc" \
    -Dgolden-dir=tests/golden -Dgolden-actual-dir=golden-actual --prefix .zig-cache/android/out

[ "$(adb get-state 2>/dev/null)" = device ] || { echo "No phone on adb" >&2; exit 1; }
dir=/data/local/tmp/zui-test
adb shell "rm -rf $dir && mkdir -p $dir/tests"
adb push -q tests/golden "$dir/tests/"
trap 'adb shell "rm -rf $dir" >/dev/null 2>&1 || true' EXIT

failed=()
for layer in "${layers[@]}"; do
    bin=.zig-cache/android/out/test/test-$layer
    [ -x "$bin" ] || { echo "== $layer: no test binary"; failed+=("$layer"); continue; }
    adb push -q "$bin" "$dir/"
    # Run in the folder, so the goldens and the tests' scratch folder (.zig-cache/tmp) resolve.
    out=$(adb shell "cd $dir && ./test-$layer 2>&1; echo \"exit=\$?\"")
    summary=$(grep -E '^[0-9]+ passed|^All [0-9]+ tests passed' <<<"$out" | tail -n 1 || true)
    status=$(grep -o 'exit=[0-9]*' <<<"$out" | tail -n 1 || true)
    echo "== $layer: ${summary:-no summary} ($status)"
    if [ "$status" != exit=0 ] || grep -q 'FAIL' <<<"$out"; then
        { grep -E 'FAIL|error:|panic|Segmentation|Abort' <<<"$out" || tail -n 5 <<<"$out"; } | head -n 20 | sed 's/^/   | /'
        failed+=("$layer")
    fi
done

if [ ${#failed[@]} -ne 0 ]; then
    echo "failed on the phone: ${failed[*]}"
    exit 1
fi
echo "all passed on the phone"
