// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * FSKitBlockIO.c - Sector-aligned block I/O + read-modify-write bridge between
 * Apple FSKit FSBlockDeviceResource (or POSIX image FDs) and static libntfs-3g.
 */

#ifdef HAVE_CONFIG_H
#include "config.h"
#endif

#include "FSKitBlockIO.h"

#ifdef MB_USE_MBCACHE
#include "mbcache.h"
#define MB_FD_PREAD(fd, buf, len, off)   mb_pread((fd), (buf), (len), (off))
#define MB_FD_PWRITE(fd, buf, len, off)  mb_pwrite((fd), (buf), (len), (off))
#define MB_FD_FULLFSYNC(fd)              mb_fcntl((fd), F_FULLFSYNC)
#define MB_FD_FSYNC(fd)                  mb_fsync((fd))
#define MB_FD_CLOSE(fd)                  mb_close((fd))
#else
#define MB_FD_PREAD(fd, buf, len, off)   pread((fd), (buf), (len), (off))
#define MB_FD_PWRITE(fd, buf, len, off)  pwrite((fd), (buf), (len), (off))
#define MB_FD_FULLFSYNC(fd)              fcntl((fd), F_FULLFSYNC, 0)
#define MB_FD_FSYNC(fd)                  fsync((fd))
#define MB_FD_CLOSE(fd)                  close((fd))
#endif

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <ntfs-3g/types.h>
#include <ntfs-3g/device.h>

#define MB_IO_MIN_BLOCK 512U
#define MB_IO_MAX_BLOCK 65536U
#define MB_IO_MAX_CHUNK (1024U * 1024U)

struct mb_fskit_io {
    mb_block_io_desc_t desc;
    uint32_t align;
    uint64_t pos;
    void *scratch;
    size_t scratch_cap;
};

static bool is_valid_block_size(uint32_t sz) {
    return sz >= MB_IO_MIN_BLOCK && sz <= MB_IO_MAX_BLOCK && ((sz & (sz - 1U)) == 0);
}

static int ensure_scratch(mb_fskit_io_t *io, size_t needed) {
    if (needed <= io->scratch_cap && io->scratch != NULL) {
        return 0;
    }
    size_t align = (size_t)io->align;
    if (align < sizeof(void *)) {
        align = sizeof(void *);
    }
    size_t new_cap = io->scratch_cap ? io->scratch_cap : 65536U;
    while (new_cap < needed) {
        if (new_cap > SIZE_MAX / 2) {
            new_cap = needed;
            break;
        }
        new_cap *= 2;
    }
    /* Round capacity up to a multiple of align. */
    if (new_cap % align != 0) {
        size_t rem = align - (new_cap % align);
        if (new_cap > SIZE_MAX - rem) {
            errno = ENOMEM;
            return -1;
        }
        new_cap += rem;
    }
    void *mem = NULL;
    int rc = posix_memalign(&mem, align, new_cap);
    if (rc != 0 || mem == NULL) {
        errno = rc ? rc : ENOMEM;
        return -1;
    }
    free(io->scratch);
    io->scratch = mem;
    io->scratch_cap = new_cap;
    return 0;
}

static int read_blocks_exact(mb_fskit_io_t *io, void *buf, size_t len, uint64_t offset) {
    uint8_t *dst = (uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        int cb_err = 0;
        ssize_t got = io->desc.read_blocks(io->desc.ctx, dst + done, len - done, offset + done, &cb_err);
        if (got < 0) {
            errno = cb_err ? cb_err : (errno ? errno : EIO);
            return -1;
        }
        if (got == 0 || (size_t)got > len - done) {
            errno = EIO;
            return -1;
        }
        done += (size_t)got;
    }
    return 0;
}

