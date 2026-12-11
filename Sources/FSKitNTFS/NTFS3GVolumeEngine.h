// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * NTFS3GVolumeEngine.h - Thread-safe Read-Write NTFS volume engine backed by
 * static libntfs-3g.a and FSKitBlockIO (zero FUSE, zero macFUSE, zero libintl).
 */

#ifndef MOUNTBRIDGE_NTFS3G_VOLUME_ENGINE_H
#define MOUNTBRIDGE_NTFS3G_VOLUME_ENGINE_H

#include "FSKitBlockIO.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MB_NTFS_ROOT_INO          5ULL
#define MB_NTFS_MREF_MASK         0x0000FFFFFFFFFFFFULL
#define MB_NTFS_MREF_INO(ref)     ((uint64_t)((ref) & MB_NTFS_MREF_MASK))
#define MB_NTFS_MREF_SEQ(ref)     ((uint16_t)(((ref) >> 48) & 0xFFFFU))
#define MB_NTFS_MK_MREF(ino, seq) ((((uint64_t)(uint16_t)(seq)) << 48) | ((uint64_t)(ino) & MB_NTFS_MREF_MASK))
#define MB_NTFS_MAX_NAME_UTF8     1024U
#define MB_NTFS_MAX_LABEL_UTF8    512U
#define MB_NTFS_MAX_SYMLINK_UTF8  4096U

typedef struct mb_ntfs_volume mb_ntfs_volume_t;

typedef enum mb_ntfs_item_type {
    MB_NTFS_TYPE_UNKNOWN = 0,
    MB_NTFS_TYPE_FILE    = 1,
    MB_NTFS_TYPE_DIR     = 2,
    MB_NTFS_TYPE_SYMLINK = 3,
} mb_ntfs_item_type_t;

typedef enum mb_ntfs_remove_mode {
    MB_NTFS_REMOVE_ANY       = 0,
    MB_NTFS_REMOVE_FILE_ONLY = 1,
    MB_NTFS_REMOVE_DIR_ONLY  = 2,
} mb_ntfs_remove_mode_t;

enum {
    MB_NTFS_SETATTR_SIZE      = 1U << 0,
    MB_NTFS_SETATTR_ATIME     = 1U << 1,
    MB_NTFS_SETATTR_MTIME     = 1U << 2,
    MB_NTFS_SETATTR_CTIME     = 1U << 3,
    MB_NTFS_SETATTR_BIRTHTIME = 1U << 4,
    MB_NTFS_SETATTR_FLAGS     = 1U << 5,
};

typedef struct mb_ntfs_health {
    bool is_dirty;
    bool is_hibernated;
    bool logfile_unclean;
    bool has_fast_startup_cache;
    bool writable_safe;
} mb_ntfs_health_t;

typedef struct mb_ntfs_probe_info {
    bool recognized;
    bool usable;
    uint8_t uuid[16];
    uint64_t volume_serial;
    uint32_t sector_size;
    uint32_t cluster_size;
    char label[MB_NTFS_MAX_LABEL_UTF8];
    mb_ntfs_health_t health;
} mb_ntfs_probe_info_t;

typedef struct mb_ntfs_open_options {
    bool read_only;
    bool case_sensitive;
    bool take_io_ownership;
    uint32_t uid;
    uint32_t gid;
} mb_ntfs_open_options_t;

typedef struct mb_ntfs_statfs {
    uint32_t block_size;
    uint32_t io_size;
    uint64_t total_blocks;
    uint64_t free_blocks;
    uint64_t avail_blocks;
    uint64_t used_blocks;
    uint64_t total_bytes;
    uint64_t free_bytes;
    uint64_t avail_bytes;
    uint64_t used_bytes;
    uint64_t total_files;
    uint64_t free_files;
} mb_ntfs_statfs_t;

typedef struct mb_ntfs_attr {
    uint64_t ino;
    uint64_t mft_ref;
    uint64_t parent_ino;
    uint64_t parent_mft_ref;
    mb_ntfs_item_type_t type;
    uint64_t data_size;
    uint64_t alloc_size;
    uint32_t mode;
    uint32_t uid;
    uint32_t gid;
    uint32_t link_count;
    uint32_t bsd_flags;
    struct timespec birthtime;
    struct timespec mtime;
    struct timespec ctime;
    struct timespec atime;
} mb_ntfs_attr_t;

typedef struct mb_ntfs_setattr_req {
    uint32_t valid_mask;
    uint64_t size;
    struct timespec atime;
    struct timespec mtime;
    struct timespec ctime;
    struct timespec birthtime;
    uint32_t bsd_flags;
} mb_ntfs_setattr_req_t;

typedef struct mb_ntfs_lookup_result {
    uint64_t ino;
    uint64_t mref;
    uint64_t mft_ref;
    char real_name[MB_NTFS_MAX_NAME_UTF8];
} mb_ntfs_lookup_result_t;

