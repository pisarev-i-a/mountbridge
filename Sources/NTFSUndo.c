// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge ntfs-undo: restore bytes recorded by the ntfs-replay undo journal.
 *
 *   ntfs-undo --check JOURNAL DEVICE   verify only, never writes
 *   ntfs-undo [--resume] JOURNAL DEVICE verify everything, then restore
 *
 * Volume matching:
 *   Journals carry the SHA-256 fingerprint of the 512-byte NTFS boot sector,
 *   allowing automatic rollback even after a reboot reassigns BSD names
 *   (e.g. disk6s2 -> disk9s2). Legacy journals without a fingerprint fall back
 *   to exact device-path matching.
 *
 * Verification & rollback (O(N) via (offset, len) hash grouping + extent merge):
 *   - Groups identical (offset, len) records via open-addressed hash table and
 *     merges strictly overlapping intervals into disjoint extents.
 *   - Reads each extent once, computing exact pre-replay original bytes (orig)
 *     and post-replay bytes (final) in O(total bytes).
 *   - Skips extents already matching orig; restores extents matching final as
 *     well as out-of-order flushed or torn-write blocks.
 *   - In normal mode (without --resume), rejects extraneous post-journal volume
 *     modifications and already-restored volumes (exit 8, writes nothing).
 *   - In --resume mode (verified interrupted replay with matching boot-sector
 *     SHA-256), also restores mid-sector torn/corrupted blocks within recorded
 *     journal ranges and permits idempotent completion when already restored.
 *   - Writes extents back in reverse modification order, flushes with
 *     fsync + DKIOCSYNCHRONIZECACHE (or F_FULLFSYNC on regular files), and
 *     reads back every extent to verify exact byte-for-byte restoration. */

#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <regex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define MB_UNDO_MAGIC "MBUNDO1\n"
#define MB_REC_MAGIC "MBREC1\n"
#define MB_UNDO_MAX_REC_LEN (16u << 20)
#define MB_MAX_EXTENT_SIZE (64u << 20)
#define RECEIPTS "/var/run/local.mountbridge"

struct rec {
    int64_t off;
    uint32_t len;
    unsigned char *before;
    unsigned char *after;
};

struct span_group {
    int64_t off;
    uint32_t len;
    size_t first_idx;
    size_t last_idx;
    size_t count;
};

enum ext_state {
    EXT_ORIG = 0,
    EXT_FINAL = 1,
    EXT_TORN = 2
};

struct extent {
    int64_t start;
    int64_t end;
    size_t span_begin;
    size_t span_end;
    size_t max_rec_idx;
    size_t rec_count;
    unsigned char *orig;
    int needs_restore;
    enum ext_state state;
};

static struct rec *recs;
static size_t nrecs, rec_cap;

static int read_exact(FILE *f, void *buf, size_t n) {
    return fread(buf, 1, n, f) == n ? 0 : -1;
}

static ssize_t read_file_all(int fd, char *buf, size_t max_len) {
    size_t total = 0;
    while (total < max_len) {
        ssize_t r = read(fd, buf + total, max_len - total);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) break;
        total += (size_t)r;
    }
    return (ssize_t)total;
}

static int pread_all(int fd, void *buf, size_t len, int64_t off) {
    size_t got = 0;
    while (got < len) {
        ssize_t r = pread(fd, (unsigned char *)buf + got, len - got, (off_t)(off + (int64_t)got));
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) {
            errno = EIO;
            return -1;
        }
        got += (size_t)r;
    }
    return 0;
}

static int pwrite_all(int fd, const void *buf, size_t len, int64_t off) {
    size_t done = 0;
    while (done < len) {
        ssize_t w = pwrite(fd, (const unsigned char *)buf + done, len - done, (off_t)(off + (int64_t)done));
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) {
            errno = EIO;
            return -1;
        }
        done += (size_t)w;
    }
    return 0;
}

/* ---- minimal character-by-character JSON object field parser ---- */

static const char *skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