static int write_blocks_exact(mb_fskit_io_t *io, const void *buf, size_t len, uint64_t offset) {
    const uint8_t *src = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        int cb_err = 0;
        ssize_t put = io->desc.write_blocks(io->desc.ctx, src + done, len - done, offset + done, &cb_err);
        if (put < 0) {
            errno = cb_err ? cb_err : (errno ? errno : EIO);
            return -1;
        }
        if (put == 0 || (size_t)put > len - done) {
            errno = EIO;
            return -1;
        }
        done += (size_t)put;
    }
    return 0;
}

static int read_extent_blocks(mb_fskit_io_t *io, void *buf, size_t len, uint64_t offset) {
    size_t align = (size_t)io->align;
    size_t tail = len % align;
    size_t body = len - tail;
    if (body > 0) {
        if (read_blocks_exact(io, buf, body, offset) != 0) {
            return -1;
        }
    }
    if (tail > 0) {
        if (read_blocks_exact(io, (uint8_t *)buf + body, tail, offset + (uint64_t)body) != 0) {
            return -1;
        }
    }
    return 0;
}

static int write_extent_blocks(mb_fskit_io_t *io, const void *buf, size_t len, uint64_t offset) {
    size_t align = (size_t)io->align;
    size_t tail = len % align;
    size_t body = len - tail;
    if (body > 0) {
        if (write_blocks_exact(io, buf, body, offset) != 0) {
            return -1;
        }
    }
    if (tail > 0) {
        if (write_blocks_exact(io, (const uint8_t *)buf + body, tail, offset + (uint64_t)body) != 0) {
            return -1;
        }
    }
    return 0;
}

mb_fskit_io_t *mb_fskit_io_create(const mb_block_io_desc_t *desc) {
    if (!desc || !desc->read_blocks) {
        errno = EINVAL;
        return NULL;
    }
    if (desc->total_size == 0 || desc->total_size > (uint64_t)INT64_MAX) {
        errno = EINVAL;
        return NULL;
    }
    if (!desc->read_only && !desc->write_blocks) {
        errno = EINVAL;
        return NULL;
    }

    uint32_t blk = desc->block_size ? desc->block_size : MB_IO_MIN_BLOCK;
    uint32_t pblk = desc->physical_block_size ? desc->physical_block_size : blk;
    if (!is_valid_block_size(blk) || !is_valid_block_size(pblk)) {
        errno = EINVAL;
        return NULL;
    }

    uint32_t align = (pblk > blk) ? pblk : blk;
    if (desc->total_size < (uint64_t)blk || (desc->total_size % (uint64_t)blk) != 0) {
        /* Underlying block device / image must be an integral number of logical blocks
         * (supports 512e MBR partitions whose sector count is not a multiple of 4096B). */
        errno = EINVAL;
        return NULL;
    }

    mb_fskit_io_t *io = (mb_fskit_io_t *)calloc(1, sizeof(*io));
    if (!io) {
        errno = ENOMEM;
        return NULL;
    }
    io->desc = *desc;
    io->desc.block_size = blk;
    io->desc.physical_block_size = pblk;
    io->desc.name[sizeof(io->desc.name) - 1] = '\0';
    if (io->desc.name[0] == '\0') {
        snprintf(io->desc.name, sizeof(io->desc.name), "fskit-ntfs-device");
    }
    io->align = align;
    io->pos = 0;
    return io;
}

void mb_fskit_io_destroy(mb_fskit_io_t *io) {
    if (!io) {
        return;
    }
    if (io->desc.close_ctx) {
        io->desc.close_ctx(io->desc.ctx);
    }
    free(io->scratch);
    free(io);
}

uint64_t mb_fskit_io_size(const mb_fskit_io_t *io) {
    return io ? io->desc.total_size : 0;
}

uint32_t mb_fskit_io_block_size(const mb_fskit_io_t *io) {
    return io ? io->desc.block_size : 0;
}

uint32_t mb_fskit_io_physical_block_size(const mb_fskit_io_t *io) {
    return io ? io->desc.physical_block_size : 0;
}

uint32_t mb_fskit_io_alignment(const mb_fskit_io_t *io) {
    return io ? io->align : 0;
}

