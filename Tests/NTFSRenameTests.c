// SPDX-License-Identifier: GPL-3.0-or-later
// Real NTFS links and file data on disposable images. Interpose the two
// operations here, never in the shipped engine, to model ambiguous failures.
#define ntfs_volume_get_free_space fixture_scan
#define ntfs_link fixture_link
#define ntfs_delete fixture_delete
#include "NTFS3GVolumeEngine.c"
#undef ntfs_delete
#undef ntfs_link
#undef ntfs_volume_get_free_space
#include <assert.h>

extern int ntfs_link(ntfs_inode *, ntfs_inode *, const ntfschar *, u8);
extern int ntfs_delete(ntfs_volume *, const char *, ntfs_inode *, ntfs_inode *,
                       const ntfschar *, u8);

extern int ntfs_volume_get_free_space(ntfs_volume *);
static unsigned scans;
int fixture_scan(ntfs_volume *vol) {
    ++scans;
    return ntfs_volume_get_free_space(vol);
}

static unsigned links, deletes, fail_links, fail_delete, late_link;
static bool late_delete;

int fixture_link(ntfs_inode *ni, ntfs_inode *dir, const ntfschar *name, u8 n) {
    unsigned attempt = ++links;
    if (fail_links & (1U << attempt)) {
        errno = ENOSPC;
        return -1;
    }
    int result = ntfs_link(ni, dir, name, n);
    if (!result && attempt == late_link) {
        errno = EIO;
        return -1;
    }
    return result;
}

int fixture_delete(ntfs_volume *vol, const char *path, ntfs_inode *ni, ntfs_inode *dir,
                   const ntfschar *name, u8 n) {
    unsigned attempt = ++deletes;
    if (attempt == fail_delete && !late_delete) {
        ntfs_inode_close(dir);
        ntfs_inode_close(ni);
        errno = ENOSPC;
        return -1;
    }
    int result = ntfs_delete(vol, path, ni, dir, name, n);
    if (!result && attempt == fail_delete) {
        // The directory entry is already gone when a delayed error surfaces.
        errno = EIO;
        return -1;
    }
    return result;
}

static mb_ntfs_volume_t *volume;
static uint64_t root;

static void open_image(const char *path, bool ro) {
    mb_fskit_io_t *io = mb_fskit_io_open_path(path, ro, 0);
    mb_ntfs_open_options_t opts = {.uid = getuid(), .gid = getgid(),
                                   .read_only = ro, .take_io_ownership = true};
    assert(io && !mb_ntfs_open(io, &opts, &volume, NULL));
    root = mb_ntfs_root_mref(volume);
}

static uint64_t create(uint64_t folder, const char *name, const char *payload) {
    uint64_t item = 0;
    size_t count = 0;
    assert(!mb_ntfs_create(volume, folder, name, payload ? MB_NTFS_TYPE_FILE : MB_NTFS_TYPE_DIR,
                           NULL, NULL, &item, NULL));
    if (payload) {
        assert(!mb_ntfs_write(volume, item, 0, payload, strlen(payload), &count));
        assert(count == strlen(payload));
    }
    return item;
}

typedef struct {
    unsigned source, destination, parked;
} Files;

static int inspect(void *ctx, const mb_ntfs_dirent_t *entry) {
    Files *f = ctx;
    char data[32] = {0};
    size_t count;
    assert(!mb_ntfs_read(volume, entry->mft_ref, 0, data, sizeof(data), &count));
    if (!strcmp(data, "new unsaved document")) {
        f->source++;
    } else {
        assert(!strcmp(data, "previous document"));
        f->destination++;
    }
    if (!strncmp(entry->name, ".mb-ren-", 8)) f->parked++;
    return 0;
}

int main(int argc, char **argv) {
    struct stat st;
    assert(argc == 2 && !lstat(argv[1], &st) && S_ISREG(st.st_mode) && st.st_uid == getuid());
    open_image(argv[1], false);
    // Capacity queries must stay cheap while still tracking allocations.
    mb_ntfs_statfs_t before, used, released, recount;
    assert(scans == 1 && !mb_ntfs_statfs(volume, &before));
    uint64_t item = create(root, "allocation-probe", "");
    static char buf[128 * 1024];
    size_t written;
    assert(!mb_ntfs_write(volume, item, 0, buf, sizeof(buf), &written) && written == sizeof(buf));
    assert(!mb_ntfs_statfs(volume, &used) && used.free_bytes < before.free_bytes);
    assert(!mb_ntfs_remove(volume, root, "allocation-probe", MB_NTFS_REMOVE_FILE_ONLY));
    assert(!mb_ntfs_statfs(volume, &released) && released.free_bytes > used.free_bytes);
    assert(scans == 1);
    NVolClearFreeSpaceKnown(volume->vol);
    assert(!mb_ntfs_statfs(volume, &recount) && scans == 2);
    assert(released.free_bytes == recount.free_bytes);
    // Verify after a clean close and a new, read-only libntfs session.
    struct scenario {
        const char *name, *dst;
        unsigned link_failures, delete_failure;
        bool after_delete;
        unsigned after_link;
        unsigned expected_parked;
    } cases[] = {
        {"full-volume", "Document", 1U << 2, 0, false, 0, 0},
        {"full-during-restore", "Document", (1U << 2) | (1U << 3), 0, false, 0, 1},
        {"delete-rejected", "Document", 0, 2, false, 0, 0},
        {"target-late-error", "Document", 0, 1, true, 0, 0},
        {"source-late-error", "Document", 0, 2, true, 0, 1},
        {"cleanup-rejected", "Document", 0, 3, false, 0, 1},
        {"new-link-late-error", "Document", 0, 0, false, 2, 0},
        {"case-late-error", "DRAFT", 0, 1, true, 0, 0},
        {"move-late-error", "Published", 0, 1, true, 0, 0},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        const struct scenario *s = &cases[i];
        uint64_t folder = create(root, s->name, NULL);
        create(folder, "Draft", "new unsaved document");
        create(folder, "Document", "previous document");
        assert(!mb_ntfs_sync(volume));
        links = deletes = 0;
        fail_links = s->link_failures;
        fail_delete = s->delete_failure;
        late_delete = s->after_delete;
        late_link = s->after_link;
        int rc = mb_ntfs_rename(volume, folder, "Draft", folder, s->dst, NULL, 0);
        assert(rc < 0);
        if (s->expected_parked || late_delete || late_link) assert(rc == -EIO);
        fail_links = fail_delete = late_link = 0;
    }
    assert(!mb_ntfs_close(volume));
    open_image(argv[1], true);
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        const struct scenario *s = &cases[i];
        mb_ntfs_lookup_result_t dir;
        assert(!mb_ntfs_lookup(volume, root, s->name, &dir));
        Files files = {0};
        assert(!mb_ntfs_readdir(volume, dir.mft_ref, 0, false, false, inspect, &files));
        assert(files.source == 1 && files.destination == 1 && files.parked == s->expected_parked);
        printf("PASS: %s retained both documents\n", s->name);
    }
    assert(!mb_ntfs_close(volume));
}
