# Security Policy

## Supported Versions

| Version | Status |
| ------- | ------ |
| `2.0.x` | Supported (active open-source release line) |
| `< 2.0` | Unsupported (legacy private builds) |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities, especially issues involving privilege escalation, TOCTOU disk targeting, symlink handling, or NTFS parser memory corruption.

Instead, report vulnerabilities confidentially via **GitHub Private Vulnerability Reporting** (*Security → Advisories → Report a vulnerability* in this repository).

Please include:
- A clear description of the issue and affected component (`format-disk.sh`, `install-ntfs.sh`, `ntfs-preflight`, `ntfs-undo`, `mbcache.c`, FSKit module, or Swift app/helper).
- Reproduction steps using a **disposable disk image** (never a real disk).
- macOS version and architecture (`arm64` / `x86_64`).

We aim to acknowledge reports within **72 hours** and provide a status update or remediation plan within **7 days**.

---

## Threat Model & Architecture Security Analysis

MountBridge operates on external block devices and optionally installs a privileged helper daemon. Below is an honest accounting of trust boundaries, mitigations, and residual risks across our components and NTFS backends.

### 1. Local NTFS service

The default 1.1.0 build runs a privileged `mb-nfs` process per attachment. Its Unix socket lives under a private, randomly named directory in `/private/var/run`. Image tests run unprivileged with a separate temporary directory. No TCP or UDP listener, MOUNT service, or portmapper registration is needed. RPC AUTH_SYS alone is not a trust boundary. Access depends on socket directory permissions, the kernel mount, session-specific handles, the console UID and the helper's existing authorization checks.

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

**Recommendation**: On macOS 15.4+ / 26+, prefer the sandboxed **FSKit** backend once deployed with valid signing/entitlements. Use the **FUSE-T** backend only on single-user trusted Macs where loopback NFS exposure to other local processes is acceptable within your threat model.

### 2. Privileged Formatting (`Resources/format-disk.sh` & Built-in Helper Formatter)

- **Threats**: TOCTOU BSD device-name swap (`diskN` reassigned between confirmation dialog and `eraseDisk` / `mkntfs`), accidental targeting of internal/startup disks, argument injection via volume label (`-` prefix) or relative names (`.` / `..`), `PATH`/`PYTHONPATH` hijacking, or execution of tampered helper binaries.
- **Mitigations**:
  - When `MountBridgeHelper` is Developer ID signed, privileged NTFS formatting runs directly inside the root helper's built-in Swift formatter (never invoking `format-disk.sh`).
  - The standalone `format-disk.sh` fallback sanitizes `PATH="/usr/bin:/bin:/usr/sbin:/sbin"`, `LANG`/`LC_ALL="en_US.UTF-8"`, `umask 022`, and runs all embedded Python helpers in isolated mode (`/usr/bin/python3 -I -`).
  - `format-disk.sh` validates tool binaries (`mkntfs`, `ntfs-preflight`) via a single `dir_fd` (`O_DIRECTORY | O_NOFOLLOW`) traversal, verifies the enclosing app's `CodeResources` against its Mach-O `CSSLOT_RESOURCEDIR`, verifies SHA-256 of the staged binary against `CodeResources`, and enforces strict `codesign` (+ Apple Developer ID OIDs, Team ID, and exact binary identifier when Developer ID signed).
  - Enforces **fail-closed** live IOKit `IOMedia` `IORegistryEntryID` (`EXPECTED_SESSION`) verification, `Internal == False`, `OSInternal == False`, `VirtualOrPhysical == "Physical"`, startup APFS physical-store exclusion, and raw device TCC probing **before unmount**, **before `diskutil eraseDisk`**, and **again immediately before `mkntfs`** (eliminating the post-`eraseDisk` TOCTOU window).
  - Rejects volume labels starting with `-`, `.` / `..`, control characters, or illegal NTFS characters.

### 3. Helper Installation (`Resources/install-ntfs.sh`)

