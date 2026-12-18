// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge write cache for NTFS-3G. Loaded into ntfs-3g-nfs by bin/ntfs-3g-nfs
 * (DYLD_INSERT_LIBRARIES) or linked directly (-DMBCACHE_DIRECT_LINK) for
 * writable mounts only.
 *
 * Why: through /dev/diskN macOS writes 16 KiB pages one at a time, and NTFS-3G
 * flushes the whole drive on every NFS commit. On a USB hard disk that is
 * ~95 ms per small file and ~11 MB/s.
 *
 * Modes (MB_CACHE_MODE):
 *   - safe (DEFAULT): fsync()/F_FULLFSYNC/F_BARRIERFSYNC/F_FLUSH_DATA ALWAYS
 *     flush all dirty pages in modification-sequence order (preserving
 *     data-before-metadata ordering while coalescing contiguous sequential
 *     runs) and issue DKIOCSYNCHRONIZECACHE / F_FULLFSYNC before returning.
 *   - fast (explicit opt-in MB_CACHE_MODE=fast): coalesces sync requests by
 *     MB_SYNC_INTERVAL and sorts dirty pages by block offset for peak USB-HDD
 *     throughput. Dirty overflow (dirty >= max_dirty), system sleep, and close
 *     always perform a full drive flush (write_back_full).
 *
 * Lock-free fast path: every intercepted syscall checks cfd_atomic first
 * without acquiring any mutex, keeping non-device I/O unblocked and signal
 * handler self-pipe writes 100% async-signal-safe.
 *
 * A failed write-back is sticky: every later call on the device fails with EIO.
 * All other files and processes pass straight through. */

#include "mbcache.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef MBCACHE_DIRECT_LINK
#define DYLD_INTERPOSE(_r, _e)                                                                    \
    __attribute__((used)) static struct {                                                         \
        const void *r;                                                                            \
        const void *e;                                                                            \
    } _interpose_##_e __attribute__((section("__DATA,__interpose"))) = {                          \
        (const void *)(unsigned long)&_r, (const void *)(unsigned long)&_e};
#endif

#define PAGE 4096u
#define BUCKETS (1u << 18)
#define RUN_MAX (8u << 20)
#define MAX_CACHE_MB 4096u

enum mb_cache_mode {
    MB_MODE_SAFE = 0,
    MB_MODE_FAST = 1
};

