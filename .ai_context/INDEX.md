# SisuMacDroid — AI Context Index

> The only file read in full every session. Router only; source wins.

## NEXT

- Menu bar app, CLI, one pause path (persisted), Finder eject, clean quit,
  stale-mount sweep, single instance, and event-driven reconnect (USB/adb
  track/sleep/wake, MTP session loss, MTP→ADB switch) are live-verified (#1, #3).
- Clipboard companion (#2) and Setup window (#4) are shipped. Next: prove Wi-Fi
  pairing and the Wi-Fi mount on a LAN where the Mac can reach the phone (risks).
- Blockers: Android MTP responder wedge (cause unknown, replug clears; risks);
  wireless ownership and Studio stamp unproven live.

## Read-Next

| Task | Load |
| --- | --- |
| Pick next work | GitHub issues (`gh issue list`; lowest open number first) |
| Transport, pause, mount semantics | `.ai_context/mount-and-transport.md` (one section) |
| Verify | `scripts/gate.sh`, then `skills/verification/SKILL.md` |
| Finder/phone-visible change | `skills/verification/SKILL.md` §Device checklist |
| Cascade or do-not-touch | `.ai_context/risks.md` matching row |
| Core API or state machine | `Sources/SisuMacDroidCore/`, `Sources/SisuMacDroidDaemon/` |
| ADB coexistence, sync transport | `.ai_context/adb-transport.md`; `Sources/SisuMacDroidDaemon/Transport/ADB/` |
| MTP sidecar and adapter | `.ai_context/mtp-transport.md`; `Sources/SisuMacDroidMTP/`, `Sources/SisuMacDroidDaemon/Transport/MTP/` |
| Xcode app or FSKit extension | `project.yml`, `Sources/SisuMacDroidApp/`, `Sources/SisuMacDroidFS/` |
| FSKit spike details | `.ai_context/mount-and-transport.md` §8 |
| Signed device build | `scripts/build-app-signed.sh` |

Never session-load: `archive/`, `.build/`, package checkouts, the generated
`.xcodeproj`, the whole backlog, or more than one plan/module design.

## App

A menu-bar driver that mounts one Android phone's shared storage as a Finder
volume over ADB (USB or Wi-Fi) or MTP (USB), stays out of the way of app
debugging, and offers opt-in Mac → Android clipboard sync. The FSKit shell, ADB
coexistence, and a writable ADB/MTP volume are proven; pause/menu bar is next.

## Stack

Swift 6 package: Core + Daemon (macOS 15.4), native ADB host client (sync +
shell v2), MTP adapter over the Rust `sisumacdroid-mtp` sidecar (`mtp-rs`),
`VolumeService` + loopback IPC to the extension,
`sisumacdroid-adbprobe` diagnostic. Xcode app + FSKit extension target macOS
27.0, generated from `project.yml`. Gate is `scripts/gate.sh` (cargo
fmt/clippy/test, SwiftPM tests, unsigned Xcode build); signed device builds use
`scripts/build-app-signed.sh`.

## Layout (source wins)

```text
Sources/SisuMacDroidCore/     transport selection, device path safety, errors
Sources/SisuMacDroidDaemon/   pause state; Transport/ADB/, Transport/MTP/
Sources/SisuMacDroidADBProbe/ native ADB probe CLI
Sources/SisuMacDroidApp/      menu bar, FSKit mount backend, serves the volume (Xcode)
Sources/SisuMacDroidFS/       FSKit extension: thin IPC shim (Xcode)
Sources/SisuMacDroidCLI/      `sisumacdroid` status|mount|eject|pause|resume
Sources/SisuMacDroidMTP/      Rust MTP sidecar (cargo; target/ ignored)
companion/                    Android clipboard companion; `build.sh test|apk`
Tests/                        XCTest for Core and Daemon
project.yml                   XcodeGen source for app + extension
scripts/gate.sh               cargo checks + SwiftPM tests + unsigned Xcode build
scripts/build-app-signed.sh   signed device build
scripts/adb-coexistence-spike.sh  live ADB harness
```

## Owners

- Mount/volume semantics: FSKit extension + the daemon API; one owner of that contract.
- ADB client and server coexistence: daemon; the adb server is borrowed, never owned.
- Transport selection, pause state, reconnect: daemon.
- Xcode project shape: `project.yml`; never the generated `.xcodeproj`.
- Clipboard: daemon + companion; Mac → Android only.
- Gate: `scripts/gate.sh`. Context: `AGENTS.md`; this file only routes.

## Rules

- Finder is the UI; no custom file browser.
- Shared storage only; never expose system or app-private paths.
- Never kill/restart adb or disconnect another tool's connection.
- One pause path for menu, CLI, and auto-pause.
- No whole-file RAM buffering; no fake success.
- Edit `project.yml`, run `xcodegen`; never hand-edit the generated project.
