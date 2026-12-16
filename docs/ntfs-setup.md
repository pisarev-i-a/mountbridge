# NTFS Setup, Write Cache & Journal Management

MountBridge provides zero-kext NTFS read/write access on macOS 14+ without requiring Recovery Mode security changes or kernel extensions. This guide covers backend selection, onboarding, `SMAppService` helper registration, Full Disk Access (TCC), write-cache modes, and persistent undo journal management.

---

## 1. Choosing an NTFS Backend

### MountBridge NFS (default since 1.1.0, preview)

The standard GPL build includes `mb-nfs`, the NTFS-3G engine, its block adapter and the local NFSv3 server. It targets macOS 14 or later. There is no paid developer account requirement for local operation. The driver does not install a kernel extension or require an external FUSE runtime.

1. Back up valuable files. Finish transfers and safely eject drives managed by any previous NTFS software. Do not run two automatic mount managers together.
2. Move the app to `/Applications`, open **Set Up NTFS** and confirm **MountBridge NFS · NTFS-3G**. Install or update the helper (protocol 8). macOS asks for administrator approval. The app includes a signed native installer. Python and Apple Command Line Tools are needed only to build from source.
3. Grant the helper Full Disk Access if requested. Reconnect a spare drive and check the volume's actual write status. A ready helper alone does not authorize writes on an unsafe volume.
4. Try a copy, eject normally, reconnect and verify the data before using important files. If the mount is busy, close open files, file manager tabs and shells using that directory.

### Selecting access for each volume

Automatic mounting is off on a fresh installation. Existing preferences are preserved on upgrade. The switch on the last setup screen also appears in Settings. Enabling it evaluates connected drives immediately. macOS may still provide its own read-only mount.

- Use **Mount** for a detached partition or **Enable Write** for an eligible read-only volume. Check the final access badge before copying.
- **… → NTFS automount** controls future requests. **Read & Write** follows the global setting and safety checks. **Read-Only** prevents automatic upgrades. **Manual** skips that volume, including after sleep. Changing a preference does not interrupt a transfer.
- Restrictions follow the volume UUID. Identical UUIDs share any existing restriction. Disconnect duplicate clones before editing preferences. When no UUID is available the choice applies only to the current connection and app session.
- **… → Read-Only** releases a managed writable export, waits for the driver to finish and verifies the native read-only mount. **Unmount volume** releases a single partition. Both actions suspend automatic upgrades for the connection. **Eject Drive** remains necessary before removing the hardware.
- Service updates wait for active mounts, pending operations and write-back to finish. Close open files and release your MountBridge volumes before retrying. A mounted installer disk image or a stale lock file alone does not prevent setup.

**How it works.** The kernel gets a session-specific root file handle directly through the Darwin NFS mount interface. Local locks, NFC names, `nodev` and `nosuid` are enabled. A private Unix-domain socket transports RPC records without a listening network port. The driver accepts only the mounting UID and root. The server serializes operations, checks MFT sequence numbers, caches recent mutation replies and reports stable writes only after synchronization. It uses the Safe cache mode even if a previous build saved a Fast preference.

**Limitations.** Each mount presents one owner and synthesized permissions. Windows ACL editing, alternate data streams, POSIX ownership changes and special node creation are outside this interface. macOS may store Finder metadata in AppleDouble files. A sudden unplug can still lose unsynchronized writes. After a server crash, reconnect for a new preflight and a new session. Ordinary unmounts may be delayed by busy clients. Existing read-only, hibernation, dirty flag, Fast Startup and journal safety gates still apply.

**If a rename fails.** The driver attempts to restore the original names. When the disk cannot complete the rollback, the old destination may remain under a hidden `.mb-ren-*` name in the destination folder. The NFS server returns an I/O error and stops accepting changes in that session. Stop editing, preserve both versions on separate storage and inspect the volume before resuming work.

**Validation.** The standard build runs direct RPC tests and the native macOS NFS client against disposable images. It checks malformed requests, replay, credential rejection, read-only operation, a full volume, Unicode directory pagination, links, data integrity after remount and busy-client retirement. These tests do not certify physical USB hardware, power loss, Finder compatibility on every OS version or performance against commercial drivers.

### Alternative builds