struct ent {
    uint64_t pno;
    uint64_t dirty_seq;
    uint8_t *data;
    int dirty;
    struct ent *hnext, *prev, *next;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake = PTHREAD_COND_INITIALIZER;

static _Atomic int cfd_atomic = -1; /* lock-free fast-path descriptor check */
static int is_fork_child;           /* 1 in forked child: never touch parent mutexes */

static char want[1024];             /* device path NTFS-3G will open */
static int cfd = -1;                /* the cached descriptor, -1 when none */
static int cfd_is_reg;              /* 1 for regular image file, 0 for block/raw device */
static int cfd_exlock;              /* 1 when O_EXLOCK succeeded on device fd */
static int cfd_guard_locked;        /* 1 when mb-guard holds per-device lock */
static int cfd_lock_fd = -1;        /* fallback flock file if raw node rejected O_EXLOCK */
static int failed;                  /* sticky write-back error (errno) */
static int warned_no_sync_cache;    /* one-time warning if DKIOCSYNCHRONIZECACHE unsupported */
static enum mb_cache_mode cache_mode = MB_MODE_SAFE;

static uint64_t dsize, pos;
static uint64_t next_dirty_seq = 1;
static struct ent **table, *head, *tail;
static struct ent **flush_list;
static size_t flush_cap;
static size_t count, dirty, max_dirty, max_total, big_read;
static double interval = 5.0, first_dirty, last_full, sync_wanted;
static uint8_t *bounce;
static pthread_t flusher;
static int flusher_on, stopping, log_stats;
static uint64_t st_written, st_flushes, st_full, st_coalesced, st_direct;

/* Power-management RunLoop thread state (block/raw devices only).
 * Lock ordering: never hold `lock` when acquiring `power_sync_lock` or joining
 * `power_thread`; power_callback acquires `lock` only when flushing on sleep. */
static pthread_mutex_t power_sync_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t power_sync_cond = PTHREAD_COND_INITIALIZER;
static pthread_t power_thread;
static CFRunLoopRef power_rl;
static int power_on;
static int power_started;
static int power_stopping;
static int power_disabled;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_UPTIME_RAW, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static size_t envsize(const char *n, size_t d, int allow_zero, size_t max_val) {
    const char *e = getenv(n);
    if (!e || !*e) return d;
    char *end = NULL;
    errno = 0;
    long v = strtol(e, &end, 10);
    if (errno != 0 || end == e || *end != '\0' || v < 0 || (!allow_zero && v == 0)) return d;
    if ((unsigned long)v > (unsigned long)max_val) return max_val;
    return (size_t)v;
}

static void atfork_prepare(void) {
    if (is_fork_child) return;
    pthread_mutex_lock(&lock);
}

static void atfork_parent(void) {
    if (is_fork_child) return;
    pthread_mutex_unlock(&lock);
}

static void atfork_child(void) {
    /* Async-signal-safe reset only: never call pthread_mutex_init() in a
     * multithreaded fork child. Setting cfd_atomic = -1 and want[0] = 0
     * routes all child syscalls straight through the lock-free fast path. */
    is_fork_child = 1;
    atomic_store_explicit(&cfd_atomic, -1, memory_order_relaxed);
    cfd = -1;
    cfd_is_reg = 0;
    cfd_exlock = 0;
    cfd_lock_fd = -1;
    want[0] = 0;
    flusher_on = 0;
    power_on = 0;
    power_started = 0;
    power_stopping = 0;
    power_disabled = 0;
    power_rl = NULL;
    stopping = 0;
    dirty = 0;
    count = 0;
    table = NULL;
    head = tail = NULL;
    flush_list = NULL;
    flush_cap = 0;
    bounce = NULL;
    first_dirty = 0;
    sync_wanted = 0;
}

static int write_back_full(void);
static void stop_power_watcher(int disable);
static void drop(struct ent *e);

__attribute__((constructor)) static void setup(void) {
    pthread_atfork(atfork_prepare, atfork_parent, atfork_child);
    const char *d = getenv("MB_CACHE_DEVICE");
    if (d && strlen(d) < sizeof want) strcpy(want, d);
    max_dirty = envsize("MB_CACHE_DIRTY_MB", 64, 0, MAX_CACHE_MB) * ((size_t)1u << 20) / PAGE;
    max_total = max_dirty + envsize("MB_CACHE_CLEAN_MB", 64, 1, MAX_CACHE_MB) * ((size_t)1u << 20) / PAGE;
    big_read = envsize("MB_CACHE_BIG_READ_KB", 256, 0, RUN_MAX / 1024u) * 1024u;

    const char *mode = getenv("MB_CACHE_MODE");
    if (mode && *mode) {
        if (!strcmp(mode, "fast")) {
            cache_mode = MB_MODE_FAST;
        } else if (!strcmp(mode, "safe")) {
            cache_mode = MB_MODE_SAFE;
        } else {
            fprintf(stderr, "mbcache: unknown MB_CACHE_MODE=\"%s\"; defaulting to safe\n", mode);
            cache_mode = MB_MODE_SAFE;
        }
    } else {
        cache_mode = MB_MODE_SAFE;
    }

    const char *i = getenv("MB_SYNC_INTERVAL");
    if (i && *i) {
        char *end = NULL;
        errno = 0;
        double val = strtod(i, &end);
        if (errno == 0 && end != i && *end == '\0' && isfinite(val) && val >= 0.0) {
            interval = val;
        } else {
            fprintf(stderr, "mbcache: invalid MB_SYNC_INTERVAL=\"%s\"; using %.1f\n", i, interval);
        }
    }

    cfd_guard_locked = getenv("MB_GUARD_DEV_LOCK") != NULL;
    log_stats = getenv("MB_CACHE_LOG") != NULL;
    /* go-nfsv4 and anything else NTFS-3G starts must not load this library. */
    unsetenv("DYLD_INSERT_LIBRARIES");
    unsetenv("MB_CACHE_DEVICE");
}

__attribute__((destructor)) static void teardown(void) {
    if (is_fork_child) return;

    pthread_t fth;
    int had_flusher = 0;
    pthread_mutex_lock(&lock);
    stopping = 1;
    pthread_cond_broadcast(&wake);
    if (flusher_on) {
        fth = flusher;
        flusher_on = 0;
        had_flusher = 1;
    }
    pthread_mutex_unlock(&lock);

    if (had_flusher) pthread_join(fth, NULL);
    stop_power_watcher(1);

    int close_fd = -1;
    int lock_fd = -1;
    pthread_mutex_lock(&lock);
    if (cfd >= 0) {
        write_back_full();
        while (head) drop(head);
        dirty = 0;
        first_dirty = 0;
        sync_wanted = 0;
        close_fd = cfd;
        cfd = -1;
        cfd_is_reg = 0;
        cfd_exlock = 0;
        lock_fd = cfd_lock_fd;
        cfd_lock_fd = -1;
        atomic_store_explicit(&cfd_atomic, -1, memory_order_release);
    }
    pthread_mutex_unlock(&lock);

    if (close_fd >= 0) close(close_fd);
    if (lock_fd >= 0) close(lock_fd);
}

static uint32_t slot(uint64_t p) { return (uint32_t)((p * 0x9E3779B97F4A7C15ull) >> 46) & (BUCKETS - 1); }
static struct ent *find(uint64_t p) {
    for (struct ent *e = table[slot(p)]; e; e = e->hnext)
        if (e->pno == p) return e;
    return NULL;
}
static void unlink_lru(struct ent *e) {
    if (e->prev) e->prev->next = e->next;
    else head = e->next;
    if (e->next) e->next->prev = e->prev;
    else tail = e->prev;
    e->prev = e->next = NULL;
}
static void push_lru(struct ent *e) {
    e->prev = NULL;
    e->next = head;
    if (head) head->prev = e;
    head = e;
    if (!tail) tail = e;
}
static void touch(struct ent *e) {
    if (head != e) {
        unlink_lru(e);
        push_lru(e);
    }
}
static void drop(struct ent *e) {
    struct ent **pp = &table[slot(e->pno)];
    while (*pp != e) pp = &(*pp)->hnext;
    *pp = e->hnext;
    unlink_lru(e);
    free(e->data);
    free(e);
    count--;
}
static struct ent *add(uint64_t p) {
    struct ent *e = calloc(1, sizeof *e);
    if (!e || posix_memalign((void **)&e->data, PAGE, PAGE)) {
        free(e);
        errno = ENOMEM;
        return NULL;
    }
    e->pno = p;
    uint32_t s = slot(p);
    e->hnext = table[s];
    table[s] = e;
    push_lru(e);
    count++;
    return e;
}
static size_t page_len(uint64_t p) {
    uint64_t o = p * PAGE;
    return o + PAGE <= dsize ? PAGE : (size_t)(dsize - o);
}

static int full_read(uint64_t off, void *buf, size_t n) {
    size_t done = 0;
    while (done < n) {
        ssize_t r = pread(cfd, (uint8_t *)buf + done, n - done, (off_t)(off + done));
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) {
            errno = EIO;
            return -1;
        }
        done += (size_t)r;
    }
    return 0;
}

