# Mount and transport decisions

Warm file. Load one section, not the whole file. Rules are in `AGENTS.md`; this
file holds the state machines and semantics source cannot make obvious.

## 1. Transport selection

| UI label | Mechanism | When |
| --- | --- | --- |
| USB (ADB) | adb transport over USB | USB debugging authorized; preferred |
| Wi-Fi (ADB) | adb over TCP via Android 11+ wireless debugging | no USB ADB; same LAN |
| USB (MTP) | MTP over USB | ADB unavailable/unauthorized, or user pins MTP |

Auto order: USB ADB > Wi-Fi ADB > USB MTP. Do not create a Wi-Fi ADB transport
while the same phone is reachable over USB ADB; that creates a second device
entry for other tools. Manual pin disables auto; if it fails, show the error and
keep the last healthy mount. Pinned Wi-Fi while USB ADB is reachable is rejected
with an explanation, not silently switched to USB. Switching transports unmounts
first.

Wi-Fi pairing (#4): Setup sends `host:pair:<code>:<ip:port>` to the adb
server, which answers OKAY and then OKAY/FAIL plus a message. The endpoint
comes from the user or a one-shot Bonjour resolve of `_adb-tls-pairing._tcp`
(no connection to the phone). The driver keeps no pairing state and connects
nothing; adb or Studio brings the phone online. When one phone is listed
over both USB and Wi-Fi, the USB entry is mounted. `Unable to start pairing
client` means adb could not reach the port (LAN isolation).

MTP mounts read-only when the device reports no write support. It must not fail
or fake writes.

## 2. ADB coexistence and file transports

The ADB server is borrowed infrastructure. Full rules, spike evidence, and the
sync/shell transport are in `.ai_context/adb-transport.md`. In short: never
kill or restart the server, never disconnect another tool's transport, start one
only when none is listening, and never stop it.

MTP is a Rust sidecar behind `MTPFileTransport`; protocol, guard, name,
date, and error rules are in `.ai_context/mtp-transport.md`. Both sit behind
`RemoteStore` (`ADBRemoteStore`, `MTPRemoteStore`); `PhoneConnector` picks one.

## 3. Pause / resume / eject

States: `active` | `paused` | `ejected` | `offline` | `failed`. Owner:
`DriverController` (`Sources/SisuMacDroidDaemon/Driver/`); menu, CLI, and
device events call it, one operation at a time.

- Pause: persist `paused` first (one flag per machine, `settings.json`),
  cancel retries, commit staged writes, force-unmount, release the transport.
  An unreadable settings file starts paused.
- Resume: clear the flag, then reconcile (mount if a phone is present). The
  transport pin is never changed by pause/resume.
- Eject (Finder or menu/CLI): unmount only; `ejected` until the phone leaves
  (replug) or an explicit Mount. A busy volume at menu/CLI Eject keeps serving
  and says why. Late unmount notices are checked against the live mount table
  when they run, so a pause→resume at the same path is not taken for an eject.
- Reconnect is event-driven (`DeviceWatcher`: IOKit USB interface
  add/remove, adb `host:track-devices`, MTP session-lost callback,
  sleep/wake). A failed automatic mount retries after 1, 2, 5, 15, 30 s, then
  waits for the next event. No polling while no phone is attached.
- Unplug or dead transport session: force-unmount, `offline`, reconcile.
- USB debugging appearing while mounted over MTP (auto, not pinned): clean
  unmount, remount over USB ADB; a busy volume defers the switch.
- Sleep: unmount before sleep; wake reconciles. Pause survives both.
- Quit: commit, unmount, release, off the main thread (Disk Arbitration asks
  this process to approve the unmount on its main run loop). Crash: ops fail
  ENOTCONN; the next launch force-unmounts leftover `sisumacdroid` mounts. The
  control socket is the single-instance lock: a second launch exits first.

Auto-pause (optional, off by default, not built): pause while Android Studio
is running or on a schedule. It must call the same pause path. Manual pause
always wins over auto-resume.

## 4. Mount lifecycle and names

- One volume per device under `/Volumes`; name `<Model> (<last4 serial>)`,
  stable across reconnects. Collision gets a suffix; never rename a live mount.
- The app/daemon initiates the mount; Finder "Connect to Server" is not a path.
- The FS extension receives a resource identifying the device and daemon
  endpoint. The endpoint is authenticated with a per-install token and bound to
  loopback only; the extension never listens. The app writes that config
  (`MountConfiguration`, 0600) to the app-group container
  `D6WY6A2237.com.frikolivier.SisuMacDroid`: the sandboxed extension cannot
  read the app's Application Support.
- Capabilities are honest: writable only if the active transport is writable;
  unknown free space is unknown, not zero. Item ids last one mount, so
  persistent object ids are not advertised (Finder would use `/.file/id=`).
- Free space matters: Finder refuses a copy onto a volume reporting 0 bytes.
- Unmount commits staged writes first. A busy volume at user Unmount keeps
  serving and reports why; quit/SIGTERM commits, then forces. No final name
  holds a partial object.

## 5. File semantics

- Item identity is a transport handle (MTP object id, ADB path); the Finder name
  is a display name. Never resolve an operation by re-parsing a display path
  when the transport has handles.
- Directory enumeration returns names and an attribute snapshot from one
  listing. Do not issue one round trip per child just to render a listing.
- Duplicate MTP names are real. Give every object a deterministic unique display
  name and keep the mapping; invalidate on external changes. Never drop one.
- Reads/writes use bounded buffers (target 1 MiB, tuned by measurement). Reads
  seek where the transport supports it; use MTP partial reads when available.
- Writes: temp object + replace. ADB renames atomically within shared storage.
  MTP without atomic replace keeps the old object under a recovery name until
  the new one is in place; a crash must not leave the only copy truncated.
- Move within the phone is server-side (`mv`/MTP move), not download+upload.
  Cross-volume moves are Finder's copy+delete.
- Delete is immediate. Never follow symlinks for delete. Refuse the root and any
  path outside it. A non-empty directory is deleted recursively only when Finder
  explicitly asks; POSIX unlink is not recursive.
- Symlinks in shared storage are not exposed; skip and log at debug. Never
  traverse one for a mutation.
- Names are UTF-8, no normalization on one side only. Reject `/` and NUL. Illegal
  or colliding transport names are errors; never silently rename a user file.
  Swift `String` equality is canonical: key identity maps and duplicate detection
  by UTF-8 bytes, never `Set<String>`/`Dictionary<String, …>`.
- No file-content cache. Attribute cache is short-lived and invalidated by every
  driver mutation, directory mtime change, external change, and reconnect.

Write path (decided, live-verified over ADB 2026-12-08):

- Writes spool to Mac disk (`~/Library/Caches/SisuMacDroid/spool/<volume>`,
  pread/pwrite) and commit at the final close, fsync, or reclaim. A new file
  touches the phone only at its commit. A failed fsync keeps the staged bytes;
  a failed final close returns the error to the writer and drops them (the
  volume shows the phone's copy again; a never-committed file disappears).
- A killed `cp` leaves its partial file under its name, as on any disk; Finder
  cancel deletes it.
- `._*` (kernel AppleDouble xattrs) and `.DS_Store` live Mac-side for the
  mount: readable, hidden from listings, never uploaded, lost at unmount.
  `.Trashes`, `.fseventsd`, `.Spotlight-V100` and similar are ENOTSUP, so
  Finder deletes immediately.
- Names Android storage refuses (`"*:<>?\|`, control characters, >255 bytes)
  fail with EINVAL before any upload. Lookups fold case and normalization like
  the phone's casefold storage; identity stays the exact bytes.
- Dates: ADB sets mtime at upload and with `touch` afterwards; MTP cannot (the
  date shows for the mount only). Creation/access/added dates are accepted, not
  stored; every reported date is the mtime. Finder aborts a copy when setting
  the creation date fails.
- Preallocation is an admission check against the phone's free space.

## 6. Clipboard bridge (shipped, #2)

- Direction: Mac → Android only. Text only. Phone → Mac is out of scope.
- Opt-in, off by default (`settings.json` `clipboardEnabled`). Install only
  after an alert naming the package; the APK streams into
  `cmd package install -r -S <size>` over shell-v2 stdin (nothing in /data/local/tmp).
- Channel: adb device service `localabstract:sisumacdroid-clipboard`, no
  forward/reverse mapping, no LAN. Frame `SMDC`, version 1, BE u32 length,
  UTF-8 (`ClipFrame.java` ↔ `ClipboardWire`); reply `OK` / `ERR <code>`.
  `bad-version` → offer reinstall of the bundled APK.
- Companion security: service exported for `am start-foreground-service`
  from shell, guarded by `android.permission.DUMP` (shell/system only); the
  socket accepts peer uid 2000 or root only.
- Android: closing a `LocalServerSocket` does not wake a blocked `accept()`
  and the name stays bound → next start fails "Address already in use".
  `onDestroy` wakes accept with its own connection first. Do not remove.
- Lifecycle: `ClipboardRelay` attaches to the mounted ADB phone; pause,
  unmount, MTP, disable, and quit stop the service. A send to a dead socket
  starts it once and waits ≤3 s; failures show in the menu, never loop.
- Pasteboard: `changeCount` polled at 0.75 s only while sync is ready (no
  macOS change notification); concealed/transient/auto-generated and file
  copies skipped; debounced 300 ms; >1 MiB cut at a UTF-8 boundary.
- APK: `companion/build.sh` (no Gradle; SDK platform/build-tools 36, any JDK
  17+); Xcode bundles it. Debug key under git-ignored `companion/build/`.

## 7. IPC and failure mapping

- Versioned framed protocol over loopback or app-group XPC; extension is the
  client. Include a protocol version and a per-install bearer token; bind
  loopback only.
- Every call has a deadline and is cancellable. Bounded queues; return
  EAGAIN/ENOSPC instead of growing memory.
- Map errors to POSIX: not found → ENOENT, unauthorized/locked → EACCES,
  transport gone → EIO/ENOTCONN, no space → ENOSPC, unsupported → ENOTSUP.
  Finder must not see success with zero bytes.

## 8. FSKit spike result (proven 2026-12-04)

- Xcode targets are macOS 27.0: `FSClient.mountSingleVolume` is 27.0 and
  path-URL resources are 26.0. The SwiftPM core remains 15.4+.
- Both restricted entitlements need provisioning profiles: the extension's
  `com.apple.developer.fskit.fsmodule` and the app's
  `com.apple.developer.fskit.mount`. Automatic signing with team D6WY6A2237 and
  `-allowProvisioningUpdates -allowProvisioningDeviceRegistration` created them.
- Enablement is a System Settings toggle under File System Extensions.
  `pluginkit -e use` alone leaves FSKit reporting disabled. The public app API
  only opens the pane; the spike's private fskitd/fskit_agent call is not
  shippable. Onboarding must open the pane and detect `isEnabled`.
- The app mounts an `FSPathURLResource` over the config file with
  `FSClient.mountSingleVolume`; the volume appears at `/Volumes/<name>`,
  read-only via `requestedMountOptions` (26.4) when the store is.
- Build products do not register with LaunchServices
  (`REGISTER_APP_WITH_LAUNCH_SERVICES=NO`). Install and register the
  `/Applications` copy; if a stale build plugin remains, unregister it and
  verify the module URL in FSClient.
- The volume implements `FSVolume.Handler` with `OpenCloseHandler`,
  `ReadWriteHandler` and `PreallocateHandler` (macOS 27). Results carry
  post-operation attributes that FSKit caches instead of calling getattr:
  directories and written files are re-read from the daemon's table (memory,
  no phone trip). Free space is `.noUpdate` except remove and replace, where
  `nil` makes FSKit re-read statfs. No xattr handler: Mac-local sidecars carry
  xattrs.
- Device evidence: run `/Applications/SisuMacDroid.app/Contents/MacOS/SisuMacDroid`
  from a shell; it mounts a present phone at launch and prints `MOUNTED <path>
  <transport>` per mount; SIGTERM prints `UNMOUNTED` or `UNMOUNT_FAILED …`.
  `sisumacdroid status` shows the last problem. Install a signed build with
  `scripts/build-app-signed.sh --install` (unregisters the build-path appex).
  The daemon traces every volume request at debug level (`log stream --level
  debug --predicate 'subsystem == "com.frikolivier.SisuMacDroid" AND category
  == "Volume"'`).
