// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge NTFS preflight with safe journal recovery.
 * Logfile checks adapted from Tuxera NTFS-3G libntfs-3g/volume.c:
 *   Copyright (c) 2000-2006 Anton Altaparmakov
 *   Copyright (c) 2002-2009 Szabolcs Szakacsits
 *   Copyright (c) 2004-2005 Richard Russon
 *   Copyright (c) 2010      Jean-Pierre Andre
 * Adapted and modified by MountBridge Contributors (2026-12-10).
 * Copyright (C) 2026 MountBridge Contributors.
 *
 * All checks use an NTFS_MNT_RDONLY mount. Two recoveries may write, and only
 * while the volume is not marked dirty, Windows is not hibernated, no fast
 * startup metadata is cached and the device is not mounted or locked by an
 * active mb-guard driver:
 *
 *  1. Unreplayable journal (no valid restart page in a non-empty $LogFile):
 *     $LogFile is filled with 0xff, the state NTFS-3G's ntfs_logfile_reset()
 *     produces. Chunked, synced and resumable within a time budget.
 *
 *  2. Pending Windows journal (valid restart page, changes not yet applied):
 *     ntfs-replay (NTFS-3G ntfsrecover) first simulates the replay read-only,
 *     then applies the committed Windows transactions with every device write
 *     recorded first in a durable undo journal under /var/db/local.mountbridge/.
 *     Persistent replay state (replay-<sha256_fp>.json) is stored durably in
 *     /var/db/local.mountbridge/ (root 0700, F_FULLFSYNC + directory fsync) keyed
 *     by the SHA-256 boot-sector fingerprint so automatic rollback survives
 *     power loss, /var/run wipes, and BSD device renumbering (disk6s2 -> disk9s2).
 *     A live mirror and flock lock remain in /var/run/local.mountbridge/ for
 *     waitForActiveNTFSReplay() compatibility. */

#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <libproc.h>
#include <limits.h>
#include <regex.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <ntfs-3g/types.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/logfile.h>
#include <ntfs-3g/endians.h>
#include <ntfs-3g/logging.h>
#include <ntfs-3g/device.h>
#include <ntfs-3g/attrib.h>
#include <ntfs-3g/inode.h>

#define NO_RESTART_PAGES "Did not find any restart pages in $LogFile and it was not empty"
#define PROGRESS_MARKER "NTFS journal cleanup in progress"
#define CHUNK (1024 * 1024)
#define RECEIPTS "/var/run/local.mountbridge"
#define UNDO_DIR "/var/db/local.mountbridge"
#define BUSY_TEXT "Cannot read NTFS metadata: Resource busy"
#define MB_UNDO_MAGIC "MBUNDO1\n"
#define MB_REC_MAGIC "MBREC1\n"
#define MB_UNDO_MAX_REC_LEN (16u << 20)
#define UNDO_KEEP_MAX 5
#define UNDO_MAX_AGE_SECS (7 * 24 * 3600)

enum log_state { LOG_INVALID, LOG_CLEAN, LOG_PENDING, LOG_CACHED, LOG_UNREPLAYABLE };
struct report {
    int open_errno, dirty, hibernated, close_error;
    enum log_state log;
};

static char captured[8192];
static size_t captured_len;
static int capture(const char *function, const char *file, int line, u32 level, void *data, const char *format, va_list args) {
    (void)function;
    (void)file;
    (void)line;
    (void)level;
    (void)data;
    if (captured_len + 1 < sizeof(captured)) {
        int n = vsnprintf(captured + captured_len, sizeof(captured) - captured_len, format, args);
        if (n > 0)
            captured_len = captured_len + (size_t)n < sizeof(captured) ? captured_len + (size_t)n : sizeof(captured) - 1;
    }
    return 0;
}
static void capture_reset(void) {
    captured_len = 0;
    captured[0] = 0;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_UPTIME_RAW, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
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

static int flush_fd_eintr(int fd) {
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
static int is_device(const char *path) { return strncmp(path, "/dev/", 5) == 0; }
static int valid_device(const char *path) {
    regex_t re;
    int ok = 0;
    if (regcomp(&re, "^/dev/disk[0-9]+(s[0-9]+)*$", REG_EXTENDED | REG_NOSUB) == 0) {
        ok = regexec(&re, path, 0, NULL, 0) == 0;
        regfree(&re);
    }
    return ok;
}

static void close_extra_fds(int keep1, int keep2) {
    DIR *d = opendir("/dev/fd");
    if (d) {
        int dfd = dirfd(d);
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            char *end = NULL;
            long fd = strtol(de->d_name, &end, 10);
            if (end == de->d_name || *end != '\0' || fd < 3 || fd > INT_MAX) continue;
            if ((int)fd == dfd || (int)fd == keep1 || (int)fd == keep2) continue;
            close((int)fd);
        }
        closedir(d);
        return;
    }
    long maxfd = sysconf(_SC_OPEN_MAX);
    if (maxfd < 256 || maxfd > 65536) maxfd = 4096;
    for (int fd = 3; fd < (int)maxfd; fd++) {
        if (fd != keep1 && fd != keep2) close(fd);
    }
}

/* Classifies the journal exactly as libntfs-3g does for a read-write mount. */
static enum log_state classify_log(ntfs_attr *na) {
    RESTART_PAGE_HEADER *rp = NULL;
    enum log_state state = LOG_INVALID;
    capture_reset();
    if (ntfs_check_logfile(na, &rp)) state = ntfs_is_logfile_clean(na, rp) ? LOG_CLEAN : LOG_PENDING;
    else if (strstr(captured, NO_RESTART_PAGES)) state = LOG_UNREPLAYABLE;
    if (rp && sle16_to_cpu(rp->major_ver) == 2 && sle16_to_cpu(rp->minor_ver) == 0) state = LOG_CACHED;
    free(rp);
    return state;
}

static void inspect(const char *device, struct report *r) {
    memset(r, 0, sizeof *r);
    r->log = LOG_INVALID;
    ntfs_volume *v = ntfs_mount(device, NTFS_MNT_RDONLY);
    if (!v) {
        r->open_errno = errno ? errno : EIO;
        return;
    }
    r->dirty = (v->flags & VOLUME_IS_DIRTY) != 0;
    r->hibernated = ntfs_volume_check_hiberfile(v, 1) < 0;
    ntfs_inode *ni = ntfs_inode_open(v, FILE_LogFile);
    ntfs_attr *na = ni ? ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0) : NULL;
    if (na) {
        r->log = classify_log(na);
        ntfs_attr_close(na);
    }
    if (ni && ntfs_inode_close(ni)) r->close_error = 25;
    if (ntfs_umount(v, FALSE)) r->close_error = 26;
}

/* ---- proper character-by-character JSON object field parser ---- */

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

/* SHA-256 of the 512-byte NTFS boot sector as 64 lowercase hex characters.
 * Fail-closed: returns 0 (and empties out) if the boot sector cannot be read or
 * does not carry the NTFS OEM signature. */