static int full_write(uint64_t off, const void *buf, size_t n) {
    size_t done = 0;
    while (done < n) {
        ssize_t r = pwrite(cfd, (const uint8_t *)buf + done, n - done, (off_t)(off + done));
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) {
            errno = EIO;
            return -1;
        }
        done += (size_t)r;
    }
    return 0;
}

static int cmp_pno(const void *a, const void *b) {
    uint64_t x = (*(struct ent *const *)a)->pno;
    uint64_t y = (*(struct ent *const *)b)->pno;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static int cmp_seq(const void *a, const void *b) {
    uint64_t x = (*(struct ent *const *)a)->dirty_seq;
    uint64_t y = (*(struct ent *const *)b)->dirty_seq;
    return x < y ? -1 : (x > y ? 1 : 0);
}

/* Write every dirty page back using the pre-allocated flush_list (zero malloc).
 * In safe mode, pages are ordered by dirty_seq so metadata never overtakes
 * earlier data writes, while still coalescing contiguous sequential runs.
 * In fast mode, pages are sorted by block offset for peak USB-HDD throughput.
 * Called with `lock` held. */
static int write_back(void) {
    if (failed) {
        errno = failed;
        return -1;
    }
    if (!dirty) return 0;
    if (!flush_list || dirty > flush_cap) {
        failed = EIO;
        errno = EIO;
        return -1;
    }
    size_t n = 0;
    for (struct ent *e = head; e; e = e->next) {
        if (e->dirty) {
            if (n >= flush_cap) {
                failed = EIO;
                errno = EIO;
                return -1;
            }
            flush_list[n++] = e;
        }
    }
    qsort(flush_list, n, sizeof *flush_list, cache_mode == MB_MODE_SAFE ? cmp_seq : cmp_pno);
    for (size_t i = 0; i < n;) {
        size_t j = i, bytes = 0;
        while (j < n && (j == i || flush_list[j]->pno == flush_list[j - 1]->pno + 1) && bytes + PAGE <= RUN_MAX) {
            size_t l = page_len(flush_list[j]->pno);
            memcpy(bounce + bytes, flush_list[j]->data, l);
            bytes += l;
            j++;
        }
        if (full_write(flush_list[i]->pno * PAGE, bounce, bytes)) {
            failed = errno ? errno : EIO;
            fprintf(stderr, "mbcache: write-back failed at byte %llu: %s\n",
                    (unsigned long long)(flush_list[i]->pno * PAGE), strerror(failed));
            errno = failed;
            return -1;
        }
        for (size_t k = i; k < j; k++) {
            flush_list[k]->dirty = 0;
            flush_list[k]->dirty_seq = 0;
        }
        dirty -= j - i;
        st_written += bytes;
        i = j;
    }
    st_flushes++;
    first_dirty = 0;
    sync_wanted = 1;
    return 0;
}

static int write_back_full(void) {
    if (write_back()) return -1;
    if (!sync_wanted) return 0;
    int r = 0;
    if (cfd_is_reg) {
        do {
            r = fcntl(cfd, F_FULLFSYNC);
        } while (r < 0 && errno == EINTR);
        if (r) {
            do {
                r = fsync(cfd);
            } while (r < 0 && errno == EINTR);
        }
    } else {
        do {
            r = ioctl(cfd, DKIOCSYNCHRONIZECACHE);
        } while (r < 0 && errno == EINTR);
        if (r) {
            int e = errno;
            if (e == ENOTTY || e == ENOTSUP || e == EINVAL || e == EOPNOTSUPP) {
                /* On macOS raw char disk nodes (/dev/rdiskN), fsync()/F_FULLFSYNC do not
                 * flush the drive's volatile write cache. Log a one-time warning rather
                 * than pretending fsync() synced hardware media, while still failing
                 * sticky on real I/O errors (EIO/ENXIO/etc.). */
                if (!warned_no_sync_cache) {
                    warned_no_sync_cache = 1;
                    fprintf(stderr,
                            "mbcache: WARNING: DKIOCSYNCHRONIZECACHE unsupported (%s); "
                            "hardware drive write cache cannot be explicitly flushed on this node\n",
                            strerror(e));
                }
                r = 0;
            } else {
                errno = e;
            }
        }
    }
    if (r) {
        failed = errno ? errno : EIO;
        fprintf(stderr, "mbcache: drive flush failed: %s\n", strerror(failed));
        errno = failed;
        return -1;
    }
    last_full = now();
    sync_wanted = 0;
    st_full++;
    return 0;
}

static void trim(void) {
    if (dirty >= max_dirty && write_back_full()) return;
    struct ent *e = tail;
    while (count > max_total && e) {
        struct ent *p = e->prev;
        if (!e->dirty) drop(e);
        e = p;
    }
}

static void *flush_loop(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    while (!stopping) {
        struct timespec rel = {0, 250000000};
        pthread_cond_timedwait_relative_np(&wake, &lock, &rel);
        if (stopping || cfd < 0 || failed) continue;
        double n = now();
        if ((dirty && first_dirty && n - first_dirty >= interval) ||
            (sync_wanted && n - last_full >= interval)) {
            write_back_full();
        }
    }
    pthread_mutex_unlock(&lock);
    return NULL;
}

/* ---- macOS sleep/wake power notifications (block/raw devices only) ---- */

struct power_ctx {
    io_connect_t root;
};

static void power_callback(void *refcon, io_service_t service, natural_t msg_type, void *msg_arg) {
    (void)service;
    struct power_ctx *ctx = (struct power_ctx *)refcon;
    switch (msg_type) {
    case kIOMessageCanSystemSleep:
        IOAllowPowerChange(ctx->root, (intptr_t)msg_arg);
        break;
    case kIOMessageSystemWillSleep:
        pthread_mutex_lock(&lock);
        if (cfd >= 0 && !failed) {
            if (log_stats) fprintf(stderr, "mbcache: system will sleep; flushing %zu dirty pages\n", dirty);
            write_back_full();
        }
        pthread_mutex_unlock(&lock);
        IOAllowPowerChange(ctx->root, (intptr_t)msg_arg);
        break;
    case kIOMessageSystemHasPoweredOn:
    default:
        break;
    }
}

static void *power_loop(void *unused) {
    (void)unused;
    struct power_ctx ctx = {.root = IO_OBJECT_NULL};
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    IONotificationPortRef port = NULL;
    io_object_t notifier = IO_OBJECT_NULL;
    io_connect_t root = IORegisterForSystemPower(&ctx, &port, power_callback, &notifier);
    if (root == IO_OBJECT_NULL || !port) {
        pthread_mutex_lock(&power_sync_lock);
        power_started = -1;
        pthread_cond_broadcast(&power_sync_cond);
        pthread_mutex_unlock(&power_sync_lock);
        return NULL;
    }
    ctx.root = root;
    CFRunLoopSourceRef src = IONotificationPortGetRunLoopSource(port);
    CFRunLoopAddSource(rl, src, kCFRunLoopDefaultMode);

    pthread_mutex_lock(&power_sync_lock);
    power_rl = (CFRunLoopRef)CFRetain(rl);
    power_started = 1;
    pthread_cond_broadcast(&power_sync_cond);
    pthread_mutex_unlock(&power_sync_lock);

    for (;;) {
        pthread_mutex_lock(&power_sync_lock);
        int stop = power_stopping;
        pthread_mutex_unlock(&power_sync_lock);
        if (stop) break;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, true);
    }

    CFRunLoopRemoveSource(rl, src, kCFRunLoopDefaultMode);
    IODeregisterForSystemPower(&notifier);
    IOServiceClose(root);
    IONotificationPortDestroy(port);
    return NULL;
}