bool mb_fskit_io_is_read_only(const mb_fskit_io_t *io) {
    return io ? io->desc.read_only : true;
}

const char *mb_fskit_io_name(const mb_fskit_io_t *io) {
    return io ? io->desc.name : "";
}

ssize_t mb_fskit_io_pread(mb_fskit_io_t *io, void *buf, size_t count, uint64_t offset) {
    if (!io || (!buf && count > 0) || offset > (uint64_t)INT64_MAX || count > (size_t)SSIZE_MAX) {
        errno = EINVAL;
        return -1;
    }
    if (count == 0 || offset >= io->desc.total_size) {
        return 0;
    }

    uint64_t avail = io->desc.total_size - offset;
    size_t to_read = ((uint64_t)count > avail) ? (size_t)avail : count;
    uint64_t align = (uint64_t)io->align;
    uint8_t *dst = (uint8_t *)buf;
    size_t total = 0;

    while (total < to_read) {
        uint64_t start = offset + (uint64_t)total;
        size_t rem = to_read - total;
        size_t chunk = (rem > MB_IO_MAX_CHUNK) ? MB_IO_MAX_CHUNK : rem;

        bool off_aligned = (start % align) == 0;
        bool len_aligned = ((uint64_t)chunk % align) == 0;
        bool ptr_aligned = (((uintptr_t)(dst + total)) % (uintptr_t)align) == 0;

        if (off_aligned && len_aligned && ptr_aligned) {
            if (read_blocks_exact(io, dst + total, chunk, start) != 0) {
                return -1;
            }
            total += chunk;
            continue;
        }

        uint64_t aligned_start = start - (start % align);
        size_t prefix = (size_t)(start - aligned_start);
        size_t extent = ((prefix + chunk + (size_t)align - 1U) / (size_t)align) * (size_t)align;

        if (aligned_start > io->desc.total_size) {
            errno = EIO;
            return -1;
        }
        uint64_t max_avail = io->desc.total_size - aligned_start;
        if ((uint64_t)extent > max_avail) {
            /* 512e tail: clamp to total_size (always a multiple of logical block_size). */
            extent = (size_t)max_avail;
        }
        if (extent < prefix + chunk || (extent % io->desc.block_size) != 0) {
            errno = EIO;
            return -1;
        }
        if (ensure_scratch(io, extent) != 0) {
            return -1;
        }
        if (read_extent_blocks(io, io->scratch, extent, aligned_start) != 0) {
            return -1;
        }
        memcpy(dst + total, (const uint8_t *)io->scratch + prefix, chunk);
        total += chunk;
    }

    return (ssize_t)total;
}

