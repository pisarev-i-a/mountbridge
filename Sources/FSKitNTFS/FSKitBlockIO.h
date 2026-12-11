// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * FSKitBlockIO.h - Abstract block device I/O backend and ntfs_device_operations
 * bridge for MountBridge's native Apple FSKit NTFS module.
 */

#ifndef MOUNTBRIDGE_FSKIT_BLOCK_IO_H
#define MOUNTBRIDGE_FSKIT_BLOCK_IO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

struct ntfs_device_operations;
typedef struct mb_fskit_io mb_fskit_io_t;

/*
 * Block-aligned I/O callbacks.
 * Both `offset` and `length` are guaranteed to be multiples of
 * `max(block_size, physical_block_size)` and within `[0, total_size]`,
 * and `buf` is aligned to that same boundary.
 *
 * Return number of bytes transferred (>= 0), or -1 on error with `*out_errno`
 * set to a positive POSIX errno.
 */
typedef ssize_t (*mb_block_read_fn)(void *ctx,
                                    void *buf,
                                    size_t length,
                                    uint64_t offset,
                                    int *out_errno);

typedef ssize_t (*mb_block_write_fn)(void *ctx,
                                     const void *buf,
                                     size_t length,
                                     uint64_t offset,
                                     int *out_errno);

typedef int (*mb_block_sync_fn)(void *ctx, int *out_errno);
typedef void (*mb_block_close_fn)(void *ctx);

typedef struct mb_block_io_desc {
    void *ctx;
    mb_block_read_fn read_blocks;
    mb_block_write_fn write_blocks; /* May be NULL when read_only is true */
    mb_block_sync_fn sync_device;   /* Optional; flushes device write cache */
    mb_block_close_fn close_ctx;    /* Optional; invoked by mb_fskit_io_destroy */
    uint64_t total_size;            /* Total device size in bytes */
    uint32_t block_size;            /* Logical block size (512..65536, power of 2) */
    uint32_t physical_block_size;   /* Physical sector size (0 => block_size) */
    bool read_only;
    char name[256];
} mb_block_io_desc_t;

/* Create/destroy an abstract block I/O handle. */
mb_fskit_io_t *mb_fskit_io_create(const mb_block_io_desc_t *desc);
void mb_fskit_io_destroy(mb_fskit_io_t *io);

/* Built-in POSIX file descriptor / disk-image adapters (for standalone tests). */
mb_fskit_io_t *mb_fskit_io_open_fd(int fd,
                                   bool read_only,
                                   uint32_t forced_block_size,
                                   const char *name,
                                   bool take_ownership);

mb_fskit_io_t *mb_fskit_io_open_path(const char *path,
                                     bool read_only,
                                     uint32_t forced_block_size);

/* Accessors. */
uint64_t mb_fskit_io_size(const mb_fskit_io_t *io);
uint32_t mb_fskit_io_block_size(const mb_fskit_io_t *io);
uint32_t mb_fskit_io_physical_block_size(const mb_fskit_io_t *io);
uint32_t mb_fskit_io_alignment(const mb_fskit_io_t *io);
bool mb_fskit_io_is_read_only(const mb_fskit_io_t *io);
const char *mb_fskit_io_name(const mb_fskit_io_t *io);

/* Direct byte-granular I/O with automatic block alignment and RMW. */
ssize_t mb_fskit_io_pread(mb_fskit_io_t *io, void *buf, size_t count, uint64_t offset);
ssize_t mb_fskit_io_pwrite(mb_fskit_io_t *io, const void *buf, size_t count, uint64_t offset);
int mb_fskit_io_sync(mb_fskit_io_t *io);

/* Returns the static libntfs-3g ntfs_device_operations table backed by mb_fskit_io_t. */
struct ntfs_device_operations *mb_fskit_ntfs_device_ops(void);

#ifdef __cplusplus
}
#endif

#endif /* MOUNTBRIDGE_FSKIT_BLOCK_IO_H */