static void start_power_watcher(void) {
    pthread_mutex_lock(&power_sync_lock);
    if (!power_on && !power_disabled &&
        atomic_load_explicit(&cfd_atomic, memory_order_acquire) >= 0) {
        power_started = 0;
        power_stopping = 0;
        power_rl = NULL;
        if (pthread_create(&power_thread, NULL, power_loop, NULL) == 0) {
            power_on = 1;
        }
    }
    pthread_mutex_unlock(&power_sync_lock);
}

static void stop_power_watcher(int disable) {
    pthread_t th;
    CFRunLoopRef rl = NULL;
    int need_join = 0;

    pthread_mutex_lock(&power_sync_lock);
    if (disable) power_disabled = 1;
    if (power_on) {
        power_stopping = 1;
        while (power_started == 0) pthread_cond_wait(&power_sync_cond, &power_sync_lock);
        th = power_thread;
        rl = power_rl;
        power_rl = NULL;
        power_on = 0;
        power_started = 0;
        need_join = 1;
    }
    pthread_mutex_unlock(&power_sync_lock);

    if (need_join) {
        if (rl) {
            CFRunLoopStop(rl);
            CFRelease(rl);
        }
        pthread_join(th, NULL);
    }
}

/* ---- cached I/O ---- */

static ssize_t cached_read(void *buf, size_t n, uint64_t off) {
    if (failed) {
        errno = failed;
        return -1;
    }
    if (off >= dsize) return 0;
    if (n > dsize - off) n = (size_t)(dsize - off);
    size_t done = 0;
    while (done < n) {
        uint64_t o = off + done, p = o / PAGE;
        size_t in = (size_t)(o % PAGE);
        struct ent *e = find(p);
        if (e) {
            size_t c = PAGE - in;
            if (c > n - done) c = n - done;
            memcpy((uint8_t *)buf + done, e->data + in, c);
            touch(e);
            done += c;
            continue;
        }
        uint64_t last = (off + n - 1) / PAGE, q = p;
        while (q <= last && !find(q) && (q - p + 1) * PAGE <= RUN_MAX) q++;
        uint64_t run_bytes = (q - p) * PAGE;
        if (p * PAGE + run_bytes > dsize) run_bytes = dsize - p * PAGE;
        if (full_read(p * PAGE, bounce, (size_t)run_bytes)) return done ? (ssize_t)done : -1;
        size_t c = (size_t)run_bytes - in;
        if (c > n - done) c = n - done;
        memcpy((uint8_t *)buf + done, bounce + in, c);
        if (run_bytes >= big_read) {
            st_direct += run_bytes;
        } else {
            for (uint64_t k = p; k < q; k++) {
                struct ent *x = add(k);
                if (!x) break;
                memcpy(x->data, bounce + (k - p) * PAGE, page_len(k));
            }
            if (count > max_total) trim();
        }
        done += c;
    }
    trim();
    return (ssize_t)n;
}