typedef struct mb_ntfs_dirent {
    uint64_t ino;
    uint64_t mref;
    uint64_t mft_ref;
    uint64_t next_cookie;
    mb_ntfs_item_type_t type;
    char name[MB_NTFS_MAX_NAME_UTF8];
    bool has_attr;
    mb_ntfs_attr_t attr;
} mb_ntfs_dirent_t;

/*
 * Callback invoked for each directory entry in mb_ntfs_readdir.
 * Return:
 *   0  -> continue enumerating
 *   1  -> stop enumerating cleanly (caller's output buffer is full)
 *  <0  -> abort with negative POSIX errno
 */
typedef int (*mb_ntfs_readdir_cb)(void *ctx, const mb_ntfs_dirent_t *entry);

/* Probe an NTFS volume (read-only, zero writes). Returns 0 or -errno. */
int mb_ntfs_probe(mb_fskit_io_t *io, mb_ntfs_probe_info_t *out_info);

/* Open/close volume. RW open enforces dirty/hiberfile/logfile safety gate. */
int mb_ntfs_open(mb_fskit_io_t *io,
                 const mb_ntfs_open_options_t *opts,
                 mb_ntfs_volume_t **out_vol,
                 mb_ntfs_health_t *out_health);

int mb_ntfs_close(mb_ntfs_volume_t *vol);

/* Metadata & volume queries. */
bool mb_ntfs_is_read_only(const mb_ntfs_volume_t *vol);
bool mb_ntfs_is_case_sensitive(const mb_ntfs_volume_t *vol);
const char *mb_ntfs_label(const mb_ntfs_volume_t *vol);
void mb_ntfs_uuid(const mb_ntfs_volume_t *vol, uint8_t out_uuid[16]);
void mb_ntfs_health(const mb_ntfs_volume_t *vol, mb_ntfs_health_t *out_health);
uint64_t mb_ntfs_root_mref(const mb_ntfs_volume_t *vol);

int mb_ntfs_statfs(mb_ntfs_volume_t *vol, mb_ntfs_statfs_t *out_statfs);
int mb_ntfs_sync(mb_ntfs_volume_t *vol);

/*
 * Inode / directory / data operations.
 * All item handles are full 64-bit NTFS MFT_REF values (48-bit inode number +
 * 16-bit sequence number). Sequence mismatches return -ESTALE to prevent silent
 * cross-file corruption after unlink + MFT slot reuse.
 * All functions return 0 on success or -errno.
 */
int mb_ntfs_getattr(mb_ntfs_volume_t *vol, uint64_t mft_ref, mb_ntfs_attr_t *out_attr);

int mb_ntfs_setattr(mb_ntfs_volume_t *vol,
                    uint64_t mft_ref,
                    const mb_ntfs_setattr_req_t *req,
                    uint32_t *out_consumed_mask,
                    mb_ntfs_attr_t *out_attr);

int mb_ntfs_lookup(mb_ntfs_volume_t *vol,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_lookup_result_t *out_res);

int mb_ntfs_readdir(mb_ntfs_volume_t *vol,
                    uint64_t dir_mref,
                    uint64_t start_cookie,
                    bool include_dots,
                    bool want_attrs,
                    mb_ntfs_readdir_cb cb,
                    void *cb_ctx);

int mb_ntfs_read(mb_ntfs_volume_t *vol,
                 uint64_t mft_ref,
                 uint64_t offset,
                 void *buf,
                 size_t length,
                 size_t *out_read);

int mb_ntfs_write(mb_ntfs_volume_t *vol,
                  uint64_t mft_ref,
                  uint64_t offset,
                  const void *buf,
                  size_t length,
                  size_t *out_written);

int mb_ntfs_create(mb_ntfs_volume_t *vol,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_item_type_t type,
                   const mb_ntfs_setattr_req_t *initial_attrs,
                   uint32_t *out_consumed_mask,
                   uint64_t *out_mft_ref,
                   mb_ntfs_attr_t *out_attr);

int mb_ntfs_create_symlink(mb_ntfs_volume_t *vol,
                           uint64_t dir_mref,
                           const char *name,
                           const char *target,
                           const mb_ntfs_setattr_req_t *initial_attrs,
                           uint32_t *out_consumed_mask,
                           uint64_t *out_mft_ref,
                           mb_ntfs_attr_t *out_attr);

int mb_ntfs_readlink(mb_ntfs_volume_t *vol,
                     uint64_t mft_ref,
                     char *buf,
                     size_t buf_size,
                     size_t *out_len);

int mb_ntfs_link(mb_ntfs_volume_t *vol,
                 uint64_t mft_ref,
                 uint64_t new_dir_mref,
                 const char *new_name);

int mb_ntfs_remove(mb_ntfs_volume_t *vol,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_remove_mode_t mode);

int mb_ntfs_rename(mb_ntfs_volume_t *vol,
                   uint64_t src_dir_mref,
                   const char *src_name,
                   uint64_t dst_dir_mref,
                   const char *dst_name,
                   char *out_final_name,
                   size_t out_final_name_size);

#ifdef __cplusplus
}
#endif

#endif /* MOUNTBRIDGE_NTFS3G_VOLUME_ENGINE_H */
