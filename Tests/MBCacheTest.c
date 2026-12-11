// SPDX-License-Identifier: GPL-3.0-or-later
/* Model & reliability test for Sources/NTFSCache/mbcache.c.
 * Run with:
 *   DYLD_INSERT_LIBRARIES=libmbcache.dylib MB_CACHE_DEVICE=IMAGE mbcache-test IMAGE SEED OPS
 *
 * Verifies:
 *   - Byte-exact equivalence against an in-memory model over random pread/pwrite/read/write/lseek/sync.
 *   - MB_EXPECT_CACHED=1: fresh unwritten write is held in cache before sync.
 *   - MB_EXPECT_SAFE_SYNC=1: in default safe mode, both fsync() and F_FULLFSYNC immediately flush to disk.
 *   - MB_EXPECT_FAST_COALESCE=1: in fast mode with long interval, fsync() coalesces, dirty overflow flushes.
 *   - MB_TEST_LOCKFREE=1: concurrent non-cached pipe I/O + async-signal-safe SIGUSR1 self-pipe writes
 *     never deadlock even while the cached device is actively flushing.
 *   - MB_TEST_FCNTL_2ARG=1: 2-arg fcntl(F_GETFL/F_GETFD/F_FULLFSYNC) works cleanly on both cached and
 *     non-cached fds without variadic UB.
 *   - MB_TEST_EXLOCK=1: second open on an attached /dev/diskN fails with EBUSY (exclusive O_EXLOCK).
 * Image files and attached test images only. */

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static uint64_t rs;
static uint64_t rnd(void) {
    rs ^= rs << 13;
    rs ^= rs >> 7;
    rs ^= rs << 17;
    return rs;
}
static size_t pick_len(void) {
    switch (rnd() % 6) {
    case 0: return 1 + rnd() % 16;
    case 1: return 1 + rnd() % 1024;
    case 2: return 512 * (1 + rnd() % 8);
    case 3: return 4096 * (1 + rnd() % 16);
    case 4: return 1 + rnd() % 300000;
    default: return 1 + rnd() % (3u << 20);
    }
}
#define FAIL(...)                                 \
    do {                                          \
        fprintf(stderr, __VA_ARGS__);             \
        fputc('\n', stderr);                      \
        exit(1);                                  \
    } while (0)

/* ---- async-signal-safety & lock-free non-cached FD stress harness ---- */

static int sig_pipe_wr = -1;
static _Atomic int sig_writes = 0;
static _Atomic int stop_helper_thread = 0;

static void on_sigusr1(int sig) {
    (void)sig;
    if (sig_pipe_wr >= 0) {
        char b = 'S';
        if (write(sig_pipe_wr, &b, 1) == 1) {
            atomic_fetch_add_explicit(&sig_writes, 1, memory_order_relaxed);
        }
    }
}

struct pipe_ctx {
    int rfd, wfd;
    pthread_t main_tid;
    int send_signals;
    int ok;
};

