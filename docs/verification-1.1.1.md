# MountBridge 1.1.1 verification

**Build 13 · macOS 26.3.1 (25D2128) · Universal 2 (`arm64` + `x86_64`)**

The universal package uses MountBridge NFS with NTFS-3G and direct-linked Safe write cache (`-DMBCACHE_DIRECT_LINK`) by default. Every automated integration check below ran exclusively on disposable images inside `.build/` and temporary directories — never on physical user disks.

| Area | Recorded result |
| --- | --- |
| [Local NFSv3 driver](../Scripts/test-ntfs.py) | 30 checks passed. Verified `nfsstat -m` mount options (`timeo=30`, `retrans=10`, `deadtimeout=0`, `readahead=4`, `sec=sys`), 4 MiB synchronized write and read-only remount verification, 360 parallel Unicode entries, RFC 1813 `CREATE(EXCLUSIVE)` verifier idempotency, WCC `pre_op_attr` replies, links, sparse truncate, `ENOSPC` recovery, 9 rename-failure rollback scenarios, dirty/hibernated refusal, and `mb-guard` stale-mount teardown with busy client preservation. |
| [NTFS control & helper protocol v10](../Tests/NTFSTests.swift) | 369 checks passed, including single-use format authorization ticket consumption, anti-replay unlink-before-parse, UID/label/session/TTL/hardlink/permission rejections, read-only fallback, attachment identity, and DiskPilot conflict isolation. |
| [Preflight](../Scripts/test-preflight.py), [replay](../Scripts/test-replay.py) & [cache](../Scripts/test-cache.py) | 29 preflight, 43 replay, and 41 cache/guard checks passed. Includes negative regression verifying that an interrupted replay followed by an external Windows clean modification refuses `--resume` overwrite (exit 28, zero bytes written). |
| [Formatting](../Scripts/test-format-image.py) | Passed single-use `--authorize-helper` 0600 ticket generation (zero disk modification), GPT ASCII & Cyrillic labels, MBR label, APFS → NTFS with unset `LANG`, and size/session mismatch refusals. |
| [Core, ejection, recovery, maintenance & format unit suites](../Scripts/build.py) | 90 core, 90 ejection, 51 recovery, 75 maintenance & rescue, and 93 format tests passed with `-warnings-as-errors`. |
| [Installer & rollback](../Scripts/test-installer-rollback.py) | 21 checks passed across first-install, upgrade, tamper/symlink/hardlink/FIFO staging rejections, busy mount deferral, and failed-bootstrap rollback. |
| [Disposable-image ejection, maintenance & backup](../Scripts/test-image.py) | `test-image.py`, `test-da-unmount.py`, `test-maintenance-image.py` (HFS+, ExFAT corrupt+busy+rescue, FAT32, APFS), and `test-backup-archive.py` all passed. |
| [Offscreen SwiftUI & localization](../Scripts/test-localizations.py) | All 50 locales passed syntax, key, and format-specifier alignment checks (686 keys each, 34,300 total entries, 0 errors). `UITests`, `FormatUITests`, and `MaintenanceUITests` all passed, and Retina EN/RU screenshots were visually inspected. |
| [FSKit NTFS integration](../Scripts/test-fskit-ntfs.py) | All 47 FSKit NTFS checks passed (512B + 4096B sector images + Objective-C wrapper + bundle linkage/codesign). |
| [Experimental pure-Swift NTFS reader](../Scripts/test-native-ntfs.py) | 19 parser checks (including 12,000 malformed fuzz inputs) and all 512B/4096B read-only extraction checks passed with byte-identical source images. |
| [Bundle & manifest hygiene](../.github/workflows/ci.yml) | Universal 2 Mach-O slices (`arm64` + `x86_64`), strict `codesign --verify --deep --strict --all-architectures`, zero non-system/FUSE/`libintl` dynamic dependencies, zero symlinks in `NTFSPayload`, clean `swift build`, and clean CI hygiene grep passed. |

## Scope & honest limitations

- Disposable-image and unit suites validate protocol, filesystem engine, write-cache, preflight/rollback, single-use authorization, UI layout, and codesign/linkage correctness hermetically, but do **not** replace live hardware spot-checks on physical USB enclosures, hubs, sleep/wake cycles, or Windows `chkdsk` interoperability across different Mac models.
- The open-source release DMG is **ad-hoc signed** (not notarized with an Apple Developer ID). macOS requires a one-time approval on first launch, administrator password authorization for helper setup and NTFS formatting, and explicit user grant of Full Disk Access to `MountBridge NTFS.app`.

## Reproduce the checks

From the repository root on macOS with Apple Command Line Tools and Python 3:

```sh
python3 Scripts/build.py --arch universal --dmg
python3 Scripts/test-format-image.py
python3 Scripts/test-image.py
python3 Scripts/test-da-unmount.py
python3 Scripts/test-maintenance-image.py
python3 Scripts/test-backup-archive.py
```

The NFS suite writes its machine-readable result to `.build/ntfs-test-report.json`. Verify downloaded release files against `SHA256SUMS.txt`.

See [NTFS setup](ntfs-setup.md) for access modes, Full Disk Access setup, safe ejection, and recovery guidance.