static int read_vol_fp(const char *device, char *out, size_t size) {
    if (!out || size < 65) return 0;
    out[0] = '\0';
    int fd = open(device, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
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

/* Check whether mb-guard currently holds <dir>/dev-<key>.lock. */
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

/* A mounted device or an active MountBridge local NTFS mount / mb-guard lock must never be written here. */
static int device_in_use(const char *device) {
    struct statfs *m = NULL;
    int n = getmntinfo_r_np(&m, MNT_NOWAIT);
    if (n <= 0 || !m) {
        free(m);
        return 1;
    }
    int busy = 0;
    char raw[PATH_MAX] = "";
    if (is_device(device)) snprintf(raw, sizeof raw, "/dev/r%s", device + 5);
    for (int i = 0; i < n && !busy; i++) {
        if (!strcmp(m[i].f_mntfromname, device) || (*raw && !strcmp(m[i].f_mntfromname, raw))) busy = 1;
    }
    /* Check per-device mb-guard flock (covers driver + mbcache flush even without a receipt). */
    if (!busy) {
        if (is_device(device)) {
            const char *bsd = device + 5;
            const char *rdir = RECEIPTS;
            if (geteuid() != 0 && getenv("MOUNTBRIDGE_TEST_STATE")) rdir = getenv("MOUNTBRIDGE_TEST_STATE");
            if (dev_lock_held(rdir, bsd)) busy = 1;
        } else if (geteuid() != 0 && getenv("MOUNTBRIDGE_TEST_STATE")) {
            char copy[PATH_MAX];
            snprintf(copy, sizeof copy, "%s", device);
            if (dev_lock_held(getenv("MOUNTBRIDGE_TEST_STATE"), basename(copy))) busy = 1;
        }
    }
    if (!busy && is_device(device)) {
        char receipt[PATH_MAX];
        struct stat st;
        snprintf(receipt, sizeof receipt, RECEIPTS "/mount-%s.json", device + 5);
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
                        int active = 0;
                        for (int i = 0; i < n; i++) {
                            if (!strcmp(m[i].f_fstypename, "nfs") &&
                                !strcmp(m[i].f_mntonname, rpath) &&
                                !strcmp(m[i].f_mntfromname, rsrc)) {
                                active = 1;
                                break;
                            }
                        }
                        if (active) busy = 1;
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

/* 0 complete, 1 stopped by the time budget, -1 error (errno set). */
static int fill_journal(const char *device, double deadline, s64 *done, s64 *total) {
    ntfs_volume *v = ntfs_mount(device, NTFS_MNT_FORENSIC | NTFS_MNT_EXCLUSIVE);
    if (!v) return -1;
    int rc = -1, err = EIO;
    u8 *ff = NULL, *cur = NULL;
    ntfs_inode *ni = ntfs_inode_open(v, FILE_LogFile);
    ntfs_attr *na = ni ? ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0) : NULL;
    if (!na || !NAttrNonResident(na) || (v->flags & VOLUME_IS_DIRTY) || ntfs_volume_check_hiberfile(v, 0) < 0 ||
        classify_log(na) != LOG_UNREPLAYABLE) {
        err = EAGAIN;
        goto out;
    }
    ff = malloc(CHUNK);
    cur = malloc(CHUNK);
    if (!ff || !cur) {
        err = ENOMEM;
        goto out;
    }
    memset(ff, 0xff, CHUNK);
    *total = na->data_size;
    *done = 0;
    rc = 0;
    int wrote = 0;
    for (s64 pos = 0; pos < na->data_size;) {
        s64 count = na->data_size - pos < CHUNK ? na->data_size - pos : CHUNK;
        if (ntfs_attr_pread(na, pos, count, cur) != count) {
            err = errno ? errno : EIO;
            rc = -1;
            break;
        }
        if (memcmp(cur, ff, (size_t)count)) {
            if (wrote && now() >= deadline) {
                rc = 1;
                break;
            }
            if (ntfs_attr_pwrite(na, pos, count, ff) != count || v->dev->d_ops->sync(v->dev)) {
                err = errno ? errno : EIO;
                rc = -1;
                break;
            }
            wrote = 1;
        }
        pos += count;
        *done = pos;
    }
out:
    free(ff);
    free(cur);
    if (na) ntfs_attr_close(na);
    if (ni && ntfs_inode_close(ni) && rc == 0) {
        err = errno ? errno : EIO;
        rc = -1;
    }
    if (ntfs_umount(v, FALSE) && rc == 0) {
        err = errno ? errno : EIO;
        rc = -1;
    }
    if (rc < 0) errno = err;
    return rc;
}

/* Root-owned note so MountBridge can tell the user what was changed. */
static void write_note(const char *device, const char *kind, s64 bytes, long long writes) {
    if (!is_device(device) || getuid() != 0) return;
    struct stat st;
    if (lstat(RECEIPTS, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != 0 || (st.st_mode & 022)) return;
    char path[PATH_MAX], tmp[PATH_MAX];
    snprintf(path, sizeof path, RECEIPTS "/journal-%s.json", device + 5);
    snprintf(tmp, sizeof tmp, RECEIPTS "/.journal-%s.%d", device + 5, (int)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char body[320];
    int n = snprintf(body, sizeof body,
                     "{\"device\":\"%s\",\"time\":%ld,\"bytes\":%lld,\"kind\":\"%s\",\"writes\":%lld}\n",
                     device + 5, (long)time(NULL), (long long)bytes, kind, writes);
    int ok = (n > 0 && write(fd, body, (size_t)n) == n && fchmod(fd, 0644) == 0);
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) unlink(tmp);
}

static int verdict(const struct report *r, int quiet_log) {
    int result = 0;
    if (r->log == LOG_PENDING) {
        fprintf(stderr, "NTFS transaction log is not clean: pending Windows changes require safe removal in Windows.\n");
        result = 23;
    }
    if (r->log == LOG_INVALID) {
        fprintf(stderr, "NTFS transaction log is not clean: journal could not be verified (run chkdsk in Windows).\n");
        result = 23;
    }
    if (r->log == LOG_UNREPLAYABLE && !quiet_log) {
        fprintf(stderr, "NTFS transaction log is not clean: journal is damaged and contains no Windows data (check-only mode).\n");
        result = 23;
    }
    if (r->dirty) {
        fprintf(stderr, "NTFS dirty flag is set: volume marked for chkdsk in Windows.\n");
        result = 21;
    }
    if (r->log == LOG_CACHED) {
        fprintf(stderr, "Windows cached metadata present: Fast Startup left volume locked for writing.\n");
        result = 24;
    }
    if (r->hibernated) {
        fprintf(stderr, "Windows hibernation check failed: Windows hibernation is active on this volume.\n");
        result = 22;
    }
    if (r->close_error) result = r->close_error;
    return result;
}

/* ---------- Windows journal replay (persistent /var/db state + /var/run live mirror) ---------- */

struct replay_paths {
    char key[256];
    char fp[65];
    char run_dir[PATH_MAX];
    char db_dir[PATH_MAX];
    char status[PATH_MAX];      /* authoritative durable: <db_dir>/replay-<fp>.json */
    char live_status[PATH_MAX]; /* live mirror for waitForActiveNTFSReplay: <run_dir>/replay-<key>.json */
    char lock[PATH_MAX];        /* <run_dir>/replay-<key>.lock */
    char fp_lock[PATH_MAX];     /* <db_dir>/replay-<fp>.lock (volume-identity lock) */
    char log[PATH_MAX];         /* <db_dir>/replay-<fp>.log */
    char undo_dir[PATH_MAX];    /* <db_dir> */
    char self[PATH_MAX];
    char replay[PATH_MAX];
    char undo[PATH_MAX];
};

struct replay_status {
    char state[32], reason[512], undo[PATH_MAX], fp[96];
    long time;
    long long writes;
};

static int safe_dir(const char *path, int create, mode_t mode) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno != ENOENT || !create || mkdir(path, mode) != 0 || lstat(path, &st) != 0) return 0;
    }
    if (!S_ISDIR(st.st_mode)) return 0;
    if (geteuid() == 0 && (st.st_uid != 0 || (st.st_mode & 022) != 0)) return 0;
    return 1;
}

/* A program run as root must be root-owned and writable only by root,
 * and every ancestor directory up to '/' must be root-owned, non-symlink, and non-group/world-writable. */
static int trusted_tool(const char *path) {
    if (!path || path[0] != '/') return 0;
    struct stat st;
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || !(st.st_mode & S_IXUSR)) return 0;
    if (geteuid() != 0) return 1;
    if (st.st_uid != 0 || (st.st_mode & 022) != 0) return 0;
    char dir[PATH_MAX];
    int n = snprintf(dir, sizeof dir, "%s", path);
    if (n <= 0 || (size_t)n >= sizeof dir) return 0;
    for (;;) {
        char *slash = strrchr(dir, '/');
        if (!slash) return 0;
        if (slash == dir) {
            return safe_dir("/", 0, 0);
        }
        *slash = '\0';
        if (!safe_dir(dir, 0, 0)) return 0;
    }
}

/* Paths for one device or image. Returns 0 when replay cannot run safely here
 * (including fail-closed when the NTFS boot-sector SHA-256 cannot be read).
 * When create_db == 0, never creates db_dir (strictly read-only). */