ssize_t mb_fskit_io_pwrite(mb_fskit_io_t *io, const void *buf, size_t count, uint64_t offset) {
    if (!io || (!buf && count > 0) || offset > (uint64_t)INT64_MAX || count > (size_t)SSIZE_MAX) {
        errno = EINVAL;
        return -1;
    }
    if (io->desc.read_only || !io->desc.write_blocks) {
        errno = EROFS;
        return -1;
    }
    if (count == 0) {
        return 0;
    }
    if (offset > io->desc.total_size || (uint64_t)count > io->desc.total_size - offset) {
        errno = ENOSPC;
        return -1;
    }

    uint64_t align = (uint64_t)io->align;
    const uint8_t *src = (const uint8_t *)buf;
    size_t total = 0;

    while (total < count) {
        uint64_t start = offset + (uint64_t)total;
        size_t rem = count - total;
        size_t chunk = (rem > MB_IO_MAX_CHUNK) ? MB_IO_MAX_CHUNK : rem;

        bool off_aligned = (start % align) == 0;
        bool len_aligned = ((uint64_t)chunk % align) == 0;
        bool ptr_aligned = (((uintptr_t)(src + total)) % (uintptr_t)align) == 0;

        if (off_aligned && len_aligned && ptr_aligned) {
            if (write_blocks_exact(io, src + total, chunk, start) != 0) {
                return -1;
            }
            total += chunk;
            continue;
        }

        uint64_t aligned_start = start - (start % align);
        size_t prefix = (size_t)(start - aligned_start);
        size_t extent = ((prefix + chunk + (size_t)align - 1U) / (size_t)align) * (size_t)align;

        if (aligned_start > io->desc.total_size) {
            errno = ENOSPC;
            return -1;
        }
        uint64_t max_avail = io->desc.total_size - aligned_start;
        if ((uint64_t)extent > max_avail) {
            /* 512e tail: clamp to total_size (always a multiple of logical block_size). */
            extent = (size_t)max_avail;
        }
        if (extent < prefix + chunk || (extent % io->desc.block_size) != 0) {
            errno = ENOSPC;
            return -1;
        }
        if (ensure_scratch(io, extent) != 0) {
            return -1;
        }

        bool need_head = (prefix != 0);
        bool need_tail = (prefix + chunk < extent);
        size_t tail_len = (extent % (size_t)align) ? (extent % (size_t)align) : (size_t)align;

        if (extent <= (size_t)align) {
            /* Single block (full physical block or clamped 512e tail): one read covers head & tail. */
            if (need_head || need_tail) {
                if (read_blocks_exact(io, io->scratch, extent, aligned_start) != 0) {
                    return -1;
                }
            }
        } else {
            if (need_head) {
                if (read_blocks_exact(io, io->scratch, (size_t)align, aligned_start) != 0) {
                    return -1;
                }
            }
            if (need_tail) {
                uint64_t tail_off = aligned_start + (uint64_t)(extent - tail_len);
                uint8_t *tail_dst = (uint8_t *)io->scratch + (extent - tail_len);
                if (read_blocks_exact(io, tail_dst, tail_len, tail_off) != 0) {
                    return -1;
                }
            }
        }

        memcpy((uint8_t *)io->scratch + prefix, src + total, chunk);
        if (write_extent_blocks(io, io->scratch, extent, aligned_start) != 0) {
            return -1;
        }
        total += chunk;
    }

    return (ssize_t)total;
}

int mb_fskit_io_sync(mb_fskit_io_t *io) {
    if (!io) {
        errno = EINVAL;
        return -1;
    }
    if (io->desc.read_only || !io->desc.sync_device) {
        return 0;
    }
    int cb_err = 0;
    if (io->desc.sync_device(io->desc.ctx, &cb_err) != 0) {
        errno = cb_err ? cb_err : (errno ? errno : EIO);
        return -1;
    }
    return 0;
}

/* ==================== Built-in FD / Image Adapter ==================== */

typedef struct mb_fd_ctx {
    int fd;
    uint32_t block_size;
    bool take_ownership;
} mb_fd_ctx_t;

static ssize_t fd_read_blocks(void *ctx, void *buf, size_t length, uint64_t offset, int *out_errno) {
    mb_fd_ctx_t *fc = (mb_fd_ctx_t *)ctx;
    if (!fc || fc->fd < 0 || (offset % fc->block_size) != 0 || (length % fc->block_size) != 0) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    ssize_t r;
    do {
        r = MB_FD_PREAD(fc->fd, buf, length, (off_t)offset);
    } while (r < 0 && errno == EINTR);
    if (r < 0 && out_errno) {
        *out_errno = errno;
    }
    return r;
}

static ssize_t fd_write_blocks(void *ctx, const void *buf, size_t length, uint64_t offset, int *out_errno) {
    mb_fd_ctx_t *fc = (mb_fd_ctx_t *)ctx;
    if (!fc || fc->fd < 0 || (offset % fc->block_size) != 0 || (length % fc->block_size) != 0) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    ssize_t w;
    do {
        w = MB_FD_PWRITE(fc->fd, buf, length, (off_t)offset);
    } while (w < 0 && errno == EINTR);
    if (w < 0 && out_errno) {
        *out_errno = errno;
    }
    return w;
}

