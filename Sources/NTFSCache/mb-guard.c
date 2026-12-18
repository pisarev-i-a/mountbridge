// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge mb-guard: keeps one local NTFS mount alive, and never lets a dead
 * one hang the Mac.
 *
 * Usage: mb-guard [--env NAME=VALUE]... /PATH/TO/ntfs-3g-nfs.bin DEVICE MOUNTPOINT [-o OPTIONS]
 *        mb-guard --volume-uuid DEVICE   (prints verified external physical volume UUID)
 *
 * Security & reliability invariants:
 * - When running as root (geteuid() == 0), ignores all MB_GUARD_* test env vars
 *   and enforces root-owned, non-group/world-writable directories via lstat().
 * - Holds an exclusive flock on <run_dir>/dev-<bsd>.lock for the entire lifetime
 *   of the guard (including driver exit / mbcache flush and receipt cleanup).
 * - sweep() and recovery acquire guard.lock fail-closed (never race a concurrent
 *   ordinary_unmount).
 * - server_for() verifies exact proc_pidpath against <own_dir>/go-nfsv4 or
 *   /Library/Application Support/fuse-t/bin/go-nfsv4, UID ownership, bounds-safe
 *   KERN_PROCARGS2 argv scanning, and PID start-time re-verification before SIGKILL.
 * - Crash auto-restart is refused in write-back fast mode (MB_CACHE_MODE=fast);
 *   safe mode and read-only restarts verify external physical device identity,
 *   run ntfs-preflight --check-only, and preserve/restore the mount receipt.
 * - Dead-port NFSv4 responder bounds threads (MAX_RESPONDER_THREADS) and buffer
 *   size (64 KiB) with socket timeouts against local DoS.
 * - Uses CLOCK_UPTIME_RAW (paused across macOS sleep) and checks stop_signal in
 *   run_program() and nap() for prompt SIGTERM shutdown. */

#include <CoreFoundation/CoreFoundation.h>
#include "../LocalNFS/MountLabel.h"
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOMedia.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define RESTART_LIMIT 3
#define RESTART_WINDOW (15 * 60)
#define RESTART_MOUNT_WAIT 120
#define SWEEP_INTERVAL 30
#define STARTUP_SWEEP_BUDGET 8
#define SWEEP_LOCK_WAIT 15
#define STOP_PATIENCE 30
#define STOP_GIVE_UP 60
#define MAX_RESPONDER_THREADS 16
#define RESPONDER_BUF_SIZE (64u * 1024u)
#define NFSSTAT_MAX_BYTES (1024u * 1024u)
#define SYSTEM_GO_NFSV4 "/Library/Application Support/fuse-t/bin/go-nfsv4"
#define PROD_RUN_DIR "/var/run/local.mountbridge"
#define PROD_LOG_DIR "/Library/Logs/MountBridge"

struct proc_id {
    pid_t pid;
    uint64_t start_sec;
    uint64_t start_usec;
};

static FILE *logfile;
static char **driver_argv;
static char **env_pairs;
static int env_count;
static const char *device, *mountpoint;
static char preflight[PATH_MAX], self_path[PROC_PIDPATHINFO_MAXSIZE];
static char own_nfs[PATH_MAX], own_nfs_real[PATH_MAX];
static char own_go_nfsv4[PATH_MAX], own_go_nfsv4_real[PATH_MAX];
static char sys_go_nfsv4_real[PATH_MAX];
static char run_dir[PATH_MAX];
static char dev_lock_key[128];
static int dev_lock_fd = -1;
static char saved_receipt[8193];
static size_t saved_receipt_len;
static const char *scope = "/Volumes/MountBridge-";
static int read_only;
static int writeback_fast_mode;
static int driver_exited;
static int driver_status;
static volatile sig_atomic_t stop_signal; /* latched: never cleared */

static const char *test_env(const char *name) {
    if (geteuid() == 0) return NULL;
    return getenv(name);
}

/* Awake uptime clock: deadlines pause cleanly while macOS sleeps. */
static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void say(const char *fmt, ...) {
    if (!logfile) return;
    char stamp[32];
    time_t t = time(NULL);
    struct tm tm_buf;
    if (localtime_r(&t, &tm_buf)) strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S", &tm_buf);
    else snprintf(stamp, sizeof stamp, "%ld", (long)t);
    fprintf(logfile, "%s [%d] %s: ", stamp, getpid(), mountpoint ? mountpoint : "-");
    va_list ap;
    va_start(ap, fmt);
    vfprintf(logfile, fmt, ap);
    va_end(ap);
    fputc('\n', logfile);
    fflush(logfile);
}

/* Interruptible sleep: wakes immediately on stop_signal. */
static void nap(double seconds) {
    if (stop_signal || seconds <= 0) return;
    struct timespec ts = {(time_t)seconds, (long)((seconds - (time_t)seconds) * 1e9)};
    while (!stop_signal && nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

/* Uninterruptible sleep for bounded post-SIGTERM teardown waits (avoids busy-spin). */
static void nap_wait(double seconds) {
    if (seconds <= 0) return;
    struct timespec ts = {(time_t)seconds, (long)((seconds - (time_t)seconds) * 1e9)};
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

static const char *base_name(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static int verify_root_dir(const char *path, int create, mode_t mode) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno != ENOENT || !create || mkdir(path, mode) != 0) return 0;
        int dfd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (dfd >= 0) {
            (void)fchmod(dfd, mode);
            close(dfd);
        }
        if (lstat(path, &st) != 0) return 0;
    }
    if (!S_ISDIR(st.st_mode)) return 0;
    if (geteuid() == 0 && (st.st_uid != 0 || (st.st_mode & 022) != 0)) return 0;
    return 1;
}

static void close_extra_fds(int keep) {
    DIR *d = opendir("/dev/fd");
    if (d) {
        int dfd = dirfd(d);
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            char *end = NULL;
            long fd = strtol(de->d_name, &end, 10);
            if (end == de->d_name || *end != '\0' || fd < 3 || fd > INT_MAX) continue;
            if ((int)fd == dfd || (int)fd == keep) continue;
            close((int)fd);
        }
        closedir(d);
        return;
    }
    long maxfd = sysconf(_SC_OPEN_MAX);
    if (maxfd < 256 || maxfd > 65536) maxfd = 4096;
    for (int fd = 3; fd < (int)maxfd; fd++)
        if (fd != keep) close(fd);
}

/* A forked child that does not exec: no inherited pipe, log or lock keeps the
 * service waiting, and the guard's signal handlers are gone. */
