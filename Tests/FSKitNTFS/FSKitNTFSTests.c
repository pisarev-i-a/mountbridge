// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * FSKitNTFSTests.c - Comprehensive end-to-end tests for FSKitBlockIO and
 * NTFS3GVolumeEngine against real mkntfs-formatted NTFS disk images.
 */

#include "FSKitBlockIO.h"
#include "NTFS3GVolumeEngine.h"

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int g_checks_passed = 0;

#define FAIL(fmt, ...)                                                            \
    do {                                                                          \
        fprintf(stderr, "FAIL (%s:%d): " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); \
        exit(1);                                                                  \
    } while (0)

#define CHECK(cond, fmt, ...)                                                     \
    do {                                                                          \
        if (!(cond)) {                                                            \
            FAIL(fmt, ##__VA_ARGS__);                                             \
        }                                                                         \
    } while (0)

static void pass_step(const char *desc) {
    g_checks_passed++;
    printf("PASS: %s\n", desc);
    fflush(stdout);
}

static uint32_t xorshift32(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return x;
}

static void fill_pattern(uint8_t *buf, size_t len, uint32_t seed) {
    uint32_t s = seed ? seed : 0x12345678U;
    for (size_t i = 0; i < len; i++) {
        buf[i] = (uint8_t)(xorshift32(&s) & 0xFFU);
    }
}

/* ==================== 1. In-Memory BlockIO Alignment / RMW Test ==================== */

typedef struct mem_block_dev {
    uint8_t *data;
    size_t size;
    uint32_t block_size;
    uint32_t phys_block_size;
    uint64_t read_calls;
    uint64_t write_calls;
} mem_block_dev_t;

static ssize_t mem_read_blocks(void *ctx, void *buf, size_t len, uint64_t off, int *out_errno) {
    mem_block_dev_t *d = (mem_block_dev_t *)ctx;
    uint32_t phys = d->phys_block_size ? d->phys_block_size : d->block_size;
    bool len_ok = (len % d->block_size) == 0 && ((off + len == d->size) || ((len % phys) == 0));
    if ((off % phys) != 0 || !len_ok ||
        ((uintptr_t)buf % phys) != 0 || off + len > d->size) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    memcpy(buf, d->data + off, len);
    d->read_calls++;
    return (ssize_t)len;
}

static ssize_t mem_write_blocks(void *ctx, const void *buf, size_t len, uint64_t off, int *out_errno) {
    mem_block_dev_t *d = (mem_block_dev_t *)ctx;
    uint32_t phys = d->phys_block_size ? d->phys_block_size : d->block_size;
    bool len_ok = (len % d->block_size) == 0 && ((off + len == d->size) || ((len % phys) == 0));
    if ((off % phys) != 0 || !len_ok ||
        ((uintptr_t)buf % phys) != 0 || off + len > d->size) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    memcpy(d->data + off, buf, len);
    d->write_calls++;
    return (ssize_t)len;
}

static int mem_sync(void *ctx, int *out_errno) {
    (void)ctx;
    (void)out_errno;
    return 0;
}

static void test_block_io_alignment_rmw(void) {
    const size_t dev_size = 64U * 4096U;
    uint8_t *backing = (uint8_t *)calloc(1, dev_size);
    uint8_t *reference = (uint8_t *)calloc(1, dev_size);
    CHECK(backing && reference, "oom");
    fill_pattern(backing, dev_size, 0xCAFEBABEU);
    memcpy(reference, backing, dev_size);

    mem_block_dev_t dev = {
        .data = backing,
        .size = dev_size,
        .block_size = 4096U,
        .read_calls = 0,
        .write_calls = 0,
    };

    mb_block_io_desc_t desc;
    memset(&desc, 0, sizeof(desc));
    desc.ctx = &dev;
    desc.read_blocks = mem_read_blocks;
    desc.write_blocks = mem_write_blocks;
    desc.sync_device = mem_sync;
    desc.total_size = dev_size;
    desc.block_size = 512U;
    desc.physical_block_size = 4096U;
    desc.read_only = false;
    snprintf(desc.name, sizeof(desc.name), "mem-rmw-test");

    mb_fskit_io_t *io = mb_fskit_io_create(&desc);
    CHECK(io != NULL, "mb_fskit_io_create failed (errno=%d)", errno);
    CHECK(mb_fskit_io_alignment(io) == 4096U, "expected 4096 alignment");

    /* Exercise single-block, head-only, tail-only, multi-block, and unaligned-pointer writes. */
    struct {
        uint64_t off;
        size_t len;
    } cases[] = {
        { 0, 1 },
        { 17, 53 },
        { 4095, 2 },
        { 4000, 96 },      /* head only, ends on 4096 */
        { 8192, 123 },     /* tail only, starts on 4096 */
        { 12288, 4096 },   /* exact block, unaligned stack ptr */
        { 16300, 9000 },   /* spans 3 blocks: head + full middle + tail */
        { dev_size - 7, 7 },
    };

    uint8_t scratch[16384 + 7];
    uint8_t *unaligned_buf = scratch + 3;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        fill_pattern(unaligned_buf, cases[i].len, (uint32_t)(0x1000U + i));
        ssize_t w = mb_fskit_io_pwrite(io, unaligned_buf, cases[i].len, cases[i].off);
        CHECK(w == (ssize_t)cases[i].len, "RMW write case %zu failed (w=%zd errno=%d)", i, w, errno);
        memcpy(reference + cases[i].off, unaligned_buf, cases[i].len);
    }

    CHECK(memcmp(backing, reference, dev_size) == 0, "RMW backing buffer mismatch vs reference");

    /* Verify unaligned reads match byte-for-byte. */
    uint8_t rbuf_raw[16384 + 7];
    uint8_t *rbuf = rbuf_raw + 5;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        ssize_t r = mb_fskit_io_pread(io, rbuf, cases[i].len, cases[i].off);
        CHECK(r == (ssize_t)cases[i].len, "unaligned read case %zu failed", i);
        CHECK(memcmp(rbuf, reference + cases[i].off, cases[i].len) == 0, "unaligned read mismatch");
    }

    /* Out-of-bounds write must fail with ENOSPC. */
    errno = 0;
    CHECK(mb_fskit_io_pwrite(io, unaligned_buf, 16, dev_size - 8) == -1 && errno == ENOSPC,
          "OOB write must fail with ENOSPC");

    mb_fskit_io_destroy(io);

    /* Read-only io must refuse writes with EROFS. */
    desc.read_only = true;
    desc.write_blocks = NULL;
    io = mb_fskit_io_create(&desc);
    CHECK(io != NULL, "RO create failed");
    errno = 0;
    CHECK(mb_fskit_io_pwrite(io, unaligned_buf, 16, 0) == -1 && errno == EROFS,
          "RO write must fail with EROFS");
    mb_fskit_io_destroy(io);

    free(backing);
    free(reference);

    /* 512e MBR partition whose size is a multiple of 512B but NOT 4096B (16*4K + 3*512). */
    const size_t mbr_size = 16U * 4096U + 3U * 512U;
    uint8_t *mbr_backing = (uint8_t *)calloc(1, mbr_size);
    uint8_t *mbr_ref = (uint8_t *)calloc(1, mbr_size);
    CHECK(mbr_backing && mbr_ref, "oom");
    fill_pattern(mbr_backing, mbr_size, 0xFACEFEEDU);
    memcpy(mbr_ref, mbr_backing, mbr_size);

    mem_block_dev_t mbr_dev = {
        .data = mbr_backing,
        .size = mbr_size,
        .block_size = 512U,
        .phys_block_size = 4096U,
        .read_calls = 0,
        .write_calls = 0,
    };

    mb_block_io_desc_t mbr_desc;
    memset(&mbr_desc, 0, sizeof(mbr_desc));
    mbr_desc.ctx = &mbr_dev;
    mbr_desc.read_blocks = mem_read_blocks;
    mbr_desc.write_blocks = mem_write_blocks;
    mbr_desc.sync_device = mem_sync;
    mbr_desc.total_size = mbr_size;
    mbr_desc.block_size = 512U;
    mbr_desc.physical_block_size = 4096U;
    mbr_desc.read_only = false;
    snprintf(mbr_desc.name, sizeof(mbr_desc.name), "mem-512e-mbr-tail");

    /* Non-multiple of logical block_size must still be rejected with EINVAL. */
    mb_block_io_desc_t bad_desc = mbr_desc;
    bad_desc.total_size = 16U * 4096U + 100U;
    errno = 0;
    CHECK(mb_fskit_io_create(&bad_desc) == NULL && errno == EINVAL,
          "non-512B-multiple size must fail with EINVAL");

    mb_fskit_io_t *mbr_io = mb_fskit_io_create(&mbr_desc);
    CHECK(mbr_io != NULL, "512e MBR partition create failed (errno=%d)", errno);

    struct {
        uint64_t off;
        size_t len;
    } mbr_cases[] = {
        { 16U * 4096U + 17U, 53U },          /* purely inside partial 1536B tail */
        { 16U * 4096U, 512U },               /* starts at tail boundary, partial tail */
        { 16U * 4096U + 600U, 700U },        /* spans 512B sectors inside partial tail */
        { mbr_size - 7U, 7U },               /* exact end of partition */
        { 15U * 4096U + 200U, 4500U },       /* spans full 4K block into partial tail */
        { 15U * 4096U, 4096U + 1536U },      /* full 4K block + entire partial tail */
        { 14U * 4096U + 1000U, 8000U },      /* multi-block ending inside partial tail */
    };
    for (size_t i = 0; i < sizeof(mbr_cases) / sizeof(mbr_cases[0]); i++) {
        fill_pattern(unaligned_buf, mbr_cases[i].len, (uint32_t)(0x2000U + i));
        ssize_t w = mb_fskit_io_pwrite(mbr_io, unaligned_buf, mbr_cases[i].len, mbr_cases[i].off);
        CHECK(w == (ssize_t)mbr_cases[i].len, "512e tail write case %zu failed (w=%zd errno=%d)", i, w, errno);
        memcpy(mbr_ref + mbr_cases[i].off, unaligned_buf, mbr_cases[i].len);
    }
    CHECK(memcmp(mbr_backing, mbr_ref, mbr_size) == 0, "512e tail backing mismatch vs reference");

    for (size_t i = 0; i < sizeof(mbr_cases) / sizeof(mbr_cases[0]); i++) {
        ssize_t r = mb_fskit_io_pread(mbr_io, rbuf, mbr_cases[i].len, mbr_cases[i].off);
        CHECK(r == (ssize_t)mbr_cases[i].len, "512e tail read case %zu failed", i);
        CHECK(memcmp(rbuf, mbr_ref + mbr_cases[i].off, mbr_cases[i].len) == 0, "512e tail read mismatch");
    }
    /* Read spanning past EOF clamps cleanly to EOF. */
    ssize_t eof_r = mb_fskit_io_pread(mbr_io, rbuf, 4096U, mbr_size - 100U);
    CHECK(eof_r == 100 && memcmp(rbuf, mbr_ref + mbr_size - 100U, 100U) == 0,
          "512e tail read clamping past EOF failed");
    errno = 0;
    CHECK(mb_fskit_io_pwrite(mbr_io, unaligned_buf, 16U, mbr_size - 8U) == -1 && errno == ENOSPC,
          "512e tail OOB write must fail with ENOSPC");

    mb_fskit_io_destroy(mbr_io);
    free(mbr_backing);
    free(mbr_ref);

    pass_step("FSKitBlockIO 4K alignment, RMW, 512e MBR partial-tail, and OOB/EROFS unit tests");
}