static int replay_setup_ex(const char *device, const char *argv0, struct replay_paths *p, int create_db) {
    memset(p, 0, sizeof *p);
    char self_raw[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), self_raw, sizeof self_raw) > 0) {
        if (!realpath(self_raw, p->self)) return 0;
    } else {
        if (!argv0 || !realpath(argv0, p->self)) return 0;
    }
    char dir[PATH_MAX];
    snprintf(dir, sizeof dir, "%s", p->self);
    char *bin = dirname(dir);
    snprintf(p->replay, sizeof p->replay, "%s/ntfs-replay", bin);
    snprintf(p->undo, sizeof p->undo, "%s/ntfs-undo", bin);
    const char *test_tool = getenv("MOUNTBRIDGE_TEST_REPLAY_TOOL");
    if (test_tool && geteuid() != 0) snprintf(p->replay, sizeof p->replay, "%s", test_tool);
    if (!trusted_tool(p->self) || !trusted_tool(p->replay) || !trusted_tool(p->undo)) return 0;

    /* Fail-closed: require valid NTFS boot-sector SHA-256 fingerprint. */
    if (!read_vol_fp(device, p->fp, sizeof p->fp)) return 0;

    char copy[PATH_MAX];
    snprintf(copy, sizeof copy, "%s", device);
    snprintf(p->key, sizeof p->key, "%s", basename(copy));
    if (geteuid() == 0) {
        if (!is_device(device)) return 0;
        snprintf(p->run_dir, sizeof p->run_dir, RECEIPTS);
        snprintf(p->db_dir, sizeof p->db_dir, UNDO_DIR);
        snprintf(p->undo_dir, sizeof p->undo_dir, UNDO_DIR);
        if (!safe_dir(p->run_dir, 0, 0) || !safe_dir(p->db_dir, create_db, 0700)) return 0;
    } else {
        const char *state = getenv("MOUNTBRIDGE_TEST_STATE");
        const char *db = getenv("MOUNTBRIDGE_TEST_DB");
        if (state) snprintf(p->run_dir, sizeof p->run_dir, "%s", state);
        else if (!is_device(device)) {
            snprintf(copy, sizeof copy, "%s", device);
            snprintf(p->run_dir, sizeof p->run_dir, "%s", dirname(copy));
        } else return 0;
        snprintf(p->db_dir, sizeof p->db_dir, "%s", db && *db ? db : p->run_dir);
        snprintf(p->undo_dir, sizeof p->undo_dir, "%s", p->db_dir);
        if (!safe_dir(p->run_dir, 0, 0) || !safe_dir(p->db_dir, create_db, 0700)) return 0;
    }
    snprintf(p->status, sizeof p->status, "%s/replay-%s.json", p->db_dir, p->fp);
    snprintf(p->live_status, sizeof p->live_status, "%s/replay-%s.json", p->run_dir, p->key);
    snprintf(p->lock, sizeof p->lock, "%s/replay-%s.lock", p->run_dir, p->key);
    snprintf(p->fp_lock, sizeof p->fp_lock, "%s/replay-%s.lock", p->db_dir, p->fp);
    snprintf(p->log, sizeof p->log, "%s/replay-%s.log", p->db_dir, p->fp);
    return 1;
}

static int replay_setup(const char *device, const char *argv0, struct replay_paths *p) {
    return replay_setup_ex(device, argv0, p, 1);
}

static void json_escape(char *out, size_t size, const char *in) {
    size_t o = 0;
    for (; *in && o + 7 < size; in++) {
        unsigned char c = (unsigned char)*in;
        if (c == '"' || c == '\\') {
            out[o++] = '\\';
            out[o++] = (char)c;
        } else if (c < 0x20) {
            o += (size_t)snprintf(out + o, size - o, "\\u%04x", c);
        } else {
            out[o++] = (char)c;
        }
    }
    out[o] = 0;
}

static void fsync_parent_dir(const char *path) {
    char dir[PATH_MAX];
    snprintf(dir, sizeof dir, "%s", path);
    char *slash = strrchr(dir, '/');
    if (!slash) return;
    if (slash == dir) slash[1] = '\0';
    else *slash = '\0';
    int dfd = open(dir, O_RDONLY | O_CLOEXEC);
    if (dfd >= 0) {
        (void)flush_fd_eintr(dfd);
        close(dfd);
    }
}

static int atomic_write_json(const char *path, const char *body, size_t len, mode_t mode, int durable_dir) {
    char tmp[PATH_MAX];
    int tn = snprintf(tmp, sizeof tmp, "%s.%d.tmp", path, (int)getpid());
    if (tn <= 0 || (size_t)tn >= sizeof tmp) {
        errno = ENAMETOOLONG;
        return -1;
    }
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode);
    if (fd < 0) return -1;
    size_t written = 0;
    int ok = 1;
    while (written < len) {
        ssize_t w = write(fd, body + written, len - written);
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = 0;
            break;
        }
        if (w == 0) {
            ok = 0;
            break;
        }
        written += (size_t)w;
    }
    if (ok && fchmod(fd, mode) != 0) ok = 0;
    if (ok && flush_fd_eintr(fd) != 0) ok = 0;
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) {
        unlink(tmp);
        return -1;
    }
    if (durable_dir) fsync_parent_dir(path);
    return 0;
}

static int save_status(const struct replay_paths *p, const char *state, const char *reason,
                       const char *undo, long long writes, const char *fp) {
    char k[512], r[1100], u[PATH_MAX * 2], f[192], body[4096];
    json_escape(k, sizeof k, p->key);
    json_escape(r, sizeof r, reason ? reason : "");
    json_escape(u, sizeof u, undo ? undo : "");
    json_escape(f, sizeof f, fp ? fp : "");
    int n = snprintf(body, sizeof body,
                     "{\"device\":\"%s\",\"state\":\"%s\",\"time\":%ld,\"writes\":%lld,"
                     "\"undo\":\"%s\",\"reason\":\"%s\",\"fp\":\"%s\"}\n",
                     k, state, (long)time(NULL), writes, u, r, f);
    if (n <= 0 || (size_t)n >= sizeof body) {
        errno = ENAMETOOLONG;
        return -1;
    }
    /* Authoritative persistent status in /var/db/local.mountbridge/ (F_FULLFSYNC + dir fsync). */
    mode_t db_mode = geteuid() == 0 ? 0600 : 0644;
    if (atomic_write_json(p->status, body, (size_t)n, db_mode, 1) != 0) {
        return -1;
    }
    /* Live mirror in /var/run/local.mountbridge/ for waitForActiveNTFSReplay() compatibility. */
    if (strcmp(p->live_status, p->status) != 0) {
        (void)atomic_write_json(p->live_status, body, (size_t)n, 0644, 0);
    }
    return 0;
}

static int load_status_file(const char *path, struct replay_status *st) {
    memset(st, 0, sizeof *st);
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat fst;
    if (fstat(fd, &fst) != 0 || !S_ISREG(fst.st_mode) || (geteuid() == 0 && fst.st_uid != 0)) {
        close(fd);
        return 0;
    }
    char body[4096];
    ssize_t n = read_file_all(fd, body, sizeof body - 1);
    close(fd);
    if (n <= 0) return 0;
    body[n] = 0;
    char num[32];
    if (!json_field(body, "state", st->state, sizeof st->state)) return 0;
    json_field(body, "reason", st->reason, sizeof st->reason);
    json_field(body, "undo", st->undo, sizeof st->undo);
    json_field(body, "fp", st->fp, sizeof st->fp);
    if (json_field(body, "time", num, sizeof num)) st->time = atol(num);
    if (json_field(body, "writes", num, sizeof num)) st->writes = atoll(num);
    return 1;
}

static int load_status(const struct replay_paths *p, struct replay_status *st) {
    return load_status_file(p->status, st);
}

/* Complete records in an undo journal: verifies MBUNDO1\n magic, header bounds,
 * MBREC1\n magic, offset >= 0, len <= MB_UNDO_MAX_REC_LEN (16 MiB), and EOF bounds. */
static long long journal_records(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    struct stat sb;
    if (fstat(fileno(f), &sb) != 0 || !S_ISREG(sb.st_mode)) {
        fclose(f);
        return 0;
    }
    char magic[8];
    uint32_t n = 0;
    long long count = 0;
    if (fread(magic, 1, 8, f) == 8 && memcmp(magic, MB_UNDO_MAGIC, 8) == 0 &&
        fread(&n, 1, 4, f) == 4 && n <= 4096 && fseeko(f, (off_t)n, SEEK_CUR) == 0 &&
        ftello(f) >= 0 && ftello(f) <= sb.st_size) {
        for (;;) {
            char m[8];
            int64_t off = 0;
            uint32_t len = 0;
            if (fread(m, 1, 8, f) != 8 || memcmp(m, MB_REC_MAGIC, 8) != 0 ||
                fread(&off, 1, 8, f) != 8 || fread(&len, 1, 4, f) != 4)
                break;
            if (off < 0 || len > MB_UNDO_MAX_REC_LEN || off > INT64_MAX - (int64_t)len) break;
            off_t here = ftello(f);
            off_t payload = (off_t)len * 2;
            if (here < 0 || payload > sb.st_size - here) break;
            if (fseeko(f, payload, SEEK_CUR) != 0) break;
            count++;
        }
    }
    fclose(f);
    return count;
}

