// SPDX-License-Identifier: GPL-3.0-or-later
// Darwin NFSv3 transport. No portmapper, TCP listener, mountd or shared export.
#include "LocalNFS.h"
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <nfs/nfs.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <poll.h>
#include <locale.h>
#include "MountLabel.h"
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOMedia.h>
#ifdef MB_USE_MBCACHE
#include "mbcache.h"
#endif

static volatile sig_atomic_t g_stop_requested = 0;

static void on_stop_signal(int sig) {
    (void)sig;
    g_stop_requested = 1;
}

static void tune_socket_buffers(int s) {
    static const int sizes[] = {1048576, 524288, 262144, 131072};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        int sz = sizes[i];
        if (setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sz, sizeof sz) == 0) {
            break;
        }
    }
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        int sz = sizes[i];
        if (setsockopt(s, SOL_SOCKET, SO_RCVBUF, &sz, sizeof sz) == 0) {
            break;
        }
    }
}

static bool parse_u32_id(const char *s, uint32_t *out) {
    if (!s || !*s || s[0] == '-' || s[0] == '+') return false;
    errno = 0;
    char *end = NULL;
    unsigned long val = strtoul(s, &end, 10);
    if (errno != 0 || !end || *end != '\0' || val > UINT32_MAX) return false;
    *out = (uint32_t)val;
    return true;
}

typedef struct {
    const char *component;
    const char *label;
    char from[MNAMELEN];
} MountNames;

#define BIT(x) (1U << (x))
// Encode the public nfs.h XDR mount ABI. Pass the root handle directly to the
// kernel. No export discovery, mount RPC or credentials in command arguments.
static int mount_export(Export *e, const char *path, const char *endpoint, const MountNames *names) {
    unsigned char args[4096];
    XDR x = {args, 0, sizeof args, false};
    uint32_t fields = BIT(NFS_MATTR_FLAGS) | BIT(NFS_MATTR_NFS_VERSION) |
                      BIT(NFS_MATTR_READ_SIZE) | BIT(NFS_MATTR_WRITE_SIZE) | BIT(NFS_MATTR_READDIR_SIZE) |
                      BIT(NFS_MATTR_READAHEAD) | BIT(NFS_MATTR_LOCK_MODE) | BIT(NFS_MATTR_SECURITY) |
                      BIT(NFS_MATTR_SOCKET_TYPE) | BIT(NFS_MATTR_REQUEST_TIMEOUT) |
                      BIT(NFS_MATTR_SOFT_RETRY_COUNT) | BIT(NFS_MATTR_DEAD_TIMEOUT) |
                      BIT(NFS_MATTR_FH) | BIT(NFS_MATTR_FS_LOCATIONS) |
                      BIT(NFS_MATTR_MNTFLAGS) | BIT(NFS_MATTR_MNTFROM) | BIT(NFS_MATTR_LOCAL_NFS_PORT);
    uint32_t flags = BIT(NFS_MFLAG_RDIRPLUS) | BIT(NFS_MFLAG_NOQUOTA) | BIT(NFS_MFLAG_NFC) |
                     BIT(NFS_MFLAG_INTR) | BIT(NFS_MFLAG_SOFT);
    int vfs = MNT_NOSUID | MNT_NODEV | (e->ro ? MNT_RDONLY : 0);
    put32(&x, NFS_ARGSVERSION_XDR);
    put32(&x, 0);
    put32(&x, NFS_XDRARGS_VERSION_0);
    put32(&x, 2);
    put32(&x, fields);
    put32(&x, 0);
    put32(&x, 0);
    size_t start = x.pos;
    /* Bit 0: NFS_MATTR_FLAGS */
    put32(&x, 1);
    put32(&x, flags | BIT(NFS_MFLAG_CALLUMNT));
    put32(&x, 1);
    put32(&x, flags);
    /* Bit 1: NFS_MATTR_NFS_VERSION */
    put32(&x, 3);
    /* Bit 3: NFS_MATTR_READ_SIZE */
    put32(&x, IO_LIMIT);
    /* Bit 4: NFS_MATTR_WRITE_SIZE */
    put32(&x, IO_LIMIT);
    /* Bit 5: NFS_MATTR_READDIR_SIZE */
    put32(&x, 32768);
    /* Bit 6: NFS_MATTR_READAHEAD (4 * 128 KiB = 512 KiB; avoids flooding local server) */
    put32(&x, 4);
    /* Bit 11: NFS_MATTR_LOCK_MODE */
    put32(&x, NFS_LOCK_MODE_LOCAL);
    /* Bit 12: NFS_MATTR_SECURITY ([RPCAUTH_SYS = 1]) */
    put32(&x, 1);
    put32(&x, 1);
    /* Bit 14: NFS_MATTR_SOCKET_TYPE */
    string(&x, "ticotsord");
    /* Bit 17: NFS_MATTR_REQUEST_TIMEOUT (3s initial timeout tolerates USB HDD spin-up & sync) */
    put32(&x, 3);
    put32(&x, 0);
    /* Bit 18: NFS_MATTR_SOFT_RETRY_COUNT (10 retries => ~30s tolerance before soft ETIMEDOUT) */
    put32(&x, 10);
    /* Bit 19: NFS_MATTR_DEAD_TIMEOUT (0 = disable XNU 60s forced RO dead-unmount; mb-guard handles detach) */
    put32(&x, 0);
    put32(&x, 0);
    /* Bit 20: NFS_MATTR_FH */
    handle(&x, e, e->root);
    // Finder reads the server and export components as display metadata.
    // The address stays empty and LOCAL_NFS_PORT carries the Unix socket.
    put32(&x, 1);
    put32(&x, 1);
    string(&x, "MountBridge");
    put32(&x, 1);
    string(&x, "");
    put32(&x, 0);
    put32(&x, 2);
    string(&x, names->component);
    string(&x, names->label);
    put32(&x, 0);
    put32(&x, vfs);
    string(&x, names->from);
    string(&x, endpoint);
    if (x.bad) {
        errno = EOVERFLOW;
        return -1;
    }
    size_t length = x.pos;
    x.pos = 4;
    put32(&x, length);
    x.pos = start - 4;
    put32(&x, length - start);
    return mount("nfs", path, vfs, args);
}

