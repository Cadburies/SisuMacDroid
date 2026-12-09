#!/usr/bin/env bash
# The one gate. Green only when build + tests pass after the last edit.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { printf 'gate: %s\n' "$*" >&2; exit 1; }

[[ -f Package.swift ]] || fail "no Package.swift; the package scaffold is missing"
command -v swift >/dev/null 2>&1 || fail "swift is not on PATH"
[[ -d Tests ]] || fail "no Tests directory; a gate without tests is not green"
command -v xcodegen >/dev/null 2>&1 || fail "xcodegen is not on PATH; brew install xcodegen"
[[ -f project.yml ]] || fail "no project.yml; the Xcode app cannot be generated"
command -v cargo >/dev/null 2>&1 || fail "cargo is not on PATH; install Rust via rustup"
command -v node >/dev/null 2>&1 || fail "node is not on PATH; the agent tool-guard tests need Node 22.18+"
[[ "$(git config core.hooksPath)" == ".githooks" ]] || fail "pre-commit hook not installed; run: git config core.hooksPath .githooks"

# Secrets, credential files, hidden unicode: scanner tests, then the whole tree.
python3 scripts/test_secret_scan.py
python3 scripts/secret_scan.py

# Agent tool guard (.omp/hooks): rule tests.
node --test .omp/hooks/lib/guard-rules.test.ts

# Clipboard companion (Android): wire-format tests in plain Java. The APK
# itself is built by the Xcode step below and bundled into the app.
companion/build.sh test

# MTP sidecar: lint + tests, then the virtual-device build the Swift tests drive.
mtp=Sources/SisuMacDroidMTP/Cargo.toml
cargo fmt --manifest-path "$mtp" --check
cargo clippy --manifest-path "$mtp" --all-targets -- -D warnings
cargo clippy --manifest-path "$mtp" --all-targets --features virtual-device -- -D warnings
cargo test --manifest-path "$mtp" --features virtual-device
cargo build --manifest-path "$mtp" --features virtual-device

swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors

xcodegen generate -q
xcodebuild \
    -project SisuMacDroid.xcodeproj \
    -scheme SisuMacDroidApp \
    -configuration Debug \
    -derivedDataPath .build/xcode-gate \
    CODE_SIGNING_ALLOWED=NO \
    build -quiet

# Receipt: written only here, only on full green. The pre-commit hook checks it.
mkdir -p .gate
cat > .gate/receipt <<EOF
result: green
failures: 0
ran_at: $(date -u +%Y-%m-%dT%H:%M:%SZ)
source_hash: $(scripts/source-hash.sh)
EOF
printf 'gate: green\nreceipt: %s\n' "$(grep '^source_hash:' .gate/receipt)"