/* ==================== Paginated readdir Helper ==================== */

typedef struct page_collect_ctx {
    mb_ntfs_volume_t *vol_for_reentrant_check;
    bool expect_attrs;
    char **names;
    mb_ntfs_item_type_t *types;
    uint64_t *inos;
    uint64_t *mrefs;
    size_t count;
    size_t cap;
    size_t page_limit;
    size_t page_seen;
    uint64_t last_next_cookie;
} page_collect_ctx_t;

static int page_collect_cb(void *ctx, const mb_ntfs_dirent_t *entry) {
    page_collect_ctx_t *p = (page_collect_ctx_t *)ctx;
    if (p->page_seen >= p->page_limit) {
        return 1; /* Simulate full FSKit packer buffer -> stop cleanly */
    }
    if (p->expect_attrs) {
        CHECK(entry->has_attr, "expected entry->has_attr for '%s'", entry->name);
        CHECK(entry->attr.mft_ref == entry->mft_ref && entry->attr.type == entry->type,
              "dirent embedded attr mismatch for '%s'", entry->name);
        if (p->vol_for_reentrant_check) {
            /* Prove v->lock is NOT held during callback (would self-deadlock before CRIT-1 fix). */
            mb_ntfs_attr_t live_attr;
            CHECK(mb_ntfs_getattr(p->vol_for_reentrant_check, entry->mft_ref, &live_attr) == 0,
                  "re-entrant mb_ntfs_getattr inside readdir cb failed for '%s'", entry->name);
            CHECK(live_attr.mft_ref == entry->attr.mft_ref && live_attr.data_size == entry->attr.data_size,
                  "re-entrant attr mismatch for '%s'", entry->name);
        }
    }
    if (p->count == p->cap) {
        size_t new_cap = p->cap ? p->cap * 2U : 64U;
        char **nn = (char **)realloc(p->names, new_cap * sizeof(char *));
        mb_ntfs_item_type_t *nt = (mb_ntfs_item_type_t *)realloc(p->types, new_cap * sizeof(mb_ntfs_item_type_t));
        uint64_t *ni = (uint64_t *)realloc(p->inos, new_cap * sizeof(uint64_t));
        uint64_t *nm = (uint64_t *)realloc(p->mrefs, new_cap * sizeof(uint64_t));
        CHECK(nn && nt && ni && nm, "oom in readdir collector");
        p->names = nn;
        p->types = nt;
        p->inos = ni;
        p->mrefs = nm;
        p->cap = new_cap;
    }
    p->names[p->count] = strdup(entry->name);
    CHECK(p->names[p->count] != NULL, "oom");
    p->types[p->count] = entry->type;
    p->inos[p->count] = entry->ino;
    p->mrefs[p->count] = entry->mft_ref;
    p->count++;
    p->page_seen++;
    p->last_next_cookie = entry->next_cookie;
    return 0;
}

static void collect_dir_paginated(mb_ntfs_volume_t *vol,
                                  uint64_t dir_mref,
                                  bool include_dots,
                                  bool want_attrs,
                                  size_t page_limit,
                                  page_collect_ctx_t *out) {
    memset(out, 0, sizeof(*out));
    out->vol_for_reentrant_check = want_attrs ? vol : NULL;
    out->expect_attrs = want_attrs;
    out->page_limit = page_limit;
    uint64_t cookie = 0;
    int rounds = 0;
    for (;;) {
        out->page_seen = 0;
        int rc = mb_ntfs_readdir(vol, dir_mref, cookie, include_dots, want_attrs, page_collect_cb, out);
        CHECK(rc == 0, "mb_ntfs_readdir failed at cookie=%llu (rc=%d)", (unsigned long long)cookie, rc);
        if (out->page_seen == 0) {
            break;
        }
        CHECK(out->last_next_cookie > cookie, "cookie did not advance (%llu -> %llu)",
              (unsigned long long)cookie, (unsigned long long)out->last_next_cookie);
        cookie = out->last_next_cookie;
        rounds++;
        CHECK(rounds < 10000, "infinite pagination loop detected");
    }
}

static void free_page_collect(page_collect_ctx_t *p) {
    for (size_t i = 0; i < p->count; i++) {
        free(p->names[i]);
    }
    free(p->names);
    free(p->types);
    free(p->inos);
    free(p->mrefs);
    memset(p, 0, sizeof(*p));
}

static void verify_file_bytes(mb_ntfs_volume_t *vol, uint64_t ino, const uint8_t *expected, size_t expected_len) {
    mb_ntfs_attr_t attr;
    CHECK(mb_ntfs_getattr(vol, ino, &attr) == 0, "getattr failed for ino=%llu", (unsigned long long)ino);
    CHECK(attr.type == MB_NTFS_TYPE_FILE, "expected regular file for ino=%llu", (unsigned long long)ino);
    CHECK(attr.data_size == expected_len, "size mismatch: got %llu expected %zu",
          (unsigned long long)attr.data_size, expected_len);

    uint8_t *actual = (uint8_t *)malloc(expected_len ? expected_len : 1U);
    CHECK(actual != NULL, "oom");
    size_t pos = 0;
    size_t chunk_sizes[] = { 131072U, 7777U, 4099U, 65536U, 513U };
    size_t ci = 0;
    while (pos < expected_len) {
        size_t req = chunk_sizes[ci++ % (sizeof(chunk_sizes) / sizeof(chunk_sizes[0]))];
        if (req > expected_len - pos) req = expected_len - pos;
        size_t got = 0;
        int rc = mb_ntfs_read(vol, ino, pos, actual + pos, req, &got);
        CHECK(rc == 0 && got == req, "read failed at pos=%zu (rc=%d got=%zu req=%zu)", pos, rc, got, req);
        pos += got;
    }
    /* Read past EOF must return 0 bytes and 0 error. */
    uint8_t eof_byte = 0;
    size_t eof_got = 99;
    CHECK(mb_ntfs_read(vol, ino, expected_len, &eof_byte, 1, &eof_got) == 0 && eof_got == 0,
          "read at EOF must return 0 bytes");

    if (expected_len > 0) {
        CHECK(memcmp(actual, expected, expected_len) == 0, "file content mismatch (len=%zu)", expected_len);
    }
    free(actual);
}

/* ==================== 2. Safety Gate Negative Tests ==================== */