static ssize_t cached_write(const void *buf, size_t n, uint64_t off) {
    if (failed) {
        errno = failed;
        return -1;
    }
    if (off >= dsize) {
        errno = ENOSPC;
        return -1;
    }
    if (n > dsize - off) n = (size_t)(dsize - off);
    size_t done = 0;
    while (done < n) {
        uint64_t o = off + done, p = o / PAGE;
        size_t in = (size_t)(o % PAGE), c = PAGE - in;
        if (c > n - done) c = n - done;
        struct ent *e = find(p);
        if (!e) {
            if (!(e = add(p))) return done ? (ssize_t)done : -1;
            if (c < page_len(p) && full_read(p * PAGE, e->data, page_len(p))) {
                int eio = errno ? errno : EIO;
                drop(e);
                if (eio == EIO || eio == ENXIO) {
                    failed = eio;
                    errno = eio;
                    return -1;
                }
                errno = eio;
                return done ? (ssize_t)done : -1;
            }
        } else {
            touch(e);
            /* In safe mode, preserve strict causal write order: if another page was dirtied
             * after this page, flush prior dirty pages before overwriting and bumping dirty_seq. */
            if (cache_mode == MB_MODE_SAFE && e->dirty && e->dirty_seq < next_dirty_seq - 1) {
                if (write_back()) return -1;
            }
        }
        memcpy(e->data + in, (const uint8_t *)buf + done, c);
        e->dirty_seq = next_dirty_seq++;
        if (!e->dirty) {
            e->dirty = 1;
            dirty++;
            if (!first_dirty) first_dirty = now();
        }
        done += c;
        if (dirty >= max_dirty) {
            if (write_back_full()) return -1;
            trim();
        } else if (count > max_total) {
            trim();
        }
    }
    trim();
    return (ssize_t)n;
}

/* Called with `lock` held. 0 = descriptor is not cached. */
static int cached(int fd) { return fd >= 0 && fd == cfd; }

static int real_open(const char *path, int flags, mode_t mode) { return open(path, flags, mode); }

