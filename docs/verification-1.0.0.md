# MountBridge 1.0.0 Verification Summary

This document summarizes the automated build, security, data-integrity, and disposable-image verification performed for the **MountBridge 1.0.0** open-source release.

> **Verification Boundary:** Every automated test in this repository operates strictly on temporary files and disposable disk images created under `.build/` or `/tmp`. No test accesses physical user drives, `/Volumes` production mounts, `/Applications/MountBridge.app`, or `/Library/LaunchDaemons/`. Earlier pre-open-source development milestones are excluded from the public history; this summary reflects the clean v1.0.0 initial open-source release baseline.

---

## 1. Hermetic Build & Bundle Purity

| Check | Command / Scope | Verified Properties |
| :--- | :--- | :--- |
| **Static NTFS-3G toolchain** | `python3 Scripts/build-ntfs-tools.py --arch universal --min-macos 14.0` | Verifies pinned tarball SHA-256 (`d67b769025d32860549d35c2147e45024d172f81c540d750390ce3602c059dab`); compiles `arm64` + `x86_64` static `libntfs-3g.a` and 7 C utilities using Apple CLT only; exports `NTFS-COPYING`, `NTFS-COPYING.LIB`, `NTFS-AUTHORS`. |
| **Native FSKit RW extension** | `python3 Scripts/build-fskit-ntfs.py --arch universal --min-macos 15.4` | Builds `MountBridgeNTFS.appex` (`io.github.mountbridge.fskit.ntfs`, short name `mbntfs`) linked statically against `libntfs-3g.a`; `otool -L` confirms Apple system frameworks only (zero FUSE-T, macFUSE, `libintl`, or `libntfs` dylibs). |
| **Full App & DMG Pipeline** | `python3 Scripts/build.py --arch universal --dmg` | Compiles Universal 2 `MountBridge.app`, `MountBridge NTFS.app`, `libmbcache.dylib`, `mb-foreground`, `mb-guard`, embeds `MountBridgeNTFS.appex` and `SMAppService` LaunchDaemon plist (`io.github.mountbridge.helper.plist`), verifies strict `codesign`, enforces zero symlinks/special files in `NTFSPayload`, and asserts zero forbidden non-OSS files in the bundle. |
| **Bundle ID Isolation** | Info.plist & LaunchDaemon audit | Zero collisions across `io.github.mountbridge.app` (GUI app), `io.github.mountbridge.ntfs.helper` (helper bundle), `io.github.mountbridge.helper` (`SMAppService` LaunchDaemon), `io.github.mountbridge.fskit.ntfs` (FSKit RW appex), and `io.github.mountbridge.ownntfs` (experimental RO parser appex). |

---

## 2. Swift Core, Helper & NTFS Unit Tests

Compiled with `-warnings-as-errors` and executed automatically during `Scripts/build.py`:

| Suite | Coverage |
| :--- | :--- |
| `Tests/CoreTests.swift` | Device/whole-disk validation, startup APFS physical store exclusion, volume classification, command timeout/output bounds, and English/Russian localization lookups. |
| `Tests/EjectionTests.swift` | Patient ejection state machine, double-verified disconnect, blocker classification (protected system/user apps vs. disk-hosted binaries), and safe metadata cleanup guards (`lstat` + `st_dev`). |
| `Tests/RecoveryTests.swift` | Native mount recovery, read-only fallback decisions, and device identity change aborts. |
| `Tests/MaintenanceTests.swift` | Quick health check, S.M.A.R.T. failure refusal, verification/repair gating, and cross-disk rescue destination validation. |
| `Tests/FormatTests.swift` | Label validation (NTFS/exFAT/FAT32/APFS/HFS+, leading-`-` rejection), 2 TiB MBR limit, hardware safety target checks, helper-first NTFS format path, and `MOUNTBRIDGE_FORMAT_OK` / `MOUNTBRIDGE_FORMAT_FDA_REQUIRED` marker parsing. |
| `Tests/NTFSTests.swift` | Helper protocol v6 serialization, peer verification rules, backend detection (`fskit`, `fuset-system`, `fuset-bundled`, `none`), handoff sequencing, and circuit-breaker backoff. |
| `Tests/UITests.swift` | Offscreen Retina rendering across Dark/Light Mode, narrow widths, and RTL locales (50 languages); unified `MountBridgeTabBar` across Settings/Help/Onboarding; interactive Menu Bar Popover & right-click quick menu; status-bar drive count badge & adaptive icon states; Drag & Drop to Eject; opt-in Global Hotkey (without Accessibility permission); full keyboard navigation (`↑/↓`, `⌘E`, `⌘O`, `⌘T`, `⌘1–9`); Finder Services; per-drive `Exclude from Eject All` pinning; exFAT formatting & AppKit Main Menu structure. |

---

## 3. C Reliability, Preflight, Journal Replay & Write Cache

| Script | Verified Scenarios |
| :--- | :--- |
| `Scripts/test-preflight.py` | Clean NTFS approval (`rc=0`), dirty/`chkdsk` refusal (`rc=21`), Windows hibernation refusal (`rc=22`), pending `$LogFile` detection (`rc=23`), Windows Fast Startup refusal (`rc=24`), corrupt empty `$LogFile` `0xff` reset without altering user files, SHA-256 boot-sector fingerprinting, and undo journal pruning (`--prune-undo`). |
| `Scripts/test-replay.py` | Read-only `$LogFile` dry run, transactional replay with `F_FULLFSYNC` undo journal recording, interrupted replay recovery via `ntfs-undo --resume`, and byte-for-byte rollback verification on failure. |
| `Scripts/test-cache.py` | `libmbcache.dylib` `MB_CACHE_MODE=safe` (modification-sequence flush + strict `fsync`/`F_FULLFSYNC`), `MB_CACHE_MODE=fast` (interval coalescing + block-offset sort), sticky `EIO` on write-back failure, `O_EXLOCK` / fallback lock protection, `MOUNTBRIDGE_NO_CACHE=1` bypass, and `mb-guard` dead-port `NFS4ERR_STALE` recovery. |