static void test_unsafe_image(const char *path, uint32_t blk_size, const char *kind) {
    mb_fskit_io_t *io = mb_fskit_io_open_path(path, false, blk_size);
    CHECK(io != NULL, "open unsafe image (%s) failed (errno=%d)", kind, errno);

    mb_ntfs_probe_info_t info;
    CHECK(mb_ntfs_probe(io, &info) == 0, "probe unsafe (%s) failed", kind);
    CHECK(info.recognized && info.usable, "unsafe (%s) must be recognized & usable RO", kind);
    CHECK(!info.health.writable_safe, "unsafe (%s) must NOT report writable_safe", kind);
    if (strcmp(kind, "dirty") == 0) {
        CHECK(info.health.is_dirty, "dirty image must set health.is_dirty");
    } else if (strcmp(kind, "hibernated") == 0) {
        CHECK(info.health.is_hibernated, "hibernated image must set health.is_hibernated");
    } else if (strcmp(kind, "pending-log") == 0) {
        CHECK(info.health.logfile_unclean, "pending-log image must set health.logfile_unclean");
    } else if (strcmp(kind, "fast-startup") == 0) {
        CHECK(info.health.has_fast_startup_cache, "fast-startup image must set health.has_fast_startup_cache");
    }

    /* RW open MUST fail closed with -EROFS. */
    mb_ntfs_open_options_t rw_opts;
    memset(&rw_opts, 0, sizeof(rw_opts));
    rw_opts.read_only = false;
    rw_opts.case_sensitive = false;
    rw_opts.take_io_ownership = false;
    mb_ntfs_volume_t *vol = NULL;
    mb_ntfs_health_t h;
    int rc = mb_ntfs_open(io, &rw_opts, &vol, &h);
    CHECK(rc == -EROFS && vol == NULL && !h.writable_safe,
          "RW open on %s image must fail with -EROFS (got rc=%d)", kind, rc);
    mb_fskit_io_destroy(io);

    /* RO open MUST succeed and allow reading while rejecting writes. */
    mb_fskit_io_t *ro_io = mb_fskit_io_open_path(path, true, blk_size);
    CHECK(ro_io != NULL, "RO io open (%s) failed", kind);
    mb_ntfs_open_options_t ro_opts;
    memset(&ro_opts, 0, sizeof(ro_opts));
    ro_opts.read_only = true;
    ro_opts.take_io_ownership = true;
    CHECK(mb_ntfs_open(ro_io, &ro_opts, &vol, &h) == 0 && vol != NULL,
          "RO open on %s image must succeed", kind);
    CHECK(mb_ntfs_is_read_only(vol), "RO volume must report read_only=true");

    mb_ntfs_attr_t root_attr;
    CHECK(mb_ntfs_getattr(vol, MB_NTFS_ROOT_INO, &root_attr) == 0, "RO getattr root failed");
    CHECK(root_attr.type == MB_NTFS_TYPE_DIR && root_attr.mode == 0555U, "RO root mode mismatch");

    uint64_t dummy_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "nope.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &dummy_ino, NULL) == -EROFS,
          "RO create must return -EROFS");
    CHECK(mb_ntfs_close(vol) == 0, "RO close failed");

    char msg[128];
    snprintf(msg, sizeof(msg), "safety gate refuses RW (-EROFS) and allows RO on %s image", kind);
    pass_step(msg);
}

/* ==================== 3. Full Read-Write End-to-End Test ==================== */

