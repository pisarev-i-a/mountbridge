# Project Guidelines & Disk Safety Invariants

## Disk & Volume Safety

- Exercise mount, unmount, ejection, maintenance, recovery, and formatting tests **only** on disposable disk images created inside `.build/` or a temporary directory.
- Never open, unmount, format, or write to real external or internal disks (`/Volumes/*` or physical `/dev/disk*`) during automated or manual testing.
- Never alter production disk inventory logic to include virtual test images.
- Never force-unmount (`umount -f` / `diskutil unmount force`), never automatically `SIGKILL` blocking applications (client process force-stop is allowed only after explicit user confirmation on non-protected console-user processes verified by `(pid, start_time)` and live mount handle, and is always followed by ordinary clean unmount and full write-back flush), and never present formatting as a data recovery path.
- Preserve honest NTFS capability labels in UI, CLI, and diagnostics (clearly distinguishing macOS read-only mounts, FSKit modules, and FUSE-T/NTFS-3G backends).

## NTFS Preflight & Journal Replay Invariants

`ntfs-preflight` (`Sources/NTFSPreflight.c`) may write in **exactly two** cases, and only when the volume is not marked dirty (`chkdsk`), not hibernated, has no cached Windows Fast Startup metadata, and is not mounted:

1. **Unreplayable journal** (`libntfs-3g` finds no valid restart page in a non-empty `$LogFile`): fill `$LogFile` with `0xff` (the empty journal state produced by NTFS-3G), in synced chunks with resumable time budgets, modifying nothing outside `$LogFile` data and its MFT records.
2. **Pending Windows journal** (valid restart page with committed transactions): run `ntfs-replay` (patched NTFS-3G `ntfsrecover`, built hermetically by `Scripts/build-ntfs-tools.py`) first as a read-only dry run, then for real with every device write recorded beforehand in a durable undo journal (`Sources/NTFSReplay/undo.c`, flushed with `F_FULLFSYNC`). A failed replay, a volume that is not clean afterwards, or an interrupted replay is rolled back byte-for-byte by `ntfs-undo`. The build refuses writable mounts without an undo journal. Never use `--kill-fast-restart` and never touch dirty, hibernated, or fast-startup volumes.

## NTFS Write Cache Invariants

Writable NTFS-3G mounts run through the write cache `Sources/NTFSCache/mbcache.c` (loaded via `Sources/NTFSCache/ntfs-3g-nfs.sh`). Any change must keep `Scripts/test-cache.py` passing:

- Never cache read-only mounts.
- Never cache any file other than the target mounted raw device.
- Preserve full write-back, sticky `EIO` on write failure, and `F_FULLFSYNC` / `DKIOCSYNCHRONIZECACHE` flush on close.

## Build, UI & Verification Hygiene

- All C and Swift builds must work using Apple Command Line Tools alone (no Homebrew, no Xcode project required, no host-specific paths).
- UI tests must render the application's own views offscreen without automating other applications or capturing the desktop.
- Keep the verification suite passing after changes:
  - `python3 Scripts/build-ntfs-tools.py --arch host`
  - `python3 Scripts/build-preflight.py`
  - `python3 Scripts/test-preflight.py`
  - `python3 Scripts/test-replay.py`
  - `python3 Scripts/test-format-image.py`
  - `python3 Scripts/test-backup-archive.py`
  - `python3 Scripts/test-image.py`
  - `python3 Scripts/test-maintenance-image.py`
  - `python3 Scripts/test-cache.py`