static int open_fallback_lock(const char *dev_path) {
    const char *base = strrchr(dev_path, '/');
    base = base ? base + 1 : dev_path;
    if (!strncmp(base, "rdisk", 5)) base++;
    char lpath[PATH_MAX];
    if (geteuid() == 0) {
        struct stat st;
        if (lstat("/var/run/local.mountbridge", &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != 0 || (st.st_mode & 022)) {
            errno = EACCES;
            return -1;
        }
        snprintf(lpath, sizeof lpath, "/var/run/local.mountbridge/cache-%s.lock", base);
    } else {
        snprintf(lpath, sizeof lpath, "/tmp/mb-cache-%u-%s.lock", (unsigned)geteuid(), base);
    }
    int lfd = open(lpath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lfd < 0) return -1;
    int fr;
    do {
        fr = flock(lfd, LOCK_EX | LOCK_NB);
    } while (fr < 0 && errno == EINTR);
    if (fr != 0) {
        int e = errno;
        close(lfd);
        errno = (e == EWOULDBLOCK || e == EAGAIN) ? EBUSY : e;
        return -1;
    }
    return lfd;
}

int mb_open(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (!want[0] || !path || strcmp(path, want) || (flags & O_ACCMODE) != O_RDWR) {
        return real_open(path, flags, mode);
    }
    pthread_mutex_lock(&lock);
    if (stopping || cfd >= 0) {
        pthread_mutex_unlock(&lock);
        errno = EBUSY;
        return -1;
    }
    char raw[1100];
    const char *target = path;
    int is_dev_node = 0;
    if (!strncmp(path, "/dev/disk", 9)) {
        snprintf(raw, sizeof raw, "/dev/r%s", path + 5);
        target = raw;
        is_dev_node = 1;
    } else if (!strncmp(path, "/dev/rdisk", 10)) {
        is_dev_node = 1;
    }

    int fd = -1;
    int got_exlock = 0;
    int fallback_lock_fd = -1;
    if (is_dev_node) {
        fd = real_open(target, flags | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, mode);
        if (fd >= 0) {
            got_exlock = 1;
            if (!(flags & O_NONBLOCK)) {
                int fl = fcntl(fd, F_GETFL);
                if (fl >= 0) (void)fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
            }
        } else if (errno == EWOULDBLOCK || errno == EAGAIN) {
            pthread_mutex_unlock(&lock);
            errno = EBUSY;
            return -1;
        } else if (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL) {
            if (!cfd_guard_locked) {
                fallback_lock_fd = open_fallback_lock(path);
                if (fallback_lock_fd < 0) {
                    int e = errno;
                    pthread_mutex_unlock(&lock);
                    errno = e;
                    return -1;
                }
            }
            fd = real_open(target, flags | O_CLOEXEC, mode);
            if (fd < 0) {
                int e = errno;
                if (fallback_lock_fd >= 0) close(fallback_lock_fd);
                pthread_mutex_unlock(&lock);
                errno = e;
                return -1;
            }
        } else {
            int e = errno;
            pthread_mutex_unlock(&lock);
            errno = e;
            return -1;
        }
    } else {
        fd = real_open(target, flags | O_CLOEXEC, mode);
        if (fd < 0) {
            int e = errno;
            pthread_mutex_unlock(&lock);
            errno = e;
            return -1;
        }
    }

    struct stat s;
    uint64_t size = 0;
    int is_reg = 0;
    if (!fstat(fd, &s)) {
        if (S_ISREG(s.st_mode)) {
            size = (uint64_t)s.st_size;
            is_reg = 1;
        } else {
            uint32_t bs = 0;
            uint64_t bc = 0;
            if (!ioctl(fd, DKIOCGETBLOCKSIZE, &bs) && !ioctl(fd, DKIOCGETBLOCKCOUNT, &bc) &&
                bs > 0 && bc > 0 && PAGE % bs == 0 && bc <= (uint64_t)INT64_MAX / bs) {
                size = bc * bs;
            }
        }
    }
    if (!table) table = calloc(BUCKETS, sizeof *table);
    if (!bounce && posix_memalign((void **)&bounce, PAGE, RUN_MAX)) bounce = NULL;
    if (!flush_list) {
        size_t need = max_dirty + 1;
        flush_list = calloc(need, sizeof *flush_list);
        flush_cap = flush_list ? need : 0;
    }
    if (!size || !table || !bounce || !flush_list) {
        /* Unknown geometry or OOM: never guess. Fall back to the block device untouched. */
        close(fd);
        if (fallback_lock_fd >= 0) close(fallback_lock_fd);
        pthread_mutex_unlock(&lock);
        fprintf(stderr, "mbcache: %s not cached\n", path);
        return real_open(path, flags, mode);
    }

    cfd = fd;
    cfd_is_reg = is_reg;
    cfd_exlock = got_exlock;
    cfd_lock_fd = fallback_lock_fd;
    dsize = size;
    pos = 0;
    failed = 0;
    warned_no_sync_cache = 0;
    first_dirty = 0;
    sync_wanted = 0;
    last_full = now();
    next_dirty_seq = 1;
    atomic_store_explicit(&cfd_atomic, fd, memory_order_release);
    if (!flusher_on && !stopping && !pthread_create(&flusher, NULL, flush_loop, NULL)) flusher_on = 1;
    pthread_mutex_unlock(&lock);

    if (!is_reg) start_power_watcher();
    if (log_stats) {
        fprintf(stderr, "mbcache: %s cached via %s (%llu bytes, mode=%s)\n",
                path, target, (unsigned long long)size, cache_mode == MB_MODE_SAFE ? "safe" : "fast");
    }
    return fd;
}

int mb_close(int fd) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return close(fd);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return close(fd);
    }
    int r = write_back_full(), err = errno;
    while (head) drop(head);
    dirty = 0;
    first_dirty = 0;
    sync_wanted = 0;
    cfd = -1;
    cfd_is_reg = 0;
    cfd_exlock = 0;
    int lock_fd = cfd_lock_fd;
    cfd_lock_fd = -1;
    atomic_store_explicit(&cfd_atomic, -1, memory_order_release);
    if (log_stats) {
        fprintf(stderr,
                "mbcache: closed; written %llu bytes in %llu write-backs, %llu drive flushes, "
                "%llu syncs coalesced, %llu bytes read directly\n",
                (unsigned long long)st_written, (unsigned long long)st_flushes,
                (unsigned long long)st_full, (unsigned long long)st_coalesced,
                (unsigned long long)st_direct);
    }
    pthread_mutex_unlock(&lock);

    stop_power_watcher(0);
    int c = close(fd);
    if (lock_fd >= 0) close(lock_fd);
    if (r) {
        errno = err;
        return -1;
    }
    return c;
}

