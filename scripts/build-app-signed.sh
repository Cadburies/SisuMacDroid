#!/usr/bin/env bash
# On-demand signed build for FSKit runtime checks. Not part of the gate.
# --install copies it to /Applications and points FSKit at that copy (a
# build-path appex registered by Xcode otherwise keeps serving old code).
set -euo pipefail
cd "$(dirname "$0")/.."

command -v xcodegen >/dev/null 2>&1 || {
    echo "xcodegen is not on PATH; brew install xcodegen" >&2
    exit 1
}

xcodegen generate -q
xcodebuild \
    -project SisuMacDroid.xcodeproj \
    -scheme SisuMacDroidApp \
    -configuration Debug \
    -derivedDataPath .build/xcode-signed \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    build

built="$(pwd)/.build/xcode-signed/Build/Products/Debug/SisuMacDroid.app"
printf 'signed app: %s\n' "$built"

[[ "${1:-}" == "--install" ]] || exit 0

installed=/Applications/SisuMacDroid.app
if pgrep -x SisuMacDroid >/dev/null; then
    echo "SisuMacDroid is running; quit it from the menu bar, then re-run --install" >&2
    exit 1
fi
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
rsync -a --delete "$built/" "$installed/"
pluginkit -r "$built/Contents/Extensions/SisuMacDroidFS.appex" 2>/dev/null || true
"$lsregister" -u "$built" 2>/dev/null || true
"$lsregister" -f "$installed"
pluginkit -a "$installed/Contents/Extensions/SisuMacDroidFS.appex"
pluginkit -m -v -i com.frikolivier.SisuMacDroid.FSKitExtension
printf 'installed: %s\n' "$installed"
