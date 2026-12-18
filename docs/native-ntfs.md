# Native Apple FSKit NTFS Architecture

MountBridge contains two independent FSKit NTFS implementations with clearly distinct goals and maturity levels:

1. **Production-Track Read-Write FSKit Module (`Sources/FSKitNTFS/` → `MountBridgeNTFS.appex`)** — A pure-GPLv3+ Apple FSKit (`macOS 15.4+`) read/write filesystem extension backed by MountBridge's statically linked `libntfs-3g.a`, without FUSE-T, macFUSE, `libintl`, or loopback NFS.
2. **Experimental Pure-Swift Read-Only NTFS Parser (`Sources/NativeNTFS/` → `MountBridgeNativeNTFS` / `MountBridgeOwnNTFS.appex`)** — A from-scratch Swift NTFS reader and CLI extraction tool with no dependency on `libntfs-3g` (read-only; writes are not implemented).

---

## Part 1: Read-Write Apple FSKit NTFS Module (`Sources/FSKitNTFS/`)

### Why FSKit + Static `libntfs-3g.a`?
Traditional macOS NTFS solutions rely on either kernel extensions (requiring Recovery Mode security downgrades), macFUSE, or a loopback TCP NFSv4 daemon (`FUSE-T` / `go-nfsv4`). Apple's **FSKit** framework (introduced in macOS 15.4) allows user-space filesystems to run directly as sandboxed App Extensions (`com.apple.fskit.fsmodule`) communicating over Apple-managed kernel XPC/Mach channels with direct `FSBlockDeviceResource` block I/O.

By compiling NTFS-3G 2026.7.7's core library into a hermetic static archive (`.build/ntfs-tools/lib/libntfs-3g.a`) and bridging it directly to `FSBlockDeviceResource`, MountBridge achieves:
- **Pure `GPL-3.0-or-later` licensing** with no third-party dynamic libraries (`otool -L` reports only Apple system frameworks and `/usr/lib/`).
- **Direct block I/O** without `127.0.0.1` loopback NFS networking or kernel extensions.
- **Native OS sandboxing** (`com.apple.security.app-sandbox`) and kernel-enforced lifecycle/unmount isolation.

### Layered Architecture

```
macOS Kernel / VFS / DiskArbitration
        │  (Apple FSKit XPC + FSBlockDeviceResource)
        ▼
┌─────────────────────────────────────────────────────────────┐
│  Extension.swift  (@main UnaryFileSystemExtension)          │
│  FSKitNTFS.m      (MBFSKitNTFSFileSystem & MBFSKitNTFSVolume│
│                    FSVolumeOperations + ReadWriteOperations)│
└───────────────────────────┬─────────────────────────────────┘
                            │
                            ▼
┌─────────────────────────────────────────────────────────────┐
│  NTFS3GVolumeEngine.c / .h                                  │
│  • Thread-safe volume mutex & inode/dentry operations       │
│  • Fail-closed RW safety gate (dirty/hiber/log/fast-startup)│
│  • Full POSIX CRUD, B+tree readdir, rename, links, setattr  │
└───────────────────────────┬─────────────────────────────────┘
                            │  (static libntfs-3g.a)
                            ▼
┌─────────────────────────────────────────────────────────────┐
│  FSKitBlockIO.c / .h  (ntfs_device_operations bridge)       │
│  • Enforces max(block_size, physical_block_size) alignment  │
│  • Aligned bounce buffers + automatic sub-block RMW         │
│  • Maps metadataFlushWithError: for barrier sync            │
└─────────────────────────────────────────────────────────────┘
```

### Component Breakdown

| File | Role |
| :--- | :--- |
| `Sources/FSKitNTFS/Extension.swift` | Minimal Swift `@main` entry point conforming to `UnaryFileSystemExtension`. |
| `Sources/FSKitNTFS/FSKitNTFS.h` / `.m` | Objective-C FSKit adapter implementing `FSUnaryFileSystemOperations`, `FSManageableResourceMaintenanceOperations`, `FSVolumeOperations`, and `FSVolumeReadWriteOperations`. Wraps `FSBlockDeviceResource` reads, writes, and `metadataFlushWithError:` into `mb_block_io_desc_t`. |
| `Sources/FSKitNTFS/FSKitBlockIO.h` / `.c` | Custom `ntfs_device_operations` backend (`mb_fskit_ntfs_device_ops()`). Guarantees every underlying block transfer is aligned in offset, length, and buffer pointer to `max(logicalBlockSize, physicalBlockSize)` (512B or 4096B) using automatic read-modify-write for unaligned byte spans, plus POSIX file-descriptor/image adapters for offline integration tests. |
| `Sources/FSKitNTFS/NTFS3GVolumeEngine.h` / `.c` | Thread-safe C engine wrapping static `libntfs-3g.a`. Implements `mb_ntfs_probe`, `mb_ntfs_open`/`close`, `statfs`, `sync`, `getattr`, `setattr`, `lookup`, paginated `readdir`, `read`, `write`, `create`, `create_symlink`, `readlink`, `link`, `remove`, and `rename`. |

