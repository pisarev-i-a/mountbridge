# Third-Party Notices, Licensing & Trademark Attributions

## 1. Project Copyright & License

**MountBridge** — Safe external disk manager, NTFS preflight/formatter, and ejection guard for macOS.  
**Copyright (C) 2026 MountBridge Contributors.**

MountBridge is free software; you can redistribute it and/or modify it under the terms of the **GNU General Public License** as published by the Free Software Foundation; either **version 3 of the License, or (at your option) any later version** (`GPL-3.0-or-later`).

MountBridge is distributed in the hope that it will be useful, but **WITHOUT ANY WARRANTY**; without even the implied warranty of **MERCHANTABILITY** or **FITNESS FOR A PARTICULAR PURPOSE**. See the verbatim GNU General Public License v3 text in [`LICENSE`](LICENSE) for full terms.

---

## 2. Third-Party Software: Tuxera NTFS-3G (`2026.7.7`)

MountBridge statically compiles and links components from the upstream **Tuxera NTFS-3G** (`ntfs-3g_ntfsprogs` `2026.7.7`) open-source distribution:

- **Upstream Project:** <https://github.com/tuxera/ntfs-3g>
- **Pinned Source Archive:** `Resources/LocalNTFS/ntfs-3g_ntfsprogs-2026.7.7.tgz`
- **Archive SHA-256:** `d67b769025d32860549d35c2147e45024d172f81c540d750390ce3602c059dab`
- **Upstream Components:** `libntfs-3g` (built statically into `libntfs-3g.a` and linked into `mb-nfs`, `MountBridgeNTFS.appex`, `ntfs-preflight`, `ntfs-replay`, `mkntfs`, and `ntfscp`), `mkntfs`, `ntfscp`, `ntfsrecover` (adapted into `ntfs-replay`), `playlog.c`, `utils.c`, and upstream `fuse-lite` (present in the pinned source archive; not linked into MountBridge binaries)
- **Upstream Licenses & GPLv3 Combination:** Upstream NTFS-3G is licensed under `GPL-2.0-or-later` (`NTFS-COPYING`) and `LGPL-2.0-or-later` (`NTFS-COPYING.LIB`, for `libntfs-3g` / `fuse-lite` where applicable). Because upstream NTFS-3G grants permission under *"version 2 of the License, or (at your option) any later version"* (GPLv2 §9), MountBridge combines and distributes the combined executables as a whole under **`GPL-3.0-or-later`**.
- **Bundled License & Credit Copies:** `LICENSE` (GNU GPLv3), `THIRD_PARTY_NOTICES.md`, `NTFS-COPYING`, `NTFS-COPYING.LIB`, and `NTFS-AUTHORS` are exported verbatim into `MountBridge.app/Contents/Resources/Licenses/` and `MountBridgeNTFS.appex/Contents/Resources/`.

### Upstream Copyright Holders

Verbatim copyright notices preserved from adapted upstream source (`libntfs-3g/volume.c`):

- `Copyright (c) 2000-2006 Anton Altaparmakov`
- `Copyright (c) 2002-2009 Szabolcs Szakacsits`
- `Copyright (c) 2004-2005 Richard Russon`
- `Copyright (c) 2010      Jean-Pierre Andre`

Full upstream author credits from `NTFS-AUTHORS`:  
Jean-Pierre Andre, Alon Bar-Lev, Martin Bene, Dominique L Bouix, Csaba Henk, Bernhard Kaindl, Erik Larsson, Alejandro Pulver, Szabolcs Szakacsits, Miklos Szeredi, Anton Altaparmakov, Mario Emmenlauer, Yuval Fledel, Yura Pakhuchiy, Richard Russon.

### Exact Modifications Made by MountBridge Contributors (GPLv3 §5(a) / GPLv2 §2(a))

1. **`Sources/NTFSPreflight.c` (adapted and modified 2026-12-10):**  
   Adapts NTFS `$LogFile` inspection logic from Tuxera NTFS-3G `libntfs-3g/volume.c` into MountBridge's read-only preflight gate (`ntfs-preflight`) with bounded unreplayable-journal `0xff` reset and transactional Windows journal replay coordination, while preserving all upstream copyright notices verbatim.
2. **Generated `ntfs-replay.c` (patched at build time by `Scripts/build-ntfs-tools.py`, modified 2026-12-10):**  
   Patches upstream `ntfsprogs/ntfsrecover.c` to include MountBridge's `undo.h`, prepend an explicit modification notice (`Modified by MountBridge Contributors (2026-12-10)`), and route writable `ntfs_mount(...)` calls through `mb_undo_mount(...)` so every device write is recorded in a durable `F_FULLFSYNC` undo journal before execution.