static void detach_child(int keep) {
    int null = open("/dev/null", O_RDWR);
    if (null >= 0) {
        dup2(null, 0);
        dup2(null, 1);
        dup2(null, 2);
        if (null > 2 && null != keep) close(null);
    }
    close_extra_fds(keep);
    signal(SIGTERM, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    signal(SIGHUP, SIG_DFL);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
}

/* Children that did not end after SIGKILL (stuck in the kernel) are reaped later. */
static pid_t strays[16];
static void abandon(pid_t pid) {
    for (int i = 0; i < 16; i++)
        if (!strays[i]) {
            strays[i] = pid;
            return;
        }
}
static void reap_strays(void) {
    for (int i = 0; i < 16; i++)
        if (strays[i] && waitpid(strays[i], NULL, WNOHANG) != 0) strays[i] = 0;
}

/* SIGKILL and wait up to `patience` seconds. 1: reaped. */
static int kill_child(pid_t pid, int *status, double patience) {
    kill(pid, SIGKILL);
    for (double t = 0; t < patience; t += 0.05) {
        pid_t r = waitpid(pid, status, WNOHANG);
        if (r == pid || (r < 0 && errno == ECHILD)) return 1;
        nap_wait(0.05);
    }
    abandon(pid);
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

/* ---- mounts (getmntinfo with MNT_NOWAIT never touches a mounted server) ---- */

/* 1: local NFS, 2: another mount, 0: absent, -1: mount table unavailable. */
static fsid_t own_fsid;
static int pinned_mount;

/* The old source ended at the mount basename. New exports append one
 * validated label. Never use the label as the volume identity. */
static int local_source(const char *source, const char *path) {
    char expected[MNAMELEN + 16];
    snprintf(expected, sizeof expected, "127.0.0.1:/%s", base_name(path));
    if (!strcmp(source, expected)) return 1;
    const char *prefix = geteuid() == 0 ? "</private/var/run/mbnfs." : "</private/tmp/mbnfs.";
    if (strncmp(source, prefix, strlen(prefix))) return 0;
    const char *id = source + strlen(prefix);
    if (strspn(id, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") != 12) return 0;
    snprintf(expected, sizeof expected, "/nfs>:/%s", base_name(path));
    size_t n = strlen(expected);
    if (strncmp(id + 12, expected, n)) return 0;
    const char *suffix = id + 12 + n;
    return !*suffix || (*suffix == '/' && valid_display_label(suffix + 1));
}

static int read_mount(const char *path, fsid_t *id) {
    struct statfs *m = NULL;
    int n = getmntinfo_r_np(&m, MNT_NOWAIT);
    int res = n > 0 ? 0 : -1;
    for (int i = n - 1; i >= 0; i--) {
        if (strcmp(m[i].f_mntonname, path)) continue;
        *id = m[i].f_fsid;
        res = (!strcmp(m[i].f_fstypename, "nfs") && local_source(m[i].f_mntfromname, path)) ? 1 : 2;
        break;
    }
    free(m);
    return res;
}

static int mount_state(const char *path) {
    fsid_t id;
    int state = read_mount(path, &id);
    if (state == 1 && pinned_mount && !strcmp(path, mountpoint) &&
        memcmp(&id, &own_fsid, sizeof id)) return 2;
    return state;
}

/* The guard may remove this mount: its own folder, or a MountBridge folder in scope. */
static int may_touch(const char *path) {
    if (!strcmp(path, mountpoint)) return 1;
    return scope && !strncmp(path, scope, strlen(scope)) && !strncmp(base_name(path), "MountBridge-", strlen("MountBridge-"));
}

/* The real path of a folder, without touching the folder itself (it may hold a
 * dead mount): only the parent is resolved. The kernel lists mounts this way. */
static void canonical_path(const char *path, char *out, size_t size) {
    char copy[PATH_MAX], resolved[PATH_MAX];
    snprintf(copy, sizeof copy, "%s", path);
    size_t length = strlen(copy);
    while (length > 1 && copy[length - 1] == '/') copy[--length] = 0;
    snprintf(out, size, "%s", copy);
    char *cut = strrchr(copy, '/');
    if (!cut || cut == copy || !cut[1]) return;
    *cut = 0;
    if (realpath(copy, resolved)) snprintf(out, size, "%s/%s", resolved, cut + 1);
}

/* ---- processes (UID, exact path, bounds-safe argv, start-time anti-PID-reuse) ---- */

static int read_bsdinfo(pid_t pid, struct proc_bsdinfo *info) {
    if (pid <= 0) return 0;
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, (int)sizeof *info) == (int)sizeof *info;
}

static int is_own_nfs_path(const char *path) {
    if (!path || !*path) return 0;
    if (own_nfs[0] && !strcmp(path, own_nfs)) return 1;
    if (own_nfs_real[0] && !strcmp(path, own_nfs_real)) return 1;
    char resolved[PATH_MAX];
    if (own_nfs_real[0] && realpath(path, resolved) && !strcmp(resolved, own_nfs_real)) return 1;
    return 0;
}

static int is_trusted_server_path(const char *path) {
    if (!path || !*path) return 0;
    if (is_own_nfs_path(path)) return 1;
    if (own_go_nfsv4[0] && !strcmp(path, own_go_nfsv4)) return 1;
    if (own_go_nfsv4_real[0] && !strcmp(path, own_go_nfsv4_real)) return 1;
    if (!strcmp(path, SYSTEM_GO_NFSV4)) return 1;
    if (sys_go_nfsv4_real[0] && !strcmp(path, sys_go_nfsv4_real)) return 1;
    char resolved[PATH_MAX];
    if (realpath(path, resolved)) {
        if (own_go_nfsv4_real[0] && !strcmp(resolved, own_go_nfsv4_real)) return 1;
        if (sys_go_nfsv4_real[0] && !strcmp(resolved, sys_go_nfsv4_real)) return 1;
    }
    return 0;
}

static int verify_trusted_server(pid_t pid, struct proc_bsdinfo *out_info) {
    struct proc_bsdinfo info;
    if (!read_bsdinfo(pid, &info) || info.pbi_status == SZOMB) return 0;
    uid_t want_uid = geteuid() == 0 ? 0 : geteuid();
    if (info.pbi_uid != want_uid) return 0;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof path) <= 0) return 0;
    if (!is_trusted_server_path(path)) return 0;
    if (out_info) *out_info = info;
    return 1;
}

static int same_server_process(const struct proc_id *id) {
    if (!id || id->pid <= 0) return 0;
    struct proc_bsdinfo info;
    if (!verify_trusted_server(id->pid, &info)) return 0;
    return info.pbi_start_tvsec == id->start_sec && info.pbi_start_tvusec == id->start_usec;
}

/* Bounds-safe KERN_PROCARGS2 argv scanner: searches ALL argv[1..argc-1] for target.
 * Returns 1 if found, 0 if readable and not found, -1 if unreadable. */
static int argv_contains_path(pid_t pid, const char *target) {
    int argmax = 0;
    size_t length = sizeof argmax;
    int mib_max[2] = {CTL_KERN, KERN_ARGMAX};
    if (sysctl(mib_max, 2, &argmax, &length, NULL, 0) != 0 || argmax <= 0 || argmax > (4 << 20)) return -1;
    char *buffer = malloc((size_t)argmax);
    if (!buffer) return -1;
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
    length = (size_t)argmax;
    int result = -1;
    if (sysctl(mib, 3, buffer, &length, NULL, 0) == 0 && length > sizeof(int)) {
        int argc = 0;
        memcpy(&argc, buffer, sizeof argc);
        if (argc > 0 && argc <= 65536) {
            const char *p = buffer + sizeof argc;
            const char *end = buffer + length;
            const char *nul = memchr(p, '\0', (size_t)(end - p));
            if (nul) {
                p = nul + 1;
                while (p < end && *p == '\0') p++;
                result = 0;
                for (int i = 0; i < argc && p < end; i++) {
                    nul = memchr(p, '\0', (size_t)(end - p));
                    size_t alen = nul ? (size_t)(nul - p) : (size_t)(end - p);
                    if (i > 0 && alen > 0 && alen < PATH_MAX) {
                        char arg[PATH_MAX], canon[PATH_MAX];
                        memcpy(arg, p, alen);
                        arg[alen] = '\0';
                        if (!strcmp(arg, target)) {
                            result = 1;
                            break;
                        }
                        canonical_path(arg, canon, sizeof canon);
                        if (!strcmp(canon, target)) {
                            result = 1;
                            break;
                        }
                    }
                    if (!nul) break;
                    p = nul + 1;
                }
            }
        }
    }
    free(buffer);
    return result;
}

static pid_t *all_processes(int *count) {
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) {
        *count = 0;
        return NULL;
    }
    pid_t *pids = calloc((size_t)n + 64, sizeof *pids);
    if (!pids) {
        *count = 0;
        return NULL;
    }
    n = proc_listallpids(pids, (int)(((size_t)n + 64) * sizeof *pids));
    *count = n > 0 ? n : 0;
    return pids;
}

/* Trusted go-nfsv4 serving this folder: returns pid (> 0), 0 if none,
 * -1 if a candidate trusted go-nfsv4 could not be inspected. */
static pid_t server_for(const char *path, pid_t parent, struct proc_id *out_id) {
    if (out_id) memset(out_id, 0, sizeof *out_id);
    int n = 0;
    pid_t *pids = all_processes(&n), found = 0;
    for (int i = 0; i < n && found <= 0; i++) {
        struct proc_bsdinfo info;
        if (!pids[i] || !verify_trusted_server(pids[i], &info)) continue;
        if (parent > 0 && pids[i] != parent && (pid_t)info.pbi_ppid != parent) continue;
        int match = argv_contains_path(pids[i], path);
        if (match < 0) {
            found = -1;
            continue;
        }
        if (match > 0) {
            found = pids[i];
            if (out_id) {
                out_id->pid = pids[i];
                out_id->start_sec = info.pbi_start_tvsec;
                out_id->start_usec = info.pbi_start_tvusec;
            }
        }
    }
    free(pids);
    return found;
}

/* TCP port the process listens on, 0 if unknown. */
static int listening_port(pid_t pid) {
    int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (size <= 0) return 0;
    size_t alloc_sz = (size_t)size + 64u * sizeof(struct proc_fdinfo);
    if (alloc_sz > (size_t)INT_MAX) return 0;
    struct proc_fdinfo *fds = malloc(alloc_sz);
    if (!fds) return 0;
    size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, (int)alloc_sz);
    int port = 0;
    for (int i = 0; size > 0 && i < size / (int)sizeof *fds && !port; i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        struct socket_fdinfo si;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &si, (int)sizeof si) != (int)sizeof si) continue;
        if (si.psi.soi_kind == SOCKINFO_TCP && si.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN)
            port = ntohs((uint16_t)si.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport);
    }
    free(fds);
    return port;
}

/* Stops a verified server process that is not our child; re-verifies start time
 * before BOTH SIGTERM and SIGKILL to prevent PID-reuse kills. */
static void stop_process(const struct proc_id *target, double patience) {
    if (!same_server_process(target)) return;
    kill(target->pid, SIGTERM);
    for (double t = 0; t < patience && same_server_process(target); t += 0.1) nap_wait(0.1);
    if (!same_server_process(target)) return;
    kill(target->pid, SIGKILL);
    for (double t = 0; t < patience && same_server_process(target); t += 0.1) nap_wait(0.1);
    if (same_server_process(target)) say("process %d does not end even after SIGKILL", target->pid);
}

/* Runs a program with a deadline. When abort_on_stop != 0, aborts immediately on stop_signal.
 * If dyn_out != NULL, allocates a dynamically growing buffer up to max_bytes.
 * Otherwise writes into fixed buffer out[size]. Returns exit code, -1 on timeout/stop. */