| Feature | Native Apple FSKit Module (`MountBridgeNTFS.appex`) | External FUSE-T Compatibility Backend |
| :--- | :--- | :--- |
| **Minimum macOS** | macOS 15.4+ | macOS 14.0+ |
| **Execution Model** | Sandboxed App Extension (`com.apple.security.app-sandbox`) | Privileged root helper (`MountBridgeHelper`) + local loopback NFSv4 (`127.0.0.1`) |
| **Third-Party Runtime** | **None** (statically linked `libntfs-3g.a`, `GPL-2.0-or-later`) | FUSE-T 1.2.7 SDK for private `--bundle-local-fuset` builds |
| **Signing Requirement** | Requires **Apple Developer ID** + `com.apple.developer.fskit.fsmodule` entitlement for system activation | Requires a private local source build with `--bundle-local-fuset` (clean GPL builds omit `ntfs-3g-nfs.bin`) |
| **Anti-Hang Protection** | Native macOS FSKit lifecycle isolation | `mb-guard` dead-port NFSv4 responder (`NFS4ERR_STALE` within 1–3 s) |
| **Write Cache** | Direct `FSBlockDeviceResource` block I/O | `libmbcache.dylib` (`Safe` default / `Fast` opt-in) + FUSE-T `noattrcache` |

The FSKit extension is a separate integration path for appropriately provisioned builds. The private FUSE-T option replaces the built-in server and is not included in the public DMG.

### Enabling the Native FSKit Extension (macOS 15.4+ Signed Releases)
1. Install a Developer-ID-signed MountBridge release with `MountBridgeNTFS.appex` embedded in `MountBridge.app/Contents/Extensions/`.
2. Open **System Settings → General → Login Items & Extensions → File System Extensions**.
3. Enable **MountBridge NTFS**.

See [`docs/native-ntfs.md`](native-ntfs.md) for full FSKit architecture, verification results, and build instructions.

### Private Local FUSE-T Compatibility Build (macOS 14+)
This option is for personal, non-commercial use under the FUSE-T license. It needs no Developer ID or kernel extension. Use a trusted **FUSE-T 1.2.7** SDK containing `include/fuse`, `lib/libfuse-t-1.2.7.dylib`, `bin/go-nfsv4` and `LICENSE.rtf`. The default location is `/Library/Application Support/fuse-t`. To use another SDK directory, append `--fuset-sdk "/path/to/sdk"` to the build command.

```sh
python3 Scripts/build.py --arch host --bundle-local-fuset --dmg
python3 Scripts/test-ntfs.py --mkntfs .build/ntfs-tools/bin/mkntfs \
  --payload .build/MountBridge.app/Contents/Resources/NTFSPayload
```

The builder compiles the driver from the same SHA-256 pinned NTFS-3G archive as the other tools, links libntfs-3g statically and verifies each architecture's dynamic dependencies. It copies the FUSE-T runtime and its license into the local app. Keep this build private. The cache uses library injection, so this build mode requires ad-hoc signing.

The second command uses a disposable image. It verifies data after a read-only remount, keeps a client in the mount directory during a simulated disconnect and checks that a replacement file stays untouched.

### Reconnecting an NTFS drive

1. Close files on the old mount, including file manager tabs and Terminal sessions using that directory. Do not remove directories under `/Volumes`.
2. Use **Refresh** in MountBridge. Open the current volume from the drive list. If macOS has mounted the disk read-only, you can still copy files from it.
3. If the previous connection remains busy, inspect the guard log in **Logs & Diagnostics**. A failed unmount does not establish that it is safe to unplug a drive.

The guard checks the original IOMedia registry ID and positive media size, even with a live NFS server. It waits for repeated evidence of loss over at least three seconds of awake time. Unknown registry state resets this observation window. After confirmed loss, the guard retries ordinary unmounts of its own filesystem instance and refuses to restart on the replacement. A verified second disk with the same UUID can still use a distinct mount path. This policy applies to mounts started by the updated guard. An existing DiskPilot loopback mount for the same UUID blocks a second writer. Safely eject it from the previous application first. MountBridge never takes ownership of legacy connections.

---

## 2. Onboarding & Privileged Helper Service (`SMAppService`)

MountBridge's guided setup wizard (accessible anytime from the NTFS status bar, **Settings → General**, or the **Help** menu) checks your backend, helper service, and permissions automatically.

### How the Helper Service Works
- `MountBridge.app` embeds a `SMAppService` LaunchDaemon definition at `Contents/Library/LaunchDaemons/io.github.mountbridge.helper.plist` (referenced via `MBHelperPlistName` in `Contents/Info.plist`).
- **Modern registration (`SMAppService`):** MountBridge checks and registers the background service via `SMAppService.daemon(plistName:)`. When macOS reports **Needs approval in System Settings**, click the button in Onboarding/Settings to open **System Settings → General → Login Items & Extensions** and allow **MountBridge**.
- **Privileged payload installation (`install-ntfs.sh`):** When installing or updating the root-owned helper directory under `/Library/PrivilegedHelperTools/local.mountbridge`, MountBridge runs its hardened installer with administrator authentication:
  - Rejects any symlinks or non-regular files in `NTFSPayload` using `O_NOFOLLOW` + `lstat`/`fstat`.
  - Sets `root:wheel` ownership, strips group/world write bits, and strictly verifies `codesign` on both `MountBridgeHelper` and `MountBridge NTFS.app`.
  - Installs the LaunchDaemon plist atomically and removes temporary rollback directories once bootstrapped.