static int fd_sync_device(void *ctx, int *out_errno) {
    mb_fd_ctx_t *fc = (mb_fd_ctx_t *)ctx;
    if (!fc || fc->fd < 0) {
        if (out_errno) *out_errno = EBADF;
        return -1;
    }
    int r;
    do {
        r = MB_FD_FULLFSYNC(fc->fd);
    } while (r < 0 && errno == EINTR);
    if (r == 0) {
        return 0;
    }
    int first_err = errno;
    struct stat st;
    if (fstat(fc->fd, &st) == 0 && !S_ISREG(st.st_mode)) {
        do {
            r = ioctl(fc->fd, DKIOCSYNCHRONIZECACHE);
        } while (r < 0 && errno == EINTR);
        if (r == 0) {
            return 0;
        }
        int io_err = errno;
        if (io_err == ENOTTY || io_err == ENOTSUP || io_err == EINVAL || io_err == EOPNOTSUPP) {
            /* Raw/block device does not expose DKIOCSYNCHRONIZECACHE; try fsync only on block nodes. */
            if (S_ISBLK(st.st_mode)) {
                do {
                    r = MB_FD_FSYNC(fc->fd);
                } while (r < 0 && errno == EINTR);
                if (r == 0 || errno == EINVAL || errno == ENOTSUP || errno == EOPNOTSUPP) {
                    return 0;
                }
                if (out_errno) *out_errno = errno;
                return -1;
            }
            return 0;
        }
        if (out_errno) *out_errno = io_err;
        return -1;
    }
    do {
        r = MB_FD_FSYNC(fc->fd);
    } while (r < 0 && errno == EINTR);
    if (r == 0) {
        return 0;
    }
    if (out_errno) *out_errno = errno ? errno : first_err;
    return -1;
}

static void fd_close_ctx(void *ctx) {
    mb_fd_ctx_t *fc = (mb_fd_ctx_t *)ctx;
    if (!fc) {
        return;
    }
    if (fc->take_ownership && fc->fd >= 0) {
        MB_FD_CLOSE(fc->fd);
    }
    free(fc);
}

mb_fskit_io_t *mb_fskit_io_open_fd(int fd,
                                   bool read_only,
                                   uint32_t forced_block_size,
                                   const char *name,
                                   bool take_ownership) {
    if (fd < 0) {
        errno = EBADF;
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        return NULL;
    }
    uint64_t total_size = 0;
    uint32_t blk_size = MB_IO_MIN_BLOCK;
    uint32_t phys_size = MB_IO_MIN_BLOCK;

    if (S_ISREG(st.st_mode)) {
        if (st.st_size <= 0) {
            errno = EINVAL;
            return NULL;
        }
        total_size = (uint64_t)st.st_size;
    } else if (S_ISBLK(st.st_mode) || S_ISCHR(st.st_mode)) {
        uint32_t dblk = 0;
        uint32_t dpblk = 0;
        uint64_t dcnt = 0;
        if (ioctl(fd, DKIOCGETBLOCKSIZE, &dblk) != 0 || ioctl(fd, DKIOCGETBLOCKCOUNT, &dcnt) != 0 || dblk == 0) {
            errno = EINVAL;
            return NULL;
        }
        if (ioctl(fd, DKIOCGETPHYSICALBLOCKSIZE, &dpblk) != 0 || dpblk == 0) {
            dpblk = dblk;
        }
        if (dcnt > (uint64_t)INT64_MAX / (uint64_t)dblk) {
            errno = EOVERFLOW;
            return NULL;
        }
        blk_size = dblk;
        phys_size = dpblk;
        total_size = dcnt * (uint64_t)dblk;
    } else {
        errno = EINVAL;
        return NULL;
    }

    if (forced_block_size != 0) {
        if (!is_valid_block_size(forced_block_size)) {
            errno = EINVAL;
            return NULL;
        }
        blk_size = forced_block_size;
        phys_size = forced_block_size;
    }

    mb_fd_ctx_t *fc = (mb_fd_ctx_t *)calloc(1, sizeof(*fc));
    if (!fc) {
        errno = ENOMEM;
        return NULL;
    }
    fc->fd = fd;
    fc->block_size = blk_size;
    fc->take_ownership = take_ownership;

    mb_block_io_desc_t desc;
    memset(&desc, 0, sizeof(desc));
    desc.ctx = fc;
    desc.read_blocks = fd_read_blocks;
    desc.write_blocks = read_only ? NULL : fd_write_blocks;
    desc.sync_device = read_only ? NULL : fd_sync_device;
    desc.close_ctx = fd_close_ctx;
    desc.total_size = total_size;
    desc.block_size = blk_size;
    desc.physical_block_size = phys_size;
    desc.read_only = read_only;
    if (name && *name) {
        snprintf(desc.name, sizeof(desc.name), "%s", name);
    } else {
        snprintf(desc.name, sizeof(desc.name), "fd:%d", fd);
    }

    mb_fskit_io_t *io = mb_fskit_io_create(&desc);
    if (!io) {
        int saved = errno;
        /* Caller still owns fd if we failed to create the wrapper. */
        free(fc);
        errno = saved;
        return NULL;
    }
    return io;
}

