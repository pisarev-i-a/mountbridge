# NTFS on macOS with MountBridge 1.1.1

**The default driver is MountBridge NFS · NTFS-3G.** MountBridge 1.1.1 (build 13) includes the NTFS engine, direct-linked safe write cache, and a private NFSv3 server. Finder and other apps use the built-in macOS NFS client. All file traffic stays on this Mac. The driver requires macOS 14 or later and works without a kernel extension, a separate FUSE runtime or changes to startup security.

## 1. Set up writing

1. Back up important files. Finish transfers and safely eject drives managed by other NTFS software. Use only one automatic mount manager.
2. Copy MountBridge to `/Applications` and open it there. Choose **Set Up NTFS…** or **NTFS Setup Wizard…**, confirm **MountBridge NFS · NTFS-3G**, and click **Continue**.
3. Approve installation or update of the helper with an administrator account. The app includes the native installer. Installing the packaged app requires neither Python nor Apple Command Line Tools.
4. Connect an external NTFS drive, select the volume and choose **Enable Write** or **Mount**. Check for **Read & Write** on that volume. If macOS denies access, follow [Full Disk Access](#3-full-disk-access-tcc).
5. Copy a small file, wait for the transfer to finish and choose **Eject Drive**. Wait for confirmation before unplugging. Reconnect and verify the copy.

### Selecting access for each volume

Automatic mounting is off on a fresh installation. Existing preferences are preserved on upgrade. The switch on the last setup screen also appears in Settings. Enabling it evaluates connected drives immediately. macOS may still provide its own read-only mount.

- Use **Mount** for a detached partition or **Enable Write** for an eligible read-only volume. Check the final access badge before copying.
- **… → NTFS automount** controls future requests. **Read & Write** follows the global setting and safety checks. **Read-Only** prevents automatic upgrades. **Manual** skips that volume, including after sleep. Changing a preference does not interrupt a transfer.
- Restrictions follow the volume UUID. Identical UUIDs share any existing restriction. Disconnect duplicate clones before editing preferences. When no UUID is available the choice applies only to the current connection and app session.
- **… → Read-Only** releases a managed writable export, waits for the driver to finish and verifies the native read-only mount. **Unmount volume** releases a single partition. Both actions suspend automatic upgrades for the connection. **Eject Drive** remains necessary before removing the hardware.
- Service updates wait for active mounts, pending operations and write-back to finish. Close open files and release your MountBridge volumes before retrying. A mounted installer disk image or a stale lock file alone does not prevent setup.

**How it works.** The kernel gets a session-specific root file handle directly through the Darwin NFS mount interface (`timeo=30`, `retrans=10`, `deadtimeout=0`, `readahead=4`, `sec=sys`). Local locks, NFC names, `nodev` and `nosuid` are enabled. A private Unix-domain socket (with enlarged send/receive buffers and a multi-client `poll()` pool) transports RPC records without a listening network port. The driver accepts only the mounting UID and root. The server serializes operations, validates MFT sequence numbers, provides NFSv3 WCC `pre_op_attr` and `CREATE(EXCLUSIVE)` verifiers, caches recent mutation replies, and links MountBridge's Safe write cache directly (`-DMBCACHE_DIRECT_LINK`, no `DYLD_INSERT_LIBRARIES`) so stable writes return only after synchronization. It uses Safe cache mode even if a previous build saved a Fast preference.

**Limitations.** Each mount presents one owner and synthesized permissions. Windows ACL editing, alternate data streams, POSIX ownership changes and special node creation are outside this interface. macOS may store Finder metadata in AppleDouble files. A sudden unplug can still lose unsynchronized writes. After a server crash, reconnect for a new preflight and a new session. Ordinary unmounts may be delayed by busy clients. Existing read-only, hibernation, dirty flag, Fast Startup and journal safety gates still apply.

**If a rename fails.** The driver attempts to restore the original names. When the disk cannot complete the rollback, the old destination may remain under a hidden `.mb-ren-*` name in the destination folder. The NFS server returns an I/O error and stops accepting changes in that session. Stop editing, preserve both versions on separate storage and inspect the volume before resuming work.

### Finding the volume in Finder

Choose **Open** on the drive card to reach the current mount. Finder may group the drives under a computer icon named `<`. The [macOS NFS client](https://github.com/apple-oss-distributions/NFS/blob/main/kext/nfs_vfsops.c) formats local socket endpoints in angle brackets. The last component supplies the volume name. MountBridge uses the NTFS label when it is safe to display and falls back to **NTFS**. The mount path keeps its separate identifier so two drives with the same label remain distinct.

If Finder reports an interrupted connection, pause transfers, save open documents to the Mac and check the volume in MountBridge. Avoid disconnecting all sessions. Wait for the drive to respond, then use **Open** to verify the current location. If necessary, close files and use **Eject Drive** before reconnecting. Check any interrupted copies against the originals.

## 2. How the service connects a drive

The installer places the privileged helper under `/Library/PrivilegedHelperTools/local.mountbridge`. The app requests operations over a local control socket. The helper validates the caller, the selected device and its live IOMedia session. Protocol 10 is used in this build. A ready service can accept requests. Each volume still needs its own access and safety checks.

The helper coordinates release of the native read-only mount, runs preflight and starts the driver through `mb-guard`. The guard tracks the original attachment. When it confirms that the attachment disappeared, it attempts an ordinary unmount of its own filesystem and leaves a replacement device alone. Open files can delay this step.

[FSKit](native-ntfs.md) is a separate integration path for provisioned builds on macOS 15.4 or later. A private compatibility build can substitute FUSE-T with `--bundle-local-fuset`. Neither is needed for the default driver.

## 3. Full Disk Access (TCC)

The local NFS helper checks the selected device during NTFS preflight. If macOS refuses access, MountBridge stops the write request and tries to retain or restore the read-only mount. Administrator approval to install a helper is separate from granting it access to protected files.

### Granting permission after a denial

1. In MountBridge (Setup Wizard Step 3, NTFS Details, or Format prompt), click **Copy Path** (or **Reveal Service**) to copy `/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app`.
2. Open **System Settings → Privacy & Security → Full Disk Access**, click **+** at the bottom of the list, and authenticate if prompted. *(Using **+** with **Shift–Command–G** is recommended over drag-and-drop, which can crash Privacy & Security on macOS 15/26.)*
3. In the file chooser, press **Shift–Command–G**, paste `/Library/PrivilegedHelperTools/local.mountbridge/MountBridge NTFS.app` and press **Return**.
4. Click **Open** and enable **MountBridge NTFS**. Once **MountBridge NTFS** has Full Disk Access, **MountBridge.app** does not need a separate Full Disk Access entry for NTFS formatting. Only grant this permission to a helper you trust.
5. Return to MountBridge, refresh the drive list and choose **Enable Write** for the selected volume. If it stays read-only, check the volume message before retrying.

### Partition layouts

MountBridge uses the filesystem reported by macOS. An MBR partition marked `Windows_NTFS` can contain exFAT. Partition names alone never select the NTFS writer. EFI, reserved and recovery partitions are excluded from the drive list. A volume without a UUID uses its current IOMedia attachment and device identifier. Reconnecting it creates a new identity.

## 4. Safe writes and NTFS journal recovery

The built-in driver uses **Safe** mode for the selected writable device. Read-only mounts bypass the write cache. The cache flushes on synchronization and close. A write-back failure makes further writes fail with an I/O error. Wait for ejection to finish even after Finder closes the copy window.

| Preflight finding | What happens |
| --- | --- |
| Clean NTFS volume | The driver can proceed if the device and access checks pass. |
| Pending Windows transactions with a valid restart page | A dry run precedes replay. The recovery tools record original and updated bytes in a durable undo journal before writing. A failed replay triggers rollback. |
| Nonempty `$LogFile` with no valid restart pages on an otherwise eligible volume | Preflight can reset the log in synchronized chunks before another check. |
| Dirty flag or Windows hibernation or Fast Startup metadata | Writing is blocked. For hibernation or Fast Startup, resume Windows and shut it down fully. For a confirmed dirty volume, preserve important files and check the filesystem in Windows. |

The helper keeps recovery records under `/var/db/local.mountbridge/`. It matches interrupted work by boot-sector fingerprint so a change of device number does not break the association. Leave these files in place during recovery. Use **Settings → Journal Recovery Backups → Remove Old Backups** for routine housekeeping.

## 5. If a volume appears empty or stays read-only

- **DiskPilot conflict.** An old connection can remain in the macOS mount table after a drive reconnects. A stale folder alone does not establish filesystem damage. Close open files and safely eject the drive in DiskPilot. If DiskPilot was removed, save your work and restart your Mac. Reconnect as needed, refresh the drive list and open the volume from its current card.
- **Busy volume.** Close documents, file manager tabs and Terminal sessions using that volume. Retry ordinary ejection. Keep the cable connected while ejection is pending. Never delete a mount directory under `/Volumes` by hand.
- **Interrupted session.** Use **Logs & Diagnostics** to check service status and the driver log. After a normal eject and reconnect, the driver starts a new session with a fresh preflight. Review diagnostic text for private information before sharing it.

## 6. Command line and verification

### Selecting one attachment from the command line

Run the executable inside the installed app at `/Applications/MountBridge.app/Contents/MacOS/MountBridge`. With `--inventory`, find the external NTFS volume and copy its current `id`, `uuid` and `mediaSession` fields. The following commands take those three values as separate arguments, in that order. For a GPT, MBR or Apple partition or a whole-disk filesystem with an empty UUID field, pass a single dash (`-`) as the second argument. The device ID and live session are still mandatory. A dash never matches a volume with a UUID.

- `--ntfs-mount ID UUID MEDIA_SESSION` requests the built-in NFS driver using the same preflight and read-only handoff as the app. Check the resulting inventory for the actual mount path and write status. A safe read-only fallback is possible.
- `--ntfs-unmount ID UUID MEDIA_SESSION` requests a normal unmount and waits for the local driver to drain. This does not eject the whole disk.

Both commands return JSON and reject ambiguous UUIDs, stale sessions and DiskPilot conflicts. After reconnecting a disk, inspect the inventory again. A timeout can mean the operation is still in progress. Do not disconnect a busy disk.

See [build 13 verification](verification-1.1.1.md) for the disposable-image tests and the source files behind these checks.