ssize_t mb_pread(int fd, void *buf, size_t n, off_t off) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return pread(fd, buf, n, off);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return pread(fd, buf, n, off);
    }
    ssize_t r = off < 0 ? (errno = EINVAL, -1) : cached_read(buf, n, (uint64_t)off);
    pthread_mutex_unlock(&lock);
    return r;
}

ssize_t mb_pwrite(int fd, const void *buf, size_t n, off_t off) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return pwrite(fd, buf, n, off);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return pwrite(fd, buf, n, off);
    }
    ssize_t r = off < 0 ? (errno = EINVAL, -1) : cached_write(buf, n, (uint64_t)off);
    pthread_mutex_unlock(&lock);
    return r;
}

ssize_t mb_read(int fd, void *buf, size_t n) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return read(fd, buf, n);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return read(fd, buf, n);
    }
    ssize_t r = cached_read(buf, n, pos);
    if (r > 0) pos += (uint64_t)r;
    pthread_mutex_unlock(&lock);
    return r;
}

ssize_t mb_write(int fd, const void *buf, size_t n) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return write(fd, buf, n);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return write(fd, buf, n);
    }
    ssize_t r = cached_write(buf, n, pos);
    if (r > 0) pos += (uint64_t)r;
    pthread_mutex_unlock(&lock);
    return r;
}

off_t mb_lseek(int fd, off_t off, int whence) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return lseek(fd, off, whence);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return lseek(fd, off, whence);
    }
    __int128 base = whence == SEEK_SET ? 0
                  : whence == SEEK_CUR ? (__int128)pos
                  : whence == SEEK_END ? (__int128)dsize
                  : -1;
    __int128 target = base + (__int128)off;
    off_t r;
    if (base < 0 || target < 0 || target > (__int128)INT64_MAX) {
        errno = EINVAL;
        r = -1;
    } else {
        pos = (uint64_t)target;
        r = (off_t)pos;
    }
    pthread_mutex_unlock(&lock);
    return r;
}

static int sync_request(void) {
    if (failed) {
        errno = failed;
        return -1;
    }
    if (cache_mode == MB_MODE_SAFE) return write_back_full();
    if (now() - last_full >= interval) return write_back_full();
    sync_wanted = 1;
    st_coalesced++;
    pthread_cond_signal(&wake);
    return 0;
}

int mb_fsync(int fd) {
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) return fsync(fd);
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return fsync(fd);
    }
    int r = sync_request();
    pthread_mutex_unlock(&lock);
    return r;
}

enum fcntl_arg_kind {
    FCNTL_NOARG,
    FCNTL_INT,
    FCNTL_OFF,
    FCNTL_PTR
};

