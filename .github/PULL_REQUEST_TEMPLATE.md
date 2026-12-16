## Summary

<!-- Briefly describe what this pull request changes and why. -->

<!-- Link related issues, if any. -->

## Type of Change

- [ ] Bug fix (non-breaking change that fixes an issue)
- [ ] New feature (non-breaking change that adds functionality)
- [ ] Security or data-integrity hardening
- [ ] Local NFSv3, NTFS-3G, FSKit or installer change
- [ ] Build pipeline, CI, or documentation update

## Verification

<!-- List the exact commands you ran on disposable images / unit tests and summarize results. Never test against physical user drives. -->

- [ ] `bash -n Resources/format-disk.sh && bash -n Resources/install-ntfs.sh && sh -n Sources/NTFSCache/ntfs-3g-nfs.sh`
- [ ] `python3 Scripts/build.py` (unit, installer, preflight, replay, cache, local NFS and applicable FSKit suites)
- [ ] Relevant disposable-image integration tests (`test-format-image.py`, `test-image.py`, `test-maintenance-image.py`, `test-backup-archive.py`)
- [ ] For UI changes, check offscreen views and localization keys and placeholders in all 50 languages.
- [ ] Verified zero non-system dylibs (`otool -L`) and strict `codesign --verify --deep --strict`

## Safety, Hygiene & Licensing Checklist

- [ ] **No physical disks touched:** All tests operate exclusively on temporary disk images under `.build/` or `tempfile.TemporaryDirectory()`.
- [ ] **Data safety invariants preserved:** No force-unmount, no `SIGKILL` of user apps, no bypassing Windows hibernation / Fast Startup / `chkdsk` dirty checks, and fail-closed IOKit hardware verification retained.
- [ ] **Pure OSS hygiene:** No proprietary third-party binaries (`macFUSE.pkg`, `go-nfsv4`, `libfuse-t*.dylib`, `ntfs-3g-nfs`) and no personal host paths (`/Users/...`, machine-specific labels) committed.
- [ ] **License compliance:** Contributions are submitted under `GPL-3.0-or-later`, and any upstream NTFS-3G source patches include an explicit GPLv3 §5(a) / GPLv2 §2(a) modification notice.
- [ ] **Docs updated:** Updated `README.md` / `README.ru.md`, `docs/`, and `CHANGELOG.md` where user-facing behavior changed.
