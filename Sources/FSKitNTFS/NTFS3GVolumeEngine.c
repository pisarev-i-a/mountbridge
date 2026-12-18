// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * NTFS3GVolumeEngine.c - Thread-safe Read-Write NTFS volume engine powered by
 * static libntfs-3g.a and FSKitBlockIO.
 *
 * Data-safety invariant:
 *   Writable opens perform a zero-write read-only inspection first and refuse
 *   with -EROFS whenever VOLUME_IS_DIRTY, Windows hibernation (hiberfil.sys),
 *   Windows Fast Startup cached metadata ($LogFile restart v2.0), or any
 *   unclean/unreplayable $LogFile is present. NTFS_MNT_RECOVER is NEVER used.
 */

#ifdef HAVE_CONFIG_H
#include "config.h"
#endif

#include "NTFS3GVolumeEngine.h"

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <ntfs-3g/types.h>
#include <ntfs-3g/layout.h>
#include <ntfs-3g/endians.h>
#include <ntfs-3g/device.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/inode.h>
#include <ntfs-3g/attrib.h>
#include <ntfs-3g/dir.h>
#include <ntfs-3g/logfile.h>
#include <ntfs-3g/logging.h>
#include <ntfs-3g/ntfstime.h>
#include <ntfs-3g/reparse.h>
#include <ntfs-3g/unistr.h>
#include <ntfs-3g/cache.h>

#define MB_NTFS_MAX_DIR_DEPTH 4096U
#define MB_NTFS_MAX_LINK_COUNT 65535U

struct mb_ntfs_volume {
    pthread_mutex_t lock;
    mb_fskit_io_t *io;
    ntfs_volume *vol;
    uint64_t root_mref;
    bool read_only;
    bool case_sensitive;
    bool owns_io;
    uint32_t uid;
    uint32_t gid;
    uint8_t uuid[16];
    uint64_t volume_serial;
    char label[MB_NTFS_MAX_LABEL_UTF8];
    mb_ntfs_health_t health;
    uint64_t tmp_seq;
};

static pthread_once_t g_ntfs_init_once = PTHREAD_ONCE_INIT;

static void ntfs_global_init(void) {
    /* Force UTF-8 encoding even when launched under launchd/fskitd "C" locale. */
    (void)ntfs_set_char_encoding(NULL);
    ntfs_log_set_handler(ntfs_log_handler_null);
}

static int err_or_default(int fallback) {
    return errno ? -errno : -fallback;
}

static bool is_valid_user_ino(uint64_t ino) {
    return (ino == FILE_root) || (ino >= FILE_first_user);
}

static bool is_valid_component_name(const char *name) {
    if (!name || name[0] == '\0') {
        return false;
    }
    if ((name[0] == '.' && name[1] == '\0') ||
        (name[0] == '.' && name[1] == '.' && name[2] == '\0')) {
        return false;
    }
    size_t len = 0;
    for (const char *p = name; *p != '\0'; p++) {
        if (*p == '/') {
            return false;
        }
        len++;
        if (len >= MB_NTFS_MAX_NAME_UTF8) {
            return false;
        }
    }
    return true;
}

/* Parse NTFS boot sector and derive a deterministic RFC 4122 UUID from serial. */
static int parse_boot_sector(mb_fskit_io_t *io,
                             uint8_t out_uuid[16],
                             uint64_t *out_serial,
                             uint32_t *out_sector_size,
                             uint32_t *out_cluster_size) {
    uint8_t boot[512];
    ssize_t got = mb_fskit_io_pread(io, boot, sizeof(boot), 0);
    if (got < 0) {
        return err_or_default(EIO);
    }
    if ((size_t)got != sizeof(boot)) {
        return -ENOENT;
    }
    if (memcmp(boot + 3, "NTFS    ", 8) != 0) {
        return -ENOENT;
    }
    if (boot[510] != 0x55 || boot[511] != 0xAA) {
        return -ENOENT;
    }
    uint32_t bps = (uint32_t)boot[11] | ((uint32_t)boot[12] << 8);
    if (bps < 256 || bps > 4096 || (bps & (bps - 1U)) != 0) {
        return -ENOENT;
    }
    uint8_t spc_raw = boot[13];
    uint32_t cluster_size = 0;
    if (spc_raw == 0) {
        return -ENOENT;
    } else if (spc_raw <= 128) {
        if ((spc_raw & (spc_raw - 1U)) != 0) {
            return -ENOENT;
        }
        cluster_size = bps * (uint32_t)spc_raw;
    } else {
        uint32_t shift = (uint32_t)(256U - (uint32_t)spc_raw);
        if (shift > 21) {
            return -ENOENT;
        }
        cluster_size = 1U << shift;
    }

    uint64_t serial = 0;
    for (int i = 0; i < 8; i++) {
        serial |= ((uint64_t)boot[72 + i]) << (i * 8);
    }
    uint64_t sectors = 0;
    for (int i = 0; i < 8; i++) {
        sectors |= ((uint64_t)boot[40 + i]) << (i * 8);
    }

    uint8_t uuid[16];
    /* Preserve all 64 bits of NTFS volume serial with fixed "MBNTFS" domain tag. */
    uint64_t seed = serial ? serial : (sectors ^ ((uint64_t)bps << 32) ^ 0x44504E5446530001ULL);
    uuid[0] = (uint8_t)(seed & 0xFFU);
    uuid[1] = (uint8_t)((seed >> 8) & 0xFFU);
    uuid[2] = (uint8_t)((seed >> 16) & 0xFFU);
    uuid[3] = (uint8_t)((seed >> 24) & 0xFFU);
    uuid[4] = (uint8_t)((seed >> 32) & 0xFFU);
    uuid[5] = (uint8_t)((seed >> 40) & 0xFFU);
    uuid[6] = 0x54; /* RFC 4122 version 5 */
    uuid[7] = (uint8_t)((seed >> 48) & 0xFFU);
    uuid[8] = 0x84; /* RFC 4122 variant 1 */
    uuid[9] = (uint8_t)((seed >> 56) & 0xFFU);
    uuid[10] = 'D';
    uuid[11] = 'P';
    uuid[12] = 'N';
    uuid[13] = 'T';
    uuid[14] = 'F';
    uuid[15] = 'S';

    if (out_uuid) memcpy(out_uuid, uuid, 16);
    if (out_serial) *out_serial = serial;
    if (out_sector_size) *out_sector_size = bps;
    if (out_cluster_size) *out_cluster_size = cluster_size;
    return 0;
}

static void inspect_volume_health(ntfs_volume *vol, mb_ntfs_health_t *health) {
    memset(health, 0, sizeof(*health));
    health->is_dirty = (vol->flags & VOLUME_IS_DIRTY) != 0;
    health->is_hibernated = (ntfs_volume_check_hiberfile(vol, 0) < 0);

    ntfs_inode *log_ni = ntfs_inode_open(vol, FILE_LogFile);
    ntfs_attr *log_na = log_ni ? ntfs_attr_open(log_ni, AT_DATA, AT_UNNAMED, 0) : NULL;
    if (!log_na) {
        health->logfile_unclean = true;
    } else {
        RESTART_PAGE_HEADER *rp = NULL;
        if (!ntfs_check_logfile(log_na, &rp)) {
            health->logfile_unclean = true;
        } else {
            if (rp && sle16_to_cpu(rp->major_ver) == 2 && sle16_to_cpu(rp->minor_ver) == 0) {
                health->has_fast_startup_cache = true;
            }
            if (!ntfs_is_logfile_clean(log_na, rp)) {
                health->logfile_unclean = true;
            }
        }
        free(rp);
        ntfs_attr_close(log_na);
    }
    if (log_ni) {
        ntfs_inode_close(log_ni);
    }

    health->writable_safe = !health->is_dirty &&
                            !health->is_hibernated &&
                            !health->logfile_unclean &&
                            !health->has_fast_startup_cache;
}

static ntfs_volume *mount_device_with_flags(mb_fskit_io_t *io, ntfs_mount_flags flags) {
    struct ntfs_device *dev = ntfs_device_alloc(mb_fskit_io_name(io), 0, mb_fskit_ntfs_device_ops(), io);
    if (!dev) {
        return NULL;
    }
    ntfs_volume *vol = ntfs_device_mount(dev, flags);
    if (!vol) {
        int saved = errno ? errno : EIO;
        ntfs_device_free(dev);
        errno = saved;
        return NULL;
    }
    return vol;
}

int mb_ntfs_probe(mb_fskit_io_t *io, mb_ntfs_probe_info_t *out_info) {
    pthread_once(&g_ntfs_init_once, ntfs_global_init);
    if (!io || !out_info) {
        return -EINVAL;
    }
    memset(out_info, 0, sizeof(*out_info));

    int rc = parse_boot_sector(io,
                               out_info->uuid,
                               &out_info->volume_serial,
                               &out_info->sector_size,
                               &out_info->cluster_size);
    if (rc == -ENOENT) {
        out_info->recognized = false;
        out_info->usable = false;
        return 0;
    }
    if (rc != 0) {
        return rc;
    }
    out_info->recognized = true;

    /* Mount read-only (zero writes) to verify $MFT/$Volume and inspect health. */
    ntfs_volume *vol = mount_device_with_flags(io, NTFS_MNT_RDONLY);
    if (!vol) {
        out_info->usable = false;
        return 0;
    }

    if (ntfs_version_is_supported(vol) == 0) {
        out_info->usable = true;
        out_info->sector_size = vol->sector_size;
        out_info->cluster_size = vol->cluster_size;
        if (vol->vol_name && vol->vol_name[0] != '\0') {
            snprintf(out_info->label, sizeof(out_info->label), "%s", vol->vol_name);
        }
        inspect_volume_health(vol, &out_info->health);
    } else {
        out_info->usable = false;
    }

    (void)ntfs_umount(vol, FALSE);
    return 0;
}

