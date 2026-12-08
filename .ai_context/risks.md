# Risks — open only

Read the matching row or section. No resolved history, no strikethrough.
Product rules live in `AGENTS.md`; mechanics in `mount-and-transport.md`.
FSKit spikes are in `mount-and-transport.md` §8; ADB is in `.ai_context/adb-transport.md`;
MTP is in `.ai_context/mtp-transport.md`.

## Cascade

| Area | Sev | What breaks | Where / depends | Resolve by |
| --- | --- | --- | --- | --- |
| ADB wireless pause leaves an entry or drops another tool's transport | High | Studio shows two devices or loses its link | ADB transport; live check | Ownership is unit-tested; verify on a live wireless device before claiming pause clean |
| MTP and adb on the same USB device | Med | Debugging drops during MTP mount | MTP adapter guard; #1 pause | Guard refuses MTP while ADB is online (tested; live open with adb attached did not disturb it); release MTP on pause |
| MTP held by Image Capture / Photos / Android File Transfer | Med | MTP open fails with `exclusive_access` | MTP sidecar; #4 | Tell the user which apps to quit; never kill `ptpcamerad`/`icdd`; name the owner from IORegistry `UsbExclusiveOwner` in onboarding |
| MTP duplicate names and wrong parent ids | Med | Wrong object renamed/deleted | MTP store; `VolumeService` display names | Display names `name (n).ext` are unit-tested only; `MTPRemoteStore.rename` trusts the device's parent id (a wrong one would move or "restore" into the wrong folder); verify duplicates live |
| Android MTP responder wedges | High | Every MTP op times out at 30 s until the phone is replugged/rebooted; volume unusable | Phone MTP stack; sidecar open; #3 | Seen three times 2026-12-08 on SM-S928U1, cause not reproduced (sidecar CLI, Swift adapter, mount/unmount and Finder copy cycles all left it healthy); the third followed ~30 min idle after a clean session, so test idle/screen lock in File transfer mode. Recovery: quiet, spaced reopens (`mtp-rs` guidance), then replug; never hammer open/close; `reset_by_serial` only as a last resort (may need a replug). Surface "replug the phone" rather than a hang |
| Android ignores no-op-looking renames | Med | A case-only rename reports success but keeps the old name | `ADBRemoteStore`, `MTPRemoteStore.rename` | Both go through a private `.sisumacdroid-*.part` name; MTP re-stats after rename and fails if the phone kept the old name |
| Delete/overwrite with no Android Trash | High | User loses photos/files permanently | FS unlink/rename; #4 | Finder deletes immediately (no `.Trashes`); onboarding must say so; replace keeps the old content until the new one is complete |
| Clipboard companion: background clipboard set blocked, FGS start blocked, process killed | Med | Copy on Mac does not reach the phone | Companion + daemon bridge; #2 | Surface unavailable; no hot retry; test on target Android version |
| ADB sync v1 file size is 32-bit | Med | >4 GiB files are listed with a wrong size | ADB listing; FS | Streaming reads ignore size; move metadata to v2 before exposing sizes |
| Android names: casefold storage is also normalization-insensitive | Med | NFC/NFD spellings are one file on the phone | `VolumeService.foldedKey`, `ADBRemoteStore` | Lookups fold case + NFD like the phone; identity stays UTF-8 bytes; MediaProvider refuses `"*:<>?\|`, control chars, >255 bytes (EINVAL before upload) |
| Mac metadata kept only for the mount | Low | xattrs, Finder tags, `.DS_Store` vanish at unmount | `VolumeService` Mac-local sidecars | By design (the phone has no xattrs); never upload `._*`/`.DS_Store`; volume-level names are ENOTSUP |
| Dates the phone cannot hold | Low | Creation/access dates follow mtime; MTP mtimes are the upload time | FS `setAttributes`, `MTPRemoteStore.setModified` | Accepted, not stored; ADB sets mtime with `touch`; MTP reports `.unsupported` and the date shows for the mount only |
| Preallocate is an admission check | Low | A copy admitted by free space can still hit ENOSPC at commit | FS `preallocateSpace` | Error reaches close/fsync; old content stays |
| App is unsandboxed; extension sandboxed with `network.client` + app group | Med | Entitlement drift breaks mount (config read is denied) | Entitlements, `MountController.mountsDirectory` | Config lives in the app-group container; keep both entitlements in sync |
| Extension personality keys renamed, not mount-tested | Low | FSKit could reject `SisuMacDroidPersonality` / `FSShortName` `sisumacdroid` | FS Info.plist | Mount once live (blocked by the MTP wedge at rename time); then delete this row |
| Zombie mount / stale MTP handle after replug | Med | Wrong file operations | FS lifecycle, daemon; #1, #3 | Invalidate handles on detach; unmount or fail visibly; no third state |
| FSKit enablement is a manual System Settings toggle | Med | App cannot mount until the user toggles the module | App onboarding; #4 | Open the FSKit pane; detect `isEnabled`; never ship a private toggle |
| Stale FSKit module registration points at a build path | Med | Pane/mount loads an old appex; deleting DerivedData breaks it | Install flow; #4 | The signed build registered its build-path appex despite `REGISTER_APP_WITH_LAUNCH_SERVICES=NO`: `pluginkit -r` + `lsregister -u` the build copy, `pluginkit -a` the `/Applications` appex, verify with `pluginkit -m -v` |
| Login item, app translocation, notarization | Med | App starts but extension/daemon/sidecar does not | App bundle; #1 | Test from `/Applications`, signed (the sidecar is built release and signed by `scripts/bundle-mtp-sidecar.sh`); record the exact enablement steps |
| Performance: cold first access, shell round trips | Med | Finder beachballs | Transport + FS listing; #3 | One listing per directory and bounded buffers hold; statfs is cached 5 s; a cold first `ls` after mount took ~20 s and the mount point appeared after `MOUNTED` was printed: find the cause |
| Wi-Fi discovery/pairing: mDNS variants, random port, Android <11 | Med | No Wi-Fi transport | Daemon discovery; #4 | Bonjour discovery only; user pairs once; no tcpip on older Android |
| Scoped storage: `Android/data` not browsable | Low | Some folders missing | Transport roots | Expose shared storage only; do not promise app-private dirs |
| MTP dates are zoneless wall-clock time | Low | mtimes shift when phone and Mac zones differ | MTP adapter | Converted with the Mac zone per date; prefer ADB metadata when both are available |

