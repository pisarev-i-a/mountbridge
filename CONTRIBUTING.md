# Contributing to MountBridge

Thank you for your interest in contributing to **MountBridge**! MountBridge manages real external storage volumes, so correctness, data safety, and build hermeticity are our highest priorities.

## Development prerequisites

These tools are for building and testing from source. The packaged 1.1.0 app includes a native installer and the NTFS-3G engine. The [setup guide](docs/ntfs-setup.md) explains how to enable local NTFS writes.

- **macOS 14.0 (Sonoma) or newer** (macOS 15.4+ / 26+ for FSKit module development)
- **Apple Command Line Tools** (`xcode-select --install`)
- **Python 3** (`/usr/bin/python3`, bundled with Apple CLT)
- **No Homebrew or full Xcode installation is required** to build or test MountBridge.

## Quickstart: Build & Test

The default build includes the GPL local NFSv3 server (`mb-nfs`) and uses the pinned NTFS-3G source archive. Run the following from the repository root as an unprivileged user.

```sh
# 1. Build static libntfs-3g.a and all NTFS C tools (host or universal arm64+x86_64)
python3 Scripts/build-ntfs-tools.py --arch host
# Optional universal binary build:
# python3 Scripts/build-ntfs-tools.py --arch universal --min-macos 14.0

# 2. Rebuild ntfs-preflight / ntfs-fixture / ntfs-undo incrementally
python3 Scripts/build-preflight.py

# 3. Build the app, audit signatures and linkage, and run tests.
# Includes installer rollback, cache, preflight, replay, local NFS,
# localization checks for 50 languages and FSKit when available.
python3 Scripts/build.py

# 4. Run disposable-image integration tests (never touches physical disks)
python3 Scripts/test-format-image.py
python3 Scripts/test-backup-archive.py
python3 Scripts/test-image.py
python3 Scripts/test-maintenance-image.py
```

For a Universal 2 disk image, run `python3 Scripts/build.py --arch universal --dmg`. Review the local NFS checks in `.build/ntfs-test-report.json`. Treat a successful build for both architectures separately from runtime tests on Apple Silicon and Intel.

The SwiftPM manifest describes the libraries. Inspect it with

```sh
swift package dump-package
```

## Mandatory Disk Safety Rules

1. **Disposable images only**: Never write tests that open, mount, unmount, repair, or format real physical disks or `/Volumes/*` user mounts. All disk tests must operate exclusively on temporary disk images created inside `.build/` or `tempfile.TemporaryDirectory()`.
2. **Never force-unmount or automatically `SIGKILL`**: Respect user processes holding open files; automatic blocker release uses only ordinary graceful quit/`SIGTERM` on non-protected console-user processes. Explicit user-confirmed client force-stop must verify `(pid, start_time)`, UID, immutable protection list, and live mount handles, and must always be followed by ordinary clean unmount and full cache flush (never `umount -f` or `diskutil unmount force`).
3. **Byte-exact NTFS invariants**:
   - `ntfs-preflight` may write only in the two strictly gated recovery modes (unreplayable `$LogFile` fill with `0xff`, or dry-run-verified Windows journal replay with mandatory `F_FULLFSYNC` undo journaling and automatic rollback).
   - Never touch dirty (`chkdsk`), hibernated, or Windows Fast Startup volumes.
   - Never use `--kill-fast-restart`.
4. **Access modes.** Distinguish macOS read-only mounts from local NFSv3, FSKit and private FUSE-T builds. Report the verified mount state. Respect per-volume restrictions and never enable Fast caching on the built-in NFSv3 path.
5. **UI tests.** Render the app’s own views offscreen using synthetic inventory. Avoid desktop automation and screenshots of other apps.

## Coding Standards

- **C (`Sources/*.c`, `Sources/NTFSCache/*`, `Sources/NTFSReplay/*`)**: Compile cleanly with `-O2 -Wall -Wextra -Werror`. All binaries must link only against Apple system libraries (`/usr/lib/`, `/System/Library/`) and static `libntfs-3g.a`.
- **Swift (`Sources/*.swift`)**: Compile cleanly with `-warnings-as-errors` on macOS 14+.
- **Shell (`Resources/*.sh`)**: Always use `set -euo pipefail`, `export PATH="/usr/bin:/bin:/usr/sbin:/sbin"`, `umask 022`, system utilities, full binary paths, and `bash -n` syntax validation.
- **No host-specific paths**: Never hardcode `/Users/...`, personal volume names, or Homebrew paths in tracked files.

## Licensing & Third-Party Code

- MountBridge is licensed under **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)**. By submitting a pull request, you agree to license your contributions under `GPL-3.0-or-later` (including its explicit patent grant under GPLv3 §11).
- Any modification to upstream NTFS-3G source files must include a prominent GPLv3 §5(a) / GPLv2 §2(a) modification notice with the year/date (see `Scripts/build-ntfs-tools.py`).
- **Do not commit non-GPL or proprietary third-party binaries** (such as `macFUSE.pkg`, `go-nfsv4`, `libfuse-t*.dylib`, or precompiled `ntfs-3g-nfs`). Keep FUSE-T compatibility builds separate from the public release.
- **No Mac App Store distribution (GPLv3 §7 & §10):** GPL-licensed MountBridge binaries must not be distributed via the Mac App Store; distribute only via direct download (e.g., Developer ID–signed, notarized DMGs; see `THIRD_PARTY_NOTICES.md`).
- **Apple SF Symbols EULA:** Never use Apple SF Symbols in app icons, logos, or brand marks, and never use Apple-restricted symbols to represent non-Apple features.

## Pull Request Checklist

- [ ] `bash -n Resources/format-disk.sh && bash -n Resources/install-ntfs.sh && sh -n Sources/NTFSCache/ntfs-3g-nfs.sh` passes
- [ ] `python3 Scripts/build-ntfs-tools.py --arch host` passes with zero non-system dylibs
- [ ] `python3 Scripts/build.py` and all unit tests pass
- [ ] Relevant disposable-image tests (`test-preflight.py`, `test-replay.py`, `test-format-image.py`, `test-backup-archive.py`, `test-image.py`, `test-maintenance-image.py`, `test-cache.py`) pass
- [ ] No personal paths, private disk labels, secrets, or forbidden binaries introduced
- [ ] Documentation / `CHANGELOG.md` updated if user-facing behavior changed
