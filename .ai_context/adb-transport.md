# ADB transport

Warm file. Load when working on ADB. Rules are in `AGENTS.md`; mount and pause
semantics are in `mount-and-transport.md`.

## 1. Coexistence

The adb server is shared infrastructure. Basic rules:

- May: query devices, open shell/exec streams, push/pull, and add forward/reverse
  mappings on ports the driver chose and verified unused.
- Must never: `kill-server`, replace a running server of another version,
  `disconnect` a transport not provably driver-only, `usb`, `tcpip`, `root`,
  `remount`, uninstall unrelated packages, or reboot.
- Chosen mechanism: a native host-protocol client
  (`Sources/SisuMacDroidDaemon/Transport/ADB/`) speaks the existing server
  socket. It never invokes the adb CLI for device work, never sends `host:kill`,
  and opens one socket per host operation or shell stream. A mismatched CLI is
  not in the driver's path.
- If no server is listening, the daemon may start one with the configured
  platform-tools binary; once started, it never stops it. If a server is already
  listening, it never starts or kills it.
- Discovery is Bonjour/mDNS (`_adb-tls-connect._tcp`) plus user-entered
  host:port. Never scan the LAN. Pairing is user-initiated: the phone shows a
  code, the user enters it; never pair silently or replay a code.

Wireless duplicate-entry requirement: while paused, no extra ADB device entry
may remain visible to other tools. The client records only endpoints it
connected after confirming they were absent; `release()` disconnects those and
nothing else. Unit tests cover pre-existing endpoints. Live wireless is pending;
verify it before claiming pause is clean on Wi-Fi.

Driver-owned resources, released on pause and by the OS after a crash:
- shell/exec sessions;
- wireless endpoints this client connected and recorded;
- forward/reverse mappings on ports recorded in the daemon state;
- the companion process start intent (the package stays installed);
- not the adb server.

Every host operation opens a fresh connection; a long-running shell stream owns
its socket. If the server restarts externally, in-flight work fails with a
retryable error and the next operation reconnects with bounded backoff. Do not
unmount solely because the server restarted. After the timeout, follow the
zombie-mount rule.

## 2. Spike result (proven 2026-12-04)

`scripts/adb-coexistence-spike.sh` against an authorized Samsung SM-S928U1 over
USB:

- Private 5038 server: protocol version 41, `host:devices-l`, shell echo, and a
  concurrent `adb logcat` stream (~14 MB) that stayed alive while the native
  client listed and shelled. Pause left the device list unchanged. Killing and
  restarting the private server produced `ERR` then `OK` recovery from the same
  client.
- Existing-5037 mode borrowed a running server for the same checks and left it
  running; it never starts, stops, or restarts 5037. The harness's own server is
  only on 5038 and is stopped by its trap.
- Android Studio was not running; the concurrent `adb logcat` is the
  second-client proof. Re-run the harness with Studio/logcat for the final
  Studio stamp.
- Live wireless was not available. Connect/disconnect ownership is unit-tested;
  exercise it on a wireless device before relying on pause there.

## 3. File transport

- `ADBFileTransport` selects an explicit serial, or exactly one online
  device. No device, multiple online devices, unauthorized, and offline are
  typed errors. `ADBRemoteStore` adapts it to `RemoteStore`.
- Device access is `host:transport:<serial>` then `sync:` for LIST/RECV/STAT/SEND v1
  with length-prefixed names. `.`/`..` are filtered. Names must be UTF-8 with no
  NUL; invalid names fail the listing rather than being renamed. adbd sends
  LIST's `DONE` as a full 20-byte dent record (RECV's `DONE` is 8); the client
  drains it or the next request on the socket reads stale zeros.
- A listing with no records at all (a real directory always yields `.`) is
  checked with STAT: missing → `notFound`, file → `notDirectory`, directory →
  empty. v1 STAT cannot report permission errors.
- Paths are clamped under `/sdcard` (configurable root) and limited to the sync
  1024-byte path field. One socket per operation. List retries on connection
  errors/timeouts; read retries only before the first chunk so bytes cannot be
  duplicated.
- Server bootstrap: probe `host:version`; if the server is absent, run
  `adb -P <port> start-server` once, then wait for readiness. An existing server
  is never started or stopped; no server is ever stopped.
- Probe commands: `sisumacdroid-adbprobe list - /sdcard` and
  `read - /sdcard/...`. They auto-start a missing server.
- Verified live 2026-12-07 on SM-S928U1 (USB, auto-started 5037 server):
  `/sdcard` and `DCIM/Camera` (111 entries) listed; a 5.5 KB PDF and a 50 MB
  video read byte-identical to `adb pull` (50 MB in 0.27 s); missing dir,
  file-as-dir, missing file, `/data` clamp, and an empty dir all map correctly.
  Non-ASCII names (`日本語.txt`, `Café.txt`) verified live 2026-12-08.

Writes (live-verified 2026-12-08, SM-S928U1, toybox 0.8.13, Android 17):

- Upload: sync SEND/DATA/DONE(mtime) to `.sisumacdroid-<uuid>.part` in the
  target folder, then `mv -f -T` over the target (one rename(2)). The parent is
  STATed first because SEND would create missing parents.
- Mutations and queries run over shell v2 (`shell,v2,raw`, adbd feature
  `shell_v2`) as fixed `xargs -0` templates with NUL-separated paths on stdin;
  names never appear in a command string. Templates: `mkdir`, `rm`, `rmdir`,
  `mv -f -T`, ranged `dd … skip=<n>`, `touch -c -m -d @<secs.nanos>` behind an
  existence check, `stat -f -c '%S %b %a'` (free space, cached 5 s).
- toybox quirks: `mv a A` on casefold storage exits 0 and does nothing, so a
  case-only rename goes through a private name; `touch -c` succeeds on a
  missing path, hence the existence check.
- MediaProvider's FUSE refuses FAT-reserved characters in names (EACCES from
  `mv`); the volume rejects them up front with EINVAL.
