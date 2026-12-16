# MountBridge 1.1.0 pre-release verification

**Build 11 · macOS · arm64 and x86_64**

The universal package uses MountBridge NFS with NTFS-3G by default. The integration suite used the macOS NFS client and disposable NTFS images. The counts below refer to separate suites, some of which cover the same behavior.

| Area | Recorded result |
| --- | --- |
| [Local NFS driver](../Scripts/test-ntfs.py) | 29 checks passed. A 4 MiB transfer was synchronized, read back and checked again after a read-only remount. Tests also covered Unicode directory pagination, links, replacement, low space and recovery after freeing space. |
| Volume names | The macOS volume name and localized name matched Latin, Cyrillic and Chinese labels on disposable images. An empty label fell back to `NTFS`. The mount was browsable and its session token changed after a remount. |
| Free space | Repeated capacity queries reused the allocation counters. The test verified that writing consumed space, deleting returned space and a fresh bitmap scan agreed with the live counter. |
| [Rename failures](../Tests/NTFSRenameTests.c) | One of the 29 checks exercised nine failures. Both document versions were found after reopening the image. When rollback cannot restore a name, the previous target can remain under a hidden `.mb-ren-*` name. |
| [Attachment changes](../Scripts/test-ntfs.py) | The test replaced the image file at the original path. The guard waited for a busy client, retired the old mount and left the replacement untouched. |
| [NTFS control logic](../Tests/NTFSTests.swift) | 343 checks passed, including read-only fallback, attachment identity and conflicting DiskPilot mounts. |
| [Preflight](../Scripts/test-preflight.py), [replay](../Scripts/test-replay.py) and [cache](../Scripts/test-cache.py) | 29 preflight, 42 replay and 41 cache checks passed. Coverage includes rollback and matching recovery records to the correct volume. |
| [Formatting](../Scripts/test-format-image.py) | GPT and MBR images passed NTFS preflight and read-only label checks. Requests with mismatched size or media session were rejected. A disposable APFS image was reformatted with a Cyrillic label and no preset language. |
| App behavior | 90 core, 90 ejection, 51 recovery, 75 maintenance and rescue, and 88 formatting tests passed. |
| [Localization](../Scripts/test-localizations.py) | All 50 languages passed syntax, key and format checks for 680 strings each. |
| [Separate FSKit integration](../Scripts/test-fskit-ntfs.py) | 47 checks passed, including images with 512-byte and 4096-byte sectors. |

## Reproduce the default driver checks

From the repository root on macOS with Apple Command Line Tools and Python 3, run the standard build and the separate disposable-image format test.

```sh
python3 Scripts/build.py --arch universal --dmg
python3 Scripts/test-format-image.py
```

The NFS suite writes its machine-readable result to `.build/ntfs-test-report.json`. Its SHA-256 value identifies the generated test data. Use the release checksums to verify the downloaded disk image.

See [NTFS setup](ntfs-setup.md) for the access modes, safe ejection and recovery steps.
