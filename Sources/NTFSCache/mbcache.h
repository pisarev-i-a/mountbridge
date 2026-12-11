// SPDX-License-Identifier: GPL-3.0-or-later
/* Public declarations for the MountBridge NTFS-3G write cache.
 * Build with -DMBCACHE_DIRECT_LINK to link directly without DYLD_INTERPOSE. */
#ifndef MOUNTBRIDGE_MBCACHE_H
#define MOUNTBRIDGE_MBCACHE_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

int mb_open(const char *path, int flags, ...);
int mb_close(int fd);
ssize_t mb_pread(int fd, void *buf, size_t n, off_t off);
ssize_t mb_pwrite(int fd, const void *buf, size_t n, off_t off);
ssize_t mb_read(int fd, void *buf, size_t n);
ssize_t mb_write(int fd, const void *buf, size_t n);
off_t mb_lseek(int fd, off_t off, int whence);
int mb_fsync(int fd);
int mb_fcntl(int fd, int cmd, ...);

#ifdef __cplusplus
}
#endif

#endif /* MOUNTBRIDGE_MBCACHE_H */
