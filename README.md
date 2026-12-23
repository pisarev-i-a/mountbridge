<p align="center">
  <img src="docs/assets/hero-light.jpg" width="100%" alt="MountBridge for macOS">
</p>

# MountBridge — NTFS for macOS

**Read and write NTFS files in Finder. Manage and safely eject external drives from one Mac app.**

[**Download MountBridge 1.1.3**][dmg] · [Installation guide (PDF)][guide] · [Release notes and checksums][release] · [Русский](README.ru.md)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-126581?style=flat-square)
![Universal](https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-136e77?style=flat-square)
![NTFS read and write](https://img.shields.io/badge/NTFS-Read%20%26%20Write-08796c?style=flat-square)
![50 languages](https://img.shields.io/badge/Languages-50-37559b?style=flat-square)
[![GPLv3+](https://img.shields.io/badge/License-GPLv3%2B-495986?style=flat-square)](LICENSE)

MountBridge is a free, open-source macOS app for external drives. Copy, edit, rename and delete files on NTFS volumes in Finder. Choose how each volume connects, see which apps are using a drive and eject all its partitions together.

**MountBridge 1.1.3** includes the built-in local NTFS engine, direct-linked safe write cache, fast safe ejection with live blocker control, cancellable read-only verification, and a guided setup in 50 languages. No subscription or kernel extension is required.

<p align="center">
  <img src="docs/assets/ui-light.png" width="680" alt="MountBridge showing two writable NTFS volumes with Drive Diagnostics and one APFS volume with Check &amp; Repair">
</p>

## Get started

1. Download the [universal disk image][dmg]. If upgrading, finish transfers, safely eject managed drives and quit the previous version.
2. Open the DMG and drag **MountBridge** to **Applications**. Because the open-source build is ad-hoc signed, macOS Gatekeeper may block the first launch — remove the quarantine attribute in **Terminal**:

   ```sh
   xattr -dr com.apple.quarantine /Applications/MountBridge.app
   ```

   Then launch **MountBridge** from **Applications** (or see [Apple’s guide](https://support.apple.com/102445)).
3. In **Set Up NTFS**, confirm **MountBridge NFS · NTFS-3G** and click **Continue**. Approve the service installation or update with an administrator account.
4. If requested, grant **MountBridge NTFS** [Full Disk Access](docs/ntfs-setup.md#3-full-disk-access-tcc) using **Copy Path** → **Open Full Disk Access** → **+** → **Shift+Cmd+G** → paste path. That single permission covers both NTFS mounting and NTFS formatting. Return to the app and refresh.
5. Connect an NTFS drive. Choose **Mount** or **Enable Write** and confirm **Read & Write** on the volume. Select **Open** to see your files, then use **Eject Drive** before unplugging.

Automatic mounting is optional and off on a fresh install. Enable it in Settings and choose the policy for each volume under **… → NTFS automount**. Use one NTFS mount manager at a time.

## Working with drives

| Task | What MountBridge does |
| --- | --- |
| Share files with Windows | Uses the bundled NTFS-3G engine. Volumes marked for a Windows check or left in hibernation stay read-only. |
| Connect multiple disks | Tracks live device identities, handles GPT and MBR layouts and filters system partitions. |
| Eject safely | Shows busy apps and processes with write/read badges, lets you quit normally or confirm Eject Now to stop verified non-writing blockers without the grace period, waits for pending writes, and supports optional ejection on sleep with reconnection on wake. |
| Check a volume | **Drive Diagnostics** shows access, filesystem and available health information. **Check & Repair** covers supported APFS, HFS+, exFAT and FAT volumes with cancellable read-only verification and uninterruptible confirmed repair. |
| Save readable files | Copies accessible data to the Mac or another physical drive. |
| Prepare a new drive | Supports NTFS, exFAT, APFS, HFS+ and FAT32 on compatible layouts. Formatting erases the entire selected disk. |

| Menu bar | Ejection settings |
| :---: | :---: |
| ![Quick drive controls](docs/assets/menubar-light.png) | ![Settings for sleep, shortcuts and safe ejection](docs/assets/settings-light.png) |

[Setup](docs/assets/onboarding-light.png) · [Help](docs/assets/help-light.png) · [Formatting](docs/assets/format-light.png)

<details>
<summary>Dark appearance</summary>

![MountBridge in dark mode](docs/assets/ui-dark.png)

[Menu bar](docs/assets/menubar-dark.png) · [Setup](docs/assets/onboarding-dark.png) · [Settings](docs/assets/settings-dark.png) · [Help](docs/assets/help-dark.png) · [Formatting](docs/assets/format-dark.png)
</details>

## How NTFS works

Finder can group writable volumes under an NFS connection. The group may appear as `<` on some macOS versions. MountBridge supplies the drive label as the volume name. The macOS NFS client talks to the bundled server over a private Unix socket on this Mac. The server opens no network port. The helper checks the selected device and its NTFS journal before enabling writes.

![How Finder connects to the local NTFS driver](docs/assets/architecture-light.svg)

[Setup and troubleshooting](docs/ntfs-setup.md) · [Verification](docs/verification-1.1.3.md) · [Changelog](CHANGELOG.md)

## Build from source

On macOS with Apple Command Line Tools and Python 3, run this from the repository root.

```sh
python3 Scripts/build.py --arch universal --dmg
```

The build produces `.build/MountBridge.app` and the disk image in `.build/release/`. See [Contributing](CONTRIBUTING.md) for the full test suite and [FSKit](docs/native-ntfs.md) for the optional integration.

[GPL-3.0-or-later](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Security](SECURITY.md)

[dmg]: https://github.com/pisarev-i-a/mountbridge/releases/download/v1.1.3/MountBridge-1.1.3-macOS-universal.dmg
[guide]: https://github.com/pisarev-i-a/mountbridge/releases/download/v1.1.2/MountBridge-Installation-Guide.pdf
[release]: https://github.com/pisarev-i-a/mountbridge/releases/tag/v1.1.3