static int run_program_impl(char *const argv[], double timeout, char *out, size_t size,
                            char **dyn_out, size_t max_bytes, int abort_on_stop) {
    int fd[2];
    if (out && size) out[0] = 0;
    if (dyn_out) *dyn_out = NULL;
    if (abort_on_stop && stop_signal) return -1;
    if (pipe(fd) != 0) return -2;
    fcntl(fd[0], F_SETFD, FD_CLOEXEC);
    pid_t pid = fork();
    if (pid < 0) {
        close(fd[0]);
        close(fd[1]);
        return -2;
    }
    if (pid == 0) {
        detach_child(fd[1]);
        dup2(fd[1], 1);
        dup2(fd[1], 2);
        if (fd[1] > 2) close(fd[1]);
        execv(argv[0], argv);
        _exit(127);
    }
    close(fd[1]);

    char *buf = out;
    size_t cap = size;
    if (dyn_out) {
        cap = 16384;
        if (cap > max_bytes) cap = max_bytes;
        buf = malloc(cap);
        if (buf) buf[0] = 0;
        else cap = 0;
    }

    size_t used = 0;
    double deadline = now() + timeout;
    int status = 0, done = 0, open_pipe = 1;
    while ((!done || open_pipe) && now() < deadline && (!abort_on_stop || !stop_signal)) {
        if (open_pipe) {
            struct pollfd p = {fd[0], POLLIN, 0};
            if (poll(&p, 1, done ? 20 : 100) > 0) {
                char chunk[4096];
                ssize_t r = read(fd[0], chunk, sizeof chunk);
                if (r > 0 && buf) {
                    if (dyn_out && used + (size_t)r + 1 > cap && cap < max_bytes) {
                        size_t ncap = cap;
                        while (ncap < used + (size_t)r + 1 && ncap < max_bytes) {
                            ncap = ncap <= max_bytes / 2 ? ncap * 2 : max_bytes;
                        }
                        char *grown = realloc(buf, ncap);
                        if (grown) {
                            buf = grown;
                            cap = ncap;
                        }
                    }
                    if (used + 1 < cap) {
                        size_t take = (size_t)r < cap - used - 1 ? (size_t)r : cap - used - 1;
                        memcpy(buf + used, chunk, take);
                        used += take;
                        buf[used] = 0;
                    }
                }
                if (r == 0 || (r < 0 && errno != EINTR && errno != EAGAIN)) {
                    close(fd[0]);
                    open_pipe = 0;
                }
            }
        } else {
            if (abort_on_stop) nap(0.05);
            else nap_wait(0.05);
        }
        if (!done) {
            pid_t r = waitpid(pid, &status, WNOHANG);
            if (r == pid) done = 1;
            else if (r < 0 && errno == ECHILD) {
                done = 1;
                status = 0x7f00;
            }
        }
    }
    if (open_pipe) close(fd[0]);
    if (!done) {
        kill_child(pid, &status, 5);
        if (dyn_out) free(buf);
        return -1;
    }
    if (dyn_out) *dyn_out = buf;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static int run_program(char *const argv[], double timeout, char *out, size_t size) {
    return run_program_impl(argv, timeout, out, size, NULL, 0, 1);
}

/* Parse port=NNNN within [block, block_end), requiring a strict token boundary
 * before "port=" so "mountport=" is never matched. */
static int parse_nfsstat_port(const char *block, const char *block_end) {
    const char *p = block;
    while (p < block_end) {
        const char *hit = strstr(p, "port=");
        if (!hit || hit >= block_end) return 0;
        int boundary_ok = (hit == block) || hit[-1] == ',' || hit[-1] == ' ' ||
                          hit[-1] == '\t' || hit[-1] == '\n' || hit[-1] == '(';
        if (boundary_ok) {
            char *endptr = NULL;
            long val = strtol(hit + 5, &endptr, 10);
            if (endptr != hit + 5 && endptr <= block_end && val > 0 && val <= 65535 &&
                (endptr == block_end || *endptr == ',' || *endptr == ' ' || *endptr == ')' ||
                 *endptr == '\n' || *endptr == '\t' || *endptr == '\r' || *endptr == '\0')) {
                return (int)val;
            }
        }
        p = hit + 5;
    }
    return 0;
}

/* The client's port for a mount, from nfsstat -m (reads kernel state, no server traffic). */
static int mount_port(const char *path) {
    char *out = NULL;
    char *argv[] = {"/usr/bin/nfsstat", "-m", NULL};
    int rc = run_program_impl(argv, 5, NULL, 0, &out, NFSSTAT_MAX_BYTES, 0);
    if (rc != 0 || !out) {
        free(out);
        return 0;
    }
    char header[PATH_MAX + 16];
    snprintf(header, sizeof header, "%s from ", path);
    int found_port = 0;
    char *p = out;
    while ((p = strstr(p, header))) {
        if (p == out || p[-1] == '\n') {
            const char *next = strstr(p + 1, "\n/");
            const char *block_end = next ? next : out + strlen(out);
            found_port = parse_nfsstat_port(p, block_end);
            break;
        }
        p++;
    }
    free(out);
    return found_port;
}

/* ---- the NFSv4 responder for a dead port ---- */

static _Atomic int responder_threads = 0;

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

static int read_all(int fd, void *buffer, size_t size) {
    char *p = buffer;
    while (size) {
        ssize_t r = read(fd, p, size);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        size -= (size_t)r;
    }
    return 0;
}

static int write_all(int fd, const void *buffer, size_t size) {
    const char *p = buffer;
    while (size) {
        ssize_t w = write(fd, p, size);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return -1;
        p += w;
        size -= (size_t)w;
    }
    return 0;
}

struct cursor {
    const uint8_t *data;
    size_t size, at;
    int bad;
};
static uint32_t take32(struct cursor *c) {
    if (c->at + 4 > c->size) {
        c->bad = 1;
        return 0;
    }
    uint32_t v;
    memcpy(&v, c->data + c->at, 4);
    c->at += 4;
    return ntohl(v);
}
static void skip_opaque(struct cursor *c) {
    uint32_t n = take32(c);
    if (c->bad || n > c->size - c->at) {
        c->bad = 1;
        return;
    }
    size_t padded = ((size_t)n + 3u) & ~(size_t)3u;
    if (padded > c->size - c->at) {
        c->bad = 1;
        return;
    }
    c->at += padded;
}
struct reply {
    uint8_t data[1024];
    size_t size;
};
static void put32(struct reply *r, uint32_t v) {
    if (r->size + 4 > sizeof r->data) return;
    v = htonl(v);
    memcpy(r->data + r->size, &v, 4);
    r->size += 4;
}
static void put_opaque(struct reply *r, const uint8_t *p, uint32_t n) {
    if (n > 512) n = 0;
    put32(r, n);
    size_t padded = ((size_t)n + 3u) & ~(size_t)3u;
    if (r->size + padded > sizeof r->data) return;
    memcpy(r->data + r->size, p, n);
    memset(r->data + r->size + n, 0, padded - n);
    r->size += padded;
}

static void *serve_connection(void *argument) {
    int fd = (int)(intptr_t)argument;
    size_t capacity = RESPONDER_BUF_SIZE;
    uint8_t *message = malloc(capacity);
    while (message) {
        size_t length = 0;
        int frags = 0;
        for (;;) {
            if (++frags > 64) goto done;
            uint32_t mark;
            if (read_all(fd, &mark, 4)) goto done;
            mark = ntohl(mark);
            int last = (mark & 0x80000000u) != 0;
            uint32_t part = mark & 0x7fffffffu;
            if (part == 0 && !last) goto done;
            if (part > capacity - length) goto done;
            if (part > 0 && read_all(fd, message + length, part)) goto done;
            length += part;
            if (last) break;
        }
        struct cursor c = {message, length, 0, 0};
        uint32_t xid = take32(&c);
        take32(&c);                  /* CALL */
        take32(&c);                  /* RPC version */
        uint32_t program = take32(&c);
        take32(&c);                  /* program version */
        uint32_t procedure = take32(&c);
        take32(&c);
        skip_opaque(&c);             /* credential */
        take32(&c);
        skip_opaque(&c);             /* verifier */
        if (c.bad) goto done;
        struct reply r = {.size = 4};
        put32(&r, xid);
        put32(&r, 1);                /* REPLY */
        put32(&r, 0);                /* MSG_ACCEPTED */
        put32(&r, 0);                /* verifier AUTH_NONE */
        put32(&r, 0);
        if (program != 100003) {
            put32(&r, 1);            /* PROG_UNAVAIL */
        } else {
            put32(&r, 0);            /* SUCCESS */
            if (procedure == 1) {    /* COMPOUND */
                uint32_t tag_length = take32(&c);
                size_t tag_padded = ((size_t)tag_length + 3u) & ~(size_t)3u;
                if (c.bad || tag_length > 512 || tag_padded > c.size - c.at) goto done;
                const uint8_t *tag = c.data + c.at;
                c.at += tag_padded;
                take32(&c);          /* minor version */
                uint32_t count = take32(&c);
                uint32_t op = count ? take32(&c) : 0;
                if (c.bad) goto done;
                if (count == 1 && (op == 35 || op == 36 || op == 30)) {
                    put32(&r, 0);
                    put_opaque(&r, tag, tag_length);
                    put32(&r, 1);
                    put32(&r, op);
                    put32(&r, 0);
                    if (op == 35) {
                        put32(&r, 0x52505343);
                        put32(&r, 0x55455331);
                        put32(&r, 0);
                        put32(&r, 0);
                    }
                } else {
                    put32(&r, 70);   /* NFS4ERR_STALE */
                    put_opaque(&r, tag, tag_length);
                    put32(&r, 1);
                    put32(&r, op);
                    put32(&r, 70);
                }
            }
        }
        uint32_t mark = htonl(0x80000000u | (uint32_t)(r.size - 4));
        memcpy(r.data, &mark, 4);
        if (write_all(fd, r.data, r.size)) goto done;
    }
done:
    free(message);
    close(fd);
    atomic_fetch_sub_explicit(&responder_threads, 1, memory_order_relaxed);
    return NULL;
}

static void *watch_parent(void *argument) {
    pid_t parent = (pid_t)(intptr_t)argument;
    for (int i = 0; i < 300 && getppid() == parent; i++) sleep(1);
    _exit(0);
}

static pid_t start_responder(int port) {
    int ready[2];
    if (port <= 0 || port > 65535 || pipe(ready) != 0) return 0;
    pid_t parent = getpid();
    pid_t pid = fork();
    if (pid < 0) {
        close(ready[0]);
        close(ready[1]);
        return 0;
    }
    if (pid == 0) {
        detach_child(ready[1]);
        atomic_store_explicit(&responder_threads, 0, memory_order_relaxed);
        pthread_t watcher;
        if (pthread_create(&watcher, NULL, watch_parent, (void *)(intptr_t)parent) == 0) pthread_detach(watcher);
        int s = socket(AF_INET, SOCK_STREAM, 0), on = 1;
        if (s >= 0) setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
        struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        char ok = 0;
        for (int i = 0; i < 20 && s >= 0 && !ok; i++) {
            ok = bind(s, (struct sockaddr *)&a, sizeof a) == 0 && listen(s, 64) == 0;
            if (!ok) nap_wait(0.1);
        }
        if (write(ready[1], &ok, 1) != 1 || !ok) _exit(1);
        close(ready[1]);
        struct timeval tv = {.tv_sec = 5, .tv_usec = 0};
        for (;;) {
            int c = accept(s, NULL, NULL);
            if (c < 0) {
                if (errno != EINTR) nap_wait(0.05);
                continue;
            }
            int active = atomic_fetch_add_explicit(&responder_threads, 1, memory_order_relaxed);
            if (active >= MAX_RESPONDER_THREADS) {
                atomic_fetch_sub_explicit(&responder_threads, 1, memory_order_relaxed);
                close(c);
                continue;
            }
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
            setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
            pthread_t t;
            if (pthread_create(&t, NULL, serve_connection, (void *)(intptr_t)c) == 0) {
                pthread_detach(t);
            } else {
                atomic_fetch_sub_explicit(&responder_threads, 1, memory_order_relaxed);
                close(c);
            }
        }
    }
    close(ready[1]);
    char ok = 0;
    struct pollfd p = {ready[0], POLLIN, 0};
    if (poll(&p, 1, 5000) <= 0 || read(ready[0], &ok, 1) != 1) ok = 0;
    close(ready[0]);
    if (!ok) {
        kill_child(pid, NULL, 3);
        return 0;
    }
    return pid;
}

/* Bounded, ordinary unmount only. Never displace a replacement or a busy client. */
static int ordinary_unmount(const char *path) {
    fsid_t expected;
    if (mount_state(path) != 1 || read_mount(path, &expected) != 1) return 0;
    if (pinned_mount && !strcmp(path, mountpoint) && memcmp(&expected, &own_fsid, sizeof expected)) return 0;
    pid_t pid = fork();
    if (pid < 0) return 0;
    if (pid == 0) {
        detach_child(-1);
        fsid_t current;
        if (read_mount(path, &current) != 1 || memcmp(&current, &expected, sizeof current)) _exit(ESTALE);
        _exit(unmount(path, 0) == 0 ? 0 : (errno & 0x7f));
    }
    int status = 0, done = 0;
    for (double t = 0; t < 15; t += 0.1) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid || (r < 0 && errno == ECHILD)) {
            done = 1;
            break;
        }
        nap_wait(0.1);
    }
    if (!done) {
        kill_child(pid, NULL, 1);
        say("ordinary unmount still blocked after 15 s");
    } else if (WIFEXITED(status) && WEXITSTATUS(status)) {
        say("ordinary unmount: %s", strerror(WEXITSTATUS(status)));
        nap_wait(1);
    }
    return mount_state(path) == 0;
}