static enum fcntl_arg_kind fcntl_kind(int cmd) {
    switch (cmd) {
    case F_GETFD:
    case F_GETFL:
    case F_GETOWN:
    case F_FULLFSYNC:
    case F_FLUSH_DATA:
    case F_CHKCLEAN:
    case F_FREEZE_FS:
    case F_THAW_FS:
    case F_GETPROTECTIONCLASS:
    case F_GETPROTECTIONLEVEL:
    case F_GETNOSIGPIPE:
#ifdef F_BARRIERFSYNC
    case F_BARRIERFSYNC:
#endif
#ifdef F_GETLEASE
    case F_GETLEASE:
#endif
#ifdef F_GETCONFINED
    case F_GETCONFINED:
#endif
        return FCNTL_NOARG;
    case F_DUPFD:
    case F_DUPFD_CLOEXEC:
    case F_SETFD:
    case F_SETFL:
    case F_SETOWN:
    case F_RDAHEAD:
    case F_NOCACHE:
    case F_GLOBAL_NOCACHE:
    case F_NODIRECT:
    case F_SETPROTECTIONCLASS:
    case F_SETBACKINGSTORE:
    case F_SETNOSIGPIPE:
    case F_SINGLE_WRITER:
#ifdef F_SETLEASE
    case F_SETLEASE:
#endif
#ifdef F_NOCACHE_EXT
    case F_NOCACHE_EXT:
#endif
#ifdef F_SETCONFINED
    case F_SETCONFINED:
#endif
#ifdef F_TRANSFEREXTENTS
    case F_TRANSFEREXTENTS:
#endif
        return FCNTL_INT;
    case F_SETSIZE:
        return FCNTL_OFF;
    default:
        return FCNTL_PTR;
    }
}

static int dispatch_fcntl(int fd, int cmd, enum fcntl_arg_kind kind, int iarg, off_t oarg, void *parg) {
    switch (kind) {
    case FCNTL_NOARG: return fcntl(fd, cmd);
    case FCNTL_INT:   return fcntl(fd, cmd, iarg);
    case FCNTL_OFF:   return fcntl(fd, cmd, oarg);
    case FCNTL_PTR:   return fcntl(fd, cmd, parg);
    }
    return fcntl(fd, cmd);
}

int mb_fcntl(int fd, int cmd, ...) {
    enum fcntl_arg_kind kind = fcntl_kind(cmd);
    int iarg = 0;
    off_t oarg = 0;
    void *parg = NULL;
    if (kind != FCNTL_NOARG) {
        va_list ap;
        va_start(ap, cmd);
        if (kind == FCNTL_INT) iarg = va_arg(ap, int);
        else if (kind == FCNTL_OFF) oarg = va_arg(ap, off_t);
        else parg = va_arg(ap, void *);
        va_end(ap);
    }
    if (fd < 0 || fd != atomic_load_explicit(&cfd_atomic, memory_order_relaxed)) {
        return dispatch_fcntl(fd, cmd, kind, iarg, oarg, parg);
    }
    pthread_mutex_lock(&lock);
    if (!cached(fd)) {
        pthread_mutex_unlock(&lock);
        return dispatch_fcntl(fd, cmd, kind, iarg, oarg, parg);
    }
    int r;
    if (cmd == F_FULLFSYNC || cmd == F_FLUSH_DATA
#ifdef F_BARRIERFSYNC
        || cmd == F_BARRIERFSYNC
#endif
    ) {
        r = sync_request();
    } else if (cmd == F_SETLK || cmd == F_SETLKW || cmd == F_GETLK) {
        r = fcntl(fd, cmd, parg);
        /* Raw char disk nodes (/dev/rdiskN) may not support POSIX record locks.
         * Only treat ENOTSUP/EOPNOTSUPP/EINVAL as satisfied when this is a raw
         * device node AND we hold an exclusive lock (O_EXLOCK, mb-guard's
         * per-device flock, or our own fallback lock file). Never suppress real
         * lock contention (EAGAIN/EACCES) or regular-file errors. */
        if (r < 0 && !cfd_is_reg &&
            (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL) &&
            (cfd_exlock || cfd_lock_fd >= 0 || cfd_guard_locked)) {
            if (cmd == F_GETLK && parg) ((struct flock *)parg)->l_type = F_UNLCK;
            r = 0;
        }
    } else {
        r = dispatch_fcntl(fd, cmd, kind, iarg, oarg, parg);
    }
    pthread_mutex_unlock(&lock);
    return r;
}

#ifndef MBCACHE_DIRECT_LINK
DYLD_INTERPOSE(mb_open, open)
DYLD_INTERPOSE(mb_close, close)
DYLD_INTERPOSE(mb_pread, pread)
DYLD_INTERPOSE(mb_pwrite, pwrite)
DYLD_INTERPOSE(mb_read, read)
DYLD_INTERPOSE(mb_write, write)
DYLD_INTERPOSE(mb_lseek, lseek)
DYLD_INTERPOSE(mb_fsync, fsync)
DYLD_INTERPOSE(mb_fcntl, fcntl)
#endif
