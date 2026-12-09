#!/usr/bin/env bash
# Builds and tests the clipboard companion without Gradle.
#   build.sh test        plain-Java tests of the wire format (gate)
#   build.sh apk <out>   signed APK at <out> (Xcode bundles it into the app)
# Needs a JDK (javac) and the Android SDK (platform 36, build-tools 36).
# The APK is signed with a per-machine debug key generated under
# companion/build/ (git-ignored); it never leaves this machine's builds.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$here/build"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
platform="$sdk/platforms/android-36/android.jar"
tools="$sdk/build-tools/36.0.0"

fail() { printf 'companion: %s\n' "$*" >&2; exit 1; }
# Xcode runs scripts without the login shell's JAVA_HOME; look for a JDK.
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME}/bin/javac" ]]; then
    for candidate in \
        "/Applications/Android Studio.app/Contents/jbr/Contents/Home" \
        /opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home \
        /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home \
        /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home; do
        if [[ -x "$candidate/bin/javac" ]]; then
            JAVA_HOME="$candidate"
            break
        fi
    done
fi
[[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/javac" ]] || fail "no JDK found; install one (Android Studio bundles one)"
export JAVA_HOME PATH="$JAVA_HOME/bin:$PATH"
case "${1:-}" in
test)
    out="$build/test"
    rm -rf "$out" && mkdir -p "$out"
    javac -d "$out" --release 17 \
        "$here/src/com/frikolivier/sisumacdroid/companion/ClipFrame.java" \
        "$here/test/ClipFrameTest.java"
    java -cp "$out" ClipFrameTest
    ;;
apk)
    target="${2:?usage: build.sh apk <out.apk>}"
    [[ -f "$platform" ]] || fail "missing $platform; install SDK platform 36"
    [[ -x "$tools/d8" ]] || fail "missing $tools; install build-tools 36.0.0"
    work="$build/apk"
    rm -rf "$work" && mkdir -p "$work/classes" "$work/dex"
    javac -d "$work/classes" --release 17 -classpath "$platform" \
        $(find "$here/src" -name '*.java')
    "$tools/d8" --release --min-api 30 --lib "$platform" --output "$work/dex" \
        $(find "$work/classes" -name '*.class')
    "$tools/aapt2" link -o "$work/base.apk" --manifest "$here/AndroidManifest.xml" -I "$platform"
    (cd "$work/dex" && zip -q -X "$work/base.apk" classes.dex)
    "$tools/zipalign" -f -p 4 "$work/base.apk" "$work/aligned.apk"
    keystore="$build/debug.keystore"
    if [[ ! -f "$keystore" ]]; then
        keytool -genkeypair -keystore "$keystore" -storepass android -keypass android \
            -alias companion -keyalg RSA -keysize 3072 -validity 10000 \
            -dname "CN=SisuMacDroid companion (debug)" >/dev/null 2>&1
    fi
    "$tools/apksigner" sign --v4-signing-enabled false --ks "$keystore" --ks-pass pass:android --key-pass pass:android \
        --out "$target" "$work/aligned.apk"
    ;;
*)
    fail "usage: build.sh test | apk <out.apk>"
    ;;
esac