int mb_ntfs_open(mb_fskit_io_t *io,
                 const mb_ntfs_open_options_t *opts,
                 mb_ntfs_volume_t **out_vol,
                 mb_ntfs_health_t *out_health) {
    pthread_once(&g_ntfs_init_once, ntfs_global_init);
    if (!io || !out_vol) {
        return -EINVAL;
    }
    *out_vol = NULL;
    if (out_health) {
        memset(out_health, 0, sizeof(*out_health));
    }

    mb_ntfs_open_options_t eff;
    memset(&eff, 0, sizeof(eff));
    if (opts) {
        eff = *opts;
    } else {
        eff.read_only = true;
        eff.uid = (uint32_t)getuid();
        eff.gid = (uint32_t)getgid();
    }

    if (!eff.read_only && mb_fskit_io_is_read_only(io)) {
        return -EROFS;
    }

    uint8_t uuid[16];
    uint64_t serial = 0;
    int rc = parse_boot_sector(io, uuid, &serial, NULL, NULL);
    if (rc != 0) {
        return (rc == -ENOENT) ? -EINVAL : rc;
    }

    mb_ntfs_health_t health;
    memset(&health, 0, sizeof(health));
    ntfs_volume *vol = NULL;

    if (!eff.read_only) {
        /*
         * Pass 1 (Zero-Write Safety Gate):
         * Inspect dirty flag, hiberfil.sys, Fast Startup cache, and $LogFile
         * strictly under NTFS_MNT_RDONLY before allowing any writable mount.
         */
        ntfs_volume *probe_vol = mount_device_with_flags(io, NTFS_MNT_RDONLY);
        if (!probe_vol) {
            return err_or_default(EIO);
        }
        int ver_ok = (ntfs_version_is_supported(probe_vol) == 0);
        inspect_volume_health(probe_vol, &health);
        (void)ntfs_umount(probe_vol, FALSE);
        if (out_health) {
            *out_health = health;
        }
        if (!ver_ok) {
            return -EOPNOTSUPP;
        }
        if (!health.writable_safe) {
            return -EROFS;
        }

        /*
         * Pass 2 (Writable Mount):
         * Strictly forbid NTFS_MNT_RECOVER, NTFS_MNT_IGNORE_HIBERFILE, and
         * NTFS_MNT_MAY_RDONLY so no silent mutation or journal wipe ever occurs.
         */
        vol = mount_device_with_flags(io, NTFS_MNT_NONE);
        if (!vol) {
            int saved = errno;
            if (saved == EPERM || saved == EOPNOTSUPP || saved == EROFS) {
                return -EROFS;
            }
            return saved ? -saved : -EIO;
        }
        if (NVolReadOnly(vol) || (vol->flags & VOLUME_IS_DIRTY)) {
            (void)ntfs_umount(vol, FALSE);
            return -EROFS;
        }
    } else {
        vol = mount_device_with_flags(io, NTFS_MNT_RDONLY);
        if (!vol) {
            return err_or_default(EIO);
        }
        if (ntfs_version_is_supported(vol) != 0) {
            (void)ntfs_umount(vol, FALSE);
            return -EOPNOTSUPP;
        }
        inspect_volume_health(vol, &health);
        if (out_health) {
            *out_health = health;
        }
    }

    ntfs_create_lru_caches(vol);
    /* Hide NTFS system metafiles ($MFT, $LogFile, ...), keep hidden user files visible. */
    (void)ntfs_set_shown_files(vol, FALSE, TRUE, FALSE);
    /* Keep NVolCaseSensitive set so readdir never lowercases filenames. */
    NVolSetCaseSensitive(vol);
    (void)ntfs_volume_get_free_space(vol);

    ntfs_inode *root_ni = ntfs_inode_open(vol, FILE_root);
    if (!root_ni || !root_ni->mrec) {
        if (root_ni) (void)ntfs_inode_close(root_ni);
        (void)ntfs_umount(vol, FALSE);
        return -EIO;
    }
    uint64_t root_mref = (uint64_t)MK_MREF(FILE_root, le16_to_cpu(root_ni->mrec->sequence_number));
    (void)ntfs_inode_close(root_ni);

    mb_ntfs_volume_t *handle = (mb_ntfs_volume_t *)calloc(1, sizeof(*handle));
    if (!handle) {
        (void)ntfs_umount(vol, FALSE);
        return -ENOMEM;
    }
    if (pthread_mutex_init(&handle->lock, NULL) != 0) {
        free(handle);
        (void)ntfs_umount(vol, FALSE);
        return -ENOMEM;
    }
    handle->io = io;
    handle->vol = vol;
    handle->root_mref = root_mref;
    handle->read_only = eff.read_only || (NVolReadOnly(vol) != 0);
    handle->case_sensitive = eff.case_sensitive;
    handle->owns_io = eff.take_io_ownership;
    handle->uid = eff.uid;
    handle->gid = eff.gid;
    memcpy(handle->uuid, uuid, 16);
    handle->volume_serial = serial;
    handle->health = health;
    if (vol->vol_name && vol->vol_name[0] != '\0') {
        snprintf(handle->label, sizeof(handle->label), "%s", vol->vol_name);
    }

    *out_vol = handle;
    return 0;
}

static int sync_volume_locked(mb_ntfs_volume_t *v) {
    if (!v || !v->vol) {
        return -ENXIO;
    }
    if (v->read_only || NVolReadOnly(v->vol)) {
        return 0;
    }
    ntfs_volume *vol = v->vol;
    int err = 0;

    if (vol->vol_ni && NInoDirty(vol->vol_ni) && ntfs_inode_sync(vol->vol_ni) != 0) {
        if (!err) err = errno ? errno : EIO;
    }
    if (vol->lcnbmp_ni && NInoDirty(vol->lcnbmp_ni) && ntfs_inode_sync(vol->lcnbmp_ni) != 0) {
        if (!err) err = errno ? errno : EIO;
    }
    if (vol->mft_ni && NInoDirty(vol->mft_ni) && ntfs_inode_sync(vol->mft_ni) != 0) {
        if (!err) err = errno ? errno : EIO;
    }
    if (vol->mftmirr_ni && NInoDirty(vol->mftmirr_ni) && ntfs_inode_sync(vol->mftmirr_ni) != 0) {
        if (!err) err = errno ? errno : EIO;
    }
    if (vol->dev) {
        /* ntfs_device_sync() invokes d_ops->sync() whenever NDevDirty(dev) is set.
         * Only invoke d_ops->sync() directly when libntfs-3g did not mark the device
         * dirty (e.g., flushing an underlying write-back cache barrier) so we never
         * issue redundant back-to-back DKIOCSYNCHRONIZECACHE / F_FULLFSYNC flushes. */
        bool was_dirty = NDevDirty(vol->dev) != 0;
        if (ntfs_device_sync(vol->dev) != 0 && !err) {
            err = errno ? errno : EIO;
        }
        if (!was_dirty && vol->dev->d_ops && vol->dev->d_ops->sync &&
            vol->dev->d_ops->sync(vol->dev) != 0 && !err) {
            err = errno ? errno : EIO;
        }
    }
    return err ? -err : 0;
}