### Bundle Metadata & Entitlements
Built into `.build/fskit/MountBridgeNTFS.appex` and embedded by `Scripts/build.py` (enabled by default via `--with-fskit`) at `MountBridge.app/Contents/Extensions/MountBridgeNTFS.appex`:
- `CFBundleIdentifier`: `<bundle-id-prefix>.fskit.ntfs` (default `io.github.mountbridge.fskit.ntfs`)
- `LSMinimumSystemVersion`: `15.4` (or higher if `--min-macos > 15.4`)
- `EXExtensionPointIdentifier`: `com.apple.fskit.fsmodule`
- `FSShortName`: `mbntfs`
- `FSSupportsBlockResources`: `true`
- Entitlements template (`.build/fskit/FSKit.entitlements.plist`):
  - `com.apple.developer.fskit.fsmodule = true`
  - `com.apple.security.app-sandbox = true`

### Capability & Verification Matrix

| Capability | Status | Details & Verification |
| :--- | :--- | :--- |
| **Volume Probe & Identity** | **Implemented & Verified** | Rejects non-NTFS media; extracts deterministic 16-byte volume UUID, exact UTF-8 volume label, sector/cluster geometry, and health flags with zero writes. |
| **Fail-Closed RW Safety Gate** | **Implemented & Verified** | Refuses RW open (`-EROFS`) and allows safe RO open on all four unsafe states: `chkdsk` dirty flag, Windows hibernation (`hiberfil.sys`), pending `$LogFile`, and Windows Fast Startup cache. Confirmed byte-identical SHA-256 on all four fixtures after refused RW opens. |
| **File & Directory CRUD** | **Implemented & Verified** | Nested directory creation, Unicode names, case-preserving lookup, `EEXIST`, multi-MiB writes, 60 random unaligned overwrites, resident → non-resident data attribute promotion, `unlink`/`rmdir` (`ENOTEMPTY`, `EISDIR`, `ENOTDIR`), and 120-file B+tree shrink. |
| **Attributes & Metadata** | **Implemented & Verified** | `setattr` truncate (shrink & grow with zero-fill), 100ns NTFS timestamps (`birthtime`, `mtime`, `ctime`, `atime`), `UF_HIDDEN` BSD flag mapping, and `statfs` capacity reporting. |
| **Paginated B+Tree `readdir`** | **Implemented & Verified** | Cookie-based pagination across a 240-entry B+tree directory (both with and without `.`/`..`) with zero duplicates and zero missed entries. |
| **Rename & Links** | **Implemented & Verified** | Same-directory, case-only, no-op, cross-directory, overwrite, non-empty directory move, cycle detection, `ENOTEMPTY`, POSIX hard links (`link_count` 2 → 1), and NTFS symlinks (`create_symlink`, `getattr`, `readlink`). |
| **Post-Unmount Cleanliness** | **Implemented & Verified** | Fresh remount byte-for-byte verification of all files, timestamps, links, and B+tree structure, followed by `ntfs-preflight --check-only` exiting `0` (100% clean NTFS volume) on **both 512B and 4096B sector images**. |
| **System-Only Linkage** | **Implemented & Verified** | `otool -L` verified zero references to `macFUSE`, `libfuse`, `fuse-t`, `libintl`, or shared `libntfs`. |
| **Production macOS Activation** | **Requires Apple Developer ID** | Apple restricts `com.apple.developer.fskit.fsmodule` activation on macOS 15.4+ to releases signed with an Apple Developer ID + Apple-provisioned FSKit entitlement. Local ad-hoc signed builds are verified compile/test artifacts only and will not be loaded by macOS for live physical mounts until signed with a valid Developer ID profile. |

### Building & Running the 47-Check Verification Suite

```sh
# Build Universal 2 MountBridgeNTFS.appex + standalone fskit-ntfs-tests binary
python3 Scripts/build-fskit-ntfs.py --arch universal

# Run all 47 end-to-end integration checks (512B + 4096B disposable images + ObjC wrapper)
python3 Scripts/test-fskit-ntfs.py
```