static void *noncached_worker(void *arg) {
    struct pipe_ctx *c = (struct pipe_ctx *)arg;
    int iters = 0;
    while (!atomic_load_explicit(&stop_helper_thread, memory_order_relaxed)) {
        char out[16] = "lockfree-ping!!", in[16];
        if (write(c->wfd, out, sizeof out) != (ssize_t)sizeof out) {
            c->ok = 0;
            return NULL;
        }
        if (read(c->rfd, in, sizeof in) != (ssize_t)sizeof in || memcmp(out, in, sizeof out) != 0) {
            c->ok = 0;
            return NULL;
        }
        if (fcntl(c->rfd, F_GETFL) < 0 || fcntl(c->wfd, F_GETFD) < 0) {
            c->ok = 0;
            return NULL;
        }
        if (c->send_signals && (iters % 16 == 0)) {
            pthread_kill(c->main_tid, SIGUSR1);
        }
        iters++;
    }
    c->ok = 1;
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 4 && argc != 6) FAIL("usage: mbcache-test TARGET SEED OPS [BACKING MODEL_OUT]");
    const char *image = argv[1];
    rs = strtoull(argv[2], NULL, 10) * 2 + 1;
    long ops = atol(argv[3]);
    int device = !strncmp(image, "/dev/", 5);
    if (device && (argc != 6 || !getenv("MB_TEST_ATTACHED_IMAGE"))) FAIL("device targets must be attached test images");
    struct stat s;
    if (stat(device ? argv[4] : image, &s)) FAIL("stat");
    size_t size = (size_t)s.st_size;
    uint8_t *model = malloc(size), *buf = malloc(4u << 20), *chk = malloc(4u << 20);
    if (!model || !buf || !chk) FAIL("malloc");
    int plain = open(device ? argv[4] : image, O_RDONLY);
    if (plain < 0 || pread(plain, model, size, 0) != (ssize_t)size) FAIL("read model");
    int fd = open(image, O_RDWR);
    if (fd < 0) FAIL("open: %s", strerror(errno));

    /* Test 2-arg fcntl (F_GETFL, F_GETFD) on both cached and non-cached fds. */
    if (getenv("MB_TEST_FCNTL_2ARG")) {
        int fl1 = fcntl(fd, F_GETFL);
        int fd1 = fcntl(fd, F_GETFD);
        int fl2 = fcntl(plain, F_GETFL);
        int fd2 = fcntl(plain, F_GETFD);
        if (fl1 < 0 || fd1 < 0 || fl2 < 0 || fd2 < 0) FAIL("2-arg fcntl failed");
        if ((fl1 & O_ACCMODE) != O_RDWR) FAIL("cached fd F_GETFL mismatch: %d", fl1);
        if ((fl2 & O_ACCMODE) != O_RDONLY) FAIL("plain fd F_GETFL mismatch: %d", fl2);
    }

    /* Exclusive lock check: second O_RDWR open on the same cached device must fail EBUSY. */
    if (getenv("MB_TEST_EXLOCK")) {
        int fd2 = open(image, O_RDWR);
        if (fd2 >= 0) {
            close(fd2);
            FAIL("second open succeeded when exclusive lock was expected");
        }
        if (errno != EBUSY) FAIL("expected EBUSY on second open, got %s", strerror(errno));
    }

    /* The cache must be in front: a fresh write is not on disk before a sync. */
    uint8_t mark[4096];
    memset(mark, 0x5A, sizeof mark);
    if (getenv("MB_EXPECT_CACHED")) {
        if (pwrite(fd, mark, sizeof mark, 8192) != 4096) FAIL("mark write");
        if (pread(plain, chk, 4096, 8192) != 4096) FAIL("mark read");
        if (!memcmp(chk, mark, 4096)) FAIL("write reached the file immediately: cache not active");
        memcpy(model + 8192, mark, 4096);
    }

    /* Safe-mode durability check: fsync() and F_FULLFSYNC MUST flush immediately. */
    if (getenv("MB_EXPECT_SAFE_SYNC")) {
        uint8_t m1[4096], m2[4096];
        memset(m1, 0xA1, sizeof m1);
        memset(m2, 0xB2, sizeof m2);
        if (pwrite(fd, m1, sizeof m1, 16384) != 4096) FAIL("safe sync write 1");
        if (fsync(fd) != 0) FAIL("safe fsync failed: %s", strerror(errno));
        if (pread(plain, chk, 4096, 16384) != 4096) FAIL("safe read 1");
        if (memcmp(chk, m1, 4096) != 0) FAIL("safe mode fsync did NOT flush to disk!");
        memcpy(model + 16384, m1, 4096);

        if (pwrite(fd, m2, sizeof m2, 20480) != 4096) FAIL("safe sync write 2");
        if (fcntl(fd, F_FULLFSYNC) != 0) FAIL("safe F_FULLFSYNC failed: %s", strerror(errno));
        if (pread(plain, chk, 4096, 20480) != 4096) FAIL("safe read 2");
        if (memcmp(chk, m2, 4096) != 0) FAIL("safe mode F_FULLFSYNC did NOT flush to disk!");
        memcpy(model + 20480, m2, 4096);
    }

    /* Fast-mode coalescing + dirty-overflow flush check. */
    if (getenv("MB_EXPECT_FAST_COALESCE")) {
        uint8_t m1[4096];
        memset(m1, 0xC3, sizeof m1);
        if (pwrite(fd, m1, sizeof m1, 24576) != 4096) FAIL("fast write");
        if (fsync(fd) != 0) FAIL("fast fsync: %s", strerror(errno));
        if (pread(plain, chk, 4096, 24576) != 4096) FAIL("fast read");
        if (memcmp(chk, m1, 4096) == 0) FAIL("fast mode with long interval did not coalesce fsync");
        memcpy(model + 24576, m1, 4096);

        /* Overflow dirty limit (test sets MB_CACHE_DIRTY_MB=1 -> 1 MiB): must flush to disk. */
        size_t over = (1u << 20) + 65536u;
        uint8_t *big = malloc(over);
        if (!big) FAIL("malloc overflow");
        memset(big, 0xD4, over);
        if (pwrite(fd, big, over, 65536) != (ssize_t)over) FAIL("overflow write");
        memcpy(model + 65536, big, over);
        if (pread(plain, chk, 4096, 24576) != 4096) FAIL("post-overflow read");
        if (memcmp(chk, m1, 4096) != 0) FAIL("fast mode dirty overflow did NOT flush prior dirty page");
        free(big);
    }

    /* HIGH-12 regression: MB_MODE_SAFE dirty-page rewrite ordering.
     * Write A1 to page 10, then B2 to page 11, then rewrite A3 to page 10.
     * Safe mode MUST flush A1 & B2 to disk BEFORE applying A3 to page 10 so B2
     * can never overtake A1 in dirty_seq order. */
    if (getenv("MB_TEST_SAFE_REWRITE_ORDER")) {
        uint8_t a1[4096], b2[4096], a3[4096];
        memset(a1, 0x11, sizeof a1);
        memset(b2, 0x22, sizeof b2);
        memset(a3, 0x33, sizeof a3);
        const off_t off_a = 10 * 4096;
        const off_t off_b = 11 * 4096;

        if (pwrite(fd, a1, sizeof a1, off_a) != 4096) FAIL("safe rewrite A1");
        if (pwrite(fd, b2, sizeof b2, off_b) != 4096) FAIL("safe rewrite B2");
        if (pread(plain, chk, 4096, off_a) != 4096 || memcmp(chk, a1, 4096) == 0)
            FAIL("safe rewrite: A1 unexpectedly flushed before rewrite");
        if (pread(plain, chk, 4096, off_b) != 4096 || memcmp(chk, b2, 4096) == 0)
            FAIL("safe rewrite: B2 unexpectedly flushed before rewrite");

        /* Overwriting page A after page B was dirtied must trigger write_back() of A1 & B2 FIRST! */
        if (pwrite(fd, a3, sizeof a3, off_a) != 4096) FAIL("safe rewrite A3");
        if (pread(plain, chk, 4096, off_a) != 4096 || memcmp(chk, a1, 4096) != 0)
            FAIL("HIGH-12 regression: rewriting older dirty page did NOT flush A1 first");
        if (pread(plain, chk, 4096, off_b) != 4096 || memcmp(chk, b2, 4096) != 0)
            FAIL("HIGH-12 regression: rewriting older dirty page did NOT flush B2 first");
        /* Cached view of page A must hold A3, not yet flushed to disk. */
        if (pread(fd, chk, 4096, off_a) != 4096 || memcmp(chk, a3, 4096) != 0)
            FAIL("safe rewrite: cached read of A3 mismatch");
        if (fsync(fd) != 0) FAIL("safe rewrite fsync: %s", strerror(errno));
        if (pread(plain, chk, 4096, off_a) != 4096 || memcmp(chk, a3, 4096) != 0)
            FAIL("safe rewrite: A3 not on disk after fsync");

        memcpy(model + off_a, a3, 4096);
        memcpy(model + off_b, b2, 4096);
    }

    /* HIGH-13 regression: RAM cap during a single large pwrite exceeding max_total. */
    if (getenv("MB_TEST_RAM_CAP")) {
        size_t big_len = 20u << 20; /* 20 MiB single write while max_dirty=1MB, max_clean=0MB */
        if (big_len > size) big_len = size & ~(size_t)4095;
        uint8_t *bigw = malloc(big_len);
        if (!bigw) FAIL("malloc ram cap");
        memset(bigw, 0x7E, big_len); /* fault pages in BEFORE measuring cache RSS delta */
        mach_task_basic_info_data_t info_before, info_after;
        mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info_before, &cnt) != KERN_SUCCESS)
            FAIL("task_info before");
        if (pwrite(fd, bigw, big_len, 0) != (ssize_t)big_len) FAIL("ram cap pwrite");
        cnt = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info_after, &cnt) != KERN_SUCCESS)
            FAIL("task_info after");
        uint64_t rss_delta = (info_after.resident_size > info_before.resident_size)
                                 ? (info_after.resident_size - info_before.resident_size)
                                 : 0ULL;
        /* Without HIGH-13 trim() inside cached_write loop, 20 MiB write grows cache by ~20+ MiB.
         * With trim(), max_dirty=1MB + max_clean=0MB keeps growth well below 8 MiB. */
        if (rss_delta > (10ULL << 20)) {
            FAIL("HIGH-13 regression: cache RAM grew by %llu bytes during %zu-byte write (expected <10 MiB)",
                 (unsigned long long)rss_delta, big_len);
        }
        memcpy(model, bigw, big_len);
        free(bigw);
    }

    /* Optional lock-free pass-through + SIGUSR1 self-pipe stress thread. */
    int lockfree_on = getenv("MB_TEST_LOCKFREE") != NULL;
    int pfd[2] = {-1, -1}, spfd[2] = {-1, -1};
    pthread_t helper_th;
    struct pipe_ctx pctx = {.rfd = -1, .wfd = -1, .main_tid = pthread_self(), .send_signals = 1, .ok = 0};
    if (lockfree_on) {
        if (pipe(pfd) != 0 || pipe(spfd) != 0) FAIL("pipe");
        int fl = fcntl(spfd[1], F_GETFL);
        if (fl >= 0) (void)fcntl(spfd[1], F_SETFL, fl | O_NONBLOCK);
        sig_pipe_wr = spfd[1];
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_sigusr1;
        sa.sa_flags = SA_RESTART;
        if (sigaction(SIGUSR1, &sa, NULL) != 0) FAIL("sigaction");
        pctx.rfd = pfd[0];
        pctx.wfd = pfd[1];
        if (pthread_create(&helper_th, NULL, noncached_worker, &pctx) != 0) FAIL("pthread_create");
    }

    uint64_t pos = 0;
    for (long i = 0; i < ops; i++) {
        unsigned op = rnd() % 100;
        size_t n = pick_len();
        uint64_t off = rnd() % (size + 8192);
        if (rnd() % 4 == 0) off &= ~(uint64_t)4095;
        if (off > size) off = size;
        if (n > (4u << 20)) n = 4u << 20;
        if (op < 35) {
            for (size_t k = 0; k < n; k++) buf[k] = (uint8_t)rnd();
            ssize_t w = pwrite(fd, buf, n, (off_t)off);
            size_t expect = off >= size ? 0 : (n < size - off ? n : size - off);
            if (off >= size) {
                if (w != -1) FAIL("op %ld: write past end returned %zd", i, w);
                continue;
            }
            if (w != (ssize_t)expect) FAIL("op %ld: pwrite %zu@%llu returned %zd", i, n, (unsigned long long)off, w);
            memcpy(model + off, buf, expect);
        } else if (op < 70) {
            ssize_t r = pread(fd, buf, n, (off_t)off);
            size_t expect = off >= size ? 0 : (n < size - off ? n : size - off);
            if (r != (ssize_t)expect) FAIL("op %ld: pread %zu@%llu returned %zd", i, n, (unsigned long long)off, r);
            if (memcmp(buf, model + off, expect)) FAIL("op %ld: pread %zu@%llu differs from the model", i, n, (unsigned long long)off);
        } else if (op < 80) {
            if (lseek(fd, (off_t)off, SEEK_SET) != (off_t)off) FAIL("lseek");
            pos = off;
            ssize_t r = read(fd, buf, n);
            size_t expect = pos >= size ? 0 : (n < size - pos ? n : size - pos);
            if (r != (ssize_t)expect || memcmp(buf, model + pos, expect)) FAIL("op %ld: read after lseek", i);
            if (lseek(fd, 0, SEEK_CUR) != (off_t)(pos + expect)) FAIL("op %ld: position after read", i);
        } else if (op < 90) {
            if (off >= size) continue;
            if (lseek(fd, (off_t)off, SEEK_SET) != (off_t)off) FAIL("lseek");
            for (size_t k = 0; k < n; k++) buf[k] = (uint8_t)rnd();
            size_t expect = n < size - off ? n : size - off;
            if (write(fd, buf, n) != (ssize_t)expect) FAIL("op %ld: write after lseek", i);
            memcpy(model + off, buf, expect);
        } else if (op < 94) {
            if (fsync(fd)) FAIL("fsync: %s", strerror(errno));
        } else if (op < 98) {
            if (fcntl(fd, F_FULLFSYNC)) FAIL("F_FULLFSYNC: %s", strerror(errno));
        } else {
            if (lseek(fd, 0, SEEK_END) != (off_t)size) FAIL("SEEK_END");
        }
    }

    if (lockfree_on) {
        atomic_store_explicit(&stop_helper_thread, 1, memory_order_relaxed);
        pthread_join(helper_th, NULL);
        sig_pipe_wr = -1;
        signal(SIGUSR1, SIG_DFL);
        close(pfd[0]);
        close(pfd[1]);
        close(spfd[0]);
        close(spfd[1]);
        if (!pctx.ok) FAIL("lock-free non-cached pipe worker failed");
        if (atomic_load_explicit(&sig_writes, memory_order_relaxed) <= 0) FAIL("no SIGUSR1 self-pipe writes delivered");
    }

    if (close(fd)) FAIL("close: %s", strerror(errno));
    if (device) {
        FILE *f = fopen(argv[5], "wb");
        if (!f || fwrite(model, 1, size, f) != size || fclose(f)) FAIL("model out");
        printf("ok %ld ops on %s, model written\n", ops, image);
        return 0;
    }
    uint8_t *disk = malloc(size);
    if (!disk) FAIL("malloc disk");
    if (pread(plain, disk, size, 0) != (ssize_t)size) FAIL("reread");
    if (memcmp(disk, model, size)) {
        size_t k = 0;
        while (disk[k] == model[k]) k++;
        FAIL("image differs from the model after close, first at byte %zu", k);
    }
    printf("ok %ld ops, %zu bytes identical\n", ops, size);
    return 0;
}