static int read_exact(int fd, void *buf, size_t n) {
    while (n) {
        ssize_t got = recv(fd, buf, n, 0);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return -1;
        }
        n -= got;
        buf = (char *)buf + got;
    }
    return 0;
}
static int serve_record(int client, Export *e) {
    static unsigned char request[RECORD_LIMIT], reply[RECORD_LIMIT + 4];
    size_t length = 0;
    for (unsigned pieces = 0;; pieces++) {
        uint32_t h;
        if (pieces >= 64 || read_exact(client, &h, 4)) {
            return -1;
        }
        h = ntohl(h);
        size_t n = h & 0x7fffffff;
        if (n > sizeof request - length || read_exact(client, request + length, n)) {
            return -1;
        }
        length += n;
        if (h >> 31) {
            break;
        }
    }
    XDR r = {request, 0, length, false}, w = {reply + 4, 0, RECORD_LIMIT, false};
    rpc_request(e, &r, &w);
#ifdef MB_NFS_TRACE
    fprintf(stderr, "rpc %u len=%zu sent=%zu consumed=%zu bad=%d status=%u\n", request[23], length, w.pos,
            r.pos, r.bad, reply[31]);
#endif
    if (w.bad || !w.pos) {
        return -1;
    }
    uint32_t h = htonl(0x80000000U | (uint32_t)w.pos);
    memcpy(reply, &h, 4);
    size_t sent = 0;
    while (sent < w.pos + 4) {
        ssize_t n = send(client, reply + sent, w.pos + 4 - sent, 0);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return -1;
        }
        sent += n;
    }
    return 0;
}
static int mounted(const char *path, const char *from) {
    struct statfs *m = NULL;
    int n = getmntinfo_r_np(&m, MNT_NOWAIT);
    int present = n <= 0 ? -1 : 0;
    for (int i = 0; i < n; i++) {
        if (!strcmp(m[i].f_mntonname, path) && !strcmp(m[i].f_fstypename, "nfs") &&
            !strcmp(m[i].f_mntfromname, from)) {
            present = 1;
        }
    }
    free(m);
    return present;
}
static int serve(Export *e, const char *path, int fd, const char *addr) {
    // Darwin synthesizes "<socket>:" for AF_LOCAL even with MNTFROM.
    // Preserve this exact identity for the server and the guard. Finder
    // uses the last export component for the user-facing volume name.
    MountNames names = {.component = strrchr(path, '/') + 1, .label = mb_ntfs_label(e->vol)};
    if (!names.label || !valid_display_label(names.label)) names.label = "NTFS";
    int len = snprintf(names.from, sizeof names.from, "<%s>:/%s/%s",
                       addr, names.component, names.label);
    if (len < 0 || (size_t)len >= sizeof names.from) return 1;
    pid_t child = fork();
    if (child < 0) {
        return 1;
    }
    if (!child) {
        close(fd);
        if (mount_export(e, path, addr, &names)) {
            /* Async-signal-safe error write after fork() in a multithreaded process. */
            const char msg[] = "MountBridge mount(nfs) failed\n";
            ssize_t ignored = write(STDERR_FILENO, msg, sizeof(msg) - 1);
            (void)ignored;
            _exit(1);
        }
        _exit(0);
    }
    int result = 1;
    bool active = false;
    enum { MAX_CLIENTS = 8 };
    struct pollfd sock[1 + MAX_CLIENTS];
    sock[0] = (struct pollfd){fd, POLLIN, 0};
    for (int i = 1; i <= MAX_CLIENTS; i++) {
        sock[i] = (struct pollfd){-1, POLLIN, 0};
    }
    for (;;) {
        if (!active) {
            int status;
            pid_t pid = waitpid(child, &status, WNOHANG);
            if (pid < 0 && errno != EINTR) {
                break;
            }
            if (pid == child) {
                if (!WIFEXITED(status) || WEXITSTATUS(status)) {
                    break;
                }
                active = true;
            }
        }
        if (g_stop_requested && (!active || mounted(path, names.from) == 0)) {
            result = active ? 0 : 1;
            break;
        }
        int ready = poll(sock, 1 + MAX_CLIENTS, active ? 300 : 50);
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        if (ready < 0) {
            break;
        }
        int live_clients = 0;
        for (int i = 1; i <= MAX_CLIENTS; i++) {
            if (sock[i].fd < 0) continue;
            if (sock[i].revents) {
                if (serve_record(sock[i].fd, e)) {
                    close(sock[i].fd);
                    sock[i].fd = -1;
                    continue;
                }
            }
            live_clients++;
        }
        if (sock[0].revents & POLLIN) {
            int client = accept(fd, NULL, NULL);
            if (client >= 0) {
                (void)fcntl(client, F_SETFD, FD_CLOEXEC);
                tune_socket_buffers(client);
                struct timeval limit = {30, 0};
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
                int slot = -1;
                for (int i = 1; i <= MAX_CLIENTS; i++) {
                    if (sock[i].fd < 0) {
                        slot = i;
                        break;
                    }
                }
                if (slot < 0) {
                    /* All client slots busy: replace the oldest idle slot only. */
                    slot = 1;
                    close(sock[slot].fd);
                }
                sock[slot].fd = client;
                live_clients++;
            }
        }
        if (active && (ready == 0 || live_clients == 0) && mounted(path, names.from) == 0) {
            result = 0;
            break;
        }
    }
    if (!active && child > 0) {
        int status;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
        }
    }
    for (int i = 1; i <= MAX_CLIENTS; i++) {
        if (sock[i].fd != -1) {
            close(sock[i].fd);
        }
    }
    return result;
}
static bool attached(const char *device) {
    const char *s = getenv("MB_MEDIA_SESSION");
    if (!s || !*s || strspn(s, "0123456789") != strlen(s) || strncmp(device, "/dev/disk", 9)) {
        return false;
    }
    io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault,
                                                     IOBSDNameMatching(kIOMainPortDefault, 0, device + 5));
    if (!media) {
        return false;
    }
    uint64_t id = 0;
    bool ok = IOObjectConformsTo(media, kIOMediaClass) &&
              IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS && id &&
              id == strtoull(s, NULL, 10);
    IOObjectRelease(media);
    return ok;
}
int main(int argc, char **argv) {
    if (argc != 5 || strcmp(argv[3], "-o")) {
        return 2;
    }
    setlocale(LC_CTYPE, "en_US.UTF-8");
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_stop_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    const char *dev = argv[1];
    char path[PATH_MAX];
    struct stat st;
    if (lstat(argv[2], &st) || !S_ISDIR(st.st_mode) || !realpath(argv[2], path)) {
        return 2;
    }
    uid_t user = getuid();
    gid_t group = getgid();
    bool ro = false;
    char *options = argv[4], *token;
    while ((token = strsep(&options, ","))) {
        if (!strcmp(token, "ro") || !strcmp(token, "rdonly")) {
            ro = true;
        }
        if (!strncmp(token, "uid=", 4)) {
            uint32_t parsed = 0;
            if (!parse_u32_id(token + 4, &parsed)) return 2;
            user = (uid_t)parsed;
        }
        if (!strncmp(token, "gid=", 4)) {
            uint32_t parsed = 0;
            if (!parse_u32_id(token + 4, &parsed)) return 2;
            group = (gid_t)parsed;
        }
    }
    bool privileged = geteuid() == 0;
    if (privileged && (st.st_uid != 0 || (st.st_mode & 0022) ||
                       strncmp(path, "/Volumes/MountBridge-", 21) || strchr(path + 21, '/') || !path[21])) {
        return 2;
    }
    if (lstat(dev, &st) || (privileged ? (!S_ISBLK(st.st_mode) || !attached(dev) || !user)
                                       : (!S_ISREG(st.st_mode) || user != getuid()))) {
        return 2;
    }
    // For RW, mbcache opens the corresponding raw device under an exclusive
    // lock. Pin both acceptable device nodes before open, then recheck IOMedia.
    struct stat raw;
    char raw_path[PATH_MAX];
    bool have_raw = privileged && !ro &&
                    snprintf(raw_path, sizeof raw_path, "/dev/r%s", dev + 5) < (int)sizeof raw_path &&
                    !lstat(raw_path, &raw) && S_ISCHR(raw.st_mode);
    int disk = -1;
#ifdef MB_USE_MBCACHE
    const char *cache_dev = getenv("MB_CACHE_DEVICE");
    bool use_cache = !ro && !getenv("MOUNTBRIDGE_NO_CACHE") && cache_dev && !strcmp(cache_dev, dev);
    if (use_cache) {
        disk = mb_open(dev, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    } else
#endif
    {
        int oflags = (ro ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC;
        disk = open(dev, oflags | O_EXLOCK | O_NONBLOCK);
        if (disk >= 0) {
            int fl = fcntl(disk, F_GETFL);
            if (fl >= 0) (void)fcntl(disk, F_SETFL, fl & ~O_NONBLOCK);
        } else if (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL) {
            disk = open(dev, oflags);
        }
    }
    if (disk < 0) {
        perror("NTFS exclusive open");
        return 1;
    }
    struct stat actual;
    if (fstat(disk, &actual) ||
        ((st.st_dev != actual.st_dev || st.st_ino != actual.st_ino) &&
         (!have_raw || raw.st_dev != actual.st_dev || raw.st_ino != actual.st_ino)) ||
        (privileged && !attached(dev))) {
#ifdef MB_USE_MBCACHE
        mb_close(disk);
#else
        close(disk);
#endif
        return 2;
    }
    mb_fskit_io_t *io = mb_fskit_io_open_fd(disk, ro, 0, dev, true);
    if (!io) {
        perror("NTFS block adapter");
        close(disk);
        return 1;
    }
    mb_ntfs_open_options_t opts = {.read_only = ro, .uid = user, .gid = group};
    Export e = {.owner = user, .ro = ro};
    int rc = mb_ntfs_open(io, &opts, &e.vol, NULL);
    if (rc) {
        fprintf(stderr, "NTFS open: %s\n", strerror(-rc));
        mb_fskit_io_destroy(io);
        return 1;
    }
    e.root = mb_ntfs_root_mref(e.vol);
    arc4random_buf(&e.nonce, sizeof e.nonce);
    arc4random_buf(&e.verifier, sizeof e.verifier);
    char dir[64];
    strcpy(dir, privileged ? "/private/var/run/mbnfs.XXXXXXXXXXXX" : "/private/tmp/mbnfs.XXXXXXXXXXXX");
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    int result = 1;
    if (fd >= 0 && (!privileged || attached(dev)) && mkdtemp(dir)) {
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        tune_socket_buffers(fd);
        struct sockaddr_un a = {.sun_len = sizeof a, .sun_family = AF_UNIX};
        snprintf(a.sun_path, sizeof a.sun_path, "%s/nfs", dir);
        if (!bind(fd, (struct sockaddr *)&a, sizeof a) && !listen(fd, 8)) {
            result = serve(&e, path, fd, a.sun_path);
        } else {
            perror("NTFS local socket");
        }
        unlink(a.sun_path);
        rmdir(dir);
    }
    if (fd >= 0) {
        close(fd);
    }
    /* Ignore termination signals during final NTFS unmount & cache drain so writes reach media. */
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    if (mb_ntfs_close(e.vol) || e.failed) {
        result = 1;
    }
    mb_fskit_io_destroy(io);
    return result;
}