int mb_ntfs_sync(mb_ntfs_volume_t *v) {
    if (!v) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = sync_volume_locked(v);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

int mb_ntfs_close(mb_ntfs_volume_t *v) {
    if (!v) {
        return 0;
    }
    pthread_mutex_lock(&v->lock);
    int rc = 0;
    if (v->vol) {
        if (!v->read_only) {
            rc = sync_volume_locked(v);
        }
        if (ntfs_umount(v->vol, FALSE) != 0 && rc == 0) {
            rc = err_or_default(EIO);
        }
        v->vol = NULL;
    }
    mb_fskit_io_t *io = v->owns_io ? v->io : NULL;
    v->io = NULL;
    pthread_mutex_unlock(&v->lock);
    pthread_mutex_destroy(&v->lock);
    free(v);
    if (io) {
        mb_fskit_io_destroy(io);
    }
    return rc;
}

bool mb_ntfs_is_read_only(const mb_ntfs_volume_t *v) {
    return v ? v->read_only : true;
}

bool mb_ntfs_is_case_sensitive(const mb_ntfs_volume_t *v) {
    return v ? v->case_sensitive : false;
}

const char *mb_ntfs_label(const mb_ntfs_volume_t *v) {
    return v ? v->label : "";
}

void mb_ntfs_uuid(const mb_ntfs_volume_t *v, uint8_t out_uuid[16]) {
    if (!out_uuid) return;
    if (v) {
        memcpy(out_uuid, v->uuid, 16);
    } else {
        memset(out_uuid, 0, 16);
    }
}

void mb_ntfs_health(const mb_ntfs_volume_t *v, mb_ntfs_health_t *out_health) {
    if (!out_health) return;
    if (v) {
        *out_health = v->health;
    } else {
        memset(out_health, 0, sizeof(*out_health));
    }
}

uint64_t mb_ntfs_root_mref(const mb_ntfs_volume_t *v) {
    return v ? v->root_mref : MB_NTFS_ROOT_INO;
}

static uint64_t sat_add_u64(uint64_t a, uint64_t b) {
    return (a > UINT64_MAX - b) ? UINT64_MAX : (a + b);
}

static uint64_t sat_mul_u64(uint64_t a, uint64_t b) {
    if (a == 0ULL || b == 0ULL) return 0ULL;
    return (a > UINT64_MAX / b) ? UINT64_MAX : (a * b);
}

static uint64_t sat_shl_u64(uint64_t v, unsigned shift) {
    if (v == 0ULL) return 0ULL;
    if (shift >= 64U || v > (UINT64_MAX >> shift)) return UINT64_MAX;
    return v << shift;
}

int mb_ntfs_statfs(mb_ntfs_volume_t *v, mb_ntfs_statfs_t *out) {
    if (!v || !out) {
        return -EINVAL;
    }
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    ntfs_volume *vol = v->vol;
    /* NTFS-3G maintains these counters on allocation and release while we
     * own the volume. Re-reading the entire cluster and MFT bitmaps on each
     * Finder FSSTAT would block the single RPC worker on large drives.
     * Retry the initial scan if opening the volume could not complete it. */
    if (!NVolFreeSpaceKnown(vol) && ntfs_volume_get_free_space(vol) != 0) {
        int rc = err_or_default(EIO);
        pthread_mutex_unlock(&v->lock);
        return rc;
    }

    uint32_t bsize = vol->cluster_size;
    if (bsize == 0U) {
        pthread_mutex_unlock(&v->lock);
        return -EIO;
    }
    uint32_t iosize = (bsize >= 65536U) ? bsize : (((65536U - 1U) / bsize) + 1U) * bsize;
    uint64_t total_blocks = (vol->nr_clusters > 0) ? (uint64_t)vol->nr_clusters : 0ULL;
    uint64_t free_blocks = (vol->free_clusters > 0) ? (uint64_t)vol->free_clusters : 0ULL;
    if (free_blocks > total_blocks) {
        free_blocks = total_blocks;
    }
    uint64_t used_blocks = total_blocks - free_blocks;

    uint64_t free_for_inodes = free_blocks;
    int delta_bits = (int)vol->cluster_size_bits - (int)vol->mft_record_size_bits;
    if (delta_bits >= 0) {
        free_for_inodes = sat_shl_u64(free_for_inodes, (unsigned)delta_bits);
    } else {
        unsigned rshift = (unsigned)(-delta_bits);
        free_for_inodes = (rshift >= 64U) ? 0ULL : (free_for_inodes >> rshift);
    }
    uint64_t existing_mft_slots = (vol->mftbmp_na && vol->mftbmp_na->allocated_size > 0)
                                      ? sat_shl_u64((uint64_t)vol->mftbmp_na->allocated_size, 3U)
                                      : 0ULL;
    uint64_t free_mft = (vol->free_mft_records > 0) ? (uint64_t)vol->free_mft_records : 0ULL;
    uint64_t total_files = sat_add_u64(existing_mft_slots, free_for_inodes);
    uint64_t free_files = sat_add_u64(free_for_inodes, free_mft);
    if (free_files > total_files) {
        free_files = total_files;
    }

    out->block_size   = bsize;
    out->io_size      = iosize;
    out->total_blocks = total_blocks;
    out->free_blocks  = free_blocks;
    out->avail_blocks = free_blocks;
    out->used_blocks  = used_blocks;
    out->total_bytes  = sat_mul_u64(total_blocks, (uint64_t)bsize);
    out->free_bytes   = sat_mul_u64(free_blocks, (uint64_t)bsize);
    out->avail_bytes  = out->free_bytes;
    out->used_bytes   = sat_mul_u64(used_blocks, (uint64_t)bsize);
    out->total_files  = total_files;
    out->free_files   = free_files;

    pthread_mutex_unlock(&v->lock);
    return 0;
}

/* ==================== Internal Inode / Lookup Helpers ==================== */

static uint64_t inode_mft_ref(const ntfs_inode *ni) {
    uint16_t seq = (ni && ni->mrec) ? le16_to_cpu(ni->mrec->sequence_number) : 0U;
    return (uint64_t)MK_MREF(ni->mft_no, seq);
}

/*
 * Open an NTFS inode by full 64-bit MFT_REF and verify both MFT_RECORD_IN_USE
 * and exact 16-bit sequence_number match. Returns -ESTALE if the record was
 * deleted or its MFT slot was reused by a new file/directory.
 */
static int mb_open_inode_verified(mb_ntfs_volume_t *v,
                                  uint64_t mft_ref,
                                  ntfs_inode **out_ni) {
    if (!v || !v->vol || !out_ni) {
        return -EINVAL;
    }
    *out_ni = NULL;
    uint64_t ino = MREF(mft_ref);
    uint16_t want_seq = MSEQNO(mft_ref);
    if (ino == FILE_root && want_seq == 0U) {
        want_seq = MSEQNO(v->root_mref);
    }
    ntfs_inode *ni = ntfs_inode_open(v->vol, ino);
    if (!ni) {
        int err = errno ? errno : ENOENT;
        if (err == ENOENT && want_seq != 0U) {
            return -ESTALE;
        }
        return -err;
    }
    if (!ni->mrec || !(ni->mrec->flags & MFT_RECORD_IN_USE)) {
        (void)ntfs_inode_close(ni);
        return -ESTALE;
    }
    uint16_t actual_seq = le16_to_cpu(ni->mrec->sequence_number);
    if (actual_seq != want_seq) {
        (void)ntfs_inode_close(ni);
        return -ESTALE;
    }
    *out_ni = ni;
    return 0;
}

static uint64_t find_parent_mref_and_links(mb_ntfs_volume_t *v, ntfs_inode *ni, uint32_t *out_non_dos_links) {
    uint64_t parent_mref = (ni->mft_no == FILE_root) ? v->root_mref : 0ULL;
    uint32_t non_dos = 0;

    ntfs_attr_search_ctx *ctx = ntfs_attr_get_search_ctx(ni, NULL);
    if (ctx) {
        while (ntfs_attr_lookup(AT_FILE_NAME, AT_UNNAMED, 0, CASE_SENSITIVE, 0, NULL, 0, ctx) == 0) {
            if (ctx->attr->non_resident) {
                continue;
            }
            uint32_t attr_len = le32_to_cpu(ctx->attr->length);
            uint16_t val_off = le16_to_cpu(ctx->attr->value_offset);
            uint32_t val_len = le32_to_cpu(ctx->attr->value_length);
            if (val_off > attr_len || val_len > attr_len - val_off || val_len < sizeof(FILE_NAME_ATTR)) {
                continue;
            }
            FILE_NAME_ATTR *fn = (FILE_NAME_ATTR *)((u8 *)ctx->attr + val_off);
            if (fn->file_name_length == 0 ||
                sizeof(FILE_NAME_ATTR) + (size_t)fn->file_name_length * sizeof(ntfschar) > val_len) {
                continue;
            }
            uint64_t fn_parent = le64_to_cpu(fn->parent_directory);
            if (parent_mref == 0ULL && MREF(fn_parent) != 0ULL) {
                parent_mref = fn_parent;
            }
            if (fn->file_name_type != FILE_NAME_DOS) {
                non_dos++;
                if (ni->mft_no != FILE_root && MREF(fn_parent) != 0ULL) {
                    parent_mref = fn_parent;
                }
            }
        }
        ntfs_attr_put_search_ctx(ctx);
    }
    if (out_non_dos_links) {
        *out_non_dos_links = non_dos;
    }
    return MREF(parent_mref) ? parent_mref : v->root_mref;
}

static bool is_reparse_symlink(ntfs_inode *ni, size_t *out_target_len) {
    if (!ni || !(ni->flags & FILE_ATTR_REPARSE_POINT)) {
        return false;
    }
    char *target = ntfs_make_symlink(ni, NULL);
    if (!target) {
        return false;
    }
    if (out_target_len) {
        *out_target_len = strlen(target);
    }
    free(target);
    return true;
}

static int read_interix_symlink(ntfs_inode *ni, char *buf, size_t buf_size, size_t *out_len) {
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        return err_or_default(EINVAL);
    }
    const s64 hdr_size = (s64)offsetof(INTX_FILE, target);
    if (na->data_size <= hdr_size ||
        ((na->data_size - hdr_size) % (s64)sizeof(ntfschar)) != 0 ||
        (uint64_t)na->data_size > (uint64_t)hdr_size + sizeof(ntfschar) * PATH_MAX) {
        ntfs_attr_close(na);
        return -EINVAL;
    }
    INTX_FILE *intx = (INTX_FILE *)malloc((size_t)na->data_size);
    if (!intx) {
        ntfs_attr_close(na);
        return -ENOMEM;
    }
    s64 got = ntfs_attr_pread(na, 0, na->data_size, intx);
    s64 data_size = na->data_size;
    ntfs_attr_close(na);
    if (got != data_size) {
        free(intx);
        return err_or_default(EIO);
    }
    if (intx->magic != INTX_SYMBOLIC_LINK) {
        free(intx);
        return -EINVAL;
    }
    int ulen = (int)((size_t)(data_size - hdr_size) / sizeof(ntfschar));
    if (ulen <= 0) {
        free(intx);
        return -EINVAL;
    }
    char *utf8 = NULL;
    int mbs_len = ntfs_ucstombs(intx->target, ulen, &utf8, 0);
    free(intx);
    if (mbs_len < 0 || !utf8) {
        free(utf8);
        return err_or_default(EILSEQ);
    }
    if (out_len) {
        *out_len = (size_t)mbs_len;
    }
    if (buf && buf_size > 0) {
        if ((size_t)mbs_len >= buf_size) {
            free(utf8);
            return -ENAMETOOLONG;
        }
        memcpy(buf, utf8, (size_t)mbs_len + 1U);
    }
    free(utf8);
    return 0;
}

static int fill_attr_from_inode(mb_ntfs_volume_t *v, ntfs_inode *ni, mb_ntfs_attr_t *out) {
    memset(out, 0, sizeof(*out));
    out->ino = ni->mft_no;
    out->mft_ref = inode_mft_ref(ni);
    uint32_t non_dos_links = 0;
    out->parent_mft_ref = find_parent_mref_and_links(v, ni, &non_dos_links);
    out->parent_ino = MREF(out->parent_mft_ref);
    uint32_t raw_links = (uint32_t)le16_to_cpu(ni->mrec->link_count);
    out->link_count = non_dos_links ? non_dos_links : (raw_links ? raw_links : 1U);

    size_t reparse_sym_len = 0;
    if (is_reparse_symlink(ni, &reparse_sym_len)) {
        out->type = MB_NTFS_TYPE_SYMLINK;
        out->data_size = (uint64_t)reparse_sym_len;
        out->alloc_size = (ni->allocated_size > 0) ? (uint64_t)ni->allocated_size : 0ULL;
        out->mode = v->read_only ? 0555U : 0777U;
    } else if (ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) {
        out->type = MB_NTFS_TYPE_DIR;
        if (!test_nino_flag(ni, KnownSize)) {
            ntfs_attr *ia = ntfs_attr_open(ni, AT_INDEX_ALLOCATION, NTFS_INDEX_I30, 4);
            if (ia) {
                ni->data_size = ia->data_size;
                ni->allocated_size = ia->allocated_size;
                set_nino_flag(ni, KnownSize);
                ntfs_attr_close(ia);
            }
        }
        out->data_size = (ni->data_size > 0) ? (uint64_t)ni->data_size : 0ULL;
        out->alloc_size = (ni->allocated_size > 0) ? (uint64_t)ni->allocated_size : 0ULL;
        out->mode = v->read_only ? 0555U : 0755U;
    } else {
        out->type = MB_NTFS_TYPE_FILE;
        out->data_size = (ni->data_size > 0) ? (uint64_t)ni->data_size : 0ULL;
        out->alloc_size = (ni->allocated_size > 0) ? (uint64_t)ni->allocated_size : 0ULL;
        out->mode = v->read_only ? 0444U : 0644U;

        if (ni->flags & FILE_ATTR_SYSTEM) {
            size_t sym_len = 0;
            if (read_interix_symlink(ni, NULL, 0, &sym_len) == 0) {
                out->type = MB_NTFS_TYPE_SYMLINK;
                out->data_size = (uint64_t)sym_len;
                out->mode = v->read_only ? 0555U : 0777U;
            }
        }
    }

    out->uid = v->uid;
    out->gid = v->gid;
    if (ni->flags & FILE_ATTR_HIDDEN) {
        out->bsd_flags |= UF_HIDDEN;
    }
    out->birthtime = ntfs2timespec(ni->creation_time);
    out->mtime     = ntfs2timespec(ni->last_data_change_time);
    out->ctime     = ntfs2timespec(ni->last_mft_change_time);
    out->atime     = ntfs2timespec(ni->last_access_time);
    return 0;
}

static u64 lookup_mref_in_dir_ni(mb_ntfs_volume_t *v,
                                 ntfs_inode *dir_ni,
                                 const ntfschar *uname,
                                 int uname_len) {
    ntfs_volume *vol = v->vol;
    NVolSetCaseSensitive(vol);
    u64 mref = ntfs_inode_lookup_by_name(dir_ni, uname, uname_len);
    if (mref == (u64)-1 && errno == ENOENT && !v->case_sensitive) {
        NVolClearCaseSensitive(vol);
        mref = ntfs_inode_lookup_by_name(dir_ni, uname, uname_len);
        NVolSetCaseSensitive(vol);
    }
    return mref;
}