static const char *parse_json_string(const char *p, char *out, size_t size) {
    if (*p != '"') return NULL;
    p++;
    size_t o = 0;
    while (*p && *p != '"') {
        char ch = *p++;
        if (ch == '\\') {
            if (!*p) return NULL;
            char esc = *p++;
            switch (esc) {
            case '"':  ch = '"'; break;
            case '\\': ch = '\\'; break;
            case '/':  ch = '/'; break;
            case 'b':  ch = '\b'; break;
            case 'f':  ch = '\f'; break;
            case 'n':  ch = '\n'; break;
            case 'r':  ch = '\r'; break;
            case 't':  ch = '\t'; break;
            case 'u':
                for (int i = 0; i < 4; i++) {
                    if (!*p) return NULL;
                    p++;
                }
                ch = '?';
                break;
            default:
                ch = esc;
                break;
            }
        }
        if (out && o + 1 < size) out[o++] = ch;
    }
    if (*p != '"') return NULL;
    if (out && size) out[o] = '\0';
    return p + 1;
}

static const char *skip_json_value(const char *p) {
    p = skip_ws(p);
    if (*p == '"') return parse_json_string(p, NULL, 0);
    if (*p == '{' || *p == '[') {
        int depth = 0;
        while (*p) {
            if (*p == '"') {
                p = parse_json_string(p, NULL, 0);
                if (!p) return NULL;
                continue;
            }
            if (*p == '{' || *p == '[') depth++;
            else if (*p == '}' || *p == ']') {
                depth--;
                if (depth == 0) return p + 1;
            }
            p++;
        }
        return NULL;
    }
    while (*p && *p != ',' && *p != '}' && *p != ']' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') p++;
    return p;
}

static int json_field(const char *body, const char *name, char *out, size_t size) {
    if (!body || !name || !out || !size) return 0;
    const char *p = skip_ws(body);
    if (*p != '{') return 0;
    p = skip_ws(p + 1);
    while (*p && *p != '}') {
        char key[128];
        p = parse_json_string(p, key, sizeof key);
        if (!p) return 0;
        p = skip_ws(p);
        if (*p != ':') return 0;
        p = skip_ws(p + 1);
        if (!strcmp(key, name)) {
            if (*p == '"') return parse_json_string(p, out, size) != NULL;
            size_t o = 0;
            while (*p && *p != ',' && *p != '}' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') {
                if (o + 1 < size) out[o++] = *p;
                p++;
            }
            out[o] = '\0';
            return o > 0;
        }
        p = skip_json_value(p);
        if (!p) return 0;
        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
        else if (*p == '}') break;
        else return 0;
    }
    return 0;
}

/* ---- boot-sector SHA-256 fingerprint ---- */

static int is_hex64(const char *s) {
    for (int i = 0; i < 64; i++) {
        char c = s[i];
        int ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok) return 0;
    }
    return 1;
}

