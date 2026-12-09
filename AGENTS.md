# AGENTS.md — SisuMacDroid

A macOS menu-bar driver that mounts one Android phone's shared storage as a
Finder volume over ADB (USB or Wi-Fi) or MTP (USB), coexists with app debugging,
and offers opt-in Mac → Android clipboard sync.

Contract layers: process and safety come from the omp system prompt. This file
owns product facts, the gate, hotspots, and key paths. `.ai_context/INDEX.md`
is the router. `CLAUDE.md` is exactly `@AGENTS.md`; `.omp/AGENTS.md` links here.

## Product invariants

1. **Finder is the interface.** The phone appears as a normal volume under
   `/Volumes` and is used through Finder. A custom file browser is not the
   primary path. If Finder cannot do it, it is not done.
2. **Shared storage only.** The volume root is user storage (`/sdcard` over ADB,
   exposed storage over MTP). Never expose `/`, `/data`, `/system`, or
   app-private directories. Clamp every path under the root: reject `..`,
   absolute device paths, and symlink escapes.
3. **One device, one transport, one mount.** Auto order: USB ADB, Wi-Fi ADB
   (Android 11+ wireless debugging), USB MTP. A manual choice is honored, never
   silently overridden. Never mount one storage twice or mutate it through two
   transports at once; switch only after a clean unmount. Wi-Fi means ADB over
   the LAN, not an SMB/WebDAV share.
4. **Debugging wins.** The driver is a guest of the user's Android tooling. It
   never kills or restarts the adb server; if none is listening it may start one
   with the configured platform-tools binary and then never stops it. It never
   runs global device-state commands (`adb usb`, `tcpip`, `root`, `remount`) and
   never disconnects a transport it cannot prove it owns alone. Device work goes
   through its native host-protocol client, not the adb CLI. Pausing leaves no
   extra ADB device entry visible to Android Studio. It owns only its shell
   sessions, wireless endpoints it connected, forward/reverse mappings,
   companion process, and MTP session.
5. **Pause is one path.** Menu, CLI, and auto-pause all call the same daemon
   pause: stop new work, finish or abort transfers safely, remove only owned
   mappings/sessions, release MTP, unmount. Pause is remembered across reboots
   until explicit resume. It must not kill adb.
6. **Background, not busy.** Login item, no Dock icon, event-driven device
   detection, no idle polling hot loop, no directory walk at mount time. Read a
   directory only when Finder opens it.
7. **No data loss and no lying.** Stream in bounded chunks; never buffer a whole
   file in RAM. Moves within the phone are server-side. Write to a temp object
   and replace the target; if the transport cannot replace atomically, keep the
   old file recoverable rather than truncating it, and report failure. Delete is
   permanent (Android has no Trash); say so once. Never report success for an
   operation the transport did not complete.
8. **Clipboard is one-way, opt-in, local.** Mac → Android text only, through the
   companion app. Phone → Mac reads are out of scope (Android 10+ blocks
   background clipboard reads). Without the companion, the menu says so; file
   I/O is unaffected. Never log clipboard contents.
9. **No zombie mounts.** If the daemon dies or the app quits, the volume
   unmounts or operations fail visibly; a mounted volume backed by nothing is a
   bug. Device gone → unmount. Device back, not paused/ejected → remount once,
   with bounded backoff.
10. **Privacy.** No analytics, no cloud, no network beyond the phone's LAN and
    loopback. Logs live under `~/Library/Logs/SisuMacDroid`, rotate, and never
    contain file contents, clipboard text, or adb key material.

## Architecture (decided)

- Swift 6 app shell plus an FSKit file-system extension. The Xcode app and
  extension target macOS 27.0: `FSClient.mountSingleVolume` is 27.0 and path-URL
  resources are 26.0. The SwiftPM core stays 15.4+. The app is a login-item
  menu bar (`LSUIElement`); `DriverController` owns pause/mount/eject/reconnect
  and the CLI reaches it over a 0600 Unix socket. Entitlements, enablement, a
  writable `/Volumes` mount over ADB and MTP, Finder copy/move/delete, eject,
  pause/resume, and remount after replug or wake are proven.
- The Xcode project is generated from `project.yml` by XcodeGen. Edit the spec
  and run `xcodegen`; never hand-edit `SisuMacDroid.xcodeproj`, generated
  plists, or vendored helpers.
- ADB device work uses a native host-protocol client over the existing server
  socket (`Sources/SisuMacDroidDaemon/Transport/ADB/`). It never invokes the adb
  CLI for device operations, never sends `host:kill`, and disconnects only
  wireless endpoints it connected and recorded. Starting a missing server with
  the configured platform-tools binary is allowed; the driver never stops it.
  File access uses sync LIST/RECV/STAT/SEND plus fixed shell-v2 `xargs -0`
  templates with paths on stdin; names never enter a command string.
- The FSKit extension is a **thin shim**: it owns the volume and POSIX semantics,
  no transport, no device state, no file-content cache. Item operations go over
  a versioned local IPC call to the daemon.
- The daemon owns the single active transport, sessions, pause state,
  reconnection, and the clipboard bridge. One pause state per machine.
- MTP is one non-thread-safe session, serialized. ADB work has bounded
  concurrency. No transport call blocks the FS queue indefinitely; use timeouts
  and cancellation.
- MTP sits behind a transport adapter: the Rust sidecar `sisumacdroid-mtp`
  (`mtp-rs`) in `Sources/SisuMacDroidMTP/`; Swift never links USB MTP code
  directly. Details in `.ai_context/mtp-transport.md`; record a change there.