### Optional External Third-Party Runtimes (Not Bundled)

Open-source MountBridge releases **never bundle** proprietary or non-GPL third-party runtimes such as FUSE-T (`go-nfsv4`, `libfuse-t*.dylib`), `macFUSE.pkg`, or `libintl`. Users who choose to install third-party runtimes separately are solely responsible for complying with those projects' respective licenses.

---

## 3. GPLv3 §6 Corresponding Source Availability & 3-Year Written Offer

- **Online Corresponding Source (GPLv3 §6(d)):** Complete machine-readable Corresponding Source code for every MountBridge binary release — including all MountBridge Swift/C/Objective-C sources, build scripts, and the exact SHA-256-pinned NTFS-3G `2026.7.7` source tarball — is published alongside binary releases at:  
  <https://github.com/pisarev-i-a/mountbridge>
- **Written Source Offer for Offline Redistribution (GPLv3 §6(b)):** If you received a MountBridge binary artifact (such as a `.dmg`, `.app`, or `.appex` archive) offline or without accompanying source code, the MountBridge Contributors hereby offer, valid for at least **three (3) years** from the date of distribution (at least through **2029-12-18** for MountBridge 1.1.1), to provide anyone who possesses the object code, for a charge no more than the reasonable cost of physically performing source conveyance, a complete machine-readable copy of the Corresponding Source code (including the pinned NTFS-3G `2026.7.7` source archive and build scripts), conveyed under the terms of GNU GPLv3 on a durable physical medium customarily used for software interchange or via network download at no charge. To request Corresponding Source under this offer, open a source-request issue at <https://github.com/pisarev-i-a/mountbridge/issues>.

---

## 4. GPLv3 §1 System Libraries, Patent Grant & Distribution Policy

- **GPLv3 §1 System Libraries Exception:** MountBridge executables dynamically link solely against standard operating system libraries and frameworks normally distributed with macOS (including `/usr/lib/libSystem.B.dylib`, Swift standard runtime libraries, and Apple system frameworks under `/System/Library/Frameworks/` such as `AppKit`, `SwiftUI`, `Foundation`, `CoreFoundation`, `IOKit`, `DiskArbitration`, `Security`, `ServiceManagement`, `UserNotifications`, `Carbon`, `UniformTypeIdentifiers`, and `FSKit`). These components are exempt from Corresponding Source distribution as System Libraries under GPLv3 Section 1.
- **Explicit Patent License (GPLv3 §11):** Every contributor to MountBridge grants downstream users an explicit, royalty-free patent license covering their contributions under GNU GPLv3 Section 11.
- **No Mac App Store Distribution (GPLv3 §7 & §10):** The Apple Mac App Store Terms of Service impose usage, DRM, and redistribution restrictions that conflict with GNU GPLv3 Sections 7 and 10 (*"You may not impose any further restrictions on the exercise of the rights granted or affirmed under this License"*). Accordingly, **GPL-licensed MountBridge binaries must NOT be distributed via the Mac App Store**. Official signed releases may be distributed exclusively through direct distribution channels (such as Developer ID–signed and notarized `.dmg` archives distributed outside the Mac App Store).

---

## 5. Trademark Attribution & Non-Affiliation Disclaimer

- **Apple**, **macOS**, **Mac**, **Finder**, **Disk Utility**, **APFS**, **HFS+**, **Apple Silicon**, **AppKit**, **Swift**, **SwiftUI**, **IOKit**, **FSKit**, **Mac App Store**, and **SF Symbols** are trademarks or registered trademarks of **Apple Inc.**, registered in the U.S. and other countries and regions.
- **Microsoft**, **Windows**, **NTFS**, and **exFAT** are trademarks or registered trademarks of **Microsoft Corporation**.
- **Tuxera** and **NTFS-3G** are trademarks or project names of **Tuxera Inc.** (referenced strictly for mandatory upstream GPLv2+/LGPLv2.1+ copyright and source provenance attribution).
- **FUSE-T**, **macFUSE**, **GitHub**, and **Homebrew** are trademarks or trade names of their respective owners.

**Non-Affiliation:** MountBridge is an independent, community-maintained open-source project. MountBridge is **not affiliated with, endorsed by, sponsored by, or officially connected with** Apple Inc., Microsoft Corporation, Tuxera Inc., or any other trademark holder referenced in this project. All third-party product names and marks are used strictly for descriptive, interoperability, and license attribution purposes.