- **Threats**: Symlink/hardlink/FIFO smuggling inside `NTFSPayload`, TOCTOU bundle swap during staging, partial plist writes, stale unpatched root-owned backup copies remaining in `/Library/PrivilegedHelperTools/`, or untrusted package installers (`macFUSE.pkg` has been completely removed).
- **Mitigations**:
  - Traverses `NTFSPayload` strictly via `dir_fd` + `O_NOFOLLOW` against an explicit allowlist of expected subdirectories and files, copying into a root-owned `0700` staging directory while computing SHA-256 digests.
  - Verifies the SHA-256 of every copied file (both Mach-O tools/dylibs and scripts) against parent `MountBridge.app/Contents/_CodeSignature/CodeResources` sealed by `CSSLOT_RESOURCEDIR`, and runs strict `codesign --verify --strict` (+ Developer ID OIDs and matching Team ID when Developer ID signed) on every staged Mach-O and nested bundle inside root-owned staging.
  - Writes `/Library/LaunchDaemons/local.mountbridge.ntfs.plist` atomically via temp file + `chown root:wheel` + `chmod 644` + `mv`.
  - Rolls back cleanly if `launchctl bootstrap` fails, and removes temporary/legacy root backup directories immediately after a successful service start.

### 4. Privileged Helper Trust Boundary: Developer ID vs. Ad-Hoc Builds

MountBridge enforces distinct IPC trust boundaries in `MountBridgeHelper` depending on how the application and helper are code-signed:

- **Developer ID Signed Builds (Production)**:
  - IPC peers are authenticated via kernel `LOCAL_PEERTOKEN` (`audit_token_t`) and an explicit `SecRequirement` pinning Apple Developer ID Application certificate OIDs (`1.2.840.113635.100.6.2.6` and `1.2.840.113635.100.6.1.13`), exact `subject.OU` Team ID matching the helper, allowed bundle identifiers, Hardened Runtime (`CS_RUNTIME`), `CS_REQUIRE_LV`, `!CS_GET_TASK_ALLOW`, `!CS_DEBUGGED`, and zero weakening entitlements (`get-task-allow`, `disable-library-validation`, `allow-dyld-environment-variables`, `cs.debugger`, `disable-executable-page-protection`).
  - When launched via `SMAppService` from a user-owned `.app` bundle, the helper stages tools into root-owned `/var/run/local.mountbridge/staged-helper`, cryptographically binding `CodeResources` to the running helper process's live CDHash and verifying SHA-256 + `codesign` + exact binary identifier for every staged file.
  - Privileged NTFS formatting (`action == "format"`) is enabled inside the root helper only for Developer ID peers.
- **Ad-Hoc Signed Builds (Open-Source / Local Developer Builds)**:
  - IPC peers are authenticated via `LOCAL_PEERTOKEN`, requiring the active console user (`uid >= 501`) and `SecCodeCopyPath` matching `/Applications/MountBridge.app/Contents/MacOS/MountBridge`.
  - Because an ad-hoc signature cannot cryptographically prove who re-signed a user-writable `/Applications/MountBridge.app`, ad-hoc mode limits the helper to `status`, `mount`, `unmount`, and `pruneUndo` strictly on verified external physical drives (mounted with `nodev,nosuid`).
  - **Destructive `format` is strictly blocked** in the helper without Developer ID signing; formatting NTFS in ad-hoc builds always requires an explicit administrator authorization prompt.
  - When running as `root` (`uid == 0`), external `.lproj/Localizable.strings` files are loaded only if the file and every ancestor directory are root-owned and non-group/world-writable; otherwise the helper falls back to compiled built-in string tables.

### 5. NTFS Preflight, Replay & Write Cache

- `ntfs-preflight`, `ntfs-replay`, and `ntfs-undo` are statically linked against a SHA-256 pinned NTFS-3G 2026.7.7 source build with zero third-party dynamic libraries.
- Writable replay refuses to run without an active `MOUNTBRIDGE_UNDO` journal; every block write records both before/after bytes and flushes with `F_FULLFSYNC` prior to modifying the target device.
- **Residual risk**: Parsing untrusted or intentionally malformed NTFS disk images invokes C code from upstream `libntfs-3g`. Do not connect hostile physical storage devices to a privileged helper without isolation.
