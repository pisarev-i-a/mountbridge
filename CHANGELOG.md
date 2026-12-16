# Changelog

All notable changes to **MountBridge** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- Show **No Response** when macOS reports a stalled local NFS mount. Keep the access mode separate from connection health so the app can still identify and safely eject the volume.
- Dismiss successful mount messages after eight seconds and clear obsolete messages when a volume changes state. Keep warnings associated with the original drive.
- Retain manual refresh requests during an active scan and clear inventory notices when a complete scan succeeds.

### Changed
- Include the build number in the window footer, About and diagnostics.

## [1.1.0] - 2026-12-16

Pre-release · Build 11 · macOS 14 or later · Apple Silicon and Intel

### Added
- Add per-volume NTFS automount preferences, read-only handoff and single-volume unmount. Remember restrictions by UUID and isolate UUID-less devices by attachment.
- Include a native installer and formatter verifier for Macs without developer tools. Verify the running helper against the staged binary and restore the previous installation on startup failure.
- Ship a GPL local NFSv3 server backed by the existing NTFS-3G volume engine in the default macOS build. The NTFS wizard identifies the built-in driver independently of FSKit signing or FUSE-T installations.
- Exercise the macOS NFS client on disposable images and check RPC authorization, replay, metadata operations, volume capacity, busy removal and remount integrity.

### Changed
- Display Drive Diagnostics on NTFS and offer Check & Repair only where macOS supports filesystem repair.
- Use the volume label in Finder while retaining the private socket and unique mount identity. Reuse NTFS-3G allocation counters during capacity checks to avoid repeated bitmap scans on large drives.
- Offer setup on first launch and make automatic mounting opt-in on new installations. Preserve prior settings during upgrades.
- Update the NTFS helper to protocol 9. Install it through the setup wizard after safely ejecting volumes managed by older versions. The built-in server uses Safe cache mode.

### Fixed
- Preserve both file versions after interrupted renames. Reject stale commit handles and reserved Windows device names.
- Keep the drive list and scrollbar stable across background scans, missing capacity data and device removal.
- Avoid reopening a failed or uncertain write session after sleep. Revalidate the physical drive before unmounting and preserve close errors during driver shutdown.
- Reject competing DiskPilot exports, filter metadata partitions and support MBR volumes without UUIDs.
- Bind each local NTFS driver to the original IOMedia attachment. After a disconnect, retire the old NFS mount even if the server is still running. Retry ordinary unmounts while files are busy and reject a new writer until the old session drains.
- Verify a second attached disk before treating a matching UUID as a clone. Refuse recycled device names, occupied destinations and unverified media sessions.
- Route signed FSKit requests to the embedded `mbntfs` module and check the actual mount source and access mode. Keep the macOS read-only mount in place when the selected backend is unavailable.
- Build the opt-in local driver from the pinned NTFS-3G source and FUSE-T 1.2.7 SDK. This removes the previous dependency on separately supplied NTFS-3G and gettext libraries.


## [1.0.0] - 2026-12-11

Initial public open-source release of **MountBridge** under `GPL-3.0-or-later`.

### Added
- **Safe Multi-Partition Ejection & Blocker Management**: Unmounts and ejects every partition on a physical external drive, flushes pending NTFS writes, identifies blocking apps and processes, retries safely on transient busy states, and double-verifies physical disconnect confirmation — never running force unmount or `SIGKILL`.
- **Built for macOS**: Interactive menu bar popover (`MenuBarPopoverView`) + classic right-click quick menu, drag-and-drop ejection (menu bar, main window, and Dock), Finder Services (`Eject with MountBridge`, `Inspect with MountBridge`), opt-in global `Eject All` hotkey via Carbon `RegisterEventHotKey` (zero Accessibility permission), full keyboard navigation (`↑/↓`, `⌘1–⌘9`, `⌘E`, `⌘⇧E`, `⌘O`, `⌘T`, `⌘I`, `⌘R`), per-drive `Exclude from Eject All` pinning, sleep auto-eject with identity-verified wake remount, and opt-in `.DS_Store` / `._*` cleanup before ejection.
- **Native Apple FSKit Read-Write NTFS Module (`MountBridgeNTFS.appex`)**: Sandboxed pure `GPL-3.0-or-later` FSKit extension (`macOS 15.4+`) statically linked against `libntfs-3g.a`, with block-aligned RMW I/O, full 64-bit `MFT_REF` (`ino` + `sequence_number`) unlink-while-open protection, and a fail-closed two-phase safety gate (`-EROFS` on dirty, hibernated, pending-log, or Windows Fast Startup volumes).
- **Verified External Disk Formatting (`Format…`)**: Formats external physical disks as NTFS (via bundled `mkntfs -Q -U` with post-format `ntfs-preflight --check-only` validation), exFAT, APFS, HFS+, or FAT32 across GPT and MBR schemes with live `IOMedia` `IORegistryEntryID` session verification and explicit device-ID confirmation.
- **Check, Repair & Cross-Disk File Rescue**: Quick drive inspection (mount, filesystem, access mode, S.M.A.R.T. status), full macOS filesystem verification and confirmed repair for APFS/HFS+/exFAT/FAT, and read-only cross-disk file rescue using system `ditto` strictly to another physical drive or Mac folder.
- **Transactional NTFS `$LogFile` Preflight & Rollback**: Read-only preflight gate (`ntfs-preflight`), dry-run-first journal replay (`ntfs-replay`), durable `F_FULLFSYNC` undo journaling (`ntfs-undo` with resumable `--resume` rollback), user-space write cache (`libmbcache.dylib`, strict durability `MB_CACHE_MODE=safe`), and per-volume anti-hang watchdog (`mb-guard`).
- **50-Language Localization & RTL Layout**: Instant in-app switching across 50 Apple-valid macOS locales (including native right-to-left layouts for Arabic, Persian, Urdu, and Hebrew) with localized helper replies.
- **Hermetic Universal 2 Build Pipeline (`Scripts/build.py` & `Scripts/build-ntfs-tools.py`)**: Builds `arm64` + `x86_64` Universal binaries, static `libntfs-3g.a`, all seven NTFS CLI utilities, and `MountBridgeNTFS.appex` from the SHA-256 pinned NTFS-3G `2026.7.7` source tarball using Apple Command Line Tools only (zero Homebrew, Xcode, `libintl`, or proprietary runtime dependencies).
- **Open-Source Infrastructure**: `Package.swift`, `.github/workflows/ci.yml`, `Casks/mountbridge.rb`, `CONTRIBUTING.md`, `SECURITY.md`, verbatim FSF GPLv3 `LICENSE` (`GPL-3.0-or-later`), bundled `THIRD_PARTY_NOTICES.md`, and GPLv3 §5(a) / GPLv2 §2(a) modification notices in adapted upstream sources.

### Security & Reliability
- Hardened privileged helper IPC (`LOCAL_PEERTOKEN` + `Security.framework` verification, Developer ID OIDs + Hardened Runtime enforcement, root-owned `O_NOFOLLOW` tool staging, and `isTrustedRootOwnedFile` checks on every privileged spawn).
- Hardened `Resources/format-disk.sh` and `Resources/install-ntfs.sh` with strict `PATH`, `umask 022`, isolated `/usr/bin/python3 -I`, symlink/special-file rejection, and dual live `IOMedia` session verification.
- Zero telemetry, zero network requests, and zero kernel extensions (`kext`).