/*
 * Find the exact stored UTF-16 filename in `ni` belonging to `dir_ino`
 * that matches `query_uname`. Never accepts non-matching (!icase) names.
 * Prefers exact non-DOS (3), icase non-DOS (2), exact DOS (1), icase DOS (0).
 */
static int extract_stored_name(mb_ntfs_volume_t *v,
                               ntfs_inode *ni,
                               uint64_t dir_ino,
                               const ntfschar *query_uname,
                               int query_len,
                               ntfschar **out_uname,
                               int *out_ulen,
                               char *out_utf8,
                               size_t out_utf8_size) {
    ntfs_attr_search_ctx *ctx = ntfs_attr_get_search_ctx(ni, NULL);
    if (!ctx) {
        return err_or_default(ENOMEM);
    }

    ntfschar *best = NULL;
    int best_len = 0;
    int best_rank = -1; /* 3 = exact non-DOS, 2 = icase non-DOS, 1 = exact DOS, 0 = icase DOS */

    while (ntfs_attr_lookup(AT_FILE_NAME, AT_UNNAMED, 0, CASE_SENSITIVE, 0, NULL, 0, ctx) == 0) {
        if (ctx->attr->non_resident) {
            continue;
        }
        uint32_t attr_len = le32_to_cpu(ctx->attr->length);
        uint16_t val_off = le16_to_cpu(ctx->attr->value_offset);
        uint32_t val_len = le32_to_cpu(ctx->attr->value_length);
        if (val_off > attr_len || val_len > attr_len - val_off || val_len < sizeof(FILE_NAME_ATTR)) {
            continue;
        }
        FILE_NAME_ATTR *fn = (FILE_NAME_ATTR *)((u8 *)ctx->attr + val_off);
        if (fn->file_name_length == 0 ||
            sizeof(FILE_NAME_ATTR) + (size_t)fn->file_name_length * sizeof(ntfschar) > val_len) {
            continue;
        }
        if (MREF_LE(fn->parent_directory) != dir_ino) {
            continue;
        }
        bool is_dos = (fn->file_name_type == FILE_NAME_DOS);
        bool exact = ntfs_names_are_equal(fn->file_name, fn->file_name_length,
                                          query_uname, (size_t)query_len,
                                          CASE_SENSITIVE,
                                          v->vol->upcase, v->vol->upcase_len);
        bool icase = exact || ntfs_names_are_equal(fn->file_name, fn->file_name_length,
                                                   query_uname, (size_t)query_len,
                                                   IGNORE_CASE,
                                                   v->vol->upcase, v->vol->upcase_len);
        int rank = -1;
        if (exact && !is_dos) rank = 3;
        else if (icase && !is_dos) rank = 2;
        else if (exact && is_dos) rank = 1;
        else if (icase && is_dos) rank = 0;

        if (rank > best_rank) {
            ntfschar *copy = (ntfschar *)malloc((size_t)fn->file_name_length * sizeof(ntfschar));
            if (!copy) {
                free(best);
                ntfs_attr_put_search_ctx(ctx);
                return -ENOMEM;
            }
            memcpy(copy, fn->file_name, (size_t)fn->file_name_length * sizeof(ntfschar));
            free(best);
            best = copy;
            best_len = (int)fn->file_name_length;
            best_rank = rank;
            if (best_rank == 3) {
                break;
            }
        }
    }
    ntfs_attr_put_search_ctx(ctx);

    if (!best) {
        return -ENOENT;
    }

    if (out_utf8 && out_utf8_size > 0) {
        char *mbs = NULL;
        int mbs_len = ntfs_ucstombs(best, best_len, &mbs, 0);
        if (mbs_len < 0 || !mbs) {
            free(mbs);
            free(best);
            return err_or_default(EILSEQ);
        }
        if ((size_t)mbs_len >= out_utf8_size) {
            free(mbs);
            free(best);
            return -ENAMETOOLONG;
        }
        memcpy(out_utf8, mbs, (size_t)mbs_len + 1U);
        free(mbs);
    }

    if (out_uname && out_ulen) {
        *out_uname = best;
        *out_ulen = best_len;
    } else {
        free(best);
    }
    return 0;
}

static int apply_setattr_on_inode(ntfs_inode *ni,
                                  const mb_ntfs_setattr_req_t *req,
                                  uint32_t *out_consumed) {
    uint32_t consumed = 0;
    bool is_reparse_sym = is_reparse_symlink(ni, NULL);
    bool is_dir = ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0) && !is_reparse_sym;
    bool is_symlink = is_reparse_sym;
    if (!is_dir && !is_symlink && (ni->flags & FILE_ATTR_SYSTEM)) {
        size_t dummy = 0;
        if (read_interix_symlink(ni, NULL, 0, &dummy) == 0) {
            is_symlink = true;
        }
    }

    bool touched = false;
    bool mtime_explicit = (req->valid_mask & MB_NTFS_SETATTR_MTIME) != 0;
    bool ctime_explicit = (req->valid_mask & MB_NTFS_SETATTR_CTIME) != 0;

    if (req->valid_mask & MB_NTFS_SETATTR_SIZE) {
        if (!is_dir && !is_symlink) {
            if (ni->flags & FILE_ATTR_REPARSE_POINT) {
                return -EOPNOTSUPP;
            }
            if (req->size > (uint64_t)INT64_MAX) {
                return -EFBIG;
            }
            ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
            if (!na) {
                return err_or_default(EIO);
            }
            s64 new_size = (s64)req->size;
            s64 old_size = na->data_size;
            int trc = 0;
            if ((na->data_flags & ATTR_COMPRESSION_MASK) && new_size > na->initialized_size) {
                char zero = 0;
                if (ntfs_attr_pwrite(na, new_size - 1, 1, &zero) <= 0) {
                    trc = err_or_default(EIO);
                }
            } else {
                if (ntfs_attr_truncate(na, new_size) != 0) {
                    trc = err_or_default(EIO);
                }
            }
            /* Always flush/close compressed write context even after a partial write error. */
            if (na->data_flags & ATTR_COMPRESSION_MASK) {
                if (ntfs_attr_pclose(na) != 0 && trc == 0) {
                    trc = err_or_default(EIO);
                }
            }
            if (trc == 0 || na->data_size != old_size) {
                ni->data_size = na->data_size;
                ni->allocated_size = (NAttrCompressed(na) || NAttrSparse(na))
                                         ? na->compressed_size
                                         : na->allocated_size;
                if (trc != 0) {
                    NInoFileNameSetDirty(ni);
                    ntfs_inode_mark_dirty(ni);
                }
            }
            if (trc == 0) {
                if (old_size != new_size) {
                    ni->flags |= FILE_ATTR_ARCHIVE;
                }
                if (!mtime_explicit) {
                    ni->last_data_change_time = ntfs_current_time();
                }
                consumed |= MB_NTFS_SETATTR_SIZE;
                touched = true;
            }
            ntfs_attr_close(na);
            if (trc != 0) {
                return trc;
            }
        } else {
            /* Per FSKit spec, ignore size changes on directories and symlinks without error. */
            consumed |= MB_NTFS_SETATTR_SIZE;
        }
    }

    if (req->valid_mask & MB_NTFS_SETATTR_BIRTHTIME) {
        ni->creation_time = timespec2ntfs(req->birthtime);
        consumed |= MB_NTFS_SETATTR_BIRTHTIME;
        touched = true;
    }
    if (req->valid_mask & MB_NTFS_SETATTR_MTIME) {
        ni->last_data_change_time = timespec2ntfs(req->mtime);
        consumed |= MB_NTFS_SETATTR_MTIME;
        touched = true;
    }
    if (req->valid_mask & MB_NTFS_SETATTR_ATIME) {
        ni->last_access_time = timespec2ntfs(req->atime);
        consumed |= MB_NTFS_SETATTR_ATIME;
        touched = true;
    }
    if (req->valid_mask & MB_NTFS_SETATTR_CTIME) {
        ni->last_mft_change_time = timespec2ntfs(req->ctime);
        consumed |= MB_NTFS_SETATTR_CTIME;
        touched = true;
    }
    if (req->valid_mask & MB_NTFS_SETATTR_FLAGS) {
        if (req->bsd_flags & UF_HIDDEN) {
            ni->flags |= FILE_ATTR_HIDDEN;
        } else {
            ni->flags &= ~FILE_ATTR_HIDDEN;
        }
        consumed |= MB_NTFS_SETATTR_FLAGS;
        touched = true;
    }

    if (touched) {
        if (!ctime_explicit) {
            ni->last_mft_change_time = ntfs_current_time();
        }
        NInoFileNameSetDirty(ni);
        ntfs_inode_mark_dirty(ni);
    }

    if (out_consumed) {
        *out_consumed = consumed;
    }
    return 0;
}

/* ==================== Public Filesystem Operations ==================== */

