#!/usr/bin/env bash
# ADB coexistence spike. Uses a private test server when 5037 is free; if 5037
# is already running (for example Android Studio), it borrows that server and
# never starts, stops, or restarts it.
set -euo pipefail
cd "$(dirname "$0")/.."

ADB="${ADB:-$HOME/Library/Android/sdk/platform-tools/adb}"
PROBE=".build/debug/sisumacdroid-adbprobe"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

command -v "$ADB" >/dev/null 2>&1 || fail "adb not found at $ADB"

OWN_SERVER=1
if lsof -nP -iTCP:5037 -sTCP:LISTEN >/dev/null 2>&1; then
    PORT=5037
    OWN_SERVER=0
    echo "server=existing-5037 (no lifecycle or restart checks)"
else
    PORT="${ADB_SPIKE_PORT:-5038}"
    [[ "$PORT" != "5037" ]] || fail "refusing to start the default adb server"
    if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        fail "port $PORT is in use; set ADB_SPIKE_PORT to a free port"
    fi
fi

TMP=$(mktemp -d)
cleanup() {
    if [[ "$OWN_SERVER" == 1 ]]; then
        "$ADB" -P "$PORT" kill-server >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

swift build --product sisumacdroid-adbprobe >/dev/null
if [[ "$OWN_SERVER" == 1 ]]; then
    "$ADB" -P "$PORT" start-server >/dev/null
    sleep 1
fi

SERIAL="$("$ADB" -P "$PORT" devices -l | awk 'NR > 1 && $2 == "device" { print $1; exit }')"
[[ -n "$SERIAL" ]] || fail "no authorized USB device; attach one and accept USB debugging"
echo "device=$SERIAL"
echo "server_owned=$OWN_SERVER"

echo "--- version ---"
"$PROBE" --port "$PORT" version

echo "--- devices ---"
"$PROBE" --port "$PORT" devices

echo "--- shell ---"
"$PROBE" --port "$PORT" shell "$SERIAL" "echo coexistence-shell-ok"

echo "--- concurrent logcat ---"
"$ADB" -P "$PORT" -s "$SERIAL" logcat -v brief > "$TMP/logcat.txt" 2>&1 &
LOG_PID=$!
sleep 1
"$PROBE" --port "$PORT" devices > "$TMP/devices-during.txt"
"$PROBE" --port "$PORT" shell "$SERIAL" "echo concurrent-ok" > "$TMP/shell.txt"
kill -0 "$LOG_PID" 2>/dev/null || fail "concurrent logcat exited during the probe"
kill "$LOG_PID" 2>/dev/null || true
wait "$LOG_PID" 2>/dev/null || true
[[ -s "$TMP/logcat.txt" ]] || fail "concurrent logcat produced no output"
grep -q "concurrent-ok" "$TMP/shell.txt" || fail "shell output missing"
echo "concurrent_logcat_bytes=$(wc -c < "$TMP/logcat.txt" | tr -d ' ')"

echo "--- pause stability ---"
"$ADB" -P "$PORT" devices > "$TMP/before.txt"
"$PROBE" --port "$PORT" shell "$SERIAL" "echo pause-check" >/dev/null
"$PROBE" --port "$PORT" pause
"$ADB" -P "$PORT" devices > "$TMP/after.txt"
diff -u "$TMP/before.txt" "$TMP/after.txt" >/dev/null || fail "pause changed the device list"
echo "device_entries_unchanged=yes"

if [[ "$OWN_SERVER" == 1 ]]; then
    echo "--- server restart ---"
    "$PROBE" --port "$PORT" watch 12 1 > "$TMP/watch.txt" 2>&1 &
    WATCH_PID=$!
    sleep 1
    "$ADB" -P "$PORT" kill-server >/dev/null 2>&1 || true
    sleep 2
    "$ADB" -P "$PORT" start-server >/dev/null
    wait "$WATCH_PID" || true
    grep -q '^ERR' "$TMP/watch.txt" || { cat "$TMP/watch.txt"; fail "no server-loss error observed"; }
    grep -q '^OK' "$TMP/watch.txt" || { cat "$TMP/watch.txt"; fail "client did not recover"; }
    echo "recovered_after_restart=yes"
else
    echo "restart_skipped=existing_server"
fi

if pgrep -f "Android Studio" >/dev/null 2>&1; then
    echo "studio_running=yes (real coexistence still needs a Studio logcat check)"
else
    echo "studio_running=no (concurrent adb logcat used as the second client)"
fi

echo "ADB coexistence spike: PASS"