static int release_dead_mount(const char *path, int port) {
    if (!may_touch(path)) {
        say("refusing to touch %s (outside %s)", path, scope);
        return 0;
    }
    if (mount_state(path) != 1) return 1;
    if (!port) port = mount_port(path);
    pid_t responder = start_responder(port);
    if (port && !responder) say("port %d is in use by another program; unmounting without the responder", port);
    int gone = ordinary_unmount(path);
    if (responder) kill_child(responder, NULL, 3);
    say(gone ? "dead mount removed (port %d)" : "dead mount could NOT be removed (port %d)", port);
    return gone;
}

/* Fail-closed sweep lock: returns >= 0 fd on success, -1 on open failure/timeout/stop. */
static int lock_sweep(double wait, int abort_on_stop) {
    char lock_path[PATH_MAX];
    const char *custom = test_env("MB_GUARD_LOCK");
    if (geteuid() == 0) {
        if (!verify_root_dir(PROD_RUN_DIR, 1, 0755)) {
            say("refusing sweep: %s is not a safe root directory", PROD_RUN_DIR);
            return -1;
        }
        snprintf(lock_path, sizeof lock_path, "%s/guard.lock", PROD_RUN_DIR);
    } else if (custom && *custom) {
        snprintf(lock_path, sizeof lock_path, "%s", custom);
    } else {
        snprintf(lock_path, sizeof lock_path, "/tmp/mb-guard-%u.lock", (unsigned)geteuid());
    }
    int lock = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (lock < 0) {
        say("sweep lock %s: %s (fail-closed)", lock_path, strerror(errno));
        return -1;
    }
    if (geteuid() == 0) {
        struct stat st;
        if (fstat(lock, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0) {
            close(lock);
            say("sweep lock %s failed ownership check (fail-closed)", lock_path);
            return -1;
        }
    }
    double deadline = now() + wait;
    for (;;) {
        if (flock(lock, LOCK_EX | LOCK_NB) == 0) return lock;
        if (errno != EWOULDBLOCK && errno != EAGAIN) {
            say("sweep lock flock(%s): %s (fail-closed)", lock_path, strerror(errno));
            break;
        }
        if (now() >= deadline || (abort_on_stop && stop_signal)) break;
        if (abort_on_stop) nap(0.2);
        else nap_wait(0.2);
    }
    close(lock);
    return -1;
}

/* Removes dead MountBridge mounts left by earlier crashes. Returns 0 on success,
 * -1 on fail-closed lock timeout/error (caller must NOT start driver if include_own). */
static int sweep(int include_own, double budget) {
    int lock = lock_sweep(include_own ? SWEEP_LOCK_WAIT : 0, 1);
    if (lock < 0) {
        if (include_own) say("could not acquire sweep lock within %d s (fail-closed)", SWEEP_LOCK_WAIT);
        return -1;
    }

    struct statfs *m = NULL;
    int n = getmntinfo_r_np(&m, MNT_NOWAIT), candidates = 0;
    static char paths[32][MNAMELEN];
    if (include_own && mount_state(mountpoint) == 1) snprintf(paths[candidates++], MNAMELEN, "%s", mountpoint);
    for (int i = 0; i < n && candidates < 32; i++) {
        if (strcmp(m[i].f_fstypename, "nfs")) continue;
        char on[MNAMELEN], from[MNAMELEN];
        snprintf(on, sizeof on, "%s", m[i].f_mntonname);
        snprintf(from, sizeof from, "%s", m[i].f_mntfromname);
        if (!local_source(from, on) || !may_touch(on) || !strcmp(on, mountpoint)) continue;
        snprintf(paths[candidates++], MNAMELEN, "%s", on);
    }
    free(m);

    double start = now();
    for (int i = 0; i < candidates && !stop_signal; i++) {
        int own = !strcmp(paths[i], mountpoint);
        if (!own && now() - start > budget) {
            say("sweep budget used up; %d mount(s) left for the next sweep", candidates - i);
            break;
        }
        if (server_for(paths[i], 0, NULL) != 0) continue;
        nap(1);
        if (stop_signal) break;
        if (mount_state(paths[i]) != 1 || server_for(paths[i], 0, NULL) != 0) continue;
        say("dead mount without a server found: %s", paths[i]);
        release_dead_mount(paths[i], 0);
    }
    close(lock);
    return 0;
}

/* ---- per-device persistent lock and mount receipt management ---- */

static const char *bsd_name(const char *path) {
    const char *name = base_name(path);
    return !strncmp(name, "rdisk", 5) ? name + 1 : name;
}

static int valid_lock_key_chars(const char *s) {
    if (!s || !*s || strlen(s) >= sizeof dev_lock_key) return 0;
    for (const char *p = s; *p; p++) {
        unsigned char c = (unsigned char)*p;
        int ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                 (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        if (!ok) return 0;
    }
    return strcmp(s, ".") != 0 && strcmp(s, "..") != 0;
}

static const char *effective_device_for_lock(void) {
    for (int j = 0; j < env_count; j++) {
        if (!strncmp(env_pairs[j], "MB_CACHE_DEVICE=", 16) && env_pairs[j][16]) {
            return env_pairs[j] + 16;
        }
    }
    return device;
}

/* Acquire <run_dir>/dev-<bsd>.lock for the entire lifetime of mb-guard.
 * Returns 0 on success (or if no device lock applies in non-device test invocations),
 * -1 on contention/error (fail-closed). */
static int acquire_device_lock(void) {
    const char *dev = effective_device_for_lock();
    if (!dev || !*dev) return 0;

    const char *key = NULL;
    if (!strncmp(dev, "/dev/", 5)) {
        const char *b = bsd_name(dev);
        if (!strncmp(b, "disk", 4) && valid_lock_key_chars(b)) key = b;
    } else if (geteuid() != 0 && test_env("MB_GUARD_RUN_DIR")) {
        const char *b = base_name(dev);
        if (valid_lock_key_chars(b)) key = b;
    }
    if (!key) return 0;
    if (!run_dir[0]) return 0;

    if (geteuid() == 0 && !verify_root_dir(run_dir, 1, 0755)) {
        say("run directory %s failed safety check; refusing to lock device", run_dir);
        return -1;
    }

    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/dev-%s.lock", run_dir, key);
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        say("cannot open device lock %s: %s", path, strerror(errno));
        return -1;
    }
    if (geteuid() == 0) {
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0) {
            close(fd);
            say("device lock %s failed ownership check", path);
            return -1;
        }
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int e = errno;
        close(fd);
        say("device lock %s busy (%s); refusing duplicate driver", path, strerror(e));
        return -1;
    }
    if (ftruncate(fd, 0) == 0) {
        char pidbuf[32];
        int n = snprintf(pidbuf, sizeof pidbuf, "%d\n", (int)getpid());
        if (n > 0) (void)write(fd, pidbuf, (size_t)n);
    }
    snprintf(dev_lock_key, sizeof dev_lock_key, "%s", key);
    dev_lock_fd = fd;
    return 0;
}

