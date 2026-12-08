# Outstanding — open only

Delete an item when resolved. Priority order; highest first. Touches are real
paths (planned until created). Depends on is the item number.

## 1. Pause, resume, eject, login item
Touches: app, CLI, daemon state, FS lifecycle, app bundle. Depends: none.
Acceptance: replace the spike window with the menu bar/login item; one pause
path (releases MTP too); persisted across reboot; Finder eject respected; clean
quit; no zombie mount after daemon kill; Android Studio unaffected; a busy
volume at Unmount keeps serving and says why.

## 2. Clipboard bridge and companion
Touches: `companion/`, daemon bridge, app setting. Depends: 1. Acceptance:
opt-in, Mac → phone paste works, unavailable state is clear, file I/O unaffected,
no clipboard text in logs. Extend `scripts/gate.sh` for companion tests.

## 3. Reconnect and lifecycle hardening
Touches: daemon reconnect, FS lifecycle, tests. Depends: 1. Acceptance:
unplug/replug, sleep/wake, server restart, MTP replug and `device_reset`
reopen; bounded backoff; no duplicate mount; no stale handle; status visible in
menu/CLI; the first access after mount is not slow (one cold `ls` took ~20 s).

## 4. Onboarding and error surfaces
Touches: app, `companion/` install flow. Depends: 1, 2. Acceptance: user can
enable the File System Extension in System Settings, authorize ADB, pair Wi-Fi,
install the companion, and understand pause, permanent delete, read-only
mounts, locked-phone (no MTP storage), and MTP held by another app without
reading source. Finder delete is immediate (no `.Trashes`); say so once.
