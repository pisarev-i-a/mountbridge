# Security Policy

## Reporting scope

Please report issues in either public release line. Include the exact version, build number and NTFS backend.

| Version | Scope |
| ------- | ----- |
| 1.1.x | Includes the local MountBridge NFS service (`v1.1.0` build 11; `v1.1.1` build 13 adds direct-linked write cache and protocol 10 single-use format authorization; `v1.1.2` build 14 adds protocol 11 read-only blocker inspection, cancellable read-only filesystem verification, and user-confirmed client process force-stop with clean unmount). |
| 1.0.x | Earlier release without the built-in NFSv3 server. |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities, especially issues involving privilege escalation, TOCTOU disk targeting, symlink handling, or NTFS parser memory corruption.

Use [GitHub private vulnerability reporting](https://github.com/pisarev-i-a/mountbridge/security/advisories/new) under **Security → Advisories**. Review all attachments and remove credentials, file paths, volume names and device identifiers. A small synthetic fixture is preferable to a real disk image.

Please include:
- A clear description of the issue and affected component (`mb-nfs`, `mb-guard`, `mb-installer`, `format-disk.sh`, `install-ntfs.sh`, `ntfs-preflight`, `ntfs-undo`, `mbcache.c`, FSKit module, or Swift app/helper).
- Reproduction steps using a **disposable disk image** (never a real disk).
- macOS version and architecture (`arm64` / `x86_64`).

---

## Threat Model & Architecture Security Analysis

MountBridge operates on external block devices and optionally installs a privileged helper daemon. Below is an honest accounting of trust boundaries, mitigations, and residual risks across our components and NTFS backends.

### 1. Local NTFS service

The default 1.1.2 build uses NTFS-3G through a local NFSv3 server (`mb-nfs`, directly linked with MountBridge's Safe write cache via `-DMBCACHE_DIRECT_LINK` without `DYLD_INSERT_LIBRARIES`) and runs a privileged `mb-nfs` process per managed attachment. The service requires administrator approval to install. Full Disk Access may be requested separately by macOS. Automatic mounting is off on new installations. Upgrades preserve existing preferences.

The server’s Unix socket lives under a private, randomly named directory in `/private/var/run`. Image tests run unprivileged with a separate temporary directory. No TCP or UDP listener, MOUNT service, or portmapper registration is needed. RPC AUTH_SYS alone is not a trust boundary. Access depends on socket directory permissions, the kernel mount, session-specific handles, the console UID and the helper's existing authorization checks.

Treat removable media and file names as untrusted. Keep the read-only probe before writable open, sequence-number validation, per-device lock, bounded XDR parsing and stable-write barriers intact. The server shares the C engine with FSKit but does not inherit its sandbox. Report unexpected writes, access across users, crash recovery failures or memory errors privately.

#### Alternative backends

| Security Dimension | Legacy FUSE-T Backend (Loopback NFSv4) | Native Apple FSKit Backend (`FSModule`) |
| ------------------ | -------------------------------------- | --------------------------------------- |
| **Execution privilege** | Privileged root `LaunchDaemon` (`local.mountbridge.ntfs`) spawning `ntfs-3g` + `go-nfsv4`. Requires user-granted **Full Disk Access (TCC)**. | Unprivileged, OS-sandboxed user-space App Extension (`com.apple.security.app-sandbox`, `com.apple.developer.fskit.fsmodule`). |
| **Kernel attack surface** | No third-party kext (uses Apple's built-in `mount_nfs` kernel client). | No third-party kext (uses Apple's FSKit framework and DiskArbitration). |
| **IPC / Network transport** | Exports the mounted NTFS tree over a **local loopback TCP NFSv4 server (`127.0.0.1`)**. Although bound to loopback, any local process on the same Mac can observe the listening loopback port unless isolated by kernel/firewall rules. | Direct kernel-to-FSModule XPC/Mach transport managed by macOS; **no loopback TCP/NFS socket exposed**. |
| **Crash resilience** | If `ntfs-3g` or `go-nfsv4` crashes, pending macOS NFS RPCs can stall Finder/apps until torn down. MountBridge mitigates this with `mb-guard` (rapid dead-mount teardown and controlled remount). | Process lifecycle, isolation, and unmount cleanup are enforced natively by macOS FSKit. |
| **Supply chain & licensing** | Requires third-party binary FUSE-T (`go-nfsv4`, non-commercial binary license), **not bundled** in MountBridge OSS releases. | Pure open-source GPLv3+ code built from source with Apple CLT. Requires Apple Developer ID + Apple FSKit entitlement provisioning for production deployment (ad-hoc builds are compile/test artifacts only). |
| **Minimum macOS** | macOS 14.0+ | macOS 15.4+ / macOS 26+ |

The standard GPL build uses the local NFSv3 backend on macOS 14 and later. The alternative paths in this table have separate deployment requirements. See the [NTFS setup guide](docs/ntfs-setup.md).

### 2. Privileged Formatting (`Resources/format-disk.sh` & Built-in Helper Formatter)

- **Threats**: TOCTOU BSD device-name swap (`diskN` reassigned between confirmation dialog and `eraseDisk` / `mkntfs`), accidental targeting of internal/startup disks, argument injection via volume label (`-` prefix) or relative names (`.` / `..`), `PATH` hijacking, or execution of tampered helper binaries.
- **Mitigations**:
  - When `MountBridgeHelper` is Developer ID signed, privileged NTFS formatting runs directly inside the root helper's built-in Swift formatter (never invoking `format-disk.sh`).
  - In ad-hoc / open-source builds with an active protocol 10 helper, administrator authorization runs `format-disk.sh --authorize-helper <UID>`, which verifies the pinned `mb-installer` SHA-256 + signature and validates disk identity/session/topology **without opening `/dev/disk*`**, then writes a single-use root-owned `0600` 256-bit JSON ticket in `/var/run/local.mountbridge/format-auth/` (60-second TTL). `MountBridgeHelper` verifies directory ownership/permissions, `O_NOFOLLOW`, `st_nlink == 1`, **unlinks the ticket atomically before parsing**, matches peer UID and every disk/label/scheme/size/session field, and executes formatting inside `MountBridge NTFS.app`.
  - The standalone `format-disk.sh` fallback (when the helper service is not installed) uses a fixed system `PATH`, UTF-8 locale, and `umask 022`. It checks a private copy of the signed native `mb-installer` utility against the SHA-256 digest pinned by the build. Neither setup nor formatting requires Python or Apple Command Line Tools on the destination Mac.
  - `format-disk.sh` always runs the two tools from the same verified snapshot of the app. The native verifier checks these binaries (`mkntfs`, `ntfs-preflight`) via a single `dir_fd` (`O_DIRECTORY | O_NOFOLLOW`) traversal, verifies the enclosing app's `CodeResources` against its Mach-O `CSSLOT_RESOURCEDIR`, verifies SHA-256 of the staged binary against `CodeResources`, and enforces strict `codesign` (+ Apple Developer ID OIDs, Team ID, and exact binary identifier when Developer ID signed).
  - Enforces **fail-closed** live IOKit `IOMedia` `IORegistryEntryID` (`EXPECTED_SESSION`) verification, `Internal == False`, `OSInternal == False`, `VirtualOrPhysical == "Physical"`, startup APFS physical-store exclusion, and raw device TCC probing **before unmount**, **before `diskutil eraseDisk`**, and **again immediately before `mkntfs`** to reduce the opportunity for a device swap between commands.
  - Rejects volume labels starting with `-`, `.` / `..`, control characters, or illegal NTFS characters.

### 3. Helper Installation (`Resources/install-ntfs.sh`)

- **Threats**: Symlink/hardlink/FIFO smuggling inside `NTFSPayload`, TOCTOU bundle swap during staging, partial plist writes, stale unpatched root-owned backup copies remaining in `/Library/PrivilegedHelperTools/`, or untrusted package installers (`macFUSE.pkg` has been completely removed).
- **Mitigations**:
  - The build pins the SHA-256 digest of the signed native installer into each shell wrapper. Before executing it, the wrapper checks the digest and signature on a private copy. The authorized wrapper itself is part of the trust boundary. An ad-hoc signature alone does not authenticate a publisher.
  - The installer snapshots the app inside a root-owned `0700` staging directory. It traverses the tree using directory descriptors and `O_NOFOLLOW`, rejects hard links and special files, applies size and depth limits and enforces an explicit allowlist in `NTFSPayload`.
  - Verifies the SHA-256 of every copied file (both Mach-O tools/dylibs and scripts) against parent `MountBridge.app/Contents/_CodeSignature/CodeResources` sealed by `CSSLOT_RESOURCEDIR`, and uses Security.framework for strict signature verification across all architectures (+ Developer ID OIDs and matching Team ID when Developer ID signed) on every staged Mach-O and nested bundle inside root-owned staging.
  - Checks the cached mount table for matching local NTFS exports and probes the service and guard locks before replacement. A mounted installer image, an unrelated server and a released lock file do not block setup. Pending write-back still blocks updates after the mount disappears.
  - Writes `/Library/LaunchDaemons/local.mountbridge.ntfs.plist` atomically via temp file + `chown root:wheel` + `chmod 644` + `mv`.
  - Checks app and helper build/version parity, then verifies the service socket peer’s live CodeDirectory hash against the installed helper. A failed bootstrap or identity check triggers rollback. A successful launch allows removal of temporary backups.

### 4. Privileged Helper Trust Boundary: Developer ID vs. Ad-Hoc Builds

MountBridge enforces distinct IPC trust boundaries in `MountBridgeHelper` depending on how the application and helper are code-signed:

- **Developer ID Signed Builds (Production)**:
  - IPC peers are authenticated via kernel `LOCAL_PEERTOKEN` (`audit_token_t`) and an explicit `SecRequirement` pinning Apple Developer ID Application certificate OIDs (`1.2.840.113635.100.6.2.6` and `1.2.840.113635.100.6.1.13`), exact `subject.OU` Team ID matching the helper, allowed bundle identifiers, Hardened Runtime (`CS_RUNTIME`), `CS_REQUIRE_LV`, `!CS_GET_TASK_ALLOW`, `!CS_DEBUGGED`, and zero weakening entitlements (`get-task-allow`, `disable-library-validation`, `allow-dyld-environment-variables`, `cs.debugger`, `disable-executable-page-protection`).
  - When launched via `SMAppService` from a user-owned `.app` bundle, the helper stages tools into root-owned `/var/run/local.mountbridge/staged-helper`, cryptographically binding `CodeResources` to the running helper process's live CDHash and verifying SHA-256 + `codesign` + exact binary identifier for every staged file.
  - Privileged NTFS formatting (`action == "format"`) is enabled inside the root helper only for Developer ID peers.
- **Ad-Hoc Signed Builds (Open-Source / Local Developer Builds)**:
  - IPC peers are authenticated via `LOCAL_PEERTOKEN`, requiring the active console user (`uid >= 501`) and `SecCodeCopyPath` matching `/Applications/MountBridge.app/Contents/MacOS/MountBridge`.
  - Because an ad-hoc signature cannot cryptographically prove who re-signed a user-writable `/Applications/MountBridge.app`, ad-hoc mode limits the helper to `status`, `blockers` (strictly read-only process metadata on verified external physical disks, never exposing personal file paths or sending signals), `mount`, `unmount`, and `pruneUndo` strictly on verified external physical drives (mounted with `nodev,nosuid`).
  - **Destructive `format` is strictly blocked** in the helper without either Developer ID signing or a valid, root-owned single-use authorization ticket minted under an explicit administrator prompt (bound to the caller's UID, disk, session, size, scheme, and label, with a 60-second TTL and atomic unlink-before-parse consumption).
  - When running as `root` (`uid == 0`), external `.lproj/Localizable.strings` files are loaded only if the file and every ancestor directory are root-owned and non-group/world-writable; otherwise the helper falls back to compiled built-in string tables.

### 5. NTFS Preflight, Replay & Write Cache

- `ntfs-preflight`, `ntfs-replay`, and `ntfs-undo` are statically linked against a SHA-256 pinned NTFS-3G 2026.7.7 source build with zero third-party dynamic libraries.
- Writable replay refuses to run without an active `MOUNTBRIDGE_UNDO` journal; every block write records both before/after bytes and flushes with `F_FULLFSYNC` prior to modifying the target device. If an interrupted replay is later followed by an external clean repair (such as Windows `chkdsk`), `ntfs-preflight` switches to strict `ntfs-undo` (no `--resume`) so stale undo records can never overwrite newer Windows modifications.
- **Residual risk**: Parsing untrusted or intentionally malformed NTFS disk images invokes C code from upstream `libntfs-3g`. Do not connect hostile physical storage devices to a privileged helper without isolation.

### 6. Safe Blocker Inspection & User-Confirmed Client Force-Stop

- The root helper's `blockers` IPC action (protocol 11) is strictly **read-only**: it validates that the requested device is a live external physical disk, runs `/usr/sbin/lsof -b -w -nP -Fpcufa` (never `-Fn`, so personal file paths are never collected or returned), and never signals or terminates any process.
- Process termination runs exclusively unprivileged in the console user's app (`uid == getuid() != 0`), enforcing an immutable denylist (`launchd`, `WindowServer`, `Finder`, `MountBridge`, `MountBridgeHelper`, `mb-guard`, `mb-nfs`, `ntfs-*`, Spotlight/system daemons) plus user-protected apps.
- Automatic Tier-1 release touches only stateless console-user preview helpers (`QuickLookUIService`, `qlmanage`, `ThumbnailExtension`) with no write handles open.
- Explicit user-confirmed **Force Stop & Eject** verifies `(pid, startSec, startUsec)` via `PROC_PIDTBSDINFO` (anti-PID-reuse), `uid == getuid()`, protection status, and live mount handle before both Phase A (graceful `terminate()` / `SIGTERM`) and Phase B (`forceTerminate()` / `SIGKILL`), highlights active writers (`isWriting`) with a warning, and always follows up with ordinary clean `umount` + full write-back cache flush (`DKIOCSYNCHRONIZECACHE`) + `diskutil eject` (never `umount -f`).