- **IPC Authentication:** Every request sent over `/var/run/local.mountbridge/control.sock` is verified via `LOCAL_PEERTOKEN` (`audit_token_t`) and `Security.framework`. In Developer ID releases, `MountBridgeHelper` enforces an exact `TeamIdentifier` and bundle ID match; in ad-hoc builds, it enforces active console user ownership (`UID >= 501`), executable path validation, and live code-signature checks.

---

## 3. Full Disk Access (TCC)

The local NFS helper checks the selected device during NTFS preflight. If macOS refuses access, MountBridge stops the write request and tries to retain or restore the read-only mount. Administrator approval to install a helper is separate from granting it access to protected files.

### Granting permission after a denial

1. Open **System Settings → Privacy & Security → Full Disk Access**. Choose **+** and authenticate if prompted.
2. In the file chooser, press **Shift–Command–G**, paste `/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app` and press **Return**.
3. Click **Open** and enable **MountBridge NTFS**. The permission covers files beyond the attached drive. Only grant it to a helper you trust.
4. Refresh MountBridge and check the access label on the selected volume. If the drive is still read-only, inspect the volume message before retrying.

### Partition layouts

MountBridge uses the filesystem reported by macOS. An MBR partition marked `Windows_NTFS` can contain exFAT. Partition names alone never select the NTFS writer. EFI, reserved and recovery partitions are excluded from the drive list. A volume without a UUID uses its current IOMedia attachment and device identifier. Reconnecting it creates a new identity.

When switching from DiskPilot, close files and safely eject the affected disk in DiskPilot before reconnecting. Never force an unmount or delete a mount directory by hand.

---

## 4. NTFS Write Cache Modes (`libmbcache.dylib`)

Writable local mounts use `libmbcache.dylib` for the target device only. Read-only mounts bypass the write cache. In the private compatibility build the wrapper also sets FUSE-T’s `noattrcache` option.

The built-in driver fixes the cache mode to **Safe**. The optional private build allows switching modes under **Settings → NTFS Write Cache Mode**.

### Safe Mode — Default (`MB_CACHE_MODE=safe`)
- **Strict durability:** Every `fsync()`, `F_FULLFSYNC`, `F_BARRIERFSYNC`, and `F_FLUSH_DATA` call immediately flushes all dirty 4 KiB pages in **modification-sequence order** (preserving data-before-metadata ordering while still coalescing contiguous runs up to 8 MiB on `/dev/rdiskN`), followed by `DKIOCSYNCHRONIZECACHE` / `F_FULLFSYNC`.
- **Recovery**. After an unexpected exit the built-in server requires a fresh mount and preflight. The legacy FUSE-T backend can retry after a successful safety check.
- **Recommended for:** All general use, important data, SSDs, and flash drives.

### Fast Mode — Private FUSE-T build only, explicit opt-in (`MB_CACHE_MODE=fast`)
- **Maximum USB-HDD throughput:** Coalesces sync requests over `MB_SYNC_INTERVAL` (default 5 seconds) and sorts dirty pages by block offset to minimize rotational seek overhead.
- **Safety trade-off:** Unflushed writes held in the 5-second window can be lost if power is abruptly cut or the cable is yanked without ejecting. Accordingly, `mb-guard` **refuses blind RW auto-restart** if a crash occurs while mounted in `fast` mode and requires a fresh preflight check.
- **Recommended for:** Large sequential bulk transfers to mechanical USB hard drives on reliable power, always followed by safe ejection.

### Built-In Durability Protections (Both Modes)
- **IOKit Sleep Flush:** `libmbcache.dylib` registers an `IORegisterForSystemPower` observer on a dedicated RunLoop thread and flushes all dirty pages to hardware before macOS enters sleep.
- **Full Drain on Eject:** Closing the device during safe ejection always flushes all dirty pages and issues a full hardware cache synchronization before MountBridge confirms disconnection.
- **Sticky `EIO`:** Any write-back failure latches permanently so subsequent writes fail immediately with `EIO` instead of silently diverging.
- **Complete Bypass:** Set `MOUNTBRIDGE_NO_CACHE=1` in the helper environment to disable `libmbcache.dylib` completely for debugging.

---

## 5. Safety Preflight, Journal Replay & Undo Journals

Before any writable NTFS mount, `ntfs-preflight` opens the device read-only and evaluates NTFS metadata:

