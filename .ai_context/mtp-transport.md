# MTP transport

Warm file. Load when working on MTP. Rules are in `AGENTS.md`; mount semantics
are in `mount-and-transport.md`.

## 1. Shape

- `Sources/SisuMacDroidMTP/` is a Rust binary, `sisumacdroid-mtp`, on `mtp-rs`
  0.41 (pure Rust over `nusb`, no libmtp). Async calls run on
  `futures::executor::block_on`; no tokio.
- One long-lived process holds one MTP session. It reads one request, finishes
  it, then reads the next, so device access is serialized by construction.
- Protocol v2 (`src/protocol.rs`): one JSON request per stdin line with `id`
  and `op`. Responses are frames: `u32` LE length, kind byte (0 JSON, 1 raw
  bytes, 2 progress), payload. A request yields zero or more data/progress
  frames then exactly one JSON frame with its `id`. Progress frames reset the
  idle timeout during long uploads. No base64.
- Ops: `hello`, `devices`, `open {serial?}`, `storages`, `list {storage,
  parent?}`, `stat`, `resolve {storage, path[]}`, `read {storage, handle,
  offset, length ≤ 16 MiB}`, `upload`, `create_folder`, `delete`, `rename`,
  `move`, `close`. Entries carry `parent`.
- Swift side: `Sources/SisuMacDroidDaemon/Transport/MTP/`.
  `MTPSidecarProcess` owns the child (per-frame idle timeout terminates a
  wedged sidecar; `F_SETNOSIGPIPE` on stdin; a dead sidecar stays dead and
  every later call fails with the same error). `MTPFileTransport` is the
  public API; `MTPRemoteStore` adapts it to `RemoteStore`.

## 2. Rules the code enforces

- **ADB guard.** `open` calls `devices`, picks the serial, then asks the ADB
  server. An online ADB device with that serial → `adbActive`; unauthorized,
  offline, another phone, or no server → MTP may open. Any other ADB failure →
  `adbStateUnknown` (unproven idle is not idle). The USB serial MTP sees equals
  the ADB serial; the MTP `DeviceInfo` serial is a hash and is not used.
- **Names.** Listings are sorted by UTF-8 bytes and flag `duplicate` (same
  bytes in one folder) and `valid_name` (empty, `.`, `..`, `/`, NUL are
  invalid). `resolve` fails with `ambiguous_name` on duplicates; it never picks
  the first. `VolumeService` shows later duplicates as `name (n).ext`.
- **Writable** only when `storage.is_writable && device.supports_upload()`;
  otherwise the volume mounts read-only.
- **Replace.** Upload to `.sisumacdroid-<uuid>.part`; move the old object to
  `.sisumacdroid-old-<uuid>`, rename the new one into place, then delete the
  old. A failure deleting the old one is `.io` and the old content stays under
  the recovery name. No dates can be set (`setModified` is `.unsupported`).
- **No storage.** Android lists no storage while locked or not in File transfer
  mode. That is an empty list; `primaryStorage()` re-queries, then throws
  `storageUnavailable`.
- **Reads.** Stat first: a folder is `is_a_directory`; offset ≥ size returns 0
  bytes. Partial reads use `GetPartialObject`; a device without it serves only
  whole-file reads from offset 0 (`unsupported` otherwise). A short transfer is
  `short_read`, never success.
- **Dates.** Android writes zoneless wall-clock time. The sidecar sends
  `{wall, offset_minutes?}`; Swift converts per date with the given zone
  (default `TimeZone.current`, DST-correct). If the phone and Mac zones differ,
  MTP mtimes shift by the difference; ADB mtimes do not.
- **Errors.** `mtp-rs` errors map to codes (`exclusive_access`,
  `access_denied`, `disconnected`, `device_reset`, `stale_handle`, ...).
  `disconnected`/`device_reset` drop the session; the client must reopen.
  `exclusive_access` tells the user to quit Android File Transfer, Image
  Capture, or Photos. Never kill `ptpcamerad`/`icdd`.

## 3. Tests

- `cargo test --features virtual-device`: name rules, framing, and session ops
  against `mtp-rs`'s filesystem-backed virtual device (real MTP protocol).
- `MTPFileTransportTests` and `MTPRemoteStoreTests` drive the real sidecar
  binary with `--virtual <dir>` (built by the gate): byte-exact NFD names,
  ranges, EOF, typed errors, read-only storage, ADB guard (fake ADB server),
  crash, hang timeout, uploads, replace, rename, move, delete.
- `--virtual` turns off `mtp-rs` 0.41's backing-dir watcher: it records files
  it sees in unlisted folders as root children and made tests flaky.
- `virtual-device` is a test feature; `scripts/bundle-mtp-sidecar.sh` builds
  the release sidecar without it into `Contents/Helpers` and signs it.

## 4. Live evidence (Samsung SM-S928U1, Android, macOS 27)

- MTP opened in 10 ms with USB debugging on and `adb` holding the ADB interface;
  the phone exposes MTP and ADB as separate interfaces, no exclusive owner on
  MTP. `adb devices` was unchanged after MTP sessions; the MTP interface was
  released on close.
- 0 storages before the phone was unlocked; the root listed after unlock.
- Root and `DCIM/Camera` (111 entries) match the ADB listing; root mtimes equal
  ADB's to the second (phone and Mac both UTC−4).
- 5.5 KB PDF and 50 MB mp4 byte-identical to `adb pull` (sidecar CLI 0.66 s;
  Swift adapter via `sisumacdroid-adbprobe mtp-read`).
- Missing path → `not_found`, file-as-folder → `not_a_directory`, read a folder
  → `is_a_directory`; guard refused with ADB online.
- Writes 2026-12-08 via `sisumacdroid-adbprobe mtp-smoke <sidecar> <serial>
  SisuMacDroidTest --skip-adb-guard`: free space, 3 MB upload byte-identical,
  replace with no temp/recovery leftovers, refusal without replace, rename,
  move, `.unsupported` date, non-empty folder refusal, cleanup. `adb devices`
  unchanged.
- Finder mount 2026-12-08 with developer options off (`usb-mtp`): shell
  create/30 MB/overwrite/append/partial/rename/move/save-over/rmdir refusal/
  delete, hostile and invalid names, NFD lookup, case-only rename, Finder copy
  up (xattrs) and down, Finder delete, `rm -r`; raw `mtp-read` of the uploads
  byte-identical; no `.sisumacdroid-*` leftovers; SIGTERM unmount ~6 s.
- The phone's MTP responder wedged twice (every OpenSession timed out; spaced
  reopens failed; replug or reboot cleared it); cause not reproduced. After a
  replug Samsung returns to charging-only: the user must pick File transfer.
- Not yet seen live: duplicate names, read-only storage, `exclusive_access`.