- One device at a time. A second attached phone is listed, not auto-mounted.
- The volume name is stable per device for the life of the install. Name
  collisions get a suffix; never rename or replace a live mount.

Layout (source wins):

```text
Sources/SisuMacDroidCore/      transport selection, device path safety, errors
Sources/SisuMacDroidDaemon/    pause state; VolumeService; ADB and MTP stores
Sources/SisuMacDroidADBProbe/  native ADB probe CLI for device diagnostics
Sources/SisuMacDroidApp/       menu bar; FSKit mount backend for DriverController (Xcode)
Sources/SisuMacDroidFS/        FSKit extension, thin IPC shim (Xcode)
Sources/SisuMacDroidCLI/       `sisumacdroid` status|mount|eject|pause|resume
Sources/SisuMacDroidMTP/       Rust MTP sidecar (cargo)
companion/                     Android clipboard companion (build.sh test|apk)
Tests/                         XCTest for Core and Daemon
project.yml                    XcodeGen source for app + extension
scripts/gate.sh                guard + cargo checks + SwiftPM tests + unsigned Xcode build
scripts/build-app-signed.sh    on-demand signed build for device runs
scripts/adb-coexistence-spike.sh  live ADB coexistence harness
.omp/hooks/                    omp pre-tool guard (rules in lib/guard-rules.ts)
```

## Gate

- Command: `./scripts/gate.sh`. Runs the secret-scan tests and a whole-tree
  scan (`scripts/secret_scan.py`), the tool-guard rule tests (`node --test`),
  cargo fmt/clippy/test for the MTP sidecar, SwiftPM build and tests, then
  generates and builds the Xcode app unsigned.
  Writes `.gate/receipt` (hash from `scripts/source-hash.sh`) only on full green.
- Pre-commit hook (`.githooks/pre-commit`; install per clone with
  `git config core.hooksPath .githooks`, which the gate requires): every commit
  gets a staged-content secret scan; a staged change under `Sources/`, `Tests/`,
  `scripts/`, `companion/`, `.omp/hooks/`, `Package.*` or `project.yml` needs a fresh green
  receipt. Docs-only commits are exempt from the receipt.
- Not covered: FSKit runtime needs a signed app. Run
  `scripts/build-app-signed.sh`, install the app, and verify the enabled module
  path is the installed appex. Signing needs provisioning updates.
- Device evidence: Finder- and phone-visible changes need the device checklist
  in `skills/verification/SKILL.md` (mount, list, copy down/up, move, delete,
  pause, resume, unplug/replug, Android Studio coexistence). No phone attached →
  say so; do not claim it verified.
- Docs: `.ai_context/INDEX.md`, `.ai_context/mount-and-transport.md`,
  `.ai_context/mtp-transport.md`, `skills/verification/SKILL.md`,
  `skills/task-lifecycle/SKILL.md`. No README yet; add one when the app ships.
- Tool guard (`.omp/hooks/pre/repo-guard.ts`): omp hard-blocks agent tool calls
  that break the hard rules — adb global-state subcommands and fastboot, adb key
  paths, `pkill`/`killall`/`launchctl stop`, and git sweeps (`add -A`/`.`,
  `commit -a`, `reset --hard`, force push, `clean -f`, `stash`). A new hard rule
  that agents can break from a shell belongs in `lib/guard-rules.ts` with a test.
  The user can still run a blocked command with `!`.
- No stop hook: ending while red is an agent obligation, not enforced.
- A lowered test floor needs a written reason in the commit.

## Hard rules

- **Layering.** UI, CLI, and the FS extension call the daemon API. Only the
  daemon talks to adb, MTP/USB, or the clipboard bridge. Shared types live in
  Core. A direct transport call from a UI or FS path is a bug.
- **adb keys.** Never read, copy, generate, or delete `~/.android/adbkey*` or
  adb authorization state. The adb server owns authentication. Do not make the
  phone show a new authorization prompt as a side effect.
- **File names are untrusted bytes.** Never interpolate a Finder-provided name
  into a shell string. Build transport commands from a fixed grammar or a
  protocol; test names with `'`, `"`, `$()`, newlines, leading `-`, composed and
  decomposed Unicode, and invalid UTF-8. Skip line-oriented parsing for names.
- **Never destructive outside the root.** No phone-wide `rm -rf`, no fastboot,
  no partition or factory-reset commands, no writes outside mounted shared
  storage. Destructive device state needs the user's confirmation in-session.
- **Shared processes.** Never `pkill`/`killall` adb, Java, Android Studio,
  emulators, or launchd services.
- **Logs.** Expected control flow (cancel, locked phone, unsupported name) is
  not logged.

## Key paths

| Need | Open |
| --- | --- |
| Orientation, next work | `.ai_context/INDEX.md`, GitHub issues (the one backlog) |
| Transport selection, pause, mount semantics | `.ai_context/mount-and-transport.md` (one section) |
| Cascade, do-not-touch | `.ai_context/risks.md` matching row |
| Gate | `scripts/gate.sh` |
| Xcode app + extension | `project.yml`, `Sources/SisuMacDroidApp/`, `Sources/SisuMacDroidFS/` |
| Signed device build | `scripts/build-app-signed.sh` |
| ADB client, file transport, live harness | `Sources/SisuMacDroidDaemon/Transport/ADB/`, `scripts/adb-coexistence-spike.sh` |
| Volume write semantics, FSKit result | `.ai_context/mount-and-transport.md` §5, §8 |
| Verify visible behavior | `skills/verification/SKILL.md` |
| Task procedure | `skills/task-lifecycle/SKILL.md` |