mb_fskit_io_t *mb_fskit_io_open_path(const char *path,
                                     bool read_only,
                                     uint32_t forced_block_size) {
    if (!path || !*path) {
        errno = EINVAL;
        return NULL;
    }
    int flags = (read_only ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC;
    int fd = open(path, flags);
    if (fd < 0) {
        return NULL;
    }
    mb_fskit_io_t *io = mb_fskit_io_open_fd(fd, read_only, forced_block_size, path, true);
    if (!io) {
        int saved = errno;
        close(fd);
        errno = saved;
        return NULL;
    }
    return io;
}

/* ==================== libntfs-3g ntfs_device_operations ==================== */

static mb_fskit_io_t *dev_io(struct ntfs_device *dev) {
    return dev ? (mb_fskit_io_t *)dev->d_private : NULL;
}

static int ntfs_fskit_open(struct ntfs_device *dev, int flags) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io) {
        errno = EINVAL;
        return -1;
    }
    if (NDevOpen(dev)) {
        errno = EBUSY;
        return -1;
    }
    int acc = flags & O_ACCMODE;
    bool want_write = (acc == O_RDWR || acc == O_WRONLY);
    if (want_write && (io->desc.read_only || !io->desc.write_blocks)) {
        errno = EROFS;
        return -1;
    }
    if (!want_write || io->desc.read_only) {
        NDevSetReadOnly(dev);
    } else {
        NDevClearReadOnly(dev);
    }
    NDevSetBlock(dev);
    NDevClearDirty(dev);
    io->pos = 0;
    NDevSetOpen(dev);
    return 0;
}

static int ntfs_fskit_close(struct ntfs_device *dev) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    int sync_err = 0;
    if (NDevDirty(dev) && !NDevReadOnly(dev)) {
        if (mb_fskit_io_sync(io) != 0) {
            sync_err = errno ? errno : EIO;
        } else {
            NDevClearDirty(dev);
        }
    }
    NDevClearOpen(dev);
    if (sync_err) {
        errno = sync_err;
        return -1;
    }
    return 0;
}

static s64 ntfs_fskit_seek(struct ntfs_device *dev, s64 offset, int whence) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    int64_t base = 0;
    switch (whence) {
        case SEEK_SET:
            base = 0;
            break;
        case SEEK_CUR:
            base = (int64_t)io->pos;
            break;
        case SEEK_END:
            base = (int64_t)io->desc.total_size;
            break;
        default:
            errno = EINVAL;
            return -1;
    }
    int64_t target = 0;
    if (__builtin_add_overflow(base, (int64_t)offset, &target) || target < 0) {
        errno = EINVAL;
        return -1;
    }
    io->pos = (uint64_t)target;
    return (s64)target;
}

