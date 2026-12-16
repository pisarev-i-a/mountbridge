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
    uint32_t fields = BIT(NFS_MATTR_FLAGS) | BIT(NFS_MATTR_NFS_VERSION) | BIT(NFS_MATTR_LOCK_MODE) |
                      BIT(NFS_MATTR_SOCKET_TYPE) | BIT(NFS_MATTR_FH) | BIT(NFS_MATTR_FS_LOCATIONS) |
                      BIT(NFS_MATTR_MNTFLAGS) | BIT(NFS_MATTR_MNTFROM) | BIT(NFS_MATTR_LOCAL_NFS_PORT) |
                      BIT(NFS_MATTR_READ_SIZE) | BIT(NFS_MATTR_WRITE_SIZE) | BIT(NFS_MATTR_READDIR_SIZE);
    uint32_t flags = BIT(NFS_MFLAG_RDIRPLUS) | BIT(NFS_MFLAG_NOQUOTA) | BIT(NFS_MFLAG_NFC) |
                     BIT(NFS_MFLAG_MNTQUICK) | BIT(NFS_MFLAG_INTR) | BIT(NFS_MFLAG_SOFT);
    int vfs = MNT_NOSUID | MNT_NODEV | (e->ro ? MNT_RDONLY : 0);
    put32(&x, NFS_ARGSVERSION_XDR);
    put32(&x, 0);
    put32(&x, NFS_XDRARGS_VERSION_0);
    put32(&x, 2);
    put32(&x, fields);
    put32(&x, 0);
    put32(&x, 0);
    size_t start = x.pos;
    put32(&x, 1);
    put32(&x, flags | BIT(NFS_MFLAG_CALLUMNT));
    put32(&x, 1);
    put32(&x, flags);
    put32(&x, 3);
    put32(&x, IO_LIMIT);
    put32(&x, IO_LIMIT);
    put32(&x, 32768);
    put32(&x, NFS_LOCK_MODE_LOCAL);
    string(&x, "ticotsord");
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
            perror("MountBridge mount(nfs)");
            _exit(1);
        }
        _exit(0);
    }
    int result = 1;
    bool active = false;
    struct pollfd sock[2] = {{fd, POLLIN, 0}, {-1, POLLIN, 0}};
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
        int ready = poll(sock, 2, active ? 300 : 50);
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        if (ready < 0) {
            break;
        }
        if (sock[1].revents && serve_record(sock[1].fd, e)) {
            close(sock[1].fd);
            sock[1].fd = -1;
        }
        if (sock[0].revents & POLLIN) {
            int client = accept(fd, NULL, NULL);
            if (client >= 0) {
                struct timeval limit = {5, 0};
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
                if (sock[1].fd != -1) {
                    close(sock[1].fd);
                }
                sock[1].fd = client;
            }
        }
        if (active && (ready == 0 || sock[1].fd < 0) && mounted(path, names.from) == 0) {
            result = 0;
            break;
        }
    }
    if (sock[1].fd != -1) {
        close(sock[1].fd);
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
            user = strtoul(token + 4, NULL, 10);
        }
        if (!strncmp(token, "gid=", 4)) {
            group = strtoul(token + 4, NULL, 10);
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
    int disk = open(dev, (ro ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC |
                             (privileged ? 0 : O_EXLOCK | O_NONBLOCK));
    if (disk < 0) {
        perror("NTFS exclusive open");
        return 1;
    }
    struct stat actual;
    if (fstat(disk, &actual) ||
        ((st.st_dev != actual.st_dev || st.st_ino != actual.st_ino) &&
         (!have_raw || raw.st_dev != actual.st_dev || raw.st_ino != actual.st_ino)) ||
        (privileged && !attached(dev))) {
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
        struct sockaddr_un a = {.sun_len = sizeof a, .sun_family = AF_UNIX};
        snprintf(a.sun_path, sizeof a.sun_path, "%s/nfs", dir);
        if (!bind(fd, (struct sockaddr *)&a, sizeof a) && !listen(fd, 2)) {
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
    if (mb_ntfs_close(e.vol) || e.failed) {
        result = 1;
    }
    mb_fskit_io_destroy(io);
    return result;
}
