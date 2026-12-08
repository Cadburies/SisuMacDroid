#!/usr/bin/env bash
# On-demand signed build for FSKit runtime checks. Not part of the gate.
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

printf 'signed app: %s\n' "$(pwd)/.build/xcode-signed/Build/Products/Debug/SisuMacDroid.app"
