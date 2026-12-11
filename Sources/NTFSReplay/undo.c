// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge undo journal for NTFS-3G device writes.
 * Wraps the NTFS-3G unix device operations: before every write the current
 * bytes and the new bytes are appended to a journal and flushed to stable
 * storage. ntfs-undo can then restore the exact previous bytes even across
 * reboots, BSD device renumbering, torn writes, and out-of-order flushes. */

#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <ntfs-3g/types.h>
#include <ntfs-3g/device.h>
#include <ntfs-3g/device_io.h>
#include <ntfs-3g/volume.h>
#include "undo.h"

extern struct ntfs_device_operations ntfs_device_unix_io_ops;
extern void ntfs_create_lru_caches(ntfs_volume *vol);

static int journal = -1;
static int journal_failed;
static long long records;

long long mb_undo_records(void) { return records; }

static int write_all(int fd, const void *buf, size_t n) {
    const char *p = (const char *)buf;
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) {
            errno = EIO;
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static int flush(int fd) {
    int r;
    do {
        r = fcntl(fd, F_FULLFSYNC);
    } while (r < 0 && errno == EINTR);
    if (r == 0) return 0;
    do {
        r = fsync(fd);
    } while (r < 0 && errno == EINTR);
    return r;
}

/* SHA-256 of the 512-byte NTFS boot sector as 64 lowercase hex chars. */
static int read_boot_fp(const char *device, char out[65]) {
    out[0] = '\0';
    int fd = open(device, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    unsigned char sec[512];
    size_t got = 0;
    while (got < sizeof sec) {
        ssize_t r = pread(fd, sec + got, sizeof sec - got, (off_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        if (r == 0) break;
        got += (size_t)r;
    }
    close(fd);
    if (got != sizeof sec || memcmp(sec + 3, "NTFS    ", 8) != 0) return 0;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(sec, (CC_LONG)sizeof sec, digest);
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        out[i * 2] = hex[(digest[i] >> 4) & 0x0f];
        out[i * 2 + 1] = hex[digest[i] & 0x0f];
    }
    out[64] = '\0';
    return 1;
}

/* Journal one write. Returns 0 when the record is durable. */
static int journal_write(struct ntfs_device *dev, const void *buf, s64 count, s64 offset) {
    if (journal < 0) {
        errno = EROFS;
        return -1;
    }
    if (journal_failed) {
        errno = EIO;
        return -1;
    }
    if (count < 0 || count > (s64)MB_UNDO_MAX_REC_LEN || offset < 0 || offset > INT64_MAX - count) {
        errno = EINVAL;
        return -1;
    }
    char *before = malloc(count ? (size_t)count : 1);
    if (!before) return -1;
    s64 got = 0;
    while (got < count) {
        s64 r = ntfs_device_unix_io_ops.pread(dev, before + got, count - got, offset + got);
        if (r < 0) {
            if (errno == EINTR) continue;
            free(before);
            return -1;
        }
        if (r == 0) break;
        got += r;
    }
    /* Bytes past the end of the device cannot be restored; refuse the write. */
    if (got != count) {
        free(before);
        errno = ENOSPC;
        return -1;
    }
    u32 len = (u32)count;
    int rc = write_all(journal, MB_REC_MAGIC, 8) || write_all(journal, &offset, 8) ||
             write_all(journal, &len, 4) || write_all(journal, before, (size_t)count) ||
             write_all(journal, buf, (size_t)count) || flush(journal);
    free(before);
    if (rc) {
        journal_failed = 1;
        return -1;
    }
    records++;
    return 0;
}

static s64 mb_pwrite(struct ntfs_device *dev, const void *buf, s64 count, s64 offset) {
    if (journal_write(dev, buf, count, offset)) return -1;
    return ntfs_device_unix_io_ops.pwrite(dev, buf, count, offset);
}

static s64 mb_write(struct ntfs_device *dev, const void *buf, s64 count) {
    s64 offset = ntfs_device_unix_io_ops.seek(dev, 0, SEEK_CUR);
    if (offset < 0 || journal_write(dev, buf, count, offset)) return -1;
    return ntfs_device_unix_io_ops.write(dev, buf, count);
}

static int mb_sync(struct ntfs_device *dev) {
    int rc = ntfs_device_unix_io_ops.sync(dev);
    int err = rc ? errno : 0;
    if (!NDevReadOnly(dev) && dev->d_private) {
        int fd = *(int *)dev->d_private;
        if (fd >= 0) {
            int ir;
            do {
                ir = ioctl(fd, DKIOCSYNCHRONIZECACHE);
            } while (ir < 0 && errno == EINTR);
            if (ir != 0) {
                int e = errno;
                if (e != ENOTTY && e != ENOTSUP && e != EOPNOTSUPP && e != EINVAL) {
                    if (!rc) {
                        rc = -1;
                        err = e;
                    }
                }
            }
        }
    }
    if (rc) errno = err ? err : EIO;
    return rc;
}

static int mb_close(struct ntfs_device *dev) {
    int sync_rc = 0, sync_err = 0;
    if (NDevOpen(dev) && !NDevReadOnly(dev)) {
        sync_rc = mb_sync(dev);
        if (sync_rc != 0) sync_err = errno ? errno : EIO;
    }
    int j_rc = 0, j_err = 0;
    if (journal >= 0) {
        if (flush(journal) != 0) {
            j_rc = -1;
            j_err = errno ? errno : EIO;
        }
        if (close(journal) != 0 && j_rc == 0) {
            j_rc = -1;
            j_err = errno ? errno : EIO;
        }
        journal = -1;
    }
    int close_rc = ntfs_device_unix_io_ops.close(dev);
    int close_err = close_rc ? errno : 0;
    if (sync_rc != 0) {
        errno = sync_err;
        return -1;
    }
    if (j_rc != 0) {
        errno = j_err;
        return -1;
    }
    if (close_rc != 0) {
        errno = close_err;
        return -1;
    }
    return 0;
}

static struct ntfs_device_operations journalled;

static int open_journal(const char *path, const char *device) {
    size_t dev_len = strlen(device);
    if (dev_len == 0 || dev_len > 3900) {
        errno = ENAMETOOLONG;
        return -1;
    }
    char fp[65];
    if (!read_boot_fp(device, fp)) {
        errno = EIO;
        return -1;
    }
    char hdr[4096];
    memcpy(hdr, device, dev_len);
    hdr[dev_len] = '\0';
    memcpy(hdr + dev_len + 1, "FP=", 3);
    memcpy(hdr + dev_len + 4, fp, 64);
    u32 hdr_len = (u32)(dev_len + 1 + 3 + 64);

    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (write_all(fd, MB_UNDO_MAGIC, 8) || write_all(fd, &hdr_len, 4) ||
        write_all(fd, hdr, hdr_len) || flush(fd)) {
        int e = errno;
        close(fd);
        unlink(path);
        errno = e;
        return -1;
    }
    /* Make the new directory entry durable too. */
    char dir[1024];
    snprintf(dir, sizeof dir, "%s", path);
    char *slash = strrchr(dir, '/');
    if (slash) {
        if (slash == dir) slash[1] = 0;
        else *slash = 0;
        int d = open(dir, O_RDONLY | O_CLOEXEC);
        if (d >= 0) {
            (void)flush(d);
            close(d);
        }
    }
    return fd;
}

ntfs_volume *mb_undo_mount(const char *device, ntfs_mount_flags flags) {
    if (flags & NTFS_MNT_RDONLY) return ntfs_mount(device, flags);
    const char *path = getenv("MOUNTBRIDGE_UNDO");
    if (!path || !*path) {
        fprintf(stderr, "** MountBridge: writable mount refused without MOUNTBRIDGE_UNDO journal\n");
        errno = EPERM;
        return NULL;
    }
    if (journal >= 0) {
        errno = EBUSY;
        return NULL;
    }
    journal = open_journal(path, device);
    if (journal < 0) {
        perror("** MountBridge: cannot create undo journal");
        return NULL;
    }
    journal_failed = 0;
    records = 0;
    journalled = ntfs_device_unix_io_ops;
    journalled.pwrite = mb_pwrite;
    journalled.write = mb_write;
    journalled.sync = mb_sync;
    journalled.close = mb_close;
    struct ntfs_device *dev = ntfs_device_alloc(device, 0, &journalled, NULL);
    if (!dev) {
        int e = errno;
        close(journal);
        journal = -1;
        unlink(path);
        errno = e;
        return NULL;
    }
    ntfs_volume *vol = ntfs_device_mount(dev, flags);
    if (!vol) {
        int e = errno;
        ntfs_device_free(dev);
        if (journal >= 0) {
            close(journal);
            journal = -1;
        }
        /* Only unlink the undo journal if zero writes were recorded; if
         * ntfs_device_mount failed after recording writes, preserve the
         * journal so ntfs-undo can roll back every modified byte! */
        if (records == 0) unlink(path);
        errno = e;
        return NULL;
    }
    ntfs_create_lru_caches(vol);
    return vol;
}
