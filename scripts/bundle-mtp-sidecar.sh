#!/usr/bin/env bash
# Xcode build phase: builds the release MTP sidecar (no test features) and
# places it in SisuMacDroid.app/Contents/Helpers, signed like the app when the
# build signs.
set -euo pipefail

export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is not on PATH; install Rust via rustup" >&2; exit 1; }

manifest="$SRCROOT/Sources/SisuMacDroidMTP/Cargo.toml"
cargo build --release --manifest-path "$manifest"

helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$helpers"
cp -f "$SRCROOT/Sources/SisuMacDroidMTP/target/release/sisumacdroid-mtp" "$helpers/sisumacdroid-mtp"

if [[ "${CODE_SIGNING_ALLOWED:-NO}" == "YES" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp=none \
        --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$helpers/sisumacdroid-mtp"
fi