---

## 4. Native Apple FSKit Read-Write NTFS Module

| Script | Verified Scenarios |
| :--- | :--- |
| `Scripts/test-fskit-ntfs.py` | **47 automated end-to-end checks** across both **512-byte** and **4096-byte** sector NTFS images (plus direct ObjC `MBFSKitNTFSVolume` tests): bundle `codesign` & `otool -L` purity, 512e MBR partial-tail RMW clamping, `probe`, RW mount, `statfs`, multi-MB sequential + random unaligned writes, `truncate` grow/shrink zero-fill, 100 ns timestamps & `UF_HIDDEN`, 240-entry paginated `readdir` with attributes (`enumerateDirectory` anti-deadlock & per-dir `dirVerifier` invalidation), `rename` (case-only, hardlink no-op, cross-directory, overwrite, cycle & `ENOTEMPTY`), DOS 8.3 hardlink delete, 64-bit `MFT_REF` `-ESTALE`, hardlinks, symlinks, unlink/rmdir, `sync`, clean unmount + fresh remount verification, negative fail-closed RW refusal (`-EROFS`) leaving zero bytes altered on dirty/hibernated/pending-log/Fast-Startup images, and final `ntfs-preflight --check-only` exit `0`. |
| `Scripts/test-native-ntfs.py` | Experimental pure-Swift read-only NTFS parser (`Sources/NativeNTFS/`) unit & image checks. |

---

## 5. Disposable-Image Integration Tests

| Script | Verified Scenarios |
| :--- | :--- |
| `Scripts/test-format-image.py` | End-to-end `Resources/format-disk.sh` on 320 MB virtual `SPARSE` images: GPT ASCII label, GPT 22-character UTF-8 Cyrillic label, MBR ASCII label, and mounted APFS → NTFS formatting with unset `LANG` and a Cyrillic label; negative controls rejecting mismatched disk size and mismatched live IOKit `mediaSession` (anti-TOCTOU swap guard); independent verification via `ntfs-preflight --check-only`, `/sbin/fstyp`, partition scheme check, and `diskutil mount readOnly` exact volume name verification. |
| `Scripts/test-image.py` | Disposable HFS+ image ejection with an active working-directory blocker process, dissent detection, automatic retry upon blocker exit, and read-only reattach content integrity check. |
| `Scripts/test-maintenance-image.py` | Disposable HFS+, exFAT (clean verify, busy `-69673` `.blocked`, real main-boot corruption → `.needsRepair` → approved repair → `.repaired` + payload intact, and cross-disk `ditto` file rescue), FAT32, and APFS verification & payload integrity checks. |
| `Scripts/test-da-unmount.py` | Production inventory exclusion of virtual images, Disk Arbitration dissent detection under open directory handle, clean ordinary unmount after release, and sentinel verification. |
| `Scripts/test-backup-archive.py` | Generic `Scripts/backup-volume.py` PAX archive + extended attributes + AppleDouble sidecar round-trip integrity check. |

---

## 6. Static Syntax, Localization & OSS Hygiene

| Check | Command |
| :--- | :--- |
| Python syntax | `python3 -m py_compile Scripts/build.py Scripts/build-fskit-ntfs.py Scripts/build-native-ntfs.py Scripts/test-image.py Scripts/test-maintenance-image.py Scripts/test-da-unmount.py` |
| Shell syntax | `bash -n Resources/install-ntfs.sh Resources/format-disk.sh Sources/NTFSCache/ntfs-3g-nfs.sh` |
| Homebrew Cask syntax | `/usr/bin/ruby -c Casks/mountbridge.rb` |
| Localization plists & placeholders | `python3 Scripts/test-localizations.py` (all 50 `.lproj` locales, `plutil -lint`, 1:1 key parity, format-specifier parity & native coverage) |
| SwiftPM manifest | `swift package dump-package > /dev/null` |
| Git & OSS purity | Enforced in `.github/workflows/ci.yml` (`oss-hygiene` job): verifies pinned tarball SHA-256, zero tracked proprietary binaries or FUSE-T provenance files, and zero personal paths or host-specific identifiers. |

---

## 7. Deployment Prerequisites Not Covered by Local Ad-Hoc Builds

- **FSKit System Activation (macOS 15.4+):** Registering and enabling `MountBridgeNTFS.appex` in *System Settings → General → Login Items & Extensions → File System Extensions* requires signing with an **Apple Developer ID** certificate, an embedded provisioning profile (`--fskit-profile`), and Apple's `com.apple.developer.fskit.fsmodule` entitlement, followed by notarization (`xcrun notarytool`). Ad-hoc local builds verify compilation, linkage purity, and the 47-check RW engine + ObjC `MBFSKitNTFSVolume` suite without installing an extension into macOS.
- **Hardened Runtime & Optional Private FUSE-T Builds:** Pure GPLv3+ open-source builds do not ship proprietary FUSE-T binaries (`go-nfsv4`, `libfuse-t`) or `ntfs-3g-nfs.bin`. For private non-commercial builds using `--bundle-local-fuset`, macOS Hardened Runtime ignores `DYLD_INSERT_LIBRARIES`, so signed FUSE-T builds should directly link `mbcache.c` with `-DMBCACHE_DIRECT_LINK` (or target the native FSKit backend on macOS 15.4+).