| Volume Condition | MountBridge Action |
| :--- | :--- |
| Clean NTFS volume | Proceeds directly to read/write mount. |
| Pending Windows `$LogFile` (valid restart page, clean volume) | Runs read-only dry run (`ntfs-replay`), then replays transactions with a mandatory `F_FULLFSYNC` undo journal, re-verifies cleanliness, and mounts read/write. Automatically rolls back byte-for-byte on any error. |
| Unreplayable `$LogFile` (corrupt/empty after non-Windows device, zero valid restart pages) | Resets `$LogFile` to `0xff` in synced 1 MiB chunks without modifying any user files, then mounts read/write. |
| Volume marked dirty (`chkdsk` required) | **Refuses write access.** Falls back to read-only; run `chkdsk` on Windows. |
| Windows Hibernation (`hiberfil.sys`) or Fast Startup active | **Refuses write access.** Falls back to read-only; perform a full Shutdown in Windows. |

### Managing Persistent Undo Journals (`/var/db/local.mountbridge/`)
Every transactional journal replay stores a durable rollback log under `/var/db/local.mountbridge/` (`root:wheel`, mode `0700`):
- `undo-*.dpundo`: Records both original and updated bytes with `F_FULLFSYNC` before each device write.
- `replay-<sha256-boot-fingerprint>.json`: Keyed by the volume's SHA-256 boot-sector fingerprint so interrupted replays recover automatically even after power loss, reboot, or BSD device renumbering (`disk6s2 → disk9s2`).

**Automatic & Manual Pruning:**
- By default, MountBridge retains up to **5 undo journals** and prunes entries older than **7 days** when pruning runs.
- You can manually prune old undo journals anytime from **Settings → NTFS & Safety → Clean Old Undo Journals** (which sends the authenticated `pruneUndo` command to `MountBridgeHelper`, running `ntfs-preflight --prune-undo`), or from Terminal as root:
  ```sh
  sudo /Library/PrivilegedHelperTools/local.mountbridge/bin/ntfs-preflight --prune-undo
  ```

---

## 6. Troubleshooting & Diagnostics

- **Export Sanitized Diagnostics:** Click **Logs & Diagnostics** inside MountBridge (or run `/Applications/MountBridge.app/Contents/MacOS/MountBridge --diagnostics`) to generate a sanitized report with drive summaries, service status, and recent helper logs suitable for GitHub bug reports.
- **Driver Stalled or Finder Unresponsive?** `mb-guard` monitors local NFS mounts and attempts an ordinary unmount. A busy client can delay removal. Check `/Library/Logs/MountBridge/` for watchdog events.
- **Write Access Paused After OS Update:** MountBridge's backend circuit breaker pauses repeated launches after a recognized system-extension failure and automatically resets after reboot, macOS update, or FUSE-T/FSKit update.
- **Complete Uninstall (Helper + State):**
  ```sh
  sudo launchctl bootout system/io.github.mountbridge.helper 2>/dev/null || true
  sudo launchctl bootout system/io.github.mountbridge.ntfs 2>/dev/null || true
  sudo launchctl bootout system/local.mountbridge.ntfs 2>/dev/null || true
  sudo rm -rf /Library/LaunchDaemons/io.github.mountbridge.helper.plist \
              /Library/LaunchDaemons/io.github.mountbridge.ntfs.plist \
              /Library/LaunchDaemons/local.mountbridge.ntfs.plist \
              /Library/PrivilegedHelperTools/local.mountbridge \
              /Library/Logs/MountBridge \
              /var/db/local.mountbridge \
              /var/run/local.mountbridge
  ```
  If registered via `SMAppService`, also disable **MountBridge** in **System Settings → General → Login Items & Extensions** before moving `MountBridge.app` to the Trash.

### Selecting one attachment from the command line

Run the executable inside the installed app at `/Applications/MountBridge.app/Contents/MacOS/MountBridge`. With `--inventory`, find the external NTFS volume and copy its current `id`, `uuid` and `mediaSession` fields. The following commands take those three values as separate arguments, in that order. For a GPT, MBR or Apple partition or a whole-disk filesystem with an empty UUID field, pass a single dash (`-`) as the second argument. The device ID and live session are still mandatory. A dash never matches a volume with a UUID.

- `--ntfs-mount ID UUID MEDIA_SESSION` requests the built-in NFS driver using the same preflight and read-only handoff as the app. Check the resulting inventory for the actual mount path and write status. A safe read-only fallback is possible.
- `--ntfs-unmount ID UUID MEDIA_SESSION` requests a normal unmount and waits for the local driver to drain. This does not eject the whole disk.

Both commands return JSON and reject ambiguous UUIDs, stale sessions and DiskPilot conflicts. After reconnecting a disk, inspect the inventory again. A timeout can mean the operation is still in progress. Do not disconnect a busy disk.
