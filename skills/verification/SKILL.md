---
name: verification
description: Use before saying done, closing a task, or trusting a prior run — requires evidence after the last edit and the SisuMacDroid Finder/phone checklist.
---

# Verification

Evidence must be produced **after the last edit**. A prior run, a typed "works",
or a Mac-only screenshot is not evidence for file or device state.

## Minimum

- `./scripts/gate.sh` exits 0 after the last edit. Paste its last lines and the
  test count. If it did not run, the task is not done.
- FSKit runtime changes need a signed build: run `scripts/build-app-signed.sh`,
  install the `/Applications` copy, and confirm FSClient reports the installed
  appex path. The gate builds unsigned.
- List skipped checks and why. "No phone attached" is a skip, not a pass.
- A code or test edit made after the gate invalidates it. Rerun.

## Device checklist

Run every case the change can affect; run all of 1–10 for mount/transport/pause
changes.

1. Finder shows the volume under `/Volumes` with the expected stable name.
2. List a directory with >100 mixed files. No missing or duplicate names. Names
   with `'`, `"`, `$()`, newline, leading `-`, composed/decomposed Unicode, and
   invalid UTF-8 round-trip or fail visibly.
3. Copy Mac → phone: size and checksum match. Overwrite an existing file. Copy a
   file with xattrs (quarantine) in Finder. Cancel mid-copy in Finder: the old
   file is still readable; no `.sisumacdroid-*` or `._*` file on the phone.
4. Copy phone → Mac: size and checksum match; open a photo and a document.
5. Move within the phone: instant, not a download+upload; source gone, target
   correct. Move a folder.
6. Delete a file and a non-empty folder: gone, nothing outside the volume touched.
   Finder warns that delete is immediate (there is no Trash on the volume).
7. Pause: volume unmounts; Android Studio `adb devices` and logcat still work;
   no extra driver entry; resume remounts. Repeat from the menu and the CLI.
8. Unplug/replug and sleep/wake: bounded backoff, one mount, no zombie, no stale
   handle. Eject in Finder does not auto-remount until replug/explicit mount.
9. Quit/relaunch: no stale mount; remount clean. Kill the daemon: volume fails
   visibly or unmounts; no third state.
10. Clipboard: copy on Mac, paste on phone. Disable the companion: file I/O is
    unaffected and the menu says clipboard unavailable. Logs contain no text.
11. MTP: repeat 1–8 with USB debugging off. A read-only device mounts read-only.
    With ADB on, `sisumacdroid-adbprobe mtp-smoke <sidecar> - <folder>
    --skip-adb-guard` exercises every store write inside an existing scratch folder.
12. Android Studio, logcat, and `flutter run` while mounted: no interference.
    If a conflict appears, pause fixes it; record exactly what was running.
13. Run `scripts/adb-coexistence-spike.sh`. With Studio running it borrows 5037
    and skips the restart check; without it uses a private 5038. Confirm no
    server is stopped and the device list is unchanged after pause.
14. ADB: `sisumacdroid-adbprobe list - /sdcard` and `read - <path>`; compare
    bytes and confirm a missing path fails.
15. MTP (phone unlocked, File transfer): `sisumacdroid-adbprobe
    mtp-list <sidecar> - /` refuses while ADB is online; with
    `--skip-adb-guard`, `mtp-list` matches `list - /sdcard` and `mtp-read`
    bytes equal `read - <path>`. Quit Image Capture/Photos first.

Record: macOS version, phone model and Android version, transport, mount name,
app build, exact commands, and which cases ran. Never claim a case you did not
run.
