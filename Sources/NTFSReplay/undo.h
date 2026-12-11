// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge undo journal for NTFS-3G device writes. */
#ifndef MOUNTBRIDGE_UNDO_H
#define MOUNTBRIDGE_UNDO_H
#include <ntfs-3g/types.h>
#include <ntfs-3g/volume.h>

/*
 * Journal file layout (all integers little endian, as on Apple silicon):
 *   header  "MBUNDO1\n" + u32 hdr_length + hdr_bytes
 *           where hdr_bytes is:
 *             - v1+fp:  device_name + '\0' + "FP=" + 64 lowercase hex SHA-256 of 512B boot sector
 *             - legacy: device_name (no embedded NUL)
 *   record  "MBREC1\n\0" + s64 offset + u32 length + before[length] + after[length]
 * A record is written and flushed with F_FULLFSYNC before the device write it
 * describes. An incomplete trailing record therefore never has a device write.
 */
#define MB_UNDO_MAGIC "MBUNDO1\n"
#define MB_REC_MAGIC "MBREC1\n"       /* 8 bytes including the terminating NUL */
#define MB_UNDO_MAX_REC_LEN (16u << 20) /* 16 MiB upper bound per record */

/*
 * Mount through a device whose writes are journalled.
 * Read-only mounts are passed straight to ntfs_mount().
 * Any writable mount requires MOUNTBRIDGE_UNDO to name a new journal file;
 * without it the mount is refused, so this build never writes unjournalled.
 */
ntfs_volume *mb_undo_mount(const char *device, ntfs_mount_flags flags);

/* Number of device writes journalled so far. */
long long mb_undo_records(void);

#endif