static void release_device_lock(void) {
    if (dev_lock_fd >= 0) {
        close(dev_lock_fd);
        dev_lock_fd = -1;
    }
}

static int receipt_path(char *out, size_t size) {
    if (!run_dir[0] || !dev_lock_key[0]) return 0;
    snprintf(out, size, "%s/mount-%s.json", run_dir, dev_lock_key);
    return 1;
}

/* Snapshot our own verified receipt into memory while mounted so it can be
 * preserved/rewritten if an authorized crash-restart occurs. */
static void snapshot_own_receipt(void) {
    if (dev_lock_fd < 0) return;
    char path[PATH_MAX];
    if (!receipt_path(path, sizeof path)) return;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st;
    char body[8193];
    ssize_t n = -1;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
        (geteuid() != 0 || (st.st_uid == 0 && (st.st_mode & 022) == 0)) &&
        st.st_size > 0 && st.st_size < (off_t)sizeof body) {
        n = read_file_all(fd, body, (size_t)st.st_size);
    }
    close(fd);
    if (n <= 0) return;
    body[n] = '\0';
    char rpath[PATH_MAX] = "";
    if (json_field(body, "path", rpath, sizeof rpath) && !strcmp(rpath, mountpoint)) {
        memcpy(saved_receipt, body, (size_t)n + 1);
        saved_receipt_len = (size_t)n;
    }
}

/* Ensure receipt exists after an authorized restart (atomically rewrite under dev_lock_fd). */
static void ensure_own_receipt(void) {
    if (dev_lock_fd < 0 || saved_receipt_len == 0) return;
    char path[PATH_MAX], tmp[PATH_MAX];
    if (!receipt_path(path, sizeof path)) return;
    struct stat st;
    if (lstat(path, &st) == 0) return; /* receipt already intact */
    snprintf(tmp, sizeof tmp, "%s/.mount-%s.%d.tmp", run_dir, dev_lock_key, (int)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) return;
    int ok = write_all(fd, saved_receipt, saved_receipt_len) == 0 &&
             (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0) &&
             fchmod(fd, 0644) == 0;
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp, path) != 0) unlink(tmp);
    else say("restored mount receipt %s after restart", path);
}

/* Remove an orphaned mount receipt on permanent exit once our mountpoint is gone.
 * Requires dev_lock_fd held (prevents TOCTOU) and exact JSON "path" match. */
static void cleanup_own_receipt(void) {
    if (dev_lock_fd < 0) return;
    if (mount_state(mountpoint) != 0) return;
    /* mb-nfs reports final sync and NTFS close failures via its exit status.
     * Retain the attachment-bound receipt on failure. A helper that restarted
     * or returned a bounded drain timeout must still detect this outcome. */
    if (!driver_exited || !WIFEXITED(driver_status) || WEXITSTATUS(driver_status) != 0) {
        say("unclean driver exit; leaving the receipt for the helper");
        return;
    }
    char receipt[PATH_MAX];
    if (!receipt_path(receipt, sizeof receipt)) return;
    int fd = open(receipt, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st;
    char body[8193];
    ssize_t n = -1;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
        (geteuid() != 0 || (st.st_uid == 0 && (st.st_mode & 022) == 0)) &&
        st.st_size > 0 && st.st_size < (off_t)sizeof body) {
        n = read_file_all(fd, body, (size_t)st.st_size);
    }
    close(fd);
    if (n <= 0) return;
    body[n] = '\0';
    char rpath[PATH_MAX] = "";
    if (json_field(body, "path", rpath, sizeof rpath) && !strcmp(rpath, mountpoint)) {
        if (unlink(receipt) == 0 && geteuid() == 0 && mount_state(mountpoint) == 0)
            (void)rmdir(mountpoint); /* empty directory only */
    }
}

/* ---- external physical volume verification ---- */

static int physical_protocol(const char *proto) {
    if (!proto || !*proto) return 0;
    static const char *const allowed[] = {
        "USB", "FireWire", "Thunderbolt", "PCI-Express", "SATA", "ATA",
        "SD Card", "Secure Digital", "NVMe", NULL
    };
    for (int i = 0; allowed[i]; i++) {
        if (!strcmp(proto, allowed[i])) return 1;
    }
    return 0;
}

static const void *lookup_disk_prop(CFDictionaryRef part, CFDictionaryRef whole, CFStringRef key) {
    const void *v = part ? CFDictionaryGetValue(part, key) : NULL;
    if (!v && whole) v = CFDictionaryGetValue(whole, key);
    return v;
}

/* --volume-uuid DEVICE: verifies external (Internal == false) + physical protocol,
 * then prints VolumeUUID (or MediaUUID). Runs in a bounded child process. */
static int print_volume_uuid(const char *path) {
    int ok = 0;
    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    DADiskRef disk = session ? DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd_name(path)) : NULL;
    DADiskRef whole = disk ? DADiskCopyWholeDisk(disk) : NULL;
    CFDictionaryRef info = disk ? DADiskCopyDescription(disk) : NULL;
    CFDictionaryRef whole_info = whole ? DADiskCopyDescription(whole) : NULL;
    if (info) {
        CFBooleanRef internal_val = (CFBooleanRef)lookup_disk_prop(info, whole_info, kDADiskDescriptionDeviceInternalKey);
        int is_external = internal_val && CFGetTypeID(internal_val) == CFBooleanGetTypeID() &&
                          internal_val == kCFBooleanFalse;
        CFStringRef proto_ref = (CFStringRef)lookup_disk_prop(info, whole_info, kDADiskDescriptionDeviceProtocolKey);
        char proto_buf[64] = "";
        int is_physical = proto_ref && CFGetTypeID(proto_ref) == CFStringGetTypeID() &&
                          CFStringGetCString(proto_ref, proto_buf, sizeof proto_buf, kCFStringEncodingUTF8) &&
                          physical_protocol(proto_buf);
        if (is_external && is_physical) {
            CFUUIDRef uuid = (CFUUIDRef)CFDictionaryGetValue(info, kDADiskDescriptionVolumeUUIDKey);
            if (!uuid) uuid = (CFUUIDRef)CFDictionaryGetValue(info, kDADiskDescriptionMediaUUIDKey);
            CFStringRef text = (uuid && CFGetTypeID(uuid) == CFUUIDGetTypeID())
                                   ? CFUUIDCreateString(kCFAllocatorDefault, uuid)
                                   : NULL;
            char buffer[80];
            if (text && CFStringGetCString(text, buffer, sizeof buffer, kCFStringEncodingUTF8)) {
                printf("%s\n", buffer);
                ok = 1;
            }
            if (text) CFRelease(text);
        }
    }
    if (whole_info) CFRelease(whole_info);
    if (info) CFRelease(info);
    if (whole) CFRelease(whole);
    if (disk) CFRelease(disk);
    if (session) CFRelease(session);
    return ok ? 0 : 1;
}