/* ---- automatic pruning / rotation of completed undo-*.dpundo journals ---- */

struct undo_entry {
    char path[PATH_MAX];
    time_t mtime;
};

static int cmp_undo_mtime_desc(const void *a, const void *b) {
    const struct undo_entry *x = (const struct undo_entry *)a;
    const struct undo_entry *y = (const struct undo_entry *)b;
    if (x->mtime != y->mtime) return x->mtime > y->mtime ? -1 : 1;
    return strcmp(y->path, x->path);
}

static int has_prefix(const char *s, const char *p) { return strncmp(s, p, strlen(p)) == 0; }
static int has_suffix(const char *s, const char *suf) {
    size_t ls = strlen(s), lf = strlen(suf);
    return ls >= lf && strcmp(s + ls - lf, suf) == 0;
}

/* Coordinate undo pruning (LOCK_EX) against active replay undo creation (LOCK_SH). */
static int acquire_prune_lock(const char *dir, int lock_op) {
    char lpath[PATH_MAX];
    int n = snprintf(lpath, sizeof lpath, "%s/.prune.lock", dir);
    if (n <= 0 || (size_t)n >= sizeof lpath) {
        errno = ENAMETOOLONG;
        return -1;
    }
    mode_t mode = geteuid() == 0 ? 0600 : 0644;
    int fd = open(lpath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || (geteuid() == 0 && st.st_uid != 0)) {
        close(fd);
        errno = EPERM;
        return -1;
    }
    while (flock(fd, lock_op) != 0) {
        if (errno == EINTR) continue;
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

/* Prune old completed undo-*.dpundo files in `dir`.
 * Keeps at most UNDO_KEEP_MAX (5) completed journals not older than 7 days.
 * NEVER deletes any undo journal referenced by an active/interrupted/failed
 * replay-*.json, nor `keep_undo`. Fail-closed if any replay-*.json cannot be parsed. */
static int prune_undo_journals(const char *dir, const char *keep_undo, size_t *out_pruned, size_t *out_kept,
                               int nonblock) {
    if (out_pruned) *out_pruned = 0;
    if (out_kept) *out_kept = 0;
    if (!dir || !*dir) {
        errno = EINVAL;
        return -1;
    }
    struct stat dir_st;
    if (lstat(dir, &dir_st) != 0) {
        if (errno == ENOENT) return 0;
        return -1;
    }
    if (!safe_dir(dir, 0, 0)) {
        errno = EPERM;
        return -1;
    }

    int prune_lock = acquire_prune_lock(dir, nonblock ? (LOCK_EX | LOCK_NB) : LOCK_EX);
    if (prune_lock < 0) {
        if (nonblock && (errno == EWOULDBLOCK || errno == EAGAIN)) return 0;
        return -1;
    }

    DIR *d = opendir(dir);
    if (!d) {
        int saved = errno;
        close(prune_lock);
        errno = saved;
        return -1;
    }

    char **prot = NULL;
    size_t nprot = 0, prot_cap = 0;
    int abort_prune = 0;

    /* Pass 1: inspect all replay-*.json files to collect protected undo paths. */
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (!has_prefix(de->d_name, "replay-") || !has_suffix(de->d_name, ".json")) continue;
        char spath[PATH_MAX];
        snprintf(spath, sizeof spath, "%s/%s", dir, de->d_name);
        struct replay_status st;
        if (!load_status_file(spath, &st)) {
            /* Unparseable status file: fail-closed, do not prune anything. */
            abort_prune = 1;
            break;
        }
        int completed = (!strcmp(st.state, "done") || !strcmp(st.state, "rolled-back") ||
                         !strcmp(st.state, "refused") || !strcmp(st.state, "busy"));
        if (!completed && st.undo[0]) {
            if (nprot == prot_cap) {
                size_t nc = prot_cap ? prot_cap * 2 : 16;
                char **g = realloc(prot, nc * sizeof *prot);
                if (!g) {
                    abort_prune = 1;
                    break;
                }
                prot = g;
                prot_cap = nc;
            }
            prot[nprot] = strdup(st.undo);
            if (!prot[nprot]) {
                abort_prune = 1;
                break;
            }
            nprot++;
        }
    }
    closedir(d);

    if (abort_prune) {
        for (size_t i = 0; i < nprot; i++) free(prot[i]);
        free(prot);
        close(prune_lock);
        return 0;
    }

    /* Pass 2: collect unprotected undo-*.dpundo files. */
    d = opendir(dir);
    if (!d) {
        int saved = errno;
        for (size_t i = 0; i < nprot; i++) free(prot[i]);
        free(prot);
        close(prune_lock);
        errno = saved;
        return -1;
    }
    struct undo_entry *entries = NULL;
    size_t nentries = 0, ent_cap = 0;
    size_t protected_count = 0;
    while ((de = readdir(d)) != NULL) {
        if (!has_prefix(de->d_name, "undo-") || !has_suffix(de->d_name, ".dpundo")) continue;
        char upath[PATH_MAX];
        snprintf(upath, sizeof upath, "%s/%s", dir, de->d_name);
        struct stat st;
        if (lstat(upath, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (geteuid() == 0 && st.st_uid != 0) continue;

        int is_prot = 0;
        if (keep_undo && *keep_undo) {
            const char *kb = strrchr(keep_undo, '/');
            kb = kb ? kb + 1 : keep_undo;
            if (!strcmp(upath, keep_undo) || !strcmp(de->d_name, kb)) is_prot = 1;
        }
        for (size_t i = 0; i < nprot && !is_prot; i++) {
            const char *pb = strrchr(prot[i], '/');
            pb = pb ? pb + 1 : prot[i];
            if (!strcmp(upath, prot[i]) || !strcmp(de->d_name, pb)) is_prot = 1;
        }
        if (is_prot) {
            protected_count++;
            continue;
        }
        if (nentries == ent_cap) {
            size_t nc = ent_cap ? ent_cap * 2 : 32;
            struct undo_entry *g = (nc > ent_cap && nc <= SIZE_MAX / sizeof *entries)
                                       ? realloc(entries, nc * sizeof *entries)
                                       : NULL;
            if (!g) {
                /* Abort cleanly without unlinking any journals on OOM. */
                closedir(d);
                free(entries);
                for (size_t i = 0; i < nprot; i++) free(prot[i]);
                free(prot);
                close(prune_lock);
                errno = ENOMEM;
                return -1;
            }
            entries = g;
            ent_cap = nc;
        }
        snprintf(entries[nentries].path, sizeof entries[nentries].path, "%s", upath);
        entries[nentries].mtime = st.st_mtime;
        nentries++;
    }
    closedir(d);

    qsort(entries, nentries, sizeof *entries, cmp_undo_mtime_desc);
    time_t now_sec = time(NULL);
    size_t pruned = 0, kept = protected_count;
    size_t completed_kept = (keep_undo && *keep_undo) ? 1 : 0;
    for (size_t i = 0; i < nentries; i++) {
        int too_old = (now_sec > entries[i].mtime) && ((now_sec - entries[i].mtime) > UNDO_MAX_AGE_SECS);
        int over_limit = (completed_kept >= UNDO_KEEP_MAX);
        if (too_old || over_limit) {
            if (unlink(entries[i].path) == 0) pruned++;
            else kept++;
        } else {
            completed_kept++;
            kept++;
        }
    }

    free(entries);
    for (size_t i = 0; i < nprot; i++) free(prot[i]);
    free(prot);
    close(prune_lock);
    if (out_pruned) *out_pruned = pruned;
    if (out_kept) *out_kept = kept;
    return 0;
}

/* Runs a tool with a clean environment; its output goes to the replay log. */
static int run_tool(const struct replay_paths *p, const char *const argv[], const char *undo_env,
                    char *last, size_t last_size) {
    int out = open(p->log, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, geteuid() == 0 ? 0600 : 0644);
    if (out < 0) return -1;
    struct stat out_st;
    if (fstat(out, &out_st) != 0 || !S_ISREG(out_st.st_mode) || (geteuid() == 0 && out_st.st_uid != 0)) {
        close(out);
        errno = EPERM;
        return -1;
    }
    off_t start = lseek(out, 0, SEEK_END);
    dprintf(out, "\n$");
    for (int i = 0; argv[i]; i++) dprintf(out, " %s", argv[i]);
    dprintf(out, "\n");
    start = lseek(out, 0, SEEK_END);
    pid_t pid = fork();
    if (pid < 0) {
        close(out);
        return -1;
    }
    if (pid == 0) {
        int nul = open("/dev/null", O_RDONLY);
        if (nul >= 0) {
            dup2(nul, 0);
            if (nul > 2) close(nul);
        }
        dup2(out, 1);
        dup2(out, 2);
        close_extra_fds(-1, -1);
        char envbuf[PATH_MAX + 32];
        char statebuf[PATH_MAX + 32];
        char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", NULL, NULL, NULL};
        int ei = 2;
        if (undo_env) {
            snprintf(envbuf, sizeof envbuf, "MOUNTBRIDGE_UNDO=%s", undo_env);
            env[ei++] = envbuf;
        }
        if (geteuid() != 0 && getenv("MOUNTBRIDGE_TEST_STATE")) {
            snprintf(statebuf, sizeof statebuf, "MOUNTBRIDGE_TEST_STATE=%s", getenv("MOUNTBRIDGE_TEST_STATE"));
            env[ei++] = statebuf;
        }
        execve(argv[0], (char *const *)argv, env);
        _exit(127);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (last && last_size) {
        last[0] = 0;
        off_t end = lseek(out, 0, SEEK_END);
        off_t from = end - (off_t)last_size + 1 > start ? end - (off_t)last_size + 1 : start;
        int in = open(p->log, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (in >= 0) {
            struct stat in_st;
            ssize_t n = -1;
            if (fstat(in, &in_st) == 0 && S_ISREG(in_st.st_mode) &&
                (geteuid() != 0 || in_st.st_uid == 0)) {
                do {
                    n = pread(in, last, last_size - 1, from);
                } while (n < 0 && errno == EINTR);
            }
            close(in);
            if (n > 0) {
                last[n] = 0;
                while (n > 0 && (last[n - 1] == '\n' || last[n - 1] == ' ')) last[--n] = 0;
                char *nl = strrchr(last, '\n');
                if (nl) memmove(last, nl + 1, strlen(nl + 1) + 1);
            }
        }
    }
    close(out);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + (WIFSIGNALED(status) ? WTERMSIG(status) : 0);
}

static int volume_clean(const char *device) {
    struct report r;
    inspect(device, &r);
    return !r.open_errno && !r.dirty && !r.hibernated && !r.close_error && r.log == LOG_CLEAN;
}

static int roll_back_mode(const struct replay_paths *p, const char *device, const char *undo_path, int allow_resume) {
    if (allow_resume) {
        const char *argv[] = {p->undo, "--resume", undo_path, device, NULL};
        return run_tool(p, argv, NULL, NULL, 0);
    }
    const char *argv[] = {p->undo, undo_path, device, NULL};
    return run_tool(p, argv, NULL, NULL, 0);
}

static int roll_back(const struct replay_paths *p, const char *device, const char *undo_path) {
    return roll_back_mode(p, device, undo_path, 1);
}

/* Open/create replay-<dev>.lock with explicit 0644 permissions (safe under umask 0077). */
static int open_replay_lock(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0644);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || (geteuid() == 0 && st.st_uid != 0)) {
            close(fd);
            errno = EPERM;
            return -1;
        }
        (void)fchmod(fd, 0644);
    }
    return fd;
}

/* Acquire or validate an inherited exclusive lock fd for replay_worker. */
static int adopt_or_open_lock(const struct replay_paths *p, int inherited_fd) {
    if (inherited_fd >= 3) {
        struct stat fst, pst;
        if (fstat(inherited_fd, &fst) == 0 && lstat(p->lock, &pst) == 0 &&
            S_ISREG(fst.st_mode) && (geteuid() != 0 || fst.st_uid == 0) &&
            fst.st_dev == pst.st_dev && fst.st_ino == pst.st_ino &&
            flock(inherited_fd, LOCK_EX | LOCK_NB) == 0) {
            (void)fcntl(inherited_fd, F_SETFD, FD_CLOEXEC);
            (void)fchmod(inherited_fd, 0644);
            return inherited_fd;
        }
        close(inherited_fd);
    }
    return open_replay_lock(p->lock);
}

/* The worker: dry run, journalled replay, verification, automatic rollback, auto-prune. */
static int replay_worker(const char *device, const char *argv0, int inherited_lock_fd) {
    struct replay_paths p;
    if (!replay_setup(device, argv0, &p)) {
        if (inherited_lock_fd >= 3) close(inherited_lock_fd);
        return 2;
    }
    int lock = adopt_or_open_lock(&p, inherited_lock_fd);
    if (lock < 0) return errno == EWOULDBLOCK ? 0 : 3;

    char fp[65] = "";
    if (!read_vol_fp(device, fp, sizeof fp)) {
        (void)save_status(&p, "refused", "cannot read volume fingerprint", NULL, 0, p.fp);
        close(lock);
        return 0;
    }

    if (save_status(&p, "running", "dry-run", NULL, 0, fp) != 0) {
        close(lock);
        return 4;
    }
    struct report r;
    inspect(device, &r);
    if (r.open_errno) {
        (void)save_status(&p, r.open_errno == EBUSY ? "busy" : "refused", strerror(r.open_errno), NULL, 0, fp);
        close(lock);
        return 0;
    }
    if (!r.dirty && !r.hibernated && !r.close_error && r.log == LOG_CLEAN) {
        (void)save_status(&p, "done", "already clean", NULL, 0, fp);
        close(lock);
        return 0;
    }
    if (r.dirty || r.hibernated || r.close_error || r.log != LOG_PENDING) {
        (void)save_status(&p, "refused", "the volume state changed before the replay", NULL, 0, fp);
        close(lock);
        return 0;
    }
    if (device_in_use(device)) {
        (void)save_status(&p, "busy", "mounted", NULL, 0, fp);
        close(lock);
        return 0;
    }
    char last[400];
    const char *dry[] = {p.replay, "-n", "-s", device, NULL};
    int rc = run_tool(&p, dry, NULL, last, sizeof last);
    if (rc) {
        (void)save_status(&p, "refused", *last ? last : "dry run failed", NULL, 0, fp);
        close(lock);
        return 0;
    }
    if (device_in_use(device)) {
        (void)save_status(&p, "busy", "mounted", NULL, 0, fp);
        close(lock);
        return 0;
    }
    char undo[PATH_MAX];
    snprintf(undo, sizeof undo, "%s/undo-%s-%ld-%d.dpundo", p.undo_dir, p.key, (long)time(NULL), (int)getpid());
    /* Hold shared prune lock while persisting running+undo status and running ntfs-replay
     * so concurrent --prune-undo (LOCK_EX) can never race active undo-file creation. */
    int prune_lock = acquire_prune_lock(p.undo_dir, LOCK_SH);
    if (prune_lock < 0) {
        (void)save_status(&p, "refused", "failed to acquire prune lock", NULL, 0, fp);
        close(lock);
        return 4;
    }
    if (save_status(&p, "running", "replay", undo, 0, fp) != 0) {
        close(prune_lock);
        close(lock);
        return 4;
    }
    const char *real[] = {p.replay, "-s", device, NULL};
    rc = run_tool(&p, real, undo, last, sizeof last);
    close(prune_lock);
    long long writes = journal_records(undo);
    if (rc == 0 && volume_clean(device)) {
        (void)save_status(&p, "done", "", undo, writes, fp);
        (void)prune_undo_journals(p.undo_dir, undo, NULL, NULL, 1);
        close(lock);
        return 0;
    }
    char reason[512];
    snprintf(reason, sizeof reason, "%s",
             rc ? (*last ? last : "replay failed") : "the volume was not clean after the replay");
    if (writes == 0 && access(undo, F_OK) != 0) {
        (void)save_status(&p, "refused", reason, NULL, 0, fp);
        close(lock);
        return 0;
    }
    if (roll_back(&p, device, undo) == 0) {
        (void)save_status(&p, "rolled-back", reason, undo, writes, fp);
        (void)prune_undo_journals(p.undo_dir, undo, NULL, NULL, 1);
    } else {
        (void)save_status(&p, "undo-failed", reason, undo, writes, fp);
    }
    close(lock);
    return 0;
}

static pid_t spawn_worker(const struct replay_paths *p, const char *device, int lock_fd) {
    pid_t pid = fork();
    if (pid != 0) return pid;
    setsid();
    signal(SIGHUP, SIG_IGN);
    if (lock_fd >= 0 && lock_fd < 3) {
        int moved = fcntl(lock_fd, F_DUPFD, 3);
        if (moved >= 3) {
            close(lock_fd);
            lock_fd = moved;
        } else {
            lock_fd = -1;
        }
    }
    int nul = open("/dev/null", O_RDWR);
    if (nul >= 0) {
        dup2(nul, 0);
        dup2(nul, 1);
        dup2(nul, 2);
        if (nul > 2 && nul != lock_fd) close(nul);
    }
    int passed_lock = -1;
    if (lock_fd >= 0) {
        if (lock_fd != 3) {
            if (dup2(lock_fd, 3) == 3) passed_lock = 3;
        } else {
            passed_lock = 3;
        }
        if (passed_lock == 3) (void)fcntl(3, F_SETFD, 0); /* keep across execve */
    }
    close_extra_fds(passed_lock, -1);

    char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", NULL, NULL, NULL, NULL};
    char a[PATH_MAX + 40], b[PATH_MAX + 40], c[PATH_MAX + 40];
    int e = 0;
    const char *t;
    if (geteuid() != 0 && (t = getenv("MOUNTBRIDGE_TEST_STATE"))) {
        snprintf(a, sizeof a, "MOUNTBRIDGE_TEST_STATE=%s", t);
        env[2 + e++] = a;
    }
    if (geteuid() != 0 && (t = getenv("MOUNTBRIDGE_TEST_DB"))) {
        snprintf(b, sizeof b, "MOUNTBRIDGE_TEST_DB=%s", t);
        env[2 + e++] = b;
    }
    if (geteuid() != 0 && (t = getenv("MOUNTBRIDGE_TEST_REPLAY_TOOL"))) {
        snprintf(c, sizeof c, "MOUNTBRIDGE_TEST_REPLAY_TOOL=%s", t);
        env[2 + e++] = c;
    }
    if (passed_lock == 3) {
        char *argv[] = {(char *)p->self, "--replay-worker", "--locked-fd", "3", (char *)device, NULL};
        execve(p->self, argv, env);
    } else {
        char *argv[] = {(char *)p->self, "--replay-worker", (char *)device, NULL};
        execve(p->self, argv, env);
    }
    _exit(127);
}

static int worker_running(const struct replay_paths *p) {
    int fd = open(p->lock, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return 0;
    int busy = flock(fd, LOCK_SH | LOCK_NB) != 0 && (errno == EWOULDBLOCK || errno == EAGAIN);
    close(fd);
    return busy;
}

/* Strictly read-only inspection of persistent replay state for --check-only.
 * Never creates directories, never writes, and never runs rollback.
 * Fails closed with exit code 28 if an interrupted ("running") or failed
 * rollback ("undo-failed") or unreadable replay state exists in /var/db. */
static int check_interrupted_readonly(const char *device) {
    char fp[65] = "";
    if (!read_vol_fp(device, fp, sizeof fp)) return -1;

    char db_dir[PATH_MAX] = "";
    if (geteuid() == 0) {
        if (!is_device(device)) return -1;
        snprintf(db_dir, sizeof db_dir, UNDO_DIR);
    } else {
        const char *db = getenv("MOUNTBRIDGE_TEST_DB");
        const char *state = getenv("MOUNTBRIDGE_TEST_STATE");
        if (db && *db) snprintf(db_dir, sizeof db_dir, "%s", db);
        else if (state && *state) snprintf(db_dir, sizeof db_dir, "%s", state);
        else if (!is_device(device)) {
            char copy[PATH_MAX];
            snprintf(copy, sizeof copy, "%s", device);
            snprintf(db_dir, sizeof db_dir, "%s", dirname(copy));
        } else return -1;
    }

    struct stat dst;
    if (lstat(db_dir, &dst) != 0) {
        return errno == ENOENT ? -1 : 28;
    }
    if (!safe_dir(db_dir, 0, 0)) {
        fprintf(stderr,
                "NTFS transaction log is not clean: persistent journal state directory (%s) failed security verification; writes blocked.\n",
                db_dir);
        return 28;
    }

    char status_path[PATH_MAX];
    snprintf(status_path, sizeof status_path, "%s/replay-%s.json", db_dir, fp);
    struct stat fst;
    if (lstat(status_path, &fst) != 0) {
        return errno == ENOENT ? -1 : 28;
    }
    struct replay_status st;
    if (!load_status_file(status_path, &st)) {
        fprintf(stderr,
                "NTFS transaction log is not clean: failed to read persistent journal state (%s); writes blocked.\n",
                status_path);
        return 28;
    }
    if (!*st.fp || strcmp(st.fp, fp) != 0) {
        fprintf(stderr,
                "NTFS transaction log is not clean: volume fingerprint mismatch in persistent journal state (%s); writes blocked.\n",
                status_path);
        return 28;
    }
    if (!strcmp(st.state, "undo-failed") || !strcmp(st.state, "running")) {
        fprintf(stderr,
                "NTFS transaction log is not clean: unfinished Windows journal replay or rollback detected (state=%s%s%s); writes blocked.\n",
                st.state, *st.undo ? ", undo=" : "", *st.undo ? st.undo : "");
        return 28;
    }
    return -1;
}

/* Runs before every other check. A replay that stopped midway (power loss,
 * crash) or a rollback that could not finish left an undo journal in /var/db:
 * restore the exact previous bytes first. Returns -1 to continue, else exit code. */
static int recover_interrupted(const char *device, const char *argv0) {
    struct replay_paths p;
    struct replay_status st;
    if (!replay_setup(device, argv0, &p) || worker_running(&p)) return -1;

    struct stat fst;
    if (lstat(p.status, &fst) != 0) {
        if (errno == ENOENT) return -1;
        fprintf(stderr,
                "NTFS transaction log is not clean: failed to inspect persistent journal state (%s); writes blocked.\n",
                p.status);
        return 28;
    }

    if (!load_status(&p, &st)) {
        fprintf(stderr,
                "NTFS transaction log is not clean: persistent journal state is corrupt (%s); writes blocked.\n",
                p.status);
        return 28;
    }

    /* Fail-closed fingerprint check: p.fp is guaranteed valid 64-hex from replay_setup(). */
    if (!*st.fp || strcmp(st.fp, p.fp) != 0) {
        fprintf(stderr,
                "NTFS transaction log is not clean: volume fingerprint mismatch in persistent journal state (%s); writes blocked.\n",
                p.status);
        return 28;
    }

    int is_running = !strcmp(st.state, "running");
    int is_undo_failed = !strcmp(st.state, "undo-failed");
    if (!is_running && !is_undo_failed) return -1;

    /* Crash during dry-run / starting (zero device writes, no undo journal created yet):
     * transition status to "refused" under lock so --check-only never stays locked out. */
    if (is_running && !*st.undo) {
        int lock = open_replay_lock(p.lock);
        if (lock < 0) return -1;
        if (!load_status(&p, &st) || !*st.fp || strcmp(st.fp, p.fp) != 0) {
            close(lock);
            fprintf(stderr,
                    "NTFS transaction log is not clean: persistent journal state is corrupt (%s); writes blocked.\n",
                    p.status);
            return 28;
        }
        if (!strcmp(st.state, "running") && !*st.undo) {
            if (save_status(&p, "refused", "interrupted before replay", NULL, 0, p.fp) != 0) {
                close(lock);
                fprintf(stderr,
                        "NTFS transaction log is not clean: failed to update persistent journal state (%s); writes blocked.\n",
                        p.status);
                return 28;
            }
            close(lock);
            return -1;
        }
        is_running = !strcmp(st.state, "running");
        is_undo_failed = !strcmp(st.state, "undo-failed");
        close(lock);
        if (!is_running && !is_undo_failed) return -1;
    }

    if (!*st.undo || access(st.undo, F_OK) != 0) {
        fprintf(stderr,
                "NTFS transaction log is not clean: previous journal replay was interrupted and undo journal is missing (%s); writes blocked.\n",
                *st.undo ? st.undo : "(none)");
        return 28;
    }

    if (device_in_use(device)) {
        fprintf(stderr, BUSY_TEXT "\nPrevious Windows journal replay was interrupted; volume must be unmounted before rollback.\n");
        return 20;
    }
    int lock = open_replay_lock(p.lock);
    if (lock < 0) return -1;
    int fp_lock = open_replay_lock(p.fp_lock);
    if (fp_lock < 0) {
        close(lock);
        return -1;
    }

    /* Re-check status under exclusive lock in case another process finished rollback first. */
    if (!load_status(&p, &st) || !*st.fp || strcmp(st.fp, p.fp) != 0) {
        close(fp_lock);
        close(lock);
        fprintf(stderr,
                "NTFS transaction log is not clean: persistent journal state is corrupt (%s); writes blocked.\n",
                p.status);
        return 28;
    }
    if (!strcmp(st.state, "running") && !*st.undo) {
        if (save_status(&p, "refused", "interrupted before replay", NULL, 0, p.fp) != 0) {
            close(fp_lock);
            close(lock);
            return 28;
        }
        close(fp_lock);
        close(lock);
        return -1;
    }
    int interrupted = !strcmp(st.state, "running");
    int unfinished = !strcmp(st.state, "undo-failed");
    if (!interrupted && !unfinished) {
        close(fp_lock);
        close(lock);
        return -1;
    }
    if (!*st.undo || access(st.undo, F_OK) != 0) {
        close(fp_lock);
        close(lock);
        fprintf(stderr,
                "NTFS transaction log is not clean: previous journal replay was interrupted and undo journal is missing (%s); writes blocked.\n",
                *st.undo ? st.undo : "(none)");
        return 28;
    }
    const char *reason = interrupted ? "the previous replay was interrupted" : st.reason;
    long long writes = journal_records(st.undo);
    /* If the volume now inspects as clean (e.g. Windows ran chkdsk / wrote files after an
     * interrupted replay), run strict ntfs-undo (without --resume) so extraneous post-journal
     * changes on Windows are NEVER silently overwritten; only exact final-state matches roll back. */
    int allow_resume = !volume_clean(device);
    if (roll_back_mode(&p, device, st.undo, allow_resume) == 0) {
        (void)save_status(&p, "rolled-back", reason, st.undo, writes, p.fp);
        (void)prune_undo_journals(p.undo_dir, st.undo, NULL, NULL, 1);
        close(fp_lock);
        close(lock);
        return -1;
    }
    (void)save_status(&p, "undo-failed", reason, st.undo, writes, p.fp);
    close(fp_lock);
    close(lock);
    fprintf(stderr, "NTFS transaction log is not clean: previous Windows journal replay was interrupted and rollback did not complete; undo journal: %s\n", st.undo);
    return 28;
}

static int replay_pending(const char *device, const char *argv0) {
    struct replay_paths p;
    if (!replay_setup(device, argv0, &p)) {
        fprintf(stderr, "NTFS transaction log is not clean\nВ журнале NTFS есть незавершённые изменения Windows, но инструменты их безопасного применения недоступны или не защищены. Обновите службу NTFS в MountBridge.\n");
        return 23;
    }

    /* Acquire exclusive per-volume lock BEFORE reading/modifying status to eliminate
     * parallel ntfs-preflight races. Hand the held lock directly to the worker. */
    pid_t child = -1;
    struct replay_status st;
    int lock = open_replay_lock(p.lock);
    int fp_lock = -1;
    if (lock < 0 && errno != EWOULDBLOCK && errno != EAGAIN) {
        fprintf(stderr, "NTFS transaction log is not clean: failed to lock journal state: %s\n", strerror(errno));
        return 23;
    }
    if (lock >= 0) {
        fp_lock = open_replay_lock(p.fp_lock);
        if (fp_lock < 0) {
            int fp_err = errno;
            close(lock);
            lock = -1;
            if (fp_err != EWOULDBLOCK && fp_err != EAGAIN) {
                fprintf(stderr, "NTFS transaction log is not clean: failed to lock volume journal state: %s\n", strerror(fp_err));
                return 23;
            }
        }
    }
    if (lock >= 0) {
        struct stat st_sb;
        if (lstat(p.status, &st_sb) == 0) {
            if (!load_status(&p, &st) || !*st.fp || strcmp(st.fp, p.fp) != 0) {
                close(fp_lock);
                close(lock);
                fprintf(stderr,
                        "NTFS transaction log is not clean: persistent journal state is corrupt (%s); writes blocked.\n",
                        p.status);
                return 28;
            }
            int is_running = !strcmp(st.state, "running");
            int is_undo_failed = !strcmp(st.state, "undo-failed");
            if (is_running && !*st.undo) {
                (void)save_status(&p, "refused", "interrupted before replay", NULL, 0, p.fp);
            } else if (is_running || is_undo_failed) {
                if (!*st.undo || access(st.undo, F_OK) != 0) {
                    close(fp_lock);
                    close(lock);
                    fprintf(stderr,
                            "NTFS transaction log is not clean: previous journal replay was interrupted and undo journal is missing (%s); writes blocked.\n",
                            *st.undo ? st.undo : "(none)");
                    return 28;
                }
                const char *reason = is_running ? "the previous replay was interrupted" : st.reason;
                long long writes = journal_records(st.undo);
                if (roll_back_mode(&p, device, st.undo, !volume_clean(device)) != 0) {
                    (void)save_status(&p, "undo-failed", reason, st.undo, writes, p.fp);
                    close(fp_lock);
                    close(lock);
                    fprintf(stderr, "NTFS transaction log is not clean: Windows journal replay was interrupted and rollback did not complete; undo journal: %s\n", st.undo);
                    return 28;
                }
                (void)save_status(&p, "rolled-back", reason, st.undo, writes, p.fp);
                (void)prune_undo_journals(p.undo_dir, st.undo, NULL, NULL, 1);
            } else if (!strcmp(st.state, "rolled-back") &&
                       strcmp(st.reason, "the previous replay was interrupted") != 0 &&
                       time(NULL) - st.time < 600) {
                close(fp_lock);
                close(lock);
                fprintf(stderr, "NTFS transaction log is not clean\nВ журнале NTFS есть незавершённые изменения Windows. MountBridge попробовал применить их, но проверка после применения не прошла (%s); все изменённые байты автоматически восстановлены, диск в исходном состоянии. Подключите диск к Windows и выполните «Безопасное извлечение».\n", st.reason);
                return 23;
            }
        } else if (errno != ENOENT) {
            close(fp_lock);
            close(lock);
            return 28;
        }
        /* Atomically transition status under lock (no unlink window) and hand lock to worker. */
        if (save_status(&p, "running", "starting", NULL, 0, p.fp) != 0) {
            close(fp_lock);
            close(lock);
            fprintf(stderr, "NTFS transaction log is not clean: failed to save journal state: %s\n", strerror(errno));
            return 23;
        }
        child = spawn_worker(&p, device, lock);
        if (child < 0) {
            int saved = errno;
            (void)save_status(&p, "refused", "failed to spawn replay worker", NULL, 0, p.fp);
            close(fp_lock);
            close(lock);
            fprintf(stderr, "NTFS transaction log is not clean: failed to spawn replay worker: %s\n", strerror(saved));
            return 23;
        }
        close(lock); /* worker still holds the inherited open file description + flock */
    }

    /* Wait until the worker finishes. Never return while it may be writing. */
    double wait_start = now();
    for (int seen_lock = 0;;) {
        if (child > 0) {
            int status;
            pid_t w = waitpid(child, &status, WNOHANG);
            if (w == child || (w < 0 && errno == ECHILD)) break;
        } else {
            if (worker_running(&p)) {
                seen_lock = 1;
            } else if (seen_lock) {
                break;
            } else {
                if (load_status(&p, &st) && strcmp(st.state, "running") != 0) break;
                int retry_lock = open_replay_lock(p.lock);
                int retry_fp = retry_lock >= 0 ? open_replay_lock(p.fp_lock) : -1;
                if (retry_lock >= 0 && retry_fp >= 0) {
                    close(retry_fp);
                    close(retry_lock);
                    break;
                }
                if (retry_fp >= 0) close(retry_fp);
                if (retry_lock >= 0) close(retry_lock);
                if (now() - wait_start >= 5.0) break;
            }
        }
        usleep(100000);
    }
    if (fp_lock >= 0) close(fp_lock);

    if (!load_status(&p, &st)) {
        fprintf(stderr, "NTFS transaction log is not clean: Windows journal replay finished without a status report; writes blocked.\n");
        return 23;
    }
    if (!strcmp(st.state, "busy")) {
        fprintf(stderr, BUSY_TEXT "\nVolume is still mounted by the system; release it and retry.\n");
        return 20;
    }
    if (!strcmp(st.state, "refused")) {
        fprintf(stderr, "NTFS transaction log is not clean\nВ журнале NTFS есть незавершённые изменения Windows, но NTFS-3G не может применить их безопасно (%s). Диск не изменён. Подключите диск к Windows и выполните «Безопасное извлечение», Windows применит их сама.\n", st.reason);
        return 23;
    }
    if (!strcmp(st.state, "rolled-back")) {
        fprintf(stderr, "NTFS transaction log is not clean\nВ журнале NTFS есть незавершённые изменения Windows. MountBridge попробовал применить их, но проверка после применения не прошла (%s); все изменённые байты автоматически восстановлены, диск в исходном состоянии. Подключите диск к Windows и выполните «Безопасное извлечение».\n", st.reason);
        return 23;
    }
    if (!strcmp(st.state, "undo-failed")) {
        fprintf(stderr, "NTFS transaction log is not clean: Windows journal replay failed and rollback is incomplete; undo journal: %s\n", st.undo);
        return 28;
    }
    if (strcmp(st.state, "done") != 0) {
        fprintf(stderr, "NTFS transaction log is not clean: Windows journal replay did not complete (%s).\n", st.state);
        return 23;
    }
    struct report r;
    inspect(device, &r);
    if (r.open_errno) {
        errno = r.open_errno;
        perror("Cannot read NTFS metadata");
        return 20;
    }
    int result = verdict(&r, 0);
    if (result || r.log != LOG_CLEAN) return result ? result : 23;
    write_note(device, "replay", 0, st.writes);
    printf("Windows не завершила работу с этим диском. MountBridge применил незавершённые изменения из журнала NTFS так же, как это сделала бы Windows (изменено блоков: %lld); прежние байты сохранены для отката: %s\n",
           st.writes, st.undo);
    puts("Read-only preflight passed: clean NTFS, no Windows hibernation");
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && !strcmp(argv[1], "--prune-undo")) {
        const char *dir = UNDO_DIR;
        if (geteuid() != 0) {
            if (argc == 3) dir = argv[2];
            else if (getenv("MOUNTBRIDGE_TEST_DB")) dir = getenv("MOUNTBRIDGE_TEST_DB");
            else if (getenv("MOUNTBRIDGE_TEST_STATE")) dir = getenv("MOUNTBRIDGE_TEST_STATE");
            else {
                fprintf(stderr, "Usage: ntfs-preflight --prune-undo [DIR]\n");
                return 2;
            }
        } else if (argc != 2) {
            fprintf(stderr, "Usage: ntfs-preflight --prune-undo\n");
            return 2;
        }
        size_t pruned = 0, kept = 0;
        if (prune_undo_journals(dir, NULL, &pruned, &kept, 0) != 0) {
            perror("ntfs-preflight: prune-undo");
            return 1;
        }
        printf("Pruned %zu old undo journal(s), kept %zu.\n", pruned, kept);
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "--replay-worker")) {
        if (is_device(argv[2]) && !valid_device(argv[2])) return 2;
        ntfs_log_set_handler(capture);
        ntfs_log_set_levels(NTFS_LOG_LEVEL_ERROR | NTFS_LOG_LEVEL_PERROR | NTFS_LOG_LEVEL_CRITICAL | NTFS_LOG_LEVEL_WARNING);
        return replay_worker(argv[2], argv[0], -1);
    }
    if (argc == 5 && !strcmp(argv[1], "--replay-worker") && !strcmp(argv[2], "--locked-fd")) {
        if (is_device(argv[4]) && !valid_device(argv[4])) return 2;
        int lfd = atoi(argv[3]);
        ntfs_log_set_handler(capture);
        ntfs_log_set_levels(NTFS_LOG_LEVEL_ERROR | NTFS_LOG_LEVEL_PERROR | NTFS_LOG_LEVEL_CRITICAL | NTFS_LOG_LEVEL_WARNING);
        return replay_worker(argv[4], argv[0], lfd);
    }
    int check_only = argc == 3 && !strcmp(argv[1], "--check-only");
    if (argc != 2 && !check_only) {
        fprintf(stderr, "Usage: ntfs-preflight [--check-only|--prune-undo] DEVICE_OR_IMAGE\n");
        return 2;
    }
    const char *device = argv[argc - 1];
    if (is_device(device) && !valid_device(device)) {
        fprintf(stderr, "Invalid device\n");
        return 2;
    }
    double started = now(), budget = 10.0;
    const char *override = getenv("MOUNTBRIDGE_PREFLIGHT_BUDGET_MS");
    if (override && !is_device(device)) budget = atof(override) / 1000.0;
    ntfs_log_set_handler(capture);
    ntfs_log_set_levels(NTFS_LOG_LEVEL_ERROR | NTFS_LOG_LEVEL_PERROR | NTFS_LOG_LEVEL_CRITICAL | NTFS_LOG_LEVEL_WARNING);

    /* Never inspect or fall back to diskutil mount while a detached replay/undo worker is active. */
    struct replay_paths active_p;
    if (replay_setup_ex(device, argv[0], &active_p, check_only ? 0 : 1) && worker_running(&active_p)) {
        if (check_only) {
            fprintf(stderr, BUSY_TEXT "\nWindows journal replay is in progress; retry verification after completion.\n");
            return 20;
        }
        return replay_pending(device, argv[0]);
    }
    if (check_only) {
        int interrupted_rc = check_interrupted_readonly(device);
        if (interrupted_rc >= 0) return interrupted_rc;
    } else {
        int recovered = recover_interrupted(device, argv[0]);
        if (recovered >= 0) return recovered;
    }
    struct report r;
    inspect(device, &r);
    if (r.open_errno) {
        errno = r.open_errno;
        perror("Cannot read NTFS metadata");
        return 20;
    }
    int healthy = !r.dirty && !r.hibernated && !r.close_error;
    int repairable = r.log == LOG_UNREPLAYABLE && healthy;
    int replayable = r.log == LOG_PENDING && healthy;
    if ((!repairable && !replayable) || check_only) {
        int result = verdict(&r, 0);
        if (!result) puts("Read-only preflight passed: clean NTFS, no Windows hibernation");
        return result;
    }
    if (device_in_use(device)) {
        fprintf(stderr, BUSY_TEXT "\nNTFS journal requires recovery while volume is mounted; release it and retry (nothing written).\n");
        return 20;
    }
    if (replayable) return replay_pending(device, argv[0]);
    s64 done = 0, total = 0;
    int fill = fill_journal(device, started + budget, &done, &total);
    if (fill < 0) {
        if (errno == EBUSY) {
            perror("Cannot read NTFS metadata");
            return 20;
        }
        fprintf(stderr, "NTFS transaction log is not clean: failed to clear NTFS journal: %s.\n", strerror(errno));
        return 28;
    }
    if (fill == 1) {
        fprintf(stderr, PROGRESS_MARKER ": %lld%% complete. Journal contained no Windows data; user files untouched.\n",
                total ? (long long)(done * 100 / total) : 0LL);
        return 27;
    }
    inspect(device, &r);
    if (r.open_errno) {
        errno = r.open_errno;
        perror("Cannot read NTFS metadata");
        return 20;
    }
    int result = verdict(&r, 0);
    if (result || r.log != LOG_CLEAN) return result ? result : 23;
    write_note(device, "clear", total, 0);
    printf("NTFS journal was damaged with no Windows data and has been cleared (%lld bytes).\n", (long long)total);
    puts("Read-only preflight passed: clean NTFS, no Windows hibernation");
    return 0;
}