static s64 ntfs_fskit_pread(struct ntfs_device *dev, void *buf, s64 count, s64 offset) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    if (count < 0 || offset < 0) {
        errno = EINVAL;
        return -1;
    }
    ssize_t r = mb_fskit_io_pread(io, buf, (size_t)count, (uint64_t)offset);
    return (s64)r;
}

static s64 ntfs_fskit_pwrite(struct ntfs_device *dev, const void *buf, s64 count, s64 offset) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    if (NDevReadOnly(dev) || io->desc.read_only) {
        errno = EROFS;
        return -1;
    }
    if (count < 0 || offset < 0) {
        errno = EINVAL;
        return -1;
    }
    NDevSetDirty(dev);
    ssize_t w = mb_fskit_io_pwrite(io, buf, (size_t)count, (uint64_t)offset);
    return (s64)w;
}

static s64 ntfs_fskit_read(struct ntfs_device *dev, void *buf, s64 count) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    s64 r = ntfs_fskit_pread(dev, buf, count, (s64)io->pos);
    if (r > 0) {
        io->pos += (uint64_t)r;
    }
    return r;
}

static s64 ntfs_fskit_write(struct ntfs_device *dev, const void *buf, s64 count) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    s64 w = ntfs_fskit_pwrite(dev, buf, count, (s64)io->pos);
    if (w > 0) {
        io->pos += (uint64_t)w;
    }
    return w;
}

static int ntfs_fskit_sync(struct ntfs_device *dev) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    if (NDevReadOnly(dev) || io->desc.read_only) {
        return 0;
    }
    int rc = mb_fskit_io_sync(io);
    if (rc == 0) {
        NDevClearDirty(dev);
    }
    return rc;
}

static int ntfs_fskit_stat(struct ntfs_device *dev, struct stat *buf) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !buf) {
        errno = EINVAL;
        return -1;
    }
    memset(buf, 0, sizeof(*buf));
    buf->st_mode = S_IFBLK | (io->desc.read_only ? 0444 : 0644);
    buf->st_size = (off_t)io->desc.total_size;
    buf->st_blksize = (blksize_t)io->align;
    buf->st_blocks = (blkcnt_t)((io->desc.total_size + 511ULL) / 512ULL);
    return 0;
}

static int ntfs_fskit_ioctl(struct ntfs_device *dev, unsigned long request, void *argp) {
    mb_fskit_io_t *io = dev_io(dev);
    if (!io || !NDevOpen(dev)) {
        errno = EBADF;
        return -1;
    }
    switch (request) {
        case DKIOCGETBLOCKSIZE:
            if (!argp) { errno = EINVAL; return -1; }
            *(uint32_t *)argp = io->desc.block_size;
            return 0;
        case DKIOCGETPHYSICALBLOCKSIZE:
            if (!argp) { errno = EINVAL; return -1; }
            *(uint32_t *)argp = io->desc.physical_block_size;
            return 0;
        case DKIOCGETBLOCKCOUNT:
            if (!argp) { errno = EINVAL; return -1; }
            *(uint64_t *)argp = io->desc.total_size / (uint64_t)io->desc.block_size;
            return 0;
        case DKIOCSYNCHRONIZECACHE:
            return ntfs_fskit_sync(dev);
        default:
            errno = ENOTTY;
            return -1;
    }
}

static struct ntfs_device_operations g_fskit_ntfs_ops = {
    .open   = ntfs_fskit_open,
    .close  = ntfs_fskit_close,
    .seek   = ntfs_fskit_seek,
    .read   = ntfs_fskit_read,
    .write  = ntfs_fskit_write,
    .pread  = ntfs_fskit_pread,
    .pwrite = ntfs_fskit_pwrite,
    .sync   = ntfs_fskit_sync,
    .stat   = ntfs_fskit_stat,
    .ioctl  = ntfs_fskit_ioctl,
};

struct ntfs_device_operations *mb_fskit_ntfs_device_ops(void) {
    return &g_fskit_ntfs_ops;
}
