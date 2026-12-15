# NTFS Setup, Write Cache & Journal Management

MountBridge provides zero-kext NTFS read/write access on macOS 14+ without requiring Recovery Mode security changes or kernel extensions. This guide covers backend selection, onboarding, `SMAppService` helper registration, Full Disk Access (TCC), write-cache modes, and persistent undo journal management.

---

## 1. Choosing an NTFS Backend

MountBridge supports two read/write NTFS architectures, plus automatic fallback to the built-in macOS read-only NTFS driver whenever write access is unavailable or blocked by safety preflight.

| Feature | Native Apple FSKit Module (`MountBridgeNTFS.appex`) | External FUSE-T Compatibility Backend |
| :--- | :--- | :--- |
| **Minimum macOS** | macOS 15.4+ | macOS 14.0+ |
| **Execution Model** | Sandboxed App Extension (`com.apple.security.app-sandbox`) | Privileged root helper (`MountBridgeHelper`) + local loopback NFSv4 (`127.0.0.1`) |
| **Third-Party Runtime** | **None** (statically linked `libntfs-3g.a`, `GPL-2.0-or-later`) | FUSE-T 1.2.7 SDK for private `--bundle-local-fuset` builds |
| **Signing Requirement** | Requires **Apple Developer ID** + `com.apple.developer.fskit.fsmodule` entitlement for system activation | Requires a private local source build with `--bundle-local-fuset` (clean GPL builds omit `ntfs-3g-nfs.bin`) |
| **Anti-Hang Protection** | Native macOS FSKit lifecycle isolation | `mb-guard` dead-port NFSv4 responder (`NFS4ERR_STALE` within 1–3 s) |
| **Write Cache** | Direct `FSBlockDeviceResource` block I/O | `libmbcache.dylib` (`Safe` default / `Fast` opt-in) + FUSE-T `noattrcache` |

> **What works out of the box in open-source ad-hoc DMG builds:** Safe multi-partition ejection, sleep auto-eject & wake remount, `.DS_Store` / `._*` cleanup, external disk formatting (including NTFS via bundled `mkntfs`), verification/repair/file rescue, and read-only NTFS access.
>
> **Distribution.** Public builds omit the third-party FUSE-T runtime. Installing FUSE-T alongside an existing public DMG does not add the NTFS-3G driver to it. A working write backend must be present before MountBridge releases the macOS read-only mount.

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

macOS blocks even root-owned daemons from reading or writing external block devices (`/dev/diskN` / `/dev/rdiskN`) until **Full Disk Access** is explicitly granted by the user.

### Granting Permission
1. Open **System Settings → Privacy & Security → Full Disk Access** (or click **Open Privacy Settings** in MountBridge Onboarding / NTFS Settings).
2. Click **+** (or drag from Finder) and add **MountBridge NTFS.app**:
   - Helper installation path: `/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app`
3. Toggle the switch **ON**.

If Full Disk Access is not yet granted:
- MountBridge detects the `EPERM` / `EACCES` failure cleanly during raw device probing, keeps the drive safely mounted read-only (when possible), and prompts you in-app without repeatedly spawning failing driver processes.
- During external disk **NTFS formatting**, MountBridge probes raw device access *before* erasing any partition table so a missing TCC grant never leaves a half-erased drive.

---

## 4. NTFS Write Cache Modes (`libmbcache.dylib`)

When mounting an NTFS volume read/write via the FUSE-T compatibility bridge, MountBridge runs `ntfs-3g` with `libmbcache.dylib` (`Sources/NTFSCache/mbcache.c`) and FUSE-T's `noattrcache` (`--attrcache=false`). Read-only mounts always bypass the write cache. *(Note: Under macOS Hardened Runtime, `dyld` strips `DYLD_INSERT_LIBRARIES`; signed private FUSE-T builds should link `mbcache.c` directly with `-DMBCACHE_DIRECT_LINK`, or use the native FSKit backend on macOS 15.4+.)*

You can switch cache modes in **MountBridge → Settings → NTFS Write Cache Mode**:

### Safe Mode — Default (`MB_CACHE_MODE=safe`)
- **Strict durability:** Every `fsync()`, `F_FULLFSYNC`, `F_BARRIERFSYNC`, and `F_FLUSH_DATA` call immediately flushes all dirty 4 KiB pages in **modification-sequence order** (preserving data-before-metadata ordering while still coalescing contiguous runs up to 8 MiB on `/dev/rdiskN`), followed by `DKIOCSYNCHRONIZECACHE` / `F_FULLFSYNC`.
- **Crash recovery eligible:** Because committed sync boundaries are honored on disk, `mb-guard` is permitted to cleanly remount the volume after an unexpected driver crash (after running `ntfs-preflight --check-only`).
- **Recommended for:** All general use, important data, SSDs, and flash drives.

### Fast Mode — Explicit Opt-In (`MB_CACHE_MODE=fast`)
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
- **Driver Stalled or Finder Unresponsive?** `mb-guard` detects dead FUSE-T mounts and attempts an ordinary unmount. A busy client can delay removal. Check `/Library/Logs/MountBridge/` for watchdog events.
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
