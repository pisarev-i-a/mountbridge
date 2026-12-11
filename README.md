<p align="center">
  <img alt="MountBridge — Safe External Drives & Native NTFS for macOS" src="docs/assets/hero-light.jpg" width="100%">
</p>

<div align="center">

# MountBridge

**Safe ejection, verified formatting, and zero-kext NTFS tooling for macOS external drives.**

[English](README.md) · [Русский](README.ru.md)

[![macOS 14+ Universal](https://img.shields.io/badge/macOS-14%2B%20Universal%202-0ea5e9?style=flat-square)](#quick-start)
[![No Kext](https://img.shields.io/badge/Kernel%20Extensions-None%20Required-10b981?style=flat-square)](#architecture)
[![FSKit Ready](https://img.shields.io/badge/FSKit-RW%20Module%20Ready-6366f1?style=flat-square)](#native-fskit-ntfs-backend)
[![50 Languages](https://img.shields.io/badge/Languages-50%20%28incl.%20RTL%29-8b5cf6?style=flat-square)](#why-mountbridge)
[![License: GPL-3.0-or-later](https://img.shields.io/badge/License-GPL--3.0--or--later-3b82f6?style=flat-square)](LICENSE)

[Features](#why-mountbridge) · [Comparison](#how-mountbridge-compares) · [Architecture](#architecture) · [Quick Start](#quick-start) · [FSKit Backend](#native-fskit-ntfs-backend) · [Security](#security-data-integrity-and-licensing)

</div>

---

External drives on macOS fail in subtle, costly ways: NTFS volumes mount read-only, crashed FUSE/NFS daemons freeze Finder, unclean Windows removals block writes with cryptic errors, and impatient ejects risk data loss.

**MountBridge** is an open-source macOS menu-bar and desktop utility written in Swift and C under `GPL-3.0-or-later`. It manages NTFS, exFAT, APFS, HFS+, and FAT32 external drives without kernel extensions or lowering macOS security settings, with native interfaces in **50 languages** (including right-to-left layouts for Arabic, Persian, Urdu, and Hebrew).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/ui-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/ui-light.png">
    <img alt="MountBridge Interface — Dark & Light Mode" src="docs/assets/ui-dark.png" width="760">
  </picture>
</p>
<p align="center"><sub>Native SwiftUI and AppKit interface with physical-disk grouping, non-blocking capacity meters, interactive menu bar popover, drag-and-drop ejection, full keyboard control, guided NTFS setup, 50 languages (including RTL), and VoiceOver support.</sub></p>

<table align="center">
  <tr>
    <td align="center" width="50%">
      <img alt="MountBridge Interactive Menu Bar Popover" src="docs/assets/menubar-dark.png" width="100%">
      <br><sub><b>Interactive Menu Bar Popover</b><br>Live drive cards, right-click quick menu, drag &amp; drop to eject &amp; drive count badge</sub>
    </td>
    <td align="center" width="50%">
      <img alt="MountBridge Safe NTFS Formatter" src="docs/assets/format-dark.png" width="100%">
      <br><sub><b>Safe NTFS Formatter</b><br>Dual anti-TOCTOU &amp; 2-step confirmation</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img alt="MountBridge Ejection and Sleep Settings" src="docs/assets/settings-dark.png" width="100%">
      <br><sub><b>Ejection, Sleep &amp; Global Hotkey</b><br>Sleep auto-eject, opt-in global hotkey, <code>.DS_Store</code> cleanup &amp; protected apps</sub>
    </td>
    <td align="center" width="50%">
      <img alt="MountBridge Guided NTFS Onboarding" src="docs/assets/onboarding-dark.png" width="100%">
      <br><sub><b>3-Step Guided Onboarding</b><br>FSKit / FUSE-T detection &amp; live FDA status</sub>
    </td>
  </tr>
</table>

---

## Why MountBridge?

Each layer of MountBridge addresses concrete failure modes on physical USB and Thunderbolt drives:

### 1. Anti-Hang `mb-guard` NFSv4 Watchdog
When an NTFS-over-loopback-NFS driver crashes on macOS, pending kernel NFS RPCs normally lock up Finder and every application touching `/Volumes` until reboot.
- `mb-guard` monitors each NTFS mount with an exclusive per-device `flock` and `CLOCK_UPTIME_RAW` timers.
- If the driver or NFS server dies, `mb-guard` reclaims the freed loopback port within **1–3 seconds**, replies `NFS4ERR_STALE` to unblock stalled processes immediately, tears down the dead mount cleanly, and remounts the volume after re-verifying physical device identity and running `ntfs-preflight --check-only` (rate-limited to 3 restarts per 15 minutes; never auto-restarts after intentional unmount, drive unplug, or in `fast` write-back cache mode).

### 2. Transactional Windows `$LogFile` Replay + Persistent Undo Journal
Unplugging a drive from Windows without "Safely Remove Hardware" leaves committed transactions pending in `$LogFile`, blocking normal NTFS-3G writes.
- `ntfs-preflight` inspects NTFS metadata strictly read-only.
- If a valid Windows restart page has pending entries, `ntfs-replay` first executes a **zero-write dry run**. Only after dry-run success does it replay transactions while writing every original and updated sector first to a durable undo journal under `/var/db/local.mountbridge/undo-*.dpundo` flushed with `F_FULLFSYNC` and keyed by the volume's **SHA-256 boot-sector fingerprint** (surviving power loss, `/var/run` wipes, and BSD renumbering such as `disk6s2 → disk9s2`).
- On any failure, interruption, or unclean post-replay check, `ntfs-undo --resume` rolls back every modified byte automatically after verifying the on-disk bytes match the journal.
- Unreplayable empty/corrupt journals (e.g., from TVs or set-top boxes with zero valid restart pages) are safely reset to `0xff` in synced 1 MiB chunks without modifying files.
- **Hard safety line:** Windows Hibernation (`hiberfil.sys`), Windows Fast Startup metadata, and `chkdsk` dirty volume flags are **never** cleared or bypassed.

### 3. Safe-by-Default `libmbcache` Write Cache with IOKit Sleep Flush
Direct NTFS-3G writes through buffered `/dev/diskN` incur 16 KiB page overhead and per-commit flushes on macOS, while FUSE-T's default attribute cache degrades linearly across thousands of folders.
- `libmbcache.dylib` interposes only the target device descriptor via `/dev/rdiskN`, coalescing 4 KiB pages into ordered writes up to **8 MiB**, paired with FUSE-T `noattrcache` (`--attrcache=false`) for constant-time directory operations.
- **Safe Mode (Default, `MB_CACHE_MODE=safe`):** Every `fsync()`, `F_FULLFSYNC`, `F_BARRIERFSYNC`, and `F_FLUSH_DATA` flushes dirty pages in strict modification-sequence order (data before metadata) and issues `DKIOCSYNCHRONIZECACHE` / `F_FULLFSYNC` before returning.
- **Fast Mode (Explicit Opt-In, `MB_CACHE_MODE=fast`):** Coalesces syncs over `MB_SYNC_INTERVAL` and sorts writes by block offset for maximum USB-HDD throughput.
- **IOKit Sleep Flush & Sticky Errors:** Registers an `IORegisterForSystemPower` listener to flush all dirty pages before macOS enters sleep; uses a lock-free atomic fast path for non-device file descriptors; turns any write-back failure into sticky `EIO`. Read-only mounts bypass the cache completely.

### 4. Verified One-Click External Disk Formatter (Dual Anti-TOCTOU)
Format any external physical drive to **NTFS, exFAT, APFS, HFS+, or FAT32** (GPT or MBR, enforcing the 2 TiB MBR limit and APFS constraints) directly from the drive card:
- Uses MountBridge's statically compiled `mkntfs -Q -U` (NTFS-3G 2026.7.7) with unique volume GUIDs on both GPT and MBR.
- Enforces two-step confirmation requiring the user to type the exact BSD disk identifier (`diskN`).
- Fail-closed hardware guards reject internal drives, startup APFS physical stores, non-physical/virtual disks, and volume labels starting with `-`.
- Verifies raw device TCC access *before* erasing, and re-verifies the live IOKit `IOMedia` `IORegistryEntryID` **both before `diskutil eraseDisk` and again immediately before `mkntfs`**, eliminating BSD device-swap TOCTOU races.
- Validates the freshly formatted NTFS volume with `ntfs-preflight --check-only` and mounts it read/write automatically.

### 5. Patient Smart Ejection, Check & Repair, and Cross-Disk File Rescue
- **Never force-unmounts or sends `SIGKILL`.** Ejects the entire physical disk, waits for NTFS write-cache drain, inspects blocking processes via batched `lsof`, and retries patiently for up to 10 minutes.
- **Opt-in Blocker Release:** Gracefully asks blocking GUI apps to quit (never touching Finder or user-configured protected apps) and sends `SIGTERM` only to standalone binaries running directly from the target disk.
- **Opt-in macOS Metadata Cleanup & Sleep Auto-Eject:** Safely removes `.DS_Store`, `._*`, `.Spotlight-V100`, `.Trashes`, and `.fseventsd` prior to ejection using `lstat` + `st_dev` boundary checks (never following symlinks), and automatically unmounts external drives before sleep when enabled.
- **Double-Verified Disconnect:** Confirms *"safe to unplug"* only after macOS succeeds and either the device disappears or two independent checks confirm all partitions are unmounted.
- **Check, Repair & File Rescue:** Quick health & S.M.A.R.T. overview, full `diskutil verifyVolume` (including APFS containers), explicitly confirmed repair for APFS/HFS+/exFAT/FAT with mandatory post-repair re-verification, and **Save Readable Files** using macOS `ditto` to another physical drive or your Mac (never overwriting the source disk).

### 6. Built for macOS: Menu Bar Popover, Drag & Drop, Global Hotkey & Keyboard Control
- **Interactive Menu Bar Popover & Right-Click Menu:** Left-click the menu bar icon for a live popover with mounted drives, capacity meters, one-click Open/Eject, and an optional mounted drive count badge; right-click for the instant AppKit quick menu.
- **Drag & Drop to Eject:** Drop any external drive or folder onto the menu bar icon, Dock icon, or main window to safely eject its physical disk.
- **Opt-in Global Hotkey (Zero Accessibility Permission):** Trigger **Eject All** from any app with a configurable system hotkey (`⌃⌥⌘E`, `⇧⌥⌘E`, or `⌃⇧E`) — no Accessibility or Input Monitoring permissions required.
- **Full Keyboard Navigation & Finder Services:** Navigate drives with `↑`/`↓` or `⌘1–⌘9`, open in Finder (`⌘O` / `Return`) or Terminal (`⌘T`), copy mount path (`⌥⌘C`), run Check & Repair (`⌘I`), eject selected (`⌘E`) or all (`⌘⇧E`), and eject directly from Finder via **Services**.
- **Per-Drive Pinning (`Exclude from Eject All`):** Pin drives such as Time Machine or active scratch SSDs so **Eject All** and the global hotkey keep them mounted while ejecting everything else.

### 7. Pure-GPLv3+ Native Apple FSKit Read-Write NTFS Module (`MountBridgeNTFS.appex`)
MountBridge includes a sandboxed Apple **FSKit** (`macOS 15.4+`) read/write NTFS extension under `Sources/FSKitNTFS/` linked directly against static `libntfs-3g.a`, without FUSE-T, macFUSE, `127.0.0.1` loopback NFS, or third-party dylibs. See [Native FSKit NTFS Backend](#native-fskit-ntfs-backend) and [`docs/native-ntfs.md`](docs/native-ntfs.md) for architecture and signing details.

---

## How MountBridge Compares

Architectural comparison across common macOS external-drive approaches:

| Capability | **MountBridge** | **Typical Commercial NTFS Drivers** | **Typical FUSE / CLI Setups** | **Built-in macOS Tools** |
| :--- | :---: | :---: | :---: | :---: |
| **License & Transparency** | **Free · Open-Source (`GPL-3.0+`)** | Paid · Closed-source | Free / Mixed (often non-commercial) | Built-in · Proprietary |
| **Zero Kernel Extensions (No Recovery Mode)** | **Yes** | Often require kext / system extension | Often require macFUSE / manual setup | Yes |
| **NTFS Read/Write Architecture** | **Native FSKit `appex`¹ + External FUSE-T²** | Proprietary filesystem driver | Manual CLI or external FUSE wrapper | Read-only only |
| **Windows `$LogFile` Replay + Undo Rollback** | **Yes (`F_FULLFSYNC` + SHA-256)** | Proprietary recovery | Rarely automated (no undo log) | No |
| **Anti-Hang Dead-Mount Recovery** | **Yes (`mb-guard`, 1–3s)** | Native driver handling | No (stalled mounts freeze Finder) | N/A |
| **Safe Write Cache + Pre-Sleep Flush** | **Yes (`Safe`/`Fast` + IOKit)** | Proprietary caching | Typically uncached / basic | N/A |
| **Verified NTFS Formatting (`mkntfs`)** | **Yes (Dual Anti-TOCTOU)** | Often included | CLI only | No NTFS format |
| **Smart Eject (`lsof` Blockers + Sleep + `.DS_Store`)** | **Yes (Popover, Hotkey, Drag & Drop)** | Basic eject | Manual `umount` / basic eject | Basic eject |
| **Verify, Repair & Cross-Disk File Rescue** | **Yes (`ditto` rescue)** | Verify/Repair (varies) | Not included | Verify/Repair (no NTFS) |
| **Hermetic Open-Source Build (CLT Only)** | **Yes (No Homebrew / Xcode)** | No | Usually requires Homebrew / external deps | No |

> ¹ **Pure GPLv3+ & NTFS Write Scope:** See [NTFS Backend & Licensing Notes](#ntfs-backend--licensing-notes) below for the exact distinction between what works out of the box in the free ad-hoc GPL DMG, Developer-ID-signed FSKit activation on macOS 15.4+, and private `--bundle-local-fuset` source builds.
>
> ² **External FUSE-T:** Third-party software under its own non-commercial license; never included in MountBridge open-source releases.

---

## Architecture

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/architecture-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/architecture-light.svg">
    <img alt="MountBridge Architecture — Zero-Kext NTFS & External Drive Control" src="docs/assets/architecture-dark.svg" width="100%">
  </picture>
</p>

MountBridge separates untrusted UI state from privileged block operations across three clean boundaries:

1. **User Space (`MountBridge.app`)** — Pure SwiftUI + AppKit universal binary (`arm64` + `x86_64`). Observes physical drives via `IOKit` + `DiskArbitration`, tracks live hardware identity via `IORegistryEntryID`, runs patient ejection, `.DS_Store` cleanup, health checks, and cross-disk `ditto` rescue, and manages the background service via `SMAppService`.
2. **Privileged Helper (`MountBridgeHelper`)** — Root-owned daemon communicating over `/var/run/local.mountbridge/control.sock`. Authenticates every connecting client via `LOCAL_PEERTOKEN` (`audit_token_t`) + `Security.framework` (enforcing exact TeamIdentifier + bundle ID match in Developer ID builds, or console UID + code-signature verification in ad-hoc builds). Strictly accepts typed JSON actions (`status`, `mount`, `unmount`, `format`, `pruneUndo`)—never arbitrary shell strings or mount options.
3. **Storage Backends** —
   - **Next-Gen Pure GPLv3+ (`MountBridgeNTFS.appex`)**: Sandboxed Apple FSKit extension (`macOS 15.4+`) running static `libntfs-3g.a` directly over `FSBlockDeviceResource` with zero loopback networking.
   - **Compatibility (`macOS 14+`)**: Auto-discovered system FUSE-T (`go-nfsv4`) guarded by `mb-guard` + `libmbcache.dylib` (`Safe`/`Fast`) + `ntfs-preflight`/`ntfs-replay`/`ntfs-undo`.
   - **Native macOS**: Direct APFS, exFAT, HFS+, FAT32, and built-in read-only NTFS fallback whenever write access is unavailable or refused by preflight.

---

## Quick Start

### Option 1: Download Universal DMG
1. Download `MountBridge-1.0.0-macOS-universal.dmg` and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/pisarev-i-a/mountbridge/releases).
2. Verify the DMG checksum:
   ```sh
   grep universal.dmg SHA256SUMS.txt | shasum -a 256 -c -
   ```
3. Open the `.dmg` and drag **MountBridge.app** into **Applications** (`/Applications`).
4. **First launch (ad-hoc build on macOS 15+):** Open MountBridge once and approve it in **System Settings → Privacy & Security → Open Anyway**, or run:
   ```sh
   xattr -dr com.apple.quarantine /Applications/MountBridge.app
   ```

### Option 2: Build from Source (Apple CLT Only)
```sh
git clone https://github.com/pisarev-i-a/mountbridge.git
cd mountbridge
python3 Scripts/build.py --arch universal --dmg
```
See [Build from Source](#build-from-source) below for signing, notarization, and testing options.

### Option 3: Homebrew Cask Template
`Casks/mountbridge.rb` is included as a ready-to-use Cask template for a personal Homebrew tap once a tagged release DMG is published (Homebrew 4.2+ installs casks from a tap rather than a local file path).

### NTFS Backend & Licensing Notes
- **Works immediately in the free ad-hoc GPL DMG:** Interactive menu bar popover & right-click quick menu, drag-and-drop ejection, Finder Services, opt-in global hotkey (no Accessibility permission), full keyboard navigation (`↑/↓`, `⌘E`, `⌘O`, `⌘T`, `⌘1–9`), per-drive `Exclude from Eject All` pinning, safe multi-partition ejection with blocker detection, `Eject All (⌘⇧E)`, sleep auto-eject & wake remount, `.DS_Store` / `._*` cleanup, external disk formatting (including NTFS via bundled `mkntfs`), verification/repair/file rescue, and read-only NTFS access.
- **NTFS Write Access — Native FSKit (macOS 15.4+, Pure GPLv3+):** Open-source MountBridge releases never bundle proprietary FUSE-T (`go-nfsv4`, `libfuse-t`), `ntfs-3g-nfs.bin`, `macFUSE.pkg`, or `libintl`. The embedded pure-GPLv3+ **FSKit module (`MountBridgeNTFS.appex`)** compiles from source and passes all integration checks on 512B/4096B images; activating it in macOS System Settings requires signing with an **Apple Developer ID** and Apple's `com.apple.developer.fskit.fsmodule` entitlement.
- **NTFS Write Access — Private Local FUSE-T Build (macOS 14+):** If you build privately from source with `--bundle-local-fuset` (supplying your own FUSE-T compatibility driver in `Resources/LocalNTFS/`) alongside root-owned FUSE-T (`brew install --cask fuse-t`, third-party non-commercial binary license), note that macOS **Hardened Runtime** ignores `DYLD_INSERT_LIBRARIES`—link `mbcache.c` directly with **`-DMBCACHE_DIRECT_LINK`** for signed private FUSE-T builds.

### Setup Wizard
Launch **MountBridge** from `/Applications` and click **Set Up NTFS…** (or open **Help → NTFS Setup Wizard…**). The 3-step wizard checks your system and guides you through:
1. Checking your NTFS backend (**FSKit Extension** in *System Settings → General → Login Items & Extensions → File System Extensions* or private **FUSE-T**).
2. Enabling the **MountBridge NTFS** helper service (`SMAppService` on Developer ID builds, or the hardened installer).
3. Granting **Full Disk Access** to **MountBridge NTFS** in *System Settings → Privacy & Security → Full Disk Access* (required by macOS for direct external block device access).

For full setup details, troubleshooting, write-cache tuning, and undo journal management, see [`docs/ntfs-setup.md`](docs/ntfs-setup.md).

---

## Build from Source

MountBridge builds hermetically on a clean Git checkout using **Apple Command Line Tools only** (`xcode-select --install`), without Homebrew, full Xcode, `libintl`, or host `/Library` dependencies:

```sh
git clone https://github.com/pisarev-i-a/mountbridge.git
cd mountbridge

# 1. Build MountBridge.app (host arch + FSKit module) and run all Swift, C & FSKit tests
python3 Scripts/build.py

# 2. Or build a release-ready Universal 2 (arm64 + x86_64) DMG with SHA256SUMS.txt
python3 Scripts/build.py --arch universal --dmg
```

### Build Pipeline Options (`Scripts/build.py`)

| Flag | Default | Description |
| :--- | :--- | :--- |
| `--arch host\|universal` | `host` | Compiles native host slice or Universal 2 (`arm64` + `x86_64`) via `lipo` across all Swift & C binaries and `libmbcache.dylib`. |
| `--min-macos <ver>` | `14.0` | Minimum macOS deployment target (FSKit extension automatically targets `>= 15.4`). |
| `--bundle-id-prefix <id>` | `io.github.mountbridge` | Reverse-DNS bundle ID prefix for app, helper, `SMAppService` plist, and FSKit extension. |
| `--version <ver>` / `--build-number <n>` | `1.0.0` / `1` | Unified version & build number applied across all embedded bundles. |
| `--sign-identity <id>` | `-` | Ad-hoc (`-`) or `"Developer ID Application: ..."` (enables `--options runtime --timestamp` and FSKit entitlements). |
| `--notarize-profile <name>` | *(none)* | Submits and staples the built DMG via `xcrun notarytool` + `xcrun stapler` (requires `--dmg` and Developer ID). |
| `--with-fskit` / `--no-fskit` | `--with-fskit` | Builds and embeds pure-GPLv3+ `MountBridgeNTFS.appex` inside `Contents/Extensions/`. |
| `--dmg` | off | Produces `.build/release/MountBridge-<ver>-macOS-<arch>.dmg` and `SHA256SUMS.txt`. |
| `--skip-tests` | off | Skips Swift, C, cache, and FSKit test suites for rapid local iteration. |
| `--bundle-local-fuset` | off | **Opt-in only for private non-commercial builds.** Copies local FUSE-T binaries from `Resources/LocalNTFS/`; omitted in all OSS builds (enforced by automated bundle purity audit). |

### Disposable-Image Test Suite
All integration tests operate strictly on temporary disk images under `.build/` and never open physical user disks:
```sh
python3 Scripts/test-preflight.py          # NTFS safety gate, corrupt log clear & fixtures
python3 Scripts/test-replay.py             # Transactional journal replay & F_FULLFSYNC rollback
python3 Scripts/test-cache.py              # libmbcache safe/fast modes, O_EXLOCK & mb-guard
python3 Scripts/test-fskit-ntfs.py         # 47 end-to-end FSKit RW checks (512B + 4096B)
python3 Scripts/test-format-image.py       # Verified NTFS/exFAT/APFS/HFS+/FAT32 formatting
python3 Scripts/test-image.py              # Ejection state machine on attached disk images
python3 Scripts/test-maintenance-image.py  # Verify, repair & ditto rescue verification
python3 Scripts/test-backup-archive.py     # PAX + xattr + AppleDouble backup verification
```

---

## Native FSKit NTFS Backend

`Sources/FSKitNTFS/` implements MountBridge's native Apple **FSKit** (`macOS 15.4+`) read/write filesystem module (`MountBridgeNTFS.appex`, short name `mbntfs`), statically linked against MountBridge's hermetic `libntfs-3g.a`:

- **Clean GPLv3+ linkage:** `otool -L` reports only Apple system frameworks (`FSKit`, `CoreFoundation`, `Foundation`, `libSystem`, Swift runtime). Zero FUSE-T, zero macFUSE, zero `libintl`.
- **Block-aligned RMW engine (`FSKitBlockIO.c`)**: Translates arbitrary NTFS byte offsets into strictly `max(blockSize, physicalBlockSize)`-aligned `FSBlockDeviceResource` transfers with bounce buffers and metadata flush support.
- **Full RW POSIX semantics (`NTFS3GVolumeEngine.c` + `FSKitNTFS.m`)**: `probe`, `load`, `statfs`, `getattr`, `setattr` (truncate shrink/grow zero-fill, 100ns timestamps, `UF_HIDDEN`), `lookup`, paginated `readdir`, `read`, `write`, `create` (file/dir/symlink), `readlink`, `link`, `remove`, `rename` (case-only, cross-directory, overwrite, cycle & `ENOTEMPTY` checks), and `sync`.
- **Fail-closed safety gate:** Refuses RW mount (`-EROFS`) and leaves zero bytes modified on dirty (`chkdsk`), hibernated, pending-log, or Fast Startup volumes, while permitting read-only access.
- **Verified:** Passes **47 automated integration checks** across both 512-byte and 4096-byte sector images, followed by `ntfs-preflight --check-only` exit `0`.

```sh
python3 Scripts/build-fskit-ntfs.py --arch universal
python3 Scripts/test-fskit-ntfs.py
```

Read the full technical deep-dive (including the status of our experimental pure-Swift read-only NTFS parser under `Sources/NativeNTFS/`) in [`docs/native-ntfs.md`](docs/native-ntfs.md).

---

## Security, Data Integrity, and Licensing

- **Security Model:** Privilege boundaries, FSKit vs. FUSE-T threat comparison, TOCTOU mitigations in `format-disk.sh`, symlink-safe helper staging in `install-ntfs.sh`, and vulnerability disclosure instructions are documented in [`SECURITY.md`](SECURITY.md).
- **Non-Negotiable Safety Rules:** MountBridge never formats disks automatically, never offers formatting as data recovery, never runs `force` unmount or `SIGKILL`, never strips Windows hibernation or `chkdsk` flags, and never runs remote/cloud telemetry on your drives.
- **License:** MountBridge is free software licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)**. See [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). Static NTFS tools and `libntfs-3g.a` are compiled from the SHA-256 pinned NTFS-3G 2026.7.7 source tarball with explicit GPLv3 §5(a) / GPLv2 §2(a) modification notices; all upstream license and credit files (`NTFS-COPYING`, `NTFS-COPYING.LIB`, `NTFS-AUTHORS`, `THIRD_PARTY_NOTICES.md`) are bundled inside `MountBridge.app/Contents/Resources/Licenses/`.

### Documentation & Project Links
- [NTFS Setup, Write Cache & Undo Journals](docs/ntfs-setup.md)
- [Native Apple FSKit Read-Write NTFS Module & Pure-Swift RO Parser](docs/native-ntfs.md)
- [Verification Summary (v1.0.0)](docs/verification-1.0.0.md)
- [Third-Party Notices, GPLv3 Source Offer & Trademarks](THIRD_PARTY_NOTICES.md)
- [Third-Party Source Provenance](Resources/LocalNTFS/THIRD_PARTY_SOURCE.md)
- [Security Policy & Threat Model](SECURITY.md)
- [Changelog](CHANGELOG.md)
- [Contributing Guidelines](CONTRIBUTING.md)

---

<sub>**Trademarks & Non-Affiliation:** Apple, macOS, Mac, Finder, Disk Utility, APFS, HFS+, Apple Silicon, FSKit, and SF Symbols are trademarks of Apple Inc. Microsoft, Windows, NTFS, and exFAT are trademarks of Microsoft Corporation. FUSE-T, macFUSE, GitHub, and Homebrew are trademarks of their respective owners. MountBridge is an independent open-source project and is not affiliated with, endorsed by, or sponsored by any of the above entities. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full third-party notices and GPLv3 §6(b) source-offer terms.</sub>
