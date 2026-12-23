# MountBridge 1.1.3 verification

Build 15, with the same helper protocol (11) as 1.1.2. The fast action
does not introduce a force-unmount or bypass the existing NTFS drain and
verification path.

- 121 ejection tests: strict live read-only evidence, writer and protected
  process rejection, PID identity revalidation, and no lost early retry wake.
- Offscreen SwiftUI renders: the main window and menu-bar confirmation,
  including English, Russian and right-to-left layouts.
- Disposable HFS+ images: macOS refused to unmount while a fixture process held
  the volume; ordinary unmount/eject then succeeded and the sentinel remained
  readable on a read-only reattach. A transient Disk Arbitration timeout on the
  first run was not treated as an eject success; the repeat passed.
- A mounted disposable fixture confirmed macOS's actual machine-readable
  `lsof` fields for a working directory and a read-only descriptor.
- 50 localization files passed key, syntax and placeholder checks.

The new UI was tested offscreen and the force-stop policy was tested with
injected process observations. This does not certify every device, USB
controller, third-party application or Intel runtime. A confirmed eject still
depends on macOS and the write-back drain succeeding.

The Universal 2 build passed the standard local package suite, including
installer rollback, journal replay, NTFS cache, local NFS and the 47 FSKit
integration checks. Separate disposable-image formatting and maintenance
checks also passed. The two slices were verified in the signed bundle; local
runtime tests were on Apple Silicon. The release image is ad-hoc signed,
not Developer ID notarized.