The test harness (`Scripts/test-fskit-ntfs.py` + `Tests/FSKitNTFS/FSKitNTFSTests.c` + Objective-C wrapper tests) runs entirely on disposable images inside `.build/` and writes a machine-readable report to `.build/fskit/test-report.json`:
- **1 bundle check:** `codesign --verify --strict`, `Info.plist` FSKit attributes, and zero FUSE/`libintl` linkage.
- **21 checks on 512-byte sector images + 21 checks on 4096-byte sector images (42 checks):** `FSKitBlockIO` 4K alignment/RMW/512e MBR partial-tail/OOB/EROFS unit checks, non-NTFS rejection, probe UUID/label/health, RW mount + `statfs`, nested/Unicode directories, multi-MB + unaligned overwrites, `setattr` truncate/timestamps/`UF_HIDDEN`, 240-entry paginated `readdir` (with/without attrs and re-entrant `getattr`), full `rename` matrix + create rollback, hardlinks + symlinks, `unlink`/`rmdir` + 120-file B+tree shrink, 64-bit `MFT_REF` sequence-number `-ESTALE` protection, sync + umount + fresh remount byte-for-byte check, 4 negative safety-gate checks (dirty, hibernated, pending-log, fast-startup) + byte-identical fixture hash verification, DOS 8.3 hardlink regression, and final `ntfs-preflight --check-only` exit `0`.
- **4 Objective-C wrapper checks:** `MBFSKitNTFSVolume` `enumerateDirectory` with attributes (zero deadlock), `dirVerifier` invalidation across mutations, `volumeStatistics` before/after close, and final `ntfs-preflight --check-only` verification.

> **Verification Scope & Limitations:** Passing the offline integration checks on disposable 512B/4096B images proves engine, alignment, safety-gate, MFT sequence-number, and NTFS structural correctness at the C/libntfs-3g boundary, but does **not** substitute for signed end-to-end live Finder/VFS testing inside macOS 15.4+ under an Apple Developer ID FSKit entitlement (including sleep/wake, hot-unplug revocation, and Windows `chkdsk` cross-validation).

---

## Part 2: Experimental Pure-Swift Read-Only NTFS Core (`Sources/NativeNTFS/`)

Alongside the production-track `Sources/FSKitNTFS/` RW module, MountBridge retains a standalone **from-scratch Swift read-only NTFS parser** under `Sources/NativeNTFS/` with **zero** dependency on `libntfs-3g`, `macFUSE`, or `FUSE-T`.

### Status & Capabilities
- **Read-only (`EROFS` for all write operations).** Does not replace MountBridge's RW NTFS backends and is **not** embedded in `MountBridge.app`.
- **Parser (`Reader.swift`):** Independently parses the NTFS boot sector, volume geometry, MFT records, update-sequence/fixup arrays, file reference generation numbers, resident & non-resident data runs (signed relative LCNs), sparse ranges, uninitialized file tails (zero-filled rather than leaking disk slack), `INDEX_ROOT` / `INDEX_ALLOCATION` B+trees with bitmap/VCN/cycle validation, and UTF-16 names with `$UpCase`.
- **Safe CLI Extraction (`Image.swift`, `CLI.swift`):** Opens regular NTFS partition image files strictly `O_RDONLY` (rejects symlinks and raw devices), detects image mutation mid-read, and exports single files atomically via `fsync` + `RENAME_EXCL` without overwriting existing targets.
- **Read-Only FSKit Prototype (`Bridge.swift`, `NativeFS.m`, `Extension.swift`):** Compiles into `.build/native/MountBridgeOwnNTFS.appex` with empty `FSMediaTypes` (never intercepts physical drives).
- **Known Limitations:** No write support; rejects `ATTRIBUTE_LIST` spanning multiple MFT records, compressed/encrypted streams, and reparse points; does not export Alternate Data Streams (ADS), ACLs, or xattrs.

### Building & Testing the Pure-Swift Read-Only Core

```sh
python3 Scripts/build-native-ntfs.py
python3 Scripts/test-native-ntfs.py

# CLI usage on a raw NTFS partition image (boot sector at offset 0)
.build/native/MountBridgeNativeNTFS info /path/to/partition.img
.build/native/MountBridgeNativeNTFS list /path/to/partition.img /
.build/native/MountBridgeNativeNTFS extract /path/to/partition.img /file.txt /path/to/output.txt
```

`Scripts/test-native-ntfs.py` runs 19 parser unit checks (including 12,000 deterministic corrupted fuzz inputs) and 54 integration checks across 512B and 4096B disposable images generated by `.build/ntfs-tools/bin/{mkntfs,ntfscp}`, verifying that the SHA-256 hash of every input image remains identical before and after all reads.

---

## Primary References

- [Apple FSKit Documentation](https://developer.apple.com/documentation/fskit)
- [Apple FSKit Module Entitlement (`com.apple.developer.fskit.fsmodule`)](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.fskit.fsmodule)
- [Microsoft NTFS Master File Table (MFT)](https://learn.microsoft.com/en-us/windows/win32/devnotes/master-file-table)
- [Tuxera NTFS-3G Upstream](https://github.com/tuxera/ntfs-3g)
