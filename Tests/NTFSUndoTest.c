// SPDX-License-Identifier: GPL-3.0-or-later
/* Test helper for the undo journal and the replay worker.
 * Writable mount of a disposable image through the undo journal, then device
 * writes. Accepts ntfs-replay style arguments ([-n] [-s] IMAGE) so the
 * preflight worker can run it in place of ntfs-replay in tests.
 *   default         four raw writes (overlapping, unaligned, repeated)
 *   MB_TEST_CLEAN=1 mark the Windows restart pages clean, like a finished replay
 *   MB_TEST_MANY=N  perform N journaled block writes (for undo/stress testing)
 *   MB_TEST_EXIT=N  exit with N after writing (a replay that failed midway)
 * -n writes nothing. Refuses /dev paths, so it can never touch a real disk. */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ntfs-3g/types.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/device.h>
#include <ntfs-3g/inode.h>
#include <ntfs-3g/attrib.h>
#include <ntfs-3g/logfile.h>
#include <ntfs-3g/layout.h>
#include <ntfs-3g/mst.h>
#include "undo.h"

static int mark_clean(ntfs_volume *v) {
    ntfs_inode *ni = ntfs_inode_open(v, FILE_LogFile);
    ntfs_attr *na = ni ? ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0) : NULL;
    if (!na) return 0;
    int ok = 1;
    for (s64 pos = 0; pos < 8192 && ok; pos += 4096) {
        u8 page[4096];
        ok = ntfs_attr_pread(na, pos, 4096, page) == 4096 && !ntfs_mst_post_read_fixup((NTFS_RECORD *)page, 4096);
        if (!ok) break;
        RESTART_PAGE_HEADER *rp = (RESTART_PAGE_HEADER *)page;
        RESTART_AREA *ra = (RESTART_AREA *)(page + le16_to_cpu(rp->restart_area_offset));
        ra->flags |= RESTART_VOLUME_IS_CLEAN;
        ok = !ntfs_mst_pre_write_fixup((NTFS_RECORD *)page, 4096) && ntfs_attr_pwrite(na, pos, 4096, page) == 4096;
    }
    ntfs_attr_close(na);
    if (ntfs_inode_close(ni)) ok = 0;
    return ok;
}

int main(int argc, char **argv) {
    int dry = 0;
    for (int i = 1; i < argc - 1; i++)
        if (!strcmp(argv[i], "-n")) dry = 1;
    const char *image = argc > 1 ? argv[argc - 1] : "";
    if (argc < 2 || !strncmp(image, "/dev/", 5)) {
        fprintf(stderr, "image path only\n");
        return 2;
    }
    if (dry) {
        puts("dry run: nothing written");
        return 0;
    }
    ntfs_volume *v = mb_undo_mount(image, NTFS_MNT_FORENSIC);
    if (!v) {
        perror("mount");
        return 3;
    }
    int ok = 1;
    if (getenv("MB_TEST_CLEAN")) {
        ok = mark_clean(v);
    } else if (getenv("MB_TEST_MANY")) {
        long count = atol(getenv("MB_TEST_MANY"));
        if (count < 1) count = 1;
        if (count > 5000) count = 5000;
        u8 blk[512];
        s64 base = 10 * 1024 * 1024;
        for (long i = 0; i < count && ok; i++) {
            memset(blk, (int)((i * 37 + 11) & 0xff), sizeof blk);
            s64 off = base + (s64)((i % 256) * 512);
            ok = ntfs_pwrite(v->dev, off, sizeof blk, blk) == (s64)sizeof blk;
        }
    } else {
        char a[8192], b[3000];
        memset(a, 'A', sizeof a);
        memset(b, 'B', sizeof b);
        s64 base = 8 * 1024 * 1024;
        ok = ntfs_pwrite(v->dev, base, sizeof a, a) == (s64)sizeof a &&
             ntfs_pwrite(v->dev, base + 4096 + 17, sizeof b, b) == (s64)sizeof b && /* overlaps the first */
             ntfs_pwrite(v->dev, base, 512, b) == 512 &&                            /* rewrites the start */
             ntfs_pwrite(v->dev, 20 * 1024 * 1024 + 3, 100, a) == 100;              /* unaligned */
    }
    long long n = mb_undo_records();
    if (ntfs_umount(v, FALSE)) {
        perror("umount");
        return 4;
    }
    printf("{\"ok\":%d,\"records\":%lld}\n", ok, n);
    if (getenv("MB_TEST_EXIT")) return atoi(getenv("MB_TEST_EXIT"));
    return ok ? 0 : 5;
}