/* IOMedia entry IDs are unique for the lifetime of this boot. A UUID can
 * identify two clones and a BSD name can be recycled while NFS is still up.
 * Read registry metadata only, never stat or enumerate the NFS directory. */
enum media_state { MEDIA_UNKNOWN, MEDIA_PRESENT, MEDIA_GONE };
static uint64_t expected_media;
static struct stat test_image;

static enum media_state media_state(void) {
    if (!expected_media) {
        if (geteuid() == 0) return MEDIA_UNKNOWN;
        if (!S_ISREG(test_image.st_mode)) return MEDIA_PRESENT;
        struct stat current;
        if (lstat(device, &current) < 0) return errno == ENOENT ? MEDIA_GONE : MEDIA_UNKNOWN;
        return current.st_dev == test_image.st_dev && current.st_ino == test_image.st_ino
            ? MEDIA_PRESENT : MEDIA_GONE;
    }
    CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd_name(device));
    io_iterator_t iter = IO_OBJECT_NULL;
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != KERN_SUCCESS)
        return MEDIA_UNKNOWN;
    io_service_t media = IOIteratorNext(iter);
    enum media_state result = MEDIA_UNKNOWN;
    if (!media) {
        if (IOIteratorIsValid(iter)) result = MEDIA_GONE;
    } else {
        uint64_t current = 0;
        if (IOObjectConformsTo(media, kIOMediaClass) &&
            IORegistryEntryGetRegistryEntryID(media, &current) == KERN_SUCCESS && current) {
            int64_t bytes = -1;
            CFTypeRef size = IORegistryEntryCreateCFProperty(media, CFSTR(kIOMediaSizeKey), kCFAllocatorDefault, 0);
            if (size && CFGetTypeID(size) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)size, kCFNumberSInt64Type, &bytes);
            if (size) CFRelease(size);
            if (current != expected_media || bytes == 0) result = MEDIA_GONE;
            else if (bytes > 0) result = MEDIA_PRESENT;
        }
        IOObjectRelease(media);
    }
    IOObjectRelease(iter);
    return result;
}

struct attachment_watch {
    double first_loss, retry_at;
    unsigned losses;
    int retired;
};

/* Require consecutive negative observations across awake time. Unavailable
 * registry data is not proof of removal. Retirement cannot be reversed by
 * reconnecting the same disk or assigning its name to another disk. */
static int should_retire(struct attachment_watch *watch, enum media_state state, double t) {
    if (!watch->retired) {
        if (state != MEDIA_GONE) {
            watch->losses = 0;
            return 0;
        }
        if (!watch->losses++) watch->first_loss = t;
        if (watch->losses < 3 || t - watch->first_loss < 3) return 0;
        watch->retired = 1;
    }
    if (t < watch->retry_at) return 0;
    watch->retry_at = t + 10;
    return 1;
}

/* The volume the folder was made for is still attached as DEVICE (external + physical). */
static int same_volume_attached(void) {
    struct stat st;
    if (stat(device, &st) != 0) return 0;
    if (S_ISREG(st.st_mode)) return geteuid() != 0 ? 1 : 0; /* image files in non-root tests only */
    if (!S_ISBLK(st.st_mode) && !S_ISCHR(st.st_mode)) return 0;
    const char *name = base_name(mountpoint);
    if (media_state() != MEDIA_PRESENT || strncmp(name, "MountBridge-", strlen("MountBridge-"))) return 0;
    const char *token = name + strlen("MountBridge-");
    if (!strncmp(token, "session-", 8)) return 0;
    char out[256];
    char *argv[] = {self_path, "--volume-uuid", (char *)device, NULL};
    int code = run_program(argv, 15, out, sizeof out);
    char *end = strchr(out, '\n');
    if (end) *end = 0;
    if (code != 0) say("volume lookup for %s failed (%s)", device, code == -1 ? "no answer in 15 s" : "not an external physical volume or no UUID");
    char clone[256];
    int n = snprintf(clone, sizeof clone, "%s-%s", out, bsd_name(device));
    return code == 0 && *out && (!strcasecmp(out, token) ||
        (n > 0 && (size_t)n < sizeof clone && !strcasecmp(clone, token)));
}

/* Starts the driver with the --env variables, signals unblocked and at their defaults. */
static pid_t spawn_driver(void) {
    int n = 0;
    while (environ[n]) n++;
    int extra = dev_lock_fd >= 0 ? 1 : 0;
    char **envp = calloc((size_t)(n + env_count + extra + 1), sizeof *envp);
    if (!envp) return -1;
    int k = 0;
    for (int i = 0; i < n; i++) {
        int replaced = 0;
        if (extra && !strncmp(environ[i], "MB_GUARD_DEV_LOCK=", 18)) replaced = 1;
        for (int j = 0; j < env_count && !replaced; j++) {
            size_t length = (size_t)(strchr(env_pairs[j], '=') - env_pairs[j]) + 1;
            replaced = !strncmp(environ[i], env_pairs[j], length);
        }
        if (!replaced) envp[k++] = environ[i];
    }
    for (int j = 0; j < env_count; j++) envp[k++] = env_pairs[j];
    if (extra) envp[k++] = "MB_GUARD_DEV_LOCK=1";

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t none, defaults;
    sigemptyset(&none);
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGTERM);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGHUP);
    sigaddset(&defaults, SIGCHLD);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setsigdefault(&attr, &defaults);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    pid_t pid = -1;
    int error = posix_spawn(&pid, driver_argv[0], NULL, &attr, driver_argv, envp);
    posix_spawnattr_destroy(&attr);
    free(envp);
    if (error) {
        fprintf(stderr, "mb-guard: %s: %s\n", driver_argv[0], strerror(error));
        say("cannot start the driver %s: %s", driver_argv[0], strerror(error));
        errno = error;
        return -1;
    }
    return pid;
}

static void on_signal(int sig) {
    if (!stop_signal) stop_signal = sig;
}

static int reap(pid_t driver) {
    if (driver_exited) return 1;
    pid_t r = waitpid(driver, &driver_status, WNOHANG);
    if (r == driver) driver_exited = 1;
    else if (r < 0 && errno == ECHILD) {
        driver_exited = 1;
        driver_status = 1 << 8;
    }
    return driver_exited;
}

static void signal_driver(pid_t driver, int sig) {
    if (!reap(driver)) kill(driver, sig);
}

static int exit_code(int status) {
    return WIFEXITED(status) ? WEXITSTATUS(status) : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1;
}

static int finish(int status) {
    release_device_lock();
    if (WIFSIGNALED(status)) {
        int sig = WTERMSIG(status);
        if (sig == SIGTERM || sig == SIGINT || sig == SIGHUP || sig == SIGKILL) {
            if (logfile) fflush(logfile);
            signal(sig, SIG_DFL);
            sigset_t set;
            sigemptyset(&set);
            sigaddset(&set, sig);
            sigprocmask(SIG_UNBLOCK, &set, NULL);
            kill(getpid(), sig);
            nap_wait(1);
        }
    }
    return exit_code(status);
}