int main(int argc, char **argv) {
    const char *image_path = NULL;
    const char *expected_label = "FSKitTest";
    const char *dirty_path = NULL;
    const char *hiber_path = NULL;
    const char *pending_log_path = NULL;
    const char *fast_startup_path = NULL;
    const char *non_ntfs_path = NULL;
    const char *dos_image_path = NULL;
    uint32_t block_size = 512U;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--image") == 0 && i + 1 < argc) {
            image_path = argv[++i];
        } else if (strcmp(argv[i], "--block-size") == 0 && i + 1 < argc) {
            block_size = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--label") == 0 && i + 1 < argc) {
            expected_label = argv[++i];
        } else if (strcmp(argv[i], "--dirty-image") == 0 && i + 1 < argc) {
            dirty_path = argv[++i];
        } else if (strcmp(argv[i], "--hiber-image") == 0 && i + 1 < argc) {
            hiber_path = argv[++i];
        } else if (strcmp(argv[i], "--pending-log-image") == 0 && i + 1 < argc) {
            pending_log_path = argv[++i];
        } else if (strcmp(argv[i], "--fast-startup-image") == 0 && i + 1 < argc) {
            fast_startup_path = argv[++i];
        } else if (strcmp(argv[i], "--non-ntfs-image") == 0 && i + 1 < argc) {
            non_ntfs_path = argv[++i];
        } else if (strcmp(argv[i], "--dos-hardlink-image") == 0 && i + 1 < argc) {
            dos_image_path = argv[++i];
        } else {
            fprintf(stderr, "Usage: %s --image PATH [--block-size 512|4096] [--label NAME] "
                            "[--dirty-image PATH] [--hiber-image PATH] [--pending-log-image PATH] "
                            "[--fast-startup-image PATH] [--non-ntfs-image PATH]\n", argv[0]);
            return 2;
        }
    }
    CHECK(image_path != NULL, "--image is required");

    /* Step 1: Pure BlockIO alignment & RMW tests */
    test_block_io_alignment_rmw();

    /* Step 2: Non-NTFS probe rejection */
    if (non_ntfs_path) {
        mb_fskit_io_t *nio = mb_fskit_io_open_path(non_ntfs_path, true, block_size);
        CHECK(nio != NULL, "open non-ntfs image failed");
        mb_ntfs_probe_info_t ninfo;
        CHECK(mb_ntfs_probe(nio, &ninfo) == 0 && !ninfo.recognized, "non-NTFS image must not be recognized");
        mb_fskit_io_destroy(nio);
        pass_step("probe rejects non-NTFS image");
    }

    /* Step 3: Probe clean NTFS image twice and verify deterministic UUID + label */
    mb_ntfs_probe_info_t p1, p2;
    {
        mb_fskit_io_t *pio = mb_fskit_io_open_path(image_path, true, block_size);
        CHECK(pio != NULL, "probe open failed");
        CHECK(mb_ntfs_probe(pio, &p1) == 0, "probe #1 failed");
        CHECK(mb_ntfs_probe(pio, &p2) == 0, "probe #2 failed");
        mb_fskit_io_destroy(pio);
    }
    CHECK(p1.recognized && p1.usable && p1.health.writable_safe, "clean image must probe usable & writable_safe");
    CHECK(strcmp(p1.label, expected_label) == 0, "label mismatch: got '%s' expected '%s'", p1.label, expected_label);
    CHECK(memcmp(p1.uuid, p2.uuid, 16) == 0, "UUID must be deterministic across probes");
    pass_step("probe extracts deterministic UUID, exact label, and clean health");

    /* Step 4: Mount RW & verify statfs */
    mb_fskit_io_t *rw_io = mb_fskit_io_open_path(image_path, false, block_size);
    CHECK(rw_io != NULL, "RW io open failed");
    mb_ntfs_open_options_t open_opts;
    memset(&open_opts, 0, sizeof(open_opts));
    open_opts.read_only = false;
    open_opts.case_sensitive = false;
    open_opts.take_io_ownership = true;
    open_opts.uid = (uint32_t)getuid();
    open_opts.gid = (uint32_t)getgid();

    mb_ntfs_volume_t *vol = NULL;
    mb_ntfs_health_t open_health;
    int rc = mb_ntfs_open(rw_io, &open_opts, &vol, &open_health);
    CHECK(rc == 0 && vol != NULL && !mb_ntfs_is_read_only(vol) && open_health.writable_safe,
          "RW mount failed (rc=%d)", rc);

    mb_ntfs_statfs_t st_before;
    CHECK(mb_ntfs_statfs(vol, &st_before) == 0, "initial statfs failed");
    CHECK(st_before.block_size >= 512U && st_before.total_bytes > 32ULL * 1024ULL * 1024ULL &&
          st_before.free_bytes > 16ULL * 1024ULL * 1024ULL && st_before.free_bytes <= st_before.total_bytes &&
          st_before.total_files > 0 && st_before.free_files > 0,
          "initial statfs sanity failed");
    pass_step("RW mount + statfs initial sanity");

    /* Step 5: Nested directories + case-insensitive case-preserving lookup */
    uint64_t alpha_ino = 0, beta_ino = 0, gamma_ino = 0, udir_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "alpha", MB_NTFS_TYPE_DIR, NULL, NULL, &alpha_ino, NULL) == 0, "mkdir alpha");
    CHECK(mb_ntfs_create(vol, alpha_ino, "beta", MB_NTFS_TYPE_DIR, NULL, NULL, &beta_ino, NULL) == 0, "mkdir beta");
    CHECK(mb_ntfs_create(vol, beta_ino, "gamma", MB_NTFS_TYPE_DIR, NULL, NULL, &gamma_ino, NULL) == 0, "mkdir gamma");
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "unicode-каталог-Ü", MB_NTFS_TYPE_DIR, NULL, NULL, &udir_ino, NULL) == 0, "mkdir unicode");

    /* Case-insensitive collision must return -EEXIST, and lookup must preserve real case. */
    uint64_t dup_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "ALPHA", MB_NTFS_TYPE_DIR, NULL, NULL, &dup_ino, NULL) == -EEXIST,
          "case-insensitive duplicate mkdir must fail with -EEXIST");
    mb_ntfs_lookup_result_t lres;
    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "ALPHA", &lres) == 0 &&
          lres.mft_ref == alpha_ino && lres.ino == MB_NTFS_MREF_INO(alpha_ino) && strcmp(lres.real_name, "alpha") == 0,
          "case-insensitive lookup must return real case 'alpha'");

    mb_ntfs_attr_t alpha_attr;
    CHECK(mb_ntfs_getattr(vol, alpha_ino, &alpha_attr) == 0 &&
          alpha_attr.mft_ref == alpha_ino && alpha_attr.parent_mft_ref == mb_ntfs_root_mref(vol) &&
          alpha_attr.type == MB_NTFS_TYPE_DIR && alpha_attr.mode == 0755U && alpha_attr.parent_ino == MB_NTFS_ROOT_INO,
          "alpha getattr mismatch");
    pass_step("nested directories, Unicode dir, case-preserving lookup & EEXIST");

    /* Step 6: Multi-megabyte write + 60 random unaligned overwrites + resident/non-resident growth */
    const size_t big_size = 3U * 1024U * 1024U + 13751U;
    uint8_t *big_ref = (uint8_t *)malloc(big_size);
    CHECK(big_ref != NULL, "oom");
    fill_pattern(big_ref, big_size, 0xDEADBEEFU);

    uint64_t big_ino = 0;
    CHECK(mb_ntfs_create(vol, beta_ino, "big.bin", MB_NTFS_TYPE_FILE, NULL, NULL, &big_ino, NULL) == 0, "create big.bin");
    size_t wpos = 0;
    size_t wchunks[] = { 13U, 513U, 4095U, 65537U, 262144U, 19999U };
    size_t wci = 0;
    while (wpos < big_size) {
        size_t chunk = wchunks[wci++ % (sizeof(wchunks) / sizeof(wchunks[0]))];
        if (chunk > big_size - wpos) chunk = big_size - wpos;
        size_t wrote = 0;
        rc = mb_ntfs_write(vol, big_ino, wpos, big_ref + wpos, chunk, &wrote);
        CHECK(rc == 0 && wrote == chunk, "big write failed at %zu (rc=%d wrote=%zu)", wpos, rc, wrote);
        wpos += wrote;
    }

    uint32_t prng = 0x9E3779B9U;
    uint8_t patch[16384];
    for (int iter = 0; iter < 60; iter++) {
        size_t plen = 1U + (xorshift32(&prng) % sizeof(patch));
        size_t poff = xorshift32(&prng) % (big_size - plen);
        fill_pattern(patch, plen, (uint32_t)(0x55550000U + iter));
        size_t wrote = 0;
        rc = mb_ntfs_write(vol, big_ino, poff, patch, plen, &wrote);
        CHECK(rc == 0 && wrote == plen, "random overwrite %d failed", iter);
        memcpy(big_ref + poff, patch, plen);
    }
    verify_file_bytes(vol, big_ino, big_ref, big_size);

    mb_ntfs_statfs_t st_after_big;
    CHECK(mb_ntfs_statfs(vol, &st_after_big) == 0, "statfs after big write failed");
    CHECK(st_after_big.free_bytes + 3ULL * 1024ULL * 1024ULL <= st_before.free_bytes,
          "statfs free_bytes did not decrease after 3+ MiB write");

    /* Empty, resident->non-resident small.txt, and Unicode file */
    uint64_t empty_ino = 0, small_ino = 0, uni_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "empty.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &empty_ino, NULL) == 0, "create empty.txt");
    verify_file_bytes(vol, empty_ino, NULL, 0);

    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "small.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &small_ino, NULL) == 0, "create small.txt");
    const char *resident_msg = "Resident NTFS payload inside MFT record!\n";
    size_t wrote = 0;
    CHECK(mb_ntfs_write(vol, small_ino, 0, resident_msg, strlen(resident_msg), &wrote) == 0 && wrote == strlen(resident_msg), "write resident");
    verify_file_bytes(vol, small_ino, (const uint8_t *)resident_msg, strlen(resident_msg));
    uint8_t small_grown[8192];
    fill_pattern(small_grown, sizeof(small_grown), 0x42424242U);
    CHECK(mb_ntfs_write(vol, small_ino, 0, small_grown, sizeof(small_grown), &wrote) == 0 && wrote == sizeof(small_grown), "grow small.txt");
    verify_file_bytes(vol, small_ino, small_grown, sizeof(small_grown));

    const char *uni_payload = "Привет NTFS FSKit — Café naïve!\n";
    CHECK(mb_ntfs_create(vol, udir_ino, "Café-тест.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &uni_ino, NULL) == 0, "create unicode file");
    CHECK(mb_ntfs_write(vol, uni_ino, 0, uni_payload, strlen(uni_payload), &wrote) == 0 && wrote == strlen(uni_payload), "write unicode file");
    verify_file_bytes(vol, uni_ino, (const uint8_t *)uni_payload, strlen(uni_payload));
    pass_step("multi-MB write, 60 random unaligned overwrites, resident->non-resident, Unicode file");

    /* Step 7: setattr truncate (shrink + grow zero-fill) + timestamps + UF_HIDDEN */
    uint64_t trunc_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "trunc.bin", MB_NTFS_TYPE_FILE, NULL, NULL, &trunc_ino, NULL) == 0, "create trunc.bin");
    const size_t init_trunc_sz = 100U * 1024U;
    uint8_t *trunc_buf = (uint8_t *)malloc(131079U);
    CHECK(trunc_buf != NULL, "oom");
    fill_pattern(trunc_buf, init_trunc_sz, 0x77777777U);
    CHECK(mb_ntfs_write(vol, trunc_ino, 0, trunc_buf, init_trunc_sz, &wrote) == 0 && wrote == init_trunc_sz, "write trunc.bin");

    mb_ntfs_setattr_req_t sreq;
    memset(&sreq, 0, sizeof(sreq));
    sreq.valid_mask = MB_NTFS_SETATTR_SIZE;
    sreq.size = 4099U;
    uint32_t consumed = 0;
    mb_ntfs_attr_t tattr;
    CHECK(mb_ntfs_setattr(vol, trunc_ino, &sreq, &consumed, &tattr) == 0 &&
          (consumed & MB_NTFS_SETATTR_SIZE) && tattr.data_size == 4099U,
          "truncate shrink failed");
    verify_file_bytes(vol, trunc_ino, trunc_buf, 4099U);

    sreq.size = 131079U;
    CHECK(mb_ntfs_setattr(vol, trunc_ino, &sreq, &consumed, &tattr) == 0 && tattr.data_size == 131079U,
          "truncate grow failed");
    memset(trunc_buf + 4099U, 0, 131079U - 4099U);
    verify_file_bytes(vol, trunc_ino, trunc_buf, 131079U);

    /* Explicit timestamps (100ns NTFS resolution) + UF_HIDDEN */
    memset(&sreq, 0, sizeof(sreq));
    sreq.valid_mask = MB_NTFS_SETATTR_BIRTHTIME | MB_NTFS_SETATTR_MTIME |
                      MB_NTFS_SETATTR_ATIME | MB_NTFS_SETATTR_FLAGS;
    sreq.birthtime.tv_sec = 1715776496;
    sreq.birthtime.tv_nsec = 123456700;
    sreq.mtime.tv_sec = 1747312496;
    sreq.mtime.tv_nsec = 765432100;
    sreq.atime.tv_sec = 1750000000;
    sreq.atime.tv_nsec = 500000000;
    sreq.bsd_flags = UF_HIDDEN;
    CHECK(mb_ntfs_setattr(vol, trunc_ino, &sreq, &consumed, &tattr) == 0, "setattr timestamps+flags failed");
    CHECK(tattr.birthtime.tv_sec == 1715776496 && tattr.birthtime.tv_nsec == 123456700 &&
          tattr.mtime.tv_sec == 1747312496 && tattr.mtime.tv_nsec == 765432100 &&
          tattr.atime.tv_sec == 1750000000 && tattr.atime.tv_nsec == 500000000 &&
          (tattr.bsd_flags & UF_HIDDEN) != 0,
          "setattr timestamps/UF_HIDDEN mismatch");
    pass_step("setattr truncate shrink+grow zero-fill, 100ns timestamps, UF_HIDDEN");

    /* Step 8: Large directory (>200 files) with tiny paginated readdir */
    uint64_t many_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "many", MB_NTFS_TYPE_DIR, NULL, NULL, &many_ino, NULL) == 0, "mkdir many");
    const int total_many = 240;
    for (int i = 0; i < total_many; i++) {
        char fname[64];
        snprintf(fname, sizeof(fname), "file-%03d.dat", i);
        uint64_t fino = 0;
        CHECK(mb_ntfs_create(vol, many_ino, fname, MB_NTFS_TYPE_FILE, NULL, NULL, &fino, NULL) == 0,
              "create %s failed", fname);
        char content[32];
        int clen = snprintf(content, sizeof(content), "payload-%03d", i);
        CHECK(mb_ntfs_write(vol, fino, 0, content, (size_t)clen, &wrote) == 0 && wrote == (size_t)clen,
              "write %s failed", fname);
    }

    for (int dots_mode = 0; dots_mode < 2; dots_mode++) {
        bool inc_dots = (dots_mode == 1);
        for (int attr_mode = 0; attr_mode < 2; attr_mode++) {
            bool want_attrs = (attr_mode == 1);
            page_collect_ctx_t pc;
            collect_dir_paginated(vol, many_ino, inc_dots, want_attrs, 7U, &pc);
            int seen[240];
            memset(seen, 0, sizeof(seen));
            int saw_dot = 0, saw_dotdot = 0;
            for (size_t i = 0; i < pc.count; i++) {
                if (strcmp(pc.names[i], ".") == 0) {
                    saw_dot++;
                    CHECK(pc.mrefs[i] == many_ino && pc.inos[i] == MB_NTFS_MREF_INO(many_ino) && pc.types[i] == MB_NTFS_TYPE_DIR, "bad '.' entry");
                } else if (strcmp(pc.names[i], "..") == 0) {
                    saw_dotdot++;
                    CHECK(pc.mrefs[i] == mb_ntfs_root_mref(vol) && pc.inos[i] == MB_NTFS_ROOT_INO && pc.types[i] == MB_NTFS_TYPE_DIR, "bad '..' entry");
                } else {
                    int idx = -1;
                    CHECK(sscanf(pc.names[i], "file-%d.dat", &idx) == 1 && idx >= 0 && idx < total_many,
                          "unexpected dirent '%s'", pc.names[i]);
                    seen[idx]++;
                    CHECK(pc.types[i] == MB_NTFS_TYPE_FILE, "expected file type for '%s'", pc.names[i]);
                }
            }
            CHECK(saw_dot == (inc_dots ? 1 : 0) && saw_dotdot == (inc_dots ? 1 : 0),
                  "dots count mismatch (inc_dots=%d dot=%d dotdot=%d)", inc_dots, saw_dot, saw_dotdot);
            for (int i = 0; i < total_many; i++) {
                CHECK(seen[i] == 1, "entry file-%03d.dat seen %d times (expected 1)", i, seen[i]);
            }
            free_page_collect(&pc);
        }
    }
    pass_step("paginated readdir on 240-entry B+tree directory (with/without dots, with/without attrs + re-entrant getattr, 0 deadlock/dupes/misses)");

    /* Step 9: Rename (same-dir, case-only, no-op, cross-dir, overwrite, non-empty dir move, cycle, ENOTEMPTY) */
    uint64_t ren_ino = 0, target_ino = 0;
    const char *ren_data = "renamed-file-content-2026";
    const char *victim_data = "old-target-to-be-replaced";
    CHECK(mb_ntfs_create(vol, alpha_ino, "old.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &ren_ino, NULL) == 0, "create old.txt");
    CHECK(mb_ntfs_write(vol, ren_ino, 0, ren_data, strlen(ren_data), &wrote) == 0, "write old.txt");

    /* Same-dir rename */
    char final_name[MB_NTFS_MAX_NAME_UTF8];
    CHECK(mb_ntfs_rename(vol, alpha_ino, "old.txt", alpha_ino, "new.txt", final_name, sizeof(final_name)) == 0 &&
          strcmp(final_name, "new.txt") == 0, "same-dir rename failed");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "old.txt", &lres) == -ENOENT, "old.txt should be gone");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "new.txt", &lres) == 0 && lres.mft_ref == ren_ino, "new.txt missing");

    /* Case-only rename */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "new.txt", alpha_ino, "NEW.txt", final_name, sizeof(final_name)) == 0 &&
          strcmp(final_name, "NEW.txt") == 0, "case-only rename failed");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "new.txt", &lres) == 0 &&
          lres.mft_ref == ren_ino && strcmp(lres.real_name, "NEW.txt") == 0, "case-only real name mismatch");

    /* Rename-in-place no-op */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "NEW.txt", alpha_ino, "NEW.txt", final_name, sizeof(final_name)) == 0,
          "rename-in-place no-op failed");

    /* Cross-dir rename */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "NEW.txt", beta_ino, "moved.txt", final_name, sizeof(final_name)) == 0,
          "cross-dir rename failed");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "NEW.txt", &lres) == -ENOENT, "NEW.txt still in alpha");
    CHECK(mb_ntfs_lookup(vol, beta_ino, "moved.txt", &lres) == 0 && lres.mft_ref == ren_ino, "moved.txt missing");

    /* Overwrite existing destination file */
    CHECK(mb_ntfs_create(vol, beta_ino, "target.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &target_ino, NULL) == 0, "create target.txt");
    CHECK(mb_ntfs_write(vol, target_ino, 0, victim_data, strlen(victim_data), &wrote) == 0, "write target.txt");
    CHECK(mb_ntfs_rename(vol, beta_ino, "moved.txt", beta_ino, "target.txt", final_name, sizeof(final_name)) == 0,
          "rename overwrite file failed");
    CHECK(mb_ntfs_lookup(vol, beta_ino, "moved.txt", &lres) == -ENOENT, "moved.txt should be gone after overwrite");
    CHECK(mb_ntfs_lookup(vol, beta_ino, "target.txt", &lres) == 0 && lres.mft_ref == ren_ino, "target.txt should have moved inode");
    verify_file_bytes(vol, ren_ino, (const uint8_t *)ren_data, strlen(ren_data));

    /* Move non-empty directory across parents + verify '..' updated */
    uint64_t dsrc_ino = 0, subfile_ino = 0;
    const char *sub_payload = "nested-inside-moved-dir";
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "dir_src", MB_NTFS_TYPE_DIR, NULL, NULL, &dsrc_ino, NULL) == 0, "mkdir dir_src");
    CHECK(mb_ntfs_create(vol, dsrc_ino, "subfile.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &subfile_ino, NULL) == 0, "create subfile.txt");
    CHECK(mb_ntfs_write(vol, subfile_ino, 0, sub_payload, strlen(sub_payload), &wrote) == 0, "write subfile.txt");
    CHECK(mb_ntfs_rename(vol, MB_NTFS_ROOT_INO, "dir_src", alpha_ino, "dir_moved", final_name, sizeof(final_name)) == 0,
          "move non-empty dir failed");
    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "dir_src", &lres) == -ENOENT, "dir_src still at root");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "dir_moved", &lres) == 0 && lres.mft_ref == dsrc_ino, "dir_moved missing");
    CHECK(mb_ntfs_lookup(vol, dsrc_ino, "..", &lres) == 0 && lres.mft_ref == alpha_ino, "moved dir '..' must point to alpha");
    verify_file_bytes(vol, subfile_ino, (const uint8_t *)sub_payload, strlen(sub_payload));

    /* Cycle rejection: moving /alpha into /alpha/beta/escape */
    CHECK(mb_ntfs_rename(vol, MB_NTFS_ROOT_INO, "alpha", beta_ino, "escape", NULL, 0) == -EINVAL,
          "moving dir into own descendant must fail with -EINVAL");

    /* Overwrite non-empty dir must fail with -ENOTEMPTY; overwrite empty dir must succeed */
    uint64_t edir_a = 0, edir_b = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "empty_a", MB_NTFS_TYPE_DIR, NULL, NULL, &edir_a, NULL) == 0, "mkdir empty_a");
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "empty_b", MB_NTFS_TYPE_DIR, NULL, NULL, &edir_b, NULL) == 0, "mkdir empty_b");
    CHECK(mb_ntfs_rename(vol, MB_NTFS_ROOT_INO, "empty_a", alpha_ino, "dir_moved", NULL, 0) == -ENOTEMPTY,
          "overwrite non-empty dir must fail with -ENOTEMPTY");
    CHECK(mb_ntfs_rename(vol, MB_NTFS_ROOT_INO, "empty_a", MB_NTFS_ROOT_INO, "empty_b", NULL, 0) == 0,
          "overwrite empty dir failed");
    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "empty_b", &lres) == 0 && lres.mft_ref == edir_a, "empty_b should now be empty_a");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "empty_b", MB_NTFS_REMOVE_DIR_ONLY) == 0, "rmdir empty_b");

    /* Step 9b (CRIT-2 regression): Hardlink rename no-op vs true case-only rename in same directory */
    uint64_t hl_mref = 0;
    const char *hl_data = "same-dir-hardlink-rename-payload";
    CHECK(mb_ntfs_create(vol, alpha_ino, "hl_a.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &hl_mref, NULL) == 0, "create hl_a.txt");
    CHECK(mb_ntfs_write(vol, hl_mref, 0, hl_data, strlen(hl_data), &wrote) == 0 && wrote == strlen(hl_data), "write hl_a.txt");
    CHECK(mb_ntfs_link(vol, hl_mref, alpha_ino, "hl_b.txt") == 0, "link hl_b.txt in same dir");
    /* Rename hardlink hl_a.txt -> hl_b.txt (different names, same inode) MUST be POSIX no-op! */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "hl_a.txt", alpha_ino, "hl_b.txt", final_name, sizeof(final_name)) == 0 &&
          strcmp(final_name, "hl_b.txt") == 0, "hardlink rename hl_a->hl_b must be POSIX no-op");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "hl_a.txt", &lres) == 0 && strcmp(lres.real_name, "hl_a.txt") == 0 &&
          mb_ntfs_lookup(vol, alpha_ino, "hl_b.txt", &lres) == 0 && strcmp(lres.real_name, "hl_b.txt") == 0,
          "both hardlinks must survive POSIX no-op rename");
    /* Rename hardlink hl_a.txt -> HL_B.TXT (case variant of OTHER hardlink) MUST ALSO be POSIX no-op! */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "hl_a.txt", alpha_ino, "HL_B.TXT", final_name, sizeof(final_name)) == 0 &&
          strcmp(final_name, "hl_b.txt") == 0, "hardlink rename hl_a->HL_B must be POSIX no-op returning dst real_name");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "hl_a.txt", &lres) == 0 && strcmp(lres.real_name, "hl_a.txt") == 0 &&
          mb_ntfs_lookup(vol, alpha_ino, "hl_b.txt", &lres) == 0 && strcmp(lres.real_name, "hl_b.txt") == 0,
          "both hardlinks must survive case-variant cross-hardlink rename");
    /* True case-only rename hl_a.txt -> HL_A.TXT MUST succeed while leaving hl_b.txt intact! */
    CHECK(mb_ntfs_rename(vol, alpha_ino, "hl_a.txt", alpha_ino, "HL_A.TXT", final_name, sizeof(final_name)) == 0 &&
          strcmp(final_name, "HL_A.TXT") == 0, "true case-only rename on hardlink failed");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "hl_a.txt", &lres) == 0 && strcmp(lres.real_name, "HL_A.TXT") == 0 &&
          mb_ntfs_lookup(vol, alpha_ino, "hl_b.txt", &lres) == 0 && strcmp(lres.real_name, "hl_b.txt") == 0,
          "case-only rename must update hl_a->HL_A while preserving hl_b");
    mb_ntfs_attr_t hlattr;
    CHECK(mb_ntfs_getattr(vol, hl_mref, &hlattr) == 0 && hlattr.link_count == 2U, "hardlink count must remain 2");
    CHECK(mb_ntfs_remove(vol, alpha_ino, "HL_A.TXT", MB_NTFS_REMOVE_FILE_ONLY) == 0 &&
          mb_ntfs_remove(vol, alpha_ino, "hl_b.txt", MB_NTFS_REMOVE_FILE_ONLY) == 0, "cleanup hardlink rename test");

    /* Step 9c (MED-22 regression): create with failing initial_attrs rolls back entry cleanly */
    mb_ntfs_setattr_req_t bad_create_req;
    memset(&bad_create_req, 0, sizeof(bad_create_req));
    bad_create_req.valid_mask = MB_NTFS_SETATTR_SIZE;
    bad_create_req.size = (uint64_t)INT64_MAX + 1ULL; /* triggers -EFBIG */
    uint64_t rollback_mref = 12345ULL;
    CHECK(mb_ntfs_create(vol, alpha_ino, "rollback_me.bin", MB_NTFS_TYPE_FILE, &bad_create_req, NULL, &rollback_mref, NULL) == -EFBIG &&
          rollback_mref == 0ULL, "create with -EFBIG initial size must fail and zero mref");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "rollback_me.bin", &lres) == -ENOENT,
          "failed create must roll back newly created entry cleanly");

    pass_step("rename (same-dir, case-only, hardlink no-op, cross-dir, overwrite, non-empty dir move, cycle, ENOTEMPTY) + create rollback");

    /* Step 10: Hard links and Symlinks */
    uint64_t hard_ino = 0, sym_ino = 0;
    const char *hard_payload = "hardlink-data-survives-original-unlink";
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "hard_orig.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &hard_ino, NULL) == 0, "create hard_orig.txt");
    CHECK(mb_ntfs_write(vol, hard_ino, 0, hard_payload, strlen(hard_payload), &wrote) == 0, "write hard_orig.txt");
    CHECK(mb_ntfs_link(vol, hard_ino, alpha_ino, "hard_alias.txt") == 0, "link hard_alias.txt");

    mb_ntfs_attr_t hattr;
    CHECK(mb_ntfs_getattr(vol, hard_ino, &hattr) == 0 && hattr.link_count == 2U, "expected link_count == 2");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "hard_orig.txt", MB_NTFS_REMOVE_FILE_ONLY) == 0, "unlink hard_orig.txt");
    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "hard_orig.txt", &lres) == -ENOENT, "hard_orig.txt still present");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "hard_alias.txt", &lres) == 0 && lres.mft_ref == hard_ino, "hard_alias.txt missing");
    CHECK(mb_ntfs_getattr(vol, hard_ino, &hattr) == 0 && hattr.link_count == 1U, "expected link_count == 1");
    verify_file_bytes(vol, hard_ino, (const uint8_t *)hard_payload, strlen(hard_payload));

    const char *sym_target = "/alpha/hard_alias.txt";
    CHECK(mb_ntfs_create_symlink(vol, MB_NTFS_ROOT_INO, "sym_link", sym_target, NULL, NULL, &sym_ino, NULL) == 0, "create symlink");
    mb_ntfs_attr_t sym_attr;
    CHECK(mb_ntfs_getattr(vol, sym_ino, &sym_attr) == 0 &&
          sym_attr.type == MB_NTFS_TYPE_SYMLINK && sym_attr.data_size == strlen(sym_target),
          "symlink getattr mismatch");
    char rl_buf[256];
    size_t rl_len = 0;
    CHECK(mb_ntfs_readlink(vol, sym_ino, rl_buf, sizeof(rl_buf), &rl_len) == 0 &&
          rl_len == strlen(sym_target) && strcmp(rl_buf, sym_target) == 0,
          "readlink mismatch");
    pass_step("hard links (link_count 2->1 after unlink) and symlinks (create + getattr + readlink)");

    /* Step 11: unlink / rmdir edge cases + deleting half of 240-entry directory */
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "alpha", MB_NTFS_REMOVE_DIR_ONLY) == -ENOTEMPTY,
          "rmdir non-empty dir must return -ENOTEMPTY");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "alpha", MB_NTFS_REMOVE_FILE_ONLY) == -EISDIR,
          "unlink dir must return -EISDIR");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "empty.txt", MB_NTFS_REMOVE_DIR_ONLY) == -ENOTDIR,
          "rmdir regular file must return -ENOTDIR");

    for (int i = 0; i < total_many; i += 2) {
        char fname[64];
        snprintf(fname, sizeof(fname), "file-%03d.dat", i);
        CHECK(mb_ntfs_remove(vol, many_ino, fname, MB_NTFS_REMOVE_FILE_ONLY) == 0, "unlink %s failed", fname);
    }

    uint64_t tmpdir_ino = 0, tmpfile_ino = 0;
    CHECK(mb_ntfs_create(vol, MB_NTFS_ROOT_INO, "tempdir", MB_NTFS_TYPE_DIR, NULL, NULL, &tmpdir_ino, NULL) == 0, "mkdir tempdir");
    CHECK(mb_ntfs_create(vol, tmpdir_ino, "f.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &tmpfile_ino, NULL) == 0, "create tempdir/f.txt");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "tempdir", MB_NTFS_REMOVE_DIR_ONLY) == -ENOTEMPTY, "rmdir tempdir non-empty");
    CHECK(mb_ntfs_remove(vol, tmpdir_ino, "f.txt", MB_NTFS_REMOVE_FILE_ONLY) == 0, "unlink tempdir/f.txt");
    CHECK(mb_ntfs_remove(vol, MB_NTFS_ROOT_INO, "tempdir", MB_NTFS_REMOVE_DIR_ONLY) == 0, "rmdir tempdir");
    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "tempdir", &lres) == -ENOENT, "tempdir still exists");
    pass_step("unlink/rmdir semantics (ENOTEMPTY, EISDIR, ENOTDIR) + 120-file B+tree shrink");

    /* Step 11b: Full 64-bit MFT_REF sequence-number validation across unlink + MFT slot reuse */
    uint64_t root_mref = mb_ntfs_root_mref(vol);
    CHECK(MB_NTFS_MREF_INO(root_mref) == MB_NTFS_ROOT_INO && MB_NTFS_MREF_SEQ(root_mref) != 0U,
          "mb_ntfs_root_mref must carry non-zero sequence number");

    uint64_t mref_a = 0, mref_b = 0;
    const char *data_a = "FILE-A-ORIGINAL-DATA-BEFORE-UNLINK";
    const char *data_b = "FILE-B-PRECIOUS-DATA-MUST-STAY-INTACT";
    CHECK(mb_ntfs_create(vol, root_mref, "reuse_a.bin", MB_NTFS_TYPE_FILE, NULL, NULL, &mref_a, NULL) == 0,
          "create reuse_a.bin");
    CHECK(MB_NTFS_MREF_SEQ(mref_a) != 0U, "file A must have non-zero MFT sequence number");
    CHECK(mb_ntfs_write(vol, mref_a, 0, data_a, strlen(data_a), &wrote) == 0 && wrote == strlen(data_a),
          "write reuse_a.bin");
    CHECK(mb_ntfs_remove(vol, root_mref, "reuse_a.bin", MB_NTFS_REMOVE_FILE_ONLY) == 0,
          "unlink reuse_a.bin");

    /* Immediately after delete (before reuse), stale mref_a must fail with -ESTALE. */
    mb_ntfs_attr_t stale_attr;
    char stale_rbuf[64];
    size_t stale_io = 99;
    CHECK(mb_ntfs_getattr(vol, mref_a, &stale_attr) == -ESTALE, "getattr on unlinked mref_a must return -ESTALE");
    CHECK(mb_ntfs_read(vol, mref_a, 0, stale_rbuf, sizeof(stale_rbuf), &stale_io) == -ESTALE && stale_io == 0,
          "read on unlinked mref_a must return -ESTALE");
    stale_io = 99;
    CHECK(mb_ntfs_write(vol, mref_a, 0, "BAD", 3, &stale_io) == -ESTALE && stale_io == 0,
          "write on unlinked mref_a must return -ESTALE");

    /* Create file B and verify MFT slot reuse with incremented sequence number. */
    uint64_t ino_a = MB_NTFS_MREF_INO(mref_a);
    uint16_t seq_a = MB_NTFS_MREF_SEQ(mref_a);
    char probe_names[256][32];
    int probe_count = 0;
    bool reused_exact_slot = false;
    for (int attempt = 0; attempt < 256; attempt++) {
        char cand_name[32];
        snprintf(cand_name, sizeof(cand_name), attempt == 0 ? "reuse_b.bin" : "reuse_probe_%d.bin", attempt);
        uint64_t cand_mref = 0;
        CHECK(mb_ntfs_create(vol, root_mref, cand_name, MB_NTFS_TYPE_FILE, NULL, NULL, &cand_mref, NULL) == 0,
              "create candidate %s", cand_name);
        if (MB_NTFS_MREF_INO(cand_mref) == ino_a) {
            mref_b = cand_mref;
            reused_exact_slot = true;
            if (attempt > 0) {
                CHECK(mb_ntfs_remove(vol, root_mref, "reuse_b.bin", MB_NTFS_REMOVE_FILE_ONLY) == 0, "rm temp reuse_b");
                CHECK(mb_ntfs_rename(vol, root_mref, cand_name, root_mref, "reuse_b.bin", NULL, 0) == 0, "rename to reuse_b");
            }
            break;
        }
        if (attempt > 0) {
            snprintf(probe_names[probe_count++], sizeof(probe_names[0]), "%s", cand_name);
        }
    }
    for (int i = 0; i < probe_count; i++) {
        CHECK(mb_ntfs_remove(vol, root_mref, probe_names[i], MB_NTFS_REMOVE_FILE_ONLY) == 0, "cleanup probe");
    }
    CHECK(reused_exact_slot, "expected NTFS to reuse deleted MFT slot %llu", (unsigned long long)ino_a);
    CHECK(mref_b != mref_a, "new file B must have distinct 64-bit mft_ref from deleted file A");
    CHECK(MB_NTFS_MREF_INO(mref_b) == ino_a && MB_NTFS_MREF_SEQ(mref_b) != seq_a,
          "reused MFT slot must increment sequence number (ino=%llu seq_a=%u seq_b=%u)",
          (unsigned long long)ino_a, (unsigned)seq_a, (unsigned)MB_NTFS_MREF_SEQ(mref_b));
    CHECK(mb_ntfs_write(vol, mref_b, 0, data_b, strlen(data_b), &wrote) == 0 && wrote == strlen(data_b),
          "write reuse_b.bin");

    /* Stale mref_a MUST fail with -ESTALE across every operation and NEVER corrupt file B! */
    stale_io = 99;
    CHECK(mb_ntfs_write(vol, mref_a, 0, "CORRUPTED!", 10, &stale_io) == -ESTALE && stale_io == 0,
          "write to stale mref_a after slot reuse must return -ESTALE");
    stale_io = 99;
    CHECK(mb_ntfs_read(vol, mref_a, 0, stale_rbuf, sizeof(stale_rbuf), &stale_io) == -ESTALE && stale_io == 0,
          "read from stale mref_a after slot reuse must return -ESTALE");
    CHECK(mb_ntfs_getattr(vol, mref_a, &stale_attr) == -ESTALE,
          "getattr on stale mref_a after slot reuse must return -ESTALE");
    mb_ntfs_setattr_req_t bad_sreq;
    memset(&bad_sreq, 0, sizeof(bad_sreq));
    bad_sreq.valid_mask = MB_NTFS_SETATTR_SIZE;
    bad_sreq.size = 0;
    CHECK(mb_ntfs_setattr(vol, mref_a, &bad_sreq, NULL, NULL) == -ESTALE,
          "setattr(truncate 0) on stale mref_a must return -ESTALE");
    CHECK(mb_ntfs_link(vol, mref_a, root_mref, "stale_link.bin") == -ESTALE,
          "link on stale mref_a must return -ESTALE");
    /* Bare 48-bit inode (seq=0) for a user file must also be rejected with -ESTALE. */
    stale_io = 99;
    CHECK(mb_ntfs_write(vol, MB_NTFS_MREF_INO(mref_b), 0, "NOSEQ", 5, &stale_io) == -ESTALE && stale_io == 0,
          "bare 48-bit inode without sequence number must return -ESTALE");

    /* Verify file B's data is 100% intact. */
    verify_file_bytes(vol, mref_b, (const uint8_t *)data_b, strlen(data_b));

    /* Also verify stale directory mref returns -ESTALE on lookup/readdir/create/remove. */
    uint64_t stale_dir = 0;
    CHECK(mb_ntfs_create(vol, root_mref, "stale_dir_a", MB_NTFS_TYPE_DIR, NULL, NULL, &stale_dir, NULL) == 0,
          "mkdir stale_dir_a");
    CHECK(mb_ntfs_remove(vol, root_mref, "stale_dir_a", MB_NTFS_REMOVE_DIR_ONLY) == 0,
          "rmdir stale_dir_a");
    uint64_t fresh_dir = 0;
    CHECK(mb_ntfs_create(vol, root_mref, "fresh_dir_b", MB_NTFS_TYPE_DIR, NULL, NULL, &fresh_dir, NULL) == 0,
          "mkdir fresh_dir_b");
    CHECK(mb_ntfs_lookup(vol, stale_dir, ".", &lres) == -ESTALE, "lookup '.' on stale dir must return -ESTALE");
    CHECK(mb_ntfs_lookup(vol, stale_dir, "anything", &lres) == -ESTALE, "lookup child on stale dir must return -ESTALE");
    uint64_t dummy_child = 0;
    CHECK(mb_ntfs_create(vol, stale_dir, "nope.txt", MB_NTFS_TYPE_FILE, NULL, NULL, &dummy_child, NULL) == -ESTALE,
          "create in stale dir must return -ESTALE");
    CHECK(mb_ntfs_remove(vol, stale_dir, "nope.txt", MB_NTFS_REMOVE_ANY) == -ESTALE,
          "remove in stale dir must return -ESTALE");
    CHECK(mb_ntfs_remove(vol, root_mref, "fresh_dir_b", MB_NTFS_REMOVE_DIR_ONLY) == 0, "rmdir fresh_dir_b");
    pass_step("64-bit MFT_REF sequence validation returns -ESTALE across unlink + MFT slot reuse with file B intact");

    /* Step 12: Sync + Umount + Fresh Remount & Full Byte-for-Byte Verification */
    CHECK(mb_ntfs_sync(vol) == 0, "sync before close failed");
    CHECK(mb_ntfs_close(vol) == 0, "close RW volume failed");
    vol = NULL;

    mb_fskit_io_t *verify_io = mb_fskit_io_open_path(image_path, true, block_size);
    CHECK(verify_io != NULL, "reopen RO io failed");
    mb_ntfs_open_options_t ro_opts;
    memset(&ro_opts, 0, sizeof(ro_opts));
    ro_opts.read_only = true;
    ro_opts.case_sensitive = false;
    ro_opts.take_io_ownership = true;
    mb_ntfs_health_t remount_health;
    CHECK(mb_ntfs_open(verify_io, &ro_opts, &vol, &remount_health) == 0 && vol != NULL, "remount RO failed");
    CHECK(remount_health.writable_safe && !remount_health.is_dirty && !remount_health.logfile_unclean,
          "remounted volume must remain 100%% clean");

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "alpha", &lres) == 0 && lres.mft_ref == alpha_ino, "remount lookup alpha");
    CHECK(mb_ntfs_lookup(vol, alpha_ino, "beta", &lres) == 0 && lres.mft_ref == beta_ino, "remount lookup beta");
    CHECK(mb_ntfs_lookup(vol, beta_ino, "big.bin", &lres) == 0 && lres.mft_ref == big_ino, "remount lookup big.bin");
    verify_file_bytes(vol, big_ino, big_ref, big_size);

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "small.txt", &lres) == 0 && lres.mft_ref == small_ino, "remount lookup small.txt");
    verify_file_bytes(vol, small_ino, small_grown, sizeof(small_grown));

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "empty.txt", &lres) == 0 && lres.mft_ref == empty_ino, "remount lookup empty.txt");
    verify_file_bytes(vol, empty_ino, NULL, 0);

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "unicode-каталог-Ü", &lres) == 0 && lres.mft_ref == udir_ino, "remount unicode dir");
    CHECK(mb_ntfs_lookup(vol, udir_ino, "Café-тест.txt", &lres) == 0 && lres.mft_ref == uni_ino, "remount unicode file");
    verify_file_bytes(vol, uni_ino, (const uint8_t *)uni_payload, strlen(uni_payload));

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "trunc.bin", &lres) == 0 && lres.mft_ref == trunc_ino, "remount trunc.bin");
    verify_file_bytes(vol, trunc_ino, trunc_buf, 131079U);
    CHECK(mb_ntfs_getattr(vol, trunc_ino, &tattr) == 0 &&
          tattr.birthtime.tv_sec == 1715776496 && tattr.birthtime.tv_nsec == 123456700 &&
          tattr.mtime.tv_sec == 1747312496 && tattr.mtime.tv_nsec == 765432100 &&
          (tattr.bsd_flags & UF_HIDDEN) != 0,
          "remount persisted timestamps/UF_HIDDEN mismatch");

    CHECK(mb_ntfs_lookup(vol, beta_ino, "target.txt", &lres) == 0 && lres.mft_ref == ren_ino, "remount target.txt");
    verify_file_bytes(vol, ren_ino, (const uint8_t *)ren_data, strlen(ren_data));

    CHECK(mb_ntfs_lookup(vol, alpha_ino, "dir_moved", &lres) == 0 && lres.mft_ref == dsrc_ino, "remount dir_moved");
    CHECK(mb_ntfs_lookup(vol, dsrc_ino, "subfile.txt", &lres) == 0 && lres.mft_ref == subfile_ino, "remount subfile.txt");
    verify_file_bytes(vol, subfile_ino, (const uint8_t *)sub_payload, strlen(sub_payload));

    CHECK(mb_ntfs_lookup(vol, alpha_ino, "hard_alias.txt", &lres) == 0 && lres.mft_ref == hard_ino, "remount hard_alias.txt");
    verify_file_bytes(vol, hard_ino, (const uint8_t *)hard_payload, strlen(hard_payload));

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "sym_link", &lres) == 0 && lres.mft_ref == sym_ino, "remount sym_link");
    CHECK(mb_ntfs_readlink(vol, sym_ino, rl_buf, sizeof(rl_buf), &rl_len) == 0 &&
          strcmp(rl_buf, sym_target) == 0, "remount readlink mismatch");

    CHECK(mb_ntfs_lookup(vol, MB_NTFS_ROOT_INO, "reuse_b.bin", &lres) == 0 && lres.mft_ref == mref_b, "remount reuse_b.bin");
    verify_file_bytes(vol, mref_b, (const uint8_t *)data_b, strlen(data_b));

    /* Verify root readdir contains symlink without erroring out. */
    page_collect_ctx_t root_pc;
    collect_dir_paginated(vol, MB_NTFS_ROOT_INO, false, true, 4U, &root_pc);
    bool found_sym_in_root = false;
    for (size_t i = 0; i < root_pc.count; i++) {
        if (strcmp(root_pc.names[i], "sym_link") == 0 && root_pc.types[i] == MB_NTFS_TYPE_SYMLINK) {
            found_sym_in_root = true;
        }
    }
    CHECK(found_sym_in_root, "root readdir did not return sym_link as SYMLINK");
    free_page_collect(&root_pc);

    /* Verify remaining 120 odd files in /many after remount. */
    page_collect_ctx_t many_pc;
    collect_dir_paginated(vol, many_ino, false, true, 11U, &many_pc);
    CHECK(many_pc.count == 120U, "expected 120 surviving files in /many, got %zu", many_pc.count);
    for (size_t i = 0; i < many_pc.count; i++) {
        int idx = -1;
        CHECK(sscanf(many_pc.names[i], "file-%d.dat", &idx) == 1 && (idx % 2) == 1,
              "unexpected surviving file '%s' in /many", many_pc.names[i]);
        char expected_s[32];
        int elen = snprintf(expected_s, sizeof(expected_s), "payload-%03d", idx);
        verify_file_bytes(vol, many_pc.mrefs[i], (const uint8_t *)expected_s, (size_t)elen);
    }
    free_page_collect(&many_pc);

    /* Verify statfs on remounted volume. */
    mb_ntfs_statfs_t st_remount;
    CHECK(mb_ntfs_statfs(vol, &st_remount) == 0 &&
          st_remount.total_bytes == st_before.total_bytes &&
          st_remount.free_bytes < st_before.free_bytes,
          "remount statfs inconsistency");

    CHECK(mb_ntfs_close(vol) == 0, "close RO remount failed");
    free(big_ref);
    free(trunc_buf);
    pass_step("sync + umount + fresh remount byte-for-byte verification of all files, timestamps, links, and B+tree");

    /* Step 13: Negative safety gate tests */
    if (dirty_path)        test_unsafe_image(dirty_path, block_size, "dirty");
    if (hiber_path)        test_unsafe_image(hiber_path, block_size, "hibernated");
    if (pending_log_path)  test_unsafe_image(pending_log_path, block_size, "pending-log");
    if (fast_startup_path) test_unsafe_image(fast_startup_path, block_size, "fast-startup");

    /* Step 14 (CRIT-3 regression): Deleting a DOS 8.3 alias on a file with another hardlink
     * in the SAME directory must delete the DOS/WIN32 pair and NEVER delete the unrelated hardlink! */
    if (dos_image_path) {
        mb_fskit_io_t *dio = mb_fskit_io_open_path(dos_image_path, false, block_size);
        CHECK(dio != NULL, "open dos-hardlink image failed");
        mb_ntfs_open_options_t dopts;
        memset(&dopts, 0, sizeof(dopts));
        dopts.read_only = false;
        dopts.case_sensitive = false;
        dopts.take_io_ownership = true;
        mb_ntfs_volume_t *dvol = NULL;
        CHECK(mb_ntfs_open(dio, &dopts, &dvol, NULL) == 0 && dvol != NULL, "open dos-hardlink RW failed");
        uint64_t droot = mb_ntfs_root_mref(dvol);

        mb_ntfs_lookup_result_t r_dos, r_other;
        CHECK(mb_ntfs_lookup(dvol, droot, "LONGTA~1.TXT", &r_dos) == 0 &&
              strcmp(r_dos.real_name, "LONGTA~1.TXT") == 0,
              "lookup DOS 8.3 name must return matching DOS name (not unrelated hardlink, got '%s')",
              r_dos.real_name);
        CHECK(mb_ntfs_lookup(dvol, droot, "OtherAlias.txt", &r_other) == 0 &&
              r_other.ino == r_dos.ino, "OtherAlias.txt must share inode with DOS name");

        CHECK(mb_ntfs_remove(dvol, droot, "LONGTA~1.TXT", MB_NTFS_REMOVE_FILE_ONLY) == 0,
              "remove by DOS 8.3 name failed");
        CHECK(mb_ntfs_lookup(dvol, droot, "LONGTA~1.TXT", &r_dos) == -ENOENT,
              "DOS 8.3 name must be removed");
        CHECK(mb_ntfs_lookup(dvol, droot, "LongTargetName.txt", &r_dos) == -ENOENT,
              "paired WIN32 long name must be removed with DOS name");
        CHECK(mb_ntfs_lookup(dvol, droot, "OtherAlias.txt", &r_other) == 0 &&
              strcmp(r_other.real_name, "OtherAlias.txt") == 0,
              "unrelated hardlink OtherAlias.txt MUST survive DOS 8.3 deletion!");
        const char *expect_payload = "dos-hardlink-survivor";
        verify_file_bytes(dvol, r_other.mft_ref, (const uint8_t *)expect_payload, strlen(expect_payload));

        CHECK(mb_ntfs_close(dvol) == 0, "close dos-hardlink volume failed");
        pass_step("CRIT-3 regression: DOS 8.3 lookup/delete removes only paired DOS+WIN32 name and preserves unrelated hardlink");
    }

    printf("ALL %d FSKIT NTFS ENGINE CHECKS PASSED (block_size=%u)\n", g_checks_passed, block_size);
    return 0;
}