static int getattr_locked(mb_ntfs_volume_t *v, uint64_t mft_ref, mb_ntfs_attr_t *out_attr) {
    if (!v || !v->vol || !out_attr) {
        return -ENXIO;
    }
    if (!is_valid_user_ino(MREF(mft_ref))) {
        return -ENOENT;
    }
    ntfs_inode *ni = NULL;
    int rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (rc != 0) {
        return rc;
    }
    rc = fill_attr_from_inode(v, ni, out_attr);
    if (ntfs_inode_close(ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    return rc;
}

int mb_ntfs_getattr(mb_ntfs_volume_t *v, uint64_t mft_ref, mb_ntfs_attr_t *out_attr) {
    if (!v || !out_attr) {
        return -EINVAL;
    }
    if (!is_valid_user_ino(MREF(mft_ref))) {
        return -ENOENT;
    }
    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    int rc = getattr_locked(v, mft_ref, out_attr);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

int mb_ntfs_setattr(mb_ntfs_volume_t *v,
                    uint64_t mft_ref,
                    const mb_ntfs_setattr_req_t *req,
                    uint32_t *out_consumed_mask,
                    mb_ntfs_attr_t *out_attr) {
    if (!v || !req) {
        return -EINVAL;
    }
    if (out_consumed_mask) {
        *out_consumed_mask = 0;
    }
    if (!is_valid_user_ino(MREF(mft_ref))) {
        return -EPERM;
    }
    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    if (v->read_only) {
        pthread_mutex_unlock(&v->lock);
        return -EROFS;
    }

    ntfs_inode *ni = NULL;
    int rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }
    rc = apply_setattr_on_inode(ni, req, out_consumed_mask);
    if (rc == 0 && out_attr) {
        rc = fill_attr_from_inode(v, ni, out_attr);
    }
    if (ntfs_inode_close(ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    pthread_mutex_unlock(&v->lock);
    return rc;
}

static int lookup_locked(mb_ntfs_volume_t *v,
                         uint64_t dir_mref,
                         const char *name,
                         mb_ntfs_lookup_result_t *out_res) {
    if (!v->vol) {
        return -ENXIO;
    }
    uint64_t dir_ino = MREF(dir_mref);
    if (!is_valid_user_ino(dir_ino) || !name || name[0] == '\0') {
        return -EINVAL;
    }
    if (strcmp(name, ".") == 0) {
        ntfs_inode *dir_ni = NULL;
        int rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
        if (rc != 0) return rc;
        if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
            (void)ntfs_inode_close(dir_ni);
            return -ENOTDIR;
        }
        memset(out_res, 0, sizeof(*out_res));
        out_res->ino = dir_ni->mft_no;
        out_res->mref = inode_mft_ref(dir_ni);
        out_res->mft_ref = out_res->mref;
        (void)ntfs_inode_close(dir_ni);
        snprintf(out_res->real_name, sizeof(out_res->real_name), ".");
        return 0;
    }
    if (strcmp(name, "..") == 0) {
        ntfs_inode *dir_ni = NULL;
        int rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
        if (rc != 0) return rc;
        if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
            (void)ntfs_inode_close(dir_ni);
            return -ENOTDIR;
        }
        uint64_t parent_mref = find_parent_mref_and_links(v, dir_ni, NULL);
        (void)ntfs_inode_close(dir_ni);
        memset(out_res, 0, sizeof(*out_res));
        out_res->ino = MREF(parent_mref);
        out_res->mref = parent_mref;
        out_res->mft_ref = parent_mref;
        snprintf(out_res->real_name, sizeof(out_res->real_name), "..");
        return 0;
    }
    if (!is_valid_component_name(name)) {
        return -EINVAL;
    }

    ntfschar *uname = NULL;
    int uname_len = ntfs_mbstoucs(name, &uname);
    if (uname_len < 0 || !uname) {
        free(uname);
        return err_or_default(EILSEQ);
    }
    if (uname_len == 0 || uname_len > NTFS_MAX_NAME_LEN) {
        free(uname);
        return -ENAMETOOLONG;
    }

    ntfs_inode *dir_ni = NULL;
    int rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
    if (rc != 0) {
        free(uname);
        return rc;
    }
    if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
        (void)ntfs_inode_close(dir_ni);
        free(uname);
        return -ENOTDIR;
    }

    u64 mref = lookup_mref_in_dir_ni(v, dir_ni, uname, uname_len);
    int lookup_err = errno;
    (void)ntfs_inode_close(dir_ni);

    if (mref == (u64)-1) {
        free(uname);
        return lookup_err ? -lookup_err : -ENOENT;
    }

    uint64_t found_ino = MREF(mref);
    if (!is_valid_user_ino(found_ino)) {
        free(uname);
        return -ENOENT;
    }

    ntfs_inode *child_ni = NULL;
    rc = mb_open_inode_verified(v, mref, &child_ni);
    if (rc != 0) {
        free(uname);
        return rc;
    }

    memset(out_res, 0, sizeof(*out_res));
    out_res->ino = child_ni->mft_no;
    out_res->mref = inode_mft_ref(child_ni);
    out_res->mft_ref = out_res->mref;
    rc = extract_stored_name(v, child_ni, dir_ino, uname, uname_len,
                             NULL, NULL,
                             out_res->real_name, sizeof(out_res->real_name));
    (void)ntfs_inode_close(child_ni);
    free(uname);
    if (rc != 0) {
        /* Fallback to query name if attribute scan missed it. */
        if (rc == -ENOENT) {
            snprintf(out_res->real_name, sizeof(out_res->real_name), "%s", name);
            rc = 0;
        }
    }
    return rc;
}

int mb_ntfs_lookup(mb_ntfs_volume_t *v,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_lookup_result_t *out_res) {
    if (!v || !name || !out_res) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = lookup_locked(v, dir_mref, name, out_res);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

#define MB_NTFS_READDIR_BATCH_ATTRS  128U
#define MB_NTFS_READDIR_BATCH_PLAIN  512U

typedef struct readdir_ctx {
    mb_ntfs_dirent_t *entries;
    size_t count;
    size_t cap;
    size_t batch_limit;
    uint64_t dir_mref;
    uint64_t parent_mref;
    uint64_t start_cookie;
    uint64_t visible_idx;
    bool include_dots;
    bool batch_full;
    int err;
} readdir_ctx_t;

static int readdir_filldir(void *dirent,
                           const ntfschar *name,
                           const int name_len,
                           const int name_type,
                           const s64 pos,
                           const MFT_REF mref,
                           const unsigned dt_type) {
    (void)pos;
    readdir_ctx_t *rcx = (readdir_ctx_t *)dirent;
    if (name_type == FILE_NAME_DOS) {
        return 0;
    }

    bool is_self = (name_len == 1 && name[0] == const_cpu_to_le16('.'));
    bool is_parent = (name_len == 2 && name[0] == const_cpu_to_le16('.') && name[1] == const_cpu_to_le16('.'));
    bool is_dot = is_self || is_parent;
    if (is_dot && !rcx->include_dots) {
        return 0;
    }

    uint64_t eff_mref = is_self ? rcx->dir_mref : (is_parent ? rcx->parent_mref : (uint64_t)mref);
    uint64_t ino = MREF(eff_mref);
    if (!is_dot && !is_valid_user_ino(ino)) {
        return 0;
    }

    if (rcx->visible_idx < rcx->start_cookie) {
        rcx->visible_idx++;
        return 0;
    }

    if (rcx->count >= rcx->batch_limit) {
        rcx->batch_full = true;
        return -1;
    }

    uint64_t current_idx = rcx->visible_idx++;

    char *utf8 = NULL;
    int utf8_len = ntfs_ucstombs(name, name_len, &utf8, 0);
    if (utf8_len <= 0 || !utf8) {
        free(utf8);
        /* Skip an empty or undecodable entry rather than aborting the whole directory. */
        return 0;
    }
    if ((size_t)utf8_len >= MB_NTFS_MAX_NAME_UTF8 ||
        strlen(utf8) != (size_t)utf8_len ||
        strchr(utf8, '/') != NULL) {
        free(utf8);
        return 0;
    }

    if (rcx->count == rcx->cap) {
        size_t new_cap = rcx->cap ? (rcx->cap * 2U) : 64U;
        if (new_cap > rcx->batch_limit) {
            new_cap = rcx->batch_limit;
        }
        if (new_cap <= rcx->cap || new_cap > SIZE_MAX / sizeof(*rcx->entries)) {
            free(utf8);
            rcx->err = -ENOMEM;
            return -1;
        }
        mb_ntfs_dirent_t *grown = (mb_ntfs_dirent_t *)realloc(rcx->entries, new_cap * sizeof(*rcx->entries));
        if (!grown) {
            free(utf8);
            rcx->err = -ENOMEM;
            return -1;
        }
        rcx->entries = grown;
        rcx->cap = new_cap;
    }

    mb_ntfs_dirent_t *entry = &rcx->entries[rcx->count++];
    memset(entry, 0, sizeof(*entry));
    entry->ino = ino;
    entry->mref = eff_mref;
    entry->mft_ref = eff_mref;
    entry->next_cookie = current_idx + 1ULL;
    switch (dt_type) {
        case NTFS_DT_DIR:
            entry->type = MB_NTFS_TYPE_DIR;
            break;
        case NTFS_DT_LNK:
        case NTFS_DT_REPARSE:
            entry->type = MB_NTFS_TYPE_SYMLINK;
            break;
        default:
            entry->type = MB_NTFS_TYPE_FILE;
            break;
    }
    memcpy(entry->name, utf8, (size_t)utf8_len + 1U);
    free(utf8);
    return 0;
}

int mb_ntfs_readdir(mb_ntfs_volume_t *v,
                    uint64_t dir_mref,
                    uint64_t start_cookie,
                    bool include_dots,
                    bool want_attrs,
                    mb_ntfs_readdir_cb cb,
                    void *cb_ctx) {
    if (!v || !cb) {
        return -EINVAL;
    }
    if (!is_valid_user_ino(MREF(dir_mref)) || start_cookie > (uint64_t)INT64_MAX) {
        return -EINVAL;
    }

    uint64_t cur_cookie = start_cookie;
    const size_t batch_limit = want_attrs ? MB_NTFS_READDIR_BATCH_ATTRS : MB_NTFS_READDIR_BATCH_PLAIN;

    for (;;) {
        pthread_mutex_lock(&v->lock);
        if (!v->vol) {
            pthread_mutex_unlock(&v->lock);
            return -ENXIO;
        }

        ntfs_inode *dir_ni = NULL;
        int open_rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
        if (open_rc != 0) {
            pthread_mutex_unlock(&v->lock);
            return open_rc;
        }
        if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
            (void)ntfs_inode_close(dir_ni);
            pthread_mutex_unlock(&v->lock);
            return -ENOTDIR;
        }

        /*
         * Always begin ntfs_readdir() at pos=0 (with dots) or pos=2 (without dots)
         * and skip by entry index. Upstream libntfs-3g's ntfs_readdir() resets
         * bmp_buf_pos=0 instead of (bmp_pos & 7) when resuming mid-INDEX_ALLOCATION,
         * which causes false EIO on multi-block directories.
         */
        s64 pos = include_dots ? 0 : 2;
        uint64_t dir_mref_resolved = inode_mft_ref(dir_ni);
        uint64_t dir_ino_resolved = dir_ni->mft_no;

        readdir_ctx_t rcx;
        memset(&rcx, 0, sizeof(rcx));
        rcx.batch_limit = batch_limit;
        rcx.dir_mref = dir_mref_resolved;
        rcx.parent_mref = find_parent_mref_and_links(v, dir_ni, NULL);
        rcx.start_cookie = cur_cookie;
        rcx.visible_idx = 0;
        rcx.include_dots = include_dots;

        NVolSetCaseSensitive(v->vol);
        int r = ntfs_readdir(dir_ni, &pos, &rcx, readdir_filldir);
        int saved_errno = errno;

        mb_ntfs_attr_t dir_attr;
        bool have_dir_attr = false;
        if (want_attrs && rcx.err == 0 && (r == 0 || rcx.batch_full)) {
            have_dir_attr = (fill_attr_from_inode(v, dir_ni, &dir_attr) == 0);
        }

        /* Close dir_ni BEFORE calling getattr_locked so we never open dir_ni twice. */
        (void)ntfs_inode_close(dir_ni);
        dir_ni = NULL;

        if (want_attrs && rcx.err == 0 && (r == 0 || rcx.batch_full)) {
            for (size_t i = 0; i < rcx.count; i++) {
                mb_ntfs_dirent_t *ent = &rcx.entries[i];
                if (ent->ino == dir_ino_resolved && ent->mft_ref == dir_mref_resolved && have_dir_attr) {
                    ent->attr = dir_attr;
                    ent->has_attr = true;
                    ent->type = dir_attr.type;
                } else if (getattr_locked(v, ent->mft_ref, &ent->attr) == 0) {
                    ent->has_attr = true;
                    ent->type = ent->attr.type;
                } else {
                    ent->has_attr = false;
                }
            }
        }

        /* Unlock BEFORE invoking user callback so re-entrant calls can never self-deadlock. */
        pthread_mutex_unlock(&v->lock);

        if (rcx.err != 0) {
            free(rcx.entries);
            return rcx.err;
        }
        if (r != 0 && !rcx.batch_full) {
            free(rcx.entries);
            return saved_errno ? -saved_errno : -EIO;
        }

        int cb_rc = 0;
        for (size_t i = 0; i < rcx.count; i++) {
            cb_rc = cb(cb_ctx, &rcx.entries[i]);
            if (cb_rc != 0) {
                break;
            }
        }
        uint64_t next_batch_cookie = (rcx.count > 0) ? rcx.entries[rcx.count - 1].next_cookie : cur_cookie;
        bool more = rcx.batch_full && rcx.count > 0 && next_batch_cookie > cur_cookie;
        free(rcx.entries);

        if (cb_rc > 0) {
            return 0;
        }
        if (cb_rc < 0) {
            return cb_rc;
        }
        if (!more) {
            return 0;
        }
        cur_cookie = next_batch_cookie;
    }
}

int mb_ntfs_read(mb_ntfs_volume_t *v,
                 uint64_t mft_ref,
                 uint64_t offset,
                 void *buf,
                 size_t length,
                 size_t *out_read) {
    if (!v || !out_read || (!buf && length > 0) || offset > (uint64_t)INT64_MAX) {
        return -EINVAL;
    }
    *out_read = 0;
    uint64_t ino = MREF(mft_ref);
    if (ino < FILE_first_user) {
        return (ino == FILE_root) ? -EISDIR : -ENOENT;
    }

    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    ntfs_inode *ni = NULL;
    int rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }
    if ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) && !is_reparse_symlink(ni, NULL)) {
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return -EISDIR;
    }
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        rc = err_or_default(EIO);
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return rc;
    }

    size_t total = 0;
    if (length > 0 && na->data_size > 0 && (s64)offset < na->data_size) {
        uint64_t avail = (uint64_t)(na->data_size - (s64)offset);
        size_t to_read = ((uint64_t)length > avail) ? (size_t)avail : length;
        uint8_t *dst = (uint8_t *)buf;
        while (total < to_read) {
            s64 got = ntfs_attr_pread(na, (s64)(offset + (uint64_t)total),
                                      (s64)(to_read - total), dst + total);
            if (got < 0) {
                rc = err_or_default(EIO);
                break;
            }
            if (got == 0) {
                break;
            }
            total += (size_t)got;
        }
    }

    ntfs_attr_close(na);
    if (ntfs_inode_close(ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    pthread_mutex_unlock(&v->lock);
    *out_read = total;
    return rc;
}

int mb_ntfs_write(mb_ntfs_volume_t *v,
                  uint64_t mft_ref,
                  uint64_t offset,
                  const void *buf,
                  size_t length,
                  size_t *out_written) {
    if (!v || !out_written || (!buf && length > 0) || offset > (uint64_t)INT64_MAX) {
        return -EINVAL;
    }
    *out_written = 0;
    uint64_t ino = MREF(mft_ref);
    if (ino < FILE_first_user) {
        return (ino == FILE_root) ? -EISDIR : -EPERM;
    }
    if ((uint64_t)length > (uint64_t)INT64_MAX - offset) {
        return -EFBIG;
    }

    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    if (v->read_only) {
        pthread_mutex_unlock(&v->lock);
        return -EROFS;
    }

    ntfs_inode *ni = NULL;
    int rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }
    if ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) && !is_reparse_symlink(ni, NULL)) {
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return -EISDIR;
    }
    if (ni->flags & FILE_ATTR_REPARSE_POINT) {
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return -EOPNOTSUPP;
    }
    if ((ni->flags & FILE_ATTR_SYSTEM) && read_interix_symlink(ni, NULL, 0, NULL) == 0) {
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return -EOPNOTSUPP;
    }

    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) {
        rc = err_or_default(EIO);
        (void)ntfs_inode_close(ni);
        pthread_mutex_unlock(&v->lock);
        return rc;
    }

    size_t total = 0;
    const uint8_t *src = (const uint8_t *)buf;
    while (total < length) {
        s64 put = ntfs_attr_pwrite(na, (s64)(offset + (uint64_t)total),
                                   (s64)(length - total), src + total);
        if (put <= 0) {
            rc = err_or_default(ENOSPC);
            break;
        }
        total += (size_t)put;
    }

    if ((na->data_flags & ATTR_COMPRESSION_MASK) && ntfs_attr_pclose(na) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    if (total > 0) {
        ni->data_size = na->data_size;
        ni->allocated_size = (NAttrCompressed(na) || NAttrSparse(na))
                                 ? na->compressed_size
                                 : na->allocated_size;
        ni->flags |= FILE_ATTR_ARCHIVE;
        ntfs_inode_update_times(ni, NTFS_UPDATE_MCTIME);
        NInoFileNameSetDirty(ni);
        ntfs_inode_mark_dirty(ni);
    }

    ntfs_attr_close(na);
    if (ntfs_inode_close(ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    pthread_mutex_unlock(&v->lock);
    *out_written = total;
    return rc;
}

static int create_locked(mb_ntfs_volume_t *v,
                         uint64_t dir_mref,
                         const char *name,
                         mb_ntfs_item_type_t type,
                         const char *symlink_target,
                         const mb_ntfs_setattr_req_t *initial_attrs,
                         uint32_t *out_consumed_mask,
                         uint64_t *out_mft_ref,
                         mb_ntfs_attr_t *out_attr) {
    if (!v->vol) {
        return -ENXIO;
    }
    if (v->read_only) {
        return -EROFS;
    }
    uint64_t dir_ino = MREF(dir_mref);
    if (!is_valid_user_ino(dir_ino) || dir_ino == FILE_Extend || !is_valid_component_name(name)) {
        return -EINVAL;
    }
    if (type != MB_NTFS_TYPE_FILE && type != MB_NTFS_TYPE_DIR && type != MB_NTFS_TYPE_SYMLINK) {
        return -ENOTSUP;
    }
    if (type == MB_NTFS_TYPE_SYMLINK && (!symlink_target || symlink_target[0] == '\0')) {
        return -EINVAL;
    }

    ntfschar *uname = NULL;
    int uname_len = ntfs_mbstoucs(name, &uname);
    if (uname_len < 0 || !uname) {
        free(uname);
        return err_or_default(EILSEQ);
    }
    if (uname_len == 0 || uname_len > NTFS_MAX_NAME_LEN) {
        free(uname);
        return -ENAMETOOLONG;
    }

    ntfschar *utarget = NULL;
    int utarget_len = 0;
    if (type == MB_NTFS_TYPE_SYMLINK) {
        utarget_len = ntfs_mbstoucs(symlink_target, &utarget);
        if (utarget_len <= 0 || !utarget) {
            free(utarget);
            free(uname);
            return err_or_default(EILSEQ);
        }
        if (utarget_len > PATH_MAX) {
            free(utarget);
            free(uname);
            return -ENAMETOOLONG;
        }
    }

    ntfs_inode *dir_ni = NULL;
    int rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
    if (rc != 0) {
        free(utarget);
        free(uname);
        return rc;
    }
    if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
        (void)ntfs_inode_close(dir_ni);
        free(utarget);
        free(uname);
        return -ENOTDIR;
    }
    if (dir_ni->flags & FILE_ATTR_REPARSE_POINT) {
        (void)ntfs_inode_close(dir_ni);
        free(utarget);
        free(uname);
        return -EOPNOTSUPP;
    }

    /* Check for existing entry (respecting volume case sensitivity). */
    u64 existing = lookup_mref_in_dir_ni(v, dir_ni, uname, uname_len);
    if (existing != (u64)-1) {
        (void)ntfs_inode_close(dir_ni);
        free(utarget);
        free(uname);
        return -EEXIST;
    }
    if (errno != ENOENT) {
        rc = err_or_default(EIO);
        (void)ntfs_inode_close(dir_ni);
        free(utarget);
        free(uname);
        return rc;
    }

    ntfs_inode *ni = NULL;
    if (type == MB_NTFS_TYPE_SYMLINK) {
        ni = ntfs_create_symlink(dir_ni, const_cpu_to_le32(0), uname, (u8)uname_len, utarget, utarget_len);
    } else {
        mode_t mode = (type == MB_NTFS_TYPE_DIR) ? S_IFDIR : S_IFREG;
        ni = ntfs_create(dir_ni, const_cpu_to_le32(0), uname, (u8)uname_len, mode);
    }
    if (!ni) {
        rc = err_or_default(EIO);
        (void)ntfs_inode_close(dir_ni);
        free(utarget);
        free(uname);
        return rc;
    }

    rc = 0;
    if (initial_attrs && initial_attrs->valid_mask != 0) {
        rc = apply_setattr_on_inode(ni, initial_attrs, out_consumed_mask);
        if (rc != 0) {
            /* Roll back newly created entry; ntfs_delete() closes both ni and dir_ni. */
            if (out_consumed_mask) *out_consumed_mask = 0;
            if (out_mft_ref) *out_mft_ref = 0;
            (void)ntfs_delete(v->vol, NULL, ni, dir_ni, uname, (u8)uname_len);
            free(utarget);
            free(uname);
            return rc;
        }
    } else if (out_consumed_mask) {
        *out_consumed_mask = 0;
    }

    ntfs_inode_update_mbsname(dir_ni, name, ni->mft_no);
    NInoSetDirty(ni);

    if (out_mft_ref) {
        *out_mft_ref = inode_mft_ref(ni);
    }
    if (rc == 0 && out_attr) {
        rc = fill_attr_from_inode(v, ni, out_attr);
    }

    /* Close child inside parent dir to sync $FILE_NAME without reopening dir_ni. */
    if (ntfs_inode_close_in_dir(ni, dir_ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    ntfs_inode_update_times(dir_ni, NTFS_UPDATE_MCTIME);
    if (ntfs_inode_close(dir_ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }

    free(utarget);
    free(uname);
    return rc;
}

int mb_ntfs_create(mb_ntfs_volume_t *v,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_item_type_t type,
                   const mb_ntfs_setattr_req_t *initial_attrs,
                   uint32_t *out_consumed_mask,
                   uint64_t *out_mft_ref,
                   mb_ntfs_attr_t *out_attr) {
    if (!v || !name) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = create_locked(v, dir_mref, name, type, NULL, initial_attrs,
                           out_consumed_mask, out_mft_ref, out_attr);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

int mb_ntfs_create_symlink(mb_ntfs_volume_t *v,
                           uint64_t dir_mref,
                           const char *name,
                           const char *target,
                           const mb_ntfs_setattr_req_t *initial_attrs,
                           uint32_t *out_consumed_mask,
                           uint64_t *out_mft_ref,
                           mb_ntfs_attr_t *out_attr) {
    if (!v || !name || !target) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = create_locked(v, dir_mref, name, MB_NTFS_TYPE_SYMLINK, target,
                           initial_attrs, out_consumed_mask, out_mft_ref, out_attr);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

int mb_ntfs_readlink(mb_ntfs_volume_t *v,
                     uint64_t mft_ref,
                     char *buf,
                     size_t buf_size,
                     size_t *out_len) {
    if (!v || !buf || buf_size == 0) {
        return -EINVAL;
    }
    if (MREF(mft_ref) < FILE_first_user) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    ntfs_inode *ni = NULL;
    int open_rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (open_rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return open_rc;
    }

    int rc = -EINVAL;
    if (ni->flags & FILE_ATTR_REPARSE_POINT) {
        char *target = ntfs_make_symlink(ni, NULL);
        if (target) {
            size_t len = strlen(target);
            if (len >= buf_size) {
                rc = -ENAMETOOLONG;
            } else {
                memcpy(buf, target, len + 1U);
                if (out_len) *out_len = len;
                rc = 0;
            }
            free(target);
        } else {
            rc = -ENOTSUP;
        }
    } else if (ni->flags & FILE_ATTR_SYSTEM) {
        rc = read_interix_symlink(ni, buf, buf_size, out_len);
    }

    (void)ntfs_inode_close(ni);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

static int link_locked(mb_ntfs_volume_t *v,
                       uint64_t mft_ref,
                       uint64_t new_dir_mref,
                       const char *new_name,
                       bool allow_dir_for_rename,
                       bool allow_case_collision_for_rename) {
    if (!v->vol) {
        return -ENXIO;
    }
    if (v->read_only) {
        return -EROFS;
    }
    uint64_t ino = MREF(mft_ref);
    uint64_t new_dir_ino = MREF(new_dir_mref);
    if (ino < FILE_first_user || !is_valid_user_ino(new_dir_ino) || new_dir_ino == FILE_Extend) {
        return -EPERM;
    }
    if (!is_valid_component_name(new_name)) {
        return -EINVAL;
    }
    if (ino == new_dir_ino) {
        return -EINVAL;
    }

    ntfschar *uname = NULL;
    int uname_len = ntfs_mbstoucs(new_name, &uname);
    if (uname_len < 0 || !uname) {
        free(uname);
        return err_or_default(EILSEQ);
    }
    if (uname_len == 0 || uname_len > NTFS_MAX_NAME_LEN) {
        free(uname);
        return -ENAMETOOLONG;
    }

    ntfs_inode *ni = NULL;
    int rc = mb_open_inode_verified(v, mft_ref, &ni);
    if (rc != 0) {
        free(uname);
        return rc;
    }
    bool is_dir = ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0) &&
                  !is_reparse_symlink(ni, NULL);
    if (is_dir && !allow_dir_for_rename) {
        (void)ntfs_inode_close(ni);
        free(uname);
        return -EPERM;
    }
    if (le16_to_cpu(ni->mrec->link_count) >= MB_NTFS_MAX_LINK_COUNT) {
        (void)ntfs_inode_close(ni);
        free(uname);
        return -EMLINK;
    }

    ntfs_inode *dir_ni = NULL;
    rc = mb_open_inode_verified(v, new_dir_mref, &dir_ni);
    if (rc != 0) {
        (void)ntfs_inode_close(ni);
        free(uname);
        return rc;
    }
    if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
        (void)ntfs_inode_close(dir_ni);
        (void)ntfs_inode_close(ni);
        free(uname);
        return -ENOTDIR;
    }
    if (dir_ni->flags & FILE_ATTR_REPARSE_POINT) {
        (void)ntfs_inode_close(dir_ni);
        (void)ntfs_inode_close(ni);
        free(uname);
        return -EOPNOTSUPP;
    }

    /* Check destination doesn't already exist. */
    u64 existing;
    if (allow_case_collision_for_rename) {
        NVolSetCaseSensitive(v->vol);
        existing = ntfs_inode_lookup_by_name(dir_ni, uname, uname_len);
    } else {
        existing = lookup_mref_in_dir_ni(v, dir_ni, uname, uname_len);
    }
    if (existing != (u64)-1) {
        (void)ntfs_inode_close(dir_ni);
        (void)ntfs_inode_close(ni);
        free(uname);
        return -EEXIST;
    }
    if (errno != ENOENT) {
        rc = err_or_default(EIO);
        (void)ntfs_inode_close(dir_ni);
        (void)ntfs_inode_close(ni);
        free(uname);
        return rc;
    }

    rc = 0;
    if (ntfs_link(ni, dir_ni, uname, (u8)uname_len) != 0) {
        rc = err_or_default(EIO);
    } else {
        ntfs_inode_update_mbsname(dir_ni, new_name, ni->mft_no);
        ni->flags |= FILE_ATTR_ARCHIVE;
        ntfs_inode_update_times(ni, NTFS_UPDATE_CTIME);
        ntfs_inode_update_times(dir_ni, NTFS_UPDATE_MCTIME);
    }

    /* Must close dir_ni first so index is synced before ni's FILE_NAME syncs. */
    if (ntfs_inode_close(dir_ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    if (ntfs_inode_close(ni) != 0 && rc == 0) {
        rc = err_or_default(EIO);
    }
    free(uname);
    return rc;
}

int mb_ntfs_link(mb_ntfs_volume_t *v,
                 uint64_t mft_ref,
                 uint64_t new_dir_mref,
                 const char *new_name) {
    if (!v || !new_name) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = link_locked(v, mft_ref, new_dir_mref, new_name, false, false);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

static int remove_locked(mb_ntfs_volume_t *v,
                         uint64_t dir_mref,
                         const char *name,
                         mb_ntfs_remove_mode_t mode,
                         bool for_rename) {
    if (!v->vol) {
        return -ENXIO;
    }
    if (v->read_only) {
        return -EROFS;
    }
    uint64_t dir_ino = MREF(dir_mref);
    if (!is_valid_user_ino(dir_ino) || dir_ino == FILE_Extend) {
        return -EPERM;
    }
    if (!is_valid_component_name(name)) {
        return -EINVAL;
    }

    ntfschar *query_uname = NULL;
    int query_len = ntfs_mbstoucs(name, &query_uname);
    if (query_len < 0 || !query_uname) {
        free(query_uname);
        return err_or_default(EILSEQ);
    }
    if (query_len == 0 || query_len > NTFS_MAX_NAME_LEN) {
        free(query_uname);
        return -ENAMETOOLONG;
    }

    ntfs_inode *dir_ni = NULL;
    int rc = mb_open_inode_verified(v, dir_mref, &dir_ni);
    if (rc != 0) {
        free(query_uname);
        return rc;
    }
    if (!(dir_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return -ENOTDIR;
    }
    if (dir_ni->flags & FILE_ATTR_REPARSE_POINT) {
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return -EOPNOTSUPP;
    }

    u64 mref;
    if (for_rename) {
        NVolSetCaseSensitive(v->vol);
        mref = ntfs_inode_lookup_by_name(dir_ni, query_uname, query_len);
    } else {
        mref = lookup_mref_in_dir_ni(v, dir_ni, query_uname, query_len);
    }
    if (mref == (u64)-1) {
        rc = err_or_default(ENOENT);
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return rc;
    }

    uint64_t child_ino = MREF(mref);
    if (child_ino < FILE_first_user) {
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return -EPERM;
    }

    ntfs_inode *ni = NULL;
    rc = mb_open_inode_verified(v, mref, &ni);
    if (rc != 0) {
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return rc;
    }

    bool is_dir = ((ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0) &&
                  !is_reparse_symlink(ni, NULL);
    if (mode == MB_NTFS_REMOVE_FILE_ONLY && is_dir) {
        (void)ntfs_inode_close(ni);
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return -EISDIR;
    }
    if (mode == MB_NTFS_REMOVE_DIR_ONLY && !is_dir) {
        (void)ntfs_inode_close(ni);
        (void)ntfs_inode_close(dir_ni);
        free(query_uname);
        return -ENOTDIR;
    }
    if (is_dir && !for_rename) {
        if (ntfs_check_empty_dir(ni) != 0) {
            rc = err_or_default(ENOTEMPTY);
            (void)ntfs_inode_close(ni);
            (void)ntfs_inode_close(dir_ni);
            free(query_uname);
            return rc;
        }
    }

    /* Resolve exact stored UTF-16 name so case-insensitive deletes match cleanly. */
    ntfschar *exact_uname = NULL;
    int exact_len = 0;
    if (extract_stored_name(v, ni, dir_ino, query_uname, query_len,
                            &exact_uname, &exact_len, NULL, 0) != 0) {
        exact_uname = query_uname;
        exact_len = query_len;
        query_uname = NULL;
    }
    free(query_uname);

    /*
     * ntfs_delete() ALWAYS closes both `ni` and `dir_ni` even on error.
     * Never close them a second time.
     */
    rc = 0;
    if (ntfs_delete(v->vol, NULL, ni, dir_ni, exact_uname, (u8)exact_len) != 0) {
        rc = err_or_default(EIO);
    }
    free(exact_uname);
    return rc;
}

int mb_ntfs_remove(mb_ntfs_volume_t *v,
                   uint64_t dir_mref,
                   const char *name,
                   mb_ntfs_remove_mode_t mode) {
    if (!v || !name) {
        return -EINVAL;
    }
    pthread_mutex_lock(&v->lock);
    int rc = remove_locked(v, dir_mref, name, mode, false);
    pthread_mutex_unlock(&v->lock);
    return rc;
}

static int check_no_directory_cycle(mb_ntfs_volume_t *v,
                                    uint64_t moving_dir_ino,
                                    uint64_t dst_dir_mref) {
    uint64_t cur_mref = dst_dir_mref;
    for (unsigned depth = 0; depth < MB_NTFS_MAX_DIR_DEPTH; depth++) {
        uint64_t cur_ino = MREF(cur_mref);
        if (cur_ino == moving_dir_ino) {
            return -EINVAL;
        }
        ntfs_inode *ni = NULL;
        int rc = mb_open_inode_verified(v, cur_mref, &ni);
        if (rc != 0) {
            return rc;
        }
        if (cur_ino == FILE_root) {
            (void)ntfs_inode_close(ni);
            return 0;
        }
        uint64_t parent_mref = find_parent_mref_and_links(v, ni, NULL);
        (void)ntfs_inode_close(ni);
        if (MREF(parent_mref) == cur_ino) {
            return 0;
        }
        cur_mref = parent_mref;
    }
    return -ELOOP;
}

/*
 * A failed ntfs_delete() can mean the name was removed and a later inode
 * close failed. Never unlink the other copy based on its return value.
 * Use the on-volume spelling and full MFT reference. A case-insensitive
 * match here could mistake the newly linked name for the vanished source.
 */
static int rename_entry_locked(mb_ntfs_volume_t *v, uint64_t dir_mref,
                               const char *name, uint64_t *ref) {
    ntfschar *uname = NULL;
    int len = ntfs_mbstoucs(name, &uname);
    if (!uname || len <= 0 || len > NTFS_MAX_NAME_LEN) {
        free(uname);
        return -EIO;
    }
    ntfs_inode *dir = NULL;
    int rc = mb_open_inode_verified(v, dir_mref, &dir);
    if (!rc) {
        NVolSetCaseSensitive(v->vol);
        u64 found = ntfs_inode_lookup_by_name(dir, uname, len);
        rc = found == (u64)-1 ? err_or_default(EIO) : 0;
        if (ntfs_inode_close(dir)) rc = -EIO;
        if (!rc) *ref = found;
    }
    free(uname);
    return rc;
}

/*
 * Undo only transitions whose actual outcome can be established. The old
 * target stays under its .mb-ren- name if restoration or validation fails.
 * -EIO stops the NFS server from accepting more writes on an uncertain volume.
 */
static int rollback_rename_locked(mb_ntfs_volume_t *v, int failure,
                                 uint64_t src_dir, const mb_ntfs_lookup_result_t *src,
                                 uint64_t dst_dir, const char *new_name,
                                 const mb_ntfs_lookup_result_t *old, bool is_dir,
                                 const char *parked) {
    uint64_t ref;
    if (rename_entry_locked(v, src_dir, src->real_name, &ref) || ref != src->mft_ref)
        return -EIO;

    int rc = rename_entry_locked(v, dst_dir, new_name, &ref);
    if (!rc) {
        if (ref == src->mft_ref) {
            if (remove_locked(v, dst_dir, new_name, MB_NTFS_REMOVE_ANY, true))
                return -EIO;
        } else if (!old || ref != old->mft_ref) {
            return -EIO;
        }
    } else if (rc != -ENOENT) {
        return -EIO;
    }

    if (old) {
        if (rename_entry_locked(v, dst_dir, parked, &ref) || ref != old->mft_ref)
            return -EIO;
        rc = rename_entry_locked(v, dst_dir, old->real_name, &ref);
        if (rc == -ENOENT) {
            if (link_locked(v, old->mft_ref, dst_dir, old->real_name, is_dir, true))
                return -EIO;
            rc = rename_entry_locked(v, dst_dir, old->real_name, &ref);
        }
        if (rc || ref != old->mft_ref || sync_volume_locked(v))
            return -EIO;
        if (remove_locked(v, dst_dir, parked, MB_NTFS_REMOVE_ANY, true))
            return -EIO;
    }
    return sync_volume_locked(v) ? -EIO : failure;
}

/* Persist the new link before dropping the only previous name. */
static int move_link_locked(mb_ntfs_volume_t *v,
                            uint64_t src_dir, const mb_ntfs_lookup_result_t *src,
                            uint64_t dst_dir, const char *new_name, bool is_dir,
                            bool allow_case_collision,
                            const mb_ntfs_lookup_result_t *old, const char *parked) {
    int rc = link_locked(v, src->mft_ref, dst_dir, new_name, is_dir, allow_case_collision);
    if (!rc) {
        if (sync_volume_locked(v)) return -EIO;
        rc = remove_locked(v, src_dir, src->real_name, MB_NTFS_REMOVE_ANY, true);
    }
    if (rc) {
        return rollback_rename_locked(v, rc, src_dir, src, dst_dir, new_name, old, is_dir, parked);
    }
    if (old && remove_locked(v, dst_dir, parked, MB_NTFS_REMOVE_ANY, false))
        return -EIO;
    return 0;
}

int mb_ntfs_rename(mb_ntfs_volume_t *v,
                   uint64_t src_dir_mref,
                   const char *src_name,
                   uint64_t dst_dir_mref,
                   const char *dst_name,
                   char *out_final_name,
                   size_t out_final_name_size) {
    if (!v || !src_name || !dst_name) {
        return -EINVAL;
    }
    uint64_t src_dir_ino = MREF(src_dir_mref);
    uint64_t dst_dir_ino = MREF(dst_dir_mref);
    if (!is_valid_user_ino(src_dir_ino) || !is_valid_user_ino(dst_dir_ino) ||
        src_dir_ino == FILE_Extend || dst_dir_ino == FILE_Extend) {
        return -EPERM;
    }
    if (!is_valid_component_name(src_name) || !is_valid_component_name(dst_name)) {
        return -EINVAL;
    }

    pthread_mutex_lock(&v->lock);
    if (!v->vol) {
        pthread_mutex_unlock(&v->lock);
        return -ENXIO;
    }
    if (v->read_only) {
        pthread_mutex_unlock(&v->lock);
        return -EROFS;
    }

    /* Step 1: Lookup source entry. */
    mb_ntfs_lookup_result_t src_res;
    int rc = lookup_locked(v, src_dir_mref, src_name, &src_res);
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }
    if (src_res.ino < FILE_first_user) {
        pthread_mutex_unlock(&v->lock);
        return -EPERM;
    }

    /* Inspect source type without keeping inode open. */
    ntfs_inode *src_ni = NULL;
    rc = mb_open_inode_verified(v, src_res.mft_ref, &src_ni);
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }
    bool src_is_dir = ((src_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0) &&
                      !is_reparse_symlink(src_ni, NULL);
    (void)ntfs_inode_close(src_ni);

    /* Step 2: Prevent moving a directory into itself or any of its descendants. */
    if (src_is_dir && src_dir_ino != dst_dir_ino) {
        rc = check_no_directory_cycle(v, src_res.ino, dst_dir_mref);
        if (rc != 0) {
            pthread_mutex_unlock(&v->lock);
            return rc;
        }
    }

    /* Step 3: Check if destination already exists. */
    mb_ntfs_lookup_result_t dst_res;
    int dst_rc = lookup_locked(v, dst_dir_mref, dst_name, &dst_res);
    if (dst_rc != 0 && dst_rc != -ENOENT) {
        pthread_mutex_unlock(&v->lock);
        return dst_rc;
    }

    if (dst_rc == 0) {
        /* Case A: Destination refers to the same inode. */
        if (dst_res.ino == src_res.ino) {
            bool case_only_same_entry =
                (src_dir_ino == dst_dir_ino) &&
                (strcmp(src_res.real_name, dst_res.real_name) == 0) &&
                (strcmp(src_res.real_name, dst_name) != 0);
            if (case_only_same_entry) {
                /* Case-only rename in the same directory (e.g. foo.txt -> FOO.txt). */
                rc = move_link_locked(v, src_dir_mref, &src_res, dst_dir_mref, dst_name,
                                      src_is_dir, true, NULL, NULL);
            } else {
                /* Identical path or hardlink to same inode: POSIX no-op. */
                rc = 0;
            }
            if (rc == 0 && out_final_name && out_final_name_size > 0) {
                snprintf(out_final_name, out_final_name_size, "%s",
                         case_only_same_entry ? dst_name : dst_res.real_name);
            }
            pthread_mutex_unlock(&v->lock);
            return rc;
        }

        /* Case B: Destination is a different existing inode — validate & safely replace. */
        if (dst_res.ino < FILE_first_user) {
            pthread_mutex_unlock(&v->lock);
            return -EPERM;
        }
        ntfs_inode *dst_ni = NULL;
        rc = mb_open_inode_verified(v, dst_res.mft_ref, &dst_ni);
        if (rc != 0) {
            pthread_mutex_unlock(&v->lock);
            return rc;
        }
        bool dst_is_dir = ((dst_ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) != 0) &&
                          !is_reparse_symlink(dst_ni, NULL);
        if (src_is_dir && !dst_is_dir) {
            (void)ntfs_inode_close(dst_ni);
            pthread_mutex_unlock(&v->lock);
            return -ENOTDIR;
        }
        if (!src_is_dir && dst_is_dir) {
            (void)ntfs_inode_close(dst_ni);
            pthread_mutex_unlock(&v->lock);
            return -EISDIR;
        }
        if (dst_is_dir && ntfs_check_empty_dir(dst_ni) != 0) {
            rc = err_or_default(ENOTEMPTY);
            (void)ntfs_inode_close(dst_ni);
            pthread_mutex_unlock(&v->lock);
            return rc;
        }
        (void)ntfs_inode_close(dst_ni);

        /* Safe overwrite: park dst under a unique temporary name before swapping links. */
        char tmp_name[96];
        bool found_tmp = false;
        for (int attempt = 0; attempt < 64; attempt++) {
            v->tmp_seq++;
            snprintf(tmp_name, sizeof(tmp_name), ".mb-ren-%llu-%d",
                     (unsigned long long)v->tmp_seq, (int)getpid());
            mb_ntfs_lookup_result_t probe_tmp;
            if (lookup_locked(v, dst_dir_mref, tmp_name, &probe_tmp) == -ENOENT) {
                found_tmp = true;
                break;
            }
        }
        if (!found_tmp) {
            pthread_mutex_unlock(&v->lock);
            return -EEXIST;
        }

        rc = link_locked(v, dst_res.mft_ref, dst_dir_mref, tmp_name, dst_is_dir, false);
        if (rc != 0) {
            pthread_mutex_unlock(&v->lock);
            return rc;
        }
        if (sync_volume_locked(v)) {
            pthread_mutex_unlock(&v->lock);
            return -EIO;
        }
        rc = remove_locked(v, dst_dir_mref, dst_res.real_name, MB_NTFS_REMOVE_ANY, true);
        if (rc != 0) {
            rc = rollback_rename_locked(v, rc, src_dir_mref, &src_res, dst_dir_mref,
                                        dst_name, &dst_res, dst_is_dir, tmp_name);
        } else {
            rc = move_link_locked(v, src_dir_mref, &src_res, dst_dir_mref, dst_name,
                                  src_is_dir, true, &dst_res, tmp_name);
        }
    } else {
        /* Case C: Destination does not exist. */
        rc = move_link_locked(v, src_dir_mref, &src_res, dst_dir_mref, dst_name,
                              src_is_dir, false, NULL, NULL);
    }
    if (rc != 0) {
        pthread_mutex_unlock(&v->lock);
        return rc;
    }

    if (out_final_name && out_final_name_size > 0) {
        snprintf(out_final_name, out_final_name_size, "%s", dst_name);
    }
    pthread_mutex_unlock(&v->lock);
    return 0;
}
