#!/usr/bin/env bash
# Builds zig-out/tempo.apk: libtempo.so (zig build) plus the manifest and icon, signed with the
# Android debug key. No Gradle: javac, d8, aapt2, zipalign and apksigner.
#   scripts/apk.sh            release-safe build
#   scripts/apk.sh install    ... then install it on the phone over adb
set -euo pipefail
cd "$(dirname "$0")/.."

SDK=${ANDROID_HOME:-$HOME/Android/Sdk}
TOOLS=$SDK/build-tools/37.0.0
ANDROID_JAR=$SDK/platforms/android-37.0/android.jar
KEYSTORE=$HOME/.android/debug.keystore
OUT=zig-out/apk

zig build -Doptimize="${OPTIMIZE:-safe}"

# The standard Android debug key (the same one Android Studio makes), if there isn't one yet.
if [[ ! -f $KEYSTORE ]]; then
    mkdir -p "$(dirname "$KEYSTORE")"
    keytool -genkeypair -keystore "$KEYSTORE" -storepass android -alias androiddebugkey \
        -keypass android -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1
fi

rm -rf "$OUT" && mkdir -p "$OUT/stage/lib/arm64-v8a"
cp zig-out/lib/libtempo.so "$OUT/stage/lib/arm64-v8a/"
"$TOOLS/aapt2" compile --dir android/res -o "$OUT/res.zip"
"$TOOLS/aapt2" link -I "$ANDROID_JAR" --manifest android/AndroidManifest.xml -o "$OUT/base.apk" "$OUT/res.zip"
# The Alarm receiver (Tempo's only Java). javac comes from the JDK's own module, so a Java
# runtime with jdk.compiler is enough; d8 turns the classes into classes.dex.
mkdir -p "$OUT/classes" "$OUT/dex"
java -m jdk.compiler/com.sun.tools.javac.Main -source 17 -target 17 -Xlint:-options \
    -classpath "$ANDROID_JAR" \
    -d "$OUT/classes" $(find android/java -name '*.java')
"$TOOLS/d8" --min-api 31 --lib "$ANDROID_JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
(cd "$OUT/dex" && zip -q ../base.apk classes.dex)
# Stored, not compressed, so Android maps the library straight from the APK.
(cd "$OUT/stage" && zip -q -0 -r ../base.apk lib)
"$TOOLS/zipalign" -f -P 16 4 "$OUT/base.apk" "$OUT/aligned.apk"
"$TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-pass pass:android --key-pass pass:android \
    --out zig-out/tempo.apk "$OUT/aligned.apk"
rm -rf "$OUT"
echo "zig-out/tempo.apk ($(du -h zig-out/tempo.apk | cut -f1))"

if [[ ${1:-} == install ]]; then
    adb install -r zig-out/tempo.apk
fi