static void watch_process(int kq, pid_t pid) {
    if (kq < 0 || pid <= 0) return;
    struct kevent ev;
    EV_SET(&ev, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    kevent(kq, &ev, 1, NULL, 0, NULL);
}

static int detect_writeback_fast_mode(void) {
    const char *mode = getenv("MB_CACHE_MODE");
    for (int j = 0; j < env_count; j++) {
        if (!strncmp(env_pairs[j], "MB_CACHE_MODE=", 14)) {
            mode = env_pairs[j] + 14;
        }
    }
    return mode && !strcmp(mode, "fast");
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--volume-uuid")) return print_volume_uuid(argv[2]);
    int i = 1;
    env_pairs = calloc((size_t)argc, sizeof *env_pairs);
    if (!env_pairs) {
        fprintf(stderr, "mb-guard: out of memory\n");
        return 1;
    }
    for (; i + 1 < argc && !strcmp(argv[i], "--env"); i += 2) {
        char *eq = strchr(argv[i + 1], '=');
        if (!eq || eq == argv[i + 1]) {
            fprintf(stderr, "mb-guard: invalid --env %s\n", argv[i + 1]);
            free(env_pairs);
            return 2;
        }
        env_pairs[env_count++] = argv[i + 1];
    }
    if (argc - i < 3 || argv[i][0] != '/') {
        fprintf(stderr, "Usage: mb-guard [--env NAME=VALUE]... /PATH/TO/DRIVER DEVICE MOUNTPOINT [-o OPTIONS]\n");
        free(env_pairs);
        return 2;
    }
    driver_argv = argv + i;
    device = argv[i + 1];
    static char canonical[PATH_MAX];
    canonical_path(argv[i + 2], canonical, sizeof canonical);
    mountpoint = canonical;
    for (int k = i + 3; k < argc; k++) {
        const char *opt = NULL;
        if (!strcmp(argv[k], "-o") && k + 1 < argc) {
            opt = argv[++k];
        } else if (!strncmp(argv[k], "-o", 2) && argv[k][2] != '\0') {
            opt = argv[k] + 2;
        }
        if (opt) {
            const char *p = opt;
            while (*p) {
                const char *comma = strchr(p, ',');
                size_t len = comma ? (size_t)(comma - p) : strlen(p);
                if ((len == 2 && !strncmp(p, "ro", 2)) ||
                    (len == 6 && !strncmp(p, "rdonly", 6))) {
                    read_only = 1;
                    break;
                }
                if (!comma) break;
                p = comma + 1;
            }
        }
    }
    writeback_fast_mode = detect_writeback_fast_mode();

    const char *env_scope = test_env("MB_GUARD_SCOPE");
    if (geteuid() != 0 && (!env_scope || !*env_scope)) scope = NULL;
    if (env_scope && *env_scope) scope = env_scope;

    if (geteuid() == 0) {
        snprintf(run_dir, sizeof run_dir, "%s", PROD_RUN_DIR);
    } else {
        const char *env_run = test_env("MB_GUARD_RUN_DIR");
        if (env_run && *env_run) snprintf(run_dir, sizeof run_dir, "%s", env_run);
        else snprintf(run_dir, sizeof run_dir, "/tmp");
    }

    if (proc_pidpath(getpid(), self_path, sizeof self_path) <= 0) snprintf(self_path, sizeof self_path, "%s", argv[0]);
    snprintf(preflight, sizeof preflight, "%s", self_path);
    char *slash = strrchr(preflight, '/');
    snprintf(slash ? slash + 1 : preflight,
             sizeof preflight - (size_t)(slash ? slash + 1 - preflight : 0),
             "ntfs-preflight");

    snprintf(own_go_nfsv4, sizeof own_go_nfsv4, "%s", self_path);
    slash = strrchr(own_go_nfsv4, '/');
    snprintf(slash ? slash + 1 : own_go_nfsv4,
             sizeof own_go_nfsv4 - (size_t)(slash ? slash + 1 - own_go_nfsv4 : 0),
             "go-nfsv4");
    snprintf(own_nfs, sizeof own_nfs, "%s", own_go_nfsv4);
    slash = strrchr(own_nfs, '/');
    if (slash) strcpy(slash + 1, "mb-nfs"); // shorter than go-nfsv4
    if (!realpath(own_nfs, own_nfs_real)) own_nfs_real[0] = 0;
    if (!realpath(own_go_nfsv4, own_go_nfsv4_real)) own_go_nfsv4_real[0] = 0;
    if (!realpath(SYSTEM_GO_NFSV4, sys_go_nfsv4_real)) sys_go_nfsv4_real[0] = 0;

    if (setpriority(PRIO_DARWIN_PROCESS, 0, 0) != 0) fprintf(stderr, "mb-guard: setpriority: %s\n", strerror(errno));
    if (setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT) != 0)
        fprintf(stderr, "mb-guard: setiopolicy_np: %s\n", strerror(errno));
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_DFL);

    const char *log_path = test_env("MB_GUARD_LOG");
    if (geteuid() == 0) {
        if (verify_root_dir(PROD_LOG_DIR, 1, 0755)) {
            log_path = PROD_LOG_DIR "/guard.log";
        } else {
            fprintf(stderr, "mb-guard: refusing unsafe log directory %s\n", PROD_LOG_DIR);
            log_path = NULL;
        }
    }
    if (log_path) {
        int fd = open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0644);
        if (fd >= 0) {
            struct stat fst;
            if (fstat(fd, &fst) == 0 && S_ISREG(fst.st_mode) &&
                (geteuid() != 0 || fst.st_uid == 0)) {
                (void)fchmod(fd, 0644);
                logfile = fdopen(fd, "a");
                if (!logfile) close(fd);
            } else {
                close(fd);
            }
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    int kq = kqueue();
    if (kq >= 0) fcntl(kq, F_SETFD, FD_CLOEXEC);
    struct kevent changes[3];
    EV_SET(&changes[0], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    EV_SET(&changes[1], SIGINT, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    EV_SET(&changes[2], SIGHUP, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    if (kq >= 0) kevent(kq, changes, 3, NULL, 0, NULL);

    if (geteuid() == 0) {
        const char *session = getenv("MB_MEDIA_SESSION");
        char *end = NULL;
        errno = 0;
        if (!session || !*session || strspn(session, "0123456789") != strlen(session) ||
            !(expected_media = strtoull(session, &end, 10)) || errno || *end ||
            media_state() != MEDIA_PRESENT) {
            fprintf(stderr, "mb-guard: cannot verify the original IOMedia attachment\n");
            return 1;
        }
    }
    if (test_env("MB_GUARD_SCOPE") && strncmp(device, "/dev/", 5))
        (void)lstat(device, &test_image);
    if (acquire_device_lock() != 0) {
        fprintf(stderr, "mb-guard: device %s is already locked by another guard\n", device);
        return 1;
    }

    if (sweep(1, STARTUP_SWEEP_BUDGET) != 0) {
        say("startup sweep failed closed; refusing to launch driver");
        fprintf(stderr, "mb-guard: sweep lock busy; refusing to launch driver concurrently\n");
        release_device_lock();
        return 1;
    }

    double restarts[RESTART_LIMIT];
    for (int k = 0; k < RESTART_LIMIT; k++) restarts[k] = -1e12;
    int restart_count = 0;
    int restarted = 0;
    struct attachment_watch attachment = {0};
    for (;;) {
        if (stop_signal) {
            say("stop requested before the driver started (signal %d)", (int)stop_signal);
            release_device_lock();
            return 128 + stop_signal;
        }
        if (attachment.retired || media_state() != MEDIA_PRESENT || mount_state(mountpoint) != 0) {
            say("attachment changed or destination occupied; refusing driver launch");
            release_device_lock();
            return 1;
        }
        pinned_mount = 0;
        double started = now();
        pid_t driver = spawn_driver();
        if (driver < 0) {
            release_device_lock();
            return 127;
        }
        say("driver %d started%s (%s, %s%s)", driver, restarted ? " again" : "", device,
            read_only ? "read-only" : "read-write",
            (!read_only && writeback_fast_mode) ? ", fast-mode" : "");
        watch_process(kq, driver);
        int established = 0, stopping = 0, unmounted_by_user = 0, released_on_stop = 0;
        driver_exited = 0;
        driver_status = 0;
        struct proc_id server = {0, 0, 0};
        int port = 0;
        double stop_at = 0, established_at = 0, unmounted_at = 0, last_unmount_check = 0, last_sweep = now();
        double last_stop_unmount = 0;
        int stop_deferred_logged = 0;
        const char *death = NULL;
        for (;;) {
            struct kevent ev[4];
            struct timespec tick = {established ? 1 : 0, established ? 0 : 200000000};
            if (kq >= 0) kevent(kq, NULL, 0, ev, 4, &tick);
            else nap(established ? 1 : 0.2);
            reap_strays();
            if (stop_signal && !stopping) {
                // The local server owns the live NTFS descriptor. Never
                // terminate it underneath an active or busy NFS client or mid-flush.
                if (is_own_nfs_path(driver_argv[0])) {
                    int st = mount_state(mountpoint);
                    if (st == 1) {
                        double tnow = now();
                        if (last_stop_unmount == 0 || tnow - last_stop_unmount >= 2.0) {
                            last_stop_unmount = tnow;
                            if (!ordinary_unmount(mountpoint) && !stop_deferred_logged) {
                                stop_deferred_logged = 1;
                                say("stop deferred: local mount still in use; will retry ordinary unmount");
                            }
                        }
                    } else if (!established) {
                        stopping = 1;
                        stop_at = now();
                        say("stop request (signal %d): stopping local server before mount", (int)stop_signal);
                        signal_driver(driver, stop_signal);
                    }
                    // When established and already unmounted (st != 1), keep stop_signal latched
                    // and fall through to the post-unmount drain wait so mb-nfs flushes cleanly.
                } else {
                    stopping = 1;
                    stop_at = now();
                    say("stop request (signal %d): passed to the driver", (int)stop_signal);
                    signal_driver(driver, stop_signal);
                }
            }
            if (reap(driver)) {
                if (mount_state(mountpoint) == 1 && WIFEXITED(driver_status) && WEXITSTATUS(driver_status) == 0)
                    for (double t = 0; t < 3 && mount_state(mountpoint) == 1; t += 0.1) nap_wait(0.1);
                if (mount_state(mountpoint) == 1 && !stopping) {
                    established = 1;
                    death = "the driver exited while the volume was mounted";
                } else if (established && !stopping && !unmounted_by_user && WIFSIGNALED(driver_status)) {
                    static char crash[64];
                    snprintf(crash, sizeof crash, "the driver was ended by signal %d", WTERMSIG(driver_status));
                    death = crash;
                } else if (established && !stopping && WIFEXITED(driver_status) && WEXITSTATUS(driver_status) == 0) {
                    unmounted_by_user = 1;
                }
                break;
            }
            if (stopping) {
                double waited = now() - stop_at;
                if (!released_on_stop && waited > 2 && mount_state(mountpoint) == 1 &&
                    server.pid > 0 && !same_server_process(&server)) {
                    released_on_stop = 1;
                    say("the NFS server ended during the stop; removing the dead mount");
                    release_dead_mount(mountpoint, port);
                }
                if (waited > STOP_PATIENCE) signal_driver(driver, SIGKILL);
                if (waited > STOP_GIVE_UP) {
                    say("driver %d does not end %d s after the stop request; leaving it", driver, STOP_GIVE_UP);
                    if (mount_state(mountpoint) == 1 && (server.pid <= 0 || !same_server_process(&server)))
                        release_dead_mount(mountpoint, port);
                    release_device_lock();
                    return 1;
                }
                continue;
            }
            int state = mount_state(mountpoint);
            if (state < 0) continue;
            if (!established) {
                if (state == 1) {
                    if (read_mount(mountpoint, &own_fsid) != 1) continue;
                    pinned_mount = 1;
                    established = 1;
                    established_at = now();
                    (void)server_for(mountpoint, driver, &server);
                    if (server.pid != driver) port = mount_port(mountpoint);
                    if (!port && server.pid > 0) port = listening_port(server.pid);
                    if (server.pid != driver) watch_process(kq, server.pid);
                    if (restarted) ensure_own_receipt();
                    snapshot_own_receipt();
                    say("mounted after %.1f s; server %d, port %d", now() - started, server.pid, port);
                } else if (restarted && now() - started > RESTART_MOUNT_WAIT) {
                    say("the restarted driver did not mount within %d s: stopping it", RESTART_MOUNT_WAIT);
                    stopping = 1;
                    stop_at = now();
                    signal_driver(driver, SIGTERM);
                }
                continue;
            }
            if (!saved_receipt_len) snapshot_own_receipt();
            if (state != 1) {
                if (!unmounted_by_user) {
                    unmounted_by_user = 1;
                    unmounted_at = now();
                    last_unmount_check = 0;
                    say("volume unmounted; waiting for the driver to finish");
                } else {
                    double tnow = now();
                    double elapsed = tnow - unmounted_at;
                    int timed_out = (elapsed >= 90.0);
                    if (!timed_out && elapsed >= 15.0 &&
                        (last_unmount_check == 0 || tnow - last_unmount_check >= 10.0)) {
                        last_unmount_check = tnow;
                        /* For UUID-less session mounts, check live IOMedia presence so attached
                         * drives receive the full 90 s write-back flush budget instead of 15 s. */
                        const char *mbase = base_name(mountpoint);
                        int is_session_mount = !strncmp(mbase, "MountBridge-session-", strlen("MountBridge-session-"));
                        if (is_session_mount ? (media_state() == MEDIA_GONE) : !same_volume_attached()) {
                            timed_out = 1;
                        }
                    }
                    if (timed_out) {
                        say("driver %d did not exit %.0f s after unmount; stopping it", driver, elapsed);
                        stopping = 1;
                        stop_at = tnow;
                        signal_driver(driver, SIGTERM);
                    }
                }
                continue;
            }
            if (should_retire(&attachment, media_state(), now())) {
                int lock = lock_sweep(0, 1);
                if (lock >= 0) {
                    say("original IOMedia detached; requesting ordinary unmount of the old NFS session");
                    int gone = ordinary_unmount(mountpoint);
                    close(lock);
                    if (gone) continue;
                    say("old mount remains busy; keeping its guard and retrying without force");
                }
            }
            if (server.pid <= 0) {
                (void)server_for(mountpoint, driver, &server);
                if (server.pid > 0) {
                    if (!port) port = listening_port(server.pid);
                    if (server.pid != driver) watch_process(kq, server.pid);
                } else if (established_at > 0 && now() - established_at > 5.0 &&
                           server_for(mountpoint, 0, NULL) == 0 && !stop_signal) {
                    if (mount_state(mountpoint) == 1) {
                        death = "the local NFS server was not found while the volume was mounted";
                        break;
                    }
                }
            } else if (!same_server_process(&server)) {
                nap(0.5);
                if (mount_state(mountpoint) == 1 && !stop_signal) {
                    death = reap(driver) ? "the NFS server and the driver ended while the volume was mounted"
                                         : "the local NFS server died while the volume was mounted";
                    break;
                }
            }
            if (now() - last_sweep > SWEEP_INTERVAL) {
                (void)sweep(0, 10);
                last_sweep = now();
            }
        }

        int driver_running = !reap(driver);
        if (!death) {
            if (mount_state(mountpoint) == 1) {
                struct proc_id orphan = {0, 0, 0};
                if (server_for(mountpoint, 0, &orphan) > 0) {
                    say("stopping go-nfsv4 %d left by the driver", orphan.pid);
                    stop_process(&orphan, 3);
                }
                say("the volume is still mounted after the driver ended; removing it");
                release_dead_mount(mountpoint, port);
            }
            say("driver finished: exit %d%s", exit_code(driver_status),
                stopping ? " (stop request)" : unmounted_by_user ? " (unmounted)" : "");
            cleanup_own_receipt();
            return finish(driver_status);
        }

        /* Recovery: serialize dead-mount removal with guard.lock. */
        snapshot_own_receipt();
        say("RECOVERY: %s", death);
        int rec_lock = lock_sweep(stop_signal ? 5 : SWEEP_LOCK_WAIT, 0);
        if (rec_lock < 0) {
            say("recovery could not acquire guard.lock (fail-closed); stopping driver without restart");
            if (driver_running) {
                signal_driver(driver, SIGTERM);
                for (double t = 0; t < 20 && !reap(driver); t += 0.1) nap_wait(0.1);
                if (!reap(driver)) kill_child(driver, &driver_status, 10);
            }
            cleanup_own_receipt();
            release_device_lock();
            return 1;
        }

        struct proc_id orphan = {0, 0, 0};
        if (!driver_running && server_for(mountpoint, 0, &orphan) > 0) {
            say("stopping go-nfsv4 %d left by the driver", orphan.pid);
            stop_process(&orphan, 3);
        }
        release_dead_mount(mountpoint, port);

        if (driver_running) {
            signal_driver(driver, SIGTERM);
            for (double t = 0; t < 20 && !reap(driver); t += 0.1) nap_wait(0.1);
            if (!reap(driver)) {
                say("driver %d ignores SIGTERM: SIGKILL", driver);
                if (kill_child(driver, &driver_status, 10)) {
                    driver_exited = 1;
                } else {
                    say("driver %d does not end (blocked in the kernel?); no restart", driver);
                    close(rec_lock);
                    release_device_lock();
                    return 1;
                }
            }
        }
        memset(&orphan, 0, sizeof orphan);
        if (server_for(mountpoint, 0, &orphan) > 0) {
            say("stopping the leftover go-nfsv4 %d", orphan.pid);
            stop_process(&orphan, 3);
        }
        if (mount_state(mountpoint) == 1) release_dead_mount(mountpoint, 0);
        close(rec_lock);

        if (mount_state(mountpoint) != 0) {
            say("mount disappearance not confirmed; no restart");
            release_device_lock();
            return 1;
        }
        if (stop_signal) {
            say("stop requested during recovery; no restart");
            cleanup_own_receipt();
            return finish(driver_status);
        }
        if (attachment.retired || media_state() != MEDIA_PRESENT) {
            say("original attachment unavailable; refusing driver restart");
            cleanup_own_receipt();
            release_device_lock();
            return 1;
        }
        if (is_own_nfs_path(driver_argv[0])) {
            // A new Unix endpoint and root handle require a fresh receipt.
            // Never transfer the old authorization after a server crash.
            say("local NTFS server stopped unexpectedly; reconnect for a fresh preflight");
            cleanup_own_receipt();
            release_device_lock();
            return 1;
        }
        if (!read_only && writeback_fast_mode) {
            say("crash in write-back fast mode (MB_CACHE_MODE=fast): refusing blind RW auto-restart; run preflight/integrity check");
            cleanup_own_receipt();
            release_device_lock();
            return exit_code(driver_status) ? exit_code(driver_status) : 1;
        }
        double t = now();
        int recent = 0;
        for (int k = 0; k < RESTART_LIMIT; k++)
            if (t - restarts[k] < RESTART_WINDOW) recent++;
        if (recent >= RESTART_LIMIT) {
            say("%d restarts within %d minutes: giving up; reconnect the disk in MountBridge",
                RESTART_LIMIT, RESTART_WINDOW / 60);
            cleanup_own_receipt();
            release_device_lock();
            return exit_code(driver_status) ? exit_code(driver_status) : 1;
        }
        if (!same_volume_attached()) {
            say("the volume is no longer attached as %s; no restart", device);
            cleanup_own_receipt();
            release_device_lock();
            return exit_code(driver_status) ? exit_code(driver_status) : 1;
        }
        if (!read_only) {
            char out[4096];
            char *pre[] = {preflight, "--check-only", (char *)device, NULL};
            int code = run_program(pre, 120, out, sizeof out);
            if (code != 0) {
                say("ntfs-preflight --check-only %s refused the restart (exit %d): %.300s", device, code, out);
                cleanup_own_receipt();
                release_device_lock();
                return exit_code(driver_status) ? exit_code(driver_status) : 1;
            }
        }
        if (stop_signal) {
            say("stop requested during recovery; no restart");
            cleanup_own_receipt();
            return finish(driver_status);
        }
        struct stat st;
        if (stat(mountpoint, &st) != 0 && errno == ENOENT) mkdir(mountpoint, 0755);
        restarts[restart_count++ % RESTART_LIMIT] = t;
        restarted = 1;
    }
}