## Session-breaking state

| State | How it corrupts | Reset |
| --- | --- | --- |
| Mounted volume whose daemon died | Every op ENOTCONN; plain unmount fails (sync cannot reach the daemon) | Relaunch the app; `diskutil unmount force` (the staged writes died with the daemon) |
| adb server killed by another tool | All dev tools lose devices; our sessions die | Let the tool restart it; our client reconnects; check `adb devices` |
| Cached MTP object handle after replug | Delete/move hits the wrong object | Invalidate all handles on detach; unmount/remount if observed |
| Pause state not persisted | Driver reconnects mid-debug session | Toggle pause twice; inspect the state file; fix persistence before closing |
| Leftover reverse port from the companion | Stale clipboard target; port collision | Remove only the driver's recorded port; never all reverse mappings |
| FS extension still enabled after app removal | System lists a dead file system | Remove the extension under Login Items & Extensions |
| Name map keyed by Swift `String` | Composed/decomposed names collapse; wrong object | Rekey by UTF-8 bytes; invalidate the map; remount; verify both files exist |
| Leftover `.sisumacdroid-*.part` / `-old-` on the phone | Hidden from the volume; `-old-` holds the previous content after a failed MTP replace | Inspect with `adb shell ls -a`; delete `.part` only; recover `-old-` by hand |
| FSKit module shows disabled despite `pluginkit +` | Mount fails with EPERM; no visible reason | Enable the module in System Settings → File System Extensions; verify `isEnabled` |
| FSKit registered a DerivedData appex | Mount uses old code after install | Unregister the build plugin, register `/Applications`, verify the module URL |
| Wireless endpoint connected but not recorded | Pause leaves an entry or disconnects another tool's device | Connect only if absent; record before use; disconnect only owned; never all |

## Do not touch lightly

- `~/.android/adbkey*` and adb authorization state — the server owns these.
- Android SDK `platform-tools` and the user's running adb server — shared with Studio.
- Signing identities, provisioning profiles, keychain, notary credentials.
- FS extension bundle ID, entitlements, and Info.plist keys — enablement breaks silently.
- `scripts/gate.sh`, `AGENTS.md`, `skills/` — governance; human approval.
- Generated `SisuMacDroid.xcodeproj` — edit `project.yml` and run `xcodegen`.

## Install base

n/a — no persisted database. Settings and pause state are small files. File
operations still follow the no-data-loss rules.

## Open debt

1. No harness hook or CI; the gate is the only automated guard.
2. The companion has no build/test target until `companion/` lands; the gate
   must then run its tests too.
3. The spike used a private fskitd/fskit_agent enable path; it is not shippable.
   Onboarding must use the File System Extensions pane.
4. ADB wireless ownership has fake-server coverage only; run it on a live
   wireless device before relying on pause there.
5. ADB coexistence ran against a concurrent adb logcat, not a live Android
   Studio session; re-run the harness with Studio/logcat for the final stamp.
6. MTP duplicate names, read-only storage, and `exclusive_access` are covered by
   unit/virtual tests only; the phone had none.
