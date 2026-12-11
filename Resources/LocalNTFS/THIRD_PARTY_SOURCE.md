# Third-Party Source Provenance

This directory tracks **only** open-source upstream source code pinned for reproducible, offline builds of MountBridge's static NTFS libraries and utilities. No proprietary or third-party binary runtimes (`go-nfsv4`, `libfuse-t*.dylib`, `ntfs-3g-nfs`, `macFUSE.pkg`) are tracked in Git or included in open-source releases.

## Pinned Source Archive

| Field | Value |
| :--- | :--- |
| **File** | `Resources/LocalNTFS/ntfs-3g_ntfsprogs-2026.7.7.tgz` |
| **Upstream Project** | [tuxera/ntfs-3g](https://github.com/tuxera/ntfs-3g) (`ntfs-3g_ntfsprogs` 2026.7.7) |
| **License** | `GPL-2.0-or-later` (`COPYING`, `COPYING.LIB`, `AUTHORS` exported into every build; combined into MountBridge under `GPL-3.0-or-later` pursuant to GPLv2 §9) |
| **SHA-256** | `d67b769025d32860549d35c2147e45024d172f81c540d750390ce3602c059dab` |
| **Purpose** | Pinned upstream source tarball enabling 100% hermetic, offline Apple Command Line Tools compilation of static `libntfs-3g.a`, `mkntfs`, `ntfscp`, `ntfs-preflight`, `ntfs-fixture`, `ntfs-replay`, and `ntfs-undo` without Homebrew or external downloads during build. |

## Integrity Verification

Verify the tarball SHA-256 digest before building:

```sh
shasum -a 256 Resources/LocalNTFS/ntfs-3g_ntfsprogs-2026.7.7.tgz
# Expected:
# d67b769025d32860549d35c2147e45024d172f81c540d750390ce3602c059dab  Resources/LocalNTFS/ntfs-3g_ntfsprogs-2026.7.7.tgz
```

`Scripts/build-ntfs-tools.py` and `.github/workflows/ci.yml` verify this exact SHA-256 digest automatically and abort if the archive does not match.

## Reproducible Build Instructions

Requires only Apple Command Line Tools (`xcode-select --install`) on macOS 14+:

```sh
# Host architecture (default)
python3 Scripts/build-ntfs-tools.py --arch host --min-macos 14.0

# Universal 2 (arm64 + x86_64 via lipo)
python3 Scripts/build-ntfs-tools.py --arch universal --min-macos 14.0
```

Outputs are written strictly under `.build/ntfs-tools/`:
- `.build/ntfs-tools/lib/libntfs-3g.a` — static library linked into `MountBridgeNTFS.appex` and CLI tools (zero external dylibs, zero `libintl`).
- `.build/ntfs-tools/include/` — generated `config.h` and `ntfs-3g/*.h` headers.
- `.build/ntfs-tools/bin/` — `ntfs-preflight`, `ntfs-fixture`, `ntfs-replay`, `ntfs-undo`, `ntfs-undo-test`, `mkntfs`, `ntfscp`.
- `.build/ntfs-tools/licenses/` — `NTFS-COPYING`, `NTFS-COPYING.LIB`, `NTFS-AUTHORS` (automatically copied into `MountBridge.app/Contents/Resources/Licenses/` and `MountBridgeNTFS.appex/Contents/Resources/`).

## Licensing Compliance

- Patched upstream sources carry prominent modification notices in compliance with **GPLv3 §5(a)** and **GPLv2 §2(a)**.
- All compiled artifacts are verified via `otool -L` to link exclusively against Apple system libraries (`/System/Library/...` and `/usr/lib/...`).
- Proprietary FUSE-T binaries and licenses are `.gitignore`d and never shipped in open-source releases.