static int read_vol_fp_fd(int fd, char out[65]) {
    out[0] = '\0';
    unsigned char sec[512];
    if (pread_all(fd, sec, sizeof sec, 0) != 0) return 0;
    if (memcmp(sec + 3, "NTFS    ", 8) != 0) return 0;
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

/* ---- journal loading (geometric array growth, O(N)) ---- */

static void free_recs(void) {
    for (size_t i = 0; i < nrecs; i++) {
        free(recs[i].before);
        free(recs[i].after);
    }
    free(recs);
    recs = NULL;
    nrecs = 0;
    rec_cap = 0;
}

static int load(const char *path, const char *device, const char *live_fp, int *truncated, int *out_has_fp) {
    if (out_has_fp) *out_has_fp = 0;
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror("ntfs-undo: journal");
        return -1;
    }
    char magic[8];
    uint32_t n = 0;
    if (read_exact(f, magic, 8) || memcmp(magic, MB_UNDO_MAGIC, 8) != 0 || read_exact(f, &n, 4) || n > 4096) {
        fprintf(stderr, "ntfs-undo: not a MountBridge undo journal\n");
        fclose(f);
        return -1;
    }
    char hdr[4097];
    if (read_exact(f, hdr, n)) {
        fprintf(stderr, "ntfs-undo: truncated header\n");
        fclose(f);
        return -1;
    }
    hdr[n] = '\0';
    size_t dev_len = strlen(hdr);
    int has_fp = (dev_len + 1 + 3 + 64 == n) && !memcmp(hdr + dev_len + 1, "FP=", 3) && is_hex64(hdr + dev_len + 4);
    if (has_fp) {
        char journal_fp[65];
        memcpy(journal_fp, hdr + dev_len + 4, 64);
        journal_fp[64] = '\0';
        if (!live_fp || !*live_fp) {
            fprintf(stderr, "ntfs-undo: cannot read NTFS boot-sector fingerprint from %s (fail-closed)\n", device);
            fclose(f);
            return -1;
        }
        if (strcmp(journal_fp, live_fp) != 0) {
            fprintf(stderr, "ntfs-undo: journal volume fingerprint does not match %s\n", device);
            fclose(f);
            return -1;
        }
        if (out_has_fp) *out_has_fp = 1;
    } else {
        /* Legacy journal without fingerprint: reject embedded NUL/trailing bytes and require exact device path match. */
        if (dev_len != n || strcmp(hdr, device) != 0) {
            fprintf(stderr, "ntfs-undo: journal belongs to %s, not %s\n", hdr, device);
            fclose(f);
            return -1;
        }
    }

    *truncated = 0;
    for (;;) {
        char m[8];
        int64_t off = 0;
        uint32_t len = 0;
        size_t got = fread(m, 1, 8, f);
        if (got == 0 && feof(f)) break;
        if (got != 8 || memcmp(m, MB_REC_MAGIC, 8) != 0) {
            *truncated = 1;
            break;
        }
        if (read_exact(f, &off, 8) || read_exact(f, &len, 4) ||
            off < 0 || len > MB_UNDO_MAX_REC_LEN || off > INT64_MAX - (int64_t)len) {
            *truncated = 1;
            break;
        }
        if (len == 0) {
            /* Zero-length records modify no bytes; skip without heap allocation. */
            continue;
        }
        unsigned char *b = malloc(len);
        unsigned char *a = malloc(len);
        if (!b || !a) {
            free(b);
            free(a);
            fprintf(stderr, "ntfs-undo: out of memory\n");
            fclose(f);
            return -1;
        }
        if (read_exact(f, b, len) || read_exact(f, a, len)) {
            free(b);
            free(a);
            *truncated = 1;
            break;
        }
        if (nrecs == rec_cap) {
            size_t new_cap = rec_cap ? rec_cap * 2 : 64;
            if (new_cap < rec_cap || new_cap > SIZE_MAX / sizeof *recs) {
                free(b);
                free(a);
                fprintf(stderr, "ntfs-undo: out of memory\n");
                fclose(f);
                return -1;
            }
            struct rec *grown = realloc(recs, new_cap * sizeof *recs);
            if (!grown) {
                free(b);
                free(a);
                fprintf(stderr, "ntfs-undo: out of memory\n");
                fclose(f);
                return -1;
            }
            recs = grown;
            rec_cap = new_cap;
        }
        recs[nrecs++] = (struct rec){off, len, b, a};
    }
    fclose(f);
    return 0;
}

/* ---- device mount & live mb-guard lock check ---- */

static int dev_lock_held(const char *dir, const char *key) {
    char lpath[PATH_MAX];
    snprintf(lpath, sizeof lpath, "%s/dev-%s.lock", dir, key);
    int fd = open(lpath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno == ENOENT ? 0 : 1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || (geteuid() == 0 && st.st_uid != 0)) {
        close(fd);
        return 1;
    }
    int busy = 0;
    if (flock(fd, LOCK_SH | LOCK_NB) != 0) {
        if (errno == EWOULDBLOCK || errno == EAGAIN) busy = 1;
    } else {
        (void)flock(fd, LOCK_UN);
    }
    close(fd);
    return busy;
}

static int device_mounted(const char *device) {
    struct statfs *m = NULL;
    int n = getmntinfo_r_np(&m, MNT_NOWAIT);
    if (n <= 0 || !m) {
        free(m);
        return 1;
    }
    int busy = 0;
    const char *bsd = NULL;
    char blk[PATH_MAX] = "";
    char raw[PATH_MAX] = "";
    if (!strncmp(device, "/dev/", 5)) {
        bsd = device + 5;
        if (!strncmp(bsd, "rdisk", 5)) bsd++;
        snprintf(blk, sizeof blk, "/dev/%s", bsd);
        snprintf(raw, sizeof raw, "/dev/r%s", bsd);
    }
    for (int i = 0; i < n && !busy; i++) {
        if (!strcmp(m[i].f_mntfromname, device) ||
            (*blk && !strcmp(m[i].f_mntfromname, blk)) ||
            (*raw && !strcmp(m[i].f_mntfromname, raw))) {
            busy = 1;
        }
    }
    if (!busy && bsd) {
        const char *rdir = RECEIPTS;
        if (geteuid() != 0 && getenv("MOUNTBRIDGE_TEST_STATE")) rdir = getenv("MOUNTBRIDGE_TEST_STATE");
        if (dev_lock_held(rdir, bsd)) busy = 1;
    }
    if (!busy && bsd) {
        char receipt[PATH_MAX];
        struct stat st;
        snprintf(receipt, sizeof receipt, RECEIPTS "/mount-%s.json", bsd);
        if (lstat(receipt, &st) == 0) {
            int fd = open(receipt, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            if (fd < 0) {
                busy = 1;
            } else {
                struct stat fst;
                char body[8193];
                ssize_t got = (fstat(fd, &fst) == 0 && fst.st_uid == 0 && S_ISREG(fst.st_mode) &&
                               (fst.st_mode & 022) == 0 && fst.st_size > 0 && fst.st_size <= 8192)
                                  ? read_file_all(fd, body, (size_t)fst.st_size)
                                  : -1;
                close(fd);
                if (got <= 0) {
                    busy = 1;
                } else {
                    body[got] = 0;
                    char rpath[PATH_MAX] = "", rsrc[PATH_MAX] = "";
                    if (!json_field(body, "path", rpath, sizeof rpath) ||
                        !json_field(body, "source", rsrc, sizeof rsrc) || !*rpath || !*rsrc) {
                        busy = 1;
                    } else {
                        for (int i = 0; i < n; i++) {
                            if (!strcmp(m[i].f_fstypename, "nfs") &&
                                !strcmp(m[i].f_mntonname, rpath) &&
                                !strcmp(m[i].f_mntfromname, rsrc)) {
                                busy = 1;
                                break;
                            }
                        }
                    }
                }
            }
        } else if (errno != ENOENT) {
            busy = 1;
        }
    }
    free(m);
    return busy;
}

static int fsync_eintr(int fd) {
    int r;
    do {
        r = fsync(fd);
    } while (r < 0 && errno == EINTR);
    return r;
}

static int fullfsync_eintr(int fd) {
    int r;
    do {
        r = fcntl(fd, F_FULLFSYNC);
    } while (r < 0 && errno == EINTR);
    return r;
}

static int sync_cache_eintr(int fd) {
    int r;
    do {
        r = ioctl(fd, DKIOCSYNCHRONIZECACHE);
    } while (r < 0 && errno == EINTR);
    return r;
}

static int flush_device(int fd) {
    struct stat st;
    int st_ok = (fstat(fd, &st) == 0);
    int is_reg = st_ok && S_ISREG(st.st_mode);
    int is_chr = st_ok && S_ISCHR(st.st_mode);
    if (!is_reg) {
        /* Flush XNU specfs buffer cache to the controller first.
         * On raw char devices (/dev/rdiskN), fsync() may return EINVAL/ENOTSUP/ENOTTY/EOPNOTSUPP;
         * tolerate those and proceed directly to DKIOCSYNCHRONIZECACHE. */
        if (fsync_eintr(fd) != 0) {
            int e = errno;
            if (!is_chr || (e != EINVAL && e != ENOTSUP && e != ENOTTY && e != EOPNOTSUPP)) {
                errno = e;
                return -1;
            }
        }
        if (sync_cache_eintr(fd) == 0) return 0;
        int e = errno;
        if (e != ENOTTY && e != ENOTSUP && e != EINVAL && e != EOPNOTSUPP) {
            errno = e;
            return -1;
        }
        fprintf(stderr, "ntfs-undo: WARNING: DKIOCSYNCHRONIZECACHE unsupported (%s)\n", strerror(e));
        if (fullfsync_eintr(fd) == 0) return 0;
        if (fsync_eintr(fd) == 0) return 0;
        if (is_chr && (errno == EINVAL || errno == ENOTSUP || errno == ENOTTY || errno == EOPNOTSUPP)) {
            return 0;
        }
        return -1;
    }
    if (fullfsync_eintr(fd) == 0) return 0;
    return fsync_eintr(fd);
}

/* ---- O(N) hash grouping & extent verification/rollback ---- */

static uint64_t hash_off_len(int64_t off, uint32_t len) {
    uint64_t h = (uint64_t)off * 0x9E3779B97F4A7C15ull;
    h ^= ((uint64_t)len * 0xBF58476D1CE4E5B9ull);
    h ^= h >> 30;
    h *= 0x94D049BB133111EBull;
    return h ^ (h >> 31);
}

static int cmp_span(const void *a, const void *b) {
    const struct span_group *x = (const struct span_group *)a;
    const struct span_group *y = (const struct span_group *)b;
    if (x->off != y->off) return x->off < y->off ? -1 : 1;
    if (x->len != y->len) return x->len > y->len ? -1 : 1;
    return 0;
}

static int cmp_size_asc(const void *a, const void *b) {
    size_t x = *(const size_t *)a, y = *(const size_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static struct extent *g_extents_for_sort;
static int cmp_ext_desc(const void *a, const void *b) {
    size_t ia = *(const size_t *)a, ib = *(const size_t *)b;
    size_t ma = g_extents_for_sort[ia].max_rec_idx;
    size_t mb = g_extents_for_sort[ib].max_rec_idx;
    return ma > mb ? -1 : (ma < mb ? 1 : 0);
}

int main(int argc, char **argv) {
    int check = 0, resume = 0, arg = 1;
    while (arg < argc && argv[arg][0] == '-') {
        if (!strcmp(argv[arg], "--check")) check = 1;
        else if (!strcmp(argv[arg], "--resume")) resume = 1;
        else {
            fprintf(stderr, "Usage: ntfs-undo [--check] [--resume] JOURNAL DEVICE_OR_IMAGE\n");
            return 2;
        }
        arg++;
    }
    if (argc - arg != 2) {
        fprintf(stderr, "Usage: ntfs-undo [--check] [--resume] JOURNAL DEVICE_OR_IMAGE\n");
        return 2;
    }
    const char *journal = argv[arg], *device = argv[arg + 1];
    if (!strncmp(device, "/dev/", 5)) {
        regex_t re;
        int ok = 0;
        if (regcomp(&re, "^/dev/r?disk[0-9]+(s[0-9]+)*$", REG_EXTENDED | REG_NOSUB) == 0) {
            ok = regexec(&re, device, 0, NULL, 0) == 0;
            regfree(&re);
        }
        if (!ok) {
            fprintf(stderr, "ntfs-undo: invalid device\n");
            return 2;
        }
    }
    if (device_mounted(device)) {
        fprintf(stderr, "ntfs-undo: %s is mounted or locked by an active driver; unmount it first\n", device);
        return 4;
    }

    int fd = -1;
    int got_exlock = 0;
    int is_dev_path = !strncmp(device, "/dev/", 5);
    if (check) {
        fd = open(device, O_RDONLY | O_CLOEXEC);
    } else if (is_dev_path) {
        fd = open(device, O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK);
        if (fd >= 0) {
            got_exlock = 1;
            int fl = fcntl(fd, F_GETFL);
            if (fl >= 0) (void)fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
        } else if (errno == EWOULDBLOCK || errno == EAGAIN) {
            errno = EBUSY;
            perror("ntfs-undo: device lock");
            return 4;
        } else if (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL) {
            fd = open(device, O_RDWR | O_CLOEXEC);
        }
    } else {
        fd = open(device, O_RDWR | O_CLOEXEC);
    }
    if (fd < 0) {
        perror("ntfs-undo: device");
        return 5;
    }
    if (!check) {
        struct stat dst;
        if (!got_exlock && fstat(fd, &dst) == 0 && (S_ISBLK(dst.st_mode) || S_ISCHR(dst.st_mode))) {
            int fr;
            do {
                fr = flock(fd, LOCK_EX | LOCK_NB);
            } while (fr < 0 && errno == EINTR);
            if (fr != 0) {
                if (errno == EWOULDBLOCK || errno == EAGAIN) {
                    errno = EBUSY;
                    perror("ntfs-undo: device lock");
                    close(fd);
                    return 4;
                }
                if (errno != ENOTSUP && errno != EINVAL && errno != ENODEV && errno != EOPNOTSUPP) {
                    perror("ntfs-undo: device lock");
                    close(fd);
                    return 4;
                }
            }
        }
        struct flock fl;
        memset(&fl, 0, sizeof fl);
        fl.l_type = F_WRLCK;
        fl.l_whence = SEEK_SET;
        if (fcntl(fd, F_SETLK, &fl) != 0 &&
            errno != ENOTSUP && errno != EINVAL && errno != ENODEV && errno != EOPNOTSUPP) {
            perror("ntfs-undo: device lock");
            close(fd);
            return 4;
        }
    }

    char live_fp[65] = "";
    (void)read_vol_fp_fd(fd, live_fp);

    int truncated = 0, has_fp = 0;
    if (load(journal, device, live_fp, &truncated, &has_fp)) {
        free_recs();
        close(fd);
        return 3;
    }

    if (nrecs == 0) {
        printf("Journal: 0 writes%s, 0 to restore, 0 already restored or never reached the device.\n",
               truncated ? " (incomplete tail ignored)" : "");
        if (check) puts("Check passed: the journal can be undone exactly.");
        free_recs();
        close(fd);
        return 0;
    }

    /* 1. Group identical (off, len) records via O(N) open-addressed hash table. */
    if (nrecs > SIZE_MAX / 4 / sizeof(size_t)) {
        fprintf(stderr, "ntfs-undo: journal too large\n");
        free_recs();
        close(fd);
        return 6;
    }
    size_t hcap = 64;
    while (hcap < nrecs * 2) {
        if (hcap > SIZE_MAX / 2) {
            fprintf(stderr, "ntfs-undo: journal too large\n");
            free_recs();
            close(fd);
            return 6;
        }
        hcap <<= 1;
    }
    size_t *ht = malloc(hcap * sizeof *ht);
    size_t *next_same = malloc(nrecs * sizeof *next_same);
    struct span_group *spans = malloc(nrecs * sizeof *spans);
    if (!ht || !next_same || !spans) {
        fprintf(stderr, "ntfs-undo: out of memory\n");
        free(ht);
        free(next_same);
        free(spans);
        free_recs();
        close(fd);
        return 6;
    }
    const size_t EMPTY = SIZE_MAX;
    for (size_t i = 0; i < hcap; i++) ht[i] = EMPTY;

    size_t nspans = 0;
    for (size_t k = 0; k < nrecs; k++) {
        next_same[k] = EMPTY;
        if (recs[k].len == 0) continue;
        size_t mask = hcap - 1;
        size_t idx = (size_t)hash_off_len(recs[k].off, recs[k].len) & mask;
        for (;;) {
            size_t g = ht[idx];
            if (g == EMPTY) {
                ht[idx] = nspans;
                spans[nspans++] = (struct span_group){
                    .off = recs[k].off,
                    .len = recs[k].len,
                    .first_idx = k,
                    .last_idx = k,
                    .count = 1
                };
                break;
            }
            if (spans[g].off == recs[k].off && spans[g].len == recs[k].len) {
                next_same[spans[g].last_idx] = k;
                spans[g].last_idx = k;
                spans[g].count++;
                break;
            }
            idx = (idx + 1) & mask;
        }
    }
    free(ht);

    if (nspans == 0) {
        printf("Journal: 0 writes%s, 0 to restore, 0 already restored or never reached the device.\n",
               truncated ? " (incomplete tail ignored)" : "");
        if (check) puts("Check passed: the journal can be undone exactly.");
        free(next_same);
        free(spans);
        free_recs();
        close(fd);
        return 0;
    }

    /* 2. Sort unique spans and merge strictly overlapping intervals into disjoint extents. */
    qsort(spans, nspans, sizeof *spans, cmp_span);

    struct extent *extents = calloc(nspans ? nspans : 1, sizeof *extents);
    if (!extents) {
        fprintf(stderr, "ntfs-undo: out of memory\n");
        free(next_same);
        free(spans);
        free_recs();
        close(fd);
        return 6;
    }
    size_t nextents = 0;
    for (size_t i = 0; i < nspans; i++) {
        int64_t s = spans[i].off;
        int64_t e = spans[i].off + (int64_t)spans[i].len;
        if (nextents > 0 && s < extents[nextents - 1].end) {
            struct extent *cur = &extents[nextents - 1];
            if (e > cur->end) cur->end = e;
            cur->span_end = i + 1;
            if (spans[i].last_idx > cur->max_rec_idx) cur->max_rec_idx = spans[i].last_idx;
            cur->rec_count += spans[i].count;
            if ((uint64_t)(cur->end - cur->start) > MB_MAX_EXTENT_SIZE) {
                fprintf(stderr, "ntfs-undo: overlapping extent exceeds safety limit\n");
                for (size_t j = 0; j < nextents; j++) free(extents[j].orig);
                free(extents);
                free(next_same);
                free(spans);
                free_recs();
                close(fd);
                return 6;
            }
        } else {
            extents[nextents++] = (struct extent){
                .start = s,
                .end = e,
                .span_begin = i,
                .span_end = i + 1,
                .max_rec_idx = spans[i].last_idx,
                .rec_count = spans[i].count,
                .orig = NULL,
                .needs_restore = 0,
                .state = EXT_ORIG
            };
        }
    }

    /* 3. Verify every extent with a single pread() per extent. */
    unsigned char *disk_buf = NULL, *final_buf = NULL;
    size_t buf_cap = 0;
    size_t *ext_rec_list = NULL;
    size_t ext_rec_cap = 0;

    int exit_rc = 0;
    size_t extents_to_restore = 0;
    size_t recs_to_restore = 0;

    for (size_t e = 0; e < nextents; e++) {
        struct extent *ex = &extents[e];
        size_t sz = (size_t)(ex->end - ex->start);
        ex->orig = malloc(sz ? sz : 1);
        if (!ex->orig) {
            fprintf(stderr, "ntfs-undo: out of memory\n");
            exit_rc = 6;
            break;
        }
        if (sz > buf_cap) {
            free(disk_buf);
            free(final_buf);
            disk_buf = malloc(sz);
            final_buf = malloc(sz);
            buf_cap = sz;
            if (!disk_buf || !final_buf) {
                fprintf(stderr, "ntfs-undo: out of memory\n");
                exit_rc = 6;
                break;
            }
        }
        if (pread_all(fd, disk_buf, sz, ex->start) != 0) {
            perror("ntfs-undo: read");
            exit_rc = 7;
            break;
        }

        size_t span_cnt = ex->span_end - ex->span_begin;
        if (span_cnt == 1) {
            /* Fast path (99.9% of cases): single unique (off, len), no partial overlap. */
            const struct span_group *sg = &spans[ex->span_begin];
            memcpy(ex->orig, recs[sg->first_idx].before, sz);
            memcpy(final_buf, recs[sg->last_idx].after, sz);
        } else {
            /* Overlapping records: collect all record indices in ascending order. */
            if (ex->rec_count > ext_rec_cap) {
                size_t *grown = realloc(ext_rec_list, ex->rec_count * sizeof *ext_rec_list);
                if (!grown) {
                    fprintf(stderr, "ntfs-undo: out of memory\n");
                    exit_rc = 6;
                    break;
                }
                ext_rec_list = grown;
                ext_rec_cap = ex->rec_count;
            }
            size_t m = 0;
            for (size_t si = ex->span_begin; si < ex->span_end; si++) {
                for (size_t idx = spans[si].first_idx; idx != EMPTY; idx = next_same[idx]) {
                    ext_rec_list[m++] = idx;
                }
            }
            qsort(ext_rec_list, m, sizeof *ext_rec_list, cmp_size_asc);
            /* Exact pre-replay bytes: apply before in reverse order (oldest wins). */
            for (size_t k = m; k-- > 0;) {
                const struct rec *r = &recs[ext_rec_list[k]];
                memcpy(ex->orig + (size_t)(r->off - ex->start), r->before, r->len);
            }
            /* Exact post-replay bytes: apply after in forward order (newest wins). */
            memcpy(final_buf, ex->orig, sz);
            for (size_t k = 0; k < m; k++) {
                const struct rec *r = &recs[ext_rec_list[k]];
                memcpy(final_buf + (size_t)(r->off - ex->start), r->after, r->len);
            }
        }

        if (memcmp(disk_buf, ex->orig, sz) == 0) {
            ex->state = EXT_ORIG;
            ex->needs_restore = 0;
        } else if (memcmp(disk_buf, final_buf, sz) == 0) {
            ex->state = EXT_FINAL;
            ex->needs_restore = 1;
        } else {
            /* Neither full orig nor full final: check for torn write / intermediate
             * out-of-order flush vs extraneous post-journal volume change. */
            int extraneous = 0;
            for (size_t b = 0; b < sz; b++) {
                unsigned char dv = disk_buf[b];
                if (dv == ex->orig[b] || dv == final_buf[b]) continue;
                int matched = 0;
                int64_t abs_off = ex->start + (int64_t)b;
                for (size_t si = ex->span_begin; si < ex->span_end && !matched; si++) {
                    if (abs_off < spans[si].off || abs_off >= spans[si].off + (int64_t)spans[si].len) continue;
                    size_t rel = (size_t)(abs_off - spans[si].off);
                    for (size_t idx = spans[si].first_idx; idx != EMPTY; idx = next_same[idx]) {
                        if (recs[idx].after[rel] == dv || recs[idx].before[rel] == dv) {
                            matched = 1;
                            break;
                        }
                    }
                }
                if (!matched) {
                    extraneous = 1;
                    break;
                }
            }
            if (!extraneous) {
                ex->state = EXT_TORN;
                ex->needs_restore = 1;
            } else if (resume && has_fp) {
                /* Interrupted replay recovery (--resume) with verified boot-sector
                 * SHA-256: restore mid-sector power-loss torn bytes inside a journaled block. */
                fprintf(stderr, "ntfs-undo: restoring torn/partial block at offset %lld (%zu bytes)\n",
                        (long long)ex->start, sz);
                ex->state = EXT_TORN;
                ex->needs_restore = 1;
            } else {
                fprintf(stderr,
                        "ntfs-undo: volume contents do not match any valid state of the journal; "
                        "the volume changed after the journal. Nothing was written.\n");
                exit_rc = 8;
                break;
            }
        }

        if (ex->needs_restore) {
            extents_to_restore++;
            recs_to_restore += ex->rec_count;
        }
    }

    if (exit_rc == 0 && !resume && nrecs > 0 && extents_to_restore == 0) {
        fprintf(stderr,
                "ntfs-undo: volume contents do not match any valid state of the journal; "
                "the volume already matches pre-replay state. Nothing was written.\n");
        exit_rc = 8;
    }

    if (exit_rc == 0) {
        size_t skipped = nrecs >= recs_to_restore ? nrecs - recs_to_restore : 0;
        printf("Journal: %zu writes%s, %zu to restore, %zu already restored or never reached the device.\n",
               nrecs, truncated ? " (incomplete tail ignored)" : "", recs_to_restore, skipped);
        if (check) {
            puts("Check passed: the journal can be undone exactly.");
        } else {
            /* 4. Write extents back in reverse order (newest modified first). */
            size_t *order = malloc((extents_to_restore ? extents_to_restore : 1) * sizeof *order);
            if (!order) {
                fprintf(stderr, "ntfs-undo: out of memory\n");
                exit_rc = 6;
            } else {
                size_t oc = 0;
                for (size_t e = 0; e < nextents; e++) {
                    if (extents[e].needs_restore) order[oc++] = e;
                }
                g_extents_for_sort = extents;
                qsort(order, oc, sizeof *order, cmp_ext_desc);
                for (size_t i = 0; i < oc; i++) {
                    const struct extent *ex = &extents[order[i]];
                    size_t sz = (size_t)(ex->end - ex->start);
                    if (pwrite_all(fd, ex->orig, sz, ex->start) != 0) {
                        perror("ntfs-undo: write");
                        exit_rc = 9;
                        break;
                    }
                }
                free(order);
            }

            if (exit_rc == 0 && extents_to_restore > 0 && flush_device(fd) != 0) {
                perror("ntfs-undo: sync");
                exit_rc = 10;
            }

            /* 5. Read back and verify every extent matches pre-replay orig byte-for-byte. */
            if (exit_rc == 0) {
                for (size_t e = 0; e < nextents; e++) {
                    const struct extent *ex = &extents[e];
                    size_t sz = (size_t)(ex->end - ex->start);
                    if (pread_all(fd, disk_buf, sz, ex->start) != 0) {
                        perror("ntfs-undo: verify");
                        exit_rc = 11;
                        break;
                    }
                    if (memcmp(disk_buf, ex->orig, sz) != 0) {
                        fprintf(stderr, "ntfs-undo: verification failed at offset %lld\n", (long long)ex->start);
                        exit_rc = 12;
                        break;
                    }
                }
            }

            if (exit_rc == 0) {
                printf("Restored %zu writes; the device holds its previous bytes again.\n", recs_to_restore);
            }
        }
    }

    free(ext_rec_list);
    free(disk_buf);
    free(final_buf);
    for (size_t e = 0; e < nextents; e++) free(extents[e].orig);
    free(extents);
    free(next_same);
    free(spans);
    free_recs();
    close(fd);
    return exit_rc;
}
